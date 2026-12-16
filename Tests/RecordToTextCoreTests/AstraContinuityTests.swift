import XCTest
@testable import RecordToTextCore

final class AstraContinuityTests: XCTestCase {
    private let words = ["青禾","KPI","AP","Aster","Lin"]

    func testC01C02OnlyOwnUniqueIntroductionSuppliesCandidate() throws {
        let turns = [AstraTurns.Turn(speaker:"S2",start_ms:20,end_ms:500,text:"Aster，你先說。",uncertain:false),
                     .init(speaker:"S1",start_ms:800,end_ms:2500,text:"大家好，我是 Aster。",uncertain:false)]
        let good = AstraSpeakerLink(speaker:"S1",person_id:"P1",turn_index:1,quote:"我是 Aster")
        let nomination = AstraSpeakerLink(speaker:"S2",person_id:"P1",turn_index:0,quote:"Aster，你先說")
        func check(_ links: [AstraSpeakerLink], _ rows: [AstraTurns.Turn]? = nil) -> [AstraCandidate] {
            AstraReferences.candidates(links:links, turns:rows ?? turns, people:["Aster","Lin"])
        }
        XCTAssertEqual(check([good]).first?.row,1)
        XCTAssertTrue(check([nomination]).isEmpty)
        XCTAssertTrue(check([.init(speaker:"S1",person_id:"P1",turn_index:1,quote:"Aster")]).isEmpty)
        XCTAssertTrue(check([good,.init(speaker:"S1",person_id:"P2",turn_index:1,quote:"我是 Aster")]).isEmpty)
        XCTAssertTrue(check([.init(speaker:"S1",person_id:"P1",turn_index:42,quote:"我是 Aster")]).isEmpty)
        for text in ["我不是 Aster。","他說我是 Aster。","我是 Aster。我是 Aster。","我是 Aster 的同事。"] {
            XCTAssertTrue(check([good],[turns[0],.init(speaker:"S1",start_ms:800,end_ms:2500,text:text,uncertain:false)]).isEmpty)
        }
    }

    func testC03C04PriorReferencesUseOnlyApprovedIndices() throws {
        let root = try TestSupport.makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let bounds = AudioRange(0, 30_000)!
        let formatted = try AstraTurnFormatter.formatSegment(
            bounds: bounds,
            timestampNeedsReview: true,
            turns: [
                .init(speaker: 1, startMs: nil, endMs: nil, uncertain: false, body: "青禾 KPI，KPI，APAC。"),
                .init(speaker: 1, startMs: nil, endMs: nil, uncertain: true, body: "Lin Lin Lin。")
            ]
        )
        let segmentTurns = AstraSegmentTurns(bounds: bounds, timestampNeedsReview: true, turns: formatted.entries)
        XCTAssertEqual(AstraReferences.matches(turns: segmentTurns, segmentText: formatted.text, terms: words), [1, 0])

        let txtURL = root.appendingPathComponent("segment-0001.txt")
        let turnsURL = root.appendingPathComponent("segment-0001.turns.json")
        try AtomicFileWriter.writeText(formatted.text, to: txtURL)
        try AtomicFileWriter.write(try JSONEncoder().encode(segmentTurns), to: turnsURL)
        var prior = AudioSegmentRecord(
            segmentIndex: 1,
            segmentCount: 2,
            startSeconds: 0,
            endSeconds: 30,
            audioPath: "",
            outputPath: txtURL.path,
            status: .completed,
            completedEventCount: 1,
            turnsPath: turnsURL.path,
            turnsHash: try FileIntegrity.sha256(of: turnsURL)
        )
        prior.transcriptHash = try FileIntegrity.sha256(of: txtURL)
        let current = AudioSegmentRecord(
            segmentIndex: 2,
            segmentCount: 2,
            startSeconds: 30,
            endSeconds: 60,
            audioPath: "",
            outputPath: root.appendingPathComponent("segment-0002.txt").path
        )
        XCTAssertEqual(try AstraPriorSegment.terms([prior, current], before: 1, vocabulary: words), [1, 0])

        try AtomicFileWriter.write(Data("{}".utf8), to: turnsURL)
        XCTAssertThrowsError(try AstraPriorSegment.terms([prior, current], before: 1, vocabulary: words))

        let refs = AstraReferences(carryTerms: true, people: [3])
        let terms = words + (1...30).map { "K\($0)" }
        let data = try refs.context(terms: terms, recent: Array(0..<terms.count))
        XCTAssertEqual((data["recent_keyword_indexes"] as? [Int])?.count, 24)
        XCTAssertLessThanOrEqual(try JSONSerialization.data(withJSONObject: data).count, 2048)
        XCTAssertThrowsError(try AstraReferences(carryTerms: true, people: Array(0..<9)).context(terms: terms, recent: []))
        XCTAssertThrowsError(try AstraReferences(carryTerms: true, people: [3, 3]).context(terms: terms, recent: []))
        XCTAssertThrowsError(try refs.context(terms: ["short"], recent: []))
    }

    func testStructuredSpeakerRequestNoCrossTrialTerms() async throws {
        let root = try TestSupport.makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at:root) }
        let f = try await OpenAIFixture(root:root,seconds:31,mode:.deep)
        let snapshot = try f.job.snapshot.revisingAstra(profile:.init(promptVersion:2),terms:words,
                                                          references:.init(carryTerms:true,people:[3]))
        let text = #"{"result":"speech","turns":[{"speaker":"S2","start_ms":1,"end_ms":1000,"text":"我是 Aster。","uncertain":false}],"speaker_links":[{"speaker":"S2","person_id":"P1","turn_index":0,"quote":"我是 Aster"}]}"#
        let mock = FixtureOpenAI([try responseFixture(text)])
        let client = OpenAIClient(key:"test",transport:mock)
        let trial = try AstraRequest.transcription(snapshot:snapshot,ms:30000,trial:true,recent:[1])
        let request = try AstraRequest.transcription(snapshot:snapshot,ms:30000,recent:[1])
        XCTAssertTrue(request.format.contains("speaker_links"))
        XCTAssertTrue(String(decoding:request.params,as:UTF8.self).contains("recent_keyword_indexes"))
        XCTAssertFalse(String(decoding:trial.params,as:UTF8.self).contains("recent_keyword_indexes"))
        let result = try await client.transcribeTurns(Data([1]),snapshot:snapshot,range:AudioRange(0,30000)!,
                    request:request,budget:.init(limit:.seconds(2)))
        XCTAssertEqual(result.astraTurns?.turns.first?.candidateName, "Aster")
        XCTAssertEqual(result.timestampReview?.discardedCandidateCount, 0)
        XCTAssertTrue(result.text.contains(" · S1：我是 Aster。"))
    }
}
