import AVFoundation
import Darwin
import XCTest
@testable import RecordToTextCore
@testable import RecordToTextApp

private actor CrashTransport: OpenAITransport {
    var first: OpenAIReply?
    init(_ first: OpenAIReply? = nil) { self.first = first }
    func send(_ request: URLRequest) async throws -> OpenAIReply {
        guard OfficialTransport.allowed(request) else { throw OpenAIError.authorization }
        if let first { self.first = nil; return first }
        _exit(73)
    }
}

private actor DelayedTransport: OpenAITransport {
    var requests = [URLRequest]()
    private var release: CheckedContinuation<OpenAIReply,Never>?
    func send(_ request: URLRequest) async throws -> OpenAIReply {
        guard OfficialTransport.allowed(request) else { throw OpenAIError.authorization }
        requests.append(request)
        return await withCheckedContinuation { release = $0 }
    }
    func finish(_ reply: OpenAIReply) { release?.resume(returning:reply); release = nil }
}

@MainActor
final class DevelopmentAcceptanceTests: XCTestCase {
    func testCloudSourceChangesAfterSendKeepsRecoveryButDoesNotPublish() async throws {
        let root = try TestSupport.makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let f = try await OpenAIFixture(root: root, seconds: 4)
        let mock = DelayedTransport()
        let grant = OpenAIExecution(scope: f.scope, client: OpenAIClient(key: "fixture", transport: mock))
        let task = Task { try await f.engine.run(job: f.job, openAI: grant) { _ in } }
        try await TestSupport.eventually { await mock.requests.count == 1 }
        var bytes = try Data(contentsOf: f.job.sourceURL)
        bytes[bytes.count - 1] ^= 1
        try bytes.write(to: f.job.sourceURL)
        await mock.finish(.init(200, Data(#"{"text":"已完成的分段"}"#.utf8)))
        do {
            _ = try await task.value
            XCTFail("A replaced source must not produce a final transcript")
        } catch let failure as PipelineExecutionError {
            let dir = try XCTUnwrap(failure.recoveryDirectory)
            let files = try FileManager.default.subpathsOfDirectory(atPath: dir.path)
            XCTAssertTrue(files.contains(RecoveryScanner.partialTranscriptFileName))
            XCTAssertFalse(files.contains { $0.hasSuffix(".mp3") || $0.contains("source-snapshot") })
        }
        let requests = await mock.requests
        XCTAssertEqual(requests.count, 1)
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: root.path).allSatisfy { !$0.hasSuffix(".txt") })
        XCTAssertNil(try OutputPublicationStore(paths: f.paths).recover(job: f.job))
    }

    func testTwoJobsWithSameOutputStemRecoverExactlyTheirOwnPublishedCopies() async throws {
        let root = try TestSupport.makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let f = try await OpenAIFixture(root: root, seconds: 2)
        let other = TranscriptionJob(sourcePath: f.job.sourcePath, snapshot: f.job.snapshot)
        let mock = FixtureOpenAI([.init(200, Data(#"{"text":"第一份成果"}"#.utf8)),
                                  .init(200, Data(#"{"text":"第二份成果"}"#.utf8))])
        let first = try await f.engine.run(job: f.job, openAI: f.grant(mock)) { _ in }
        let frozen = try Data(contentsOf: first.outputURL)
        let second = try await f.engine.run(job: other, openAI: f.grant(mock, job: other)) { _ in }
        XCTAssertNotEqual(first.outputURL, second.outputURL)
        XCTAssertEqual(try Data(contentsOf: first.outputURL), frozen)
        XCTAssertTrue(try String(contentsOf: second.outputURL).contains("第二份成果"))
        let store = OutputPublicationStore(paths: f.paths)
        let recovered = try store.recoverKnownJobs([f.job, other])
        XCTAssertEqual(recovered.map(\.outputPath), [first.outputURL.path, second.outputURL.path])
        XCTAssertEqual(try store.recoverKnownJobs(recovered).map(\.id), [f.job.id, other.id])
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: root.path).filter { $0.hasSuffix(".txt") }.count, 2)
        let requests = await mock.requests
        XCTAssertEqual(requests.count, 2)
    }

    func testLocalDraftReviewRequiresActiveSelectionAndSendsOnlyFinalClip() async throws {
        let root = try TestSupport.makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let f = try await OpenAIFixture(root: root, seconds: 6)
        let model = AppViewModel(paths: f.paths, systemTempRoot: root.appendingPathComponent("Temp"), credentialStore: IsolatedKey())
        await model.waitForCredentialLoading()
        await model.updateOpenAIKey("fixture", action: .session)
        let mock = FixtureOpenAI([try responseFixture(#"{"result":"no_change","items":[]}"#)])
        model.openAITransport = mock
        var options = AppSettings.defaultValue()
        options.backendType = .localQwen
        var job = f.job
        job.snapshot = job.snapshot.withEngineSettings(options)
        let text = "不外送的前文\n選取原句"
        let file = root.appendingPathComponent("local.txt")
        try AtomicFileWriter.writeText(text, to: file)
        job.outputPath = file.path
        job.stage = .completed
        job.evidence = TranscriptEvidence(source: f.scope.identity, text: text, job: job, duration: 6)
        model.read(RecentJobSummary(job: job))
        try await TestSupport.eventually { model.reader?.audio != nil }
        let reader = try XCTUnwrap(model.reader)
        reader.selection = (text as NSString).range(of: "選取原句")
        reader.setRange(AudioRange(0, 5000), label: "手動指定")
        reader.reviewing = true
        reader.reviewing = false
        do {
            _ = try await model.review(reader, id: UUID(), keywords: [], background: "")
            XCTFail()
        } catch { XCTAssertEqual(error as? OpenAIError, .authorization) }
        reader.setRange(AudioRange(2000, 3500), label: "手動指定")
        reader.reviewing = true
        let result = try await model.review(reader, id: UUID(), keywords: [], background: "")
        XCTAssertEqual(result.result, "no_change")
        let requests = await mock.requests
        XCTAssertEqual(requests.count, 1)
        let body = try XCTUnwrap(requests.first?.httpBody)
        let content = String(decoding: body, as: UTF8.self)
        XCTAssertTrue(content.contains("選取原句"))
        for secret in ["不外送的前文", "私人合成背景", "未說的專名", "私人錄音.wav"] {
            XCTAssertFalse(content.contains(secret))
        }
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: body) as? [String: Any])
        let input = try XCTUnwrap(json["input"] as? [[String: Any]])
        let parts = try XCTUnwrap(input.first?["content"] as? [[String: String]])
        let url = try XCTUnwrap(parts.first?["audio_url"])
        let prefix = "data:audio/mpeg;base64,"
        XCTAssertTrue(url.hasPrefix(prefix))
        let mp3 = root.appendingPathComponent("final-clip.mp3")
        try XCTUnwrap(Data(base64Encoded: String(url.dropFirst(prefix.count)))).write(to: mp3)
        let info = try await AudioProbeService(executableURL: f.runtime.ffprobe).probe(mp3)
        XCTAssertEqual(info.duration, 1.5, accuracy: 0.15)
        XCTAssertEqual(try String(contentsOf: file), text)
        reader.reviewing = false
        model.leaveReader()
        await model.stopAllForTermination()
    }

    func testProcessExitDuringOpenAIWork() async throws {
        let env = ProcessInfo.processInfo.environment
        if let child = env["RTT_SYNTHETIC_CHILD"], let scenario = env["RTT_SYNTHETIC_SCENARIO"] {
            let root = URL(fileURLWithPath: child)
            guard root.lastPathComponent.hasPrefix("record-to-text-tests-"),
                  FileManager.default.fileExists(atPath:root.appendingPathComponent("isolated").path) else {
                return XCTFail("Missing isolated child directory")
            }
            // Foundation can ignore TMPDIR on macOS. Refuse to start the
            // synthetic engine unless its actual work root is isolated.
            let base = RecoveryScanner.systemTempJobsRoot().deletingLastPathComponent()
            guard base.standardizedFileURL.path == root.standardizedFileURL.path ||
                    base.lastPathComponent == env["DIRHELPER_USER_DIR_SUFFIX"] else {
                return XCTFail("Missing isolated Darwin temporary directory")
            }
            let f = try await OpenAIFixture(root:root,seconds:6,mode: scenario == "standard" ? .standard : .deep,limit:3)
            var job = f.job
            job.stage = scenario == "review" ? .completed : .transcribing
            if scenario == "review" {
                let original = root.appendingPathComponent("original.txt")
                try AtomicFileWriter.writeText("合成原稿", to: original)
                job.outputPath = original.path
            }
            let store = JobPersistenceStore(ledgerURL:f.paths.jobLedger,recentURL:f.paths.recentJobs)
            try store.write(.init(revision:1,jobs:[job],recentJobs:[],recentHistoryLimit:10))
            let temp = RecoveryScanner.systemTempJobsRoot()
            try AtomicFileWriter.writeText(temp.path,to:root.appendingPathComponent("temp-path"))
            if scenario == "review" {
                let clip = AudioRange(1000,4000)!
                let audio = try await OpenAIAudio.prepareReview(source:job.sourceURL,identity:f.scope.identity,clip:clip,
                                                               runtime:f.runtime,paths:f.paths)
                _ = try await OpenAIClient(key:"fixture",transport:CrashTransport()).review(audio:audio,clip:clip,
                    text:"合成",selection:NSRange(location:0,length:2),keywords:[],background:"")
            } else {
                let ok = scenario == "standard" ? OpenAIReply(200,Data(#"{"text":"已驗證的第一段"}"#.utf8))
                    : try responseFixture(#"{"result":"speech","turns":[{"speaker":"S1","start_ms":0,"end_ms":750,"text":"已驗證的第一段","uncertain":false}]}"#)
                let grant = OpenAIExecution(scope:f.scope,client:.init(key:"fixture",transport:CrashTransport(ok)))
                _ = try await f.engine.run(job:job,openAI:grant) { _ in }
            }
            XCTFail("Did not reach isolated crash point")
            return
        }
        for scenario in ["standard","deep","review"] {
            let root = try TestSupport.makeTemporaryDirectory()
            defer { try? FileManager.default.removeItem(at:root) }
            let paths = ApplicationPaths(root:root.appendingPathComponent("Support"))
            try Data().write(to:root.appendingPathComponent("isolated"))
            let process = Process()
            let bundle = Bundle(for:DevelopmentAcceptanceTests.self).bundleURL
            process.executableURL = URL(fileURLWithPath:"/usr/bin/xcrun")
            process.arguments = ["xctest","-XCTest","RecordToTextCoreTests.DevelopmentAcceptanceTests/testProcessExitDuringOpenAIWork",bundle.path]
            var childEnv = env.filter { ["PATH","HOME","LANG","DEVELOPER_DIR","CFFIXED_USER_HOME"].contains($0.key) }
            childEnv["TMPDIR"] = root.path + "/"
            childEnv["DIRHELPER_USER_DIR_SUFFIX"] = env["DIRHELPER_USER_DIR_SUFFIX"] ?? root.lastPathComponent
            childEnv["RTT_SYNTHETIC_CHILD"] = root.path
            childEnv["RTT_SYNTHETIC_SCENARIO"] = scenario
            process.environment = childEnv
            try process.run()
            while process.isRunning { try await Task.sleep(for:.milliseconds(50)) }
            XCTAssertEqual(process.terminationStatus,73,scenario)
            guard process.terminationStatus == 73 else { return }
            let temp = URL(fileURLWithPath:try String(contentsOf:root.appendingPathComponent("temp-path")))
            let model = AppViewModel(paths:paths,systemTempRoot:temp,credentialStore:IsolatedKey())
            let mock = FixtureOpenAI([])
            model.openAITransport = mock
            await model.waitForCredentialLoading()
            if scenario == "review" {
                let summary = try XCTUnwrap(model.readableJobs.first)
                XCTAssertEqual(summary.stage, .completed)
                XCTAssertEqual(try String(contentsOfFile: XCTUnwrap(summary.outputPath)), "合成原稿")
                XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath:OpenAIAudio.root(paths).path).isEmpty)
            } else {
                let job = try XCTUnwrap(model.jobs.first)
                XCTAssertEqual(job.stage,.interrupted)
                XCTAssertTrue(job.networkRecovery?.resultUnknown == true)
                let work = temp.appendingPathComponent(job.id.uuidString)
                let files = try FileManager.default.subpathsOfDirectory(atPath:work.path)
                XCTAssertFalse(files.contains { $0.hasSuffix("mp3") || $0.contains("request.json") || $0.hasSuffix("source-snapshot") })
                let partial = try XCTUnwrap(job.failure?.partialTranscriptPath)
                XCTAssertTrue(try String(contentsOfFile:partial).contains("已驗證的第一段"))
                let child = try CloudJobContinuation.make(from:job,paths:paths)
                XCTAssertNotNil(child.resumeFromRecoveryDirectory)
            }
            let count = await mock.requests.count
            XCTAssertEqual(count,0)
            await model.stopAllForTermination()
            try await model.flushJobPersistence()

        }
    }

    func testLongReaderSwitchSearchAndSilentPlayback() async throws {
        let root = try TestSupport.makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let f = try await OpenAIFixture(root: root, seconds: 6, silent: true)
        let text = String(repeating: "會議記錄 👩🏾‍💻 ABC\n", count: 40_000)
        var jobs = [RecentJobSummary]()
        for label in ["甲", "乙"] {
            let file = root.appendingPathComponent(label + ".txt")
            try AtomicFileWriter.writeText(text + label, to: file)
            var job = f.job
            job.outputPath = file.path
            job.evidence = TranscriptEvidence(source: f.scope.identity, text: text + label, job: job, duration: 6)
            jobs.append(.init(job: job))
        }
        let model = AppViewModel(paths: f.paths, systemTempRoot: root.appendingPathComponent("Temp"), credentialStore: IsolatedKey())
        await model.waitForCredentialLoading()
        do {
            let warmupPlayer = try AVAudioPlayer(contentsOf: f.job.sourceURL)
            warmupPlayer.volume = 0
            if warmupPlayer.play() {
                try? await TestSupport.eventually { warmupPlayer.currentTime > 0.01 }
                warmupPlayer.stop()
            }
        }
        var durations = [Double](), errors = [Double]()
        for n in 0..<5 {
            let previous = model.reader
            let source = jobs[n % 2]
            model.read(source)
            try await TestSupport.eventually { model.reader?.audio != nil }
            let reader = try XCTUnwrap(model.reader)
            XCTAssertFalse(previous?.playing ?? false)
            XCTAssertTrue(reader.text.hasSuffix(n % 2 == 0 ? "甲" : "乙"))
            for q in ["ABC", "👩🏾‍💻", "會議"] {
                let started = ContinuousClock.now
                reader.query = q
                try await TestSupport.eventually { reader.hits.count == 40_000 }
                durations.append(started.duration(to: .now).secondsValue * 1000)
                reader.jump(-1)
                XCTAssertEqual(reader.selected, q)
            }
            let at = Double(1_000 + n * 500)
            reader.seek(at)
            let started = ContinuousClock.now
            reader.play()
            XCTAssertTrue(reader.playing)
            try await TestSupport.eventually { reader.position > at + 80 }
            let elapsed = started.duration(to: .now).secondsValue * 1000
            let error = abs(reader.position - at - elapsed)
            XCTAssertLessThanOrEqual(error, 250)
            errors.append(error)
        }
        model.leaveReader()
        await model.stopAllForTermination()
        print("Reader sample search_ms=\(durations.sorted()[durations.count / 2]) max_seek_error_ms=\(errors.max() ?? -1)")
    }

    func testReaderSingleFlightAndLateResponse() async throws {
        let root = try TestSupport.makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at:root) }
        let f = try await OpenAIFixture(root:root,seconds:6)
        let model = AppViewModel(paths:f.paths,systemTempRoot:root.appendingPathComponent("temp"),credentialStore:IsolatedKey())
        await model.waitForCredentialLoading()
        await model.updateOpenAIKey("fixture",action:.session)
        model.setSetting(\.outputLocationMode,to:.fixedDirectory)
        model.setSetting(\.defaultOutputDirectory,to:root.path)
        model.selectQuickTranscriptionChoice(.openAIText)
        model.addFiles([f.job.sourceURL])
        var unsafe = f.job
        unsafe.logLines = ["sensitive-token-fixture", "sensitive-background-fixture"]
        let pasted = JobDebugClipboard.dump(unsafe)
        XCTAssertFalse(pasted.contains("sensitive-"))
        XCTAssertFalse(pasted.contains(unsafe.sourcePath))
        let mock = DelayedTransport()
        model.openAITransport = mock
        let file = root.appendingPathComponent("draft.txt")
        try AtomicFileWriter.writeText("合成測試",to:file)
        var job = f.job
        job.outputPath = file.path
        job.evidence = TranscriptEvidence(source:f.scope.identity,text:"合成測試",job:job,duration:6)
        let reader = ReaderSession(job:RecentJobSummary(job:job),document:try ReadingDocument(file:file))
        model.reader = reader
        try await TestSupport.eventually { reader.audio != nil }
        reader.selection = NSRange(location:0,length:2)
        reader.setRange(AudioRange(2000,4000),label:"手動指定")
        reader.reviewing = true
        let task = Task { try await model.review(reader,id:UUID(),keywords:[],background:"") }
        try await TestSupport.eventually { await mock.requests.count == 1 }
        XCTAssertFalse(model.canReview)
        model.startQueuedJobs()
        XCTAssertFalse(model.confirmingAudio)
        do { _ = try await model.review(reader,id:UUID(),keywords:[],background:""); XCTFail() }
        catch { XCTAssertEqual(error as? OpenAIError,.authorization) }
        task.cancel()
        reader.close()
        model.reader = nil
        await mock.finish(try responseFixture(#"{"result":"no_change","items":[]}"#))
        do { _ = try await task.value; XCTFail() } catch {}
        let count = await mock.requests.count
        XCTAssertEqual(count,1)
        XCTAssertNil(model.reviewID)
        XCTAssertEqual(try String(contentsOf:file),"合成測試")
        XCTAssertEqual(model.jobs.first?.stage,.queued)
        await model.stopAllForTermination()
        try await model.flushJobPersistence()
    }
}
