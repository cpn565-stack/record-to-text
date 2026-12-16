import XCTest
@testable import RecordToTextCore
@testable import RecordToTextApp

final class IsolatedKey: GoogleAIStudioCredentialStoring, @unchecked Sendable {
    func loadAPIKey() throws -> String? { nil }
    func saveAPIKey(_ apiKey: String?) throws {}
}

struct OpenAIFixture {
    let root: URL
    let paths: ApplicationPaths
    let runtime: ResolvedRuntime
    let job: TranscriptionJob
    let scope: OpenAIScope
    let engine: TranscriptionEngine
    func grant(_ mock: FixtureOpenAI, job: TranscriptionJob? = nil) throws -> OpenAIExecution {
        try .init(scope: OpenAIScope(job: job ?? self.job, duration: Double(scope.range.duration)/1000, identity: scope.identity),
                  client:.init(key:"test-secret", transport:mock))
    }
    init(root: URL, seconds: Double, mode: OpenAIMode = .standard, limit: Double = 1200, silent: Bool = false) async throws {
        self.root = root
        paths = ApplicationPaths(root:root.appendingPathComponent("Support"))
        try paths.createDirectories()
        runtime = RuntimeEnvironment.candidate(paths:paths,settings:.defaultValue(developerMode:true),bundledHelperURL:nil)
        for tool in [runtime.ffmpeg,runtime.ffprobe,runtime.opencc] {
            guard FileManager.default.isExecutableFile(atPath:tool.path) else { throw XCTSkip("Requires audio tools") }
        }
        let url = root.appendingPathComponent("私人錄音.wav")
        _ = try await ProcessRunner().run(executableURL:runtime.ffmpeg, arguments:[
            "-nostdin","-loglevel","error","-f","lavfi","-i",silent ? "anullsrc=r=16000:cl=mono" : "sine=frequency=440:sample_rate=16000","-t",String(seconds),url.path])
        var options = OpenAIOptions()
        options.mode = mode
        options.enableDeep = mode == .deep
        options.languages = ["zh","en"]
        let snapshot = JobSnapshot(modelID:"fixture",glossaryID:nil,glossaryName:nil,terms:["未說的專名","ABC","ABC"],
            prompt:"NOT_FOR_TRANSCRIBE",cloudRecordingContext:"私人合成背景",outputLocationMode:.fixedDirectory,
            outputDirectory:root.path,keepRawTranscript:false,backendType:.openAI,
            silenceAwareCloudSegmentation:false).configured(options)
        job = TranscriptionJob(sourcePath:url.path,snapshot:snapshot)
        scope = try OpenAIScope(job:job,duration:seconds,identity: RecordingID(checking:url))
        engine = TranscriptionEngine(runtime:runtime,paths:paths,maximumASRSegmentDuration:limit)
    }
}

final class OpenAIPipelineTests: XCTestCase {
    func testCompletionFollowsOutputVerification() async throws {
        let root = try TestSupport.makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let f = try await OpenAIFixture(root: root, seconds: 3, mode: .deep)
        let response = try responseFixture(#"{"result":"speech","turns":[{"speaker":"S1","start_ms":0,"end_ms":1000,"text":"完成驗證","uncertain":false}]}"#)
        let mock = FixtureOpenAI([response, response])
        for accept in [true, false] {
            var events: [String] = []
            _ = try await f.engine.run(job: f.job, openAI: f.grant(mock), persistCompletion: { result in
                XCTAssertEqual(result.evidence?.endMs, 3000)
                events.append("validated")
                return accept
            }) { update in
                if case .stage(.completed) = update { events.append("completed") }
            }
            XCTAssertEqual(events, accept ? ["validated", "completed"] : ["validated"])
        }
    }

    let reply = OpenAIReply(200, Data(#"{"text":"一開始說 Hello，十點再見。","languages":[{"code":"zh"}],"extra":true}"#.utf8))
    func testSyntheticStandardWireAndPublication() async throws {
        let root = try TestSupport.makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at:root) }
        let f = try await OpenAIFixture(root:root,seconds:4)
        let mock = FixtureOpenAI([reply])
        let result = try await f.engine.run(job:f.job,openAI:f.grant(mock)) { _ in }
        let content = try String(contentsOf:result.outputURL)
        XCTAssertTrue(content.contains("[00:00 - 00:04]"))
        XCTAssertTrue(content.contains("分段時間"))
        XCTAssertTrue(content.contains("Hello"))
        XCTAssertFalse(content.contains("未說的專名"))
        XCTAssertFalse(content.contains("講者"))
        XCTAssertEqual(result.evidence?.source,f.scope.identity)
        XCTAssertEqual(result.cloudDiagnostics?.segments.first?.generationRequestCount, 1)
        XCTAssertEqual(result.cloudDiagnostics?.segments.first?.attempts?.last?.httpStatus, 200)
        let requests = await mock.requests
        XCTAssertEqual(requests.count,1)
        let req = try XCTUnwrap(requests.first)
        XCTAssertEqual(req.url?.path,"/v1/audio/transcriptions")
        let body = String(decoding:try XCTUnwrap(req.httpBody),as:UTF8.self)
        for word in ["gpt-transcribe","name=\"languages[]\"","zh","en","私人合成背景","audio/mpeg","segment-0001.mp3","未說的專名"] {
            XCTAssertTrue(body.contains(word))
        }
        for secret in ["name=\"language\"","NOT_FOR_TRANSCRIBE",root.path,"私人錄音","test-secret"] { XCTAssertFalse(body.contains(secret)) }
        XCTAssertEqual(body.components(separatedBy:"name=\"keywords[]\"").count,3)
        let clip = try await OpenAIAudio.prepareReview(source:f.job.sourceURL,identity:f.scope.identity,
            clip: AudioRange(1500,3000)!,runtime:f.runtime,paths:f.paths)
        XCTAssertGreaterThan(clip.count,100)
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: OpenAIAudio.root(f.paths).path).isEmpty)
    }

    func testSourceSubstitutionAndInvalidKeywords() async throws {
        let root = try TestSupport.makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at:root) }
        let f = try await OpenAIFixture(root:root,seconds:2)
        let mock = FixtureOpenAI([])
        var bytes = try Data(contentsOf:f.job.sourceURL)
        bytes[bytes.count-1] ^= 1
        try bytes.write(to:f.job.sourceURL)
        do { _ = try await f.engine.run(job:f.job,openAI:f.grant(mock)) { _ in }; XCTFail() } catch {}
        let invalid = JobSnapshot(modelID:"fixture",glossaryID:nil,glossaryName:nil,terms:["ok","term\r\nbad"],prompt:"",
            outputLocationMode:.fixedDirectory,outputDirectory:root.path,keepRawTranscript:false,backendType:.openAI)
        XCTAssertThrowsError(try OpenAIScope.validateFields(invalid))
        let requests = await mock.requests
        XCTAssertTrue(requests.isEmpty)
    }

    @MainActor func testQueueRequiresFreshConsentAndKeepsNewJob() async throws {
        let root = try TestSupport.makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at:root) }
        let f = try await OpenAIFixture(root:root,seconds:3)
        let model = AppViewModel(paths:f.paths,systemTempRoot:root,credentialStore:IsolatedKey())
        await model.waitForCredentialLoading()
        model.setSetting(\.showNotificationWhenCompleted, to:false)
        model.setSetting(\.revealInFinderWhenCompleted, to:false)
        model.setSetting(\.openTextWhenCompleted, to:false)
        let mock = FixtureOpenAI([reply])
        model.openAITransport = mock
        await model.updateOpenAIKey("fixture",action:.session)
        model.setSetting(\.outputLocationMode,to:.fixedDirectory)
        model.setSetting(\.defaultOutputDirectory,to:root.path)
        model.selectQuickTranscriptionChoice(.openAIText)
        model.addFiles([f.job.sourceURL])
        XCTAssertEqual(model.jobs.first?.snapshot.backendType,.openAI)
        model.startQueuedJobs()
        try await TestSupport.eventually { !model.batchPreview.isEmpty }
        model.cancelAudioBatch()
        let before = await mock.requests
        XCTAssertEqual(before.count,0)
        model.startQueuedJobs()
        try await TestSupport.eventually { !model.batchPreview.isEmpty }
        let more = root.appendingPathComponent("second.wav")
        try FileManager.default.copyItem(at:f.job.sourceURL,to:more)
        model.addFiles([more])
        model.confirmAudioBatch()
        try await TestSupport.eventually { model.jobs.first?.stage.isTerminal == true }
        XCTAssertEqual(model.jobs.first?.stage,.completed,model.jobs.first?.failure?.userMessage ?? "")
        try await TestSupport.eventually { model.activeJobID == nil && !model.manualDrainRequested }
        XCTAssertTrue(model.batchPreview.isEmpty)
        XCTAssertFalse(model.confirmingAudio)
        XCTAssertEqual(model.jobs.last?.stage, .queued)
        let priorRequests = await mock.requests
        XCTAssertEqual(priorRequests.count, 1)
        // A new file needs its own Start action as well as fresh consent.
        model.startQueuedJobs()
        try await TestSupport.eventually { model.batchPreview.first?.id == model.jobs.last?.id }
        XCTAssertEqual(model.jobs.last?.stage,.queued)
        model.cancelAudioBatch()
        let sent = await mock.requests
        XCTAssertEqual(sent.count,1)
    }
}
