import XCTest
@testable import RecordToTextCore
@testable import RecordToTextApp

private struct SuspendedTrial: OpenAITransport {
    let gate: RecoveryTestGate
    func send(_ request: URLRequest) async throws -> OpenAIReply {
        try await gate.wait()
        return OpenAIReply(503, Data())
    }
}

@MainActor
final class AstraTrialTests: XCTestCase {
    private let speech = #"{"result":"speech","turns":[{"speaker":"S1","start_ms":125,"end_ms":1400,"text":"合成試轉結果","uncertain":false}]}"#

    private func preview(_ fixture: OpenAIFixture, transport: any OpenAITransport, cap: Decimal? = nil,
                         copies: Int = 1) async throws -> AppViewModel {
        let app = AppViewModel(paths: fixture.paths, systemTempRoot: fixture.root.appendingPathComponent("temp"),
                               credentialStore: IsolatedKey())
        await app.waitForCredentialLoading()
        app.openAITransport = transport
        await app.updateOpenAIKey("fixture-key", action: .session)
        app.setSetting(\.showNotificationWhenCompleted, to: false)
        app.setSetting(\.revealInFinderWhenCompleted, to: false)
        app.setSetting(\.openTextWhenCompleted, to: false)
        app.setSetting(\.outputLocationMode, to: .fixedDirectory)
        app.setSetting(\.defaultOutputDirectory, to: fixture.root.path)
        app.setSetting(\.openAI.enableDeep, to: true)
        app.setSetting(\.openAI.budgetUSD, to: cap)
        app.selectQuickTranscriptionChoice(.openAIDeep)
        for _ in 0..<copies { app.addFiles([fixture.job.sourceURL], allowingDuplicates: true) }
        app.startQueuedJobs()
        try await TestSupport.eventually { app.batchPreview.count == copies }
        app.previewAstraTrial(try XCTUnwrap(app.batchPreview.last?.id))
        XCTAssertNotNil(app.astraTrial)
        return app
    }

    func testTrialCannotCrossCompletedIntervalsOrEscapeSourceSlice() async throws {
        let root = try TestSupport.makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let f = try await OpenAIFixture(root: root, seconds: 160, mode: .deep)
        let job = TranscriptionJob(sourcePath: f.job.sourcePath, snapshot: f.job.snapshot,
            sourceSlice: .init(startSeconds: 20.25, durationSeconds: 120, partIndex: 2, partCount: 2))
        let scope = try OpenAIScope(job: job, duration: 160, identity: f.scope.identity)
        let pending = [AudioRange(20250, 25000)!, AudioRange(50250, 90250)!, AudioRange(110250, 140250)!]
        var trial = try AstraTrial(scope: scope, pending: pending)
        XCTAssertEqual(trial.windows, Array(pending.dropFirst()))
        XCTAssertEqual(trial.clip, AudioRange(50250, 80250))
        try trial.select(startMS: 60250)
        XCTAssertEqual(trial.clip.end, 90250)
        for invalid in [Int.min, -1, 0, 20250, 60251, 90250, 110251, Int.max] {
            XCTAssertThrowsError(try trial.select(startMS: invalid))
            XCTAssertEqual(trial.clip, AudioRange(60250, 90250))
        }
        try trial.select(startMS: 110250)
        XCTAssertEqual(trial.clip, pending.last)
        XCTAssertThrowsError(try AstraTrial(scope: scope, pending: [AudioRange(0, 30000)!]))
        XCTAssertThrowsError(try AstraTrial(scope: scope, pending: [pending[0]]))
        XCTAssertThrowsError(try AstraTrial(scope: scope, pending: []))
        let standard = try await OpenAIFixture(root: root.appendingPathComponent("standard"), seconds: 60)
        XCTAssertThrowsError(try AstraTrial(scope: standard.scope, pending: [standard.scope.range]))
    }

    func testOnlySelectedClipIsSentOnceAndFullBatchStillNeedsConfirmation() async throws {
        let root = try TestSupport.makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let f = try await OpenAIFixture(root: root, seconds: 74, mode: .deep)
        let mock = FixtureOpenAI(Array(repeating: try responseFixture(speech), count: 3))
        let app = try await preview(f, transport: mock, copies: 2)
        let original = app.jobs
        app.selectTrialStart(43_000)
        let trial = try XCTUnwrap(app.astraTrial)
        XCTAssertEqual(trial.scope.id, original.last?.id)
        XCTAssertEqual(trial.clip, AudioRange(43_000, 73_000))
        let before = await mock.requests
        XCTAssertTrue(before.isEmpty)
        app.confirmAudioBatch()
        app.confirmAstraTrial()
        app.confirmAstraTrial()
        app.returnToBatchPreview()
        app.selectTrialStart(0)
        app.confirmAudioBatch()
        try await TestSupport.eventually { !app.trialState.isRunning }
        guard case .finished(let report) = app.trialState else { return XCTFail("Trial did not finish") }
        XCTAssertTrue(try XCTUnwrap(report.transcript).contains("00:00:43.125"))
        XCTAssertEqual(report.usage?.totalTokenCount, 400)
        XCTAssertEqual(report.attempt?.httpStatus, 200)
        XCTAssertNil(report.failure)
        XCTAssertEqual(app.jobs, original)
        XCTAssertEqual(app.astraTrial?.clip, trial.clip)
        XCTAssertTrue(app.confirmingAudio)
        XCTAssertNil(app.activeJobID)
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: OpenAIAudio.root(f.paths).path).isEmpty)
        let diagnostics = JobDebugClipboard.dump(report)
        let persisted = String(decoding: try JSONEncoder().encode(app.jobs), as: UTF8.self)
        for value in ["合成試轉結果", "fixture-key", "data:audio/"] {
            XCTAssertFalse(persisted.contains(value))
            XCTAssertFalse(diagnostics.contains(value))
        }
        XCTAssertFalse(diagnostics.contains(f.job.sourceURL.lastPathComponent))
        app.confirmAstraTrial()
        app.confirmAudioBatch()
        app.returnToBatchPreview()
        XCTAssertTrue(app.confirmingAudio)
        XCTAssertNil(app.astraTrial)
        let requests = await mock.requests
        XCTAssertEqual(requests.count, 1)
        let req = try XCTUnwrap(requests.first)
        XCTAssertEqual(req.url?.path, "/v1/responses")
        XCTAssertEqual(req.value(forHTTPHeaderField: "Accept"), "text/event-stream")
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: XCTUnwrap(req.httpBody)) as? [String: Any])
        XCTAssertEqual(json["stream"] as? Bool, true)
        XCTAssertEqual(json["store"] as? Bool, false)
        XCTAssertEqual(json["instructions"] as? String, AstraTurns.instructions)
        XCTAssertEqual(json["max_output_tokens"] as? Int, 32768)
        let messages = try XCTUnwrap(json["input"] as? [[String:Any]])
        let content = try XCTUnwrap(messages.first?["content"] as? [[String:String]])
        let params = try XCTUnwrap(content.last?["text"]).data(using: .utf8)!
        let fields = try XCTUnwrap(JSONSerialization.jsonObject(with: params) as? [String:Any])
        XCTAssertEqual(fields["clip_ms"] as? Int, 30_000)
        XCTAssertEqual(fields["mode"] as? String, "transcription")
        let media = try XCTUnwrap(content.first?["audio_url"])
        let mp3 = try XCTUnwrap(Data(base64Encoded: String(media.dropFirst("data:audio/mpeg;base64,".count))))
        let url = root.appendingPathComponent("received.mp3")
        try mp3.write(to: url)
        let metadata = try await AudioProbeService(executableURL: f.runtime.ffprobe).probe(url)
        XCTAssertEqual(metadata.duration, 30, accuracy: 0.15)
        XCTAssertEqual(metadata.sampleRate, 16000)
        XCTAssertEqual(metadata.channels, 1)
        XCTAssertEqual(app.jobs, original)
        app.confirmAudioBatch()
        try await TestSupport.eventually { app.jobs.allSatisfy { $0.stage == .completed } }
        let all = await mock.requests
        XCTAssertEqual(all.count, 3)
        XCTAssertTrue(app.jobs.allSatisfy { $0.evidence?.endMs == 74_000 })
        await app.stopAllForTermination()
    }

    func testBudgetSourceKeyAndSettingsChangesStopBeforeTransfer() async throws {
        for change in ["cap", "file", "key", "budget", "mode", "recipient", "disabled", "cancel"] {
            let root = try TestSupport.makeTemporaryDirectory()
            defer { try? FileManager.default.removeItem(at: root) }
            let f = try await OpenAIFixture(root: root, seconds: 37, mode: .deep)
            let mock = FixtureOpenAI([])
            let app = try await preview(f, transport: mock, cap: change == "cap" ? 0.01 : nil)
            app.routeDecision = { _ in .apply }
            switch change {
            case "file":
                var bytes = try Data(contentsOf: f.job.sourceURL)
                bytes[bytes.count - 1] ^= 1
                try bytes.write(to: f.job.sourceURL)
            case "key": await app.updateOpenAIKey("replacement", action: .session)
            case "budget": app.setSetting(\.openAI.budgetUSD, to: 10)
            case "mode": app.selectQuickTranscriptionChoice(.openAIText)
            case "recipient": app.selectQuickTranscriptionChoice(.aiStudioGemini4Neon)
            case "disabled": app.setSetting(\.openAI.enableDeep, to: false)
            case "cancel": app.cancelAudioBatch()
            default: break
            }
            app.confirmAstraTrial()
            try await TestSupport.eventually { !app.trialState.isRunning }
            if change != "cancel" {
                guard case .stopped = app.trialState else { return XCTFail(change) }
            }
            XCTAssertTrue(app.jobs.allSatisfy { $0.stage == .queued && $0.startedAt == nil }, change)
            let sent = await mock.requests
            XCTAssertTrue(sent.isEmpty, change)
            await app.stopAllForTermination()
        }
    }

    func testTrialUsesExactReservationAndNeverRetriesOrSplits() async throws {
        let root = try TestSupport.makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let f = try await OpenAIFixture(root: root, seconds: 40, mode: .deep)
        let trial = try AstraTrial(scope: f.scope, pending: [f.scope.range])
        let rate = OpenAIReply(429, Data(#"{"error":{"code":"rate_limit_exceeded"}}"#.utf8), retryAfter: 0)
        let truncated = OpenAIReply(200, Data(#"{"status":"incomplete","incomplete_details":{"reason":"max_output_tokens"}}"#.utf8))
        for reply in [rate, truncated, OpenAIReply(503, Data("sensitive".utf8))] {
            let mock = FixtureOpenAI([reply])
            let client = OpenAIClient(key: "fixture", transport: mock, allowance: .init(trial.reservation))
            let report = try await trial.run(paths: f.paths, ffmpeg: f.runtime.ffmpeg, ffprobe: f.runtime.ffprobe,
                                             client: client, validate: {})
            XCTAssertNil(report.transcript)
            XCTAssertNotNil(report.failure)
            XCTAssertEqual(report.attempt?.httpStatus, reply.status)
            XCTAssertFalse(JobDebugClipboard.dump(report).contains("sensitive"))
            XCTAssertEqual(report.diagnostic?.category, reply.status == 503 ? .serverError : nil)
            let requests = await mock.requests
            XCTAssertEqual(requests.count, 1)
        }
    }

    func testCancellationAndTerminationDoNotReleaseQueuedAudioOrPublishLateResults() async throws {
        for terminate in [false, true] {
            let root = try TestSupport.makeTemporaryDirectory()
            defer { try? FileManager.default.removeItem(at: root) }
            let f = try await OpenAIFixture(root: root, seconds: 35, mode: .deep)
            let gate = RecoveryTestGate()
            let app = try await preview(f, transport: SuspendedTrial(gate: gate))
            app.confirmAstraTrial()
            try await TestSupport.eventually { await gate.calls == 1 }
            if terminate { await app.stopAllForTermination() }
            else { app.cancelAstraTrial() }
            await gate.release()
            app.confirmAstraTrial()
            app.confirmAudioBatch()
            if !terminate {
                guard case .stopped(let message) = app.trialState else { return XCTFail() }
                XCTAssertTrue(message.contains("計費"))
                await app.stopAllForTermination()
            }
            XCTAssertNil(app.astraTrial)
            XCTAssertEqual(app.jobs.map(\.stage), [.queued])
            let sends = await gate.calls
            XCTAssertEqual(sends, 1)
        }
    }
}
