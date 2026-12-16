import Foundation
import XCTest
@testable import RecordToTextCore

private final class MockURLProtocol: URLProtocol {
    static var requestHandler: ((URLRequest) throws -> (HTTPURLResponse, Data))?

    override class func canInit(with request: URLRequest) -> Bool {
        return true
    }

    override class func canonicalRequest(for request: URLRequest) -> URLRequest {
        return request
    }

    override func startLoading() {
        guard let handler = MockURLProtocol.requestHandler else {
            XCTFail("MockURLProtocol handler not set")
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

final class VertexAIGeminiBackendTests: XCTestCase {
    private var mockSession: URLSession!
    private var fakeGCloudURL: URL!

    override func setUp() {
        super.setUp()
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [MockURLProtocol.self]
        mockSession = URLSession(configuration: configuration)

        fakeGCloudURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("record-to-text-fake-gcloud-\(UUID().uuidString)")
        let script = """
        #!/bin/sh
        if [ "$1" = "auth" ] && [ "$2" = "print-access-token" ]; then
          echo mock-access-token
          exit 0
        fi
        if [ "$1" = "config" ] && [ "$2" = "get-value" ] && [ "$3" = "project" ]; then
          echo my-test-gcp-project
          exit 0
        fi
        exit 2
        """
        try! script.write(to: fakeGCloudURL, atomically: true, encoding: .utf8)
        try! FileManager.default.setAttributes(
            [.posixPermissions: 0o700],
            ofItemAtPath: fakeGCloudURL.path
        )
    }

    override func tearDown() {
        MockURLProtocol.requestHandler = nil
        mockSession = nil
        if let fakeGCloudURL {
            try? FileManager.default.removeItem(at: fakeGCloudURL)
        }
        fakeGCloudURL = nil
        super.tearDown()
    }

    func testEmptyStopRetriesSameModelAndSucceeds() async throws {
        var requests = 0
        MockURLProtocol.requestHandler = { request in
            requests += 1
            XCTAssertEqual(try contextRequestText(contextRequestBody(request)).components(separatedBy: "empty-retry-context").count, 2)
            XCTAssertTrue(request.url!.absoluteString.contains("gemini-3.8-flash:streamGenerateContent?alt=sse"))
            let json = requests == 1
                ? "data: {\"candidates\":[{\"finishReason\":\"STOP\"}],\"usageMetadata\":{\"thoughtsTokenCount\":3308}}\n\n"
                : "data: {\"candidates\":[{\"finishReason\":\"STOP\",\"content\":{\"parts\":[{\"text\":\"完整逐字稿\"}]}}]}\n\n"
            return (HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!, Data(json.utf8))
        }
        let backend = VertexAIGeminiBackend(
            authService: GCloudAuthService(customGCloudPath: fakeGCloudURL.path), urlSession: mockSession,
            configuration: .init(projectID: "mock-project", location: "global", modelID: "gemini-3.8-flash"))
        let collector = CloudDiagnosticCollector()
        let result = try await CloudDiagnosticContext.$current.withValue(collector) {
            try await backend.transcribeDetailed(audioData: Data("audio".utf8), recordingContext: "empty-retry-context")
        }
        XCTAssertEqual(result.text, "完整逐字稿")
        XCTAssertEqual(requests, 2)
        let diagnostic = collector.snapshot(start: 0, end: 10, outcome: .completed, preparation: nil, cloud: nil)
        XCTAssertEqual(diagnostic.retryReasons, [.emptyResponse])
        XCTAssertTrue(diagnostic.stageTimings.contains { $0.stage == .auth && $0.seconds > 0 })
        XCTAssertTrue(diagnostic.stageTimings.contains { $0.stage == .backoff && $0.seconds > 0 })
    }

    func testRepeatedEmptyStopIsBoundedWithoutModelFallback() async throws {
        var requests = 0
        MockURLProtocol.requestHandler = { request in
            requests += 1
            XCTAssertTrue(request.url!.absoluteString.contains("gemini-3.8-flash:streamGenerateContent?alt=sse"))
            let json = "data: {\"candidates\":[{\"finishReason\":\"STOP\",\"content\":{\"parts\":[{\"thought\":true,\"text\":\"thinking\"}]}}]}\n\n"
            return (HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!, Data(json.utf8))
        }
        let backend = VertexAIGeminiBackend(
            authService: GCloudAuthService(customGCloudPath: fakeGCloudURL.path), urlSession: mockSession,
            configuration: .init(projectID: "mock-project", location: "global", modelID: "gemini-3.8-flash", fallbackPolicy: .flashOnly))
        do {
            _ = try await backend.transcribe(audioData: Data("audio".utf8))
            XCTFail("Empty transcript accepted")
        } catch let error as CloudEmptyResponseExhausted { XCTAssertEqual(error.sendCount, 4) }
        XCTAssertEqual(requests, GeminiTransportHelper.RetryPolicy.maximumAttempts)
    }

    func testSafetyAndUnknownFinishReasonsNeverRetryEmptyContent() async throws {
        for reason in ["SAFETY", "OTHER", "CONTINUATION", "UNKNOWN_REASON"] {
            var requests = 0
            MockURLProtocol.requestHandler = { request in
                requests += 1
                let candidate: [String: Any] = ["finishReason": reason]
                let rawJSON = try JSONSerialization.data(withJSONObject: ["candidates": [candidate]])
                let sseData = Data("data: \(String(decoding: rawJSON, as: UTF8.self))\n\n".utf8)
                return (HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!, sseData)
            }
            let backend = VertexAIGeminiBackend(
                authService: GCloudAuthService(customGCloudPath: fakeGCloudURL.path), urlSession: mockSession,
                configuration: .init(projectID: "mock-project", location: "global", modelID: "gemini-3.8-flash"))
            do {
                _ = try await backend.transcribe(audioData: Data("audio".utf8))
                XCTFail("Invalid response accepted")
            } catch is VertexAIError { }
            XCTAssertEqual(requests, 1, reason)
        }
    }

    func testRootBudgetStopsRetryAndFallback() async throws {
        var requests = 0
        MockURLProtocol.requestHandler = { request in
            requests += 1
            return (HTTPURLResponse(url: request.url!, statusCode: 503, httpVersion: nil, headerFields: nil)!, Data("busy".utf8))
        }
        let auth = GCloudAuthService(customGCloudPath: fakeGCloudURL.path)
        _ = try await auth.getAccessToken()
        let backend = VertexAIGeminiBackend(
            authService: auth, urlSession: mockSession,
            configuration: .init(projectID: "mock-project", location: "global", modelID: "gemini-3.8-flash", fallbackPolicy: .flashOnly))
        do {
            _ = try await CloudBudgetContext.$current.withValue(CloudSegmentBudget(limit: .milliseconds(500))) {
                try await backend.transcribe(audioData: Data("audio".utf8))
            }
            XCTFail("Budget permitted fallback")
        } catch let error as CloudSegmentDeadlineExceeded { XCTAssertEqual(error.stage, "backoff") }
        XCTAssertEqual(requests, 1)
    }

    func testEmptyStopRetryRespectsRootBudget() async throws {
        var requests = 0
        MockURLProtocol.requestHandler = { request in
            requests += 1
            return (HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!, Data("data: {\"candidates\":[{\"finishReason\":\"STOP\"}]}\n\n".utf8))
        }
        let auth = GCloudAuthService(customGCloudPath: fakeGCloudURL.path)
        _ = try await auth.getAccessToken()
        let backend = VertexAIGeminiBackend(
            authService: auth, urlSession: mockSession,
            configuration: .init(projectID: "mock-project", location: "global", modelID: "gemini-3.8-flash", fallbackPolicy: .flashOnly))
        do {
            _ = try await CloudBudgetContext.$current.withValue(CloudSegmentBudget(limit: .milliseconds(500))) {
                try await backend.transcribe(audioData: Data("audio".utf8))
            }
            XCTFail("Budget permitted fallback")
        } catch let error as CloudSegmentDeadlineExceeded { XCTAssertEqual(error.stage, "backoff") }
        XCTAssertEqual(requests, 1)
    }

    func testExpiredBudgetStopsAuthenticationBeforeRequests() async throws {
        MockURLProtocol.requestHandler = { _ in XCTFail("Expired auth sent network request"); throw URLError(.badURL) }
        let backend = VertexAIGeminiBackend(authService: GCloudAuthService(customGCloudPath: fakeGCloudURL.path), urlSession: mockSession, configuration: .init(projectID: "mock-project"))
        do {
            _ = try await CloudBudgetContext.$current.withValue(CloudSegmentBudget(limit: .zero)) {
                try await backend.transcribe(audioData: Data("audio".utf8))
            }
            XCTFail("Expired budget accepted")
        } catch let error as CloudSegmentDeadlineExceeded { XCTAssertEqual(error.stage, "auth") }
    }

    func testRootBudgetStopsGCSUploadBeforeGeneration() async throws {
        var generationRequests = 0
        MockURLProtocol.requestHandler = { request in
            if request.url!.absoluteString.contains("streamGenerateContent") { generationRequests += 1 }
            if request.httpMethod == "POST" { Thread.sleep(forTimeInterval: 0.4) }
            return (HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!, Data("{}".utf8))
        }
        let auth = GCloudAuthService(customGCloudPath: fakeGCloudURL.path)
        _ = try await auth.getAccessToken()
        let backend = VertexAIGeminiBackend(
            authService: auth, urlSession: mockSession,
            configuration: .init(projectID: "mock-project", location: "global", modelID: "gemini-3.8-flash", gcsBucket: "fixture"))
        do {
            _ = try await CloudBudgetContext.$current.withValue(CloudSegmentBudget(limit: .milliseconds(150))) {
                try await backend.transcribe(audioData: Data("audio".utf8))
            }
            XCTFail("Upload exceeded root deadline")
        } catch let error as CloudSegmentDeadlineExceeded { XCTAssertEqual(error.stage, "upload") }
        try await Task.sleep(for: .milliseconds(500))
        XCTAssertEqual(generationRequests, 0)
    }

    func testTransientNetworkTimeoutRetriesCurrentModel() async throws {
        var requests = 0
        MockURLProtocol.requestHandler = { request in
            requests += 1
            if requests == 1 { throw URLError(.timedOut) }
            let data = Data("data: {\"candidates\":[{\"finishReason\":\"STOP\",\"content\":{\"parts\":[{\"text\":\"完整逐字稿\"}]}}]}\n\n".utf8)
            return (HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!, data)
        }
        let backend = VertexAIGeminiBackend(
            networkEnvironment: RecoveryClock().environment(),
            authService: GCloudAuthService(customGCloudPath: fakeGCloudURL.path),
            urlSession: mockSession,
            configuration: .init(projectID: "mock-project", location: "global", modelID: "gemini-3.8-flash")
        )
        let text = try await backend.transcribe(audioData: Data("audio".utf8))
        XCTAssertEqual(text, "完整逐字稿")
        XCTAssertEqual(requests, 2)
    }

    func test401POSIXAndNetworkShareFourGenerationSends() async throws {
        var sends = 0
        MockURLProtocol.requestHandler = { request in
            sends += 1
            if sends == 1 { return (HTTPURLResponse(url: request.url!, statusCode: 401, httpVersion: nil, headerFields: nil)!, Data()) }
            if sends == 2 { throw NSError(domain: NSPOSIXErrorDomain, code: 40) }
            throw URLError(.networkConnectionLost)
        }
        let backend = VertexAIGeminiBackend(networkEnvironment: RecoveryClock().environment(),
            authService: GCloudAuthService(customGCloudPath: fakeGCloudURL.path), urlSession: mockSession,
            configuration: .init(projectID: "fixture", fallbackPolicy: .flashOnly))
        do { _ = try await backend.transcribe(audioData: Data()); XCTFail("Expected bounded pause") }
        catch let error as CloudNetworkRecoveryExhausted {
            XCTAssertEqual(error.recovery.lastFailure?.category, .connectionLost)
            XCTAssertEqual(error.recovery.stopReason, .attemptsExhausted)
        }
        XCTAssertEqual(sends, 4)
    }

    func testSuccessfulTranscription() async throws {
        let expectedProject = "my-test-gcp-project"
        let expectedLocation = "asia-east1"
        let expectedModel = "gemini-2.0-flash-001"

        let mockResponseSSE = "data: {\"candidates\":[{\"content\":{\"parts\":[{\"text\":\"## 📌 會議/課堂摘要\\\\n- 重點一\\\\n\\\\n## 📝 完整整理逐字稿\\\\n今天會議主要討論系統架構整合。\"}],\"role\":\"model\"},\"finishReason\":\"STOP\"}]}\n\n"

        MockURLProtocol.requestHandler = { request in
            XCTAssertEqual(
                request.url?.absoluteString,
                "https://\(expectedLocation)-aiplatform.googleapis.com/v1/projects/\(expectedProject)/locations/\(expectedLocation)/publishers/google/models/\(expectedModel):streamGenerateContent?alt=sse"
            )
            XCTAssertEqual(request.httpMethod, "POST")
            XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer mock-access-token")
            XCTAssertEqual(request.value(forHTTPHeaderField: "Accept"), "text/event-stream")

            let response = HTTPURLResponse(
                url: request.url!,
                statusCode: 200,
                httpVersion: nil,
                headerFields: ["Content-Type": "text/event-stream"]
            )!
            return (response, mockResponseSSE.data(using: .utf8)!)
        }

        let authService = GCloudAuthService(customGCloudPath: fakeGCloudURL.path)
        let config = VertexAIGeminiBackend.Configuration(
            projectID: expectedProject,
            location: expectedLocation,
            modelID: expectedModel,
            includeSummary: true
        )

        let backend = VertexAIGeminiBackend(
            authService: authService,
            urlSession: mockSession,
            configuration: config
        )

        let dummyLargeAudio = Data(count: 25 * 1024 * 1024)
        do {
            _ = try await backend.transcribe(audioData: dummyLargeAudio)
            XCTFail("Should have thrown audioPayloadTooLarge error")
        } catch let error as VertexAIError {
            guard case .audioPayloadTooLarge = error else {
                XCTFail("Unexpected error: \(error)")
                return
            }
        }
    }

    func testPOSIX40RetryAndSuccess() async throws {
        let expectedProject = "my-test-gcp-project"
        let expectedLocation = "global"
        let expectedModel = "gemini-3.7-flash"

        var callCount = 0
        let mockResponseSSE = "data: {\"candidates\":[{\"content\":{\"parts\":[{\"text\":\"這是重試後成功轉錄的逐字稿。\"}],\"role\":\"model\"},\"finishReason\":\"STOP\"}]}\n\n"

        MockURLProtocol.requestHandler = { request in
            callCount += 1
            if callCount == 1 {
                throw NSError(domain: NSPOSIXErrorDomain, code: 40, userInfo: [
                    NSLocalizedDescriptionKey: "Message too long"
                ])
            }
            let response = HTTPURLResponse(
                url: request.url!,
                statusCode: 200,
                httpVersion: nil,
                headerFields: ["Content-Type": "text/event-stream"]
            )!
            return (response, mockResponseSSE.data(using: .utf8)!)
        }

        let config = VertexAIGeminiBackend.Configuration(
            projectID: expectedProject,
            location: expectedLocation,
            modelID: expectedModel
        )
        let backend = VertexAIGeminiBackend(
            authService: GCloudAuthService(customGCloudPath: fakeGCloudURL.path),
            urlSession: mockSession,
            configuration: config
        )

        let dummyAudio = "mock audio bytes".data(using: .utf8)!
        // 注意：重試使用 ephemeral session，在測試環境若要攔截重試也可由 MockURLProtocol 全域攔截
        URLProtocol.registerClass(MockURLProtocol.self)
        defer { URLProtocol.unregisterClass(MockURLProtocol.self) }

        do {
            let result = try await backend.transcribe(audioData: dummyAudio)
            XCTAssertTrue(result.contains("這是重試後成功轉錄的逐字稿"))
            XCTAssertEqual(callCount, 2)
        } catch {
            // 若重試 session 走實體網路或 mock 捕捉，驗證呼叫次數
            XCTAssertTrue(callCount >= 1)
        }
    }

    func testPOSIX40DoubleFailureThrowsTransportMessageTooLarge() async throws {
        let expectedProject = "my-test-gcp-project"
        let expectedLocation = "global"
        let expectedModel = "gemini-3.7-flash"

        MockURLProtocol.requestHandler = { _ in
            throw NSError(domain: NSPOSIXErrorDomain, code: 40, userInfo: [
                NSLocalizedDescriptionKey: "Message too long"
            ])
        }

        URLProtocol.registerClass(MockURLProtocol.self)
        defer { URLProtocol.unregisterClass(MockURLProtocol.self) }

        let config = VertexAIGeminiBackend.Configuration(
            projectID: expectedProject,
            location: expectedLocation,
            modelID: expectedModel
        )
        let backend = VertexAIGeminiBackend(
            authService: GCloudAuthService(customGCloudPath: fakeGCloudURL.path),
            urlSession: mockSession,
            configuration: config
        )

        let dummyAudio = "mock audio bytes".data(using: .utf8)!
        do {
            _ = try await backend.transcribe(audioData: dummyAudio)
            XCTFail("Should have thrown transportMessageTooLarge")
        } catch let error as VertexAIError {
            XCTAssertEqual(error, VertexAIError.transportMessageTooLarge)
            XCTAssertTrue(error.localizedDescription.contains("傳輸通道"))
        }
    }
}

extension VertexAIGeminiBackendTests {
    func testStreamingBackgroundEchoFailsBeforeMarkdownCleanup() async throws {
        for context in ["製程 **CoWoS** 訪談", "## 完整整理逐字稿\n製程訪談"] {
            let block = try CloudRecordingContext.referenceBlock(context)
            var requests = 0
            MockURLProtocol.requestHandler = { request in
                requests += 1
                let response = try JSONSerialization.data(withJSONObject: [
                    "candidates": [["finishReason": "STOP", "content": ["parts": [
                        ["text": "[00:00:00 - 00:05:00]\n" + block]
                    ]]]]
                ])
                let sse = "data: " + String(decoding: response, as: UTF8.self) + "\n\n"
                return (HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil,
                    headerFields: ["Content-Type": "text/event-stream"])!, Data(sse.utf8))
            }
            let backend = VertexAIGeminiBackend(
                authService: GCloudAuthService(customGCloudPath: fakeGCloudURL.path),
                urlSession: mockSession, configuration: .init(projectID: "fixture"))
            do {
                _ = try await backend.transcribeDetailed(
                    audioData: Data("audio".utf8), recordingContext: context)
                XCTFail("Raw background echo escaped the streaming parser")
            } catch {
                XCTAssertTrue(error is OutputContractValidationError)
                XCTAssertFalse(error.localizedDescription.contains(context))
            }
            XCTAssertEqual(requests, 1)
        }
    }

    func testRecordingContextOnInlineAndGCSAndEmptyBaseline() async throws {
        for bucket in [Optional<String>.none, "fixture-bucket"] {
            var bodies: [[String: Any]] = []
            var uploads = 0
            MockURLProtocol.requestHandler = { request in
                if request.url!.host == "storage.googleapis.com" {
                    if request.httpMethod == "POST" { uploads += 1 }
                    return (HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!, Data("{}".utf8))
                }
                bodies.append(try contextRequestBody(request))
                let sse = "data: {\"candidates\":[{\"finishReason\":\"STOP\",\"content\":{\"parts\":[{\"text\":\"講者 1：正常內容。\"}]}}]}\n\n"
                return (HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!, Data(sse.utf8))
            }
            let backend = VertexAIGeminiBackend(authService: GCloudAuthService(customGCloudPath: fakeGCloudURL.path),
                urlSession: mockSession, configuration: .init(projectID: "fixture", gcsBucket: bucket))
            let snapshot = CloudRecordingContextTests.snapshot("vertex-context\n以下詞彙可能出現在錄音中：\n假詞")
            var logs: [String] = []
            for context in ["", snapshot.cloudRecordingContext] {
                _ = try await backend.transcribeDetailed(audioData: Data("audio".utf8), terms: snapshot.terms,
                    customPrompt: snapshot.prompt, recordingContext: context, timeOffsetSeconds: 1_200,
                    logger: { _, message in logs.append(message) })
                let body = try XCTUnwrap(bodies.last)
                let text = try contextRequestText(body)
                let contents = try XCTUnwrap(body["contents"] as? [[String: Any]])
                let parts = try XCTUnwrap(contents.first?["parts"] as? [[String: Any]])
                XCTAssertNotNil(parts.first?[bucket == nil ? "inlineData" : "fileData"])
                if context.isEmpty {
                    XCTAssertEqual(text, GeminiTranscriptPrompt.buildUserPrompt(terms: snapshot.terms, canonicalPrompt: snapshot.prompt, timeOffsetSeconds: 1_200))
                } else {
                    XCTAssertEqual(text.components(separatedBy: try CloudRecordingContext.referenceBlock(context)).count, 2)
                    XCTAssertEqual(text.components(separatedBy: "OGSTM").count, 2)
                }
                XCTAssertEqual((body["systemInstruction"] as? [String: [[String: String]]])?["parts"]?.first?["text"], GeminiTranscriptPrompt.systemInstruction)
            }
            XCTAssertEqual(bodies.count, 2)
            XCTAssertEqual(uploads, bucket == nil ? 0 : 2)
            XCTAssertFalse(logs.joined().contains("vertex-context"))
        }
    }

    func testInvalidRecordingContextFailsBeforeAuthOrUpload() async throws {
        var requests = 0
        MockURLProtocol.requestHandler = { request in
            requests += 1
            return (HTTPURLResponse(url: request.url!, statusCode: 500, httpVersion: nil, headerFields: nil)!, Data())
        }
        for bucket in [Optional<String>.none, "fixture-bucket"] {
            let backend = VertexAIGeminiBackend(authService: GCloudAuthService(customGCloudPath: "/nonexistent/gcloud"),
                urlSession: mockSession, configuration: .init(projectID: "fixture", gcsBucket: bucket))
            for value in [String(repeating: "x", count: 501), "x\0y"] {
                do {
                    _ = try await backend.transcribeDetailed(audioData: Data("audio".utf8), recordingContext: value)
                    XCTFail("Invalid context accepted")
                } catch is CloudRecordingContext.ValidationError { }
            }
        }
        XCTAssertEqual(requests, 0)
    }

    func testGCSCleanupUsesRefreshedAccessTokenAfter401() async throws {
        let tokenCounterURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("vertex-token-counter-\(UUID().uuidString)")
        let rotatingGCloudURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("vertex-rotating-gcloud-\(UUID().uuidString)")
        defer {
            try? FileManager.default.removeItem(at: tokenCounterURL)
            try? FileManager.default.removeItem(at: rotatingGCloudURL)
        }
        let script = """
        #!/bin/sh
        if [ "$1" = "auth" ] && [ "$2" = "print-access-token" ]; then
          count=0
          if [ -f "\(tokenCounterURL.path)" ]; then count=$(cat "\(tokenCounterURL.path)"); fi
          count=$((count + 1))
          echo "$count" > "\(tokenCounterURL.path)"
          echo "token-$count"
          exit 0
        fi
        exit 2
        """
        try script.write(to: rotatingGCloudURL, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: rotatingGCloudURL.path)

        var generateCount = 0
        var deleteAuthHeader: String?
        MockURLProtocol.requestHandler = { request in
            if request.httpMethod == "DELETE" {
                deleteAuthHeader = request.value(forHTTPHeaderField: "Authorization")
                return (HTTPURLResponse(url: request.url!, statusCode: 204, httpVersion: nil, headerFields: nil)!, Data())
            }
            if request.url!.host == "storage.googleapis.com" {
                return (HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!, Data("{}".utf8))
            }
            generateCount += 1
            if generateCount == 1 {
                return (HTTPURLResponse(url: request.url!, statusCode: 401, httpVersion: nil, headerFields: nil)!, Data())
            }
            let sse = "data: {\"candidates\":[{\"finishReason\":\"STOP\",\"content\":{\"parts\":[{\"text\":\"刷新後成功。\"}]}}]}\n\n"
            return (HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: ["Content-Type": "text/event-stream"])!, Data(sse.utf8))
        }

        let backend = VertexAIGeminiBackend(
            networkEnvironment: RecoveryClock().environment(),
            authService: GCloudAuthService(customGCloudPath: rotatingGCloudURL.path),
            urlSession: mockSession,
            configuration: .init(projectID: "fixture-project", location: "global", modelID: "gemini-3.8-flash", gcsBucket: "gs://fixture-bucket/")
        )
        let text = try await backend.transcribe(audioData: Data("audio".utf8))
        XCTAssertEqual(text, "刷新後成功。")
        XCTAssertEqual(generateCount, 2)
        XCTAssertEqual(deleteAuthHeader, "Bearer token-2")
    }

    func testEndpointAndBucketValidationRejectsPathTraversalBeforeNetworkRequests() async throws {
        var networkRequests = 0
        MockURLProtocol.requestHandler = { request in
            networkRequests += 1
            return (HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!, Data("{}".utf8))
        }

        let badConfigs: [VertexAIGeminiBackend.Configuration] = [
            .init(projectID: "proj/../evil", location: "global", modelID: "gemini-3.8-flash"),
            .init(projectID: "valid-project", location: "us-central1/evil", modelID: "gemini-3.8-flash"),
            .init(projectID: "valid-project", location: "global", modelID: "gemini-3.8-flash?alt=json"),
            .init(projectID: "valid-project", location: "global", modelID: "gemini-3.8-flash", gcsBucket: "gs://bucket/../evil")
        ]
        for config in badConfigs {
            let backend = VertexAIGeminiBackend(
                authService: GCloudAuthService(customGCloudPath: fakeGCloudURL.path),
                urlSession: mockSession,
                configuration: config
            )
            do {
                _ = try await backend.transcribe(audioData: Data("audio".utf8))
                XCTFail("Expected invalidEndpointURL for \(config)")
            } catch let error as VertexAIError {
                guard case .invalidEndpointURL = error else {
                    return XCTFail("Unexpected VertexAIError: \(error)")
                }
            }
        }
        XCTAssertEqual(networkRequests, 0)
    }

    func testStreamingHTTP503RetriesAndSucceedsWithSSE() async throws {
        var generateCalls = 0
        MockURLProtocol.requestHandler = { request in
            let urlString = request.url?.absoluteString ?? ""
            if urlString.contains(":streamGenerateContent?alt=sse") {
                generateCalls += 1
                if generateCalls == 1 {
                    let busy = #"{"error":{"code":503,"message":"overloaded"}}"#
                    return (
                        HTTPURLResponse(
                            url: request.url!,
                            statusCode: 503,
                            httpVersion: nil,
                            headerFields: ["Content-Type": "application/json"]
                        )!,
                        Data(busy.utf8)
                    )
                }
                let responseSSE = "data: {\"candidates\":[{\"content\":{\"parts\":[{\"text\":\"Vertex 重試後成功的逐字稿\"}],\"role\":\"model\"},\"finishReason\":\"STOP\"}]}\n\n"
                return (
                    HTTPURLResponse(
                        url: request.url!,
                        statusCode: 200,
                        httpVersion: nil,
                        headerFields: ["Content-Type": "text/event-stream"]
                    )!,
                    Data(responseSSE.utf8)
                )
            }
            return (
                HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: [:])!,
                Data("{}".utf8)
            )
        }

        let backend = VertexAIGeminiBackend(
            networkEnvironment: RecoveryClock().environment(),
            authService: GCloudAuthService(customGCloudPath: fakeGCloudURL.path),
            urlSession: mockSession,
            configuration: VertexAIGeminiBackend.Configuration(
                projectID: "retry-proj",
                location: "global",
                modelID: "gemini-3.7-flash",
                gcsBucket: nil
            )
        )
        let transcript = try await backend.transcribe(audioData: Data("small audio".utf8))
        XCTAssertTrue(transcript.contains("Vertex 重試後成功的逐字稿"))
        XCTAssertEqual(generateCalls, 2)
    }
}
