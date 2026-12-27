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
        case let .invalidEndpointURL(url): return "無效的 Vertex AI Endpoint URL：\(url)"
        case let .unsupportedModelLocation(modelID, location):
            return "模型 \(modelID) 在 Vertex AI 僅支援 global、us 或 eu 區域（目前設定為 \(location)）。"
        case let .authenticationFailed(reason): return "Vertex AI 驗證失敗：\(reason)"
        case let .permissionDenied(projectID, location, modelID):
            return "專案 \(projectID) 尚未啟用 Vertex AI API，或目前帳號缺少區域 \(location)／模型 \(modelID) 的 IAM 權限（HTTP 403）。"
        case let .modelOrLocationNotFound(projectID, location, modelID):
            return "在區域 \(location) 找不到模型 \(modelID)，或專案 \(projectID) 無權限存取該模型（HTTP 404）。"
        case let .audioPayloadTooLarge(sizeBytes, limitBytes):
            let sizeMB = Double(sizeBytes) / (1024 * 1024)
            let limitMB = Double(limitBytes) / (1024 * 1024)
            return "音檔過大（\(String(format: "%.1f", sizeMB)) MB），超過直接傳輸上限（\(String(format: "%.1f", limitMB)) MB）。請設定 GCS Bucket 或縮短音檔長度。"
        case let .requestFailed(statusCode, _): return "Vertex AI 請求失敗（HTTP \(statusCode)）。"
        case let .rateLimited(_, retryAfterSeconds):
            let delay = retryAfterSeconds.map { "，建議至少等待 \(String(format: "%.1f", $0)) 秒" } ?? ""
            return "Vertex AI 暫時達到速率限制\(delay)。"
        case .quotaExceeded: return "Vertex AI 當日配額已用完，短時間重試不會成功。"
        case .prohibitedContent: return "Google 內容安全政策攔截。"
        case let .promptBlocked(diagnostics): return diagnostics.userFacingMessage
        case let .incompleteResponse(finishReason, _):
            let code = GeminiDiagnosticCode.sanitized(finishReason) ?? "UNKNOWN"
            return "Vertex AI 回應未正常完成（\(code)）。為避免輸出不完整逐字稿，本次工作已停止。"
        case .emptyCompletedResponse: return "Vertex AI 回報完成（STOP），但未提供逐字稿文字。已完成片段會保留，可稍後重試未完成片段。"
        case .emptyResponse: return "Vertex AI 未回傳任何文字內容或候選結果。"
        case .invalidJSONResponse: return "Vertex AI 回傳的資料無法解讀為有效 JSON。"
        case .transportMessageTooLarge:
            return "連到 Google 的傳輸通道失敗（本機無法送出這包資料）。這不是音檔超過 Gemini 時長上限。請重試；若持續發生，需要改為先上傳音檔再轉錄。"
        case .gcsBucketRequired: return "Vertex AI 雲端轉錄需設定 GCS Bucket 以進行音訊上傳。請至設定填入 GCS Bucket 或改用 Google AI Studio 後端。"
        case let .vocabularyTooLarge(count): return "轉錄詞庫有 \(count) 個詞彙，超過 Google 模型上限 1000 個。"
        case .cancelled: return "轉錄程序已取消。"
        }
    }

    public var isExplicitSafetyPolicyBlock: Bool {
        switch self {
        case .prohibitedContent: return true
        case let .promptBlocked(diagnostics): return diagnostics.isExplicitSafetyPolicy
        default: return false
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
            projectID: String? = nil, location: String = "global",
            modelID: String = GeminiModelDescriptor.defaultCloudModelID, gcsBucket: String? = nil,
            includeSummary: Bool = false, thinkingLevel: GeminiThinkingLevel? = nil,
            fallbackPolicy: CloudFallbackPolicy = .disabled, rateLimitFastFailover: Bool = false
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

    private final class AccessTokenBox: @unchecked Sendable {
        private let lock = NSLock()
        private var token: String
        init(_ token: String) { self.token = token }
        var value: String { lock.withLock { token } }
        func update(_ newToken: String) { lock.withLock { token = newToken } }
    }

    private struct RemoteGCSObject {
        let bucket: String
        let objectName: String
    }

    private struct TranscriptionContext {
        let authService: GCloudAuthService
        let projectID: String
        let location: String
        let validatedBucket: String?
        let tokenBox: AccessTokenBox
    }

    private typealias CoreClient = GeminiCoreClient<VertexAIError>
    private var authService: GCloudAuthService
    private let core: CoreClient
    private let cleanupLedger: GCSCleanupLedger?
    private let lock = NSLock()
    private var config: Configuration

    public static let maximumInlineAudioBytes: Int = CoreClient.maximumInlineAudioBytes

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
        self.core = CoreClient(
            urlSession: urlSession, networkEnvironment: networkEnvironment,
            streamingLimits: streamingLimits, backendType: .vertexAI,
            serviceName: "Vertex Gemini", collapseBlankLines: true, tempFilePrefix: "vertex_generate")
        self.config = configuration
    }

    public func updateConfiguration(_ newConfig: Configuration) { lock.withLock { config = newConfig } }
    public func getConfiguration() -> Configuration { lock.withLock { config } }

    public func updateAuthentication(customGCloudPath: String?, runner: ProcessRunner) {
        lock.withLock {
            guard authService.configuredCustomGCloudPath != customGCloudPath else { return }
            authService = GCloudAuthService(customGCloudPath: customGCloudPath, runner: runner)
        }
    }

    static func validateEndpointParameters(projectID: String, location: String, modelID: String) throws {
        guard CoreClient.isAllowedASCII(location, extraScalars: "-"), !location.isEmpty else {
            throw VertexAIError.invalidEndpointURL("無效的 Vertex AI Location：\(location)")
        }
        guard CoreClient.isAllowedASCII(projectID, extraScalars: ".:-"), !projectID.isEmpty, !projectID.contains("..") else {
            throw VertexAIError.invalidEndpointURL("無效的 GCP Project ID：\(projectID)")
        }
        guard CoreClient.isAllowedASCII(modelID, extraScalars: "._-"), !modelID.isEmpty, !modelID.contains("..") else {
            throw VertexAIError.invalidEndpointURL("無效的 Vertex AI Model ID：\(modelID)")
        }
    }

    static func normalizedAndValidatedBucket(_ rawBucket: String?) throws -> String? {
        guard var bucket = rawBucket?.trimmingCharacters(in: .whitespacesAndNewlines), !bucket.isEmpty else { return nil }
        if bucket.lowercased().hasPrefix("gs://") {
            bucket.removeFirst(5)
            if bucket.hasSuffix("/") { bucket.removeLast() }
        }
        guard !bucket.isEmpty, !bucket.contains(".."),
              CoreClient.isAllowedASCII(bucket, extraScalars: "._-") else {
            throw VertexAIError.invalidEndpointURL("無效的 GCS Bucket 名稱：\(bucket)")
        }
        return bucket
    }

    public static func validateModelLocationCompatibility(modelID: String, location: String) throws {
        let trimmedModel = modelID.trimmingCharacters(in: .whitespacesAndNewlines)
        let resolvedLocation = normalizedLocation(location)
        if trimmedModel == "gemini-4-neon" || trimmedModel == "gemini-4-hydrogen" {
            guard ["global", "us", "eu"].contains(resolvedLocation) else {
                throw VertexAIError.unsupportedModelLocation(modelID: trimmedModel, location: resolvedLocation)
            }
        }
    }

    public static func compatibleLocation(
        forModelID modelID: String, preferredLocation: String
    ) -> (location: String, didFallbackToGlobal: Bool) {
        let resolvedLocation = normalizedLocation(preferredLocation)
        do {
            try validateModelLocationCompatibility(modelID: modelID, location: resolvedLocation)
            return (resolvedLocation, false)
        } catch {
            return ("global", true)
        }
    }

    private static func normalizedLocation(_ rawLocation: String) -> String {
        let trimmed = rawLocation.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? "global" : trimmed
    }

    private static func baseModelPath(projectID: String, location: String, modelID: String) -> String {
        let host = location == "global" ? "aiplatform.googleapis.com" : "\(location)-aiplatform.googleapis.com"
        return "https://\(host)/v1/projects/\(projectID)/locations/\(location)/publishers/google/models/\(modelID)"
    }

    private func runAuthStep<T>(
        stage: String?, errorPrefix: String = "", operation: @escaping () async throws -> T
    ) async throws -> T {
        do {
            if let stage { return try await CloudBudgetContext.perform(stage: stage, operation: operation) }
            return try await operation()
        } catch is CancellationError {
            throw CancellationError()
        } catch let authError as GCloudAuthError where authError == .cancelled {
            throw CancellationError()
        } catch {
            if let stage { try CloudBudgetContext.check(stage) }
            throw VertexAIError.authenticationFailed("\(errorPrefix)\(error.localizedDescription)")
        }
    }

    private func resolveAuthenticatedProjectAndToken(
        explicitProjectID: String?, location: String, modelID: String, stage: String?, forceRefresh: Bool
    ) async throws -> (authService: GCloudAuthService, projectID: String, accessToken: String) {
        let authService = lock.withLock { self.authService }
        let resolvedProjectID: String
        if let explicit = explicitProjectID?.trimmingCharacters(in: .whitespacesAndNewlines), !explicit.isEmpty {
            resolvedProjectID = explicit
        } else {
            resolvedProjectID = try await runAuthStep(
                stage: stage, errorPrefix: stage != nil ? "無法取得 GCP Project ID：" : ""
            ) {
                try await authService.getDefaultProjectID(forceRefresh: forceRefresh)
            }
        }
        try Self.validateEndpointParameters(projectID: resolvedProjectID, location: location, modelID: modelID)
        let accessToken = try await runAuthStep(stage: stage) {
            try await authService.getAccessToken(forceRefresh: forceRefresh)
        }
        return (authService, resolvedProjectID, accessToken)
    }

    /// 驗證 gcloud OAuth 憑證、專案與指定區域下之所選模型是否可用（回傳實際解析之 projectID）
    public func validateConnectionAndModel(projectID: String?, location: String, modelID: String) async throws -> String {
        let resolvedLocation = Self.normalizedLocation(location)
        let trimmedModel = modelID.trimmingCharacters(in: .whitespacesAndNewlines)
        try Self.validateModelLocationCompatibility(modelID: trimmedModel, location: resolvedLocation)

        let (_, resolvedProjectID, accessToken) = try await resolveAuthenticatedProjectAndToken(
            explicitProjectID: projectID, location: resolvedLocation, modelID: trimmedModel,
            stage: nil, forceRefresh: true)
        let basePath = Self.baseModelPath(projectID: resolvedProjectID, location: resolvedLocation, modelID: trimmedModel)
        if let failure = try await probeModelEndpoint(baseModelPath: basePath, accessToken: accessToken) {
            throw mapModelProbeError(
                data: failure.data, response: failure.response,
                projectID: resolvedProjectID, location: resolvedLocation, modelID: trimmedModel)
        }
        return resolvedProjectID
    }

    private func probeModelEndpoint(
        baseModelPath: String, accessToken: String
    ) async throws -> (data: Data, response: HTTPURLResponse)? {
        func sendProbe(urlString: String, method: String, body: Data? = nil) async throws -> (Data, HTTPURLResponse) {
            guard let url = URL(string: urlString) else { throw VertexAIError.invalidEndpointURL(urlString) }
            var request = URLRequest(url: url)
            request.httpMethod = method
            request.setValue("Bearer \(accessToken)", forHTTPHeaderField: "Authorization")
            if let body {
                request.setValue("application/json", forHTTPHeaderField: "Content-Type")
                request.httpBody = body
            }
            request.timeoutInterval = 15
            let (data, response) = try await core.urlSession.data(for: request)
            guard let http = response as? HTTPURLResponse else { throw VertexAIError.invalidJSONResponse }
            return (data, http)
        }
        let (getData, getHTTP) = try await sendProbe(urlString: baseModelPath, method: "GET")
        if getHTTP.statusCode == 200 { return nil }
        guard getHTTP.statusCode == 404 || getHTTP.statusCode == 405 else { return (getData, getHTTP) }
        let (countData, countHTTP) = try await sendProbe(
            urlString: "\(baseModelPath):countTokens", method: "POST",
            body: Data(#"{"contents":[{"role":"user","parts":[{"text":"ok"}]}]}"#.utf8))
        return countHTTP.statusCode == 200 ? nil : (countData, countHTTP)
    }

    private func mapModelProbeError(
        data: Data, response: HTTPURLResponse, projectID: String, location: String, modelID: String
    ) -> VertexAIError {
        switch response.statusCode {
        case 401: return .authenticationFailed("OAuth 憑證無效或已過期，請重新執行 gcloud auth login。")
        case 403: return .permissionDenied(projectID: projectID, location: location, modelID: modelID)
        case 404: return .modelOrLocationNotFound(projectID: projectID, location: location, modelID: modelID)
        default: return CoreClient.mapHTTPError(statusCode: response.statusCode, data: data, response: response)
        }
    }

    public func transcribeDetailed(
        audioData: Data = Data(), audioFileURL: URL? = nil, mimeType: String = "audio/mp3",
        terms: [String] = [], customPrompt: String = "", recordingContext: String = "",
        timeOffsetSeconds: Double = 0, requestedModelIDOverride: String? = nil,
        priorRetryCount: Int = 0, routeFallbackReason: String? = nil, workingDirectory: URL? = nil,
        logger: ((_ level: String, _ message: String) -> Void)? = nil
    ) async throws -> CloudTranscriptionResult {
        let currentConfig = getConfiguration()
        return try await core.transcribeDetailed(
            preferredModelID: currentConfig.modelID, requestedModelIDOverride: requestedModelIDOverride,
            priorRetryCount: priorRetryCount, routeFallbackReason: routeFallbackReason,
            terms: terms, customPrompt: customPrompt, recordingContext: recordingContext,
            timeOffsetSeconds: timeOffsetSeconds, thinkingLevel: currentConfig.thinkingLevel,
            fallbackPolicy: currentConfig.fallbackPolicy,
            maxRateLimitSends: currentConfig.rateLimitFastFailover ? 2 : 4,
            workingDirectory: workingDirectory, logger: logger,
            prepareContext: {
                let location = Self.normalizedLocation(currentConfig.location)
                try Self.validateModelLocationCompatibility(modelID: currentConfig.modelID, location: location)
                let auth = try await self.resolveAuthenticatedProjectAndToken(
                    explicitProjectID: currentConfig.projectID, location: location,
                    modelID: currentConfig.modelID, stage: "auth", forceRefresh: false)
                return TranscriptionContext(
                    authService: auth.authService, projectID: auth.projectID, location: location,
                    validatedBucket: try Self.normalizedAndValidatedBucket(currentConfig.gcsBucket),
                    tokenBox: AccessTokenBox(auth.accessToken))
            },
            prepareAudio: { context, _, redactedLogger in
                try await self.prepareAudioPart(
                    bucket: context.validatedBucket, authService: context.authService, tokenBox: context.tokenBox,
                    audioData: audioData, audioFileURL: audioFileURL, mimeType: mimeType,
                    workingDirectory: workingDirectory, logger: redactedLogger)
            },
            isRemoteMissing: { context, remote, redactedLogger in
                let (_, response) = try await self.gcsMetadata(
                    bucket: remote.bucket, objectName: remote.objectName,
                    accessToken: context.tokenBox.value, logger: redactedLogger)
                guard [404, 410].contains(response.statusCode) else { return false }
                self.cleanupLedger?.remove(bucket: remote.bucket, objectName: remote.objectName)
                return true
            },
            cleanupAudio: { context, prepared, redactedLogger in
                guard let remote = prepared.remote else { return }
                await self.deleteGCSObjectShielded(
                    bucket: remote.bucket, objectName: remote.objectName,
                    accessToken: context.tokenBox.value, authService: context.authService, logger: redactedLogger)
            },
            resolveEndpoint: { context, effectiveModelID, requestedModelID, byteCount in
                try self.makeEndpointConfig(
                    projectID: context.projectID, location: context.location,
                    effectiveModelID: effectiveModelID, requestedModelID: requestedModelID,
                    responseMode: .geminiSSE, requestDescription: "轉錄", inputByteCount: byteCount,
                    authService: context.authService, tokenBox: context.tokenBox)
            }
        )
    }

    public func transcribe(
        audioData: Data, mimeType: String = "audio/mp3", terms: [String] = [],
        customPrompt: String = "", timeOffsetSeconds: Double = 0, workingDirectory: URL? = nil,
        logger: ((_ level: String, _ message: String) -> Void)? = nil
    ) async throws -> String {
        try await transcribeDetailed(
            audioData: audioData, mimeType: mimeType, terms: terms, customPrompt: customPrompt,
            timeOffsetSeconds: timeOffsetSeconds, workingDirectory: workingDirectory, logger: logger
        ).text
    }

    /// 對已完成合併的逐字稿產生一次文字摘要。
    func summarizeTranscript(
        _ transcript: String, workingDirectory: URL? = nil,
        logger: ((_ level: String, _ message: String) -> Void)? = nil
    ) async throws -> String {
        try await summarizeTranscriptDetailed(transcript, workingDirectory: workingDirectory, logger: logger).text
    }

    public func summarizeTranscriptDetailed(
        _ transcript: String, requestedModelIDOverride: String? = nil, priorRetryCount: Int = 0,
        routeFallbackReason: String? = nil, workingDirectory: URL? = nil,
        logger: ((_ level: String, _ message: String) -> Void)? = nil
    ) async throws -> CloudTranscriptionResult {
        let currentConfig = getConfiguration()
        return try await core.summarizeTranscriptDetailed(
            transcript, modelID: currentConfig.modelID, requestedModelIDOverride: requestedModelIDOverride,
            priorRetryCount: priorRetryCount, routeFallbackReason: routeFallbackReason,
            thinkingLevel: currentConfig.thinkingLevel, workingDirectory: workingDirectory, logger: logger
        ) { requestedModelID, inputBytes in
            let location = Self.normalizedLocation(currentConfig.location)
            try Self.validateModelLocationCompatibility(modelID: currentConfig.modelID, location: location)
            let auth = try await self.resolveAuthenticatedProjectAndToken(
                explicitProjectID: currentConfig.projectID, location: location,
                modelID: currentConfig.modelID, stage: "auth", forceRefresh: false)
            return try self.makeEndpointConfig(
                projectID: auth.projectID, location: location, effectiveModelID: currentConfig.modelID,
                requestedModelID: requestedModelID, responseMode: .unaryJSON, requestDescription: "摘要",
                inputByteCount: inputBytes, authService: auth.authService, tokenBox: AccessTokenBox(auth.accessToken))
        }
    }

    static func isRetryableServerFailure(_ error: VertexAIError) -> Bool {
        GeminiGenerationRetry.isRetryableServerFailure(error)
    }

    private func makeEndpointConfig(
        projectID: String, location: String, effectiveModelID: String, requestedModelID: String,
        responseMode: CloudResponseMode, requestDescription: String, inputByteCount: Int,
        authService: GCloudAuthService, tokenBox: AccessTokenBox
    ) throws -> CoreClient.EndpointConfig {
        try Self.validateEndpointParameters(projectID: projectID, location: location, modelID: effectiveModelID)
        let suffix = responseMode == .geminiSSE ? ":streamGenerateContent?alt=sse" : ":generateContent"
        let endpointString = Self.baseModelPath(projectID: projectID, location: location, modelID: effectiveModelID) + suffix
        guard let url = URL(string: endpointString) else { throw VertexAIError.invalidEndpointURL(endpointString) }
        return CoreClient.EndpointConfig(
            endpointURL: url, responseMode: responseMode,
            authHeaderName: "Authorization", authHeaderValue: "Bearer \(tokenBox.value)",
            refreshAuthOn401: {
                CloudDiagnosticContext.current?.retry(.authenticationRefresh)
                authService.invalidateToken()
                let freshToken = try await self.runAuthStep(
                    stage: "auth", errorPrefix: "Access Token 已失效，重新驗證仍失敗："
                ) {
                    try await authService.getAccessToken(forceRefresh: true)
                }
                tokenBox.update(freshToken)
                return "Bearer \(freshToken)"
            },
            responseLogMessage: { statusCode, requestBytes in
                "Vertex AI \(requestDescription)回應：HTTP \(statusCode)，輸入 \(inputByteCount) bytes，JSON \(requestBytes) bytes，要求 \(requestedModelID)，實際請求 \(effectiveModelID)，location \(location)。"
            })
    }

    private func prepareAudioPart(
        bucket: String?, authService: GCloudAuthService, tokenBox: AccessTokenBox,
        audioData: Data, audioFileURL: URL?, mimeType: String, workingDirectory: URL?,
        logger: CoreClient.Logger?
    ) async throws -> CoreClient.PreparedAudio<RemoteGCSObject> {
        if let bucket, !bucket.isEmpty {
            let objectName = "\(GCSCleanupLedger.objectPrefix)\(UUID().uuidString).mp3"
            logger?("info", "使用設定的 GCS 儲存貯體串流上傳音訊...")
            do {
                try cleanupLedger?.add(bucket: bucket, objectName: objectName)
            } catch {
                logger?("warning", "無法登記雲端暫存錄音，若刪除失敗將不會自動補刪。")
            }
            do {
                let uploadedBytes = try await uploadToGCS(
                    bucket: bucket, objectName: objectName, audioData: audioData, audioFileURL: audioFileURL,
                    mimeType: mimeType, tokenBox: tokenBox, authService: authService,
                    workingDirectory: workingDirectory, logger: logger)
                return .init(
                    audioPart: ["fileData": ["mimeType": mimeType, "fileUri": "gs://\(bucket)/\(objectName)"]],
                    byteCount: uploadedBytes, remote: RemoteGCSObject(bucket: bucket, objectName: objectName))
            } catch {
                await deleteGCSObjectShielded(
                    bucket: bucket, objectName: objectName, accessToken: tokenBox.value,
                    authService: authService, logger: logger)
                throw error
            }
        }
        let inline = try core.makeInlineAudioPart(
            audioData: audioData, audioFileURL: audioFileURL,
            mimeType: mimeType, maximumBytes: Self.maximumInlineAudioBytes)
        return .init(audioPart: inline.audioPart, byteCount: inline.byteCount, remote: nil)
    }

    @discardableResult
    private func uploadToGCS(
        bucket: String, objectName: String, audioData: Data, audioFileURL: URL?, mimeType: String,
        tokenBox: AccessTokenBox, authService: GCloudAuthService, workingDirectory: URL?,
        logger: CoreClient.Logger?
    ) async throws -> Int {
        try await core.withPreparedUploadFile(
            audioData: audioData, audioFileURL: audioFileURL,
            workingDirectory: workingDirectory, tempPrefix: "gcs_audio"
        ) { uploadSourceURL, hashedData in
            let byteCount = hashedData.count
            let expectedHash = Data(Insecure.MD5.hash(data: hashedData)).base64EncodedString()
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
                    session: core.urlSession, request: request, fileURL: uploadSourceURL,
                    stage: .upload, responseMode: .rawData,
                    attempts: CloudNetworkContext.segmentAttempts?.quota(for: "preparation:gcsUpload", stage: .upload),
                    logger: logger,
                    confirmUpload: {
                        let (data, response) = try await self.gcsMetadata(
                            bucket: bucket, objectName: objectName, accessToken: bearerToken, logger: logger)
                        guard response.statusCode == 200,
                              let object = try JSONSerialization.jsonObject(with: data) as? [String: Any],
                              object["name"] as? String == objectName,
                              object["size"] as? String == String(byteCount),
                              object["md5Hash"] as? String == expectedHash else { return nil }
                        return (data, response)
                    })
                guard let http = response as? HTTPURLResponse else { throw VertexAIError.invalidJSONResponse }
                guard (200..<300).contains(http.statusCode) else { throw CloudHTTPFailure(status: http.statusCode, stage: .upload) }
                return byteCount
            }

            do {
                return try await performUpload(bearerToken: tokenBox.value)
            } catch let httpError as CloudHTTPFailure where httpError.status == 401 && httpError.stage == .upload {
                authService.invalidateToken()
                let refreshed = try await runAuthStep(
                    stage: "auth", errorPrefix: "GCS 上傳回報 HTTP 401，重新取得 Access Token 失敗："
                ) {
                    try await authService.getAccessToken(forceRefresh: true)
                }
                CloudDiagnosticContext.current?.retry(.authenticationRefresh)
                tokenBox.update(refreshed)
                return try await performUpload(bearerToken: refreshed)
            }
        }
    }

    private func gcsMetadata(
        bucket: String, objectName: String, accessToken: String, logger: CoreClient.Logger? = nil
    ) async throws -> (Data, HTTPURLResponse) {
        guard let encoded = objectName.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed),
              let url = URL(string: "https://storage.googleapis.com/storage/v1/b/\(bucket)/o/\(encoded)") else {
            throw VertexAIError.invalidEndpointURL("GCS metadata URL 格式錯誤")
        }
        return try await core.fetchMetadata(
            url: url, authHeaderName: "Authorization", authHeaderValue: "Bearer \(accessToken)", logger: logger)
    }

    private func deleteGCSObjectShielded(
        bucket: String, objectName: String, accessToken: String, authService: GCloudAuthService,
        logger: CoreClient.Logger?
    ) async {
        await core.runShieldedCleanup(warningPrefix: "清理 GCS 暫存檔未完成", logger: logger) { [self] overrideSession in
            let cleanupToken = (try? await authService.getAccessToken()) ?? accessToken
            return await self.deleteGCSObject(
                bucket: bucket, objectName: objectName, accessToken: cleanupToken,
                authService: authService, session: overrideSession)
        }
    }

    public func retryPendingDeletions(before cutoff: Date, includingReleased: Bool = false) async {
        let auth = lock.withLock { authService }
        for entry in (cleanupLedger?.entries(before: cutoff, includingReleased: includingReleased) ?? []).lazy.filter({ !$0.isStudio }).prefix(25) {
            guard !Task.isCancelled, let token = try? await auth.getAccessToken(), !Task.isCancelled else { return }
            _ = await deleteGCSObject(bucket: entry.bucket, objectName: entry.objectName,
                                      accessToken: token, authService: auth)
        }
    }

    internal func deleteGCSObject(
        bucket: String, objectName: String, accessToken: String,
        authService: GCloudAuthService? = nil, session: URLSession? = nil
    ) async -> CloudFailureDiagnostic? {
        guard let validatedBucket = try? Self.normalizedAndValidatedBucket(bucket),
              let encodedName = objectName.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed),
              !encodedName.isEmpty,
              let deleteURL = URL(string: "https://storage.googleapis.com/storage/v1/b/\(validatedBucket)/o/\(encodedName)") else {
            return CloudFailureDiagnostic(category: .invalidResponse, stage: .cleanup)
        }
        let failure = await core.sendDeleteCleanup(
            overrideSession: session, url: deleteURL,
            authHeaderName: "Authorization", authHeaderValue: "Bearer \(accessToken)",
            refreshAuthOn401: authService.map { service in
                {
                    service.invalidateToken()
                    guard let refreshed = try? await service.getAccessToken(forceRefresh: true) else { return nil }
                    return "Bearer \(refreshed)"
                }
            })
        if failure == nil { cleanupLedger?.remove(bucket: bucket, objectName: objectName) }
        else { cleanupLedger?.markFailed(bucket: bucket, objectName: objectName) }
        return failure
    }

    func buildSystemInstruction() -> String { GeminiTranscriptPrompt.systemInstruction }

    func buildUserPrompt(terms: [String], customPrompt: String, timeOffsetSeconds: Double) -> String {
        GeminiTranscriptPrompt.buildUserPrompt(terms: terms, canonicalPrompt: customPrompt, timeOffsetSeconds: timeOffsetSeconds)
    }

    func parseCandidateText(
        from data: Data, httpStatusCode: Int = 200, recordingContextBlock: String = "",
        summary: Bool = false, logger: ((_ level: String, _ message: String) -> Void)? = nil
    ) throws -> String {
        try GeminiResponseParser.transcript(
            from: data, errors: VertexAIError.self, httpStatusCode: httpStatusCode,
            collapseBlankLines: true, recordingContextBlock: recordingContextBlock, summary: summary, logger: logger)
    }
}
