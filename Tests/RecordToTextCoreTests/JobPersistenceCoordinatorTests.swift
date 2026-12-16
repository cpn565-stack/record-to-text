import Darwin
import XCTest
@testable import RecordToTextCore

final class JobPersistenceCoordinatorTests: XCTestCase {
    func testCoalescingAndStaleSubmissions() async throws {
        let writer = RevisionRecorder()
        let coordinator = JobPersistenceCoordinator(writer: { snapshot in
            Thread.sleep(forTimeInterval: 0.02)
            writer.append(snapshot.revision)
        })
        for revision in 1...100 {
            await coordinator.submit(PersistenceSnapshot(revision: UInt64(revision), jobs: [], recentJobs: [], recentHistoryLimit: 10), urgency: .coalescible)
        }
        try await coordinator.flush(throughRevision: 100)
        await coordinator.submit(PersistenceSnapshot(revision: 1, jobs: [], recentJobs: [], recentHistoryLimit: 10), urgency: .critical)
        try await coordinator.flush(throughRevision: 100)
        XCTAssertEqual(writer.values.last, 100)
        XCTAssertLessThan(writer.values.count, 5)
    }

    @MainActor
    func testSlowWriterLeavesMainActorResponsiveAndCriticalWaits() async throws {
        let recorder = RevisionRecorder()
        let coordinator = JobPersistenceCoordinator(writer: { snapshot in
            Thread.sleep(forTimeInterval: 0.5)
            recorder.append(snapshot.revision)
        })
        let start = ContinuousClock.now
        await coordinator.submit(.init(revision: 1, jobs: [], recentJobs: [], recentHistoryLimit: 10), urgency: .critical)
        try await Task.sleep(for: .milliseconds(30))
        XCTAssertLessThan(start.duration(to: .now), .milliseconds(200))
        XCTAssertTrue(recorder.values.isEmpty, "Receipt cannot be durable yet")
        for revision in 2...100 {
            await coordinator.submit(.init(revision: UInt64(revision), jobs: [], recentJobs: [], recentHistoryLimit: 10), urgency: .coalescible)
        }
        try await coordinator.flush(throughRevision: 100)
        XCTAssertEqual(recorder.values, [1, 100])
    }

    func testCrashMatrixNeverResurrectsDeletedJob() throws {
        let env = ProcessInfo.processInfo.environment
        if let dirPath = env["RTT_PERSISTENCE_CRASH_DIR"],
           let crashPoint = env["RTT_PERSISTENCE_CRASH_POINT"]
        {
            let directory = URL(fileURLWithPath: dirPath, isDirectory: true)
            let store = JobPersistenceStore(
                journalURL: directory.appendingPathComponent("job-journal.json"),
                checkpoint: { if $0 == crashPoint { Darwin._exit(73) } }
            )
            do {
                try store.write(.init(revision: 2, jobs: [], recentJobs: [], recentHistoryLimit: 10))
                Darwin.exit(0)
            } catch {
                Darwin.exit(74)
            }
        }

        let bundlePath = Bundle(for: JobPersistenceCoordinatorTests.self).bundleURL.path
        for crashPoint in ["beforeJournal", "journal-temporaryCreated", "journal-beforeRename", "afterJournal"] {
            let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            defer { try? FileManager.default.removeItem(at: directory) }
            let paths = ApplicationPaths(root: directory)
            let snapshot = JobSnapshot(modelID: "fixture", glossaryID: nil, glossaryName: nil, terms: [], prompt: "fixture", outputLocationMode: .fixedDirectory, outputDirectory: directory.path, keepRawTranscript: false)
            let job = TranscriptionJob(sourcePath: "/fixture.wav", snapshot: snapshot)
            let store = JobPersistenceStore(journalURL: paths.jobJournal)
            try store.write(.init(revision: 1, jobs: [job], recentJobs: [], recentHistoryLimit: 10))
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/usr/bin/xcrun")
            process.arguments = [
                "xctest", "-XCTest",
                "RecordToTextCoreTests.JobPersistenceCoordinatorTests/testCrashMatrixNeverResurrectsDeletedJob",
                bundlePath
            ]
            var childEnv = env.filter { ["PATH", "HOME", "LANG", "DEVELOPER_DIR", "CFFIXED_USER_HOME", "TMPDIR", "DIRHELPER_USER_DIR_SUFFIX"].contains($0.key) }
            childEnv["RTT_PERSISTENCE_CRASH_DIR"] = directory.path
            childEnv["RTT_PERSISTENCE_CRASH_POINT"] = crashPoint
            process.environment = childEnv
            try process.run()
            process.waitUntilExit()
            XCTAssertEqual(process.terminationStatus, 73, crashPoint)
            let recovered = try XCTUnwrap(store.recover())
            let expected: UInt64 = ["beforeJournal", "journal-temporaryCreated", "journal-beforeRename"].contains(crashPoint) ? 1 : 2
            XCTAssertEqual(recovered.revision, expected, crashPoint)
            XCTAssertEqual(recovered.jobs.count, expected == 1 ? 1 : 0, crashPoint)
            XCTAssertFalse(FileManager.default.fileExists(atPath: paths.jobLedger.path))
            XCTAssertFalse(FileManager.default.fileExists(atPath: paths.recentJobs.path))
            XCTAssertFalse(FileManager.default.fileExists(atPath: directory.appendingPathComponent("job-journal.previous.json").path))
        }
    }

    func testPersistenceFixtureBenchmarks() async throws {
        for count in [10, 100, 1000] {
            let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            defer { try? FileManager.default.removeItem(at: directory) }
            let snapshot = JobSnapshot(modelID: "fixture", glossaryID: nil, glossaryName: nil, terms: [], prompt: "fixture", outputLocationMode: .fixedDirectory, outputDirectory: directory.path, keepRawTranscript: false)
            let jobs = (0..<count).map { index in
                var job = TranscriptionJob(sourcePath: "/fixture-\(index).wav", snapshot: snapshot)
                job.logLines = (0..<400).map { "工作 \(index) 紀錄 \($0)：正在處理音訊；此為效能測試資料。" }
                return job
            }
            let store = JobPersistenceStore(ledgerURL: directory.appendingPathComponent("job-ledger.json"), recentURL: directory.appendingPathComponent("recent-jobs.json"))
            let coordinator = JobPersistenceCoordinator(writer: { try store.write($0) })
            for revision in 1...3 {
                let start = ContinuousClock.now
                let input = PersistenceSnapshot(revision: UInt64(revision), jobs: jobs, recentJobs: [], recentHistoryLimit: 1000)
                await coordinator.submit(input, urgency: .critical)
                let submit = start.duration(to: .now).secondsValue * 1000
                try await coordinator.flush(throughRevision: UInt64(revision))
                let total = start.duration(to: .now).secondsValue * 1000
                print("persistence_fixture jobs=\(count) logs=400 run=\(revision) submit_ms=\(submit) durable_ms=\(total)")
                XCTAssertLessThan(submit, 16)
            }
        }
    }

    func testFailedWriterRetainsLatestAndCanRetryWithoutTranscription() async throws {
        let recorder = RevisionRecorder()
        let coordinator = JobPersistenceCoordinator(writer: { snapshot in
            if recorder.values.isEmpty { recorder.append(0); throw CocoaError(.fileWriteOutOfSpace) }
            recorder.append(snapshot.revision)
        })
        await coordinator.submit(.init(revision: 1, jobs: [], recentJobs: [], recentHistoryLimit: 10), urgency: .critical)
        try await Task.sleep(for: .milliseconds(30))
        let failed = await coordinator.status
        XCTAssertNotNil(failed.error)
        XCTAssertEqual(failed.lastDurableRevision, 0)
        await coordinator.submit(.init(revision: 2, jobs: [], recentJobs: [], recentHistoryLimit: 10), urgency: .critical)
        try await coordinator.flush(throughRevision: 2)
        XCTAssertEqual(recorder.values, [0, 2])
    }

    func testFlushTimeoutDoesNotPreventLaterSave() async throws {
        let recorder = RevisionRecorder()
        let coordinator = JobPersistenceCoordinator(writer: { snapshot in
            Thread.sleep(forTimeInterval: 0.3)
            recorder.append(snapshot.revision)
        })
        await coordinator.submit(.init(revision: 1, jobs: [], recentJobs: [], recentHistoryLimit: 10), urgency: .coalescible)
        do {
            try await CloudSegmentBudget(limit: .milliseconds(30)).withDeadline(stage: "persistence") {
                try await coordinator.flush(throughRevision: 1)
            }
            XCTFail("Slow writer did not time out")
        } catch let error as CloudSegmentDeadlineExceeded { XCTAssertEqual(error.stage, "persistence") }
        await coordinator.submit(.init(revision: 2, jobs: [], recentJobs: [], recentHistoryLimit: 10), urgency: .critical)
        try await coordinator.flush(throughRevision: 2)
        XCTAssertEqual(recorder.values.last, 2)
    }

    func testIndependentRepositoryFormattersUnderConcurrentLoad() async throws {
        let root = try TestSupport.makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        try await withThrowingTaskGroup(of: Void.self) { group in
            for index in 0..<20 {
                group.addTask {
                    let repository = JSONRepository<PersistenceSnapshot>(url: root.appendingPathComponent("\(index).json"))
                    for revision in 1...20 {
                        let value = PersistenceSnapshot(revision: UInt64(revision), jobs: [], recentJobs: [], recentHistoryLimit: 10)
                        try repository.save(value)
                        let loaded = try repository.load(default: value)
                        XCTAssertEqual(loaded.revision, value.revision)
                        XCTAssertEqual(loaded.timestamp.timeIntervalSince1970, value.timestamp.timeIntervalSince1970, accuracy: 0.001)
                    }
                }
            }
            try await group.waitForAll()
        }
    }

    func testSingleJournalWriteProducesOnlyJournalWith0600PermissionsAndIgnoresCorruptLegacyViews() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let paths = ApplicationPaths(root: directory)
        let store = JobPersistenceStore(journalURL: paths.jobJournal)
        try store.write(PersistenceSnapshot(revision: 1, jobs: [], recentJobs: [], recentHistoryLimit: 10))
        let siblings = try FileManager.default.contentsOfDirectory(atPath: directory.path)
        XCTAssertEqual(siblings, ["job-journal.json"])
        let attrs = try FileManager.default.attributesOfItem(atPath: paths.jobJournal.path)
        XCTAssertEqual((attrs[.posixPermissions] as? NSNumber)?.intValue, 0o600)

        let broken = Data("broken".utf8)
        try broken.write(to: paths.jobLedger)
        try broken.write(to: paths.recentJobs)
        let recovered = try store.recover()
        XCTAssertEqual(recovered?.revision, 1)
        XCTAssertEqual(try Data(contentsOf: paths.jobLedger), broken)
        XCTAssertEqual(try Data(contentsOf: paths.recentJobs), broken)
    }

    func testCorruptOrFutureJournalNeverFallsBackToLegacyFiles() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let paths = ApplicationPaths(root: directory)
        try paths.createDirectories()
        let snapshot = JobSnapshot(modelID: "fixture", glossaryID: nil, glossaryName: nil, terms: [], prompt: "fixture", outputLocationMode: .fixedDirectory, outputDirectory: directory.path, keepRawTranscript: false)
        let legacyJob = TranscriptionJob(sourcePath: "/legacy.wav", snapshot: snapshot)
        try JSONRepository<JobLedgerCollection>(url: paths.jobLedger).save(.init(jobs: [legacyJob]))

        let future = Data(#"{"schemaVersion":99,"revision":1,"jobs":[],"recentJobs":[],"recentHistoryLimit":10,"timestamp":"2026-12-16T00:00:00Z"}"#.utf8)
        try future.write(to: paths.jobJournal)
        let store = JobPersistenceStore(journalURL: paths.jobJournal)
        XCTAssertThrowsError(try store.recover())

        let startup = StartupInventory.loadPersistedState(
            paths: paths,
            systemTempRoot: directory.appendingPathComponent("temp"),
            settingsRepository: JSONRepository<AppSettings>(url: paths.settings),
            glossaryRepository: JSONRepository<GlossaryCollection>(url: paths.glossaries)
        )
        XCTAssertTrue(startup.jobsBlocked)
        XCTAssertTrue(startup.jobs.isEmpty)
        XCTAssertEqual(try Data(contentsOf: paths.jobJournal), future)
    }
}

private final class RevisionRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var storage: [UInt64] = []
    func append(_ value: UInt64) { lock.withLock { storage.append(value) } }
    var values: [UInt64] { lock.withLock { storage } }
}
