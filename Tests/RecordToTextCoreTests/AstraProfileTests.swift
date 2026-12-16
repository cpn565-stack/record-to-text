import XCTest
@testable import RecordToTextCore
@testable import RecordToTextApp

final class AstraProfileTests: XCTestCase {
    func testE02ReportedReasoningIsOnlyPartOfOutput() throws {
        let data: [String:Any] = ["input_tokens":10,"output_tokens":50,"total_tokens":60,
                                  "output_tokens_details":["reasoning_tokens":23]]
        let usage = try XCTUnwrap(AstraResponses.usage(["usage":data]))
        XCTAssertEqual(usage.thoughtsTokenCount,23)
        XCTAssertEqual(usage.candidatesTokenCount,50)
        XCTAssertEqual(usage.totalTokenCount,60)
        XCTAssertTrue(CloudUsageMetadata.astraSummary(usage).contains("含推理 23"))
        XCTAssertTrue(CloudUsageMetadata.astraSummary(nil).contains("未回報"))
        let partial = AstraResponses.usage(["usage":["output_tokens":false,"total_tokens":60]])
        XCTAssertNil(partial?.candidatesTokenCount)
        XCTAssertTrue(CloudUsageMetadata.astraSummary(partial).contains("部分用量未知"))
    }

    func testE02RecheckAllowanceOnRetry() async throws {
        let rate = OpenAIReply(429,Data(#"{"error":{"code":"rate_limit_exceeded"}}"#.utf8),retryAfter:1)
        let mock = FixtureOpenAI([rate,.init(200,Data())])
        let client = OpenAIClient(key:"test",transport:mock,authorizePost:{
            guard await mock.requests.isEmpty else { throw OpenAIError.authorization }
        },sleep:{ _ in })
        do {
            _ = try await client.send(client.request("responses"),amount:1,budget:.init(),limit:4)
            XCTFail("Revoked during backoff")
        } catch OpenAIError.authorization {}
        let count = await mock.requests.count
        XCTAssertEqual(count,1)
    }

    func testS01S02X01LongClipAndShorterPendingOnly() async throws {
        let root = try TestSupport.makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at:root) }
        let f = try await OpenAIFixture(root:root,seconds:1050,mode:.deep)
        var job = f.job
        job.snapshot = try job.snapshot.revisingAstra(profile:.init(promptVersion:2,effort:"medium",segmentSeconds:600),
            terms:["確認"],references:.init(carryTerms:true))
        let response = try responseFixture(#"{"result":"speech","turns":[{"speaker":"S1","start_ms":100,"end_ms":600,"text":"確認","uncertain":false},{"speaker":"S1","start_ms":301000,"end_ms":302000,"text":"繼續討論。","uncertain":false}]}"#)
        let mock = FixtureOpenAI([response,.init(503,Data()),try success(),try success()])
        do {
            _ = try await f.engine.run(job:job,openAI:f.grant(mock,job:job)) { _ in }
            XCTFail("Expected interruption")
        } catch let failure as PipelineExecutionError {
            XCTAssertEqual(failure.networkRecovery?.completedSegmentCount,1)
            job.stage = .interrupted
            job.networkRecovery = failure.networkRecovery
            job.failure = .init(stage:.transcribing,userMessage:"合成中斷",technicalDetails:"",recoverable:true,
                recoveryDirectory:failure.recoveryDirectory?.path)
        }
        var next = try CloudJobContinuation.make(from:job,paths:f.paths)
        let before = try await OpenAIPreview.prepare(next,paths:f.paths,ffprobe:f.runtime.ffprobe)
        XCTAssertEqual(before.count,1)
        XCTAssertEqual(before.reusing,1)
        next.snapshot.openAI.profile.segmentSeconds = 300
        let shorter = try await OpenAIPreview.prepare(next,paths:f.paths,ffprobe:f.runtime.ffprobe)
        XCTAssertEqual(shorter.reusing,1)
        XCTAssertEqual(shorter.count,2)
        XCTAssertEqual(shorter.ms,450000)
        XCTAssertEqual(shorter.pending.first?.start,600000)
        XCTAssertEqual(shorter.pending.last?.end,1050000)
        XCTAssertEqual(shorter.pending.first?.end,shorter.pending.last?.start)
        XCTAssertTrue(shorter.pending.allSatisfy { $0.duration <= 300000 })
        var incompatible = next
        incompatible.snapshot.openAI.profile.effort = "high"
        do {
            _ = try await OpenAIPreview.prepare(incompatible,paths:f.paths,ffprobe:f.runtime.ffprobe)
            XCTFail("Cannot mix reasoning in the same checkpoint")
        } catch is CloudResumeCheckpointError {}
        let grant = OpenAIExecution(scope:shorter.scope,client:.init(key:"test",transport:mock),pending:shorter.pending)
        let result = try await TranscriptionEngine(runtime:f.runtime,paths:f.paths).run(job:next,openAI:grant) { _ in }
        XCTAssertEqual(result.cloudDiagnostics?.segments.filter { $0.outcome == .completed }.map(\.reusedFromCheckpoint),[true,false,false])
        let txt = try String(contentsOf:result.outputURL)
        XCTAssertTrue(txt.contains("約 00:05:01.000　片段 00:00:00.000 · S1"))
        XCTAssertEqual(txt.components(separatedBy:"繼續討論").count,2)
        let savedIndex = try XCTUnwrap(AstraTurnIndexStore(paths: f.paths).load(jobID: next.id))
        XCTAssertEqual(savedIndex.segments.count, 3)
        var completedJob = next
        completedJob.stage = .completed
        completedJob.outputPath = result.outputURL.path
        completedJob.outputCompleteness = .complete
        completedJob.evidence = result.evidence
        completedJob.cloudDiagnostics = result.cloudDiagnostics
        let doc = try ReadingDocument(file: result.outputURL)
        XCTAssertNotNil(AstraReadingEdition(job: RecentJobSummary(job: completedJob), document: doc, index: savedIndex))
        let sent = await mock.requests
        XCTAssertEqual(sent.count,4)
    }

    func testG01G02ExplicitBoundariesAndLimits() throws {
        let phrase = "青禾 星橋 OKR 北辰"
        XCTAssertEqual(TermParser.parse(phrase),[phrase])
        XCTAssertEqual(TermParser.possibleWords("青禾\t星橋　OKR 北辰"),["青禾","星橋","OKR","北辰"])
        for name in ["專案 A","Q3 Review","One Team One Goal"] { XCTAssertEqual(TermParser.possibleWords(name),[]) }
        let saved = "青禾 星橋 北辰"
        XCTAssertEqual(TermParser.entries(saved,preserving:[saved]),[saved])
        XCTAssertEqual(TermParser.entries(saved,splitChinese:false),[saved])
        XCTAssertEqual(TermParser.parse(saved),["青禾","星橋","北辰"])
        XCTAssertEqual(TermParser.parse("APAC Sales\r\n \r\nKPI,OKR,OKR,okr"),["APAC Sales","KPI","OKR","okr"])
        let p = try PromptBuilder.build(commonTerms:["A"],glossaryTerms:["A","B"],temporaryTerms:["B","A"])
        XCTAssertEqual(p.terms,["A","B"])
        XCTAssertEqual(p.sources,[["共用","指定","暫用"],["指定","暫用"]])
        let max = (0..<500).map(String.init)
        XCTAssertNoThrow(try PromptBuilder.build(commonTerms:max,glossaryTerms:max,temporaryTerms:[]))
        XCTAssertThrowsError(try PromptBuilder.build(commonTerms:max,glossaryTerms:[],temporaryTerms:["501"]))
        let word = String(repeating:"文",count:8000)
        XCTAssertNoThrow(try PromptBuilder.build(commonTerms:[word],glossaryTerms:[word],temporaryTerms:[]))
        XCTAssertThrowsError(try PromptBuilder.build(commonTerms:[word],glossaryTerms:["多"],temporaryTerms:[]))
    }

    private func success() throws -> OpenAIReply {
        try responseFixture(#"{"result":"speech","turns":[{"speaker":"S1","start_ms":50,"end_ms":500,"text":"不是 15%，是 50%。","uncertain":false}]}"#)
    }

    func testA01E01RequestsUseMatchingProfileAndVerifiedTerms() async throws {
        let root = try TestSupport.makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at:root) }
        let f = try await OpenAIFixture(root:root,seconds:30,mode:.deep)
        for effort in ["low","medium","high"] {
            var snapshot = f.job.snapshot
            let profile = AstraProfile(promptVersion:2, effort:effort, segmentSeconds:600)
            snapshot.openAI.profile = profile
            let actual = try JSONDecoder().decode(JobSnapshot.self, from: JSONEncoder().encode(snapshot))
            XCTAssertEqual(actual.openAI.profile,profile)
            let mock = FixtureOpenAI([try success(), try success()])
            let client = OpenAIClient(key:"test",transport:mock)
            for trial in [true,false] {
                let request = try AstraRequest.transcription(snapshot:actual, ms:30000,trial:trial)
                let response = try await client.transcribeTurns(Data([1]),snapshot:actual,range: AudioRange(0,30000)!,
                    request:request,budget:.init(limit:.seconds(5)))
                XCTAssertTrue(response.text.contains("不是 15%，是 50%。"))
                XCTAssertEqual(response.astraTurns?.turns.first?.startMs, 50)
                XCTAssertEqual(response.astraTurns?.turns.first?.endMs, 500)
            }
            let sent = await mock.requests
            XCTAssertEqual(sent.count,2)
            for wire in sent {
                let data = try XCTUnwrap(wire.httpBody)
                let o = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String:Any])
                XCTAssertEqual((o["reasoning"] as? [String:String])?["effort"],effort)
                let instructions = try XCTUnwrap(o["instructions"] as? String)
                XCTAssertTrue(instructions.contains("否定"))
                XCTAssertTrue(instructions.contains("台灣標準繁體"))
                XCTAssertFalse(instructions.contains("私人合成背景"))
                XCTAssertEqual(o["max_output_tokens"] as? Int,32768)
                let message = try XCTUnwrap((o["input"] as? [[String:Any]])?.first)
                let text = try XCTUnwrap((message["content"] as? [[String:String]])?.last?["text"])
                let fields = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String:Any])
                XCTAssertEqual(fields["keywords"] as? [String],["未說的專名","ABC"])
                XCTAssertEqual(fields["background"] as? String,actual.cloudRecordingContext)
            }
            let review = try AstraRequest(.review,ms:30000,context:[:])
            XCTAssertEqual(review.effort,"low")
            XCTAssertEqual(review.maxOutput,8192)
            XCTAssertEqual(review.instructions,AstraContract.instructions)
        }
    }

    func testE01LegacyAndFutureSettingsAndChangedCheckpoint() async throws {
        let legacy = try JSONDecoder().decode(OpenAIOptions.self,
            from:Data(#"{"mode":"gpt-6.3-astra","enableDeep":true,"languages":[]}"#.utf8))
        XCTAssertEqual(legacy.profile,AstraProfile())
        let root = try TestSupport.makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at:root) }
        let f = try await OpenAIFixture(root:root,seconds:30,mode:.deep)
        var job = f.job
        let previous = CheckpointOrigin(job:job,source:f.scope.identity)
        job.snapshot.openAI.profile = .init(promptVersion:2,effort:"medium",segmentSeconds:300)
        XCTAssertFalse(previous.matchesProfile(job.snapshot))
        let origin = CheckpointOrigin(job:job,source:f.scope.identity)
        XCTAssertTrue(origin.matchesProfile(job.snapshot))
        job.snapshot.openAI.profile.effort = "high"
        XCTAssertFalse(origin.matchesProfile(job.snapshot))
        job.snapshot.openAI.profile.effort = "unknown"
        XCTAssertThrowsError(try OpenAIScope(job:job,duration:30,identity:f.scope.identity))
        XCTAssertThrowsError(try AstraRequest.transcription(snapshot:job.snapshot,ms:30000))
        XCTAssertEqual(try JSONDecoder().decode(JobSnapshot.self,from:JSONEncoder().encode(job.snapshot)).openAI.profile.effort,"unknown")
    }

    func testS01EachLimitAndPreviewCounts() async throws {
        let root = try TestSupport.makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at:root) }
        let f = try await OpenAIFixture(root:root,seconds:30,mode:.deep)
        for length in [300,600,900] {
            var job = f.job
            job.snapshot.openAI.profile = .init(promptVersion:2,effort:"low",segmentSeconds:length)
            let count = try OpenAIScope(job:job,duration:1620,identity:f.scope.identity).count
            XCTAssertEqual(count,[300:6,600:3,900:2][length])
            for delta in [-1,0,1] {
                let ms = length*1000 + delta
                let scope = try OpenAIScope(job:job,duration:Double(ms)/1000,identity:f.scope.identity)
                XCTAssertEqual(scope.count,delta == 1 ? 2 : 1)
                if delta == 1 { XCTAssertThrowsError(try AstraRequest.transcription(snapshot:job.snapshot,ms:ms)) }
                else { XCTAssertNoThrow(try AstraRequest.transcription(snapshot:job.snapshot,ms:ms)) }
            }
            XCTAssertThrowsError(try AstraRequest.transcription(snapshot:job.snapshot,ms:30001,trial:true))
        }
    }
}
