import XCTest
@testable import RecordToTextCore
@testable import RecordToTextApp

@MainActor
final class AppServiceRecoveryTests: XCTestCase {
    private struct Fixture {
        let root: URL
        let paths: ApplicationPaths
        let source: URL
        var snapshot: JobSnapshot {
            .init(modelID: "fixture", glossaryID: nil, glossaryName: nil, terms: ["fixture-term"],
                prompt: "fixture-prompt", outputLocationMode: .fixedDirectory, outputDirectory: root.path,
                keepRawTranscript: false, backendType: .googleAIStudio, googleAIStudioModelID: "gemini-3.8-flash")
        }
        func job(paused: Bool = false) -> TranscriptionJob {
            var job = TranscriptionJob(sourcePath: source.path, snapshot: snapshot)
            if paused {
                job.stage = .interrupted
                var recovery = CloudServiceRecovery()
                recovery.state = .paused; recovery.stopReason = .attemptsExhausted; recovery.attempts = 4
                job.serviceRecovery = recovery
            }
            return job
        }
    }
    private func fixture(historyLimit: Int = 100) async throws -> Fixture {
        let root = try TestSupport.makeTemporaryDirectory()
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        let paths = ApplicationPaths(root: root.appendingPathComponent("Support"))
        let source = root.appendingPathComponent("fixture.wav")
        let runtime = RuntimeEnvironment.candidate(paths: paths,
            settings: AppSettings.defaultValue(developerMode: true), bundledHelperURL: nil)
        _ = try await ProcessRunner().run(executableURL: runtime.ffmpeg,
            arguments: ["-f", "lavfi", "-i", "sine=frequency=440:duration=2", "-y", source.path])
        var settings = AppSettings.defaultValue(developerMode: true)
        settings.showNotificationWhenCompleted = false
        settings.revealInFinderWhenCompleted = false
        settings.openTextWhenCompleted = false
        settings.recentJobLimit = historyLimit
        try JSONRepository<AppSettings>(url: paths.settings).save(settings)
        return Fixture(root: root, paths: paths, source: source)
    }
    private func save(_ jobs: [TranscriptionJob], fixture: Fixture, limit: Int = 100) throws {
        try JobPersistenceStore(ledgerURL: fixture.paths.jobLedger, recentURL: fixture.paths.recentJobs)
            .write(.init(revision: 1, jobs: jobs, recentJobs: [], recentHistoryLimit: limit))
    }
    private func session() -> URLSession {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [RecoveryURLProtocol.self]
        return URLSession(configuration: config)
    }
    private func model(_ fixture: Fixture, session: URLSession,
                       sleep: QueueCompletionSleepCoordinator? = nil) async -> AppViewModel {
        let clock = RecoveryClock()
        let backend = GoogleAIStudioBackend(networkEnvironment: clock.environment(), urlSession: session,
            configuration: .init(apiKey: "fixture", useFilesAPI: false))
        let model = AppViewModel(paths: fixture.paths, credentialStore: ServiceCredentialStore(), engineFactory: { runtime in
            TranscriptionEngine(cloudNetworkEnvironment: clock.environment(), runtime: runtime, paths: fixture.paths,
                googleAIStudioBackend: backend, cloudAdaptiveMinimumChildDuration: 1)
        }, queueSleep: sleep)
        await model.waitForCredentialLoading()
        return model
    }
    private var success: Data {
        Data(#"{"candidates":[{"finishReason":"STOP","content":{"parts":[{"text":"[00:00 - 00:02]\n講者 1：測試內容。"}]}}]}"#.utf8)
    }

    func testSplitMustSaveBothSlicesBeforeStarting() async throws {
        let f = try await fixture(), session = session()
        defer { session.invalidateAndCancel(); RecoveryURLProtocol.handler = nil }
        let target = f.job()
        try save([target], fixture: f)
        let fail = RecoveryValue(true)
        let sends = RecoveryValue(0)
        RecoveryURLProtocol.handler = { _ in sends.value += 1; return (400, Data()) }
        let backend = GoogleAIStudioBackend(urlSession: session, configuration: .init(apiKey: "fixture", useFilesAPI: false))
        let app = AppViewModel(paths: f.paths, credentialStore: ServiceCredentialStore(),
            jobLedgerSaveOverride: { ledger in
                if fail.value && ledger.jobs.contains(where: { $0.sourceSlice != nil }) {
                    throw CocoaError(.fileWriteOutOfSpace)
                }
            }, engineFactory: { runtime in
                TranscriptionEngine(runtime: runtime, paths: f.paths, googleAIStudioBackend: backend)
            })
        await app.waitForCredentialLoading()
        let starts = RecoveryValue([UUID]())
        let token = app.queueScheduler.$activeJobID.sink { if let id = $0 { starts.value.append(id) } }
        defer { token.cancel() }
        app.splitQueuedAudioFileInHalf(target.id)
        // Observe the save decision, including the coordinator's own retry
        // deadline. A newly inserted slice may still be waiting on the writer.
        _ = await app.queueScheduler.$splittingJobIDs.values.first { $0.isEmpty }
        XCTAssertNotNil(app.jobPersistenceError)
        XCTAssertTrue(starts.value.isEmpty)
        XCTAssertFalse(app.manualDrainRequested)
        XCTAssertEqual(sends.value, 0)
        XCTAssertEqual(app.jobs.map(\.stage), [.queued, .queued])
        app.startQueuedJobs()
        XCTAssertFalse(app.manualDrainRequested, "Explicit Start cannot authorize unsaved slices")
        app.cancelPendingStart()
        fail.value = false
        await app.retryJobPersistence()
        XCTAssertTrue(starts.value.isEmpty)
        XCTAssertEqual(sends.value, 0)
        await app.stopAllForTermination()
        try await app.flushJobPersistence()
    }

    func testSplitKeepsBothSlicesQueuedWhenKeyChangesBeforeProbeReturns() async throws {
        let f = try await fixture(), session = session()
        defer { session.invalidateAndCancel(); RecoveryURLProtocol.handler = nil }
        let target = f.job()
        try save([target], fixture: f)
        let app = await model(f, session: session)
        let starts = RecoveryValue([UUID]()), sends = RecoveryValue(0)
        let token = app.queueScheduler.$activeJobID.sink { if let id = $0 { starts.value.append(id) } }
        defer { token.cancel() }
        let response = success
        RecoveryURLProtocol.handler = { _ in sends.value += 1; return (200, response) }
        app.splitQueuedAudioFileInHalf(target.id)
        let saved = await app.setGoogleAIStudioAPIKey("fixture-replacement")
        XCTAssertTrue(saved)
        try await TestSupport.eventually {
            app.splittingJobIDs.isEmpty && app.activeJobID == nil && !app.manualDrainRequested
        }
        XCTAssertEqual(app.jobs.map(\.stage), [.queued, .queued])
        XCTAssertTrue(starts.value.isEmpty)
        XCTAssertEqual(sends.value, 0)
        await app.stopAllForTermination()
        try await app.flushJobPersistence()
    }

    func testSplitStartsOnlyTwoSlicesAndBlocksStartDuringProbe() async throws {
        let f = try await fixture(), session = session()
        defer { session.invalidateAndCancel(); RecoveryURLProtocol.handler = nil }
        let unrelated = f.job(), target = f.job()
        try save([unrelated, target], fixture: f)
        let app = await model(f, session: session)
        let starts = RecoveryValue([UUID]()), sends = RecoveryValue(0)
        let token = app.queueScheduler.$activeJobID.sink { if let id = $0 { starts.value.append(id) } }
        defer { token.cancel() }
        let response = success
        RecoveryURLProtocol.handler = { _ in sends.value += 1; return (200, response) }
        XCTAssertTrue(app.canPrepareAndStartQueuedWork)
        app.splitQueuedAudioFileInHalf(target.id)
        XCTAssertFalse(app.canPrepareQueuedWork)
        XCTAssertFalse(app.workspacePresentation.canStart)
        app.startQueuedJobs()
        try await TestSupport.eventually {
            app.splittingJobIDs.isEmpty && app.jobs.filter { $0.sourceSlice != nil }.count == 2
                && app.activeJobID == nil && !app.manualDrainRequested
        }
        XCTAssertEqual(starts.value, app.jobs.filter { $0.sourceSlice != nil }.map(\.id))
        XCTAssertEqual(sends.value, 2)
        XCTAssertEqual(app.jobs.first?.stage, .queued)
        await app.stopAllForTermination()
        try await app.flushJobPersistence()
    }

    func testUnrelatedResendCannotConsumePausedBatch() async throws {
        let f = try await fixture(), session = session()
        defer { session.invalidateAndCancel(); RecoveryURLProtocol.handler = nil }
        let a = f.job(), b = f.job()
        var other = f.job()
        other.stage = .failed
        try save([a, b, other], fixture: f)
        let app = await model(f, session: session)
        RecoveryURLProtocol.handler = { _ in (429, Data(#"{"error":{"message":"Resource exhausted"}}"#.utf8)) }
        app.startQueuedJobs()
        try await TestSupport.eventually { app.queuePausedForRecovery && app.activeJobID == nil }
        let starts = RecoveryValue([UUID]()), sends = RecoveryValue(0)
        let token = app.queueScheduler.$activeJobID.sink { if let id = $0 { starts.value.append(id) } }
        defer { token.cancel() }
        let response = success
        RecoveryURLProtocol.handler = { _ in sends.value += 1; return (200, response) }
        app.resendCloudJob(other.id)
        try await TestSupport.eventually { sends.value == 1 && !app.manualDrainRequested && app.activeJobID == nil }
        let otherChild = try XCTUnwrap(app.jobs.first { $0.id == other.id }?.continuationJobID)
        XCTAssertEqual(starts.value, [otherChild])
        XCTAssertTrue(app.queuePausedForRecovery)
        XCTAssertEqual(app.jobs.first { $0.id == b.id }?.stage, .queued)
        app.resendCloudJob(a.id)
        try await TestSupport.eventually { sends.value >= 2 && !app.manualDrainRequested && app.activeJobID == nil }
        let aChild = try XCTUnwrap(app.jobs.first { $0.id == a.id }?.continuationJobID)
        XCTAssertEqual(starts.value, [otherChild, aChild, b.id])
        XCTAssertEqual(sends.value, 3)
        await app.stopAllForTermination()
        try await app.flushJobPersistence()
    }

    func testMismatchedLinkedSourceCannotTurnBIntoResendOfA() async throws {
        let f = try await fixture(), session = session()
        defer { session.invalidateAndCancel(); RecoveryURLProtocol.handler = nil }
        let bURL = f.root.appendingPathComponent("B.wav")
        try FileManager.default.copyItem(at: f.source, to: bURL)
        var parent = f.job(paused: true)
        var b = TranscriptionJob(sourcePath: bURL.path, snapshot: f.snapshot)
        parent.continuationJobID = b.id
        parent.continuationPending = true
        b.continuationParentJobID = parent.id
        try save([parent, b], fixture: f)
        let app = await model(f, session: session)
        let starts = RecoveryValue([UUID]()), sends = RecoveryValue(0)
        let token = app.queueScheduler.$activeJobID.sink { if let id = $0 { starts.value.append(id) } }
        defer { token.cancel() }
        let response = success
        RecoveryURLProtocol.handler = { _ in sends.value += 1; return (200, response) }
        let before = try XCTUnwrap(app.jobs.first { $0.id == b.id })
        app.resendCloudJob(parent.id, routeMode: .preserveOriginal)
        try await TestSupport.eventually {
            !app.workspacePresentation.isSavingContinuation && !app.manualDrainRequested && app.activeJobID == nil
        }
        XCTAssertTrue(starts.value.isEmpty)
        XCTAssertEqual(sends.value, 0)
        XCTAssertTrue(app.queuePausedForRecovery)
        XCTAssertTrue(app.jobs.first { $0.id == b.id } == before)
        await app.stopAllForTermination()
        try await app.flushJobPersistence()
    }

    func testResendCannotStartWithKeyChangedDuringChildSave() async throws {
        let f = try await fixture(), session = session()
        defer { session.invalidateAndCancel(); RecoveryURLProtocol.handler = nil }
        let parent = f.job(paused: true), waiting = f.job()
        try save([parent, waiting], fixture: f)
        let gate = DispatchSemaphore(value: 0), saving = RecoveryValue(false)
        defer { gate.signal() }
        let backend = GoogleAIStudioBackend(urlSession: session, configuration: .init(apiKey: "fixture", useFilesAPI: false))
        let app = AppViewModel(paths: f.paths, credentialStore: ServiceCredentialStore(),
            jobLedgerSaveOverride: { ledger in
                if !saving.value && ledger.jobs.contains(where: { $0.continuationParentJobID == parent.id }) {
                    saving.value = true
                    XCTAssertEqual(gate.wait(timeout: .now() + 5), .success)
                }
            }, engineFactory: { runtime in
                TranscriptionEngine(runtime: runtime, paths: f.paths, googleAIStudioBackend: backend)
            })
        await app.waitForCredentialLoading()
        let starts = RecoveryValue([UUID]()), sends = RecoveryValue(0)
        let token = app.queueScheduler.$activeJobID.sink { if let id = $0 { starts.value.append(id) } }
        defer { token.cancel() }
        let response = success
        RecoveryURLProtocol.handler = { _ in sends.value += 1; return (200, response) }

        XCTAssertTrue(app.canPrepareQueuedWork)
        XCTAssertFalse(app.canPrepareAndStartQueuedWork)
        app.resendCloudJob(parent.id, routeMode: .preserveOriginal)
        try await TestSupport.eventually { saving.value }
        XCTAssertFalse(app.canPrepareQueuedWork)
        let child = try XCTUnwrap(app.jobs.first { $0.id == parent.id }?.continuationJobID)
        let saved = await app.setGoogleAIStudioAPIKey("fixture-replacement")
        gate.signal()
        XCTAssertTrue(saved)
        try await TestSupport.eventually {
            !app.workspacePresentation.isSavingContinuation && !app.manualDrainRequested && app.activeJobID == nil
        }
        XCTAssertTrue(starts.value.isEmpty)
        XCTAssertEqual(sends.value, 0)
        XCTAssertTrue(app.queuePausedForRecovery)
        XCTAssertEqual(app.jobs.first { $0.id == child }?.stage, .queued)
        app.resendCloudJob(parent.id, routeMode: .preserveOriginal)
        try await TestSupport.eventually { app.jobs.first { $0.id == child }?.stage == .completed && app.activeJobID == nil }
        XCTAssertEqual(starts.value, [child])
        XCTAssertEqual(sends.value, 1)
        XCTAssertEqual(app.jobs.first { $0.id == waiting.id }?.stage, .queued)
        await app.stopAllForTermination()
        try await app.flushJobPersistence()
    }

    func testFailedResendOnlySendsChild() async throws {
        try await checkResend(paused: false, batch: false)
    }

    func testPausedResendOnlySendsChild() async throws {
        try await checkResend(paused: true, batch: false)
    }

    func testBatchPauseResumesOriginalRemainderOnly() async throws {
        try await checkResend(paused: false, batch: true)
    }

    private func checkResend(paused: Bool, batch: Bool) async throws {
        let f = try await fixture(), session = session()
        defer { session.invalidateAndCancel(); RecoveryURLProtocol.handler = nil }
        let bURL = f.root.appendingPathComponent("B.wav"), cURL = f.root.appendingPathComponent("C.wav")
        for url in [bURL, cURL] { try FileManager.default.copyItem(at: f.source, to: url) }
        var a = f.job(paused: paused)
        if !paused && !batch { a.stage = .failed }
        let b = TranscriptionJob(sourcePath: bURL.path, snapshot: f.snapshot)
        try save([a, b], fixture: f)
        let sleep = QueueCompletionSleepCoordinator(requestSleep: { XCTFail("待轉仍存在") })
        let app = await model(f, session: session, sleep: sleep)
        app.setSetting(\.outputLocationMode, to: .fixedDirectory)
        app.setSetting(\.defaultOutputDirectory, to: f.root.path)
        app.setSetting(\.backendType, to: .googleAIStudio)
        app.setSleepAfterCompletion(true)
        if batch {
            RecoveryURLProtocol.handler = { _ in (429, Data(#"{"error":{"message":"Resource exhausted"}}"#.utf8)) }
            app.startQueuedJobs()
            try await TestSupport.eventually { app.queuePausedForRecovery && app.activeJobID == nil }
        }
        let starts = RecoveryValue([UUID]()), sent = RecoveryValue([UUID]()), uploads = RecoveryValue(0)
        let token = app.queueScheduler.$activeJobID.sink { if let id = $0 { starts.value.append(id) } }
        defer { token.cancel() }
        let response = success, gate = DispatchSemaphore(value: 0)
        defer { gate.signal() }
        RecoveryURLProtocol.handler = { request in
            guard request.url?.path.hasSuffix(":generateContent") == true else {
                uploads.value += 1
                return (400, Data())
            }
            sent.value.append(try XCTUnwrap(starts.value.last))
            if sent.value.count == 1 { XCTAssertEqual(gate.wait(timeout: .now() + 5), .success) }
            return (200, response)
        }
        app.resendCloudJob(a.id, routeMode: .preserveOriginal)
        try await TestSupport.eventually { sent.value.count == 1 }
        let child = try XCTUnwrap(app.jobs.first { $0.id == a.id }?.continuationJobID)
        XCTAssertFalse(app.canPrepareQueuedWork)
        app.addFiles([cURL])
        let c = try XCTUnwrap(app.jobs.first { $0.sourcePath == cURL.path }?.id)
        gate.signal()
        try await TestSupport.eventually { !app.manualDrainRequested && app.activeJobID == nil }
        let expected = batch ? [child, b.id] : [child]
        func labels(_ ids: [UUID]) -> [String] {
            ids.map { $0 == child ? "A-child" : $0 == b.id ? "B" : $0 == c ? "C" : "unexpected" }
        }
        print("R01 batch=\(batch) paused=\(paused) starts=\(labels(starts.value)) files=\(uploads.value) generate=\(labels(sent.value))")
        XCTAssertEqual(labels(starts.value), labels(expected))
        XCTAssertEqual(labels(sent.value), labels(expected))
        XCTAssertEqual(uploads.value, 0)
        XCTAssertNil(sleep.countdownUntil)
        for id in expected { XCTAssertEqual(app.jobs.first { $0.id == id }?.stage, .completed) }
        let waiting = batch ? [c] : [b.id, c]
        XCTAssertEqual(app.jobs.filter { $0.stage == .queued }.map(\.id), waiting)
        XCTAssertTrue(app.canPrepareAndStartQueuedWork)
        await app.stopAllForTermination()
        try await app.saveLatestJobsForTermination()
        let reopened = await model(f, session: session)
        XCTAssertEqual(reopened.jobs.filter { $0.stage == .queued }.map(\.id), waiting)
        XCTAssertFalse(reopened.manualDrainRequested)
        XCTAssertNil(reopened.activeJobID)
        await reopened.stopAllForTermination()
        try await reopened.flushJobPersistence()
    }

    func testRealPipelinePausesThenManualResendOnceAndSleepsAfterDurableQueueCompletion() async throws {
        let fixture = try await fixture(), session = session()
        defer { session.invalidateAndCancel(); RecoveryURLProtocol.handler = nil }
        let original = fixture.job(), next = fixture.job()
        try save([original, next], fixture: fixture)
        let countdown = RecoveryTestGate()
        var sleeps = 0
        let sleep = QueueCompletionSleepCoordinator(wait: { _ in try await countdown.wait() }, requestSleep: { sleeps += 1 })
        let sends = RecoveryValue(0)
        RecoveryURLProtocol.handler = { request in
            guard request.url!.absoluteString.contains(":generateContent") else { return (404, Data()) }
            sends.value += 1
            return (429, Data(#"{"error":{"message":"Resource exhausted"}}"#.utf8))
        }
        let model = await model(fixture, session: session, sleep: sleep)
        model.setSleepAfterCompletion(true)
        model.startQueuedJobs()
        try await TestSupport.eventually { model.jobs.first { $0.id == original.id }?.stage == .interrupted && model.activeJobID == nil }
        let paused = try XCTUnwrap(model.jobs.first { $0.id == original.id })
        XCTAssertEqual(paused.serviceRecovery?.stopReason, .attemptsExhausted)
        XCTAssertTrue(model.queuePausedForRecovery)
        XCTAssertNil(paused.networkRecovery)
        XCTAssertEqual(sends.value, 4)
        XCTAssertEqual(model.jobs.first { $0.id == next.id }?.stage, .queued)
        XCTAssertNil(sleep.countdownUntil)
        let path = try XCTUnwrap(paused.failure?.recoveryDirectory)
        let manifest = try JSONDecoder().decode(AudioSegmentManifest.self,
            from: Data(contentsOf: URL(fileURLWithPath: path).appendingPathComponent("segment-manifest.json")))
        XCTAssertEqual(manifest.serviceRecovery?.stopReason, .attemptsExhausted)
        XCTAssertEqual(manifest.failureHistory?.generationRequestCount, 4)
        let response = success
        RecoveryURLProtocol.handler = { request in
            guard request.url!.absoluteString.contains(":generateContent") else { return (404, Data()) }
            sends.value += 1; return (200, response)
        }
        model.resendCloudJob(original.id)
        XCTAssertEqual(model.cloudResendStatus(original.id), "正在保存重送…")
        model.resumeCloudJobFromCheckpoint(original.id)
        try await TestSupport.eventually { await countdown.calls == 1 }
        let continuationID = try XCTUnwrap(model.jobs.first { $0.id == original.id }?.continuationJobID)
        let continuation = try XCTUnwrap(model.jobs.first { $0.id == continuationID })
        XCTAssertEqual(continuation.stage, .completed, continuation.failure?.technicalDetails ?? "")
        XCTAssertEqual(continuation.snapshot, original.snapshot)
        XCTAssertEqual(continuation.cloudDiagnostics?.failureHistory?.generationRequestCount, 5)
        XCTAssertEqual(sends.value, 6)
        XCTAssertEqual(model.cloudResendStatus(original.id), "重送已完成")
        XCTAssertLessThanOrEqual(try XCTUnwrap(continuation.startedAt), try XCTUnwrap(model.jobs.first { $0.id == next.id }?.startedAt))
        let journal = try XCTUnwrap(JobPersistenceStore(ledgerURL: fixture.paths.jobLedger, recentURL: fixture.paths.recentJobs).recover())
        XCTAssertEqual(journal.recentJobs.first { $0.id == next.id }?.stage, .completed)
        await countdown.release()
        try await TestSupport.eventually { sleeps == 1 }
        await model.stopAllForTermination()
        try await model.flushJobPersistence()
    }

    func testManualContinuationCanPassOtherPausedParentsButOrdinaryQueueCannot() async throws {
        let fixture = try await fixture(), session = session()
        defer { session.invalidateAndCancel(); RecoveryURLProtocol.handler = nil }
        let first = fixture.job(paused: true), second = fixture.job(paused: true), ordinary = fixture.job()
        try save([first, second, ordinary], fixture: fixture)
        let sends = RecoveryValue(0), response = success
        RecoveryURLProtocol.handler = { request in
            guard request.url!.absoluteString.contains(":generateContent") else { return (404, Data()) }
            sends.value += 1; return (200, response)
        }
        let model = await model(fixture, session: session)
        model.resendCloudJob(second.id)
        do { try await TestSupport.eventually {
            guard let id = model.jobs.first(where: { $0.id == second.id })?.continuationJobID else { return false }
            return model.jobs.first { $0.id == id }?.stage == .completed && model.activeJobID == nil
        } } catch {
            XCTFail("Continuation failed: \(model.jobs.map { ($0.stage, $0.failure?.technicalDetails, $0.continuationPending) }); alert=\(String(describing: model.alert?.message)); save=\(String(describing: model.jobPersistenceError))")
            await model.stopAllForTermination()
            throw error
        }
        XCTAssertTrue(model.queuePausedForRecovery)
        XCTAssertEqual(model.jobs.first { $0.id == ordinary.id }?.stage, .queued)
        XCTAssertEqual(sends.value, 1)
        model.startQueuedJobs()
        await Task.yield()
        XCTAssertNil(model.activeJobID)
        XCTAssertEqual(sends.value, 1)
        await model.stopAllForTermination()
        try await model.flushJobPersistence()
    }

    func testZeroHistoryKeepsFailedContinuationAndCompletedReceiptPreventsReplay() async throws {
        let fixture = try await fixture(historyLimit: 0), session = session()
        defer { session.invalidateAndCancel(); RecoveryURLProtocol.handler = nil }
        let parent = fixture.job(paused: true)
        try save([parent], fixture: fixture, limit: 0)
        let sends = RecoveryValue(0)
        RecoveryURLProtocol.handler = { request in
            guard request.url!.absoluteString.contains(":generateContent") else { return (404, Data()) }
            sends.value += 1
            return (400, Data(#"{"error":{"message":"invalid fixture argument"}}"#.utf8))
        }
        let model = await model(fixture, session: session)
        model.resendCloudJob(parent.id)
        try await TestSupport.eventually { sends.value == 1 && model.activeJobID == nil }
        let childID = try XCTUnwrap(model.jobs.first { $0.id == parent.id }?.continuationJobID)
        XCTAssertEqual(model.jobs.first { $0.id == childID }?.stage, .failed)
        XCTAssertNil(model.cloudResendStatus(parent.id))
        let response = success
        RecoveryURLProtocol.handler = { request in
            guard request.url!.absoluteString.contains(":generateContent") else { return (404, Data()) }
            sends.value += 1; return (200, response)
        }
        model.resendCloudJob(parent.id)
        try await TestSupport.eventually { model.cloudResendStatus(parent.id) == "重送已完成" && model.activeJobID == nil }
        XCTAssertFalse(model.jobs.contains { $0.stage == .completed })
        model.resendCloudJob(parent.id)
        XCTAssertEqual(sends.value, 2)
        await model.stopAllForTermination()
        try await model.flushJobPersistence()
        let restored = AppViewModel(paths: fixture.paths, credentialStore: ServiceCredentialStore())
        await restored.waitForCredentialLoading()
        XCTAssertEqual(restored.cloudResendStatus(parent.id), "重送已完成")
        restored.resendCloudJob(parent.id)
        XCTAssertNil(restored.activeJobID)
        await restored.stopAllForTermination()
        try await restored.flushJobPersistence()
    }

    func testServiceContinuationCrashWindowKeepsSameIDAndZeroHistoryParent() async throws {
        let fixture = try await fixture()
        var parent = fixture.job()
        parent.stage = .failed // old build 6 failure has no recovery state
        var child = fixture.job()
        child.continuationParentJobID = parent.id
        parent.continuationJobID = child.id
        parent.continuationPending = false // saved, not yet started
        try save([parent, child], fixture: fixture, limit: 0)
        let entered = RecoveryValue(false), failWrites = RecoveryValue(false), gate = DispatchSemaphore(value: 0)
        defer { gate.signal() }
        let model = AppViewModel(paths: fixture.paths, credentialStore: ServiceCredentialStore(), jobLedgerSaveOverride: { _ in
            guard failWrites.value else { return }
            entered.value = true
            _ = gate.wait(timeout: .now() + 2)
            throw CocoaError(.fileWriteOutOfSpace)
        })
        await model.waitForCredentialLoading()
        failWrites.value = true
        XCTAssertEqual(model.jobs.first { $0.id == parent.id }?.continuationPending, true)
        XCTAssertTrue(model.queuePausedForRecovery)
        XCTAssertNil(model.cloudResendStatus(parent.id))
        model.resendCloudJob(parent.id)
        model.retryJob(parent.id)
        try await TestSupport.eventually { entered.value }
        XCTAssertEqual(model.jobs.count, 2)
        XCTAssertEqual(model.jobs.first { $0.id == parent.id }?.continuationJobID, child.id)
        XCTAssertNil(model.activeJobID)
        await model.stopAllForTermination()
        failWrites.value = false
        gate.signal()
        await model.retryJobPersistence()
        XCTAssertFalse(model.manualDrainRequested)
    }

    func testDelayedJournalAndInteractiveWorkBlockCountdownUntilDurable() async throws {
        let fixture = try await fixture()
        var original = fixture.job()
        original.startedAt = Date()
        try save([original], fixture: fixture)
        let entered = RecoveryValue(false), holdWrites = RecoveryValue(false), gate = DispatchSemaphore(value: 0)
        defer { gate.signal() }
        let countdown = RecoveryTestGate()
        var sleeps = 0
        let sleep = QueueCompletionSleepCoordinator(wait: { _ in try await countdown.wait() }, requestSleep: { sleeps += 1 })
        let model = AppViewModel(paths: fixture.paths, credentialStore: ServiceCredentialStore(), jobLedgerSaveOverride: { ledger in
            if ledger.jobs.contains(where: { $0.stage == .completed }) { XCTFail("Completed jobs belong to recent summaries") }
            if holdWrites.value && !entered.value {
                entered.value = true
                _ = gate.wait(timeout: .now() + 3)
            }
        }, queueSleep: sleep)
        await model.waitForCredentialLoading()
        holdWrites.value = true
        model.setSleepAfterCompletion(true)
        let output = fixture.root.appendingPathComponent("output.txt")
        try Data("fixture output".utf8).write(to: output)
        let completion = Task { await model.acceptCompletedResult(.init(outputURL: output, rawOutputURL: nil, duration: 1), id: original.id) }
        try await TestSupport.eventually { entered.value }
        try await Task.sleep(for: .milliseconds(30))
        XCTAssertNil(sleep.countdownUntil)
        XCTAssertEqual(sleeps, 0)
        gate.signal()
        let saved = await completion.value
        XCTAssertTrue(saved)
        try await TestSupport.eventually { sleep.countdownUntil != nil }
        for action in 0..<3 {
            if action == 0 { model.beginFileImport() }
            if action == 1 { model.isDuplicateConfirmationPresented = true }
            if action == 2 { model.isPromptConsentPresented = true }
            XCTAssertNil(sleep.countdownUntil)
            if action == 0 { model.endFileImport() }
            if action == 1 { model.isDuplicateConfirmationPresented = false }
            if action == 2 { model.isPromptConsentPresented = false }
            XCTAssertNotNil(sleep.countdownUntil)
        }
        model.setSleepAfterCompletion(false)
        await countdown.release()
        XCTAssertEqual(sleeps, 0)
        await model.stopAllForTermination()
        try await model.flushJobPersistence()
    }

    func testServerNotBeforeSurvivesRestartAndCancellationDoesNotSend() async throws {
        let fixture = try await fixture(), session = session()
        defer { session.invalidateAndCancel(); RecoveryURLProtocol.handler = nil }
        var parent = fixture.job(paused: true)
        parent.serviceRecovery?.state = .unknown
        parent.serviceRecovery?.serverNotBefore = Date().addingTimeInterval(3600)
        try save([parent], fixture: fixture)
        RecoveryURLProtocol.handler = { _ in XCTFail("Server not-before bypassed"); return (500, Data()) }
        let model = await model(fixture, session: session)
        XCTAssertEqual(model.jobs.first?.serviceRecovery?.state, .paused)
        model.resendCloudJob(parent.id)
        do { try await TestSupport.eventually { model.activeJobID != nil } }
        catch {
            XCTFail("Continuation not active: \(model.jobs.map { ($0.stage, $0.failure?.technicalDetails, $0.continuationPending) }); alert=\(String(describing: model.alert?.message)); save=\(String(describing: model.jobPersistenceError))")
            await model.stopAllForTermination()
            throw error
        }
        let childID = try XCTUnwrap(model.activeJobID)
        XCTAssertEqual(model.cloudResendStatus(parent.id), "正在重送")
        model.resendCloudJob(parent.id)
        XCTAssertEqual(model.jobs.count, 2)
        for _ in 0..<3 { model.cancelCurrentJob() }
        XCTAssertEqual(model.activeJob?.logLines.filter { $0.contains("正在取消工作") }.count, 1)
        try await TestSupport.eventually { model.activeJobID == nil }
        XCTAssertEqual(model.jobs.first { $0.id == childID }?.stage, .cancelled)
        await model.stopAllForTermination()
        try await model.flushJobPersistence()
    }
}

private struct ServiceCredentialStore: GoogleAIStudioCredentialStoring {
    func loadAPIKey() throws -> String? { "fixture" }
    func saveAPIKey(_ apiKey: String?) throws {}
}
