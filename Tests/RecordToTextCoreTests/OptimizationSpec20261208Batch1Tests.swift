import Foundation
import XCTest
@testable import RecordToTextApp
@testable import RecordToTextCore

private struct Batch1FixedCredentialStore: GoogleAIStudioCredentialStoring {
    let key: String?
    func loadAPIKey() throws -> String? { key }
    func saveAPIKey(_ apiKey: String?) throws {}
}

private func readRequestBodyData(_ request: URLRequest) -> Data {
    if let body = request.httpBody {
        return body
    }
    guard let stream = request.httpBodyStream else { return Data() }
    stream.open()
    defer { stream.close() }
    var data = Data()
    var buffer = [UInt8](repeating: 0, count: 4096)
    while stream.hasBytesAvailable {
        let count = stream.read(&buffer, maxLength: buffer.count)
        if count <= 0 { break }
        data.append(buffer, count: count)
    }
    return data
}

@MainActor
final class OptimizationSpec20261208Batch1Tests: XCTestCase {
    private let busy429JSON = Data(#"{"error":{"code":429,"status":"RESOURCE_EXHAUSTED","message":"Resource exhausted"}}"#.utf8)
    private let billing402JSON = Data(#"{"error":{"code":402,"message":"Billing error"}}"#.utf8)

    private struct CloudFixture {
        let root: URL
        let paths: ApplicationPaths
        let source: URL
        let fakeGCloud: URL
        let runtime: ResolvedRuntime
    }

    private func makeCloudFixture(durationSeconds: Int = 4, vertexLocation: String = "global", vertexModelID: String = "gemini-4-neon") async throws -> CloudFixture {
        let root = try TestSupport.makeTemporaryDirectory()
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        let paths = ApplicationPaths(root: root.appendingPathComponent("Support"))
        let fakeGCloud = root.appendingPathComponent("fake-gcloud")
        try "#!/bin/sh\necho fixture-vertex-token\n".write(to: fakeGCloud, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: fakeGCloud.path)

        var settings = AppSettings.defaultValue(developerMode: true)
        settings.customGCloudPath = fakeGCloud.path
        settings.showNotificationWhenCompleted = false
        settings.revealInFinderWhenCompleted = false
        settings.openTextWhenCompleted = false
        settings.backendType = .vertexAI
        settings.vertexAIProjectID = "fixture-project"
        settings.vertexAILocation = vertexLocation
        settings.vertexAIModelID = vertexModelID
        try paths.createDirectories()
        try JSONRepository<AppSettings>(url: paths.settings).save(settings)

        let runtime = RuntimeEnvironment.candidate(paths: paths, settings: settings, bundledHelperURL: nil)
        let source = root.appendingPathComponent("fixture.wav")
        _ = try await ProcessRunner().run(
            executableURL: runtime.ffmpeg,
            arguments: ["-f", "lavfi", "-i", "sine=frequency=440:duration=\(durationSeconds)", "-y", source.path]
        )
        return CloudFixture(root: root, paths: paths, source: source, fakeGCloud: fakeGCloud, runtime: runtime)
    }

    private func makeSession() -> URLSession {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [RecoveryURLProtocol.self]
        return URLSession(configuration: config)
    }

    // MARK: - AC-01 & AC-09

    func testAC01_And_AC09_AIStudioMaxTokensSplitsAndStaysOnAIStudioAndPreservesTruncatedUsage() async throws {
        let fixture = try await makeCloudFixture(durationSeconds: 4)
        let session = makeSession()
        defer { session.invalidateAndCancel(); RecoveryURLProtocol.handler = nil }

        let clock = RecoveryClock()
        let routesHit = RecoveryValue<[String]>([])
        let aiStudioCallCount = RecoveryValue(0)
        RecoveryURLProtocol.handler = { request in
            let url = request.url!.absoluteString
            if url.contains("aiplatform.googleapis.com") && url.contains("gemini-4-neon") {
                routesHit.value.append("vertex-neon")
                return (429, self.busy429JSON)
            }
            if url.contains("aiplatform.googleapis.com") && url.contains("gemini-4-carbon") {
                routesHit.value.append("vertex-carbon-UNEXPECTED")
                return (500, Data())
            }
            if url.contains("generativelanguage.googleapis.com") && url.contains("gemini-4-neon:generateContent") {
                aiStudioCallCount.value += 1
                let count = aiStudioCallCount.value
                routesHit.value.append("aistudio-neon-\(count)")
                if count == 1 {
                    let truncatedJSON = Data("""
                    {
                      "candidates": [{"finishReason": "MAX_TOKENS", "content": {"parts": [{"text": "[00:00 - 00:02]\\n講者 1：截斷草稿"}]}}],
                      "usageMetadata": {"promptTokenCount": 5000, "candidatesTokenCount": 25000, "thoughtsTokenCount": 10000, "totalTokenCount": 40000}
                    }
                    """.utf8)
                    return (200, truncatedJSON)
                }
                let childJSON = Data("""
                {
                  "candidates": [{"finishReason": "STOP", "content": {"parts": [{"text": "[00:00 - 00:02]\\n講者 1：子段 \(count - 1) 完成。"}]}}],
                  "usageMetadata": {"promptTokenCount": 2000, "candidatesTokenCount": 15000, "thoughtsTokenCount": 5000, "totalTokenCount": 22000}
                }
                """.utf8)
                return (200, childJSON)
            }
            return (404, Data())
        }

        let aiStudioBackend = GoogleAIStudioBackend(
            networkEnvironment: clock.environment(),
            urlSession: session,
            configuration: .init(apiKey: "keychain-ai-studio-key", useFilesAPI: false, useStreamingSSE: false)
        )
        let vertexBackend = VertexAIGeminiBackend(
            networkEnvironment: clock.environment(),
            authService: GCloudAuthService(customGCloudPath: fixture.fakeGCloud.path),
            urlSession: session,
            configuration: .init(projectID: "fixture-project", modelID: "gemini-4-neon", rateLimitFastFailover: true)
        )
        let engine = TranscriptionEngine(
            cloudNetworkEnvironment: clock.environment(),
            runtime: fixture.runtime,
            paths: fixture.paths,
            googleAIStudioBackend: aiStudioBackend,
            vertexAIBackend: vertexBackend,
            cloudAdaptiveMinimumChildDuration: 1
        )
        let snapshot = JobSnapshot(
            modelID: "unused",
            glossaryID: nil,
            glossaryName: nil,
            terms: [],
            prompt: "",
            outputLocationMode: .fixedDirectory,
            outputDirectory: fixture.root.path,
            keepRawTranscript: false,
            backendType: .vertexAI,
            googleAIStudioAPIKey: "keychain-ai-studio-key",
            vertexAIProjectID: "fixture-project",
            vertexAILocation: "global",
            vertexAIModelID: "gemini-4-neon",
            geminiThinkingLevel: .high,
            vertexFastRateLimitFailover: true,
            silenceAwareCloudSegmentation: false
        )
        let job = TranscriptionJob(sourcePath: fixture.source.path, snapshot: snapshot)

        let result = try await engine.run(job: job, offline: false) { _ in }
        XCTAssertEqual(routesHit.value, ["vertex-neon", "vertex-neon", "aistudio-neon-1", "aistudio-neon-2", "aistudio-neon-3"])
        XCTAssertFalse(routesHit.value.contains("vertex-carbon-UNEXPECTED"))

        let meta = result.cloudSegmentMetadata
        XCTAssertEqual(meta.count, 2)
        XCTAssertTrue(meta.allSatisfy { $0.effectiveBackendType == .googleAIStudio })
        XCTAssertTrue(meta.allSatisfy { $0.requestedModelID == "gemini-4-neon" })
        XCTAssertTrue(meta.allSatisfy { $0.usedFallback })
        XCTAssertEqual(CloudTranscriptionMetadataAggregator.totalUsage(meta)?.totalTokenCount, 84_000)

        let splitDiag = try XCTUnwrap(result.cloudDiagnostics?.segments.first(where: { $0.outcome == .split }))
        XCTAssertEqual(splitDiag.discardedUsage?.totalTokenCount, 40_000)
        XCTAssertTrue(result.cloudDiagnostics?.debugSummary.contains("捨棄截斷token=40000") == true)

        var completedJob = job
        completedJob.stage = .completed
        completedJob.cloudSegmentMetadata = meta
        XCTAssertEqual(JobModelDisplayHelper.displayBackendAndModel(for: completedJob), "Vertex AI → AI Studio · Gemini 4 Neon")
        XCTAssertNotNil(JobModelDisplayHelper.fallbackTooltip(for: completedJob))

        let summary = RecentJobSummary(job: completedJob)
        XCTAssertEqual(summary.cloudFallbackUsed, true)
        XCTAssertEqual(summary.effectiveBackendTypes, [.googleAIStudio])
        XCTAssertEqual(JobModelDisplayHelper.displayBackendAndModel(for: summary), "Vertex AI → AI Studio · Gemini 4 Neon")
        XCTAssertNotNil(JobModelDisplayHelper.fallbackTooltip(for: summary))
    }

    func testAC01_NonFailoverErrorsFilterAndPreserveRootDeadlineState() async throws {
        XCTAssertFalse(TranscriptionEngine.shouldFailoverFromAIStudioToBackupVertex(CancellationError()))
        XCTAssertFalse(TranscriptionEngine.shouldFailoverFromAIStudioToBackupVertex(CloudOutputTruncatedError(partialText: "x")))
        XCTAssertFalse(TranscriptionEngine.shouldFailoverFromAIStudioToBackupVertex(CloudSegmentDeadlineExceeded(rootSegmentID: UUID(), segmentIndex: 1, splitDepth: 0, elapsedSeconds: 1800, limitSeconds: 1800, stage: "generation")))
        XCTAssertFalse(TranscriptionEngine.shouldFailoverFromAIStudioToBackupVertex(CloudRequestLimitExceeded(stage: .generation)))
        var rootDeadlineRecovery = CloudServiceRecovery()
        rootDeadlineRecovery.state = .paused
        rootDeadlineRecovery.stopReason = .rootDeadline
        XCTAssertFalse(TranscriptionEngine.shouldFailoverFromAIStudioToBackupVertex(CloudServiceRecoveryExhausted(recovery: rootDeadlineRecovery)))
        var attemptsRecovery = CloudServiceRecovery()
        attemptsRecovery.state = .paused
        attemptsRecovery.stopReason = .attemptsExhausted
        XCTAssertTrue(TranscriptionEngine.shouldFailoverFromAIStudioToBackupVertex(CloudServiceRecoveryExhausted(recovery: attemptsRecovery)))
        XCTAssertFalse(TranscriptionEngine.shouldFailoverFromAIStudioToBackupVertex(CloudNetworkRecoveryExhausted(recovery: CloudNetworkRecovery(state: .paused, waitedSeconds: 300, remainingWaitSeconds: 0, segmentIndex: 1, segmentCount: 1, completedSegmentCount: 0, resultUnknown: false))))
        XCTAssertFalse(TranscriptionEngine.shouldFailoverFromAIStudioToBackupVertex(GoogleAIStudioError.prohibitedContent("PROHIBITED_CONTENT")))
        XCTAssertFalse(TranscriptionEngine.shouldFailoverFromAIStudioToBackupVertex(OutputContractValidationError.promptEcho("/tmp/x")))
        XCTAssertFalse(TranscriptionEngine.shouldFailoverFromAIStudioToBackupVertex(AudioSegmentationError.segmentMissing(1)))
        XCTAssertTrue(TranscriptionEngine.shouldFailoverFromAIStudioToBackupVertex(GoogleAIStudioError.requestFailed(statusCode: 402, message: "billing")))
        XCTAssertTrue(TranscriptionEngine.shouldFailoverFromAIStudioToBackupVertex(GoogleAIStudioError.rateLimited(message: "429", retryAfterSeconds: nil)))

        // Integration: Vertex 429 -> AI Studio returns PROHIBITED_CONTENT -> does NOT call backup Vertex Carbon.
        let fixture = try await makeCloudFixture(durationSeconds: 2)
        let session = makeSession()
        defer { session.invalidateAndCancel(); RecoveryURLProtocol.handler = nil }
        let clock = RecoveryClock()
        let calledBackupVertex = RecoveryValue(false)
        RecoveryURLProtocol.handler = { request in
            let url = request.url!.absoluteString
            if url.contains("aiplatform.googleapis.com") && url.contains("gemini-4-neon") {
                return (429, self.busy429JSON)
            }
            if url.contains("generativelanguage.googleapis.com") {
                let blocked = Data(#"{"promptFeedback":{"blockReason":"PROHIBITED_CONTENT"}}"#.utf8)
                return (200, blocked)
            }
            if url.contains("aiplatform.googleapis.com") && url.contains("gemini-4-carbon") {
                calledBackupVertex.value = true
                return (200, Data())
            }
            return (404, Data())
        }
        let aiStudioBackend = GoogleAIStudioBackend(
            networkEnvironment: clock.environment(),
            urlSession: session,
            configuration: .init(apiKey: "keychain-ai-studio-key", useFilesAPI: false, useStreamingSSE: false)
        )
        let vertexBackend = VertexAIGeminiBackend(
            networkEnvironment: clock.environment(),
            authService: GCloudAuthService(customGCloudPath: fixture.fakeGCloud.path),
            urlSession: session,
            configuration: .init(projectID: "fixture-project", modelID: "gemini-4-neon", rateLimitFastFailover: true)
        )
        let engine = TranscriptionEngine(
            cloudNetworkEnvironment: clock.environment(),
            runtime: fixture.runtime,
            paths: fixture.paths,
            googleAIStudioBackend: aiStudioBackend,
            vertexAIBackend: vertexBackend,
            cloudAdaptiveMinimumChildDuration: 1
        )
        let snapshot = JobSnapshot(
            modelID: "unused", glossaryID: nil, glossaryName: nil, terms: [], prompt: "",
            outputLocationMode: .fixedDirectory, outputDirectory: fixture.root.path,
            keepRawTranscript: false, backendType: .vertexAI,
            googleAIStudioAPIKey: "keychain-ai-studio-key",
            vertexAIProjectID: "fixture-project", vertexAILocation: "global",
            vertexAIModelID: "gemini-4-neon", vertexFastRateLimitFailover: true,
            silenceAwareCloudSegmentation: false
        )
        let job = TranscriptionJob(sourcePath: fixture.source.path, snapshot: snapshot)
        do {
            _ = try await engine.run(job: job, offline: false) { _ in }
            XCTFail("An entirely blocked recording must not publish a transcript")
        } catch let failure as PipelineExecutionError {
            guard case LocalMergeError.noSpeechContent = failure.underlying else { return XCTFail("Unexpected failure " + failure.localizedDescription) }
        }
        XCTAssertFalse(calledBackupVertex.value)
    }

    func testAC01_And_AC09_CrossModelFailoverThinkingLevelAndBackupMetadataProvenance() async throws {
        // Case 1: default Carbon thinking level (.medium) when Neon (.high) fails over to Carbon
        try await verifyCarbonFailoverThinkingLevel(
            requestedModelID: "gemini-4-neon",
            requestedThinking: .high,
            perModelPreferences: nil,
            expectedCarbonThinkingWireValue: "medium"
        )
        // Case 2: explicit Carbon per-model preference (.low) preserved through withGoogleAIStudioAPIKey & Codable
        try await verifyCarbonFailoverThinkingLevel(
            requestedModelID: "gemini-4-hydrogen",
            requestedThinking: .xhigh,
            perModelPreferences: ["gemini-4-carbon": .low],
            expectedCarbonThinkingWireValue: "low"
        )
    }

    private func verifyCarbonFailoverThinkingLevel(
        requestedModelID: String,
        requestedThinking: GeminiThinkingLevel,
        perModelPreferences: [String: GeminiThinkingLevel]?,
        expectedCarbonThinkingWireValue: String
    ) async throws {
        let fixture = try await makeCloudFixture(durationSeconds: 2, vertexModelID: requestedModelID)
        let session = makeSession()
        defer { session.invalidateAndCancel(); RecoveryURLProtocol.handler = nil }

        let clock = RecoveryClock()
        let capturedCarbonThinking = RecoveryValue<String?>(nil)
        RecoveryURLProtocol.handler = { request in
            let url = request.url!.absoluteString
            if url.contains("aiplatform.googleapis.com") && url.contains(requestedModelID) {
                return (429, self.busy429JSON)
            }
            if url.contains("generativelanguage.googleapis.com") {
                return (402, self.billing402JSON)
            }
            if url.contains("aiplatform.googleapis.com") && url.contains("gemini-4-carbon") {
                let body = readRequestBodyData(request)
                if let json = try? JSONSerialization.jsonObject(with: body) as? [String: Any],
                   let gen = json["generationConfig"] as? [String: Any],
                   let thinking = gen["thinkingConfig"] as? [String: Any]
                {
                    capturedCarbonThinking.value = thinking["thinkingLevel"] as? String
                }
                let sse = Data("data: {\"candidates\":[{\"finishReason\":\"STOP\",\"content\":{\"parts\":[{\"text\":\"[00:00 - 00:02]\\n講者 1：備援完成。\"}]}}],\"usageMetadata\":{\"totalTokenCount\":1200}}\n\n".utf8)
                return (200, sse)
            }
            return (404, Data())
        }

        let aiStudioBackend = GoogleAIStudioBackend(
            networkEnvironment: clock.environment(),
            urlSession: session,
            configuration: .init(apiKey: "keychain-key", useFilesAPI: false, useStreamingSSE: false)
        )
        let vertexBackend = VertexAIGeminiBackend(
            networkEnvironment: clock.environment(),
            authService: GCloudAuthService(customGCloudPath: fixture.fakeGCloud.path),
            urlSession: session,
            configuration: .init(projectID: "fixture-project", modelID: requestedModelID, thinkingLevel: requestedThinking, rateLimitFastFailover: true)
        )
        let engine = TranscriptionEngine(
            cloudNetworkEnvironment: clock.environment(),
            runtime: fixture.runtime,
            paths: fixture.paths,
            googleAIStudioBackend: aiStudioBackend,
            vertexAIBackend: vertexBackend,
            cloudAdaptiveMinimumChildDuration: 1
        )
        let rawSnapshot = JobSnapshot(
            modelID: "unused", glossaryID: nil, glossaryName: nil, terms: [], prompt: "",
            outputLocationMode: .fixedDirectory, outputDirectory: fixture.root.path,
            keepRawTranscript: false, backendType: .vertexAI,
            vertexAIProjectID: "fixture-project", vertexAILocation: "global",
            vertexAIModelID: requestedModelID,
            geminiThinkingLevel: requestedThinking,
            geminiThinkingLevelsByModel: perModelPreferences,
            vertexFastRateLimitFailover: true,
            silenceAwareCloudSegmentation: false
        )
        // Verify Codable + withGoogleAIStudioAPIKey roundtrip preserves geminiThinkingLevelsByModel
        let encoded = try JSONEncoder().encode(rawSnapshot)
        let decoded = try JSONDecoder().decode(JobSnapshot.self, from: encoded)
        let runtimeSnapshot = decoded.withGoogleAIStudioAPIKey("keychain-key")
        XCTAssertEqual(runtimeSnapshot.geminiThinkingLevelsByModel, perModelPreferences)

        let job = TranscriptionJob(sourcePath: fixture.source.path, snapshot: runtimeSnapshot)
        let result = try await engine.run(job: job, offline: false) { _ in }
        XCTAssertEqual(capturedCarbonThinking.value, expectedCarbonThinkingWireValue)
        let meta = try XCTUnwrap(result.cloudSegmentMetadata.first)
        XCTAssertEqual(meta.requestedModelID, requestedModelID)
        XCTAssertEqual(meta.effectiveModelID, "gemini-4-carbon")
        XCTAssertEqual(meta.effectiveBackendType, .vertexAI)
        XCTAssertTrue(meta.usedFallback)
        XCTAssertGreaterThanOrEqual(meta.retryCount, 2)
    }

    func testAC09_CloudRecordingContextRedactedErrorPreservesTruncatedUsageAndMixedBackendDisplay() {
        let usage = CloudUsageMetadata(promptTokenCount: 1000, candidatesTokenCount: 30000, thoughtsTokenCount: 9000, totalTokenCount: 40000)
        let truncated = CloudOutputTruncatedError(partialText: "partial", finishMessage: "secret quote", localDetail: "detail", usage: usage)
        let redacted = CloudRecordingContext.redactedError(truncated, context: "secret quote") as? CloudOutputTruncatedError
        XCTAssertEqual(redacted?.usage, usage)
        XCTAssertEqual(redacted?.finishMessage, "[服務錯誤原文已隱藏]")

        let snapshot = JobSnapshot(
            modelID: "unused", glossaryID: nil, glossaryName: nil, terms: [], prompt: "",
            outputLocationMode: .fixedDirectory, outputDirectory: "/tmp", keepRawTranscript: false,
            backendType: .vertexAI, vertexAIModelID: "gemini-4-neon"
        )
        let mixedJob = TranscriptionJob(
            sourcePath: "/tmp/a.m4a",
            snapshot: snapshot,
            stage: .completed,
            cloudSegmentMetadata: [
                CloudTranscriptionMetadata(requestedModelID: "gemini-4-neon", effectiveModelID: "gemini-4-neon", effectiveBackendType: .vertexAI),
                CloudTranscriptionMetadata(requestedModelID: "gemini-4-neon", effectiveModelID: "gemini-4-neon", effectiveBackendType: .googleAIStudio, fallbackReason: "Vertex AI HTTP 429")
            ]
        )
        XCTAssertEqual(JobModelDisplayHelper.displayBackendAndModel(for: mixedJob), "Vertex AI / AI Studio · Gemini 4 Neon")
        XCTAssertNotNil(JobModelDisplayHelper.fallbackTooltip(for: mixedJob))
    }

    // MARK: - AC-02

    func testAC02_FirstSegmentTruncatedDraftUnlocksRetryWhileRecordedCompletedSegmentsStillGuard() async throws {
        let fixture = try await makeCloudFixture(durationSeconds: 2)
        let recoveryDir = fixture.paths.tempRecovery.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: recoveryDir, withIntermediateDirectories: true)
        let partialURL = recoveryDir.appendingPathComponent(RecoveryScanner.partialTranscriptFileName)
        try "【未完成逐字稿】第 1 段未完成草稿".write(to: partialURL, atomically: true, encoding: .utf8)

        let manifest = AudioSegmentManifest(
            schemaVersion: 3,
            jobID: UUID(),
            sourceDurationSeconds: 2,
            maximumSegmentDurationSeconds: 1200,
            expectedSegmentCount: 1,
            segments: [
                AudioSegmentRecord(
                    segmentIndex: 1, segmentCount: 1, startSeconds: 0, endSeconds: 2,
                    audioPath: "", outputPath: recoveryDir.appendingPathComponent("segment-0001.txt").path,
                    status: .failed, completedEventCount: 0, failureMessage: "MAX_TOKENS"
                )
            ]
        )
        try JSONEncoder().encode(manifest).write(to: recoveryDir.appendingPathComponent(RecoveryScanner.segmentManifestFileName))

        let snapshot = JobSnapshot(
            modelID: "unused", glossaryID: nil, glossaryName: nil, terms: [], prompt: "",
            outputLocationMode: .fixedDirectory, outputDirectory: fixture.root.path,
            keepRawTranscript: false, backendType: .googleAIStudio, googleAIStudioModelID: "gemini-4-neon"
        )
        var failedFirstSegmentJob = TranscriptionJob(sourcePath: fixture.source.path, snapshot: snapshot, stage: .failed)
        failedFirstSegmentJob.failure = JobFailure(
            stage: .transcribing,
            userMessage: "輸出達上限",
            technicalDetails: "MAX_TOKENS",
            recoverable: true,
            recoveryDirectory: recoveryDir.path,
            partialTranscriptPath: partialURL.path
        )

        // With 0 recorded completed segments and only a truncated draft, continuation must succeed with recoveryPath == nil.
        let retried = try CloudJobContinuation.make(from: failedFirstSegmentJob, paths: fixture.paths)
        XCTAssertNil(retried.resumeFromRecoveryDirectory)
        XCTAssertEqual(retried.continuationParentJobID, failedFirstSegmentJob.id)

        // When serviceRecovery claims completedSegmentCount == 1 but manifest has 0 completed segments, must still throw invalidManifest.
        var inconsistentJob = failedFirstSegmentJob
        var recovery = CloudServiceRecovery()
        recovery.completedSegmentCount = 1
        inconsistentJob.serviceRecovery = recovery
        XCTAssertThrowsError(try CloudJobContinuation.make(from: inconsistentJob, paths: fixture.paths)) { error in
            guard case CloudResumeCheckpointError.invalidManifest = error else {
                return XCTFail("Expected invalidManifest, got \(error)")
            }
        }
    }

    // MARK: - AC-03

    func testAC03_CloudAdaptiveSplitBoundaryMidpointWindowAndMinimumSilenceDuration() throws {
        // Skewed silence at 65...66s is outside [480, 720] for 1200s -> falls back to exact midpoint 600.0
        let skewed = try XCTUnwrap(
            CloudAdaptiveSegmentPlanner.splitBoundary(
                duration: 1_200,
                splitDepth: 0,
                silences: [DetectedSilence(startSeconds: 65.0, endSeconds: 66.0)]
            )
        )
        XCTAssertEqual(skewed, 600.0, accuracy: 0.001)

        // Short 0.1s sliver at 595.0...595.1 is filtered out (< 0.35s); selects 540.0...541.0 -> 540.5
        let filtered = try XCTUnwrap(
            CloudAdaptiveSegmentPlanner.splitBoundary(
                duration: 1_200,
                splitDepth: 0,
                silences: [
                    DetectedSilence(startSeconds: 540.0, endSeconds: 541.0),
                    DetectedSilence(startSeconds: 595.0, endSeconds: 595.1)
                ]
            )
        )
        XCTAssertEqual(filtered, 540.5, accuracy: 0.001)

        // Equidistant tie-breaking deterministically selects earlier timestamp
        let tied = try XCTUnwrap(
            CloudAdaptiveSegmentPlanner.splitBoundary(
                duration: 1_200,
                splitDepth: 0,
                silences: [
                    DetectedSilence(startSeconds: 649.0, endSeconds: 650.0),
                    DetectedSilence(startSeconds: 550.0, endSeconds: 551.0)
                ]
            )
        )
        XCTAssertEqual(tied, 550.5, accuracy: 0.001)
    }

    // MARK: - AC-10

    func testAC10_VertexLocationPrecheckBeforeGCloudAndNetwork() async throws {
        let root = try TestSupport.makeTemporaryDirectory()
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        let counterURL = root.appendingPathComponent("gcloud-calls.txt")
        let fakeGCloud = root.appendingPathComponent("gcloud")
        try "#!/bin/sh\necho x >> '\(counterURL.path)'\necho token\n".write(to: fakeGCloud, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: fakeGCloud.path)

        let session = makeSession()
        defer { session.invalidateAndCancel(); RecoveryURLProtocol.handler = nil }
        let networkCalls = RecoveryValue(0)
        RecoveryURLProtocol.handler = { _ in
            networkCalls.value += 1
            return (200, Data())
        }

        let backend = VertexAIGeminiBackend(
            authService: GCloudAuthService(customGCloudPath: fakeGCloud.path),
            urlSession: session,
            configuration: .init(
                projectID: "proj",
                location: "asia-east1",
                modelID: "gemini-4-neon",
                gcsBucket: "my-bucket"
            )
        )
        do {
            _ = try await backend.transcribeDetailed(audioData: Data([0x01, 0x02]))
            XCTFail("Expected unsupportedModelLocation")
        } catch let error as VertexAIError {
            guard case let .unsupportedModelLocation(modelID, location) = error else {
                return XCTFail("Unexpected VertexAIError: \(error)")
            }
            XCTAssertEqual(modelID, "gemini-4-neon")
            XCTAssertEqual(location, "asia-east1")
        }
        XCTAssertEqual(networkCalls.value, 0)
        XCTAssertFalse(FileManager.default.fileExists(atPath: counterURL.path))
    }

    func testAC10_CarbonAsiaEast1BackupToNeonAutomaticallyUsesGlobalEndpoint() async throws {
        let fixture = try await makeCloudFixture(durationSeconds: 2, vertexLocation: "asia-east1", vertexModelID: "gemini-4-carbon")
        let session = makeSession()
        defer { session.invalidateAndCancel(); RecoveryURLProtocol.handler = nil }

        let clock = RecoveryClock()
        let visitedURLs = RecoveryValue<[String]>([])
        RecoveryURLProtocol.handler = { request in
            let url = request.url!.absoluteString
            visitedURLs.value.append(url)
            if url.contains("asia-east1-aiplatform.googleapis.com") && url.contains("gemini-4-carbon") {
                return (429, self.busy429JSON)
            }
            if url.contains("https://aiplatform.googleapis.com/") && url.contains("/locations/global/") && url.contains("gemini-4-neon") {
                let sse = Data("data: {\"candidates\":[{\"finishReason\":\"STOP\",\"content\":{\"parts\":[{\"text\":\"[00:00 - 00:02]\\n講者 1：Global Neon 保底完成。\"}]}}]}\n\n".utf8)
                return (200, sse)
            }
            return (404, Data())
        }

        let aiStudioBackend = GoogleAIStudioBackend(
            networkEnvironment: clock.environment(),
            urlSession: session,
            configuration: .init(apiKey: nil, useFilesAPI: false, useStreamingSSE: false)
        )
        let vertexBackend = VertexAIGeminiBackend(
            networkEnvironment: clock.environment(),
            authService: GCloudAuthService(customGCloudPath: fixture.fakeGCloud.path),
            urlSession: session,
            configuration: .init(projectID: "fixture-project", location: "asia-east1", modelID: "gemini-4-carbon", rateLimitFastFailover: true)
        )
        let engine = TranscriptionEngine(
            cloudNetworkEnvironment: clock.environment(),
            runtime: fixture.runtime,
            paths: fixture.paths,
            googleAIStudioBackend: aiStudioBackend,
            vertexAIBackend: vertexBackend,
            cloudAdaptiveMinimumChildDuration: 1
        )
        let snapshot = JobSnapshot(
            modelID: "unused", glossaryID: nil, glossaryName: nil, terms: [], prompt: "",
            outputLocationMode: .fixedDirectory, outputDirectory: fixture.root.path,
            keepRawTranscript: false, backendType: .vertexAI,
            vertexAIProjectID: "fixture-project", vertexAILocation: "asia-east1",
            vertexAIModelID: "gemini-4-carbon", vertexFastRateLimitFailover: true,
            silenceAwareCloudSegmentation: false
        )
        let result = try await engine.run(job: TranscriptionJob(sourcePath: fixture.source.path, snapshot: snapshot), offline: false) { _ in }
        XCTAssertTrue(visitedURLs.value.contains { $0.contains("https://aiplatform.googleapis.com/") && $0.contains("gemini-4-neon") })
        XCTAssertFalse(visitedURLs.value.contains { $0.contains("asia-east1-aiplatform.googleapis.com") && $0.contains("gemini-4-neon") })
        XCTAssertEqual(result.cloudSegmentMetadata.first?.effectiveModelID, "gemini-4-neon")
    }

    func testAC10_SummaryFollowsStickyAIStudioRouteAndCountsTokensWithoutPollutingModelList() async throws {
        let fixture = try await makeCloudFixture(durationSeconds: 2)
        let session = makeSession()
        defer { session.invalidateAndCancel(); RecoveryURLProtocol.handler = nil }

        let clock = RecoveryClock()
        let summaryHitAIStudio = RecoveryValue(false)
        let summaryHitVertex = RecoveryValue(false)
        RecoveryURLProtocol.handler = { request in
            let url = request.url!.absoluteString
            if url.contains("aiplatform.googleapis.com") {
                if url.contains(":generateContent") {
                    summaryHitVertex.value = true
                }
                return (429, self.busy429JSON)
            }
            if url.contains("generativelanguage.googleapis.com") && url.contains("gemini-4-neon:generateContent") {
                let bodyText = String(decoding: readRequestBodyData(request), as: UTF8.self)
                if bodyText.contains("逐字稿摘要工具") {
                    summaryHitAIStudio.value = true
                    let summaryJSON = Data("""
                    {
                      "candidates": [{"finishReason": "STOP", "content": {"parts": [{"text": "這是一份精簡摘要。"}]}}],
                      "usageMetadata": {"promptTokenCount": 500, "candidatesTokenCount": 300, "totalTokenCount": 800}
                    }
                    """.utf8)
                    return (200, summaryJSON)
                }
                let transcriptJSON = Data("""
                {
                  "candidates": [{"finishReason": "STOP", "content": {"parts": [{"text": "[00:00 - 00:02]\\n講者 1：測試逐字稿內容。"}]}}],
                  "usageMetadata": {"promptTokenCount": 1000, "candidatesTokenCount": 200, "totalTokenCount": 1200}
                }
                """.utf8)
                return (200, transcriptJSON)
            }
            return (404, Data())
        }

        let aiStudioBackend = GoogleAIStudioBackend(
            networkEnvironment: clock.environment(),
            urlSession: session,
            configuration: .init(apiKey: "keychain-key", useFilesAPI: false, useStreamingSSE: false)
        )
        let vertexBackend = VertexAIGeminiBackend(
            networkEnvironment: clock.environment(),
            authService: GCloudAuthService(customGCloudPath: fixture.fakeGCloud.path),
            urlSession: session,
            configuration: .init(projectID: "fixture-project", location: "global", modelID: "gemini-4-neon", includeSummary: true, rateLimitFastFailover: true)
        )
        let engine = TranscriptionEngine(
            cloudNetworkEnvironment: clock.environment(),
            runtime: fixture.runtime,
            paths: fixture.paths,
            googleAIStudioBackend: aiStudioBackend,
            vertexAIBackend: vertexBackend,
            cloudAdaptiveMinimumChildDuration: 1
        )
        let snapshot = JobSnapshot(
            modelID: "unused", glossaryID: nil, glossaryName: nil, terms: [], prompt: "",
            outputLocationMode: .fixedDirectory, outputDirectory: fixture.root.path,
            keepRawTranscript: false, backendType: .vertexAI,
            googleAIStudioAPIKey: "keychain-key",
            vertexAIProjectID: "fixture-project", vertexAILocation: "global",
            vertexAIModelID: "gemini-4-neon", vertexAIIncludeSummary: true,
            vertexFastRateLimitFailover: true, silenceAwareCloudSegmentation: false
        )
        let result = try await engine.run(job: TranscriptionJob(sourcePath: fixture.source.path, snapshot: snapshot), offline: false) { _ in }
        XCTAssertTrue(summaryHitAIStudio.value)
        XCTAssertFalse(summaryHitVertex.value)
        XCTAssertEqual(result.cloudSegmentMetadata.count, 2)
        XCTAssertEqual(result.cloudSegmentMetadata.last?.isSummary, true)
        XCTAssertEqual(CloudTranscriptionMetadataAggregator.totalUsage(result.cloudSegmentMetadata)?.totalTokenCount, 2000)
        XCTAssertEqual(CloudTranscriptionMetadataAggregator.uniqueEffectiveModelIDs(result.cloudSegmentMetadata), ["gemini-4-neon"])
        let outText = try String(contentsOf: result.outputURL, encoding: .utf8)
        XCTAssertTrue(outText.contains("摘要：這是一份精簡摘要。"))
    }

    // MARK: - AC-11

    func testAC11_GCloudAuthSingleFlightAndCancellationIsolation() async throws {
        let root = try TestSupport.makeTemporaryDirectory()
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        let tokenCounter = root.appendingPathComponent("token-count.txt")
        let projectCounter = root.appendingPathComponent("project-count.txt")
        let fakeGCloud = root.appendingPathComponent("gcloud")
        try """
        #!/bin/sh
        if [ "$1" = "auth" ] && [ "$2" = "print-access-token" ]; then
          sleep 0.25
          echo 1 >> '\(tokenCounter.path)'
          echo "single-flight-token"
          exit 0
        fi
        if [ "$1" = "config" ] && [ "$2" = "get-value" ] && [ "$3" = "project" ]; then
          sleep 0.25
          echo 1 >> '\(projectCounter.path)'
          echo "single-flight-project"
          exit 0
        fi
        exit 9
        """.write(to: fakeGCloud, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: fakeGCloud.path)

        let auth = GCloudAuthService(customGCloudPath: fakeGCloud.path)

        // Launch 10 concurrent token tasks + 10 concurrent project tasks; cancel 1 token task early.
        let cancelledTask = Task { try await auth.getAccessToken() }
        var tokenTasks: [Task<String, Error>] = []
        var projectTasks: [Task<String, Error>] = []
        for _ in 0..<9 {
            tokenTasks.append(Task { try await auth.getAccessToken() })
        }
        for _ in 0..<10 {
            projectTasks.append(Task { try await auth.getDefaultProjectID() })
        }
        try await Task.sleep(for: .milliseconds(40))
        cancelledTask.cancel()

        do {
            _ = try await cancelledTask.value
            XCTFail("Expected cancelled task to throw GCloudAuthError.cancelled")
        } catch let error as GCloudAuthError {
            XCTAssertEqual(error, .cancelled)
        }

        for task in tokenTasks {
            let token = try await task.value
            XCTAssertEqual(token, "single-flight-token")
        }
        for task in projectTasks {
            let project = try await task.value
            XCTAssertEqual(project, "single-flight-project")
        }

        let tokenExecutions = try String(contentsOf: tokenCounter, encoding: .utf8)
            .split(whereSeparator: \.isNewline).count
        let projectExecutions = try String(contentsOf: projectCounter, encoding: .utf8)
            .split(whereSeparator: \.isNewline).count
        XCTAssertEqual(tokenExecutions, 1)
        XCTAssertEqual(projectExecutions, 1)
    }

    func testAC11_GCSUpload401RefreshesTokenAndPropagatesToGenerateContent() async throws {
        let root = try TestSupport.makeTemporaryDirectory()
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        let counter = root.appendingPathComponent("counter.txt")
        let fakeGCloud = root.appendingPathComponent("gcloud")
        try """
        #!/bin/sh
        if [ "$1" = "auth" ] && [ "$2" = "print-access-token" ]; then
          n=0
          if [ -f '\(counter.path)' ]; then n=$(cat '\(counter.path)'); fi
          n=$((n + 1))
          echo "$n" > '\(counter.path)'
          echo "token-$n"
          exit 0
        fi
        exit 9
        """.write(to: fakeGCloud, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: fakeGCloud.path)

        let session = makeSession()
        defer { session.invalidateAndCancel(); RecoveryURLProtocol.handler = nil }

        let uploadAuthHeaders = RecoveryValue<[String]>([])
        let generateAuthHeader = RecoveryValue<String?>(nil)
        RecoveryURLProtocol.handler = { request in
            let url = request.url!.absoluteString
            let authHeader = request.value(forHTTPHeaderField: "Authorization") ?? ""
            if url.contains("storage.googleapis.com/upload/storage/v1/b/test-bucket/o") {
                uploadAuthHeaders.value.append(authHeader)
                if authHeader == "Bearer token-1" {
                    return (401, Data(#"{"error":{"code":401,"message":"Invalid Credentials"}}"#.utf8))
                }
                return (200, Data(#"{"name":"ok"}"#.utf8))
            }
            if url.contains("storage.googleapis.com/storage/v1/b/test-bucket/o/") && request.httpMethod == "DELETE" {
                return (204, Data())
            }
            if url.contains("aiplatform.googleapis.com") && url.contains(":streamGenerateContent") {
                generateAuthHeader.value = authHeader
                let sse = Data("data: {\"candidates\":[{\"finishReason\":\"STOP\",\"content\":{\"parts\":[{\"text\":\"[00:00 - 00:02]\\n講者 1：401 刷新重傳成功。\"}]}}]}\n\n".utf8)
                return (200, sse)
            }
            return (404, Data())
        }

        let auth = GCloudAuthService(customGCloudPath: fakeGCloud.path)
        let backend = VertexAIGeminiBackend(
            authService: auth,
            urlSession: session,
            configuration: .init(
                projectID: "fixture-project",
                location: "global",
                modelID: "gemini-4-neon",
                gcsBucket: "test-bucket"
            )
        )
        let result = try await backend.transcribeDetailed(audioData: Data(repeating: 0x55, count: 64))
        XCTAssertTrue(result.text.contains("401 刷新重傳成功"))
        XCTAssertEqual(uploadAuthHeaders.value, ["Bearer token-1", "Bearer token-2"])
        XCTAssertEqual(generateAuthHeader.value, "Bearer token-2")
    }

    // MARK: - AC-12

    func testAC12_SetSettingEqualityGuardRouteModesInPlaceQueuedUpdateAndProjectCooldownUnlock() async throws {
        let fixture = try await makeCloudFixture(durationSeconds: 2)
        let settingsWriteCount = RecoveryValue(0)
        let model = AppViewModel(
            paths: fixture.paths,
            credentialStore: Batch1FixedCredentialStore(key: "fixture-key"),
            settingsSaveOverride: { _ in settingsWriteCount.value += 1 }
        )
        await model.waitForCredentialLoading()
        let writesAfterStartup = settingsWriteCount.value

        // 1. Unchanged setSetting must not mark explicitCloudSelectionChangedSinceStartup or write settings.
        let currentLocation = model.settings.vertexAILocation
        model.setSetting(\.vertexAILocation, to: currentLocation)
        model.flushPendingSettingsPersistence()
        XCTAssertEqual(settingsWriteCount.value, writesAfterStartup)

        // Create a failed Vertex job (project-A, gemini-4-neon, high thinking)
        let originalSnapshot = JobSnapshot(
            modelID: "unused", glossaryID: nil, glossaryName: nil, terms: [], prompt: "",
            outputLocationMode: .fixedDirectory, outputDirectory: fixture.root.path,
            keepRawTranscript: false, backendType: .vertexAI,
            vertexAIProjectID: "project-a", vertexAILocation: "global",
            vertexAIModelID: "gemini-4-neon", geminiThinkingLevel: .high
        )
        var failedVertexJob = TranscriptionJob(sourcePath: fixture.source.path, snapshot: originalSnapshot, stage: .failed)
        var serviceRecovery = CloudServiceRecovery()
        serviceRecovery.state = .paused
        serviceRecovery.stopReason = .attemptsExhausted
        serviceRecovery.serverNotBefore = Date().addingTimeInterval(600)
        failedVertexJob.serviceRecovery = serviceRecovery

        // 2. Switching ONLY vertexAIProjectID clears serverNotBefore cooldown in CloudJobContinuation.make.
        var projectBSettings = model.settings
        projectBSettings.backendType = .vertexAI
        projectBSettings.vertexAIProjectID = "project-b"
        projectBSettings.vertexAILocation = "global"
        projectBSettings.vertexAIModelID = "gemini-4-neon"
        projectBSettings.geminiThinkingLevel = .high
        let switchedProjectContinuation = try CloudJobContinuation.make(
            from: failedVertexJob,
            paths: fixture.paths,
            preferredCloudSettings: projectBSettings
        )
        XCTAssertEqual(switchedProjectContinuation.snapshot.vertexAIProjectID, "project-b")
        XCTAssertNil(switchedProjectContinuation.serviceRecovery, "Switching GCP project ID must unlock old serverNotBefore")

        // 3. Switch toolbar to AI Studio Carbon, then call retryJob (preserveOriginal) -> keeps original Vertex Neon!
        try JobPersistenceStore(ledgerURL: fixture.paths.jobLedger, recentURL: fixture.paths.recentJobs)
            .write(.init(revision: 1, jobs: [failedVertexJob], recentJobs: [], recentHistoryLimit: 50))
        let model1 = AppViewModel(
            paths: fixture.paths,
            credentialStore: Batch1FixedCredentialStore(key: "fixture-key"),
            jobLedgerSaveOverride: { _ in throw CocoaError(.fileWriteOutOfSpace) }
        )
        await model1.waitForCredentialLoading()
        model1.selectQuickTranscriptionChoice(.aiStudioGemini4Carbon)
        model1.retryJob(failedVertexJob.id, usingCurrentSettings: false, permittingMissingPrompt: true)
        let preservedChildID = try XCTUnwrap(model1.jobs.first(where: { $0.id == failedVertexJob.id })?.continuationJobID)
        let preservedChild = try XCTUnwrap(model1.jobs.first(where: { $0.id == preservedChildID }))
        XCTAssertEqual(preservedChild.snapshot.backendType, .vertexAI)
        XCTAssertEqual(preservedChild.snapshot.vertexAIModelID, "gemini-4-neon")
        XCTAssertEqual(preservedChild.snapshot.geminiThinkingLevel, .high)
        await model1.stopAllForTermination()

        // 4. Existing pending queued continuation child is updated IN-PLACE (keeping same child.id) when toolbar switches.
        var parent = TranscriptionJob(sourcePath: fixture.source.path, snapshot: originalSnapshot, stage: .interrupted)
        parent.serviceRecovery = serviceRecovery
        var existingChild = TranscriptionJob(sourcePath: fixture.source.path, snapshot: originalSnapshot, stage: .queued)
        existingChild.continuationParentJobID = parent.id
        parent.continuationJobID = existingChild.id
        parent.continuationPending = true

        try JobPersistenceStore(ledgerURL: fixture.paths.jobLedger, recentURL: fixture.paths.recentJobs)
            .write(.init(revision: 1, jobs: [parent, existingChild], recentJobs: [], recentHistoryLimit: 50))

        let model2 = AppViewModel(
            paths: fixture.paths,
            credentialStore: Batch1FixedCredentialStore(key: "fixture-key"),
            jobLedgerSaveOverride: { _ in throw CocoaError(.fileWriteOutOfSpace) }
        )
        await model2.waitForCredentialLoading()
        model2.selectQuickTranscriptionChoice(.aiStudioGemini4Carbon)
        model2.setSetting(\.geminiThinkingLevel, to: .low)
        model2.resendCloudJob(parent.id)

        let updatedChild = try XCTUnwrap(model2.jobs.first(where: { $0.id == existingChild.id }))
        XCTAssertEqual(model2.jobs.first(where: { $0.id == parent.id })?.continuationJobID, existingChild.id)
        XCTAssertEqual(updatedChild.snapshot.backendType, .googleAIStudio)
        XCTAssertEqual(updatedChild.snapshot.googleAIStudioModelID, "gemini-4-carbon")
        XCTAssertEqual(updatedChild.snapshot.geminiThinkingLevel, .low)
        XCTAssertNil(updatedChild.serviceRecovery)
        await model2.stopAllForTermination()
    }
}
