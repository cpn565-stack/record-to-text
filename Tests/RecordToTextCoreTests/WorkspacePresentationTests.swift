import Foundation
import XCTest
@testable import RecordToTextApp
@testable import RecordToTextCore

private struct WorkspaceTestCredentialStore: GoogleAIStudioCredentialStoring {
    func loadAPIKey() throws -> String? { nil }
    func saveAPIKey(_ apiKey: String?) throws {}
}

@MainActor
final class WorkspacePresentationTests: XCTestCase {
    func testPrimaryActionPrecedenceAndPausedStartGuidance() {
        let empty = presentation()
        XCTAssertEqual(empty.primaryAction(hasAvailableCompletedOutput: false), .importAudio)
        XCTAssertEqual(empty.primaryAction(hasAvailableCompletedOutput: true), .openCompleted)

        let queued = presentation(queued: true)
        XCTAssertEqual(queued.primaryAction(hasAvailableCompletedOutput: true), .start)
        XCTAssertTrue(queued.canStart)
        XCTAssertTrue(queued.allowsProminentStart)
        XCTAssertFalse(queued.allowsProminentCompletedOutput)

        let paused = presentation(queued: true, paused: true)
        XCTAssertEqual(paused.primaryAction(hasAvailableCompletedOutput: true), .resolveAttention)
        XCTAssertTrue(paused.canStart, "Keep the existing click-through recovery guidance reachable")
        XCTAssertFalse(paused.allowsProminentStart)
        XCTAssertFalse(paused.allowsProminentCompletedOutput)

        for cancelling in [false, true] {
            let active = presentation(active: true, queued: true, paused: true, cancelling: cancelling)
            XCTAssertEqual(active.primaryAction(hasAvailableCompletedOutput: true), .none)
            XCTAssertFalse(active.canStart)
            XCTAssertFalse(active.allowsProminentCompletedOutput)
        }
        for busy in [presentation(queued: true, startup: true),
                     presentation(queued: true, splitting: true),
                     presentation(queued: true, savingContinuation: true)] {
            XCTAssertEqual(busy.primaryAction(hasAvailableCompletedOutput: true), .none)
            XCTAssertFalse(busy.canStart)
        }
    }

    func testSummaryUsesSnapshotsAndExistingFreshQueueEligibility() {
        var settings = AppSettings(defaultOutputDirectory: "/fixture")
        settings.backendType = .vertexAI
        settings.vertexAIProjectID = "project-a"
        settings.vertexAILocation = "us-central1"
        let initial = snapshot().withEngineSettings(settings)
        let fresh = TranscriptionJob(sourcePath: "/fixture/fresh.m4a", snapshot: initial)
        var checkpoint = TranscriptionJob(sourcePath: "/fixture/checkpoint.m4a", snapshot: initial,
            resumeFromRecoveryDirectory: "/fixture/recovery")
        var continuation = TranscriptionJob(sourcePath: "/fixture/continuation.m4a", snapshot: initial)
        continuation.continuationParentJobID = UUID()

        var summary = QueueSettingsSummary(jobs: [fresh, checkpoint, continuation], activeJobID: nil, settings: settings)
        XCTAssertEqual(summary.preservedCount, 2)
        XCTAssertEqual(summary.configuration, .partiallyPreserved)
        XCTAssertEqual(summary.text, "等待 3 筆 · 其中 2 筆保留原設定")

        summary = QueueSettingsSummary(jobs: [checkpoint, continuation], activeJobID: nil, settings: settings)
        XCTAssertEqual(summary.configuration, .preserved)

        settings.vertexAIProjectID = "project-b"
        let single = QueueSettingsSummary(jobs: [fresh], activeJobID: nil, settings: settings)
        XCTAssertNotEqual(single.configuration, .different)
        XCTAssertTrue(single.text.contains("與目前選擇不同"))
        var locked = fresh
        locked.keepQueuedEngine = true
        XCTAssertEqual(QueueSettingsSummary(jobs: [locked], activeJobID: nil, settings: settings).preservedCount, 1)
        var updated = fresh
        updated.snapshot = fresh.snapshot.withEngineSettings(settings)
        summary = QueueSettingsSummary(jobs: [updated, checkpoint], activeJobID: nil, settings: settings)
        XCTAssertEqual(summary.configuration, .different, "Same model in different projects is a different execution configuration")
        XCTAssertEqual(summary.text, "等待 2 筆 · 使用不同工作設定")
        XCTAssertEqual(updated.snapshot.terms, initial.terms)
        XCTAssertEqual(updated.snapshot.cloudRecordingContext, initial.cloudRecordingContext)
        XCTAssertEqual(updated.snapshot.outputDirectory, initial.outputDirectory)

        checkpoint.startedAt = Date()
        XCTAssertFalse(checkpoint.canUpdateQueuedEngine(activeJobID: nil))
        XCTAssertFalse(fresh.canUpdateQueuedEngine(activeJobID: fresh.id))
    }

    func testEngineComparisonIncludesRegionThinkingAndRoutingButNotIntakeContent() {
        var settings = AppSettings(defaultOutputDirectory: "/fixture")
        settings.backendType = .vertexAI
        settings.vertexAIProjectID = "project"
        settings.vertexAILocation = "us-central1"
        let base = snapshot().withEngineSettings(settings)
        var changes = [AppSettings]()
        var region = settings; region.vertexAILocation = "global"; changes.append(region)
        var thinking = settings; thinking.geminiThinkingLevel = .medium; changes.append(thinking)
        var bucket = settings; bucket.vertexAIGCSBucket = "fixture-bucket"; changes.append(bucket)
        var fallback = settings; fallback.cloudFallbackPolicy = .flashOnly; changes.append(fallback)
        var fastFailover = settings; fastFailover.vertexFastRateLimitFailover.toggle(); changes.append(fastFailover)
        for changed in changes {
            XCTAssertNotEqual(QueuedEngineConfiguration(base), QueuedEngineConfiguration(base.withEngineSettings(changed)))
        }
        let otherIntake = JobSnapshot(modelID: base.modelID, glossaryID: "other", glossaryName: "另一詞庫",
            terms: ["另一詞"], prompt: "另一份提示", cloudRecordingContext: "另一場訪談",
            outputLocationMode: .sameAsSource, outputDirectory: "/another", keepRawTranscript: true)
            .withEngineSettings(settings)
        XCTAssertEqual(QueuedEngineConfiguration(base), QueuedEngineConfiguration(otherIntake))
        let fresh = TranscriptionJob(sourcePath: "/fixture/a.m4a", snapshot: base)
        XCTAssertEqual(QueueSettingsSummary(jobs: [fresh], activeJobID: nil, settings: settings).configuration, .currentSelection)
    }

    func testCleanupPreviewsMatchDeletionAndKeepTheirDifferentRecoveryContracts() async throws {
        let root = try TestSupport.makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let paths = ApplicationPaths(root: root.appendingPathComponent("Support"))
        let isolatedTemp = root.appendingPathComponent("SystemTemp")
        try FileManager.default.createDirectory(at: isolatedTemp, withIntermediateDirectories: true)
        let model = AppViewModel(paths: paths, systemTempRoot: isolatedTemp, credentialStore: WorkspaceTestCredentialStore())
        await model.waitForCredentialLoading()
        var paused = TranscriptionJob(sourcePath: root.appendingPathComponent("paused.m4a").path,
            snapshot: snapshot(), stage: .interrupted)
        paused.networkRecovery = CloudNetworkRecovery(state: .paused, waitedSeconds: 10,
            remainingWaitSeconds: 0, segmentIndex: 2, segmentCount: 5,
            completedSegmentCount: 1, resultUnknown: true)
        let queued = TranscriptionJob(sourcePath: root.appendingPathComponent("queued.m4a").path, snapshot: snapshot())
        var finished = TranscriptionJob(sourcePath: root.appendingPathComponent("done.m4a").path,
            snapshot: snapshot(), stage: .completed)
        finished.outputCompleteness = .complete
        let recovery = paths.tempRecovery.appendingPathComponent(paused.id.uuidString)
        try FileManager.default.createDirectory(at: recovery, withIntermediateDirectories: true)
        model.installSnapshotFixture(jobs: [paused, queued, finished], activeJobID: nil)

        XCTAssertEqual(model.finishedCleanupPreview.recordCount, 2)
        XCTAssertEqual(model.finishedCleanupPreview.pausedCount, 1)
        XCTAssertTrue(model.finishedCleanupPreview.message.contains("復原資料目錄均保留"))
        model.removeAllFinishedJobs()
        XCTAssertEqual(model.jobs.map(\.id), [queued.id])
        XCTAssertTrue(FileManager.default.fileExists(atPath: recovery.path))

        model.installSnapshotFixture(jobs: [paused, queued, finished], activeJobID: nil)
        let expected = model.unsuccessfulCleanupPreview
        XCTAssertEqual(expected.recordCount, 1)
        XCTAssertEqual(expected.pausedCount, 1)
        model.requestUnsuccessfulCleanup()
        while model.isPreparingUnsuccessfulCleanup { try await Task.sleep(for: .milliseconds(10)) }
        model.includePartialTranscripts = true
        let removed = await model.cleanUpUnsuccessfulJobsAndResidualFiles()
        XCTAssertEqual(removed.removedRecords, expected.recordCount)
        XCTAssertTrue(model.jobs.contains { $0.id == finished.id })
        XCTAssertTrue(model.jobs.contains { $0.id == queued.id })
        XCTAssertFalse(model.jobs.contains { $0.id == paused.id })
        await model.stopAllForTermination()
    }

    func testVertexFastFailoverComparesActualBackupThinkingWithLegacyFallbackDisabled() {
        var settings = AppSettings(defaultOutputDirectory: "/fixture")
        settings.backendType = .vertexAI
        settings.vertexAIModelID = "gemini-4-neon"
        settings.vertexFastRateLimitFailover = true
        settings.cloudFallbackPolicy = .disabled
        settings.geminiThinkingLevelsByModel["gemini-4-carbon"] = .low
        let first = snapshot().withEngineSettings(settings)
        settings.geminiThinkingLevelsByModel["gemini-4-carbon"] = .high
        let second = snapshot().withEngineSettings(settings)
        XCTAssertNotEqual(QueuedEngineConfiguration(first), QueuedEngineConfiguration(second))
        let beforeUnrelatedEdit = QueuedEngineConfiguration(second)
        settings.googleAIStudioModelID = "unrelated-studio-choice"
        XCTAssertEqual(beforeUnrelatedEdit, QueuedEngineConfiguration(snapshot().withEngineSettings(settings)))
        settings.vertexFastRateLimitFailover = false
        let disabled = snapshot().withEngineSettings(settings)
        settings.geminiThinkingLevelsByModel["gemini-4-carbon"] = .low
        XCTAssertEqual(QueuedEngineConfiguration(disabled), QueuedEngineConfiguration(snapshot().withEngineSettings(settings)))
    }

    func testCleanupCountsProtectedHistoryCopiesAndUnstartedContinuationPlaceholders() async throws {
        let root = try TestSupport.makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let paths = ApplicationPaths(root: root.appendingPathComponent("Support"))
        let temporary = root.appendingPathComponent("SystemTemp")
        try FileManager.default.createDirectory(at: temporary, withIntermediateDirectories: true)
        let model = AppViewModel(paths: paths, systemTempRoot: temporary, credentialStore: WorkspaceTestCredentialStore())
        await model.waitForCredentialLoading()
        var parent = TranscriptionJob(sourcePath: "/fixture/parent.m4a", snapshot: snapshot(), stage: .interrupted)
        parent.networkRecovery = CloudNetworkRecovery(state: .paused, waitedSeconds: 10,
            remainingWaitSeconds: 0, segmentIndex: 2, segmentCount: 5, completedSegmentCount: 1, resultUnknown: true)
        var child = TranscriptionJob(sourcePath: parent.sourcePath, snapshot: parent.snapshot)
        parent.continuationJobID = child.id
        parent.continuationPending = true
        child.continuationParentJobID = parent.id
        let ordinary = TranscriptionJob(sourcePath: "/fixture/completed.m4a", snapshot: snapshot(), stage: .completed)
        model.installSnapshotFixture(jobs: [parent, child, ordinary], activeJobID: nil,
            recentJobs: [RecentJobSummary(job: parent), RecentJobSummary(job: ordinary)])
        let finished = model.finishedCleanupPreview
        XCTAssertEqual(finished.recordCount, 1)
        XCTAssertEqual(finished.pausedCount, 0)
        XCTAssertEqual(finished.retainedHistoryCopyCount, 1)
        XCTAssertTrue(finished.message.contains("原工作與最近紀錄會保留"))
        XCTAssertTrue(model.hasClearableFinishedJobs)
        model.removeAllFinishedJobs()
        XCTAssertEqual(Set(model.jobs.map(\.id)), Set([parent.id, child.id]))
        XCTAssertEqual(model.recentJobs.map(\.id), [parent.id], "Persistence retains the protected parent's history summary")
        XCTAssertFalse(model.hasClearableFinishedJobs)
        XCTAssertEqual(model.finishedCleanupPreview.recordCount, 0)

        let unsuccessful = model.unsuccessfulCleanupPreview
        XCTAssertEqual(unsuccessful.recordCount, 2, "The original cleanup also removes its unstarted continuation placeholder")
        XCTAssertEqual(unsuccessful.pausedCount, 1)
        model.requestUnsuccessfulCleanup()
        while model.isPreparingUnsuccessfulCleanup { try await Task.sleep(for: .milliseconds(10)) }
        model.includePartialTranscripts = true
        let result = await model.cleanUpUnsuccessfulJobsAndResidualFiles()
        XCTAssertEqual(result.removedRecords, unsuccessful.recordCount)
        XCTAssertTrue(model.jobs.isEmpty)
        await model.stopAllForTermination()
    }

    func testR3FrozenPreview() async throws { try await checkCleanup(fail: false) }
    func testStartupCountsDuplicateRecoveryOnceAndOnlyManualScanOpensSheet() async throws {
        let root = try TestSupport.makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let paths = ApplicationPaths(root: root.appendingPathComponent("State"))
        let temp = root.appendingPathComponent("Temp")
        try paths.createDirectories()
        let name = UUID().uuidString
        for base in [paths.tempRecovery, temp] {
            try FileManager.default.createDirectory(at: base.appendingPathComponent(name), withIntermediateDirectories: true)
        }
        let model = AppViewModel(paths: paths, systemTempRoot: temp, credentialStore: WorkspaceTestCredentialStore())
        await model.waitForCredentialLoading()
        model.setSetting(\.showNotificationWhenCompleted, to: false)
        try await TestSupport.eventually { model.recoveryScanReport != nil && !model.isRecoveryScanRunning }
        XCTAssertEqual(model.recoveryScanReport?.items.count, 2)
        XCTAssertEqual(model.recoveryMessage, "1 個暫存目錄")
        XCTAssertFalse(model.isRecoveryScanPresented)
        model.completeOnboarding()
        XCTAssertFalse(model.isRecoveryScanPresented)
        model.refreshRecoveryScan()
        try await TestSupport.eventually { !model.isRecoveryScanRunning }
        XCTAssertTrue(model.isRecoveryScanPresented)
        XCTAssertEqual(model.recoveryMessage, "1 個暫存目錄")
        model.dismissRecoveryScan()
        await model.stopAllForTermination()
    }
    func testR4RequiresCommittedJournal() async throws { try await checkCleanup(fail: true) }
    func testRecoverySheetFreezesAndConsumesItsOwnPreview() async throws {
        try await checkCleanup(fail: false, recoverySheet: true)
    }
    func testCleanupTimeoutNeverDeletesOnLateWriterSuccess() async throws {
        try await checkCleanup(fail: false, delayed: true)
    }

    private func checkCleanup(fail: Bool, recoverySheet: Bool = false, delayed: Bool = false) async throws {
        let root = try TestSupport.makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let paths = ApplicationPaths(root: root.appendingPathComponent("State"))
        try paths.createDirectories()
        let failed = TranscriptionJob(sourcePath: root.appendingPathComponent("a.wav").path, snapshot: snapshot(), stage: .failed)
        try JobPersistenceStore(ledgerURL: paths.jobLedger, recentURL: paths.recentJobs).write(
            .init(revision: 1, jobs: [failed], recentJobs: [], recentHistoryLimit: 10))
        func folder(_ id: UUID) throws -> URL {
            let dir = paths.tempRecovery.appendingPathComponent(id.uuidString)
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            try Data("fixture".utf8).write(to: dir.appendingPathComponent(RecoveryScanner.partialTranscriptFileName))
            return dir
        }
        let first = try folder(failed.id)
        let release = DispatchSemaphore(value: 0)
        let model = AppViewModel(paths: paths, systemTempRoot: root.appendingPathComponent("temp"),
            credentialStore: WorkspaceTestCredentialStore(), jobLedgerSaveOverride: { ledger in
                if fail { throw CocoaError(.fileWriteOutOfSpace) }
                if delayed && ledger.jobs.isEmpty { _ = release.wait(timeout: .now() + 12) }
            })
        await model.waitForCredentialLoading()
        var prepared = false
        if recoverySheet {
            model.requestUnsuccessfulCleanup { prepared = true }
        } else {
            model.requestUnsuccessfulCleanup()
        }
        while model.isPreparingUnsuccessfulCleanup { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertEqual(prepared, recoverySheet)
        XCTAssertEqual(model.unsuccessfulCleanupPreview.recoveryDirectoryCount, 0)
        let later = try folder(UUID())
        model.includePartialTranscripts = true
        let result = await model.cleanUpUnsuccessfulJobsAndResidualFiles()
        XCTAssertEqual(result.deletedDirectories, fail || delayed ? 0 : 1)
        XCTAssertTrue(FileManager.default.fileExists(atPath: later.path))
        XCTAssertEqual(FileManager.default.fileExists(atPath: first.path), fail || delayed)
        XCTAssertEqual(model.jobs.contains { $0.id == failed.id }, fail || delayed)
        release.signal()
        if delayed {
            try await model.flushJobPersistence()
            let store = JobPersistenceStore(ledgerURL: paths.jobLedger, recentURL: paths.recentJobs)
            let saved = try XCTUnwrap(store.recover(repairOutputs: false))
            XCTAssertEqual(saved.jobs.map(\.id), [failed.id])
            XCTAssertNil(saved.pendingCleanup)
            XCTAssertTrue(FileManager.default.fileExists(atPath: first.path))
        }
        let repeated = await model.cleanUpUnsuccessfulJobsAndResidualFiles()
        XCTAssertEqual(repeated.deletedDirectories, 0)
        await model.stopAllForTermination()
    }

    func testStaleBulkConfirmationCannotDeleteSinglePartialOrCancelledSelection() async throws {
        let root = try TestSupport.makeTemporaryDirectory()
        let fm = FileManager.default
        defer { try? fm.removeItem(at: root) }
        let paths = ApplicationPaths(root: root.appendingPathComponent("State"))
        try paths.createDirectories()
        let orphan = paths.tempRecovery.appendingPathComponent(UUID().uuidString)
        let partial = paths.tempRecovery.appendingPathComponent(UUID().uuidString)
        for dir in [orphan, partial] { try fm.createDirectory(at: dir, withIntermediateDirectories: true) }
        let text = partial.appendingPathComponent(RecoveryScanner.partialTranscriptFileName)
        try AtomicFileWriter.writeText("保留", to: text)
        let model = AppViewModel(paths: paths, systemTempRoot: root.appendingPathComponent("temp"),
                                 credentialStore: WorkspaceTestCredentialStore())
        await model.waitForCredentialLoading()
        model.refreshRecoveryScan()
        try await TestSupport.eventually { !model.isRecoveryScanRunning }
        let item = try XCTUnwrap(model.recoveryScanReport?.items.first { $0.jobID?.uuidString == partial.lastPathComponent })
        model.requestBulkCleanupNonRecoverable()
        XCTAssertTrue(model.isBulkCleanupConfirmationPresented)
        XCTAssertEqual(model.bulkCleanupCount, 1)
        model.requestDeleteRecoveryScanItem(item)
        XCTAssertFalse(model.isBulkCleanupConfirmationPresented)
        XCTAssertEqual(model.bulkCleanupCount, 0)
        model.cancelDeleteRecoveryScanItem()
        model.confirmBulkCleanupNonRecoverable()
        await Task.yield()
        try await TestSupport.eventually { !model.isUnsuccessfulCleanupRunning }
        XCTAssertTrue(fm.fileExists(atPath: text.path))
        XCTAssertTrue(fm.fileExists(atPath: orphan.path))
        model.requestBulkCleanupNonRecoverable()
        model.confirmBulkCleanupNonRecoverable()
        try await TestSupport.eventually { !fm.fileExists(atPath: orphan.path) && !model.isUnsuccessfulCleanupRunning }
        XCTAssertTrue(fm.fileExists(atPath: text.path))
        await model.stopAllForTermination()
        try await model.flushJobPersistence()
    }

    func testReconcileAfterRemovalSkipsReplacedAndChangedDirectories() async throws {
        let root = try TestSupport.makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let paths = ApplicationPaths(root: root.appendingPathComponent("Support"))
        let temp = root.appendingPathComponent("temp")
        try paths.createDirectories()
        let fm = FileManager.default
        func folder(_ id: UUID, _ text: String = "fixture") throws -> URL {
            let dir = paths.tempRecovery.appendingPathComponent(id.uuidString)
            try fm.createDirectory(at: dir, withIntermediateDirectories: true)
            try AtomicFileWriter.writeText(text, to: dir.appendingPathComponent(RecoveryScanner.partialTranscriptFileName))
            return dir
        }
        let ids = (0..<4).map { _ in UUID() }
        let dirs = try ids.map { try folder($0) }
        let approved = RecoveryScanner.scan(paths: paths, fileManager: fm, systemTempRoot: temp)
            .items.compactMap { CleanupDirectory($0, paths: paths, temp: temp) }
        XCTAssertEqual(approved.count, 4)
        var written = PersistenceSnapshot(revision: 3, jobs: [], recentJobs: [], recentHistoryLimit: 10)
        written.pendingCleanup = CleanupIntent(revision: 3, records: Set(ids), remaining: approved)
        try JobPersistenceStore(ledgerURL: paths.jobLedger, recentURL: paths.recentJobs).write(written)
        try fm.removeItem(at: dirs[0])
        try fm.moveItem(at: dirs[2], to: root.appendingPathComponent("parked"))
        _ = try folder(ids[2])
        _ = try folder(ids[3], "changed")
        let later = try folder(UUID())
        let model = AppViewModel(paths: paths, systemTempRoot: temp, credentialStore: WorkspaceTestCredentialStore())
        await model.waitForCredentialLoading()
        XCTAssertNotNil(model.pendingCleanup)
        await model.reconcileCleanup()
        XCTAssertNil(model.pendingCleanup)
        for item in dirs.prefix(2) { XCTAssertFalse(fm.fileExists(atPath: item.path)) }
        for item in [dirs[2], dirs[3], later] { XCTAssertTrue(fm.fileExists(atPath: item.path)) }
        await model.stopAllForTermination()
        try await model.flushJobPersistence()
    }

    private func presentation(active: Bool = false, queued: Bool = false, paused: Bool = false,
                              startup: Bool = false, splitting: Bool = false,
                              savingContinuation: Bool = false, cancelling: Bool = false) -> WorkspacePresentation {
        WorkspacePresentation(hasActiveJob: active, hasQueuedJobs: queued, hasPausedJob: paused,
            isWaitingForStartup: startup, isSplitting: splitting, isSavingContinuation: savingContinuation,
            isCancelling: cancelling)
    }

    private func snapshot() -> JobSnapshot {
        JobSnapshot(modelID: ASRModelDescriptor.appleSiliconDefault.id, glossaryID: "interview",
            glossaryName: "訪談詞庫", terms: ["測試詞彙"], prompt: "測試用提示", cloudRecordingContext: "訪談背景",
            outputLocationMode: .fixedDirectory, outputDirectory: "/fixture/output", keepRawTranscript: false,
            backendType: .vertexAI)
    }
}
