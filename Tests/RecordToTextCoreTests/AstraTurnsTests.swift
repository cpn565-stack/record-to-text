import XCTest
@testable import RecordToTextCore

final class AstraTurnsTests: XCTestCase {
    private func response(_ label: String, unknown: Bool = false) throws -> OpenAIReply {
        try responseFixture("""
        {"result":"speech","turns":[
          {"speaker":"S1","start_ms":50,"end_ms":500,"text":"\(label)","uncertain":false},
          {"speaker":"S2","start_ms":\(unknown ? "null" : "300"),"end_ms":\(unknown ? "null" : "800"),"text":"嗯","uncertain":true}]}
        """)
    }
    func testLongRecordingAndOverlaps() async throws {
        let root = try TestSupport.makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at:root) }
        let f = try await OpenAIFixture(root:root,seconds:3602,mode:.deep)
        XCTAssertEqual(f.scope.count, 13)
        let mock = FixtureOpenAI(try (1...13).map { try response("合成發言[\($0)]",unknown:$0==4) })
        let result = try await f.engine.run(job:f.job,openAI:f.grant(mock)) { _ in }
        let text = try String(contentsOf:result.outputURL)
        for i in 1...13 { XCTAssertEqual(text.components(separatedBy:"合成發言[\(i)]").count,2) }
        XCTAssertTrue(text.contains("片段 00:05:00.000 · S1"))
        XCTAssertTrue(text.contains("約 01:00:00.300"))
        XCTAssertEqual(result.cloudDiagnostics?.segments.map { $0.timestampReview?.needsReview }, (1...13).map { $0 == 4 })
        XCTAssertNotNil(result.cloudDiagnostics?.timestampNotice)
        let requests = await mock.requests
        XCTAssertEqual(requests.count,13)
        for req in requests {
            let body = try XCTUnwrap(req.httpBody)
            let json = try XCTUnwrap(JSONSerialization.jsonObject(with:body) as? [String:Any])
            XCTAssertEqual(json["max_output_tokens"] as? Int,32768)
            XCTAssertEqual(json["stream"] as? Bool,true)
            XCTAssertEqual(json["store"] as? Bool,false)
            XCTAssertEqual(req.value(forHTTPHeaderField:"Accept"), "text/event-stream")
            XCTAssertEqual(json["instructions"] as? String,AstraTurns.instructions)
            XCTAssertNil(json["previous_response_id"])
            XCTAssertNil(json["tools"])
            XCTAssertEqual((json["input"] as? [Any])?.count,1)
        }
    }

    func testSplitRightFailureOnlyResendsRight() async throws {
        try await splitRight(references:false)
    }

    func testC05SplitRightRestoresOnlyCommittedIndices() async throws {
        try await splitRight(references:true)
    }

    private func splitRight(references: Bool) async throws {
        let root = try TestSupport.makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at:root) }
        let f = try await OpenAIFixture(root:root,seconds:390,mode:.deep)
        let truncated = OpenAIReply(200,Data(#"{"status":"incomplete","incomplete_details":{"reason":"max_output_tokens"},"usage":{"total_tokens":11}}"#.utf8))
        let mock = FixtureOpenAI([try response("首段"),truncated,try response("左段"),.init(503,Data()),try response("右段")])
        var job = f.job
        if references {
            job.snapshot = try job.snapshot.revisingAstra(profile:.init(promptVersion:2),
                terms:["首段","左段","右段","嗯"],references:.init(carryTerms:true))
        }
        do {
            _ = try await f.engine.run(job:job,openAI:f.grant(mock,job:job)) { _ in }
            XCTFail()
        } catch let failure as PipelineExecutionError {
            XCTAssertEqual(failure.networkRecovery?.resultUnknown,true)
            XCTAssertEqual(failure.networkRecovery?.completedSegmentCount,2)
            job.stage = .interrupted
            job.networkRecovery = failure.networkRecovery
            job.failure = .init(stage:.transcribing,userMessage:"合成錯誤",technicalDetails:"",recoverable:true,
                recoveryDirectory:failure.recoveryDirectory?.path)
        }
        let encoded = try JSONEncoder().encode(job)
        let recovered = try JSONDecoder().decode(TranscriptionJob.self,from:encoded)
        let next = try CloudJobContinuation.make(from:recovered,paths:f.paths)
        XCTAssertNotNil(next.resumeFromRecoveryDirectory)
        let engine = TranscriptionEngine(runtime:f.runtime,paths:f.paths)
        let result = try await engine.run(job:next,openAI:f.grant(mock,job:next)) { _ in }
        let history = try XCTUnwrap(result.cloudDiagnostics?.segments)
        XCTAssertEqual(history.filter { $0.outcome == .split && $0.reusedFromCheckpoint }.count, 1)
        XCTAssertEqual(history.filter { $0.outcome == .completed }.map(\.reusedFromCheckpoint), [true,true,false])
        let text = try String(contentsOf:result.outputURL)
        for word in ["首段","左段","右段"] { XCTAssertEqual(text.components(separatedBy:word).count,2) }
        let requests = await mock.requests
        XCTAssertEqual(requests.count,5)
        if references {
            let observed = try requests.map { req -> [Int] in
                let json = try XCTUnwrap(JSONSerialization.jsonObject(with:XCTUnwrap(req.httpBody)) as? [String:Any])
                let message = try XCTUnwrap((json["input"] as? [[String:Any]])?.first)
                let data = try XCTUnwrap((message["content"] as? [[String:String]])?.last?["text"])
                let fields = try XCTUnwrap(JSONSerialization.jsonObject(with:Data(data.utf8)) as? [String:Any])
                return (fields["continuity"] as? [String:Any])?["recent_keyword_indexes"] as? [Int] ?? []
            }
            XCTAssertEqual(observed,[[],[0],[0],[1,0],[1,0]])
        }
    }

    func testBoundaryNestedSchemaAndInvalidTimes() async throws {
        let root = try TestSupport.makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at:root) }
        let f = try await OpenAIFixture(root:root,seconds:2,mode:.deep)
        let snapshot = f.job.snapshot
        let mock = FixtureOpenAI([try response("前"),try response("後")])
        let client = OpenAIClient(key:"test",transport:mock)
        for duration in [299000,300000,300001,899000,900000,901000] {
            do {
                _ = try await client.deep(Data([1]),snapshot:snapshot,range:AudioRange(0,duration)!,budget:.init(limit:.seconds(1)))
                XCTAssertLessThanOrEqual(duration,300000)
            } catch { XCTAssertGreaterThan(duration,300000); XCTAssertEqual(error as? OpenAIError,.size) }
        }
        let range = AudioRange(2700000,3600000)!
        let turns = [
            AstraTurns.Turn(speaker:"姓名",start_ms:299500,end_ms:302500,text:"長句跨界",uncertain:false),
            .init(speaker:"S2",start_ms:301000,end_ms:303000,text:"插話",uncertain:false)]
        let result = try AstraTurns.render(.init(result:"speech",turns:turns),range:range,snapshot:snapshot)
        XCTAssertFalse(result.review.needsReview)
        XCTAssertFalse(result.text.contains("姓名"))
        XCTAssertEqual(result.text.components(separatedBy:"長句跨界").count,2)
        XCTAssertTrue(result.text.contains("[50:00 - 55:00]"))
        let invalid = try AstraTurns.render(.init(result:"speech",turns:turns.reversed()),range:range,snapshot:snapshot)
        XCTAssertTrue(invalid.review.needsReview)
        XCTAssertThrowsError(try AstraTurns.render(.init(result:"no_speech",turns:[]),range:range,snapshot:snapshot))
        XCTAssertThrowsError(try AstraTurns.render(.init(result:"speech",turns:[]),range:range,snapshot:snapshot))
    }
}
