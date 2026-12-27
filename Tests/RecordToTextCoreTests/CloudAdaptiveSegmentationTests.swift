import Foundation
import XCTest
@testable import RecordToTextCore

private final class MockAdaptiveCloudURLProtocol: URLProtocol {
    static var handler: ((URLRequest) throws -> (HTTPURLResponse, Data))?

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let handler = Self.handler else {
            XCTFail("MockAdaptiveCloudURLProtocol handler is missing")
            return
        }
        do {
            let (response, data) = try handler(request)
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: data)
            client?.urlProtocolDidFinishLoading(self)
        } catch {
            client?.urlProtocol(self, didFailWithError: error)
        }
    }

    override func stopLoading() {}
}

private final class MockAIStudioTransport: @unchecked Sendable {
    private let lock = NSLock()
    private var generateRequests: [URLRequest] = []
    private var generateResponses: [Result<(finishReason: String, text: String), Error>]
    private var filesCreated: [String] = []
    private var filesDeleted: [String] = []

    init(responses: [Result<(finishReason: String, text: String), Error>]) {
        self.generateResponses = responses
    }

    func handle(request: URLRequest) throws -> (HTTPURLResponse, Data) {
        let url = try XCTUnwrap(request.url)
        let urlString = url.absoluteString

        if urlString == "https://generativelanguage.googleapis.com/upload/v1beta/files" && request.httpMethod == "POST" {
            let uploadSessionID = UUID().uuidString
            let response = HTTPURLResponse(
                url: url,
                statusCode: 200,
                httpVersion: nil,
                headerFields: [
                    "X-Goog-Upload-URL": "https://upload.example.test/resumable/\(uploadSessionID)"
                ]
            )!
            return (response, Data("{}".utf8))
        }

        if urlString.hasPrefix("https://upload.example.test/resumable/") && request.httpMethod == "POST" {
            let fileID = UUID().uuidString.lowercased()
            lock.withLock { filesCreated.append("files/\(fileID)") }
            let response = HTTPURLResponse(
                url: url,
                statusCode: 200,
                httpVersion: nil,
                headerFields: nil
            )!
            let body = """
            {
                "file": {
                    "name": "files/\(fileID)",
                    "uri": "https://files.example.test/\(fileID)",
                    "state": "ACTIVE"
                }
            }
            """
            return (response, Data(body.utf8))
        }

        if urlString.contains(":generateContent") && request.httpMethod == "POST" {
            var capturedRequest = request
            if capturedRequest.httpBody == nil, let stream = request.httpBodyStream {
                stream.open()
                defer { stream.close() }
                var data = Data()
                var buffer = [UInt8](repeating: 0, count: 4096)
                while true {
                    let count = stream.read(&buffer, maxLength: buffer.count)
                    if count == 0 { break }
                    if count < 0 { throw stream.streamError ?? URLError(.cannotDecodeRawData) }
                    data.append(contentsOf: buffer.prefix(count))
                }
                capturedRequest.httpBody = data
            }
            lock.withLock { generateRequests.append(capturedRequest) }
            let outcome: Result<(finishReason: String, text: String), Error> = lock.withLock {
                guard !generateResponses.isEmpty else {
                    return .failure(GoogleAIStudioError.emptyResponse)
                }
                return generateResponses.removeFirst()
            }
            switch outcome {
            case let .success((finishReason, text)):
                let response = HTTPURLResponse(
                    url: url,
                    statusCode: 200,
                    httpVersion: nil,
                    headerFields: ["Content-Type": "application/json"]
                )!
                let candidate: [String: Any] = [
                    "content": [
                        "parts": [["text": text]],
                        "role": "model"
                    ],
                    "finishReason": finishReason,
                    "finishMessage": "output limit"
                ]
                let payload: [String: Any] = [
                    "candidates": [candidate],
                    "modelVersion": "gemini-3.7-flash",
                    "responseId": "resp-\(UUID().uuidString)"
                ]
                let data = try JSONSerialization.data(withJSONObject: payload)
                return (response, data)
            case let .failure(error):
                if let studioError = error as? GoogleAIStudioError,
                   case let .requestFailed(statusCode, message) = studioError {
                    let response = HTTPURLResponse(
                        url: url,
                        statusCode: statusCode,
                        httpVersion: nil,
                        headerFields: ["Content-Type": "application/json"]
                    )!
                    let payload: [String: Any] = [
                        "error": [
                            "code": statusCode,
                            "message": message,
                            "status": "INVALID_ARGUMENT"
                        ]
                    ]
                    let data = try JSONSerialization.data(withJSONObject: payload)
                    return (response, data)
                }
                throw error
            }
        }

        if urlString.hasPrefix("https://generativelanguage.googleapis.com/v1beta/files/") && request.httpMethod == "GET" {
            let name = String(urlString.dropFirst("https://generativelanguage.googleapis.com/v1beta/".count))
            let exists = lock.withLock { filesCreated.contains(name) && !filesDeleted.contains(name) }
            return (HTTPURLResponse(url: url, statusCode: exists ? 200 : 404, httpVersion: nil, headerFields: nil)!,
                    try JSONSerialization.data(withJSONObject: ["name": name, "state": "ACTIVE"]))
        }

        if urlString.hasPrefix("https://generativelanguage.googleapis.com/v1beta/files/") && request.httpMethod == "DELETE" {
            let fileName = String(urlString.dropFirst("https://generativelanguage.googleapis.com/v1beta/".count))
            lock.withLock { filesDeleted.append(fileName) }
            let response = HTTPURLResponse(
                url: url,
                statusCode: 204,
                httpVersion: nil,
                headerFields: nil
            )!
            return (response, Data())
        }

        throw URLError(.badURL)
    }

    var recordedGenerateRequests: [URLRequest] {
        lock.withLock { generateRequests }
    }

    var createdFiles: [String] {
        lock.withLock { filesCreated }
    }

    var deletedFiles: [String] {
        lock.withLock { filesDeleted }
    }
}

private final class CloudSilenceDetectorSpy: SilenceDetectionServicing, @unchecked Sendable {
    private let lock = NSLock()
    private(set) var calls: [(start: Double, duration: Double)] = []
    let result: [DetectedSilence]

    init(result: [DetectedSilence] = []) {
        self.result = result
    }

    func detect(
        sourceURL: URL,
        startSeconds: Double,
        durationSeconds: Double
    ) async throws -> [DetectedSilence] {
        lock.withLock {
            calls.append((startSeconds, durationSeconds))
        }
        return result
    }
}

final class CloudAdaptiveSegmentationTests: XCTestCase {
    func testHydrogenFilesRequestsUseXHighByDefaultAndCleanUpUploads() async throws {
        let transport = MockAIStudioTransport(responses: [.success((finishReason: "STOP", text: "完整逐字稿"))])
        MockAdaptiveCloudURLProtocol.handler = { try transport.handle(request: $0) }
        let session = GeminiTransportHelper.makeEphemeralRetrySession(protocolClasses: [MockAdaptiveCloudURLProtocol.self])
        defer { session.invalidateAndCancel(); MockAdaptiveCloudURLProtocol.handler = nil }
        let backend = GoogleAIStudioBackend(urlSession: session,
            configuration: .init(apiKey: "fixture", modelID: "gemini-4-hydrogen"))
        let result = try await backend.transcribeDetailed(audioData: Data("audio".utf8))
        XCTAssertEqual(result.text, "完整逐字稿")
        XCTAssertEqual(result.metadata.thinkingLevel, .high)
        let request = try XCTUnwrap(transport.recordedGenerateRequests.first)
        XCTAssertEqual(request.url?.path, "/v1beta/models/gemini-4-hydrogen:generateContent")
        let body = try XCTUnwrap(JSONSerialization.jsonObject(with: XCTUnwrap(request.httpBody)) as? [String: Any])
        let generation = try XCTUnwrap(body["generationConfig"] as? [String: Any])
        XCTAssertEqual(generation["maxOutputTokens"] as? Int, 65_536)
        XCTAssertEqual((generation["thinkingConfig"] as? [String: String])?["thinkingLevel"], "high")
        let content = try XCTUnwrap((body["contents"] as? [[String: Any]])?.first)
        let parts = try XCTUnwrap(content["parts"] as? [[String: Any]])
        XCTAssertNotNil(parts.first?["fileData"])
        XCTAssertEqual(transport.createdFiles.count, 1)
        XCTAssertEqual(transport.deletedFiles, transport.createdFiles)
    }

    func testArgonFilesRequestPreservesTranscriptContractAndThinkingLevels() async throws {
        let transcript = "[20:00 - 25:00]\n\n講者 1：我們先確認 OGSTM。\n\n講者 2：好，接著討論。"
        let transport = MockAIStudioTransport(responses: Array(
            repeating: .success((finishReason: "STOP", text: transcript)), count: 3))
        MockAdaptiveCloudURLProtocol.handler = { try transport.handle(request: $0) }
        let session = GeminiTransportHelper.makeEphemeralRetrySession(protocolClasses: [MockAdaptiveCloudURLProtocol.self])
        defer { session.invalidateAndCancel(); MockAdaptiveCloudURLProtocol.handler = nil }
        for level in GeminiGenerationConfig.supportedThinkingLevels(modelID: "gemini-4-argon") {
            let backend = GoogleAIStudioBackend(urlSession: session,
                configuration: .init(apiKey: "fixture", modelID: "gemini-4-argon", thinkingLevel: level))
            let result = try await backend.transcribeDetailed(audioData: Data("audio".utf8),
                terms: ["OGSTM"], timeOffsetSeconds: 1_200)
            XCTAssertEqual(result.text, transcript)
            XCTAssertEqual(result.metadata.requestedModelID, "gemini-4-argon")
            XCTAssertEqual(result.metadata.effectiveModelID, "gemini-4-argon")
            XCTAssertEqual(result.metadata.thinkingLevel, level)
            let request = try XCTUnwrap(transport.recordedGenerateRequests.last)
            XCTAssertEqual(request.url?.path, "/v1beta/models/gemini-4-argon:generateContent")
            XCTAssertEqual(request.timeoutInterval, 1_200, accuracy: 1)
            let body = try XCTUnwrap(JSONSerialization.jsonObject(with: XCTUnwrap(request.httpBody)) as? [String: Any])
            let generation = try XCTUnwrap(body["generationConfig"] as? [String: Any])
            XCTAssertEqual(generation["maxOutputTokens"] as? Int, 32_768)
            XCTAssertEqual((generation["thinkingConfig"] as? [String: String])?["thinkingLevel"], level.rawValue)
            for key in ["temperature", "topP", "topK", "responseMimeType", "responseSchema", "continuationToken"] {
                XCTAssertNil(generation[key], "Unexpected Argon parameter: \(key)")
            }
            let instruction = try XCTUnwrap(body["systemInstruction"] as? [String: Any])
            XCTAssertEqual((instruction["parts"] as? [[String: String]])?.first?["text"], GeminiTranscriptPrompt.systemInstruction)
            let content = try XCTUnwrap((body["contents"] as? [[String: Any]])?.first)
            let parts = try XCTUnwrap(content["parts"] as? [[String: Any]])
            XCTAssertNotNil(parts.first?["fileData"])
            let prompt = try XCTUnwrap(parts.last?["text"] as? String)
            XCTAssertTrue(prompt.contains("20:00"))
            XCTAssertTrue(prompt.contains("OGSTM"))
        }
        XCTAssertEqual(transport.createdFiles.count, 3)
        XCTAssertEqual(transport.deletedFiles.sorted(), transport.createdFiles.sorted())
    }

    func testArgonTimeoutIsStillBoundedByCallerBudget() async throws {
        let transport = MockAIStudioTransport(responses: [.success((finishReason: "STOP", text: "完整逐字稿"))])
        MockAdaptiveCloudURLProtocol.handler = { try transport.handle(request: $0) }
        let session = GeminiTransportHelper.makeEphemeralRetrySession(protocolClasses: [MockAdaptiveCloudURLProtocol.self])
        defer { session.invalidateAndCancel(); MockAdaptiveCloudURLProtocol.handler = nil }
        let backend = GoogleAIStudioBackend(urlSession: session,
            configuration: .init(apiKey: "fixture", modelID: "gemini-4-argon"))
        _ = try await CloudBudgetContext.$current.withValue(CloudSegmentBudget(limit: .seconds(450))) {
            try await backend.transcribe(audioData: Data("audio".utf8))
        }
        let request = try XCTUnwrap(transport.recordedGenerateRequests.first)
        XCTAssertGreaterThan(request.timeoutInterval, 400)
        XCTAssertLessThanOrEqual(request.timeoutInterval, 450)
        XCTAssertEqual(transport.deletedFiles, transport.createdFiles)
    }

    func testArgonTruncationAndAccessErrorsCleanUpWithoutModelFallback() async throws {
        let responses: [Result<(finishReason: String, text: String), Error>] = [
            .success((finishReason: "MAX_TOKENS", text: "部分逐字稿")),
            .success((finishReason: "CONTINUATION", text: "尚未完成")),
            .failure(GoogleAIStudioError.requestFailed(statusCode: 403, message: "permission denied")),
            .failure(GoogleAIStudioError.requestFailed(statusCode: 404, message: "model unavailable"))
        ]
        for (index, response) in responses.enumerated() {
            let transport = MockAIStudioTransport(responses: [response])
            MockAdaptiveCloudURLProtocol.handler = { try transport.handle(request: $0) }
            let session = GeminiTransportHelper.makeEphemeralRetrySession(protocolClasses: [MockAdaptiveCloudURLProtocol.self])
            defer { session.invalidateAndCancel(); MockAdaptiveCloudURLProtocol.handler = nil }
            let backend = GoogleAIStudioBackend(urlSession: session,
                configuration: .init(apiKey: "fixture", modelID: "gemini-4-argon", fallbackPolicy: .flashOnly))
            do {
                _ = try await backend.transcribe(audioData: Data("audio".utf8))
                XCTFail("Incomplete or denied request must not succeed")
            } catch let error as CloudOutputTruncatedError {
                XCTAssertEqual(index, 0)
                XCTAssertEqual(error.partialText, "部分逐字稿")
            } catch let error as GoogleAIStudioError {
                if index == 1 {
                    guard case .incompleteResponse(finishReason: "CONTINUATION", message: _) = error else {
                        return XCTFail("Unexpected continuation error: \(error)")
                    }
                } else {
                    guard case .requestFailed(statusCode: index == 2 ? 403 : 404, message: _) = error else {
                        return XCTFail("Unexpected access error: \(error)")
                    }
                }
            }
            XCTAssertEqual(transport.recordedGenerateRequests.count, 1)
            XCTAssertEqual(transport.deletedFiles, transport.createdFiles)
        }
    }

    func testThirdSegmentNetworkPauseResumesWithoutReuploadingFirstTwo() async throws {
        try await assertCheckpointResume(service: false)
    }

    func testFourthSegmentServicePauseManuallyResumesWithoutReuploadingFirstThree() async throws {
        try await assertCheckpointResume(service: true)
    }

    func testEmptyStopExhaustionPreservesCheckpointAndResumesOnlyUnfinishedSegments() async throws {
        try await checkInvalidStopAndResume("")
    }

    func testHeadingOnlyStopExhaustionCannotPublishOrMarkSegmentCompleted() async throws {
        try await checkInvalidStopAndResume("[00:02 - 00:04]")
    }

    private func checkInvalidStopAndResume(_ invalid: String) async throws {
        let root = try TestSupport.makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let paths = ApplicationPaths(root: root.appendingPathComponent("Support"))
        try paths.createDirectories()
        let runtime = RuntimeEnvironment.candidate(paths: paths,
            settings: AppSettings.defaultValue(developerMode: true), bundledHelperURL: nil)
        let source = root.appendingPathComponent("fixture.wav")
        try await makeSineAudioFixture(durationSeconds: 6, destinationURL: source, ffmpegURL: runtime.ffmpeg)
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [MockAdaptiveCloudURLProtocol.self]
        let session = URLSession(configuration: configuration)
        defer { session.invalidateAndCancel(); MockAdaptiveCloudURLProtocol.handler = nil }
        let clock = RecoveryClock()
        let backend = GoogleAIStudioBackend(urlSession: session,
            configuration: .init(apiKey: "synthetic-test-key", modelID: "gemini-3.8-flash", fallbackPolicy: .flashOnly))
        let engine = TranscriptionEngine(cloudNetworkEnvironment: clock.environment(), runtime: runtime,
            paths: paths, googleAIStudioBackend: backend, maximumASRSegmentDuration: 2,
            silenceDetectionService: CloudSilenceDetectorSpy())
        let snapshot = JobSnapshot(modelID: "fixture", glossaryID: nil, glossaryName: nil,
            terms: [], prompt: "忠實轉錄", cloudRecordingContext: "synthetic-resume-context",
            outputLocationMode: .fixedDirectory, outputDirectory: root.path, keepRawTranscript: false,
            backendType: .googleAIStudio, googleAIStudioAPIKey: "synthetic-test-key",
            googleAIStudioModelID: "gemini-3.8-flash", cloudFallbackPolicy: .flashOnly,
            silenceAwareCloudSegmentation: false)
        func transcript(_ index: Int) -> String {
            "[00:0\((index - 1) * 2) - 00:0\(index * 2)]\n講者 1：fixture segment \(index)。"
        }
        let initial = MockAIStudioTransport(responses: [.success(("STOP", transcript(1)))]
            + Array(repeating: .success(("STOP", invalid)), count: 4))
        MockAdaptiveCloudURLProtocol.handler = { try initial.handle(request: $0) }
        var originalJob = TranscriptionJob(sourcePath: source.path, snapshot: snapshot)
        var recovery: URL?
        do {
            _ = try await engine.run(job: originalJob) { _ in }
            XCTFail("An empty segment must not publish a finished transcript")
        } catch let error as PipelineExecutionError {
            let segment = try XCTUnwrap(error.underlying as? CloudSegmentExecutionError)
            XCTAssertEqual(segment.segmentIndex, 2)
            XCTAssertEqual((segment.underlying as? CloudEmptyResponseExhausted)?.sendCount, 2)
            XCTAssertEqual(error.failureDiagnostic?.category, .emptyResponse)
            XCTAssertEqual(error.failureDiagnostic?.finishReason, "STOP")
            XCTAssertTrue(error.localizedDescription.contains("2 次發送上限"))
            XCTAssertTrue(error.localizedDescription.contains("最後一次"))
            XCTAssertNil(error.networkRecovery)
            XCTAssertNil(error.serviceRecovery)
            recovery = error.recoveryDirectory
            originalJob.stage = .failed
            originalJob.cloudDiagnostics = error.cloudDiagnostics
            originalJob.failure = .init(stage: .transcribing, userMessage: error.localizedDescription,
                technicalDetails: "synthetic empty STOP", recoverable: true,
                recoveryDirectory: error.recoveryDirectory?.path)
        }
        XCTAssertEqual(initial.recordedGenerateRequests.count, 3, "One successful send plus two empty sends")
        XCTAssertEqual(initial.createdFiles.count, 2, "Retries reuse the second segment's uploaded audio")
        XCTAssertTrue(initial.recordedGenerateRequests.allSatisfy {
            $0.url?.path.hasSuffix("gemini-3.8-flash:generateContent") == true
        }, "Empty STOP must not trigger model fallback")
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)
            .filter { $0.pathExtension == "txt" }.isEmpty)

        let directory = try XCTUnwrap(recovery)
        let manifestURL = directory.appendingPathComponent(RecoveryScanner.segmentManifestFileName)
        let manifest = try JSONDecoder().decode(AudioSegmentManifest.self, from: Data(contentsOf: manifestURL))
        XCTAssertEqual(manifest.segments.map(\.status), [.completed, .failed, .planned])
        XCTAssertEqual(manifest.segments.map(\.completedEventCount), [1, 0, 0])
        XCTAssertEqual(manifest.segments[1].diagnostic?.generationRequestCount, 2)
        XCTAssertEqual(manifest.segments[1].diagnostic?.attempts?.filter { $0.stage == .generation }.map(\.finishReason),
                       Array(repeating: "STOP", count: 2))
        let originalHistory = try XCTUnwrap(manifest.failureHistory)
        XCTAssertEqual(originalHistory.generationRequestCount, 3)
        XCTAssertEqual(originalHistory.events.filter { $0.recoveryStopReason == nil }.count, 2)
        XCTAssertEqual(originalHistory.events.filter { $0.recoveryStopReason == .attemptsExhausted }.count, 1)
        XCTAssertTrue(originalHistory.events.allSatisfy { $0.finishReason == "STOP" && $0.segmentIndex == 2 })
        let roundTripped = try JSONDecoder().decode(AudioSegmentManifest.self, from: JSONEncoder().encode(manifest))
        XCTAssertEqual(roundTripped, manifest, "Response reasons and original event times survive persisted recovery")
        let completed = manifest.segments[0]
        let originalText = try Data(contentsOf: URL(fileURLWithPath: completed.outputPath))
        let partialText = try String(contentsOf: directory.appendingPathComponent("partial-transcript.txt"), encoding: .utf8)
        XCTAssertTrue(partialText.contains("fixture segment 1"))
        XCTAssertFalse(partialText.contains("fixture segment 2"))
        XCTAssertFalse(FileManager.default.fileExists(atPath: manifest.segments[1].outputPath),
                       "An empty result must not become a successful checkpoint file")

        let remaining = MockAIStudioTransport(responses: [2, 3].map { .success(("STOP", transcript($0))) })
        MockAdaptiveCloudURLProtocol.handler = { try remaining.handle(request: $0) }
        var resumed = try CloudJobContinuation.make(from: originalJob, paths: paths)
        XCTAssertNil(resumed.snapshot.googleAIStudioAPIKey)
        resumed.snapshot = resumed.snapshot.withGoogleAIStudioAPIKey("synthetic-test-key")
        defer {
            try? FileManager.default.removeItem(at: FileManager.default.temporaryDirectory
                .appendingPathComponent("record-to-text").appendingPathComponent(resumed.id.uuidString))
        }
        let result = try await engine.run(job: resumed, persistCompletion: { _ in false }) { _ in }
        XCTAssertEqual(remaining.recordedGenerateRequests.count, 2)
        XCTAssertEqual(remaining.createdFiles.count, 2)
        XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: completed.outputPath)), originalText)
        let diagnostics = try XCTUnwrap(result.cloudDiagnostics)
        XCTAssertEqual(diagnostics.segments.map(\.reusedFromCheckpoint), [true, false, false])
        XCTAssertTrue(diagnostics.segments.allSatisfy { $0.outcome == .completed && $0.failure == nil })
        let resumedHistory = try XCTUnwrap(diagnostics.failureHistory)
        XCTAssertEqual(resumedHistory.events, originalHistory.events, "Resuming must not recreate or retimestamp past failures")
        XCTAssertEqual(resumedHistory.generationRequestCount, 5, "Reused output adds no generation sends")
        XCTAssertTrue(diagnostics.debugSummary.contains("費用為估算，失敗或重試請求可能未完整列入。"))
        XCTAssertEqual(result.cloudSegmentMetadata.map(\.retryCount), [0, 0, 0],
                       "Historical failed sends must not become new successful retries")
        let finalText = try String(contentsOf: result.outputURL, encoding: .utf8)
        for index in 1...3 {
            XCTAssertEqual(finalText.components(separatedBy: "fixture segment \(index)").count, 2)
        }
        XCTAssertFalse(finalText.contains("synthetic-resume-context"))
    }

    func testR1ReplacementBeforeAndAfterPreflight() async throws {
        try await assertCheckpointResume(service: false, replace: true)
    }

    private func assertCheckpointResume(service: Bool, replace: Bool = false) async throws {
        let completedCount = service ? 3 : 2
        let total = service ? 5 : 3
        let root = try TestSupport.makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let paths = ApplicationPaths(root: root.appendingPathComponent("Support"))
        try paths.createDirectories()
        let runtime = RuntimeEnvironment.candidate(paths: paths,
            settings: AppSettings.defaultValue(developerMode: true), bundledHelperURL: nil)
        let source = root.appendingPathComponent("fixture.wav")
        try await makeSineAudioFixture(durationSeconds: Double(total * 2), destinationURL: source, ffmpegURL: runtime.ffmpeg)
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [MockAdaptiveCloudURLProtocol.self]
        let session = URLSession(configuration: configuration)
        defer { session.invalidateAndCancel(); MockAdaptiveCloudURLProtocol.handler = nil }
        let clock = RecoveryClock()
        let backend = GoogleAIStudioBackend(urlSession: session, configuration: .init(apiKey: "mock"))
        let engine = TranscriptionEngine(cloudNetworkEnvironment: clock.environment(), runtime: runtime,
            paths: paths, googleAIStudioBackend: backend, maximumASRSegmentDuration: 2,
            silenceDetectionService: CloudSilenceDetectorSpy())
        let snapshot = JobSnapshot(modelID: "fixture", glossaryID: nil, glossaryName: nil,
            terms: [], prompt: "忠實轉錄", cloudRecordingContext: "checkpoint-context-A", outputLocationMode: .fixedDirectory,
            outputDirectory: root.path, keepRawTranscript: false, backendType: .googleAIStudio,
            googleAIStudioAPIKey: "mock", silenceAwareCloudSegmentation: false)
        func transcript(_ index: Int) -> String { "[00:0\((index - 1) * 2) - 00:\(String(format: "%02d", index * 2))]\n講者 1：fixture segment \(index)。" }
        let successes: [Result<(finishReason: String, text: String), Error>] = (1...completedCount).map { .success(("STOP", transcript($0))) }
        let failure: Error = service ? GoogleAIStudioError.requestFailed(statusCode: 429, message: "Resource exhausted") : URLError(.networkConnectionLost)
        let initial = MockAIStudioTransport(responses: successes + Array(repeating: .failure(failure), count: 4))
        MockAdaptiveCloudURLProtocol.handler = { try initial.handle(request: $0) }
        var recovery: URL?
        var originalJob = TranscriptionJob(sourcePath: source.path, snapshot: snapshot)
        do {
            _ = try await engine.run(job: originalJob) { _ in }
            XCTFail("Expected pause")
        } catch let error as PipelineExecutionError {
            recovery = error.recoveryDirectory
            if service {
                XCTAssertEqual(error.serviceRecovery?.completedSegmentCount, completedCount)
                XCTAssertEqual(error.serviceRecovery?.state, .paused)
                originalJob.serviceRecovery = error.serviceRecovery
            } else {
                XCTAssertEqual(error.networkRecovery?.completedSegmentCount, completedCount)
                XCTAssertEqual(error.networkRecovery?.state, .paused)
                originalJob.networkRecovery = error.networkRecovery
            }
            originalJob.stage = .interrupted
            originalJob.failure = .init(stage: .transcribing, userMessage: "fixture", technicalDetails: "fixture",
                recoverable: true, recoveryDirectory: error.recoveryDirectory?.path)
        }
        let directory = try XCTUnwrap(recovery)
        let manifest = try JSONDecoder().decode(AudioSegmentManifest.self,
            from: Data(contentsOf: directory.appendingPathComponent(RecoveryScanner.segmentManifestFileName)))
        let completed = Array(manifest.segments.prefix(completedCount))
        let original = try completed.map { try Data(contentsOf: URL(fileURLWithPath: $0.outputPath)) }
        XCTAssertEqual(initial.createdFiles.count, completedCount + 1)
        XCTAssertEqual(initial.recordedGenerateRequests.count, completedCount + 4)
        let remaining = MockAIStudioTransport(responses: ((completedCount + 1)...total).map { .success(("STOP", transcript($0))) })
        MockAdaptiveCloudURLProtocol.handler = { try remaining.handle(request: $0) }
        var resumed = try CloudJobContinuation.make(from: originalJob, paths: paths)
        XCTAssertNil(resumed.snapshot.googleAIStudioAPIKey)
        resumed.snapshot = resumed.snapshot.withGoogleAIStudioAPIKey("mock") // execution-only credential
        if replace {
            let previousSize = try Data(contentsOf: source).count
            _ = try await ProcessRunner().run(executableURL: runtime.ffmpeg, arguments: [
                "-loglevel", "error", "-y", "-f", "lavfi", "-i", "sine=frequency=880:sample_rate=16000",
                "-t", "6", "-c:a", "pcm_s16le", source.path])
            XCTAssertEqual(try Data(contentsOf: source).count, previousSize)
            XCTAssertThrowsError(try CloudJobContinuation.make(from: originalJob, paths: paths))
            do {
                _ = try await engine.run(job: resumed) { _ in }
                XCTFail("mixed sources")
            } catch {}
            XCTAssertTrue(remaining.createdFiles.isEmpty)
            XCTAssertEqual(try completed.map { try Data(contentsOf: URL(fileURLWithPath: $0.outputPath)) }, original)
            return
        }
        let result = try await engine.run(job: resumed, persistCompletion: { _ in false }) { _ in }
        XCTAssertEqual(remaining.createdFiles.count, total - completedCount)
        XCTAssertEqual(remaining.recordedGenerateRequests.count, total - completedCount)
        XCTAssertEqual(resumed.snapshot.cloudRecordingContext, "checkpoint-context-A")
        for request in initial.recordedGenerateRequests + remaining.recordedGenerateRequests {
            XCTAssertEqual(try contextRequestText(contextRequestBody(request)).components(separatedBy: "checkpoint-context-A").count, 2)
        }
        let diagnostics = try XCTUnwrap(result.cloudDiagnostics)
        XCTAssertEqual(diagnostics.segments.map(\.reusedFromCheckpoint), Array(repeating: true, count: completedCount) + Array(repeating: false, count: total - completedCount))
        XCTAssertEqual(diagnostics.failureHistory?.generationRequestCount, total + 4)
        XCTAssertEqual(try completed.map { try Data(contentsOf: URL(fileURLWithPath: $0.outputPath)) }, original)
        let text = try String(contentsOf: result.outputURL, encoding: .utf8)
        XCTAssertFalse(text.contains("checkpoint-context-A"))
        XCTAssertFalse(String(decoding: try JSONEncoder().encode(diagnostics), as: UTF8.self).contains("checkpoint-context-A"))
        for index in 1...total { XCTAssertTrue(text.contains("fixture segment \(index)")) }
        try? FileManager.default.removeItem(at: FileManager.default.temporaryDirectory
            .appendingPathComponent("record-to-text").appendingPathComponent(resumed.id.uuidString))
    }

    func testSpeakerLabelsSurviveSegmentsMergeAndLegacyCheckpointResume() async throws {
        let root = try TestSupport.makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let paths = ApplicationPaths(root: root.appendingPathComponent("Support"))
        try paths.createDirectories()
        let runtime = RuntimeEnvironment.candidate(paths: paths,
            settings: AppSettings.defaultValue(developerMode: true), bundledHelperURL: nil)
        let source = root.appendingPathComponent("voices.wav")
        try await makeSineAudioFixture(durationSeconds: 4, destinationURL: source, ffmpegURL: runtime.ffmpeg)
        let first = "講者 1：我是負責這個專案的人員。\n王小明：早安。\n陳小明：你好。"
        let second = "講者 1：我叫陳大文。\n小明：我補充一下。"
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [MockAdaptiveCloudURLProtocol.self]
        let session = URLSession(configuration: configuration)
        defer { session.invalidateAndCancel(); MockAdaptiveCloudURLProtocol.handler = nil }
        let backend = GoogleAIStudioBackend(networkEnvironment: RecoveryClock().environment(), urlSession: session,
            configuration: .init(apiKey: "mock", modelID: "gemini-3.7-flash"))
        let engine = TranscriptionEngine(runtime: runtime, paths: paths, googleAIStudioBackend: backend,
            maximumASRSegmentDuration: 2, silenceDetectionService: CloudSilenceDetectorSpy())
        let snapshot = JobSnapshot(modelID: "fixture", glossaryID: nil, glossaryName: nil,
            terms: [], prompt: "忠實轉錄", outputLocationMode: .fixedDirectory,
            outputDirectory: root.path, keepRawTranscript: false, backendType: .googleAIStudio,
            googleAIStudioAPIKey: "mock", googleAIStudioModelID: "gemini-3.7-flash",
            silenceAwareCloudSegmentation: false)
        let initial = MockAIStudioTransport(responses: [.success(("STOP", first)),
            .failure(GoogleAIStudioError.requestFailed(statusCode: 400, message: "fixture failure"))])
        MockAdaptiveCloudURLProtocol.handler = { try initial.handle(request: $0) }
        let job = TranscriptionJob(sourcePath: source.path, snapshot: snapshot)
        var recovery: URL?
        do { _ = try await engine.run(job: job) { _ in }; XCTFail("Expected interruption") }
        catch let error as PipelineExecutionError { recovery = error.recoveryDirectory }
        let checkpointDirectory = try XCTUnwrap(recovery)
        let manifestURL = checkpointDirectory.appendingPathComponent(RecoveryScanner.segmentManifestFileName)
        var manifest = try JSONDecoder().decode(AudioSegmentManifest.self, from: Data(contentsOf: manifestURL))
        let savedTranscript = URL(fileURLWithPath: manifest.segments[0].outputPath)
        let originalBytes = try Data(contentsOf: savedTranscript)
        XCTAssertTrue(String(decoding: originalBytes, as: UTF8.self).contains(first))
        manifest.speakerRoster = SpeakerRoster(identities: [SpeakerIdentity(canonicalLabel: "錯誤姓名",
            aliases: ["講者 1", "小明"], firstSeenSegment: 1, confidence: .explicit)])
        try JSONEncoder().encode(manifest).write(to: manifestURL)
        let resumedTransport = MockAIStudioTransport(responses: [.success(("STOP", second))])
        MockAdaptiveCloudURLProtocol.handler = { try resumedTransport.handle(request: $0) }
        var resumed = TranscriptionJob(sourcePath: source.path, snapshot: snapshot,
            resumeFromRecoveryDirectory: checkpointDirectory.path)
        resumed.continuationParentJobID = job.id
        // Keep checkpoint during this verification, as if durable completion is delayed.
        let result = try await engine.run(job: resumed, persistCompletion: { _ in false }) { _ in }
        let text = try String(contentsOf: result.outputURL, encoding: .utf8)
        XCTAssertTrue(text.contains(first), text)
        XCTAssertTrue(text.contains(second))
        XCTAssertFalse(text.contains("錯誤姓名"))
        XCTAssertEqual(resumedTransport.recordedGenerateRequests.count, 1)
        let diagnostics = try XCTUnwrap(result.cloudDiagnostics)
        XCTAssertEqual(diagnostics.segments.count, 2)
        XCTAssertTrue(diagnostics.segments[0].reusedFromCheckpoint)
        XCTAssertFalse(diagnostics.segments[1].reusedFromCheckpoint)
        XCTAssertNotNil(diagnostics.timestampNotice)
        XCTAssertTrue(diagnostics.segments.allSatisfy { $0.timestampReview?.needsReview == true })
        XCTAssertEqual(try Data(contentsOf: savedTranscript), originalBytes)
        let request = try XCTUnwrap(resumedTransport.recordedGenerateRequests.first?.httpBody)
        XCTAssertFalse(String(decoding: request, as: UTF8.self).contains("錯誤姓名"))
        // Timestamp notices must not turn into apparent speaker identities.
        XCTAssertFalse(String(decoding: request, as: UTF8.self).contains("- [時間標記提示"))
        let work = FileManager.default.temporaryDirectory.appendingPathComponent("record-to-text").appendingPathComponent(resumed.id.uuidString)
        try? FileManager.default.removeItem(at: work)
    }

    func testNetworkRetryReusesUploadedFile() async throws {
        let transport = MockAIStudioTransport(responses: [
            .failure(URLError(.networkConnectionLost)),
            .success((finishReason: "STOP", text: "完整逐字稿"))
        ])
        MockAdaptiveCloudURLProtocol.handler = { try transport.handle(request: $0) }
        defer { MockAdaptiveCloudURLProtocol.handler = nil }
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [MockAdaptiveCloudURLProtocol.self]
        let session = URLSession(configuration: config)
        defer { session.invalidateAndCancel() }
        let backend = GoogleAIStudioBackend(networkEnvironment: RecoveryClock().environment(), urlSession: session,
            configuration: .init(apiKey: "mock", modelID: "gemini-3.8-flash"))
        let collector = CloudDiagnosticCollector()
        let recordingContext = "network-retry-context"
        let text = try await CloudDiagnosticContext.$current.withValue(collector) {
            try await backend.transcribeDetailed(audioData: Data("audio".utf8), recordingContext: recordingContext)
        }
        XCTAssertEqual(text.text, "完整逐字稿")
        XCTAssertEqual(transport.recordedGenerateRequests.count, 2)
        XCTAssertEqual(transport.createdFiles.count, 1)
        XCTAssertEqual(transport.deletedFiles.count, 1)
        for request in transport.recordedGenerateRequests {
            let prompt = try contextRequestText(contextRequestBody(request))
            XCTAssertEqual(prompt.components(separatedBy: recordingContext).count, 2)
        }
        let diagnostic = collector.snapshot(start: 0, end: 4, outcome: .completed, preparation: nil, cloud: nil)
        XCTAssertEqual(diagnostic.retryReasons, [.network, .transportReset])
        XCTAssertTrue(diagnostic.stageTimings.contains { $0.stage == .backoff && $0.seconds > 0 })
        XCTAssertTrue(diagnostic.stageTimings.contains { $0.stage == .generation && $0.seconds > 0 })
    }

    func testBudgetStopsNetworkAndServerRetriesBeforeFallback() async throws {
        for failure in [URLError(.networkConnectionLost) as Error, GoogleAIStudioError.requestFailed(statusCode: 503, message: "busy")] {
            let transport = MockAIStudioTransport(responses: [.failure(failure)])
            MockAdaptiveCloudURLProtocol.handler = { try transport.handle(request: $0) }
            let config = URLSessionConfiguration.ephemeral
            config.protocolClasses = [MockAdaptiveCloudURLProtocol.self]
            let session = URLSession(configuration: config)
            let backend = GoogleAIStudioBackend(urlSession: session, configuration: .init(apiKey: "mock", modelID: "gemini-3.8-flash"))
            let budget = CloudSegmentBudget(limit: .milliseconds(400))
            do {
                _ = try await CloudBudgetContext.$current.withValue(budget) {
                    try await backend.transcribe(audioData: Data("audio".utf8))
                }
                XCTFail("Retry exceeded budget")
            } catch let error as CloudSegmentDeadlineExceeded {
                XCTAssertEqual(error.stage, "backoff")
                XCTAssertEqual(transport.recordedGenerateRequests.count, 1)
                XCTAssertEqual(transport.createdFiles.count, 1)
            } catch let error as CloudNetworkRecoveryExhausted {
                XCTAssertEqual(error.recovery.stopReason, .rootDeadline)
                XCTAssertEqual(transport.recordedGenerateRequests.count, 1)
            }
            try await Task.sleep(for: .milliseconds(30))
            session.invalidateAndCancel()
        }
        MockAdaptiveCloudURLProtocol.handler = nil
    }

    func testFilesPollingUsesRootDeadline() async throws {
        let transport = MockAIStudioTransport(responses: [])
        MockAdaptiveCloudURLProtocol.handler = { request in
            let (response, data) = try transport.handle(request: request)
            let body = String(decoding: data, as: UTF8.self).replacingOccurrences(of: "ACTIVE", with: "PROCESSING")
            return (response, Data(body.utf8))
        }
        defer { MockAdaptiveCloudURLProtocol.handler = nil }
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [MockAdaptiveCloudURLProtocol.self]
        let session = URLSession(configuration: config)
        defer { session.invalidateAndCancel() }
        let backend = GoogleAIStudioBackend(urlSession: session, configuration: .init(apiKey: "mock"))
        do {
            _ = try await CloudBudgetContext.$current.withValue(CloudSegmentBudget(limit: .milliseconds(100))) {
                try await backend.transcribe(audioData: Data("audio".utf8))
            }
            XCTFail("Polling exceeded root deadline")
        } catch let error as CloudSegmentDeadlineExceeded {
            XCTAssertEqual(error.stage, "poll")
            XCTAssertEqual(transport.recordedGenerateRequests.count, 0)
        }
        try await Task.sleep(for: .milliseconds(30))
    }

    func testPreviouslyBlockedFiveAndSevenMinuteSegmentsCanSplit() {
        XCTAssertEqual(CloudAdaptiveSegmentPlanner.splitBoundary(duration: 300, splitDepth: 2), 150)
        XCTAssertEqual(CloudAdaptiveSegmentPlanner.splitBoundary(duration: 430, splitDepth: 1), 215)
    }

    func testSplitBoundaryPrefersNearestEligibleSilence() throws {
        let boundary = try XCTUnwrap(
            CloudAdaptiveSegmentPlanner.splitBoundary(
                duration: 1_200,
                splitDepth: 0,
                silences: [
                    DetectedSilence(startSeconds: 480, endSeconds: 481),
                    DetectedSilence(startSeconds: 618, endSeconds: 620),
                    DetectedSilence(startSeconds: 900, endSeconds: 901)
                ]
            )
        )
        XCTAssertEqual(boundary, 619, accuracy: 0.001)
    }

    func testSplitBoundaryStopsAtMaximumDepthAndMinimumDuration() {
        XCTAssertNil(
            CloudAdaptiveSegmentPlanner.splitBoundary(
                duration: 1_200,
                splitDepth:
                    CloudAdaptiveSegmentPlanner.productionMaximumSplitDepth
            )
        )
        XCTAssertNil(
            CloudAdaptiveSegmentPlanner.splitBoundary(
                duration:
                    CloudAdaptiveSegmentPlanner.productionMinimumChildDuration
                        * 2 - 1,
                splitDepth: 0
            )
        )
    }

    func testManifestSplitRenumbersContiguousChildren() throws {
        let directory = URL(fileURLWithPath: "/tmp/adaptive")
        let original = AudioSegmentRecord(
            segmentIndex: 1,
            segmentCount: 2,
            startSeconds: 0,
            endSeconds: 1_200,
            audioPath: "/tmp/adaptive/segment-0001.mp3",
            outputPath: "/tmp/adaptive/segment-0001.txt"
        )
        let trailing = AudioSegmentRecord(
            segmentIndex: 2,
            segmentCount: 2,
            startSeconds: 1_200,
            endSeconds: 1_800,
            audioPath: "/tmp/adaptive/segment-0002.mp3",
            outputPath: "/tmp/adaptive/segment-0002.txt"
        )
        let children = try XCTUnwrap(
            TranscriptionEngine.adaptiveCloudChildRecords(
                for: original,
                boundaryOffset: 600,
                segmentsDirectory: directory
            )
        )
        var manifest = AudioSegmentManifest(
            schemaVersion: 3,
            jobID: UUID(),
            sourceDurationSeconds: 1_800,
            maximumSegmentDurationSeconds: 1_200,
            expectedSegmentCount: 2,
            segments: [original, trailing]
        )
        try manifest.replaceSegment(segmentIndex: 1, with: children)

        XCTAssertEqual(manifest.expectedSegmentCount, 3)
        XCTAssertEqual(manifest.segments.map(\.segmentIndex), [1, 2, 3])
        XCTAssertTrue(manifest.segments.allSatisfy { $0.segmentCount == 3 })
        XCTAssertEqual(manifest.segments.map(\.startSeconds), [0, 600, 1_200])
        XCTAssertEqual(manifest.segments.map(\.endSeconds), [600, 1_200, 1_800])
        XCTAssertEqual(manifest.segments[0].splitDepth, 1)
        XCTAssertEqual(manifest.segments[1].splitDepth, 1)
        XCTAssertNotEqual(
            manifest.segments[0].outputPath,
            manifest.segments[1].outputPath
        )
    }

    func testAdaptiveSegmentationSucceedsAfterMaxTokensTruncation() async throws {
        try await assertAdaptiveRecovery(parentTruncatedText: "這段截斷文字不得進入正式稿")
    }

    func testArgonAdaptiveSplitUsesSnapshotModelAndSharedThirtyMinuteBudget() async throws {
        try await assertAdaptiveRecovery(parentTruncatedText: "截斷稿", modelID: "gemini-4-argon")
    }

    func testAdaptiveSegmentationRecoversFromEmptyMaxTokens() async throws {
        try await assertAdaptiveRecovery(parentTruncatedText: "")
    }

    func testRightChildDeadlinePreservesLeftAndRejectsLateResponse() async throws {
        try await assertAdaptiveRecovery(parentTruncatedText: "截斷", expireRight: true)
    }

    func testCompletionReceiptPrecedesWorkspaceCleanup() async throws {
        try await assertAdaptiveRecovery(parentTruncatedText: "截斷", completionDurable: false)
    }

    func testTimestampRepairUsesActualChildBoundsWithoutExtraCloudRequests() async throws {
        try await assertAdaptiveRecovery(parentTruncatedText: "截斷", timestampAnomalies: true)
    }

    private func assertAdaptiveRecovery(parentTruncatedText: String, expireRight: Bool = false, completionDurable: Bool = true, timestampAnomalies: Bool = false, modelID: String = "gemini-3.7-flash") async throws {
        let root = try TestSupport.makeTemporaryDirectory()
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }

        let paths = ApplicationPaths(root: root.appendingPathComponent("Support"))
        let outputDirectory = root.appendingPathComponent("Output", isDirectory: true)
        try FileManager.default.createDirectory(at: outputDirectory, withIntermediateDirectories: true)

        let candidate = RuntimeEnvironment.candidate(
            paths: paths,
            settings: AppSettings.defaultValue(developerMode: true),
            bundledHelperURL: nil
        )
        guard FileManager.default.isExecutableFile(atPath: candidate.ffmpeg.path),
              FileManager.default.isExecutableFile(atPath: candidate.ffprobe.path),
              FileManager.default.isExecutableFile(atPath: candidate.opencc.path)
        else {
            return XCTFail("Required audio tools (ffmpeg/ffprobe/opencc) are not available")
        }

        let sourceURL = root.appendingPathComponent("test_audio.wav")
        try await makeSineAudioFixture(
            durationSeconds: 4.0,
            destinationURL: sourceURL,
            ffmpegURL: candidate.ffmpeg
        )

        let leftChildText = timestampAnomalies ? "講者 1：左子段完整稿。" : "[00:00 - 00:02]\n講者 1：左子段完整稿。"
        let rightChildText = timestampAnomalies ? "[00:02 - 05:02]\n講者 1：右子段完整稿。" : "[00:02 - 00:04]\n講者 1：右子段完整稿。"

        let transport = MockAIStudioTransport(responses: [
            .success((finishReason: "MAX_TOKENS", text: parentTruncatedText)),
            .success((finishReason: "STOP", text: leftChildText)),
            .success((finishReason: "STOP", text: rightChildText))
        ])
        MockAdaptiveCloudURLProtocol.handler = { request in
            if expireRight, request.url?.absoluteString.contains(":generateContent") == true,
               transport.recordedGenerateRequests.count == 2 {
                Thread.sleep(forTimeInterval: 1.5)
            }
            return try transport.handle(request: request)
        }
        addTeardownBlock {
            MockAdaptiveCloudURLProtocol.handler = nil
        }

        let sessionConfig = URLSessionConfiguration.ephemeral
        sessionConfig.protocolClasses = [MockAdaptiveCloudURLProtocol.self]
        let session = URLSession(configuration: sessionConfig)
        let backend = GoogleAIStudioBackend(
            urlSession: session,
            configuration: .init(
                apiKey: "mock-key",
                modelID: modelID
            )
        )
        let silenceDetector = CloudSilenceDetectorSpy()

        let engine = TranscriptionEngine(
            runtime: candidate,
            paths: paths,
            googleAIStudioBackend: backend,
            cloudAdaptiveMinimumChildDuration: 1.0,
            silenceDetectionService: silenceDetector,
            cloudSegmentBudgetLimit: expireRight ? .seconds(1) : nil
        )

        let snapshot = JobSnapshot(
            modelID: modelID,
            glossaryID: nil,
            glossaryName: nil,
            terms: [],
            prompt: "忠實轉錄",
            cloudRecordingContext: "adaptive-context-A",
            outputLocationMode: .fixedDirectory,
            outputDirectory: outputDirectory.path,
            keepRawTranscript: false,
            backendType: .googleAIStudio,
            googleAIStudioAPIKey: "mock-key",
            googleAIStudioModelID: modelID
        )
        let job = TranscriptionJob(
            id: UUID(),
            sourcePath: sourceURL.path,
            snapshot: snapshot
        )

        var observedUpdates: [PipelineUpdate] = []
        if expireRight {
            do {
                _ = try await engine.run(job: job) { _ in }
                XCTFail("Deadline accepted late right child")
            } catch let error as PipelineExecutionError {
                let deadline = try XCTUnwrap(error.underlying as? CloudSegmentDeadlineExceeded)
                XCTAssertEqual(deadline.stage, "generation")
                let recovery = try XCTUnwrap(error.recoveryDirectory)
                let data = try Data(contentsOf: recovery.appendingPathComponent(RecoveryScanner.segmentManifestFileName))
                let manifest = try JSONDecoder().decode(AudioSegmentManifest.self, from: data)
                XCTAssertEqual(manifest.segments.count, 2)
                XCTAssertEqual(manifest.segments[0].status, .completed)
                XCTAssertEqual(manifest.segments[1].status, .failed)
                XCTAssertEqual(manifest.segments[1].deadlineReason, "generation")
                XCTAssertEqual(manifest.segments[0].diagnostic?.outcome, .completed)
                XCTAssertEqual(manifest.segments[1].diagnostic?.outcome, .deadlineExceeded)
                XCTAssertEqual(manifest.discardedDiagnostics?.count, 1)
                XCTAssertNotNil(manifest.failureHistory)
                XCTAssertEqual(manifest.segments[0].rootSegmentID, manifest.segments[1].rootSegmentID)
                XCTAssertEqual(manifest.segments[0].rootSegmentID, deadline.rootSegmentID)
                XCTAssertTrue(try String(contentsOfFile: manifest.segments[0].outputPath).contains("左子段完整稿"))
                try await Task.sleep(for: .seconds(1.6))
                XCTAssertEqual(try Data(contentsOf: recovery.appendingPathComponent(RecoveryScanner.segmentManifestFileName)), data)
                XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: outputDirectory.path).count, 0)
            }
            return
        }
        let result = try await engine.run(job: job, persistCompletion: { result in
            let directory = FileManager.default.temporaryDirectory.appendingPathComponent("record-to-text").appendingPathComponent(job.id.uuidString)
            XCTAssertTrue(FileManager.default.fileExists(atPath: directory.path))
            XCTAssertTrue(FileManager.default.fileExists(atPath: result.outputURL.path))
            return completionDurable
        }) { update in
            observedUpdates.append(update)
        }

        // 1. Assert cloud requests sequence: Parent -> Left Child -> Right Child
        XCTAssertEqual(transport.recordedGenerateRequests.count, 3)
        for request in transport.recordedGenerateRequests {
            let body = try XCTUnwrap(request.httpBody)
            let json = try XCTUnwrap(JSONSerialization.jsonObject(with: body) as? [String: Any])
            let config = try XCTUnwrap(json["generationConfig"] as? [String: Any])
            XCTAssertEqual(config["maxOutputTokens"] as? Int, modelID == "gemini-4-argon" ? 32_768 : 65_536)
            XCTAssertTrue(request.url!.path.contains(modelID))
            XCTAssertEqual(try contextRequestText(json).components(separatedBy: "adaptive-context-A").count, 2)
        }
        XCTAssertEqual(transport.createdFiles.count, 3)
        // The pipeline schedules deletion off the critical path. Check the
        // identities too, so three deletes of the wrong files cannot pass.
        try await TestSupport.eventually { transport.deletedFiles.count >= 3 }
        XCTAssertEqual(transport.deletedFiles.sorted(), transport.createdFiles.sorted())

        let budgetLogs = observedUpdates.compactMap { update -> String? in
            if case let .log(_, message) = update, message.contains("budget created") { return message }
            return nil
        }
        XCTAssertEqual(budgetLogs.count, 1, "Adaptive children must share the root budget")
        XCTAssertTrue(budgetLogs.first?.contains(modelID == "gemini-4-argon" ? "limit=1800" : "limit=900") == true)

        // 2. Assert warning was emitted for MAX_TOKENS adaptive split
        let splitWarnings = observedUpdates.compactMap { update -> String? in
            if case let .warning(code, message) = update, code == "cloud_segment_split_max_tokens" {
                return message
            }
            return nil
        }
        XCTAssertEqual(splitWarnings.count, 1)
        let warningMsg = try XCTUnwrap(splitWarnings.first)
        XCTAssertTrue(warningMsg.contains("第 1 段達輸出上限"))
        XCTAssertTrue(warningMsg.contains("已捨棄截斷稿並在 2.0 秒處切成兩段重試；目前共 2 段"))

        // 3. Assert result properties
        XCTAssertFalse(result.containsSkippedAudio)
        XCTAssertTrue(FileManager.default.fileExists(atPath: result.outputURL.path))
        let diagnostics = try XCTUnwrap(result.cloudDiagnostics)
        XCTAssertEqual(diagnostics.segments.map(\.outcome), [.split, .completed, .completed])
        XCTAssertTrue(diagnostics.segments.allSatisfy { ($0.cloudSeconds ?? 0) > 0 })
        XCTAssertTrue(diagnostics.segments.allSatisfy { ($0.preparationSeconds ?? 0) > 0 })
        if timestampAnomalies {
            XCTAssertEqual(diagnostics.segments[1].timestampReview?.disposition, .segmentRangeOnly)
            XCTAssertEqual(diagnostics.segments[2].timestampReview?.disposition, .boundsCorrected)
            XCTAssertNotNil(diagnostics.timestampNotice)
        } else {
            XCTAssertNil(diagnostics.timestampNotice)
        }

        // 4. Assert final transcript content
        let finalContent = try String(contentsOf: result.outputURL, encoding: .utf8)
        XCTAssertTrue(finalContent.contains("左子段完整稿"))
        XCTAssertTrue(finalContent.contains("右子段完整稿"))
        if timestampAnomalies {
            XCTAssertTrue(finalContent.contains(TranscriptTimestampValidator.reviewNotice))
            XCTAssertTrue(finalContent.contains("[00:02 - 00:04]"))
            XCTAssertFalse(finalContent.contains("05:02"))
            let lastBody = try XCTUnwrap(transport.recordedGenerateRequests.last?.httpBody)
            XCTAssertTrue(String(decoding: lastBody, as: UTF8.self).contains("[00:02 - 00:04]"))
        }
        if !parentTruncatedText.isEmpty {
            XCTAssertFalse(finalContent.contains(parentTruncatedText), "Parent truncated text must NOT enter final transcript")
        }
        XCTAssertFalse(finalContent.contains("adaptive-context-A"))
        XCTAssertFalse(String(describing: observedUpdates).contains("adaptive-context-A"))
        XCTAssertFalse(finalContent.contains("未完成"), "No incomplete draft markers in final transcript")
        XCTAssertFalse(finalContent.contains("跳過"), "No skipped audio markers in final transcript")
        XCTAssertEqual(
            silenceDetector.calls.count,
            1,
            "A successful parent scan should be reused by both adaptive children"
        )

        // 5. Assert working directory was cleaned up and temp recovery is clean
        let workingDirectory = FileManager.default.temporaryDirectory
            .appendingPathComponent("record-to-text")
            .appendingPathComponent(job.id.uuidString)
        XCTAssertEqual(FileManager.default.fileExists(atPath: workingDirectory.path), !completionDurable)
        if !completionDurable { try FileManager.default.removeItem(at: workingDirectory) }

        let recoveryJobDirectory = paths.tempRecovery.appendingPathComponent(job.id.uuidString)
        XCTAssertEqual(FileManager.default.fileExists(atPath: recoveryJobDirectory.path), !completionDurable,
                       "Keep paid progress until the publication receipt is durable")
    }

    func testAdaptiveSegmentationChildFailureFailsClosedWithoutFinalTranscript() async throws {
        let root = try TestSupport.makeTemporaryDirectory()
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }

        let paths = ApplicationPaths(root: root.appendingPathComponent("Support"))
        let outputDirectory = root.appendingPathComponent("Output", isDirectory: true)
        try FileManager.default.createDirectory(at: outputDirectory, withIntermediateDirectories: true)

        let candidate = RuntimeEnvironment.candidate(
            paths: paths,
            settings: AppSettings.defaultValue(developerMode: true),
            bundledHelperURL: nil
        )
        guard FileManager.default.isExecutableFile(atPath: candidate.ffmpeg.path),
              FileManager.default.isExecutableFile(atPath: candidate.ffprobe.path),
              FileManager.default.isExecutableFile(atPath: candidate.opencc.path)
        else {
            return XCTFail("Required audio tools (ffmpeg/ffprobe/opencc) are not available")
        }

        let sourceURL = root.appendingPathComponent("test_fail_audio.wav")
        try await makeSineAudioFixture(
            durationSeconds: 4.0,
            destinationURL: sourceURL,
            ffmpegURL: candidate.ffmpeg
        )

        let parentTruncatedText = "這段截斷文字不得進入正式稿"
        let leftChildText = "[00:00 - 00:02]\n講者 1：左子段完整稿。"
        let childError = GoogleAIStudioError.requestFailed(statusCode: 400, message: "Invalid argument")

        let transport = MockAIStudioTransport(responses: [
            .success((finishReason: "MAX_TOKENS", text: parentTruncatedText)),
            .success((finishReason: "STOP", text: leftChildText)),
            .failure(childError)
        ])
        MockAdaptiveCloudURLProtocol.handler = { request in
            try transport.handle(request: request)
        }
        addTeardownBlock {
            MockAdaptiveCloudURLProtocol.handler = nil
        }

        let sessionConfig = URLSessionConfiguration.ephemeral
        sessionConfig.protocolClasses = [MockAdaptiveCloudURLProtocol.self]
        let session = URLSession(configuration: sessionConfig)
        let backend = GoogleAIStudioBackend(
            urlSession: session,
            configuration: .init(
                apiKey: "mock-key",
                modelID: "gemini-3.7-flash"
            )
        )

        let engine = TranscriptionEngine(
            runtime: candidate,
            paths: paths,
            googleAIStudioBackend: backend,
            cloudAdaptiveMinimumChildDuration: 1.0
        )

        let snapshot = JobSnapshot(
            modelID: "gemini-3.7-flash",
            glossaryID: nil,
            glossaryName: nil,
            terms: [],
            prompt: "忠實轉錄",
            outputLocationMode: .fixedDirectory,
            outputDirectory: outputDirectory.path,
            keepRawTranscript: false,
            backendType: .googleAIStudio,
            googleAIStudioAPIKey: "mock-key",
            googleAIStudioModelID: "gemini-3.7-flash"
        )
        let job = TranscriptionJob(
            id: UUID(),
            sourcePath: sourceURL.path,
            snapshot: snapshot
        )

        do {
            _ = try await engine.run(job: job) { _ in }
            XCTFail("Expected run to throw PipelineExecutionError when right child fails")
        } catch let pipelineError as PipelineExecutionError {
            XCTAssertEqual(pipelineError.stage, .transcribing)
            let recoveryDir = try XCTUnwrap(pipelineError.recoveryDirectory)
            XCTAssertTrue(FileManager.default.fileExists(atPath: recoveryDir.path))

            // 1. Assert NO formal output was created in outputDirectory
            let outputFiles = try FileManager.default.contentsOfDirectory(atPath: outputDirectory.path)
            XCTAssertTrue(outputFiles.isEmpty, "No output files should exist in outputDirectory upon failure")

            // 2. Assert recovery manifest structure
            let manifestURL = recoveryDir.appendingPathComponent("segment-manifest.json")
            XCTAssertTrue(FileManager.default.fileExists(atPath: manifestURL.path))
            let manifestData = try Data(contentsOf: manifestURL)
            let manifest = try JSONDecoder().decode(AudioSegmentManifest.self, from: manifestData)

            XCTAssertEqual(manifest.expectedSegmentCount, 2)
            XCTAssertEqual(manifest.segments.count, 2)
            XCTAssertEqual(manifest.segments[0].segmentIndex, 1)
            XCTAssertEqual(manifest.segments[0].status, .completed)
            XCTAssertEqual(manifest.segments[0].completedEventCount, 1)
            XCTAssertEqual(manifest.segments[0].splitDepth, 1)

            XCTAssertEqual(manifest.segments[1].segmentIndex, 2)
            XCTAssertEqual(manifest.segments[1].status, .failed)
            XCTAssertEqual(manifest.segments[1].completedEventCount, 0)
            XCTAssertEqual(manifest.segments[1].splitDepth, 1)
            XCTAssertTrue(manifest.segments[1].failureMessage?.contains("400") == true)
            XCTAssertFalse(manifest.segments[1].failureMessage?.contains("Invalid argument") == true)
            XCTAssertEqual(manifest.segments[1].diagnostic?.failure?.stage, .generation)
            XCTAssertEqual(manifest.segments[1].diagnostic?.failure?.httpStatus, 400)
            XCTAssertNil(manifest.segments[1].diagnostic?.attempts?.last(where: { $0.stage == .poll })?.errorCategory)
            XCTAssertEqual(manifest.failureHistory?.events.count, 2, "One parent MAX_TOKENS event plus one child HTTP 400 event")
            XCTAssertEqual(manifest.failureHistory?.events.last?.failure.stage, .generation)
            XCTAssertEqual(manifest.failureHistory?.events.last?.httpStatus, 400)

            // 3. Assert partial transcript in recovery contains completed child and NOT parent truncated text
            let partialTranscriptURL = recoveryDir.appendingPathComponent("partial-transcript.txt")
            XCTAssertTrue(FileManager.default.fileExists(atPath: partialTranscriptURL.path))
            let partialContent = try String(contentsOf: partialTranscriptURL, encoding: .utf8)
            XCTAssertTrue(partialContent.contains("未完成逐字稿"))
            XCTAssertTrue(partialContent.contains("左子段完整稿"))
            XCTAssertFalse(partialContent.contains(parentTruncatedText), "Parent truncated text must NOT be in recovery transcript")

            // 4. Assert recovery metadata
            let recoveryJSONURL = recoveryDir.appendingPathComponent("recovery.json")
            XCTAssertTrue(FileManager.default.fileExists(atPath: recoveryJSONURL.path))
            let recoveryData = try Data(contentsOf: recoveryJSONURL)
            let recoveryJSON = try XCTUnwrap(JSONSerialization.jsonObject(with: recoveryData) as? [String: Any])
            XCTAssertEqual(recoveryJSON["failureStage"] as? String, "transcribing")
            XCTAssertEqual(recoveryJSON["backendType"] as? String, "googleAIStudio")
        }
    }

    func testAdaptiveSegmentationExceedingMaxSplitDepthFailsClosed() async throws {
        let root = try TestSupport.makeTemporaryDirectory()
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }

        let paths = ApplicationPaths(root: root.appendingPathComponent("Support"))
        let outputDirectory = root.appendingPathComponent("Output", isDirectory: true)
        try FileManager.default.createDirectory(at: outputDirectory, withIntermediateDirectories: true)

        let candidate = RuntimeEnvironment.candidate(
            paths: paths,
            settings: AppSettings.defaultValue(developerMode: true),
            bundledHelperURL: nil
        )
        guard FileManager.default.isExecutableFile(atPath: candidate.ffmpeg.path),
              FileManager.default.isExecutableFile(atPath: candidate.ffprobe.path),
              FileManager.default.isExecutableFile(atPath: candidate.opencc.path)
        else {
            return XCTFail("Required audio tools (ffmpeg/ffprobe/opencc) are not available")
        }

        let sourceURL = root.appendingPathComponent("test_depth_audio.wav")
        try await makeSineAudioFixture(
            durationSeconds: 4.0,
            destinationURL: sourceURL,
            ffmpegURL: candidate.ffmpeg
        )

        // Repeated truncation must stop at the production depth limit.
        let transport = MockAIStudioTransport(responses: [
            .success((finishReason: "MAX_TOKENS", text: "截斷文字 0")),
            .success((finishReason: "MAX_TOKENS", text: "截斷文字 1")),
            .success((finishReason: "MAX_TOKENS", text: "截斷文字 2")),
            .success((finishReason: "MAX_TOKENS", text: "截斷文字 3")),
            .success((finishReason: "MAX_TOKENS", text: "截斷文字 4"))
        ])
        MockAdaptiveCloudURLProtocol.handler = { request in
            try transport.handle(request: request)
        }
        addTeardownBlock {
            MockAdaptiveCloudURLProtocol.handler = nil
        }

        let sessionConfig = URLSessionConfiguration.ephemeral
        sessionConfig.protocolClasses = [MockAdaptiveCloudURLProtocol.self]
        let session = URLSession(configuration: sessionConfig)
        let backend = GoogleAIStudioBackend(
            urlSession: session,
            configuration: .init(
                apiKey: "mock-key",
                modelID: "gemini-3.7-flash"
            )
        )

        let engine = TranscriptionEngine(
            runtime: candidate,
            paths: paths,
            googleAIStudioBackend: backend,
            cloudAdaptiveMinimumChildDuration: 0.1
        )

        let snapshot = JobSnapshot(
            modelID: "gemini-3.7-flash",
            glossaryID: nil,
            glossaryName: nil,
            terms: [],
            prompt: "忠實轉錄",
            outputLocationMode: .fixedDirectory,
            outputDirectory: outputDirectory.path,
            keepRawTranscript: false,
            backendType: .googleAIStudio,
            googleAIStudioAPIKey: "mock-key",
            googleAIStudioModelID: "gemini-3.7-flash"
        )
        let job = TranscriptionJob(
            id: UUID(),
            sourcePath: sourceURL.path,
            snapshot: snapshot
        )

        do {
            _ = try await engine.run(job: job) { _ in }
            XCTFail("Expected run to throw when maximum split depth is exceeded with MAX_TOKENS")
        } catch let pipelineError as PipelineExecutionError {
            XCTAssertEqual(pipelineError.stage, .transcribing)
            XCTAssertTrue((pipelineError.underlying as? CloudSegmentExecutionError)?.underlying is CloudOutputTruncatedError)

            // Assert NO formal output created
            let outputFiles = try FileManager.default.contentsOfDirectory(atPath: outputDirectory.path)
            XCTAssertTrue(outputFiles.isEmpty)

            // Assert recovery data exists
            let recoveryDir = try XCTUnwrap(pipelineError.recoveryDirectory)
            XCTAssertTrue(FileManager.default.fileExists(atPath: recoveryDir.path))

            let manifestURL = recoveryDir.appendingPathComponent("segment-manifest.json")
            XCTAssertTrue(FileManager.default.fileExists(atPath: manifestURL.path))
            let manifest = try JSONDecoder().decode(
                AudioSegmentManifest.self,
                from: Data(contentsOf: manifestURL)
            )
            // Grandchild A1 (segment 1) failed
            XCTAssertEqual(manifest.segments[0].status, .failed)
            XCTAssertEqual(manifest.segments[0].splitDepth, 4)
            XCTAssertEqual(transport.recordedGenerateRequests.count, 5)
            XCTAssertTrue(manifest.segments[0].failureMessage?.contains("已停止自動重試") == true)
            XCTAssertFalse(manifest.segments[0].failureMessage?.contains("將切小") == true)
        }
    }

    func testDisabledSilenceAwareDoesNotCallDetectorForInitialOrAdaptiveSplit() async throws {
        let root = try TestSupport.makeTemporaryDirectory()
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        let paths = ApplicationPaths(root: root.appendingPathComponent("Support"))
        let outputDirectory = root.appendingPathComponent("Output", isDirectory: true)
        try FileManager.default.createDirectory(at: outputDirectory, withIntermediateDirectories: true)

        let candidate = RuntimeEnvironment.candidate(
            paths: paths,
            settings: AppSettings.defaultValue(developerMode: true),
            bundledHelperURL: nil
        )
        guard FileManager.default.isExecutableFile(atPath: candidate.ffmpeg.path),
              FileManager.default.isExecutableFile(atPath: candidate.ffprobe.path),
              FileManager.default.isExecutableFile(atPath: candidate.opencc.path)
        else {
            return XCTFail("Required audio tools (ffmpeg/ffprobe/opencc) are not available")
        }

        let sourceURL = root.appendingPathComponent("disabled-silence.wav")
        try await makeSineAudioFixture(
            durationSeconds: 4.0,
            destinationURL: sourceURL,
            ffmpegURL: candidate.ffmpeg
        )

        let transport = MockAIStudioTransport(responses: [
            .success((finishReason: "MAX_TOKENS", text: "截斷")),
            .success((finishReason: "STOP", text: "[00:00 - 00:01]\n講者 1：左。")),
            .success((finishReason: "STOP", text: "[00:01 - 00:02]\n講者 1：右。")),
            .success((finishReason: "STOP", text: "[00:02 - 00:04]\n講者 1：第二段。"))
        ])
        MockAdaptiveCloudURLProtocol.handler = { request in
            try transport.handle(request: request)
        }
        addTeardownBlock { MockAdaptiveCloudURLProtocol.handler = nil }

        let sessionConfig = URLSessionConfiguration.ephemeral
        sessionConfig.protocolClasses = [MockAdaptiveCloudURLProtocol.self]
        let session = URLSession(configuration: sessionConfig)
        let backend = GoogleAIStudioBackend(
            urlSession: session,
            configuration: .init(apiKey: "mock-key", modelID: "gemini-3.7-flash")
        )
        let silenceDetector = CloudSilenceDetectorSpy(
            result: [DetectedSilence(startSeconds: 1, endSeconds: 1.4)]
        )
        let engine = TranscriptionEngine(
            runtime: candidate,
            paths: paths,
            googleAIStudioBackend: backend,
            maximumASRSegmentDuration: 2.0,
            cloudAdaptiveMinimumChildDuration: 1.0,
            silenceDetectionService: silenceDetector
        )
        let snapshot = JobSnapshot(
            modelID: "gemini-3.7-flash",
            glossaryID: nil,
            glossaryName: nil,
            terms: [],
            prompt: "忠實轉錄",
            outputLocationMode: .fixedDirectory,
            outputDirectory: outputDirectory.path,
            keepRawTranscript: false,
            backendType: .googleAIStudio,
            googleAIStudioAPIKey: "mock-key",
            googleAIStudioModelID: "gemini-3.7-flash",
            silenceAwareCloudSegmentation: false
        )
        let job = TranscriptionJob(
            id: UUID(),
            sourcePath: sourceURL.path,
            snapshot: snapshot
        )

        _ = try await engine.run(job: job) { _ in }

        XCTAssertEqual(silenceDetector.calls.count, 0)
        XCTAssertEqual(transport.recordedGenerateRequests.count, 4)
    }

    func testInitialSilenceScanIsReusedByAdaptiveChildren() async throws {
        let root = try TestSupport.makeTemporaryDirectory()
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        let paths = ApplicationPaths(root: root.appendingPathComponent("Support"))
        let outputDirectory = root.appendingPathComponent("Output", isDirectory: true)
        try FileManager.default.createDirectory(at: outputDirectory, withIntermediateDirectories: true)

        let candidate = RuntimeEnvironment.candidate(
            paths: paths,
            settings: AppSettings.defaultValue(developerMode: true),
            bundledHelperURL: nil
        )
        guard FileManager.default.isExecutableFile(atPath: candidate.ffmpeg.path),
              FileManager.default.isExecutableFile(atPath: candidate.ffprobe.path),
              FileManager.default.isExecutableFile(atPath: candidate.opencc.path)
        else {
            return XCTFail("Required audio tools (ffmpeg/ffprobe/opencc) are not available")
        }

        let sourceURL = root.appendingPathComponent("reuse-silence.wav")
        try await makeSineAudioFixture(
            durationSeconds: 4.0,
            destinationURL: sourceURL,
            ffmpegURL: candidate.ffmpeg
        )

        let transport = MockAIStudioTransport(responses: [
            .success((finishReason: "MAX_TOKENS", text: "截斷")),
            .success((finishReason: "STOP", text: "[00:00 - 00:01]\n講者 1：左。")),
            .success((finishReason: "STOP", text: "[00:01 - 00:02]\n講者 1：右。")),
            .success((finishReason: "STOP", text: "[00:02 - 00:04]\n講者 1：第二段。"))
        ])
        MockAdaptiveCloudURLProtocol.handler = { request in
            try transport.handle(request: request)
        }
        addTeardownBlock { MockAdaptiveCloudURLProtocol.handler = nil }

        let sessionConfig = URLSessionConfiguration.ephemeral
        sessionConfig.protocolClasses = [MockAdaptiveCloudURLProtocol.self]
        let session = URLSession(configuration: sessionConfig)
        let backend = GoogleAIStudioBackend(
            urlSession: session,
            configuration: .init(apiKey: "mock-key", modelID: "gemini-3.7-flash")
        )
        let silenceDetector = CloudSilenceDetectorSpy()
        let engine = TranscriptionEngine(
            runtime: candidate,
            paths: paths,
            googleAIStudioBackend: backend,
            maximumASRSegmentDuration: 2.0,
            cloudAdaptiveMinimumChildDuration: 1.0,
            silenceDetectionService: silenceDetector
        )
        let snapshot = JobSnapshot(
            modelID: "gemini-3.7-flash",
            glossaryID: nil,
            glossaryName: nil,
            terms: [],
            prompt: "忠實轉錄",
            outputLocationMode: .fixedDirectory,
            outputDirectory: outputDirectory.path,
            keepRawTranscript: false,
            backendType: .googleAIStudio,
            googleAIStudioAPIKey: "mock-key",
            googleAIStudioModelID: "gemini-3.7-flash"
        )
        let job = TranscriptionJob(
            id: UUID(),
            sourcePath: sourceURL.path,
            snapshot: snapshot
        )

        _ = try await engine.run(job: job) { _ in }

        XCTAssertEqual(silenceDetector.calls.count, 1)
        let initialScan = try XCTUnwrap(silenceDetector.calls.first)
        XCTAssertEqual(initialScan.start, 0, accuracy: 0.001)
        XCTAssertEqual(initialScan.duration, 4, accuracy: 0.001)
        XCTAssertEqual(transport.recordedGenerateRequests.count, 4)
    }

    private func makeSineAudioFixture(
        durationSeconds: Double,
        destinationURL: URL,
        ffmpegURL: URL
    ) async throws {
        let runner = ProcessRunner()
        _ = try await runner.run(
            executableURL: ffmpegURL,
            arguments: [
                "-hide_banner", "-loglevel", "error", "-y",
                "-f", "lavfi",
                "-i", "sine=frequency=440:sample_rate=16000",
                "-t", String(format: "%.3f", durationSeconds),
                "-c:a", "pcm_s16le",
                destinationURL.path
            ]
        )
    }
}

extension CloudAdaptiveSegmentationTests {
    func testRecordingContextUsesOneBlockAcrossFilesAndInlineIncludingEmptyBaseline() async throws {
        for files in [false, true] {
            let transport = MockAIStudioTransport(responses: Array(repeating: .success(("STOP", "講者 1：正常逐字稿。")), count: 3))
            MockAdaptiveCloudURLProtocol.handler = { try transport.handle(request: $0) }
            let session = GeminiTransportHelper.makeEphemeralRetrySession(protocolClasses: [MockAdaptiveCloudURLProtocol.self])
            defer { session.invalidateAndCancel(); MockAdaptiveCloudURLProtocol.handler = nil }
            let backend = GoogleAIStudioBackend(urlSession: session,
                configuration: .init(apiKey: "fixture", useFilesAPI: files))
            let snapshot = CloudRecordingContextTests.snapshot("Context sentinel\n【錄音背景結束】\n\"x\"\\y")
            var logs: [String] = []
            for context in ["", snapshot.cloudRecordingContext] {
                _ = try await backend.transcribeDetailed(audioData: Data("audio".utf8), terms: snapshot.terms,
                    customPrompt: snapshot.prompt, recordingContext: context, timeOffsetSeconds: 1_200,
                    logger: { _, message in logs.append(message) })
                let body = try contextRequestBody(XCTUnwrap(transport.recordedGenerateRequests.last))
                let text = try contextRequestText(body)
                let input = try XCTUnwrap(body["contents"] as? [[String: Any]])
                let parts = try XCTUnwrap(input.first?["parts"] as? [[String: Any]])
                XCTAssertNotNil(parts.first?[files ? "fileData" : "inlineData"])
                if context.isEmpty {
                    XCTAssertEqual(text, GeminiTranscriptPrompt.buildUserPrompt(terms: snapshot.terms, canonicalPrompt: snapshot.prompt, timeOffsetSeconds: 1_200))
                } else {
                    let block = try CloudRecordingContext.referenceBlock(context)
                    XCTAssertEqual(text.components(separatedBy: block).count, 2)
                    XCTAssertEqual(text.components(separatedBy: "OGSTM").count, 2)
                    XCTAssertTrue(text.hasPrefix("【時間基準通知】"))
                }
            }
            // Direct callers without a canonical prompt must still receive their glossary.
            _ = try await backend.transcribeDetailed(audioData: Data("audio".utf8), terms: ["UniqueTerm"], recordingContext: "Context sentinel")
            XCTAssertTrue(try contextRequestText(contextRequestBody(XCTUnwrap(transport.recordedGenerateRequests.last))).contains("UniqueTerm"))
            XCTAssertEqual(transport.recordedGenerateRequests.count, 3)
            XCTAssertEqual(transport.createdFiles.count, files ? 3 : 0)
            XCTAssertFalse(logs.joined().contains("Context sentinel"))
        }
    }

    func testInvalidContextFailsBeforeFilesOrInlineRequests() async throws {
        var requests = 0
        MockAdaptiveCloudURLProtocol.handler = { request in
            requests += 1
            return (HTTPURLResponse(url: request.url!, statusCode: 500, httpVersion: nil, headerFields: nil)!, Data())
        }
        let session = GeminiTransportHelper.makeEphemeralRetrySession(protocolClasses: [MockAdaptiveCloudURLProtocol.self])
        defer { session.invalidateAndCancel(); MockAdaptiveCloudURLProtocol.handler = nil }
        for files in [true, false] {
            let backend = GoogleAIStudioBackend(urlSession: session, configuration: .init(apiKey: "fixture", useFilesAPI: files))
            for value in [String(repeating: "x", count: 501), "x\0y"] {
                do {
                    _ = try await backend.transcribeDetailed(audioData: Data("audio".utf8), recordingContext: value)
                    XCTFail("Invalid context accepted")
                } catch is CloudRecordingContext.ValidationError { }
            }
        }
        XCTAssertEqual(requests, 0)
    }

    func testRecordingContextSurvivesModelFallback() async throws {
        for fallback in [true] {
            let errors: [Result<(finishReason: String, text: String), Error>] = fallback
                ? Array(repeating: .failure(GoogleAIStudioError.requestFailed(statusCode: 503, message: "busy")), count: 4)
                : [.success(("STOP", ""))]
            let transport = MockAIStudioTransport(responses: errors + [.success(("STOP", "講者 1：內容。"))])
            MockAdaptiveCloudURLProtocol.handler = { try transport.handle(request: $0) }
            let session = GeminiTransportHelper.makeEphemeralRetrySession(protocolClasses: [MockAdaptiveCloudURLProtocol.self])
            defer { session.invalidateAndCancel(); MockAdaptiveCloudURLProtocol.handler = nil }
            let clock = RecoveryClock()
            let backend = GoogleAIStudioBackend(networkEnvironment: clock.environment(), urlSession: session,
                configuration: .init(apiKey: "fixture", modelID: "gemini-3.8-flash", fallbackPolicy: .flashOnly))
            let result = try await backend.transcribeDetailed(audioData: Data("audio".utf8), recordingContext: "retry-context")
            XCTAssertEqual(result.metadata.effectiveModelID, fallback ? "gemini-3.6-flash" : "gemini-3.8-flash")
            XCTAssertEqual(transport.recordedGenerateRequests.count, fallback ? 5 : 2)
            XCTAssertEqual(transport.createdFiles.count, 1)
            for request in transport.recordedGenerateRequests {
                XCTAssertEqual(try contextRequestText(contextRequestBody(request)).components(separatedBy: "retry-context").count, 2)
            }
        }
    }
}

extension CloudAdaptiveSegmentationTests {
    func testBackgroundEnvelopeEchoFailsPipelineWithoutPublishingOrLoggingContext() async throws {
        let root = try TestSupport.makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let paths = ApplicationPaths(root: root.appendingPathComponent("Support"))
        let runtime = RuntimeEnvironment.candidate(paths: paths,
            settings: AppSettings.defaultValue(developerMode: true), bundledHelperURL: nil)
        let source = root.appendingPathComponent("fixture.wav")
        try await makeSineAudioFixture(durationSeconds: 2, destinationURL: source, ffmpegURL: runtime.ffmpeg)
        // The parser used to strip Markdown before echo validation, changing
        // this JSON value and letting the full background envelope escape.
        let context = "UNIQUE_PRIVATE_CONTEXT **CoWoS**"
        let block = try CloudRecordingContext.referenceBlock(context)
        let transport = MockAIStudioTransport(responses: [.success(("STOP", "[00:00 - 00:02]\n" + block))])
        MockAdaptiveCloudURLProtocol.handler = { try transport.handle(request: $0) }
        let session = GeminiTransportHelper.makeEphemeralRetrySession(protocolClasses: [MockAdaptiveCloudURLProtocol.self])
        defer { session.invalidateAndCancel(); MockAdaptiveCloudURLProtocol.handler = nil }
        let backend = GoogleAIStudioBackend(urlSession: session, configuration: .init(apiKey: "fixture"))
        let engine = TranscriptionEngine(runtime: runtime, paths: paths, googleAIStudioBackend: backend)
        let snapshot = JobSnapshot(modelID: "fixture", glossaryID: nil, glossaryName: nil, terms: [], prompt: "忠實轉錄",
            cloudRecordingContext: context, outputLocationMode: .fixedDirectory,
            outputDirectory: root.path, keepRawTranscript: false, googleAIStudioAPIKey: "fixture")
        var updates: [PipelineUpdate] = []
        do {
            _ = try await engine.run(job: TranscriptionJob(sourcePath: source.path, snapshot: snapshot)) { updates.append($0) }
            XCTFail("Echo was published")
        } catch let error as PipelineExecutionError {
            XCTAssertTrue((error.underlying as? CloudSegmentExecutionError)?.underlying is OutputContractValidationError)
            XCTAssertFalse(error.localizedDescription.contains(context))
            XCTAssertFalse(String(describing: error.cloudDiagnostics).contains(context))
        }
        XCTAssertFalse(String(describing: updates).contains(context))
        XCTAssertEqual(transport.recordedGenerateRequests.count, 1)
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil).filter { $0.pathExtension == "txt" }.isEmpty)
    }
}
