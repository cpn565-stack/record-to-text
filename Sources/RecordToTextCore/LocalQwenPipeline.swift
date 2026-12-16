import Foundation

/// Coordinates the local Qwen ASR execution pipeline (snapshot, normalize,
/// segmentation, v2 checkpoint freeze, inference, OpenCC conversion, publication).
struct LocalQwenPipeline {
    struct RunContext {
        let job: TranscriptionJob
        let offline: Bool
        let allowMissingPrompt: Bool
        let startedAt: Date
        let sourceURL: URL
        let workingDirectory: URL
        let recoveryDirectory: URL
        let localRecoveryDirectory: URL
        let outputDirectory: URL
        let metadata: AudioMetadata
        let frozenLocalManifest: LocalCheckpointManifest?
        let initialSegmentPlan: AudioSegmentationPlan
        let currentStage: PipelineStageTracker

        var localChunkCheckpointDirectory: URL { LocalChunkCheckpoint.directory(in: localRecoveryDirectory) }
        var normalizedAudioURL: URL { workingDirectory.appendingPathComponent("normalized.wav") }
        var rawTranscriptURL: URL { workingDirectory.appendingPathComponent("raw.txt") }
        var convertedTranscriptURL: URL { workingDirectory.appendingPathComponent("traditional.txt") }
        var requestURL: URL { workingDirectory.appendingPathComponent("request.json") }
        var segmentsDirectory: URL { workingDirectory.appendingPathComponent("segments", isDirectory: true) }
        var segmentManifestURL: URL { workingDirectory.appendingPathComponent("segment-manifest.json") }
    }

    struct Outcome {
        let result: PipelineResult
        let shouldKeepWorkingDirectory: Bool
        let cleanupWarningEmitted: Bool
    }

    let runtime: ResolvedRuntime
    let paths: ApplicationPaths
    let probeService: AudioProbeService
    let ffmpegService: FFmpegService
    let silenceDetectionService: any SilenceDetectionServicing
    let openCCService: OpenCCService
    let backend: HelperASRBackend
    let maximumASRSegmentDuration: TimeInterval

    func localSilenceThresholds() -> LocalSilenceThresholds {
        LocalSilenceValidation.thresholds(
            maximumRootSeconds: maximumASRSegmentDuration,
            silenceDetectionService: silenceDetectionService
        )
    }

    func run(
        context: RunContext,
        persistCompletion: ((PipelineResult) async -> Bool)?,
        update: @escaping (PipelineUpdate) -> Void
    ) async throws -> Outcome {
        let fileManager = FileManager.default
        if context.job.resumeFromRecoveryDirectory != nil,
           context.localRecoveryDirectory != context.recoveryDirectory {
            update(.log(level: "info", message: "本機 Qwen 將驗證既有內部 chunk checkpoints；相容的已完成音訊不會重新推論。"))
        }
        let snapshotReservation = (try? fileManager.attributesOfItem(atPath: context.sourceURL.path)[.size] as? Int64) ?? 0
        try probeService.validateDiskSpace(
            for: context.metadata, temporaryDirectory: context.workingDirectory, outputDirectory: context.outputDirectory,
            pcmWorkingCopies: context.initialSegmentPlan.requiresSplitting ? 2 : 1, extraTemporaryBytes: snapshotReservation
        )
        let localPreparation = try await LocalSourceVerification.prepareLocalCheckpointV2(
            job: context.job, offline: context.offline, sourceURL: context.sourceURL,
            workingDirectory: context.workingDirectory, runtime: runtime, paths: paths,
            ffmpegService: ffmpegService, backend: backend, update: update
        )
        let (segmentPlan, normalizedMeasurement, localSilenceScan) = try await decodeAndMeasureAudio(
            context: context, localPreparation: localPreparation, update: update
        )
        let (initialManifest, rootSources, rootMeasurementSeconds) = try await extractRootSegments(
            context: context, segmentPlan: segmentPlan, localPreparation: localPreparation,
            normalizedMeasurement: normalizedMeasurement, update: update
        )
        _ = try LocalChunkCheckpoint.createSecureDirectory(in: context.localRecoveryDirectory, fileManager: fileManager)
        let v2Plan = try freezePlanIfPrepared(
            context: context, localPreparation: localPreparation, normalizedMeasurement: normalizedMeasurement,
            rootSources: rootSources, rootMeasurementSeconds: rootMeasurementSeconds,
            localSilenceScan: localSilenceScan, update: update
        )
        let (segmentTexts, completedManifest) = try await transcribeAllSegments(
            context: context, segmentPlan: segmentPlan, segmentManifest: initialManifest, v2Plan: v2Plan, update: update
        )
        return try await convertAndPublish(
            context: context, localPreparation: localPreparation, v2Plan: v2Plan,
            segmentManifest: completedManifest, segmentTexts: segmentTexts,
            persistCompletion: persistCompletion, update: update
        )
    }

    private func decodeAndMeasureAudio(
        context: RunContext,
        localPreparation: LocalV2Preparation?,
        update: @escaping (PipelineUpdate) -> Void
    ) async throws -> (AudioSegmentationPlan, LocalRootMeasurement?, LocalSilenceScan?) {
        try Task.checkCancellation()
        context.currentStage.set(.convertingAudio)
        update(.stage(.convertingAudio))
        let decodeSourceURL = localPreparation?.snapshotURL ?? context.sourceURL
        if let sourceSlice = context.job.sourceSlice {
            try await ffmpegService.extractSegment(
                sourceURL: decodeSourceURL, destinationURL: context.normalizedAudioURL,
                startSeconds: sourceSlice.startSeconds, durationSeconds: sourceSlice.durationSeconds
            )
            update(.progress(current: 5, total: 100, unit: "percent"))
        } else {
            try await ffmpegService.normalize(
                sourceURL: decodeSourceURL, destinationURL: context.normalizedAudioURL, duration: context.metadata.duration
            ) { current, total in
                let fraction = total > 0 ? min(max(current / total, 0), 1) : 0
                update(.progress(current: fraction * 5, total: 100, unit: "percent"))
            }
        }
        guard let localPreparation else { return (context.initialSegmentPlan, nil, nil) }
        let measurement = try await LocalRootMeasurer.measure(
            wavURL: context.normalizedAudioURL, expectedSeconds: context.metadata.duration
        )
        guard context.frozenLocalManifest == nil else { return (context.initialSegmentPlan, measurement, nil) }
        if let scan = try await LocalSilenceValidation.planLocalSilenceBoundaries(
            job: context.job, preparation: localPreparation, measurement: measurement,
            normalizedAudioURL: context.normalizedAudioURL, maximumSegmentDuration: maximumASRSegmentDuration,
            silenceDetectionService: silenceDetectionService, update: update
        ) {
            return (scan.outerPlan, measurement, scan)
        }
        if abs(measurement.seconds - context.metadata.duration) > 0.001 {
            let rebuilt = try AudioSegmentPlanner.makePlan(
                sourceDuration: measurement.seconds, maximumSegmentDuration: maximumASRSegmentDuration
            )
            update(.log(level: "info", message: String(
                format: "以實際解碼 sample 數重算分段計畫：%.3f 秒（容器估計 %.3f 秒），共 %d 段。",
                measurement.seconds, context.metadata.duration, rebuilt.expectedSegmentCount
            )))
            return (rebuilt, measurement, nil)
        }
        return (context.initialSegmentPlan, measurement, nil)
    }

    private func extractRootSegments(
        context: RunContext,
        segmentPlan: AudioSegmentationPlan,
        localPreparation: LocalV2Preparation?,
        normalizedMeasurement: LocalRootMeasurement?,
        update: @escaping (PipelineUpdate) -> Void
    ) async throws -> (AudioSegmentManifest, [LocalRootSource], TimeInterval) {
        let fileManager = FileManager.default
        if segmentPlan.requiresSplitting {
            try fileManager.createDirectory(
                at: context.segmentsDirectory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700]
            )
            try fileManager.setAttributes([.posixPermissions: 0o700], ofItemAtPath: context.segmentsDirectory.path)
        }
        var segmentManifest = AudioSegmentManifest(
            jobID: context.job.id,
            sourceDurationSeconds: segmentPlan.sourceDurationSeconds,
            maximumSegmentDurationSeconds: segmentPlan.maximumSegmentDurationSeconds,
            expectedSegmentCount: segmentPlan.expectedSegmentCount,
            segments: segmentPlan.segments.map { segment in
                let audioURL = segmentPlan.requiresSplitting
                    ? context.segmentsDirectory.appendingPathComponent(segment.audioFileName) : context.normalizedAudioURL
                let outputURL = segmentPlan.requiresSplitting
                    ? context.segmentsDirectory.appendingPathComponent(segment.transcriptFileName) : context.rawTranscriptURL
                return AudioSegmentRecord(
                    segmentIndex: segment.index, segmentCount: segmentPlan.expectedSegmentCount,
                    startSeconds: segment.startSeconds, endSeconds: segment.endSeconds,
                    audioPath: audioURL.path, outputPath: outputURL.path
                )
            }
        )
        try OutputPublicationStore.writeSegmentManifest(segmentManifest, to: context.segmentManifestURL)

        var rootSources: [LocalRootSource] = []
        var rootMeasurementSeconds: TimeInterval = 0
        if segmentPlan.requiresSplitting {
            update(.log(level: "info", message: "音檔超過 20 分鐘，將切成 \(segmentPlan.expectedSegmentCount) 段後逐段轉錄。"))
            for segment in segmentPlan.segments {
                let (source, elapsed) = try await extractSingleRootSegment(
                    segment: segment, segmentCount: segmentPlan.expectedSegmentCount, context: context,
                    localPreparation: localPreparation, segmentManifest: &segmentManifest, update: update
                )
                rootMeasurementSeconds += elapsed
                if let source { rootSources.append(source) }
            }
        } else {
            if let normalizedMeasurement {
                rootSources.append(LocalRootSource(
                    order: 0, audioURL: context.normalizedAudioURL,
                    sampleCount: normalizedMeasurement.sampleCount, pcmSHA256: normalizedMeasurement.pcmSHA256
                ))
            }
            try segmentManifest.mark(segmentIndex: 1, status: .prepared)
            try OutputPublicationStore.writeSegmentManifest(segmentManifest, to: context.segmentManifestURL)
        }
        return (segmentManifest, rootSources, rootMeasurementSeconds)
    }

    private func extractSingleRootSegment(
        segment: PlannedAudioSegment,
        segmentCount: Int,
        context: RunContext,
        localPreparation: LocalV2Preparation?,
        segmentManifest: inout AudioSegmentManifest,
        update: @escaping (PipelineUpdate) -> Void
    ) async throws -> (LocalRootSource?, TimeInterval) {
        try Task.checkCancellation()
        let record = segmentManifest.segments[segment.index - 1]
        do {
            update(HelperLivenessMonitor.overallProgress(
                segmentIndex: segment.index, segmentCount: segmentCount, withinSegment: 0, requiresSplitting: true
            ))
            update(.log(level: "info", message: "正在準備第 \(segment.index)／\(segmentCount) 段音訊。"))
            let segmentAudioURL = URL(fileURLWithPath: record.audioPath)
            try await ffmpegService.extractSegment(
                sourceURL: context.normalizedAudioURL, destinationURL: segmentAudioURL,
                startSeconds: segment.startSeconds, durationSeconds: segment.durationSeconds
            )
            let preparedDuration: Double
            var rootSource: LocalRootSource?
            var elapsed: TimeInterval = 0
            if localPreparation != nil {
                let measureStarted = Date()
                let measurement = try await LocalRootMeasurer.measure(wavURL: segmentAudioURL, expectedSeconds: segment.durationSeconds)
                elapsed = Date().timeIntervalSince(measureStarted)
                preparedDuration = measurement.seconds
                rootSource = LocalRootSource(
                    order: segment.index - 1, audioURL: segmentAudioURL,
                    sampleCount: measurement.sampleCount, pcmSHA256: measurement.pcmSHA256
                )
            } else {
                preparedDuration = try await probeService.probe(segmentAudioURL).duration
            }
            if preparedDuration > maximumASRSegmentDuration + 0.01 {
                throw AudioSegmentationError.segmentOutputTooLong(
                    index: segment.index, duration: preparedDuration, maximum: maximumASRSegmentDuration
                )
            }
            try segmentManifest.mark(segmentIndex: segment.index, status: .prepared)
            try OutputPublicationStore.writeSegmentManifest(segmentManifest, to: context.segmentManifestURL)
            return (rootSource, elapsed)
        } catch {
            try? segmentManifest.mark(segmentIndex: segment.index, status: .failed, failureMessage: error.localizedDescription)
            try? OutputPublicationStore.writeSegmentManifest(segmentManifest, to: context.segmentManifestURL)
            throw error
        }
    }

    private func freezePlanIfPrepared(
        context: RunContext,
        localPreparation: LocalV2Preparation?,
        normalizedMeasurement: LocalRootMeasurement?,
        rootSources: [LocalRootSource],
        rootMeasurementSeconds: TimeInterval,
        localSilenceScan: LocalSilenceScan?,
        update: (PipelineUpdate) -> Void
    ) throws -> LocalV2Plan? {
        guard let localPreparation, let normalizedMeasurement else { return nil }
        update(.log(level: "info", message: String(
            format: "§9.10 量測：root PCM hash 合計 %.2f 秒（%d 個 root）。", rootMeasurementSeconds, rootSources.count
        )))
        return try LocalSourceVerification.freezeLocalCheckpointV2(
            preparation: localPreparation, job: context.job, allowMissingPrompt: context.allowMissingPrompt,
            recoveryDirectory: context.localRecoveryDirectory,
            workStartSample: try LocalAudioCoordinates.quantize(seconds: context.job.sourceSlice?.startSeconds ?? 0),
            normalizedSampleCount: normalizedMeasurement.sampleCount, normalizedPCMSHA256: normalizedMeasurement.pcmSHA256,
            rootSources: rootSources, silenceScan: localSilenceScan, thresholds: localSilenceThresholds(),
            outputLocatorHint: context.outputDirectory.path, createdAt: context.startedAt, update: update
        )
    }

    private func transcribeAllSegments(
        context: RunContext,
        segmentPlan: AudioSegmentationPlan,
        segmentManifest initialManifest: AudioSegmentManifest,
        v2Plan: LocalV2Plan?,
        update: @escaping (PipelineUpdate) -> Void
    ) async throws -> ([Int: String], AudioSegmentManifest) {
        var segmentManifest = initialManifest
        var segmentTexts: [Int: String] = [:]
        for segment in segmentPlan.segments {
            segmentTexts[segment.index] = try await transcribeSingleSegment(
                segment: segment, segmentPlan: segmentPlan, context: context,
                v2Plan: v2Plan, segmentManifest: &segmentManifest, update: update
            )
        }
        return (segmentTexts, segmentManifest)
    }

    private func buildASRRequest(
        segment: PlannedAudioSegment,
        record: AudioSegmentRecord,
        segmentCount: Int,
        context: RunContext,
        v2Plan: LocalV2Plan?
    ) -> ASRRequest {
        ASRRequest(
            jobID: String(format: "%@-segment-%04d-of-%04d", context.job.id.uuidString, segment.index, segmentCount),
            audioPath: record.audioPath, outputPath: record.outputPath,
            modelID: context.job.snapshot.modelID, modelRevision: context.job.snapshot.modelRevision,
            language: context.job.snapshot.language, prompt: context.job.snapshot.prompt,
            terms: context.job.snapshot.terms, modelCacheDirectory: paths.models.path,
            offline: context.offline, allowMissingPrompt: context.allowMissingPrompt,
            segmentIndex: segment.index, segmentCount: segmentCount,
            chunkCheckpointDirectory: context.localChunkCheckpointDirectory.path,
            timeOffsetSeconds: (context.job.sourceSlice?.startSeconds ?? 0) + segment.startSeconds,
            checkpointV2: v2Plan.map { LocalTranscriptMerger.checkpointV2Block(plan: $0, rootOrder: segment.index - 1) }
        )
    }

    private func transcribeSingleSegment(
        segment: PlannedAudioSegment,
        segmentPlan: AudioSegmentationPlan,
        context: RunContext,
        v2Plan: LocalV2Plan?,
        segmentManifest: inout AudioSegmentManifest,
        update: @escaping (PipelineUpdate) -> Void
    ) async throws -> String {
        try Task.checkCancellation()
        let record = segmentManifest.segments[segment.index - 1]
        let perSegmentRequestURL = segmentPlan.requiresSplitting
            ? context.segmentsDirectory.appendingPathComponent(segment.requestFileName) : context.requestURL
        let withinSegmentProgress = SegmentProgressBox()
        if segment.index == 1 {
            context.currentStage.set(.loadingModel)
            update(.stage(.loadingModel))
        }
        if segmentPlan.requiresSplitting {
            update(.log(level: "info", message: "正在轉錄第 \(segment.index)／\(segmentPlan.expectedSegmentCount) 段。"))
        }
        update(HelperLivenessMonitor.overallProgress(
            segmentIndex: segment.index, segmentCount: segmentPlan.expectedSegmentCount,
            withinSegment: 0, requiresSplitting: segmentPlan.requiresSplitting
        ))
        try segmentManifest.mark(segmentIndex: segment.index, status: .transcribing)
        try OutputPublicationStore.writeSegmentManifest(segmentManifest, to: context.segmentManifestURL)

        let request = buildASRRequest(
            segment: segment, record: record, segmentCount: segmentPlan.expectedSegmentCount, context: context, v2Plan: v2Plan
        )
        let livenessMonitor = HelperLivenessMonitor()
        let livenessTask = HelperLivenessMonitor.makeLivenessTask(
            monitor: livenessMonitor, segmentIndex: segment.index,
            segmentCount: segmentPlan.expectedSegmentCount, requiresSplitting: segmentPlan.requiresSplitting, update: update
        )
        do {
            let transcriptionResult = try await backend.transcribe(request: request, requestURL: perSegmentRequestURL) { event in
                HelperLivenessMonitor.handleEvent(
                    event, monitor: livenessMonitor, withinSegmentProgress: withinSegmentProgress,
                    segmentIndex: segment.index, segmentCount: segmentPlan.expectedSegmentCount,
                    requiresSplitting: segmentPlan.requiresSplitting, currentStage: context.currentStage, update: update
                )
            }
            livenessTask.cancel()
            let outputURL = URL(fileURLWithPath: record.outputPath)
            let segmentText = if let block = request.checkpointV2 {
                try OutputContractValidator.readLocalTranscript(at: outputURL, checkpoint: block, prompt: context.job.snapshot.prompt)
            } else {
                try OutputContractValidator.readTranscript(at: outputURL, prompt: context.job.snapshot.prompt)
            }
            if let v2Plan {
                _ = try LocalTranscriptMerger.verifyCheckpointV2Root(plan: v2Plan, rootOrder: segment.index - 1)
            }
            try segmentManifest.mark(
                segmentIndex: segment.index,
                status: transcriptionResult.containsSkippedAudio ? .completedWithGaps : .completed,
                completedEventCount: 1
            )
            try OutputPublicationStore.writeSegmentManifest(segmentManifest, to: context.segmentManifestURL)
            update(HelperLivenessMonitor.overallProgress(
                segmentIndex: segment.index, segmentCount: segmentPlan.expectedSegmentCount,
                withinSegment: 1, requiresSplitting: segmentPlan.requiresSplitting
            ))
            return segmentText
        } catch {
            livenessTask.cancel()
            try? segmentManifest.mark(segmentIndex: segment.index, status: .failed, failureMessage: error.localizedDescription)
            try? OutputPublicationStore.writeSegmentManifest(segmentManifest, to: context.segmentManifestURL)
            if let backendError = error as? ASRBackendError, case .glossaryPromptUnsupported = backendError {
                throw backendError
            }
            throw AudioSegmentationError.segmentTranscriptionFailed(
                index: segment.index, count: segmentPlan.expectedSegmentCount, reason: error.localizedDescription
            )
        }
    }

    private func convertAndPublish(
        context: RunContext,
        localPreparation: LocalV2Preparation?,
        v2Plan: LocalV2Plan?,
        segmentManifest: AudioSegmentManifest,
        segmentTexts: [Int: String],
        persistCompletion: ((PipelineResult) async -> Bool)?,
        update: @escaping (PipelineUpdate) -> Void
    ) async throws -> Outcome {
        let (mergedRawText, containsV2Gaps) = try LocalTranscriptMerger.mergeRawTranscript(
            v2Plan: v2Plan, segmentManifest: segmentManifest, segmentTexts: segmentTexts, update: update
        )
        let validatedMergedRaw = try OutputContractValidator.validate(
            text: mergedRawText, path: context.rawTranscriptURL.path, prompt: context.job.snapshot.prompt
        )
        try AtomicFileWriter.writeText(validatedMergedRaw, to: context.rawTranscriptURL)
        update(.progress(current: 95, total: 100, unit: "percent"))

        try Task.checkCancellation()
        context.currentStage.set(.convertingTraditionalChinese)
        update(.stage(.convertingTraditionalChinese))
        try await openCCService.convert(sourceURL: context.rawTranscriptURL, destinationURL: context.convertedTranscriptURL)
        update(.progress(current: 98, total: 100, unit: "percent"))

        try Task.checkCancellation()
        context.currentStage.set(.writingOutput)
        update(.stage(.writingOutput))
        if let localPreparation {
            _ = try await LocalSourceVerification.confirmUnchanged(
                sourceURL: context.sourceURL, expectedSHA256: localPreparation.sourceFacts.sha256
            )
        }
        let convertedText = try OutputContractValidator.readTranscript(at: context.convertedTranscriptURL)
        let localSource = try localPreparation.map { RecordingID($0.sourceFacts) } ?? RecordingID(checking: context.sourceURL)
        let evidence = TranscriptEvidence(source: localSource, text: convertedText, job: context.job, duration: context.metadata.duration)
        let hasGaps = containsV2Gaps || segmentManifest.segments.contains { $0.status == .completedWithGaps }
        let publicationStore = OutputPublicationStore(paths: paths)
        let finalOutputURL = try publicationStore.writeUniqueText(
            convertedText, sourceURL: context.sourceURL, directory: context.outputDirectory,
            suffix: OutputPublicationStore.outputSuffix(context.job.snapshot.outputFilenameSuffix, sourceSlice: context.job.sourceSlice),
            publicationJob: context.job,
            publicationResult: {
                PipelineResult(
                    outputURL: $0, rawOutputURL: nil, duration: Date().timeIntervalSince(context.startedAt),
                    containsSkippedAudio: hasGaps, evidence: evidence
                )
            }
        )
        update(.progress(current: 100, total: 100, unit: "percent"))

        let preservedRawURL = publicationStore.writePreservedRawTranscript(
            job: context.job, sourceURL: context.sourceURL, rawTranscriptURL: context.rawTranscriptURL,
            outputDirectory: context.outputDirectory, update: update
        )
        let completedResult = PipelineResult(
            outputURL: finalOutputURL, rawOutputURL: preservedRawURL,
            duration: Date().timeIntervalSince(context.startedAt), containsSkippedAudio: hasGaps, evidence: evidence
        )
        let shouldKeepWorkingDirectory = if let persistCompletion { !(await persistCompletion(completedResult)) } else { false }
        let cleanupWarningEmitted = shouldKeepWorkingDirectory
            ? false
            : LocalChunkCheckpoint.cleanupCompletedDirectories(
                workingDirectory: context.workingDirectory, localRecoveryDirectory: context.localRecoveryDirectory, update: update
            )
        update(.stage(.completed))
        return Outcome(
            result: completedResult,
            shouldKeepWorkingDirectory: shouldKeepWorkingDirectory,
            cleanupWarningEmitted: cleanupWarningEmitted
        )
    }
}
