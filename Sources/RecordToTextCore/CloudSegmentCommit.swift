import Foundation

extension CloudSegmentCoordinator {
    func commitSegmentResult(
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
        if let stop = checked.review.possibleOmissionStart {
            update(.warning(code: "possible_omission", message: "第 \(segmentIndex) 段約 \(TranscriptTimestampValidator.timestamp(stop)) 之後可能漏稿，已在稿中標示。"))
        }
        if checked.review.needsReview {
            update(.warning(code: "timestamp_review", message: "第 \(segmentIndex) 段的段內時間待核對；請依實際音訊範圍核對。"))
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
        try saveProgress(state: &state, update: update)
        update(.progress(current: attempt.maxProgress, total: 100, unit: "percent|\(segmentIndex)|\(attempt.totalSegments)"))
    }

    func commitSilence(attempt: SegmentAttempt, state: inout RunState, update: (PipelineUpdate) -> Void) throws {
        let record = attempt.record
        let idx = record.segmentIndex - 1
        let url = URL(fileURLWithPath: record.outputPath)
        var diagnostic = attempt.diagnosticCollector.snapshot(start: record.startSeconds, end: record.endSeconds,
            outcome: .completed, preparation: attempt.preparationStart.duration(to: .now).secondsValue, cloud: 0)
        diagnostic.verifiedSilence = true
        guard let marker = diagnostic.silenceMarker else { throw LocalMergeError.noSpeechContent }
        try attempt.budget.commit {
            try AtomicFileWriter.writeText(marker, to: url)
            state.segmentManifest.segments[idx].diagnostic = diagnostic
            state.segmentManifest.segments[idx].turnsPath = nil
            state.segmentManifest.segments[idx].transcriptHash = try FileIntegrity.sha256(of: url)
            if state.carryTerms {
                let refs = AstraPriorSegment.inputs(state.segmentManifest.segments, before: idx)
                state.segmentManifest.segments[idx].astraPrior = refs
            }
            try state.segmentManifest.mark(segmentIndex: record.segmentIndex, status: .completed, completedEventCount: 1)
        }
        try saveProgress(state: &state, update: update)
        update(.log(level: "info", message: "第 \(record.segmentIndex) 段已在本機確認為靜音，未上傳。"))
        update(.progress(current: attempt.maxProgress, total: 100, unit: "percent|\(record.segmentIndex)|\(attempt.totalSegments)"))
    }

    private func saveProgress(state: inout RunState, update: (PipelineUpdate) -> Void) throws {
        state.segmentManifest.failureHistory = state.failureHistory.snapshot()
        try OutputPublicationStore.writeSegmentManifest(state.segmentManifest, to: state.segmentManifestURL)
        let checkpointStatus = NSError(
            domain: "RecordToText.CloudCheckpoint", code: 0,
            userInfo: [NSLocalizedDescriptionKey: "工作仍在進行；此檔為已完成片段的自動檢查點。"]
        )
        try OutputPublicationStore.writePartialTranscript(from: state.segmentManifestURL, error: checkpointStatus, to: state.request.workingDirectory)
        do {
            _ = try OutputPublicationStore.preserveCloudRecoveryData(job: state.request.job, stage: .transcribing,
                error: checkpointStatus, segmentManifestURL: state.segmentManifestURL,
                recoveryDirectory: paths.tempRecovery.appendingPathComponent(state.request.job.id.uuidString))
        } catch {
            update(.warning(code: "cloud_checkpoint_failed",
                            message: "無法更新復原檢查點，重開機可能遺失最近完成的片段。\(error.localizedDescription)"))
        }
    }
}
