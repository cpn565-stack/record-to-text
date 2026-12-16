import Foundation

public extension TranscriptionJob {
    var cloudContinuationID: UUID? { continuationJobID ?? networkContinuationJobID }
    var isCloudRecoveryPaused: Bool {
        continuationPending == true || (stage == .interrupted && (
            (networkRecovery != nil && networkRecovery?.state != .resolved) ||
            (serviceRecovery != nil && serviceRecovery?.state != .resolved)))
    }
}

/// Read-only validation and construction shared by every manual cloud resend.
/// The App saves the parent/child relationship before allowing execution.
public enum CloudResendRouteMode: Equatable, Sendable {
    case automatic
    case preserveOriginal
    case currentSettings
}

public enum CloudJobContinuation {
    public static func make(
        from original: TranscriptionJob,
        paths: ApplicationPaths,
        preferredCloudSettings: AppSettings? = nil,
        preservedSnapshot: JobSnapshot? = nil
    ) throws -> TranscriptionJob {
        guard original.unverifiedCheckpoint != true else {
            throw CloudResumeCheckpointError.incompatibleRecovery("先從復原掃描取回部分稿。檢查點無法核對，如需從頭轉錄請另建工作。")
        }
        guard FileManager.default.fileExists(atPath: original.sourcePath) else {
            throw CloudResumeCheckpointError.incompatibleRecovery("找不到原始錄音")
        }
        let targetSnapshot: JobSnapshot
        if let preservedSnapshot, preservedSnapshot.backendType != .localQwen {
            targetSnapshot = original.snapshot.withCloudContinuationSnapshot(preservedSnapshot)
        } else if let preferredCloudSettings, preferredCloudSettings.backendType != .localQwen {
            targetSnapshot = original.snapshot.withCloudContinuationSettings(preferredCloudSettings)
        } else {
            targetSnapshot = original.snapshot.withGoogleAIStudioAPIKey(nil)
        }
        guard original.snapshot.outputContract == targetSnapshot.outputContract else {
            throw CloudResumeCheckpointError.incompatibleRecovery("服務或輸出格式不同。請明確建立新工作，將從頭轉錄並可能再次計費。")
        }
        let validationJob: TranscriptionJob = {
            var candidate = original
            candidate.snapshot = targetSnapshot
            return candidate
        }()
        var recoveryPath: String?
        let recordedCompletedSegmentCount = max(
            original.networkRecovery?.completedSegmentCount ?? 0,
            original.serviceRecovery?.completedSegmentCount ?? 0
        )
        let resolvedRecoveryURL = paths.resolveCloudRecoveryDirectory(
            jobID: original.id,
            explicitRecoveryPath: original.failure?.recoveryDirectory,
            inheritedRecoveryPath: original.resumeFromRecoveryDirectory,
            requireManifest: false
        )
        if let directoryURL = resolvedRecoveryURL {
            let path = directoryURL.path
            let manifestURL = directoryURL.appendingPathComponent(RecoveryScanner.segmentManifestFileName)
            if FileManager.default.fileExists(atPath: manifestURL.path) {
                let manifest = try JSONDecoder().decode(AudioSegmentManifest.self, from: Data(contentsOf: manifestURL))
                let completed = manifest.segments.filter { $0.status == .completed || $0.status == .completedWithGaps }
                if !completed.isEmpty {
                    let checkpoint = try CloudResumeCheckpointLoader.load(recoveryDirectory: directoryURL,
                        job: validationJob, sourceDuration: manifest.sourceDurationSeconds,
                        sourceTimeOffset: original.sourceSlice?.startSeconds ?? 0,
                        maximumSegmentDuration: manifest.maximumSegmentDurationSeconds, paths: paths,
                        allowCrossCloudBackend: true)
                    guard checkpoint.reusableSegments.count == completed.count else {
                        throw CloudResumeCheckpointError.invalidManifest("已完成片段的文字檔遺失或損壞；未自動從頭重做")
                    }
                    recoveryPath = path
                } else if recordedCompletedSegmentCount > 0 {
                    throw CloudResumeCheckpointError.invalidManifest("紀錄顯示已有完成片段，但檢查點沒有可沿用的片段；未自動從頭重做")
                }
            } else if recordedCompletedSegmentCount > 0 {
                throw CloudResumeCheckpointError.missingManifest
            }
        } else if recordedCompletedSegmentCount > 0 {
            throw CloudResumeCheckpointError.missingManifest
        }
        let normalizedTargetProject = targetSnapshot.vertexAIProjectID?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let normalizedOriginalProject = original.snapshot.vertexAIProjectID?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let switchedQuotaRoute = targetSnapshot.backendType != original.snapshot.backendType
            || targetSnapshot.requestedModelID != original.snapshot.requestedModelID
            || (targetSnapshot.backendType == .vertexAI && (
                targetSnapshot.vertexAILocation != original.snapshot.vertexAILocation
                || normalizedTargetProject != normalizedOriginalProject
            ))
        let switchedSettings = switchedQuotaRoute
            || targetSnapshot.geminiThinkingLevel != original.snapshot.geminiThinkingLevel
        var next = TranscriptionJob(sourcePath: original.sourcePath,
            snapshot: targetSnapshot, sourceSlice: original.sourceSlice,
            resumeFromRecoveryDirectory: recoveryPath)
        next.continuationParentJobID = original.id
        next.checkpointOwnerID = recoveryPath.flatMap { UUID(uuidString: URL(fileURLWithPath: $0).lastPathComponent) }
        next.cloudDiagnostics = original.cloudDiagnostics
        if !switchedQuotaRoute, let notBefore = original.serviceRecovery?.serverNotBefore, notBefore > Date() {
            var waiting = original.serviceRecovery!
            waiting.state = .coolingDown; waiting.stopReason = nil
            waiting.nextRetryAt = notBefore
            next.serviceRecovery = waiting
        }
        if switchedSettings {
            let thinkingSuffix: String = {
                guard targetSnapshot.backendType != .localQwen,
                      !GeminiGenerationConfig.supportedThinkingLevels(modelID: targetSnapshot.requestedModelID).isEmpty
                else {
                    return ""
                }
                let resolved = GeminiGenerationConfig.resolvedThinkingLevel(
                    targetSnapshot.geminiThinkingLevel,
                    modelID: targetSnapshot.requestedModelID
                )
                return " · 思考：\(resolved.shortDisplayName)"
            }()
            if preservedSnapshot != nil {
                next.logLines.append(
                    recoveryPath == nil
                        ? "改回原工作雲端設定（\(targetSnapshot.engineDisplayName)\(thinkingSuffix)）重新送出。"
                        : "改回原工作雲端設定（\(targetSnapshot.engineDisplayName)\(thinkingSuffix)）續跑未完成片段；已完成片段會驗證並沿用。"
                )
            } else {
                next.logLines.append(
                    recoveryPath == nil
                        ? "改用目前所選雲端設定（\(targetSnapshot.engineDisplayName)\(thinkingSuffix)）重新送出。"
                        : "改用目前所選雲端設定（\(targetSnapshot.engineDisplayName)\(thinkingSuffix)）續跑未完成片段；已完成片段會驗證並沿用。"
                )
            }
        } else {
            next.logLines.append(recoveryPath == nil ? "使用原工作設定重新送出。" : "重送未完成片段；已完成片段會驗證並沿用。")
        }
        if original.networkRecovery?.resultUnknown == true || original.serviceRecovery?.resultUnknown == true {
            next.logLines.append("先前請求結果未知，重送未完成片段可能再次計費。")
        }
        return next
    }

    public static func matchesContinuation(
        _ child: TranscriptionJob,
        of parent: TranscriptionJob
    ) -> Bool {
        parent.id != child.id && child.continuationParentJobID == parent.id
            && parent.cloudContinuationID == child.id && parent.stage.isTerminal
            && parent.sourcePath == child.sourcePath && parent.sourceSlice == child.sourceSlice
            && (parent.snapshot.backendType == .localQwen) == (child.snapshot.backendType == .localQwen)
    }

    public static func eligibleForStart(
        _ job: TranscriptionJob,
        in jobs: [TranscriptionJob],
        paths: ApplicationPaths,
        fileManager: FileManager = .default
    ) -> Bool {
        guard job.continuationParentJobID != nil || job.resumeFromRecoveryDirectory != nil else { return true }
        guard let parent = jobs.first(where: { $0.id == job.continuationParentJobID }),
              matchesContinuation(job, of: parent) else { return false }
        if job.snapshot.backendType != .localQwen { return true }
        guard parent.snapshot == job.snapshot,
              parent.failure?.recoveryDirectory == job.resumeFromRecoveryDirectory,
              let directory = paths.managedTempRecoveryDirectory(at: job.resumeFromRecoveryDirectory)
        else { return false }
        return LocalCheckpointValidator.containsUsableCheckpointV2(in: directory, fileManager: fileManager)
    }

    public static func cloudResendStatus(
        for requestedID: UUID,
        in jobs: [TranscriptionJob],
        inFlight: Set<UUID>
    ) -> String? {
        var id = requestedID
        var visited = Set<UUID>()
        while let parent = jobs.first(where: { $0.id == id }), visited.insert(id).inserted {
            if parent.continuationCompleted == true { return "重送已完成" }
            if inFlight.contains(id) { return "正在保存重送…" }
            guard let childID = parent.cloudContinuationID else { return nil }
            guard let child = jobs.first(where: { $0.id == childID }) else { return "續作紀錄已移除，請先確認輸出" }
            if child.stage == .queued && parent.continuationPending == true { return nil }
            if child.stage == .queued { return "已排入重送" }
            if !child.stage.isTerminal { return "正在重送" }
            if child.stage == .completed && !child.hasPendingGapRecovery { return "重送已完成" }
            id = childID
        }
        return nil
    }

    public static func localResumeStatus(
        for requestedID: UUID,
        in jobs: [TranscriptionJob]
    ) -> String? {
        var id = requestedID
        var visited = Set<UUID>()
        while let parent = jobs.first(where: { $0.id == id }), visited.insert(id).inserted {
            if parent.continuationCompleted == true { return "續跑已完成" }
            guard let childID = parent.continuationJobID else { return nil }
            guard let child = jobs.first(where: { $0.id == childID }) else { return nil }
            if child.stage == .queued { return "已排入續跑" }
            if !child.stage.isTerminal { return "正在續跑…" }
            if child.stage == .completed && child.resolvedOutputCompleteness == .complete {
                return "續跑已完成"
            }
            id = childID
        }
        return nil
    }

    public enum CloudResendTarget: Equatable {
        case target(UUID)
        case stopSilently
        case corruptedChain
    }

    public static func resolveCloudResendTarget(
        from requestedID: UUID,
        in jobs: [TranscriptionJob]
    ) -> CloudResendTarget {
        var id = requestedID
        var visited = Set<UUID>()
        while let parent = jobs.first(where: { $0.id == id }),
              let childID = parent.cloudContinuationID,
              let child = jobs.first(where: { $0.id == childID })
        {
            guard visited.insert(id).inserted, matchesContinuation(child, of: parent) else {
                return .corruptedChain
            }
            if child.stage == .queued && parent.continuationPending == true { break }
            if !child.stage.isTerminal || (child.stage == .completed && !child.hasPendingGapRecovery) {
                return .stopSilently
            }
            id = childID
        }
        return .target(id)
    }

    public static func resolveLocalResumeTarget(
        from requestedID: UUID,
        in jobs: [TranscriptionJob]
    ) -> UUID? {
        var id = requestedID
        var visited = Set<UUID>()
        while let parent = jobs.first(where: { $0.id == id }),
              let childID = parent.continuationJobID,
              let child = jobs.first(where: { $0.id == childID })
        {
            guard visited.insert(id).inserted, matchesContinuation(child, of: parent) else { return nil }
            if !child.stage.isTerminal
                || (child.stage == .completed && child.resolvedOutputCompleteness == .complete)
            {
                return nil
            }
            id = childID
        }
        return id
    }

    public static func resolveResendRoute(
        routeMode: CloudResendRouteMode,
        requestedJob: TranscriptionJob?,
        original: TranscriptionJob,
        settings: AppSettings,
        explicitCloudChanged: Bool
    ) -> (preferred: AppSettings?, preserved: JobSnapshot?) {
        switch routeMode {
        case .preserveOriginal:
            let preserved = (requestedJob?.id != original.id && requestedJob?.snapshot.backendType != .localQwen)
                ? requestedJob?.snapshot : nil
            return (nil, preserved)
        case .currentSettings:
            return (settings.backendType != .localQwen ? settings : nil, nil)
        case .automatic:
            let preferred = (settings.backendType.google && original.snapshot.backendType.google
                && (explicitCloudChanged || settings.backendType != original.snapshot.backendType))
                ? settings : nil
            return (preferred, nil)
        }
    }

    public static func canResumeLocalQwenJob(
        _ job: TranscriptionJob,
        fileManager: FileManager = .default
    ) -> Bool {
        guard job.snapshot.backendType == .localQwen,
              job.stage == .failed || job.stage == .cancelled || job.stage == .interrupted,
              let recoveryDirectory = job.failure?.recoveryDirectory
        else { return false }
        return LocalCheckpointValidator.containsUsableCheckpointV2(
            in: URL(fileURLWithPath: recoveryDirectory, isDirectory: true),
            fileManager: fileManager
        )
    }

    public static func applyOrInsertContinuation(
        _ recomputed: TranscriptionJob,
        for original: TranscriptionJob,
        in jobs: inout [TranscriptionJob]
    ) -> TranscriptionJob? {
        guard let index = jobs.firstIndex(of: original) else { return nil }
        let continuation: TranscriptionJob
        if let existing = original.cloudContinuationID,
           let queuedIndex = jobs.firstIndex(where: { $0.id == existing && $0.stage == .queued })
        {
            var updatedQueued = jobs[queuedIndex]
            guard matchesContinuation(updatedQueued, of: original) else { return nil }
            updatedQueued.snapshot = recomputed.snapshot
            updatedQueued.checkpointOwnerID = recomputed.checkpointOwnerID
            updatedQueued.serviceRecovery = recomputed.serviceRecovery
            updatedQueued.resumeFromRecoveryDirectory = recomputed.resumeFromRecoveryDirectory
            updatedQueued.logLines = recomputed.logLines
            jobs[queuedIndex] = updatedQueued
            continuation = updatedQueued
        } else {
            continuation = recomputed
        }
        jobs[index].continuationJobID = continuation.id
        jobs[index].continuationCompleted = false
        if original.networkRecovery != nil { jobs[index].networkContinuationJobID = continuation.id }
        jobs[index].continuationPending = true
        if !jobs.contains(where: { $0.id == continuation.id }) {
            jobs.insert(continuation, at: jobs.firstIndex(where: { $0.stage == .queued }) ?? jobs.count)
        }
        return continuation
    }

    public struct AncestorCleanupSnapshot {
        public let id: UUID
        public let previousFailure: JobFailure?
        public let previousCompleted: Bool?
    }

    public static func prepareCompletedAncestorCleanup(
        for completedJob: TranscriptionJob,
        in jobs: inout [TranscriptionJob],
        activeOtherScope: ProtectedRecoveryScope,
        paths: ApplicationPaths
    ) -> (directories: [URL], snapshots: [AncestorCleanupSnapshot]) {
        guard completedJob.resolvedOutputCompleteness == .complete else { return ([], []) }
        var directories: [URL] = []
        var snapshots: [AncestorCleanupSnapshot] = []
        var seenCleanupPaths = Set<String>()

        func scheduleIfSafe(_ candidate: URL?) {
            guard let candidate else { return }
            let normalized = candidate.standardizedFileURL.path
            let resolved = candidate.standardizedFileURL.resolvingSymlinksInPath().path
            guard !activeOtherScope.standardizedPaths.contains(normalized),
                  !activeOtherScope.standardizedPaths.contains(resolved),
                  seenCleanupPaths.insert(resolved).inserted
            else { return }
            directories.append(candidate)
        }

        scheduleIfSafe(paths.managedTempRecoveryDirectory(at: completedJob.resumeFromRecoveryDirectory))
        var childID = completedJob.id
        var visited = Set<UUID>()
        while let parent = jobs.firstIndex(where: {
            $0.cloudContinuationID == childID || $0.continuationJobID == childID
        }), visited.insert(jobs[parent].id).inserted {
            let parentID = jobs[parent].id
            let previousFailure = jobs[parent].failure
            let previousCompleted = jobs[parent].continuationCompleted
            snapshots.append(AncestorCleanupSnapshot(
                id: parentID,
                previousFailure: previousFailure,
                previousCompleted: previousCompleted
            ))
            jobs[parent].continuationCompleted = true
            scheduleIfSafe(paths.managedTempRecoveryDirectory(at: previousFailure?.recoveryDirectory))
            scheduleIfSafe(paths.managedTempRecoveryDirectory(
                at: paths.tempRecovery.appendingPathComponent(parentID.uuidString, isDirectory: true).path
            ))
            if let failure = previousFailure,
               failure.recoveryDirectory != nil || failure.partialTranscriptPath != nil
            {
                jobs[parent].failure = JobFailure(
                    stage: failure.stage,
                    userMessage: failure.userMessage,
                    technicalDetails: failure.technicalDetails,
                    recoverable: false,
                    recoveryDirectory: nil,
                    partialTranscriptPath: nil
                )
            }
            childID = parentID
        }
        return (directories, snapshots)
    }

    public static func rollbackAncestorCleanup(
        _ snapshots: [AncestorCleanupSnapshot],
        in jobs: inout [TranscriptionJob]
    ) {
        for snapshot in snapshots {
            if let parentIndex = jobs.firstIndex(where: { $0.id == snapshot.id }) {
                jobs[parentIndex].failure = snapshot.previousFailure
                jobs[parentIndex].continuationCompleted = snapshot.previousCompleted
            }
        }
    }

    public static func markParentContinuationResolved(
        parentID: UUID,
        in jobs: inout [TranscriptionJob]
    ) {
        guard let parent = jobs.firstIndex(where: { $0.id == parentID }) else { return }
        jobs[parent].continuationPending = false
        jobs[parent].networkRecovery?.state = .resolved
        jobs[parent].serviceRecovery?.state = .resolved
    }

    public static func insertLocalQwenResume(
        from oldJob: TranscriptionJob,
        at index: Int,
        recoveryDirectory: String,
        in jobs: inout [TranscriptionJob]
    ) -> TranscriptionJob {
        var resumed = TranscriptionJob(
            sourcePath: oldJob.sourcePath,
            snapshot: oldJob.snapshot.withGoogleAIStudioAPIKey(nil),
            sourceSlice: oldJob.sourceSlice,
            resumeFromRecoveryDirectory: recoveryDirectory
        )
        resumed.continuationParentJobID = oldJob.id
        resumed.logLines.append("從本機 Qwen chunk checkpoint 續跑；相容的已完成 chunk 不會重新推論。")
        jobs[index].continuationJobID = resumed.id
        jobs[index].continuationCompleted = false
        jobs.insert(resumed, at: min(index + 1, jobs.count))
        return resumed
    }

    public enum CloudResendPlan {
        case stopSilently
        case alert(title: String, message: String)
        case retryWithCurrentSettings(UUID)
        case ready(
            original: TranscriptionJob,
            preferred: AppSettings?,
            preserved: JobSnapshot?,
            requiresAsyncProbe: Bool
        )
    }

    public static func planCloudResend(
        requestedID: UUID,
        routeMode: CloudResendRouteMode,
        jobs: [TranscriptionJob],
        inFlight: Set<UUID>,
        settings: AppSettings,
        explicitCloudChanged: Bool,
        paths: ApplicationPaths
    ) -> CloudResendPlan {
        guard cloudResendStatus(for: requestedID, in: jobs, inFlight: inFlight) == nil else {
            return .stopSilently
        }
        let requestedJob = jobs.first(where: { $0.id == requestedID })
        let id: UUID
        switch resolveCloudResendTarget(from: requestedID, in: jobs) {
        case let .target(resolved): id = resolved
        case .stopSilently: return .stopSilently
        case .corruptedChain:
            return .alert(title: "已停止重送", message: "工作關係、錄音或切片無法核對，請先確認原工作。")
        }
        guard !inFlight.contains(id),
              let original = jobs.first(where: { $0.id == id }),
              original.snapshot.backendType != .localQwen,
              original.stage.isTerminal
        else { return .stopSilently }

        let (preferred, preserved) = resolveResendRoute(
            routeMode: routeMode,
            requestedJob: requestedJob,
            original: original,
            settings: settings,
            explicitCloudChanged: explicitCloudChanged
        )
        if let preferred,
           original.snapshot.outputContract != original.snapshot.withEngineSettings(preferred).outputContract
        {
            return .retryWithCurrentSettings(id)
        }
        let requiresAsyncProbe = paths.resolveCloudRecoveryDirectory(
            jobID: id,
            explicitRecoveryPath: original.failure?.recoveryDirectory,
            inheritedRecoveryPath: original.resumeFromRecoveryDirectory,
            requireManifest: true
        ) != nil
        return .ready(
            original: original,
            preferred: preferred,
            preserved: preserved,
            requiresAsyncProbe: requiresAsyncProbe
        )
    }

    public enum LocalResumePlan {
        case stopSilently
        case alert(title: String, message: String)
        case ready(index: Int, job: TranscriptionJob, recoveryDirectory: String)
    }

    public static func planLocalQwenResume(
        requestedID: UUID,
        jobs: [TranscriptionJob],
        continuationInFlight: Set<UUID>,
        fileManager: FileManager = .default
    ) -> LocalResumePlan {
        guard localResumeStatus(for: requestedID, in: jobs) == nil,
              let id = resolveLocalResumeTarget(from: requestedID, in: jobs),
              let index = jobs.firstIndex(where: { $0.id == id })
        else { return .stopSilently }
        let oldJob = jobs[index]
        guard !RecoveryProtectionPolicy.isRecoveryDirectoryInUse(
            for: oldJob,
            in: jobs,
            continuationInFlight: continuationInFlight
        ) else { return .stopSilently }
        guard canResumeLocalQwenJob(oldJob, fileManager: fileManager),
              let recoveryDirectory = oldJob.failure?.recoveryDirectory
        else {
            return .alert(
                title: "沒有可續跑的 Qwen chunk",
                message: "這筆工作沒有通過基本檢查的本機 chunk checkpoint。"
            )
        }
        guard fileManager.fileExists(atPath: oldJob.sourcePath) else {
            return .alert(
                title: "來源錄音不存在",
                message: "找不到原始錄音，無法重建尚未完成的音訊片段。"
            )
        }
        return .ready(index: index, job: oldJob, recoveryDirectory: recoveryDirectory)
    }

    public static func isPendingContinuationValid(
        parentID: UUID,
        child: TranscriptionJob,
        isCloud: Bool,
        in jobs: [TranscriptionJob]
    ) -> Bool {
        guard jobs.contains(child) else { return false }
        if isCloud {
            return jobs.contains(where: { $0.id == parentID && matchesContinuation(child, of: $0) })
        }
        return jobs.contains(where: { $0.id == parentID && $0.continuationJobID == child.id })
    }
}
