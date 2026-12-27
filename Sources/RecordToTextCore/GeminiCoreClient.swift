import Foundation

protocol GeminiCoreBackendError: GeminiResponseError {
    static var transportMessageTooLarge: Self { get }
    static func audioPayloadTooLarge(sizeBytes: Int, limitBytes: Int) -> Self
    static func quotaExceeded(_ message: String) -> Self
    static func rateLimited(message: String, retryAfterSeconds: Double?) -> Self
    static func requestFailed(statusCode: Int, message: String) -> Self
    var httpStatusCodeIfRequestFailed: Int? { get }
}

extension GoogleAIStudioError: GeminiCoreBackendError {
    var httpStatusCodeIfRequestFailed: Int? {
        if case let .requestFailed(statusCode, _) = self { return statusCode }
        return nil
    }
}

extension VertexAIError: GeminiCoreBackendError {
    var httpStatusCodeIfRequestFailed: Int? {
        if case let .requestFailed(statusCode, _) = self { return statusCode }
        return nil
    }
}

struct GeminiCoreClient<Failure: GeminiCoreBackendError>: @unchecked Sendable {
    typealias Logger = (_ level: String, _ message: String) -> Void

    struct PreparedAudio<Remote> {
        let audioPart: [String: Any]
        let byteCount: Int
        let remote: Remote?
    }

    struct EndpointConfig {
        let endpointURL: URL
        let responseMode: CloudResponseMode
        let authHeaderName: String
        let authHeaderValue: String
        let refreshAuthOn401: (() async throws -> String)?
        let responseLogMessage: (_ statusCode: Int, _ requestByteCount: Int) -> String
    }

    struct GenerateInput {
        let requestedModelID: String
        let effectiveModelID: String
        let retryCount: Int
        let priorRetryCount: Int
        let fallbackReason: String?
        let endpoint: EndpointConfig
        let inputPart: [String: Any]
        let systemInstructionText: String
        let userPromptText: String
        let maximumOutputTokens: Int
        let thinkingLevel: GeminiThinkingLevel
        let recordingContext: String
        let isSummary: Bool?
        let workingDirectory: URL?
    }

    let urlSession: URLSession
    let networkEnvironment: CloudNetworkEnvironment
    let streamingLimits: GeminiStreamingLimits
    let backendType: ASRBackendType
    let serviceName: String
    let collapseBlankLines: Bool
    let tempFilePrefix: String

    static var maximumInlineAudioBytes: Int { 20 * 1024 * 1024 }

    static var summarySystemInstruction: String {
        "你是逐字稿摘要工具。請根據完整逐字稿整理精簡、忠於原文的繁體中文摘要。不得補充原文沒有的事實，不使用 Markdown，不要輸出「摘要：」前綴。"
    }

    static var summaryUserPrompt: String { "請直接輸出這份完整逐字稿的精簡摘要。" }

    static var defaultSafetySettings: [[String: String]] {
        [
            ["category": "HARM_CATEGORY_HARASSMENT", "threshold": "BLOCK_NONE"],
            ["category": "HARM_CATEGORY_HATE_SPEECH", "threshold": "BLOCK_NONE"],
            ["category": "HARM_CATEGORY_SEXUALLY_EXPLICIT", "threshold": "BLOCK_NONE"],
            ["category": "HARM_CATEGORY_DANGEROUS_CONTENT", "threshold": "BLOCK_NONE"],
            ["category": "HARM_CATEGORY_CIVIC_INTEGRITY", "threshold": "BLOCK_NONE"]
        ]
    }

    static func isAllowedASCII(_ value: String, extraScalars: String) -> Bool {
        let extra = Set(extraScalars.unicodeScalars)
        return value.unicodeScalars.allSatisfy { scalar in
            ("a"..."z").contains(scalar) || ("A"..."Z").contains(scalar)
                || ("0"..."9").contains(scalar) || extra.contains(scalar)
        }
    }

    func withSegmentContextIfNeeded<T>(modelID: String, operation: () async throws -> T) async throws -> T {
        guard CloudNetworkContext.current == nil || CloudNetworkContext.segmentAttempts == nil else {
            return try await operation()
        }
        let budget = CloudBudgetContext.current ?? CloudSegmentBudget(
            limit: GeminiGenerationConfig.segmentBudget(modelID: modelID), now: networkEnvironment.now)
        let context = CloudNetworkContext.current ?? CloudNetworkRecoveryContext(
            budget: budget, environment: networkEnvironment)
        return try await CloudBudgetContext.$current.withValue(budget) {
            try await CloudNetworkContext.$current.withValue(context) {
                try await CloudNetworkContext.$segmentAttempts.withValue(CloudModelAttempts()) {
                    try await operation()
                }
            }
        }
    }

    func makeInlineAudioPart(
        audioData: Data, audioFileURL: URL?, mimeType: String,
        maximumBytes: Int = Self.maximumInlineAudioBytes
    ) throws -> (audioPart: [String: Any], byteCount: Int) {
        let resolved = try audioFileURL.map { try Data(contentsOf: $0, options: .mappedIfSafe) } ?? audioData
        guard resolved.count <= maximumBytes else {
            throw Failure.audioPayloadTooLarge(sizeBytes: resolved.count, limitBytes: maximumBytes)
        }
        return (["inlineData": ["mimeType": mimeType, "data": resolved.base64EncodedString()]], resolved.count)
    }

    func withPreparedUploadFile<T>(
        audioData: Data, audioFileURL: URL?, workingDirectory: URL?, tempPrefix: String,
        operation: (_ fileURL: URL, _ data: Data) async throws -> T
    ) async throws -> T {
        let uploadSourceURL: URL
        let tempToDelete: URL?
        let dataForHash: Data
        if let audioFileURL {
            dataForHash = try Data(contentsOf: audioFileURL, options: .mappedIfSafe)
            uploadSourceURL = audioFileURL
            tempToDelete = nil
        } else {
            let tempFile = try GeminiTransportHelper.writeTemporaryRequestFile(
                data: audioData, in: workingDirectory, prefix: tempPrefix)
            uploadSourceURL = tempFile
            tempToDelete = tempFile
            dataForHash = audioData
        }
        defer { if let tempToDelete { try? FileManager.default.removeItem(at: tempToDelete) } }
        return try await operation(uploadSourceURL, dataForHash)
    }

    func transcribeDetailed<Setup, Remote>(
        preferredModelID: String, requestedModelIDOverride: String?, priorRetryCount: Int,
        routeFallbackReason: String?, terms: [String], customPrompt: String, recordingContext: String,
        timeOffsetSeconds: Double, thinkingLevel: GeminiThinkingLevel, fallbackPolicy: CloudFallbackPolicy,
        maxRateLimitSends: Int, workingDirectory: URL?, logger: Logger?,
        prepareContext: () async throws -> Setup,
        prepareAudio: (_ setup: Setup, _ forceRemote: Bool, _ logger: Logger?) async throws -> PreparedAudio<Remote>,
        isRemoteMissing: (_ setup: Setup, _ remote: Remote, _ logger: Logger?) async throws -> Bool,
        cleanupAudio: (_ setup: Setup, _ prepared: PreparedAudio<Remote>, _ logger: Logger?) async -> Void,
        resolveEndpoint: (_ setup: Setup, _ effectiveModelID: String, _ requestedModelID: String, _ byteCount: Int) throws -> EndpointConfig
    ) async throws -> CloudTranscriptionResult {
        try await withSegmentContextIfNeeded(modelID: preferredModelID) {
            let canonicalPrompt = try GeminiTranscriptPrompt.promptByPrependingRecordingContext(
                customPrompt, context: recordingContext, terms: terms)
            let redactedLogger: Logger? = logger.map { destination in
                { level, message in
                    destination(level, CloudRecordingContext.redactedDiagnostic(message, context: recordingContext))
                }
            }
            let setup = try await prepareContext()
            var prepared = try await prepareAudio(setup, false, redactedLogger)
            let requestedModelID = requestedModelIDOverride ?? preferredModelID
            let userPrompt = GeminiTranscriptPrompt.buildUserPrompt(
                terms: terms, canonicalPrompt: canonicalPrompt, timeOffsetSeconds: timeOffsetSeconds)

            var rebuilt = false
            while true {
                do {
                    let result = try await GeminiGenerationRetry.run(
                        preferredModelID: preferredModelID, fallbackPolicy: fallbackPolicy,
                        maxRateLimitSends: maxRateLimitSends, serviceName: serviceName, logger: redactedLogger
                    ) { modelID, retryCount, localReason in
                        do {
                            let endpoint = try resolveEndpoint(setup, modelID, requestedModelID, prepared.byteCount)
                            let input = GenerateInput(
                                requestedModelID: requestedModelID, effectiveModelID: modelID,
                                retryCount: retryCount, priorRetryCount: priorRetryCount,
                                fallbackReason: Self.combinedFallbackReason(routeFallbackReason, localReason),
                                endpoint: endpoint, inputPart: prepared.audioPart,
                                systemInstructionText: GeminiTranscriptPrompt.systemInstruction,
                                userPromptText: userPrompt,
                                maximumOutputTokens: GeminiGenerationConfig.transcriptionOutputTokens(modelID: modelID),
                                thinkingLevel: thinkingLevel, recordingContext: recordingContext,
                                isSummary: nil, workingDirectory: workingDirectory)
                            return try await sendGenerateContent(input, logger: redactedLogger)
                        } catch {
                            throw CloudRecordingContext.redactedError(error, context: recordingContext)
                        }
                    }
                    await cleanupAudio(setup, prepared, redactedLogger)
                    return result
                } catch {
                    var failure = error
                    let priorStage = CloudBudgetContext.current?.stage
                    do {
                        if !rebuilt,
                           let statusCode = (error as? Failure)?.httpStatusCodeIfRequestFailed,
                           [400, 403, 404, 410].contains(statusCode),
                           let remote = prepared.remote,
                           (CloudNetworkContext.segmentAttempts?.quota(for: preferredModelID).count ?? 4) < 4,
                           try await isRemoteMissing(setup, remote, redactedLogger) {
                            rebuilt = true
                            prepared = try await prepareAudio(setup, true, redactedLogger)
                            continue
                        }
                        if let priorStage { CloudBudgetContext.current?.restoreStage(priorStage) }
                    } catch {
                        failure = error
                    }
                    await cleanupAudio(setup, prepared, redactedLogger)
                    throw failure
                }
            }
        }
    }

    func summarizeTranscriptDetailed(
        _ transcript: String, modelID: String, requestedModelIDOverride: String?,
        priorRetryCount: Int, routeFallbackReason: String?, thinkingLevel: GeminiThinkingLevel,
        workingDirectory: URL?, logger: Logger?,
        resolveEndpoint: (_ requestedModelID: String, _ inputBytes: Int) async throws -> EndpointConfig
    ) async throws -> CloudTranscriptionResult {
        let trimmed = transcript.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { throw Failure.emptyResponse }
        let requestedModelID = requestedModelIDOverride ?? modelID
        let endpoint = try await resolveEndpoint(requestedModelID, trimmed.utf8.count)
        let input = GenerateInput(
            requestedModelID: requestedModelID, effectiveModelID: modelID,
            retryCount: 0, priorRetryCount: priorRetryCount, fallbackReason: routeFallbackReason,
            endpoint: endpoint, inputPart: ["text": trimmed],
            systemInstructionText: Self.summarySystemInstruction, userPromptText: Self.summaryUserPrompt,
            maximumOutputTokens: GeminiGenerationConfig.summaryOutputTokens(modelID: modelID),
            thinkingLevel: thinkingLevel, recordingContext: "", isSummary: true, workingDirectory: workingDirectory)
        return try await sendGenerateContent(input, logger: logger)
    }

    func sendGenerateContent(_ spec: GenerateInput, logger: Logger?) async throws -> CloudTranscriptionResult {
        let effectiveThinkingLevel = GeminiGenerationConfig.resolvedThinkingLevel(
            spec.thinkingLevel, modelID: spec.effectiveModelID)
        let generationConfig = GeminiGenerationConfig.make(
            maxOutputTokens: spec.maximumOutputTokens, modelID: spec.effectiveModelID,
            thinkingLevel: effectiveThinkingLevel, includeThoughts: spec.endpoint.responseMode == .geminiSSE)
        logger?("info", "轉錄請求送出 maxOutputTokens=\(generationConfig["maxOutputTokens"] as? Int ?? 0)，thinkingConfig=\(effectiveThinkingLevel.rawValue)（模型 \(spec.effectiveModelID)）。")

        let requestBody: [String: Any] = [
            "systemInstruction": ["parts": [["text": spec.systemInstructionText]]],
            "contents": [["role": "user", "parts": [spec.inputPart, ["text": spec.userPromptText]]]],
            "safetySettings": Self.defaultSafetySettings,
            "generationConfig": generationConfig
        ]
        let requestData = try JSONSerialization.data(withJSONObject: requestBody)
        let tempFile = try GeminiTransportHelper.writeTemporaryRequestFile(
            data: requestData, in: spec.workingDirectory, prefix: tempFilePrefix)
        defer { try? FileManager.default.removeItem(at: tempFile) }

        var urlRequest = URLRequest(url: spec.endpoint.endpointURL)
        urlRequest.httpMethod = "POST"
        urlRequest.setValue(spec.endpoint.authHeaderValue, forHTTPHeaderField: spec.endpoint.authHeaderName)
        urlRequest.setValue("application/json; charset=utf-8", forHTTPHeaderField: "Content-Type")
        if spec.endpoint.responseMode == .geminiSSE {
            urlRequest.setValue("text/event-stream", forHTTPHeaderField: "Accept")
        }
        urlRequest.timeoutInterval = GeminiGenerationConfig.requestTimeout(modelID: spec.effectiveModelID)

        let startedAt = Date()
        var (data, http) = try await sendWithPOSIXRetry(
            request: urlRequest, fileURL: tempFile, responseMode: spec.endpoint.responseMode, logger: logger)
        if http.statusCode == 401, (CloudNetworkContext.generation?.count ?? 0) < 4,
           let refreshAuth = spec.endpoint.refreshAuthOn401 {
            let freshHeader = try await refreshAuth()
            urlRequest.setValue(freshHeader, forHTTPHeaderField: spec.endpoint.authHeaderName)
            (data, http) = try await sendWithPOSIXRetry(
                request: urlRequest, fileURL: tempFile, responseMode: spec.endpoint.responseMode, logger: logger)
        }

        logger?("info", spec.endpoint.responseLogMessage(http.statusCode, requestData.count))
        guard http.statusCode == 200 else {
            throw Self.mapHTTPError(statusCode: http.statusCode, data: data, response: http)
        }

        let text = try parseTranscriptResponse(data: data, statusCode: http.statusCode, spec: spec, logger: logger)
        let localRetryCount = max(spec.retryCount, (CloudNetworkContext.generation?.count ?? 1) - 1)
        let metadata = GeminiResponseMetadataParser.makeMetadata(
            from: data, requestedModelID: spec.requestedModelID, effectiveModelID: spec.effectiveModelID,
            effectiveBackendType: backendType, retryCount: max(0, spec.priorRetryCount) + localRetryCount,
            fallbackReason: spec.fallbackReason, thinkingLevel: effectiveThinkingLevel,
            latencySeconds: Date().timeIntervalSince(startedAt), isSummary: spec.isSummary)
        return CloudTranscriptionResult(text: text, metadata: metadata)
    }

    func sendWithPOSIXRetry(
        request: URLRequest, fileURL: URL, responseMode: CloudResponseMode, logger: Logger?
    ) async throws -> (Data, HTTPURLResponse) {
        do {
            let (data, response) = try await GeminiTransportHelper.budgetedUpload(
                session: urlSession, request: request, fileURL: fileURL, stage: .generation,
                responseMode: responseMode, streamingLimits: streamingLimits, logger: logger)
            guard let http = response as? HTTPURLResponse else { throw Failure.invalidJSONResponse }
            return (data, http)
        } catch {
            if GeminiTransportHelper.isPOSIXMessageTooLarge(error) { throw Failure.transportMessageTooLarge }
            if let sseError = error as? GeminiSSEError {
                throw Failure.requestFailed(statusCode: 200, message: sseError.localizedDescription)
            }
            throw error
        }
    }

    static func mapHTTPError(statusCode: Int, data: Data, response: HTTPURLResponse) -> Failure {
        let errorMsg = GeminiResponseParser.errorMessage(from: data)
        if statusCode == 429 {
            if GeminiTransportHelper.isDailyQuotaExceeded(data: data, message: errorMsg) {
                return Failure.quotaExceeded(errorMsg)
            }
            return Failure.rateLimited(
                message: errorMsg,
                retryAfterSeconds: GeminiTransportHelper.retryAfterSeconds(response: response, data: data))
        }
        return Failure.requestFailed(statusCode: statusCode, message: errorMsg)
    }

    func fetchMetadata(
        url: URL, authHeaderName: String, authHeaderValue: String,
        timeout: TimeInterval = 15, logger: Logger? = nil
    ) async throws -> (Data, HTTPURLResponse) {
        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        request.setValue(authHeaderValue, forHTTPHeaderField: authHeaderName)
        request.timeoutInterval = timeout
        let (data, response) = try await GeminiTransportHelper.budgetedData(
            session: urlSession, request: request, stage: "poll", responseMode: .unaryJSON, logger: logger)
        guard let http = response as? HTTPURLResponse else { throw Failure.invalidJSONResponse }
        return (data, http)
    }

    /// Cleanup must not inherit the transcription task's cancellation state.
    func runShieldedCleanup(
        warningPrefix: String, logger: Logger?,
        operation: @escaping @Sendable (_ overrideSession: URLSession?) async -> CloudFailureDiagnostic?
    ) async {
        if CloudNetworkContext.current?.waitForCleanup == false {
            let protocolClasses = urlSession.configuration.protocolClasses
            Task.detached(priority: .utility) {
                let cleanupSession = GeminiTransportHelper.makeInteractiveProbeSession(
                    protocolClasses: protocolClasses, timeoutSeconds: 10)
                defer { cleanupSession.finishTasksAndInvalidate() }
                let cleanupBudget = CloudSegmentBudget(limit: .seconds(15))
                do {
                    if let failure = try await cleanupBudget.withDeadline(stage: "cleanup", operation: { await operation(cleanupSession) }) {
                        logger?("cleanupWarning", "\(warningPrefix)（\(failure.logCodeSummary)）。可在設定查看待刪清單。")
                    } else {
                        logger?("cleanupFinished", "")
                    }
                } catch {
                    logger?("cleanupWarning", "\(warningPrefix)（逾時）。可在設定查看待刪清單。")
                }
            }
            return
        }
        let diagnostic = await Task.detached(priority: .utility) { await operation(nil) }.value
        if let diagnostic { logger?("warning", "\(warningPrefix)（\(diagnostic.logCodeSummary)）。") }
    }

    func sendDeleteCleanup(
        overrideSession: URLSession?, url: URL, authHeaderName: String, authHeaderValue: String,
        refreshAuthOn401: (() async -> String?)? = nil
    ) async -> CloudFailureDiagnostic? {
        let activeSession = overrideSession ?? urlSession
        let timeout: TimeInterval = overrideSession == nil ? 5 : 10
        func send(_ headerValue: String) async throws -> HTTPURLResponse? {
            var request = URLRequest(url: url)
            request.httpMethod = "DELETE"
            request.setValue(headerValue, forHTTPHeaderField: authHeaderName)
            request.timeoutInterval = timeout
            let (_, response) = try await activeSession.data(for: request)
            return response as? HTTPURLResponse
        }
        do {
            guard var http = try await send(authHeaderValue) else {
                return CloudFailureDiagnostic(category: .invalidResponse, stage: .cleanup)
            }
            if http.statusCode == 401, let fresh = await refreshAuthOn401?(), let retried = try await send(fresh) {
                http = retried
            }
            if [200, 204, 404, 410].contains(http.statusCode) { return nil }
            return CloudFailureDiagnostic.http(http.statusCode, stage: .cleanup)
        } catch {
            return CloudFailureDiagnostic.classify(error, stage: .cleanup)
        }
    }

    private static func combinedFallbackReason(_ routeReason: String?, _ localReason: String?) -> String? {
        let parts = [routeReason, localReason]
            .compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        return parts.isEmpty ? nil : parts.joined(separator: "；")
    }

    private func parseTranscriptResponse(
        data: Data, statusCode: Int, spec: GenerateInput, logger: Logger?
    ) throws -> String {
        do {
            return try GeminiResponseParser.transcript(
                from: data, errors: Failure.self, httpStatusCode: statusCode,
                collapseBlankLines: collapseBlankLines,
                recordingContextBlock: try CloudRecordingContext.referenceBlock(spec.recordingContext),
                summary: spec.isSummary == true, logger: logger)
        } catch let truncated as CloudOutputTruncatedError {
            let truncatedUsage = GeminiResponseMetadataParser.parseUsage(from: data)
            throw CloudOutputTruncatedError(
                partialText: truncated.partialText, finishMessage: truncated.finishMessage,
                localDetail: truncated.localDetail, usage: truncated.usage ?? truncatedUsage,
                effectiveModelID: truncated.effectiveModelID ?? spec.effectiveModelID)
        }
    }
}
