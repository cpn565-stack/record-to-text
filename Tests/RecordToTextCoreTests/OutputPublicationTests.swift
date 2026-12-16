import Darwin
import XCTest
@testable import RecordToTextCore

final class OutputPublicationTests: XCTestCase {
    func testOnlyPublishedMatchingOutputCanRecoverKnownJob() throws {
        let root = try TestSupport.makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let paths = ApplicationPaths(root: root)
        let snapshot = JobSnapshot(modelID: "fixture", glossaryID: nil, glossaryName: nil, terms: [], prompt: "fixture", outputLocationMode: .fixedDirectory, outputDirectory: root.path, keepRawTranscript: false)
        let job = TranscriptionJob(sourcePath: "/fixture.wav", snapshot: snapshot)
        let output = root.appendingPathComponent("final.txt")
        let result = PipelineResult(outputURL: output, rawOutputURL: nil, duration: 1)
        let store = OutputPublicationStore(paths: paths)
        try store.prepare(job: job, result: result, text: "完整稿\r\n")
        XCTAssertNil(try store.recover(job: job))
        try AtomicFileWriter.writeTextNew("完整稿\r\n", to: output)
        XCTAssertEqual(try store.recover(job: job)?.outputPath, output.path)
        XCTAssertEqual(try store.recover(job: job)?.stage, .completed)
        let other = TranscriptionJob(id: job.id, sourcePath: "/other.wav", snapshot: snapshot)
        XCTAssertNil(try store.recover(job: other))
        try AtomicFileWriter.writeText("不相符", to: output)
        XCTAssertNil(try store.recover(job: job))
    }

    func testProcessCrashAcrossPublicationJournalAndCleanup() throws {
        let env = ProcessInfo.processInfo.environment
        if let rootPath = env["RTT_PUBLICATION_CRASH_ROOT"],
           let stage = env["RTT_PUBLICATION_CRASH_STAGE"]
        {
            let paths = ApplicationPaths(root: URL(fileURLWithPath: rootPath, isDirectory: true))
            func stop(_ point: String) { if stage == point { Darwin._exit(73) } }
            do {
                let store = JobPersistenceStore(journalURL: paths.jobJournal, checkpoint: stop)
                guard let job = try store.recover()?.jobs.first else { Darwin.exit(75) }
                let output = paths.root.appendingPathComponent("final.txt")
                let publication = OutputPublicationStore(paths: paths)
                try publication.prepare(job: job, result: .init(outputURL: output, rawOutputURL: nil, duration: 1), text: "完整正式稿")
                stop("beforePublish")
                try AtomicFileWriter.writeTextNew("完整正式稿", to: output)
                stop("afterPublish")
                guard let completed = try publication.recover(job: job) else { Darwin.exit(76) }
                let snapshot = PersistenceSnapshot(revision: 2, jobs: [completed], recentJobs: [], recentHistoryLimit: 10)
                try store.write(snapshot)
                stop("beforeCleanup")
                publication.prune(after: snapshot)
                stop("afterCleanup")
                Darwin.exit(0)
            } catch {
                Darwin.exit(74)
            }
        }

        let bundlePath = Bundle(for: OutputPublicationTests.self).bundleURL.path
        for stage in ["beforePublish", "afterPublish", "beforeJournal", "afterJournal", "beforeCleanup", "afterCleanup"] {
            let root = try TestSupport.makeTemporaryDirectory()
            defer { try? FileManager.default.removeItem(at: root) }
            let paths = ApplicationPaths(root: root)
            let snapshot = JobSnapshot(modelID: "fixture", glossaryID: nil, glossaryName: nil, terms: [], prompt: "fixture", outputLocationMode: .fixedDirectory, outputDirectory: root.path, keepRawTranscript: false)
            let job = TranscriptionJob(sourcePath: "/fixture.wav", snapshot: snapshot)
            let store = JobPersistenceStore(journalURL: paths.jobJournal)
            try store.write(.init(revision: 1, jobs: [job], recentJobs: [], recentHistoryLimit: 10))
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/usr/bin/xcrun")
            process.arguments = [
                "xctest", "-XCTest",
                "RecordToTextCoreTests.OutputPublicationTests/testProcessCrashAcrossPublicationJournalAndCleanup",
                bundlePath
            ]
            var childEnv = env.filter { ["PATH", "HOME", "LANG", "DEVELOPER_DIR", "CFFIXED_USER_HOME", "TMPDIR", "DIRHELPER_USER_DIR_SUFFIX"].contains($0.key) }
            childEnv["RTT_PUBLICATION_CRASH_ROOT"] = root.path
            childEnv["RTT_PUBLICATION_CRASH_STAGE"] = stage
            process.environment = childEnv
            try process.run(); process.waitUntilExit()
            XCTAssertEqual(process.terminationStatus, 73, stage)
            let recovered = try XCTUnwrap(store.recover())
            let jobs = try OutputPublicationStore(paths: paths).recoverKnownJobs(recovered.jobs)
            let completed = jobs.filter { $0.stage == .completed }.map(RecentJobSummary.init(job:)) + recovered.recentJobs.filter { $0.stage == .completed }
            XCTAssertEqual(completed.count, stage == "beforePublish" ? 0 : 1, stage)
            if let saved = completed.first {
                XCTAssertEqual(saved.outputPath, root.appendingPathComponent("final.txt").path)
            }
        }
    }

    func testDeletedJobIsNotReintroducedByOldReceipt() throws {
        let root = try TestSupport.makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let paths = ApplicationPaths(root: root)
        let snapshot = JobSnapshot(modelID: "fixture", glossaryID: nil, glossaryName: nil, terms: [], prompt: "fixture", outputLocationMode: .fixedDirectory, outputDirectory: root.path, keepRawTranscript: false)
        let job = TranscriptionJob(sourcePath: "/fixture.wav", snapshot: snapshot)
        let output = root.appendingPathComponent("final.txt")
        let store = OutputPublicationStore(paths: paths)
        try store.prepare(job: job, result: .init(outputURL: output, rawOutputURL: nil, duration: 1), text: "完成")
        try AtomicFileWriter.writeTextNew("完成", to: output)
        XCTAssertEqual(try store.recoverKnownJobs([]).count, 0)
        XCTAssertEqual(try store.recoverKnownJobs([job]).first?.stage, .completed)
    }
}
