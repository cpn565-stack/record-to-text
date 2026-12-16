import Foundation

/// Shared transcription engine settings carried by both `AppSettings` and `JobSnapshot`.
///
/// Flat JSON compatibility is preserved via explicit `CodingMode` helpers so
/// existing `settings.json` and `jobs.json` schemas remain unchanged (zero version bump).
public struct EngineConfiguration: Equatable, Sendable {
    public var backendType: ASRBackendType
    public var localModelID: String
    public var localModelRevision: String?
    public var googleAIStudioModelID: String
    public var vertexAIProjectID: String?
    public var vertexAILocation: String
    public var vertexAIModelID: String
    public var vertexAIGCSBucket: String?
    public var vertexAIIncludeSummary: Bool
    public var geminiThinkingLevel: GeminiThinkingLevel
    public var geminiThinkingLevelsByModel: [String: GeminiThinkingLevel]?
    public var cloudFallbackPolicy: CloudFallbackPolicy
    public var vertexFastRateLimitFailover: Bool
    public var silenceAwareCloudSegmentation: Bool
    public var localSilenceAwareSegmentation: Bool
    public var openAI: OpenAIOptions

    public init(
        backendType: ASRBackendType = .googleAIStudio,
        localModelID: String = ASRModelDescriptor.currentDefault.id,
        localModelRevision: String? = ASRModelDescriptor.revision(
            forModelID: ASRModelDescriptor.currentDefault.id
        ),
        googleAIStudioModelID: String = GeminiModelDescriptor.defaultCloudModelID,
        vertexAIProjectID: String? = nil,
        vertexAILocation: String = "global",
        vertexAIModelID: String = GeminiModelDescriptor.defaultCloudModelID,
        vertexAIGCSBucket: String? = nil,
        vertexAIIncludeSummary: Bool = false,
        geminiThinkingLevel: GeminiThinkingLevel = .high,
        geminiThinkingLevelsByModel: [String: GeminiThinkingLevel]? = nil,
        cloudFallbackPolicy: CloudFallbackPolicy = .disabled,
        vertexFastRateLimitFailover: Bool = true,
        silenceAwareCloudSegmentation: Bool = true,
        localSilenceAwareSegmentation: Bool = false,
        openAI: OpenAIOptions = OpenAIOptions()
    ) {
        self.backendType = backendType
        self.localModelID = localModelID
        self.localModelRevision = localModelRevision
        self.googleAIStudioModelID = googleAIStudioModelID
        self.vertexAIProjectID = vertexAIProjectID
        self.vertexAILocation = vertexAILocation
        self.vertexAIModelID = vertexAIModelID
        self.vertexAIGCSBucket = vertexAIGCSBucket
        self.vertexAIIncludeSummary = vertexAIIncludeSummary
        self.geminiThinkingLevel = geminiThinkingLevel
        self.geminiThinkingLevelsByModel = geminiThinkingLevelsByModel?.isEmpty == true
            ? nil
            : geminiThinkingLevelsByModel
        self.cloudFallbackPolicy = cloudFallbackPolicy
        self.vertexFastRateLimitFailover = vertexFastRateLimitFailover
        self.silenceAwareCloudSegmentation = silenceAwareCloudSegmentation
        self.localSilenceAwareSegmentation = localSilenceAwareSegmentation
        self.openAI = openAI
    }

    internal enum CodingMode: Sendable {
        case settings(schemaVersion: Int)
        case jobSnapshot
    }

    private enum CodingKeys: String, CodingKey {
        case modelID
        case modelRevision
        case backendType
        case openAI
        case googleAIStudioModelID
        case vertexAIProjectID
        case vertexAILocation
        case vertexAIModelID
        case vertexAIGCSBucket
        case vertexAIIncludeSummary
        case geminiThinkingLevel
        case geminiThinkingLevelsByModel
        case cloudFallbackPolicy
        case vertexFastRateLimitFailover
        case silenceAwareCloudSegmentation
        case localSilenceAwareSegmentation
    }

    internal static func decode(
        from decoder: Decoder,
        mode: CodingMode,
        selectedLocalModelID: String? = nil
    ) throws -> EngineConfiguration {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let localModelID: String
        let localModelRevision: String?
        let isLegacySettingsSchema: Bool
        switch mode {
        case let .settings(schemaVersion):
            let resolvedID = selectedLocalModelID ?? ASRModelDescriptor.currentDefault.id
            localModelID = resolvedID
            localModelRevision = ASRModelDescriptor.revision(forModelID: resolvedID)
            isLegacySettingsSchema = schemaVersion < AppSettings.currentSchemaVersion
        case .jobSnapshot:
            localModelID = try container.decode(String.self, forKey: .modelID)
            localModelRevision = try container.decodeIfPresent(String.self, forKey: .modelRevision)
            isLegacySettingsSchema = false
        }

        let backendType = try container.decodeIfPresent(
            ASRBackendType.self,
            forKey: .backendType
        ) ?? .googleAIStudio
        let openAI: OpenAIOptions
        if backendType == .openAI || container.contains(.openAI) {
            openAI = try container.decode(OpenAIOptions.self, forKey: .openAI)
        } else {
            openAI = OpenAIOptions()
        }

        let rawGoogleModelID = try container.decodeIfPresent(
            String.self,
            forKey: .googleAIStudioModelID
        ) ?? GeminiModelDescriptor.defaultCloudModelID
        let rawVertexModelID = try container.decodeIfPresent(
            String.self,
            forKey: .vertexAIModelID
        ) ?? GeminiModelDescriptor.defaultCloudModelID
        let googleAIStudioModelID = isLegacySettingsSchema
            ? AppSettings.migratedLegacySettingsGeminiModelID(rawGoogleModelID)
            : AppSettings.migratedGeminiModelID(rawGoogleModelID)
        let vertexAIModelID = isLegacySettingsSchema
            ? AppSettings.migratedLegacySettingsGeminiModelID(rawVertexModelID)
            : AppSettings.migratedGeminiModelID(rawVertexModelID)

        let cloudFallbackPolicy: CloudFallbackPolicy
        if isLegacySettingsSchema {
            cloudFallbackPolicy = .disabled
        } else {
            cloudFallbackPolicy = try container.decodeIfPresent(
                CloudFallbackPolicy.self,
                forKey: .cloudFallbackPolicy
            ) ?? .disabled
        }

        let decodedThinkingByModel = try container.decodeIfPresent(
            [String: GeminiThinkingLevel].self,
            forKey: .geminiThinkingLevelsByModel
        )
        return EngineConfiguration(
            backendType: backendType,
            localModelID: localModelID,
            localModelRevision: localModelRevision,
            googleAIStudioModelID: googleAIStudioModelID,
            vertexAIProjectID: try container.decodeIfPresent(String.self, forKey: .vertexAIProjectID),
            vertexAILocation: try container.decodeIfPresent(String.self, forKey: .vertexAILocation) ?? "global",
            vertexAIModelID: vertexAIModelID,
            vertexAIGCSBucket: try container.decodeIfPresent(String.self, forKey: .vertexAIGCSBucket),
            vertexAIIncludeSummary: try container.decodeIfPresent(Bool.self, forKey: .vertexAIIncludeSummary) ?? false,
            geminiThinkingLevel: try container.decodeIfPresent(
                GeminiThinkingLevel.self,
                forKey: .geminiThinkingLevel
            ) ?? .high,
            geminiThinkingLevelsByModel: decodedThinkingByModel?.isEmpty == true ? nil : decodedThinkingByModel,
            cloudFallbackPolicy: cloudFallbackPolicy,
            vertexFastRateLimitFailover: try container.decodeIfPresent(
                Bool.self,
                forKey: .vertexFastRateLimitFailover
            ) ?? true,
            silenceAwareCloudSegmentation: try container.decodeIfPresent(
                Bool.self,
                forKey: .silenceAwareCloudSegmentation
            ) ?? true,
            localSilenceAwareSegmentation: try container.decodeIfPresent(
                Bool.self,
                forKey: .localSilenceAwareSegmentation
            ) ?? false,
            openAI: openAI
        )
    }

    internal func encode(to encoder: Encoder, mode: CodingMode) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        if case .jobSnapshot = mode {
            try container.encode(localModelID, forKey: .modelID)
            try container.encodeIfPresent(localModelRevision, forKey: .modelRevision)
        }
        try container.encode(backendType, forKey: .backendType)
        if backendType == .openAI || openAI != OpenAIOptions() {
            try container.encode(openAI, forKey: .openAI)
        }
        try container.encode(googleAIStudioModelID, forKey: .googleAIStudioModelID)
        try container.encodeIfPresent(vertexAIProjectID, forKey: .vertexAIProjectID)
        try container.encode(vertexAILocation, forKey: .vertexAILocation)
        try container.encode(vertexAIModelID, forKey: .vertexAIModelID)
        try container.encodeIfPresent(vertexAIGCSBucket, forKey: .vertexAIGCSBucket)
        try container.encode(vertexAIIncludeSummary, forKey: .vertexAIIncludeSummary)
        try container.encode(geminiThinkingLevel, forKey: .geminiThinkingLevel)
        switch mode {
        case .settings:
            try container.encode(
                geminiThinkingLevelsByModel ?? [:],
                forKey: .geminiThinkingLevelsByModel
            )
        case .jobSnapshot:
            if let map = geminiThinkingLevelsByModel, !map.isEmpty {
                try container.encode(map, forKey: .geminiThinkingLevelsByModel)
            }
        }
        try container.encode(cloudFallbackPolicy, forKey: .cloudFallbackPolicy)
        try container.encode(vertexFastRateLimitFailover, forKey: .vertexFastRateLimitFailover)
        try container.encode(silenceAwareCloudSegmentation, forKey: .silenceAwareCloudSegmentation)
        try container.encode(localSilenceAwareSegmentation, forKey: .localSilenceAwareSegmentation)
    }

    internal func normalizedForSnapshot() -> EngineConfiguration {
        EngineConfiguration(
            backendType: backendType,
            localModelID: localModelID,
            localModelRevision: localModelRevision,
            googleAIStudioModelID: AppSettings.migratedGeminiModelID(googleAIStudioModelID),
            vertexAIProjectID: vertexAIProjectID,
            vertexAILocation: vertexAILocation,
            vertexAIModelID: AppSettings.migratedGeminiModelID(vertexAIModelID),
            vertexAIGCSBucket: vertexAIGCSBucket,
            vertexAIIncludeSummary: vertexAIIncludeSummary,
            geminiThinkingLevel: geminiThinkingLevel,
            geminiThinkingLevelsByModel: geminiThinkingLevelsByModel?.isEmpty == true
                ? nil
                : geminiThinkingLevelsByModel,
            cloudFallbackPolicy: cloudFallbackPolicy,
            vertexFastRateLimitFailover: vertexFastRateLimitFailover,
            silenceAwareCloudSegmentation: silenceAwareCloudSegmentation,
            localSilenceAwareSegmentation: localSilenceAwareSegmentation,
            openAI: backendType == .openAI ? openAI : OpenAIOptions()
        )
    }
}

public extension AppSettings {
    /// Immutable engine snapshot derived from live user settings.
    /// Non-OpenAI snapshots always clear `openAI` so disabled OpenAI options do
    /// not leak into Gemini or Qwen job JSON.
    var snapshotEngineConfiguration: EngineConfiguration {
        var config = engine
        config.localModelID = selectedModelID
        config.localModelRevision = ASRModelDescriptor.revision(forModelID: selectedModelID)
        config.geminiThinkingLevel = geminiThinkingLevel
        config.geminiThinkingLevelsByModel = geminiThinkingLevelsByModel.isEmpty
            ? nil
            : geminiThinkingLevelsByModel
        config.openAI = backendType == .openAI ? openAI : OpenAIOptions()
        return config.normalizedForSnapshot()
    }
}

public extension JobSnapshot {
    func withEngine(_ newEngine: EngineConfiguration) -> JobSnapshot {
        var copy = self
        copy.engine = newEngine.normalizedForSnapshot()
        copy.clearGoogleAIStudioAPIKey()
        return copy
    }

    /// Updates cloud backend choices for continuation while preserving the
    /// original local model identity and segmentation switches, clearing any
    /// transient Keychain credential.
    func withCloudContinuationEngine(_ reference: EngineConfiguration) -> JobSnapshot {
        guard reference.backendType != .localQwen else {
            return withGoogleAIStudioAPIKey(nil)
        }
        var updated = reference.normalizedForSnapshot()
        updated.localModelID = engine.localModelID
        updated.localModelRevision = engine.localModelRevision
        updated.silenceAwareCloudSegmentation = engine.silenceAwareCloudSegmentation
        updated.localSilenceAwareSegmentation = engine.localSilenceAwareSegmentation
        return withEngine(updated)
    }
}
