import AppKit
import SwiftUI
import XCTest
@testable import RecordToTextCore
@testable import RecordToTextApp

/// Every request is intercepted; audio is generated locally.
private final class OmissionURLProtocol: URLProtocol {
    static var handler: ((URLRequest) throws -> (Int, Data))?
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        do {
            let (status, body) = try XCTUnwrap(Self.handler)(request)
            let url = try XCTUnwrap(request.url)
            let headers = url.path == "/upload/v1beta/files" ? ["X-Goog-Upload-URL": "https://upload.example.test/x"] : [:]
            client?.urlProtocol(self, didReceive: try XCTUnwrap(HTTPURLResponse(url: url, statusCode: status,
                httpVersion: nil, headerFields: headers)), cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: body)
            client?.urlProtocolDidFinishLoading(self)
        } catch { client?.urlProtocol(self, didFailWithError: error) }
    }
    override func stopLoading() {}
    static func session() -> URLSession {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [OmissionURLProtocol.self]
        return URLSession(configuration: config)
    }
}

/// Answers the Gemini file and generation calls with one text per generation.
private final class ScriptedGemini: @unchecked Sendable {
    private let lock = NSLock()
    private var texts: [String]
    private var count = 0
    private let onGenerate: (() throws -> Void)?
    init(_ texts: [String], onGenerate: (() throws -> Void)? = nil) { self.texts = texts; self.onGenerate = onGenerate }
    var generations: Int { lock.withLock { count } }
    func handle(_ request: URLRequest) throws -> (Int, Data) {
        let url = try XCTUnwrap(request.url)
        if url.host == "upload.example.test" {
            return (200, Data(#"{"file":{"name":"files/abc","uri":"https://files.example.test/files/abc","state":"ACTIVE"}}"#.utf8))
        }
        if url.path == "/upload/v1beta/files" { return (200, Data("{}".utf8)) }
        if url.path.hasPrefix("/v1beta/files/") { return (200, Data(#"{"state":"ACTIVE"}"#.utf8)) }
        guard url.path.contains(":generateContent") else { throw URLError(.badURL) }
        try onGenerate?()
        let text = try lock.withLock { () throws -> String in
            count += 1
            guard !texts.isEmpty else { throw URLError(.badServerResponse) }
            return texts.removeFirst()
        }
        return (200, try JSONSerialization.data(withJSONObject: ["candidates": [["finishReason": "STOP",
            "content": ["parts": [["text": text]]]]]]))
    }
}

@MainActor
final class OmissionAndLengthTests: XCTestCase {
    private struct Fixture {
        let root: URL, paths: ApplicationPaths, runtime: ResolvedRuntime, source: URL, output: URL, job: TranscriptionJob
        let session: URLSession
        func engine() -> TranscriptionEngine {
            TranscriptionEngine(runtime: runtime, paths: paths, googleAIStudioBackend: GoogleAIStudioBackend(
                urlSession: session, configuration: .init(apiKey: "synthetic-key", modelID: "gemini-4-hydrogen")))
        }
    }

    private func fixture(seconds: Int, folder: String = "錄音", besideSource: Bool = false) async throws -> Fixture {
        let root = try TestSupport.makeTemporaryDirectory()
        let paths = ApplicationPaths(root: root.appendingPathComponent("Support"))
        try paths.createDirectories()
        let runtime = RuntimeEnvironment.candidate(paths: paths, settings: .defaultValue(developerMode: true), bundledHelperURL: nil)
        for tool in [runtime.ffmpeg, runtime.ffprobe, runtime.opencc] {
            guard FileManager.default.isExecutableFile(atPath: tool.path) else { throw XCTSkip("Requires audio tools") }
        }
        let output = root.appendingPathComponent(folder)
        try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)
        let source = output.appendingPathComponent("synthetic.wav")
        _ = try await ProcessRunner().run(executableURL: runtime.ffmpeg, arguments: ["-nostdin", "-v", "error", "-f", "lavfi",
            "-i", "sine=frequency=440:sample_rate=16000", "-t", String(seconds), source.path])
        let snapshot = JobSnapshot(modelID: "fixture", glossaryID: nil, glossaryName: nil, terms: [], prompt: "",
            outputLocationMode: besideSource ? .sameAsSource : .fixedDirectory,
            outputDirectory: besideSource ? root.appendingPathComponent("備用").path : output.path, keepRawTranscript: false,
            backendType: .googleAIStudio, googleAIStudioAPIKey: "synthetic-key", googleAIStudioModelID: "gemini-4-hydrogen",
            silenceAwareCloudSegmentation: false)
        let session = OmissionURLProtocol.session()
        addTeardownBlock {
            session.invalidateAndCancel()
            OmissionURLProtocol.handler = nil
            try? FileManager.default.removeItem(at: root)
        }
        return Fixture(root: root, paths: paths, runtime: runtime, source: source, output: output,
                       job: TranscriptionJob(sourcePath: source.path, snapshot: snapshot), session: session)
    }

    // MARK: - Early stop

    func testEarlyStopKeepsHeadingsNamesTheSpotAndIsStable() throws {
        for text in ["[00:00 - 05:00]\n講者 1：前段。\n\n[05:00 - 08:12]\n講者 2：中段。\n", "[00:00 - 08:12]\n講者 1：前段。"] {
            let first = TranscriptTimestampValidator.validate(text: text, startSeconds: 0, endSeconds: 1140)
            XCTAssertTrue(first.text.hasPrefix(text.trimmingCharacters(in: .newlines)))
            XCTAssertTrue(first.text.hasSuffix("[漏稿提示：約 08:12 之後可能漏稿，本段音訊到 19:00，請核對錄音。]"))
            XCTAssertFalse(first.text.contains("[00:00 - 19:00]"))
            XCTAssertFalse(first.text.contains(TranscriptTimestampValidator.reviewNotice))
            XCTAssertEqual(first.review.possibleOmissionStart, 492)
            XCTAssertFalse(first.review.needsReview)
            XCTAssertEqual(TranscriptTimestampValidator.validate(text: first.text, startSeconds: 0, endSeconds: 1140), first)
        }
    }

    func testEarlyStopSurvivesUnreliableHeadingsAndASecondPass() {
        let text = "[05:00 - 08:12]\n甲：後\n[00:00 - 05:00]\n乙：前"
        let first = TranscriptTimestampValidator.validate(text: text, startSeconds: 0, endSeconds: 1140)
        XCTAssertTrue(first.review.needsReview)
        XCTAssertEqual(first.review.possibleOmissionStart, 492)
        let second = TranscriptTimestampValidator.validate(text: first.text, startSeconds: 0, endSeconds: 1140)
        XCTAssertEqual(second.text, first.text)
        XCTAssertEqual(second.review.possibleOmissionStart, 492)
        XCTAssertTrue(second.review.needsReview)
    }

    func testShortGapsRestartedClocksAndUnreadableHeadingsAreNotReportedAsOmissions() {
        let cases: [(String, Double, Double)] = [
            ("[00:00 - 04:31]\n甲：話", 0, 300),
            ("[00:00 - 05:00]\n甲：話", 1200, 2400),
            ("[00:00 - 05:00]\n甲：話", 100, 400),
            ("[00:00 - 05:00]\n甲：話\n[05:00 - 未知]\n乙：話", 0, 1140),
            ("甲：沒有任何標題", 0, 1140)
        ]
        for (text, start, end) in cases {
            let result = TranscriptTimestampValidator.validate(text: text, startSeconds: start, endSeconds: end)
            XCTAssertNil(result.review.possibleOmissionStart, text)
            XCTAssertTrue(result.review.needsReview, text)
        }
    }

    func testOmissionNoticeIsNotSpeechAndOlderBuildsCanReadTheReview() throws {
        XCTAssertFalse(TranscriptBody.containsSpeech(TranscriptTimestampValidator.omissionNotice(after: 492, end: 1140)))
        let review = TranscriptTimestampValidator.validate(text: "[00:00 - 05:00]\n甲：話", startSeconds: 0, endSeconds: 1140).review
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(review)) as? [String: Any])
        // Build 37 rejects unknown dispositions, so this must stay a known one.
        XCTAssertEqual(json["disposition"] as? String, "unchanged")
    }

    func testOmittedSegmentIsPublishedAsAGapAndOnlyThatSegmentIsResent() async throws {
        let f = try await fixture(seconds: 1240)
        let gemini = ScriptedGemini(["[00:00 - 05:00]\n講者 1：第一段開頭。\n[05:00 - 08:12]\n講者 1：第一段停在這裡。",
                                     "[20:00 - 20:40]\n講者 1：第二段完整。",
                                     "[00:00 - 20:00]\n講者 1：第一段重送後完整。"])
        OmissionURLProtocol.handler = { try gemini.handle($0) }
        let result = try await f.engine().run(job: f.job) { _ in }
        XCTAssertEqual(gemini.generations, 2)
        XCTAssertTrue(result.containsSkippedAudio)
        XCTAssertEqual(result.incompleteCloudSegmentIndices, [])
        let text = try String(contentsOf: result.outputURL, encoding: .utf8)
        XCTAssertTrue(text.contains("[05:00 - 08:12]"))
        XCTAssertTrue(text.contains("約 08:12 之後可能漏稿，本段音訊到 20:00"))
        XCTAssertTrue(text.contains("第二段完整"))
        XCTAssertEqual(result.gapMessage, "約 08:12 之後（音訊到 20:00）可能漏稿，請核對錄音。")

        var published = f.job
        published.stage = .completed
        published.outputCompleteness = .hasGaps
        published.failure = JobFailure(stage: .completed, userMessage: "", technicalDetails: "", recoverable: true,
                                       recoveryDirectory: try XCTUnwrap(result.recoveryDirectory).path)
        XCTAssertTrue(published.hasPendingGapRecovery)
        XCTAssertTrue(CloudResumeCheckpointLoader.containsUsableCheckpoint(for: published, paths: f.paths))
        let next = try CloudJobContinuation.make(from: published, paths: f.paths)
        var keyed = next
        keyed.snapshot = next.snapshot.withGoogleAIStudioAPIKey("synthetic-key")
        let repaired = try await f.engine().run(job: keyed) { _ in }
        XCTAssertEqual(gemini.generations, 3, "Only the suspected segment may be requested again")
        XCTAssertFalse(repaired.containsSkippedAudio)
        XCTAssertNotEqual(repaired.outputURL, result.outputURL)
        let final = try String(contentsOf: repaired.outputURL, encoding: .utf8)
        XCTAssertTrue(final.contains("第一段重送後完整") && final.contains("第二段完整"))
        XCTAssertFalse(final.contains("漏稿提示"))
    }

    func testSingleSegmentOmissionStillOffersAFullResend() async throws {
        let f = try await fixture(seconds: 100)
        let gemini = ScriptedGemini(["[00:00 - 00:40]\n講者 1：停在這裡。"])
        OmissionURLProtocol.handler = { try gemini.handle($0) }
        let result = try await f.engine().run(job: f.job) { _ in }
        XCTAssertTrue(result.containsSkippedAudio)

        XCTAssertNil(result.recoveryDirectory)
        XCTAssertFalse(FileManager.default.fileExists(atPath: f.paths.tempRecovery.appendingPathComponent(f.job.id.uuidString).path))
        let model = AppViewModel(paths: f.paths, credentialStore: IsolatedKey())
        await model.waitForCredentialLoading()
        for (setting, value) in [(\AppSettings.showNotificationWhenCompleted, false), (\.revealInFinderWhenCompleted, false),
                                 (\.openTextWhenCompleted, false)] { model.setSetting(setting, to: value) }
        model.setSetting(\.backendType, to: .googleAIStudio)
        model.addFiles([f.source])
        let id = try XCTUnwrap(model.jobs.first?.id)
        let accepted = await model.acceptCompletedResult(result, id: id)
        XCTAssertTrue(accepted)
        let job = try XCTUnwrap(model.jobs.first { $0.id == id })
        XCTAssertEqual(job.resolvedOutputCompleteness, .hasGaps)
        XCTAssertTrue(job.hasPendingGapRecovery)
        XCTAssertTrue(job.failure?.userMessage.contains("00:40 之後") == true)
        XCTAssertFalse(job.failure?.userMessage.contains("Google") == true)

        var original = f.job
        original.stage = .completed
        original.failure = job.failure
        XCTAssertNil(try CloudJobContinuation.make(from: original, paths: f.paths).resumeFromRecoveryDirectory)
    }

    // MARK: - Real length

    func testBareStreamsUseTheirRealLengthAndReliableHeadersAreKept() async throws {
        let f = try await fixture(seconds: 1)
        let ffmpeg = f.runtime.ffmpeg, probe = AudioProbeService(executableURL: f.runtime.ffprobe)
        // Loud first, then nearly silent: the bitrate estimate is wrong by design.
        let input = ["-nostdin", "-v", "error", "-f", "lavfi", "-i",
                     "aevalsrc='if(lt(t,60),0.5*sin(2*PI*440*t)+0.2*random(0),0.0002*sin(2*PI*440*t))':s=16000:d=240"]
        let outputs: [(String, [String])] = [
            ("bare.aac", ["-c:a", "aac", "-b:a", "48k"]),
            ("bare.mp3", ["-c:a", "libmp3lame", "-q:a", "5", "-write_xing", "0"]),
            ("tagged.mp3", ["-c:a", "libmp3lame", "-q:a", "5"]),
            ("fine.m4a", ["-c:a", "aac", "-b:a", "48k"])
        ]
        for (name, options) in outputs {
            let url = f.root.appendingPathComponent(name)
            _ = try await ProcessRunner().run(executableURL: ffmpeg, arguments: input + options + [url.path])
            let raw = try await ProcessRunner().run(executableURL: f.runtime.ffprobe,
                arguments: ["-v", "error", "-show_entries", "format=duration", "-of", "csv=p=0", url.path])
            let header = try XCTUnwrap(Double(raw.standardOutputText.trimmingCharacters(in: .whitespacesAndNewlines)))
            let measured = try await probe.probe(url).duration
            XCTAssertEqual(measured, 240, accuracy: 0.25, name)
            if name.hasPrefix("bare") {
                XCTAssertGreaterThan(abs(header - 240), 5, "\(name) must reproduce the wrong estimate")
            } else {
                XCTAssertEqual(measured, header, "\(name) keeps the length existing checkpoints recorded")
            }
        }
    }

    // MARK: - Moved source

    func testMovedRecordingStillPublishesWithAWarning() async throws {
        let f = try await fixture(seconds: 4)
        let moved = f.root.appendingPathComponent("改名後")
        let gemini = ScriptedGemini(["[00:00 - 00:04]\n講者 1：已經轉好的內容。"]) {
            try FileManager.default.moveItem(at: f.output, to: moved)
        }
        OmissionURLProtocol.handler = { try gemini.handle($0) }
        var warnings: [String] = []
        let result = try await f.engine().run(job: f.job) { if case let .warning(code, _) = $0 { warnings.append(code) } }
        XCTAssertTrue(try String(contentsOf: result.outputURL, encoding: .utf8).contains("已經轉好的內容"))
        XCTAssertEqual(warnings, ["source_unavailable_at_publish"])
        XCTAssertFalse(result.containsSkippedAudio)
        // A crash right after publishing must also find this transcript again.
        var interrupted = f.job
        interrupted.stage = .interrupted
        XCTAssertEqual(try OutputPublicationStore(paths: f.paths).recover(job: interrupted)?.stage, .completed)
        try Data("另一份錄音".utf8).write(to: f.source)
        XCTAssertNil(try OutputPublicationStore(paths: f.paths).recover(job: interrupted))
    }

    func testOnlyDifferentBytesBlockPublication() async throws {
        let root = try TestSupport.makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let url = root.appendingPathComponent("a.wav")
        try Data("原始".utf8).write(to: url)
        let hash = try FileIntegrity.sha256(of: url)
        let same = try await LocalSourceVerification.confirmNotReplaced(sourceURL: url, expectedSHA256: hash)
        XCTAssertTrue(same)
        try Data("改過".utf8).write(to: url)
        do {
            _ = try await LocalSourceVerification.confirmNotReplaced(sourceURL: url, expectedSHA256: hash)
            XCTFail("Changed bytes must block publication")
        } catch is LocalSourceVerificationError {}
        try FileManager.default.removeItem(at: url)
        let missing = try await LocalSourceVerification.confirmNotReplaced(sourceURL: url, expectedSHA256: hash)
        XCTAssertFalse(missing)
    }

    // MARK: - Bucket cleanup

    func testFailedBucketDeletionIsRecordedAndRetriedLater() async throws {
        let root = try TestSupport.makeTemporaryDirectory()
        let session = OmissionURLProtocol.session()
        defer {
            session.invalidateAndCancel(); OmissionURLProtocol.handler = nil
            try? FileManager.default.removeItem(at: root)
        }
        let gcloud = root.appendingPathComponent("gcloud")
        try "#!/bin/sh\necho fixture-token\n".write(to: gcloud, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: gcloud.path)
        let ledger = GCSCleanupLedger(paths: ApplicationPaths(root: root))
        let recordedBeforeUpload = RecoveryValue(0), deletes = RecoveryValue<[String]>([]), refuse = RecoveryValue(true)
        OmissionURLProtocol.handler = { request in
            let url = try XCTUnwrap(request.url)
            if request.httpMethod == "DELETE" {
                deletes.value.append(url.lastPathComponent)
                return (refuse.value ? 403 : 204, Data())
            }
            if url.host == "storage.googleapis.com" {
                recordedBeforeUpload.value = ledger.entries(before: .distantFuture).count
                return (200, Data("{}".utf8))
            }
            return (200, Data("data: {\"candidates\":[{\"finishReason\":\"STOP\",\"content\":{\"parts\":[{\"text\":\"完成。\"}]}}]}\n\n".utf8))
        }
        let backend = VertexAIGeminiBackend(authService: GCloudAuthService(customGCloudPath: gcloud.path), urlSession: session,
            configuration: .init(projectID: "fixture-project", modelID: "gemini-4-neon", gcsBucket: "fixture-bucket"),
            cleanupLedger: ledger)
        _ = try await backend.transcribe(audioData: Data("audio".utf8))
        XCTAssertEqual(recordedBeforeUpload.value, 1)
        let left = ledger.entries(before: .distantFuture)
        XCTAssertEqual(left.map(\.objectName), deletes.value)

        // Something not named by this app must never be requested.
        try ledger.add(bucket: "fixture-bucket", objectName: "客戶原檔.mp3")
        refuse.value = false
        deletes.value = []
        await backend.retryPendingDeletions(before: .distantPast)
        XCTAssertEqual(deletes.value, [], "An upload newer than the cutoff may still be in use")
        await backend.retryPendingDeletions(before: .distantFuture)
        XCTAssertEqual(deletes.value, left.map(\.objectName))
        XCTAssertEqual(ledger.entries(before: .distantFuture), [])
    }

    func testSettingsReportRecordingsThatCouldNotBeDeleted() async throws {
        let root = try TestSupport.makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let paths = ApplicationPaths(root: root)
        // No token means no request, so the startup retry must leave the entry.
        let gcloud = root.appendingPathComponent("gcloud")
        try "#!/bin/sh\nexit 1\n".write(to: gcloud, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: gcloud.path)
        var settings = AppSettings.defaultValue()
        settings.backendType = .vertexAI
        settings.customGCloudPath = gcloud.path
        settings.vertexAIGCSBucket = "fixture-bucket"
        try JSONRepository<AppSettings>(url: paths.settings).save(settings)
        try GCSCleanupLedger(paths: paths).add(bucket: "fixture-bucket", objectName: "record_to_text_A.mp3")
        let model = AppViewModel(paths: paths, credentialStore: IsolatedKey())
        await model.waitForCredentialLoading()
        await model.retryPendingCloudDeletions()
        try await TestSupport.eventually { !model.isRetryingCloudDeletions }
        XCTAssertEqual(model.pendingCloudDeletionCount, 1)

        guard let directory = ProcessInfo.processInfo.environment["RECORD_TO_TEXT_UI_SNAPSHOT_DIR"] else { return }
        let hosting = NSHostingView(rootView: SettingsView(viewModel: model).tint(AppColors.accent))
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 680, height: 620), styleMask: [.titled],
                              backing: .buffered, defer: false)
        window.contentView = hosting
        hosting.layoutSubtreeIfNeeded()
        // The tab bar lives in the title bar as a segmented control.
        func tabBar(_ view: NSView) -> NSSegmentedControl? {
            (view as? NSSegmentedControl) ?? view.subviews.lazy.compactMap(tabBar).first
        }
        try await Task.sleep(for: .milliseconds(300))
        let control = try XCTUnwrap(window.contentView?.superview.flatMap(tabBar))
        control.selectedSegment = control.segmentCount - 1
        _ = control.sendAction(control.action, to: control.target)
        try await Task.sleep(for: .milliseconds(600))
        hosting.layoutSubtreeIfNeeded()
        let bitmap = try XCTUnwrap(hosting.bitmapImageRepForCachingDisplay(in: hosting.bounds))
        hosting.cacheDisplay(in: hosting.bounds, to: bitmap)
        try FileManager.default.createDirectory(atPath: directory, withIntermediateDirectories: true)
        try XCTUnwrap(bitmap.representation(using: .png, properties: [:]))
            .write(to: URL(fileURLWithPath: directory).appendingPathComponent("settings-vertex-advanced.png"))
    }
}

extension OmissionAndLengthTests {
    func testSmallLeadInsAndEarlierGapsDoNotHideOmissions() {
        for seconds in [2, 3, 5, 15] {
            let first = TranscriptTimestampValidator.timestamp(Double(1198 - seconds))
            let result = TranscriptTimestampValidator.validate(text: "[\(first) - 25:00]\n保留", startSeconds: 1198, endSeconds: 2398)
            XCTAssertTrue(result.text.hasPrefix("[19:58 - 25:00]"))
            XCTAssertEqual(result.review.possibleOmissionStart, 1500)
        }
        for text in ["[05:00 - 08:12]\n前段", "[00:00 - 03:00]\n前段\n[05:00 - 08:12]\n後段"] {
            let result = TranscriptTimestampValidator.validate(text: text, startSeconds: 0, endSeconds: 1140)
            XCTAssertTrue(result.review.needsReview)
            XCTAssertEqual(result.review.possibleOmissionStart, 492)
            XCTAssertTrue(result.text.hasPrefix(text))
            XCTAssertEqual(TranscriptTimestampValidator.validate(text: result.text, startSeconds: 0, endSeconds: 1140), result)
        }
    }

    func testSameAsSourceDoesNotRecreateMovedDirectory() async throws {
        let f = try await fixture(seconds: 4, besideSource: true)
        let gemini = ScriptedGemini(["[00:00 - 00:04]\n保留文字"]) {
            try FileManager.default.moveItem(at: f.output, to: f.root.appendingPathComponent("已搬移"))
        }
        OmissionURLProtocol.handler = { try gemini.handle($0) }
        var warning: String?
        let result = try await f.engine().run(job: f.job) {
            if case let .warning("output_directory_moved", message) = $0 { warning = message }
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: f.output.path))
        XCTAssertEqual(result.outputURL.deletingLastPathComponent().path, f.job.snapshot.outputDirectory)
        XCTAssertTrue(warning?.contains(result.outputURL.path) == true)
        XCTAssertTrue(try String(contentsOf: result.outputURL).contains("保留文字"))
    }

    func testSilenceBetweenSpeechSkipsUploadAndCheckpointIsReadableBeforeNextRequest() async throws {
        let f = try await fixture(seconds: 6)
        let filters = "sine=frequency=440:sample_rate=16000:d=2[a];anullsrc=r=16000:cl=mono:d=2[b];sine=frequency=550:sample_rate=16000:d=2[c];[a][b][c]concat=n=3:v=0:a=1"
        _ = try await ProcessRunner().run(executableURL: f.runtime.ffmpeg, arguments: [
            "-nostdin", "-v", "error", "-y", "-f", "lavfi", "-i", filters, f.source.path])
        let dir = f.paths.tempRecovery.appendingPathComponent(f.job.id.uuidString)
        let text = ["[00:00 - 00:02]\n第一段", "[00:04 - 00:06]\n最後一段"]
        let calls = RecoveryValue(0)
        let gemini = ScriptedGemini(text) {
            calls.value += 1
            if calls.value == 2 {
                let checkpoint = try CloudResumeCheckpointLoader.load(recoveryDirectory: dir, job: f.job,
                    sourceDuration: 6, sourceTimeOffset: 0, maximumSegmentDuration: 2, paths: f.paths)
                XCTAssertEqual(checkpoint.reusableSegments.keys.sorted(), [1, 2])
                XCTAssertEqual(checkpoint.reusableSegments[2]?.diagnostic?.verifiedSilence, true)
                XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: dir.appendingPathComponent("segments").path).sorted(),
                               ["segment-0001.txt", "segment-0002.txt"])
            }
        }
        OmissionURLProtocol.handler = { try gemini.handle($0) }
        let engine = TranscriptionEngine(runtime: f.runtime, paths: f.paths, googleAIStudioBackend: GoogleAIStudioBackend(
            urlSession: f.session, configuration: .init(apiKey: "synthetic-key", modelID: "gemini-4-hydrogen")),
            maximumASRSegmentDuration: 2)
        let result = try await engine.run(job: f.job) { _ in }
        XCTAssertEqual(gemini.generations, 2)
        XCTAssertEqual(result.cloudDiagnostics?.segments.map { $0.generationRequestCount }, [1, 0, 1])
        XCTAssertTrue(try String(contentsOf: result.outputURL).contains("[00:02 - 00:04]\n[無語音]"))
        XCTAssertFalse(result.containsSkippedAudio)
        XCTAssertFalse(FileManager.default.fileExists(atPath: dir.path))
    }

    func testFilesLedgerAndLateFailureThroughTerminalJob() async throws {
        let f = try await fixture(seconds: 3)
        let ledger = CloudCleanupLedger(paths: f.paths)
        let model = AppViewModel(paths: f.paths, credentialStore: IsolatedKey())
        await model.waitForCredentialLoading()
        for key in [\AppSettings.showNotificationWhenCompleted, \.revealInFinderWhenCompleted, \.openTextWhenCompleted] {
            model.setSetting(key, to: false)
        }
        model.addFiles([f.source])
        let id = try XCTUnwrap(model.jobs.first?.id)
        let gemini = ScriptedGemini(["[00:00 - 00:03]\n完成稿"])
        let release = DispatchSemaphore(value: 0)
        let refused = RecoveryValue(true)
        OmissionURLProtocol.handler = { request in
            if request.httpMethod == "DELETE" {
                if refused.value {
                    _ = release.wait(timeout: .now() + 4)
                    return (403, Data())
                }
                return (410, Data())
            }
            return try gemini.handle(request)
        }
        let backend = GoogleAIStudioBackend(urlSession: f.session, configuration: .init(apiKey: "fixture"),
                                            cleanupLedger: ledger)
        let engine = TranscriptionEngine(runtime: f.runtime, paths: f.paths, googleAIStudioBackend: backend)
        let result = try await engine.run(job: f.job) { update in
            Task { @MainActor in model.apply(update, to: id) }
        }
        let accepted = await model.acceptCompletedResult(result, id: id)
        XCTAssertTrue(accepted)
        release.signal()
        try await TestSupport.eventually { model.jobs.first?.logLines.contains(where: { $0.contains("清理 Files API") }) == true }
        XCTAssertEqual(model.jobs.first?.stage, .completed)
        XCTAssertEqual(model.pendingCloudDeletionCount, 1)
        model.apply(.stage(.failed), to: id)
        XCTAssertEqual(model.jobs.first?.stage, .completed)
        refused.value = false
        await backend.retryPendingDeletions(before: .distantFuture)
        XCTAssertTrue(ledger.entries(before: .distantFuture).isEmpty)
    }

    func testFilesExpiryAndManualForgetAreScoped() async throws {
        let f = try await fixture(seconds: 1)
        let model = AppViewModel(paths: f.paths, credentialStore: IsolatedKey())
        await model.waitForCredentialLoading()
        try await Task.sleep(for: .milliseconds(100))
        let ledger = CloudCleanupLedger(paths: f.paths)
        let old = Date(timeIntervalSinceNow: -49 * 3600)
        try ledger.add(bucket: "", objectName: "files/old", createdAt: old)
        try ledger.add(bucket: "fixture", objectName: "record_to_text_A.mp3", createdAt: old)
        try ledger.add(bucket: "", objectName: "files/active")
        try ledger.add(bucket: "", objectName: "files/../../unsafe")
        model.refreshPendingCloudDeletions()
        XCTAssertEqual(model.pendingCloudDeletionCount, 2)
        let entry = try XCTUnwrap(model.pendingCloudDeletions.first { !$0.isStudio })
        try model.forgetCloudDeletion(entry)
        XCTAssertEqual(model.pendingCloudDeletions.map(\.objectName), ["files/active"])
    }
}

extension OmissionAndLengthTests {
    func testBucketRetryUsesNewTokenForRemainingEntries() async throws {
        let f = try await fixture(seconds: 1)
        let ledger = CloudCleanupLedger(paths: f.paths)
        for id in ["A", "B"] { try ledger.add(bucket: "fixture-bucket", objectName: "record_to_text_\(id).mp3") }
        let tool = f.root.appendingPathComponent("gcloud")
        try """
        #!/bin/sh
        if [ -f "\(f.root.path)/called" ]; then echo two; else touch "\(f.root.path)/called"; echo one; fi
        """.write(to: tool, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: tool.path)
        let headers = RecoveryValue<[String]>([])
        OmissionURLProtocol.handler = { request in
            XCTAssertEqual(request.httpMethod, "DELETE")
            headers.value.append(try XCTUnwrap(request.value(forHTTPHeaderField: "Authorization")))
            return (headers.value.count == 1 ? 401 : 204, Data())
        }
        let backend = VertexAIGeminiBackend(authService: .init(customGCloudPath: tool.path),
            urlSession: f.session, cleanupLedger: ledger)
        await backend.retryPendingDeletions(before: .distantFuture)
        XCTAssertEqual(headers.value, ["Bearer one", "Bearer two", "Bearer two"])
        XCTAssertTrue(ledger.entries(before: .distantFuture).isEmpty)
    }

    func testHEAACPacketDurationStaysNearOriginal() async throws {
        let f = try await fixture(seconds: 1)
        let wav = f.root.appendingPathComponent("stereo.wav"), aac = f.root.appendingPathComponent("he.aac")
        _ = try await ProcessRunner().run(executableURL: f.runtime.ffmpeg, arguments: [
            "-nostdin", "-v", "error", "-f", "lavfi", "-i", "sine=frequency=530:sample_rate=44100:duration=60",
            "-ac", "2", wav.path])
        _ = try await ProcessRunner().run(executableURL: URL(fileURLWithPath: "/usr/bin/afconvert"),
            arguments: ["-f", "adts", "-d", "aach", "-b", "48000", wav.path, aac.path])
        let metadata = try await AudioProbeService(executableURL: f.runtime.ffprobe).probe(aac)
        XCTAssertEqual(metadata.duration, 60, accuracy: 0.25)
        XCTAssertEqual(metadata.sampleRate, 44100)
    }

    func testDebugRedactsProjectAndMixedGapLogKeepsBothWarnings() async throws {
        let f = try await fixture(seconds: 4)
        let model = AppViewModel(paths: f.paths, credentialStore: IsolatedKey())
        await model.waitForCredentialLoading()
        for key in [\AppSettings.showNotificationWhenCompleted, \.revealInFinderWhenCompleted, \.openTextWhenCompleted] {
            model.setSetting(key, to: false)
        }
        model.setSetting(\.backendType, to: .vertexAI)
        model.setSetting(\.vertexAIProjectID, to: "confidential-project" as String?)
        model.addFiles([f.source])
        let id = try XCTUnwrap(model.jobs.first?.id)
        let output = f.root.appendingPathComponent("output.txt")
        try AtomicFileWriter.writeText("完整文字", to: output)
        let review = TranscriptTimestampReview(disposition: .unchanged, issues: [.missingIntervals], possibleOmissionStart: 30)
        let stats = CloudJobDiagnostics(audioDurationSeconds: 120, segments: [
            .init(startSeconds: 0, endSeconds: 60, outcome: .completed, timestampReview: review),
            .init(startSeconds: 60, endSeconds: 120, outcome: .blocked)
        ], postprocessingSeconds: 0)
        let result = PipelineResult(outputURL: output, rawOutputURL: nil, duration: 1, containsSkippedAudio: true,
                                    incompleteCloudSegmentIndices: [2], cloudDiagnostics: stats)
        let accepted = await model.acceptCompletedResult(result, id: id)
        XCTAssertTrue(accepted)
        var job = try XCTUnwrap(model.jobs.first)
        XCTAssertTrue(job.logLines.joined().contains("安全性攔截"))
        XCTAssertTrue(job.logLines.joined().contains("可能漏稿"))
        job.logLines.append("projects/confidential-project/locations/global")
        XCTAssertFalse(JobDebugClipboard.dump(job).contains("confidential-project"))
    }
}
