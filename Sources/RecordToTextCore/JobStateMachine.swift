import Foundation

public struct InvalidStageTransitionError: LocalizedError, Equatable {
    public let from: TranscriptionStage
    public let to: TranscriptionStage

    public init(from: TranscriptionStage, to: TranscriptionStage) {
        self.from = from
        self.to = to
    }

    public var errorDescription: String? {
        "工作狀態不能從「\(from.displayName)」直接變成「\(to.displayName)」。"
    }
}

public enum JobStateMachine {
    private static let allowedTransitions: [TranscriptionStage: Set<TranscriptionStage>] = [
        .queued: [.validating, .cancelled, .interrupted],
        .validating: [.preparingRuntime, .convertingAudio, .failed, .cancelled],
        .preparingRuntime: [.downloadingModel, .convertingAudio, .failed, .cancelled],
        .downloadingModel: [.convertingAudio, .loadingModel, .failed, .cancelled],
        .convertingAudio: [.loadingModel, .failed, .cancelled],
        .loadingModel: [.transcribing, .failed, .cancelled],
        .transcribing: [.convertingTraditionalChinese, .failed, .cancelled],
        .convertingTraditionalChinese: [.writingOutput, .failed, .cancelled],
        .writingOutput: [.completed, .failed, .cancelled],
        .completed: [],
        .failed: [.queued],
        .cancelled: [.queued],
        .interrupted: [.queued, .cancelled]
    ]

    public static func canTransition(
        from: TranscriptionStage,
        to: TranscriptionStage
    ) -> Bool {
        allowedTransitions[from]?.contains(to) == true
    }

    public static func transition(
        _ job: inout TranscriptionJob,
        to next: TranscriptionStage,
        at date: Date = Date()
    ) throws {
        guard canTransition(from: job.stage, to: next) else {
            throw InvalidStageTransitionError(from: job.stage, to: next)
        }

        job.stage = next
        if next == .validating, job.startedAt == nil {
            job.startedAt = date
        }
        if next.isTerminal {
            job.completedAt = date
        }
    }

    public static func appendLog(_ line: String, to job: inout TranscriptionJob) {
        job.logLines.append(line)
        if job.logLines.count > 400 {
            job.logLines.removeFirst(job.logLines.count - 400)
        }
    }

    public static func applyUpdate(
        _ update: PipelineUpdate,
        to job: inout TranscriptionJob
    ) -> JobPersistenceCoordinator.Urgency? {
        if case let .log("cleanupWarning", message) = update, !message.isEmpty {
            appendLog("警告：" + message, to: &job)
            return .critical
        }
        guard !job.stage.isTerminal else { return nil }
        switch update {
        case let .serviceRecovery(recovery):
            let transition = job.serviceRecovery?.state != recovery?.state
            job.serviceRecovery = recovery?.state == .resolved ? nil : recovery
            return transition ? .critical : .coalescible
        case let .networkRecovery(recovery):
            let isTransition = job.networkRecovery?.state != recovery?.state
            job.networkRecovery = recovery?.state == .resolved ? nil : recovery
            return isTransition ? .critical : .coalescible
        case let .stage(stage):
            job.stage = stage
            return stage.isTerminal ? nil : .coalescible
        case let .progress(current, total, unit):
            job.progressCurrent = current
            job.progressTotal = total
            job.progressUnit = unit
            return nil
        case let .log(level, message):
            guard level != "heartbeat", !message.isEmpty else { return nil }
            appendLog(message, to: &job)
            return nil
        case let .warning(_, message):
            appendLog("警告：\(message)", to: &job)
            return nil
        }
    }

    public static func applyCompletedResult(
        _ result: PipelineResult,
        to job: inout TranscriptionJob,
        cancellationArrivedTooLate: Bool,
        fileManager: FileManager = .default
    ) {
        job.outputCompleteness = result.containsSkippedAudio ? .hasGaps : .complete
        job.progressCurrent = nil
        job.progressTotal = nil
        job.outputPath = result.outputURL.path
        job.rawOutputPath = result.rawOutputURL?.path
        job.evidence = result.evidence
        job.cloudDiagnostics = result.cloudDiagnostics
        job.cloudSegmentMetadata = result.cloudSegmentMetadata.isEmpty ? nil : result.cloudSegmentMetadata
        job.completedAt = Date()
        job.progressUnit = nil
        job.failure = completionFailure(for: result, fileManager: fileManager)
        job.stage = .completed
        if let summary = cloudResultSummaryLine(for: result) {
            job.logLines.append(summary)
        }
        let duration = durationFormatter.string(from: result.duration) ?? "—"
        if !result.incompleteCloudSegmentIndices.isEmpty {
            let labels = result.incompleteCloudSegmentIndices.map(String.init).joined(separator: "、")
            job.logLines.append("完成，但第 \(labels) 段遭 Google 安全性攔截；其餘片段已完成。耗時 \(duration)。")
            if let notice = result.cloudDiagnostics?.omissionNotice { job.logLines.append(notice) }
        } else if result.containsSkippedAudio, let notice = result.cloudDiagnostics?.omissionNotice {
            job.logLines.append("完成，但\(notice)耗時 \(duration)。")
        } else if result.containsSkippedAudio {
            job.logLines.append("完成，但有音訊片段因 token 上限跳過；請查看逐字稿中的缺口標記。耗時 \(duration)。")
        } else {
            job.logLines.append("完成，耗時 \(duration)。")
        }
        if cancellationArrivedTooLate {
            job.logLines.append("取消要求送達時輸出已完成，因此保留完成結果。")
        }
    }

    private static func completionFailure(
        for result: PipelineResult,
        fileManager: FileManager
    ) -> JobFailure? {
        if !result.incompleteCloudSegmentIndices.isEmpty || (result.containsSkippedAudio && result.cloudDiagnostics?.omissionNotice != nil) {
            let labels = result.incompleteCloudSegmentIndices.map(String.init).joined(separator: "、")
            let recoveryPath = result.recoveryDirectory?.path
            let partialPath = result.recoveryDirectory.flatMap { directory -> String? in
                let candidate = directory.appendingPathComponent(RecoveryScanner.partialTranscriptFileName)
                return fileManager.fileExists(atPath: candidate.path) ? candidate.path : nil
            }
            return JobFailure(
                stage: .completed,
                userMessage: result.gapMessage ?? "",
                technicalDetails: labels.isEmpty ? "Transcript headings stop before the audio does." : "Google safety-blocked segments: \(labels)",
                recoverable: recoveryPath != nil || result.cloudDiagnostics?.omissionNotice != nil,
                recoveryDirectory: recoveryPath,
                partialTranscriptPath: partialPath
            )
        }
        if result.containsSkippedAudio {
            return JobFailure(
                stage: .completed,
                userMessage: "稿件含因 token 上限跳過的音訊；請查看逐字稿中的缺口標記。",
                technicalDetails: "Local transcription completed with token-limit gaps.",
                recoverable: result.recoveryDirectory != nil,
                recoveryDirectory: result.recoveryDirectory?.path
            )
        }
        return nil
    }

    public static func cloudResultSummaryLine(for result: PipelineResult) -> String? {
        let metadata = result.cloudSegmentMetadata
        guard !metadata.isEmpty else { return nil }
        let effectiveModels = CloudTranscriptionMetadataAggregator.uniqueEffectiveModelIDs(metadata)
        let retries = CloudTranscriptionMetadataAggregator.totalRetryCount(metadata)
        let usage = CloudTranscriptionMetadataAggregator.totalUsage(metadata)
        var parts = ["實際模型：\(effectiveModels.joined(separator: ", "))"]
        if retries > 0 { parts.append("總重試 \(retries) 次") }
        if let total = usage?.totalTokenCount { parts.append("總 token \(total)") }
        if let thoughts = usage?.thoughtsTokenCount { parts.append("thinking token \(thoughts)") }
        if let cost = CloudTranscriptionMetadataAggregator.totalEstimatedCostUSD(metadata) {
            parts.append("預估 \(CloudUsageMetadata.formatCostUSD(cost))")
        }
        return parts.joined(separator: "；") + "。"
    }

    /// Applies cancelled or termination-interrupted state to a job.
    /// Returns true when the caller should refresh the recovery scan inventory.
    public static func applyCancelledState(
        to job: inout TranscriptionJob,
        error: Error,
        terminatingForNetwork: Bool,
        paths: ApplicationPaths,
        fileManager: FileManager = .default
    ) -> Bool {
        let recoveryFailure: JobFailure?
        if job.snapshot.backendType == .localQwen {
            recoveryFailure = JobRecoveryHelper.localChunkRecoveryFailure(
                jobID: job.id,
                stage: .cancelled,
                paths: paths,
                fileManager: fileManager,
                technicalDetails: String(reflecting: error),
                preferredRecoveryDirectory: job.resumeFromRecoveryDirectory
            )
        } else {
            recoveryFailure = JobRecoveryHelper.cancellationRecoveryFailure(
                jobID: job.id,
                paths: paths,
                fileManager: fileManager,
                technicalDetails: String(reflecting: error),
                preferredRecoveryDirectory: job.resumeFromRecoveryDirectory
            )
            let diagnosticsDirectory = recoveryFailure?.recoveryDirectory.map {
                URL(fileURLWithPath: $0, isDirectory: true)
            } ?? paths.tempRecovery.appendingPathComponent(job.id.uuidString, isDirectory: true)
            if let loadedDiagnostics = CloudJobDiagnostics.load(
                manifestURL: diagnosticsDirectory.appendingPathComponent(RecoveryScanner.segmentManifestFileName)
            ) {
                job.cloudDiagnostics = loadedDiagnostics
            }
        }
        job.stage = .cancelled
        job.progressCurrent = nil
        job.progressTotal = nil
        job.progressUnit = nil
        job.completedAt = Date()
        job.failure = recoveryFailure
        if terminatingForNetwork {
            job.stage = .interrupted
            job.networkRecovery?.state = .paused
            job.networkRecovery?.stopReason = .appRestarted
            job.serviceRecovery?.state = .paused
            job.serviceRecovery?.stopReason = .appRestarted
        } else {
            job.serviceRecovery = nil
            job.networkRecovery = nil
        }
        if recoveryFailure == nil {
            job.logLines.append("工作已取消，未保留未完成文字。")
            return false
        }
        if job.snapshot.backendType == .localQwen {
            job.logLines.append("工作已取消；已保留本機 Qwen chunk checkpoint，可稍後續跑。")
            return false
        }
        job.logLines.append("工作已取消；已完成的雲端片段已保留為未完成稿，可打開或刪除。")
        return true
    }

    public static func applyFailedState(
        to job: inout TranscriptionJob,
        error: Error,
        paths: ApplicationPaths,
        fileManager: FileManager = .default
    ) {
        let pipelineError = error as? PipelineExecutionError
        job.cloudDiagnostics = pipelineError?.cloudDiagnostics ?? job.cloudDiagnostics
        let stage = pipelineError?.stage ?? job.stage
        let recoveryDirectory: String?
        if job.snapshot.backendType == .localQwen {
            if let explicitRecoveryPath = pipelineError?.recoveryDirectory?.path {
                recoveryDirectory = explicitRecoveryPath
            } else {
                recoveryDirectory = JobRecoveryHelper.localChunkRecoveryFailure(
                    jobID: job.id,
                    stage: stage,
                    paths: paths,
                    fileManager: fileManager,
                    technicalDetails: "",
                    preferredRecoveryDirectory: job.resumeFromRecoveryDirectory
                )?.recoveryDirectory
            }
        } else {
            recoveryDirectory = paths.resolveCloudRecoveryDirectory(
                jobID: job.id,
                explicitRecoveryPath: pipelineError?.recoveryDirectory?.path,
                inheritedRecoveryPath: job.resumeFromRecoveryDirectory,
                fileManager: fileManager
            )?.path
        }
        let partialTranscriptPath = recoveryDirectory.flatMap { path in
            let partialURL = URL(fileURLWithPath: path).appendingPathComponent("partial-transcript.txt")
            return fileManager.fileExists(atPath: partialURL.path) ? partialURL.path : nil
        }

        job.networkRecovery = pipelineError?.networkRecovery
        job.serviceRecovery = pipelineError?.serviceRecovery
        job.stage = pipelineError?.networkRecovery == nil && pipelineError?.serviceRecovery == nil ? .failed : .interrupted
        job.progressCurrent = nil
        job.progressTotal = nil
        job.progressUnit = nil
        job.completedAt = Date()
        job.failure = JobFailure(
            stage: stage,
            userMessage: pipelineError?.serviceRecovery?.message
                ?? pipelineError?.networkRecovery?.message
                ?? error.localizedDescription,
            technicalDetails: pipelineError?.failureDiagnostic?.debugSummary ?? String(reflecting: error),
            recoverable: true,
            recoveryDirectory: recoveryDirectory,
            partialTranscriptPath: partialTranscriptPath,
            cloudDiagnostic: pipelineError?.failureDiagnostic
        )
        job.logLines.append("失敗：\(error.localizedDescription)")
    }

    public static func isGlossaryUnsupported(_ error: Error) -> Bool {
        if case ASRBackendError.glossaryPromptUnsupported = error {
            return true
        }
        if let pipeline = error as? PipelineExecutionError,
           case ASRBackendError.glossaryPromptUnsupported = pipeline.underlying
        {
            return true
        }
        return false
    }

    private static let durationFormatter: DateComponentsFormatter = {
        let formatter = DateComponentsFormatter()
        formatter.allowedUnits = [.hour, .minute, .second]
        formatter.unitsStyle = .abbreviated
        return formatter
    }()

    public static func verifyCompletedEvidence(_ result: PipelineResult) -> Bool {
        guard let proof = result.evidence else { return true }
        guard (try? FileIntegrity.sha256(of: result.outputURL)) == proof.outputHash,
              let text = try? String(contentsOf: result.outputURL, encoding: .utf8) else { return false }
        return result.validatesPublishedText(text)
    }

    public static func buildSplitJobs(
        from sourceJob: TranscriptionJob,
        durationSeconds: Double
    ) -> [TranscriptionJob] {
        TranscriptionSourceSlice.splitInHalf(durationSeconds: durationSeconds).map { slice in
            var splitJob = TranscriptionJob(
                sourcePath: sourceJob.sourcePath,
                snapshot: sourceJob.snapshot,
                sourceSlice: slice
            )
            splitJob.logLines.append("由已加入佇列的來源切分，將依序處理：\(slice.displayName)。")
            return splitJob
        }
    }

    public static func applyRemoveQueuedJob(
        _ id: UUID,
        in jobs: inout [TranscriptionJob]
    ) -> UUID? {
        var resetParentID: UUID?
        if let parent = jobs.firstIndex(where: { $0.cloudContinuationID == id }) {
            resetParentID = jobs[parent].id
            jobs[parent].continuationJobID = nil
            jobs[parent].networkContinuationJobID = nil
            jobs[parent].continuationPending = false
            jobs[parent].networkRecovery?.state = .paused
            jobs[parent].serviceRecovery?.state = .paused
        }
        jobs.removeAll(where: { $0.id == id })
        return resetParentID
    }

    public static func applyCancelNetworkPausedJob(
        _ id: UUID,
        in jobs: inout [TranscriptionJob]
    ) -> Bool {
        guard let index = jobs.firstIndex(where: { $0.id == id }),
              jobs[index].isCloudRecoveryPaused
        else { return false }
        let continuationID = jobs[index].cloudContinuationID
        jobs[index].stage = .cancelled
        jobs[index].networkRecovery = nil
        jobs[index].serviceRecovery = nil
        jobs[index].continuationPending = false
        if let continuationID { jobs.removeAll { $0.id == continuationID && $0.stage == .queued } }
        return true
    }

    public static func applyTerminationCancellation(
        to jobs: inout [TranscriptionJob],
        activeJobID: UUID?,
        queuePausedForRecovery: Bool,
        queuedAlongsideContinuation: Set<UUID>
    ) -> Bool {
        let preserveNetworkQueue = queuePausedForRecovery || jobs.contains {
            ($0.keepQueuedEngine == true && $0.stage == .queued)
                || ($0.snapshot.backendType == .openAI && !$0.stage.isTerminal)
                || $0.networkRecovery?.state == .waiting
                || $0.networkRecovery?.state == .retrying
                || $0.serviceRecovery != nil
        }
        let preserveQueued = preserveNetworkQueue || jobs.contains {
            ($0.stage == .queued || $0.id == activeJobID) && $0.continuationParentJobID != nil
        }
        for index in jobs.indices where jobs[index].stage == .queued && !preserveQueued
            && !queuedAlongsideContinuation.contains(jobs[index].id)
        {
            jobs[index].stage = .cancelled
            jobs[index].completedAt = Date()
        }
        return preserveNetworkQueue
    }

    public static func markJobValidating(at index: Int, in jobs: inout [TranscriptionJob]) {
        jobs[index].stage = .validating
        jobs[index].startedAt = Date()
        jobs[index].completedAt = nil
        jobs[index].failure = nil
        jobs[index].logLines.append("開始處理。")
    }

    public static func markOutputChangedInterruption(for id: UUID, in jobs: inout [TranscriptionJob]) {
        guard let index = jobs.firstIndex(where: { $0.id == id }) else { return }
        jobs[index].stage = .interrupted
        jobs[index].failure = JobFailure(
            stage: .writingOutput,
            userMessage: "輸出已變更或沒有正文，請核對檔案。",
            technicalDetails: "output_changed",
            recoverable: true
        )
    }

    public static func insertRetryJob(
        from oldJob: TranscriptionJob,
        after index: Int,
        in jobs: inout [TranscriptionJob]
    ) -> TranscriptionJob {
        var retry = TranscriptionJob(
            sourcePath: oldJob.sourcePath,
            snapshot: oldJob.snapshot.withGoogleAIStudioAPIKey(nil),
            sourceSlice: oldJob.sourceSlice
        )
        retry.logLines.append("工作重試。")
        jobs.insert(retry, at: min(index + 1, jobs.count))
        return retry
    }

    public static func clearDeletedRecoveryPath(_ path: String, in jobs: inout [TranscriptionJob]) {
        for index in jobs.indices where jobs[index].failure?.recoveryDirectory == path {
            if let failure = jobs[index].failure {
                jobs[index].failure = JobFailure(
                    stage: failure.stage,
                    userMessage: failure.userMessage,
                    technicalDetails: failure.technicalDetails,
                    recoverable: false,
                    recoveryDirectory: nil
                )
            }
        }
    }

    public static func reconcileRunScopeAfterJob(
        finishedID: UUID,
        parentID: UUID?,
        jobs: [TranscriptionJob],
        runScope: inout [UUID: TranscriptionJob],
        pausedRemainders: inout [UUID: [UUID: TranscriptionJob]]
    ) {
        let finished = jobs.first { $0.id == finishedID }
        if let parentID, let remainder = pausedRemainders.removeValue(forKey: parentID) {
            if finished?.stage == .completed
                || jobs.contains(where: { $0.id == parentID && $0.continuationCompleted == true })
            {
                runScope = remainder
            } else if finished?.isCloudRecoveryPaused == true {
                pausedRemainders[finishedID] = remainder
            }
        } else if finished?.isCloudRecoveryPaused == true {
            pausedRemainders[finishedID] = runScope
        }
    }

    public static func runEngineWithCooldown(
        engine: TranscriptionEngine,
        job: TranscriptionJob,
        allowMissingPrompt: Bool,
        openAI: OpenAIExecution?,
        persistCompletion: @escaping @Sendable (PipelineResult) async -> Bool,
        onUpdate: @escaping @Sendable (PipelineUpdate) -> Void
    ) async throws -> PipelineResult {
        if let notBefore = job.serviceRecovery?.serverNotBefore, notBefore > Date() {
            let activity = SleepPreventionService()
            activity.begin()
            defer { activity.end() }
            try await Task.sleep(for: .seconds(notBefore.timeIntervalSinceNow))
        }
        try Task.checkCancellation()
        return try await engine.run(
            job: job,
            offline: false,
            allowMissingPrompt: allowMissingPrompt,
            openAI: openAI,
            persistCompletion: persistCompletion,
            update: onUpdate
        )
    }

    public static func shouldWaitForGoogleCredential(
        nextJobID: UUID,
        in jobs: [TranscriptionJob],
        isCredentialLoading: Bool
    ) -> Bool {
        isCredentialLoading && jobs.first(where: { $0.id == nextJobID })?.snapshot.backendType != .openAI
    }

    public static func applyCompletedJobAndPrepareCleanup(
        id: UUID,
        result: PipelineResult,
        cancellationArrivedTooLate: Bool,
        activeOtherScope: ProtectedRecoveryScope,
        paths: ApplicationPaths,
        fileManager: FileManager,
        in jobs: inout [TranscriptionJob]
    ) -> (completedJob: TranscriptionJob, directories: [URL], snapshots: [CloudJobContinuation.AncestorCleanupSnapshot])? {
        guard let index = jobs.firstIndex(where: { $0.id == id }) else { return nil }
        applyCompletedResult(
            result,
            to: &jobs[index],
            cancellationArrivedTooLate: cancellationArrivedTooLate,
            fileManager: fileManager
        )
        let completedJob = jobs[index]
        let cleanup = CloudJobContinuation.prepareCompletedAncestorCleanup(
            for: completedJob,
            in: &jobs,
            activeOtherScope: activeOtherScope,
            paths: paths
        )
        return (completedJob, cleanup.directories, cleanup.snapshots)
    }

    public static func probeSplitDuration(
        for sourceURL: URL,
        ffprobeURL: URL
    ) async throws -> Double? {
        let metadata = try await AudioProbeService(executableURL: ffprobeURL).probe(sourceURL)
        return metadata.duration >= 2 ? metadata.duration : nil
    }
}
