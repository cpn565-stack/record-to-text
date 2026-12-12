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
        let mock = FixtureOpenAI(try (1...5).map { try response("合成發言\($0)",unknown:$0==4) })
        let result = try await f.engine.run(job:f.job,openAI:f.grant(mock)) { _ in }
        let text = try String(contentsOf:result.outputURL)
        for i in 1...5 { XCTAssertEqual(text.components(separatedBy:"合成發言\(i)").count,2) }
        XCTAssertTrue(text.contains("片段 00:15:00.000 · S1"))
        XCTAssertTrue(text.contains("約 01:00:00.300"))
        XCTAssertEqual(result.cloudDiagnostics?.segments.map { $0.timestampReview?.needsReview }, [false,false,false,true,false])
        XCTAssertNotNil(result.cloudDiagnostics?.timestampNotice)
        let requests = await mock.requests
        XCTAssertEqual(requests.count,5)
        for req in requests {
            let body = try XCTUnwrap(req.httpBody)
            let json = try XCTUnwrap(JSONSerialization.jsonObject(with:body) as? [String:Any])
            XCTAssertEqual(json["max_output_tokens"] as? Int,32768)
            XCTAssertEqual(json["instructions"] as? String,AstraTurns.instructions)
            XCTAssertNil(json["previous_response_id"])
            XCTAssertNil(json["tools"])
            XCTAssertEqual((json["input"] as? [Any])?.count,1)
        }
    }

    func testSplitRightFailureOnlyResendsRight() async throws {
        let root = try TestSupport.makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at:root) }
        let f = try await OpenAIFixture(root:root,seconds:990,mode:.deep)
        let truncated = OpenAIReply(200,Data(#"{"status":"incomplete","incomplete_details":{"reason":"max_output_tokens"},"usage":{"total_tokens":11}}"#.utf8))
        let mock = FixtureOpenAI([try response("首段"),truncated,try response("左段"),.init(503,Data()),try response("右段")])
        var job = f.job
        do {
            _ = try await f.engine.run(job:job,openAI:f.grant(mock)) { _ in }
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
    }

    func testBoundaryNestedSchemaAndInvalidTimes() async throws {
        let root = try TestSupport.makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at:root) }
        let f = try await OpenAIFixture(root:root,seconds:2,mode:.deep)
        let snapshot = f.job.snapshot
        let mock = FixtureOpenAI([try response("前"),try response("後")])
        let client = OpenAIClient(key:"test",transport:mock)
        for duration in [899000,900000,901000] {
            do {
                _ = try await client.deep(Data([1]),snapshot:snapshot,range:AudioRange(0,duration)!,budget:.init(limit:.seconds(1)))
                XCTAssertLessThanOrEqual(duration,900000)
            } catch { XCTAssertEqual(duration,901000); XCTAssertEqual(error as? OpenAIError,.size) }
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
