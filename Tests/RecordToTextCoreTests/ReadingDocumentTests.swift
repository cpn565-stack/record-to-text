import Foundation
import XCTest
@testable import RecordToTextCore
@testable import RecordToTextApp

final class ReadingDocumentTests: XCTestCase {
    func testTimeCoordinatesAndUnicode() throws {
        let range = try XCTUnwrap(AudioRange(1800000 + 900000, 3600000))
        XCTAssertEqual(range.relative(12500, 13400)?.start, 2712500)
        XCTAssertEqual(AudioRange.clock(3712345), "01:01:52.345")
        let text = "👩🏼‍💻 例句e\u{301} English.3\n例句é ENGLISH.3"
        let ranges = try ReadingDocument.hits("例句é english.3", in: text)
        XCTAssertEqual(ranges.count, 2)
        XCTAssertEqual((text as NSString).substring(with: ranges[1]), "例句é ENGLISH.3")
    }
    @MainActor func testLongSearchDraftHistoryAndExclusiveCopies() async throws {
        let root = try TestSupport.makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let file = root.appendingPathComponent("fixture.txt")
        let content = "[45:12 - 61:02]\n" + String(repeating: "範例文字🥳 訪談\n", count: 40000) + "END"
        try AtomicFileWriter.writeText(content, to: file)
        let doc = try ReadingDocument(file: file)
        XCTAssertEqual(doc.anchors.first?.range.start, 2712000)
        XCTAssertGreaterThan(doc.pages.count, 10)
        let summary = RecentJobSummary(id: UUID(), sourcePath: "missing", outputPath: file.path,
            stage: .completed, startedAt: nil, completedAt: nil, modelID: "fixture", glossaryName: nil)
        let session = ReaderSession(job: summary, document: doc)
        session.query = "範例"
        session.query = "end"
        try await TestSupport.eventually { session.hits.count == 1 }
        XCTAssertEqual(session.selected, "END")
        session.edit("結束")
        XCTAssertTrue(session.text.hasSuffix("結束"))
        XCTAssertLessThan(session.displayRange.length, 25_000)
        XCTAssertTrue(NSLocationInRange(session.text.utf16.count - 1, session.displayRange))
        session.undo()
        XCTAssertFalse(session.dirty)
        session.redo()
        let copy = try doc.saving(session.text)
        let copy2 = try doc.saving(session.text)
        XCTAssertNotEqual(copy, copy2)
        XCTAssertEqual(try String(contentsOf: file), content)
        try AtomicFileWriter.writeText("changed", to: file)
        XCTAssertThrowsError(try doc.saving(session.text))
        session.close()
    }

    @MainActor func testEditingPinsSelectionAndUsesExactUnicodePageOffsets() async throws {
        let root = try TestSupport.makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let file = root.appendingPathComponent("composed.txt")
        let text = "第一句\n第二句 e\u{301}"
        try AtomicFileWriter.writeText(text, to: file)
        let summary = RecentJobSummary(id: UUID(), sourcePath: "missing", outputPath: file.path,
            stage: .completed, startedAt: nil, completedAt: nil, modelID: "fixture", glossaryName: nil)
        let reader = ReaderSession(job: summary, document: try ReadingDocument(file: file))
        defer { reader.close() }
        reader.query = "第一句"
        reader.selection = (text as NSString).range(of: "第二句")
        reader.editing = true
        try await TestSupport.eventually { reader.hits.count == 1 }
        XCTAssertEqual(reader.selected, "第二句")
        reader.editing = false
        reader.query = ""
        reader.selection = (text as NSString).range(of: "e\u{301}")
        reader.edit("é")
        XCTAssertTrue(reader.dirty)
        XCTAssertEqual(NSMaxRange(reader.displayRange), reader.text.utf16.count)
        reader.undo()
        XCTAssertFalse(reader.dirty)
    }

    @MainActor func testReaderJumpsToAbsoluteAstraTurnWithoutReapplyingSliceOffset() async throws {
        let root = try TestSupport.makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let file = root.appendingPathComponent("turn.txt")
        let text = "[45:00 - 50:00]\n約 00:45:12.500　片段 00:45:00.000 · S1：確認時間"
        try AtomicFileWriter.writeText(text, to: file)
        let summary = RecentJobSummary(id: UUID(), sourcePath: "missing", outputPath: file.path,
            stage: .completed, startedAt: nil, completedAt: nil, modelID: OpenAIMode.deep.rawValue,
            glossaryName: nil, backendType: .openAI)
        let reader = ReaderSession(job: summary, document: try ReadingDocument(file: file))
        defer { reader.close() }
        reader.lower = 1_800_000
        reader.upper = 3_600_000
        reader.selection = (text as NSString).range(of: "確認時間")
        reader.locate()
        XCTAssertEqual(reader.position, 2_712_500)
        XCTAssertTrue(reader.origin.contains("約"))
        reader.edit("改寫")
        reader.locate()
        XCTAssertTrue(reader.origin.contains("手動"))
    }
}
