import Foundation

public extension TranscriptionJob {
    func canUpdateQueuedEngine(activeJobID: UUID?) -> Bool {
        stage == .queued && id != activeJobID && startedAt == nil
            && resumeFromRecoveryDirectory == nil && continuationParentJobID == nil
    }
}

public extension JobSnapshot {
    var engineDisplayName: String {
        let model = backendType == .localQwen
            ? ASRModelDescriptor.descriptor(id: modelID)?.displayName ?? modelID
            : requestedModelID
        if backendType == .openAI { return "OpenAI · " + openAI.mode.label }
        let backend = backendType == .localQwen ? "本機 Qwen"
            : backendType == .googleAIStudio ? "AI Studio" : "Vertex AI"
        return "\(backend) · \(model)"
    }

    func withEngineSettings(_ settings: AppSettings) -> JobSnapshot {
        JobSnapshot(
            modelID: settings.selectedModelID,
            modelRevision: ASRModelDescriptor.revision(forModelID: settings.selectedModelID),
            language: language, glossaryID: glossaryID, glossaryName: glossaryName,
            terms: terms, prompt: prompt, termSources: termSources, cloudRecordingContext: cloudRecordingContext, outputLocationMode: outputLocationMode,
            outputDirectory: outputDirectory, keepRawTranscript: keepRawTranscript,
            outputFilenameSuffix: outputFilenameSuffix, rawFilenameSuffix: rawFilenameSuffix,
            backendType: settings.backendType, googleAIStudioAPIKey: nil,
            googleAIStudioModelID: settings.googleAIStudioModelID,
            vertexAIProjectID: settings.vertexAIProjectID, vertexAILocation: settings.vertexAILocation,
            vertexAIModelID: settings.vertexAIModelID, vertexAIGCSBucket: settings.vertexAIGCSBucket,
            vertexAIIncludeSummary: settings.vertexAIIncludeSummary,
            geminiThinkingLevel: settings.geminiThinkingLevel,
            geminiThinkingLevelsByModel: settings.geminiThinkingLevelsByModel.isEmpty
                ? nil
                : settings.geminiThinkingLevelsByModel,
            cloudFallbackPolicy: settings.cloudFallbackPolicy,
            vertexFastRateLimitFailover: settings.vertexFastRateLimitFailover,
            silenceAwareCloudSegmentation: settings.silenceAwareCloudSegmentation,
            localSilenceAwareSegmentation: settings.localSilenceAwareSegmentation).configured(settings.openAI)
    }

    /// Updates cloud backend/model/region choices for a manual continuation while
    /// preserving original segmentation, prompt, glossary, and output contracts.
    func withCloudContinuationSettings(_ settings: AppSettings) -> JobSnapshot {
        guard settings.backendType != .localQwen else {
            return withGoogleAIStudioAPIKey(nil)
        }
        return JobSnapshot(
            modelID: modelID,
            modelRevision: modelRevision,
            language: language,
            glossaryID: glossaryID,
            glossaryName: glossaryName,
            terms: terms,
            prompt: prompt,
            termSources: termSources,
            cloudRecordingContext: cloudRecordingContext,
            outputLocationMode: outputLocationMode,
            outputDirectory: outputDirectory,
            keepRawTranscript: keepRawTranscript,
            outputFilenameSuffix: outputFilenameSuffix,
            rawFilenameSuffix: rawFilenameSuffix,
            backendType: settings.backendType,
            googleAIStudioAPIKey: nil,
            googleAIStudioModelID: settings.googleAIStudioModelID,
            vertexAIProjectID: settings.vertexAIProjectID,
            vertexAILocation: settings.vertexAILocation,
            vertexAIModelID: settings.vertexAIModelID,
            vertexAIGCSBucket: settings.vertexAIGCSBucket,
            vertexAIIncludeSummary: settings.vertexAIIncludeSummary,
            geminiThinkingLevel: settings.geminiThinkingLevel,
            geminiThinkingLevelsByModel: settings.geminiThinkingLevelsByModel.isEmpty
                ? nil
                : settings.geminiThinkingLevelsByModel,
            cloudFallbackPolicy: settings.cloudFallbackPolicy,
            vertexFastRateLimitFailover: settings.vertexFastRateLimitFailover,
            silenceAwareCloudSegmentation: silenceAwareCloudSegmentation,
            localSilenceAwareSegmentation: localSilenceAwareSegmentation
        ).configured(settings.openAI)
    }

    /// Restores cloud backend/model/thinking/region choices from a specific job snapshot
    /// (e.g. an ancestor row clicked by the user) while preserving segmentation/output contracts
    /// and keeping transient Keychain API keys nil.
    func withCloudContinuationSnapshot(_ reference: JobSnapshot) -> JobSnapshot {
        guard reference.backendType != .localQwen else {
            return withGoogleAIStudioAPIKey(nil)
        }
        return JobSnapshot(
            modelID: modelID,
            modelRevision: modelRevision,
            language: language,
            glossaryID: glossaryID,
            glossaryName: glossaryName,
            terms: terms,
            prompt: prompt,
            termSources: termSources,
            cloudRecordingContext: cloudRecordingContext,
            outputLocationMode: outputLocationMode,
            outputDirectory: outputDirectory,
            keepRawTranscript: keepRawTranscript,
            outputFilenameSuffix: outputFilenameSuffix,
            rawFilenameSuffix: rawFilenameSuffix,
            backendType: reference.backendType,
            googleAIStudioAPIKey: nil,
            googleAIStudioModelID: reference.googleAIStudioModelID,
            vertexAIProjectID: reference.vertexAIProjectID,
            vertexAILocation: reference.vertexAILocation,
            vertexAIModelID: reference.vertexAIModelID,
            vertexAIGCSBucket: reference.vertexAIGCSBucket,
            vertexAIIncludeSummary: reference.vertexAIIncludeSummary,
            geminiThinkingLevel: reference.geminiThinkingLevel,
            geminiThinkingLevelsByModel: reference.geminiThinkingLevelsByModel,
            cloudFallbackPolicy: reference.cloudFallbackPolicy,
            vertexFastRateLimitFailover: reference.vertexFastRateLimitFailover,
            silenceAwareCloudSegmentation: silenceAwareCloudSegmentation,
            localSilenceAwareSegmentation: localSilenceAwareSegmentation
        ).configured(reference.openAI)
    }
}
