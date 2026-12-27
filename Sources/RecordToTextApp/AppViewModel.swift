import AppKit
import Foundation
import RecordToTextCore
import SwiftUI
import UniformTypeIdentifiers
import UserNotifications

struct UserFacingAlert: Identifiable {
    let id = UUID()
    let title: String
    let message: String
}

enum ModelDownloadPhase: Equatable {
    case idle
    case importingLocal
    case downloading
    case succeeded(String)
    case failed(String)

    var isBusy: Bool {
        switch self {
        case .importingLocal, .downloading:
            return true
        case .idle, .succeeded, .failed:
            return false
        }
    }
}

enum GoogleAIStudioCredentialStorageState: Equatable {
    case absent
    case stored
    case memoryOnly
    case unavailable
}

enum CloudResendRouteMode: Equatable {
    case automatic
    case preserveOriginal
    case currentSettings
}

@MainActor
final class AppViewModel: ObservableObject {
    @Published private(set) var settings: AppSettings
    @Published private(set) var glossaryCollection: GlossaryCollection
    @Published private(set) var jobs: [TranscriptionJob] {
        didSet {
            jobsMutationRevision &+= 1
            refreshQueueSleep()
            refreshDockBadge()
        }
    }
    @Published private(set) var recentJobs: [RecentJobSummary] {
        didSet {
            recentJobsMutationRevision &+= 1
        }
    }
    private var jobsMutationRevision: UInt64 = 0
    private var recentJobsMutationRevision: UInt64 = 0
    private var syncedRecentJobsState: (jobsRevision: UInt64, recentRevision: UInt64)?
    @Published private(set) var activeJobID: UUID? { didSet { refreshQueueSleep() } }
    @Published private(set) var environmentReport: EnvironmentReport?
    @Published private(set) var isSelectedModelCached = false
    @Published private(set) var isSelectedModelInDefaultHFCache = false
    @Published private(set) var modelDownloadPhase: ModelDownloadPhase = .idle { didSet { refreshQueueSleep() } }
    @Published private(set) var modelDownloadProgressLine: String = ""
    @Published private(set) var pendingCloudDeletions: [CloudCleanupLedger.Entry] = []
    var pendingCloudDeletionCount: Int { pendingCloudDeletions.count }
    @Published private(set) var isRetryingCloudDeletions = false
    @Published private(set) var recoveryScanReport: RecoveryScanReport?
    @Published private(set) var isRecoveryScanRunning = false
    @Published private(set) var isModelCacheStatusRefreshing = false
    @Published private(set) var isGoogleAIStudioCredentialLoading = true { didSet { refreshQueueSleep() } }
    private var credentialLoadingTask: Task<Void, Never>?
    private var credentialMutationTask: Task<Bool, Never>?
    private var activeCredentialMutationCount = 0
    // Invalidate work still preparing a start, before it has entered runScope.
    private var googleKeyGeneration = UUID()
    @Published private(set) var isGoogleAIStudioCredentialSaving = false { didSet { refreshQueueSleep() } }
    @Published private(set) var googleAIStudioCredentialStorageState:
        GoogleAIStudioCredentialStorageState = .absent
    private var explicitCloudSelectionChangedSinceStartup = false

    /// Session-only draft, kept until the app quits so it need not be retyped
    /// for each batch; jobs persist their own immutable value.
    @Published var cloudRecordingContextDraft = ""
    private struct IntakeContext {
        var settings: AppSettings
        let prompt: PromptBuildResult
        let glossaryID: String?
        let glossaryName: String?
        let recordingContext: String

        mutating func synchronizeEngineSettings(from current: AppSettings) {
            settings.openAI = current.openAI
            settings.backendType = current.backendType
            settings.selectedModels = current.selectedModels
            settings.googleAIStudioModelID = current.googleAIStudioModelID
            settings.vertexAIModelID = current.vertexAIModelID
            settings.vertexAIProjectID = current.vertexAIProjectID
            settings.vertexAILocation = current.vertexAILocation
            settings.vertexAIGCSBucket = current.vertexAIGCSBucket
            settings.vertexAIIncludeSummary = current.vertexAIIncludeSummary
            settings.geminiThinkingLevelsByModel = current.geminiThinkingLevelsByModel
            settings.cloudFallbackPolicy = current.cloudFallbackPolicy
            settings.vertexFastRateLimitFailover = current.vertexFastRateLimitFailover
            settings.silenceAwareCloudSegmentation = current.silenceAwareCloudSegmentation
            settings.localSilenceAwareSegmentation = current.localSilenceAwareSegmentation
        }
    }
    private var pendingDuplicateIntake: IntakeContext?
    private let outputDirectoryChooser: (() -> URL?)?

    @Published var alert: UserFacingAlert?
    @Published var isPromptPreviewPresented = false
    @Published var isGlossaryManagerPresented = false
    @Published var isEnvironmentPresented = false
    @Published var isOnboardingPresented: Bool
    @Published var isDuplicateConfirmationPresented = false { didSet { refreshQueueSleep() } }
    @Published var isPromptConsentPresented = false { didSet { refreshQueueSleep() } }
    @Published var isRecoveryScanPresented = false
    @Published var reader: ReaderSession?
    private var readToken = UUID()
    var readableJobs: [RecentJobSummary] {
        var seen = Set<UUID>()
        return (jobs.map(RecentJobSummary.init(job:)) + recentJobs)
            .filter { $0.stage == .completed && $0.outputPath != nil && seen.insert($0.id).inserted }
            .sorted { ($0.completedAt ?? .distantPast) > ($1.completedAt ?? .distantPast) }
    }
    func read(_ summary: RecentJobSummary) {
        guard let path = summary.outputPath, mayLeaveReader() else { return }
        reader?.close()
        reader = nil
        returningToRow = nil
        let token = UUID()
        readToken = token
        Task {
            do {
                let (doc, edition) = try await Task.detached(priority: .userInitiated) {
                    guard HistoryOutputResolver.isRegularFile(path) else { throw CocoaError(.fileReadNoSuchFile) }
                    let doc = try ReadingDocument(file: URL(fileURLWithPath: path))
                    return (doc, AstraReadingEdition(job: summary, document: doc))
                }.value
                guard readToken == token, !isTerminating else { return }
                let session = ReaderSession(job: summary, document: doc, edition: edition)
                session.activityChanged = { [weak self] in self?.refreshQueueSleep() }
                reader = session
            } catch {
                if readToken == token { alert = UserFacingAlert(title: "無法閱讀文字檔", message: error.localizedDescription) }
            }
        }
    }

    func mayLeaveReader() -> Bool {
        guard let reader else { return true }
        guard !reader.saving, !reader.editing, !reader.reviewing,
              !reader.showingSpeakers, !reader.showingExport else { return false }
        if reader.namesPending {
            let alert = NSAlert()
            alert.messageText = "講者標記尚未另存"
            alert.informativeText = "離開後會清除這次標記，原稿保持不變。"
            alert.addButton(withTitle:"另存閱讀版")
            alert.addButton(withTitle:"放棄這次標記")
            alert.addButton(withTitle:"繼續核對")
            switch alert.runModal() {
            case .alertFirstButtonReturn: reader.showingExport = true; return false
            case .alertSecondButtonReturn: break
            default: return false
            }
        }
        if reader.dirty {
            let alert = NSAlert()
            alert.messageText = "校訂尚未另存"
            alert.addButton(withTitle: "另存副本")
            alert.addButton(withTitle: "放棄修改")
            alert.addButton(withTitle: "繼續編輯")
            switch alert.runModal() {
            case .alertFirstButtonReturn: reader.save { [weak self] in self?.leaveReader() }; return false
            case .alertSecondButtonReturn: break
            default: return false
            }
        }
        return true
    }
    func leaveReader() {
        guard mayLeaveReader() else { return }
        readToken = UUID()
        reader?.close()
        returningToRow = reader?.job.id
        reader = nil
        refreshQueueSleep()
    }

    @Published var focusPausedRequest = UUID()
    @Published var returningToRow: UUID?
    var recoveryMessage: String? {
        guard let report = recoveryScanReport else { return nil }
        var seen = Set<String>()
        var partial = 0, requeue = 0, other = 0
        for item in report.items.sorted(by: { $0.hasPartialTranscript && !$1.hasPartialTranscript }) {
            guard seen.insert(item.jobID?.uuidString ?? item.directoryPath).inserted else { continue }
            if item.hasPartialTranscript { partial += 1 }
            else if item.kind == .recoverable && item.sourcePath != nil { requeue += 1 }
            else { other += 1 }
        }
        let parts = [partial > 0 ? "有 \(partial) 份部分稿可取回" : nil,
                     requeue > 0 ? "\(requeue) 筆可重新加入" : nil,
                     other > 0 ? "\(other) 個暫存目錄" : nil].compactMap { $0 }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }
    /// Pending delete confirmation for recovery scan UI.
    @Published var recoveryItemPendingDeletion: RecoveryScanItem?
    @Published var isBulkCleanupConfirmationPresented = false
    @Published var isUnsuccessfulCleanupConfirmationPresented = false
    @Published private(set) var isUnsuccessfulCleanupRunning = false { didSet { refreshQueueSleep() } }
    @Published private(set) var isPreparingUnsuccessfulCleanup = false
    @Published private(set) var splittingJobIDs: Set<UUID> = [] { didSet { refreshQueueSleep() } }

    @Published private(set) var jobPersistenceError: String? { didSet { refreshQueueSleep() } }
    @Published var includePartialTranscripts = false
    @Published private(set) var pendingCleanup: CleanupIntent?
    private struct RemovalPlan {
        let jobs: [TranscriptionJob]
        let recent: [RecentJobSummary]
        let targets: JobCleanupTargets
        let directories: [CleanupDirectory]
    }
    private var removalPlan: RemovalPlan?
    private var finishedPlan: RemovalPlan?
    private enum DirectoryAction: Equatable {
        case job(UUID, String)
        case scanItem(String)
        case nonRecoverable
    }
    private var directoryPreview: (action: DirectoryAction, targets: [CleanupDirectory])?
    var bulkCleanupCount: Int {
        directoryPreview?.action == .nonRecoverable ? directoryPreview?.targets.count ?? 0 : 0
    }
    func discardDirectoryPreview() {
        directoryPreview = nil
        isBulkCleanupConfirmationPresented = false
        recoveryItemPendingDeletion = nil
    }
    private var persistenceRevision: UInt64 = 0
    private var durablePersistenceRevision: UInt64 = 0
    private var jobPersistenceLoadBlocked = false
    private var jobPersistenceLoadFailure: String?
    private var jobPersistenceDeferred = false
    private var persistenceSubmission: Task<Void, Never>?
    private var pendingPersistenceSubmission: (PersistenceSnapshot, JobPersistenceCoordinator.Urgency)?
    private lazy var jobPersistence = JobPersistenceCoordinator(
        initialRevision: persistenceRevision,
        writer: { [paths, jobLedgerSaveOverride] snapshot in
            try jobLedgerSaveOverride?(JobLedgerCollection(jobs: snapshot.canonical().jobs))
            try JobPersistenceStore(ledgerURL: paths.jobLedger, recentURL: paths.recentJobs).write(snapshot)
            OutputPublicationStore(paths: paths).prune(after: snapshot)
        },
        observer: { [weak self] status in
            Task { @MainActor in self?.applyPersistenceStatus(status) }
        }
    )
    let queueSleep: QueueCompletionSleepCoordinator
    private var fileOperations = 0 { didSet { refreshQueueSleep() } }
    private let paths: ApplicationPaths
    private let systemTempRoot: URL?
    var systemTempRootPath: String? { systemTempRoot?.path }
    private let engineFactory: ((ResolvedRuntime) -> TranscriptionEngine)?
    private let settingsRepository: JSONRepository<AppSettings>
    private let glossaryRepository: JSONRepository<GlossaryCollection>
    private let recentJobsRepository: JSONRepository<RecentJobCollection>
    private let jobLedgerRepository: JSONRepository<JobLedgerCollection>
    private let credentialStore: any GoogleAIStudioCredentialStoring
    private let credentialIOQueue = DispatchQueue(
        label: "record-to-text.credential-io",
        qos: .userInitiated
    )
    private let saveSettingsValue: (AppSettings) throws -> Void
    private let jobLedgerSaveOverride: ((JobLedgerCollection) throws -> Void)?
    static let modelDownloadHardTimeout: TimeInterval = 7_200
    static let modelDownloadInactivityTimeout: TimeInterval = 300

    private let fileManager: FileManager
    private let modelDownloadRunner: ProcessRunner
    private let idleEngineReleaseDelay: Duration
    private let includeSystemAudioTools: Bool

    private var queueTask: Task<Void, Never>?
    private var activeExecutionTask: Task<PipelineResult, Error>?
    private var activeEngine: TranscriptionEngine?
    private var reusableEngine: TranscriptionEngine?
    private var reusableEngineRuntime: ResolvedRuntime?
    private var idleEngineReleaseTask: Task<Void, Never>?
    private var modelDownloadTask: Task<Void, Never>?
    private var modelCacheStatusTask: Task<Void, Never>?
    private var recoveryScanTask: Task<Void, Never>?
    private var modelCacheRefreshGeneration = 0
    private var recoveryScanGeneration = 0
    @Published private(set) var manualDrainRequested = false
    private var pendingDuplicateURLs: [URL] = []
    private var promptConsentJobID: UUID?
    private var cancellationRequested = Set<UUID>()
    private var allowMissingPrompt = Set<UUID>()
    private var queuePausedForPromptConsent = false { didSet { refreshQueueSleep() } }
    private var resumeQueueAfterPromptConsent = false
    private var queuePausedForEnvironment = false { didSet { refreshQueueSleep() } }
    @Published private var continuationInFlight = Set<UUID>()
    // A start authorizes exact queued versions, never future additions. Paused
    // batches are only recoverable in this process through their own parent.
    private var runScope = [UUID: TranscriptionJob]()
    private var pausedRemainders = [UUID: [UUID: TranscriptionJob]]()
    private var queuedAlongsideContinuation = Set<UUID>()
    private var authorizedContinuations = Set<UUID>()
    private var terminatingForNetwork = Set<UUID>()
    private(set) var isTerminating = false
    private var terminationGeneration: UInt64 = 0
    var queuePausedForNetwork: Bool {
        jobs.contains { $0.stage == .interrupted && $0.networkRecovery != nil && $0.networkRecovery?.state != .resolved }
            || (!continuationInFlight.isEmpty && jobs.contains { $0.networkRecovery != nil })
    }
    var queuePausedForRecovery: Bool { !continuationInFlight.isEmpty || jobs.contains(where: \.isCloudRecoveryPaused) }
    private var settingsPersistenceLoadBlocked = false
    private var glossaryPersistenceLoadBlocked = false
    private var legacySettingsCredentialMigrationPending = false
    private var legacyLedgerCredentialMigrationPending = false
    private var credentialStoreSynchronizedForLegacyMigration = false

    init(
        paths: ApplicationPaths = .live(),
        systemTempRoot: URL? = nil,
        fileManager: FileManager = .default,
        credentialStore: any GoogleAIStudioCredentialStoring = KeychainGoogleAIStudioCredentialStore(),
        openAIStore: (any GoogleAIStudioCredentialStoring)? = nil,
        settingsSaveOverride: ((AppSettings) throws -> Void)? = nil,
        jobLedgerSaveOverride: ((JobLedgerCollection) throws -> Void)? = nil,
        engineFactory: ((ResolvedRuntime) -> TranscriptionEngine)? = nil,
        queueSleep: QueueCompletionSleepCoordinator? = nil,
        outputDirectoryChooser: (() -> URL?)? = nil,
        modelDownloadRunner: ProcessRunner = ProcessRunner(),
        idleEngineReleaseDelay: Duration = .seconds(300),
        includeSystemAudioTools: Bool = true
    ) {
        self.paths = paths
        self.systemTempRoot = systemTempRoot
        self.outputDirectoryChooser = outputDirectoryChooser
        self.queueSleep = queueSleep ?? QueueCompletionSleepCoordinator()
        self.engineFactory = engineFactory
        self.fileManager = fileManager
        self.credentialStore = credentialStore
        self.openAIStore = openAIStore
        self.modelDownloadRunner = modelDownloadRunner
        self.idleEngineReleaseDelay = idleEngineReleaseDelay
        self.includeSystemAudioTools = includeSystemAudioTools
        let settingsRepository = JSONRepository<AppSettings>(url: paths.settings)
        let jobLedgerRepository = JSONRepository<JobLedgerCollection>(url: paths.jobLedger)
        self.settingsRepository = settingsRepository
        self.glossaryRepository = JSONRepository(url: paths.glossaries)
        self.recentJobsRepository = JSONRepository(url: paths.recentJobs)
        self.jobLedgerRepository = jobLedgerRepository
        self.saveSettingsValue = settingsSaveOverride ?? { value in
            try settingsRepository.save(value)
        }
        self.jobLedgerSaveOverride = jobLedgerSaveOverride

        var startupMessages: [String] = []
        do {
            try paths.createDirectories(fileManager: fileManager)
        } catch {
            startupMessages.append("無法建立 App 資料夾：\(error.localizedDescription)")
        }

        OpenAIAudio.sweep(paths)
        do { try UpgradeGuard.prepare(paths, backupFor:.astra) } catch {
            settingsPersistenceLoadBlocked = true
            glossaryPersistenceLoadBlocked = true
            jobPersistenceLoadBlocked = true
            jobPersistenceLoadFailure = error.localizedDescription
            startupMessages.append("保留資料，已停用轉錄及寫入。"+error.localizedDescription)
        }
        var loadedSettings: AppSettings
        do {
            if settingsPersistenceLoadBlocked { loadedSettings = AppSettings.defaultValue(fileManager: fileManager) }
            else { loadedSettings = try settingsRepository.load(
                default: AppSettings.defaultValue(fileManager: fileManager)
            ) }
        } catch {
            loadedSettings = AppSettings.defaultValue(fileManager: fileManager)
            if error is DecodingError, fileManager.fileExists(atPath: paths.settings.path) {
                if let backup = LenientCollectionLoader.quarantine(
                    url: paths.settings,
                    fileManager: fileManager
                ) {
                    startupMessages.append(
                        "設定檔無法解析，已改用預設值（原檔已備份為 \(backup)）：\(error.localizedDescription)"
                    )
                } else {
                    settingsPersistenceLoadBlocked = true
                    startupMessages.append(
                        "設定檔無法解析且無法備份原檔；已保留原檔並停用設定寫入：\(error.localizedDescription)"
                    )
                }
            } else {
                settingsPersistenceLoadBlocked = true
                startupMessages.append(
                    "設定檔無法讀取；已保留原檔並停用設定寫入：\(error.localizedDescription)"
                )
            }
        }

        let loadedGlossaries: GlossaryCollection
        do {
            loadedGlossaries = glossaryPersistenceLoadBlocked
                ? GlossaryCollection() : try glossaryRepository.load(default: GlossaryCollection())
        } catch {
            loadedGlossaries = GlossaryCollection()
            if error is DecodingError, fileManager.fileExists(atPath: paths.glossaries.path) {
                if let backup = LenientCollectionLoader.quarantine(
                    url: paths.glossaries,
                    fileManager: fileManager
                ) {
                    startupMessages.append(
                        "詞庫無法解析，已改用空白清單（原檔已備份為 \(backup)）：\(error.localizedDescription)"
                    )
                } else {
                    glossaryPersistenceLoadBlocked = true
                    startupMessages.append(
                        "詞庫無法解析且無法備份原檔；已保留原檔並停用詞庫寫入：\(error.localizedDescription)"
                    )
                }
            } else {
                glossaryPersistenceLoadBlocked = true
                startupMessages.append(
                    "詞庫無法讀取；已保留原檔並停用詞庫寫入：\(error.localizedDescription)"
                )
            }
        }

        let recoveredJournal: PersistenceSnapshot?
        do {
            if jobPersistenceLoadBlocked { throw CocoaError(.fileReadNoPermission) }
            recoveredJournal = try JobPersistenceStore(ledgerURL: paths.jobLedger, recentURL: paths.recentJobs).recover(repairOutputs: false)
            pendingCleanup = recoveredJournal?.pendingCleanup
            persistenceRevision = recoveredJournal?.revision ?? 0
            durablePersistenceRevision = persistenceRevision
        } catch {
            recoveredJournal = nil
            jobPersistenceLoadBlocked = true
            jobPersistenceLoadFailure = error.localizedDescription
            let message = "工作 journal 無法復原；已保留原始紀錄，停止覆寫：\(error.localizedDescription)"
            jobPersistenceError = message
            startupMessages.append(message)
        }
        let loadedRecentJobs: RecentJobCollection
        var loadedLedger: JobLedgerCollection
        if let recoveredJournal {
            loadedRecentJobs = RecentJobCollection(jobs: recoveredJournal.recentJobs)
            loadedLedger = JobLedgerCollection(jobs: recoveredJournal.jobs)
        } else if !jobPersistenceLoadBlocked {
            let recentJobsOutcome = LenientCollectionLoader.loadRecentJobs(
                at: paths.recentJobs,
                fileManager: fileManager
            )
            loadedRecentJobs = recentJobsOutcome.value
            if let message = recentJobsOutcome.diagnosticMessage {
                startupMessages.append(message)
            }

            let ledgerOutcome = LenientCollectionLoader.loadJobLedger(
                at: paths.jobLedger,
                fileManager: fileManager
            )
            loadedLedger = ledgerOutcome.value
            if let message = ledgerOutcome.diagnosticMessage {
                startupMessages.append(message)
            }
        } else {
            loadedRecentJobs = RecentJobCollection()
            loadedLedger = JobLedgerCollection()
        }

        let legacySettingsAPIKey = Self.normalizedAPIKey(
            loadedSettings.googleAIStudioAPIKey
        )
        let legacyLedgerAPIKey = loadedLedger.jobs.lazy.compactMap {
            Self.normalizedAPIKey($0.snapshot.googleAIStudioAPIKey)
        }.first
        let hasLegacySettingsCredential = legacySettingsAPIKey != nil
        let hasLegacyLedgerCredential = legacyLedgerAPIKey != nil
        loadedSettings.googleAIStudioAPIKey = legacySettingsAPIKey ?? legacyLedgerAPIKey

        let jobsBeforePublicationRecovery = loadedLedger.jobs
        var didRecoverPublishedJobs = false
        do {
            loadedLedger.jobs = try OutputPublicationStore(paths: paths).recoverKnownJobs(loadedLedger.jobs)
            didRecoverPublishedJobs = loadedLedger.jobs != jobsBeforePublicationRecovery
        } catch {
            startupMessages.append("輸出發布紀錄核對失敗，已保留原檔：\(error.localizedDescription)")
        }
        let unresolved = jobPersistenceLoadBlocked ? Set<UUID>() : PrivateJobLease.sweep(
            root: systemTempRoot ?? RecoveryScanner.systemTempJobsRoot(), paths: paths, jobs: loadedLedger.jobs)
        if !unresolved.isEmpty { startupMessages.append("有未能重建的檢查點，請從復原掃描取回部分稿。") }
        var summaries = loadedRecentJobs.jobs
        var didInterruptJobs = false
        for index in loadedLedger.jobs.indices where loadedLedger.jobs[index].stage.isTerminal {
            let job = loadedLedger.jobs[index]
            if let childID = job.cloudContinuationID,
               let child = loadedLedger.jobs.firstIndex(where: { $0.id == childID }),
               loadedLedger.jobs[child].continuationParentJobID == nil {
                loadedLedger.jobs[child].continuationParentJobID = job.id
                didInterruptJobs = true
            }
            let continuationNotStarted = job.cloudContinuationID.map { id in
                loadedLedger.jobs.contains { $0.id == id && $0.stage == .queued }
            } == true
            if job.snapshot.backendType == .localQwen {
                if job.continuationPending == true {
                    loadedLedger.jobs[index].continuationPending = false
                    didInterruptJobs = true
                }
                continue
            }
            if continuationNotStarted { loadedLedger.jobs[index].continuationPending = true }
            if job.serviceRecovery?.state == .unknown || continuationNotStarted {
                loadedLedger.jobs[index].serviceRecovery?.state = .paused
                loadedLedger.jobs[index].serviceRecovery?.stopReason = .appRestarted
                didInterruptJobs = true
            }
            if job.networkRecovery?.state == .unknown || continuationNotStarted {
                loadedLedger.jobs[index].networkRecovery?.state = .paused
                loadedLedger.jobs[index].networkRecovery?.stopReason = .appRestarted
                didInterruptJobs = true
            }
        }
        for index in loadedLedger.jobs.indices where !loadedLedger.jobs[index].stage.isTerminal {
            // Queued work was never sent and must remain queued across a pause.
            if loadedLedger.jobs[index].stage == .queued { continue }
            let interruptedJob = loadedLedger.jobs[index]
            loadedLedger.jobs[index].stage = .interrupted
            loadedLedger.jobs[index].completedAt = Date()
            loadedLedger.jobs[index].logLines.append("App 上次結束時工作尚未完成。")
            if interruptedJob.snapshot.backendType != .localQwen {
                if var service = interruptedJob.serviceRecovery {
                    service.state = .paused; service.stopReason = .appRestarted
                    loadedLedger.jobs[index].serviceRecovery = service
                } else {
                    var recovery = interruptedJob.networkRecovery ?? .init(state: .paused,
                        waitedSeconds: 0, remainingWaitSeconds: 300, segmentIndex: 1, segmentCount: 1,
                        completedSegmentCount: 0, resultUnknown: true)
                    recovery.state = .paused
                    recovery.stopReason = .appRestarted
                    if interruptedJob.snapshot.backendType == .openAI { recovery.resultUnknown = true }
                    if unresolved.contains(interruptedJob.id) { loadedLedger.jobs[index].unverifiedCheckpoint = true }
                    loadedLedger.jobs[index].networkRecovery = recovery
                }
                let resolvedDirectory = paths.resolveCloudRecoveryDirectory(
                    jobID: interruptedJob.id,
                    explicitRecoveryPath: interruptedJob.failure?.recoveryDirectory,
                    inheritedRecoveryPath: interruptedJob.resumeFromRecoveryDirectory,
                    fileManager: fileManager
                )
                let partialTranscriptPath = resolvedDirectory.flatMap { directory -> String? in
                    let partialURL = directory.appendingPathComponent(RecoveryScanner.partialTranscriptFileName)
                    return fileManager.fileExists(atPath: partialURL.path) ? partialURL.path : nil
                }
                loadedLedger.jobs[index].failure = JobFailure(
                    stage: .interrupted,
                    userMessage: interruptedJob.snapshot.backendType == .openAI ? OpenAIError.unknown.localizedDescription
                        : "上次雲端工作尚未完成，已保留工作；請手動重新嘗試或續跑。",
                    technicalDetails: "Cloud job interrupted by app restart.",
                    recoverable: true,
                    recoveryDirectory: resolvedDirectory?.path,
                    partialTranscriptPath: partialTranscriptPath
                )
            }
            if interruptedJob.snapshot.backendType == .localQwen {
                let candidateDirectories: [URL] = [
                    Self.managedTempRecoveryDirectory(
                        at: interruptedJob.resumeFromRecoveryDirectory,
                        paths: paths
                    ),
                    paths.tempRecovery.appendingPathComponent(
                        interruptedJob.id.uuidString,
                        isDirectory: true
                    )
                ].compactMap { $0 }
                if let directory = candidateDirectories.first(where: {
                    LocalChunkCheckpoint.containsUsableCheckpoint(
                        in: $0,
                        fileManager: fileManager
                    )
                }) {
                    loadedLedger.jobs[index].failure = JobFailure(
                        stage: .interrupted,
                        userMessage: "App 上次結束時 Qwen 工作尚未完成；已找到可驗證的 chunk checkpoint。",
                        technicalDetails: "Recovered local Qwen chunk checkpoint after interrupted app session.",
                        recoverable: true,
                        recoveryDirectory: directory.path,
                        partialTranscriptPath: nil
                    )
                    loadedLedger.jobs[index].logLines.append(
                        "已找到本機 Qwen chunk checkpoint，可從已完成 chunk 續跑。"
                    )
                }
            }
            let summary = RecentJobSummary(job: loadedLedger.jobs[index])
            summaries.removeAll(where: { $0.id == summary.id })
            summaries.append(summary)
            didInterruptJobs = true
        }

        self.settings = loadedSettings
        self.glossaryCollection = loadedGlossaries
        self.jobs = loadedLedger.jobs
        self.recentJobs = summaries
        self.isOnboardingPresented = !loadedSettings.hasCompletedOnboarding
        self.legacySettingsCredentialMigrationPending = hasLegacySettingsCredential
        self.legacyLedgerCredentialMigrationPending = hasLegacyLedgerCredential
        self.googleAIStudioCredentialStorageState =
            loadedSettings.googleAIStudioAPIKey == nil ? .absent : .memoryOnly
        if openAIStore != nil { Task { await self.updateOpenAIKey(nil, action: .load) } }
        refreshDockBadge()

        if !startupMessages.isEmpty {
            self.alert = UserFacingAlert(
                title: "部分資料未能載入",
                message: startupMessages.joined(separator: "\n\n")
            )
        }

        if didInterruptJobs || didRecoverPublishedJobs {
            persistJobs()
        }
        beginCredentialLoading(legacyAPIKey: legacySettingsAPIKey ?? legacyLedgerAPIKey)

        // Model-cache and recovery scans touch many directories; defer them
        // past the first frame so launch stays responsive. Both only publish
        // results when ready.
        Task { [weak self] in
            self?.refreshSelectedModelCacheStatus()
            // Read-only inventory only — never deletes on startup.
            self?.runRecoveryScan(presentIfNonEmpty: true)
            await self?.credentialLoadingTask?.value
            await self?.retryPendingCloudDeletions()
        }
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
            guard !Task.isCancelled else { return }
            self.isGoogleAIStudioCredentialLoading = false
            switch outcome {
            case let .success(key):
                // Merge into current settings so edits made during loading survive.
                self.settings.googleAIStudioAPIKey = key
                self.googleAIStudioCredentialStorageState = key == nil ? .absent : .stored
                self.credentialStoreSynchronizedForLegacyMigration =
                    self.hasPendingGoogleAIStudioCredentialMigration
                if self.legacySettingsCredentialMigrationPending {
                    self.persistSettings()
                }
                if self.legacyLedgerCredentialMigrationPending {
                    self.persistJobs()
                }
            case let .failure(error):
                self.googleAIStudioCredentialStorageState =
                    self.settings.googleAIStudioAPIKey == nil ? .unavailable : .memoryOnly
                let message = "Google AI Studio API Key 無法從 Keychain 載入：\(error.localizedDescription)。可在設定中重試；其他功能仍可使用。"
                self.alert = UserFacingAlert(
                    title: "部分資料未能載入",
                    message: [self.alert?.message, message].compactMap { $0 }.joined(separator: "\n\n")
                )
            }
            self.scheduleQueueIfNeeded()
        }
    }

    /// A running job still needs its own upload, so only older entries count.
    private var cloudDeletionCutoff: Date {
        guard let activeJobID else { return Date() }
        return jobs.first { $0.id == activeJobID }?.startedAt ?? .distantPast
    }

    func refreshPendingCloudDeletions() {
        pendingCloudDeletions = CloudCleanupLedger(paths: paths).entries(before: cloudDeletionCutoff, includingReleased: true)
    }

    func forgetCloudDeletion(_ entry: CloudCleanupLedger.Entry) throws {
        guard !isRetryingCloudDeletions, entry.createdAt < cloudDeletionCutoff || entry.deletionFailed == true else { return }
        try CloudCleanupLedger(paths: paths).forget(entry)
        refreshPendingCloudDeletions()
    }

    func retryPendingCloudDeletions() async {
        refreshPendingCloudDeletions()
        guard pendingCloudDeletionCount > 0, !isRetryingCloudDeletions else { return }
        isRetryingCloudDeletions = true
        defer { isRetryingCloudDeletions = false }
        let cutoff = cloudDeletionCutoff
        let session = GeminiTransportHelper.makeInteractiveProbeSession()
        defer { session.finishTasksAndInvalidate() }
        if let key = settings.googleAIStudioAPIKey, !key.isEmpty {
            await GoogleAIStudioBackend(
                urlSession: session, configuration: .init(apiKey: key),
                cleanupLedger: CloudCleanupLedger(paths: paths)
            ).retryPendingDeletions(before: cutoff, includingReleased: true)
        }
        await VertexAIGeminiBackend(
            authService: GCloudAuthService(customGCloudPath: settings.customGCloudPath),
            urlSession: session,
            cleanupLedger: GCSCleanupLedger(paths: paths)
        ).retryPendingDeletions(before: cutoff, includingReleased: true)
        refreshPendingCloudDeletions()
    }

    func waitForCredentialLoading() async {
        await credentialLoadingTask?.value
        try? await flushJobPersistence()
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

    deinit {
        credentialLoadingTask?.cancel()
        queueTask?.cancel()
        activeExecutionTask?.cancel()
        activeEngine?.cancelCurrentJob()
        reusableEngine?.cancelCurrentJob()
        idleEngineReleaseTask?.cancel()
        modelDownloadTask?.cancel()
        modelCacheStatusTask?.cancel()
        recoveryScanTask?.cancel()
        modelDownloadRunner.cancelCurrent()
        settingsPersistTask?.cancel()
    }

    // MARK: - Read-only presentation state

    var selectedGlossary: GlossaryPreset? {
        guard let selectedID = settings.lastSelectedGlossaryID else {
            return nil
        }
        return glossaryCollection.glossaries.first(where: { $0.id == selectedID })
    }

    var selectedModelName: String {
        switch settings.backendType {
        case .googleAIStudio:
            if let preset = GeminiModelDescriptor.presetModels.first(where: { $0.id == settings.googleAIStudioModelID }) {
                return "Google AI Studio (\(preset.displayName))"
            }
            return "Google AI Studio (\(settings.googleAIStudioModelID))"
        case .vertexAI:
            if let preset = GeminiModelDescriptor.presetModels.first(where: { $0.id == settings.vertexAIModelID }) {
                return "Vertex AI (\(preset.displayName))"
            }
            return "Vertex AI (\(settings.vertexAIModelID))"
        case .openAI: return "OpenAI · " + settings.openAI.mode.label
        case .localQwen:
            return ASRModelDescriptor.descriptor(id: settings.selectedModelID)?.displayName
                ?? settings.selectedModelID
        }
    }

    var selectedModelIcon: String {
        settings.backendType == .localQwen
            ? (CPUArchitecture.current == .x86_64 ? "cpu" : "apple.logo")
            : "cloud.fill"
    }

    var selectedQuickTranscriptionChoice: QuickTranscriptionChoice? {
        QuickTranscriptionChoice.allCases.first { $0.matches(settings) }
    }

    var appSubtitle: String {
        switch settings.backendType {
        case .googleAIStudio:
            return "透過 Google AI Studio (Gemini) 產出台灣繁體逐字稿。"
        case .vertexAI:
            return "透過 Google Cloud Vertex AI (Gemini)，直接產出台灣繁體逐字稿。"
        case .openAI: return settings.openAI.mode.note
        case .localQwen:
            return "把會議錄音留在這台 Mac，產生可繼續整理的台灣繁體文字稿。"
        }
    }

    var selectedModelDetail: String? {
        switch settings.backendType {
        case .googleAIStudio:
            return GeminiModelDescriptor.presetModels.first(where: { $0.id == settings.googleAIStudioModelID })?.note
        case .vertexAI:
            return GeminiModelDescriptor.presetModels.first(where: { $0.id == settings.vertexAIModelID })?.note
        case .openAI: return settings.openAI.mode.note
        case .localQwen:
            return ASRModelDescriptor.descriptor(id: settings.selectedModelID)?.detail
        }
    }

    var availableModels: [ASRModelDescriptor] {
        ASRModelDescriptor.currentAvailable
    }

    var modelDownloadButtonTitle: String {
        if modelDownloadPhase.isBusy {
            return modelDownloadPhase == .importingLocal ? "匯入中…" : "下載中…"
        }
        if isSelectedModelCached {
            return "已下載"
        }
        if isSelectedModelInDefaultHFCache {
            return "匯入本機模型"
        }
        return "下載模型"
    }

    var canDownloadSelectedModel: Bool {
        !modelDownloadPhase.isBusy && !isSelectedModelCached
    }

    var recordingContextCount: Int {
        CloudRecordingContext.normalized(cloudRecordingContextDraft).unicodeScalars.count
    }

    var recordingContextErrorMessage: String? {
        guard settings.backendType != .localQwen else { return nil }
        do { _ = try CloudRecordingContext.validated(cloudRecordingContextDraft); return nil }
        catch { return error.localizedDescription }
    }

    var promptPreview: String {
        do {
            let result = try buildPrompt()
            guard settings.backendType != .localQwen else { return result.prompt }
            return try GeminiTranscriptPrompt.preview(terms: result.terms,
                canonicalPrompt: result.prompt, context: cloudRecordingContextDraft)
        } catch { return error.localizedDescription }
    }

    func promptPreview(for snapshot: JobSnapshot) -> String {
        guard snapshot.backendType != .localQwen else {
            let context = snapshot.cloudRecordingContext.isEmpty ? "未填寫" : "本機不套用\n\(snapshot.cloudRecordingContext)"
            return "\(snapshot.prompt)\n\n錄音背景：\(context)"
        }
        do {
            return try GeminiTranscriptPrompt.preview(terms: snapshot.terms,
                canonicalPrompt: snapshot.prompt, context: snapshot.cloudRecordingContext)
        } catch { return error.localizedDescription }
    }

    var promptTermCount: Int {
        (try? buildPrompt().terms.count) ?? 0
    }

    var promptErrorMessage: String? {
        do {
            _ = try buildPrompt()
            return nil
        } catch {
            return error.localizedDescription
        }
    }

    var hasQueuedJobs: Bool {
        jobs.contains(where: { $0.stage == .queued })
    }

    var queuedJobCount: Int {
        jobs.reduce(0) { $0 + ($1.stage == .queued ? 1 : 0) }
    }

    var pendingWorkCount: Int {
        jobs.reduce(0) { $0 + ($1.stage.isTerminal ? 0 : 1) }
    }

    /// A split, resend or checkpoint resume must not replace an existing start.
    var canPrepareQueuedWork: Bool {
        !isTerminating && !isUnsuccessfulCleanupRunning && !hasActiveJob && !manualDrainRequested &&
            !confirmingAudio && !queuePausedForPromptConsent && reviewID == nil &&
            continuationInFlight.isEmpty && splittingJobIDs.isEmpty
    }

    var canPrepareAndStartQueuedWork: Bool {
        canPrepareQueuedWork && !queuePausedForRecovery
    }

    var splittableQueuedJobs: [TranscriptionJob] {
        jobs.filter { $0.followsQueuedEngine(activeJobID: activeJobID) && $0.sourceSlice == nil }
    }

    var hasSplittableQueuedJobs: Bool {
        !splittableQueuedJobs.isEmpty
    }

    var hasActiveJob: Bool {
        activeJobID != nil
    }

    var isCancellingCurrentJob: Bool {
        activeJobID.map { cancellationRequested.contains($0) } ?? false
    }

    var workspacePresentation: WorkspacePresentation {
        WorkspacePresentation(
            hasActiveJob: hasActiveJob,
            hasQueuedJobs: hasQueuedJobs,
            hasPausedJob: jobs.contains(where: \.isCloudRecoveryPaused),
            isWaitingForStartup: isWaitingForStartup,
            isSplitting: !splittingJobIDs.isEmpty,
            isSavingContinuation: !continuationInFlight.isEmpty,
            isCancelling: isCancellingCurrentJob
        )
    }

    var queueSettingsSummary: QueueSettingsSummary {
        QueueSettingsSummary(jobs: jobs, activeJobID: activeJobID, settings: settings)
    }

    var activeJob: TranscriptionJob? {
        guard let activeJobID else {
            return nil
        }
        return jobs.first(where: { $0.id == activeJobID })
    }

    var outputLocationSummary: String {
        switch settings.outputLocationMode {
        case .fixedDirectory:
            return settings.defaultOutputDirectory
        case .sameAsSource:
            return "與來源音檔相同"
        case .askEveryTime:
            return "加入檔案時選擇"
        }
    }

    var runtimeModeDescription: String {
        settings.developerMode ? "Developer Mode" : "App 管理的 Runtime"
    }

    var applicationSupportURL: URL {
        paths.root
    }

    // MARK: - Settings

    /// Typing in a settings field used to hit the disk synchronously on every
    /// keystroke; changes now coalesce into one write shortly after typing
    /// stops. Explicit `persistSettings()` calls (credentials, migrations)
    /// remain immediate.
    private var settingsPersistTask: Task<Void, Never>?
    private static let settingsPersistInterval: Duration = .milliseconds(600)

    func setSetting<Value>(
        _ keyPath: WritableKeyPath<AppSettings, Value>,
        to value: Value
    ) {
        var updated = settings
        updated[keyPath: keyPath] = value
        if (keyPath as AnyKeyPath) == (\AppSettings.googleAIStudioAPIKey as AnyKeyPath) {
            Task { await setGoogleAIStudioAPIKey(updated.googleAIStudioAPIKey) }
            return
        }
        guard updated != settings else { return }
        if !updated.openAI.enableDeep && updated.openAI.mode == .deep { updated.openAI.mode = .standard }
        guard applyRoute(updated) else { return }
        settings = updated
        let engineKeys: [AnyKeyPath] = [\AppSettings.backendType, \AppSettings.selectedModels,
            \AppSettings.googleAIStudioModelID, \AppSettings.vertexAIModelID,
            \AppSettings.vertexAIProjectID, \AppSettings.vertexAILocation,
            \AppSettings.vertexAIGCSBucket, \AppSettings.vertexAIIncludeSummary,
            \AppSettings.geminiThinkingLevel, \AppSettings.geminiThinkingLevelsByModel,
            \AppSettings.cloudFallbackPolicy,
            \AppSettings.vertexFastRateLimitFailover,
            \AppSettings.silenceAwareCloudSegmentation,
            \AppSettings.localSilenceAwareSegmentation]
        let cloudRouteKeys: [AnyKeyPath] = [\AppSettings.backendType,
            \AppSettings.googleAIStudioModelID, \AppSettings.vertexAIModelID,
            \AppSettings.vertexAIProjectID, \AppSettings.vertexAILocation,
            \AppSettings.geminiThinkingLevel, \AppSettings.geminiThinkingLevelsByModel]
        if cloudRouteKeys.contains(keyPath), settings.backendType != .localQwen {
            explicitCloudSelectionChangedSinceStartup = true
        }
        if engineKeys.contains(keyPath) || (settings.backendType == .openAI &&
            [\AppSettings.openAI.mode, \AppSettings.openAI.languages, \AppSettings.openAI.enableDeep, \AppSettings.openAI.budgetUSD].contains(keyPath as AnyKeyPath)) { synchronizeQueuedEngineSettings() }
        if (keyPath as AnyKeyPath) == (\AppSettings.backendType as AnyKeyPath),
           settings.backendType != .localQwen,
           activeJobID == nil
        {
            cancelIdleEngineRelease()
            reusableEngine?.releaseIdleResources()
        }
        if (keyPath as AnyKeyPath) == (\AppSettings.recentJobLimit as AnyKeyPath) {
            pruneHistoryIfNeeded()
            persistJobs()
        }
        scheduleSettingsPersist()
    }

    /// Fresh queued jobs follow the visible selection; running and checkpoint jobs
    /// keep their execution contract so we never switch an in-flight upload.
    private var approvedRoutes = Set<UUID>()
    private func synchronizeQueuedEngineSettings() {
        defer { approvedRoutes.removeAll() }
        var changed = false
        for index in jobs.indices where jobs[index].followsQueuedEngine(activeJobID: activeJobID) {
            let previous = jobs[index].snapshot
            var next = previous.withEngineSettings(settings)
            if previous.backendType == .openAI, previous.openAI.mode == .deep,
               next.backendType == .openAI, next.openAI.mode == .deep {
                // A budget or language edit cannot silently replace a queued experiment.
                next.openAI.preserveAstraSettings(from: previous.openAI)
            }
            if previous.backendType.recipient != next.backendType.recipient || previous.outputContract != next.outputContract {
                guard approvedRoutes.contains(jobs[index].id) else { continue }
            }
            if previous != next {
                revokeQueuedStart(jobs[index].id)
                jobs[index].snapshot = next
                changed = true
            }
        }
        if let existing = pendingDuplicateIntake, existing.settings.backendType.recipient == settings.backendType.recipient,
           existing.settings.openAI.mode == settings.openAI.mode {
            pendingDuplicateIntake?.synchronizeEngineSettings(from: settings)
        }
        if changed { persistJobs() }
    }

    func scheduleSettingsPersist() {
        settingsPersistTask?.cancel()
        settingsPersistTask = Task { [weak self] in
            try? await Task.sleep(for: Self.settingsPersistInterval)
            guard let self, !Task.isCancelled else {
                return
            }
            self.persistSettings()
            self.settingsPersistTask = nil
        }
    }

    /// Flushes a debounced settings write before the App terminates. The
    /// termination path is synchronous when no transcription is active, so a
    /// pending Task cannot be allowed to disappear with the view model.
    func flushPendingSettingsPersistence() {
        guard settingsPersistTask != nil else {
            return
        }
        settingsPersistTask?.cancel()
        settingsPersistTask = nil
        persistSettings()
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

    var hasPendingGoogleAIStudioCredentialMigration: Bool {
        legacySettingsCredentialMigrationPending
            || legacyLedgerCredentialMigrationPending
    }

    /// Stores the credential in macOS Keychain and only keeps an in-memory
    /// copy for UI display and transient request execution.
    @discardableResult
    func setGoogleAIStudioAPIKey(_ apiKey: String?) async -> Bool {
        if isGoogleAIStudioCredentialLoading || isGoogleAIStudioCredentialSaving ||
            Self.normalizedAPIKey(apiKey) != Self.normalizedAPIKey(settings.googleAIStudioAPIKey) {
            googleKeyGeneration = UUID()
            for job in jobs where job.stage == .queued && job.snapshot.backendType.google {
                revokeQueuedStart(job.id)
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
        let normalized = Self.normalizedAPIKey(apiKey)
        if normalized == nil {
            return await clearGoogleAIStudioAPIKey()
        }
        if normalized == Self.normalizedAPIKey(settings.googleAIStudioAPIKey),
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
            var updated = settings
            updated.googleAIStudioAPIKey = normalized
            settings = updated
            googleAIStudioCredentialStorageState = .stored
            if legacySettingsCredentialMigrationPending
                || legacyLedgerCredentialMigrationPending
            {
                credentialStoreSynchronizedForLegacyMigration = true
            }
            // A successful Keychain write authorizes redacting pending legacy
            // JSON copies. Report any persistence failure to the caller even
            // though the credential itself is already safely stored.
            let settingsSaved = persistSettings()
            let ledgerSaved = await finishLegacyLedgerMigration()
            return settingsSaved && ledgerSaved
        case let .failure(error):
            credentialStoreSynchronizedForLegacyMigration = false
            var updated = settings
            updated.googleAIStudioAPIKey = normalized
            settings = updated
            googleAIStudioCredentialStorageState = .memoryOnly
            alert = UserFacingAlert(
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
        let previousSettings = settings
        let previousAPIKey = Self.normalizedAPIKey(
            previousSettings.googleAIStudioAPIKey
        )
        let hasPendingLegacyCredential = legacySettingsCredentialMigrationPending
            || legacyLedgerCredentialMigrationPending

        if hasPendingLegacyCredential,
           !(await ensureLegacyCredentialStoreIsSynchronizedAsync(
               credential: previousAPIKey
           ))
        {
            alert = UserFacingAlert(
                title: "無法清除 API Key",
                message: "舊版憑證還沒有安全寫入 Keychain，因此 App 沒有改寫舊版 JSON，也沒有刪除憑證。請稍後再試。"
            )
            return false
        }

        var clearedSettings = settings
        clearedSettings.googleAIStudioAPIKey = nil
        settings = clearedSettings

        // Make progress on both files even if one fails. The Keychain value
        // remains untouched unless both pending legacy copies were redacted.
        let settingsSanitized = !legacySettingsCredentialMigrationPending
            || persistSettings()
        let ledgerSanitized = await finishLegacyLedgerMigration()
        guard settingsSanitized, ledgerSanitized else {
            settings = previousSettings
            googleAIStudioCredentialStorageState = previousAPIKey == nil
                ? .unavailable
                : .stored
            alert = UserFacingAlert(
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

            settings = previousSettings
            googleAIStudioCredentialStorageState = restorationSucceeded
                ? .stored
                : .unavailable
            alert = UserFacingAlert(
                title: "無法清除 API Key",
                message: restorationSucceeded
                    ? "Keychain 刪除回報失敗，App 已回存原本憑證，目前仍可使用。請再試一次：\(error.localizedDescription)"
                    : "Keychain 刪除失敗，也無法確認原憑證是否已回存。App 已保留這次開啟期間的憑證，請稍後再試：\(error.localizedDescription)"
            )
            return false
        }
    }

    func setTemporaryTerms(_ value: String) {
        setSetting(\.lastTemporaryTerms, to: value)
    }

    func selectGlossary(_ id: String?) {
        setSetting(\.lastSelectedGlossaryID, to: id)
    }

    func setNotificationPreference(_ enabled: Bool) {
        setSetting(\.showNotificationWhenCompleted, to: enabled)
        if enabled {
            requestNotificationAuthorization()
        }
    }

    func setSelectedModelID(_ modelID: String) {
        var selectedModels = settings.selectedModels
        selectedModels[CPUArchitecture.current.rawValue] = modelID
        setSetting(\.selectedModels, to: selectedModels)
        refreshSelectedModelCacheStatus()
        if case .succeeded = modelDownloadPhase {
            modelDownloadPhase = .idle
            modelDownloadProgressLine = ""
        }
        if case .failed = modelDownloadPhase {
            modelDownloadPhase = .idle
            modelDownloadProgressLine = ""
        }
    }

    func selectQuickTranscriptionChoice(_ choice: QuickTranscriptionChoice) {
        let next = choice.applying(to: settings)
        guard next.openAI.mode != .deep || next.openAI.enableDeep, applyRoute(next) else { return }
        settings = next
        if settings.backendType != .localQwen {
            explicitCloudSelectionChangedSinceStartup = true
        }
        synchronizeQueuedEngineSettings()
        if settings.backendType != .localQwen, activeJobID == nil {
            cancelIdleEngineRelease()
            reusableEngine?.releaseIdleResources()
        }
        scheduleSettingsPersist()

        if choice.backendType == .localQwen {
            refreshSelectedModelCacheStatus()
        }
        if case .succeeded = modelDownloadPhase {
            modelDownloadPhase = .idle
            modelDownloadProgressLine = ""
        }
        if case .failed = modelDownloadPhase {
            modelDownloadPhase = .idle
            modelDownloadProgressLine = ""
        }
        refreshEnvironment()
    }

    func refreshSelectedModelCacheStatus() {
        let modelID = settings.selectedModelID
        let revision = selectedModelRevision
        let modelsDirectory = paths.models
        modelCacheStatusTask?.cancel()
        modelCacheRefreshGeneration += 1
        let generation = modelCacheRefreshGeneration
        isModelCacheStatusRefreshing = true
        modelCacheStatusTask = Task { [weak self] in
            let status = await Task.detached(priority: .utility) {
                StartupInventory.modelCache(
                    modelID: modelID,
                    revision: revision,
                    modelsDirectory: modelsDirectory,
                    fileManager: FileManager()
                )
            }.value
            guard let self,
                  !Task.isCancelled,
                  generation == self.modelCacheRefreshGeneration
            else {
                return
            }
            self.isSelectedModelCached =
                status.isAppManagedModelAvailable
            self.isSelectedModelInDefaultHFCache =
                status.isDefaultCacheModelAvailable
            self.isModelCacheStatusRefreshing = false
        }
    }

    func downloadSelectedModel() {
        guard canDownloadSelectedModel else {
            return
        }
        guard !modelDownloadRunner.isRunning else {
            alert = UserFacingAlert(
                title: "模型下載忙碌中",
                message: "已有模型下載程序在執行。"
            )
            return
        }

        let modelID = settings.selectedModelID
        let revision = selectedModelRevision
        modelDownloadTask?.cancel()
        modelDownloadTask = Task { [weak self] in
            guard let self else {
                return
            }
            await self.performModelDownload(modelID: modelID, revision: revision)
        }
    }

    func cancelModelDownload() {
        modelDownloadRunner.cancelCurrent()
        modelDownloadTask?.cancel()
        modelDownloadPhase = .idle
        modelDownloadProgressLine = "已取消下載。"
        refreshSelectedModelCacheStatus()
    }

    func chooseDefaultOutputDirectory() {
        guard let directory = chooseDirectory(
            title: "選擇預設輸出資料夾",
            initialPath: settings.defaultOutputDirectory
        ) else {
            return
        }

        var updated = settings
        updated.defaultOutputDirectory = directory.path
        updated.lastOutputDirectory = directory.path
        settings = updated
        persistSettings()
    }

    @discardableResult
    func resetSettings(keepGlossaries: Bool) async -> Bool {
        guard !isGoogleAIStudioCredentialLoading, !isGoogleAIStudioCredentialSaving else { return false }
        let shouldClearCredential = Self.normalizedAPIKey(
            settings.googleAIStudioAPIKey
        ) != nil
            || googleAIStudioCredentialStorageState != .absent
            || legacySettingsCredentialMigrationPending
            || legacyLedgerCredentialMigrationPending
        let credentialCleared = shouldClearCredential ? await setGoogleAIStudioAPIKey(nil) : true

        var resetSettings = AppSettings.defaultValue(fileManager: fileManager)
        if !credentialCleared {
            // The reset still applies non-secret preferences, but it must not
            // claim that a credential was cleared when the transaction failed.
            resetSettings.googleAIStudioAPIKey = settings.googleAIStudioAPIKey
        }
        settings = resetSettings
        if !keepGlossaries {
            glossaryCollection = GlossaryCollection()
            persistGlossaries()
        }
        let settingsSaved = persistSettings()
        refreshEnvironment()
        return credentialCleared && settingsSaved
    }

    func clearRecentJobs() {
        removeAllFinishedJobs()
    }

    /// Removes one finished job (failed / cancelled / interrupted / completed)
    /// from the live list and recent history. Does not delete source audio,
    /// output TXT, or Temp-Recovery folders.
    func removeFinishedJob(_ id: UUID) {
        guard !isUnsuccessfulCleanupRunning else { return }
        guard !continuationInFlight.contains(id), !JobRetentionPolicy.continuationAncestorIDs(jobs).contains(id) else { return }
        if let job = jobs.first(where: { $0.id == id }) {
            guard job.stage.isTerminal else {
                return
            }
            if job.isCloudRecoveryPaused { manualDrainRequested = false }
            queueSleep.cancelWork(id)
            jobs.removeAll(where: { $0.id == id })
        }
        recentJobs.removeAll(where: { $0.id == id })
        persistJobs()
    }

    /// Clears every finished job from the queue and the recent-jobs list.
    /// Active and queued work are kept.
    func freezeFinished() {
        finishedPlan = RemovalPlan(jobs: jobs, recent: recentJobs, targets: finishedCleanupTargets, directories: [])
    }

    func removeAllFinishedJobs() {
        guard !isUnsuccessfulCleanupRunning else { return }
        defer { finishedPlan = nil }
        if queuePausedForRecovery { manualDrainRequested = false }
        let targets = finishedCleanupTargets
        if let plan = finishedPlan {
            guard plan.jobs == jobs, plan.recent == recentJobs, targets.liveIDs == plan.targets.liveIDs,
                  targets.recentIDs == plan.targets.recentIDs else {
                alert = UserFacingAlert(title: "紀錄已變更", message: "請重新預覽。")
                return
            }
        }
        for id in targets.liveIDs { queueSleep.cancelWork(id) }
        jobs.removeAll(where: { targets.liveIDs.contains($0.id) })
        recentJobs.removeAll(where: { targets.recentIDs.contains($0.id) })
        persistJobs()
    }

    private var finishedCleanupTargets: JobCleanupTargets {
        let protected = JobRetentionPolicy.continuationAncestorIDs(jobs).union(continuationInFlight)
        let liveIDs = Set(jobs.filter { $0.stage.isTerminal && !protected.contains($0.id) }.map(\.id))
        // persistJobs recreates summaries for terminal jobs that remain live.
        // Their protected history copies are retained, not cleanup targets.
        let retainedTerminalIDs = Set(jobs.filter { $0.stage.isTerminal && protected.contains($0.id) }.map(\.id))
        return JobCleanupTargets(
            liveIDs: liveIDs,
            recentIDs: Set(recentJobs.map(\.id)).subtracting(retainedTerminalIDs),
            pausedIDs: Set(jobs.filter { liveIDs.contains($0.id) && $0.isCloudRecoveryPaused }.map(\.id))
        )
    }

    var finishedCleanupPreview: JobCleanupPreview {
        let targets = finishedCleanupTargets
        let retainedLiveIDs = Set(jobs.map(\.id)).subtracting(targets.liveIDs)
        return JobCleanupPreview(kind: .finishedRecords, recordCount: targets.recordCount,
            pausedCount: targets.pausedIDs.count, recoveryDirectoryCount: 0,
            retainedHistoryCopyCount: Set(recentJobs.map(\.id)).intersection(retainedLiveIDs).subtracting(targets.recentIDs).count)
    }

    var hasFinishedJobs: Bool {
        jobs.contains(where: { $0.stage.isTerminal }) || !recentJobs.isEmpty
    }

    var hasClearableFinishedJobs: Bool { finishedCleanupTargets.recordCount > 0 }

    /// Stages counted as unsuccessful (excludes `.completed`, including `.hasGaps`).
    static func isUnsuccessfulStage(_ stage: TranscriptionStage) -> Bool {
        stage == .failed || stage == .cancelled || stage == .interrupted
    }

    var unsuccessfulJobCount: Int {
        unsuccessfulCleanupTargets.recordCount
    }

    /// Unsuccessful records the cleanup would remove that are shown in the 進行中 section.
    var pausedUnsuccessfulJobCount: Int {
        unsuccessfulCleanupTargets.pausedIDs.count
    }

    private var unsuccessfulCleanupTargets: JobCleanupTargets {
        let protected = protectedJobIDsForUnsuccessfulCleanup()
        let liveIDs = Set(jobs.filter { !protected.contains($0.id) }.map(\.id))
        return JobCleanupTargets(
            liveIDs: liveIDs,
            recentIDs: Set(recentJobs.filter {
                !protected.contains($0.id) && Self.isUnsuccessfulStage($0.stage)
            }.map(\.id)),
            pausedIDs: Set(jobs.filter { liveIDs.contains($0.id) && $0.isCloudRecoveryPaused }.map(\.id))
        )
    }

    var unsuccessfulCleanupPreview: JobCleanupPreview {
        let targets = unsuccessfulCleanupTargets
        if let plan = removalPlan {
            return JobCleanupPreview(kind: .unsuccessfulAndResidualFiles, recordCount: selection.ids.count,
                pausedCount: plan.targets.pausedIDs.intersection(selection.ids).count, recoveryDirectoryCount: selection.dirs.count)
        }
        return JobCleanupPreview(kind: .unsuccessfulAndResidualFiles, recordCount: targets.recordCount,
            pausedCount: targets.pausedIDs.count, recoveryDirectoryCount: cleanableRecoveryItemCount)
    }

    var cleanableRecoveryItemCount: Int {
        guard let report = recoveryScanReport else { return 0 }
        let protectedIDs = protectedJobIDsForUnsuccessfulCleanup()
        let protected = protectedRecoveryScope(for: jobs.filter {
            protectedIDs.contains($0.id)
        })
        return report.items.filter { $0.retention == nil && !Self.isRecoveryItemProtected($0, scope: protected) }.count
    }

    var hasUnsuccessfulItemsToClean: Bool {
        unsuccessfulJobCount > 0 || cleanableRecoveryItemCount > 0
    }

    func requestUnsuccessfulCleanup() {
        requestUnsuccessfulCleanup(onPrepared: nil)
    }

    func requestUnsuccessfulCleanup(onPrepared: (@MainActor () -> Void)?) {
        guard hasUnsuccessfulItemsToClean, !isUnsuccessfulCleanupRunning, !isPreparingUnsuccessfulCleanup else { return }
        discardDirectoryPreview()
        removalPlan = nil
        includePartialTranscripts = false
        isPreparingUnsuccessfulCleanup = true
        let scanPaths = paths
        let scanSystemTemp = systemTempRoot
        recoveryScanTask?.cancel()
        recoveryScanGeneration += 1
        let generation = recoveryScanGeneration
        isRecoveryScanRunning = true
        recoveryScanTask = Task { @MainActor [weak self] in
            let report = await Task.detached(priority: .utility) {
                RecoveryScanner.scan(paths: scanPaths, fileManager: FileManager(), systemTempRoot: scanSystemTemp)
            }.value
            guard let self, !Task.isCancelled, generation == self.recoveryScanGeneration else { return }
            let directories = await Task.detached(priority: .utility) {
                report.items.compactMap { CleanupDirectory($0, paths: scanPaths, temp: scanSystemTemp) }
            }.value
            self.recoveryScanReport = report
            self.removalPlan = self.plan(directories)
            self.isPreparingUnsuccessfulCleanup = false
            self.isRecoveryScanRunning = false
            guard !self.isTerminating else { return }
            if let onPrepared { onPrepared() }
            else { self.isUnsuccessfulCleanupConfirmationPresented = true }
        }
    }

    private func plan(_ directories: [CleanupDirectory], requireUnreferenced: Bool = false) -> RemovalPlan {
        let protected = protectedJobIDsForUnsuccessfulCleanup()
        let scope = protectedRecoveryScope(for: jobs.filter { requireUnreferenced || protected.contains($0.id) })
        // Even a terminal child can refer to a different job's checkpoint. Its
        // directory is never an orphan, including when replaying a legacy intent.
        let references = Set(jobs.flatMap { job in
            [job.checkpointOwnerID, job.continuationParentJobID, job.continuationJobID, job.networkContinuationJobID,
             job.resumeFromRecoveryDirectory.flatMap { UUID(uuidString: URL(fileURLWithPath: $0).lastPathComponent) }]
                .compactMap { $0 }
        })
        let excluded = (jobs.flatMap { [$0.sourcePath, $0.outputPath, $0.rawOutputPath].compactMap { $0 } }
            + recentJobs.flatMap { [$0.sourcePath, $0.outputPath].compactMap { $0 } })
            .map { URL(fileURLWithPath: $0).standardizedFileURL.resolvingSymlinksInPath().path }
        let allowed = directories.filter { entry in
            let path = URL(fileURLWithPath: entry.path).resolvingSymlinksInPath().path
            return !references.contains(entry.jobID) && !scope.jobIDs.contains(entry.jobID)
                && !scope.standardizedPaths.contains(path)
                && !excluded.contains(where: { $0.hasPrefix(path + "/") })
        }
        return RemovalPlan(jobs: jobs, recent: recentJobs, targets: unsuccessfulCleanupTargets, directories: allowed)
    }

    private func linkedIDs(_ seeds: Set<UUID>) -> Set<UUID> {
        var ids = seeds
        var count = -1
        while count != ids.count {
            count = ids.count
            for job in jobs {
                let family = [job.id, job.continuationParentJobID, job.continuationJobID,
                              job.networkContinuationJobID, job.checkpointOwnerID,
                              job.resumeFromRecoveryDirectory.flatMap { UUID(uuidString: URL(fileURLWithPath: $0).lastPathComponent) },
                              job.failure?.recoveryDirectory.flatMap { UUID(uuidString: URL(fileURLWithPath: $0).lastPathComponent) }]
                    .compactMap { $0 }
                if !ids.isDisjoint(with: family) { ids.formUnion(family) }
            }
        }
        return ids
    }

    private var selection: (ids: Set<UUID>, dirs: [CleanupDirectory]) {
        guard let plan = removalPlan else { return ([], []) }
        let keep = includePartialTranscripts ? Set<UUID>() : linkedIDs(Set(plan.directories.filter(\.partial).map(\.jobID)))
        return (plan.targets.liveIDs.union(plan.targets.recentIDs).subtracting(keep),
                plan.directories.filter { !keep.contains($0.jobID) })
    }
    var cleanupNames: [String] {
        let ids = selection.ids
        let names = jobs.filter { ids.contains($0.id) }.map(\.displayName)
        return names + recentJobs.filter { id in ids.contains(id.id) && !jobs.contains { $0.id == id.id } }.map(\.displayName)
            + selection.dirs.map { URL(fileURLWithPath: $0.path).lastPathComponent + ($0.partial ? " · 部分稿" : "") }
    }
    var partialCount: Int { removalPlan?.directories.filter(\.partial).count ?? 0 }
    func discardCleanupPreview() { removalPlan = nil; includePartialTranscripts = false }

    @discardableResult
    func cleanUpUnsuccessfulJobsAndResidualFiles() async -> (removedRecords: Int, deletedDirectories: Int) {
        guard let frozen = removalPlan else { return (0, 0) }
        let chosen = selection
        discardCleanupPreview()
        isUnsuccessfulCleanupConfirmationPresented = false
        return await commitRemoval(frozen: frozen, ids: chosen.ids, directories: chosen.dirs)
    }

    func reconcileCleanup() async {
        guard let pending = pendingCleanup else { return }
        _ = await commitRemoval(frozen: plan(pending.remaining), ids: [], directories: pending.remaining,
                                requireUnreferenced: true)
    }

    private func commitRemoval(frozen: RemovalPlan, ids: Set<UUID>, directories: [CleanupDirectory],
                               requireUnreferenced: Bool = false)
        async -> (removedRecords: Int, deletedDirectories: Int) {
        guard reviewID == nil, !isUnsuccessfulCleanupRunning, !isTerminating, continuationInFlight.isEmpty,
              activeJobID == nil, splittingJobIDs.isEmpty else {
            alert = UserFacingAlert(title: "工作進行中", message: "請在工作結束後重新確認清理範圍。")
            return (0, 0)
        }
        isUnsuccessfulCleanupRunning = true
        defer { isUnsuccessfulCleanupRunning = false; runRecoveryScan(presentIfNonEmpty: false) }
        let paths = paths, temp = systemTempRoot
        let (report, current) = await Task.detached(priority: .utility) {
            let report = RecoveryScanner.scan(paths: paths, fileManager: FileManager(), systemTempRoot: temp)
            return (report, report.items.compactMap { CleanupDirectory($0, paths: paths, temp: temp) })
        }.value
        recoveryScanReport = report
        let items = report.items
        let latest = plan(current, requireUnreferenced: requireUnreferenced)
        let allowed = latest.targets.liveIDs.union(latest.targets.recentIDs)
        var changed = Set(directories.filter { !latest.directories.contains($0) }.map(\.jobID))
        for item in items where !directories.contains(where: { $0.path == item.directoryPath }) {
            if let id = item.jobID { changed.insert(id) }
        }
        for id in ids where !allowed.contains(id)
            || frozen.jobs.first(where: { $0.id == id }) != jobs.first(where: { $0.id == id })
            || frozen.recent.first(where: { $0.id == id }) != recentJobs.first(where: { $0.id == id }) {
            changed.insert(id)
        }
        changed = linkedIDs(changed)
        let remove = ids.subtracting(changed)
        let targets = directories.filter { !changed.contains($0.jobID) && latest.directories.contains($0) }
        let oldJobs = jobs, oldRecent = recentJobs, oldIntent = pendingCleanup
        let intent = CleanupIntent(revision: persistenceRevision + 1, records: remove, remaining: targets)
        pendingCleanup = intent
        jobs.removeAll { remove.contains($0.id) }
        recentJobs.removeAll { remove.contains($0.id) }
        let store = JobPersistenceStore(ledgerURL: paths.jobLedger, recentURL: paths.recentJobs)
        do {
            guard persistJobs() else { throw CocoaError(.fileWriteUnknown) }
            try await flushJobPersistence()
            let saved = try await Task.detached { try store.recover(repairOutputs: false) }.value
            guard saved?.pendingCleanup?.id == intent.id, !isTerminating, !Task.isCancelled else { throw CancellationError() }
        } catch {
            // A materialization failure can follow a successful journal rename.
            let saved = try? store.recover()
            if saved?.pendingCleanup?.id != intent.id {
                jobs = oldJobs
                recentJobs = oldRecent
                pendingCleanup = oldIntent
                persistJobs()
            }
            alert = UserFacingAlert(title: "已停止清理，保留復原資料", message: "請確認磁碟空間並重試儲存。")
            return (0, 0)
        }
        for id in remove { queueSleep.cancelWork(id); authorizedContinuations.remove(id) }
        var deleted = 0, failed = 0
        for target in targets {
            if isTerminating || Task.isCancelled { break }
            guard let item = items.first(where: { $0.directoryPath == target.path }),
                  plan([target], requireUnreferenced: requireUnreferenced).directories.contains(target) else {
                pendingCleanup?.remaining.removeAll { $0 == target }
                continue
            }
            let outcome = await Task.detached(priority: .utility) { () -> Int in
                guard CleanupDirectory(item, paths: paths, temp: temp) == target else { return 0 }
                do {
                    try RecoveryScanner.deleteItem(item, paths: paths, fileManager: FileManager(),
                                                   systemTempRoot: temp, approved: target)
                    return 1
                } catch { return -1 }
            }.value
            if outcome == 1 {
                deleted += 1
                for index in jobs.indices where jobs[index].failure?.recoveryDirectory == target.path {
                    if let f = jobs[index].failure {
                        jobs[index].failure = JobFailure(stage: f.stage, userMessage: f.userMessage,
                            technicalDetails: f.technicalDetails, recoverable: false, recoveryDirectory: nil)
                    }
                }
            } else if outcome < 0 { failed += 1 }
            pendingCleanup?.remaining.removeAll { $0 == target }
        }
        if pendingCleanup?.remaining.isEmpty == true { pendingCleanup = nil }
        persistJobs()
        do { try await flushJobPersistence() } catch {
            alert = UserFacingAlert(title: "清理結果待核對", message: "請重試儲存，重新開啟後再核對剩餘目錄。")
            return (remove.count, deleted)
        }
        alert = UserFacingAlert(title: "清理結果", message: "已移除 \(remove.count) 筆紀錄、清理 \(deleted) 個目錄。保留 \(items.count - deleted) 個目錄，跳過 \(directories.count - deleted - failed) 個，失敗 \(failed) 個。")
        return (remove.count, deleted)
    }

    private struct ProtectedRecoveryScope: Sendable {
        let jobIDs: Set<UUID>
        let standardizedPaths: Set<String>
    }

    /// Protects all active/queued jobs, all `.completed` jobs (including `.hasGaps`),
    /// and any ancestor in a live continuation chain. Unstarted placeholder continuations
    /// belonging to a paused job are excluded so the paused job cleans up cleanly.
    private func protectedJobIDsForUnsuccessfulCleanup() -> Set<UUID> {
        let pendingPlaceholderChildIDs: Set<UUID> = Set(
            jobs.compactMap { parent -> UUID? in
                guard parent.isCloudRecoveryPaused,
                      parent.continuationPending == true,
                      !continuationInFlight.contains(parent.id),
                      let childID = parent.cloudContinuationID,
                      !authorizedContinuations.contains(childID),
                      let child = jobs.first(where: { $0.id == childID }),
                      child.stage == .queued
                else {
                    return nil
                }
                return childID
            }
        )

        var protected = continuationInFlight
        if let report = recoveryScanReport {
            let retained = Set(report.items.compactMap { $0.retention == nil ? nil : $0.jobID })
            if !retained.isEmpty { protected.formUnion(linkedIDs(retained)) }
        }
        for job in jobs {
            if job.stage == .completed {
                protected.insert(job.id)
            } else if !job.stage.isTerminal && !pendingPlaceholderChildIDs.contains(job.id) {
                protected.insert(job.id)
            }
        }

        var changed = true
        while changed {
            changed = false
            for job in jobs {
                if let child = job.cloudContinuationID,
                   protected.contains(child),
                   !pendingPlaceholderChildIDs.contains(child)
                {
                    if protected.insert(job.id).inserted { changed = true }
                }
                if let parent = job.continuationParentJobID,
                   protected.contains(job.id)
                {
                    if protected.insert(parent).inserted { changed = true }
                }
            }
        }
        return protected
    }

    private func protectedRecoveryScope(for retainedJobs: [TranscriptionJob]) -> ProtectedRecoveryScope {
        let tempBase = systemTempRoot ?? RecoveryScanner.systemTempJobsRoot(fileManager: fileManager)
        var ids = Set<UUID>()
        var pathsSet = Set<String>()

        func insertPath(_ rawPath: String) {
            let url = URL(fileURLWithPath: rawPath, isDirectory: true)
            pathsSet.insert(url.standardizedFileURL.path)
            pathsSet.insert(url.standardizedFileURL.resolvingSymlinksInPath().path)
        }

        for job in retainedJobs {
            ids.insert(job.id)
            if let owner = job.checkpointOwnerID { ids.insert(owner) }
            insertPath(paths.tempRecovery.appendingPathComponent(job.id.uuidString, isDirectory: true).path)
            insertPath(tempBase.appendingPathComponent(job.id.uuidString, isDirectory: true).path)
            if let resumeDir = job.resumeFromRecoveryDirectory, !resumeDir.isEmpty {
                insertPath(resumeDir)
            }
            if let recoveryDir = job.failure?.recoveryDirectory, !recoveryDir.isEmpty {
                insertPath(recoveryDir)
            }
        }

        return ProtectedRecoveryScope(jobIDs: ids, standardizedPaths: pathsSet)
    }

    private nonisolated static func isRecoveryItemProtected(
        _ item: RecoveryScanItem,
        scope: ProtectedRecoveryScope
    ) -> Bool {
        if let jobID = item.jobID, scope.jobIDs.contains(jobID) {
            return true
        }
        let itemURL = URL(fileURLWithPath: item.directoryPath, isDirectory: true)
        if scope.standardizedPaths.contains(itemURL.standardizedFileURL.path) {
            return true
        }
        if scope.standardizedPaths.contains(itemURL.standardizedFileURL.resolvingSymlinksInPath().path) {
            return true
        }
        return false
    }

    func revealApplicationSupport() {
        try? fileManager.createDirectory(
            at: paths.root,
            withIntermediateDirectories: true
        )
        NSWorkspace.shared.activateFileViewerSelecting([paths.root])
    }

    func revealDefaultOutputDirectory() {
        let outputURL = URL(fileURLWithPath: settings.defaultOutputDirectory, isDirectory: true)
        try? fileManager.createDirectory(
            at: outputURL,
            withIntermediateDirectories: true
        )
        NSWorkspace.shared.activateFileViewerSelecting([outputURL])
    }

    // MARK: - Glossaries

    @discardableResult
    func createGlossary(name: String = "新詞庫", terms: [String] = []) -> String {
        let glossary = GlossaryPreset(name: uniqueGlossaryName(name), terms: terms)
        glossaryCollection.glossaries.append(glossary)
        persistGlossaries()
        selectGlossary(glossary.id)
        return glossary.id
    }

    @discardableResult
    func updateGlossary(
        id: String,
        name: String,
        termsText: String,
        parsedTerms: [String]? = nil,
        suppressAlert: Bool = false
    ) -> Bool {
        guard let index = glossaryCollection.glossaries.firstIndex(where: { $0.id == id }) else {
            return false
        }

        let trimmedName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedName.isEmpty else {
            if !suppressAlert {
                alert = UserFacingAlert(title: "詞庫名稱不能空白", message: "請輸入一個容易辨識的名稱。")
            }
            return false
        }
        if glossaryCollection.glossaries.contains(where: {
            $0.id != id && $0.name.caseInsensitiveCompare(trimmedName) == .orderedSame
        }) {
            if !suppressAlert {
                alert = UserFacingAlert(
                    title: "詞庫名稱重複",
                    message: "已有另一個名為「\(trimmedName)」的專案詞庫，請改用不同名稱。"
                )
            }
            return false
        }

        glossaryCollection.glossaries[index].name = trimmedName
        glossaryCollection.glossaries[index].terms = parsedTerms ?? TermParser.parse(termsText)
        glossaryCollection.glossaries[index].updatedAt = Date()
        persistGlossaries()
        return true
    }

    func glossaryNameValidationError(id: String, name: String) -> String? {
        let trimmedName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmedName.isEmpty {
            return "詞庫名稱不能空白，請輸入一個容易辨識的名稱。"
        }
        if glossaryCollection.glossaries.contains(where: {
            $0.id != id && $0.name.caseInsensitiveCompare(trimmedName) == .orderedSame
        }) {
            return "已有另一個名為「\(trimmedName)」的專案詞庫，請改用不同名稱。"
        }
        return nil
    }

    func chooseAndImportGlossaryTerms() -> [String]? {
        beginFileImport()
        defer { endFileImport() }
        let panel = NSOpenPanel()
        panel.title = "匯入詞彙檔案（TXT 或 JSON）"
        panel.prompt = "匯入詞彙"
        panel.canChooseDirectories = false
        panel.canChooseFiles = true
        panel.allowsMultipleSelection = false
        panel.allowedContentTypes = [.plainText, .json]

        guard panel.runModal() == .OK, let url = panel.url else {
            return nil
        }

        do {
            let data = try Data(contentsOf: url)
            if url.pathExtension.lowercased() == "json" {
                if let decodedCollection = try? JSONDecoder().decode(GlossaryCollection.self, from: data) {
                    let allTerms = decodedCollection.commonTerms
                        + decodedCollection.glossaries.flatMap(\.terms)
                    return TermParser.parse(allTerms.joined(separator: "\n"))
                }
                if let decodedPreset = try? JSONDecoder().decode(GlossaryPreset.self, from: data) {
                    return TermParser.parse(decodedPreset.terms.joined(separator: "\n"))
                }
                if let stringArray = try? JSONDecoder().decode([String].self, from: data) {
                    return TermParser.parse(stringArray.joined(separator: "\n"))
                }
            }
            let rawText = String(decoding: data, as: UTF8.self)
            return TermParser.parse(rawText)
        } catch {
            alert = UserFacingAlert(
                title: "無法匯入詞彙",
                message: error.localizedDescription
            )
            return nil
        }
    }

    func exportGlossaryTerms(defaultFileName: String, terms: [String]) {
        beginFileImport()
        defer { endFileImport() }
        let panel = NSSavePanel()
        panel.title = "匯出詞彙清單"
        panel.prompt = "匯出"
        panel.nameFieldStringValue = "\(defaultFileName).txt"
        panel.allowedContentTypes = [.plainText]

        guard panel.runModal() == .OK, let url = panel.url else {
            return
        }

        do {
            let content = terms.joined(separator: "\n") + (terms.isEmpty ? "" : "\n")
            try AtomicFileWriter.writeText(content, to: url)
        } catch {
            alert = UserFacingAlert(
                title: "無法匯出詞彙",
                message: error.localizedDescription
            )
        }
    }

    func updateCommonTerms(_ termsText: String, parsedTerms: [String]? = nil) {
        glossaryCollection.commonTerms = parsedTerms ?? TermParser.parse(termsText)
        persistGlossaries()
    }

    func deleteGlossary(id: String) {
        glossaryCollection.glossaries.removeAll(where: { $0.id == id })
        if settings.lastSelectedGlossaryID == id {
            selectGlossary(nil)
        }
        persistGlossaries()
    }

    // MARK: - File intake

    func chooseAudioFiles() {
        beginFileImport()
        defer { endFileImport() }
        let panel = NSOpenPanel()
        panel.title = "選擇會議錄音"
        panel.prompt = "加入佇列"
        panel.canChooseDirectories = false
        panel.canChooseFiles = true
        panel.allowsMultipleSelection = true
        panel.resolvesAliases = true
        panel.allowedContentTypes = AudioProbeService.supportedExtensions
            .compactMap { UTType(filenameExtension: $0) }

        if let lastInputDirectory = settings.lastInputDirectory {
            panel.directoryURL = URL(fileURLWithPath: lastInputDirectory, isDirectory: true)
        }

        guard panel.runModal() == .OK else {
            return
        }

        if let first = panel.urls.first {
            setSetting(
                \.lastInputDirectory,
                to: first.deletingLastPathComponent().path as String?
            )
        }
        addFiles(panel.urls)
    }

    func splitQueuedAudioFileInHalf(_ id: UUID, autoStart: Bool = true) {
        guard autoStart ? canPrepareAndStartQueuedWork : canPrepareQueuedWork,
              splittableQueuedJobs.contains(where: { $0.id == id }),
              splittingJobIDs.insert(id).inserted
        else {
            return
        }

        let requestedKeyGeneration = googleKeyGeneration
        Task { @MainActor [weak self] in
            await self?.prepareAndSplitQueuedJob(id, autoStart: autoStart, keyGeneration: requestedKeyGeneration)
        }
    }

    private func prepareAndSplitQueuedJob(_ id: UUID, autoStart: Bool, keyGeneration: UUID) async {
        let generation = terminationGeneration
        defer { splittingJobIDs.remove(id) }

        do {
            guard let job = jobs.first(where: { $0.id == id }),
                  job.stage == .queued,
                  job.sourceSlice == nil
            else {
                return
            }

            let ffprobeURL = try RuntimeEnvironment.resolveComponent(
                .ffprobe,
                paths: paths,
                settings: settings,
                bundledHelperURL: bundledHelperURL,
                bundledFFmpegURL: bundledFFmpegURL,
                bundledFFprobeURL: bundledFFprobeURL,
                includeSystemAudioTools: includeSystemAudioTools,
                fileManager: fileManager
            )
            let metadata = try await AudioProbeService(
                executableURL: ffprobeURL
            ).probe(job.sourceURL)
            guard metadata.duration >= 2 else {
                alert = UserFacingAlert(
                    title: "音檔太短，無法切半",
                    message: "音檔長度需要至少 2 秒。"
                )
                return
            }

            let slices = TranscriptionSourceSlice
                .splitInHalf(durationSeconds: metadata.duration)
            guard let index = jobs.firstIndex(where: { $0.id == id }),
                  !isTerminating, generation == terminationGeneration,
                  splittableQueuedJobs.contains(where: { $0.id == id }),
                  !autoStart || jobs[index] == job
            else {
                return
            }

            let latestJob = jobs[index]
            let splitJobs = slices.map { slice in
                var splitJob = TranscriptionJob(
                    sourcePath: latestJob.sourcePath,
                    snapshot: latestJob.snapshot,
                    sourceSlice: slice
                )
                splitJob.logLines.append(
                    "由已加入佇列的來源切分，將依序處理：\(slice.displayName)。"
                )
                return splitJob
            }
            queueSleep.replaceWork(id, with: splitJobs.map(\.id))
            jobs.replaceSubrange(index...index, with: splitJobs)
            persistJobs()
            guard autoStart else { return }
            // A successful probe alone does not authorize unsaved or replaced slices.
            do {
                try await flushJobPersistence()
            } catch {
                alert = UserFacingAlert(title: "切片尚未儲存", message: "已停止啟動，請先重試儲存。")
                return
            }
            guard generation == terminationGeneration, !isTerminating, !queuePausedForRecovery,
                  splitJobs.allSatisfy({ jobs.contains($0) }),
                  !job.snapshot.backendType.google || canStartGoogle(with: keyGeneration) else { return }
            beginRun(splitJobs)
        } catch {
            alert = UserFacingAlert(
                title: "無法切分音檔",
                message: error.localizedDescription
            )
        }
    }

    func chooseAndMergeTranscriptFiles() {
        beginFileImport()
        let panel = NSOpenPanel()
        panel.title = "選擇要合併的文字稿"
        panel.prompt = "合併文字稿"
        panel.canChooseDirectories = false
        panel.canChooseFiles = true
        panel.allowsMultipleSelection = true
        panel.resolvesAliases = true
        panel.allowedContentTypes = [.plainText]

        if let lastInputDirectory = settings.lastInputDirectory {
            panel.directoryURL = URL(fileURLWithPath: lastInputDirectory, isDirectory: true)
        }

        guard panel.runModal() == .OK else {
            endFileImport()
            return
        }

        let selectedURLs = panel.urls
        Task { @MainActor [weak self] in
            defer { self?.endFileImport() }
            let mergeResult: Result<TranscriptMergeResult, Error> =
                await Task.detached(priority: .userInitiated) {
                    Result { try TranscriptMerger.merge(selectedURLs) }
                }.value
            guard let self else { return }
            switch mergeResult {
            case let .success(result):
                NSWorkspace.shared.activateFileViewerSelecting([result.outputURL])
                self.alert = UserFacingAlert(
                    title: "文字稿已合併",
                    message: "已依分段編號排序並產生新檔：\n\(result.outputURL.path)\n\n原始 TXT 未被覆寫。"
                )
            case let .failure(error):
                self.alert = UserFacingAlert(
                    title: "無法合併文字稿",
                    message: error.localizedDescription
                )
            }
        }
    }

    func addFiles(_ urls: [URL], allowingDuplicates: Bool = false) {
        guard !isUnsuccessfulCleanupRunning else { return }
        guard !urls.isEmpty else {
            return
        }

        var accepted: [URL] = []
        var unsupported: [URL] = []
        var duplicates: [URL] = []
        var seenIncoming = Set<String>()
        let queuedPaths = Set(
            jobs
                .filter { !$0.stage.isTerminal }
                .map { normalizedPath($0.sourceURL) }
        )

        for url in urls {
            let normalizedURL = url.standardizedFileURL
            let key = normalizedPath(normalizedURL)
            let supported = normalizedURL.isFileURL
                && AudioProbeService.supportedExtensions.contains(
                    normalizedURL.pathExtension.lowercased()
                )

            guard supported else {
                unsupported.append(normalizedURL)
                continue
            }

            if !allowingDuplicates,
               queuedPaths.contains(key) || !seenIncoming.insert(key).inserted {
                duplicates.append(normalizedURL)
            } else {
                seenIncoming.insert(key)
                accepted.append(normalizedURL)
            }
        }

        if !unsupported.isEmpty {
            let names = unsupported.map(\.lastPathComponent).joined(separator: "、")
            alert = UserFacingAlert(
                title: "有些檔案未加入",
                message: "僅支援 M4A、MP3、WAV、AAC 與 FLAC：\(names)"
            )
        }

        guard !accepted.isEmpty || !duplicates.isEmpty,
              let intake = captureIntakeContext() else { return }
        enqueueValidatedJobs(accepted.map { ($0, nil) }, intake: intake)

        if !duplicates.isEmpty {
            pendingDuplicateIntake = intake
            pendingDuplicateURLs = duplicates
            isDuplicateConfirmationPresented = true
        }
    }

    func confirmDuplicateFiles() {
        let duplicates = pendingDuplicateURLs
        pendingDuplicateURLs.removeAll()
        isDuplicateConfirmationPresented = false
        let intake = pendingDuplicateIntake
        pendingDuplicateIntake = nil
        enqueueValidatedJobs(duplicates.map { ($0, nil) }, intake: intake)
    }

    func discardDuplicateFiles() {
        pendingDuplicateIntake = nil
        pendingDuplicateURLs.removeAll()
        isDuplicateConfirmationPresented = false
    }

    // MARK: - Queue control

    func setSleepAfterCompletion(_ enabled: Bool) {
        queueSleep.prepare = { [weak self] in
            guard let self else { return false }
            let revision = self.persistenceRevision
            try await self.flushJobPersistence()
            self.refreshQueueSleep()
            return revision == self.persistenceRevision && !self.sleepIsBlocked
        }
        queueSleep.setEnabled(enabled, jobs: jobs)
        refreshQueueSleep()
    }

    func beginFileImport() { fileOperations += 1 }
    func endFileImport() { fileOperations = max(0, fileOperations - 1) }

    enum KeyAction { case save, load, clear, session }
    private let openAIStore: (any GoogleAIStudioCredentialStoring)?
    @Published private(set) var openAIKey: String?
    @Published private(set) var openAIKeyStatus = "尚未設定"
    @Published private(set) var keyBusy = false { didSet { refreshQueueSleep() } }
    @Published var reviewID: UUID? { didSet { refreshQueueSleep() } }
    @Published private(set) var batchPreview: [OpenAIPreview] = []
    @Published private(set) var confirmingAudio = false { didSet { refreshQueueSleep() } }
    @Published private(set) var astraTrial: AstraTrial?
    @Published private(set) var trialState: AstraTrialState = .ready
    private var previewTask: Task<Void,Never>?
    private var previewID: UUID?
    private var grants = [UUID:OpenAIExecution]()
    private var previewOptions: OpenAIOptions?
    private var keyGeneration = UUID()
    private var previewKey: UUID?

    func cancelAudioBatch() {
        runScope.removeAll()
        authorizedContinuations.removeAll()
        previewID = nil
        previewKey = nil
        previewTask?.cancel()
        previewTask = nil
        astraTrial = nil
        trialState = .ready
        batchPreview = []
        confirmingAudio = false
        grants.removeAll()
        manualDrainRequested = false
    }

    private func audioTool(_ component: RuntimeComponent, settings: AppSettings) throws -> URL {
        try RuntimeEnvironment.resolveComponent(component, paths: paths, settings: settings,
            bundledHelperURL: bundledHelperURL, bundledFFmpegURL: bundledFFmpegURL,
            bundledFFprobeURL: bundledFFprobeURL, includeSystemAudioTools: includeSystemAudioTools,
            fileManager: fileManager)
    }

    private func preparePreview(_ job: TranscriptionJob, ffprobe: URL) async throws -> OpenAIPreview {
        let paths = paths
        let worker = Task.detached { try await OpenAIPreview.prepare(job, paths: paths, ffprobe: ffprobe) }
        return try await withTaskCancellationHandler { try await worker.value } onCancel: { worker.cancel() }
    }

    private func previewAudioBatch() {
        guard !confirmingAudio, !isTerminating, let first = nextRunnableJobID else { return }
        guard openAIKey != nil && !keyBusy else {
            alert = UserFacingAlert(title: "等待 OpenAI 金鑰", message: "請到設定確認金鑰後再開始，所有錄音仍在佇列。")
            return
        }
        let selected = jobs.filter {
            isRunnable($0) && $0.snapshot.backendType == .openAI
        }
        guard selected.first?.id == first else { return }
        let token = UUID(), options = settings.openAI
        previewID = token
        previewOptions = options
        previewKey = keyGeneration
        confirmingAudio = true
        previewTask = Task {
            do {
                var rows = [OpenAIPreview]()
                for job in selected {
                    guard job.snapshot.openAI.mode == .standard || options.enableDeep else {
                        throw OpenAIPreview.Disabled()
                    }
                    let ffprobe = try audioTool(.ffprobe, settings: runtimeSettings(for: job.snapshot))
                    let row = try await preparePreview(job, ffprobe: ffprobe)
                    try Task.checkCancellation()
                    rows.append(row)
                }
                guard previewID == token, !isTerminating else { return }
                batchPreview = rows
            } catch {
                guard previewID == token else { return }
                cancelAudioBatch()
                alert = UserFacingAlert(title: "尚未傳送錄音", message: error.localizedDescription)
            }
        }
    }

    private var confirmedPreviewKey: String? {
        guard confirmingAudio, !isTerminating, reviewID == nil, !isUnsuccessfulCleanupRunning,
              !keyBusy, previewKey == keyGeneration, previewOptions == settings.openAI else { return nil }
        return openAIKey
    }

    func currentAstraVocabulary() throws -> PromptBuildResult { try buildPrompt() }

    /// Re-probe the same source before replacing exactly one unsubmitted
    /// snapshot. A canceled sheet, another edit or a changed key wins the race.
    func reviseAstra(_ row: OpenAIPreview, profile: AstraProfile, terms: [String],
                     references: AstraReferences?, useCurrentSources: Bool = false) async throws {
        guard let token = previewID, confirmedPreviewKey != nil, astraTrial == nil,
              !hasActiveJob, settings.openAI.enableDeep, row.scope.snapshot.openAI.mode == .deep,
              let job = jobs.first(where: { isRunnable($0) && row.scope.matches($0) }),
              batchPreview.contains(where: { $0.scope == row.scope }) else { throw OpenAIError.authorization }
        var revised = job
        if job.canUpdateQueuedEngine(activeJobID:activeJobID) {
            let current = useCurrentSources ? try buildPrompt() : nil
            guard current == nil || current?.terms == terms else { throw OpenAIError.authorization }
            revised.snapshot = try job.snapshot.revisingAstra(profile:profile, terms:terms, references:references,
                                                               sources:current?.sources)
            revised.keepQueuedEngine = true
        } else {
            var shorter = job.snapshot.openAI.profile
            guard row.scope.resume != nil, shorter.segmentSeconds > 300 else { throw OpenAIError.authorization }
            shorter.segmentSeconds = 300
            guard profile == shorter, terms == job.snapshot.terms, references == job.snapshot.openAI.references
            else { throw OpenAIError.authorization }
            revised.snapshot.openAI.profile = shorter
        }
        let ffprobe = try audioTool(.ffprobe, settings: runtimeSettings(for: revised.snapshot))
        let fresh = try await preparePreview(revised, ffprobe: ffprobe)
        try Task.checkCancellation()
        guard token == previewID, confirmedPreviewKey != nil, astraTrial == nil, !hasActiveJob,
              fresh.scope.identity == row.scope.identity, fresh.scope.range == row.scope.range,
              let i = jobs.firstIndex(where: { $0 == job && isRunnable($0) }),
              let p = batchPreview.firstIndex(where: { $0.scope == row.scope }) else { throw OpenAIError.authorization }
        grants[job.id] = nil
        previewID = UUID()
        runScope[job.id] = revised
        jobs[i] = revised
        batchPreview[p] = fresh
        persistJobs()
    }

    func previewAstraTrial(_ id: UUID) {
        guard astraTrial == nil, confirmingAudio, let row = batchPreview.first(where: { $0.id == id }),
              row.canTrial else { return }
        do {
            astraTrial = try AstraTrial(scope: row.scope, pending: row.pending)
            trialState = .ready
        } catch {
            cancelAudioBatch()
            alert = UserFacingAlert(title: "無法準備試轉", message: error.localizedDescription)
        }
    }

    func selectTrialStart(_ startMS: Int) {
        guard case .ready = trialState else { return }
        try? astraTrial?.select(startMS: startMS)
    }

    func returnToBatchPreview() {
        guard !trialState.isRunning else { return }
        astraTrial = nil
        trialState = .ready
    }

    func cancelAstraTrial() {
        guard trialState.isRunning else { return }
        previewTask?.cancel()
        trialState = .stopped("已取消試轉。若 OpenAI 已收到請求，仍可能計費。")
    }

    private func validTrialJob(_ trial: AstraTrial) -> TranscriptionJob? {
        guard settings.openAI.enableDeep, confirmedPreviewKey != nil, !hasActiveJob,
              let job = jobs.first(where: { $0.id == trial.scope.id }),
              isRunnable(job), trial.scope.matches(job) else { return nil }
        return job
    }

    func confirmAstraTrial() {
        guard case .ready = trialState, let trial = astraTrial, let token = previewID else { return }
        guard let key = confirmedPreviewKey, let job = validTrialJob(trial) else {
            trialState = .stopped("工作、設定或金鑰已變更。請關閉後重新開始，核對傳送內容。")
            return
        }
        let client = OpenAIClient(key: key, transport: openAITransport, allowance: .init(settings.openAI.budgetUSD))
        trialState = .running
        previewTask = Task {
            do {
                let local = runtimeSettings(for: trial.scope.snapshot)
                let ffprobe = try audioTool(.ffprobe, settings: local)
                if trial.scope.resume != nil {
                    let fresh = try await preparePreview(job, ffprobe: ffprobe)
                    guard fresh.scope == trial.scope, fresh.pending.contains(where: {
                        $0.start <= trial.clip.start && trial.clip.end <= $0.end
                    }) else { throw OpenAIError.authorization }
                }
                let ffmpeg = try audioTool(.ffmpeg, settings: local)
                let report = try await trial.run(paths: paths, ffmpeg: ffmpeg, ffprobe: ffprobe, client: client) {
                    guard self.previewID == token, self.trialState.isRunning, self.validTrialJob(trial) != nil
                    else { throw OpenAIError.authorization }
                }
                guard !Task.isCancelled, previewID == token else { return }
                guard validTrialJob(trial) != nil else {
                    trialState = .stopped("工作或設定已變更。這次試轉可能已計費，請重新核對。")
                    return
                }
                trialState = .finished(report)
            } catch {
                guard !Task.isCancelled, previewID == token else { return }
                trialState = .stopped("尚未送出試轉。" + error.localizedDescription)
            }
        }
    }

    func confirmAudioBatch() {
        guard confirmingAudio, astraTrial == nil, !batchPreview.isEmpty else { return }
        let rows = batchPreview.filter { row in
            jobs.contains { isRunnable($0) && row.scope.matches($0) }
        }
        guard !rows.isEmpty, let key = confirmedPreviewKey, nextRunnableJobID == rows.first?.id
        else {
            cancelAudioBatch()
            alert = UserFacingAlert(title: "工作或設定已變更", message: "請重新開始，核對本次傳送內容。")
            return
        }
        let approved = runScope.filter { id, job in
            job.snapshot.backendType != .openAI || rows.contains { $0.id == id }
        }
        let continuations = authorizedContinuations
        cancelAudioBatch()
        runScope = approved
        authorizedContinuations = continuations
        let generation = keyGeneration, cap = settings.openAI.budgetUSD
        let allowance = OpenAIAllowance(cap)
        for row in rows {
            // Retry and split attempts share the batch allowance. An old client
            // cannot issue further POSTs after key or spending approval changes.
            let client = OpenAIClient(key:key,transport:openAITransport,allowance:allowance,authorizePost: { @MainActor [weak self] in
                guard let self, !self.isTerminating, !self.keyBusy, self.keyGeneration == generation,
                      self.settings.openAI.budgetUSD == cap, self.activeJobID == row.id,
                      !self.cancellationRequested.contains(row.id), self.jobs.contains(where: row.scope.matches),
                      row.scope.snapshot.openAI.mode == .standard || self.settings.openAI.enableDeep
                else { throw OpenAIError.authorization }
            })
            grants[row.id] = OpenAIExecution(scope: row.scope, client: client, pending: row.pending)
        }
        manualDrainRequested = true
        scheduleQueueIfNeeded()
    }

    var openAITransport: any OpenAITransport = OfficialTransport()
    var canReview: Bool {
        !confirmingAudio && reviewID == nil && !hasActiveJob && queueTask == nil && !isUnsuccessfulCleanupRunning &&
            !isTerminating && !jobPersistenceLoadBlocked && !keyBusy
    }
    func review(_ session: ReaderSession, id: UUID, keywords: [String], background: String) async throws -> AstraReview {
        guard canReview, session === reader, session.reviewing, !session.isReading, let source = session.audio,
              let identity = session.recording, let clip = session.interval, let key = openAIKey else { throw OpenAIError.authorization }
        reviewID = id
        defer { if reviewID == id { reviewID = nil } }
        let revision = session.revision, doc = session.doc, selection = session.selection, text = session.text
        let options = settings.openAI
        func check() throws {
            try Task.checkCancellation()
            guard reviewID == id, session === reader, session.reviewing, revision == session.revision,
                  session.interval == clip, session.selection == selection, session.recording == identity,
                  options == settings.openAI, openAIKey == key, !isTerminating else { throw OpenAIError.authorization }
        }
        var local = settings
        local.backendType = .openAI
        // Clip review never performs the full transcript's OpenCC conversion.
        let data = try await OpenAIAudio.prepareReview(
            source: source,
            identity: identity,
            clip: clip,
            ffmpeg: audioTool(.ffmpeg, settings: local),
            ffprobe: audioTool(.ffprobe, settings: local),
            paths: paths,
            verifiedAttributeSignature: session.verifiedAudioSignature
        )
        try await Task.detached { try doc.verify() }.value
        try check()
        let client = OpenAIClient(key: key, transport: openAITransport, allowance: .init(options.budgetUSD))
        let result = try await client.review(audio: data, clip: clip, text: text, selection: selection,
                                             keywords: keywords, background: background)
        try check()
        return result
    }
    func updateOpenAIKey(_ value: String?, action: KeyAction) async {
        guard !keyBusy else { return }
        let key = Self.normalizedAPIKey(value)
        guard key != nil || action == .load || action == .clear else { return }
        keyGeneration = UUID()
        grants.removeAll()
        if action == .session { openAIKey = key; openAIKeyStatus = "僅本次使用"; return }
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
        } catch { openAIKeyStatus = action == .load ? "無法讀取" : "寫入失敗，保留先前金鑰" }
    }

    enum RouteChoice { case future, apply, cancel }
    var routeDecision: (([UUID]) -> RouteChoice)?
    private func applyRoute(_ next: AppSettings) -> Bool {
        if settings.backendType != next.backendType || settings.openAI != next.openAI { grants.removeAll() }
        guard settings.backendType != next.backendType || settings.openAI.mode != next.openAI.mode else { return true }
        let eligible = jobs.filter { $0.followsQueuedEngine(activeJobID: activeJobID) }
        let affected = eligible.filter {
            $0.snapshot.backendType.recipient != next.backendType.recipient ||
            ($0.snapshot.backendType == .openAI && $0.snapshot.openAI.mode != next.openAI.mode)
        }
        let duplicateNames = pendingDuplicateIntake == nil ? [] : pendingDuplicateURLs.map(\.lastPathComponent)
        guard !affected.isEmpty || !duplicateNames.isEmpty else { return true }
        let ids = affected.map(\.id)
        let choice: RouteChoice
        if let routeDecision { choice = routeDecision(ids) }
        else if NSApp?.mainWindow == nil { choice = .future }
        else {
            let dialog = NSAlert()
            dialog.messageText = "切換至 " + JobModelDisplayHelper.currentEngineSummary(next)
            let rows = affected.map { $0.displayName + " · " + $0.snapshot.backendType.recipient }
            let pending = duplicateNames.map { $0 + " · 待確認的重複項目" }
            dialog.informativeText = (rows + pending).joined(separator: "\n") +
                "\n\n只影響上述 \(ids.count + duplicateNames.count) 筆，排除執行中、續跑及保留設定的工作。雲端會傳送音訊、詞庫與背景，可能產生費用。"
            dialog.addButton(withTitle: "僅供新錄音")
            dialog.addButton(withTitle: "一併套用到這 \(ids.count + duplicateNames.count) 筆")
            dialog.addButton(withTitle: "取消")
            let result = dialog.runModal()
            choice = result == .alertFirstButtonReturn ? .future : result == .alertSecondButtonReturn ? .apply : .cancel
        }
        guard choice != .cancel else { return false }
        if choice == .apply {
            approvedRoutes = Set(ids)
            pendingDuplicateIntake?.synchronizeEngineSettings(from: next)
        }
        if choice == .future {
            for i in jobs.indices where ids.contains(jobs[i].id) { jobs[i].keepQueuedEngine = true }
            persistJobs()
        }
        return true
    }

    func applyCurrentEngine(_ id: UUID) {
        guard let index = jobs.firstIndex(where: { $0.id == id && $0.canUpdateQueuedEngine(activeJobID: activeJobID) }) else { return }
        revokeQueuedStart(id)
        jobs[index].keepQueuedEngine = nil
        jobs[index].snapshot = jobs[index].snapshot.withEngineSettings(settings)
        persistJobs()
    }

    private var sleepIsBlocked: Bool {
        confirmingAudio || keyBusy || reviewID != nil || reader?.blocksSleep == true ||
        isTerminating || queueTask != nil || activeExecutionTask != nil || activeJobID != nil ||
        persistenceSubmission != nil || pendingPersistenceSubmission != nil ||
        durablePersistenceRevision < persistenceRevision ||
        queuePausedForRecovery || queuePausedForEnvironment || queuePausedForPromptConsent ||
        isGoogleAIStudioCredentialLoading || isGoogleAIStudioCredentialSaving || modelDownloadPhase.isBusy ||
        isUnsuccessfulCleanupRunning || !splittingJobIDs.isEmpty ||
        fileOperations > 0 || isDuplicateConfirmationPresented || isPromptConsentPresented ||
        jobPersistenceError != nil || jobPersistenceLoadBlocked || jobPersistenceDeferred ||
        hasQueuedJobs
    }
    private func refreshQueueSleep() { queueSleep.refresh(jobs: jobs, blocked: sleepIsBlocked) }

    private func refreshDockBadge() {
        let count = isTerminating ? 0 : pendingWorkCount
        let label = count > 0 ? "\(count)" : nil
        guard let app = NSApp else { return }
        if app.dockTile.badgeLabel != label {
            app.dockTile.badgeLabel = label
        }
    }

    var canRequestStart: Bool {
        workspacePresentation.canStart && !isTerminating && !isUnsuccessfulCleanupRunning &&
            !confirmingAudio && !queuePausedForPromptConsent && reader == nil && reviewID == nil &&
            !jobPersistenceLoadBlocked && jobPersistenceError == nil && queueTask == nil && !manualDrainRequested
    }

    var canRequestCancel: Bool {
        !isTerminating && (isWaitingForStartup || (hasActiveJob && !isCancellingCurrentJob))
    }

    func startQueuedJobs() {
        guard canRequestStart else { return }
        if queuePausedForRecovery {
            focusPausedRequest = UUID()
            alert = UserFacingAlert(
                title: "請先處理暫停中的雲端工作",
                message: "目前有雲端工作因連線或服務限流暫停中。請先對該工作點「重送未完成片段」或「取消」，佇列中的其他待轉工作即可開始執行。"
            )
            return
        }
        let candidates = jobs.filter { $0.stage == .queued && eligibleForStart($0) }
        guard !candidates.isEmpty else {
            alert = UserFacingAlert(title: "請確認續跑資料", message: "檢查點或工作關係無法核對，請先確認原工作。")
            return
        }
        if candidates.contains(where: { $0.snapshot.backendType.google }),
           !canStartGoogle(with: googleKeyGeneration) { return }
        beginRun(candidates)
    }

    private func canStartGoogle(with generation: UUID) -> Bool {
        guard !isGoogleAIStudioCredentialSaving, generation == googleKeyGeneration else {
            alert = UserFacingAlert(title: "請重新確認金鑰", message: "金鑰已變更或正在儲存，請確認後重新開始或重送。")
            return false
        }
        return true
    }

    private func beginRun(_ selected: [TranscriptionJob]) {
        runScope.removeAll()
        for job in selected { runScope[job.id] = job }
        if selected.contains(where: { $0.continuationParentJobID != nil }) {
            queuedAlongsideContinuation.formUnion(jobs.filter { $0.stage == .queued }.map(\.id))
        }
        queuePausedForEnvironment = false
        manualDrainRequested = true
        scheduleQueueIfNeeded()
    }

    var isWaitingForStartup: Bool {
        manualDrainRequested && hasQueuedJobs && isGoogleAIStudioCredentialLoading
    }

    func cancelPendingStart() {
        guard activeJobID == nil else { return }
        cancelAudioBatch()
    }

    func canRetryNetworkImmediately(_ jobID: UUID) -> Bool {
        !isTerminating && activeJobID == jobID && !cancellationRequested.contains(jobID)
            && jobs.first(where: { $0.id == jobID })?.networkRecovery?.state == .waiting
            && activeEngine?.canRetryNetworkImmediately(jobID: jobID) == true
    }

    func retryNetworkImmediately(_ jobID: UUID) {
        guard canRetryNetworkImmediately(jobID),
              activeEngine?.retryNetworkImmediately(jobID: jobID) == true else { return }
        appendLog("已跳過重試倒數，準備重新連線。", to: jobID)
    }

    func cancelCurrentJob() {
        guard canRequestCancel else { return }
        guard let activeJobID else { cancelPendingStart(); return }
        guard cancellationRequested.insert(activeJobID).inserted else { return }
        queueSleep.cancelWork(activeJobID)
        appendLog("正在取消工作…", to: activeJobID)
        activeExecutionTask?.cancel()
        activeEngine?.cancelCurrentJob()
    }

    private func revokeQueuedStart(_ id: UUID) {
        runScope[id] = nil
        for parent in pausedRemainders.keys { pausedRemainders[parent]?[id] = nil }
        authorizedContinuations.remove(id)
        grants[id] = nil
        allowMissingPrompt.remove(id)
        if runScope.isEmpty && activeJobID == nil { manualDrainRequested = false }
    }

    func removeQueuedJob(_ id: UUID) {
        queueSleep.cancelWork(id)
        guard let job = jobs.first(where: { $0.id == id }), job.stage == .queued else {
            return
        }
        revokeQueuedStart(id)
        if let parent = jobs.firstIndex(where: { $0.cloudContinuationID == id }) {
            manualDrainRequested = false
            pausedRemainders[jobs[parent].id] = nil
            jobs[parent].continuationJobID = nil
            jobs[parent].networkContinuationJobID = nil
            jobs[parent].continuationPending = false
            jobs[parent].networkRecovery?.state = .paused
            jobs[parent].serviceRecovery?.state = .paused
        }
        jobs.removeAll(where: { $0.id == id })
        if !hasQueuedJobs && activeJobID == nil { manualDrainRequested = false }
        persistJobs()
    }

    private func confirmFreshTransfer(_ job: TranscriptionJob) -> Bool {
        let dialog = NSAlert()
        dialog.messageText = "從頭轉錄並產生新檔？"
        dialog.informativeText = job.displayName + "\n" + job.snapshot.engineDisplayName + " → " +
            JobModelDisplayHelper.currentEngineSummary(settings) + "\n不沿用舊片段。雲端會收到音訊、詞彙與背景，可能再次計費。"
        dialog.addButton(withTitle: "取消")
        dialog.addButton(withTitle: "另建工作")
        return dialog.runModal() == .alertSecondButtonReturn
    }

    func retryJob(
        _ id: UUID,
        usingCurrentSettings: Bool = false,
        permittingMissingPrompt: Bool = false
    ) {
        guard !isUnsuccessfulCleanupRunning else { return }
        guard let index = jobs.firstIndex(where: { $0.id == id }) else {
            return
        }
        let oldJob = jobs[index]
        guard oldJob.stage.isTerminal else {
            return
        }
        if oldJob.snapshot.backendType != .localQwen && !usingCurrentSettings {
            resendCloudJob(
                id,
                routeMode: .preserveOriginal,
                permittingMissingPrompt: permittingMissingPrompt
            )
            return
        }
        if usingCurrentSettings && oldJob.snapshot.outputContract != oldJob.snapshot.withEngineSettings(settings).outputContract {
            guard confirmFreshTransfer(oldJob) else { return }
        }
        if oldJob.isCloudRecoveryPaused { cancelNetworkPausedJob(id) }

        if usingCurrentSettings {
            enqueueValidatedJobs([
                (url: oldJob.sourceURL, sourceSlice: oldJob.sourceSlice)
            ])
            return
        }

        // Preserve every original semantic/runtime choice. Credentials are
        // injected from Keychain only for the transient execution copy.
        let snapshot = oldJob.snapshot.withGoogleAIStudioAPIKey(nil)

        var retry = TranscriptionJob(
            sourcePath: oldJob.sourcePath,
            snapshot: snapshot,
            sourceSlice: oldJob.sourceSlice
        )
        retry.logLines.append("工作重試。")
        jobs.insert(retry, at: min(index + 1, jobs.count))
        if permittingMissingPrompt {
            allowMissingPrompt.insert(retry.id)
        }
        persistJobs()
        if permittingMissingPrompt { runScope[retry.id] = retry }
        scheduleQueueIfNeeded()
    }

    func canResumeCloudJob(_ job: TranscriptionJob) -> Bool {
        CloudResumeCheckpointLoader.containsUsableCheckpoint(for: job, paths: paths)
    }

    func cloudResumeAvailability(_ job: TranscriptionJob) async -> Bool {
        let paths = paths
        return await Task.detached(priority: .utility) {
            CloudResumeCheckpointLoader.containsUsableCheckpoint(for: job, paths: paths)
        }.value
    }

    func canResumeLocalQwenJob(_ job: TranscriptionJob) -> Bool {
        guard job.snapshot.backendType == .localQwen,
              job.stage == .failed
                || job.stage == .cancelled
                || job.stage == .interrupted,
              let recoveryDirectory = job.failure?.recoveryDirectory
        else {
            return false
        }
        let directory = URL(
            fileURLWithPath: recoveryDirectory,
            isDirectory: true
        )
        return LocalChunkCheckpoint.containsUsableCheckpoint(
            in: directory,
            fileManager: fileManager
        )
    }

    func resumeCloudJobFromCheckpoint(_ id: UUID) { resendCloudJob(id) }
    func resumeNetworkPausedJob(_ id: UUID) { resendCloudJob(id) }

    func cloudResendStatus(_ requestedID: UUID) -> String? {
        var id = requestedID
        var visited = Set<UUID>()
        while let parent = jobs.first(where: { $0.id == id }), visited.insert(id).inserted {
            if parent.continuationCompleted == true { return "重送已完成" }
            if continuationInFlight.contains(id) { return "正在保存重送…" }
            guard let childID = parent.cloudContinuationID else { return nil }
            guard let child = jobs.first(where: { $0.id == childID }) else { return "續作紀錄已移除，請先確認輸出" }
            // A failed save or restart remains actionable and reuses this ID.
            if child.stage == .queued && parent.continuationPending == true { return nil }
            if child.stage == .queued { return "已排入重送" }
            if !child.stage.isTerminal { return "正在重送" }
            if child.stage == .completed && !child.hasPendingGapRecovery { return "重送已完成" }
            id = childID
        }
        return nil
    }

    // A stale forward link must never turn an unrelated recording into a resend.
    private func matchesContinuation(_ child: TranscriptionJob, of parent: TranscriptionJob) -> Bool {
        parent.id != child.id && child.continuationParentJobID == parent.id &&
            parent.cloudContinuationID == child.id && parent.stage.isTerminal &&
            parent.sourcePath == child.sourcePath && parent.sourceSlice == child.sourceSlice &&
            (parent.snapshot.backendType == .localQwen) == (child.snapshot.backendType == .localQwen)
    }

    func resendCloudJob(
        _ requestedID: UUID,
        routeMode: CloudResendRouteMode = .automatic,
        permittingMissingPrompt: Bool = false
    ) {
        guard canPrepareQueuedWork, cloudResendStatus(requestedID) == nil else { return }
        let requestedJob = jobs.first(where: { $0.id == requestedID })
        var id = requestedID
        var visited = Set<UUID>()
        while let parent = jobs.first(where: { $0.id == id }), let childID = parent.cloudContinuationID,
              let child = jobs.first(where: { $0.id == childID }) {
            guard visited.insert(id).inserted, matchesContinuation(child, of: parent) else {
                alert = UserFacingAlert(title: "已停止重送", message: "工作關係、錄音或切片無法核對，請先確認原工作。")
                return
            }
            if child.stage == .queued && parent.continuationPending == true { break }
            if !child.stage.isTerminal || (child.stage == .completed && !child.hasPendingGapRecovery) { return }
            id = childID
        }
        guard !continuationInFlight.contains(id), let index = jobs.firstIndex(where: { $0.id == id }),
              jobs[index].snapshot.backendType != .localQwen, jobs[index].stage.isTerminal else { return }
        let original = jobs[index]
        let requestedKeyGeneration = googleKeyGeneration
        guard !original.snapshot.backendType.google || canStartGoogle(with: requestedKeyGeneration) else { return }
        let preferredCloudSettings: AppSettings?
        let preservedSnapshot: JobSnapshot?
        switch routeMode {
        case .preserveOriginal:
            preferredCloudSettings = nil
            preservedSnapshot = (
                requestedJob?.id != original.id
                    && requestedJob?.snapshot.backendType != .localQwen
            ) ? requestedJob?.snapshot : nil
        case .currentSettings:
            preferredCloudSettings = settings.backendType != .localQwen ? settings : nil
            preservedSnapshot = nil
        case .automatic:
            preferredCloudSettings = (
                settings.backendType.google && original.snapshot.backendType.google
                    && (explicitCloudSelectionChangedSinceStartup || settings.backendType != original.snapshot.backendType)
            ) ? settings : nil
            preservedSnapshot = nil
        }
        if let preferredCloudSettings, original.snapshot.outputContract != original.snapshot.withEngineSettings(preferredCloudSettings).outputContract {
            retryJob(id, usingCurrentSettings: true)
            return
        }
        let paths = paths
        let prepare: @Sendable () throws -> TranscriptionJob = {
            try CloudJobContinuation.make(from: original, paths: paths,
                preferredCloudSettings: preferredCloudSettings, preservedSnapshot: preservedSnapshot)
        }
        if paths.resolveCloudRecoveryDirectory(jobID: id, explicitRecoveryPath: original.failure?.recoveryDirectory,
            inheritedRecoveryPath: original.resumeFromRecoveryDirectory, requireManifest: true) != nil {
            // Reading checkpoints can require hashing hours of original audio.
            let generation = terminationGeneration
            continuationInFlight.insert(original.id)
            Task { [weak self] in
                let result = await Task.detached(priority: .userInitiated) { try prepare() }.result
                guard let self else { return }
                self.continuationInFlight.remove(original.id)
                guard !self.isTerminating, generation == self.terminationGeneration,
                      !self.isUnsuccessfulCleanupRunning,
                      !original.snapshot.backendType.google || self.canStartGoogle(with: requestedKeyGeneration) else { return }
                self.enqueueContinuation(result, from: original, permittingMissingPrompt: permittingMissingPrompt)
            }
        } else {
            enqueueContinuation(Result { try prepare() }, from: original, permittingMissingPrompt: permittingMissingPrompt)
        }
    }

    private func enqueueContinuation(_ result: Result<TranscriptionJob,Error>, from original: TranscriptionJob,
                                     permittingMissingPrompt: Bool) {
        let id = original.id
        guard let index = jobs.firstIndex(of: original) else { return }
        let continuation: TranscriptionJob
        do {
            let recomputed = try result.get()
            if let existing = original.cloudContinuationID,
               let queuedIndex = jobs.firstIndex(where: { $0.id == existing && $0.stage == .queued })
            {
                var updatedQueued = jobs[queuedIndex]
                guard matchesContinuation(updatedQueued, of: original) else { return }
                updatedQueued.snapshot = recomputed.snapshot
                updatedQueued.checkpointOwnerID = recomputed.checkpointOwnerID
                updatedQueued.serviceRecovery = recomputed.serviceRecovery
                updatedQueued.resumeFromRecoveryDirectory = recomputed.resumeFromRecoveryDirectory
                updatedQueued.logLines = recomputed.logLines
                jobs[queuedIndex] = updatedQueued
                continuation = updatedQueued
            } else {
                continuation = recomputed
            }
        } catch {
            alert = UserFacingAlert(title: "無法重送這筆工作", message: error.localizedDescription)
            return
        }
        if permittingMissingPrompt {
            allowMissingPrompt.insert(continuation.id)
        }
        continuationInFlight.insert(id)
        jobs[index].continuationJobID = continuation.id
        jobs[index].continuationCompleted = false
        if original.networkRecovery != nil { jobs[index].networkContinuationJobID = continuation.id }
        jobs[index].continuationPending = true
        if !jobs.contains(where: { $0.id == continuation.id }) {
            jobs.insert(continuation, at: jobs.firstIndex(where: { $0.stage == .queued }) ?? jobs.count)
        }
        persistJobs()
        let requestedTerminationGeneration = terminationGeneration
        let requestedKeyGeneration = googleKeyGeneration
        Task { [weak self] in
            guard let self else { return }
            do {
                try await self.flushJobPersistence()
                guard !self.isTerminating,
                      self.terminationGeneration == requestedTerminationGeneration,
                      self.jobs.contains(continuation),
                      self.jobs.contains(where: { $0.id == id && self.matchesContinuation(continuation, of: $0) }),
                      !continuation.snapshot.backendType.google || self.canStartGoogle(with: requestedKeyGeneration)
                else { self.continuationInFlight.remove(id); return }
                if let parent = self.jobs.firstIndex(where: { $0.id == id }) {
                    self.jobs[parent].continuationPending = false
                    self.jobs[parent].networkRecovery?.state = .resolved
                    self.jobs[parent].serviceRecovery?.state = .resolved
                }
                self.continuationInFlight.remove(id)
                self.authorizedContinuations.insert(continuation.id)
                self.persistJobs()
                guard self.jobs.contains(where: { $0.id == continuation.id && $0.stage == .queued }) else { return }
                self.beginRun([continuation])
            } catch {
                self.continuationInFlight.remove(id)
                self.manualDrainRequested = false
                self.jobPersistenceError = error.localizedDescription
            }
        }
    }

    func cancelNetworkPausedJob(_ id: UUID) {
        guard !isUnsuccessfulCleanupRunning else { return }
        queueSleep.cancelWork(id)
        guard !continuationInFlight.contains(id), let index = jobs.firstIndex(where: { $0.id == id }),
              jobs[index].isCloudRecoveryPaused else { return }
        manualDrainRequested = false
        pausedRemainders[id] = nil
        runScope.removeAll()
        let continuationID = jobs[index].cloudContinuationID
        jobs[index].stage = .cancelled
        jobs[index].networkRecovery = nil
        jobs[index].serviceRecovery = nil
        jobs[index].continuationPending = false
        if let continuationID { jobs.removeAll { $0.id == continuationID && $0.stage == .queued } }
        persistJobs()
    }

    private func normalizedDirectoryPaths(_ rawPath: String?) -> Set<String> {
        guard let rawPath, !rawPath.isEmpty else { return [] }
        let url = URL(fileURLWithPath: rawPath, isDirectory: true).standardizedFileURL
        return [url.path, url.resolvingSymlinksInPath().path]
    }

    func isRecoveryDirectoryInUse(for job: TranscriptionJob) -> Bool {
        if continuationInFlight.contains(job.id) {
            return true
        }
        let candidatePaths = normalizedDirectoryPaths(job.failure?.recoveryDirectory)
        return jobs.contains { other in
            guard !other.stage.isTerminal else { return false }
            if other.id == job.id {
                return true
            }
            guard !candidatePaths.isEmpty else { return false }
            let otherResumePaths = normalizedDirectoryPaths(other.resumeFromRecoveryDirectory)
            return !candidatePaths.isDisjoint(with: otherResumePaths)
        }
    }

    private func activeProtectedRecoveryScope() -> ProtectedRecoveryScope {
        let activeJobs = jobs.filter {
            !$0.stage.isTerminal || continuationInFlight.contains($0.id)
        }
        return protectedRecoveryScope(for: activeJobs)
    }

    func localResumeStatus(_ requestedID: UUID) -> String? {
        var id = requestedID
        var visited = Set<UUID>()
        while let parent = jobs.first(where: { $0.id == id }), visited.insert(id).inserted {
            if parent.continuationCompleted == true { return "續跑已完成" }
            guard let childID = parent.continuationJobID else { return nil }
            guard let child = jobs.first(where: { $0.id == childID }) else { return nil }
            if child.stage == .queued { return "已排入續跑" }
            if !child.stage.isTerminal { return "正在續跑…" }
            if child.stage == .completed && child.resolvedOutputCompleteness == .complete {
                return "續跑已完成"
            }
            id = childID
        }
        return nil
    }

    func resumeLocalQwenJobFromCheckpoint(_ requestedID: UUID) {
        guard canPrepareAndStartQueuedWork, localResumeStatus(requestedID) == nil else { return }
        var id = requestedID
        var visited = Set<UUID>()
        while let parent = jobs.first(where: { $0.id == id }),
              let childID = parent.continuationJobID,
              let child = jobs.first(where: { $0.id == childID })
        {
            guard visited.insert(id).inserted, matchesContinuation(child, of: parent) else { return }
            if !child.stage.isTerminal
                || (child.stage == .completed && child.resolvedOutputCompleteness == .complete)
            {
                return
            }
            id = childID
        }
        guard let index = jobs.firstIndex(where: { $0.id == id }) else {
            return
        }
        let oldJob = jobs[index]
        guard !isRecoveryDirectoryInUse(for: oldJob) else {
            return
        }
        guard canResumeLocalQwenJob(oldJob),
              let recoveryDirectory = oldJob.failure?.recoveryDirectory
        else {
            alert = UserFacingAlert(
                title: "沒有可續跑的 Qwen chunk",
                message: "這筆工作沒有通過基本檢查的本機 chunk checkpoint。"
            )
            return
        }
        guard fileManager.fileExists(atPath: oldJob.sourcePath) else {
            alert = UserFacingAlert(
                title: "來源錄音不存在",
                message: "找不到原始錄音，無法重建尚未完成的音訊片段。"
            )
            return
        }

        var resumed = TranscriptionJob(
            sourcePath: oldJob.sourcePath,
            snapshot: oldJob.snapshot.withGoogleAIStudioAPIKey(nil),
            sourceSlice: oldJob.sourceSlice,
            resumeFromRecoveryDirectory: recoveryDirectory
        )
        resumed.continuationParentJobID = oldJob.id
        resumed.logLines.append(
            "從本機 Qwen chunk checkpoint 續跑；相容的已完成 chunk 不會重新推論。"
        )
        jobs[index].continuationJobID = resumed.id
        jobs[index].continuationCompleted = false
        jobs.insert(resumed, at: min(index + 1, jobs.count))
        continuationInFlight.insert(id)
        persistJobs()
        let generation = terminationGeneration
        Task {
            do {
                try await flushJobPersistence()
                continuationInFlight.remove(id)
                guard !isTerminating, generation == terminationGeneration,
                      jobs.contains(resumed), jobs.contains(where: { $0.id == id && $0.continuationJobID == resumed.id })
                else { return }
                beginRun([resumed])
            } catch {
                continuationInFlight.remove(id)
                jobPersistenceError = error.localizedDescription
            }
        }
    }

    func retryWithoutGlossaryPrompt() {
        guard let jobID = promptConsentJobID else {
            return
        }
        promptConsentJobID = nil
        isPromptConsentPresented = false
        queuePausedForPromptConsent = false
        retryJob(jobID, permittingMissingPrompt: true)
        if resumeQueueAfterPromptConsent {
            manualDrainRequested = true
            scheduleQueueIfNeeded()
        }
        resumeQueueAfterPromptConsent = false
    }

    func declineRetryWithoutGlossaryPrompt() {
        promptConsentJobID = nil
        isPromptConsentPresented = false
        queuePausedForPromptConsent = false
        if resumeQueueAfterPromptConsent {
            manualDrainRequested = true
            scheduleQueueIfNeeded()
        }
        resumeQueueAfterPromptConsent = false
    }

    func revealOutput(for job: TranscriptionJob) {
        guard let path = job.outputPath else {
            return
        }
        NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: path)])
    }

    func openOutput(for job: TranscriptionJob) {
        openTranscript(at: job.outputPath)
    }

    func openPartialTranscript(for job: TranscriptionJob) {
        guard let path = job.failure?.partialTranscriptPath else {
            return
        }
        NSWorkspace.shared.open(URL(fileURLWithPath: path))
    }

    func revealRecovery(for job: TranscriptionJob) {
        guard let path = job.failure?.recoveryDirectory else {
            return
        }
        NSWorkspace.shared.activateFileViewerSelecting([
            URL(fileURLWithPath: path, isDirectory: true)
        ])
    }

    func freezeRecovery(_ job: TranscriptionJob) -> Bool {
        discardDirectoryPreview()
        guard let path = job.failure?.recoveryDirectory else { return false }
        let report = RecoveryScanner.scan(paths: paths, fileManager: fileManager, systemTempRoot: systemTempRoot)
        let targets = report.items.filter {
            URL(fileURLWithPath: $0.directoryPath).standardizedFileURL.path == URL(fileURLWithPath: path).standardizedFileURL.path
        }
            .compactMap { CleanupDirectory($0, paths: paths, temp: systemTempRoot) }
        guard !targets.isEmpty else {
            alert = UserFacingAlert(title: "已保留復原資料", message: "有本機分段或無法核對目錄，請在復原掃描查看。")
            return false
        }
        directoryPreview = (.job(job.id, path), targets)
        return true
    }

    func deleteRecovery(for job: TranscriptionJob) {
        guard let path = job.failure?.recoveryDirectory else {
            return
        }
        if isRecoveryDirectoryInUse(for: job) {
            alert = UserFacingAlert(
                title: "復原資料使用中",
                message: "目前有佇列中或進行中的續跑工作正在使用此復原目錄，請等待完成或先取消續跑後再刪除。"
            )
            return
        }
        let root = paths.tempRecovery.standardizedFileURL.resolvingSymlinksInPath()
        let target = URL(fileURLWithPath: path, isDirectory: true)
            .standardizedFileURL
            .resolvingSymlinksInPath()
        let inheritedManagedDirectory = Self.managedTempRecoveryDirectory(
            at: job.resumeFromRecoveryDirectory,
            paths: paths
        )
        guard
            target.deletingLastPathComponent().path == root.path,
            target.lastPathComponent == job.id.uuidString
                || inheritedManagedDirectory?.path == target.path
        else {
            alert = UserFacingAlert(
                title: "拒絕刪除",
                message: "復原資料路徑不在 record-to-text 管理的範圍內。"
            )
            return
        }

        commitDirectorySelection(.job(job.id, path))
    }

    func revealOutput(for summary: RecentJobSummary) {
        guard let path = summary.outputPath else {
            return
        }
        NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: path)])
    }

    func openOutput(for summary: RecentJobSummary) {
        openTranscript(at: summary.outputPath)
    }

    /// Revalidate on every action without blocking SwiftUI or the main actor on disk I/O.
    private func openTranscript(at path: String?) {
        guard let path else { return }
        Task { @MainActor [weak self] in
            let exists = await Task.detached(priority: .userInitiated) {
                HistoryOutputResolver.isRegularFile(path)
            }.value
            guard let self, !self.isTerminating else { return }
            guard exists else {
                self.alert = UserFacingAlert(title: "文字檔已移除或搬移", message: "找不到這筆工作的輸出文字檔。來源錄音與工作紀錄的狀態不受影響。")
                return
            }
            if !NSWorkspace.shared.open(URL(fileURLWithPath: path)) {
                self.alert = UserFacingAlert(title: "無法打開文字檔", message: "請在 Finder 檢查檔案權限，或為 TXT 檔案選擇可開啟的應用程式。")
            }
        }
    }

    func retryRecentJob(_ summary: RecentJobSummary) {
        guard !isUnsuccessfulCleanupRunning else { return }
        enqueueValidatedJobs([
            (
                url: URL(fileURLWithPath: summary.sourcePath),
                sourceSlice: summary.sourceSlice
            )
        ])
    }

    func stopAllForTermination() async {
        setSleepAfterCompletion(false)
        cancelIdleEngineRelease()
        isTerminating = true
        pausedRemainders.removeAll()
        resumeQueueAfterPromptConsent = false
        cancelAudioBatch()
        reader?.close()
        refreshDockBadge()
        terminationGeneration += 1
        manualDrainRequested = false
        let preserveNetworkQueue = queuePausedForRecovery || jobs.contains {
            ($0.keepQueuedEngine == true && $0.stage == .queued) ||
            ($0.snapshot.backendType == .openAI && !$0.stage.isTerminal) ||
            $0.networkRecovery?.state == .waiting || $0.networkRecovery?.state == .retrying || $0.serviceRecovery != nil
        }
        let preserveQueued = preserveNetworkQueue || jobs.contains {
            ($0.stage == .queued || $0.id == activeJobID) && $0.continuationParentJobID != nil
        }
        for index in jobs.indices where jobs[index].stage == .queued && !preserveQueued
            && !queuedAlongsideContinuation.contains(jobs[index].id) {
            jobs[index].stage = .cancelled
            jobs[index].completedAt = Date()
        }

        flushPendingSettingsPersistence()

        if let activeJobID {
            if preserveNetworkQueue { terminatingForNetwork.insert(activeJobID) }
            cancellationRequested.insert(activeJobID)
        }

        let runningTask = queueTask
        runningTask?.cancel()
        activeExecutionTask?.cancel()
        activeEngine?.cancelCurrentJob()
        await runningTask?.value
        persistJobs()
    }

    func cancelTermination() {
        isTerminating = false
        manualDrainRequested = false
        refreshQueueSleep()
        refreshDockBadge()
    }

    // MARK: - Environment and onboarding

    func refreshEnvironment() {
        environmentReport = RuntimeEnvironment.inspect(
            runtimeCandidate(),
            backendType: settings.backendType,
            customGCloudPath: settings.customGCloudPath
        )
        if environmentReport?.isReady == true {
            queuePausedForEnvironment = false
            scheduleQueueIfNeeded()
        }
    }

    func refreshRecoveryScan() {
        discardDirectoryPreview()
        // Always show the sheet when the user clicks the toolbar button,
        // even if there is nothing to clean up (empty state is intentional UI).
        isRecoveryScanPresented = true
        runRecoveryScan(presentIfNonEmpty: false)
    }

    func dismissRecoveryScan() {
        partialPreview = nil
        discardDirectoryPreview()
        isRecoveryScanPresented = false
    }

    func revealRecoveryScanItem(_ item: RecoveryScanItem) {
        do {
            let target = try RecoveryScanner.validatedManagedJobDirectory(
                for: item,
                paths: paths,
                fileManager: fileManager,
                systemTempRoot: systemTempRoot
            )
            NSWorkspace.shared.activateFileViewerSelecting([target])
        } catch {
            alert = UserFacingAlert(
                title: "拒絕開啟",
                message: error.localizedDescription
            )
        }
    }

    struct PartialPreview: Identifiable {
        let id = UUID()
        let text: String
    }
    @Published var partialPreview: PartialPreview?

    func openRecoveryPartialTranscript(_ item: RecoveryScanItem) {
        if item.retention == .localCheckpoint {
            let paths = paths, temp = systemTempRoot, generation = recoveryScanGeneration
            Task {
                let text = await Task.detached(priority: .userInitiated) {
                    try? RecoveryScanner.localPartialText(item, paths: paths, systemTempRoot: temp)
                }.value
                guard generation == recoveryScanGeneration, isRecoveryScanPresented, !isTerminating else { return }
                if let text { partialPreview = PartialPreview(text: text) }
                else { alert = UserFacingAlert(title: "分段無法讀取", message: "已保留復原資料，請重新掃描。") }
            }
            return
        }
        do {
            let targetDir = try RecoveryScanner.validatedManagedJobDirectory(
                for: item,
                paths: paths,
                fileManager: fileManager,
                systemTempRoot: systemTempRoot
            )
            let partialURL = targetDir.appendingPathComponent(RecoveryScanner.partialTranscriptFileName)
            guard (try? fileManager.attributesOfItem(atPath: partialURL.path)[.type] as? FileAttributeType) == .typeRegular else {
                alert = UserFacingAlert(
                    title: "找不到部分稿",
                    message: "此復原目錄內未找到 \(RecoveryScanner.partialTranscriptFileName)。"
                )
                return
            }
            NSWorkspace.shared.open(partialURL)
        } catch {
            alert = UserFacingAlert(
                title: "拒絕開啟部分稿",
                message: error.localizedDescription
            )
        }
    }

    func requestDeleteRecoveryScanItem(_ item: RecoveryScanItem) {
        discardDirectoryPreview()
        guard let target = CleanupDirectory(item, paths: paths, temp: systemTempRoot) else {
            alert = UserFacingAlert(title: "無法核對復原資料", message: "請重新掃描後再選擇要刪除的目錄。")
            return
        }
        directoryPreview = (.scanItem(item.directoryPath), [target])
        recoveryItemPendingDeletion = item
    }

    func cancelDeleteRecoveryScanItem() {
        if recoveryItemPendingDeletion != nil { discardDirectoryPreview() }
    }

    func confirmDeleteRecoveryScanItem() {
        guard let item = recoveryItemPendingDeletion else {
            return
        }
        recoveryItemPendingDeletion = nil
        if Self.isRecoveryItemProtected(item, scope: activeProtectedRecoveryScope()) {
            discardDirectoryPreview()
            alert = UserFacingAlert(
                title: "復原資料使用中",
                message: "此復原目錄目前正由佇列中或進行中的工作引用，無法刪除。"
            )
            return
        }
        commitDirectorySelection(.scanItem(item.directoryPath))
    }

    func requestBulkCleanupNonRecoverable() {
        discardDirectoryPreview()
        let candidates = (recoveryScanReport?.items ?? []).filter { $0.kind != .recoverable && $0.retention == nil }
            .compactMap { CleanupDirectory($0, paths: paths, temp: systemTempRoot) }.filter { !$0.partial }
        let targets = plan(candidates, requireUnreferenced: true).directories
        guard !targets.isEmpty else {
            alert = UserFacingAlert(title: "沒有可清除的目錄", message: "已保留部分稿、使用中或無法核對的項目。")
            return
        }
        directoryPreview = (.nonRecoverable, targets)
        isBulkCleanupConfirmationPresented = true
    }

    func confirmBulkCleanupNonRecoverable() {
        commitDirectorySelection(.nonRecoverable)
    }

    private func commitDirectorySelection(_ action: DirectoryAction) {
        guard let preview = directoryPreview, preview.action == action else { return }
        discardDirectoryPreview()
        let orphansOnly = action == .nonRecoverable
        let frozen = plan(preview.targets, requireUnreferenced: orphansOnly)
        guard !frozen.directories.isEmpty else {
            alert = UserFacingAlert(title: "已保留復原資料", message: "工作引用或保護範圍已變更，請重新掃描。")
            return
        }
        Task {
            _ = await commitRemoval(frozen: frozen, ids: [], directories: frozen.directories,
                                    requireUnreferenced: orphansOnly)
        }
    }

    /// Re-enqueue the original source audio if it still exists on disk.
    func requeueRecoverableSource(_ item: RecoveryScanItem) {
        guard !isUnsuccessfulCleanupRunning else { return }
        guard item.kind == .recoverable else {
            return
        }
        guard let sourcePath = item.sourcePath, !sourcePath.isEmpty else {
            alert = UserFacingAlert(
                title: "無法重新加入",
                message: "這筆復原資料沒有記錄來源音檔路徑。"
            )
            return
        }
        let url = URL(fileURLWithPath: sourcePath)
        guard fileManager.fileExists(atPath: url.path) else {
            alert = UserFacingAlert(
                title: "來源音檔不存在",
                message: "找不到：\(sourcePath)\n可先在 Finder 顯示復原資料，或重新選擇原始音檔。"
            )
            return
        }
        isRecoveryScanPresented = false
        enqueueValidatedJobs([(url: url, sourceSlice: item.sourceSlice)])
    }

    private func runRecoveryScan(presentIfNonEmpty: Bool) {
        // The confirmation preflight owns the same generation and publishes a
        // fresh raw scan. A routine refresh must not supersede that user action.
        guard !isPreparingUnsuccessfulCleanup else { return }
        let activeRecoveryDirectoryPaths = Set(
            jobs.lazy.filter { !$0.stage.isTerminal }.map { job in
                if let resumedDirectory = job.resumeFromRecoveryDirectory {
                    return URL(
                        fileURLWithPath: resumedDirectory,
                        isDirectory: true
                    ).standardizedFileURL.path
                }
                return self.paths.tempRecovery.appendingPathComponent(
                    job.id.uuidString,
                    isDirectory: true
                ).standardizedFileURL.path
            }
        )
        let completedAncestorDirectoryPaths: Set<String>
        if presentIfNonEmpty {
            var completedPaths = Set<String>()
            for job in jobs where job.continuationCompleted == true {
                let defaultDir = paths.tempRecovery.appendingPathComponent(
                    job.id.uuidString,
                    isDirectory: true
                ).standardizedFileURL
                completedPaths.insert(defaultDir.path)
                completedPaths.insert(defaultDir.resolvingSymlinksInPath().path)
                if let explicitDir = job.failure?.recoveryDirectory, !explicitDir.isEmpty {
                    let url = URL(fileURLWithPath: explicitDir, isDirectory: true).standardizedFileURL
                    completedPaths.insert(url.path)
                    completedPaths.insert(url.resolvingSymlinksInPath().path)
                }
            }
            completedAncestorDirectoryPaths = completedPaths
        } else {
            completedAncestorDirectoryPaths = []
        }
        let scanPaths = paths
        let scanSystemTemp = systemTempRoot
        recoveryScanTask?.cancel()
        recoveryScanGeneration += 1
        let generation = recoveryScanGeneration
        isRecoveryScanRunning = true
        recoveryScanTask = Task { [weak self] in
            let scannedReport = await Task.detached(priority: .utility) {
                StartupInventory.recoveryReport(
                    paths: scanPaths,
                    activeRecoveryDirectoryPaths:
                        activeRecoveryDirectoryPaths,
                    completedAncestorDirectoryPaths:
                        completedAncestorDirectoryPaths,
                    fileManager: FileManager(),
                    systemTempRoot: scanSystemTemp
                )
            }.value
            guard let self,
                  !Task.isCancelled,
                  generation == self.recoveryScanGeneration
            else {
                return
            }
            self.recoveryScanReport = scannedReport
            self.isRecoveryScanRunning = false
        }
    }

    func completeOnboarding() {
        setSetting(\.hasCompletedOnboarding, to: true)
        isOnboardingPresented = false
        if settings.showNotificationWhenCompleted {
            requestNotificationAuthorization()
        }
    }

    // MARK: - Queue implementation

    private func captureIntakeContext() -> IntakeContext? {
        do {
            let prompt = try buildPrompt()
            let context = settings.backendType == .localQwen ? ""
                : try CloudRecordingContext.validated(cloudRecordingContextDraft)
            return IntakeContext(settings: settings, prompt: prompt,
                glossaryID: selectedGlossary?.id, glossaryName: selectedGlossary?.name,
                recordingContext: context)
        } catch {
            alert = UserFacingAlert(title: "轉錄提示無法套用", message: error.localizedDescription)
            return nil
        }
    }

    private func enqueueValidatedJobs(
        _ entries: [(url: URL, sourceSlice: TranscriptionSourceSlice?)],
        intake captured: IntakeContext? = nil
    ) {
        guard !entries.isEmpty, let intake = captured ?? captureIntakeContext() else { return }
        let batchSettings = intake.settings
        let promptResult = intake.prompt

        let outputDirectory: String
        if batchSettings.outputLocationMode == .askEveryTime {
            let selection: URL?
            if let outputDirectoryChooser { selection = outputDirectoryChooser() }
            else {
                selection = chooseDirectory(title: "選擇這批錄音的輸出資料夾",
                    initialPath: batchSettings.lastOutputDirectory ?? batchSettings.defaultOutputDirectory)
            }
            guard let selected = selection else {
                return
            }
            outputDirectory = selected.path
            setSetting(\.lastOutputDirectory, to: selected.path as String?)
        } else {
            outputDirectory = batchSettings.defaultOutputDirectory
        }

        for entry in entries {
            let url = entry.url
            let sourceSlice = entry.sourceSlice
            let snapshot = JobSnapshot(
                modelID: batchSettings.selectedModelID,
                modelRevision: ASRModelDescriptor.revision(forModelID: batchSettings.selectedModelID),
                glossaryID: intake.glossaryID,
                glossaryName: intake.glossaryName,
                terms: promptResult.terms,
                prompt: promptResult.prompt,
                termSources: promptResult.sources,
                cloudRecordingContext: intake.recordingContext,
                outputLocationMode: batchSettings.outputLocationMode,
                outputDirectory: outputDirectory,
                keepRawTranscript: batchSettings.keepRawTranscript,
                outputFilenameSuffix: batchSettings.resolvedOutputFilenameSuffix,
                rawFilenameSuffix: batchSettings.resolvedRawFilenameSuffix,
                backendType: batchSettings.backendType,
                googleAIStudioModelID: batchSettings.googleAIStudioModelID,
                vertexAIProjectID: batchSettings.vertexAIProjectID,
                vertexAILocation: batchSettings.vertexAILocation,
                vertexAIModelID: batchSettings.vertexAIModelID,
                vertexAIGCSBucket: batchSettings.vertexAIGCSBucket,
                vertexAIIncludeSummary: batchSettings.vertexAIIncludeSummary,
                geminiThinkingLevel: batchSettings.geminiThinkingLevel,
                geminiThinkingLevelsByModel: batchSettings.geminiThinkingLevelsByModel.isEmpty
                    ? nil
                    : batchSettings.geminiThinkingLevelsByModel,
                cloudFallbackPolicy: batchSettings.cloudFallbackPolicy,
                vertexFastRateLimitFailover: batchSettings.vertexFastRateLimitFailover,
                silenceAwareCloudSegmentation:
                    batchSettings.silenceAwareCloudSegmentation,
                localSilenceAwareSegmentation:
                    batchSettings.localSilenceAwareSegmentation
            ).configured(batchSettings.openAI)
            var job = TranscriptionJob(
                sourcePath: url.standardizedFileURL.path,
                snapshot: snapshot,
                sourceSlice: sourceSlice
            )
            if let sourceSlice {
                job.logLines.append(
                    "來源切片：\(sourceSlice.displayName)，將依佇列順序逐段處理。"
                )
            }
            if snapshot.backendType.recipient != settings.backendType.recipient ||
                snapshot.outputContract != snapshot.withEngineSettings(settings).outputContract { job.keepQueuedEngine = true }
            jobs.append(job)
        }

        pruneHistoryIfNeeded()
        persistJobs()
        // Jobs stay queued until the user presses「開始轉文字」.
    }

    private func scheduleQueueIfNeeded() {
        guard !isUnsuccessfulCleanupRunning else { return }
        guard !confirmingAudio, reviewID == nil, !isTerminating, queueTask == nil,
              manualDrainRequested, !queuePausedForEnvironment, !queuePausedForPromptConsent else { return }
        guard let next = nextRunnableJobID else {
            manualDrainRequested = false
            runScope.removeAll()
            grants.removeAll()
            return
        }
        if isGoogleAIStudioCredentialLoading && jobs.first(where: { $0.id == next })?.snapshot.backendType != .openAI {
            return
        }
        queueTask = Task { [weak self] in
            await self?.drainQueue()
        }
    }

    private func eligibleForStart(_ job: TranscriptionJob) -> Bool {
        guard job.continuationParentJobID != nil || job.resumeFromRecoveryDirectory != nil else { return true }
        guard let parent = jobs.first(where: { $0.id == job.continuationParentJobID }),
              matchesContinuation(job, of: parent) else { return false }
        if job.snapshot.backendType != .localQwen { return true }
        guard parent.snapshot == job.snapshot, parent.failure?.recoveryDirectory == job.resumeFromRecoveryDirectory,
              let directory = paths.managedTempRecoveryDirectory(at: job.resumeFromRecoveryDirectory)
        else { return false }
        return LocalChunkCheckpoint.containsUsableCheckpoint(in: directory, fileManager: fileManager)
    }

    private func isRunnable(_ job: TranscriptionJob) -> Bool {
        job.stage == .queued && runScope[job.id] == job && !splittingJobIDs.contains(job.id)
            && (!queuePausedForRecovery || authorizedContinuations.contains(job.id))
            && eligibleForStart(job)
    }

    private var nextRunnableJobID: UUID? {
        guard continuationInFlight.isEmpty else { return nil }
        return jobs.first(where: isRunnable)?.id
    }

    private func drainQueue() async {
        while !Task.isCancelled,
              !isUnsuccessfulCleanupRunning,
              !isTerminating,
              manualDrainRequested,
              !queuePausedForEnvironment,
              !queuePausedForPromptConsent,
              let nextJobID = nextRunnableJobID {
            if isGoogleAIStudioCredentialLoading && jobs.first(where: { $0.id == nextJobID })?.snapshot.backendType != .openAI {
                queueTask = nil
                return
            }
            let grant = grants.removeValue(forKey: nextJobID)
            if let job = jobs.first(where: { $0.id == nextJobID }), job.snapshot.backendType == .openAI {
                guard let grant, grant.scope.matches(job),
                      job.snapshot.openAI.mode == .standard || settings.openAI.enableDeep else {
                    manualDrainRequested = false
                    grants.removeAll()
                    previewAudioBatch()
                    break
                }
            }
            let parent = runScope.removeValue(forKey: nextJobID)?.continuationParentJobID
            await runJob(nextJobID, openAI: grant)
            let finished = jobs.first { $0.id == nextJobID }
            if parent != nil {
                queuedAlongsideContinuation.formUnion(jobs.filter { $0.stage == .queued }.map(\.id))
            }
            guard !isTerminating, !Task.isCancelled else { break }
            if let parent, let remainder = pausedRemainders.removeValue(forKey: parent) {
                if finished?.stage == .completed || jobs.contains(where: { $0.id == parent && $0.continuationCompleted == true }) {
                    runScope = remainder
                } else if finished?.isCloudRecoveryPaused == true {
                    pausedRemainders[nextJobID] = remainder
                }
            } else if finished?.isCloudRecoveryPaused == true {
                pausedRemainders[nextJobID] = runScope
            }
        }

        grants.removeAll()
        if !confirmingAudio && !queuePausedForPromptConsent { runScope.removeAll() }
        manualDrainRequested = false
        queueTask = nil
        refreshQueueSleep()
        if !isTerminating && !hasActiveJob && !hasQueuedJobs {
            scheduleIdleEngineRelease()
        }
    }

    private func cancelIdleEngineRelease() {
        idleEngineReleaseTask?.cancel()
        idleEngineReleaseTask = nil
    }

    private func scheduleIdleEngineRelease() {
        idleEngineReleaseTask?.cancel()
        let delay = idleEngineReleaseDelay
        idleEngineReleaseTask = Task { [weak self] in
            try? await Task.sleep(for: delay)
            guard let self, !Task.isCancelled else { return }
            guard !self.isTerminating, !self.hasActiveJob, !self.hasQueuedJobs else { return }
            self.reusableEngine?.releaseIdleResources()
            self.idleEngineReleaseTask = nil
        }
    }

    private func runJob(_ id: UUID, openAI: OpenAIExecution?) async {
        cancelIdleEngineRelease()
        authorizedContinuations.remove(id)
        guard let initialIndex = jobs.firstIndex(where: { $0.id == id }) else {
            return
        }

        // After activation, an unrelated edit during the journal flush must not
        // substitute a new credential into this execution.
        let executionKey = jobs[initialIndex].snapshot.backendType.google ? settings.googleAIStudioAPIKey : nil
        jobs[initialIndex].stage = .validating
        jobs[initialIndex].startedAt = Date()
        jobs[initialIndex].completedAt = nil
        jobs[initialIndex].failure = nil
        jobs[initialIndex].logLines.append("開始處理。")
        activeJobID = id
        persistJobs()

        do {
            // A publication intent only recovers jobs already known to the journal.
            // Do not start paid work until its identity has been saved.
            try await flushJobPersistence()
            // Cancel can arrive while the initial journal is saving, before
            // activeExecutionTask exists to receive Task.cancel().
            guard !cancellationRequested.contains(id), !Task.isCancelled else { throw CancellationError() }
            guard var currentJob = jobs.first(where: { $0.id == id }) else {
                return
            }
            let jobRuntimeSettings = runtimeSettings(for: currentJob.snapshot)
            let runtime = try RuntimeEnvironment.resolve(
                paths: paths,
                settings: jobRuntimeSettings,
                bundledHelperURL: bundledHelperURL,
                bundledFFmpegURL: bundledFFmpegURL,
                bundledFFprobeURL: bundledFFprobeURL
            )
            let engine: TranscriptionEngine
            if let reusableEngine,
               reusableEngineRuntime == runtime
            {
                engine = reusableEngine
            } else {
                engine = engineFactory?(runtime) ?? TranscriptionEngine(runtime: runtime, paths: paths)
                reusableEngine = engine
                reusableEngineRuntime = runtime
            }
            activeEngine = engine

            if currentJob.snapshot.backendType.google {
                currentJob.snapshot = currentJob.snapshot.withGoogleAIStudioAPIKey(executionKey)
            }

            let permitsMissingPrompt = allowMissingPrompt.contains(id)
            let executionTask = Task {
                if let notBefore = currentJob.serviceRecovery?.serverNotBefore, notBefore > Date() {
                    let activity = SleepPreventionService()
                    activity.begin()
                    defer { activity.end() }
                    try await Task.sleep(for: .seconds(notBefore.timeIntervalSinceNow))
                }
                try Task.checkCancellation()
                return try await engine.run(
                    job: currentJob,
                    offline: false,
                    allowMissingPrompt: permitsMissingPrompt,
                    openAI: openAI,
                    persistCompletion: { [weak self] result in
                        guard let self else { return false }
                        return await self.acceptCompletedResult(result, id: id)
                    }
                ) { [weak self] update in
                    Task { @MainActor in
                        self?.apply(update, to: id)
                    }
                }
            }
            activeExecutionTask = executionTask
            let result = try await executionTask.value

            let cancellationArrivedTooLate =
                cancellationRequested.remove(id) != nil || executionTask.isCancelled
            if cancellationArrivedTooLate, let index = jobs.firstIndex(where: { $0.id == id }) {
                jobs[index].logLines.append("取消要求送達時輸出已完成，因此保留完成結果。")
            }
            _ = result
        } catch {
            if cancellationRequested.remove(id) != nil || Task.isCancelled {
                markCancelled(id, error: error)
            } else {
                markFailed(id, error: error)
                if openAI != nil {
                    manualDrainRequested = false
                    grants.removeAll()
                }
                if error is RuntimeEnvironmentError {
                    queuePausedForEnvironment = true
                    if let failedJob = jobs.first(where: { $0.id == id }) {
                        refreshEnvironment(for: failedJob.snapshot)
                    } else {
                        refreshEnvironment()
                    }
                    alert = UserFacingAlert(
                        title: "轉錄環境尚未就緒",
                        message: "\(error.localizedDescription)\n\n其餘工作會留在佇列，完成環境設定後再繼續。"
                    )
                }
                if isGlossaryUnsupported(error) {
                    queuePausedForPromptConsent = true
                    resumeQueueAfterPromptConsent = manualDrainRequested
                    promptConsentJobID = id
                    isPromptConsentPresented = true
                }
            }
        }

        allowMissingPrompt.remove(id)
        activeExecutionTask = nil
        activeEngine = nil
        activeJobID = nil
        refreshPendingCloudDeletions()
        pruneHistoryIfNeeded()
        persistJobs()
        if queuePausedForRecovery && nextRunnableJobID == nil {
            manualDrainRequested = false
            do { try await flushJobPersistence() }
            catch { jobPersistenceError = error.localizedDescription }
        }
    }

    func acceptCompletedResult(_ result: PipelineResult, id: UUID) async -> Bool {
        if let proof = result.evidence {
            let valid = await Task.detached {
                guard (try? FileIntegrity.sha256(of: result.outputURL)) == proof.outputHash,
                      let text = try? String(contentsOf: result.outputURL, encoding: .utf8) else { return false }
                return result.validatesPublishedText(text)
            }.value
            guard valid else {
                if let i = jobs.firstIndex(where: { $0.id == id }) {
                    jobs[i].stage = .interrupted
                    jobs[i].failure = JobFailure(stage: .writingOutput, userMessage: "輸出已變更或沒有正文，請核對檔案。", technicalDetails: "output_changed", recoverable: true)
                    persistJobs()
                }
                return false
            }
        }
        let cancellationArrivedTooLate = cancellationRequested.contains(id)
            if let index = jobs.firstIndex(where: { $0.id == id }) {
                jobs[index].outputCompleteness = result.containsSkippedAudio ? .hasGaps : .complete
                jobs[index].progressCurrent = nil
                jobs[index].progressTotal = nil
                jobs[index].outputPath = result.outputURL.path
                jobs[index].rawOutputPath = result.rawOutputURL?.path
                jobs[index].evidence = result.evidence
                jobs[index].cloudDiagnostics = result.cloudDiagnostics
                jobs[index].cloudSegmentMetadata =
                    result.cloudSegmentMetadata.isEmpty
                        ? nil
                        : result.cloudSegmentMetadata
                jobs[index].completedAt = Date()
                jobs[index].progressUnit = nil
                let omissionNotice = result.cloudDiagnostics?.omissionNotice
                if !result.incompleteCloudSegmentIndices.isEmpty || (result.containsSkippedAudio && omissionNotice != nil) {
                    let labels = result.incompleteCloudSegmentIndices
                        .map(String.init)
                        .joined(separator: "、")
                    let recoveryPath = result.recoveryDirectory?.path
                    let partialPath = result.recoveryDirectory.flatMap {
                        let candidate = $0.appendingPathComponent(
                            RecoveryScanner.partialTranscriptFileName
                        )
                        return fileManager.fileExists(atPath: candidate.path)
                            ? candidate.path
                            : nil
                    }
                    jobs[index].failure = JobFailure(
                        stage: .completed,
                        userMessage: result.gapMessage ?? "",
                        technicalDetails: labels.isEmpty
                            ? "Transcript headings stop before the audio does."
                            : "Google safety-blocked segments: \(labels)",
                        recoverable: recoveryPath != nil || omissionNotice != nil,
                        recoveryDirectory: recoveryPath,
                        partialTranscriptPath: partialPath
                    )
                } else if result.containsSkippedAudio {
                    jobs[index].failure = JobFailure(stage: .completed,
                        userMessage: result.gapMessage ?? "",
                        technicalDetails: "Local transcription completed with token-limit gaps.",
                        recoverable: result.recoveryDirectory != nil,
                        recoveryDirectory: result.recoveryDirectory?.path)
                } else {
                    jobs[index].failure = nil
                }
                jobs[index].stage = .completed
                appendCloudResultSummary(result, to: index)
                let duration = Self.durationFormatter.string(from: result.duration) ?? "—"
                if !result.incompleteCloudSegmentIndices.isEmpty {
                    let labels = result.incompleteCloudSegmentIndices
                        .map(String.init)
                        .joined(separator: "、")
                    jobs[index].logLines.append(
                        "完成，但第 \(labels) 段遭 Google 安全性攔截；其餘片段已完成。耗時 \(duration)。"
                    )
                    if let omissionNotice { jobs[index].logLines.append(omissionNotice) }
                } else if result.containsSkippedAudio, let omissionNotice {
                    jobs[index].logLines.append("完成，但\(omissionNotice)耗時 \(duration)。")
                } else if result.containsSkippedAudio {
                    jobs[index].logLines.append(
                        "完成，但有音訊片段因 token 上限跳過；請查看逐字稿中的缺口標記。耗時 \(duration)。"
                    )
                } else {
                    jobs[index].logLines.append("完成，耗時 \(duration)。")
                }
                if cancellationArrivedTooLate {
                    jobs[index].logLines.append("取消要求送達時輸出已完成，因此保留完成結果。")
                }

                let completedJob = jobs[index]
                var ancestorDirectoriesToCleanup: [URL] = []
                var ancestorSnapshots: [(id: UUID, previousFailure: JobFailure?, previousCompleted: Bool?)] = []
                if completedJob.resolvedOutputCompleteness == .complete {
                    let activeOtherScope = protectedRecoveryScope(
                        for: jobs.filter { $0.id != id && !$0.stage.isTerminal }
                    )
                    var childID = id
                    var visited = Set<UUID>()
                    var seenCleanupPaths = Set<String>()

                    func scheduleCleanupIfSafe(_ candidate: URL?) {
                        guard let candidate else { return }
                        let normalized = candidate.standardizedFileURL.path
                        let resolved = candidate.standardizedFileURL.resolvingSymlinksInPath().path
                        guard !activeOtherScope.standardizedPaths.contains(normalized),
                              !activeOtherScope.standardizedPaths.contains(resolved),
                              seenCleanupPaths.insert(resolved).inserted
                        else {
                            return
                        }
                        ancestorDirectoriesToCleanup.append(candidate)
                    }

                    scheduleCleanupIfSafe(
                        Self.managedTempRecoveryDirectory(
                            at: completedJob.resumeFromRecoveryDirectory,
                            paths: paths
                        )
                    )

                    while let parent = jobs.firstIndex(where: {
                        $0.cloudContinuationID == childID || $0.continuationJobID == childID
                    }), visited.insert(jobs[parent].id).inserted {
                        let parentID = jobs[parent].id
                        let previousFailure = jobs[parent].failure
                        let previousCompleted = jobs[parent].continuationCompleted
                        ancestorSnapshots.append((parentID, previousFailure, previousCompleted))
                        jobs[parent].continuationCompleted = true

                        scheduleCleanupIfSafe(
                            Self.managedTempRecoveryDirectory(
                                at: previousFailure?.recoveryDirectory,
                                paths: paths
                            )
                        )
                        scheduleCleanupIfSafe(
                            Self.managedTempRecoveryDirectory(
                                at: paths.tempRecovery.appendingPathComponent(
                                    parentID.uuidString,
                                    isDirectory: true
                                ).path,
                                paths: paths
                            )
                        )

                        if let failure = previousFailure,
                           failure.recoveryDirectory != nil || failure.partialTranscriptPath != nil
                        {
                            jobs[parent].failure = JobFailure(
                                stage: failure.stage,
                                userMessage: failure.userMessage,
                                technicalDetails: failure.technicalDetails,
                                recoverable: false,
                                recoveryDirectory: nil,
                                partialTranscriptPath: nil
                            )
                        }
                        childID = parentID
                    }
                }
                performCompletionActions(for: completedJob)
                persistJobs()
                do {
                    try await flushJobPersistence()
                    for directory in ancestorDirectoriesToCleanup {
                        if fileManager.fileExists(atPath: directory.path) {
                            try? fileManager.removeItem(at: directory)
                        }
                    }
                    return true
                } catch {
                    for snapshot in ancestorSnapshots {
                        if let parentIndex = jobs.firstIndex(where: { $0.id == snapshot.id }) {
                            jobs[parentIndex].failure = snapshot.previousFailure
                            jobs[parentIndex].continuationCompleted = snapshot.previousCompleted
                        }
                    }
                    jobPersistenceError = error.localizedDescription
                    return false
                }
            }
        persistJobs()
        do { try await flushJobPersistence(); return true }
        catch { jobPersistenceError = error.localizedDescription; return false }
    }

    func apply(_ update: PipelineUpdate, to jobID: UUID) {
        // Detached deletion may finish after publication or cancellation.
        // No other late pipeline event is allowed to mutate terminal jobs.
        if case let .log(level, message) = update, level == "cleanupWarning" || level == "cleanupFinished" {
            refreshPendingCloudDeletions()
            if level == "cleanupWarning", !message.isEmpty, jobs.contains(where: { $0.id == jobID }) {
                appendLog("警告：" + message, to: jobID)
                persistJobs(urgency: .critical)
            }
            return
        }
        guard let index = jobs.firstIndex(where: { $0.id == jobID }) else {
            return
        }
        guard !jobs[index].stage.isTerminal else {
            return
        }

        switch update {
        case let .serviceRecovery(recovery):
            let transition = jobs[index].serviceRecovery?.state != recovery?.state
            jobs[index].serviceRecovery = recovery?.state == .resolved ? nil : recovery
            persistJobs(urgency: transition ? .critical : .coalescible)
        case let .networkRecovery(recovery):
            let isTransition = jobs[index].networkRecovery?.state != recovery?.state
            jobs[index].networkRecovery = recovery?.state == .resolved ? nil : recovery
            persistJobs(urgency: isTransition ? .critical : .coalescible)
        case let .stage(stage):
            jobs[index].stage = stage
            // Keep progress bar values across stage transitions so the bar
            // does not reset to indeterminate while a long segment runs.
            if !stage.isTerminal { persistJobs(urgency: .coalescible) }
        case let .progress(current, total, unit):
            jobs[index].progressCurrent = current
            jobs[index].progressTotal = total
            jobs[index].progressUnit = unit
        case let .log(level, message):
            guard level != "heartbeat", !message.isEmpty else {
                return
            }
            appendLog(message, to: jobID)
        case let .warning(_, message):
            appendLog("警告：\(message)", to: jobID)
        }
    }

    private func appendCloudResultSummary(
        _ result: PipelineResult,
        to index: Int
    ) {
        let metadata = result.cloudSegmentMetadata
        guard !metadata.isEmpty else {
            return
        }
        let effectiveModels = CloudTranscriptionMetadataAggregator
            .uniqueEffectiveModelIDs(metadata)
        let retries = CloudTranscriptionMetadataAggregator
            .totalRetryCount(metadata)
        let usage = CloudTranscriptionMetadataAggregator.totalUsage(metadata)
        var parts = ["實際模型：\(effectiveModels.joined(separator: ", "))"]
        if retries > 0 {
            parts.append("總重試 \(retries) 次")
        }
        if let total = usage?.totalTokenCount {
            parts.append("總 token \(total)")
        }
        if let thoughts = usage?.thoughtsTokenCount {
            parts.append("thinking token \(thoughts)")
        }
        if let cost = CloudTranscriptionMetadataAggregator.totalEstimatedCostUSD(metadata) {
            parts.append("預估 \(CloudUsageMetadata.formatCostUSD(cost))")
        }
        jobs[index].logLines.append(parts.joined(separator: "；") + "。")
    }

    private func markCancelled(_ id: UUID, error: Error) {
        guard let index = jobs.firstIndex(where: { $0.id == id }) else {
            return
        }
        let recoveryFailure: JobFailure?
        if jobs[index].snapshot.backendType == .localQwen {
            recoveryFailure = Self.localChunkRecoveryFailure(
                jobID: id,
                stage: .cancelled,
                paths: paths,
                fileManager: fileManager,
                technicalDetails: String(reflecting: error),
                preferredRecoveryDirectory: jobs[index].resumeFromRecoveryDirectory
            )
        } else {
            recoveryFailure = Self.cancellationRecoveryFailure(
                jobID: id,
                paths: paths,
                fileManager: fileManager,
                technicalDetails: String(reflecting: error),
                preferredRecoveryDirectory: jobs[index].resumeFromRecoveryDirectory
            )
            let diagnosticsDirectory = recoveryFailure?.recoveryDirectory.map {
                URL(fileURLWithPath: $0, isDirectory: true)
            } ?? paths.tempRecovery.appendingPathComponent(id.uuidString, isDirectory: true)
            if let loadedDiagnostics = CloudJobDiagnostics.load(
                manifestURL: diagnosticsDirectory.appendingPathComponent(
                    RecoveryScanner.segmentManifestFileName
                )
            ) {
                jobs[index].cloudDiagnostics = loadedDiagnostics
            }
        }
        jobs[index].stage = .cancelled
        jobs[index].progressCurrent = nil
        jobs[index].progressTotal = nil
        jobs[index].progressUnit = nil
        jobs[index].completedAt = Date()
        jobs[index].failure = recoveryFailure
        if terminatingForNetwork.remove(id) != nil {
            jobs[index].stage = .interrupted
            jobs[index].networkRecovery?.state = .paused
            jobs[index].networkRecovery?.stopReason = .appRestarted
            jobs[index].serviceRecovery?.state = .paused
            jobs[index].serviceRecovery?.stopReason = .appRestarted
        } else {
            jobs[index].serviceRecovery = nil
            jobs[index].networkRecovery = nil
        }
        if recoveryFailure == nil {
            jobs[index].logLines.append("工作已取消，未保留未完成文字。")
        } else if jobs[index].snapshot.backendType == .localQwen {
            jobs[index].logLines.append(
                "工作已取消；已保留本機 Qwen chunk checkpoint，可稍後續跑。"
            )
        } else {
            jobs[index].logLines.append(
                "工作已取消；已完成的雲端片段已保留為未完成稿，可打開或刪除。"
            )
            runRecoveryScan(presentIfNonEmpty: false)
        }
    }

    static func cancellationRecoveryFailure(
        jobID: UUID,
        paths: ApplicationPaths,
        fileManager: FileManager = .default,
        technicalDetails: String = "CancellationError",
        preferredRecoveryDirectory: String? = nil
    ) -> JobFailure? {
        let ownDirectory = paths.tempRecovery.appendingPathComponent(
            jobID.uuidString,
            isDirectory: true
        )
        let inheritedDirectory = paths.managedTempRecoveryDirectory(at: preferredRecoveryDirectory)
        var seen = Set<String>()
        let candidateDirectories = [ownDirectory, inheritedDirectory]
            .compactMap { $0 }
            .filter {
                seen.insert($0.standardizedFileURL.resolvingSymlinksInPath().path).inserted
            }

        let inheritedResolvedPath = inheritedDirectory?.standardizedFileURL.resolvingSymlinksInPath().path
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601

        for directory in candidateDirectories {
            let metadataURL = directory.appendingPathComponent(
                RecoveryScanner.recoveryJSONFileName
            )
            let manifestURL = directory.appendingPathComponent(
                RecoveryScanner.segmentManifestFileName
            )
            let partialURL = directory.appendingPathComponent(
                RecoveryScanner.partialTranscriptFileName
            )
            guard
                fileManager.fileExists(atPath: metadataURL.path),
                fileManager.fileExists(atPath: manifestURL.path),
                fileManager.fileExists(atPath: partialURL.path),
                (try? TextFileValidator.readNonEmptyUTF8(at: partialURL)) != nil,
                let metadataData = try? Data(contentsOf: metadataURL)
            else {
                continue
            }

            let directoryJobID = UUID(uuidString: directory.lastPathComponent)
            let resolvedDirectoryPath = directory.standardizedFileURL.resolvingSymlinksInPath().path
            guard
                let metadata = try? decoder.decode(
                    RecoveryScanner.RecoveryMetadata.self,
                    from: metadataData
                ),
                metadata.schemaVersion >= 2,
                let directoryJobID,
                metadata.jobID == directoryJobID,
                (directoryJobID == jobID || resolvedDirectoryPath == inheritedResolvedPath),
                metadata.recoveryKind == "cloudCheckpoint"
            else {
                continue
            }

            return JobFailure(
                stage: .cancelled,
                userMessage: "工作已取消；已完成的片段仍保留在這台 Mac 的 Temp-Recovery，可打開未完成稿或刪除。",
                technicalDetails: technicalDetails,
                recoverable: true,
                recoveryDirectory: directory.path,
                partialTranscriptPath: partialURL.path
            )
        }

        return nil
    }

    static func managedTempRecoveryDirectory(
        at path: String?,
        paths: ApplicationPaths
    ) -> URL? {
        paths.managedTempRecoveryDirectory(at: path)
    }

    static func localChunkRecoveryFailure(
        jobID: UUID,
        stage: TranscriptionStage,
        paths: ApplicationPaths,
        fileManager: FileManager = .default,
        technicalDetails: String,
        preferredRecoveryDirectory: String? = nil
    ) -> JobFailure? {
        let candidateDirectories: [URL] = [
            managedTempRecoveryDirectory(at: preferredRecoveryDirectory, paths: paths),
            paths.tempRecovery.appendingPathComponent(
                jobID.uuidString,
                isDirectory: true
            )
        ].compactMap { $0 }
        guard let directory = candidateDirectories.first(where: {
            LocalChunkCheckpoint.containsUsableCheckpoint(
                in: $0,
                fileManager: fileManager
            )
        }) else {
            return nil
        }
        return JobFailure(
            stage: stage,
            userMessage: "Qwen 工作已停止；已保留通過基本檢查的 chunk checkpoint，可從已完成 chunk 續跑。",
            technicalDetails: technicalDetails,
            recoverable: true,
            recoveryDirectory: directory.path,
            partialTranscriptPath: nil
        )
    }

    private func markFailed(_ id: UUID, error: Error) {
        guard let index = jobs.firstIndex(where: { $0.id == id }) else {
            return
        }

        let pipelineError = error as? PipelineExecutionError
        jobs[index].cloudDiagnostics = pipelineError?.cloudDiagnostics ?? jobs[index].cloudDiagnostics
        let stage = pipelineError?.stage ?? jobs[index].stage
        let recoveryDirectory: String?
        if jobs[index].snapshot.backendType == .localQwen {
            if let explicitRecoveryPath = pipelineError?.recoveryDirectory?.path {
                recoveryDirectory = explicitRecoveryPath
            } else {
                recoveryDirectory = Self.localChunkRecoveryFailure(
                    jobID: id,
                    stage: stage,
                    paths: paths,
                    fileManager: fileManager,
                    technicalDetails: "",
                    preferredRecoveryDirectory: jobs[index].resumeFromRecoveryDirectory
                )?.recoveryDirectory
            }
        } else {
            recoveryDirectory = paths.resolveCloudRecoveryDirectory(
                jobID: id,
                explicitRecoveryPath: pipelineError?.recoveryDirectory?.path,
                inheritedRecoveryPath: jobs[index].resumeFromRecoveryDirectory,
                fileManager: fileManager
            )?.path
        }
        let partialTranscriptPath = recoveryDirectory.flatMap { path in
            let partialURL = URL(fileURLWithPath: path)
                .appendingPathComponent("partial-transcript.txt")
            return fileManager.fileExists(atPath: partialURL.path)
                ? partialURL.path
                : nil
        }

        jobs[index].networkRecovery = pipelineError?.networkRecovery
        jobs[index].serviceRecovery = pipelineError?.serviceRecovery
        jobs[index].stage = pipelineError?.networkRecovery == nil && pipelineError?.serviceRecovery == nil ? .failed : .interrupted
        jobs[index].progressCurrent = nil
        jobs[index].progressTotal = nil
        jobs[index].progressUnit = nil
        jobs[index].completedAt = Date()
        jobs[index].failure = JobFailure(
            stage: stage,
            userMessage: pipelineError?.serviceRecovery?.message ?? pipelineError?.networkRecovery?.message ?? error.localizedDescription,
            technicalDetails: pipelineError?.failureDiagnostic?.debugSummary ?? String(reflecting: error),
            recoverable: true,
            recoveryDirectory: recoveryDirectory,
            partialTranscriptPath: partialTranscriptPath,
            cloudDiagnostic: pipelineError?.failureDiagnostic
        )
        jobs[index].logLines.append("失敗：\(error.localizedDescription)")
    }

    private func appendLog(_ line: String, to id: UUID) {
        guard let index = jobs.firstIndex(where: { $0.id == id }) else {
            return
        }
        jobs[index].logLines.append(line)
        if jobs[index].logLines.count > 400 {
            jobs[index].logLines.removeFirst(jobs[index].logLines.count - 400)
        }
    }

    private func isGlossaryUnsupported(_ error: Error) -> Bool {
        if case ASRBackendError.glossaryPromptUnsupported = error {
            return true
        }
        if let pipeline = error as? PipelineExecutionError,
           case ASRBackendError.glossaryPromptUnsupported = pipeline.underlying {
            return true
        }
        return false
    }

    // MARK: - Helpers

    private func buildPrompt() throws -> PromptBuildResult {
        try PromptBuilder.build(
            commonTerms: glossaryCollection.commonTerms,
            glossaryTerms: selectedGlossary?.terms ?? [],
            temporaryTerms: TermParser.parse(settings.lastTemporaryTerms)
        )
    }

    private var selectedModelRevision: String? {
        ASRModelDescriptor.revision(forModelID: settings.selectedModelID)
    }

    private func performModelDownload(modelID: String, revision: String?) async {
        modelDownloadProgressLine = ""
        let appPaths = paths
        let modelsDirectory = paths.models

        let precheckResult: Result<(alreadyCached: Bool, inDefaultCache: Bool), Error> =
            await Task.detached(priority: .utility) {
                let fm = FileManager()
                do {
                    try appPaths.createDirectories(fileManager: fm)
                    let alreadyCached = ModelCache.isDownloaded(
                        modelID: modelID,
                        revision: revision,
                        modelsDirectory: modelsDirectory,
                        fileManager: fm
                    )
                    if alreadyCached {
                        return .success((true, false))
                    }
                    let inDefaultCache = ModelCache.isDownloadedInDefaultCache(
                        modelID: modelID,
                        revision: revision,
                        fileManager: fm
                    )
                    return .success((false, inDefaultCache))
                } catch {
                    return .failure(error)
                }
            }.value

        guard !Task.isCancelled else {
            modelDownloadPhase = .idle
            modelDownloadProgressLine = "已取消下載。"
            return
        }

        let inDefaultCache: Bool
        switch precheckResult {
        case let .failure(error):
            modelDownloadPhase = .failed("無法建立模型資料夾：\(error.localizedDescription)")
            return
        case let .success(status):
            if status.alreadyCached {
                if settings.selectedModelID == modelID {
                    isSelectedModelCached = true
                }
                modelDownloadPhase = .succeeded("App 模型目錄已有此模型。")
                modelDownloadProgressLine = ""
                refreshSelectedModelCacheStatus()
                return
            }
            inDefaultCache = status.inDefaultCache
        }

        if inDefaultCache {
            modelDownloadPhase = .importingLocal
            modelDownloadProgressLine = "正在從 ~/.cache/huggingface 匯入…"
            let importOutcome: Result<Bool, Error> = await Task.detached(priority: .utility) {
                let fm = FileManager()
                do {
                    try Self.copyModelFromDefaultHFCache(
                        modelID: modelID,
                        revision: revision,
                        modelsDirectory: modelsDirectory,
                        fileManager: fm
                    )
                    let imported = ModelCache.isDownloaded(
                        modelID: modelID,
                        revision: revision,
                        modelsDirectory: modelsDirectory,
                        fileManager: fm
                    )
                    return .success(imported)
                } catch {
                    return .failure(error)
                }
            }.value

            guard !Task.isCancelled else {
                modelDownloadPhase = .idle
                modelDownloadProgressLine = "已取消下載。"
                refreshSelectedModelCacheStatus()
                return
            }

            switch importOutcome {
            case let .success(imported) where imported:
                if settings.selectedModelID == modelID {
                    isSelectedModelCached = true
                }
                modelDownloadPhase = .succeeded("已從本機 Hugging Face cache 匯入。")
                modelDownloadProgressLine = ""
                refreshSelectedModelCacheStatus()
                return
            case .success:
                modelDownloadProgressLine = "本機快取未含完整模型 snapshot，改從網路下載…"
            case let .failure(error):
                modelDownloadProgressLine =
                    "本機匯入失敗，改從網路下載：\(error.localizedDescription)"
            }
        }

        modelDownloadPhase = .downloading
        if modelDownloadProgressLine.isEmpty {
            modelDownloadProgressLine = "正在下載 \(modelID)…"
        }

        let pythonURL: URL
        do {
            pythonURL = try RuntimeEnvironment.resolveComponent(
                .python,
                paths: paths,
                settings: settings,
                bundledHelperURL: bundledHelperURL,
                bundledFFmpegURL: bundledFFmpegURL,
                bundledFFprobeURL: bundledFFprobeURL,
                includeSystemAudioTools: includeSystemAudioTools,
                fileManager: fileManager
            )
        } catch let error as RuntimeEnvironmentError {
            if case .missingComponents = error {
                let candidatePython = runtimeCandidate().python
                modelDownloadPhase = .failed(
                    "找不到 Python（\(candidatePython.path)）。請開啟 Developer Mode 並準備 mlx-audio-env。"
                )
            } else {
                modelDownloadPhase = .failed(error.localizedDescription)
            }
            return
        } catch {
            modelDownloadPhase = .failed(error.localizedDescription)
            return
        }

        let script = """
        import sys
        from huggingface_hub import snapshot_download

        repo_id = sys.argv[1]
        revision = sys.argv[2] if len(sys.argv) > 2 and sys.argv[2] else None
        kwargs = {"repo_id": repo_id}
        if revision:
            kwargs["revision"] = revision
        path = snapshot_download(**kwargs)
        print(path)
        """

        let environment = modelDownloadEnvironment(
            modelsDirectory: modelsDirectory,
            pythonURL: pythonURL
        )
        var arguments = ["-u", "-c", script, modelID]
        if let revision, !revision.isEmpty {
            arguments.append(revision)
        } else {
            arguments.append("")
        }

        do {
            _ = try await modelDownloadRunner.run(
                executableURL: pythonURL,
                arguments: arguments,
                environment: environment,
                requireSuccess: true,
                timeout: Self.modelDownloadHardTimeout,
                inactivityTimeout: Self.modelDownloadInactivityTimeout,
                stdoutLineHandler: { [weak self] line in
                    Task { @MainActor in
                        self?.modelDownloadProgressLine = line
                    }
                },
                stderrLineHandler: { [weak self] line in
                    Task { @MainActor in
                        let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
                        guard !trimmed.isEmpty else {
                            return
                        }
                        self?.modelDownloadProgressLine = trimmed
                    }
                }
            )
            let isDownloadedNow = await Task.detached(priority: .utility) {
                ModelCache.isDownloaded(
                    modelID: modelID,
                    revision: revision,
                    modelsDirectory: modelsDirectory,
                    fileManager: FileManager()
                )
            }.value
            if isDownloadedNow {
                if settings.selectedModelID == modelID {
                    isSelectedModelCached = true
                }
                modelDownloadPhase = .succeeded("模型已下載到 App 模型目錄。")
            } else {
                modelDownloadPhase = .failed(
                    "下載程序結束，但 App 模型目錄仍找不到完整 snapshot。請再試一次。"
                )
            }
        } catch is CancellationError {
            modelDownloadPhase = .idle
            modelDownloadProgressLine = "已取消下載。"
        } catch {
            if Task.isCancelled {
                modelDownloadPhase = .idle
                modelDownloadProgressLine = "已取消下載。"
            } else {
                modelDownloadPhase = .failed(error.localizedDescription)
            }
        }
        refreshSelectedModelCacheStatus()
    }

    internal nonisolated static func copyModelFromDefaultHFCache(
        modelID: String,
        revision: String? = nil,
        defaultHubRoot: URL? = nil,
        modelsDirectory: URL,
        fileManager: FileManager
    ) throws {
        let hubSourceRoot = defaultHubRoot ?? ModelCache.defaultHuggingFaceHub(fileManager: fileManager)
        let source = ModelCache.repositoryDirectory(
            modelID: modelID,
            hubRoot: hubSourceRoot
        )
        let destinationRoot = ModelCache.hubRoot(modelsDirectory: modelsDirectory)
        let destination = ModelCache.repositoryDirectory(
            modelID: modelID,
            hubRoot: destinationRoot
        )

        guard fileManager.fileExists(atPath: source.path) else {
            throw CocoaError(.fileNoSuchFile)
        }

        try fileManager.createDirectory(
            at: destinationRoot,
            withIntermediateDirectories: true
        )
        let stagingModelsDirectory = modelsDirectory.appendingPathComponent(
            ".import-\(UUID().uuidString)",
            isDirectory: true
        )
        defer {
            try? fileManager.removeItem(at: stagingModelsDirectory)
        }
        let stagingHubRoot = ModelCache.hubRoot(modelsDirectory: stagingModelsDirectory)
        try fileManager.createDirectory(
            at: stagingHubRoot,
            withIntermediateDirectories: true
        )
        let stagedRepository = ModelCache.repositoryDirectory(
            modelID: modelID,
            hubRoot: stagingHubRoot
        )
        try fileManager.copyItem(at: source, to: stagedRepository)

        guard ModelCache.isDownloaded(
            modelID: modelID,
            revision: revision,
            modelsDirectory: stagingModelsDirectory,
            fileManager: fileManager
        ) else {
            return
        }

        if fileManager.fileExists(atPath: destination.path) {
            _ = try fileManager.replaceItemAt(destination, withItemAt: stagedRepository)
        } else {
            try fileManager.moveItem(at: stagedRepository, to: destination)
        }
    }

    internal func modelDownloadEnvironment(
        modelsDirectory: URL,
        inheritedEnvironment: [String: String] = ProcessInfo.processInfo.environment,
        fileManager: FileManager? = nil,
        pythonURL: URL? = nil
    ) -> [String: String] {
        var environment: [String: String] = [:]
        for key in [
            "HOME",
            "TMPDIR",
            "LANG",
            "LC_ALL",
            "TZ",
            "SSL_CERT_FILE",
            "SSL_CERT_DIR"
        ] {
            if let value = inheritedEnvironment[key], !value.isEmpty {
                environment[key] = value
            }
        }
        ModelCache.applyHuggingFaceTokenEnvironment(
            &environment,
            inherited: inheritedEnvironment,
            fileManager: fileManager ?? self.fileManager
        )
        let resolvedPython = pythonURL ?? runtimeCandidate().python
        let pathParts = [
            resolvedPython.deletingLastPathComponent().path,
            "/usr/bin",
            "/bin",
            "/usr/sbin",
            "/sbin"
        ]
        environment["PATH"] = pathParts.joined(separator: ":")
        environment["HF_HOME"] = modelsDirectory.path
        environment["HF_HUB_CACHE"] = ModelCache.hubRoot(modelsDirectory: modelsDirectory).path
        environment["PYTHONUNBUFFERED"] = "1"
        environment["PYTHONNOUSERSITE"] = "1"
        environment["PYTHONUTF8"] = "1"
        environment["HF_HUB_DISABLE_TELEMETRY"] = "1"
        environment["HF_HUB_DISABLE_PROGRESS_BARS"] = "0"
        return environment
    }

    private func chooseDirectory(title: String, initialPath: String?) -> URL? {
        let panel = NSOpenPanel()
        panel.title = title
        panel.prompt = "選擇"
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = true
        panel.allowsMultipleSelection = false
        if let initialPath, !initialPath.isEmpty {
            panel.directoryURL = URL(fileURLWithPath: initialPath, isDirectory: true)
        }
        return panel.runModal() == .OK ? panel.url : nil
    }

    private func normalizedPath(_ url: URL) -> String {
        url.standardizedFileURL.resolvingSymlinksInPath().path
    }

    private func uniqueGlossaryName(_ requestedName: String) -> String {
        let base = requestedName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            ? "新詞庫"
            : requestedName.trimmingCharacters(in: .whitespacesAndNewlines)
        let existing = Set(glossaryCollection.glossaries.map(\.name))
        guard existing.contains(base) else {
            return base
        }

        var index = 2
        while existing.contains("\(base) \(index)") {
            index += 1
        }
        return "\(base) \(index)"
    }

    private var bundledFFmpegURL: URL? {
        bundledAuxiliaryExecutable(named: "ffmpeg")
    }

    private var bundledFFprobeURL: URL? {
        bundledAuxiliaryExecutable(named: "ffprobe")
    }

    private func bundledAuxiliaryExecutable(named name: String) -> URL? {
        let candidates: [URL] = [
            Bundle.main.url(forAuxiliaryExecutable: name),
            Bundle.main.bundleURL
                .appendingPathComponent("Contents/Helpers/\(name)", isDirectory: false),
            URL(fileURLWithPath: CommandLine.arguments[0])
                .deletingLastPathComponent()
                .appendingPathComponent("Helpers/\(name)")
        ].compactMap { $0 }

        return candidates.first(where: { fileManager.isExecutableFile(atPath: $0.path) })
    }

    private var bundledHelperURL: URL? {
        let helperName = CPUArchitecture.current == .x86_64
            ? "qwen_asr_transformers_runner"
            : "qwen_asr_mlx_runner"
        let resourceBundleName = "record-to-text_RecordToTextApp"
        let candidates = [
            Bundle.main.resourceURL?
                .appendingPathComponent("\(resourceBundleName).bundle"),
            Bundle.main.bundleURL
                .appendingPathComponent("\(resourceBundleName).bundle"),
            URL(fileURLWithPath: CommandLine.arguments[0])
                .deletingLastPathComponent()
                .appendingPathComponent("\(resourceBundleName).bundle")
        ].compactMap { $0 }

        for candidate in candidates {
            if let bundle = Bundle(url: candidate),
               let helper = bundle.url(forResource: helperName, withExtension: "py") {
                return helper
            }
        }
        return nil
    }

    private func runtimeCandidate() -> ResolvedRuntime {
        RuntimeEnvironment.candidate(
            paths: paths,
            settings: settings,
            bundledHelperURL: bundledHelperURL,
            bundledFFmpegURL: bundledFFmpegURL,
            bundledFFprobeURL: bundledFFprobeURL,
            includeSystemAudioTools: includeSystemAudioTools,
            fileManager: fileManager
        )
    }

    /// Resolves a queued job against the settings captured when it was added,
    /// so changing the UI cannot switch its backend or runtime underneath it.
    private func runtimeSettings(for snapshot: JobSnapshot) -> AppSettings {
        settings.applyingRuntimeConfiguration(from: snapshot)
    }

    private func refreshEnvironment(for snapshot: JobSnapshot) {
        let resolved = runtimeSettings(for: snapshot)
        let candidate = RuntimeEnvironment.candidate(
            paths: paths,
            settings: resolved,
            bundledHelperURL: bundledHelperURL,
            bundledFFmpegURL: bundledFFmpegURL,
            bundledFFprobeURL: bundledFFprobeURL,
            fileManager: fileManager
        )
        environmentReport = RuntimeEnvironment.inspect(
            candidate,
            backendType: snapshot.backendType,
            customGCloudPath: resolved.customGCloudPath
        )
    }

    private static func normalizedAPIKey(_ value: String?) -> String? {
        guard let trimmed = value?.trimmingCharacters(in: .whitespacesAndNewlines),
              !trimmed.isEmpty
        else {
            return nil
        }
        return trimmed
    }

    private func performCompletionActions(for job: TranscriptionJob) {
        if settings.showNotificationWhenCompleted {
            let content = UNMutableNotificationContent()
            content.title = "轉錄\(job.resolvedOutputCompleteness.completionLabel)"
            content.body = job.resolvedOutputCompleteness == .hasGaps
                ? "\(job.displayName) 已產生文字檔，但含缺口，請查看工作紀錄。"
                : "\(job.displayName) 已產生台灣繁體文字檔。"
            content.sound = .default
            let request = UNNotificationRequest(
                identifier: job.id.uuidString,
                content: content,
                trigger: nil
            )
            UNUserNotificationCenter.current().add(request)
        }

        if settings.revealInFinderWhenCompleted {
            revealOutput(for: job)
        }
        if settings.openTextWhenCompleted {
            openOutput(for: job)
        }
    }

    func handleNotificationActivation(jobIDString: String) {
        guard let jobID = UUID(uuidString: jobIDString) else { return }
        if let job = jobs.first(where: { $0.id == jobID }),
           let outputPath = job.outputPath,
           fileManager.fileExists(atPath: outputPath)
        {
            openOutput(for: job)
            return
        }
        if let summary = recentJobs.first(where: { $0.id == jobID }),
           let outputPath = summary.outputPath,
           fileManager.fileExists(atPath: outputPath)
        {
            openOutput(for: summary)
        }
    }

    private func requestNotificationAuthorization() {
        UNUserNotificationCenter.current().requestAuthorization(
            options: [.alert, .sound]
        ) { [weak self] granted, error in
            guard !granted || error != nil else {
                return
            }
            Task { @MainActor in
                self?.alert = UserFacingAlert(
                    title: "通知尚未開啟",
                    message: error?.localizedDescription
                        ?? "可稍後到「系統設定・通知」允許 record-to-text 顯示完成通知。"
                )
            }
        }
    }

    @discardableResult
    private func persistSettings() -> Bool {
        guard !settingsPersistenceLoadBlocked else {
            return false
        }
        if legacySettingsCredentialMigrationPending,
           !ensureLegacyCredentialStoreIsSynchronized()
        {
            return false
        }
        do {
            try saveSettingsValue(settings)
            legacySettingsCredentialMigrationPending = false
            clearLegacyCredentialSynchronizationIfFinished()
            return true
        } catch {
            alert = UserFacingAlert(
                title: "無法儲存設定",
                message: error.localizedDescription
            )
            return false
        }
    }

    private func persistGlossaries() {
        guard !glossaryPersistenceLoadBlocked else {
            return
        }
        do {
            try glossaryRepository.save(glossaryCollection)
        } catch {
            alert = UserFacingAlert(
                title: "無法儲存詞庫",
                message: error.localizedDescription
            )
        }
    }

    @discardableResult
    func persistJobs(urgency: JobPersistenceCoordinator.Urgency = .critical) -> Bool {
        guard !jobPersistenceLoadBlocked else {
            jobPersistenceDeferred = true
            return false
        }
        if legacyLedgerCredentialMigrationPending,
           !ensureLegacyCredentialStoreIsSynchronized() {
            jobPersistenceDeferred = true
            return false
        }
        jobPersistenceDeferred = false
        // Force lazy initialization before advancing the first revision.
        let coordinator = jobPersistence
        persistenceRevision += 1
        if syncedRecentJobsState?.jobsRevision != jobsMutationRevision
            || syncedRecentJobsState?.recentRevision != recentJobsMutationRevision
        {
            var terminal: [RecentJobSummary] = []
            terminal.reserveCapacity(jobs.count)
            var terminalIDs = Set<UUID>(minimumCapacity: jobs.count)
            for job in jobs where job.stage.isTerminal {
                terminal.append(RecentJobSummary(job: job))
                terminalIDs.insert(job.id)
            }
            let updatedRecent = recentJobs.filter { !terminalIDs.contains($0.id) } + terminal
            if recentJobs != updatedRecent {
                recentJobs = updatedRecent
            }
            syncedRecentJobsState = (jobsMutationRevision, recentJobsMutationRevision)
        }
        var snapshot = PersistenceSnapshot(revision: persistenceRevision, jobs: jobs,
            recentJobs: recentJobs, recentHistoryLimit: max(settings.recentJobLimit, 0))
        snapshot.pendingCleanup = pendingCleanup
        let migrating = legacyLedgerCredentialMigrationPending
        let effectiveUrgency: JobPersistenceCoordinator.Urgency = pendingPersistenceSubmission?.1 == .critical ? .critical : urgency
        pendingPersistenceSubmission = (snapshot, effectiveUrgency)
        if persistenceSubmission == nil {
            persistenceSubmission = Task { [weak self] in
                guard let self else { return }
                while let (next, nextUrgency) = self.pendingPersistenceSubmission {
                    self.pendingPersistenceSubmission = nil
                    await coordinator.submit(next, urgency: nextUrgency)
                    if self.legacyLedgerCredentialMigrationPending {
                        do {
                            try await coordinator.flush(throughRevision: next.revision)
                            self.legacyLedgerCredentialMigrationPending = false
                            self.clearLegacyCredentialSynchronizationIfFinished()
                        } catch { self.jobPersistenceError = error.localizedDescription }
                    }
                }
                self.persistenceSubmission = nil
                self.refreshQueueSleep()
            }
        }
        refreshQueueSleep()
        return !migrating
    }

    private func finishLegacyLedgerMigration() async -> Bool {
        guard legacyLedgerCredentialMigrationPending else { return true }
        guard ensureLegacyCredentialStoreIsSynchronized() else { return false }
        persistJobs()
        do { try await flushJobPersistence() } catch { return false }
        return !legacyLedgerCredentialMigrationPending
    }

    func flushJobPersistence(timeout: Duration = .seconds(5)) async throws {
        if jobPersistenceLoadBlocked {
            let error = JobPersistenceError.unreadableJournal(jobPersistenceLoadFailure ?? "")
            jobPersistenceError = error.localizedDescription
            throw error
        }
        if jobPersistenceDeferred {
            let error = isGoogleAIStudioCredentialLoading
                ? JobPersistenceError.credentialLoading : .credentialMigration
            jobPersistenceError = error.localizedDescription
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
            let failure: Error
            if let detail = status.error {
                failure = JobPersistenceError.writeFailed(detail)
            } else if error is CloudSegmentDeadlineExceeded {
                failure = JobPersistenceError.timedOut
            } else {
                failure = error
            }
            jobPersistenceError = failure.localizedDescription
            throw failure
        }
        applyPersistenceStatus(await coordinator.status)
    }

    private func applyPersistenceStatus(_ status: JobPersistenceCoordinator.Status) {
        guard status.lastDurableRevision >= durablePersistenceRevision else { return }
        durablePersistenceRevision = status.lastDurableRevision
        jobPersistenceError = status.error
        refreshQueueSleep()
    }

    func saveLatestJobsForTermination(timeout: Duration = .seconds(5)) async throws {
        let budget = CloudSegmentBudget(limit: timeout)
        if legacyLedgerCredentialMigrationPending, isGoogleAIStudioCredentialLoading {
            let loading = credentialLoadingTask
            do {
                try await budget.withDeadline(stage: "credential-loading") {
                    await loading?.value
                }
            } catch {
                let failure: Error = error is CloudSegmentDeadlineExceeded
                    ? JobPersistenceError.credentialLoading : error
                jobPersistenceError = failure.localizedDescription
                throw failure
            }
        }
        persistJobs()
        try await flushJobPersistence(timeout: budget.remaining())
    }

    func retryJobPersistence() async {
        persistJobs()
        do { try await flushJobPersistence(); jobPersistenceError = nil }
        catch { jobPersistenceError = error.localizedDescription }
    }

    private func ensureLegacyCredentialStoreIsSynchronizedAsync(
        credential explicitCredential: String? = nil
    ) async -> Bool {
        guard !isGoogleAIStudioCredentialLoading else { return false }
        if credentialStoreSynchronizedForLegacyMigration {
            return true
        }
        let credential = explicitCredential ?? Self.normalizedAPIKey(
            settings.googleAIStudioAPIKey
        )
        let outcome = await performCredentialIO { store in
            try store.saveAPIKey(credential)
        }
        switch outcome {
        case .success:
            credentialStoreSynchronizedForLegacyMigration = true
            googleAIStudioCredentialStorageState = credential == nil
                ? .absent
                : .stored
            return true
        case let .failure(error):
            alert = UserFacingAlert(
                title: "舊版 API Key 尚未遷移",
                message: "Keychain 仍無法儲存 API Key，因此 App 沒有改寫含舊版憑證的 JSON，以避免遺失：\(error.localizedDescription)"
            )
            return false
        }
    }

    /// Before redacting the only legacy JSON copy, require a confirmed
    /// Keychain backup. If Keychain is unavailable, the old file remains
    /// byte-for-byte untouched so the next launch can retry without losing the
    /// credential.
    private func ensureLegacyCredentialStoreIsSynchronized(
        credential explicitCredential: String? = nil
    ) -> Bool {
        guard !isGoogleAIStudioCredentialLoading else { return false }
        if credentialStoreSynchronizedForLegacyMigration {
            return true
        }
        do {
            let credential = explicitCredential ?? Self.normalizedAPIKey(
                settings.googleAIStudioAPIKey
            )
            let store = credentialStore
            try credentialIOQueue.sync {
                try store.saveAPIKey(credential)
            }
            credentialStoreSynchronizedForLegacyMigration = true
            googleAIStudioCredentialStorageState = credential == nil
                ? .absent
                : .stored
            return true
        } catch {
            alert = UserFacingAlert(
                title: "舊版 API Key 尚未遷移",
                message: "Keychain 仍無法儲存 API Key，因此 App 沒有改寫含舊版憑證的 JSON，以避免遺失：\(error.localizedDescription)"
            )
            return false
        }
    }

    private func clearLegacyCredentialSynchronizationIfFinished() {
        if !legacySettingsCredentialMigrationPending,
           !legacyLedgerCredentialMigrationPending
        {
            credentialStoreSynchronizedForLegacyMigration = false
        }
    }

    private func pruneHistoryIfNeeded() {
        let limit = max(settings.recentJobLimit, 0)
        jobs = JobRetentionPolicy.inMemoryJobs(
            jobs,
            terminalHistoryLimit: limit
        )
        recentJobs = JobRetentionPolicy.recentSummaries(
            recentJobs,
            limit: limit
        )
    }

    private static let durationFormatter: DateComponentsFormatter = {
        let formatter = DateComponentsFormatter()
        formatter.allowedUnits = [.hour, .minute, .second]
        formatter.unitsStyle = .abbreviated
        return formatter
    }()
}

#if DEBUG
extension AppViewModel {
    /// Snapshot/test seam only: installs in-memory jobs without persisting,
    /// scheduling the queue, or starting an engine.
    func installSnapshotFixture(jobs fixtureJobs: [TranscriptionJob], activeJobID fixtureActiveID: UUID?,
                                recentJobs fixtureRecentJobs: [RecentJobSummary]? = nil) {
        jobs = fixtureJobs
        activeJobID = fixtureActiveID
        if let fixtureRecentJobs { recentJobs = fixtureRecentJobs }
    }
}
#endif
