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
}
