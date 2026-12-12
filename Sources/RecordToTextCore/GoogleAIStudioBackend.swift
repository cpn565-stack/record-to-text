import Foundation
import CryptoKit

public enum GoogleAIStudioError: LocalizedError, Equatable {
    case missingAPIKey
    case invalidAPIKey(String)
    case permissionDenied(modelID: String, message: String)
    case modelNotFound(String)
    case invalidModelID(String)
    case requestFailed(statusCode: Int, message: String)
    case rateLimited(message: String, retryAfterSeconds: Double?)
    case quotaExceeded(String)
    case prohibitedContent(String)
    case promptBlocked(GeminiPromptBlockDiagnostics)
    case incompleteResponse(finishReason: String, message: String?)
    case emptyResponse
    case emptyCompletedResponse
    case invalidJSONResponse
    case invalidAudioReference
    case audioPayloadTooLarge(sizeBytes: Int, limitBytes: Int)
    case transportMessageTooLarge
    case fileUploadFailed(String)
    case filesAPIUnsupported
    case fileProcessingTimedOut
    case tooManyVocabularyTerms(Int)
    case cancelled

    public var errorDescription: String? {
        switch self {
        case .missingAPIKey:
            return "尚未設定 Google AI Studio API Key。請至設定頁面填入 API Key。"
        case .invalidAPIKey:
            return "Google AI Studio API Key 無效，請檢查設定與使用權限。"
        case let .permissionDenied(modelID, _):
            return "Google AI Studio 權限不足（HTTP 403）：無法使用模型 \(modelID)，請確認帳號權限或計費設定。"
        case let .modelNotFound(modelID):
            return "API Key 有效，但找不到模型 \(modelID) 或此帳號無權限使用。"
        case let .invalidModelID(modelID):
            return "無效的 Google AI Studio 模型 ID：\(modelID)"
        case let .requestFailed(statusCode, _):
            return "Google AI Studio 請求失敗（HTTP \(statusCode)）。"
        case let .rateLimited(_, retryAfterSeconds):
            let delay = retryAfterSeconds.map { "，建議至少等待 \(String(format: "%.1f", $0)) 秒" } ?? ""
            return "Google AI Studio 暫時達到速率限制\(delay)。"
        case .quotaExceeded:
            return "Google AI Studio 當日配額已用完，短時間重試不會成功。"
        case .prohibitedContent:
            return "Google 內容安全政策攔截。"
        case let .promptBlocked(diagnostics):
            return diagnostics.userFacingMessage
        case let .incompleteResponse(finishReason, _):
            let code = GeminiDiagnosticCode.sanitized(finishReason) ?? "UNKNOWN"
            return "Google AI Studio 回應未正常完成（\(code)）。為避免輸出不完整逐字稿，本次工作已停止。"
        case .emptyResponse:
            return "Google AI Studio 未回傳任何文字內容或候選結果。"
        case .emptyCompletedResponse:
            return "Google 已結束本次生成，但沒有產生逐字稿文字。"
        case .invalidJSONResponse:
            return "Google AI Studio 回傳的資料無法解讀為有效 JSON。"
        case .invalidAudioReference:
            return "無法建立 Google AI Studio 轉錄請求：音訊資料缺少檔案位置或格式。"
        case let .audioPayloadTooLarge(sizeBytes, limitBytes):
            let sizeMB = Double(sizeBytes) / (1024 * 1024)
            let limitMB = Double(limitBytes) / (1024 * 1024)
            return "音檔過大（\(String(format: "%.1f", sizeMB)) MB），超過直接傳輸上限（\(String(format: "%.1f", limitMB)) MB）。"
        case .transportMessageTooLarge:
            return "連到 Google 的傳輸通道失敗（本機無法送出這包資料）。這不是音檔超過 Gemini 時長上限。請重試；若持續發生，需要改為先上傳音檔再轉錄。"
        case .fileUploadFailed:
            return "Google AI Studio 音訊上傳失敗。"
        case .filesAPIUnsupported:
            return "目前服務不支援 Files API。"
        case .fileProcessingTimedOut:
            return "Google AI Studio 檔案處理超時，請稍後重試。"
        case let .tooManyVocabularyTerms(count):
            return "此轉錄模型最多支援 1000 個詞庫項目；目前有 \(count) 個，請先縮減詞庫。"
        case .cancelled:
            return "轉錄程序已取消。"
        }
    }

    public var isExplicitSafetyPolicyBlock: Bool {
        switch self {
        case .prohibitedContent:
            return true
        case let .promptBlocked(diagnostics):
            return diagnostics.isExplicitSafetyPolicy
        default:
            return false
        }
    }
}

public final class GoogleAIStudioBackend: @unchecked Sendable {
    public struct Configuration: Equatable, Sendable {
        public var apiKey: String?
        public var modelID: String
        public var useFilesAPI: Bool
        public var thinkingLevel: GeminiThinkingLevel
        public var fallbackPolicy: CloudFallbackPolicy
        public var useStreamingSSE: Bool
        public var maxRateLimitSends: Int

        public init(
            apiKey: String? = nil,
            modelID: String = GeminiModelDescriptor.defaultCloudModelID,
            useFilesAPI: Bool = true,
            thinkingLevel: GeminiThinkingLevel? = nil,
            fallbackPolicy: CloudFallbackPolicy = .disabled,
            useStreamingSSE: Bool = false,
            maxRateLimitSends: Int = 4
        ) {
            self.apiKey = apiKey
            self.modelID = modelID
            self.useFilesAPI = useFilesAPI
            self.thinkingLevel = GeminiGenerationConfig.resolvedThinkingLevel(
                thinkingLevel ?? GeminiGenerationConfig.defaultThinkingLevel(modelID: modelID), modelID: modelID)
            self.fallbackPolicy = fallbackPolicy
            self.useStreamingSSE = useStreamingSSE
            self.maxRateLimitSends = max(1, maxRateLimitSends)
        }

        public static let `default` = Configuration()
    }

    private let urlSession: URLSession
    private let networkEnvironment: CloudNetworkEnvironment
    private let streamingLimits: GeminiStreamingLimits
    private let lock = NSLock()
    private var config: Configuration

    public static let maximumInlineAudioBytes: Int = 20 * 1024 * 1024 // 20 MB

    public init(
        networkEnvironment: CloudNetworkEnvironment = .init(),
        urlSession: URLSession = GeminiTransportHelper.makeEphemeralRetrySession(),
        configuration: Configuration = .default,
        streamingLimits: GeminiStreamingLimits = .default
    ) {
        self.urlSession = urlSession
        self.networkEnvironment = networkEnvironment
        self.config = configuration
        self.streamingLimits = streamingLimits
    }

    public struct CloudModelProbeResult: Equatable, Sendable {
        public let modelID: String
        public let displayName: String?

        public init(modelID: String, displayName: String? = nil) {
            self.modelID = modelID
            self.displayName = displayName
        }
    }

    public static func validateRemoteFileName(_ name: String) throws -> String {
        guard name.range(of: #"^files/[a-z0-9-]{1,40}$"#, options: .regularExpression) != nil else {
            throw GoogleAIStudioError.fileUploadFailed("Files API 回傳無效的檔案識別碼")
        }
        return name
    }

    static func validateModelID(_ modelID: String) throws {
        let extra = Set("._-".unicodeScalars)
        let allowed = !modelID.isEmpty
            && !modelID.contains("..")
            && modelID.unicodeScalars.allSatisfy { scalar in
                ("a"..."z").contains(scalar)
                    || ("A"..."Z").contains(scalar)
                    || ("0"..."9").contains(scalar)
                    || extra.contains(scalar)
            }
        guard allowed else {
            throw GoogleAIStudioError.invalidModelID(modelID)
        }
    }

    public func updateConfiguration(_ newConfig: Configuration) {
        lock.withLock {
            config = newConfig
        }
    }

    public func getConfiguration() -> Configuration {
        lock.withLock { config }
    }

    /// 驗證 API Key 是否有效（使用輕量 GET /v1beta/models，不消耗生成 token 且不綁死單一舊模型）
    public func validateAPIKey(_ apiKey: String) async throws -> Bool {
        let trimmedKey = apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedKey.isEmpty else {
            throw GoogleAIStudioError.missingAPIKey
        }

        let urlString = "https://generativelanguage.googleapis.com/v1beta/models?pageSize=1"
        guard let url = URL(string: urlString) else {
            throw GoogleAIStudioError.invalidJSONResponse
        }

        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        request.setValue(trimmedKey, forHTTPHeaderField: "x-goog-api-key")
        request.timeoutInterval = 15

        let (data, response) = try await urlSession.data(for: request)
        guard let httpResponse = response as? HTTPURLResponse else {
            throw GoogleAIStudioError.invalidJSONResponse
        }

        if httpResponse.statusCode == 200 {
            return true
        }
        let errorMsg = GeminiResponseParser.errorMessage(from: data)
        switch httpResponse.statusCode {
        case 400, 401, 403:
            // These statuses are how Google reports a rejected key.
            throw GoogleAIStudioError.invalidAPIKey(errorMsg)
        default:
            // Outages and quota errors are not key problems; reporting them
            // as invalidAPIKey misleads the user into regenerating a good key.
            throw GoogleAIStudioError.requestFailed(
                statusCode: httpResponse.statusCode,
                message: errorMsg
            )
        }
    }

    /// 驗證 API Key 並檢查目前所選模型是否存在且有權限使用
    public func validateConnectionAndModel(
        apiKey: String,
        modelID: String
    ) async throws -> CloudModelProbeResult {
        let trimmedKey = apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedKey.isEmpty else {
            throw GoogleAIStudioError.missingAPIKey
        }
        let trimmedModelID = modelID.trimmingCharacters(in: .whitespacesAndNewlines)
        try Self.validateModelID(trimmedModelID)

        guard let url = URL(string: "https://generativelanguage.googleapis.com/v1beta/models/\(trimmedModelID)") else {
            throw GoogleAIStudioError.invalidModelID(trimmedModelID)
        }

        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        request.setValue(trimmedKey, forHTTPHeaderField: "x-goog-api-key")
        request.timeoutInterval = 15

        let (data, response) = try await urlSession.data(for: request)
        guard let httpResponse = response as? HTTPURLResponse else {
            throw GoogleAIStudioError.invalidJSONResponse
        }

        if httpResponse.statusCode == 200 {
            let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
            let displayName = (json?["displayName"] as? String)?
                .trimmingCharacters(in: .whitespacesAndNewlines)
            return CloudModelProbeResult(
                modelID: trimmedModelID,
                displayName: (displayName?.isEmpty == false) ? displayName : nil
            )
        }

        let errorMsg = GeminiResponseParser.errorMessage(from: data)
        let lowerMsg = errorMsg.lowercased()
        let looksLikeKeyRejection = lowerMsg.contains("api key")
            || lowerMsg.contains("api_key")
            || lowerMsg.contains("unregistered")

        switch httpResponse.statusCode {
        case 401:
            throw GoogleAIStudioError.invalidAPIKey(errorMsg)
        case 400:
            if looksLikeKeyRejection || errorMsg.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                throw GoogleAIStudioError.invalidAPIKey(errorMsg)
            }
            throw GoogleAIStudioError.requestFailed(statusCode: 400, message: errorMsg)
        case 403:
            if looksLikeKeyRejection {
                throw GoogleAIStudioError.invalidAPIKey(errorMsg)
            }
            throw GoogleAIStudioError.permissionDenied(modelID: trimmedModelID, message: errorMsg)
        case 404:
            throw GoogleAIStudioError.modelNotFound(trimmedModelID)
        case 429:
            if GeminiTransportHelper.isDailyQuotaExceeded(data: data, message: errorMsg) {
                throw GoogleAIStudioError.quotaExceeded(errorMsg)
            }
            throw GoogleAIStudioError.rateLimited(
                message: errorMsg,
                retryAfterSeconds: GeminiTransportHelper.retryAfterSeconds(response: httpResponse, data: data)
            )
        default:
            throw GoogleAIStudioError.requestFailed(
                statusCode: httpResponse.statusCode,
                message: errorMsg
            )
        }
    }

    /// Executes transcription while preserving model/version/token provenance.
    public func transcribeDetailed(
        audioData: Data = Data(),
        audioFileURL: URL? = nil,
        mimeType: String = "audio/mp3",
        terms: [String] = [],
        customPrompt: String = "",
        recordingContext: String = "",
        timeOffsetSeconds: Double = 0,
        requestedModelIDOverride: String? = nil,
        priorRetryCount: Int = 0,
        routeFallbackReason: String? = nil,
        workingDirectory: URL? = nil,
        logger: ((_ level: String, _ message: String) -> Void)? = nil
    ) async throws -> CloudTranscriptionResult {
        if CloudNetworkContext.current == nil || CloudNetworkContext.segmentAttempts == nil {
            let budget = CloudBudgetContext.current ?? CloudSegmentBudget(
                limit: GeminiGenerationConfig.segmentBudget(modelID: getConfiguration().modelID),
                now: networkEnvironment.now)
            let context = CloudNetworkContext.current ?? CloudNetworkRecoveryContext(budget: budget, environment: networkEnvironment)
            return try await CloudBudgetContext.$current.withValue(budget) {
                try await CloudNetworkContext.$current.withValue(context) {
                    try await CloudNetworkContext.$segmentAttempts.withValue(CloudModelAttempts()) {
                        try await self.transcribeDetailed(
                            audioData: audioData,
                            audioFileURL: audioFileURL,
                            mimeType: mimeType,
                            terms: terms,
                            customPrompt: customPrompt,
                            recordingContext: recordingContext,
                            timeOffsetSeconds: timeOffsetSeconds,
                            requestedModelIDOverride: requestedModelIDOverride,
                            priorRetryCount: priorRetryCount,
                            routeFallbackReason: routeFallbackReason,
                            workingDirectory: workingDirectory,
                            logger: logger
                        )
                    }
                }
            }
        }
        let customPrompt = try GeminiTranscriptPrompt.promptByPrependingRecordingContext(
            customPrompt, context: recordingContext, terms: terms)
        let logger = logger.map { destination in
            { (level: String, message: String) in
                destination(level, CloudRecordingContext.redactedDiagnostic(message, context: recordingContext))
            }
        }
        let currentConfig = getConfiguration()

        guard let apiKey = currentConfig.apiKey?
            .trimmingCharacters(in: .whitespacesAndNewlines),
              !apiKey.isEmpty
        else {
            throw GoogleAIStudioError.missingAPIKey
        }
        try Self.validateModelID(currentConfig.modelID)

        var preparedAudio = try await prepareAudioPart(
            apiKey: apiKey,
            audioData: audioData,
            audioFileURL: audioFileURL,
            mimeType: mimeType,
            useFilesAPI: currentConfig.useFilesAPI,
            workingDirectory: workingDirectory,
            logger: logger
        )

        var rebuilt = false
        while true {
            let result: CloudTranscriptionResult
            do {
                result = try await runTranscriptionAttempts(
                    preferredModelID: currentConfig.modelID,
                    requestedModelIDOverride: requestedModelIDOverride,
                    priorRetryCount: priorRetryCount,
                    routeFallbackReason: routeFallbackReason,
                    preparedAudio: preparedAudio.audioPart,
                    apiKey: apiKey,
                    audioByteCount: preparedAudio.byteCount,
                    terms: terms,
                    customPrompt: customPrompt,
                    recordingContext: recordingContext,
                    timeOffsetSeconds: timeOffsetSeconds,
                    thinkingLevel: currentConfig.thinkingLevel,
                    fallbackPolicy: currentConfig.fallbackPolicy,
                    useStreamingSSE: currentConfig.useStreamingSSE,
                    workingDirectory: workingDirectory,
                    logger: logger
                )
            } catch {
                var failure = error
                let priorStage = CloudBudgetContext.current?.stage
                do {
                    if !rebuilt, case let .requestFailed(statusCode, _) = error as? GoogleAIStudioError,
                       [400, 403, 404, 410].contains(statusCode), let name = preparedAudio.uploadedFileName,
                       (CloudNetworkContext.segmentAttempts?.quota(for: currentConfig.modelID).count ?? 4) < 4,
                       try await remoteFileIsMissing(name: name, apiKey: apiKey, logger: logger) {
                        rebuilt = true
                        preparedAudio = try await prepareAudioPart(
                            apiKey: apiKey,
                            audioData: audioData,
                            audioFileURL: audioFileURL,
                            mimeType: mimeType,
                            useFilesAPI: true,
                            workingDirectory: workingDirectory,
                            logger: logger
                        )
                        continue
                    }
                    if let priorStage { CloudBudgetContext.current?.restoreStage(priorStage) }
                } catch { failure = error }
                await deletePreparedRemoteFile(
                    preparedAudio,
                    apiKey: apiKey,
                    logger: logger
                )
                throw failure
            }
            await deletePreparedRemoteFile(
                preparedAudio,
                apiKey: apiKey,
                logger: logger
            )
            return result
        }
    }

    /// Backward-compatible text-only entry point used by existing callers.
    public func transcribe(
        audioData: Data,
        mimeType: String = "audio/mp3",
        terms: [String] = [],
        customPrompt: String = "",
        timeOffsetSeconds: Double = 0,
        workingDirectory: URL? = nil,
        logger: ((_ level: String, _ message: String) -> Void)? = nil
    ) async throws -> String {
        try await transcribeDetailed(
            audioData: audioData,
            mimeType: mimeType,
            terms: terms,
            customPrompt: customPrompt,
            timeOffsetSeconds: timeOffsetSeconds,
            workingDirectory: workingDirectory,
            logger: logger
        ).text
    }

    private func runTranscriptionAttempts(
        preferredModelID: String,
        requestedModelIDOverride: String?,
        priorRetryCount: Int,
        routeFallbackReason: String?,
        preparedAudio: [String: Any],
        apiKey: String,
        audioByteCount: Int,
        terms: [String],
        customPrompt: String,
        recordingContext: String,
        timeOffsetSeconds: Double,
        thinkingLevel: GeminiThinkingLevel,
        fallbackPolicy: CloudFallbackPolicy,
        useStreamingSSE: Bool,
        workingDirectory: URL?,
        logger: ((_ level: String, _ message: String) -> Void)?
    ) async throws -> CloudTranscriptionResult {
        let maxRateLimitSends = lock.withLock { config.maxRateLimitSends }
        let resolvedRequestedModelID = requestedModelIDOverride ?? preferredModelID
        return try await GeminiGenerationRetry.run(
            preferredModelID: preferredModelID, fallbackPolicy: fallbackPolicy,
            maxRateLimitSends: maxRateLimitSends,
            serviceName: "Gemini", logger: logger
        ) { modelID, retryCount, localFallbackReason in
            let combinedReasonParts = [routeFallbackReason, localFallbackReason]
                .compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty }
            let resolvedFallbackReason = combinedReasonParts.isEmpty
                ? nil
                : combinedReasonParts.joined(separator: "；")
            do {
                return try await self.generateTranscript(
                    requestedModelID: resolvedRequestedModelID,
                    effectiveModelID: modelID,
                    retryCount: retryCount,
                    priorRetryCount: priorRetryCount,
                    fallbackReason: resolvedFallbackReason,
                    preparedAudio: preparedAudio,
                    apiKey: apiKey,
                    audioByteCount: audioByteCount,
                    terms: terms,
                    customPrompt: customPrompt,
                    recordingContext: recordingContext,
                    timeOffsetSeconds: timeOffsetSeconds,
                    thinkingLevel: thinkingLevel,
                    useStreamingSSE: useStreamingSSE,
                    workingDirectory: workingDirectory,
                    logger: logger
                )
            } catch {
                throw CloudRecordingContext.redactedError(error, context: recordingContext)
            }
        }
    }

    public func summarizeTranscriptDetailed(
        _ transcript: String,
        requestedModelIDOverride: String? = nil,
        priorRetryCount: Int = 0,
        routeFallbackReason: String? = nil,
        workingDirectory: URL? = nil,
        logger: ((_ level: String, _ message: String) -> Void)? = nil
    ) async throws -> CloudTranscriptionResult {
        let trimmedTranscript = transcript.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedTranscript.isEmpty else {
            throw GoogleAIStudioError.emptyResponse
        }
        let currentConfig = getConfiguration()
        guard let apiKey = currentConfig.apiKey?
            .trimmingCharacters(in: .whitespacesAndNewlines),
              !apiKey.isEmpty
        else {
            throw GoogleAIStudioError.missingAPIKey
        }
        try Self.validateModelID(currentConfig.modelID)
        let endpointString = "https://generativelanguage.googleapis.com/v1beta/models/\(currentConfig.modelID):generateContent"
        guard let endpointURL = URL(string: endpointString) else {
            throw GoogleAIStudioError.invalidJSONResponse
        }
        return try await sendGenerateContentRequest(
            requestedModelID: requestedModelIDOverride ?? currentConfig.modelID,
            effectiveModelID: currentConfig.modelID,
            retryCount: 0,
            priorRetryCount: priorRetryCount,
            fallbackReason: routeFallbackReason,
            endpointURL: endpointURL,
            responseMode: .unaryJSON,
            apiKey: apiKey,
            audioByteCount: trimmedTranscript.utf8.count,
            audioPart: ["text": trimmedTranscript],
            systemInstructionText: """
你是逐字稿摘要工具。請根據完整逐字稿整理精簡、忠於原文的繁體中文摘要。不得補充原文沒有的事實，不使用 Markdown，不要輸出「摘要：」前綴。
""",
            userPromptText: "請直接輸出這份完整逐字稿的精簡摘要。",
            maximumOutputTokens: GeminiGenerationConfig.summaryOutputTokens(modelID: currentConfig.modelID),
            thinkingLevel: currentConfig.thinkingLevel,
            isSummary: true,
            workingDirectory: workingDirectory,
            logger: logger
        )
    }

    static func isRetryableServerFailure(_ error: GoogleAIStudioError) -> Bool {
        GeminiGenerationRetry.isRetryableServerFailure(error)
    }

    private struct PreparedAudio {
        let audioPart: [String: Any]
        let uploadedFileName: String?
        let byteCount: Int
    }

    /// Generation retries reuse preparation; only a confirmed missing URI is rebuilt.
    private func prepareAudioPart(
        apiKey: String,
        audioData: Data,
        audioFileURL: URL?,
        mimeType: String,
        useFilesAPI: Bool,
        workingDirectory: URL?,
        logger: ((_ level: String, _ message: String) -> Void)?
    ) async throws -> PreparedAudio {
        var uploadedFileName: String?

        if useFilesAPI {
            do {
                logger?("info", "使用 Google AI Studio Files API 串流上傳音訊...")
                let (fileUri, fileName, byteCount) = try await uploadToFilesAPI(
                    apiKey: apiKey,
                    audioData: audioData,
                    audioFileURL: audioFileURL,
                    mimeType: mimeType,
                    workingDirectory: workingDirectory,
                    logger: logger
                )
                uploadedFileName = fileName
                return PreparedAudio(
                    audioPart: [
                        "fileData": [
                            "mimeType": mimeType,
                            "fileUri": fileUri
                        ]
                    ],
                    uploadedFileName: fileName,
                    byteCount: byteCount
                )
            } catch is CancellationError {
                throw CancellationError()
            } catch let error as CloudSegmentDeadlineExceeded {
                throw error
            } catch {
                try CloudBudgetContext.check("upload")
                guard error as? GoogleAIStudioError == .filesAPIUnsupported else { throw error }
                CloudDiagnosticContext.current?.retry(.inlineUploadFallback)
                logger?("warning", "Files API 上傳未成功，降級至串流 Inline Base64 路徑：\(error.localizedDescription)")
            }
        }

        // Inline Base64 透過檔案串流 POST
        let resolvedInlineData: Data
        if let audioFileURL {
            resolvedInlineData = try Data(contentsOf: audioFileURL, options: .mappedIfSafe)
        } else {
            resolvedInlineData = audioData
        }
        guard resolvedInlineData.count <= Self.maximumInlineAudioBytes else {
            throw GoogleAIStudioError.audioPayloadTooLarge(
                sizeBytes: resolvedInlineData.count,
                limitBytes: Self.maximumInlineAudioBytes
            )
        }
        let base64Audio = resolvedInlineData.base64EncodedString()
        return PreparedAudio(
            audioPart: [
                "inlineData": [
                    "mimeType": mimeType,
                    "data": base64Audio
                ]
            ],
            uploadedFileName: uploadedFileName,
            byteCount: resolvedInlineData.count
        )
    }

    private func deletePreparedRemoteFile(
        _ prepared: PreparedAudio,
        apiKey: String,
        logger: ((_ level: String, _ message: String) -> Void)?
    ) async {
        guard let fileName = prepared.uploadedFileName else {
            return
        }
        await deleteRemoteFileShielded(fileName: fileName, apiKey: apiKey, logger: logger)
    }

    private func generateTranscript(
        requestedModelID: String,
        effectiveModelID: String,
        retryCount: Int,
        priorRetryCount: Int = 0,
        fallbackReason: String?,
        preparedAudio: [String: Any],
        apiKey: String,
        audioByteCount: Int,
        terms: [String],
        customPrompt: String,
        recordingContext: String,
        timeOffsetSeconds: Double,
        thinkingLevel: GeminiThinkingLevel,
        useStreamingSSE: Bool,
        workingDirectory: URL?,
        logger: ((_ level: String, _ message: String) -> Void)?
    ) async throws -> CloudTranscriptionResult {
        try Self.validateModelID(effectiveModelID)
        let responseMode: CloudResponseMode = useStreamingSSE ? .geminiSSE : .unaryJSON
        let endpointString = useStreamingSSE
            ? "https://generativelanguage.googleapis.com/v1beta/models/\(effectiveModelID):streamGenerateContent?alt=sse"
            : "https://generativelanguage.googleapis.com/v1beta/models/\(effectiveModelID):generateContent"
        guard let endpointURL = URL(string: endpointString) else {
            throw GoogleAIStudioError.invalidJSONResponse
        }

        return try await sendGenerateContentRequest(
            requestedModelID: requestedModelID,
            effectiveModelID: effectiveModelID,
            retryCount: retryCount,
            priorRetryCount: priorRetryCount,
            fallbackReason: fallbackReason,
            endpointURL: endpointURL,
            responseMode: responseMode,
            apiKey: apiKey,
            audioByteCount: audioByteCount,
            audioPart: preparedAudio,
            systemInstructionText: buildSystemInstruction(),
            userPromptText: buildUserPrompt(
                terms: terms,
                customPrompt: customPrompt,
                timeOffsetSeconds: timeOffsetSeconds
            ),
            thinkingLevel: thinkingLevel,
            recordingContext: recordingContext,
            workingDirectory: workingDirectory,
            logger: logger
        )
    }

    private func sendGenerateContentRequest(
        requestedModelID: String,
        effectiveModelID: String,
        retryCount: Int,
        priorRetryCount: Int = 0,
        fallbackReason: String?,
        endpointURL: URL,
        responseMode: CloudResponseMode,
        apiKey: String,
        audioByteCount: Int,
        audioPart: [String: Any],
        systemInstructionText: String,
        userPromptText: String,
        maximumOutputTokens: Int? = nil,
        thinkingLevel: GeminiThinkingLevel,
        recordingContext: String = "",
        isSummary: Bool? = nil,
        workingDirectory: URL?,
        logger: ((_ level: String, _ message: String) -> Void)?
    ) async throws -> CloudTranscriptionResult {
        let effectiveThinkingLevel = GeminiGenerationConfig.resolvedThinkingLevel(
            thinkingLevel, modelID: effectiveModelID)
        let generationConfig = GeminiGenerationConfig.make(
            maxOutputTokens: maximumOutputTokens
                ?? GeminiGenerationConfig.transcriptionOutputTokens(modelID: effectiveModelID),
            modelID: effectiveModelID,
            thinkingLevel: effectiveThinkingLevel,
            includeThoughts: responseMode == .geminiSSE
        )
        logger?(
            "info",
            "轉錄請求送出 maxOutputTokens=\(generationConfig["maxOutputTokens"] as? Int ?? 0)，thinkingConfig=\(effectiveThinkingLevel.rawValue)（模型 \(effectiveModelID)）。"
        )

        let requestBody: [String: Any] = [
            "systemInstruction": [
                "parts": [["text": systemInstructionText]]
            ],
            "contents": [
                [
                    "role": "user",
                    "parts": [audioPart, ["text": userPromptText]]
                ]
            ],
            "safetySettings": [
                ["category": "HARM_CATEGORY_HARASSMENT", "threshold": "BLOCK_NONE"],
                ["category": "HARM_CATEGORY_HATE_SPEECH", "threshold": "BLOCK_NONE"],
                ["category": "HARM_CATEGORY_SEXUALLY_EXPLICIT", "threshold": "BLOCK_NONE"],
                ["category": "HARM_CATEGORY_DANGEROUS_CONTENT", "threshold": "BLOCK_NONE"],
                ["category": "HARM_CATEGORY_CIVIC_INTEGRITY", "threshold": "BLOCK_NONE"]
            ],
            "generationConfig": generationConfig
        ]

        let requestData = try JSONSerialization.data(withJSONObject: requestBody)
        let tempRequestFile = try GeminiTransportHelper.writeTemporaryRequestFile(
            data: requestData,
            in: workingDirectory,
            prefix: "aistudio_generate"
        )
        defer { try? FileManager.default.removeItem(at: tempRequestFile) }

        var urlRequest = URLRequest(url: endpointURL)
        urlRequest.httpMethod = "POST"
        urlRequest.setValue(apiKey, forHTTPHeaderField: "x-goog-api-key")
        urlRequest.setValue(
            "application/json; charset=utf-8",
            forHTTPHeaderField: "Content-Type"
        )
        if responseMode == .geminiSSE {
            urlRequest.setValue("text/event-stream", forHTTPHeaderField: "Accept")
        }
        urlRequest.timeoutInterval = GeminiGenerationConfig.requestTimeout(modelID: effectiveModelID)

        let startedAt = Date()
        let (data, httpResponse) = try await sendWithPOSIXRetry(
            request: urlRequest,
            fileURL: tempRequestFile,
            responseMode: responseMode,
            session: urlSession,
            logger: logger
        )
        let latency = Date().timeIntervalSince(startedAt)

        logger?(
            "info",
            "Google AI Studio 回應：HTTP \(httpResponse.statusCode)，MP3 \(audioByteCount) bytes，JSON \(requestData.count) bytes，要求 \(requestedModelID)，實際請求 \(effectiveModelID)。"
        )

        guard httpResponse.statusCode == 200 else {
            let errorMsg = GeminiResponseParser.errorMessage(from: data)
            if httpResponse.statusCode == 429 {
                if GeminiTransportHelper.isDailyQuotaExceeded(
                    data: data,
                    message: errorMsg
                ) {
                    throw GoogleAIStudioError.quotaExceeded(errorMsg)
                }
                throw GoogleAIStudioError.rateLimited(
                    message: errorMsg,
                    retryAfterSeconds: GeminiTransportHelper.retryAfterSeconds(
                        response: httpResponse,
                        data: data
                    )
                )
            }
            throw GoogleAIStudioError.requestFailed(
                statusCode: httpResponse.statusCode,
                message: errorMsg
            )
        }

        let text: String
        do {
            text = try parseCandidateText(
                from: data,
                httpStatusCode: httpResponse.statusCode,
                recordingContextBlock: try CloudRecordingContext.referenceBlock(recordingContext), summary: isSummary == true,
                logger: logger
            )
        } catch let truncated as CloudOutputTruncatedError {
            let truncatedUsage = GeminiResponseMetadataParser.parseUsage(from: data)
            throw CloudOutputTruncatedError(
                partialText: truncated.partialText,
                finishMessage: truncated.finishMessage,
                localDetail: truncated.localDetail,
                usage: truncated.usage ?? truncatedUsage,
                effectiveModelID: truncated.effectiveModelID ?? effectiveModelID
            )
        }
        let localRetryCount = max(retryCount, (CloudNetworkContext.generation?.count ?? 1) - 1)
        let metadata = GeminiResponseMetadataParser.makeMetadata(
            from: data,
            requestedModelID: requestedModelID,
            effectiveModelID: effectiveModelID,
            effectiveBackendType: .googleAIStudio,
            retryCount: max(0, priorRetryCount) + localRetryCount,
            fallbackReason: fallbackReason,
            thinkingLevel: effectiveThinkingLevel,
            latencySeconds: latency,
            isSummary: isSummary
        )
        return CloudTranscriptionResult(text: text, metadata: metadata)
    }

    /// 透過串流上傳將請求送出，若遇到 POSIX 40 自動建立全新 Ephemeral Session 重試一次
    private func sendWithPOSIXRetry(
        request: URLRequest,
        fileURL: URL,
        responseMode: CloudResponseMode,
        session: URLSession,
        logger: ((_ level: String, _ message: String) -> Void)?
    ) async throws -> (Data, HTTPURLResponse) {
        do {
            let (data, response) = try await GeminiTransportHelper.budgetedUpload(
                session: session,
                request: request,
                fileURL: fileURL,
                stage: .generation,
                responseMode: responseMode,
                streamingLimits: streamingLimits,
                logger: logger
            )
            guard let http = response as? HTTPURLResponse else { throw GoogleAIStudioError.invalidJSONResponse }
            return (data, http)
        } catch {
            if GeminiTransportHelper.isPOSIXMessageTooLarge(error) { throw GoogleAIStudioError.transportMessageTooLarge }
            if let sseError = error as? GeminiSSEError {
                throw GoogleAIStudioError.requestFailed(statusCode: 200, message: sseError.localizedDescription)
            }
            throw error
        }
    }

    /// 上傳檔案至 Google AI Studio Files API（若提供 audioFileURL 則直接零拷貝串流上傳，免寫第二份暫存檔）
    private func uploadToFilesAPI(
        apiKey: String,
        audioData: Data,
        audioFileURL: URL?,
        mimeType: String,
        workingDirectory: URL?,
        logger: ((_ level: String, _ message: String) -> Void)?
    ) async throws -> (fileUri: String, fileName: String, byteCount: Int) {
        let uploadSourceURL: URL
        let temporaryFileToDelete: URL?
        let byteCount: Int
        let expectedHash: String

        if let audioFileURL {
            let mapped = try Data(contentsOf: audioFileURL, options: .mappedIfSafe)
            uploadSourceURL = audioFileURL
            temporaryFileToDelete = nil
            byteCount = mapped.count
            expectedHash = Data(SHA256.hash(data: mapped)).base64EncodedString()
        } else {
            let tempAudioFile = try GeminiTransportHelper.writeTemporaryRequestFile(
                data: audioData,
                in: workingDirectory,
                prefix: "aistudio_audio"
            )
            uploadSourceURL = tempAudioFile
            temporaryFileToDelete = tempAudioFile
            byteCount = audioData.count
            expectedHash = Data(SHA256.hash(data: audioData)).base64EncodedString()
        }
        defer {
            if let temporaryFileToDelete {
                try? FileManager.default.removeItem(at: temporaryFileToDelete)
            }
        }

        // A client-assigned name lets files.get confirm a lost final response.
        let requestedName = "files/" + UUID().uuidString.lowercased()
        let makeRequest = {
            try await self.startFilesUpload(apiKey: apiKey, name: requestedName,
                byteCount: byteCount, mimeType: mimeType, logger: logger)
        }
        let uploadRequest = try await makeRequest()
        let (uploadData, uploadResponse) = try await GeminiTransportHelper.budgetedUpload(
            session: urlSession,
            request: uploadRequest,
            fileURL: uploadSourceURL,
            stage: .upload,
            responseMode: .unaryJSON,
            attempts: CloudNetworkContext.segmentAttempts?.quota(for: "preparation:filesUpload", stage: .upload),
            logger: logger,
            confirmUpload: {
                let (data, response) = try await self.remoteFileMetadata(name: requestedName, apiKey: apiKey, logger: logger)
                guard response.statusCode == 200,
                      let file = try JSONSerialization.jsonObject(with: data) as? [String: Any],
                      file["name"] as? String == requestedName,
                      file["sizeBytes"] as? String == String(byteCount),
                      file["sha256Hash"] as? String == expectedHash else { return nil }
                return (try JSONSerialization.data(withJSONObject: ["file": file]), response)
            }, restartUpload: makeRequest)
        guard let uploadHTTP = uploadResponse as? HTTPURLResponse else { throw GoogleAIStudioError.invalidJSONResponse }

        let finished = try await finishFilesUpload(data: uploadData, response: uploadHTTP, apiKey: apiKey, logger: logger)
        return (finished.fileUri, finished.fileName, byteCount)
    }

    private func startFilesUpload(
        apiKey: String,
        name: String,
        byteCount: Int,
        mimeType: String,
        logger: ((_ level: String, _ message: String) -> Void)? = nil
    ) async throws -> URLRequest {
        // Each initialization has its own bounded transport scope. Recreating
        // a session does not recreate the root budget or generation ledger.
        guard let initURL = URL(string: "https://generativelanguage.googleapis.com/upload/v1beta/files") else {
            throw GoogleAIStudioError.invalidJSONResponse
        }

        var initRequest = URLRequest(url: initURL)
        initRequest.httpMethod = "POST"
        initRequest.setValue(apiKey, forHTTPHeaderField: "x-goog-api-key")
        initRequest.setValue("resumable", forHTTPHeaderField: "X-Goog-Upload-Protocol")
        initRequest.setValue("start", forHTTPHeaderField: "X-Goog-Upload-Command")
        initRequest.setValue("\(byteCount)", forHTTPHeaderField: "X-Goog-Upload-Header-Content-Length")
        initRequest.setValue(mimeType, forHTTPHeaderField: "X-Goog-Upload-Header-Content-Type")
        initRequest.setValue("application/json; charset=utf-8", forHTTPHeaderField: "Content-Type")

        let initMetadata: [String: Any] = [
            "file": ["name": name, "display_name": "record-to-text audio"]
        ]
        initRequest.httpBody = try JSONSerialization.data(withJSONObject: initMetadata)
        initRequest.timeoutInterval = 30

        let (_, initResponse) = try await GeminiTransportHelper.budgetedData(
            session: urlSession,
            request: initRequest,
            stage: "upload",
            responseMode: .rawData,
            attempts: CloudNetworkContext.segmentAttempts?.quota(for: "preparation:filesInit", stage: .upload),
            logger: logger
        )
        guard let initHTTP = initResponse as? HTTPURLResponse else {
            throw GoogleAIStudioError.invalidJSONResponse
        }
        if [404, 405, 501].contains(initHTTP.statusCode) { throw GoogleAIStudioError.filesAPIUnsupported }
        guard initHTTP.statusCode == 200 else { throw CloudHTTPFailure(status: initHTTP.statusCode, stage: .upload) }

        let headerUploadURL = initHTTP.value(forHTTPHeaderField: "X-Goog-Upload-URL")
            ?? initHTTP.value(forHTTPHeaderField: "x-goog-upload-url")
            ?? (initHTTP.allHeaderFields["X-Goog-Upload-URL"] as? String)
            ?? (initHTTP.allHeaderFields["x-goog-upload-url"] as? String)

        guard initHTTP.statusCode == 200,
              let uploadURLString = headerUploadURL,
              let uploadURL = URL(string: uploadURLString) else {
            throw GoogleAIStudioError.fileUploadFailed("初始化回應缺少上傳位置。")
        }

        // 2. 串流上傳音訊檔案資料
        var uploadRequest = URLRequest(url: uploadURL)
        uploadRequest.httpMethod = "POST"
        uploadRequest.setValue("\(byteCount)", forHTTPHeaderField: "Content-Length")
        uploadRequest.setValue("0", forHTTPHeaderField: "X-Goog-Upload-Offset")
        uploadRequest.setValue("upload, finalize", forHTTPHeaderField: "X-Goog-Upload-Command")
        uploadRequest.timeoutInterval = 300

        return uploadRequest
    }

    private func remoteFileMetadata(
        name: String,
        apiKey: String,
        logger: ((_ level: String, _ message: String) -> Void)? = nil
    ) async throws -> (Data, HTTPURLResponse) {
        let validatedName = try Self.validateRemoteFileName(name)
        guard let url = URL(string: "https://generativelanguage.googleapis.com/v1beta/\(validatedName)") else {
            throw GoogleAIStudioError.fileUploadFailed("Files API 回傳無效的檔案識別碼")
        }
        var request = URLRequest(url: url)
        request.setValue(apiKey, forHTTPHeaderField: "x-goog-api-key")
        request.timeoutInterval = 15
        let (data, response) = try await GeminiTransportHelper.budgetedData(
            session: urlSession,
            request: request,
            stage: "poll",
            responseMode: .unaryJSON,
            logger: logger
        )
        guard let http = response as? HTTPURLResponse else { throw GoogleAIStudioError.invalidJSONResponse }
        return (data, http)
    }

    private func remoteFileIsMissing(
        name: String,
        apiKey: String,
        logger: ((_ level: String, _ message: String) -> Void)? = nil
    ) async throws -> Bool {
        let (_, response) = try await remoteFileMetadata(name: name, apiKey: apiKey, logger: logger)
        return [404, 410].contains(response.statusCode)
    }

    private func finishFilesUpload(data uploadData: Data, response uploadHTTP: HTTPURLResponse,
                                   apiKey: String, logger: ((_ level: String, _ message: String) -> Void)?) async throws -> (fileUri: String, fileName: String) {
        guard uploadHTTP.statusCode == 200 else {
            throw CloudHTTPFailure(status: uploadHTTP.statusCode, stage: .upload)
        }

        guard let json = try? JSONSerialization.jsonObject(with: uploadData) as? [String: Any],
              let fileObj = json["file"] as? [String: Any],
              let rawFileName = fileObj["name"] as? String else {
            throw GoogleAIStudioError.fileUploadFailed("無法解析 Files API 回傳結構")
        }
        let fileName = try Self.validateRemoteFileName(rawFileName)

        do {
            // Once the server gives us a file name, this scope owns cleanup.
            // Validate the rest of the response only after entering it so a
            // malformed response cannot orphan the uploaded remote file.
            guard let fileUri = fileObj["uri"] as? String else {
                throw GoogleAIStudioError.fileUploadFailed(
                    "Files API 回傳檔案名稱，但缺少可用的 URI"
                )
            }
            var currentState = fileObj["state"] as? String ?? "ACTIVE"

            // 3. 輪詢檔案狀態直到 ACTIVE。取消必須向外傳遞，才能立即清理遠端檔案。
            //    以單調時鐘計算預算，避免睡眠秒數與累加值漂移。
            let polling = CloudPollingBudget(context: CloudNetworkContext.current)
            while currentState == "PROCESSING" && polling.remaining > 0 {
                try Task.checkCancellation()
                try await CloudBudgetContext.perform(stage: "poll") {
                    let delay = Duration.seconds(min(1.5, polling.remaining))
                    if let context = CloudNetworkContext.current { try await context.environment.sleep(delay) }
                    else { try await Task.sleep(for: delay) }
                }
                guard polling.remaining > 0 else { break }

                let validatedName = try Self.validateRemoteFileName(fileName)
                guard let pollURL = URL(string: "https://generativelanguage.googleapis.com/v1beta/\(validatedName)") else {
                    throw GoogleAIStudioError.fileUploadFailed("Files API 回傳無效的檔案識別碼")
                }
                var pollRequest = URLRequest(url: pollURL)
                pollRequest.httpMethod = "GET"
                pollRequest.setValue(apiKey, forHTTPHeaderField: "x-goog-api-key")
                pollRequest.timeoutInterval = min(15, polling.remaining)

                let (pollData, pollResponse) = try await CloudNetworkContext.$polling.withValue(polling) {
                    try await GeminiTransportHelper.budgetedData(
                        session: urlSession,
                        request: pollRequest,
                        stage: "poll",
                        responseMode: .unaryJSON,
                        logger: logger
                    )
                }
                guard let pollHTTP = pollResponse as? HTTPURLResponse else {
                    throw GoogleAIStudioError.invalidJSONResponse
                }
                guard pollHTTP.statusCode == 200 else { throw CloudHTTPFailure(status: pollHTTP.statusCode, stage: .poll) }
                guard let pollJson = try? JSONSerialization.jsonObject(with: pollData) as? [String: Any]
                else {
                    throw GoogleAIStudioError.invalidJSONResponse
                }
                currentState = pollJson["state"] as? String ?? "PROCESSING"
            }

            if currentState == "FAILED" {
                throw GoogleAIStudioError.fileUploadFailed("Google 伺服器處理音訊檔案失敗")
            }

            if currentState == "PROCESSING" {
                throw GoogleAIStudioError.fileProcessingTimedOut
            }

            guard currentState == "ACTIVE" else {
                throw GoogleAIStudioError.fileUploadFailed("Google 伺服器回傳未知的檔案狀態：\(currentState)")
            }

            return (fileUri: fileUri, fileName: fileName)
        } catch {
            await deleteRemoteFileShielded(
                fileName: fileName,
                apiKey: apiKey,
                logger: logger
            )
            throw error
        }
    }

    /// Cleanup must not inherit the transcription task's cancellation state.
    /// Otherwise URLSession may reject DELETE immediately after the user cancels.
    private func deleteRemoteFileShielded(
        fileName: String,
        apiKey: String,
        logger: ((_ level: String, _ message: String) -> Void)?
    ) async {
        if CloudNetworkContext.current?.waitForCleanup == false {
            let protocolClasses = urlSession.configuration.protocolClasses
            // Cleanup has its own bounded allowance and cannot delay failure UI.
            Task.detached(priority: .utility) { [self] in
                let cleanupSession = GeminiTransportHelper.makeInteractiveProbeSession(
                    protocolClasses: protocolClasses,
                    timeoutSeconds: 10
                )
                defer { cleanupSession.finishTasksAndInvalidate() }
                let cleanupBudget = CloudSegmentBudget(limit: .seconds(15))
                _ = try? await cleanupBudget.withDeadline(stage: "cleanup") {
                    await self.deleteRemoteFile(
                        fileName: fileName,
                        apiKey: apiKey,
                        session: cleanupSession
                    )
                }
            }
            return
        }
        let diagnostic = await Task.detached(priority: .utility) { [self] in
            await deleteRemoteFile(
                fileName: fileName,
                apiKey: apiKey
            )
        }.value
        if let diagnostic {
            logger?("warning", "清理 Files API 暫存檔未完成（\(diagnostic.logCodeSummary)）。")
        }
    }

    /// 刪除 Files API 遠端暫存檔案
    internal func deleteRemoteFile(
        fileName: String,
        apiKey: String,
        session: URLSession? = nil
    ) async -> CloudFailureDiagnostic? {
        guard let validatedName = try? Self.validateRemoteFileName(fileName),
              let deleteURL = URL(string: "https://generativelanguage.googleapis.com/v1beta/\(validatedName)") else {
            return CloudFailureDiagnostic(category: .invalidResponse, stage: .cleanup)
        }

        let activeSession = session ?? urlSession
        var request = URLRequest(url: deleteURL)
        request.httpMethod = "DELETE"
        request.setValue(apiKey, forHTTPHeaderField: "x-goog-api-key")
        request.timeoutInterval = session == nil ? 5 : 10

        do {
            let (_, response) = try await activeSession.data(for: request)
            if let httpResponse = response as? HTTPURLResponse {
                if httpResponse.statusCode == 200 || httpResponse.statusCode == 204 || httpResponse.statusCode == 404 {
                    return nil
                }
                return CloudFailureDiagnostic.http(httpResponse.statusCode, stage: .cleanup)
            }
            return CloudFailureDiagnostic(category: .invalidResponse, stage: .cleanup)
        } catch {
            return CloudFailureDiagnostic.classify(error, stage: .cleanup)
        }
    }

    func buildSystemInstruction() -> String {
        GeminiTranscriptPrompt.systemInstruction
    }

    func buildUserPrompt(terms: [String], customPrompt: String, timeOffsetSeconds: Double) -> String {
        GeminiTranscriptPrompt.buildUserPrompt(
            terms: terms,
            canonicalPrompt: customPrompt,
            timeOffsetSeconds: timeOffsetSeconds
        )
    }

    func parseCandidateText(
        from data: Data,
        httpStatusCode: Int = 200,
        recordingContextBlock: String = "",
        summary: Bool = false,
        logger: ((_ level: String, _ message: String) -> Void)? = nil
    ) throws -> String {
        try GeminiResponseParser.transcript(from: data, errors: GoogleAIStudioError.self,
            httpStatusCode: httpStatusCode, recordingContextBlock: recordingContextBlock, summary: summary, logger: logger)
    }
}
