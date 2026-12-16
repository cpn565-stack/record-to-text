import Foundation

/// Tracks sticky route failover across segments within a single Vertex AI job.
final class VertexJobFailoverState: @unchecked Sendable {
    enum ActiveRoute: Equatable {
        case primaryVertex
        case googleAIStudio(modelID: String)
        case backupVertex(modelID: String)
    }

    private let lock = NSLock()
    private var current: ActiveRoute = .primaryVertex

    var route: ActiveRoute {
        get { lock.withLock { current } }
        set { lock.withLock { current = newValue } }
    }
}

/// Coordinates Google AI Studio and Vertex AI transcription + summary failover.
struct VertexFailoverCoordinator {
    let runtime: ResolvedRuntime
    let authRunner: ProcessRunner
    let googleAIStudioBackend: GoogleAIStudioBackend
    let usesCustomGoogleAIStudioBackend: Bool
    let vertexAIBackend: VertexAIGeminiBackend
    let usesCustomVertexAIBackend: Bool
    let cloudNetworkEnvironment: CloudNetworkEnvironment
    let cloudCoordinator: CloudSegmentCoordinator

    private enum RouteLogMode {
        case segment(String)
        case summary
    }

    private struct SegmentCall {
        let audioFileURL: URL
        let job: TranscriptionJob
        let timeOffset: Double
        let timeEnd: Double
        let speakerRoster: SpeakerRoster
        let workingDirectory: URL?
    }

    private struct RouteExecution {
        let allowFailover: Bool
        let hasAIStudioKey: Bool
        let persistStickyRoute: Bool
        let primaryModelID: String
        let backupModelID: String
        let logMode: RouteLogMode
        let runPrimary: (_ attempts: CloudModelAttempts) async throws -> CloudTranscriptionResult
        let runAIStudio: (_ modelID: String, _ priorSends: Int, _ isTransition: Bool, _ attempts: CloudModelAttempts) async throws -> CloudTranscriptionResult
        let runBackupVertex: (_ modelID: String, _ priorSends: Int, _ isTransition: Bool, _ attempts: CloudModelAttempts) async throws -> CloudTranscriptionResult
    }

    static func resolvedVertexLocation(_ rawValue: String) -> String {
        let trimmed = rawValue.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? "global" : trimmed
    }

    static func backupVertexModelID(for primaryModelID: String) -> String {
        primaryModelID == "gemini-4-carbon" ? "gemini-4-neon" : "gemini-4-carbon"
    }

    static func isVertexRateLimitFailoverTrigger(_ error: Error) -> Bool {
        CloudServiceRecoveryPolicy.isVertexRateLimitFailoverTrigger(error)
    }

    static func shouldFailoverFromAIStudioToBackupVertex(_ error: Error) -> Bool {
        CloudServiceRecoveryPolicy.shouldFailoverFromAIStudioToBackupVertex(error)
    }

    /// 先合併所有分段逐字稿，再依設定最多產生一次摘要；摘要錯誤不得使逐字稿失敗。
    static func finalizeVertexTranscript(
        segmentTexts: [String],
        includeSummary: Bool,
        summarize: (_ completeTranscript: String) async throws -> String,
        update: (PipelineUpdate) -> Void
    ) async -> String {
        await finalizeVertexTranscriptDetailed(
            segmentTexts: segmentTexts, includeSummary: includeSummary,
            summarize: { text in
                CloudTranscriptionResult(
                    text: try await summarize(text),
                    metadata: CloudTranscriptionMetadata(requestedModelID: "", effectiveModelID: "", isSummary: true)
                )
            },
            update: update
        ).text
    }

    static func finalizeVertexTranscriptDetailed(
        segmentTexts: [String],
        includeSummary: Bool,
        summarize: (_ completeTranscript: String) async throws -> CloudTranscriptionResult,
        update: (PipelineUpdate) -> Void
    ) async -> (text: String, summaryMetadata: CloudTranscriptionMetadata?) {
        let completeTranscript = segmentTexts.joined(separator: "\n\n")
        guard includeSummary else { return (completeTranscript, nil) }
        do {
            let generated = try await summarize(completeTranscript)
            var summaryBody = generated.text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard summaryBody.first != "\u{FEFF}", !summaryBody.contains("\0") else {
                throw OutputContractValidationError.nulByte("Vertex AI 摘要")
            }
            if summaryBody.hasPrefix("摘要：") || summaryBody.hasPrefix("摘要:") { summaryBody.removeFirst(3) }
            summaryBody = summaryBody.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !summaryBody.isEmpty else { throw VertexAIError.emptyResponse }
            let m = generated.metadata
            let summaryMeta = CloudTranscriptionMetadata(
                requestedModelID: m.requestedModelID, effectiveModelID: m.effectiveModelID,
                effectiveBackendType: m.effectiveBackendType, modelVersion: m.modelVersion,
                responseID: m.responseID, retryCount: m.retryCount, fallbackReason: m.fallbackReason,
                thinkingLevel: m.thinkingLevel, latencySeconds: m.latencySeconds,
                usage: m.usage, discardedTruncatedUsage: m.discardedTruncatedUsage, isSummary: true
            )
            return ("\(completeTranscript)\n\n摘要：\(summaryBody)", summaryMeta)
        } catch {
            update(.warning(code: "vertex_summary_failed", message: "摘要產生失敗，已保留完整逐字稿：\(error.localizedDescription)"))
            return (completeTranscript, nil)
        }
    }

    func runGoogleAIStudioPipeline(
        request: CloudPipelineRequest,
        update: @escaping (PipelineUpdate) -> Void
    ) async throws -> PipelineResult {
        let job = request.job
        configureAIStudioBackend(
            apiKey: job.snapshot.googleAIStudioAPIKey, modelID: job.snapshot.googleAIStudioModelID,
            thinkingLevel: job.snapshot.geminiThinkingLevel, fallbackPolicy: job.snapshot.cloudFallbackPolicy
        )
        let modelDisplay = job.snapshot.googleAIStudioModelID
        return try await cloudCoordinator.run(
            request: request, serviceDisplay: "Google AI Studio", modelDisplay: modelDisplay, update: update
        ) { audioFileURL, timeOffset, timeEnd, segmentLabel, speakerRoster, _ in
            let call = SegmentCall(
                audioFileURL: audioFileURL, job: job, timeOffset: timeOffset, timeEnd: timeEnd,
                speakerRoster: speakerRoster, workingDirectory: request.workingDirectory
            )
            return try await self.transcribeAIStudioSegment(call, modelDisplay: "\(modelDisplay)\(segmentLabel)", update: update)
        }
    }

    func runVertexAIPipeline(
        request: CloudPipelineRequest,
        update: @escaping (PipelineUpdate) -> Void
    ) async throws -> PipelineResult {
        let job = request.job
        let resolvedLocation = Self.resolvedVertexLocation(job.snapshot.vertexAILocation)
        // R15 authorization boundary: keep injected test backends isolated unless custom gcloud is active.
        if !usesCustomVertexAIBackend || runtime.gcloud != nil {
            vertexAIBackend.updateAuthentication(customGCloudPath: runtime.gcloud?.path, runner: authRunner)
        }
        configureVertexBackend(
            job: job, modelID: job.snapshot.vertexAIModelID, preferredLocation: resolvedLocation,
            thinkingLevel: job.snapshot.geminiThinkingLevel, fallbackPolicy: job.snapshot.cloudFallbackPolicy,
            fastFailover: job.snapshot.vertexFastRateLimitFailover, logGlobalFallback: false, update: update
        )
        let failoverState = VertexJobFailoverState()
        return try await cloudCoordinator.run(
            request: request,
            serviceDisplay: "Google Cloud Vertex AI (\(resolvedLocation))",
            modelDisplay: job.snapshot.vertexAIModelID,
            update: update,
            finalizeTranscript: { segmentTexts in
                await Self.finalizeVertexTranscriptDetailed(
                    segmentTexts: segmentTexts, includeSummary: job.snapshot.vertexAIIncludeSummary,
                    summarize: { completeTranscript in
                        update(.log(level: "info", message: "逐字稿已完整合併，正在產生一次全文摘要。"))
                        return try await self.summarizeVertexTranscriptWithFailover(
                            completeTranscript: completeTranscript, job: job, resolvedLocation: resolvedLocation,
                            failoverState: failoverState, workingDirectory: request.workingDirectory, update: update
                        )
                    },
                    update: update
                )
            },
            transcribe: { audioFileURL, timeOffset, timeEnd, segmentLabel, speakerRoster, _ in
                let call = SegmentCall(
                    audioFileURL: audioFileURL, job: job, timeOffset: timeOffset, timeEnd: timeEnd,
                    speakerRoster: speakerRoster, workingDirectory: request.workingDirectory
                )
                return try await self.transcribeVertexSegmentWithFailover(
                    call, resolvedLocation: resolvedLocation, failoverState: failoverState,
                    segmentLabel: segmentLabel, update: update
                )
            }
        )
    }

    private func resolvedAIStudioFailoverKey(for job: TranscriptionJob) -> String? {
        if let snapshotKey = job.snapshot.googleAIStudioAPIKey?.trimmingCharacters(in: .whitespacesAndNewlines),
           !snapshotKey.isEmpty { return snapshotKey }
        if usesCustomGoogleAIStudioBackend,
           let configuredKey = googleAIStudioBackend.getConfiguration().apiKey?.trimmingCharacters(in: .whitespacesAndNewlines),
           !configuredKey.isEmpty { return configuredKey }
        return nil
    }

    private func configureAIStudioBackend(
        apiKey: String?, modelID: String, thinkingLevel: GeminiThinkingLevel,
        fallbackPolicy: CloudFallbackPolicy, maxRateLimitSends: Int = 4
    ) {
        let useFilesAPI = usesCustomGoogleAIStudioBackend ? googleAIStudioBackend.getConfiguration().useFilesAPI : true
        let useStreamingSSE = usesCustomGoogleAIStudioBackend ? googleAIStudioBackend.getConfiguration().useStreamingSSE : true
        googleAIStudioBackend.updateConfiguration(
            GoogleAIStudioBackend.Configuration(
                apiKey: apiKey, modelID: modelID, useFilesAPI: useFilesAPI,
                thinkingLevel: thinkingLevel, fallbackPolicy: fallbackPolicy,
                useStreamingSSE: useStreamingSSE, maxRateLimitSends: maxRateLimitSends
            )
        )
    }

    private func configureVertexBackend(
        job: TranscriptionJob, modelID: String, preferredLocation: String,
        thinkingLevel: GeminiThinkingLevel, fallbackPolicy: CloudFallbackPolicy,
        fastFailover: Bool, logGlobalFallback: Bool, update: (PipelineUpdate) -> Void
    ) {
        let location: String
        if logGlobalFallback {
            let (compatible, didFallback) = VertexAIGeminiBackend.compatibleLocation(
                forModelID: modelID, preferredLocation: preferredLocation
            )
            if didFallback {
                update(.log(level: "info", message: "備援模型 \(modelID) 不支援區域 \(preferredLocation)，已自動改用 global 端點。"))
            }
            location = compatible
        } else {
            location = preferredLocation
        }
        vertexAIBackend.updateConfiguration(
            VertexAIGeminiBackend.Configuration(
                projectID: job.snapshot.vertexAIProjectID, location: location, modelID: modelID,
                gcsBucket: job.snapshot.vertexAIGCSBucket, includeSummary: job.snapshot.vertexAIIncludeSummary,
                thinkingLevel: thinkingLevel, fallbackPolicy: fallbackPolicy, rateLimitFastFailover: fastFailover
            )
        )
    }

    private func runSummaryWithRetry(
        modelID: String, serviceName: String, attempts: CloudModelAttempts,
        logger: @escaping (String, String) -> Void,
        operation: @escaping () async throws -> CloudTranscriptionResult
    ) async throws -> CloudTranscriptionResult {
        try await CloudNetworkContext.$segmentAttempts.withValue(attempts) {
            try await GeminiGenerationRetry.run(
                preferredModelID: modelID, fallbackPolicy: .disabled, maxRateLimitSends: 2,
                serviceName: serviceName, logger: logger
            ) { _, _, _ in try await operation() }
        }
    }

    private func summarizeVertexTranscriptWithFailover(
        completeTranscript: String, job: TranscriptionJob, resolvedLocation: String,
        failoverState: VertexJobFailoverState, workingDirectory: URL?,
        update: @escaping (PipelineUpdate) -> Void
    ) async throws -> CloudTranscriptionResult {
        let primaryModelID = job.snapshot.vertexAIModelID
        let backupModelID = Self.backupVertexModelID(for: primaryModelID)
        let aiStudioKey = resolvedAIStudioFailoverKey(for: job)
        let logger: (String, String) -> Void = { update(.log(level: $0, message: $1)) }
        let summaryBudget = CloudSegmentBudget(limit: .seconds(300), now: cloudNetworkEnvironment.now)
        let summaryNetwork = CloudNetworkRecoveryContext(budget: summaryBudget, environment: cloudNetworkEnvironment, waitForCleanup: false)
        let route = RouteExecution(
            allowFailover: job.snapshot.vertexFastRateLimitFailover,
            hasAIStudioKey: aiStudioKey != nil,
            persistStickyRoute: false,
            primaryModelID: primaryModelID,
            backupModelID: backupModelID,
            logMode: .summary,
            runPrimary: { attempts in
                configureVertexBackend(
                    job: job, modelID: primaryModelID, preferredLocation: resolvedLocation,
                    thinkingLevel: job.snapshot.effectiveThinkingLevel(forModelID: primaryModelID),
                    fallbackPolicy: .disabled, fastFailover: job.snapshot.vertexFastRateLimitFailover,
                    logGlobalFallback: true, update: update
                )
                return try await runSummaryWithRetry(modelID: primaryModelID, serviceName: "Vertex Gemini 摘要", attempts: attempts, logger: logger) {
                    try await self.vertexAIBackend.summarizeTranscriptDetailed(
                        completeTranscript, requestedModelIDOverride: primaryModelID, priorRetryCount: 0,
                        routeFallbackReason: nil, workingDirectory: workingDirectory, logger: logger
                    )
                }
            },
            runAIStudio: { modelID, priorSends, isTransition, attempts in
                if isTransition { summaryNetwork.service.beginRouteFailover() }
                configureAIStudioBackend(
                    apiKey: aiStudioKey, modelID: modelID,
                    thinkingLevel: job.snapshot.effectiveThinkingLevel(forModelID: modelID),
                    fallbackPolicy: .disabled, maxRateLimitSends: 2
                )
                return try await runSummaryWithRetry(modelID: modelID, serviceName: "Google AI Studio 摘要", attempts: attempts, logger: logger) {
                    try await self.googleAIStudioBackend.summarizeTranscriptDetailed(
                        completeTranscript, requestedModelIDOverride: primaryModelID, priorRetryCount: priorSends,
                        routeFallbackReason: "Vertex AI HTTP 429，自動切換至 Google AI Studio",
                        workingDirectory: workingDirectory, logger: logger
                    )
                }
            },
            runBackupVertex: { modelID, priorSends, isTransition, attempts in
                if isTransition { summaryNetwork.service.beginRouteFailover() }
                configureVertexBackend(
                    job: job, modelID: modelID, preferredLocation: resolvedLocation,
                    thinkingLevel: job.snapshot.effectiveThinkingLevel(forModelID: modelID),
                    fallbackPolicy: .disabled, fastFailover: false, logGlobalFallback: true, update: update
                )
                return try await runSummaryWithRetry(modelID: modelID, serviceName: "Vertex Gemini 摘要", attempts: attempts, logger: logger) {
                    try await self.vertexAIBackend.summarizeTranscriptDetailed(
                        completeTranscript, requestedModelIDOverride: primaryModelID, priorRetryCount: priorSends,
                        routeFallbackReason: "Vertex AI HTTP 429，自動改用備援模型 \(modelID)",
                        workingDirectory: workingDirectory, logger: logger
                    )
                }
            }
        )
        return try await CloudBudgetContext.$current.withValue(summaryBudget) {
            try await CloudNetworkContext.$current.withValue(summaryNetwork) {
                try await executeWithRouteFailover(failoverState: failoverState, route: route, update: update)
            }
        }
    }

    private func transcribeVertexSegmentWithFailover(
        _ call: SegmentCall, resolvedLocation: String, failoverState: VertexJobFailoverState,
        segmentLabel: String, update: @escaping (PipelineUpdate) -> Void
    ) async throws -> CloudTranscriptionResult {
        let job = call.job
        let primaryModelID = job.snapshot.vertexAIModelID
        guard job.snapshot.vertexFastRateLimitFailover else {
            return try await transcribeVertexSegment(call, modelDisplay: "\(primaryModelID)\(segmentLabel)", update: update)
        }
        let backupModelID = Self.backupVertexModelID(for: primaryModelID)
        let aiStudioKey = resolvedAIStudioFailoverKey(for: job)
        let route = RouteExecution(
            allowFailover: true, hasAIStudioKey: aiStudioKey != nil, persistStickyRoute: true,
            primaryModelID: primaryModelID, backupModelID: backupModelID, logMode: .segment(segmentLabel),
            runPrimary: { attempts in
                configureVertexBackend(
                    job: job, modelID: primaryModelID, preferredLocation: resolvedLocation,
                    thinkingLevel: job.snapshot.geminiThinkingLevel, fallbackPolicy: job.snapshot.cloudFallbackPolicy,
                    fastFailover: true, logGlobalFallback: false, update: update
                )
                return try await CloudNetworkContext.$segmentAttempts.withValue(attempts) {
                    try await self.transcribeVertexSegment(call, modelDisplay: "\(primaryModelID)\(segmentLabel)", update: update)
                }
            },
            runAIStudio: { modelID, priorSends, _, attempts in
                configureAIStudioBackend(
                    apiKey: aiStudioKey, modelID: modelID,
                    thinkingLevel: job.snapshot.effectiveThinkingLevel(forModelID: modelID),
                    fallbackPolicy: job.snapshot.cloudFallbackPolicy, maxRateLimitSends: 2
                )
                Self.recordFailoverDiagnostic(modelID: modelID)
                return try await CloudNetworkContext.$segmentAttempts.withValue(attempts) {
                    try await self.transcribeAIStudioSegment(
                        call, modelDisplay: "Google AI Studio · \(modelID)\(segmentLabel)",
                        requestedModelIDOverride: primaryModelID, priorRetryCount: priorSends,
                        routeFallbackReason: "Vertex AI HTTP 429，自動切換至 Google AI Studio", update: update
                    )
                }
            },
            runBackupVertex: { modelID, priorSends, _, attempts in
                configureVertexBackend(
                    job: job, modelID: modelID, preferredLocation: resolvedLocation,
                    thinkingLevel: job.snapshot.effectiveThinkingLevel(forModelID: modelID),
                    fallbackPolicy: job.snapshot.cloudFallbackPolicy, fastFailover: false,
                    logGlobalFallback: true, update: update
                )
                Self.recordFailoverDiagnostic(modelID: modelID)
                return try await CloudNetworkContext.$segmentAttempts.withValue(attempts) {
                    try await self.transcribeVertexSegment(
                        call, modelDisplay: "\(modelID)\(segmentLabel)",
                        requestedModelIDOverride: primaryModelID, priorRetryCount: priorSends,
                        routeFallbackReason: "Vertex AI HTTP 429，自動改用備援模型 \(modelID)", update: update
                    )
                }
            }
        )
        return try await executeWithRouteFailover(failoverState: failoverState, route: route, update: update)
    }

    private func executeWithRouteFailover(
        failoverState: VertexJobFailoverState,
        route: RouteExecution,
        update: (PipelineUpdate) -> Void
    ) async throws -> CloudTranscriptionResult {
        switch failoverState.route {
        case .primaryVertex:
            let primaryAttempts = CloudModelAttempts()
            do {
                return try await route.runPrimary(primaryAttempts)
            } catch {
                if error is CancellationError || Task.isCancelled { throw CancellationError() }
                guard route.allowFailover, Self.isVertexRateLimitFailoverTrigger(error) else { throw error }
                var priorSends = Self.failedSendCount(attempts: primaryAttempts, error: error)
                if route.hasAIStudioKey {
                    if case let .segment(label) = route.logMode {
                        update(.log(level: "warning", message: "Vertex AI（\(route.primaryModelID)）連續回報 HTTP 429，自動切換至 Google AI Studio（\(route.primaryModelID)）接手轉錄\(label)。"))
                    }
                    let studioAttempts = CloudModelAttempts()
                    do {
                        let result = try await route.runAIStudio(route.primaryModelID, priorSends, true, studioAttempts)
                        if route.persistStickyRoute { failoverState.route = .googleAIStudio(modelID: route.primaryModelID) }
                        return result
                    } catch {
                        if error is CancellationError || Task.isCancelled { throw CancellationError() }
                        if route.persistStickyRoute, error is CloudOutputTruncatedError {
                            failoverState.route = .googleAIStudio(modelID: route.primaryModelID)
                        }
                        guard Self.shouldFailoverFromAIStudioToBackupVertex(error) else { throw error }
                        priorSends += Self.failedSendCount(attempts: studioAttempts, error: error)
                        if case let .segment(label) = route.logMode {
                            update(.log(level: "warning", message: "Google AI Studio 備援無法完成（\(error.localizedDescription)），自動改用 Vertex AI 備援模型 \(route.backupModelID) 保底轉錄\(label)。"))
                        }
                    }
                } else if case let .segment(label) = route.logMode {
                    update(.log(level: "warning", message: "Vertex AI（\(route.primaryModelID)）連續回報 HTTP 429 且未設定 Google AI Studio API Key，自動改用 Vertex AI 備援模型 \(route.backupModelID) 保底轉錄\(label)。"))
                }
                let backupResult = try await route.runBackupVertex(route.backupModelID, priorSends, true, CloudModelAttempts())
                if route.persistStickyRoute { failoverState.route = .backupVertex(modelID: route.backupModelID) }
                return backupResult
            }

        case let .googleAIStudio(stickyModelID):
            if case let .segment(label) = route.logMode {
                update(.log(level: "info", message: "沿用本工作已切換的 Google AI Studio（\(stickyModelID)）轉錄\(label)。"))
            }
            let studioAttempts = CloudModelAttempts()
            do {
                return try await route.runAIStudio(stickyModelID, 0, false, studioAttempts)
            } catch {
                if error is CancellationError || Task.isCancelled { throw CancellationError() }
                guard route.allowFailover, Self.shouldFailoverFromAIStudioToBackupVertex(error) else { throw error }
                let priorSends = Self.failedSendCount(attempts: studioAttempts, error: error)
                switch route.logMode {
                case let .segment(label):
                    update(.log(level: "warning", message: "Google AI Studio 轉錄無法完成（\(error.localizedDescription)），自動改用 Vertex AI 備援模型 \(route.backupModelID) 保底轉錄\(label)。"))
                case .summary:
                    update(.log(level: "warning", message: "Google AI Studio 全文摘要失敗（\(error.localizedDescription)），自動改用 Vertex AI 備援模型（\(route.backupModelID)）完成摘要。"))
                }
                let backupResult = try await route.runBackupVertex(route.backupModelID, priorSends, true, CloudModelAttempts())
                if route.persistStickyRoute { failoverState.route = .backupVertex(modelID: route.backupModelID) }
                return backupResult
            }

        case let .backupVertex(stickyModelID):
            if case let .segment(label) = route.logMode {
                update(.log(level: "info", message: "沿用本工作已切換的 Vertex AI 備援模型（\(stickyModelID)）轉錄\(label)。"))
            }
            return try await route.runBackupVertex(stickyModelID, 0, false, CloudModelAttempts())
        }
    }

    private static func recordFailoverDiagnostic(modelID: String) {
        CloudNetworkContext.current?.service.beginRouteFailover()
        CloudDiagnosticContext.current?.retry(.modelFallback)
        CloudDiagnosticContext.current?.setModel(modelID)
    }

    private static func failedSendCount(attempts: CloudModelAttempts, error: Error) -> Int {
        max(attempts.totalGenerationSends, max(1, (error as? CloudServiceRecoveryExhausted)?.recovery.attempts ?? 1))
    }

    private func withCloudStatus(
        modelDisplay: String,
        update: @escaping (PipelineUpdate) -> Void,
        operation: () async throws -> CloudTranscriptionResult
    ) async throws -> CloudTranscriptionResult {
        let statusUpdater = CloudSegmentCoordinator.makeCloudStatusTask(modelDisplay: modelDisplay, update: update)
        do {
            let result = try await operation()
            statusUpdater.cancel()
            await statusUpdater.value
            return result
        } catch {
            statusUpdater.cancel()
            await statusUpdater.value
            throw error
        }
    }

    private static func segmentPrompt(_ call: SegmentCall) -> String {
        GeminiTranscriptPrompt.promptByAppendingTimeBounds(
            GeminiTranscriptPrompt.promptByAppendingSpeakerContinuity(call.job.snapshot.prompt, roster: call.speakerRoster),
            startSeconds: call.timeOffset, endSeconds: call.timeEnd
        )
    }

    private func transcribeAIStudioSegment(
        _ call: SegmentCall, modelDisplay: String, requestedModelIDOverride: String? = nil,
        priorRetryCount: Int = 0, routeFallbackReason: String? = nil,
        update: @escaping (PipelineUpdate) -> Void
    ) async throws -> CloudTranscriptionResult {
        try await withCloudStatus(modelDisplay: modelDisplay, update: update) {
            try await googleAIStudioBackend.transcribeDetailed(
                audioFileURL: call.audioFileURL, mimeType: "audio/mp3", terms: call.job.snapshot.terms,
                customPrompt: Self.segmentPrompt(call), recordingContext: call.job.snapshot.cloudRecordingContext,
                timeOffsetSeconds: call.timeOffset, requestedModelIDOverride: requestedModelIDOverride,
                priorRetryCount: priorRetryCount, routeFallbackReason: routeFallbackReason,
                workingDirectory: call.workingDirectory, logger: { update(.log(level: $0, message: $1)) }
            )
        }
    }

    private func transcribeVertexSegment(
        _ call: SegmentCall, modelDisplay: String, requestedModelIDOverride: String? = nil,
        priorRetryCount: Int = 0, routeFallbackReason: String? = nil,
        update: @escaping (PipelineUpdate) -> Void
    ) async throws -> CloudTranscriptionResult {
        try await withCloudStatus(modelDisplay: modelDisplay, update: update) {
            try await vertexAIBackend.transcribeDetailed(
                audioFileURL: call.audioFileURL, mimeType: "audio/mp3", terms: call.job.snapshot.terms,
                customPrompt: Self.segmentPrompt(call), recordingContext: call.job.snapshot.cloudRecordingContext,
                timeOffsetSeconds: call.timeOffset, requestedModelIDOverride: requestedModelIDOverride,
                priorRetryCount: priorRetryCount, routeFallbackReason: routeFallbackReason,
                workingDirectory: call.workingDirectory, logger: { update(.log(level: $0, message: $1)) }
            )
        }
    }
}
