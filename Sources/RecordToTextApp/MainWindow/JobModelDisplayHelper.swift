import Foundation
import RecordToTextCore

/// UI-only human-friendly backend, model, and duration formatters.
/// Never mutates Core persistence contracts or `JobDebugClipboard` output.
enum JobModelDisplayHelper {
    static func shortBackendName(_ backend: ASRBackendType) -> String {
        switch backend {
        case .googleAIStudio:
            return "AI Studio"
        case .vertexAI:
            return "Vertex AI"
        case .openAI: return "OpenAI"
        case .localQwen:
            return "本機 Qwen"
        }
    }

    static func backendIcon(_ backend: ASRBackendType) -> String {
        switch backend {
        case .openAI: return "cloud.fill"
        case .localQwen:
            return CPUArchitecture.current == .x86_64 ? "cpu" : "apple.logo"
        case .googleAIStudio, .vertexAI:
            return "cloud.fill"
        }
    }

    private static let legacyCloudDisplayNames: [String: String] = [
        "gemini-3.8-flash": "Gemini 3.8 Flash",
        "gemini-3.7-flash": "Gemini 3.7 Flash",
        "gemini-3.6-flash": "Gemini 3.6 Flash",
        "gemini-3.1-pro-preview": "Gemini 3.1 Pro",
        "gemini-3.5-transcribe": "Gemini 3.5 Transcribe"
    ]

    static func shortModelName(modelID: String, backend: ASRBackendType?) -> String {
        if backend == .localQwen {
            return ASRModelDescriptor.descriptor(id: modelID)?.displayName ?? modelID
        }
        if let preset = GeminiModelDescriptor.presetModels.first(where: { $0.id == modelID }) {
            return preset.displayName
        }
        if let legacy = legacyCloudDisplayNames[modelID] {
            return legacy
        }
        if let local = ASRModelDescriptor.descriptor(id: modelID) {
            return local.displayName
        }
        return modelID
    }

    static func currentModelShortName(_ settings: AppSettings) -> String {
        switch settings.backendType {
        case .googleAIStudio:
            return shortModelName(modelID: settings.googleAIStudioModelID, backend: .googleAIStudio)
        case .vertexAI:
            return shortModelName(modelID: settings.vertexAIModelID, backend: .vertexAI)
        case .openAI: return settings.openAI.mode.label
        case .localQwen:
            return shortModelName(modelID: settings.selectedModelID, backend: .localQwen)
        }
    }

    static func currentEngineSummary(_ settings: AppSettings) -> String {
        "\(shortBackendName(settings.backendType)) · \(currentModelShortName(settings))"
    }

    static func supportedThinkingLevels(_ settings: AppSettings) -> [GeminiThinkingLevel] {
        guard settings.backendType.google else {
            return []
        }
        return GeminiGenerationConfig.supportedThinkingLevels(modelID: settings.selectedGeminiModelID)
    }

    static func currentThinkingBadgeText(_ settings: AppSettings) -> String? {
        guard !supportedThinkingLevels(settings).isEmpty else {
            return nil
        }
        return "思考：\(settings.geminiThinkingLevel.shortDisplayName)"
    }

    static func currentEngineWithThinkingSummary(_ settings: AppSettings) -> String {
        let base = currentEngineSummary(settings)
        guard let thinking = currentThinkingBadgeText(settings) else {
            return base
        }
        return "\(base) · \(thinking)"
    }

    static func thinkingBadgeText(for snapshot: JobSnapshot) -> String? {
        guard snapshot.backendType.google else {
            return nil
        }
        let modelID = snapshot.requestedModelID
        guard !GeminiGenerationConfig.supportedThinkingLevels(modelID: modelID).isEmpty else {
            return nil
        }
        let resolved = GeminiGenerationConfig.resolvedThinkingLevel(
            snapshot.geminiThinkingLevel,
            modelID: modelID
        )
        return "思考：\(resolved.shortDisplayName)"
    }

    static func choiceMenuTitle(_ choice: QuickTranscriptionChoice) -> String {
        switch choice {
        case .openAIText: return OpenAIMode.standard.label
        case .openAIDeep: return OpenAIMode.deep.label
        case .qwen3ASR1_7B8bit:
            return "Qwen3-ASR 1.7B 8-bit"
        case .qwen3ASR1_7BBF16:
            return "Qwen3-ASR 1.7B BF16"
        case .qwen3ASR0_6B8bit:
            return "Qwen3-ASR 0.6B 8-bit"
        case .aiStudioGemini4Neon, .vertexGemini4Neon:
            return "Gemini 4 Neon"
        case .aiStudioGemini4Hydrogen, .vertexGemini4Hydrogen:
            return "Gemini 4 Hydrogen"
        case .aiStudioGemini4Carbon, .vertexGemini4Carbon:
            return "Gemini 4 Carbon"
        case .aiStudioGemini4Argon, .vertexGemini4Argon:
            return "Gemini 4 Argon"
        }
    }

    static func displayModelLabel(for job: TranscriptionJob) -> String {
        let backend = job.snapshot.backendType
        if backend == .localQwen {
            return shortModelName(modelID: job.snapshot.modelID, backend: .localQwen)
        }
        let requested = job.snapshot.requestedModelID
        let effective = CloudTranscriptionMetadataAggregator.uniqueEffectiveModelIDs(
            job.resolvedCloudSegmentMetadata
        )
        return formatCloudModelLabel(
            requestedModelID: requested,
            effectiveModelIDs: effective,
            backend: backend
        )
    }

    static func displayModelLabel(for summary: RecentJobSummary) -> String {
        if summary.backendType == .localQwen {
            return shortModelName(modelID: summary.modelID, backend: .localQwen)
        }
        return formatCloudModelLabel(
            requestedModelID: summary.modelID,
            effectiveModelIDs: summary.effectiveModelIDs ?? [],
            backend: summary.backendType
        )
    }

    static func displayBackendAndModel(for job: TranscriptionJob) -> String {
        let model = displayModelLabel(for: job)
        guard job.snapshot.backendType != .localQwen else {
            return "\(shortBackendName(.localQwen)) · \(model)"
        }
        let effectiveBackends = CloudTranscriptionMetadataAggregator.uniqueEffectiveBackendTypes(
            job.resolvedCloudSegmentMetadata,
            defaultBackend: job.snapshot.backendType
        )
        let backendLabel = formatCloudBackendLabel(
            requestedBackend: job.snapshot.backendType,
            effectiveBackends: effectiveBackends
        )
        return "\(backendLabel) · \(model)"
    }

    static func displayBackendAndModel(for summary: RecentJobSummary) -> String {
        let model = displayModelLabel(for: summary)
        guard let backend = summary.backendType else {
            return model
        }
        guard backend != .localQwen else {
            return "\(shortBackendName(.localQwen)) · \(model)"
        }
        let backendLabel = formatCloudBackendLabel(
            requestedBackend: backend,
            effectiveBackends: summary.effectiveBackendTypes ?? []
        )
        return "\(backendLabel) · \(model)"
    }

    static func fallbackTooltip(for job: TranscriptionJob) -> String? {
        guard job.snapshot.backendType != .localQwen else { return nil }
        let metadata = job.resolvedCloudSegmentMetadata
        let effectiveModels = CloudTranscriptionMetadataAggregator.uniqueEffectiveModelIDs(metadata)
        let effectiveBackends = CloudTranscriptionMetadataAggregator.uniqueEffectiveBackendTypes(
            metadata,
            defaultBackend: job.snapshot.backendType
        )
        let modelSwitched = !effectiveModels.isEmpty && effectiveModels != [job.snapshot.requestedModelID]
        let backendSwitched = !effectiveBackends.isEmpty && effectiveBackends != [job.snapshot.backendType]
        guard modelSwitched || backendSwitched else {
            return nil
        }
        if !backendSwitched {
            return job.cloudModelSummary
        }
        let requestedBackendName = shortBackendName(job.snapshot.backendType)
        let actualBackendsName = effectiveBackends.map(shortBackendName).joined(separator: "、")
        if modelSwitched, let modelSummary = job.cloudModelSummary {
            return "原定後端：\(requestedBackendName)；實際後端：\(actualBackendsName)（\(modelSummary)）"
        }
        return "原定後端：\(requestedBackendName)；實際後端：\(actualBackendsName)（模型：\(job.snapshot.requestedModelID)）"
    }

    static func fallbackTooltip(for summary: RecentJobSummary) -> String? {
        guard let backend = summary.backendType, backend != .localQwen else { return nil }
        let effectiveModels = summary.effectiveModelIDs ?? []
        let effectiveBackends = summary.effectiveBackendTypes ?? []
        let modelSwitched = !effectiveModels.isEmpty && effectiveModels != [summary.modelID]
        let backendSwitched = !effectiveBackends.isEmpty && effectiveBackends != [backend]
        guard modelSwitched || backendSwitched else {
            return nil
        }
        if !backendSwitched {
            return summary.cloudModelSummary
        }
        let requestedBackendName = shortBackendName(backend)
        let actualBackendsName = effectiveBackends.map(shortBackendName).joined(separator: "、")
        if modelSwitched, let modelSummary = summary.cloudModelSummary {
            return "原定後端：\(requestedBackendName)；實際後端：\(actualBackendsName)（\(modelSummary)）"
        }
        return "原定後端：\(requestedBackendName)；實際後端：\(actualBackendsName)（模型：\(summary.modelID)）"
    }

    private static func formatCloudBackendLabel(
        requestedBackend: ASRBackendType,
        effectiveBackends: [ASRBackendType]
    ) -> String {
        guard !effectiveBackends.isEmpty, effectiveBackends != [requestedBackend] else {
            return shortBackendName(requestedBackend)
        }
        if requestedBackend == .vertexAI && effectiveBackends.contains(.googleAIStudio) {
            return effectiveBackends == [.googleAIStudio]
                ? "Vertex AI → AI Studio"
                : "Vertex AI / AI Studio"
        }
        if effectiveBackends.contains(requestedBackend) {
            let others = effectiveBackends
                .filter { $0 != requestedBackend }
                .map(shortBackendName)
                .joined(separator: ", ")
            return "\(shortBackendName(requestedBackend)) / \(others)"
        }
        let targets = effectiveBackends.map(shortBackendName).joined(separator: ", ")
        return "\(shortBackendName(requestedBackend)) → \(targets)"
    }

    static func formattedDuration(startedAt: Date?, completedAt: Date?) -> String? {
        guard let startedAt, let completedAt else { return nil }
        let seconds = completedAt.timeIntervalSince(startedAt)
        guard seconds.isFinite, seconds >= 0 else { return nil }
        let rounded = Int(seconds.rounded())
        if rounded < 1 {
            return "< 1秒"
        }
        let hours = rounded / 3600
        let minutes = (rounded % 3600) / 60
        let secs = rounded % 60
        if hours > 0 {
            return minutes > 0 ? "\(hours)小時\(minutes)分" : "\(hours)小時"
        }
        if minutes > 0 {
            return secs > 0 ? "\(minutes)分\(secs)秒" : "\(minutes)分"
        }
        return "\(secs)秒"
    }

    static func compactOutputFolderSummary(_ settings: AppSettings) -> String {
        switch settings.outputLocationMode {
        case .fixedDirectory:
            let name = URL(fileURLWithPath: settings.defaultOutputDirectory).lastPathComponent
            return name.isEmpty ? settings.defaultOutputDirectory : name
        case .sameAsSource:
            return "與來源同資料夾"
        case .askEveryTime:
            return "每次詢問"
        }
    }

    private static func formatCloudModelLabel(
        requestedModelID: String,
        effectiveModelIDs: [String],
        backend: ASRBackendType?
    ) -> String {
        let requestedDisplay = shortModelName(modelID: requestedModelID, backend: backend)
        guard !effectiveModelIDs.isEmpty, effectiveModelIDs != [requestedModelID] else {
            return requestedDisplay
        }
        let targets = effectiveModelIDs.map { targetID -> String in
            let full = shortModelName(modelID: targetID, backend: backend)
            if requestedDisplay.hasPrefix("Gemini "), full.hasPrefix("Gemini ") {
                return String(full.dropFirst("Gemini ".count))
            }
            return full
        }.joined(separator: ", ")
        return "\(requestedDisplay) → \(targets)"
    }

    static func selectedModelName(_ settings: AppSettings) -> String {
        switch settings.backendType {
        case .googleAIStudio:
            if let preset = GeminiModelDescriptor.presetModels.first(where: { $0.id == settings.googleAIStudioModelID }) {
                return "Google AI Studio (\(preset.displayName))"
            }
            return "Google AI Studio (\(settings.googleAIStudioModelID))"
        case .vertexAI:
            if let preset = GeminiModelDescriptor.presetModels.first(where: { $0.id == settings.vertexAIModelID }) {
                return "Vertex AI (\(preset.displayName))"
            }
            return "Vertex AI (\(settings.vertexAIModelID))"
        case .openAI:
            return "OpenAI · " + settings.openAI.mode.label
        case .localQwen:
            return ASRModelDescriptor.descriptor(id: settings.selectedModelID)?.displayName
                ?? settings.selectedModelID
        }
    }

    static func selectedModelIcon(_ settings: AppSettings) -> String {
        settings.backendType == .localQwen
            ? (CPUArchitecture.current == .x86_64 ? "cpu" : "apple.logo")
            : "cloud.fill"
    }

    static func appSubtitle(_ settings: AppSettings) -> String {
        switch settings.backendType {
        case .googleAIStudio:
            return "透過 Google AI Studio (Gemini) 產出台灣繁體逐字稿。"
        case .vertexAI:
            return "透過 Google Cloud Vertex AI (Gemini)，直接產出台灣繁體逐字稿。"
        case .openAI:
            return settings.openAI.mode.note
        case .localQwen:
            return "把會議錄音留在這台 Mac，產生可繼續整理的台灣繁體文字稿。"
        }
    }

    static func selectedModelDetail(_ settings: AppSettings) -> String? {
        switch settings.backendType {
        case .googleAIStudio:
            return GeminiModelDescriptor.presetModels.first(where: { $0.id == settings.googleAIStudioModelID })?.note
        case .vertexAI:
            return GeminiModelDescriptor.presetModels.first(where: { $0.id == settings.vertexAIModelID })?.note
        case .openAI:
            return settings.openAI.mode.note
        case .localQwen:
            return ASRModelDescriptor.descriptor(id: settings.selectedModelID)?.detail
        }
    }

    static func outputLocationSummary(_ settings: AppSettings) -> String {
        switch settings.outputLocationMode {
        case .fixedDirectory:
            return settings.defaultOutputDirectory
        case .sameAsSource:
            return "與來源音檔相同"
        case .askEveryTime:
            return "加入檔案時選擇"
        }
    }

    static func promptPreview(for snapshot: JobSnapshot) -> String {
        guard snapshot.backendType != .localQwen else {
            let context = snapshot.cloudRecordingContext.isEmpty ? "未填寫" : "本機不套用\n\(snapshot.cloudRecordingContext)"
            return "\(snapshot.prompt)\n\n錄音背景：\(context)"
        }
        do {
            return try GeminiTranscriptPrompt.preview(
                terms: snapshot.terms,
                canonicalPrompt: snapshot.prompt,
                context: snapshot.cloudRecordingContext
            )
        } catch {
            return error.localizedDescription
        }
    }
}
