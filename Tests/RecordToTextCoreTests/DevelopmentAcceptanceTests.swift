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
    func testProcessExitDuringOpenAIWork() async throws {
        let env = ProcessInfo.processInfo.environment
        if let child = env["RTT_SYNTHETIC_CHILD"], let scenario = env["RTT_SYNTHETIC_SCENARIO"] {
            let root = URL(fileURLWithPath: child)
            guard root.lastPathComponent.hasPrefix("record-to-text-tests-"),
                  FileManager.default.fileExists(atPath:root.appendingPathComponent("isolated").path) else {
                return XCTFail("Missing isolated child directory")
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
