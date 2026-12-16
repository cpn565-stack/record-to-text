import Foundation

/// Inputs shared across all cloud transcription backends (OpenAI, AI Studio, Vertex AI).
struct CloudPipelineRequest {
    let job: TranscriptionJob
    let startedAt: Date
    let sourceURL: URL
    let workingDirectory: URL
    let outputDirectory: URL
    let metadata: AudioMetadata
    let currentStage: PipelineStageTracker
    let silenceAnalysisCache: JobSilenceAnalysisCache
}

/// Orchestrates cloud segment planning, checkpoint resume, adaptive splitting,
/// safety-block handling, OpenCC conversion, turn-index persistence, and publication.
struct CloudSegmentCoordinator {
    let paths: ApplicationPaths
    let probeService: AudioProbeService
    let ffmpegService: FFmpegService
    let silenceDetectionService: any SilenceDetectionServicing
    let openCCService: OpenCCService
    let cloudSegmentBudgetLimit: Duration?
    let cloudNetworkEnvironment: CloudNetworkEnvironment
    let maximumASRSegmentDuration: TimeInterval
    let cloudAdaptiveMinimumChildDuration: TimeInterval
    let registerActiveNetwork: (UUID, CloudNetworkRecoveryContext?) -> Void

    private struct RunState {
        let request: CloudPipelineRequest
        let serviceDisplay: String
        let modelDisplay: String
        let verified: RecordingID
        let segmentLimit: TimeInterval
        let openAI: Bool
        let isAstraDeep: Bool
        let carryTerms: Bool
        let validationPrompt: String
        let validationTerms: [String]
        let validationContext: String
        let segmentsDirectory: URL
        let segmentManifestURL: URL
        var segmentManifest: AudioSegmentManifest
        var speakerRoster: SpeakerRoster
        var pendingDiscardedByRoot: [UUID: [CloudDiscardedModelUsage]]
        let failureHistory: CloudFailureHistoryCollector
        var budgets: [UUID: CloudSegmentBudget] = [:]
        var networkContexts: [UUID: CloudNetworkRecoveryContext] = [:]
        let resumed: Bool
    }

    private struct SegmentAttempt {
        let record: AudioSegmentRecord
        let totalSegments: Int
        let rootID: UUID
        let baseProgress: Double
        let maxProgress: Double
        let preparationStart: ContinuousClock.Instant
        var preparationSeconds: Double?
        var cloudSeconds: Double?
        let budget: CloudSegmentBudget
        let network: CloudNetworkRecoveryContext
        let diagnosticCollector: CloudDiagnosticCollector
    }

    static func cloudSegmentStart(sourceSlice: TranscriptionSourceSlice?, plannedStart: Double) -> Double {
        (sourceSlice?.startSeconds ?? 0) + plannedStart
    }

    static func isExplicitGoogleSafetyBlock(_ error: Error) -> Bool {
        CloudFailureDiagnostic.isExplicitGoogleSafetyBlock(error)
    }

    static func cloudSafetyGapMarker(for record: AudioSegmentRecord) -> String {
        CloudFailureDiagnostic.cloudSafetyGapMarker(for: record)
    }

    static func makeCloudStatusTask(
        modelDisplay: String,
        update: @escaping (PipelineUpdate) -> Void
    ) -> Task<Void, Never> {
        CloudBudgetContext.makeStatusTask(modelDisplay: modelDisplay, update: update)
    }

    func cloudSegmentLimit(for job: TranscriptionJob) -> TimeInterval {
        job.snapshot.backendType == .openAI
            ? min(maximumASRSegmentDuration, job.snapshot.openAI.segmentLimit)
            : maximumASRSegmentDuration
    }

    func run(
        request: CloudPipelineRequest,
        serviceDisplay: String,
        modelDisplay: String,
        update: @escaping (PipelineUpdate) -> Void,
        finalizeTranscript: (([String]) async -> (text: String, summaryMetadata: CloudTranscriptionMetadata?))? = nil,
        transcribe: (URL, Double, Double, String, SpeakerRoster, [Int]) async throws -> CloudTranscriptionResult
    ) async throws -> PipelineResult {
        let fileManager = FileManager.default
        let job = request.job
        let segmentLimit = cloudSegmentLimit(for: job)
        let sourceTimeOffset = Self.cloudSegmentStart(sourceSlice: job.sourceSlice, plannedStart: 0)
        let resumeCheckpoint = try CloudResumeCheckpointLoader.loadForExecution(
            job: job, metadata: request.metadata, sourceTimeOffset: sourceTimeOffset,
            segmentLimit: segmentLimit, paths: paths, update: update
        )
        let segmentPlan: AudioSegmentationPlan = if let resumeCheckpoint {
            resumeCheckpoint.plan
        } else {
            try await SilenceAwareSegmentPlanner.makeCloudSegmentPlan(
                job: job, segmentLimit: segmentLimit, metadata: request.metadata,
                silenceDetectionService: silenceDetectionService, update: update,
                silenceAnalysisCache: request.silenceAnalysisCache
            )
        }
        let segmentsDirectory = request.workingDirectory.appendingPathComponent(RecoveryScanner.segmentsDirectoryName, isDirectory: true)
        let segmentManifestURL = request.workingDirectory.appendingPathComponent(RecoveryScanner.segmentManifestFileName)
        try fileManager.createDirectory(at: segmentsDirectory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        try fileManager.setAttributes([.posixPermissions: 0o700], ofItemAtPath: segmentsDirectory.path)

        var state = try makeRunState(
            request: request, serviceDisplay: serviceDisplay, modelDisplay: modelDisplay,
            segmentLimit: segmentLimit, sourceTimeOffset: sourceTimeOffset, segmentPlan: segmentPlan,
            resumeCheckpoint: resumeCheckpoint, segmentsDirectory: segmentsDirectory, segmentManifestURL: segmentManifestURL
        )
        if let resumeCheckpoint {
            try CloudResumeCheckpointLoader.seedReusableSegments(
                from: resumeCheckpoint, into: &state.segmentManifest, speakerRoster: &state.speakerRoster,
                segmentsDirectory: segmentsDirectory, openAI: state.openAI,
                carryTerms: state.carryTerms, terms: job.snapshot.terms
            )
        }
        state.segmentManifest.pendingDiscardedByRoot = CloudBudgetContext.encodedPendingDiscarded(state.pendingDiscardedByRoot)
        try OutputPublicationStore.writeSegmentManifest(state.segmentManifest, to: segmentManifestURL)

        if segmentPlan.requiresSplitting {
            update(.log(level: "info", message: "音檔超過單段上限，將以最多 \(Int(segmentLimit / 60)) 分鐘切成 \(segmentPlan.expectedSegmentCount) 段；每段完成後會立即建立可取回的救援檢查點。"))
        }

        var zeroBasedIndex = 0
        while zeroBasedIndex < state.segmentManifest.segments.count {
            try Task.checkCancellation()
            if CloudResumeCheckpointLoader.reuseCompletedSegmentIfPresent(
                at: zeroBasedIndex, manifest: state.segmentManifest, update: update
            ) {
                zeroBasedIndex += 1
                continue
            }
            try await executeSingleSegment(at: &zeroBasedIndex, state: &state, update: update, transcribe: transcribe)
        }
        return try await finalizeAndPublish(state: state, finalizeTranscript: finalizeTranscript, update: update)
    }

    private func makeRunState(
        request: CloudPipelineRequest, serviceDisplay: String, modelDisplay: String,
        segmentLimit: TimeInterval, sourceTimeOffset: Double, segmentPlan: AudioSegmentationPlan,
        resumeCheckpoint: CloudResumeCheckpoint?, segmentsDirectory: URL, segmentManifestURL: URL
    ) throws -> RunState {
        let job = request.job
        guard let verified = job.verifiedRecording else { throw RecordingID.changed }
        let openAI = job.snapshot.backendType == .openAI
        let isAstraDeep = openAI && job.snapshot.openAI.mode == .deep
        let speakerRoster = SpeakerRoster()
        let total = segmentPlan.expectedSegmentCount
        var manifest = AudioSegmentManifest(
            schemaVersion: 3, jobID: job.id, sourceDurationSeconds: segmentPlan.sourceDurationSeconds,
            maximumSegmentDurationSeconds: segmentPlan.maximumSegmentDurationSeconds,
            expectedSegmentCount: total,
            segments: segmentPlan.segments.map { segment in
                AudioSegmentRecord(
                    segmentIndex: segment.index, segmentCount: total,
                    startSeconds: sourceTimeOffset + segment.startSeconds,
                    endSeconds: sourceTimeOffset + segment.endSeconds,
                    audioPath: segmentsDirectory.appendingPathComponent(String(format: "segment-%04d.mp3", segment.index)).path,
                    outputPath: segmentsDirectory.appendingPathComponent(segment.transcriptFileName).path,
                    splitDepth: resumeCheckpoint?.splitDepths[segment.index],
                    rootSegmentID: resumeCheckpoint?.rootSegmentIDs[segment.index] ?? UUID(),
                    turnsPath: isAstraDeep ? segmentsDirectory.appendingPathComponent(segment.turnsFileName).path : nil
                )
            },
            speakerRoster: speakerRoster
        )
        manifest.origin = CheckpointOrigin(job: job, source: verified)
        return RunState(
            request: request, serviceDisplay: serviceDisplay, modelDisplay: modelDisplay,
            verified: verified, segmentLimit: segmentLimit, openAI: openAI, isAstraDeep: isAstraDeep,
            carryTerms: isAstraDeep && job.snapshot.openAI.references?.carryTerms == true,
            validationPrompt: openAI ? job.snapshot.cloudRecordingContext : job.snapshot.prompt,
            validationTerms: job.snapshot.terms,
            validationContext: try CloudRecordingContext.referenceBlock(job.snapshot.cloudRecordingContext),
            segmentsDirectory: segmentsDirectory, segmentManifestURL: segmentManifestURL,
            segmentManifest: manifest, speakerRoster: speakerRoster,
            pendingDiscardedByRoot: resumeCheckpoint?.pendingDiscardedByRoot ?? [:],
            failureHistory: CloudFailureHistoryCollector(
                jobID: job.id, backend: job.snapshot.backendType,
                inherited: resumeCheckpoint?.failureHistory ?? job.cloudDiagnostics?.failureHistory
            ),
            resumed: resumeCheckpoint != nil
        )
    }

    private func makeSegmentAttempt(
        at zeroBasedIndex: Int,
        state: inout RunState,
        update: @escaping (PipelineUpdate) -> Void
    ) -> SegmentAttempt {
        let totalSegments = state.segmentManifest.expectedSegmentCount
        let record = state.segmentManifest.segments[zeroBasedIndex]
        let segmentIndex = record.segmentIndex
        let rootID = record.rootSegmentID ?? UUID()
        let budget: CloudSegmentBudget
        if let existing = state.budgets[rootID] {
            budget = existing
        } else {
            let limit = cloudSegmentBudgetLimit
                ?? (state.openAI ? .seconds(900) : GeminiGenerationConfig.segmentBudget(modelID: state.request.job.snapshot.requestedModelID))
            budget = CloudSegmentBudget(
                rootSegmentID: rootID, limit: limit, now: cloudNetworkEnvironment.now,
                event: { update(.log(level: "info", message: $0)) }
            )
            state.budgets[rootID] = budget
            update(.log(level: "info", message: "budget created root=\(rootID) limit=\(limit.secondsValue) resumed=\(state.resumed)；續跑重新計時。"))
        }
        budget.setSegment(index: segmentIndex, depth: record.splitDepth ?? 0)
        let network = state.networkContexts[rootID]
            ?? CloudNetworkRecoveryContext(budget: budget, environment: cloudNetworkEnvironment, waitForCleanup: false)
        state.networkContexts[rootID] = network
        let completedCount = state.segmentManifest.segments.filter { $0.completedEventCount == 1 }.count
        network.configure(segment: segmentIndex, total: totalSegments, completed: completedCount, observer: { update(.networkRecovery($0)) })
        network.service.configure(segment: segmentIndex, total: totalSegments, completed: completedCount, observer: { update(.serviceRecovery($0)) })
        let collector = CloudDiagnosticCollector(
            history: state.failureHistory, rootSegmentID: rootID, segmentIndex: segmentIndex,
            completedSegmentCount: completedCount, budget: budget, network: network
        )
        collector.setModel(state.request.job.snapshot.requestedModelID)
        return SegmentAttempt(
            record: record, totalSegments: totalSegments, rootID: rootID,
            baseProgress: 8.0 + (Double(zeroBasedIndex) / Double(totalSegments)) * 80.0,
            maxProgress: 8.0 + (Double(segmentIndex) / Double(totalSegments)) * 80.0,
            preparationStart: ContinuousClock.now, preparationSeconds: nil, cloudSeconds: nil,
            budget: budget, network: network, diagnosticCollector: collector
        )
    }

    private func executeSingleSegment(
        at zeroBasedIndex: inout Int,
        state: inout RunState,
        update: @escaping (PipelineUpdate) -> Void,
        transcribe: (URL, Double, Double, String, SpeakerRoster, [Int]) async throws -> CloudTranscriptionResult
    ) async throws {
        let job = state.request.job
        var attempt = makeSegmentAttempt(at: zeroBasedIndex, state: &state, update: update)
        let segmentIndex = attempt.record.segmentIndex
        let segmentLabel = attempt.totalSegments > 1 ? " 第 \(segmentIndex)/\(attempt.totalSegments) 段" : ""
        registerActiveNetwork(job.id, attempt.network)
        defer {
            registerActiveNetwork(job.id, nil)
            state.segmentManifest.failureHistory = state.failureHistory.snapshot()
            state.segmentManifest.networkRecovery = attempt.network.snapshot()
            state.segmentManifest.serviceRecovery = attempt.network.service.snapshot
            try? OutputPublicationStore.writeSegmentManifest(state.segmentManifest, to: state.segmentManifestURL)
        }
        do {
            try await SilenceAwareSegmentPlanner.prepareCloudSegmentAudio(
                record: attempt.record, totalSegments: attempt.totalSegments, baseProgress: attempt.baseProgress,
                job: job, sourceURL: state.request.sourceURL, metadata: state.request.metadata,
                segmentLimit: state.segmentLimit, openAI: state.openAI, serviceDisplay: state.serviceDisplay,
                segmentManifest: &state.segmentManifest, segmentManifestURL: state.segmentManifestURL,
                currentStage: state.request.currentStage, budget: attempt.budget,
                ffmpegService: ffmpegService, probeService: probeService, update: update
            )
            try Task.checkCancellation()
            state.request.currentStage.set(.transcribing)
            update(.stage(.transcribing))
            update(.progress(current: attempt.baseProgress, total: 100, unit: "waiting|\(segmentIndex)|\(attempt.totalSegments)"))
            update(.log(level: "info", message: "正在由 \(state.modelDisplay)\(segmentLabel) 忠實轉錄；\(state.serviceDisplay) 正在處理音訊，完成後會更新進度。"))
            try state.segmentManifest.mark(segmentIndex: segmentIndex, status: .transcribing)
            try OutputPublicationStore.writeSegmentManifest(state.segmentManifest, to: state.segmentManifestURL)
            attempt.preparationSeconds = attempt.preparationStart.duration(to: .now).secondsValue

            let cloudStart = ContinuousClock.now
            let result: CloudTranscriptionResult
            do {
                let recent = state.carryTerms
                    ? try AstraPriorSegment.terms(state.segmentManifest.segments, before: zeroBasedIndex, vocabulary: TermParser.merge([job.snapshot.terms]))
                    : []
                if state.carryTerms {
                    state.segmentManifest.segments[zeroBasedIndex].astraPrior = AstraPriorSegment.inputs(state.segmentManifest.segments, before: zeroBasedIndex)
                }
                let audioURL = URL(fileURLWithPath: attempt.record.audioPath)
                result = try await CloudDiagnosticContext.$current.withValue(attempt.diagnosticCollector) {
                    try await CloudNetworkContext.$current.withValue(attempt.network) {
                        try await CloudBudgetContext.$current.withValue(attempt.budget) {
                            try attempt.budget.checkRemaining(stage: "transcribe")
                            return try await transcribe(audioURL, attempt.record.startSeconds, attempt.record.endSeconds, segmentLabel, state.speakerRoster, recent)
                        }
                    }
                }
            } catch {
                attempt.cloudSeconds = cloudStart.duration(to: .now).secondsValue
                throw error
            }
            attempt.cloudSeconds = cloudStart.duration(to: .now).secondsValue
            try commitSegmentResult(result, attempt: attempt, state: &state, update: update)
            zeroBasedIndex += 1
        } catch let truncation as CloudOutputTruncatedError {
            try await splitTruncatedSegment(truncation, attempt: attempt, state: &state, update: update)
        } catch {
            if try handleSegmentError(error, attempt: attempt, state: &state, update: update) {
                zeroBasedIndex += 1
            }
        }
    }

    private func commitSegmentResult(
        _ result: CloudTranscriptionResult,
        attempt: SegmentAttempt,
        state: inout RunState,
        update: (PipelineUpdate) -> Void
    ) throws {
        let record = attempt.record
        let segmentIndex = record.segmentIndex
        let idx = segmentIndex - 1
        let transcriptURL = URL(fileURLWithPath: record.outputPath)
        try attempt.budget.checkRemaining(stage: "validate")
        let contractText = try OutputContractValidator.validate(
            text: result.text, path: transcriptURL.path,
            canonicalPrompt: state.validationPrompt, terms: state.validationTerms,
            recordingContextBlock: state.validationContext
        )
        let checked = state.openAI
            ? TranscriptTimestampResult(text: contractText, review: result.timestampReview ?? .init(disposition: .unchanged, issues: []))
            : TranscriptTimestampValidator.validate(text: contractText, startSeconds: record.startSeconds, endSeconds: record.endSeconds)
        state.segmentManifest.segments[idx].diagnostic = attempt.diagnosticCollector.snapshot(
            start: record.startSeconds, end: record.endSeconds, outcome: .completed,
            preparation: attempt.preparationSeconds, cloud: attempt.cloudSeconds, review: checked.review
        )
        if checked.review.needsReview {
            update(.warning(code: "timestamp_review", message: "第 \(segmentIndex) 段的段內時間待核對；全文保留，已改標實際音訊範圍。"))
        } else if checked.review.disposition == .boundsCorrected {
            update(.log(level: "info", message: "第 \(segmentIndex) 段的時間標記已校正至實際音訊起訖。"))
        }
        if !state.openAI {
            state.speakerRoster.observe(transcript: checked.text, segmentIndex: segmentIndex, knownTerms: state.request.job.snapshot.terms)
        }
        try attempt.budget.commit {
            try AtomicFileWriter.writeText(checked.text, to: transcriptURL)
            state.segmentManifest.segments[idx].transcriptHash = try FileIntegrity.sha256(of: transcriptURL)
            if let segmentTurns = result.astraTurns {
                guard segmentTurns.isValid(for: checked.text) else { throw OpenAIError.invalid }
                let turnsURL = state.segmentManifest.segments[idx].turnsPath.map { URL(fileURLWithPath: $0) }
                    ?? state.segmentsDirectory.appendingPathComponent(String(format: "segment-%04d.turns.json", segmentIndex))
                try OutputPublicationStore.writePrivateJSON(segmentTurns, to: turnsURL)
                state.segmentManifest.segments[idx].turnsPath = turnsURL.path
                state.segmentManifest.segments[idx].turnsHash = try FileIntegrity.sha256(of: turnsURL)
            } else {
                state.segmentManifest.segments[idx].turnsPath = nil
                state.segmentManifest.segments[idx].turnsHash = nil
            }
            let absorbed = state.pendingDiscardedByRoot.removeValue(forKey: attempt.rootID)
            state.segmentManifest.segments[idx].cloudMetadata = result.metadata.withDiscardedTruncatedEntries(absorbed)
            state.segmentManifest.pendingDiscardedByRoot = CloudBudgetContext.encodedPendingDiscarded(state.pendingDiscardedByRoot)
            state.segmentManifest.speakerRoster = state.speakerRoster
            try state.segmentManifest.mark(segmentIndex: segmentIndex, status: .completed, completedEventCount: 1)
            try OutputPublicationStore.writeSegmentManifest(state.segmentManifest, to: state.segmentManifestURL)
        }
        CloudFailureDiagnostic.emitCloudMetadataLog(result.metadata, segmentIndex: segmentIndex, segmentCount: attempt.totalSegments, update: update)
        let checkpointStatus = NSError(
            domain: "RecordToText.CloudCheckpoint", code: 0,
            userInfo: [NSLocalizedDescriptionKey: "工作仍在進行；此檔為已完成片段的自動檢查點。"]
        )
        try OutputPublicationStore.writePartialTranscript(from: state.segmentManifestURL, error: checkpointStatus, to: state.request.workingDirectory)
        update(.progress(current: attempt.maxProgress, total: 100, unit: "percent|\(segmentIndex)|\(attempt.totalSegments)"))
    }

    private func splitTruncatedSegment(
        _ truncation: CloudOutputTruncatedError,
        attempt: SegmentAttempt,
        state: inout RunState,
        update: @escaping (PipelineUpdate) -> Void
    ) async throws {
        let record = attempt.record
        let segmentIndex = record.segmentIndex
        attempt.diagnosticCollector.recordDiscardedUsage(truncation.usage)
        let truncatedModel = truncation.effectiveModelID
            ?? attempt.diagnosticCollector.currentModelID
            ?? state.request.job.snapshot.requestedModelID
        if let truncatedUsage = truncation.usage {
            state.pendingDiscardedByRoot[attempt.rootID] = CloudTranscriptionMetadata.mergedDiscardedEntries(
                state.pendingDiscardedByRoot[attempt.rootID],
                [CloudDiscardedModelUsage(modelID: truncatedModel, usage: truncatedUsage)]
            )
            state.segmentManifest.pendingDiscardedByRoot = CloudBudgetContext.encodedPendingDiscarded(state.pendingDiscardedByRoot)
        }
        do {
            try attempt.budget.checkRemaining(stage: "split")
            let partialURL = URL(fileURLWithPath: record.outputPath + ".partial.txt")
            try? AtomicFileWriter.writeText(truncation.partialText, to: partialURL)
            let boundaryOffset = try await attempt.budget.withDeadline(stage: "split") { [self, isOpenAI = state.openAI, silenceAware = state.openAI || state.request.job.snapshot.silenceAwareCloudSegmentation, cache = state.request.silenceAnalysisCache] in
                try await SilenceAwareSegmentPlanner.adaptiveCloudSplitBoundary(
                    for: record, openAI: isOpenAI, silenceAware: silenceAware,
                    minimumChildDuration: cloudAdaptiveMinimumChildDuration,
                    silenceAnalysisCache: cache, silenceDetectionService: silenceDetectionService, update: update
                )
            }
            try attempt.budget.checkRemaining(stage: "split")
            if let boundaryOffset,
               !state.openAI || (boundaryOffset >= 30 && record.durationSeconds - boundaryOffset >= 30),
               let children = SilenceAwareSegmentPlanner.adaptiveCloudChildRecords(
                   for: record, boundaryOffset: boundaryOffset, segmentsDirectory: state.segmentsDirectory
               ) {
                let diagnostic = attempt.diagnosticCollector.snapshot(
                    start: record.startSeconds, end: record.endSeconds, outcome: .split,
                    preparation: attempt.preparationSeconds, cloud: attempt.cloudSeconds
                )
                try SilenceAwareSegmentPlanner.commitAdaptiveCloudSplit(
                    record: record, boundaryOffset: boundaryOffset, children: children, openAI: state.openAI,
                    partialURL: partialURL, diagnostic: diagnostic,
                    segmentManifest: &state.segmentManifest, segmentManifestURL: state.segmentManifestURL, update: update
                )
                return
            }
            let terminalError = SilenceAwareSegmentPlanner.terminalTruncationError(
                from: truncation, record: record, truncatedModel: truncatedModel,
                minimumChildDuration: cloudAdaptiveMinimumChildDuration
            )
            recordFailureDiagnostic(terminalError, outcome: .failed, attempt: attempt, state: &state)
            try? state.segmentManifest.mark(segmentIndex: segmentIndex, status: .failed, failureMessage: terminalError.localizedDescription)
            try? OutputPublicationStore.writeSegmentManifest(state.segmentManifest, to: state.segmentManifestURL)
            try? OutputPublicationStore.writePartialTranscript(from: state.segmentManifestURL, error: terminalError, to: state.request.workingDirectory)
            if state.openAI { throw OpenAIError.size }
            throw CloudSegmentExecutionError(
                segmentIndex: segmentIndex, segmentCount: attempt.totalSegments,
                underlying: terminalError, diagnostic: CloudFailureDiagnostic.classify(terminalError, stage: .split)
            )
        } catch let error as CloudSegmentDeadlineExceeded {
            recordFailureDiagnostic(error, outcome: .deadlineExceeded, attempt: attempt, state: &state)
            state.segmentManifest.segments[segmentIndex - 1].deadlineReason = error.stage
            try? state.segmentManifest.mark(segmentIndex: segmentIndex, status: .failed, failureMessage: error.localizedDescription)
            try? OutputPublicationStore.writeSegmentManifest(state.segmentManifest, to: state.segmentManifestURL)
            update(.log(level: "warning", message: "deadline exhausted root=\(attempt.rootID) stage=\(error.stage)；停止切段。"))
            throw error
        } catch {
            recordFailureDiagnostic(error, outcome: .failed, attempt: attempt, state: &state)
            try? state.segmentManifest.mark(segmentIndex: segmentIndex, status: .failed, failureMessage: error.localizedDescription)
            throw error
        }
    }

    private func handleSegmentError(
        _ cause: Error,
        attempt: SegmentAttempt,
        state: inout RunState,
        update: (PipelineUpdate) -> Void
    ) throws -> Bool {
        let record = attempt.record
        let segmentIndex = record.segmentIndex
        if let error = cause as? CloudSegmentDeadlineExceeded {
            let terminal: Error = attempt.network.service.isRecovering
                ? attempt.network.service.exhausted(.rootDeadline) as Error
                : (attempt.network.isWaiting || attempt.network.lastFailure != nil ? attempt.network.exhausted(.rootDeadline) as Error : error)
            recordFailureDiagnostic(terminal, outcome: .deadlineExceeded, attempt: attempt, state: &state)
            state.segmentManifest.segments[segmentIndex - 1].deadlineReason = error.stage
            try? state.segmentManifest.mark(segmentIndex: segmentIndex, status: .failed, failureMessage: error.localizedDescription)
            try? OutputPublicationStore.writeSegmentManifest(state.segmentManifest, to: state.segmentManifestURL)
            update(.log(level: "warning", message: "deadline exhausted root=\(attempt.rootID) stage=\(error.stage) elapsed=\(error.elapsedSeconds) cancel requested; local completion gate closed"))
            throw terminal
        }
        if cause is CancellationError {
            recordFailureDiagnostic(CancellationError(), outcome: .cancelled, attempt: attempt, state: &state)
            try? state.segmentManifest.mark(segmentIndex: segmentIndex, status: .failed, failureMessage: "使用者取消工作。")
            try? OutputPublicationStore.writeSegmentManifest(state.segmentManifest, to: state.segmentManifestURL)
            throw CancellationError()
        }
        let error: Error
        if state.openAI, let uncertain = cause as? OpenAIResultUnknown {
            attempt.network.noteFailure(uncertain.diagnostic, generation: true)
            error = attempt.network.exhausted(.resultUnknown)
        } else {
            error = cause
        }
        let blocked = Self.isExplicitGoogleSafetyBlock(error)
        recordFailureDiagnostic(error, outcome: blocked ? .blocked : .failed, attempt: attempt, state: &state)
        if blocked {
            state.segmentManifest.segments[segmentIndex - 1].diagnostic = attempt.diagnosticCollector.snapshot(
                start: record.startSeconds, end: record.endSeconds, outcome: .blocked,
                preparation: attempt.preparationSeconds, cloud: attempt.cloudSeconds
            )
            try? state.segmentManifest.mark(segmentIndex: segmentIndex, status: .blockedBySafety, failureMessage: error.localizedDescription)
            try? OutputPublicationStore.writeSegmentManifest(state.segmentManifest, to: state.segmentManifestURL)
            update(.warning(
                code: "cloud_segment_blocked_by_safety",
                message: "第 \(segmentIndex)/\(attempt.totalSegments) 段遭 Google 內容安全政策攔截；已標記為未完成並繼續處理後續片段。"
            ))
            update(.progress(current: attempt.maxProgress, total: 100, unit: "percent|\(segmentIndex)|\(attempt.totalSegments)"))
            return true
        }
        try? state.segmentManifest.mark(segmentIndex: segmentIndex, status: .failed, failureMessage: error.localizedDescription)
        try? OutputPublicationStore.writeSegmentManifest(state.segmentManifest, to: state.segmentManifestURL)
        try? OutputPublicationStore.writePartialTranscript(from: state.segmentManifestURL, error: error, to: state.request.workingDirectory)
        if state.openAI { throw error }
        throw CloudSegmentExecutionError(
            segmentIndex: segmentIndex, segmentCount: attempt.totalSegments, underlying: error,
            diagnostic: CloudFailureDiagnostic.classify(error, stage: .init(rawValue: attempt.budget.stage) ?? .unknown)
        )
    }

    private func recordFailureDiagnostic(
        _ error: Error,
        outcome: CloudSegmentDiagnostic.Outcome,
        attempt: SegmentAttempt,
        state: inout RunState
    ) {
        let diagnostic = attempt.diagnosticCollector.failure(error, stage: .init(rawValue: attempt.budget.stage) ?? .unknown)
        state.segmentManifest.segments[attempt.record.segmentIndex - 1].diagnostic = attempt.diagnosticCollector.snapshot(
            start: attempt.record.startSeconds, end: attempt.record.endSeconds, outcome: outcome,
            preparation: attempt.preparationSeconds ?? attempt.preparationStart.duration(to: .now).secondsValue,
            cloud: attempt.cloudSeconds
        )
        state.segmentManifest.segments[attempt.record.segmentIndex - 1].diagnostic?.failure = diagnostic
    }

    private func finalizeAndPublish(
        state: RunState,
        finalizeTranscript: (([String]) async -> (text: String, summaryMetadata: CloudTranscriptionMetadata?))?,
        update: @escaping (PipelineUpdate) -> Void
    ) async throws -> PipelineResult {
        let postprocessingStart = ContinuousClock.now
        let job = state.request.job
        let mergeableSegments = try state.segmentManifest.validatedSegmentsAllowingSafetyBlocks()
        let blockedSegments = mergeableSegments.filter { $0.status == .blockedBySafety }
        let completedSegmentTexts = try mergeableSegments.map { record -> String in
            if record.status == .blockedBySafety { return Self.cloudSafetyGapMarker(for: record) }
            return try OutputContractValidator.readTranscript(
                at: URL(fileURLWithPath: record.outputPath), canonicalPrompt: state.validationPrompt,
                terms: state.validationTerms, recordingContextBlock: state.validationContext
            )
        }
        guard mergeableSegments.contains(where: { $0.status == .completed || $0.status == .completedWithGaps }),
              completedSegmentTexts.contains(where: TranscriptBody.containsSpeech)
        else { throw LocalMergeError.noSpeechContent }

        var segmentMetadata = mergeableSegments.compactMap(\.cloudMetadata)
        let (finalTranscribedText, turnIndex) = try await TranscriptMerger.mergeAndConvertCloudTranscript(
            job: job, workingDirectory: state.request.workingDirectory,
            mergeableSegments: mergeableSegments, blockedSegments: blockedSegments,
            completedSegmentTexts: completedSegmentTexts, segmentMetadata: &segmentMetadata,
            isAstraDeep: state.isAstraDeep, validationPrompt: state.validationPrompt,
            validationTerms: state.validationTerms, validationContext: state.validationContext,
            openCCService: openCCService, currentStage: state.request.currentStage,
            finalizeTranscript: finalizeTranscript, update: update
        )
        let postprocessingUnit = "postprocessing|\(mergeableSegments.count)|\(mergeableSegments.count)"
        try Task.checkCancellation()
        state.request.currentStage.set(.writingOutput)
        update(.stage(.writingOutput))
        update(.progress(current: 100, total: 100, unit: postprocessingUnit))
        let gapRecoveryDirectory = OutputPublicationStore.preserveCloudSafetyGapRecoveryIfNeeded(
            blockedSegments: blockedSegments, mergeableSegments: mergeableSegments,
            job: job, segmentManifestURL: state.segmentManifestURL, paths: paths, update: update
        )
        update(.progress(current: 100, total: 100, unit: postprocessingUnit))
        let cloudDiagnostics = CloudJobDiagnostics(
            audioDurationSeconds: state.request.metadata.duration,
            segments: (state.segmentManifest.discardedDiagnostics ?? []) + mergeableSegments.compactMap(\.diagnostic),
            postprocessingSeconds: postprocessingStart.duration(to: .now).secondsValue,
            failureHistory: state.failureHistory.snapshot()
        )
        _ = try await LocalSourceVerification.confirmUnchanged(sourceURL: job.sourceURL, expectedSHA256: state.verified.sha256)
        let evidence = TranscriptEvidence(source: state.verified, text: finalTranscribedText, job: job, duration: state.request.metadata.duration)
        try Task.checkCancellation()
        AstraTurnIndexStore(paths: paths).saveIfMatching(turnIndex, evidence: evidence, update: update)
        let blockedIndices = blockedSegments.map(\.segmentIndex)
        let finalOutputURL = try OutputPublicationStore(paths: paths).writeUniqueText(
            finalTranscribedText, sourceURL: job.sourceURL, directory: state.request.outputDirectory,
            suffix: OutputPublicationStore.outputSuffix(job.snapshot.outputFilenameSuffix, sourceSlice: job.sourceSlice),
            publicationJob: job,
            publicationResult: {
                PipelineResult(
                    outputURL: $0, rawOutputURL: nil, duration: Date().timeIntervalSince(state.request.startedAt),
                    containsSkippedAudio: !blockedSegments.isEmpty, cloudSegmentMetadata: segmentMetadata,
                    incompleteCloudSegmentIndices: blockedIndices, recoveryDirectory: gapRecoveryDirectory,
                    cloudDiagnostics: cloudDiagnostics, evidence: evidence
                )
            }
        )
        return PipelineResult(
            outputURL: finalOutputURL, rawOutputURL: nil, duration: Date().timeIntervalSince(state.request.startedAt),
            containsSkippedAudio: !blockedSegments.isEmpty, cloudSegmentMetadata: segmentMetadata,
            incompleteCloudSegmentIndices: blockedIndices, recoveryDirectory: gapRecoveryDirectory,
            cloudDiagnostics: cloudDiagnostics, evidence: evidence
        )
    }
}
