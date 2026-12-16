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
        withEngine(settings.snapshotEngineConfiguration)
    }

    /// Updates cloud backend/model/region choices for a manual continuation while
    /// preserving original segmentation, prompt, glossary, and output contracts.
    func withCloudContinuationSettings(_ settings: AppSettings) -> JobSnapshot {
        withCloudContinuationEngine(settings.snapshotEngineConfiguration)
    }

    /// Restores cloud backend/model/thinking/region choices from a specific job snapshot
    /// (e.g. an ancestor row clicked by the user) while preserving segmentation/output contracts
    /// and keeping transient Keychain API keys nil.
    func withCloudContinuationSnapshot(_ reference: JobSnapshot) -> JobSnapshot {
        withCloudContinuationEngine(reference.engine)
    }
}
