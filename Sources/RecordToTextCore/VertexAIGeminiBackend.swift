import Foundation
import CryptoKit

public enum VertexAIError: LocalizedError, Equatable {
    case invalidEndpointURL(String)
    case unsupportedModelLocation(modelID: String, location: String)
    case authenticationFailed(String)
    case permissionDenied(projectID: String, location: String, modelID: String)
    case modelOrLocationNotFound(projectID: String, location: String, modelID: String)
    case audioPayloadTooLarge(sizeBytes: Int, limitBytes: Int)
    case requestFailed(statusCode: Int, message: String)
    case rateLimited(message: String, retryAfterSeconds: Double?)
    case quotaExceeded(String)
    case prohibitedContent(String)
    case promptBlocked(GeminiPromptBlockDiagnostics)
    case incompleteResponse(finishReason: String, message: String?)
    case emptyResponse
    case emptyCompletedResponse
    case invalidJSONResponse
    case transportMessageTooLarge
    case gcsBucketRequired
    case vocabularyTooLarge(count: Int)
    case cancelled

    public var errorDescription: String? {
        switch self {
        case let .invalidEndpointURL(url):
            return "無效的 Vertex AI Endpoint URL：\(url)"
        case let .unsupportedModelLocation(modelID, location):
            return "模型 \(modelID) 在 Vertex AI 僅支援 global、us 或 eu 區域（目前設定為 \(location)）。"
        case let .authenticationFailed(reason):
            return "Vertex AI 驗證失敗：\(reason)"
        case let .permissionDenied(projectID, location, modelID):
            return "專案 \(projectID) 尚未啟用 Vertex AI API，或目前帳號缺少區域 \(location)／模型 \(modelID) 的 IAM 權限（HTTP 403）。"
        case let .modelOrLocationNotFound(projectID, location, modelID):
            return "在區域 \(location) 找不到模型 \(modelID)，或專案 \(projectID) 無權限存取該模型（HTTP 404）。"
        case let .audioPayloadTooLarge(sizeBytes, limitBytes):
            let sizeMB = Double(sizeBytes) / (1024 * 1024)
            let limitMB = Double(limitBytes) / (1024 * 1024)
            return "音檔過大（\(String(format: "%.1f", sizeMB)) MB），超過直接傳輸上限（\(String(format: "%.1f", limitMB)) MB）。請設定 GCS Bucket 或縮短音檔長度。"
        case let .requestFailed(statusCode, _):
            return "Vertex AI 請求失敗（HTTP \(statusCode)）。"
        case let .rateLimited(_, retryAfterSeconds):
            let delay = retryAfterSeconds.map { "，建議至少等待 \(String(format: "%.1f", $0)) 秒" } ?? ""
            return "Vertex AI 暫時達到速率限制\(delay)。"
        case .quotaExceeded:
            return "Vertex AI 當日配額已用完，短時間重試不會成功。"
        case .prohibitedContent:
            return "Google 內容安全政策攔截。"
        case let .promptBlocked(diagnostics):
            return diagnostics.userFacingMessage
        case let .incompleteResponse(finishReason, _):
            let code = GeminiDiagnosticCode.sanitized(finishReason) ?? "UNKNOWN"
            return "Vertex AI 回應未正常完成（\(code)）。為避免輸出不完整逐字稿，本次工作已停止。"
        case .emptyCompletedResponse:
            return "Vertex AI 回報完成（STOP），但未提供逐字稿文字。已完成片段會保留，可稍後重試未完成片段。"
        case .emptyResponse:
            return "Vertex AI 未回傳任何文字內容或候選結果。"
        case .invalidJSONResponse:
            return "Vertex AI 回傳的資料無法解讀為有效 JSON。"
        case .transportMessageTooLarge:
            return "連到 Google 的傳輸通道失敗（本機無法送出這包資料）。這不是音檔超過 Gemini 時長上限。請重試；若持續發生，需要改為先上傳音檔再轉錄。"
        case .gcsBucketRequired:
            return "Vertex AI 雲端轉錄需設定 GCS Bucket 以進行音訊上傳。請至設定填入 GCS Bucket 或改用 Google AI Studio 後端。"
        case let .vocabularyTooLarge(count):
            return "轉錄詞庫有 \(count) 個詞彙，超過 Google 模型上限 1000 個。"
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

public final class VertexAIGeminiBackend: @unchecked Sendable {
    public struct Configuration: Equatable, Sendable {
        public var projectID: String?
        public var location: String
        public var modelID: String
        public var gcsBucket: String?
        public var includeSummary: Bool
        public var thinkingLevel: GeminiThinkingLevel
        public var fallbackPolicy: CloudFallbackPolicy
        public var rateLimitFastFailover: Bool

        public init(
            projectID: String? = nil,
            location: String = "global",
            modelID: String = GeminiModelDescriptor.defaultCloudModelID,
            gcsBucket: String? = nil,
            includeSummary: Bool = false,
            thinkingLevel: GeminiThinkingLevel? = nil,
            fallbackPolicy: CloudFallbackPolicy = .disabled,
            rateLimitFastFailover: Bool = false
        ) {
            self.projectID = projectID
            self.location = location
            self.modelID = modelID
            self.gcsBucket = gcsBucket
            self.includeSummary = includeSummary
            self.thinkingLevel = GeminiGenerationConfig.resolvedThinkingLevel(
                thinkingLevel ?? GeminiGenerationConfig.defaultThinkingLevel(modelID: modelID), modelID: modelID)
            self.fallbackPolicy = fallbackPolicy
            self.rateLimitFastFailover = rateLimitFastFailover
        }

        public static let `default` = Configuration()
    }

    private var authService: GCloudAuthService
    private let urlSession: URLSession
    private let networkEnvironment: CloudNetworkEnvironment
    private let streamingLimits: GeminiStreamingLimits
    private let cleanupLedger: GCSCleanupLedger?
    private let lock = NSLock()
    private var config: Configuration

    /// Inline Base64 限制通常建議在 20MB 以內
    public static let maximumInlineAudioBytes: Int = 20 * 1024 * 1024

    public init(
        networkEnvironment: CloudNetworkEnvironment = .init(),
        authService: GCloudAuthService = GCloudAuthService(),
        urlSession: URLSession = GeminiTransportHelper.makeEphemeralRetrySession(),
        configuration: Configuration = .default,
        streamingLimits: GeminiStreamingLimits = .default,
        cleanupLedger: GCSCleanupLedger? = nil
    ) {
        self.cleanupLedger = cleanupLedger
        self.authService = authService
        self.urlSession = urlSession
        self.networkEnvironment = networkEnvironment
        self.config = configuration
        self.streamingLimits = streamingLimits
    }

    public func updateConfiguration(_ newConfig: Configuration) {
        lock.withLock {
            config = newConfig
        }
    }

    public func updateAuthentication(
        customGCloudPath: String?,
        runner: ProcessRunner
    ) {
        lock.withLock {
            guard authService.configuredCustomGCloudPath != customGCloudPath else {
                return
            }
            authService = GCloudAuthService(
                customGCloudPath: customGCloudPath,
                runner: runner
            )
        }
    }

    private final class AccessTokenBox: @unchecked Sendable {
        private let lock = NSLock()
        private var token: String

        init(_ token: String) {
            self.token = token
        }

        var value: String {
            lock.withLock { token }
        }

        func update(_ newToken: String) {
            lock.withLock { token = newToken }
        }
    }

    static func validateEndpointParameters(
        projectID: String,
        location: String,
        modelID: String
    ) throws {
        guard isAllowedASCII(location, extraScalars: "-"),
              !location.isEmpty
        else {
            throw VertexAIError.invalidEndpointURL("無效的 Vertex AI Location：\(location)")
        }
        guard isAllowedASCII(projectID, extraScalars: ".:-"),
              !projectID.isEmpty,
              !projectID.contains("..")
        else {
            throw VertexAIError.invalidEndpointURL("無效的 GCP Project ID：\(projectID)")
        }
        guard isAllowedASCII(modelID, extraScalars: "._-"),
              !modelID.isEmpty,
              !modelID.contains("..")
        else {
            throw VertexAIError.invalidEndpointURL("無效的 Vertex AI Model ID：\(modelID)")
        }
    }

    static func normalizedAndValidatedBucket(_ rawBucket: String?) throws -> String? {
        guard var bucket = rawBucket?.trimmingCharacters(in: .whitespacesAndNewlines),
              !bucket.isEmpty
        else {
            return nil
        }
        if bucket.lowercased().hasPrefix("gs://") {
            bucket.removeFirst(5)
            if bucket.hasSuffix("/") {
                bucket.removeLast()
            }
        }
        guard !bucket.isEmpty,
              !bucket.contains(".."),
              isAllowedASCII(bucket, extraScalars: "._-")
        else {
            throw VertexAIError.invalidEndpointURL("無效的 GCS Bucket 名稱：\(bucket)")
        }
        return bucket
    }

    private static func isAllowedASCII(_ value: String, extraScalars: String) -> Bool {
        let extra = Set(extraScalars.unicodeScalars)
        return value.unicodeScalars.allSatisfy { scalar in
            ("a"..."z").contains(scalar)
                || ("A"..."Z").contains(scalar)
                || ("0"..."9").contains(scalar)
                || extra.contains(scalar)
        }
    }

    public func getConfiguration() -> Configuration {
        lock.withLock { config }
    }

    public static func validateModelLocationCompatibility(
        modelID: String,
        location: String
    ) throws {
        let trimmedModel = modelID.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedLocation = location.trimmingCharacters(in: .whitespacesAndNewlines)
        let resolvedLocation = trimmedLocation.isEmpty ? "global" : trimmedLocation
        if trimmedModel == "gemini-4-neon" || trimmedModel == "gemini-4-hydrogen" {
            let supportedLocations: Set<String> = ["global", "us", "eu"]
            guard supportedLocations.contains(resolvedLocation) else {
                throw VertexAIError.unsupportedModelLocation(
                    modelID: trimmedModel,
                    location: resolvedLocation
                )
            }
        }
    }

    public static func compatibleLocation(
        forModelID modelID: String,
        preferredLocation: String
    ) -> (location: String, didFallbackToGlobal: Bool) {
        let trimmedLocation = preferredLocation.trimmingCharacters(in: .whitespacesAndNewlines)
        let resolvedLocation = trimmedLocation.isEmpty ? "global" : trimmedLocation
        do {
            try validateModelLocationCompatibility(
                modelID: modelID,
                location: resolvedLocation
            )
            return (resolvedLocation, false)
        } catch {
            return ("global", true)
        }
    }

    /// 驗證 gcloud OAuth 憑證、專案與指定區域下之所選模型是否可用（回傳實際解析之 projectID）
    public func validateConnectionAndModel(
        projectID: String?,
        location: String,
        modelID: String
    ) async throws -> String {
        let trimmedLocation = location.trimmingCharacters(in: .whitespacesAndNewlines)
        let resolvedLocation = trimmedLocation.isEmpty ? "global" : trimmedLocation
        let trimmedModel = modelID.trimmingCharacters(in: .whitespacesAndNewlines)

        try Self.validateModelLocationCompatibility(
            modelID: trimmedModel,
            location: resolvedLocation
        )

        let authService = lock.withLock { self.authService }
        let resolvedProjectID: String
        if let explicit = projectID?.trimmingCharacters(in: .whitespacesAndNewlines),
           !explicit.isEmpty
        {
            resolvedProjectID = explicit
        } else {
            do {
                resolvedProjectID = try await authService.getDefaultProjectID(forceRefresh: true)
            } catch is CancellationError {
                throw CancellationError()
            } catch let authError as GCloudAuthError where authError == .cancelled {
                throw CancellationError()
            } catch {
                throw VertexAIError.authenticationFailed(error.localizedDescription)
            }
        }

        try Self.validateEndpointParameters(
            projectID: resolvedProjectID,
            location: resolvedLocation,
            modelID: trimmedModel
        )

        let accessToken: String
        do {
            accessToken = try await authService.getAccessToken(forceRefresh: true)
        } catch is CancellationError {
            throw CancellationError()
        } catch let authError as GCloudAuthError where authError == .cancelled {
            throw CancellationError()
        } catch {
            throw VertexAIError.authenticationFailed(error.localizedDescription)
        }

        let host = resolvedLocation == "global"
            ? "aiplatform.googleapis.com"
            : "\(resolvedLocation)-aiplatform.googleapis.com"
        let baseModelPath = "https://\(host)/v1/projects/\(resolvedProjectID)/locations/\(resolvedLocation)/publishers/google/models/\(trimmedModel)"
        guard let getURL = URL(string: baseModelPath) else {
            throw VertexAIError.invalidEndpointURL(baseModelPath)
        }

        var getRequest = URLRequest(url: getURL)
        getRequest.httpMethod = "GET"
        getRequest.setValue("Bearer \(accessToken)", forHTTPHeaderField: "Authorization")
        getRequest.timeoutInterval = 15

        let (getData, getResponse) = try await urlSession.data(for: getRequest)
        guard let getHTTP = getResponse as? HTTPURLResponse else {
            throw VertexAIError.invalidJSONResponse
        }
        if getHTTP.statusCode == 200 {
            return resolvedProjectID
        }

        let finalData: Data
        let finalHTTP: HTTPURLResponse
        if getHTTP.statusCode == 404 || getHTTP.statusCode == 405 {
            guard let countURL = URL(string: "\(baseModelPath):countTokens") else {
                throw VertexAIError.invalidEndpointURL("\(baseModelPath):countTokens")
            }
            var countRequest = URLRequest(url: countURL)
            countRequest.httpMethod = "POST"
            countRequest.setValue("Bearer \(accessToken)", forHTTPHeaderField: "Authorization")
            countRequest.setValue("application/json", forHTTPHeaderField: "Content-Type")
            countRequest.httpBody = Data(#"{"contents":[{"role":"user","parts":[{"text":"ok"}]}]}"#.utf8)
            countRequest.timeoutInterval = 15

            let (countData, countResponse) = try await urlSession.data(for: countRequest)
            guard let countHTTP = countResponse as? HTTPURLResponse else {
                throw VertexAIError.invalidJSONResponse
            }
            if countHTTP.statusCode == 200 {
                return resolvedProjectID
            }
            finalData = countData
            finalHTTP = countHTTP
        } else {
            finalData = getData
            finalHTTP = getHTTP
        }

        let errorMsg = GeminiResponseParser.errorMessage(from: finalData)
        switch finalHTTP.statusCode {
        case 401:
            throw VertexAIError.authenticationFailed("OAuth 憑證無效或已過期，請重新執行 gcloud auth login。")
        case 403:
            throw VertexAIError.permissionDenied(
                projectID: resolvedProjectID,
                location: resolvedLocation,
                modelID: trimmedModel
            )
        case 404:
            throw VertexAIError.modelOrLocationNotFound(
                projectID: resolvedProjectID,
                location: resolvedLocation,
                modelID: trimmedModel
            )
        case 429:
            if GeminiTransportHelper.isDailyQuotaExceeded(data: finalData, message: errorMsg) {
                throw VertexAIError.quotaExceeded(errorMsg)
            }
            throw VertexAIError.rateLimited(
                message: errorMsg,
                retryAfterSeconds: GeminiTransportHelper.retryAfterSeconds(response: finalHTTP, data: finalData)
            )
        default:
            throw VertexAIError.requestFailed(statusCode: finalHTTP.statusCode, message: errorMsg)
        }
    }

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
        let rawLocation = currentConfig.location
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let location = rawLocation.isEmpty ? "global" : rawLocation
        try Self.validateModelLocationCompatibility(
            modelID: currentConfig.modelID,
            location: location
        )
        let authService = lock.withLock { self.authService }

        let resolvedProjectID: String
        if let explicitID = currentConfig.projectID,
           !explicitID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            resolvedProjectID = explicitID.trimmingCharacters(
                in: .whitespacesAndNewlines
            )
        } else {
            do {
                resolvedProjectID = try await CloudBudgetContext.perform(stage: "auth") { try await authService.getDefaultProjectID() }
            } catch is CancellationError {
                throw CancellationError()
            } catch let authError as GCloudAuthError where authError == .cancelled {
                throw CancellationError()
            } catch {
                try CloudBudgetContext.check("auth")
                throw VertexAIError.authenticationFailed(
                    "無法取得 GCP Project ID：\(error.localizedDescription)"
                )
            }
        }

        let initialAccessToken: String
        do {
            initialAccessToken = try await CloudBudgetContext.perform(stage: "auth") { try await authService.getAccessToken() }
        } catch is CancellationError {
            throw CancellationError()
        } catch let authError as GCloudAuthError where authError == .cancelled {
            throw CancellationError()
        } catch {
            try CloudBudgetContext.check("auth")
            throw VertexAIError.authenticationFailed(error.localizedDescription)
        }

        try Self.validateEndpointParameters(
            projectID: resolvedProjectID,
            location: location,
            modelID: currentConfig.modelID
        )
        let validatedBucket = try Self.normalizedAndValidatedBucket(currentConfig.gcsBucket)
        let tokenBox = AccessTokenBox(initialAccessToken)

        var preparedAudio = try await prepareAudioPart(
            bucket: validatedBucket,
            authService: authService,
            accessToken: tokenBox.value,
            onTokenRefreshed: { freshToken in
                tokenBox.update(freshToken)
            },
            audioData: audioData,
            audioFileURL: audioFileURL,
            mimeType: mimeType,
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
                    projectID: resolvedProjectID,
                    location: location,
                    preparedAudio: preparedAudio.audioPart,
                    tokenBox: tokenBox,
                    authService: authService,
                    audioByteCount: preparedAudio.byteCount,
                    terms: terms,
                    customPrompt: customPrompt,
                    recordingContext: recordingContext,
                    timeOffsetSeconds: timeOffsetSeconds,
                    thinkingLevel: currentConfig.thinkingLevel,
                    fallbackPolicy: currentConfig.fallbackPolicy,
                    workingDirectory: workingDirectory,
                    logger: logger
                )
            } catch {
                var failure = error
                let priorStage = CloudBudgetContext.current?.stage
                do {
                    if !rebuilt, case let .requestFailed(statusCode, _) = error as? VertexAIError,
                       [400, 403, 404, 410].contains(statusCode), let bucket = preparedAudio.gcsBucket,
                       let name = preparedAudio.gcsObjectName,
                       (CloudNetworkContext.segmentAttempts?.quota(for: currentConfig.modelID).count ?? 4) < 4,
                       try await gcsObjectIsMissing(bucket: bucket, objectName: name, accessToken: tokenBox.value, logger: logger) {
                        rebuilt = true
                        preparedAudio = try await prepareAudioPart(
                            bucket: bucket,
                            authService: authService,
                            accessToken: tokenBox.value,
                            onTokenRefreshed: { freshToken in
                                tokenBox.update(freshToken)
                            },
                            audioData: audioData,
                            audioFileURL: audioFileURL,
                            mimeType: mimeType,
                            workingDirectory: workingDirectory,
                            logger: logger
                        )
                        continue
                    }
                    if let priorStage { CloudBudgetContext.current?.restoreStage(priorStage) }
                } catch { failure = error }
                await deletePreparedGCSObject(
                    preparedAudio,
                    accessToken: tokenBox.value,
                    authService: authService,
                    logger: logger
                )
                throw failure
            }
            await deletePreparedGCSObject(
                preparedAudio,
                accessToken: tokenBox.value,
                authService: authService,
                logger: logger
            )
            return result
        }
    }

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
        projectID: String,
        location: String,
        preparedAudio: [String: Any],
        tokenBox: AccessTokenBox,
        authService: GCloudAuthService,
        audioByteCount: Int,
        terms: [String],
        customPrompt: String,
        recordingContext: String,
        timeOffsetSeconds: Double,
        thinkingLevel: GeminiThinkingLevel,
        fallbackPolicy: CloudFallbackPolicy,
        workingDirectory: URL?,
        logger: ((_ level: String, _ message: String) -> Void)?
    ) async throws -> CloudTranscriptionResult {
        let fastFailover = lock.withLock { config.rateLimitFastFailover }
        let resolvedRequestedModelID = requestedModelIDOverride ?? preferredModelID
        return try await GeminiGenerationRetry.run(
            preferredModelID: preferredModelID, fallbackPolicy: fallbackPolicy,
            maxRateLimitSends: fastFailover ? 2 : 4,
            serviceName: "Vertex Gemini", logger: logger
        ) { modelID, retryCount, localFallbackReason in
            let combinedReasonParts = [routeFallbackReason, localFallbackReason]
                .compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty }
            let resolvedFallbackReason = combinedReasonParts.isEmpty
                ? nil
                : combinedReasonParts.joined(separator: "；")
            do {
                let generated = try await self.generateTranscript(
                    requestedModelID: resolvedRequestedModelID,
                    effectiveModelID: modelID,
                    retryCount: retryCount,
                    priorRetryCount: priorRetryCount,
                    fallbackReason: resolvedFallbackReason,
                    projectID: projectID,
                    location: location,
                    preparedAudio: preparedAudio,
                    accessToken: tokenBox.value,
                    onTokenRefreshed: { freshToken in
                        tokenBox.update(freshToken)
                    },
                    authService: authService,
                    inputByteCount: audioByteCount,
                    terms: terms,
                    customPrompt: customPrompt,
                    recordingContext: recordingContext,
                    timeOffsetSeconds: timeOffsetSeconds,
                    thinkingLevel: thinkingLevel,
                    workingDirectory: workingDirectory,
                    logger: logger
                )
                tokenBox.update(generated.accessToken)
                return generated.result
            } catch {
                throw CloudRecordingContext.redactedError(error, context: recordingContext)
            }
        }
    }

    static func isRetryableServerFailure(_ error: VertexAIError) -> Bool {
        GeminiGenerationRetry.isRetryableServerFailure(error)
    }

    private struct PreparedAudio {
        let audioPart: [String: Any]
        let gcsBucket: String?
        let gcsObjectName: String?
        let byteCount: Int
    }

    /// Generation retries reuse preparation; only a confirmed missing URI is rebuilt.
    private func prepareAudioPart(
        bucket: String?,
        authService: GCloudAuthService,
        accessToken: String,
        onTokenRefreshed: ((String) -> Void)? = nil,
        audioData: Data,
        audioFileURL: URL?,
        mimeType: String,
        workingDirectory: URL?,
        logger: ((_ level: String, _ message: String) -> Void)?
    ) async throws -> PreparedAudio {
        // 第二層優先：若有設定 GCS Bucket 則走 GCS 上傳
        if let bucket, !bucket.isEmpty {
            let objectName = "\(GCSCleanupLedger.objectPrefix)\(UUID().uuidString).mp3"
            logger?("info", "使用設定的 GCS 儲存貯體串流上傳音訊...")

            do {
                try cleanupLedger?.add(bucket: bucket, objectName: objectName)
            } catch {
                logger?("warning", "無法登記雲端暫存錄音；若刪除失敗將不會自動補刪。")
            }
            let latestTokenBox = AccessTokenBox(accessToken)
            let uploadedBytes: Int
            do {
                uploadedBytes = try await uploadToGCS(
                    bucket: bucket,
                    objectName: objectName,
                    audioData: audioData,
                    audioFileURL: audioFileURL,
                    mimeType: mimeType,
                    accessToken: accessToken,
                    authService: authService,
                    onTokenRefreshed: { freshToken in
                        latestTokenBox.update(freshToken)
                        onTokenRefreshed?(freshToken)
                    },
                    workingDirectory: workingDirectory,
                    logger: logger
                )
            } catch {
                await deleteGCSObjectShielded(
                    bucket: bucket,
                    objectName: objectName,
                    accessToken: latestTokenBox.value,
                    authService: authService,
                    logger: logger
                )
                throw error
            }

            return PreparedAudio(
                audioPart: [
                    "fileData": [
                        "mimeType": mimeType,
                        "fileUri": "gs://\(bucket)/\(objectName)"
                    ]
                ],
                gcsBucket: bucket,
                gcsObjectName: objectName,
                byteCount: uploadedBytes
            )
        }

        // 第一層路徑：Inline Base64 透過檔案串流 POST
        let resolvedInlineData: Data
        if let audioFileURL {
            resolvedInlineData = try Data(contentsOf: audioFileURL, options: .mappedIfSafe)
        } else {
            resolvedInlineData = audioData
        }
        guard resolvedInlineData.count <= Self.maximumInlineAudioBytes else {
            throw VertexAIError.audioPayloadTooLarge(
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
            gcsBucket: nil,
            gcsObjectName: nil,
            byteCount: resolvedInlineData.count
        )
    }

    private func deletePreparedGCSObject(
        _ prepared: PreparedAudio,
        accessToken: String,
        authService: GCloudAuthService,
        logger: ((_ level: String, _ message: String) -> Void)?
    ) async {
        guard let bucket = prepared.gcsBucket, let objectName = prepared.gcsObjectName else {
            return
        }
        await deleteGCSObjectShielded(
            bucket: bucket,
            objectName: objectName,
            accessToken: accessToken,
            authService: authService,
            logger: logger
        )
    }

    private func generateTranscript(
        requestedModelID: String,
        effectiveModelID: String,
        retryCount: Int,
        priorRetryCount: Int = 0,
        fallbackReason: String?,
        projectID: String,
        location: String,
        preparedAudio: [String: Any],
        accessToken: String,
        onTokenRefreshed: ((String) -> Void)? = nil,
        authService: GCloudAuthService,
        inputByteCount: Int,
        terms: [String],
        customPrompt: String,
        recordingContext: String,
        timeOffsetSeconds: Double,
        thinkingLevel: GeminiThinkingLevel,
        workingDirectory: URL?,
        logger: ((_ level: String, _ message: String) -> Void)?
    ) async throws -> (result: CloudTranscriptionResult, accessToken: String) {
        try Self.validateEndpointParameters(
            projectID: projectID,
            location: location,
            modelID: effectiveModelID
        )
        let host = location == "global"
            ? "aiplatform.googleapis.com"
            : "\(location)-aiplatform.googleapis.com"
        let endpointString = "https://\(host)/v1/projects/\(projectID)/locations/\(location)/publishers/google/models/\(effectiveModelID):streamGenerateContent?alt=sse"
        guard let endpointURL = URL(string: endpointString) else {
            throw VertexAIError.invalidEndpointURL(endpointString)
        }

        return try await sendGenerateContentRequest(
            requestedModelID: requestedModelID,
            effectiveModelID: effectiveModelID,
            retryCount: retryCount,
            priorRetryCount: priorRetryCount,
            fallbackReason: fallbackReason,
            resolvedLocation: location,
            endpointURL: endpointURL,
            responseMode: .geminiSSE,
            accessToken: accessToken,
            onTokenRefreshed: onTokenRefreshed,
            authService: authService,
            inputByteCount: inputByteCount,
            inputPart: preparedAudio,
            systemInstructionText: buildSystemInstruction(),
            userPromptText: buildUserPrompt(
                terms: terms,
                customPrompt: customPrompt,
                timeOffsetSeconds: timeOffsetSeconds
            ),
            requestDescription: "轉錄",
            maximumOutputTokens: GeminiGenerationConfig.transcriptionOutputTokens(modelID: effectiveModelID),
            thinkingLevel: thinkingLevel,
            recordingContext: recordingContext,
            workingDirectory: workingDirectory,
            logger: logger
        )
    }

    /// 對已完成合併的逐字稿產生一次文字摘要。
    ///
    /// 這個 API 與音訊轉錄分開，避免每個音訊分段都各自摘要，
    /// 也確保逐字稿回應不會被摘要內容混入。
    func summarizeTranscript(
        _ transcript: String,
        workingDirectory: URL? = nil,
        logger: ((_ level: String, _ message: String) -> Void)? = nil
    ) async throws -> String {
        try await summarizeTranscriptDetailed(
            transcript,
            workingDirectory: workingDirectory,
            logger: logger
        ).text
    }

    public func summarizeTranscriptDetailed(
        _ transcript: String,
        requestedModelIDOverride: String? = nil,
        priorRetryCount: Int = 0,
        routeFallbackReason: String? = nil,
        workingDirectory: URL? = nil,
        logger: ((_ level: String, _ message: String) -> Void)? = nil
    ) async throws -> CloudTranscriptionResult {
        let trimmedTranscript = transcript.trimmingCharacters(
            in: .whitespacesAndNewlines
        )
        guard !trimmedTranscript.isEmpty else {
            throw VertexAIError.emptyResponse
        }

        let currentConfig = getConfiguration()
        let resolvedLocation = currentConfig.location
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let location = resolvedLocation.isEmpty ? "global" : resolvedLocation
        try Self.validateModelLocationCompatibility(
            modelID: currentConfig.modelID,
            location: location
        )
        let authService = lock.withLock { self.authService }
        let resolvedProjectID: String
        if let explicitID = currentConfig.projectID,
           !explicitID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            resolvedProjectID = explicitID.trimmingCharacters(
                in: .whitespacesAndNewlines
            )
        } else {
            do {
                resolvedProjectID = try await CloudBudgetContext.perform(stage: "auth") { try await authService.getDefaultProjectID() }
            } catch is CancellationError {
                throw CancellationError()
            } catch let authError as GCloudAuthError where authError == .cancelled {
                throw CancellationError()
            } catch {
                try CloudBudgetContext.check("auth")
                throw VertexAIError.authenticationFailed(
                    "無法取得 GCP Project ID：\(error.localizedDescription)"
                )
            }
        }

        let accessToken: String
        do {
            accessToken = try await CloudBudgetContext.perform(stage: "auth") { try await authService.getAccessToken() }
        } catch is CancellationError {
            throw CancellationError()
        } catch let authError as GCloudAuthError where authError == .cancelled {
            throw CancellationError()
        } catch {
            try CloudBudgetContext.check("auth")
            throw VertexAIError.authenticationFailed(error.localizedDescription)
        }

        try Self.validateEndpointParameters(
            projectID: resolvedProjectID,
            location: location,
            modelID: currentConfig.modelID
        )
        let host = location == "global"
            ? "aiplatform.googleapis.com"
            : "\(location)-aiplatform.googleapis.com"
        let endpointString = "https://\(host)/v1/projects/\(resolvedProjectID)/locations/\(location)/publishers/google/models/\(currentConfig.modelID):generateContent"
        guard let endpointURL = URL(string: endpointString) else {
            throw VertexAIError.invalidEndpointURL(endpointString)
        }

        let result = try await sendGenerateContentRequest(
            requestedModelID: requestedModelIDOverride ?? currentConfig.modelID,
            effectiveModelID: currentConfig.modelID,
            retryCount: 0,
            priorRetryCount: priorRetryCount,
            fallbackReason: routeFallbackReason,
            resolvedLocation: location,
            endpointURL: endpointURL,
            responseMode: .unaryJSON,
            accessToken: accessToken,
            authService: authService,
            inputByteCount: trimmedTranscript.utf8.count,
            inputPart: ["text": trimmedTranscript],
            systemInstructionText: """
你是逐字稿摘要工具。請根據完整逐字稿整理精簡、忠於原文的繁體中文摘要。不得補充原文沒有的事實，不使用 Markdown，不要輸出「摘要：」前綴。
""",
            userPromptText: "請直接輸出這份完整逐字稿的精簡摘要。",
            requestDescription: "摘要",
            maximumOutputTokens: GeminiGenerationConfig.summaryOutputTokens(modelID: currentConfig.modelID),
            thinkingLevel: currentConfig.thinkingLevel,
            isSummary: true,
            workingDirectory: workingDirectory,
            logger: logger
        )
        return result.result
    }

    private func sendGenerateContentRequest(
        requestedModelID: String,
        effectiveModelID: String,
        retryCount: Int,
        priorRetryCount: Int = 0,
        fallbackReason: String?,
        resolvedLocation: String,
        endpointURL: URL,
        responseMode: CloudResponseMode,
        accessToken: String,
        onTokenRefreshed: ((String) -> Void)? = nil,
        authService: GCloudAuthService,
        inputByteCount: Int,
        inputPart: [String: Any],
        systemInstructionText: String,
        userPromptText: String,
        requestDescription: String,
        maximumOutputTokens: Int,
        thinkingLevel: GeminiThinkingLevel,
        recordingContext: String = "",
        isSummary: Bool? = nil,
        workingDirectory: URL?,
        logger: ((_ level: String, _ message: String) -> Void)?
    ) async throws -> (result: CloudTranscriptionResult, accessToken: String) {
        var resolvedAccessToken = accessToken
        let effectiveThinkingLevel = GeminiGenerationConfig.resolvedThinkingLevel(
            thinkingLevel, modelID: effectiveModelID)
        let generationConfig = GeminiGenerationConfig.make(
            maxOutputTokens: maximumOutputTokens,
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
                "parts": [
                    ["text": systemInstructionText]
                ]
            ],
            "contents": [
                [
                    "role": "user",
                    "parts": [
                        inputPart,
                        ["text": userPromptText]
                    ]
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

        // 將請求寫入工作暫存檔進行串流上傳，禁止整包塞進 URLRequest.httpBody
        let tempRequestFile = try GeminiTransportHelper.writeTemporaryRequestFile(
            data: requestData,
            in: workingDirectory,
            prefix: "vertex_generate"
        )
        defer {
            try? FileManager.default.removeItem(at: tempRequestFile)
        }

        var urlRequest = URLRequest(url: endpointURL)
        urlRequest.httpMethod = "POST"
        urlRequest.setValue("Bearer \(resolvedAccessToken)", forHTTPHeaderField: "Authorization")
        urlRequest.setValue("application/json; charset=utf-8", forHTTPHeaderField: "Content-Type")
        if responseMode == .geminiSSE {
            urlRequest.setValue("text/event-stream", forHTTPHeaderField: "Accept")
        }
        urlRequest.timeoutInterval = GeminiGenerationConfig.requestTimeout(modelID: effectiveModelID)

        let startedAt = Date()
        var (data, httpResponse) = try await sendWithPOSIXRetry(
            request: urlRequest,
            fileURL: tempRequestFile,
            responseMode: responseMode,
            session: urlSession,
            logger: logger
        )

        // 若遇 401 Token 過期，自動刷新並重試一次（共用 4 次發送配額，不得額外開通第 5 次）
        if httpResponse.statusCode == 401, (CloudNetworkContext.generation?.count ?? 0) < 4 {
            CloudDiagnosticContext.current?.retry(.authenticationRefresh)
            authService.invalidateToken()
            do {
                let freshToken = try await CloudBudgetContext.perform(stage: "auth") { try await authService.getAccessToken(forceRefresh: true) }
                resolvedAccessToken = freshToken
                onTokenRefreshed?(freshToken)
            } catch is CancellationError {
                throw CancellationError()
            } catch let authError as GCloudAuthError where authError == .cancelled {
                throw CancellationError()
            } catch {
                try CloudBudgetContext.check("auth")
                throw VertexAIError.authenticationFailed(
                    "Access Token 已失效，重新驗證仍失敗：\(error.localizedDescription)"
                )
            }
            // A refreshed credential does not turn a subsequent transport
            // failure into an authentication failure.
            urlRequest.setValue("Bearer \(resolvedAccessToken)", forHTTPHeaderField: "Authorization")
            let retryResult = try await sendWithPOSIXRetry(
                request: urlRequest,
                fileURL: tempRequestFile,
                responseMode: responseMode,
                session: urlSession,
                logger: logger
            )
            data = retryResult.0
            httpResponse = retryResult.1
        }

        logger?(
            "info",
            "Vertex AI \(requestDescription)回應：HTTP \(httpResponse.statusCode)，輸入 \(inputByteCount) bytes，JSON \(requestData.count) bytes，要求 \(requestedModelID)，實際請求 \(effectiveModelID)，location \(resolvedLocation)。"
        )

        guard httpResponse.statusCode == 200 else {
            let errorMsg = GeminiResponseParser.errorMessage(from: data)
            if httpResponse.statusCode == 429 {
                if GeminiTransportHelper.isDailyQuotaExceeded(
                    data: data,
                    message: errorMsg
                ) {
                    throw VertexAIError.quotaExceeded(errorMsg)
                }
                throw VertexAIError.rateLimited(
                    message: errorMsg,
                    retryAfterSeconds: GeminiTransportHelper.retryAfterSeconds(
                        response: httpResponse,
                        data: data
                    )
                )
            }
            throw VertexAIError.requestFailed(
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
            effectiveBackendType: .vertexAI,
            retryCount: max(0, priorRetryCount) + localRetryCount,
            fallbackReason: fallbackReason,
            thinkingLevel: effectiveThinkingLevel,
            latencySeconds: Date().timeIntervalSince(startedAt),
            isSummary: isSummary
        )
        return (
            CloudTranscriptionResult(text: text, metadata: metadata),
            resolvedAccessToken
        )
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
            guard let http = response as? HTTPURLResponse else { throw VertexAIError.invalidJSONResponse }
            return (data, http)
        } catch {
            if GeminiTransportHelper.isPOSIXMessageTooLarge(error) { throw VertexAIError.transportMessageTooLarge }
            if let sseError = error as? GeminiSSEError {
                throw VertexAIError.requestFailed(statusCode: 200, message: sseError.localizedDescription)
            }
            throw error
        }
    }

    /// 上傳音檔至 Google Cloud Storage（若提供 audioFileURL 則直接零拷貝串流上傳）
    @discardableResult
    private func uploadToGCS(
        bucket: String,
        objectName: String,
        audioData: Data,
        audioFileURL: URL?,
        mimeType: String,
        accessToken: String,
        authService: GCloudAuthService,
        onTokenRefreshed: ((String) -> Void)? = nil,
        workingDirectory: URL?,
        logger: ((_ level: String, _ message: String) -> Void)?
    ) async throws -> Int {
        let uploadSourceURL: URL
        let temporaryFileToDelete: URL?
        let byteCount: Int
        let expectedHash: String

        if let audioFileURL {
            let mapped = try Data(contentsOf: audioFileURL, options: .mappedIfSafe)
            uploadSourceURL = audioFileURL
            temporaryFileToDelete = nil
            byteCount = mapped.count
            expectedHash = Data(Insecure.MD5.hash(data: mapped)).base64EncodedString()
        } else {
            let tempAudioFile = try GeminiTransportHelper.writeTemporaryRequestFile(
                data: audioData,
                in: workingDirectory,
                prefix: "gcs_audio"
            )
            uploadSourceURL = tempAudioFile
            temporaryFileToDelete = tempAudioFile
            byteCount = audioData.count
            expectedHash = Data(Insecure.MD5.hash(data: audioData)).base64EncodedString()
        }
        defer {
            if let temporaryFileToDelete {
                try? FileManager.default.removeItem(at: temporaryFileToDelete)
            }
        }

        guard let encodedName = objectName.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed),
              let uploadURL = URL(string: "https://storage.googleapis.com/upload/storage/v1/b/\(bucket)/o?uploadType=media&name=\(encodedName)") else {
            throw VertexAIError.invalidEndpointURL("GCS Upload URL 格式錯誤")
        }

        func performUpload(bearerToken: String) async throws -> Int {
            var request = URLRequest(url: uploadURL)
            request.httpMethod = "POST"
            request.setValue("Bearer \(bearerToken)", forHTTPHeaderField: "Authorization")
            request.setValue(mimeType, forHTTPHeaderField: "Content-Type")
            request.setValue("\(byteCount)", forHTTPHeaderField: "Content-Length")
            request.timeoutInterval = 300

            let (_, response) = try await GeminiTransportHelper.budgetedUpload(
                session: urlSession,
                request: request,
                fileURL: uploadSourceURL,
                stage: .upload,
                responseMode: .rawData,
                attempts: CloudNetworkContext.segmentAttempts?.quota(for: "preparation:gcsUpload", stage: .upload),
                logger: logger,
                confirmUpload: {
                    let (data, response) = try await self.gcsMetadata(bucket: bucket, objectName: objectName, accessToken: bearerToken, logger: logger)
                    guard response.statusCode == 200,
                          let object = try JSONSerialization.jsonObject(with: data) as? [String: Any],
                          object["name"] as? String == objectName,
                          object["size"] as? String == String(byteCount),
                          object["md5Hash"] as? String == expectedHash else { return nil }
                    return (data, response)
                })
            guard let httpResponse = response as? HTTPURLResponse else { throw VertexAIError.invalidJSONResponse }

            if httpResponse.statusCode < 200 || httpResponse.statusCode >= 300 {
                throw CloudHTTPFailure(status: httpResponse.statusCode, stage: .upload)
            }
            return byteCount
        }

        do {
            return try await performUpload(bearerToken: accessToken)
        } catch let httpError as CloudHTTPFailure where httpError.status == 401 && httpError.stage == .upload {
            authService.invalidateToken()
            let refreshed: String
            do {
                refreshed = try await CloudBudgetContext.perform(stage: "auth") {
                    try await authService.getAccessToken(forceRefresh: true)
                }
            } catch is CancellationError {
                throw CancellationError()
            } catch let authError as GCloudAuthError where authError == .cancelled {
                throw CancellationError()
            } catch {
                try CloudBudgetContext.check("auth")
                throw VertexAIError.authenticationFailed(
                    "GCS 上傳回報 HTTP 401，重新取得 Access Token 失敗：\(error.localizedDescription)"
                )
            }
            CloudDiagnosticContext.current?.retry(.authenticationRefresh)
            onTokenRefreshed?(refreshed)
            return try await performUpload(bearerToken: refreshed)
        }
    }

    /// 刪除 GCS 遠端暫存物件
    private func gcsMetadata(
        bucket: String,
        objectName: String,
        accessToken: String,
        logger: ((_ level: String, _ message: String) -> Void)? = nil
    ) async throws -> (Data, HTTPURLResponse) {
        guard let encoded = objectName.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed),
              let url = URL(string: "https://storage.googleapis.com/storage/v1/b/\(bucket)/o/\(encoded)") else {
            throw VertexAIError.invalidEndpointURL("GCS metadata URL 格式錯誤")
        }
        var request = URLRequest(url: url)
        request.setValue("Bearer \(accessToken)", forHTTPHeaderField: "Authorization")
        request.timeoutInterval = 15
        let (data, response) = try await GeminiTransportHelper.budgetedData(
            session: urlSession,
            request: request,
            stage: "poll",
            responseMode: .unaryJSON,
            logger: logger
        )
        guard let http = response as? HTTPURLResponse else { throw VertexAIError.invalidJSONResponse }
        return (data, http)
    }

    private func gcsObjectIsMissing(
        bucket: String,
        objectName: String,
        accessToken: String,
        logger: ((_ level: String, _ message: String) -> Void)? = nil
    ) async throws -> Bool {
        let (_, response) = try await gcsMetadata(bucket: bucket, objectName: objectName, accessToken: accessToken, logger: logger)
        return [404, 410].contains(response.statusCode)
    }

    private func deleteGCSObjectShielded(
        bucket: String,
        objectName: String,
        accessToken: String,
        authService: GCloudAuthService,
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
                do {
                    let failure = try await cleanupBudget.withDeadline(stage: "cleanup") {
                        let cleanupToken = (try? await authService.getAccessToken())
                            ?? accessToken
                        return await self.deleteGCSObject(
                            bucket: bucket,
                            objectName: objectName,
                            accessToken: cleanupToken,
                            authService: authService,
                            session: cleanupSession
                        )
                    }
                    if let failure { logger?("warning", Self.cleanupFailureMessage(failure.logCodeSummary)) }
                } catch {
                    logger?("warning", Self.cleanupFailureMessage("逾時"))
                }
            }
            return
        }
        let diagnostic = await Task.detached(priority: .utility) { [self] in
            // A generateContent 401 may have refreshed the cached token before
            // a later retry failed. Resolve inside the detached cleanup task so
            // cancellation cannot force DELETE to reuse the stale token.
            let cleanupToken = (try? await authService.getAccessToken())
                ?? accessToken
            return await deleteGCSObject(
                bucket: bucket,
                objectName: objectName,
                accessToken: cleanupToken,
                authService: authService
            )
        }.value
        if let diagnostic {
            logger?("warning", Self.cleanupFailureMessage(diagnostic.logCodeSummary))
        }
    }

    private static func cleanupFailureMessage(_ reason: String) -> String {
        "清理 GCS 暫存檔未完成（\(reason)）。下次啟動會再試，也可在設定的「Vertex 進階連線」重試。"
    }

    /// Retries deletions an earlier run could not confirm. Entries leave the
    /// ledger only when the server reports the object gone.
    public func retryPendingDeletions(before cutoff: Date) async {
        let pending = cleanupLedger?.entries(before: cutoff) ?? []
        guard !pending.isEmpty else { return }
        let authService = lock.withLock { self.authService }
        guard let token = try? await authService.getAccessToken() else { return }
        for entry in pending {
            _ = await deleteGCSObject(bucket: entry.bucket, objectName: entry.objectName,
                accessToken: token, authService: authService)
        }
    }

    internal func deleteGCSObject(
        bucket: String,
        objectName: String,
        accessToken: String,
        authService: GCloudAuthService? = nil,
        session: URLSession? = nil
    ) async -> CloudFailureDiagnostic? {
        guard let validatedBucket = try? Self.normalizedAndValidatedBucket(bucket),
              let encodedName = objectName.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed),
              !encodedName.isEmpty,
              let deleteURL = URL(string: "https://storage.googleapis.com/storage/v1/b/\(validatedBucket)/o/\(encodedName)") else {
            return CloudFailureDiagnostic(category: .invalidResponse, stage: .cleanup)
        }

        let activeSession = session ?? urlSession
        func sendDelete(bearerToken: String) async throws -> HTTPURLResponse? {
            var request = URLRequest(url: deleteURL)
            request.httpMethod = "DELETE"
            request.setValue("Bearer \(bearerToken)", forHTTPHeaderField: "Authorization")
            request.timeoutInterval = session == nil ? 5 : 10
            let (_, response) = try await activeSession.data(for: request)
            return response as? HTTPURLResponse
        }

        do {
            guard var httpResponse = try await sendDelete(bearerToken: accessToken) else {
                return CloudFailureDiagnostic(category: .invalidResponse, stage: .cleanup)
            }
            if httpResponse.statusCode == 401, let authService {
                authService.invalidateToken()
                if let refreshed = try? await authService.getAccessToken(forceRefresh: true),
                   let retried = try await sendDelete(bearerToken: refreshed)
                {
                    httpResponse = retried
                }
            }
            if httpResponse.statusCode == 200 || httpResponse.statusCode == 204 || httpResponse.statusCode == 404 {
                cleanupLedger?.remove(bucket: bucket, objectName: objectName)
                return nil
            }
            return CloudFailureDiagnostic.http(httpResponse.statusCode, stage: .cleanup)
        } catch {
            return CloudFailureDiagnostic.classify(error, stage: .cleanup)
        }
    }

    func buildSystemInstruction() -> String {
        GeminiTranscriptPrompt.systemInstruction
    }

    func buildUserPrompt(
        terms: [String],
        customPrompt: String,
        timeOffsetSeconds: Double
    ) -> String {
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
        try GeminiResponseParser.transcript(from: data, errors: VertexAIError.self,
            httpStatusCode: httpStatusCode, collapseBlankLines: true, recordingContextBlock: recordingContextBlock, summary: summary, logger: logger)
    }
}
