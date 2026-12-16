import Foundation
import XCTest
@testable import RecordToTextCore
@testable import RecordToTextApp

struct AstraReadingFixture {
    static let text = """
    [00:00 - 05:00]
    約 00:00:01.000　片段 00:00:00.000 · S1：先看 Q3。
    約 00:00:02.500　片段 00:00:00.000 · S1：不是 15%，是 50%。
    約 00:00:04.200　片段 00:00:00.000 · S2：〔待確認〕是北區嗎？
    約 00:00:05.000　片段 00:00:00.000 · S2：還是南區？
    約 00:00:06.000　講者不明：我再問問。
    約 00:00:07.000　片段 00:00:00.000 · S1：對，對。
    約 00:00:08.000　片段 00:00:00.000 · S1：我們先把時程確認好。

    [05:00 - 05:30]
    \(TranscriptTimestampValidator.reviewNotice)
    片段 00:05:00.000 · S1：〔待確認〕第二次會議在週四。
    片段 00:05:00.000 · S1：時間再確認。
    """
    let job: RecentJobSummary
    let doc: ReadingDocument
    init(_ root: URL, text: String = Self.text, segments: [CloudSegmentDiagnostic]? = nil,
         startMS: Int = 0, endMS: Int = 330_000) throws {
        let file = root.appendingPathComponent("合成會議_逐字稿.txt")
        try AtomicFileWriter.writeText(text, to: file)
        doc = try ReadingDocument(file: file)
        let diagnostics = segments ?? [
            .init(startSeconds: 0, endSeconds: 300, outcome: .completed),
            .init(startSeconds: 300, endSeconds: 330, outcome: .completed,
                  timestampReview: .init(disposition: .segmentRangeOnly, issues: [.missingIntervals]))]
        var summary = RecentJobSummary(id: UUID(), sourcePath: root.appendingPathComponent("missing.wav").path,
            outputPath: file.path, stage: .completed, startedAt: nil, completedAt: nil,
            modelID: OpenAIMode.deep.rawValue, glossaryName: nil, backendType: .openAI,
            outputCompleteness: .complete,
            cloudDiagnostics: .init(audioDurationSeconds: Double(endMS - startMS) / 1000,
                                    segments: diagnostics, postprocessingSeconds: 0))
        let payload: [String: Any] = [
            "source": ["bytes": 10, "sha256": String(repeating: "a", count: 64)],
            "contract": OpenAIMode.deep.contract, "startMs": startMS, "endMs": endMS,
            "outputHash": doc.version]
        summary.evidence = try JSONDecoder().decode(TranscriptEvidence.self, from: JSONSerialization.data(withJSONObject: payload))
        job = summary
    }
}

final class AstraReadingTests: XCTestCase {
    @MainActor func testC01ManualNamesStayWithinOriginalSegment() async throws {
        let root = try TestSupport.makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at:root) }
        let f = try AstraReadingFixture(root)
        let session = ReaderSession(job:f.job,document:f.doc)
        defer { session.close() }
        let e = try XCTUnwrap(session.edition)
        let key = try XCTUnwrap(e.turns.first?.key)
        session.selection = e.turns[1].display
        try await session.applyNames([key:"青禾"])
        XCTAssertEqual(session.selected,"不是 15%，是 50%。")
        XCTAssertEqual(session.edition?.turns[0].label,"青禾")
        XCTAssertEqual(session.edition?.turns.last?.label,"講者 1")
        session.setReading(false)
        XCTAssertEqual(session.displayText,f.doc.text)
        try await session.applyNames([:])
        XCTAssertEqual(session.displayText,e.text)
        XCTAssertFalse(session.namesPending)
    }

    private func timed(_ root: URL, _ utterances: [(Int, Int, String)], indexed: Bool = true) throws -> AstraReadingFixture {
        let lines = utterances.map { start, _, body in
            "約 \(AudioRange.clock(start))　片段 00:00:00.000 · S1：" + body
        }
        let times = utterances.compactMap { AudioRange($0.0, $0.1) }
        let metadata = TranscriptTimestampReview(disposition:.unchanged, issues:[], astraIntervals: indexed ? times : nil)
        return try AstraReadingFixture(root, text: (["[00:00 - 05:00]"] + lines).joined(separator:"\n"),
            segments: [.init(startSeconds:0, endSeconds:300, outcome:.completed, timestampReview:metadata)], endMS:300000)
    }
    func testRD02JoinLimitsAndUnknownTimestamps() throws {
        let root = try TestSupport.makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at:root) }
        let x = String(repeating:"文",count:119)
        let f = try timed(root,[(0,5000,"開始"),(6200,7000,"繼續"),(8201,8500,"另外"),
                               (8500,9000,"一"),(9100,9300,"二"),(9400,9500,"三"),(9600,9700,"四"),
                               (11000,11200,x),(11250,11400,"五"),(11410,11500,"六")])
        let e = try XCTUnwrap(AstraReadingEdition(job:f.job, document:f.doc))
        XCTAssertTrue(e.text.contains("開始繼續\n\n講者 1：另外一二三\n\n講者 1：四"))
        XCTAssertTrue(e.text.contains(x+"五\n\n講者 1：六"))
        let old = try timed(root, [(0,100,"Hello"),(2000,2100,"world"),(4001,4100,"OK")], indexed:false)
        XCTAssertTrue(try XCTUnwrap(AstraReadingEdition(job:old.job,document:old.doc)).text.contains("Hello world\n\n講者 1：OK"))
    }

    func testRD03NeverJoinOverlapOrMisparseQuotedLabels() throws {
        let root = try TestSupport.makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at:root) }
        let f = try timed(root,[(0,900,"對。"),(600,1250,"對。"),(1300,1550,"原話：〔待確認〕[00:00 - 05:00]")])
        let e = try XCTUnwrap(AstraReadingEdition(job:f.job,document:f.doc))
        XCTAssertEqual(e.questions.count,0)
        XCTAssertTrue(e.text.contains("講者 1：對。\n\n講者 1：對。原話：〔待確認〕[00:00 - 05:00]"))
        for bad in ["多出未標記的一行","約 00:07:00.000　片段 00:00:00.000 · S1：越界",
                    "片段 00:00:00.000 · S1：混合格式","[05:00 - 07:00]"] {
            let other = try AstraReadingFixture(root,text:AstraReadingFixture.text+"\n"+bad)
            XCTAssertNil(AstraReadingEdition(job:other.job,document:other.doc))
        }
        var unknown = f.job
        unknown.evidence = nil
        XCTAssertNil(AstraReadingEdition(job:unknown,document:f.doc))
    }

    @MainActor func testRD04UnicodeAndRepeatedSearchSelectTheSameOriginal() async throws {
        let root = try TestSupport.makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at:root) }
        let phrase = "測試👩🏽‍💻e\u{301}"
        let f = try timed(root, [(1000,1500,phrase),(1600,2100,phrase)])
        let reader = ReaderSession(job:f.job,document:f.doc)
        defer { reader.close() }
        let e = try XCTUnwrap(reader.edition)
        reader.query = phrase
        try await TestSupport.eventually { reader.hits.count == 2 }
        reader.jump(1)
        XCTAssertEqual(reader.selection,e.turns[1].display)
        XCTAssertTrue(reader.prepareOriginal())
        try await TestSupport.eventually { reader.hits.count == 2 }
        XCTAssertEqual(reader.hit,1)
        XCTAssertEqual(reader.selection,e.turns[1].source)
        reader.edit("第二次")
        XCTAssertTrue(reader.dirty)
        reader.setReading(true)
        XCTAssertFalse(reader.isReading)
        XCTAssertTrue(reader.text.hasSuffix("第二次"))
        reader.undo()
        reader.setReading(true)
        reader.selection = NSUnionRange(e.turns[0].display,e.turns[1].display)
        XCTAssertFalse(reader.prepareOriginal())
        XCTAssertFalse(reader.isReading)
        XCTAssertEqual(reader.selection.length,0)
        XCTAssertEqual(reader.text,f.doc.text)
        let crlf = f.doc.text.replacingOccurrences(of:"\n",with:"\r\n")
        try Data(crlf.utf8).write(to:f.doc.file)
        let d = try ReadingDocument(file:f.doc.file)
        XCTAssertEqual(AstraReadingEdition(job:f.job,document:d)?.text,e.text)
    }

    @MainActor func testRD05ExactBoundsUnaffectedByWarningOrSliceOffset() async throws {
        let root = try TestSupport.makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at:root) }
        let text = """
        [45:00 - 50:00]
        約 00:45:12.500　片段 00:45:00.000 · S1：開始

        [50:00 - 50:30]
        \(TranscriptTimestampValidator.reviewNotice)
        片段 00:50:00.000 · S1：〔待確認〕下一段。
        """
        let f = try AstraReadingFixture(root, text:text, segments:[
            .init(startSeconds:2700,endSeconds:3000,outcome:.completed,
                  timestampReview:.init(disposition:.unchanged,issues:[],astraIntervals:[AudioRange(2712500,2714000)!])),
            .init(startSeconds:3000,endSeconds:3030,outcome:.completed,
                  timestampReview:.init(disposition:.segmentRangeOnly,issues:[.missingIntervals]))
        ],startMS:2700000,endMS:3030000)
        let reader = ReaderSession(job:f.job,document:f.doc)
        defer { reader.close() }
        reader.lower = 2700000
        reader.upper = 3030000
        reader.selection = try XCTUnwrap(reader.edition?.turns.first?.display)
        reader.locate()
        XCTAssertEqual(reader.interval,AudioRange(2712500,2714000))
        reader.jumpQuestion(1)
        reader.locate()
        XCTAssertEqual(reader.interval,AudioRange(3000000,3030000))
        XCTAssertFalse(reader.playing)
    }
    @MainActor func testRD01ModesNavigateWithoutEditingOrReplaying() async throws {
        let root = try TestSupport.makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let f = try AstraReadingFixture(root)
        let s = ReaderSession(job: f.job, document: f.doc)
        defer { s.close() }
        XCTAssertTrue(s.isReading)
        XCTAssertEqual(s.edition?.turns.count, 9)
        XCTAssertEqual(s.edition?.questions.count, 2)
        XCTAssertTrue(s.displayText.contains("講者 1：先看 Q3。不是 15%，是 50%。"))
        XCTAssertTrue(s.displayText.contains("講者 2：〔待確認〕是北區嗎？\n\n講者 2：還是南區？"))
        XCTAssertTrue(s.displayText.contains(TranscriptTimestampValidator.reviewNotice))
        XCTAssertTrue(s.displayText.contains("第 2 段") || s.displayText.contains("片段 2"))
        XCTAssertTrue(s.displayText.contains("講者 1：〔待確認〕第二次會議在週四。\n\n講者 1：時間再確認。"))
        s.jumpQuestion(1)
        XCTAssertEqual(s.selected,"是北區嗎？")
        for _ in 0..<20 {
            s.setReading(!s.isReading)
            XCTAssertEqual(s.selected,"是北區嗎？")
        }
        s.jumpQuestion(-1)
        XCTAssertEqual(s.selected,"第二次會議在週四。")
        XCTAssertFalse(s.dirty)
        XCTAssertFalse(s.playing)
        XCTAssertFalse(s.canUndo)
        XCTAssertFalse(s.reviewing)
        XCTAssertEqual(s.text, f.doc.text)
        try f.doc.verify()
    }

    func testRD06ExclusiveExportAndChangedFiles() throws {
        let root = try TestSupport.makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let f = try AstraReadingFixture(root)
        let edition = try XCTUnwrap(AstraReadingEdition(job: f.job, document: f.doc))
        let out = edition.suggestedURL(in: root)
        XCTAssertEqual(out.lastPathComponent,"合成會議_逐字稿_閱讀版.txt")
        try edition.export(to: out)
        XCTAssertEqual(try String(contentsOf: out), edition.text)
        XCTAssertThrowsError(try edition.export(to: out))
        XCTAssertThrowsError(try edition.export(to: f.doc.file))
        let second = edition.suggestedURL(in: root)
        XCTAssertNotEqual(out,second)
        try f.doc.verify()
        try AtomicFileWriter.writeText("外部改檔", to: f.doc.file)
        XCTAssertThrowsError(try edition.export(to: second))
        XCTAssertFalse(FileManager.default.fileExists(atPath:second.path))
        XCTAssertNil(AstraReadingEdition(job:f.job,document:try ReadingDocument(file:f.doc.file)))
    }
}
