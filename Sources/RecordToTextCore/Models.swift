import Foundation

public enum CPUArchitecture: String, Codable, Sendable {
    case arm64
    case x86_64
    case unknown

    public static var current: CPUArchitecture {
        #if arch(arm64)
        return .arm64
        #elseif arch(x86_64)
        return .x86_64
        #else
        return .unknown
        #endif
    }
}

public struct ASRModelDescriptor: Codable, Equatable, Identifiable, Sendable {
    public let id: String
    public let revision: String?
    public let displayName: String
    public let architecture: CPUArchitecture
    public let isExperimental: Bool
    public let detail: String?

    public init(
        id: String,
        revision: String? = nil,
        displayName: String,
        architecture: CPUArchitecture,
        isExperimental: Bool,
        detail: String? = nil
    ) {
        self.id = id
        self.revision = revision
        self.displayName = displayName
        self.architecture = architecture
        self.isExperimental = isExperimental
        self.detail = detail
    }

    /// Default Apple Silicon model: smaller download, good quality.
    public static let appleSiliconDefault = ASRModelDescriptor(
        id: "mlx-community/Qwen3-ASR-1.7B-8bit",
        revision: "a8379a2e2f9e313c9292cdf1af4055ab56d50d55",
        displayName: "Qwen3-ASR 1.7B 8-bit",
        architecture: .arm64,
        isExperimental: false,
        detail: "預設。體積較小，適合日常會議轉錄。"
    )

    /// Full-precision MLX build of the 1.7B model.
    public static let appleSiliconBF16 = ASRModelDescriptor(
        id: "mlx-community/Qwen3-ASR-1.7B-bf16",
        revision: "e1f6c266914abc5a46e8756e02580f834a6cf8a7",
        displayName: "Qwen3-ASR 1.7B BF16",
        architecture: .arm64,
        isExperimental: false,
        detail: "完整精度。下載與記憶體需求較大。"
    )

    /// Smaller Apple Silicon option for constrained machines.
    public static let appleSilicon0_6B8bit = ASRModelDescriptor(
        id: "mlx-community/Qwen3-ASR-0.6B-8bit",
        revision: "89e96d92ba34aca20b3e29fb10cc284097d1219f",
        displayName: "Qwen3-ASR 0.6B 8-bit",
        architecture: .arm64,
        isExperimental: false,
        detail: "較小較快，長會議品質通常不如 1.7B。"
    )

    public static let intelDefault = ASRModelDescriptor(
        id: "Qwen/Qwen3-ASR-0.6B",
        revision: "5eb144179a02acc5e5ba31e748d22b0cf3e303b0",
        displayName: "Qwen3-ASR 0.6B CPU",
        architecture: .x86_64,
        isExperimental: true,
        detail: "Experimental。尚未通過 Intel 真機驗證。"
    )

    public static var currentDefault: ASRModelDescriptor {
        CPUArchitecture.current == .x86_64 ? .intelDefault : .appleSiliconDefault
    }

    /// Built-in selectable models for the given architecture.
    public static func available(for architecture: CPUArchitecture) -> [ASRModelDescriptor] {
        switch architecture {
        case .arm64, .unknown:
            return [
                .appleSiliconDefault,
                .appleSiliconBF16,
                .appleSilicon0_6B8bit
            ]
        case .x86_64:
            return [.intelDefault]
        }
    }

    public static var currentAvailable: [ASRModelDescriptor] {
        available(for: .current)
    }

    public static func descriptor(id: String) -> ASRModelDescriptor? {
        let all = available(for: .arm64) + available(for: .x86_64)
        return all.first { $0.id == id }
    }

    public static func revision(forModelID modelID: String) -> String? {
        descriptor(id: modelID)?.revision
    }
}

public enum OutputLocationMode: String, Codable, CaseIterable, Sendable {
    case fixedDirectory
    case sameAsSource
    case askEveryTime

    public var displayName: String {
        switch self {
        case .fixedDirectory:
            return "固定資料夾"
        case .sameAsSource:
            return "與來源音檔相同"
        case .askEveryTime:
            return "每次詢問"
        }
    }
}

public enum ASRBackendType: String, Codable, CaseIterable, Sendable {
    case googleAIStudio = "googleAIStudio"
    case vertexAI = "vertexAI"
    case localQwen = "localQwen"
    case openAI = "openAI"

    public var displayName: String {
        switch self {
        case .openAI: return "OpenAI"
        case .googleAIStudio:
            return "Google AI Studio (Gemini API Key)"
        case .vertexAI:
            return "Google Cloud Vertex AI（gcloud CLI）"
        case .localQwen:
            return "本機 Qwen ASR（不上雲）"
        }
    }
}

public struct GeminiModelDescriptor: Identifiable, Hashable, Sendable {
    public let id: String
    public let displayName: String
    public let note: String

    public init(id: String, displayName: String, note: String) {
        self.id = id
        self.displayName = displayName
        self.note = note
    }

    public static let defaultCloudModelID = "gemini-4-neon"

    public static let presetModels: [GeminiModelDescriptor] = [
        GeminiModelDescriptor(
            id: "gemini-4-neon",
            displayName: "Gemini 4 Neon",
            note: "最新主力推論模型（預設），支援音訊轉錄與低／中／高／極高思考強度，預設高。兼顧轉錄品質與速度；費用以 Google 帳單為準。"
        ),
        GeminiModelDescriptor(
            id: "gemini-4-hydrogen",
            displayName: "Gemini 4 Hydrogen",
            note: "支援音訊轉錄與低／中／高／極高思考強度，預設高。較高強度可能增加耗時及 token 用量，不保證逐字稿更準；費用以 Google 帳單為準。"
        ),
        GeminiModelDescriptor(
            id: "gemini-4-carbon",
            displayName: "Gemini 4 Carbon",
            note: "旗艦深度推論模型，支援音訊轉錄與低／中／高思考強度，預設中，適合複雜專有名詞與多講者分辨。費用請以 Google 帳單為準。"
        ),
        GeminiModelDescriptor(
            id: "gemini-4-argon",
            displayName: "Gemini 4 Argon",
            note: "支援音訊轉錄與低／中／高思考強度，需要付費 API 使用權限；建議先用中等強度。費用請以 Google 帳單為準。"
        )
    ]
}

public typealias VertexAIModelDescriptor = GeminiModelDescriptor

public struct AppSettings: Codable, Equatable, Sendable {
    private enum CodingKeys: String, CodingKey {
        case schemaVersion
        case defaultOutputDirectory
        case outputLocationMode
        case lastInputDirectory
        case lastOutputDirectory
        case lastSelectedGlossaryID
        case lastTemporaryTerms
        case selectedModels
        case autoStartAfterSelection
        case revealInFinderWhenCompleted
        case openTextWhenCompleted
        case showNotificationWhenCompleted
        case keepRawTranscript
        case outputFilenameSuffix
        case rawFilenameSuffix
        case recentJobLimit
        case developerMode
        case customPythonPath
        case customHelperPath
        case hasCompletedOnboarding
        case backendType, openAI
        // Decode-only migration key. `encode(to:)` deliberately omits it.
        case googleAIStudioAPIKey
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
        case customGCloudPath
    }

    public var schemaVersion: Int
    public var defaultOutputDirectory: String
    public var outputLocationMode: OutputLocationMode
    public var lastInputDirectory: String?
    public var lastOutputDirectory: String?
    public var lastSelectedGlossaryID: String?
    public var lastTemporaryTerms: String
    public var selectedModels: [String: String]
    public var autoStartAfterSelection: Bool
    public var revealInFinderWhenCompleted: Bool
    public var openTextWhenCompleted: Bool
    public var showNotificationWhenCompleted: Bool
    public var keepRawTranscript: Bool
    /// Optional so older settings.json without this key still decodes.
    public var outputFilenameSuffix: String?
    /// Optional so older settings.json without this key still decodes.
    public var rawFilenameSuffix: String?
    public var recentJobLimit: Int
    public var developerMode: Bool
    public var customPythonPath: String?
    public var customHelperPath: String?
    public var hasCompletedOnboarding: Bool

    // MARK: - Cloud Gemini Settings (Google AI Studio & Vertex AI)
    public var openAI = OpenAIOptions()
    public var backendType: ASRBackendType
    /// In-memory credential value. Old JSON can still decode this field for
    /// Keychain migration, but new JSON never encodes it.
    public var googleAIStudioAPIKey: String?
    public var googleAIStudioModelID: String
    public var vertexAIProjectID: String?
    public var vertexAILocation: String
    public var vertexAIModelID: String
    public var vertexAIGCSBucket: String?
    public var vertexAIIncludeSummary: Bool
    /// Legacy global preference is the migration default for pre-Hydrogen models.
    private var legacyGeminiThinkingLevel: GeminiThinkingLevel
    public var geminiThinkingLevelsByModel: [String: GeminiThinkingLevel]

    public var selectedGeminiModelID: String {
        backendType == .vertexAI ? vertexAIModelID : googleAIStudioModelID
    }

    /// Each model remembers its own choice, shared across AI Studio and Vertex.
    /// JobSnapshot still captures a single immutable value for execution/resume.
    public var geminiThinkingLevel: GeminiThinkingLevel {
        get {
            let model = selectedGeminiModelID
            let fallback = GeminiGenerationConfig.usesModelDefaultThinkingLevel(modelID: model)
                ? GeminiGenerationConfig.defaultThinkingLevel(modelID: model)
                : legacyGeminiThinkingLevel
            return GeminiGenerationConfig.resolvedThinkingLevel(
                geminiThinkingLevelsByModel[model] ?? fallback, modelID: model)
        }
        set {
            geminiThinkingLevelsByModel[selectedGeminiModelID] =
                GeminiGenerationConfig.resolvedThinkingLevel(newValue, modelID: selectedGeminiModelID)
        }
    }
    public var cloudFallbackPolicy: CloudFallbackPolicy
    public var vertexFastRateLimitFailover: Bool
    public var silenceAwareCloudSegmentation: Bool
    /// Local Qwen only. Deliberately a separate field: §2 of the phase 1 spec
    /// forbids reusing the cloud switch to change cloud behaviour.
    public var localSilenceAwareSegmentation: Bool
    public var customGCloudPath: String?

    public static let currentSchemaVersion = 2

    public init(
        schemaVersion: Int = AppSettings.currentSchemaVersion,
        defaultOutputDirectory: String,
        outputLocationMode: OutputLocationMode = .fixedDirectory,
        lastInputDirectory: String? = nil,
        lastOutputDirectory: String? = nil,
        lastSelectedGlossaryID: String? = nil,
        lastTemporaryTerms: String = "",
        selectedModels: [String: String] = [
            CPUArchitecture.arm64.rawValue: ASRModelDescriptor.appleSiliconDefault.id,
            CPUArchitecture.x86_64.rawValue: ASRModelDescriptor.intelDefault.id
        ],
        autoStartAfterSelection: Bool = false,
        revealInFinderWhenCompleted: Bool = true,
        openTextWhenCompleted: Bool = false,
        showNotificationWhenCompleted: Bool = true,
        keepRawTranscript: Bool = false,
        outputFilenameSuffix: String? = OutputNameBuilder.defaultFinalSuffix,
        rawFilenameSuffix: String? = OutputNameBuilder.defaultRawSuffix,
        recentJobLimit: Int = 10,
        developerMode: Bool = false,
        customPythonPath: String? = nil,
        customHelperPath: String? = nil,
        hasCompletedOnboarding: Bool = false,
        backendType: ASRBackendType = .googleAIStudio,
        googleAIStudioAPIKey: String? = nil,
        googleAIStudioModelID: String = GeminiModelDescriptor.defaultCloudModelID,
        vertexAIProjectID: String? = nil,
        vertexAILocation: String = "global",
        vertexAIModelID: String = GeminiModelDescriptor.defaultCloudModelID,
        vertexAIGCSBucket: String? = nil,
        vertexAIIncludeSummary: Bool = false,
        geminiThinkingLevel: GeminiThinkingLevel? = nil,
        geminiThinkingLevelsByModel: [String: GeminiThinkingLevel] = [:],
        cloudFallbackPolicy: CloudFallbackPolicy = .disabled,
        vertexFastRateLimitFailover: Bool = true,
        silenceAwareCloudSegmentation: Bool = true,
        localSilenceAwareSegmentation: Bool = false,
        customGCloudPath: String? = nil
    ) {
        self.schemaVersion = schemaVersion
        self.defaultOutputDirectory = defaultOutputDirectory
        self.outputLocationMode = outputLocationMode
        self.lastInputDirectory = lastInputDirectory
        self.lastOutputDirectory = lastOutputDirectory
        self.lastSelectedGlossaryID = lastSelectedGlossaryID
        self.lastTemporaryTerms = lastTemporaryTerms
        self.selectedModels = selectedModels
        self.autoStartAfterSelection = autoStartAfterSelection
        self.revealInFinderWhenCompleted = revealInFinderWhenCompleted
        self.openTextWhenCompleted = openTextWhenCompleted
        self.showNotificationWhenCompleted = showNotificationWhenCompleted
        self.keepRawTranscript = keepRawTranscript
        self.outputFilenameSuffix = outputFilenameSuffix
        self.rawFilenameSuffix = rawFilenameSuffix
        self.recentJobLimit = recentJobLimit
        self.developerMode = developerMode
        self.customPythonPath = customPythonPath
        self.customHelperPath = customHelperPath
        self.hasCompletedOnboarding = hasCompletedOnboarding
        self.backendType = backendType
        self.googleAIStudioAPIKey = googleAIStudioAPIKey
        self.googleAIStudioModelID = AppSettings.migratedGeminiModelID(googleAIStudioModelID)
        self.vertexAIProjectID = vertexAIProjectID
        self.vertexAILocation = vertexAILocation
        self.vertexAIModelID = AppSettings.migratedGeminiModelID(vertexAIModelID)
        self.vertexAIGCSBucket = vertexAIGCSBucket
        self.vertexAIIncludeSummary = vertexAIIncludeSummary
        self.legacyGeminiThinkingLevel = geminiThinkingLevel ?? .high
        self.geminiThinkingLevelsByModel = geminiThinkingLevelsByModel
        self.cloudFallbackPolicy = cloudFallbackPolicy
        self.vertexFastRateLimitFailover = vertexFastRateLimitFailover
        self.silenceAwareCloudSegmentation = silenceAwareCloudSegmentation
        self.localSilenceAwareSegmentation = localSilenceAwareSegmentation
        self.customGCloudPath = customGCloudPath
        if let geminiThinkingLevel {
            self.geminiThinkingLevel = geminiThinkingLevel
        }
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let decodedSchemaVersion = try container.decodeIfPresent(Int.self, forKey: .schemaVersion) ?? 1
        schemaVersion = max(decodedSchemaVersion, Self.currentSchemaVersion)
        defaultOutputDirectory = try container.decode(String.self, forKey: .defaultOutputDirectory)
        outputLocationMode = try container.decodeIfPresent(OutputLocationMode.self, forKey: .outputLocationMode) ?? .fixedDirectory
        lastInputDirectory = try container.decodeIfPresent(String.self, forKey: .lastInputDirectory)
        lastOutputDirectory = try container.decodeIfPresent(String.self, forKey: .lastOutputDirectory)
        lastSelectedGlossaryID = try container.decodeIfPresent(String.self, forKey: .lastSelectedGlossaryID)
        lastTemporaryTerms = try container.decodeIfPresent(String.self, forKey: .lastTemporaryTerms) ?? ""
        selectedModels = try container.decodeIfPresent([String: String].self, forKey: .selectedModels) ?? [
            CPUArchitecture.arm64.rawValue: ASRModelDescriptor.appleSiliconDefault.id,
            CPUArchitecture.x86_64.rawValue: ASRModelDescriptor.intelDefault.id
        ]
        autoStartAfterSelection = try container.decodeIfPresent(Bool.self, forKey: .autoStartAfterSelection) ?? false
        revealInFinderWhenCompleted = try container.decodeIfPresent(Bool.self, forKey: .revealInFinderWhenCompleted) ?? true
        openTextWhenCompleted = try container.decodeIfPresent(Bool.self, forKey: .openTextWhenCompleted) ?? false
        showNotificationWhenCompleted = try container.decodeIfPresent(Bool.self, forKey: .showNotificationWhenCompleted) ?? true
        keepRawTranscript = try container.decodeIfPresent(Bool.self, forKey: .keepRawTranscript) ?? false
        outputFilenameSuffix = try container.decodeIfPresent(String.self, forKey: .outputFilenameSuffix)
        rawFilenameSuffix = try container.decodeIfPresent(String.self, forKey: .rawFilenameSuffix)
        recentJobLimit = try container.decodeIfPresent(Int.self, forKey: .recentJobLimit) ?? 10
        developerMode = try container.decodeIfPresent(Bool.self, forKey: .developerMode) ?? false
        customPythonPath = try container.decodeIfPresent(String.self, forKey: .customPythonPath)
        customHelperPath = try container.decodeIfPresent(String.self, forKey: .customHelperPath)
        hasCompletedOnboarding = try container.decodeIfPresent(Bool.self, forKey: .hasCompletedOnboarding) ?? false

        backendType = try container.decodeIfPresent(ASRBackendType.self, forKey: .backendType) ?? .googleAIStudio
        if backendType == .openAI || container.contains(.openAI) {
            openAI = try container.decode(OpenAIOptions.self, forKey: .openAI)
        }
        googleAIStudioAPIKey = try container.decodeIfPresent(String.self, forKey: .googleAIStudioAPIKey)
        let rawGoogleModelID = try container.decodeIfPresent(String.self, forKey: .googleAIStudioModelID)
            ?? GeminiModelDescriptor.defaultCloudModelID
        vertexAIProjectID = try container.decodeIfPresent(String.self, forKey: .vertexAIProjectID)
        vertexAILocation = try container.decodeIfPresent(String.self, forKey: .vertexAILocation) ?? "global"
        let rawVertexModelID = try container.decodeIfPresent(String.self, forKey: .vertexAIModelID)
            ?? GeminiModelDescriptor.defaultCloudModelID
        if decodedSchemaVersion < Self.currentSchemaVersion {
            googleAIStudioModelID = Self.migratedLegacySettingsGeminiModelID(rawGoogleModelID)
            vertexAIModelID = Self.migratedLegacySettingsGeminiModelID(rawVertexModelID)
        } else {
            googleAIStudioModelID = Self.migratedGeminiModelID(rawGoogleModelID)
            vertexAIModelID = Self.migratedGeminiModelID(rawVertexModelID)
        }
        vertexAIGCSBucket = try container.decodeIfPresent(String.self, forKey: .vertexAIGCSBucket)
        vertexAIIncludeSummary = try container.decodeIfPresent(Bool.self, forKey: .vertexAIIncludeSummary) ?? false
        legacyGeminiThinkingLevel = try container.decodeIfPresent(
            GeminiThinkingLevel.self,
            forKey: .geminiThinkingLevel
        ) ?? .high
        geminiThinkingLevelsByModel = try container.decodeIfPresent(
            [String: GeminiThinkingLevel].self, forKey: .geminiThinkingLevelsByModel
        ) ?? [:]
        if decodedSchemaVersion < Self.currentSchemaVersion {
            cloudFallbackPolicy = .disabled
        } else {
            cloudFallbackPolicy = try container.decodeIfPresent(
                CloudFallbackPolicy.self,
                forKey: .cloudFallbackPolicy
            ) ?? .disabled
        }
        vertexFastRateLimitFailover = try container.decodeIfPresent(
            Bool.self,
            forKey: .vertexFastRateLimitFailover
        ) ?? true
        silenceAwareCloudSegmentation = try container.decodeIfPresent(
            Bool.self,
            forKey: .silenceAwareCloudSegmentation
        ) ?? true
        localSilenceAwareSegmentation = try container.decodeIfPresent(
            Bool.self,
            forKey: .localSilenceAwareSegmentation
        ) ?? false
        customGCloudPath = try container.decodeIfPresent(String.self, forKey: .customGCloudPath)
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(schemaVersion, forKey: .schemaVersion)
        try container.encode(defaultOutputDirectory, forKey: .defaultOutputDirectory)
        try container.encode(outputLocationMode, forKey: .outputLocationMode)
        try container.encodeIfPresent(lastInputDirectory, forKey: .lastInputDirectory)
        try container.encodeIfPresent(lastOutputDirectory, forKey: .lastOutputDirectory)
        try container.encodeIfPresent(lastSelectedGlossaryID, forKey: .lastSelectedGlossaryID)
        try container.encode(lastTemporaryTerms, forKey: .lastTemporaryTerms)
        try container.encode(selectedModels, forKey: .selectedModels)
        try container.encode(autoStartAfterSelection, forKey: .autoStartAfterSelection)
        try container.encode(revealInFinderWhenCompleted, forKey: .revealInFinderWhenCompleted)
        try container.encode(openTextWhenCompleted, forKey: .openTextWhenCompleted)
        try container.encode(showNotificationWhenCompleted, forKey: .showNotificationWhenCompleted)
        try container.encode(keepRawTranscript, forKey: .keepRawTranscript)
        try container.encodeIfPresent(outputFilenameSuffix, forKey: .outputFilenameSuffix)
        try container.encodeIfPresent(rawFilenameSuffix, forKey: .rawFilenameSuffix)
        try container.encode(recentJobLimit, forKey: .recentJobLimit)
        try container.encode(developerMode, forKey: .developerMode)
        try container.encodeIfPresent(customPythonPath, forKey: .customPythonPath)
        try container.encodeIfPresent(customHelperPath, forKey: .customHelperPath)
        try container.encode(hasCompletedOnboarding, forKey: .hasCompletedOnboarding)
        try container.encode(backendType, forKey: .backendType)
        if backendType == .openAI || openAI != OpenAIOptions() { try container.encode(openAI, forKey: .openAI) }
        // googleAIStudioAPIKey is intentionally stored only in Keychain.
        try container.encode(googleAIStudioModelID, forKey: .googleAIStudioModelID)
        try container.encodeIfPresent(vertexAIProjectID, forKey: .vertexAIProjectID)
        try container.encode(vertexAILocation, forKey: .vertexAILocation)
        try container.encode(vertexAIModelID, forKey: .vertexAIModelID)
        try container.encodeIfPresent(vertexAIGCSBucket, forKey: .vertexAIGCSBucket)
        try container.encode(vertexAIIncludeSummary, forKey: .vertexAIIncludeSummary)
        try container.encode(legacyGeminiThinkingLevel, forKey: .geminiThinkingLevel)
        try container.encode(geminiThinkingLevelsByModel, forKey: .geminiThinkingLevelsByModel)
        try container.encode(cloudFallbackPolicy, forKey: .cloudFallbackPolicy)
        try container.encode(vertexFastRateLimitFailover, forKey: .vertexFastRateLimitFailover)
        try container.encode(
            silenceAwareCloudSegmentation,
            forKey: .silenceAwareCloudSegmentation
        )
        try container.encode(
            localSilenceAwareSegmentation,
            forKey: .localSilenceAwareSegmentation
        )
        try container.encodeIfPresent(customGCloudPath, forKey: .customGCloudPath)
    }

    public var resolvedOutputFilenameSuffix: String {
        OutputNameBuilder.sanitizedSuffix(
            outputFilenameSuffix,
            fallback: OutputNameBuilder.defaultFinalSuffix
        )
    }

    public var resolvedRawFilenameSuffix: String {
        OutputNameBuilder.sanitizedSuffix(
            rawFilenameSuffix,
            fallback: OutputNameBuilder.defaultRawSuffix
        )
    }

    public static func defaultValue(
        fileManager: FileManager = .default,
        developerMode: Bool = false
    ) -> AppSettings {
        let documents = fileManager.urls(for: .documentDirectory, in: .userDomainMask).first
            ?? fileManager.homeDirectoryForCurrentUser.appendingPathComponent("Documents")
        let output = documents
            .appendingPathComponent("record-to-text", isDirectory: true)
            .appendingPathComponent("轉出的文字", isDirectory: true)

        return AppSettings(
            defaultOutputDirectory: output.path,
            developerMode: developerMode
        )
    }

    public var selectedModelID: String {
        selectedModels[CPUArchitecture.current.rawValue]
            ?? ASRModelDescriptor.currentDefault.id
    }

    private static let retiredLegacyPresetModelIDs: Set<String> = [
        "gemini-3.8-flash",
        "gemini-3.7-flash",
        "gemini-3.6-flash",
        "gemini-3.1-pro-preview",
        "gemini-3.5-transcribe"
    ]

    /// Always migrates models whose dedicated transport has been removed.
    public static func migratedGeminiModelID(_ raw: String) -> String {
        raw == "gemini-3.5-transcribe" ? GeminiModelDescriptor.defaultCloudModelID : raw
    }

    /// One-time migration for schema v1 settings whose selected model was a
    /// retired Gemini 3.x preset. Schema v2+ preserves explicit custom IDs.
    public static func migratedLegacySettingsGeminiModelID(_ raw: String) -> String {
        retiredLegacyPresetModelIDs.contains(raw) ? GeminiModelDescriptor.defaultCloudModelID : raw
    }
}

public struct GlossaryPreset: Codable, Equatable, Identifiable, Sendable {
    public var id: String
    public var name: String
    public var terms: [String]
    public var createdAt: Date
    public var updatedAt: Date

    public init(
        id: String = UUID().uuidString,
        name: String,
        terms: [String],
        createdAt: Date = Date(),
        updatedAt: Date = Date()
    ) {
        self.id = id
        self.name = name
        self.terms = terms
        self.createdAt = createdAt
        self.updatedAt = updatedAt
    }
}

public struct GlossaryCollection: Codable, Equatable, Sendable {
    public var schemaVersion: Int
    public var commonTerms: [String]
    public var glossaries: [GlossaryPreset]

    public init(
        schemaVersion: Int = 1,
        commonTerms: [String] = [],
        glossaries: [GlossaryPreset] = []
    ) {
        self.schemaVersion = schemaVersion
        self.commonTerms = commonTerms
        self.glossaries = glossaries
    }
}

public enum TranscriptionStage: String, Codable, CaseIterable, Sendable {
    case queued
    case validating
    case preparingRuntime
    case downloadingModel
    case convertingAudio
    case loadingModel
    case transcribing
    case convertingTraditionalChinese
    case writingOutput
    case completed
    case failed
    case cancelled
    case interrupted

    public var displayName: String {
        switch self {
        case .queued:
            return "等待中"
        case .validating:
            return "驗證音檔"
        case .preparingRuntime:
            return "準備執行環境"
        case .downloadingModel:
            return "下載模型"
        case .convertingAudio:
            return "轉換音訊"
        case .loadingModel:
            return "載入模型"
        case .transcribing:
            return "轉錄中"
        case .convertingTraditionalChinese:
            return "轉換台灣繁體"
        case .writingOutput:
            return "寫入文字檔"
        case .completed:
            return "完成"
        case .failed:
            return "失敗"
        case .cancelled:
            return "已取消"
        case .interrupted:
            return "上次工作被中斷"
        }
    }

    public var isTerminal: Bool {
        switch self {
        case .completed, .failed, .cancelled, .interrupted:
            return true
        default:
            return false
        }
    }
}

public struct JobSnapshot: Codable, Equatable, Sendable {
    private enum CodingKeys: String, CodingKey {
        case modelID
        case modelRevision
        case language
        case glossaryID
        case glossaryName
        case terms
        case termSources
        case prompt
        case cloudRecordingContext
        case outputLocationMode
        case outputDirectory
        case keepRawTranscript
        case outputFilenameSuffix
        case rawFilenameSuffix
        case backendType, openAI
        // Decode-only migration key. `encode(to:)` deliberately omits it.
        case googleAIStudioAPIKey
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
        // Legacy runtime-selection keys are intentionally ignored. Runtime
        // paths and the Developer Runtime consent are live authorization, not
        // immutable transcription semantics.
        case developerMode
        case customPythonPath
        case customHelperPath
        case customGCloudPath
        case runtimeSettingsCaptured
    }

    public let modelID: String
    public let modelRevision: String?
    public let language: String
    public let glossaryID: String?
    public let glossaryName: String?
    public private(set) var terms: [String]
    public private(set) var termSources: [[String]]?
    public private(set) var prompt: String

    public func sources(for word: String) -> [String] {
        guard let i = terms.firstIndex(of:word) else { return ["本筆"] }
        guard let termSources, termSources.indices.contains(i) else { return ["加入時"] }
        return termSources[i]
    }

    public func revisingAstra(profile: AstraProfile, terms: [String], references: AstraReferences?,
                             sources newSources: [[String]]? = nil) throws -> JobSnapshot {
        guard backendType == .openAI, openAI.mode == .deep, profile.supported else { throw OpenAIError.parameters }
        let effective = try PromptBuilder.build(commonTerms: [], glossaryTerms: terms, temporaryTerms: [])
        var copy = self
        copy.terms = effective.terms
        copy.termSources = newSources ?? effective.terms.map { sources(for: $0) }
        copy.prompt = effective.prompt
        copy.openAI.profile = profile
        copy.openAI.references = references == AstraReferences() ? nil : references
        _ = try AstraRequest.transcription(snapshot:copy,ms:1)
        return copy
    }
    public let cloudRecordingContext: String
    public let outputLocationMode: OutputLocationMode
    public let outputDirectory: String
    public let keepRawTranscript: Bool
    public let outputFilenameSuffix: String
    public let rawFilenameSuffix: String
    public var openAI = OpenAIOptions()
    public let backendType: ASRBackendType
    /// Transient execution credential. This is decoded from legacy ledgers for
    /// migration only and is never encoded into a new ledger.
    public let googleAIStudioAPIKey: String?
    public let googleAIStudioModelID: String
    public let vertexAIProjectID: String?
    public let vertexAILocation: String
    public let vertexAIModelID: String
    public let vertexAIGCSBucket: String?
    public let vertexAIIncludeSummary: Bool
    public let geminiThinkingLevel: GeminiThinkingLevel
    public var geminiThinkingLevelsByModel: [String: GeminiThinkingLevel]?
    public let cloudFallbackPolicy: CloudFallbackPolicy
    public let vertexFastRateLimitFailover: Bool
    public let silenceAwareCloudSegmentation: Bool
    public let localSilenceAwareSegmentation: Bool

    public init(
        modelID: String,
        modelRevision: String? = nil,
        language: String = "Chinese",
        glossaryID: String?,
        glossaryName: String?,
        terms: [String],
        prompt: String,
        termSources: [[String]]? = nil,
        cloudRecordingContext: String = "",
        outputLocationMode: OutputLocationMode,
        outputDirectory: String,
        keepRawTranscript: Bool,
        outputFilenameSuffix: String = OutputNameBuilder.defaultFinalSuffix,
        rawFilenameSuffix: String = OutputNameBuilder.defaultRawSuffix,
        backendType: ASRBackendType = .googleAIStudio,
        googleAIStudioAPIKey: String? = nil,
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
        localSilenceAwareSegmentation: Bool = false
    ) {
        self.modelID = modelID
        self.modelRevision = modelRevision
        self.language = language
        self.glossaryID = glossaryID
        self.glossaryName = glossaryName
        self.terms = terms
        self.termSources = termSources
        self.prompt = prompt
        self.cloudRecordingContext = cloudRecordingContext
        self.outputLocationMode = outputLocationMode
        self.outputDirectory = outputDirectory
        self.keepRawTranscript = keepRawTranscript
        self.outputFilenameSuffix = OutputNameBuilder.sanitizedSuffix(
            outputFilenameSuffix,
            fallback: OutputNameBuilder.defaultFinalSuffix
        )
        self.rawFilenameSuffix = OutputNameBuilder.sanitizedSuffix(
            rawFilenameSuffix,
            fallback: OutputNameBuilder.defaultRawSuffix
        )
        self.backendType = backendType
        self.googleAIStudioAPIKey = googleAIStudioAPIKey
        self.googleAIStudioModelID = AppSettings.migratedGeminiModelID(googleAIStudioModelID)
        self.vertexAIProjectID = vertexAIProjectID
        self.vertexAILocation = vertexAILocation
        self.vertexAIModelID = AppSettings.migratedGeminiModelID(vertexAIModelID)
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
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        modelID = try container.decode(String.self, forKey: .modelID)
        modelRevision = try container.decodeIfPresent(String.self, forKey: .modelRevision)
        language = try container.decodeIfPresent(String.self, forKey: .language) ?? "Chinese"
        glossaryID = try container.decodeIfPresent(String.self, forKey: .glossaryID)
        glossaryName = try container.decodeIfPresent(String.self, forKey: .glossaryName)
        terms = try container.decode([String].self, forKey: .terms)
        termSources = try container.decodeIfPresent([[String]].self, forKey: .termSources)
        prompt = try container.decode(String.self, forKey: .prompt)
        cloudRecordingContext = try container.decodeIfPresent(String.self, forKey: .cloudRecordingContext) ?? ""
        outputLocationMode = try container.decode(
            OutputLocationMode.self,
            forKey: .outputLocationMode
        )
        outputDirectory = try container.decode(String.self, forKey: .outputDirectory)
        keepRawTranscript = try container.decode(Bool.self, forKey: .keepRawTranscript)
        outputFilenameSuffix = OutputNameBuilder.sanitizedSuffix(
            try container.decodeIfPresent(String.self, forKey: .outputFilenameSuffix),
            fallback: OutputNameBuilder.defaultFinalSuffix
        )
        rawFilenameSuffix = OutputNameBuilder.sanitizedSuffix(
            try container.decodeIfPresent(String.self, forKey: .rawFilenameSuffix),
            fallback: OutputNameBuilder.defaultRawSuffix
        )
        backendType = try container.decodeIfPresent(ASRBackendType.self, forKey: .backendType) ?? .googleAIStudio
        if backendType == .openAI || container.contains(.openAI) {
            openAI = try container.decode(OpenAIOptions.self, forKey: .openAI)
        }
        googleAIStudioAPIKey = try container.decodeIfPresent(String.self, forKey: .googleAIStudioAPIKey)
        googleAIStudioModelID = AppSettings.migratedGeminiModelID(
            try container.decodeIfPresent(String.self, forKey: .googleAIStudioModelID)
                ?? GeminiModelDescriptor.defaultCloudModelID
        )
        vertexAIProjectID = try container.decodeIfPresent(String.self, forKey: .vertexAIProjectID)
        vertexAILocation = try container.decodeIfPresent(String.self, forKey: .vertexAILocation) ?? "global"
        vertexAIModelID = AppSettings.migratedGeminiModelID(
            try container.decodeIfPresent(String.self, forKey: .vertexAIModelID)
                ?? GeminiModelDescriptor.defaultCloudModelID
        )
        vertexAIGCSBucket = try container.decodeIfPresent(String.self, forKey: .vertexAIGCSBucket)
        vertexAIIncludeSummary = try container.decodeIfPresent(Bool.self, forKey: .vertexAIIncludeSummary) ?? false
        geminiThinkingLevel = try container.decodeIfPresent(
            GeminiThinkingLevel.self,
            forKey: .geminiThinkingLevel
        ) ?? .high
        let decodedThinkingByModel = try container.decodeIfPresent(
            [String: GeminiThinkingLevel].self,
            forKey: .geminiThinkingLevelsByModel
        )
        geminiThinkingLevelsByModel = decodedThinkingByModel?.isEmpty == true
            ? nil
            : decodedThinkingByModel
        cloudFallbackPolicy = try container.decodeIfPresent(
            CloudFallbackPolicy.self,
            forKey: .cloudFallbackPolicy
        ) ?? .disabled
        vertexFastRateLimitFailover = try container.decodeIfPresent(
            Bool.self,
            forKey: .vertexFastRateLimitFailover
        ) ?? true
        silenceAwareCloudSegmentation = try container.decodeIfPresent(
            Bool.self,
            forKey: .silenceAwareCloudSegmentation
        ) ?? true
        // §2: a queued snapshot written before this field existed keeps the
        // fixed cut points it was queued with. Defaulting to `true` here would
        // silently re-plan somebody else's already-accepted job.
        localSilenceAwareSegmentation = try container.decodeIfPresent(
            Bool.self,
            forKey: .localSilenceAwareSegmentation
        ) ?? false
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(modelID, forKey: .modelID)
        try container.encodeIfPresent(modelRevision, forKey: .modelRevision)
        try container.encode(language, forKey: .language)
        try container.encodeIfPresent(glossaryID, forKey: .glossaryID)
        try container.encodeIfPresent(glossaryName, forKey: .glossaryName)
        try container.encode(terms, forKey: .terms)
        try container.encodeIfPresent(termSources, forKey: .termSources)
        try container.encode(prompt, forKey: .prompt)
        try container.encode(cloudRecordingContext, forKey: .cloudRecordingContext)
        try container.encode(outputLocationMode, forKey: .outputLocationMode)
        try container.encode(outputDirectory, forKey: .outputDirectory)
        try container.encode(keepRawTranscript, forKey: .keepRawTranscript)
        try container.encode(outputFilenameSuffix, forKey: .outputFilenameSuffix)
        try container.encode(rawFilenameSuffix, forKey: .rawFilenameSuffix)
        try container.encode(backendType, forKey: .backendType)
        if backendType == .openAI || openAI != OpenAIOptions() { try container.encode(openAI, forKey: .openAI) }
        // googleAIStudioAPIKey is intentionally stored only in Keychain.
        try container.encode(googleAIStudioModelID, forKey: .googleAIStudioModelID)
        try container.encodeIfPresent(vertexAIProjectID, forKey: .vertexAIProjectID)
        try container.encode(vertexAILocation, forKey: .vertexAILocation)
        try container.encode(vertexAIModelID, forKey: .vertexAIModelID)
        try container.encodeIfPresent(vertexAIGCSBucket, forKey: .vertexAIGCSBucket)
        try container.encode(vertexAIIncludeSummary, forKey: .vertexAIIncludeSummary)
        try container.encode(geminiThinkingLevel, forKey: .geminiThinkingLevel)
        if let geminiThinkingLevelsByModel, !geminiThinkingLevelsByModel.isEmpty {
            try container.encode(geminiThinkingLevelsByModel, forKey: .geminiThinkingLevelsByModel)
        }
        try container.encode(cloudFallbackPolicy, forKey: .cloudFallbackPolicy)
        try container.encode(vertexFastRateLimitFailover, forKey: .vertexFastRateLimitFailover)
        try container.encode(
            silenceAwareCloudSegmentation,
            forKey: .silenceAwareCloudSegmentation
        )
        try container.encode(
            localSilenceAwareSegmentation,
            forKey: .localSilenceAwareSegmentation
        )
    }

    /// Returns a copy suitable for transient execution. The credential remains
    /// excluded from Codable output even while present in memory.
    public func configured(_ options: OpenAIOptions) -> JobSnapshot {
        var result = self
        if backendType == .openAI { result.openAI = options }
        return result
    }

    public func withGoogleAIStudioAPIKey(_ apiKey: String?) -> JobSnapshot {
        JobSnapshot(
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
            backendType: backendType,
            googleAIStudioAPIKey: backendType.google ? apiKey : nil,
            googleAIStudioModelID: googleAIStudioModelID,
            vertexAIProjectID: vertexAIProjectID,
            vertexAILocation: vertexAILocation,
            vertexAIModelID: vertexAIModelID,
            vertexAIGCSBucket: vertexAIGCSBucket,
            vertexAIIncludeSummary: vertexAIIncludeSummary,
            geminiThinkingLevel: geminiThinkingLevel,
            geminiThinkingLevelsByModel: geminiThinkingLevelsByModel,
            cloudFallbackPolicy: cloudFallbackPolicy,
            vertexFastRateLimitFailover: vertexFastRateLimitFailover,
            silenceAwareCloudSegmentation: silenceAwareCloudSegmentation,
            localSilenceAwareSegmentation: localSilenceAwareSegmentation
        ).configured(openAI)
    }

    public func effectiveThinkingLevel(forModelID targetModelID: String) -> GeminiThinkingLevel {
        if targetModelID == requestedModelID {
            return GeminiGenerationConfig.resolvedThinkingLevel(geminiThinkingLevel, modelID: targetModelID)
        }
        if let explicitPerModel = geminiThinkingLevelsByModel?[targetModelID] {
            return GeminiGenerationConfig.resolvedThinkingLevel(explicitPerModel, modelID: targetModelID)
        }
        return GeminiGenerationConfig.resolvedThinkingLevel(
            GeminiGenerationConfig.defaultThinkingLevel(modelID: targetModelID),
            modelID: targetModelID
        )
    }
}

public extension AppSettings {
    /// Applies immutable transcription choices captured by a queued job while
    /// retaining current authorization and executable paths. In particular,
    /// Developer Runtime consent must be revocable and environment repairs
    /// must take effect for work that is already queued.
    func applyingRuntimeConfiguration(from snapshot: JobSnapshot) -> AppSettings {
        var resolved = self
        resolved.backendType = snapshot.backendType
        resolved.openAI = snapshot.openAI
        resolved.selectedModels[CPUArchitecture.current.rawValue] = snapshot.modelID
        resolved.googleAIStudioModelID = snapshot.googleAIStudioModelID
        resolved.vertexAIProjectID = snapshot.vertexAIProjectID
        resolved.vertexAILocation = snapshot.vertexAILocation
        resolved.vertexAIModelID = snapshot.vertexAIModelID
        resolved.vertexAIGCSBucket = snapshot.vertexAIGCSBucket
        resolved.vertexAIIncludeSummary = snapshot.vertexAIIncludeSummary
        resolved.geminiThinkingLevel = snapshot.geminiThinkingLevel
        resolved.cloudFallbackPolicy = snapshot.cloudFallbackPolicy
        resolved.vertexFastRateLimitFailover = snapshot.vertexFastRateLimitFailover
        resolved.silenceAwareCloudSegmentation =
            snapshot.silenceAwareCloudSegmentation
        resolved.localSilenceAwareSegmentation =
            snapshot.localSilenceAwareSegmentation
        return resolved
    }
}

public struct TranscriptionSourceSlice: Codable, Equatable, Sendable {
    public let startSeconds: Double
    public let durationSeconds: Double
    public let partIndex: Int
    public let partCount: Int

    public init(
        startSeconds: Double,
        durationSeconds: Double,
        partIndex: Int,
        partCount: Int
    ) {
        self.startSeconds = startSeconds
        self.durationSeconds = durationSeconds
        self.partIndex = partIndex
        self.partCount = partCount
    }

    public var endSeconds: Double {
        startSeconds + durationSeconds
    }

    public var displayName: String {
        "第 \(partIndex)／\(partCount) 段"
    }

    public static func splitInHalf(
        durationSeconds: Double
    ) -> [TranscriptionSourceSlice] {
        let midpoint = durationSeconds / 2
        return [
            TranscriptionSourceSlice(
                startSeconds: 0,
                durationSeconds: midpoint,
                partIndex: 1,
                partCount: 2
            ),
            TranscriptionSourceSlice(
                startSeconds: midpoint,
                durationSeconds: durationSeconds - midpoint,
                partIndex: 2,
                partCount: 2
            )
        ]
    }

    public func validate(sourceDuration: Double) throws {
        guard
            sourceDuration.isFinite,
            sourceDuration > 0,
            startSeconds.isFinite,
            durationSeconds.isFinite,
            startSeconds >= 0,
            durationSeconds > 0,
            partCount >= 2,
            partIndex >= 1,
            partIndex <= partCount,
            endSeconds <= sourceDuration + 0.5
        else {
            throw TranscriptionSourceSliceError.invalid(
                startSeconds: startSeconds,
                durationSeconds: durationSeconds,
                sourceDuration: sourceDuration
            )
        }
    }
}

public enum TranscriptionSourceSliceError: LocalizedError, Equatable {
    case invalid(startSeconds: Double, durationSeconds: Double, sourceDuration: Double)

    public var errorDescription: String? {
        switch self {
        case let .invalid(startSeconds, durationSeconds, sourceDuration):
            return String(
                format: "來源切片無效：起點 %.3f 秒、長度 %.3f 秒，音檔長度 %.3f 秒。",
                startSeconds,
                durationSeconds,
                sourceDuration
            )
        }
    }
}

public struct JobFailure: Codable, Equatable, Sendable {
    public let stage: TranscriptionStage
    public let userMessage: String
    public let technicalDetails: String
    public let recoverable: Bool
    public let recoveryDirectory: String?
    public let partialTranscriptPath: String?
    public let cloudDiagnostic: CloudFailureDiagnostic?

    public init(
        stage: TranscriptionStage,
        userMessage: String,
        technicalDetails: String,
        recoverable: Bool,
        recoveryDirectory: String? = nil,
        partialTranscriptPath: String? = nil,
        cloudDiagnostic: CloudFailureDiagnostic? = nil
    ) {
        self.stage = stage
        self.userMessage = userMessage
        self.technicalDetails = technicalDetails
        self.recoverable = recoverable
        self.recoveryDirectory = recoveryDirectory
        self.partialTranscriptPath = partialTranscriptPath
        self.cloudDiagnostic = cloudDiagnostic
    }
}

public enum OutputCompleteness: String, Codable, Equatable, Sendable {
    case complete, hasGaps, unknown

    public var completionLabel: String {
        switch self {
        case .complete: return "完成"
        case .hasGaps: return "完成（含缺口）"
        case .unknown: return "完成"
        }
    }
}

public struct TranscriptionJob: Codable, Equatable, Identifiable, Sendable {
    public var evidence: TranscriptEvidence?
    public let id: UUID
    public let sourcePath: String
    public var snapshot: JobSnapshot
    public let sourceSlice: TranscriptionSourceSlice?
    public var stage: TranscriptionStage
    public var progressCurrent: Double?
    public var progressTotal: Double?
    public var progressUnit: String?
    public var outputPath: String?
    public var rawOutputPath: String?
    public var createdAt: Date
    public var startedAt: Date?
    public var completedAt: Date?
    public var failure: JobFailure?
    public var logLines: [String]
    public var cloudSegmentMetadata: [CloudTranscriptionMetadata]?
    public var cloudDiagnostics: CloudJobDiagnostics?
    public var networkRecovery: CloudNetworkRecovery?
    public var serviceRecovery: CloudServiceRecovery?
    public var continuationJobID: UUID?
    public var verifiedRecording: RecordingID?
    public var keepQueuedEngine: Bool?
    public var checkpointOwnerID: UUID?
    public var unverifiedCheckpoint: Bool?
    public var continuationParentJobID: UUID?
    public var continuationPending: Bool?
    /// A completed descendant may be pruned from history. Keep its receipt on
    /// the original row so another click cannot restart paid work from scratch.
    public var continuationCompleted: Bool?
    public var networkContinuationJobID: UUID?
    public var resumeFromRecoveryDirectory: String?
    /// Optional for compatibility with ledgers written before completeness existed.
    public var outputCompleteness: OutputCompleteness?

    public var resolvedOutputCompleteness: OutputCompleteness {
        outputCompleteness ?? (stage == .completed && failure?.stage == .completed ? .hasGaps : .unknown)
    }

    public var hasPendingGapRecovery: Bool {
        stage == .completed && resolvedOutputCompleteness == .hasGaps
            && failure?.recoverable == true
            && (failure?.recoveryDirectory != nil || cloudDiagnostics?.omissionNotice != nil)
    }

    public init(
        id: UUID = UUID(),
        sourcePath: String,
        snapshot: JobSnapshot,
        sourceSlice: TranscriptionSourceSlice? = nil,
        stage: TranscriptionStage = .queued,
        createdAt: Date = Date(),
        cloudSegmentMetadata: [CloudTranscriptionMetadata]? = nil,
        resumeFromRecoveryDirectory: String? = nil
    ) {
        self.id = id
        self.sourcePath = sourcePath
        self.snapshot = snapshot
        self.sourceSlice = sourceSlice
        self.stage = stage
        self.progressCurrent = nil
        self.progressTotal = nil
        self.progressUnit = nil
        self.outputPath = nil
        self.rawOutputPath = nil
        self.createdAt = createdAt
        self.startedAt = nil
        self.completedAt = nil
        self.failure = nil
        self.logLines = []
        self.cloudSegmentMetadata = cloudSegmentMetadata
        self.cloudDiagnostics = nil
        self.resumeFromRecoveryDirectory = resumeFromRecoveryDirectory
        self.outputCompleteness = nil
    }

    public var sourceURL: URL {
        URL(fileURLWithPath: sourcePath)
    }

    public var displayName: String {
        guard let sourceSlice else {
            return sourceURL.lastPathComponent
        }
        return "\(sourceURL.lastPathComponent) · \(sourceSlice.displayName)"
    }
}

public struct RecentJobSummary: Codable, Equatable, Identifiable, Sendable {
    public var evidence: TranscriptEvidence?
    public var astraProfile: AstraProfile?
    public var astraUsageIncomplete: Bool?
    public let id: UUID
    public let sourcePath: String
    public let sourceSlice: TranscriptionSourceSlice?
    public let outputPath: String?
    public let stage: TranscriptionStage
    public let startedAt: Date?
    public let completedAt: Date?
    public let modelID: String
    public let glossaryName: String?
    public let backendType: ASRBackendType?
    public let effectiveModelIDs: [String]?
    public let effectiveBackendTypes: [ASRBackendType]?
    public let cloudUsage: CloudUsageMetadata?
    public let cloudEstimatedCostUSD: Double?
    public let cloudRetryCount: Int?
    public let cloudFallbackUsed: Bool?
    public let outputCompleteness: OutputCompleteness?
    public let outputGapReason: String?
    public let cloudDiagnostics: CloudJobDiagnostics?

    public var resolvedOutputCompleteness: OutputCompleteness {
        outputCompleteness ?? .unknown
    }

    public init(
        id: UUID,
        sourcePath: String,
        sourceSlice: TranscriptionSourceSlice? = nil,
        outputPath: String?,
        stage: TranscriptionStage,
        startedAt: Date?,
        completedAt: Date?,
        modelID: String,
        glossaryName: String?,
        backendType: ASRBackendType? = nil,
        effectiveModelIDs: [String]? = nil,
        effectiveBackendTypes: [ASRBackendType]? = nil,
        cloudUsage: CloudUsageMetadata? = nil,
        cloudEstimatedCostUSD: Double? = nil,
        cloudRetryCount: Int? = nil,
        cloudFallbackUsed: Bool? = nil,
        outputCompleteness: OutputCompleteness? = nil,
        outputGapReason: String? = nil,
        cloudDiagnostics: CloudJobDiagnostics? = nil
    ) {
        self.id = id
        self.sourcePath = sourcePath
        self.sourceSlice = sourceSlice
        self.outputPath = outputPath
        self.stage = stage
        self.startedAt = startedAt
        self.completedAt = completedAt
        self.modelID = modelID
        self.glossaryName = glossaryName
        self.backendType = backendType
        self.effectiveModelIDs = effectiveModelIDs
        self.effectiveBackendTypes = effectiveBackendTypes
        self.cloudUsage = cloudUsage
        self.cloudEstimatedCostUSD = cloudEstimatedCostUSD
        self.cloudRetryCount = cloudRetryCount
        self.cloudFallbackUsed = cloudFallbackUsed
        self.outputCompleteness = outputCompleteness
        self.outputGapReason = outputGapReason
        self.cloudDiagnostics = cloudDiagnostics
    }

    public init(job: TranscriptionJob) {
        let cloudMetadata = job.resolvedCloudSegmentMetadata
        let completeness = job.resolvedOutputCompleteness
        let uniqueModels = cloudMetadata.isEmpty
            ? []
            : CloudTranscriptionMetadataAggregator.uniqueEffectiveModelIDs(cloudMetadata)
        let uniqueBackends = cloudMetadata.isEmpty
            ? []
            : CloudTranscriptionMetadataAggregator.uniqueEffectiveBackendTypes(
                cloudMetadata,
                defaultBackend: job.snapshot.backendType
            )
        self.init(
            id: job.id,
            sourcePath: job.sourcePath,
            sourceSlice: job.sourceSlice,
            outputPath: job.outputPath,
            stage: job.stage,
            startedAt: job.startedAt,
            completedAt: job.completedAt,
            modelID: job.snapshot.requestedModelID,
            glossaryName: job.snapshot.glossaryName,
            backendType: job.snapshot.backendType,
            effectiveModelIDs: uniqueModels.isEmpty ? nil : uniqueModels,
            effectiveBackendTypes: uniqueBackends.isEmpty ? nil : uniqueBackends,
            cloudUsage: cloudMetadata.isEmpty
                ? nil
                : CloudTranscriptionMetadataAggregator
                    .totalUsage(cloudMetadata),
            cloudEstimatedCostUSD: cloudMetadata.isEmpty
                ? nil
                : CloudTranscriptionMetadataAggregator
                    .totalEstimatedCostUSD(cloudMetadata),
            cloudRetryCount: cloudMetadata.isEmpty
                ? nil
                : CloudTranscriptionMetadataAggregator
                    .totalRetryCount(cloudMetadata),
            cloudFallbackUsed: cloudMetadata.isEmpty
                ? nil
                : cloudMetadata.contains(where: \.usedFallback),
            outputCompleteness: completeness,
            outputGapReason: completeness == .hasGaps ? job.failure?.userMessage : nil,
            cloudDiagnostics: job.cloudDiagnostics
        )
        evidence = job.evidence
        if job.snapshot.backendType == .openAI, job.snapshot.openAI.mode == .deep {
            astraProfile = job.snapshot.openAI.profile
            astraUsageIncomplete = cloudMetadata.contains { $0.usage?.hasFullAstraUsage != true }
        }
    }

    public var displayName: String {
        let name = URL(fileURLWithPath: sourcePath).lastPathComponent
        guard let sourceSlice else {
            return name
        }
        return "\(name) · \(sourceSlice.displayName)"
    }

    public func fileStatus(
        fileExists: (String) -> Bool = { FileManager.default.fileExists(atPath: $0) }
    ) -> RecentJobFileStatus {
        let sourceExists = fileExists(sourcePath)
        let outputRequired = stage == .completed
        let outputExists = outputPath.map(fileExists) ?? false

        switch (sourceExists, outputRequired, outputExists) {
        case (false, true, false):
            return .sourceAndOutputMissing
        case (false, _, _):
            return .sourceMissing
        case (true, true, false):
            return .outputMissing
        default:
            return .available
        }
    }

    public func statusWithCompletionTime(
        now: Date = Date(),
        calendar: Calendar = .current
    ) -> String {
        guard stage == .completed else { return stage.displayName }
        let label = resolvedOutputCompleteness.completionLabel
        guard let date = completedAt ?? startedAt else {
            return label
        }
        let timeString = Self.formatCompletionDate(date, now: now, calendar: calendar)
        return "\(label) \(timeString)"
    }

    public static func formatCompletionDate(
        _ date: Date,
        now: Date = Date(),
        calendar: Calendar = .current
    ) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "zh_Hant_TW")
        formatter.timeZone = calendar.timeZone
        if calendar.isDate(date, inSameDayAs: now) {
            formatter.dateFormat = "HH:mm"
        } else if calendar.isDate(date, equalTo: now, toGranularity: .year) {
            formatter.dateFormat = "M/d"
        } else {
            formatter.dateFormat = "yyyy/M/d"
        }
        return formatter.string(from: date)
    }
}

public extension TranscriptionJob {
    func statusWithCompletionTime(
        now: Date = Date(),
        calendar: Calendar = .current
    ) -> String {
        guard stage == .completed else { return stage.displayName }
        let label = resolvedOutputCompleteness.completionLabel
        guard let date = completedAt ?? startedAt else {
            return label
        }
        let timeString = RecentJobSummary.formatCompletionDate(date, now: now, calendar: calendar)
        return "\(label) \(timeString)"
    }
}

public enum RecentJobFileStatus: String, Codable, Equatable, Sendable {
    case available
    case sourceMissing
    case outputMissing
    case sourceAndOutputMissing

    public var displayName: String? {
        switch self {
        case .available:
            return nil
        case .sourceMissing:
            return "來源音檔已移動或刪除"
        case .outputMissing:
            return "輸出文字檔已移動或刪除"
        case .sourceAndOutputMissing:
            return "來源與輸出檔都找不到"
        }
    }
}

public struct RecentJobCollection: Codable, Equatable, Sendable {
    private enum CodingKeys: String, CodingKey { case revision, schemaVersion, jobs }
    public init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        revision = try values.decodeIfPresent(UInt64.self, forKey: .revision) ?? 0
        schemaVersion = try values.decodeIfPresent(Int.self, forKey: .schemaVersion) ?? 1
        jobs = try values.decode([RecentJobSummary].self, forKey: .jobs)
    }
    public var revision: UInt64 = 0
    public var schemaVersion: Int
    public var jobs: [RecentJobSummary]

    public init(schemaVersion: Int = 1, jobs: [RecentJobSummary] = []) {
        self.schemaVersion = schemaVersion
        self.jobs = jobs
    }
}

public struct JobLedgerCollection: Codable, Equatable, Sendable {
    private enum CodingKeys: String, CodingKey { case revision, schemaVersion, jobs }
    public init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        revision = try values.decodeIfPresent(UInt64.self, forKey: .revision) ?? 0
        schemaVersion = try values.decodeIfPresent(Int.self, forKey: .schemaVersion) ?? 1
        jobs = try values.decode([TranscriptionJob].self, forKey: .jobs)
    }
    public var revision: UInt64 = 0
    public var schemaVersion: Int
    public var jobs: [TranscriptionJob]

    public init(schemaVersion: Int = 1, jobs: [TranscriptionJob] = []) {
        self.schemaVersion = schemaVersion
        self.jobs = jobs
    }
}

public struct RuntimeManifest: Codable, Equatable, Sendable {
    public struct Components: Codable, Equatable, Sendable {
        public let python: String
        public let mlxAudio: String?
        public let transformers: String?
        public let ffmpeg: String
        public let openCC: String

        public init(
            python: String,
            mlxAudio: String? = nil,
            transformers: String? = nil,
            ffmpeg: String,
            openCC: String
        ) {
            self.python = python
            self.mlxAudio = mlxAudio
            self.transformers = transformers
            self.ffmpeg = ffmpeg
            self.openCC = openCC
        }
    }

    public let schemaVersion: Int
    public let runtimeVersion: String
    public let architecture: CPUArchitecture
    public let minimumOS: String
    public let downloadURL: URL
    public let sha256: String
    public let downloadSize: Int64
    public let teamIdentifier: String
    public let components: Components

    public init(
        schemaVersion: Int = 1,
        runtimeVersion: String,
        architecture: CPUArchitecture,
        minimumOS: String,
        downloadURL: URL,
        sha256: String,
        downloadSize: Int64,
        teamIdentifier: String,
        components: Components
    ) {
        self.schemaVersion = schemaVersion
        self.runtimeVersion = runtimeVersion
        self.architecture = architecture
        self.minimumOS = minimumOS
        self.downloadURL = downloadURL
        self.sha256 = sha256
        self.downloadSize = downloadSize
        self.teamIdentifier = teamIdentifier
        self.components = components
    }
}

public struct AudioMetadata: Codable, Equatable, Sendable {
    public let duration: Double
    public let codecName: String
    public let sampleRate: Int
    public let channels: Int

    public init(duration: Double, codecName: String, sampleRate: Int, channels: Int) {
        self.duration = duration
        self.codecName = codecName
        self.sampleRate = sampleRate
        self.channels = channels
    }

    public var estimatedPCMBytes: Int64 {
        Int64(max(duration, 0) * 16_000 * 2) + 16 * 1_024 * 1_024
    }
}

public struct PipelineResult: Codable, Equatable, Sendable {
    public var evidence: TranscriptEvidence?
    public let outputURL: URL
    public let rawOutputURL: URL?
    public let duration: TimeInterval
    public let containsSkippedAudio: Bool
    public let cloudSegmentMetadata: [CloudTranscriptionMetadata]
    public let incompleteCloudSegmentIndices: [Int]
    public let recoveryDirectory: URL?
    public let cloudDiagnostics: CloudJobDiagnostics?

    public init(
        outputURL: URL,
        rawOutputURL: URL?,
        duration: TimeInterval,
        containsSkippedAudio: Bool = false,
        cloudSegmentMetadata: [CloudTranscriptionMetadata] = [],
        incompleteCloudSegmentIndices: [Int] = [],
        recoveryDirectory: URL? = nil,
        cloudDiagnostics: CloudJobDiagnostics? = nil,
        evidence: TranscriptEvidence? = nil
    ) {
        self.evidence = evidence
        self.outputURL = outputURL
        self.rawOutputURL = rawOutputURL
        self.duration = duration
        self.containsSkippedAudio = containsSkippedAudio
        self.cloudSegmentMetadata = cloudSegmentMetadata
        self.incompleteCloudSegmentIndices = incompleteCloudSegmentIndices
        self.recoveryDirectory = recoveryDirectory
        self.cloudDiagnostics = cloudDiagnostics
    }
}

public extension PipelineResult {
    /// What the published transcript is missing or may be missing.
    var gapMessage: String? {
        guard containsSkippedAudio else { return nil }
        var parts: [String] = []
        if !incompleteCloudSegmentIndices.isEmpty {
            let labels = incompleteCloudSegmentIndices.map(String.init).joined(separator: "、")
            parts.append("其餘片段已完成；第 \(labels) 段遭 Google 內容安全政策攔截，已在逐字稿標出缺口。")
        }
        if let omission = cloudDiagnostics?.omissionNotice { parts.append(omission) }
        return parts.isEmpty ? "稿件含因 token 上限跳過的音訊；請查看逐字稿中的缺口標記。" : parts.joined()
    }
}

public enum PipelineUpdate: Sendable {
    case networkRecovery(CloudNetworkRecovery?)
    case serviceRecovery(CloudServiceRecovery?)
    case stage(TranscriptionStage)
    case progress(current: Double, total: Double, unit: String)
    case log(level: String, message: String)
    case warning(code: String, message: String)
}
