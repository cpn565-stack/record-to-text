import XCTest
@testable import RecordToTextCore

func responseFixture(_ text: String) throws -> OpenAIReply {
    let data: [String:Any] = ["status":"completed", "error":NSNull(), "incomplete_details":NSNull(),
        "output":[["type":"reasoning"],["type":"message","role":"assistant","content":[["type":"output_text","text":text]]]],
        "usage":["input_tokens":100,"output_tokens":300,"total_tokens":400,"output_tokens_details":["reasoning_tokens":100]]]
    return .init(200, try JSONSerialization.data(withJSONObject: data))
}

final class AstraReviewTests: XCTestCase {
    let item = #"{"block_id":"b1","original":"十五萬","suggestion":"五十萬","start_ms":11300,"end_ms":13400,"kind":"number","note":"請重聽"}"#
    func load(_ items: String, _ text: String = "十五萬。") async throws -> (AstraReview, URLRequest) {
        let mock = FixtureOpenAI([try responseFixture(#"{"result":"changes","items":["# + items + "]}")])
        let client = OpenAIClient(key:"fixture",transport:mock)
        let full = "私密🥳" + text
        let r = try await client.review(audio: Data([1,2,3]), clip: AudioRange(130000,162000)!, text: full,
            selection: (full as NSString).range(of:text), keywords:["聯絡"],background:"")
        let requests = await mock.requests
        XCTAssertEqual(requests.count,1)
        return (r, try XCTUnwrap(requests.first))
    }
    func testScopedRequestAndOffset() async throws {
        let (r,request) = try await load(item)
        XCTAssertEqual(request.url?.path,"/v1/responses")
        let data = try XCTUnwrap(request.httpBody)
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with:data) as? [String:Any])
        XCTAssertEqual(json["instructions"] as? String,AstraContract.instructions)
        XCTAssertEqual(json["store"] as? Bool,false)
        XCTAssertEqual(json["stream"] as? Bool,true)
        XCTAssertEqual(request.value(forHTTPHeaderField:"Accept"), "text/event-stream")
        XCTAssertEqual(json["max_output_tokens"] as? Int,8192)
        XCTAssertNil(json["previous_response_id"])
        XCTAssertFalse(String(decoding:data,as:UTF8.self).contains("私密"))
        XCTAssertEqual(r.differences.first?.audio,AudioRange(141300,143400))
        XCTAssertEqual(try r.applying([0]),"私密🥳五十萬。")
        XCTAssertEqual(try r.applying([]),"私密🥳十五萬。")
        XCTAssertEqual(r.usage?.totalTokenCount,400)
    }
    func testReviewProtectsSpacedSpeakerLabelsAndTurnTimesEvenForPartialSelections() throws {
        for (label, target) in [
            ("講者 1：", "1"),
            ("  Speaker 12: ", "12"),
            ("片段 00:15:00.000 · S1：", "S1"),
            ("約 00:15:03.500　片段 00:15:00.000 · S1：", "500"),
            ("約 00:15:03.500　講者不明：", "不明")
        ] {
            let text = "[15:00 - 20:00]\n" + label + "十五萬。"
            func review(_ word: String) throws -> AstraReview {
                let edit = AstraReview.Item(block_id: "b1", original: word, suggestion: "五十萬",
                    kind: "number", note: "測試", start_ms: nil, end_ms: nil)
                return try AstraReview(response: .init(result: "changes", items: [edit]),
                    text: text, range: (text as NSString).range(of: word, options: .backwards),
                    clip: AudioRange(900000, 901000)!, usage: nil)
            }
            let blocked = try review(target)
            XCTAssertNil(blocked.differences[0].location, label)
            XCTAssertThrowsError(try blocked.applying([0]), label)
            XCTAssertEqual(try review("十五萬").applying([0]), "[15:00 - 20:00]\n" + label + "五十萬。")
        }
    }

    func testAmbiguousOverlappingAndOutOfBounds() async throws {
        for (input, text) in [(item,"十五萬十五萬"), (item+","+item,"十五萬"), (item.replacingOccurrences(of:"b1",with:"b2"),"十五萬")] {
            let (r,_) = try await load(input,text)
            XCTAssertTrue(r.differences.allSatisfy { $0.location == nil })
            XCTAssertThrowsError(try r.applying([0]))
        }
        let (r,_) = try await load(item.replacingOccurrences(of:"13400",with:"33000"))
        XCTAssertNil(r.differences[0].audio)
        XCTAssertNotNil(r.differences[0].location)
        for bad in [item.replacingOccurrences(of:"11300",with:"false"),item.dropLast() + ",\"extra\":null}",item.replacingOccurrences(of:"\"note\":\"請重聽\"",with:"\"other\":true")] {
            do { _ = try await load(bad); XCTFail() } catch { XCTAssertEqual(error as? OpenAIError,.invalid) }
        }
    }
    func testRejectPartialAndRefusals() {
        for (body,type) in [
            (#"{"status":"completed","output":[{"type":"message","role":"assistant","content":[{"type":"refusal"}]}]}"#,OpenAIError.refusal),
            (#"{"status":"incomplete","incomplete_details":{"reason":"max_output_tokens"}}"#,.size),
            (#"{"status":"completed","output":[]}"#,.empty), ("{",.invalid)] {
            XCTAssertThrowsError(try AstraResponses.unpack(Data(body.utf8))) { XCTAssertEqual($0 as? OpenAIError,type) }
        }
    }
}
