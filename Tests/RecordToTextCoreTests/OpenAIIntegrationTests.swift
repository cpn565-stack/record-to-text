import XCTest
@testable import RecordToTextCore
@testable import RecordToTextApp

private actor TimedOutRequest: OpenAITransport {
    private(set) var sent = 0
    func send(_ request: URLRequest) async throws -> OpenAIReply {
        guard OfficialTransport.allowed(request) else { throw OpenAIError.authorization }
        sent += 1
        throw URLError(.timedOut)
    }
}

@MainActor
final class OpenAIIntegrationTests: XCTestCase {
    func testRecipientChangeOnlyAppliesToConfirmedJobsAndSurvivesRelaunch() async throws {
        let root = try TestSupport.makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let paths = ApplicationPaths(root: root.appendingPathComponent("State"))
        let temp = root.appendingPathComponent("temp")
        let model = AppViewModel(paths: paths, systemTempRoot: temp, credentialStore: IsolatedKey())
        let transport = FixtureOpenAI([])
        model.openAITransport = transport
        await model.waitForCredentialLoading()
        model.setSetting(\.backendType, to: .localQwen)
        model.addFiles([root.appendingPathComponent("keep.wav")])
        model.routeDecision = { _ in .cancel }
        model.selectQuickTranscriptionChoice(.openAIText)
        XCTAssertEqual(model.settings.backendType, .localQwen)
        XCTAssertEqual(model.jobs.first?.snapshot.backendType, .localQwen)
        model.routeDecision = { _ in .future }
        model.selectQuickTranscriptionChoice(.openAIText)
        model.addFiles([root.appendingPathComponent("change.wav")])
        let ids = model.jobs.map(\.id)
        XCTAssertEqual(ids.count, 2)
        model.routeDecision = { selected in
            XCTAssertEqual(selected, [ids[1]])
            return .apply
        }
        model.selectQuickTranscriptionChoice(.aiStudioGemini4Neon)
        XCTAssertEqual(model.jobs.map(\.snapshot.backendType), [.localQwen, .googleAIStudio])
        await model.stopAllForTermination()
        try await model.saveLatestJobsForTermination()
        let reopened = AppViewModel(paths: paths, systemTempRoot: temp, credentialStore: IsolatedKey())
        reopened.openAITransport = transport
        await reopened.waitForCredentialLoading()
        XCTAssertEqual(reopened.jobs.map(\.id), ids)
        XCTAssertEqual(reopened.jobs.map(\.snapshot.backendType), [.localQwen, .googleAIStudio])
        XCTAssertTrue(reopened.jobs.allSatisfy { $0.stage == .queued })
        let sent = await transport.requests
        XCTAssertTrue(sent.isEmpty)
        await reopened.stopAllForTermination()
    }

    func testConfirmOnlyOriginalPreviewAfterInsertionAndRepeatedConfirmation() async throws {
        let root = try TestSupport.makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let f = try await OpenAIFixture(root: root, seconds: 4, mode: .deep)
        let app = AppViewModel(paths: f.paths, systemTempRoot: root.appendingPathComponent("temp"), credentialStore: IsolatedKey())
        await app.waitForCredentialLoading()
        let mock = FixtureOpenAI([try responseFixture(#"{"result":"speech","turns":[{"speaker":"S1","start_ms":150,"end_ms":1250,"text":"離線測試","uncertain":false}]}"#)])
        app.openAITransport = mock
        await app.updateOpenAIKey("fixture", action: .session)
        app.setSetting(\.showNotificationWhenCompleted, to: false)
        app.setSetting(\.revealInFinderWhenCompleted, to: false)
        app.setSetting(\.openTextWhenCompleted, to: false)
        app.setSetting(\.outputLocationMode, to: .fixedDirectory)
        app.setSetting(\.defaultOutputDirectory, to: root.path)
        app.setSetting(\.openAI.enableDeep, to: true)
        app.selectQuickTranscriptionChoice(.openAIDeep)
        app.addFiles([f.job.sourceURL])
        let original = try XCTUnwrap(app.jobs.first?.id)
        app.startQueuedJobs()
        try await TestSupport.eventually { app.batchPreview.map(\.id) == [original] }
        app.addFiles([f.job.sourceURL], allowingDuplicates: true)
        app.confirmAudioBatch()
        app.confirmAudioBatch()
        try await TestSupport.eventually { !app.manualDrainRequested && app.activeJobID == nil }
        XCTAssertEqual(app.jobs.map(\.stage), [.completed, .queued])
        XCTAssertFalse(app.confirmingAudio)
        let sent = await mock.requests
        XCTAssertEqual(sent.map { $0.url?.path }, ["/v1/responses"])
        await app.stopAllForTermination()
    }

    func testChangedKeyBudgetModeOrRecipientRevokesPendingPreview() async throws {
        for change in ["key", "budget", "mode", "recipient"] {
            let root = try TestSupport.makeTemporaryDirectory()
            defer { try? FileManager.default.removeItem(at: root) }
            let f = try await OpenAIFixture(root: root, seconds: 4, mode: .deep)
            let app = AppViewModel(paths: f.paths, systemTempRoot: root.appendingPathComponent("temp"),
                                   credentialStore: IsolatedKey())
            await app.waitForCredentialLoading()
            let mock = FixtureOpenAI([])
            app.openAITransport = mock
            await app.updateOpenAIKey("first", action: .session)
            app.setSetting(\.outputLocationMode, to: .fixedDirectory)
            app.setSetting(\.defaultOutputDirectory, to: root.path)
            app.setSetting(\.openAI.enableDeep, to: true)
            app.selectQuickTranscriptionChoice(.openAIDeep)
            app.addFiles([f.job.sourceURL])
            app.startQueuedJobs()
            try await TestSupport.eventually { app.batchPreview.count == 1 }
            app.routeDecision = { _ in .apply }
            switch change {
            case "key": await app.updateOpenAIKey("replacement", action: .session)
            case "budget": app.setSetting(\.openAI.budgetUSD, to: 1)
            case "mode": app.selectQuickTranscriptionChoice(.openAIText)
            default: app.selectQuickTranscriptionChoice(.aiStudioGemini4Neon)
            }
            app.confirmAudioBatch()
            XCTAssertFalse(app.confirmingAudio, change)
            XCTAssertFalse(app.manualDrainRequested, change)
            XCTAssertTrue(app.jobs.allSatisfy { $0.stage == .queued && $0.startedAt == nil }, change)
            await app.stopAllForTermination()
            try await app.flushJobPersistence()
            let requests = await mock.requests
            XCTAssertEqual(requests.count, 0, change)
        }
    }

    func testManualDeepQueueConsentSleepAndDisabledHistory() async throws {
        let root = try TestSupport.makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let f = try await OpenAIFixture(root: root, seconds: 4, mode: .deep)
        let gate = RecoveryTestGate()
        var sleeps = 0
        let coordinator = QueueCompletionSleepCoordinator(wait: { _ in try await gate.wait() }, requestSleep: { sleeps += 1 })
        let model = AppViewModel(paths: f.paths, systemTempRoot: root.appendingPathComponent("temp"),
            credentialStore: IsolatedKey(), queueSleep: coordinator)
        await model.waitForCredentialLoading()
        let mock = FixtureOpenAI([try responseFixture(#"{"result":"speech","turns":[{"speaker":"S1","start_ms":150,"end_ms":1250,"text":"離線測試","uncertain":false}]}"#)])
        model.openAITransport = mock
        await model.updateOpenAIKey("fixture", action: .session)
        model.setSetting(\.showNotificationWhenCompleted, to: false)
        model.setSetting(\.revealInFinderWhenCompleted, to: false)
        model.setSetting(\.openTextWhenCompleted, to: false)
        model.setSetting(\.outputLocationMode, to: .fixedDirectory)
        model.setSetting(\.defaultOutputDirectory, to: root.path)
        XCTAssertFalse(model.settings.openAI.enableDeep)
        model.setSetting(\.openAI.enableDeep, to: true)
        model.selectQuickTranscriptionChoice(.openAIDeep)
        model.addFiles([f.job.sourceURL])
        let queuedID = try XCTUnwrap(model.jobs.first?.id)
        XCTAssertEqual(model.jobs.first?.snapshot.openAI.mode, .deep)
        model.routeDecision = { _ in .future }
        model.setSetting(\.openAI.enableDeep, to: false)
        model.startQueuedJobs()
        try await TestSupport.eventually { model.alert?.message.contains("深度轉錄已停用") == true }
        let before = await mock.requests
        XCTAssertEqual(before.count, 0)
        XCTAssertEqual(model.jobs.first?.snapshot.openAI.mode, .deep)
        model.alert = nil
        model.setSetting(\.openAI.enableDeep, to: true)
        model.setSleepAfterCompletion(true)
        model.startQueuedJobs()
        try await TestSupport.eventually { model.batchPreview.first?.id == queuedID }
        XCTAssertNil(coordinator.countdownUntil)
        model.confirmAudioBatch()
        try await TestSupport.eventually { model.jobs.first?.stage.isTerminal == true }
        XCTAssertEqual(model.jobs.first?.stage, .completed)
        try await TestSupport.eventually { await gate.calls == 1 }
        model.setSetting(\.openAI.enableDeep, to: false)
        model.read(try XCTUnwrap(model.readableJobs.first))
        try await TestSupport.eventually { model.reader != nil }
        let reader = try XCTUnwrap(model.reader)
        XCTAssertTrue(reader.text.contains("離線測試"))
        XCTAssertNotNil(coordinator.countdownUntil)
        reader.editing = true
        XCTAssertNil(coordinator.countdownUntil, "Opening the editor must stop sleep before applying a change")
        reader.saving = true
        reader.editing = false
        XCTAssertNil(coordinator.countdownUntil, "Never resume sleep while a copy is still being written")
        reader.reviewing = true
        reader.saving = false
        XCTAssertNil(coordinator.countdownUntil)
        reader.change("只在記憶體中的草稿")
        XCTAssertTrue(reader.dirty)
        XCTAssertFalse(reader.isReading)
        XCTAssertEqual(reader.text, "只在記憶體中的草稿")
        reader.reviewing = false
        await gate.release()
        XCTAssertNil(coordinator.countdownUntil)
        XCTAssertEqual(sleeps, 0)
        reader.undo()
        try await TestSupport.eventually { await gate.calls == 2 }
        await gate.release()
        try await TestSupport.eventually { sleeps == 1 }
        let sent = await mock.requests
        XCTAssertEqual(sent.count, 1)
        XCTAssertEqual(sent.first?.url?.path, "/v1/responses")
        model.leaveReader()
        await model.stopAllForTermination()
        try await model.saveLatestJobsForTermination()
        let restored = AppViewModel(paths: f.paths, systemTempRoot: root.appendingPathComponent("temp"), credentialStore: IsolatedKey())
        await restored.waitForCredentialLoading()
        XCTAssertFalse(restored.queueSleep.isEnabled)
        XCTAssertEqual(restored.readableJobs.first?.id, queuedID)
        XCTAssertNil(restored.openAIKey)
        await restored.stopAllForTermination()
    }

    func testPrepaidLimitTimeoutAndAudioSizeDoNotLoop() async throws {
        let mock = TimedOutRequest()
        let blocked = OpenAIClient(key: "fixture", transport: mock, allowance: .init(Decimal(string: "0.02")))
        do {
            _ = try await blocked.send(blocked.request("responses"), amount: 1, budget: .init(), limit: 4)
            XCTFail()
        } catch { XCTAssertEqual(error as? OpenAIError, .budget) }
        let before = await mock.sent
        XCTAssertEqual(before, 0)
        let client = OpenAIClient(key: "fixture", transport: mock)
        do {
            _ = try await client.send(client.request("responses"), amount: 1, budget: .init(), limit: 4)
            XCTFail()
        } catch let failure as OpenAIResultUnknown {
            XCTAssertEqual(failure.diagnostic.category, .urlSessionTimeout)
            XCTAssertEqual(failure.diagnostic.stage, .generation)
            XCTAssertEqual(failure.diagnostic.errorChain.first?.code, -1001)
        }
        let sent = await mock.sent
        XCTAssertEqual(sent, 1)
        let tooLarge = Data(count: ((50 << 20) - "data:audio/mpeg;base64,".utf8.count) / 4 * 3 + 1)
        do {
            _ = try await client.review(audio: tooLarge, clip: AudioRange(0, 3000)!, text: "短句",
                selection: NSRange(location: 0, length: 2), keywords: [], background: "")
            XCTFail()
        } catch { XCTAssertEqual(error as? OpenAIError, .size) }
        let unchanged = await mock.sent
        XCTAssertEqual(unchanged, 1)
        for reply in [OpenAIReply(413, Data()), OpenAIReply(400, Data(#"{"error":{"code":"audio_too_large"}}"#.utf8))] {
            let once = FixtureOpenAI([reply])
            let api = OpenAIClient(key: "fixture", transport: once)
            do {
                _ = try await api.send(api.request("responses"), amount: 1, budget: .init(), limit: 1)
                XCTFail()
            } catch { XCTAssertEqual(error as? OpenAIError, .size) }
            let requests = await once.requests
            XCTAssertEqual(requests.count, 1)
        }
    }
}
