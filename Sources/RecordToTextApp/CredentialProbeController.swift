import Foundation
import RecordToTextCore

enum GoogleAIStudioCredentialStorageState: Equatable {
    case absent
    case stored
    case memoryOnly
    case unavailable
}

enum OpenAIKeyAction {
    case save, load, clear, session
}

@MainActor
final class CredentialProbeController: ObservableObject {
    @Published private(set) var isGoogleAIStudioCredentialLoading = true {
        didSet { host?.refreshQueueSleep() }
    }
    @Published private(set) var isGoogleAIStudioCredentialSaving = false {
        didSet { host?.refreshQueueSleep() }
    }
    @Published private(set) var googleAIStudioCredentialStorageState:
        GoogleAIStudioCredentialStorageState = .absent
    @Published private(set) var openAIKey: String?
    @Published private(set) var openAIKeyStatus = "尚未設定"
    @Published private(set) var keyBusy = false {
        didSet { host?.refreshQueueSleep() }
    }

    weak var host: AppViewModel?

    private let credentialStore: any GoogleAIStudioCredentialStoring
    private let openAIStore: (any GoogleAIStudioCredentialStoring)?
    private let credentialIOQueue = DispatchQueue(
        label: "record-to-text.credential-io",
        qos: .userInitiated
    )

    private var credentialLoadingTask: Task<Void, Never>?
    private var credentialMutationTask: Task<Bool, Never>?
    private var activeCredentialMutationCount = 0

    // Invalidate work still preparing a start, before it has entered runScope.
    private(set) var googleKeyGeneration = UUID()
    private(set) var openAIKeyGeneration = UUID()

    var legacySettingsCredentialMigrationPending = false
    var legacyLedgerCredentialMigrationPending = false
    private var credentialStoreSynchronizedForLegacyMigration = false

    init(
        credentialStore: any GoogleAIStudioCredentialStoring,
        openAIStore: (any GoogleAIStudioCredentialStoring)?
    ) {
        self.credentialStore = credentialStore
        self.openAIStore = openAIStore
    }

    deinit {
        credentialLoadingTask?.cancel()
    }

    static func normalizedAPIKey(_ value: String?) -> String? {
        guard let trimmed = value?.trimmingCharacters(in: .whitespacesAndNewlines),
              !trimmed.isEmpty
        else {
            return nil
        }
        return trimmed
    }

    var hasPendingGoogleAIStudioCredentialMigration: Bool {
        legacySettingsCredentialMigrationPending || legacyLedgerCredentialMigrationPending
    }

    var googleAIStudioCredentialStorageDescription: String {
        if isGoogleAIStudioCredentialLoading {
            return "正在載入 Google AI Studio 設定；其他功能可繼續使用，AI Studio 工作會在載入後開始。"
        }
        switch googleAIStudioCredentialStorageState {
        case .absent:
            return "尚未儲存憑證。貼上後按 Return、點「儲存到 Keychain」或關閉視窗即自動儲存。"
        case .stored:
            if hasPendingGoogleAIStudioCredentialMigration {
                return "API Key 已儲存於 macOS Keychain，但舊版設定或工作記錄尚未完成去密；請使用同一內容再按一次「儲存到 Keychain」。"
            }
            return "目前憑證已儲存於 macOS Keychain。編輯內容不會在每次鍵入時覆蓋舊憑證。"
        case .memoryOnly:
            return "目前憑證只在這次 App 開啟期間可用，尚未儲存到 Keychain；可按儲存重試。"
        case .unavailable:
            return "Keychain 狀態無法確認或更新；可再按儲存或清除重試。"
        }
    }

    func configureStartupState(
        hasLegacySettings: Bool,
        hasLegacyLedger: Bool,
        initialAPIKey: String?
    ) {
        legacySettingsCredentialMigrationPending = hasLegacySettings
        legacyLedgerCredentialMigrationPending = hasLegacyLedger
        googleAIStudioCredentialStorageState = initialAPIKey == nil ? .absent : .memoryOnly
    }

    func startInitialLoading(legacyAPIKey: String?) {
        if openAIStore != nil {
            Task { [weak self] in
                await self?.updateOpenAIKey(nil, action: .load)
            }
        }
        beginCredentialLoading(legacyAPIKey: legacyAPIKey)
    }

    private func performCredentialIO<T: Sendable>(
        _ operation: @escaping @Sendable (any GoogleAIStudioCredentialStoring) throws -> T
    ) async -> Result<T, Error> {
        let store = credentialStore
        let queue = credentialIOQueue
        return await withCheckedContinuation { continuation in
            queue.async {
                let result = Result<T, Error> {
                    try operation(store)
                }
                continuation.resume(returning: result)
            }
        }
    }

    /// A dedicated serial queue keeps blocking Keychain calls off both the main
    /// actor and Swift's cooperative executor while serializing all store access.
    private func beginCredentialLoading(legacyAPIKey: String?) {
        credentialLoadingTask = Task { [weak self] in
            guard let self else { return }
            let outcome: Result<String?, Error> = await self.performCredentialIO { store in
                let stored = try store.loadAPIKey()
                let resolved = stored ?? legacyAPIKey
                if stored == nil, resolved != nil {
                    try store.saveAPIKey(resolved)
                }
                return resolved
            }
            guard !Task.isCancelled, let host = self.host else { return }
            self.isGoogleAIStudioCredentialLoading = false
            host.queueScheduler.isCredentialLoadingForQueue = false
            switch outcome {
            case let .success(key):
                host.updateGoogleAIStudioAPIKeyInMemory(key)
                self.googleAIStudioCredentialStorageState = key == nil ? .absent : .stored
                self.credentialStoreSynchronizedForLegacyMigration =
                    self.hasPendingGoogleAIStudioCredentialMigration
                if self.legacySettingsCredentialMigrationPending {
                    host.persistSettings()
                }
                if self.legacyLedgerCredentialMigrationPending {
                    host.persistJobs()
                }
            case let .failure(error):
                self.googleAIStudioCredentialStorageState =
                    host.settings.googleAIStudioAPIKey == nil ? .unavailable : .memoryOnly
                let message = "Google AI Studio API Key 無法從 Keychain 載入：\(error.localizedDescription)。可在設定中重試；其他功能仍可使用。"
                host.alert = UserFacingAlert(
                    title: "部分資料未能載入",
                    message: [host.alert?.message, message].compactMap { $0 }.joined(separator: "\n\n")
                )
            }
            host.queueScheduler.scheduleQueueIfNeeded()
        }
    }

    func waitForCredentialLoadingTaskOnly() async {
        await credentialLoadingTask?.value
    }

    func waitForCredentialLoading() async {
        await credentialLoadingTask?.value
        try? await host?.flushJobPersistence()
    }

    func waitForPendingCredentialSaves() async {
        await credentialLoadingTask?.value
        while let pending = credentialMutationTask {
            _ = await pending.value
            if credentialMutationTask == pending {
                break
            }
        }
    }

    func canStartGoogle(with generation: UUID) -> Bool {
        guard !isGoogleAIStudioCredentialSaving, generation == googleKeyGeneration else {
            host?.alert = UserFacingAlert(
                title: "請重新確認金鑰",
                message: "金鑰已變更或正在儲存，請確認後重新開始或重送。"
            )
            return false
        }
        return true
    }

    /// Stores the credential in macOS Keychain and only keeps an in-memory
    /// copy for UI display and transient request execution.
    @discardableResult
    func setGoogleAIStudioAPIKey(_ apiKey: String?) async -> Bool {
        guard let host else { return false }
        if isGoogleAIStudioCredentialLoading || isGoogleAIStudioCredentialSaving
            || Self.normalizedAPIKey(apiKey) != Self.normalizedAPIKey(host.settings.googleAIStudioAPIKey)
        {
            googleKeyGeneration = UUID()
            for job in host.jobs where job.stage == .queued && job.snapshot.backendType.google {
                host.queueScheduler.revokeQueuedStart(job.id)
            }
        }
        let previousMutation = credentialMutationTask
        let loadingTask = credentialLoadingTask
        activeCredentialMutationCount += 1
        isGoogleAIStudioCredentialSaving = true

        let task = Task { @MainActor [weak self] () -> Bool in
            await loadingTask?.value
            _ = await previousMutation?.value
            guard let self else { return false }
            return await self.performSetGoogleAIStudioAPIKeyBody(apiKey)
        }
        credentialMutationTask = task
        defer {
            activeCredentialMutationCount = max(0, activeCredentialMutationCount - 1)
            isGoogleAIStudioCredentialSaving = activeCredentialMutationCount > 0
            if credentialMutationTask == task {
                credentialMutationTask = nil
            }
        }
        return await task.value
    }

    private func performSetGoogleAIStudioAPIKeyBody(_ apiKey: String?) async -> Bool {
        guard let host else { return false }
        let normalized = Self.normalizedAPIKey(apiKey)
        if normalized == nil {
            return await clearGoogleAIStudioAPIKey()
        }
        if normalized == Self.normalizedAPIKey(host.settings.googleAIStudioAPIKey),
           googleAIStudioCredentialStorageState == .stored,
           !hasPendingGoogleAIStudioCredentialMigration
        {
            return true
        }

        let saveOutcome = await performCredentialIO { store in
            try store.saveAPIKey(normalized)
        }
        switch saveOutcome {
        case .success:
            host.updateGoogleAIStudioAPIKeyInMemory(normalized)
            googleAIStudioCredentialStorageState = .stored
            if hasPendingGoogleAIStudioCredentialMigration {
                credentialStoreSynchronizedForLegacyMigration = true
            }
            let settingsSaved = host.persistSettings()
            let ledgerSaved = await host.finishLegacyLedgerMigration()
            return settingsSaved && ledgerSaved
        case let .failure(error):
            credentialStoreSynchronizedForLegacyMigration = false
            host.updateGoogleAIStudioAPIKeyInMemory(normalized)
            googleAIStudioCredentialStorageState = .memoryOnly
            host.alert = UserFacingAlert(
                title: "無法儲存 API Key",
                message: "API Key 只會保留到這次開啟 App 結束，可用同一內容重試：\(error.localizedDescription)"
            )
            return false
        }
    }

    /// Clears a credential as a small transaction. Any legacy JSON copies are
    /// first backed by a confirmed Keychain value and then redacted. The
    /// Keychain item is deleted only after every pending redaction succeeds.
    private func clearGoogleAIStudioAPIKey() async -> Bool {
        guard let host else { return false }
        let previousSettings = host.settings
        let previousAPIKey = Self.normalizedAPIKey(previousSettings.googleAIStudioAPIKey)

        if hasPendingGoogleAIStudioCredentialMigration,
           !(await ensureLegacyCredentialStoreIsSynchronizedAsync(credential: previousAPIKey))
        {
            host.alert = UserFacingAlert(
                title: "無法清除 API Key",
                message: "舊版憑證還沒有安全寫入 Keychain，因此 App 沒有改寫舊版 JSON，也沒有刪除憑證。請稍後再試。"
            )
            return false
        }

        host.updateGoogleAIStudioAPIKeyInMemory(nil)

        let settingsSanitized = !legacySettingsCredentialMigrationPending || host.persistSettings()
        let ledgerSanitized = await host.finishLegacyLedgerMigration()
        guard settingsSanitized, ledgerSanitized else {
            host.restoreSettingsSnapshot(previousSettings)
            googleAIStudioCredentialStorageState = previousAPIKey == nil ? .unavailable : .stored
            host.alert = UserFacingAlert(
                title: "無法清除 API Key",
                message: "舊版設定或工作記錄還沒有全部去除憑證，因此 Keychain 內的 API Key 已保留，避免下次開啟時出現不一致。請排除儲存問題後再試。"
            )
            return false
        }

        let deleteOutcome = await performCredentialIO { store in
            try store.saveAPIKey(nil)
        }
        switch deleteOutcome {
        case .success:
            googleAIStudioCredentialStorageState = .absent
            credentialStoreSynchronizedForLegacyMigration = false
            return true
        case let .failure(error):
            await handleDeleteFailure(previousSettings: previousSettings, previousAPIKey: previousAPIKey, error: error)
            return false
        }
    }

    private func handleDeleteFailure(
        previousSettings: AppSettings,
        previousAPIKey: String?,
        error: Error
    ) async {
        guard let host else { return }
        let restorationSucceeded: Bool
        if let previousAPIKey {
            let restoreOutcome = await performCredentialIO { store in
                try store.saveAPIKey(previousAPIKey)
            }
            if case .success = restoreOutcome {
                restorationSucceeded = true
            } else {
                restorationSucceeded = false
            }
        } else {
            restorationSucceeded = false
        }

        host.restoreSettingsSnapshot(previousSettings)
        googleAIStudioCredentialStorageState = restorationSucceeded ? .stored : .unavailable
        host.alert = UserFacingAlert(
            title: "無法清除 API Key",
            message: restorationSucceeded
                ? "Keychain 刪除回報失敗，App 已回存原本憑證，目前仍可使用。請再試一次：\(error.localizedDescription)"
                : "Keychain 刪除失敗，也無法確認原憑證是否已回存。App 已保留這次開啟期間的憑證，請稍後再試：\(error.localizedDescription)"
        )
    }

    func ensureLegacyCredentialStoreIsSynchronizedAsync(
        credential explicitCredential: String? = nil
    ) async -> Bool {
        guard !isGoogleAIStudioCredentialLoading else { return false }
        if credentialStoreSynchronizedForLegacyMigration { return true }
        let credential = explicitCredential ?? Self.normalizedAPIKey(host?.settings.googleAIStudioAPIKey)
        let outcome = await performCredentialIO { store in
            try store.saveAPIKey(credential)
        }
        return applyLegacySyncOutcome(outcome, credential: credential)
    }

    /// Before redacting the only legacy JSON copy, require a confirmed Keychain
    /// backup. If Keychain is unavailable, the old file remains untouched.
    func ensureLegacyCredentialStoreIsSynchronized(
        credential explicitCredential: String? = nil
    ) -> Bool {
        guard !isGoogleAIStudioCredentialLoading else { return false }
        if credentialStoreSynchronizedForLegacyMigration { return true }
        let credential = explicitCredential ?? Self.normalizedAPIKey(host?.settings.googleAIStudioAPIKey)
        let store = credentialStore
        let outcome = Result<Void, Error> {
            try credentialIOQueue.sync {
                try store.saveAPIKey(credential)
            }
        }
        return applyLegacySyncOutcome(outcome, credential: credential)
    }

    private func applyLegacySyncOutcome(_ outcome: Result<Void, Error>, credential: String?) -> Bool {
        switch outcome {
        case .success:
            credentialStoreSynchronizedForLegacyMigration = true
            googleAIStudioCredentialStorageState = credential == nil ? .absent : .stored
            return true
        case let .failure(error):
            host?.alert = UserFacingAlert(
                title: "舊版 API Key 尚未遷移",
                message: "Keychain 仍無法儲存 API Key，因此 App 沒有改寫含舊版憑證的 JSON，以避免遺失：\(error.localizedDescription)"
            )
            return false
        }
    }

    func clearLegacyCredentialSynchronizationIfFinished() {
        if !legacySettingsCredentialMigrationPending, !legacyLedgerCredentialMigrationPending {
            credentialStoreSynchronizedForLegacyMigration = false
        }
    }

    func updateOpenAIKey(_ value: String?, action: OpenAIKeyAction) async {
        guard !keyBusy else { return }
        let key = Self.normalizedAPIKey(value)
        guard key != nil || action == .load || action == .clear else { return }
        openAIKeyGeneration = UUID()
        host?.openAIBatch.clearGrants()
        if action == .session {
            openAIKey = key
            openAIKeyStatus = "僅本次使用"
            return
        }
        guard let store = openAIStore else { return }
        keyBusy = true
        openAIKeyStatus = action == .load ? "讀取中" : "寫入中"
        defer { keyBusy = false }
        do {
            let saved = try await Task.detached { () -> String? in
                if action == .load { return try store.loadAPIKey() }
                try store.saveAPIKey(action == .clear ? nil : key)
                return action == .clear ? nil : key
            }.value
            openAIKey = saved
            openAIKeyStatus = saved == nil ? "尚未設定" : "已儲存到 Keychain"
        } catch {
            openAIKeyStatus = action == .load ? "無法讀取" : "寫入失敗，保留先前金鑰"
        }
    }
}
