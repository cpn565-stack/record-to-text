import Foundation
import XCTest
@testable import RecordToTextApp
@testable import RecordToTextCore

private struct OfflineCleanupCredentials: GoogleAIStudioCredentialStoring {
    func loadAPIKey() throws -> String? { nil }
    func saveAPIKey(_ apiKey: String?) throws { XCTFail("Unexpected credential write") }
}

@MainActor
final class CheckpointCleanupTests: XCTestCase {
    static func writeV1(in directory: URL) throws -> URL {
        let folder = LocalChunkCheckpoint.directory(in: directory)
        try FileManager.default.createDirectory(
            at: folder,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )
        let file = folder.appendingPathComponent("segment-0001-of-0001.chunks.json")
        try Data("""
        {"schemaVersion":1,"fingerprint":"\(String(repeating: "a", count: 64))","totalChunks":2,
         "completedChunks":[{"index":0,"text":"測試片段","containsSkippedAudio":false}]}
        """.utf8).write(to: file)
        return file
    }

    private static func model(_ paths: ApplicationPaths, _ temp: URL) async throws -> AppViewModel {
        let model = AppViewModel(paths: paths, systemTempRoot: temp, credentialStore: OfflineCleanupCredentials(),
                                 openAIStore: OfflineCleanupCredentials())
        await model.waitForCredentialLoading()
        model.refreshRecoveryScan()
        try await TestSupport.eventually { !model.isRecoveryScanRunning }
        XCTAssertFalse(model.isRecoveryScanRunning)
        return model
    }

    // Reconstruct a pending CleanupDirectory approval (including one for a protected
    // checkpoint directory that CleanupDirectory.init? now refuses) to verify replay
    // never deletes protected directories while still cleaning unreferenced orphans.
    private static func legacyApproval(
        _ item: RecoveryScanItem,
        paths: ApplicationPaths,
        temp: URL?
    ) throws -> CleanupDirectory {
        if let current = CleanupDirectory(item, paths: paths, temp: temp) {
            return current
        }
        let directory = URL(fileURLWithPath: item.directoryPath, isDirectory: true)
        let record: [String: Any] = [
            "path": item.directoryPath,
            "jobID": directory.lastPathComponent,
            "kind": "orphaned",
            "partial": false,
            "digest": LocalDigest.sha256(item.directoryPath)
        ]
        return try JSONDecoder().decode(CleanupDirectory.self, from: JSONSerialization.data(withJSONObject: record))
    }

    func testR19V1OnlyAndOldJournal() async throws {
        let root = try TestSupport.makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let paths = ApplicationPaths(root: root.appendingPathComponent("support"))
        try paths.createDirectories()
        let directory = paths.tempRecovery.appendingPathComponent(UUID().uuidString)
        let file = try Self.writeV1(in: directory)
        let original = root.appendingPathComponent("synthetic.wav")
        try Data(repeating: 0, count: 128).write(to: original)
        try await Self.checkCleanup(paths: paths, checkpoints: [(directory, file)], source: original)
    }

    static func checkCleanup(paths: ApplicationPaths, checkpoints: [(URL, URL)], source: URL) async throws {
        let fm = FileManager.default
        let temp = paths.root.appendingPathComponent("isolated-temp")
        let final = source.deletingLastPathComponent().appendingPathComponent("existing.txt")
        try Data("synthetic-final".utf8).write(to: final)
        let files = checkpoints.map { $0.1 } + [source, final]
        func hashes() -> [String] { files.map { (try? FileIntegrity.sha256(of: $0)) ?? "missing" } }
        let before = hashes()
        XCTAssertFalse(before.contains("missing"))
        let orphan = paths.tempRecovery.appendingPathComponent(UUID().uuidString)
        try fm.createDirectory(at: orphan, withIntermediateDirectories: true)
        let current = try await model(paths, temp)
        for (directory, _) in checkpoints {
            XCTAssertTrue(
                LocalChunkCheckpoint.containsUsableV1Checkpoint(in: directory)
                    || LocalCheckpointValidator.containsUsableCheckpointV2(in: directory)
            )
            for name in [RecoveryScanner.recoveryJSONFileName, RecoveryScanner.partialTranscriptFileName] {
                XCTAssertFalse(fm.fileExists(atPath: directory.appendingPathComponent(name).path))
            }
            let item = try XCTUnwrap(current.recoveryScanReport?.items.first { $0.jobID?.uuidString == directory.lastPathComponent })
            XCTAssertEqual(item.kind, .recoverable)
            XCTAssertTrue(item.hasPartialTranscript)
            let preview = try RecoveryScanner.localPartialText(item, paths: paths, systemTempRoot: temp)
            XCTAssertTrue(preview.contains("不完整"))
            XCTAssertTrue(preview.contains(directory == checkpoints.first?.0 ? "測試片段" : "leaf@0"))
            XCTAssertNil(CleanupDirectory(item, paths: paths, temp: temp))
        }
        current.requestBulkCleanupNonRecoverable()
        XCTAssertTrue(current.isBulkCleanupConfirmationPresented)
        XCTAssertEqual(current.bulkCleanupCount, 1)
        current.confirmBulkCleanupNonRecoverable()
        try await TestSupport.eventually { !fm.fileExists(atPath: orphan.path) && !current.isUnsuccessfulCleanupRunning }
        print("R19 bulk count=\(checkpoints.count) before=\(before) after=\(hashes()) orphan=removed")
        XCTAssertEqual(hashes(), before)
        await current.stopAllForTermination()
        try await current.flushJobPersistence()

        guard hashes() == before else { return }
        let leftover = paths.tempRecovery.appendingPathComponent(UUID().uuidString)
        try fm.createDirectory(at: leftover, withIntermediateDirectories: true)
        let legacy = try RecoveryScanner.scan(paths: paths, systemTempRoot: temp).items.map {
            try legacyApproval($0, paths: paths, temp: temp)
        }
        XCTAssertEqual(legacy.count, checkpoints.count + 1)
        var snapshot = PersistenceSnapshot(revision: 80, jobs: [], recentJobs: [], recentHistoryLimit: 10)
        snapshot.pendingCleanup = CleanupIntent(revision: 80, records: [], remaining: legacy)
        let store = JobPersistenceStore(ledgerURL: paths.jobLedger, recentURL: paths.recentJobs)
        try store.write(snapshot)
        let reopened = try await model(paths, temp)
        XCTAssertEqual(reopened.pendingCleanup?.remaining, legacy)
        await reopened.reconcileCleanup()
        XCTAssertFalse(fm.fileExists(atPath: leftover.path))
        XCTAssertNil(reopened.pendingCleanup)
        XCTAssertNil(try store.recover()?.pendingCleanup)
        await reopened.reconcileCleanup()
        print("R19 replay count=\(checkpoints.count) after=\(hashes()) orphan=removed")
        XCTAssertEqual(hashes(), before)
        for (directory, _) in checkpoints {
            XCTAssertTrue(
                LocalChunkCheckpoint.containsUsableV1Checkpoint(in: directory)
                    || LocalCheckpointValidator.containsUsableCheckpointV2(in: directory)
            )
            let row = try XCTUnwrap(RecoveryScanner.scan(paths: paths, systemTempRoot: temp).items.first {
                $0.jobID?.uuidString == directory.lastPathComponent
            })
            XCTAssertFalse(try RecoveryScanner.localPartialText(row, paths: paths, systemTempRoot: temp).isEmpty)
        }
        await reopened.stopAllForTermination()
        try await reopened.flushJobPersistence()
        try await checkBackupRoundTrip(paths, checkpoints: checkpoints)
    }

    func testR19JustBeforeDeleteAndReferencedOwner() async throws {
        let root = try TestSupport.makeTemporaryDirectory()
        let fm = FileManager.default
        defer { try? fm.removeItem(at: root) }
        let paths = ApplicationPaths(root: root.appendingPathComponent("support"))
        try paths.createDirectories()
        let dirs = (0..<5).map { _ in paths.tempRecovery.appendingPathComponent(UUID().uuidString) }
        for dir in dirs { try fm.createDirectory(at: dir, withIntermediateDirectories: true) }
        let model = try await Self.model(paths, root.appendingPathComponent("temp"))
        model.requestBulkCleanupNonRecoverable()
        XCTAssertEqual(model.bulkCleanupCount, 5)
        let file = try Self.writeV1(in: dirs[0])
        try fm.moveItem(at: dirs[1], to: root.appendingPathComponent("parked"))
        try fm.createDirectory(at: dirs[1], withIntermediateDirectories: true)
        let snapshot = JobSnapshot(modelID: "fixture", glossaryID: nil, glossaryName: nil, terms: [], prompt: "",
            outputLocationMode: .fixedDirectory, outputDirectory: root.path, keepRawTranscript: false)
        var job = TranscriptionJob(sourcePath: root.appendingPathComponent("s.wav").path, snapshot: snapshot)
        job.checkpointOwnerID = UUID(uuidString: dirs[2].lastPathComponent)
        job.resumeFromRecoveryDirectory = dirs[3].path
        model.installSnapshotFixture(jobs: [job], activeJobID: nil)
        model.confirmBulkCleanupNonRecoverable()
        try await TestSupport.eventually { !fm.fileExists(atPath: dirs[4].path) && !model.isUnsuccessfulCleanupRunning }
        XCTAssertTrue(fm.fileExists(atPath: file.path))
        for directory in dirs.prefix(4) { XCTAssertTrue(fm.fileExists(atPath: directory.path)) }
        await model.stopAllForTermination()
        try await model.flushJobPersistence()
    }

    func testR19AmbiguousRootOrUnknownDataCannotBeApproved() throws {
        let fm = FileManager.default
        let root = try TestSupport.makeTemporaryDirectory()
        defer { try? fm.removeItem(at: root) }
        let paths = ApplicationPaths(root: root.appendingPathComponent("support"))
        let temp = root.appendingPathComponent("temp")
        try paths.createDirectories()
        let dir = paths.tempRecovery.appendingPathComponent(UUID().uuidString)
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        let file = dir.appendingPathComponent("unknown-progress.bin")
        try Data([1, 2, 3]).write(to: file)
        let item = try XCTUnwrap(RecoveryScanner.scan(paths: paths, systemTempRoot: temp).items.first)
        XCTAssertEqual(item.retention, .unverified)
        XCTAssertNil(CleanupDirectory(item, paths: paths, temp: temp))
        let alias = root.appendingPathComponent("alias")
        try fm.createSymbolicLink(at: alias, withDestinationURL: paths.root)
        let other = ApplicationPaths(root: alias)
        XCTAssertTrue(RecoveryScanner.scan(paths: other, systemTempRoot: temp).items.isEmpty)
        XCTAssertTrue(fm.fileExists(atPath: file.path))
    }

    func testR19KnownRecoveryMetadataCannotAuthorizeUnknownProgress() async throws {
        let fm = FileManager.default
        let root = try TestSupport.makeTemporaryDirectory()
        defer { try? fm.removeItem(at: root) }
        let paths = ApplicationPaths(root: root.appendingPathComponent("support"))
        try paths.createDirectories()
        let temp = root.appendingPathComponent("temp")
        let id = UUID()
        let dir = paths.tempRecovery.appendingPathComponent(id.uuidString)
        try fm.createDirectory(at: dir, withIntermediateDirectories: false)
        let metadata = RecoveryScanner.RecoveryMetadata(schemaVersion: 1, jobID: id,
            sourcePath: root.appendingPathComponent("synthetic.wav").path,
            failureStage: "failed", createdAt: Date(), technicalError: "fixture")
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        try encoder.encode(metadata).write(to: dir.appendingPathComponent("recovery.json"))
        try Data([0]).write(to: dir.appendingPathComponent("normalized.wav"))
        let progress = dir.appendingPathComponent("unrecognized-progress.json")
        try Data("{}".utf8).write(to: progress)
        let model = try await Self.model(paths, temp)
        let row = try XCTUnwrap(model.recoveryScanReport?.items.first { $0.jobID == id })
        XCTAssertEqual(row.kind, .recoverable)
        XCTAssertEqual(row.retention, .unverified)
        XCTAssertNil(CleanupDirectory(row, paths: paths, temp: temp))
        model.requestUnsuccessfulCleanup()
        try await TestSupport.eventually { !model.isPreparingUnsuccessfulCleanup }
        model.includePartialTranscripts = true
        XCTAssertEqual(model.unsuccessfulCleanupPreview.recoveryDirectoryCount, 0)
        let result = await model.cleanUpUnsuccessfulJobsAndResidualFiles()
        XCTAssertEqual(result.deletedDirectories, 0)
        XCTAssertTrue(fm.fileExists(atPath: progress.path))
        await model.stopAllForTermination()
        try await model.flushJobPersistence()
    }

    func testR19UnreadableCheckpointAliasesAndLeaseStayOutOfCleanup() async throws {
        let fm = FileManager.default
        let root = try TestSupport.makeTemporaryDirectory()
        defer { try? fm.removeItem(at: root) }
        let paths = ApplicationPaths(root: root.appendingPathComponent("support"))
        try paths.createDirectories()
        let temp = root.appendingPathComponent("temp")
        let dirs = (0..<6).map { _ in paths.tempRecovery.appendingPathComponent(UUID().uuidString) }
        for dir in dirs { try fm.createDirectory(at: dir, withIntermediateDirectories: true) }
        let progress = try Self.writeV1(in: dirs[0])
        try Data("{}".utf8).write(to: progress)
        let outside = root.appendingPathComponent("outside")
        let external = try Self.writeV1(in: outside)
        let digest = try FileIntegrity.sha256(of: external)
        try fm.createSymbolicLink(at: LocalChunkCheckpoint.directory(in: dirs[1]),
                                  withDestinationURL: external.deletingLastPathComponent())
        let alias = paths.tempRecovery.appendingPathComponent(UUID().uuidString)
        try fm.createSymbolicLink(at: alias, withDestinationURL: outside)
        try fm.linkItem(at: external, to: dirs[2].appendingPathComponent("recovery.json"))
        try Data("invalid".utf8).write(to: dirs[3].appendingPathComponent("recovery.json"))
        let lease = try PrivateJobLease.acquire(dirs[4])
        defer { withExtendedLifetime(lease) {} }
        let model = try await Self.model(paths, temp)
        let items = try XCTUnwrap(model.recoveryScanReport?.items)
        XCTAssertEqual(items.filter { $0.retention == .unverified }.count, 5)
        XCTAssertEqual(items.filter { $0.retention == .inUse }.count, 1)
        XCTAssertEqual(model.cleanableRecoveryItemCount, 1)
        for item in items where item.retention != nil {
            XCTAssertFalse(item.hasPartialTranscript)
            XCTAssertThrowsError(try RecoveryScanner.localPartialText(item, paths: paths, systemTempRoot: temp))
            XCTAssertThrowsError(try RecoveryScanner.deleteItem(item, paths: paths, systemTempRoot: temp))
        }
        model.requestUnsuccessfulCleanup()
        try await TestSupport.eventually { !model.isPreparingUnsuccessfulCleanup }
        model.includePartialTranscripts = true
        XCTAssertEqual(model.unsuccessfulCleanupPreview.recoveryDirectoryCount, 1)
        let result = await model.cleanUpUnsuccessfulJobsAndResidualFiles()
        XCTAssertEqual(result.deletedDirectories, 1)
        XCTAssertFalse(fm.fileExists(atPath: dirs[5].path))
        XCTAssertTrue(fm.fileExists(atPath: alias.path))
        XCTAssertEqual(try FileIntegrity.sha256(of: external), digest)
        for dir in dirs.prefix(5) { XCTAssertTrue(fm.fileExists(atPath: dir.path)) }
        await model.stopAllForTermination()
        try await model.flushJobPersistence()
    }

    func testR19LateProgressAndReplacementAfterConfirmation() async throws {
        let fm = FileManager.default
        let root = try TestSupport.makeTemporaryDirectory()
        defer { try? fm.removeItem(at: root) }
        let paths = ApplicationPaths(root: root.appendingPathComponent("support"))
        try paths.createDirectories()
        let temp = root.appendingPathComponent("temp")
        let dirs = (0..<3).map { _ in paths.tempRecovery.appendingPathComponent(UUID().uuidString) }
        for dir in dirs { try fm.createDirectory(at: dir, withIntermediateDirectories: true) }
        let seed = root.appendingPathComponent("new-progress")
        let seedFile = try Self.writeV1(in: seed)
        let digest = try FileIntegrity.sha256(of: seedFile)
        let parked = root.appendingPathComponent("parked")
        // The writer is reached only after confirmation and the second scan.
        let armed = root.appendingPathComponent("armed")
        let model = AppViewModel(paths: paths, systemTempRoot: temp, credentialStore: OfflineCleanupCredentials(),
            jobLedgerSaveOverride: { _ in
                guard fm.fileExists(atPath: armed.path) else { return }
                try fm.removeItem(at: armed)
                try fm.moveItem(at: LocalChunkCheckpoint.directory(in: seed), to: LocalChunkCheckpoint.directory(in: dirs[0]))
                try fm.moveItem(at: dirs[1], to: parked)
                try fm.createDirectory(at: dirs[1], withIntermediateDirectories: true)
            })
        await model.waitForCredentialLoading()
        model.refreshRecoveryScan()
        try await TestSupport.eventually { !model.isRecoveryScanRunning }
        model.requestBulkCleanupNonRecoverable()
        XCTAssertEqual(model.bulkCleanupCount, 3)
        try await model.flushJobPersistence()
        try Data().write(to: armed)
        model.confirmBulkCleanupNonRecoverable()
        try await TestSupport.eventually { !fm.fileExists(atPath: dirs[2].path) && !model.isUnsuccessfulCleanupRunning }
        XCTAssertNil(model.pendingCleanup)
        XCTAssertTrue(fm.fileExists(atPath: parked.path))
        XCTAssertTrue(fm.fileExists(atPath: dirs[1].path))
        let saved = LocalChunkCheckpoint.directory(in: dirs[0]).appendingPathComponent(seedFile.lastPathComponent)
        XCTAssertEqual(try FileIntegrity.sha256(of: saved), digest)
        XCTAssertTrue(model.alert?.message.contains("跳過 2 個") == true)
        await model.stopAllForTermination()
        try await model.flushJobPersistence()
    }

    func testR19LegacyIntentRechecksLateReferenceAndCurrentChain() async throws {
        let root = try TestSupport.makeTemporaryDirectory()
        let fm = FileManager.default
        defer { try? fm.removeItem(at: root) }
        let paths = ApplicationPaths(root: root.appendingPathComponent("support"))
        try paths.createDirectories()
        let temp = root.appendingPathComponent("temp")
        let ids = (0..<4).map { _ in UUID() }
        let dirs = ids.map { paths.tempRecovery.appendingPathComponent($0.uuidString) }
        for dir in dirs { try fm.createDirectory(at: dir, withIntermediateDirectories: true) }
        let legacy = try RecoveryScanner.scan(paths: paths, systemTempRoot: temp).items.map {
            try Self.legacyApproval($0, paths: paths, temp: temp)
        }
        let snapshot = JobSnapshot(modelID: "fixture", glossaryID: nil, glossaryName: nil, terms: [], prompt: "",
            outputLocationMode: .fixedDirectory, outputDirectory: root.path, keepRawTranscript: false)
        var child = TranscriptionJob(sourcePath: root.appendingPathComponent("s.wav").path, snapshot: snapshot, stage: .failed)
        child.failure = JobFailure(stage: .failed, userMessage: "fixture", technicalDetails: "", recoverable: true,
                                   recoveryDirectory: dirs[0].path)
        var other = TranscriptionJob(sourcePath: root.appendingPathComponent("other.wav").path, snapshot: snapshot, stage: .failed)
        other.checkpointOwnerID = ids[1]
        other.continuationParentJobID = ids[2]
        var saved = PersistenceSnapshot(revision: 82, jobs: [child, other], recentJobs: [], recentHistoryLimit: 10)
        saved.pendingCleanup = CleanupIntent(revision: 81, records: [], remaining: legacy)
        let store = JobPersistenceStore(ledgerURL: paths.jobLedger, recentURL: paths.recentJobs)
        try store.write(saved)
        let model = try await Self.model(paths, temp)
        await model.reconcileCleanup()
        for dir in dirs.prefix(3) { XCTAssertTrue(fm.fileExists(atPath: dir.path)) }
        XCTAssertFalse(fm.fileExists(atPath: dirs[3].path))
        XCTAssertNil(try store.recover()?.pendingCleanup)
        await model.stopAllForTermination()
        try await model.flushJobPersistence()
    }

    func testR19RawCheckpointBackupStillRedactsNestedCredentialFields() throws {
        let root = try TestSupport.makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let paths = ApplicationPaths(root: root.appendingPathComponent("support"))
        try paths.createDirectories()
        try JSONRepository<AppSettings>(url: paths.settings).save(
            AppSettings(schemaVersion: 1, defaultOutputDirectory: root.path)
        )
        let owner = UUID().uuidString
        let folder = paths.tempRecovery.appendingPathComponent(owner)
            .appendingPathComponent(LocalChunkCheckpoint.directoryName, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let name = "legacy.chunks.json"
        let bytes = Data(#"{"nested":[{"openAIAPIKey":"synthetic-value","safe":42}]}"#.utf8)
        try bytes.write(to: folder.appendingPathComponent(name))
        try UpgradeGuard.prepare(paths)
        let copy = paths.root.appendingPathComponent(UpgradeGuard.folder)
            .appendingPathComponent("Temp-Recovery/\(owner)/\(LocalChunkCheckpoint.directoryName)/\(name)")
        XCTAssertEqual(try Data(contentsOf: copy), Data(#"{"nested":[{"safe":42}]}"#.utf8))
        XCTAssertEqual(try Data(contentsOf: folder.appendingPathComponent(name)), bytes)
    }

    func testUpgradeGuardSkipsSchemaBackupWhenAlreadyOnCurrentSchema() throws {
        let root = try TestSupport.makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let paths = ApplicationPaths(root: root.appendingPathComponent("support"))
        try paths.createDirectories()
        try JSONRepository<AppSettings>(url: paths.settings).save(AppSettings(defaultOutputDirectory: root.path))
        try JobPersistenceStore(journalURL: paths.jobJournal).write(
            .init(revision: 1, jobs: [], recentJobs: [], recentHistoryLimit: 10)
        )
        try UpgradeGuard.prepare(paths)
        XCTAssertFalse(
            FileManager.default.fileExists(atPath: paths.root.appendingPathComponent(UpgradeGuard.folder).path)
        )
    }

    func testCleanupDirectoryUsesLightweightLstatWithoutReadingFileContents() throws {
        let fm = FileManager.default
        let root = try TestSupport.makeTemporaryDirectory()
        defer { try? fm.removeItem(at: root) }
        let paths = ApplicationPaths(root: root.appendingPathComponent("support"))
        try paths.createDirectories()
        let temp = root.appendingPathComponent("temp")

        let jobID = UUID()
        let dir = paths.tempRecovery.appendingPathComponent(jobID.uuidString)
        let segments = dir.appendingPathComponent(RecoveryScanner.segmentsDirectoryName, isDirectory: true)
        try fm.createDirectory(at: segments, withIntermediateDirectories: true)
        let unreadableText = segments.appendingPathComponent("segment-0001.txt")
        try Data("cannot-be-read".utf8).write(to: unreadableText)
        try fm.setAttributes([.posixPermissions: 0o000], ofItemAtPath: unreadableText.path)
        defer { try? fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: unreadableText.path) }

        let item = RecoveryScanItem(
            jobID: jobID,
            location: .tempRecovery,
            kind: .orphaned,
            directoryPath: dir.path,
            summary: "fixture",
            detail: "fixture",
            hasNormalizedWAV: false,
            hasRecoveryJSON: false,
            hasSegmentManifest: false,
            recognizedFileNames: [RecoveryScanner.segmentsDirectoryName],
            unknownEntryNames: []
        )
        let approved = try XCTUnwrap(CleanupDirectory(item, paths: paths, temp: temp))
        XCTAssertTrue(approved.partial, "Unreadable .txt inside segments/ must still mark partial without reading file bytes")

        // Nested directory outside segments/ must be rejected.
        let unexpectedDir = dir.appendingPathComponent("unexpected-nested", isDirectory: true)
        try fm.createDirectory(at: unexpectedDir, withIntermediateDirectories: true)
        XCTAssertNil(CleanupDirectory(item, paths: paths, temp: temp))
        try fm.removeItem(at: unexpectedDir)

        // Nested directory inside segments/ must be rejected.
        let nestedInSegments = segments.appendingPathComponent("deep", isDirectory: true)
        try fm.createDirectory(at: nestedInSegments, withIntermediateDirectories: true)
        XCTAssertNil(CleanupDirectory(item, paths: paths, temp: temp))
        try fm.removeItem(at: nestedInSegments)
        XCTAssertEqual(CleanupDirectory(item, paths: paths, temp: temp)?.partial, true)
    }

    private static func checkBackupRoundTrip(_ paths: ApplicationPaths, checkpoints: [(URL, URL)]) async throws {
        let fm = FileManager.default
        let rollback = ApplicationPaths(root: paths.root.deletingLastPathComponent().appendingPathComponent("rollback"))
        try rollback.createDirectories()
        for (directory, _) in checkpoints {
            try fm.copyItem(at: directory, to: rollback.tempRecovery.appendingPathComponent(directory.lastPathComponent))
        }
        try JSONRepository<AppSettings>(url: rollback.settings).save(
            AppSettings(schemaVersion: 1, defaultOutputDirectory: rollback.root.path)
        )
        let store = JobPersistenceStore(journalURL: rollback.jobJournal)
        try store.write(.init(revision: 31, jobs: [], recentJobs: [], recentHistoryLimit: 5))
        try UpgradeGuard.prepare(rollback)
        let index = rollback.root.appendingPathComponent(UpgradeGuard.folder).appendingPathComponent("backup-index.json")
        let signature = try FileIntegrity.sha256(of: index)
        try UpgradeGuard.prepare(rollback)
        XCTAssertEqual(try FileIntegrity.sha256(of: index), signature)
        try store.write(.init(revision: 32, jobs: [], recentJobs: [], recentHistoryLimit: 5))
        let script = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().appendingPathComponent("scripts/restore-reader-backup.py")
        let result = try await ProcessRunner().run(executableURL: URL(fileURLWithPath: "/usr/bin/python3"),
            arguments: [script.path, "--root", rollback.root.path, "--restore"], timeout: 20)
        XCTAssertEqual(result.terminationStatus, 0)
        XCTAssertEqual(try store.recover()?.revision, 31)
        for (directory, file) in checkpoints {
            let copy = rollback.tempRecovery.appendingPathComponent(directory.lastPathComponent)
            XCTAssertTrue(
                LocalChunkCheckpoint.containsUsableV1Checkpoint(in: copy)
                    || LocalCheckpointValidator.containsUsableCheckpointV2(in: copy)
            )
            let relative = file.path.dropFirst(directory.path.count + 1)
            XCTAssertEqual(try FileIntegrity.sha256(of: file), try FileIntegrity.sha256(of: copy.appendingPathComponent(String(relative))))
        }
    }
}
