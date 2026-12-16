import XCTest
@testable import RecordToTextCore
@testable import RecordToTextApp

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

    @MainActor
    func testRepeatedReviewsSkipFullFileSHA256AndRejectInPlaceTamper() async throws {
        let root = try TestSupport.makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let f = try await OpenAIFixture(root: root, seconds: 20, mode: .deep)
        let sourceURL = f.job.sourceURL.standardizedFileURL

        final class HashCounter: @unchecked Sendable {
            private let lock = NSLock()
            private var count = 0
            func increment() { lock.withLock { count += 1 } }
            var value: Int { lock.withLock { count } }
        }
        let counter = HashCounter()
        let recordHash: @Sendable (URL) -> Void = { url in
            if url.standardizedFileURL == sourceURL {
                counter.increment()
            }
        }
        FileIntegrity.setSHA256Observer(recordHash)
        LocalContentHasher.setSHA256Observer(recordHash)
        defer {
            FileIntegrity.setSHA256Observer(nil)
            LocalContentHasher.setSHA256Observer(nil)
        }

        let model = AppViewModel(
            paths: f.paths,
            systemTempRoot: root.appendingPathComponent("Temp"),
            credentialStore: IsolatedKey()
        )
        await model.waitForCredentialLoading()
        await model.updateOpenAIKey("fixture", action: .session)
        let mock = FixtureOpenAI(Array(repeating: try responseFixture(#"{"result":"no_change","items":[]}"#), count: 4))
        model.openAITransport = mock

        let text = "前文保留。\n選取覆聽原句。"
        let transcriptURL = root.appendingPathComponent("review-source.txt")
        try AtomicFileWriter.writeText(text, to: transcriptURL)
        var job = f.job
        job.outputPath = transcriptURL.path
        job.stage = .completed
        job.evidence = TranscriptEvidence(source: f.scope.identity, text: text, job: job, duration: 20)

        model.read(RecentJobSummary(job: job))
        try await TestSupport.eventually {
            model.reader?.audio != nil && model.reader?.verifiedAudioSignature != nil
        }
        let reader = try XCTUnwrap(model.reader)
        XCTAssertEqual(counter.value, 1)

        reader.selection = (text as NSString).range(of: "選取覆聽原句。")
        let clips = [
            try XCTUnwrap(AudioRange(0, 15_000)),
            try XCTUnwrap(AudioRange(2_000, 17_000)),
            try XCTUnwrap(AudioRange(5_000, 20_000))
        ]
        for clip in clips {
            reader.setRange(clip, label: "手動指定")
            reader.reviewing = true
            let result = try await model.review(reader, id: UUID(), keywords: [], background: "")
            reader.reviewing = false
            XCTAssertEqual(result.result, "no_change")
        }
        let requestsAfterThree = await mock.requests
        XCTAssertEqual(requestsAfterThree.count, 3)
        XCTAssertEqual(counter.value, 1)

        // Flip 1 byte in-place (preserving file size and inode within the same second).
        let handle = try FileHandle(forUpdating: f.job.sourceURL)
        defer { try? handle.close() }
        let fileSize = try handle.seekToEnd()
        XCTAssertGreaterThan(fileSize, 0)
        try handle.seek(toOffset: fileSize - 1)
        let lastByte = try XCTUnwrap(handle.read(upToCount: 1)?.first)
        try handle.seek(toOffset: fileSize - 1)
        try handle.write(contentsOf: Data([lastByte ^ 1]))
        try handle.synchronize()

        reader.setRange(clips[0], label: "手動指定")
        reader.reviewing = true
        do {
            _ = try await model.review(reader, id: UUID(), keywords: [], background: "")
            XCTFail("Expected tampered audio to be rejected before upload")
        } catch {
            XCTAssertTrue(error is CloudResumeCheckpointError)
        }
        reader.reviewing = false
        let requestsAfterTamper = await mock.requests
        XCTAssertEqual(requestsAfterTamper.count, 3)
        await model.stopAllForTermination()
    }

    @MainActor
    func testReaderSessionUndoDepthCapAndCloseCleanup() throws {
        let root = try TestSupport.makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let transcriptURL = root.appendingPathComponent("undo.txt")
        try AtomicFileWriter.writeText("v0", to: transcriptURL)
        let snapshot = JobSnapshot(
            modelID: "fixture",
            glossaryID: nil,
            glossaryName: nil,
            terms: [],
            prompt: "",
            outputLocationMode: .fixedDirectory,
            outputDirectory: root.path,
            keepRawTranscript: false,
            backendType: .localQwen
        )
        var job = TranscriptionJob(sourcePath: root.appendingPathComponent("missing.wav").path, snapshot: snapshot, stage: .completed)
        job.outputPath = transcriptURL.path
        let document = try ReadingDocument(file: transcriptURL)
        let session = ReaderSession(job: RecentJobSummary(job: job), document: document, edition: nil)

        for step in 1...35 {
            session.change("v\(step)")
        }
        var undoSteps = 0
        while session.canUndo {
            session.undo()
            undoSteps += 1
        }
        XCTAssertEqual(undoSteps, ReaderSession.maxUndoDepth)
        XCTAssertEqual(session.text, "v5")
        XCTAssertFalse(session.canUndo)
        XCTAssertTrue(session.canRedo)

        session.editDraft = "未送出草稿"
        session.hits = [NSRange(location: 0, length: 1)]
        session.close()
        XCTAssertFalse(session.canUndo)
        XCTAssertFalse(session.canRedo)
        XCTAssertTrue(session.editDraft.isEmpty)
        XCTAssertTrue(session.hits.isEmpty)
        XCTAssertNil(session.verifiedAudioSignature)
    }
}
