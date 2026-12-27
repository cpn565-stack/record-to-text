import Foundation
import XCTest
@testable import RecordToTextApp
@testable import RecordToTextCore

final class SupplementalReviewTests: XCTestCase {
    func testOpenAIVerifiedSilenceRequiresNoRequestAndCanBeRecovered() async throws {
        let root = try TestSupport.makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let f = try await OpenAIFixture(root: root, seconds: 4, limit: 2, silent: true)
        let mock = FixtureOpenAI([])
        let result = try await f.engine.run(job: f.job, openAI: f.grant(mock)) { _ in }
        let requests = await mock.requests
        XCTAssertTrue(requests.isEmpty)
        XCTAssertTrue(result.cloudDiagnostics?.segments.allSatisfy { $0.verifiedSilence == true } == true)
        let text = try String(contentsOf: result.outputURL)
        XCTAssertTrue(text.contains("[無語音]"))
        XCTAssertTrue(result.validatesPublishedText(text))
        XCTAssertFalse(result.validatesPublishedText("[靜音]"))
        XCTAssertThrowsError(try OutputContractValidator.validate(text: text, path: "untrusted"))
        var interrupted = f.job
        interrupted.stage = .interrupted
        XCTAssertEqual(try OutputPublicationStore(paths: f.paths).recover(job: interrupted)?.stage, .completed)
    }

    func testDefiniteRejectionsReleaseMoneyAndUsageSettlesWithoutIncreasingSendQuota() async throws {
        let root = try TestSupport.makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let f = try await OpenAIFixture(root: root, seconds: 2, mode: .deep)
        let spec = try AstraRequest.transcription(snapshot: f.job.snapshot, ms: 2000)
        let rate = OpenAIReply(429, Data(#"{"error":{"code":"rate_limit_exceeded"}}"#.utf8), retryAfter: 0)
        let usage = Data(#"{"usage":{"input_tokens":101,"input_tokens_details":{"audio_tokens":1},"output_tokens":72,"output_tokens_details":{"reasoning_tokens":20}}}"#.utf8)
        let transport = FixtureOpenAI([rate, .init(200, usage), .init(403, Data()), .init(503, Data())])
        let actual = OpenAIPricing.usd(.deep, ms: 2000, input: 100, output: 72)
        let allowance = OpenAIAllowance(spec.reservation + actual)
        let client = OpenAIClient(key: "fixture", transport: transport, allowance: allowance, sleep: { _ in })
        let budget = CloudSegmentBudget()
        let request = try client.request("responses")
        _ = try await client.send(request, amount: spec.reservation, budget: budget, limit: 2, astra: spec)
        let spent = await allowance.spent
        XCTAssertEqual(spent, actual)
        do {
            try await allowance.reserve(root: budget.rootSegmentID, amount: actual, limit: 2)
            XCTFail("Refund reset the send quota")
        } catch { XCTAssertEqual(error as? OpenAIError, .budget) }
        do {
            _ = try await client.send(request, amount: spec.reservation, budget: .init(), limit: 1)
            XCTFail("Expected definitive rejection")
        } catch { XCTAssertEqual(error as? OpenAIError, .access) }
        let afterRejection = await allowance.spent
        XCTAssertEqual(afterRejection, actual)
        do {
            _ = try await client.send(request, amount: spec.reservation, budget: .init(), limit: 1)
            XCTFail("Expected unknown outcome")
        } catch { XCTAssertTrue(error is OpenAIResultUnknown) }
        let uncertain = await allowance.spent
        XCTAssertEqual(uncertain, actual + spec.reservation)
    }

    func testFailedCheckpointReplacementNeverDestroysPriorCopyOrUnknownFiles() throws {
        let root = try TestSupport.makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let id = UUID()
        let dir = root.appendingPathComponent(id.uuidString)
        let note = dir.appendingPathComponent("private.txt")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try Data("unmanaged".utf8).write(to: note)
        XCTAssertThrowsError(try CloudCheckpointDirectory.publish(to: dir, jobID: id) { _ in throw CocoaError(.fileWriteOutOfSpace) })
        XCTAssertThrowsError(try CloudCheckpointDirectory.publish(to: dir, jobID: id) { _ in })
        XCTAssertThrowsError(try CloudCheckpointDirectory.discard(dir, jobID: id))
        XCTAssertEqual(try Data(contentsOf: note), Data("unmanaged".utf8))
    }

    func testBothStudioHashEncodingsAreComparedByDigest() {
        let bytes = Data(0..<32)
        let hex = bytes.map { String(format: "%02x", $0) }.joined()
        for value in [bytes, Data(hex.utf8), Data(hex.uppercased().utf8)] {
            XCTAssertTrue(GoogleAIStudioBackend.matchesFileHash(value.base64EncodedString(), expected: bytes))
        }
        XCTAssertFalse(GoogleAIStudioBackend.matchesFileHash(Data(repeating: 0, count: 32).base64EncodedString(), expected: bytes))
        XCTAssertFalse(GoogleAIStudioBackend.matchesFileHash(hex, expected: bytes))
    }

    func testProbeUsesPacketEvidenceWhenHeaderIsMissingAndOnlySkipsGeneratedMP3() async throws {
        let root = try TestSupport.makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let executable = root.appendingPathComponent("probe")
        try #"""
        #!/bin/sh
        case "$*" in
        *packet=*) echo '10.0,0.5'; echo 'N/A,N/A'; exit 1 ;;
        *missing*) echo '{"streams":[{}],"format":{"format_name":"aac","duration":"N/A"}}' ;;
        *) echo '{"streams":[{}],"format":{"format_name":"mp3","duration":"6"}}' ;;
        esac
        """#.write(to: executable, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: executable.path)
        let service = AudioProbeService(executableURL: executable)
        let aac = try await service.probe(root.appendingPathComponent("missing.aac"))
        let mp3 = root.appendingPathComponent("segment-0001.mp3")
        let source = try await service.probe(mp3)
        let generated = try await service.probe(mp3, generatedSegment: true)
        XCTAssertEqual(aac.duration, 10.5)
        XCTAssertEqual(source.duration, 10.5)
        XCTAssertEqual(generated.duration, 6)
    }

    func testGemini4RespectsOptInFallbackAndSharedErrors() async throws {
        let clock = RecoveryClock()
        let network = CloudNetworkRecoveryContext(budget: .init(), environment: clock.environment())
        var seen = [String]()
        let original = "gemini-4-neon"
        _ = try await CloudNetworkContext.$current.withValue(network) {
            try await GeminiGenerationRetry.run(preferredModelID: original, fallbackPolicy: .flashOnly,
                serviceName: "test", logger: nil) { model, _, _ in
                seen.append(model)
                if model == original { throw GoogleAIStudioError.requestFailed(statusCode: 503, message: "temporary") }
                return .init(text: "完成", metadata: .init(requestedModelID: original, effectiveModelID: model))
            }
        }
        XCTAssertEqual(seen, Array(repeating: original, count: 4) + ["gemini-3.6-flash"])
        XCTAssertFalse(GeminiSSEError.invalidEventJSON.localizedDescription.contains("Vertex"))
    }
}

extension SupplementalReviewTests {
    func testMalformedOversizeAndClosedPipeRecoverWithFreshHelper() async throws {
        for mode in ["bad-json", "too-big", "broken-pipe", "cancel"] {
            let root = try TestSupport.makeTemporaryDirectory()
            defer { try? FileManager.default.removeItem(at: root) }
            let helper = root.appendingPathComponent("qwen_asr_mlx_runner.py")
            let ready = root.appendingPathComponent("ready")
            let code = #"""
            import sys, json, os, time
            from pathlib import Path
            for line in sys.stdin:
                request = json.loads(line)
                if not Path("ready").exists():
                    Path("ready").touch()
                    if request['jobID'] == 'bad-json': print('invalid', flush=True)
                    if request['jobID'] == 'too-big':
                        sys.stdout.write('x' * (4194304+128))
                        sys.stdout.flush()
                    if request['jobID'] == 'broken-pipe':
                        os.close(0)
                        Path(request['outputPath']).write_text('第一次')
                        print(json.dumps({'type':'completed','outputPath':request['outputPath']}), flush=True)
                    time.sleep(15)
                else:
                    Path(request['outputPath']).write_text('重啟成功')
                    print(json.dumps({'type':'completed','outputPath':request['outputPath']}), flush=True)
            """#
            try code.write(to: helper, atomically: true, encoding: .utf8)
            let python = URL(fileURLWithPath: "/usr/bin/python3")
            let backend = HelperASRBackend(runtime: .init(python: python, ffmpeg: python, ffprobe: python,
                opencc: python, helper: helper, isDeveloperRuntime: true), paths: .init(root: root), runner: .init())
            defer { backend.cancelCurrentJob() }
            let output = root.appendingPathComponent("output.txt")
            let request = ASRRequest(jobID: mode, audioPath: root.appendingPathComponent("audio.wav").path,
                outputPath: output.path, modelID: "test", language: "zh", prompt: "", terms: [],
                modelCacheDirectory: root.path, offline: true)
            @Sendable func run() async throws {
                _ = try await backend.transcribe(request: request,
                    requestURL: root.appendingPathComponent("request.json"), eventHandler: { _ in })
            }
            if mode == "cancel" {
                let pending = Task { try await run() }
                defer { pending.cancel() }
                try await TestSupport.eventually { FileManager.default.fileExists(atPath: ready.path) }
                pending.cancel()
                do { try await pending.value; XCTFail("Cancellation ignored") } catch is CancellationError {}
                try await run()
            } else if mode == "broken-pipe" {
                try await run()
                do { try await run(); XCTFail("Write to a closed pipe succeeded") } catch {
                    let nsError = error as NSError
                    let cause = nsError.userInfo[NSUnderlyingErrorKey] as? NSError ?? nsError
                    XCTAssertEqual(cause.domain, NSPOSIXErrorDomain)
                    XCTAssertEqual(cause.code, Int(EPIPE))
                }
                try await run()
            } else {
                try await run()
            }
            XCTAssertEqual(try String(contentsOf: output), "重啟成功", mode)
        }
    }
}
