import Darwin
import Foundation
import XCTest
@testable import RecordToTextApp
@testable import RecordToTextCore

private struct ExportTestCredentials: GoogleAIStudioCredentialStoring {
    func loadAPIKey() throws -> String? { nil }
    func saveAPIKey(_ apiKey: String?) throws { XCTFail("Unexpected credential write") }
}

final class AstraReadingExportTests: XCTestCase {
    @MainActor func testRD06DiskFullOrCancellationLeavesNoPublishedOrTemporaryFile() throws {
        let root = try TestSupport.makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let f = try AstraReadingFixture(root)
        let edition = try XCTUnwrap(AstraReadingEdition(job: f.job, document: f.doc, index: f.index))
        let dest = edition.suggestedURL(in: root)
        for stage in ["temporaryCreated", "beforeRename"] {
            for failure in [POSIXError(.ENOSPC), CocoaError(.fileWriteOutOfSpace), CancellationError()] as [Error] {
                XCTAssertThrowsError(try edition.export(to: dest) { current in
                    if current == stage { throw failure }
                }) { error in
                    if failure is CancellationError {
                        XCTAssertTrue(error is CancellationError)
                    } else {
                        XCTAssertTrue(ReaderSession.exportFailure(error).contains("空間不足"))
                    }
                }
                try f.doc.verify()
                XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: root.path), [f.doc.file.lastPathComponent])
            }
        }
    }

    func testRD06LateSourceChangeOrDestinationCollisionDoesNotPublish() throws {
        let root = try TestSupport.makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let f = try AstraReadingFixture(root)
        let edition = try XCTUnwrap(AstraReadingEdition(job: f.job, document: f.doc, index: f.index))
        let dest = edition.suggestedURL(in: root)
        let other = Data("其他程序新建的內容".utf8)
        XCTAssertThrowsError(try edition.export(to: dest) { stage in
            if stage == "beforeRename" { try other.write(to: dest, options: .withoutOverwriting) }
        }) { error in
            guard case AtomicFileWriterError.destinationExists = error else { return XCTFail("\(error)") }
        }
        try f.doc.verify()
        XCTAssertEqual(try Data(contentsOf: dest), other)
        let second = edition.suggestedURL(in: root)
        XCTAssertThrowsError(try edition.export(to: second) { stage in
            if stage == "beforeRename" { try other.write(to: f.doc.file, options: .atomic) }
        }) { error in
            guard case ReaderError.changed = error else { return XCTFail("\(error)") }
        }
        XCTAssertEqual(try Data(contentsOf: f.doc.file), other)
        XCTAssertEqual(try Data(contentsOf: dest), other)
        XCTAssertEqual(Set(try FileManager.default.contentsOfDirectory(atPath: root.path)),
                       [f.doc.file.lastPathComponent, dest.lastPathComponent])
    }

    func testRD06NoWriteAccessReportsPermissionsAndKeepsOriginal() throws {
        let root = try TestSupport.makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let f = try AstraReadingFixture(root)
        let edition = try XCTUnwrap(AstraReadingEdition(job: f.job, document: f.doc, index: f.index))
        let folder = root.appendingPathComponent("locked")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        XCTAssertEqual(chmod(folder.path, 0o500), 0)
        defer { _ = chmod(folder.path, 0o700) }
        let dest = edition.suggestedURL(in: folder)
        XCTAssertThrowsError(try edition.export(to: dest)) { error in
            guard case AtomicFileWriterError.posix(_, let code) = error else { return XCTFail("\(error)") }
            XCTAssertTrue([EACCES, EPERM].contains(code), "Unexpected errno \(code)")
        }
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: folder.path), [])
        try f.doc.verify()
    }

    func testRD06DoesNotRecreateVanishedFolderOrRejectLegalLongFilename() throws {
        let root = try TestSupport.makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let f = try AstraReadingFixture(root)
        let edition = try XCTUnwrap(AstraReadingEdition(job: f.job, document: f.doc, index: f.index))
        let folder = root.appendingPathComponent("gone")
        XCTAssertThrowsError(try edition.export(to: edition.suggestedURL(in: folder)))
        XCTAssertFalse(FileManager.default.fileExists(atPath: folder.path))
        let dest = root.appendingPathComponent(String(repeating: "a", count: 240) + ".txt")
        try edition.export(to: dest)
        XCTAssertEqual(try Data(contentsOf: dest), Data(edition.text.utf8))
        try f.doc.verify()
    }

    @MainActor func testRD06CloseBlockedUntilDraftAndExportAreResolvedAndRetryIsLocal() async throws {
        let root = try TestSupport.makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let f = try AstraReadingFixture(root)
        let supportPaths = ApplicationPaths(root: root.appendingPathComponent("Support"))
        try f.writeIndex(to: supportPaths)
        let model = AppViewModel(paths: supportPaths,
                                 systemTempRoot: root.appendingPathComponent("temp"),
                                 credentialStore: ExportTestCredentials())
        await model.waitForCredentialLoading()
        let transport = AstraLostConnection()
        model.openAITransport = transport
        model.read(f.job)
        try await TestSupport.eventually { model.reader?.edition != nil }
        let session = try XCTUnwrap(model.reader)
        let edition = try XCTUnwrap(session.edition)
        session.editDraft = "尚未套用的選文"
        session.editing = true
        XCTAssertFalse(model.mayLeaveReader())
        session.editing = false
        session.reviewing = true
        XCTAssertFalse(model.mayLeaveReader())
        session.reviewing = false
        let key = try XCTUnwrap(edition.turns.first?.key)
        try await session.applyNames([key: "青禾"])
        let taken = edition.suggestedURL(in: root)
        try Data("不能覆蓋".utf8).write(to: taken)
        session.showingExport = true
        session.exportReading(to: taken)
        XCTAssertTrue(session.saving)
        model.leaveReader()
        XCTAssertTrue(model.reader === session)
        try await TestSupport.eventually { !session.saving }
        XCTAssertTrue(session.showingExport, "Retain destination and filename for retry")
        XCTAssertNotNil(session.exportError)
        XCTAssertTrue(session.namesPending)
        XCTAssertTrue(session.savedNames.isEmpty)
        XCTAssertEqual(try String(contentsOf: taken), "不能覆蓋")
        let dest = edition.suggestedURL(in: root)
        session.exportReading(to: dest)
        let extra = root.appendingPathComponent("extra.txt")
        session.exportReading(to: extra)
        try await TestSupport.eventually { !session.saving }
        XCTAssertFalse(session.showingExport)
        XCTAssertNil(session.exportError)
        XCTAssertFalse(session.namesPending)
        XCTAssertEqual(try String(contentsOf: dest), session.displayText)
        XCTAssertFalse(FileManager.default.fileExists(atPath: extra.path))
        try f.doc.verify()
        model.leaveReader()
        XCTAssertNil(model.reader)
        let count = await transport.sent
        XCTAssertEqual(count, 0)
        await model.stopAllForTermination()
    }
}
