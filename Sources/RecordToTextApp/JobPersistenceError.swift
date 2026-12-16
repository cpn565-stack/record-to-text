import Foundation
import RecordToTextCore

enum JobPersistenceError: LocalizedError {
    case unreadableJournal(String)
    case credentialLoading
    case credentialMigration
    case timedOut
    case writeFailed(String)

    var errorDescription: String? {
        switch self {
        case let .unreadableJournal(detail):
            return "既有工作紀錄無法讀取，為避免覆寫原始資料，已停止儲存。\(detail)"
        case .credentialLoading:
            return "仍在等待 Keychain 載入舊版 API Key，尚未改寫工作紀錄。請完成或取消系統的金鑰授權視窗，再重試儲存。"
        case .credentialMigration:
            return "舊版 API Key 尚未成功備份至 Keychain，因此保留原始工作紀錄。請在設定中處理金鑰儲存問題後重試。"
        case .timedOut:
            return "等待工作紀錄寫入逾時；背景儲存可能仍在進行，請稍候重試。"
        case let .writeFailed(detail):
            return "工作紀錄寫入失敗：\(detail)"
        }
    }
}

/// Manages serialized job-ledger journal writes, debounced settings writes,
/// and legacy credential-migration redaction for `AppViewModel`.
@MainActor
final class AppPersistenceDriver {
    weak var host: AppViewModel?

    private(set) var persistenceRevision: UInt64 = 0
    private(set) var durablePersistenceRevision: UInt64 = 0
    private(set) var jobPersistenceLoadBlocked = false
    private(set) var jobPersistenceDeferred = false
    private(set) var persistenceSubmission: Task<Void, Never>?
    private(set) var pendingPersistenceSubmission: (PersistenceSnapshot, JobPersistenceCoordinator.Urgency)?

    private var jobPersistenceLoadFailure: String?
    private var settingsPersistenceLoadBlocked = false
    private var glossaryPersistenceLoadBlocked = false
    private var syncedRecentJobsState: (jobsRevision: UInt64, recentRevision: UInt64)?
    private var settingsPersistTask: Task<Void, Never>?
    private static let settingsPersistInterval: Duration = .milliseconds(600)

    private let paths: ApplicationPaths
    private let glossaryRepository: JSONRepository<GlossaryCollection>
    private let saveSettingsValue: (AppSettings) throws -> Void
    private let jobLedgerSaveOverride: ((JobLedgerCollection) throws -> Void)?

    private lazy var jobPersistence = JobPersistenceCoordinator(
        initialRevision: persistenceRevision,
        writer: { [paths, jobLedgerSaveOverride] snapshot in
            try jobLedgerSaveOverride?(JobLedgerCollection(jobs: snapshot.canonical().jobs))
            try JobPersistenceStore(journalURL: paths.jobJournal).write(snapshot)
            OutputPublicationStore(paths: paths).prune(after: snapshot)
            AstraTurnIndexStore(paths: paths).prune(after: snapshot)
        },
        observer: { [weak self] status in
            Task { @MainActor in self?.applyPersistenceStatus(status) }
        }
    )

    init(
        paths: ApplicationPaths,
        glossaryRepository: JSONRepository<GlossaryCollection>,
        saveSettingsValue: @escaping (AppSettings) throws -> Void,
        jobLedgerSaveOverride: ((JobLedgerCollection) throws -> Void)?
    ) {
        self.paths = paths
        self.glossaryRepository = glossaryRepository
        self.saveSettingsValue = saveSettingsValue
        self.jobLedgerSaveOverride = jobLedgerSaveOverride
    }

    deinit {
        settingsPersistTask?.cancel()
        persistenceSubmission?.cancel()
    }

    var blocksSleep: Bool {
        persistenceSubmission != nil || pendingPersistenceSubmission != nil
            || durablePersistenceRevision < persistenceRevision
            || jobPersistenceLoadBlocked || jobPersistenceDeferred
    }

    func configureStartup(_ startup: StartupInventory.PersistedStartupState) {
        settingsPersistenceLoadBlocked = startup.settingsBlocked
        glossaryPersistenceLoadBlocked = startup.glossariesBlocked
        jobPersistenceLoadBlocked = startup.jobsBlocked
        jobPersistenceLoadFailure = startup.jobsFailure
        persistenceRevision = startup.revision
        durablePersistenceRevision = startup.revision
    }

    func scheduleSettingsPersist() {
        settingsPersistTask?.cancel()
        settingsPersistTask = Task { [weak self] in
            try? await Task.sleep(for: Self.settingsPersistInterval)
            guard let self, !Task.isCancelled else { return }
            self.persistSettings()
            self.settingsPersistTask = nil
        }
    }

    func flushPendingSettingsPersistence() {
        guard settingsPersistTask != nil else { return }
        settingsPersistTask?.cancel()
        settingsPersistTask = nil
        persistSettings()
    }

    @discardableResult
    func persistSettings() -> Bool {
        guard let host, !settingsPersistenceLoadBlocked else { return false }
        if host.credentialProbe.legacySettingsCredentialMigrationPending,
           !host.credentialProbe.ensureLegacyCredentialStoreIsSynchronized()
        {
            return false
        }
        do {
            try saveSettingsValue(host.settings)
            host.credentialProbe.legacySettingsCredentialMigrationPending = false
            host.credentialProbe.clearLegacyCredentialSynchronizationIfFinished()
            return true
        } catch {
            host.showAlert("無法儲存設定", error.localizedDescription)
            return false
        }
    }

    func persistGlossaries() {
        guard let host, !glossaryPersistenceLoadBlocked else { return }
        do { try glossaryRepository.save(host.glossaryCollection) }
        catch { host.showAlert("無法儲存詞庫", error.localizedDescription) }
    }

    @discardableResult
    func persistJobs(
        urgency: JobPersistenceCoordinator.Urgency = .critical,
        jobsRevision: UInt64,
        recentRevision: UInt64
    ) -> Bool {
        guard let host else { return false }
        guard !jobPersistenceLoadBlocked else {
            jobPersistenceDeferred = true
            return false
        }
        if host.credentialProbe.legacyLedgerCredentialMigrationPending,
           !host.credentialProbe.ensureLegacyCredentialStoreIsSynchronized()
        {
            jobPersistenceDeferred = true
            return false
        }
        jobPersistenceDeferred = false
        let coordinator = jobPersistence
        persistenceRevision += 1
        if syncedRecentJobsState?.jobsRevision != jobsRevision
            || syncedRecentJobsState?.recentRevision != recentRevision
        {
            let updatedRecent = JobRetentionPolicy.syncedRecentSummaries(jobs: host.jobs, recentJobs: host.recentJobs)
            if host.recentJobs != updatedRecent { host.replaceRecentJobs(updatedRecent) }
            syncedRecentJobsState = (jobsRevision, host.currentRecentJobsMutationRevision)
        }
        var snapshot = PersistenceSnapshot(
            revision: persistenceRevision,
            jobs: host.jobs,
            recentJobs: host.recentJobs,
            recentHistoryLimit: max(host.settings.recentJobLimit, 0)
        )
        snapshot.pendingCleanup = host.recoveryCleanup.pendingCleanup
        let migrating = host.credentialProbe.legacyLedgerCredentialMigrationPending
        let effectiveUrgency: JobPersistenceCoordinator.Urgency = pendingPersistenceSubmission?.1 == .critical ? .critical : urgency
        pendingPersistenceSubmission = (snapshot, effectiveUrgency)
        if persistenceSubmission == nil {
            persistenceSubmission = Task { [weak self] in
                guard let self else { return }
                while let (next, nextUrgency) = self.pendingPersistenceSubmission {
                    self.pendingPersistenceSubmission = nil
                    await coordinator.submit(next, urgency: nextUrgency)
                    if let host = self.host, host.credentialProbe.legacyLedgerCredentialMigrationPending {
                        do {
                            try await coordinator.flush(throughRevision: next.revision)
                            try self.removeLegacyPlaintextLedgerIfPresent()
                            host.credentialProbe.legacyLedgerCredentialMigrationPending = false
                            host.credentialProbe.clearLegacyCredentialSynchronizationIfFinished()
                        } catch {
                            host.setJobPersistenceError(error.localizedDescription)
                        }
                    }
                }
                self.persistenceSubmission = nil
                self.host?.refreshQueueSleep()
            }
        }
        host.refreshQueueSleep()
        return !migrating
    }

    private func removeLegacyPlaintextLedgerIfPresent() throws {
        let fileManager = FileManager.default
        guard fileManager.fileExists(atPath: paths.jobLedger.path) else { return }
        try fileManager.removeItem(at: paths.jobLedger)
    }

    func finishLegacyLedgerMigration() async -> Bool {
        guard let host else { return false }
        guard host.credentialProbe.legacyLedgerCredentialMigrationPending else { return true }
        guard host.credentialProbe.ensureLegacyCredentialStoreIsSynchronized() else { return false }
        host.persistJobs()
        do { try await flushJobPersistence() } catch { return false }
        return !host.credentialProbe.legacyLedgerCredentialMigrationPending
    }

    func flushJobPersistence(timeout: Duration = .seconds(5)) async throws {
        guard let host else { return }
        if jobPersistenceLoadBlocked {
            let error = JobPersistenceError.unreadableJournal(jobPersistenceLoadFailure ?? "")
            host.setJobPersistenceError(error.localizedDescription)
            throw error
        }
        if jobPersistenceDeferred {
            let error = host.isGoogleAIStudioCredentialLoading ? JobPersistenceError.credentialLoading : .credentialMigration
            host.setJobPersistenceError(error.localizedDescription)
            throw error
        }
        let submission = persistenceSubmission
        let target = persistenceRevision
        let coordinator = jobPersistence
        do {
            try await CloudSegmentBudget(limit: timeout).withDeadline(stage: "persistence") {
                await submission?.value
                try await coordinator.flush(throughRevision: target)
            }
        } catch {
            let status = await coordinator.status
            applyPersistenceStatus(status)
            let failure: Error = status.error.map(JobPersistenceError.writeFailed)
                ?? (error is CloudSegmentDeadlineExceeded ? JobPersistenceError.timedOut : error)
            host.setJobPersistenceError(failure.localizedDescription)
            throw failure
        }
        applyPersistenceStatus(await coordinator.status)
    }

    private func applyPersistenceStatus(_ status: JobPersistenceCoordinator.Status) {
        guard status.lastDurableRevision >= durablePersistenceRevision else { return }
        durablePersistenceRevision = status.lastDurableRevision
        host?.setJobPersistenceError(status.error)
        host?.refreshQueueSleep()
    }

    func saveLatestJobsForTermination(timeout: Duration = .seconds(5)) async throws {
        guard let host else { return }
        let budget = CloudSegmentBudget(limit: timeout)
        if host.credentialProbe.legacyLedgerCredentialMigrationPending, host.isGoogleAIStudioCredentialLoading {
            do {
                try await budget.withDeadline(stage: "credential-loading") {
                    await host.credentialProbe.waitForCredentialLoadingTaskOnly()
                }
            } catch {
                let failure: Error = error is CloudSegmentDeadlineExceeded ? JobPersistenceError.credentialLoading : error
                host.setJobPersistenceError(failure.localizedDescription)
                throw failure
            }
        }
        host.persistJobs()
        try await flushJobPersistence(timeout: budget.remaining())
    }

    func retryJobPersistence() async {
        guard let host else { return }
        host.persistJobs()
        do {
            try await flushJobPersistence()
            host.setJobPersistenceError(nil)
        } catch {
            host.setJobPersistenceError(error.localizedDescription)
        }
    }
}
