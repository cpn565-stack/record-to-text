import Foundation
import XCTest
@testable import RecordToTextApp
@testable import RecordToTextCore

final class SettingsConnectionContextTests: XCTestCase {
    func testCompletedProbeKeepsItsContextAndTimestampUntilConfigurationChanges() {
        let context = studioContext()
        let checkedAt = Date(timeIntervalSince1970: 1_800_000_000)
        var state = SettingsConnectionTestState()
        let generation = state.begin(context: context)

        XCTAssertTrue(state.isTesting)
        XCTAssertNil(state.completedAt)
        XCTAssertTrue(state.complete(
            generation: generation, currentContext: context,
            succeeded: true, message: "model available", at: checkedAt
        ))
        XCTAssertEqual(state.context, context)
        XCTAssertEqual(state.completedAt, checkedAt)
        XCTAssertEqual(state.succeeded, true)
        XCTAssertEqual(state.statusLabel, "這組設定連線可用")
        XCTAssertFalse(state.invalidateIfContextChanged(to: context))
        XCTAssertEqual(state.completedAt, checkedAt)

        let changed = studioContext(revision: context.credentialRevision, modelID: "other-model")
        XCTAssertTrue(state.invalidateIfContextChanged(to: changed))
        XCTAssertNil(state.result)
        XCTAssertNil(state.context)
        XCTAssertNil(state.completedAt)
        XCTAssertTrue(state.needsValidation)
        XCTAssertEqual(state.statusLabel, "設定已變更，請重新驗證")
    }

    func testCredentialBackendAndModelEditsRejectLateStudioResult() {
        let original = studioContext()
        let changes = [
            studioContext(revision: UUID(), modelID: original.modelID),
            ConnectionProbeContext(
                backend: .vertexAI, credentialRevision: original.credentialRevision, modelID: original.modelID
            ),
            studioContext(revision: original.credentialRevision, modelID: "other-model")
        ]

        for changed in changes {
            var state = SettingsConnectionTestState()
            let generation = state.begin(context: original)
            XCTAssertTrue(state.invalidateIfContextChanged(to: changed))
            XCTAssertFalse(state.complete(
                generation: generation, currentContext: changed, succeeded: true, message: "late success"
            ))
            XCTAssertFalse(state.isTesting)
            XCTAssertNil(state.succeeded)
            XCTAssertNil(state.result)
            XCTAssertTrue(state.needsValidation)
        }
    }

    func testProjectLocationAndGcloudConfigurationEditsInvalidateVertexProbe() {
        let original = vertexContext()
        var changedProject = original
        changedProject.projectID = "project-b"
        var changedLocation = original
        changedLocation.location = "us-central1"
        var changedConfig = original
        changedConfig.gcloudConfigurationIdentity = "/custom/gcloud\n/config-b\nprofile-b"

        for changed in [changedProject, changedLocation, changedConfig] {
            var state = SettingsConnectionTestState()
            let generation = state.begin(context: original)
            XCTAssertTrue(state.invalidateIfContextChanged(to: changed))
            XCTAssertFalse(state.complete(
                generation: generation, currentContext: changed, succeeded: true, message: "late success"
            ))
            XCTAssertTrue(state.needsValidation)
            XCTAssertNil(state.completedAt)
        }
    }

    func testCompletionBeforeOnChangeStillRejectsChangedLiveContext() {
        let original = vertexContext()
        var edited = original
        edited.location = "europe-west1"
        var state = SettingsConnectionTestState()
        let generation = state.begin(context: original)

        // Simulate a callback winning the scheduling race with SwiftUI onChange.
        XCTAssertFalse(state.complete(
            generation: generation, currentContext: edited, succeeded: true, message: "wrong green state"
        ))
        XCTAssertFalse(state.isTesting)
        XCTAssertTrue(state.needsValidation)
        XCTAssertNil(state.result)
        XCTAssertNotEqual(state.generation, generation)
    }

    func testOlderGenerationCannotOverwriteNewProbeEvenForIdenticalContext() {
        let context = studioContext()
        var state = SettingsConnectionTestState()
        let olderGeneration = state.begin(context: context)
        let currentGeneration = state.begin(context: context)

        XCTAssertFalse(state.complete(
            generation: olderGeneration, currentContext: context, succeeded: true, message: "stale"
        ))
        state.handleCancellation(generation: olderGeneration)
        XCTAssertTrue(state.isTesting)
        XCTAssertTrue(state.complete(
            generation: currentGeneration, currentContext: context, succeeded: false, message: "current failure"
        ))
        XCTAssertEqual(state.result, "current failure")
        XCTAssertEqual(state.succeeded, false)
    }

    func testFailedCredentialDoesNotAutoSaveAfterModelEditOrPendingRetest() {
        let original = studioContext()
        let otherModel = studioContext(revision: original.credentialRevision, modelID: "other-model")
        var state = SettingsConnectionTestState()
        let firstGeneration = state.begin(context: original)
        XCTAssertTrue(state.complete(
            generation: firstGeneration, currentContext: original, succeeded: false, message: "rejected"
        ))
        XCTAssertTrue(state.invalidateIfContextChanged(to: otherModel))
        XCTAssertTrue(state.blocksAutoSave(credentialRevision: original.credentialRevision))
        XCTAssertNil(GoogleAIStudioAPIKeyDraftPolicy.pendingAutoSaveDraft(
            normalizedDraft: "changed-draft", normalizedInMemoryAPIKey: "saved-value",
            credentialRevision: original.credentialRevision, testState: state
        ))

        let retry = state.begin(context: otherModel)
        XCTAssertTrue(state.blocksAutoSave(credentialRevision: original.credentialRevision))
        XCTAssertTrue(state.complete(
            generation: retry, currentContext: otherModel, succeeded: true, message: "available"
        ))
        XCTAssertFalse(state.blocksAutoSave(credentialRevision: original.credentialRevision))
        XCTAssertEqual(GoogleAIStudioAPIKeyDraftPolicy.pendingAutoSaveDraft(
            normalizedDraft: "changed-draft", normalizedInMemoryAPIKey: "saved-value",
            credentialRevision: original.credentialRevision, testState: state
        ), "changed-draft")
    }

    func testChangingCredentialRevisionRestoresDraftEligibilityWithoutRetainingSecret() {
        let original = studioContext()
        var state = SettingsConnectionTestState()
        let generation = state.begin(context: original)
        state.complete(generation: generation, currentContext: original, succeeded: false, message: "rejected")

        let edited = studioContext()
        state.invalidateIfContextChanged(to: edited)
        XCTAssertFalse(state.blocksAutoSave(credentialRevision: edited.credentialRevision))
        XCTAssertEqual(GoogleAIStudioAPIKeyDraftPolicy.pendingAutoSaveDraft(
            normalizedDraft: "new-draft", normalizedInMemoryAPIKey: "saved-value",
            credentialRevision: edited.credentialRevision, testState: state
        ), "new-draft")
        XCTAssertNil(GoogleAIStudioAPIKeyDraftPolicy.pendingAutoSaveDraft(
            normalizedDraft: nil, normalizedInMemoryAPIKey: "saved-value",
            credentialRevision: edited.credentialRevision, testState: state
        ))
    }

    func testDisappearRejectsLateCompletionAndClearsTransientContext() {
        let context = studioContext()
        var state = SettingsConnectionTestState()
        let generation = state.begin(context: context)
        state.cancelForDisappear()

        XCTAssertFalse(state.complete(
            generation: generation, currentContext: context, succeeded: true, message: "late success"
        ))
        XCTAssertFalse(state.isTesting)
        XCTAssertNil(state.context)
        XCTAssertNil(state.completedAt)
        XCTAssertNil(state.result)
        XCTAssertNil(state.rejectedCredentialRevision)
    }

    @MainActor
    func testStaleContextDoesNotTriggerFailureShake() {
        let controller = SettingsConnectionTestController()
        let original = studioContext()
        let generation = controller.apiKeyTestState.begin(context: original)
        let changed = studioContext(revision: original.credentialRevision, modelID: "other-model")

        XCTAssertFalse(controller.completeAPIKeyTest(
            generation: generation, currentContext: changed, succeeded: false, message: "old failure"
        ))
        XCTAssertEqual(controller.apiKeyFailureShakeTrigger, 0)
        XCTAssertTrue(controller.apiKeyTestState.needsValidation)
        XCTAssertNil(controller.apiKeyTestState.rejectedCredentialRevision)
    }

    func testCredentialStorageStatusIsIndependentOfServiceProbe() {
        let absent = CredentialStoragePresentation(
            state: .absent, isLoading: false, isSaving: false, migrationPending: false
        )
        let stored = CredentialStoragePresentation(
            state: .stored, isLoading: false, isSaving: false, migrationPending: false
        )
        let memoryOnly = CredentialStoragePresentation(
            state: .memoryOnly, isLoading: false, isSaving: false, migrationPending: false
        )
        let unavailable = CredentialStoragePresentation(
            state: .unavailable, isLoading: false, isSaving: false, migrationPending: false
        )

        XCTAssertEqual(absent.title, "尚未儲存金鑰")
        XCTAssertEqual(stored.title, "已儲存於 Keychain")
        XCTAssertFalse(stored.needsAttention)
        XCTAssertEqual(memoryOnly.title, "僅本次開啟有效 · 尚未存入 Keychain")
        XCTAssertTrue(memoryOnly.needsAttention)
        XCTAssertEqual(unavailable.title, "Keychain 狀態無法確認")
        XCTAssertTrue(unavailable.needsAttention)

        let context = studioContext()
        var probe = SettingsConnectionTestState()
        let generation = probe.begin(context: context)
        probe.complete(generation: generation, currentContext: context, succeeded: true, message: "available")
        XCTAssertEqual(probe.succeeded, true)
        XCTAssertTrue(memoryOnly.needsAttention, "Successful validation does not imply durable storage")
    }

    func testCredentialLoadingSavingAndMigrationKeepDistinctPresentation() {
        XCTAssertEqual(CredentialStoragePresentation(
            state: .stored, isLoading: true, isSaving: false, migrationPending: false
        ).title, "正在讀取 Keychain")
        XCTAssertEqual(CredentialStoragePresentation(
            state: .memoryOnly, isLoading: false, isSaving: true, migrationPending: false
        ).title, "正在儲存至 Keychain")
        let migration = CredentialStoragePresentation(
            state: .stored, isLoading: false, isSaving: false, migrationPending: true
        )
        XCTAssertEqual(migration.title, "已存入 Keychain · 舊資料待清理")
        XCTAssertTrue(migration.needsAttention)
    }

    func testGcloudIdentityTracksSelectedConfigurationAndIgnoresCredentialEnvironmentValues() {
        let environment = [
            "CLOUDSDK_CONFIG": "/config-a",
            "CLOUDSDK_ACTIVE_CONFIG_NAME": "profile-a",
            "HF_TOKEN": "unrelated-sensitive-value",
            "GOOGLE_API_KEY": "unrelated-secret"
        ]
        let original = ConnectionProbeContext.gcloudIdentity(customPath: " /custom/gcloud ", environment: environment)
        XCTAssertEqual(original, "/custom/gcloud\n/config-a\nprofile-a")
        XCTAssertFalse(original.contains("unrelated"))
        XCTAssertNotEqual(original, ConnectionProbeContext.gcloudIdentity(
            customPath: "/other/gcloud", environment: environment
        ))
        var changed = environment
        changed["CLOUDSDK_CONFIG"] = "/config-b"
        XCTAssertNotEqual(original, ConnectionProbeContext.gcloudIdentity(customPath: "/custom/gcloud", environment: changed))
        changed = environment
        changed["CLOUDSDK_ACTIVE_CONFIG_NAME"] = "profile-b"
        XCTAssertNotEqual(original, ConnectionProbeContext.gcloudIdentity(customPath: "/custom/gcloud", environment: changed))
    }

    func testGcloudLoginFallbackNamesTheCredentialModeUsedByTheService() {
        let fallback = GCloudAuthError.commandFailed(status: 1, message: " \n").localizedDescription
        XCTAssertTrue(fallback.contains("gcloud auth login"))
        XCTAssertTrue(fallback.contains("gcloud CLI"))
        XCTAssertFalse(fallback.contains("application-default"))
        XCTAssertTrue(GCloudAuthError.commandFailed(status: 1, message: "specific CLI failure")
            .localizedDescription.contains("specific CLI failure"))
    }

    func testR2BodyRequired() throws {
        for text in ["[00:00 - 00:06]", "[00:00 - 00:06]\n講者 1：", "…\u{200B}", "【靜音】", "【摘要】\n只有摘要",
                     "[00:00 - 00:06]\n【分段時間】", "【此處約缺少 6 秒：模型達到 token 上限，已跳過此片段】",
                     "【第 1/2 段未完成｜無有效內容】\n【第 2/2 段未完成｜無有效內容】"] {
            XCTAssertThrowsError(try OutputContractValidator.validate(text: text, path: "test"))
        }
        for text in ["嗯", "不", "OK", "3", "12:30", "2026-12-12", "[00:00 - 00:06]\n甲：不"] {
            XCTAssertEqual(try OutputContractValidator.validate(text: text, path: "test"), text)
        }
    }

    func testR5FailedDraftEntrypoints() {
        let ctx = studioContext()
        var state = SettingsConnectionTestState()
        let token = state.begin(context: ctx)
        _ = state.complete(generation: token, currentContext: ctx, succeeded: false, message: "failed")
        var writes = [String]()
        for entry in GoogleAIStudioAPIKeyDraftPolicy.Entry.allCases {
            GoogleAIStudioAPIKeyDraftPolicy.commit(entry, context: ctx, draft: "bad", saved: "old",
                storage: .stored, state: state) { writes.append($0) }
            XCTAssertEqual(writes, entry == .explicit ? ["bad"] : [])
        }
    }

    @MainActor func testR5EntrypointsWriteOnlyExplicitSaveToCredentialStore() async throws {
        final class Store: GoogleAIStudioCredentialStoring, @unchecked Sendable {
            private let lock = NSLock()
            private var writes = [String]()
            func loadAPIKey() throws -> String? { "original-fixture" }
            func saveAPIKey(_ value: String?) throws { lock.withLock { writes.append(value ?? "") } }
            var saved: [String] { lock.withLock { writes } }
        }
        let root = try TestSupport.makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = Store()
        let model = AppViewModel(paths: ApplicationPaths(root: root.appendingPathComponent("State")),
            systemTempRoot: root.appendingPathComponent("temp"), credentialStore: store)
        await model.waitForCredentialLoading()
        let context = studioContext()
        for entry in GoogleAIStudioAPIKeyDraftPolicy.Entry.allCases {
            var state = SettingsConnectionTestState()
            let generation = state.begin(context: context)
            _ = state.complete(generation: generation, currentContext: context, succeeded: false, message: "failed")
            let save = GoogleAIStudioAPIKeyDraftPolicy.saveTask(entry, context: context, draft: "failed-fixture",
                saved: "original-fixture", state: state, viewModel: model)
            state.cancelForDisappear()
            await save.value
            XCTAssertEqual(store.saved, entry == .explicit ? ["failed-fixture"] : [])
            XCTAssertEqual(model.settings.googleAIStudioAPIKey, entry == .explicit ? "failed-fixture" : "original-fixture")
        }
        await model.stopAllForTermination()
    }

    private func studioContext(revision: UUID = UUID(), modelID: String = "gemini-test") -> ConnectionProbeContext {
        ConnectionProbeContext(backend: .googleAIStudio, credentialRevision: revision, modelID: modelID)
    }

    private func vertexContext() -> ConnectionProbeContext {
        ConnectionProbeContext(
            backend: .vertexAI, credentialRevision: UUID(), modelID: "gemini-test",
            projectID: "project-a", location: "global", gcloudConfigurationIdentity: "/gcloud\n/config-a\nprofile-a"
        )
    }
}
