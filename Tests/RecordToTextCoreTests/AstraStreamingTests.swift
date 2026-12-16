import XCTest
@testable import RecordToTextCore
@testable import RecordToTextApp

private final class AstraURLProtocol: URLProtocol {
    static var reply: (status: Int, mime: String, chunks: [Data]) = (200, "text/event-stream", [])
    static var requests = 0
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        Self.requests += 1
        XCTAssertEqual(request.url?.absoluteString, "https://api.openai.com/v1/responses")
        XCTAssertEqual(request.value(forHTTPHeaderField: "Accept"), "text/event-stream")
        let reply = Self.reply
        let response = HTTPURLResponse(url: request.url!, statusCode: reply.status, httpVersion: "HTTP/2",
            headerFields: ["Content-Type": reply.mime])!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        for chunk in reply.chunks { client?.urlProtocol(self, didLoad: chunk) }
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}
}

actor AstraLostConnection: OpenAITransport {
    private(set) var sent = 0
    func send(_ request: URLRequest) async throws -> OpenAIReply {
        sent += 1
        throw NSError(domain: NSURLErrorDomain, code: -1005, userInfo: [
            NSLocalizedDescriptionKey: "sensitive-description",
            NSUnderlyingErrorKey: NSError(domain: kCFErrorDomainCFNetwork as String, code: -1005,
                                          userInfo: [NSLocalizedDescriptionKey: "sensitive-detail"])
        ])
    }
}

final class AstraStreamingTests: XCTestCase {
    let delta = "event: response.output_text.delta\r\ndata: {\"type\":\"response.output_text.delta\",\"delta\":\"半份私密輸出\"}\r\n\r\n"
    let speech = #"{"result":"speech","turns":[{"speaker":"S1","start_ms":100,"end_ms":1250,"text":"正式結果測試","uncertain":false}]}"#

    func testSSEFramingAndOnlyFinalResponseIsPublished() async throws {
        let final = try responseFixture(speech)
        let packet = "\u{FEFF}: ping\r\n\r\n" + delta
            + "event: response.completed\r\ndata: {\"type\":\"response.completed\",\r\ndata: \"response\":"
            + String(decoding: final.body, as: UTF8.self) + "}\r\n\r\ndata: [DONE]\r\n\r\n"
        let parser = AstraResponseStream()
        for byte in packet.utf8 { try parser.append(Data([byte])) }
        let parsed = try AstraResponses.unpack(parser.finish())
        XCTAssertEqual(String(decoding: parsed.0, as: UTF8.self), speech)
        XCTAssertEqual(parsed.1?.totalTokenCount, 400)

        AstraURLProtocol.requests = 0
        let split = packet.utf8.count / 2
        AstraURLProtocol.reply = (200, "text/event-stream; charset=utf-8",
                                  [Data(packet.utf8.prefix(split)),Data(packet.utf8.dropFirst(split))])
        let root = try TestSupport.makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let f = try await OpenAIFixture(root: root, seconds: 3, mode: .deep)
        let client = OpenAIClient(key: "fixture", transport: OfficialTransport(protocolClasses: [AstraURLProtocol.self]))
        let result = try await f.engine.run(job: f.job, openAI: .init(scope: f.scope, client: client)) { _ in }
        let text = try String(contentsOf: result.outputURL)
        XCTAssertTrue(text.contains("正式結果測試"))
        XCTAssertFalse(text.contains("半份私密輸出"))
        let attempt = try XCTUnwrap(result.cloudDiagnostics?.segments.first?.attempts?.last)
        XCTAssertEqual(attempt.responseMode, .openAISSE)
        XCTAssertEqual(attempt.httpStatus, 200)
        XCTAssertEqual(attempt.sseEventCount, 2)
        XCTAssertNotNil(attempt.firstResponseByteSeconds)
        XCTAssertGreaterThan(attempt.receivedByteCount ?? 0, final.body.count)
        XCTAssertEqual(AstraURLProtocol.requests, 1)
    }

    func testMissingTerminalFailureMalformedAndLimitsNeverPublishDeltas() throws {
        for (tail, expected) in [
            ("",CloudFailureDiagnostic.Category.incompleteStream),
            ("data: [DONE]\n\n",.incompleteStream),
            ("data: {",.incompleteStream),
            ("data: bad\n\n",.invalidResponse),
            ("data: {\"type\":\"response.completed\",\"response\":{\"status\":\"in_progress\"}}\n\n",.invalidResponse),
            ("data: {\"type\":\"response.failed\",\"response\":{\"error\":\"secret\"}}\n\n",.serverError),
            ("data: {\"type\":\"error\",\"message\":\"secret\"}\n\n",.serverError),
            ("data: {\"type\":\"response.created\",\"response\":{\"id\":\"a\"}}\n\ndata: {\"type\":\"response.completed\",\"response\":{\"id\":\"b\",\"status\":\"completed\"}}\n\n",.invalidResponse)
        ] {
            let parser = AstraResponseStream()
            do {
                try parser.append(Data((delta + tail).utf8))
                _ = try parser.finish()
                XCTFail("A partial response was accepted")
            } catch let failure as OpenAIResultUnknown {
                XCTAssertEqual(failure.diagnostic.category, expected)
                XCTAssertFalse(failure.localizedDescription.contains("secret"))
                XCTAssertFalse(failure.localizedDescription.contains("Google"))
            }
        }
        for limits in [GeminiStreamingLimits(maxSingleEventBytes: 12), .init(maxTotalResponseBytes: 10)] {
            let parser = AstraResponseStream(limits: limits)
            XCTAssertThrowsError(try parser.append(Data(delta.utf8))) { error in
                XCTAssertEqual((error as? OpenAIResultUnknown)?.diagnostic.category, .invalidResponse)
            }
        }
    }

    func testTrialSSEFinalAndDisconnectHaveSafeTimingAndNoPartialText() async throws {
        let root = try TestSupport.makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let f = try await OpenAIFixture(root: root, seconds: 40, mode: .deep)
        let trial = try AstraTrial(scope: f.scope, pending: [f.scope.range])
        let final = try responseFixture(speech)
        let end = "data: {\"type\":\"response.completed\",\"response\":" + String(decoding: final.body, as: UTF8.self) + "}\n\n"
        for completed in [false, true] {
            AstraURLProtocol.requests = 0
            AstraURLProtocol.reply = (200, "text/event-stream", [Data(delta.utf8), completed ? Data(end.utf8) : Data()])
            let client = OpenAIClient(key: "fixture-key", transport: OfficialTransport(protocolClasses: [AstraURLProtocol.self]))
            let report = try await trial.run(paths: f.paths, ffmpeg: f.runtime.ffmpeg, ffprobe: f.runtime.ffprobe,
                                             client: client, validate: {})
            let attempt = try XCTUnwrap(report.attempt)
            XCTAssertEqual(attempt.httpStatus, 200)
            XCTAssertNotNil(attempt.firstResponseByteSeconds)
            XCTAssertNotNil(attempt.completedSeconds)
            XCTAssertEqual(attempt.sseEventCount, completed ? 2 : 1)
            XCTAssertEqual(AstraURLProtocol.requests, 1)
            if completed {
                XCTAssertTrue(try XCTUnwrap(report.transcript).contains("正式結果測試"))
                XCTAssertNil(report.failure)
            } else {
                XCTAssertNil(report.transcript)
                XCTAssertEqual(report.diagnostic?.category, .incompleteStream)
                XCTAssertTrue(try XCTUnwrap(report.failure).contains("再次計費"))
            }
            let safe = JobDebugClipboard.dump(report)
            XCTAssertTrue(safe.contains("首個回應位元組"))
            XCTAssertTrue(safe.contains("串流事件"))
            XCTAssertEqual(safe.contains("請求結果未知"), !completed)
            for secret in ["正式結果測試", "半份私密輸出", "fixture-key", "私人合成背景", f.job.sourceURL.lastPathComponent] {
                XCTAssertFalse(safe.contains(secret))
            }
        }
    }

    func testExplicitIncompletePreservesOriginalSplitAndRefusalPolicy() throws {
        for (reason, expected) in [("max_output_tokens",OpenAIError.size),("content_filter",.refusal),("other",.incomplete)] {
            let parser = AstraResponseStream()
            try parser.append(Data((delta + "data: {\"type\":\"response.incomplete\",\"response\":{\"status\":\"incomplete\",\"incomplete_details\":{\"reason\":\"\(reason)\"}}}\n\n").utf8))
            let response = try parser.finish()
            XCTAssertThrowsError(try AstraResponses.unpack(response)) { XCTAssertEqual($0 as? OpenAIError, expected) }
        }
    }

    func testEarlyEOFAndHTTP503ArePausedWithOnePOSTAndNoPartialTranscript() async throws {
        let root = try TestSupport.makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        for (status, mime, category) in [(200,"text/event-stream", CloudFailureDiagnostic.Category.incompleteStream),
                                         (200,"text/html",.invalidResponse),(503,"application/json",.serverError)] {
            let dir = root.appendingPathComponent(UUID().uuidString)
            let f = try await OpenAIFixture(root: dir, seconds: 3, mode: .deep)
            AstraURLProtocol.requests = 0
            AstraURLProtocol.reply = (status, mime, [Data(delta.utf8)])
            let client = OpenAIClient(key: "fixture", transport: OfficialTransport(protocolClasses: [AstraURLProtocol.self]))
            do {
                _ = try await f.engine.run(job: f.job, openAI: .init(scope: f.scope, client: client)) { _ in }
                XCTFail()
            } catch let failure as PipelineExecutionError {
                let event = try XCTUnwrap(failure.cloudDiagnostics?.failureHistory?.events.last)
                XCTAssertEqual(event.httpStatus, status)
                XCTAssertEqual(event.failure.category, category)
                XCTAssertEqual(event.failure.stage, .generation)
                XCTAssertTrue(event.resultUnknown)
                XCTAssertEqual(failure.networkRecovery?.resultUnknown, true)
                XCTAssertEqual(failure.networkRecovery?.completedSegmentCount, 0)
                XCTAssertEqual(failure.failureDiagnostic, event.failure)
                XCTAssertFalse(failure.localizedDescription.contains("Google"))
                let path = try XCTUnwrap(failure.recoveryDirectory)
                XCTAssertFalse(FileManager.default.fileExists(atPath: path.appendingPathComponent("partial-transcript.txt").path))
                let saved = try Data(contentsOf: path.appendingPathComponent("segment-manifest.json"))
                XCTAssertFalse(String(decoding: saved, as: UTF8.self).contains("半份私密輸出"))
                let manifest = try JSONDecoder().decode(AudioSegmentManifest.self, from: saved)
                XCTAssertEqual(manifest.networkRecovery?.resultUnknown, true)
                XCTAssertEqual(manifest.networkRecovery?.lastFailure?.category, category)
            }
            XCTAssertEqual(AstraURLProtocol.requests, 1)
        }
    }
}

extension AstraStreamingTests {
    @MainActor
    func testDroppedPOSTThroughQueueKeepsCauseAcrossReopenAndRequiresConfirmation() async throws {
        let root = try TestSupport.makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let f = try await OpenAIFixture(root: root, seconds: 4, mode: .deep)
        let temp = root.appendingPathComponent("temp")
        let app = AppViewModel(paths: f.paths, systemTempRoot: temp, credentialStore: IsolatedKey())
        await app.waitForCredentialLoading()
        let transport = AstraLostConnection()
        app.openAITransport = transport
        await app.updateOpenAIKey("fixture", action: .session)
        app.setSetting(\.showNotificationWhenCompleted, to: false)
        app.setSetting(\.revealInFinderWhenCompleted, to: false)
        app.setSetting(\.openTextWhenCompleted, to: false)
        app.setSetting(\.outputLocationMode, to: .fixedDirectory)
        app.setSetting(\.defaultOutputDirectory, to: root.path)
        app.setSetting(\.openAI.enableDeep, to: true)
        app.selectQuickTranscriptionChoice(.openAIDeep)
        app.addFiles([f.job.sourceURL])
        app.startQueuedJobs()
        try await TestSupport.eventually { app.batchPreview.count == 1 }
        app.confirmAudioBatch()
        try await TestSupport.eventually { app.activeJobID == nil && app.jobs.first?.stage == .interrupted }
        let job = try XCTUnwrap(app.jobs.first)
        let event = try XCTUnwrap(job.cloudDiagnostics?.failureHistory?.events.last)
        let failure = try XCTUnwrap(job.failure)
        XCTAssertEqual(event.failure.category, .connectionLost)
        XCTAssertEqual(event.failure.stage, .generation)
        XCTAssertEqual(event.failure.errorChain.first?.code, -1005)
        XCTAssertTrue(event.resultUnknown)
        XCTAssertEqual(event.failure, failure.cloudDiagnostic)
        XCTAssertEqual(event.failure, job.networkRecovery?.lastFailure)
        XCTAssertEqual(job.networkRecovery?.resultUnknown, true)
        XCTAssertEqual(job.networkRecovery?.waitedSeconds, 0)
        XCTAssertEqual(job.networkRecovery?.stopReason, .resultUnknown)
        XCTAssertTrue(failure.technicalDetails.contains("NSURLErrorDomain:-1005"))
        XCTAssertTrue(failure.userMessage.contains("再次計費"))
        XCTAssertFalse(app.canResumeCloudJob(job))
        let display = JobFailurePresentation.resolve(failure: failure, backend: job.snapshot.backendType)
        XCTAssertTrue(display.title.contains("OpenAI"))
        XCTAssertTrue(display.title.contains("中斷"))
        XCTAssertEqual(JobFailurePresentation.pausedTitle(for: job), "請求結果未知，已暫停")
        XCTAssertFalse(job.logLines.joined().contains("Google"))
        let clipboard = JobDebugClipboard.dump(job)
        XCTAssertTrue(clipboard.contains("NSURLErrorDomain:-1005"))
        XCTAssertTrue(clipboard.contains("請求結果未知"))
        XCTAssertFalse(clipboard.contains(job.sourceURL.lastPathComponent))
        XCTAssertFalse(clipboard.contains("sensitive-"))
        XCTAssertFalse(String(decoding: try JSONEncoder().encode(job), as: UTF8.self).contains("sensitive-"))
        let sent = await transport.sent
        XCTAssertEqual(sent, 1)
        await app.stopAllForTermination()
        try await app.saveLatestJobsForTermination()

        let reopened = AppViewModel(paths: f.paths, systemTempRoot: temp, credentialStore: IsolatedKey())
        reopened.openAITransport = transport
        await reopened.waitForCredentialLoading()
        await reopened.updateOpenAIKey("fixture", action: .session)
        XCTAssertEqual(reopened.jobs.first?.failure, failure)
        reopened.retryJob(job.id)
        try await TestSupport.eventually { reopened.batchPreview.count == 1 }
        let preview = try XCTUnwrap(reopened.batchPreview.first)
        XCTAssertNil(preview.scope.resume)
        XCTAssertEqual(preview.scope.snapshot.openAI.mode, .deep)
        XCTAssertEqual(preview.pending, [f.scope.range])
        reopened.cancelAudioBatch()
        let afterCancel = await transport.sent
        XCTAssertEqual(afterCancel, 1)
        await reopened.stopAllForTermination()
    }

    func testOldUnknownCauseDoesNotAssertGoogleOfflineOrWaitExpiry() {
        let failure = JobFailure(stage: .transcribing, userMessage: "結果未知", technicalDetails: "",
                                 recoverable: true, cloudDiagnostic: .init(category: .offline, stage: .unknown))
        let display = JobFailurePresentation.resolve(failure: failure, backend: .openAI)
        XCTAssertTrue(display.title.contains("OpenAI"))
        XCTAssertFalse(display.title.contains("離線"))
        XCTAssertFalse(display.title.contains("Google"))
        let google = JobFailurePresentation.resolve(failure: failure, backend: .vertexAI)
        XCTAssertTrue(google.title.contains("Google"))
    }

    func testLegacyDeepResumeReslicesOnlyPendingAudioAndRetainsValidHashes() async throws {
        let root = try TestSupport.makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let f = try await OpenAIFixture(root: root, seconds: 1800, mode: .deep)
        let original = f.job
        let dir = f.paths.tempRecovery.appendingPathComponent(original.id.uuidString)
        let segments = dir.appendingPathComponent("segments")
        try FileManager.default.createDirectory(at: segments, withIntermediateDirectories: true)
        let metadata = RecoveryScanner.RecoveryMetadata(schemaVersion: 2, jobID: original.id, sourcePath: original.sourcePath,
            failureStage: "transcribing", createdAt: Date(), technicalError: "", recoveryKind: "cloudCheckpoint", backendType: .openAI)
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        try encoder.encode(metadata).write(to: dir.appendingPathComponent("recovery.json"))
        let firstURL = segments.appendingPathComponent("first.txt")
        let saved = "舊版保留的第一段"
        try Data(saved.utf8).write(to: firstURL)
        var existing = AudioSegmentRecord(segmentIndex: 1, segmentCount: 2, startSeconds: 0, endSeconds: 900,
            audioPath: "", outputPath: firstURL.path, status: .completed, completedEventCount: 1, rootSegmentID: UUID())
        existing.transcriptHash = try FileIntegrity.sha256(of: firstURL)
        let pending = AudioSegmentRecord(segmentIndex: 2, segmentCount: 2, startSeconds: 900, endSeconds: 1800,
            audioPath: "", outputPath: segments.appendingPathComponent("pending.txt").path, status: .failed, rootSegmentID: UUID())
        var manifest = AudioSegmentManifest(schemaVersion: 3, jobID: original.id, sourceDurationSeconds: 1800,
            maximumSegmentDurationSeconds: 900, expectedSegmentCount: 2, segments: [existing, pending])
        manifest.origin = CheckpointOrigin(job: original, source: f.scope.identity)
        try encoder.encode(manifest).write(to: dir.appendingPathComponent("segment-manifest.json"))
        var failed = original
        failed.stage = .interrupted
        failed.failure = .init(stage: .transcribing, userMessage: "", technicalDetails: "", recoverable: true, recoveryDirectory: dir.path)
        let next = try CloudJobContinuation.make(from: failed, paths: f.paths)
        let preview = try await OpenAIPreview.prepare(next, paths: f.paths, ffprobe: f.runtime.ffprobe)
        XCTAssertEqual(preview.reusing, 1)
        XCTAssertEqual(preview.count, 3)
        XCTAssertEqual(preview.pending, [AudioRange(900000,1200000)!, AudioRange(1200000,1500000)!, AudioRange(1500000,1800000)!])
        var trial = try AstraTrial(scope: preview.scope, pending: preview.pending)
        XCTAssertEqual(trial.clip, AudioRange(900000, 930000))
        XCTAssertThrowsError(try trial.select(startMS: 899999))
        XCTAssertThrowsError(try trial.select(startMS: 1199999))
        let mock = FixtureOpenAI(Array(repeating: try responseFixture(speech), count: 3))
        let grant = OpenAIExecution(scope: preview.scope, client: .init(key: "fixture", transport: mock), pending: preview.pending)
        let result = try await f.engine.run(job: next, openAI: grant) { _ in }
        let text = try String(contentsOf: result.outputURL)
        XCTAssertTrue(text.contains(saved))
        XCTAssertEqual(text.components(separatedBy: "正式結果測試").count, 4)
        let calls = await mock.requests
        XCTAssertEqual(calls.count, 3)
        XCTAssertEqual(result.cloudDiagnostics?.segments.map(\.reusedFromCheckpoint), [true,false,false,false])

        try Data("內容已替換".utf8).write(to: firstURL)
        XCTAssertThrowsError(try CloudJobContinuation.make(from: failed, paths: f.paths))
    }
}
