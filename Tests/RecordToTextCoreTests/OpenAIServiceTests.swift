import Foundation
import XCTest
@testable import RecordToTextCore
@testable import RecordToTextApp

actor FixtureOpenAI: OpenAITransport {
    var responses: [OpenAIReply]
    private(set) var requests: [URLRequest] = []
    init(_ responses: [OpenAIReply]) { self.responses = responses }
    func send(_ request: URLRequest) async throws -> OpenAIReply {
        requests.append(request)
        guard OfficialTransport.allowed(request), !responses.isEmpty else {
            XCTFail("unauthorized request"); throw OpenAIError.authorization
        }
        return responses.removeFirst()
    }
}

private final class FakeServiceStore: GoogleAIStudioCredentialStoring, @unchecked Sendable {
    var key: String?
    var writes = 0
    func loadAPIKey() throws -> String? { key }
    func saveAPIKey(_ apiKey: String?) throws { key = apiKey; writes += 1 }
}

final class OpenAIServiceTests: XCTestCase {
    func testSchemaBackupPreservesExistingLegacyBackupsAndCanRestore() async throws {
        let root = try TestSupport.makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let paths = ApplicationPaths(root: root.appendingPathComponent("Support"))
        try paths.createDirectories()

        // Existing legacy backup folder must never be deleted or modified.
        let legacyBackupDir = paths.root.appendingPathComponent("Before-Reader-v1")
        try FileManager.default.createDirectory(at: legacyBackupDir, withIntermediateDirectories: true)
        let legacyMarker = legacyBackupDir.appendingPathComponent("settings.json")
        let legacyBytes = Data(#"{"backendType":"vertexAI"}"#.utf8)
        try legacyBytes.write(to: legacyMarker)

        // Schema v1 settings (missing schemaVersion defaults to 1 < currentSchemaVersion 2) triggers Schema-Backup.
        let old = Data(#"{"backendType":"openAI","openAI":{"mode":"gpt-6.3-astra","languages":[],"enableDeep":true},"openAIAPIKey":"fixture"}"#.utf8)
        try old.write(to: paths.settings)
        try UpgradeGuard.prepare(paths)
        XCTAssertEqual(try Data(contentsOf: legacyMarker), legacyBytes)

        let backupDir = paths.root.appendingPathComponent(UpgradeGuard.folder)
        let saved = backupDir.appendingPathComponent("settings.json")
        XCTAssertTrue(FileManager.default.fileExists(atPath: saved.path))
        XCTAssertFalse(try String(contentsOf: saved).contains("fixture"))
        let dirPerms = try FileManager.default.attributesOfItem(atPath: backupDir.path)[.posixPermissions] as? NSNumber
        let filePerms = try FileManager.default.attributesOfItem(atPath: saved.path)[.posixPermissions] as? NSNumber
        XCTAssertEqual(dirPerms?.intValue, 0o700)
        XCTAssertEqual(filePerms?.intValue, 0o600)

        let newer = Data(#"{"schemaVersion":2,"backendType":"vertexAI"}"#.utf8)
        try newer.write(to: paths.settings)
        let indexPath = backupDir.appendingPathComponent("backup-index.json")
        let indexDigest = try FileIntegrity.sha256(of: indexPath)
        try UpgradeGuard.prepare(paths)
        XCTAssertEqual(try FileIntegrity.sha256(of: indexPath), indexDigest)

        let script = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().appendingPathComponent("scripts/restore-reader-backup.py")
        for args in [[], ["--restore"]] {
            let result = try await ProcessRunner().run(
                executableURL: URL(fileURLWithPath: "/usr/bin/python3"),
                arguments: [script.path, "--root", paths.root.path] + args
            )
            XCTAssertEqual(result.terminationStatus, 0)
            if args.isEmpty { XCTAssertEqual(try Data(contentsOf: paths.settings), newer) }
        }
        let restored = try String(contentsOf: paths.settings)
        XCTAssertTrue(restored.contains("gpt-6.3-astra"))
        XCTAssertFalse(restored.contains("fixture"))
    }

    func testCostAndBudgets() async throws {
        let hour = OpenAIPricing.usd(.standard, ms: 3600000)
        let review = OpenAIPricing.usd(.deep, ms: 360000, input: 1000, output: 2000)
        XCTAssertEqual(hour, Decimal(string: "0.2700"))
        XCTAssertEqual(review, Decimal(string: "0.1456"))
        XCTAssertEqual(hour + review, Decimal(string: "0.4156"))
        XCTAssertEqual(OpenAIPricing.usd(.deep, ms: 3600000, input: 1000, output: 20000), Decimal(string: "1.3840"))
        let allowance = OpenAIAllowance(hour)
        let root = UUID()
        try await allowance.reserve(root: root, amount: review, limit: 4)
        do { try await allowance.reserve(root: root, amount: review, limit: 4); XCTFail() }
        catch { XCTAssertEqual(error as? OpenAIError, .budget) }
    }

    func testRateLimitUnknownAndRedirect() async throws {
        for (code, expected) in [(401,OpenAIError.key),(403,.access),(404,.missing),(429,.quota),(503,.unknown),(400,.parameters)] {
            let mock = FixtureOpenAI([.init(code, Data("sensitive server reason".utf8))])
            let client = OpenAIClient(key: "fixture", transport: mock)
            do {
                _ = try await client.send(client.request("responses"), amount: 1, budget: .init(), limit: 4)
                XCTFail()
            } catch {
                if expected == .unknown {
                    let failure = try XCTUnwrap(error as? OpenAIResultUnknown)
                    XCTAssertEqual(failure.diagnostic.httpStatus, code)
                    XCTAssertEqual(failure.diagnostic.category, .serverError)
                } else {
                    XCTAssertEqual(error as? OpenAIError, expected)
                }
                XCTAssertFalse(error.localizedDescription.contains("sensitive"))
            }
            let requests = await mock.requests
            XCTAssertEqual(requests.count, 1)
        }
        let rate = OpenAIReply(429, Data(#"{"error":{"code":"rate_limit_exceeded"}}"#.utf8), retryAfter: 3)
        let mock = FixtureOpenAI(Array(repeating: rate, count: 4))
        let client = OpenAIClient(key: "fixture", transport: mock, sleep: { XCTAssertEqual($0, 3) })
        do { _ = try await client.send(client.request("responses"), amount: 1, budget: .init(), limit: 4); XCTFail() }
        catch { XCTAssertEqual(error as? OpenAIError, .rate) }
        let requests = await mock.requests
        XCTAssertEqual(requests.count, 4)
        XCTAssertThrowsError(try client.request("files"))
        XCTAssertFalse(OfficialTransport.allowed(URLRequest(url: URL(string: "https://example.org/v1/responses")!)))
    }

    func testBlockedRedirectAndOversizeReviewNeverReachTransport() async throws {
        let transport = OfficialTransport()
        let session = URLSession(configuration: .ephemeral)
        defer { session.invalidateAndCancel() }
        let origin = URL(string: "https://api.openai.com/v1/responses")!
        let other = URLRequest(url: URL(string: "https://example.org/v1/responses")!)
        let redirect = try XCTUnwrap(HTTPURLResponse(url: origin, statusCode: 307, httpVersion: nil,
            headerFields: ["Location": other.url!.absoluteString]))
        // Use an unstarted task solely to call the redirect delegate.
        let task = session.dataTask(with: origin)
        let forwarded: URLRequest? = await withCheckedContinuation { result in
            transport.urlSession(session, task: task, willPerformHTTPRedirection: redirect, newRequest: other) {
                result.resume(returning: $0)
            }
        }
        XCTAssertNil(forwarded)
        XCTAssertEqual(task.state, .suspended)
        let mock = FixtureOpenAI([])
        let client = OpenAIClient(key: "fixture", transport: mock)
        for (keywords, background) in [([String(repeating: "A", count: 131_072)], ""), ([], String(repeating: "字", count: 501))] {
            do {
                _ = try await client.review(audio: Data([1]), clip: AudioRange(0, 1000)!, text: "原句",
                    selection: NSRange(location: 0, length: 2), keywords: keywords, background: background)
                XCTFail("Overlong input was accepted")
            } catch { XCTAssertEqual(error as? OpenAIError, .parameters) }
        }
        let requests = await mock.requests
        XCTAssertTrue(requests.isEmpty)
    }

    @MainActor func testExplicitKeysAndRouteScope() async throws {
        let root = try TestSupport.makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let paths = ApplicationPaths(root: root)
        let google = FakeServiceStore(), openai = FakeServiceStore()
        let model = AppViewModel(paths: paths, systemTempRoot: root.appendingPathComponent("isolated"),
            credentialStore: google, openAIStore: openai)
        await model.waitForCredentialLoading()
        try await TestSupport.eventually { !model.keyBusy }
        await model.updateOpenAIKey("synthetic-private", action: .save)
        XCTAssertEqual(openai.writes, 1)
        XCTAssertEqual(google.writes, 0)
        model.setSetting(\.backendType, to: .localQwen)
        model.addFiles([root.appendingPathComponent("a.wav")])
        model.routeDecision = { _ in .cancel }
        model.selectQuickTranscriptionChoice(.openAIText)
        XCTAssertEqual(model.settings.backendType, .localQwen)
        model.routeDecision = { _ in .future }
        model.selectQuickTranscriptionChoice(.openAIText)
        model.setSetting(\.openAI.languages, to: ["zh","en"])
        XCTAssertEqual(model.jobs.first?.snapshot.backendType, .localQwen)
        XCTAssertEqual(model.jobs.first?.keepQueuedEngine, true)
        model.addFiles([root.appendingPathComponent("b.wav")])
        XCTAssertEqual(model.jobs.last?.snapshot.requestedModelID, "gpt-transcribe")
        let encoded = try JSONEncoder().encode(model.jobs)
        XCTAssertEqual(try JSONDecoder().decode([TranscriptionJob].self, from: encoded).last?.snapshot.openAI.languages, ["zh","en"])
        XCTAssertFalse(String(decoding: encoded, as: UTF8.self).contains("synthetic-private"))
        XCTAssertFalse(String(decoding: try JSONEncoder().encode(model.settings), as: UTF8.self).contains("synthetic-private"))
        await model.updateOpenAIKey(nil, action: .clear)
        XCTAssertNil(openai.key)
        XCTAssertEqual(google.writes, 0)
        await model.stopAllForTermination()
    }

    func testUpgradeSkipsBackupForCurrentSchemaAndRejectsFutureJournal() throws {
        let root = try TestSupport.makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let paths = ApplicationPaths(root: root)
        try paths.createDirectories()
        try JSONRepository<AppSettings>(url: paths.settings).save(
            AppSettings(defaultOutputDirectory: root.path)
        )
        let store = JobPersistenceStore(journalURL: paths.jobJournal)
        try store.write(.init(revision: 3, jobs: [], recentJobs: [], recentHistoryLimit: 100))
        try UpgradeGuard.prepare(paths)
        XCTAssertFalse(
            FileManager.default.fileExists(atPath: paths.root.appendingPathComponent(UpgradeGuard.folder).path),
            "Current schema without legacy files must perform zero backup copy I/O"
        )
        XCTAssertEqual(try store.recover()?.revision, 3)

        // Legacy job-ledger without job-journal triggers on-demand Schema-Backup.
        let legacyRoot = root.appendingPathComponent("legacy-migration")
        let legacyPaths = ApplicationPaths(root: legacyRoot)
        try legacyPaths.createDirectories()
        try JSONRepository<AppSettings>(url: legacyPaths.settings).save(
            AppSettings(defaultOutputDirectory: legacyRoot.path)
        )
        try JSONRepository<JobLedgerCollection>(url: legacyPaths.jobLedger).save(.init(jobs: []))
        try UpgradeGuard.prepare(legacyPaths)
        XCTAssertTrue(
            FileManager.default.fileExists(
                atPath: legacyPaths.root.appendingPathComponent(UpgradeGuard.folder).appendingPathComponent("backup-index.json").path
            )
        )

        let unknown = Data(#"{"schemaVersion":2,"jobs":[]}"#.utf8)
        try unknown.write(to: store.journalURL)
        XCTAssertThrowsError(try UpgradeGuard.prepare(paths))
        XCTAssertEqual(try Data(contentsOf: store.journalURL), unknown)
    }

    func testAtomicRollbackPreservesNewerFilesAndRejectsTampering() async throws {
        let sandbox = try TestSupport.makeTemporaryDirectory()
        let fm = FileManager.default
        defer { try? fm.removeItem(at: sandbox) }
        let paths = ApplicationPaths(root: sandbox.appendingPathComponent("Support"))
        try paths.createDirectories()
        let store = JobPersistenceStore(journalURL: paths.jobJournal)
        let snapshot = JobSnapshot(modelID: "legacy", glossaryID: nil, glossaryName: nil,
            terms: [], prompt: "fixture", outputLocationMode: .fixedDirectory,
            outputDirectory: sandbox.path, keepRawTranscript: false, backendType: .vertexAI)
        let queued = TranscriptionJob(sourcePath: sandbox.appendingPathComponent("queued.wav").path, snapshot: snapshot)
        var done = TranscriptionJob(sourcePath: sandbox.appendingPathComponent("done.wav").path,
                                    snapshot: snapshot, stage: .completed)
        done.outputPath = sandbox.appendingPathComponent("done.txt").path
        done.outputCompleteness = .complete
        try store.write(.init(revision: 52, jobs: [queued, done], recentJobs: [.init(job: done)], recentHistoryLimit: 10))
        let legacy = try XCTUnwrap(store.recover())
        XCTAssertEqual(legacy.recentJobs.map(\.id), [done.id])
        try AtomicFileWriter.writeText(#"{"backendType":"vertexAI","googleAIStudioAPIKey":"fixture"}"#, to: paths.settings)
        try AtomicFileWriter.writeText("old", to: paths.tempRecovery.appendingPathComponent("part.txt"))
        try AtomicFileWriter.writeText("excluded", to: paths.tempRecovery.appendingPathComponent("test.wav"))
        try UpgradeGuard.prepare(paths)
        try store.write(.init(revision: 53, jobs: [], recentJobs: [], recentHistoryLimit: 10))
        try AtomicFileWriter.writeText(#"{"backendType":"openAI"}"#, to: paths.settings)
        try AtomicFileWriter.writeText("newer", to: paths.root.appendingPathComponent("new.txt"))
        let script = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().appendingPathComponent("scripts/restore-reader-backup.py")
        func run(_ restore: Bool) async throws -> Int32 {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
            process.arguments = [script.path, "--root", paths.root.path] + (restore ? ["--restore"] : [])
            process.standardOutput = FileHandle.nullDevice
            let errors = Pipe()
            process.standardError = errors
            try process.run()
            while process.isRunning { try await Task.sleep(for: .milliseconds(20)) }
            if process.terminationStatus != 0 {
                print(String(decoding: errors.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self))
            }
            return process.terminationStatus
        }
        let manifestURL = paths.root.appendingPathComponent(UpgradeGuard.folder).appendingPathComponent("backup-index.json")
        let index = try JSONSerialization.jsonObject(with: Data(contentsOf: manifestURL)) as? [String: Any]
        let files = try XCTUnwrap(index?["files"] as? [String: String])
        XCTAssertEqual(Set(files.keys), ["Temp-Recovery/part.txt", "settings.json", "job-journal.json"])
        let dry = try await run(false)
        XCTAssertEqual(dry, 0)
        XCTAssertEqual(try store.recover()?.revision, 53)
        let backup = paths.root.appendingPathComponent(UpgradeGuard.folder)
        let piece = backup.appendingPathComponent("Temp-Recovery/part.txt")
        try AtomicFileWriter.writeText("altered", to: piece)
        let invalid = try await run(false)
        XCTAssertNotEqual(invalid, 0)
        try AtomicFileWriter.writeText("old", to: piece)
        let restored = try await run(true)
        XCTAssertEqual(restored, 0)
        let restoredState = try XCTUnwrap(store.recover())
        XCTAssertEqual(restoredState.revision, 52)
        XCTAssertEqual(restoredState.jobs.map(\.id), legacy.jobs.map(\.id))
        XCTAssertEqual(restoredState.jobs.map(\.stage), legacy.jobs.map(\.stage))
        XCTAssertTrue(restoredState.jobs.allSatisfy { $0.snapshot.backendType == .vertexAI })
        XCTAssertEqual(restoredState.recentJobs.map(\.id), [done.id])
        XCTAssertEqual(restoredState.recentJobs.first?.outputPath, done.outputPath)
        XCTAssertEqual(try String(contentsOf: paths.settings), #"{"backendType":"vertexAI"}"#)
        XCTAssertFalse(fm.fileExists(atPath: paths.tempRecovery.appendingPathComponent("test.wav").path))
        let newer = try XCTUnwrap(fm.contentsOfDirectory(at: sandbox, includingPropertiesForKeys: nil)
            .first { $0.lastPathComponent.hasPrefix("Support.after-reader-") })
        XCTAssertEqual(try String(contentsOf: newer.appendingPathComponent("new.txt")), "newer")
        XCTAssertTrue(fm.fileExists(atPath: newer.appendingPathComponent("Temp-Recovery/test.wav").path))
    }

    func testUnknownBackendAndSafeBackup() throws {
        let root = try TestSupport.makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let paths = ApplicationPaths(root: root)
        try paths.createDirectories()
        try AtomicFileWriter.writeText(#"{"backendType":"vertexAI","googleAIStudioAPIKey":"synthetic-secret"}"#, to: paths.settings)
        try UpgradeGuard.prepare(paths)
        let file = root.appendingPathComponent(UpgradeGuard.folder).appendingPathComponent("settings.json")
        XCTAssertFalse(try String(contentsOf: file).contains("synthetic-secret"))
        let unknown = Data(#"{"jobs":[{"snapshot":{"backendType":"unrecognized"}}]}"#.utf8)
        try unknown.write(to: paths.jobLedger)
        XCTAssertThrowsError(try UpgradeGuard.prepare(paths))
        XCTAssertEqual(try Data(contentsOf: paths.jobLedger), unknown)
        let mixed = Data(#"{"jobs":[null,{"snapshot":{"backendType":"future"}}]}"#.utf8)
        try mixed.write(to: paths.jobLedger)
        XCTAssertThrowsError(try UpgradeGuard.prepare(paths))
        XCTAssertEqual(try Data(contentsOf: paths.jobLedger), mixed)
    }
}
