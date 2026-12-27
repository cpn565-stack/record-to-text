import AppKit
import Foundation
import RecordToTextCore
import SwiftUI

struct UserFacingAlert: Identifiable {
    let id = UUID()
    let title: String
    let message: String
}

@MainActor
final class AppViewModel: ObservableObject {
    typealias KeyAction = OpenAIKeyAction
    typealias PartialPreview = RecoveryCleanupController.PartialPreview
    enum RouteChoice { case future, apply, cancel }

    static let modelDownloadHardTimeout = LocalModelController.modelDownloadHardTimeout
    static let modelDownloadInactivityTimeout = LocalModelController.modelDownloadInactivityTimeout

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
        didSet { recentJobsMutationRevision &+= 1 }
    }
    @Published var cloudRecordingContextDraft = ""
    @Published var alert: UserFacingAlert?
    @Published var isPromptPreviewPresented = false
    @Published var isGlossaryManagerPresented = false
    @Published var isEnvironmentPresented = false
    @Published var isOnboardingPresented: Bool
    @Published var isDuplicateConfirmationPresented = false { didSet { refreshQueueSleep() } }
    @Published var reader: ReaderSession?
    @Published var returningToRow: UUID?
    @Published private(set) var jobPersistenceError: String? { didSet { refreshQueueSleep() } }

    @Published var pendingCloudDeletions: [CloudCleanupLedger.Entry] = []
    var pendingCloudDeletionCount: Int { pendingCloudDeletions.count }
    @Published var isRetryingCloudDeletions = false
    let queueScheduler: QueueSchedulerController
    let credentialProbe: CredentialProbeController
    let openAIBatch: OpenAIBatchController
    let recoveryCleanup: RecoveryCleanupController
    let localModel: LocalModelController
    let queueSleep: QueueCompletionSleepCoordinator

    var routeDecision: (([UUID]) -> RouteChoice)?
    private(set) var isTerminating = false
    private(set) var terminationGeneration: UInt64 = 0
    private(set) var explicitCloudSelectionChangedSinceStartup = false

    private var jobsMutationRevision: UInt64 = 0
    private var recentJobsMutationRevision: UInt64 = 0
    private var pendingDuplicateIntake: JobRetentionPolicy.IntakeContext?
    private var pendingDuplicateURLs: [URL] = []
    private var approvedRoutes = Set<UUID>()
    private var readToken = UUID()
    private var fileOperations = 0 { didSet { refreshQueueSleep() } }

    let paths: ApplicationPaths
    let systemTempRoot: URL?
    private let fileManager: FileManager
    private let outputDirectoryChooser: (() -> URL?)?
    private let persistence: AppPersistenceDriver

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
        self.fileManager = fileManager
        self.outputDirectoryChooser = outputDirectoryChooser
        self.queueSleep = queueSleep ?? QueueCompletionSleepCoordinator()
        let settingsRepo = JSONRepository<AppSettings>(url: paths.settings)
        let glossaryRepo = JSONRepository<GlossaryCollection>(url: paths.glossaries)

        self.queueScheduler = QueueSchedulerController(paths: paths, fileManager: fileManager)
        self.credentialProbe = CredentialProbeController(credentialStore: credentialStore, openAIStore: openAIStore)
        self.openAIBatch = OpenAIBatchController(paths: paths)
        self.recoveryCleanup = RecoveryCleanupController(paths: paths, systemTempRoot: systemTempRoot, fileManager: fileManager)
        self.localModel = LocalModelController(
            paths: paths, fileManager: fileManager, modelDownloadRunner: modelDownloadRunner,
            includeSystemAudioTools: includeSystemAudioTools, engineFactory: engineFactory,
            idleEngineReleaseDelay: idleEngineReleaseDelay
        )
        self.persistence = AppPersistenceDriver(
            paths: paths,
            glossaryRepository: glossaryRepo,
            saveSettingsValue: settingsSaveOverride ?? { try settingsRepo.save($0) },
            jobLedgerSaveOverride: jobLedgerSaveOverride
        )

        let startup = StartupInventory.loadPersistedState(
            paths: paths, systemTempRoot: systemTempRoot, fileManager: fileManager,
            settingsRepository: settingsRepo, glossaryRepository: glossaryRepo
        )
        self.persistence.configureStartup(startup)
        self.jobPersistenceError = startup.jobError
        self.settings = startup.settings
        self.glossaryCollection = startup.glossaries
        self.jobs = startup.jobs
        self.recentJobs = startup.recentJobs
        self.isOnboardingPresented = !startup.settings.hasCompletedOnboarding

        self.queueScheduler.host = self
        self.credentialProbe.host = self
        self.openAIBatch.host = self
        self.recoveryCleanup.host = self
        self.localModel.host = self
        self.persistence.host = self
        self.recoveryCleanup.setInitialPendingCleanup(startup.pendingCleanup)
        self.credentialProbe.configureStartupState(
            hasLegacySettings: startup.legacySettingsAPIKey != nil,
            hasLegacyLedger: startup.legacyLedgerAPIKey != nil,
            initialAPIKey: startup.settings.googleAIStudioAPIKey
        )
        refreshDockBadge()

        if !startup.messages.isEmpty { showAlert("部分資料未能載入", startup.messages.joined(separator: "\n\n")) }
        if startup.needsPersist { persistJobs() }
        credentialProbe.startInitialLoading(legacyAPIKey: startup.legacySettingsAPIKey ?? startup.legacyLedgerAPIKey)
        Task { [weak self] in
            self?.localModel.refreshSelectedModelCacheStatus()
            self?.recoveryCleanup.runRecoveryScan(presentIfNonEmpty: true)
            await self?.waitForCredentialLoading()
            await self?.retryPendingCloudDeletions()
        }
    }

    // MARK: - Internal controller coordination hooks

    var persistenceRevision: UInt64 { persistence.persistenceRevision }
    var jobPersistenceLoadBlocked: Bool { persistence.jobPersistenceLoadBlocked }
    var currentRecentJobsMutationRevision: UInt64 { recentJobsMutationRevision }
    func showAlert(_ title: String, _ message: String) { alert = UserFacingAlert(title: title, message: message) }
    func setJobPersistenceError(_ message: String?) { jobPersistenceError = message }
    func updateGoogleAIStudioAPIKeyInMemory(_ key: String?) { settings.googleAIStudioAPIKey = key }
    func restoreSettingsSnapshot(_ snapshot: AppSettings) { settings = snapshot }
    func replaceRecentJobs(_ updated: [RecentJobSummary]) { recentJobs = updated }
    @discardableResult func mutateJobs<T>(_ body: (inout [TranscriptionJob]) -> T) -> T { body(&jobs) }
    func mutateRecentJobs(_ body: (inout [RecentJobSummary]) -> Void) { body(&recentJobs) }
    func replaceJobsAndRecent(jobs newJobs: [TranscriptionJob], recentJobs newRecent: [RecentJobSummary]) {
        jobs = newJobs
        recentJobs = newRecent
    }

    // MARK: - Thin forwarders preserving existing API & XCTest suite

    var selectedQuickTranscriptionChoice: QuickTranscriptionChoice? { QuickTranscriptionChoice.allCases.first { $0.matches(settings) } }
    var selectedGlossary: GlossaryPreset? { settings.lastSelectedGlossaryID.flatMap { id in glossaryCollection.glossaries.first(where: { $0.id == id }) } }
    func promptPreview(for snapshot: JobSnapshot) -> String { JobModelDisplayHelper.promptPreview(for: snapshot) }

    var isModelCacheStatusRefreshing: Bool { localModel.isModelCacheStatusRefreshing }
    var modelDownloadPhase: ModelDownloadPhase { localModel.modelDownloadPhase }
    func downloadSelectedModel() { localModel.downloadSelectedModel() }
    func refreshEnvironment() { localModel.refreshEnvironment() }
    internal func modelDownloadEnvironment(
        modelsDirectory: URL, inheritedEnvironment: [String: String] = ProcessInfo.processInfo.environment,
        fileManager: FileManager? = nil, pythonURL: URL? = nil
    ) -> [String: String] {
        localModel.modelDownloadEnvironment(modelsDirectory: modelsDirectory, inheritedEnvironment: inheritedEnvironment, fileManager: fileManager, pythonURL: pythonURL)
    }

    var isGoogleAIStudioCredentialLoading: Bool { credentialProbe.isGoogleAIStudioCredentialLoading }
    var isGoogleAIStudioCredentialSaving: Bool { credentialProbe.isGoogleAIStudioCredentialSaving }
    var googleAIStudioCredentialStorageState: GoogleAIStudioCredentialStorageState { credentialProbe.googleAIStudioCredentialStorageState }
    var googleAIStudioCredentialStorageDescription: String { credentialProbe.googleAIStudioCredentialStorageDescription }
    var hasPendingGoogleAIStudioCredentialMigration: Bool { credentialProbe.hasPendingGoogleAIStudioCredentialMigration }
    var openAIKey: String? { credentialProbe.openAIKey }
    var keyBusy: Bool { credentialProbe.keyBusy }
    func waitForCredentialLoading() async { await credentialProbe.waitForCredentialLoading() }
    func waitForPendingCredentialSaves() async { await credentialProbe.waitForPendingCredentialSaves() }
    @discardableResult func setGoogleAIStudioAPIKey(_ apiKey: String?) async -> Bool { await credentialProbe.setGoogleAIStudioAPIKey(apiKey) }
    func updateOpenAIKey(_ value: String?, action: KeyAction) async { await credentialProbe.updateOpenAIKey(value, action: action) }

    var batchPreview: [OpenAIPreview] { openAIBatch.batchPreview }
    var confirmingAudio: Bool { openAIBatch.confirmingAudio }
    var astraTrial: AstraTrial? { openAIBatch.astraTrial }
    var trialState: AstraTrialState { openAIBatch.trialState }
    var canReview: Bool { openAIBatch.canReview }
    var reviewID: UUID? { get { openAIBatch.reviewID } set { openAIBatch.reviewID = newValue } }
    var openAITransport: any OpenAITransport { get { openAIBatch.openAITransport } set { openAIBatch.openAITransport = newValue } }
    func cancelAudioBatch() { openAIBatch.cancelAudioBatch() }
    func reviseAstra(_ row: OpenAIPreview, profile: AstraProfile, terms: [String], references: AstraReferences?, useCurrentSources: Bool = false) async throws {
        try await openAIBatch.reviseAstra(row, profile: profile, terms: terms, references: references, useCurrentSources: useCurrentSources)
    }
    func previewAstraTrial(_ id: UUID) { openAIBatch.previewAstraTrial(id) }
    func selectTrialStart(_ startMS: Int) { openAIBatch.selectTrialStart(startMS) }
    func returnToBatchPreview() { openAIBatch.returnToBatchPreview() }
    func cancelAstraTrial() { openAIBatch.cancelAstraTrial() }
    func confirmAstraTrial() { openAIBatch.confirmAstraTrial() }
    func confirmAudioBatch() { openAIBatch.confirmAudioBatch() }
    func review(_ session: ReaderSession, id: UUID, keywords: [String], background: String) async throws -> AstraReview {
        try await openAIBatch.review(session, id: id, keywords: keywords, background: background)
    }

    var recoveryScanReport: RecoveryScanReport? { recoveryCleanup.recoveryScanReport }
    var isRecoveryScanRunning: Bool { recoveryCleanup.isRecoveryScanRunning }
    var recoveryMessage: String? { recoveryCleanup.recoveryMessage }
    var bulkCleanupCount: Int { recoveryCleanup.bulkCleanupCount }
    var isUnsuccessfulCleanupRunning: Bool { recoveryCleanup.isUnsuccessfulCleanupRunning }
    var isPreparingUnsuccessfulCleanup: Bool { recoveryCleanup.isPreparingUnsuccessfulCleanup }
    var pendingCleanup: CleanupIntent? { recoveryCleanup.pendingCleanup }
    var finishedCleanupPreview: JobCleanupPreview { recoveryCleanup.finishedCleanupPreview }
    var hasClearableFinishedJobs: Bool { recoveryCleanup.hasClearableFinishedJobs }
    var unsuccessfulJobCount: Int { recoveryCleanup.unsuccessfulJobCount }
    var pausedUnsuccessfulJobCount: Int { recoveryCleanup.pausedUnsuccessfulJobCount }
    var unsuccessfulCleanupPreview: JobCleanupPreview { recoveryCleanup.unsuccessfulCleanupPreview }
    var cleanableRecoveryItemCount: Int { recoveryCleanup.cleanableRecoveryItemCount }
    var hasUnsuccessfulItemsToClean: Bool { recoveryCleanup.hasUnsuccessfulItemsToClean }
    var isRecoveryScanPresented: Bool { get { recoveryCleanup.isRecoveryScanPresented } set { recoveryCleanup.isRecoveryScanPresented = newValue } }
    var isBulkCleanupConfirmationPresented: Bool { get { recoveryCleanup.isBulkCleanupConfirmationPresented } set { recoveryCleanup.isBulkCleanupConfirmationPresented = newValue } }
    var includePartialTranscripts: Bool { get { recoveryCleanup.includePartialTranscripts } set { recoveryCleanup.includePartialTranscripts = newValue } }
    func removeFinishedJob(_ id: UUID) { recoveryCleanup.removeFinishedJob(id) }
    func removeAllFinishedJobs() { recoveryCleanup.removeAllFinishedJobs() }
    func requestUnsuccessfulCleanup(onPrepared: (@MainActor () -> Void)? = nil) { recoveryCleanup.requestUnsuccessfulCleanup(onPrepared: onPrepared) }
    func discardCleanupPreview() { recoveryCleanup.discardCleanupPreview() }
    @discardableResult func cleanUpUnsuccessfulJobsAndResidualFiles() async -> (removedRecords: Int, deletedDirectories: Int) {
        await recoveryCleanup.cleanUpUnsuccessfulJobsAndResidualFiles()
    }
    func reconcileCleanup() async { await recoveryCleanup.reconcileCleanup() }
    func isRecoveryDirectoryInUse(for job: TranscriptionJob) -> Bool { recoveryCleanup.isRecoveryDirectoryInUse(for: job) }
    func deleteRecovery(for job: TranscriptionJob) { recoveryCleanup.deleteRecovery(for: job) }
    func refreshRecoveryScan() { recoveryCleanup.refreshRecoveryScan() }
    func dismissRecoveryScan() { recoveryCleanup.dismissRecoveryScan() }
    func requestDeleteRecoveryScanItem(_ item: RecoveryScanItem) { recoveryCleanup.requestDeleteRecoveryScanItem(item) }
    func cancelDeleteRecoveryScanItem() { recoveryCleanup.cancelDeleteRecoveryScanItem() }
    func confirmDeleteRecoveryScanItem() { recoveryCleanup.confirmDeleteRecoveryScanItem() }
    func requestBulkCleanupNonRecoverable() { recoveryCleanup.requestBulkCleanupNonRecoverable() }
    func confirmBulkCleanupNonRecoverable() { recoveryCleanup.confirmBulkCleanupNonRecoverable() }

    var activeJobID: UUID? { queueScheduler.activeJobID }
    var manualDrainRequested: Bool { queueScheduler.manualDrainRequested }
    var splittingJobIDs: Set<UUID> { queueScheduler.splittingJobIDs }
    var hasActiveJob: Bool { queueScheduler.hasActiveJob }
    var isWaitingForStartup: Bool { queueScheduler.isWaitingForStartup }
    var queuePausedForRecovery: Bool { queueScheduler.queuePausedForRecovery }
    var isPromptConsentPresented: Bool { get { queueScheduler.isPromptConsentPresented } set { queueScheduler.isPromptConsentPresented = newValue } }
    func startQueuedJobs() { queueScheduler.startQueuedJobs() }
    func cancelPendingStart() { queueScheduler.cancelPendingStart() }
    func canRetryNetworkImmediately(_ jobID: UUID) -> Bool { queueScheduler.canRetryNetworkImmediately(jobID) }
    func retryNetworkImmediately(_ jobID: UUID) { queueScheduler.retryNetworkImmediately(jobID) }
    func cancelCurrentJob() { queueScheduler.cancelCurrentJob() }
    func removeQueuedJob(_ id: UUID) { queueScheduler.removeQueuedJob(id) }
    func retryJob(_ id: UUID, usingCurrentSettings: Bool = false, permittingMissingPrompt: Bool = false) {
        queueScheduler.retryJob(id, usingCurrentSettings: usingCurrentSettings, permittingMissingPrompt: permittingMissingPrompt)
    }
    func resumeCloudJobFromCheckpoint(_ id: UUID) { queueScheduler.resendCloudJob(id) }
    func resumeNetworkPausedJob(_ id: UUID) { queueScheduler.resendCloudJob(id) }
    func resendCloudJob(_ requestedID: UUID, routeMode: CloudResendRouteMode = .automatic, permittingMissingPrompt: Bool = false) {
        queueScheduler.resendCloudJob(requestedID, routeMode: routeMode, permittingMissingPrompt: permittingMissingPrompt)
    }
    func cancelNetworkPausedJob(_ id: UUID) { queueScheduler.cancelNetworkPausedJob(id) }
    func resumeLocalQwenJobFromCheckpoint(_ requestedID: UUID) { queueScheduler.resumeLocalQwenJobFromCheckpoint(requestedID) }
    func splitQueuedAudioFileInHalf(_ id: UUID, autoStart: Bool = true) { queueScheduler.splitQueuedAudioFileInHalf(id, autoStart: autoStart) }
    func apply(_ update: PipelineUpdate, to jobID: UUID) { queueScheduler.apply(update, to: jobID) }
    func acceptCompletedResult(_ result: PipelineResult, id: UUID) async -> Bool { await queueScheduler.acceptCompletedResult(result, id: id) }
    func retryRecentJob(_ summary: RecentJobSummary) {
        guard !recoveryCleanup.isUnsuccessfulCleanupRunning else { return }
        enqueueValidatedJobs([(url: URL(fileURLWithPath: summary.sourcePath), sourceSlice: summary.sourceSlice)])
    }
    func canResumeCloudJob(_ job: TranscriptionJob) -> Bool { CloudResumeCheckpointLoader.containsUsableCheckpoint(for: job, paths: paths) }
    func cloudResumeAvailability(_ job: TranscriptionJob) async -> Bool {
        let paths = paths
        return await Task.detached(priority: .utility) { CloudResumeCheckpointLoader.containsUsableCheckpoint(for: job, paths: paths) }.value
    }
    func canResumeLocalQwenJob(_ job: TranscriptionJob) -> Bool { CloudJobContinuation.canResumeLocalQwenJob(job, fileManager: fileManager) }
    func cloudResendStatus(_ requestedID: UUID) -> String? {
        CloudJobContinuation.cloudResendStatus(for: requestedID, in: jobs, inFlight: queueScheduler.continuationInFlight)
    }
    func localResumeStatus(_ requestedID: UUID) -> String? { CloudJobContinuation.localResumeStatus(for: requestedID, in: jobs) }

    static func cancellationRecoveryFailure(
        jobID: UUID, paths: ApplicationPaths, fileManager: FileManager = .default,
        technicalDetails: String = "CancellationError", preferredRecoveryDirectory: String? = nil
    ) -> JobFailure? {
        JobRecoveryHelper.cancellationRecoveryFailure(jobID: jobID, paths: paths, fileManager: fileManager, technicalDetails: technicalDetails, preferredRecoveryDirectory: preferredRecoveryDirectory)
    }
    static func localChunkRecoveryFailure(
        jobID: UUID, stage: TranscriptionStage, paths: ApplicationPaths,
        fileManager: FileManager = .default, technicalDetails: String, preferredRecoveryDirectory: String? = nil
    ) -> JobFailure? {
        JobRecoveryHelper.localChunkRecoveryFailure(jobID: jobID, stage: stage, paths: paths, fileManager: fileManager, technicalDetails: technicalDetails, preferredRecoveryDirectory: preferredRecoveryDirectory)
    }
    internal nonisolated static func copyModelFromDefaultHFCache(
        modelID: String, revision: String? = nil, defaultHubRoot: URL? = nil,
        modelsDirectory: URL, fileManager: FileManager
    ) throws {
        try ModelCache.copyModelFromDefaultHFCache(modelID: modelID, revision: revision, defaultHubRoot: defaultHubRoot, modelsDirectory: modelsDirectory, fileManager: fileManager)
    }

    // MARK: - Cross-controller workspace & prompt state

    var activeJob: TranscriptionJob? { activeJobID.flatMap { id in jobs.first(where: { $0.id == id }) } }
    var hasQueuedJobs: Bool { jobs.contains(where: { $0.stage == .queued }) }
    var queuedJobCount: Int { jobs.reduce(0) { $0 + ($1.stage == .queued ? 1 : 0) } }
    var pendingWorkCount: Int { jobs.reduce(0) { $0 + ($1.stage.isTerminal ? 0 : 1) } }
    var queueSettingsSummary: QueueSettingsSummary { QueueSettingsSummary(jobs: jobs, activeJobID: activeJobID, settings: settings) }

    var queuePausedForNetwork: Bool {
        jobs.contains { $0.stage == .interrupted && $0.networkRecovery != nil && $0.networkRecovery?.state != .resolved }
            || (!queueScheduler.continuationInFlight.isEmpty && jobs.contains { $0.networkRecovery != nil })
    }

    var workspacePresentation: WorkspacePresentation {
        WorkspacePresentation(
            hasActiveJob: hasActiveJob, hasQueuedJobs: hasQueuedJobs,
            hasPausedJob: jobs.contains(where: \.isCloudRecoveryPaused),
            isWaitingForStartup: isWaitingForStartup, isSplitting: !splittingJobIDs.isEmpty,
            isSavingContinuation: !queueScheduler.continuationInFlight.isEmpty,
            isCancelling: queueScheduler.isCancellingCurrentJob
        )
    }

    var canPrepareQueuedWork: Bool {
        !isTerminating && !recoveryCleanup.isUnsuccessfulCleanupRunning && !hasActiveJob
            && !manualDrainRequested && !openAIBatch.confirmingAudio && !queueScheduler.queuePausedForPromptConsent
            && openAIBatch.reviewID == nil && queueScheduler.continuationInFlight.isEmpty && splittingJobIDs.isEmpty
    }

    var canPrepareAndStartQueuedWork: Bool { canPrepareQueuedWork && !queuePausedForRecovery }

    var canRequestStart: Bool {
        workspacePresentation.canStart && !isTerminating && !recoveryCleanup.isUnsuccessfulCleanupRunning
            && !openAIBatch.confirmingAudio && !queueScheduler.queuePausedForPromptConsent && reader == nil
            && openAIBatch.reviewID == nil && !jobPersistenceLoadBlocked && jobPersistenceError == nil
            && queueScheduler.queueTask == nil && !manualDrainRequested
    }

    var canRequestCancel: Bool { !isTerminating && (isWaitingForStartup || (hasActiveJob && !queueScheduler.isCancellingCurrentJob)) }
    var recordingContextCount: Int { CloudRecordingContext.normalized(cloudRecordingContextDraft).unicodeScalars.count }
    var recordingContextErrorMessage: String? {
        guard settings.backendType != .localQwen else { return nil }
        do { _ = try CloudRecordingContext.validated(cloudRecordingContextDraft); return nil }
        catch { return error.localizedDescription }
    }
    var promptTermCount: Int { (try? buildPrompt().terms.count) ?? 0 }
    var promptErrorMessage: String? {
        do { _ = try buildPrompt(); return nil } catch { return error.localizedDescription }
    }
    var promptPreview: String {
        do {
            let result = try buildPrompt()
            guard settings.backendType != .localQwen else { return result.prompt }
            return try GeminiTranscriptPrompt.preview(terms: result.terms, canonicalPrompt: result.prompt, context: cloudRecordingContextDraft)
        } catch { return error.localizedDescription }
    }

    func buildPrompt() throws -> PromptBuildResult {
        try PromptBuilder.build(
            commonTerms: glossaryCollection.commonTerms,
            glossaryTerms: selectedGlossary?.terms ?? [],
            temporaryTerms: TermParser.parse(settings.lastTemporaryTerms)
        )
    }

    // MARK: - Reader

    var readableJobs: [RecentJobSummary] { JobRetentionPolicy.readableCompletedSummaries(jobs: jobs, recentJobs: recentJobs) }

    func read(_ summary: RecentJobSummary) {
        guard let path = summary.outputPath, mayLeaveReader() else { return }
        reader?.close()
        reader = nil
        returningToRow = nil
        let token = UUID()
        readToken = token
        Task {
            do {
                let (doc, edition) = try await WorkspaceDesktopActions.loadReadingEdition(for: summary, path: path, paths: paths)
                guard readToken == token, !isTerminating else { return }
                let session = ReaderSession(job: summary, document: doc, edition: edition)
                session.activityChanged = { [weak self] in self?.refreshQueueSleep() }
                reader = session
            } catch {
                if readToken == token { showAlert("無法閱讀文字檔", error.localizedDescription) }
            }
        }
    }

    func mayLeaveReader() -> Bool {
        guard let reader else { return true }
        guard !reader.saving, !reader.editing, !reader.reviewing,
              !reader.showingSpeakers, !reader.showingExport else { return false }
        if reader.namesPending {
            switch AppKitFileDialogs.confirmLeaveReaderNames() {
            case .exportOrSave: reader.showingExport = true; return false
            case .discard: break
            case .stay: return false
            }
        }
        if reader.dirty {
            switch AppKitFileDialogs.confirmLeaveReaderDirty() {
            case .exportOrSave: reader.save { [weak self] in self?.leaveReader() }; return false
            case .discard: break
            case .stay: return false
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

    // MARK: - Settings & route selection

    func setSetting<Value>(_ keyPath: WritableKeyPath<AppSettings, Value>, to value: Value) {
        var updated = settings
        updated[keyPath: keyPath] = value
        if (keyPath as AnyKeyPath) == (\AppSettings.googleAIStudioAPIKey as AnyKeyPath) {
            Task { await setGoogleAIStudioAPIKey(updated.googleAIStudioAPIKey) }
            return
        }
        guard updated != settings else { return }
        if !updated.openAI.enableDeep && updated.openAI.mode == .deep { updated.openAI.mode = .standard }
        guard applyRoute(updated) else { return }
        let previousEngine = settings.snapshotEngineConfiguration
        settings = updated
        if JobRetentionPolicy.isCloudRouteSetting(keyPath), settings.backendType != .localQwen {
            explicitCloudSelectionChangedSinceStartup = true
        }
        let isOpenAIExperimentOption = (keyPath as AnyKeyPath) == (\AppSettings.openAI.profile as AnyKeyPath)
            || (keyPath as AnyKeyPath) == (\AppSettings.openAI.references as AnyKeyPath)
        if !isOpenAIExperimentOption && settings.snapshotEngineConfiguration != previousEngine {
            synchronizeQueuedEngineSettings()
        }
        if (keyPath as AnyKeyPath) == (\AppSettings.backendType as AnyKeyPath), settings.backendType != .localQwen {
            localModel.releaseIdleResourcesIfInactive()
        }
        if (keyPath as AnyKeyPath) == (\AppSettings.recentJobLimit as AnyKeyPath) {
            pruneHistoryIfNeeded()
            persistJobs()
        }
        scheduleSettingsPersist()
    }

    private func synchronizeQueuedEngineSettings() {
        defer { approvedRoutes.removeAll() }
        let changedIDs = JobRetentionPolicy.synchronizeQueuedEngineSettings(
            in: &jobs, settings: settings, activeJobID: activeJobID, approvedRoutes: approvedRoutes
        )
        for id in changedIDs { queueScheduler.revokeQueuedStart(id) }
        if let existing = pendingDuplicateIntake,
           existing.settings.backendType.recipient == settings.backendType.recipient,
           existing.settings.openAI.mode == settings.openAI.mode
        {
            pendingDuplicateIntake?.synchronizeEngineSettings(from: settings)
        }
        if !changedIDs.isEmpty { persistJobs() }
    }

    private func applyRoute(_ next: AppSettings) -> Bool {
        if settings.backendType != next.backendType || settings.openAI != next.openAI { openAIBatch.clearGrants() }
        guard settings.backendType != next.backendType || settings.openAI.mode != next.openAI.mode else { return true }
        let affected = JobRetentionPolicy.jobsAffectedByRouteSwitch(jobs: jobs, activeJobID: activeJobID, nextSettings: next)
        let duplicateNames = pendingDuplicateIntake == nil ? [] : pendingDuplicateURLs.map(\.lastPathComponent)
        guard !affected.isEmpty || !duplicateNames.isEmpty else { return true }
        let ids = affected.map(\.id)
        let choice: RouteChoice
        if let routeDecision { choice = routeDecision(ids) }
        else if NSApp?.mainWindow == nil { choice = .future }
        else { choice = AppKitFileDialogs.confirmRouteSwitch(nextSettings: next, affectedJobs: affected, duplicateNames: duplicateNames) }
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
        queueScheduler.revokeQueuedStart(id)
        jobs[index].keepQueuedEngine = nil
        jobs[index].snapshot = jobs[index].snapshot.withEngineSettings(settings)
        persistJobs()
    }

    func setTemporaryTerms(_ value: String) { setSetting(\.lastTemporaryTerms, to: value) }
    func selectGlossary(_ id: String?) { setSetting(\.lastSelectedGlossaryID, to: id) }
    func setNotificationPreference(_ enabled: Bool) {
        setSetting(\.showNotificationWhenCompleted, to: enabled)
        if enabled { requestNotificationAuthorization() }
    }

    func setSelectedModelID(_ modelID: String) {
        var selectedModels = settings.selectedModels
        selectedModels[CPUArchitecture.current.rawValue] = modelID
        setSetting(\.selectedModels, to: selectedModels)
        localModel.refreshSelectedModelCacheStatus()
        localModel.clearCompletedDownloadStatus()
    }

    func selectQuickTranscriptionChoice(_ choice: QuickTranscriptionChoice) {
        let next = choice.applying(to: settings)
        guard next.openAI.mode != .deep || next.openAI.enableDeep, applyRoute(next) else { return }
        settings = next
        if settings.backendType != .localQwen { explicitCloudSelectionChangedSinceStartup = true }
        synchronizeQueuedEngineSettings()
        if settings.backendType != .localQwen { localModel.releaseIdleResourcesIfInactive() }
        scheduleSettingsPersist()
        if choice.backendType == .localQwen { localModel.refreshSelectedModelCacheStatus() }
        localModel.clearCompletedDownloadStatus()
        localModel.refreshEnvironment()
    }

    func chooseDefaultOutputDirectory() {
        guard let directory = AppKitFileDialogs.chooseDirectory(
            title: "選擇預設輸出資料夾", initialPath: settings.defaultOutputDirectory
        ) else { return }
        var updated = settings
        updated.defaultOutputDirectory = directory.path
        updated.lastOutputDirectory = directory.path
        settings = updated
        persistSettings()
    }

    @discardableResult
    func resetSettings(keepGlossaries: Bool) async -> Bool {
        guard !isGoogleAIStudioCredentialLoading, !isGoogleAIStudioCredentialSaving else { return false }
        let shouldClearCredential = CredentialProbeController.normalizedAPIKey(settings.googleAIStudioAPIKey) != nil
            || googleAIStudioCredentialStorageState != .absent || hasPendingGoogleAIStudioCredentialMigration
        let credentialCleared = shouldClearCredential ? await setGoogleAIStudioAPIKey(nil) : true
        var reset = AppSettings.defaultValue(fileManager: fileManager)
        if !credentialCleared { reset.googleAIStudioAPIKey = settings.googleAIStudioAPIKey }
        settings = reset
        if !keepGlossaries {
            glossaryCollection = GlossaryCollection()
            persistence.persistGlossaries()
        }
        let settingsSaved = persistSettings()
        localModel.refreshEnvironment()
        return credentialCleared && settingsSaved
    }

    func completeOnboarding() {
        setSetting(\.hasCompletedOnboarding, to: true)
        isOnboardingPresented = false
        if settings.showNotificationWhenCompleted { requestNotificationAuthorization() }
    }

    func revealApplicationSupport() { WorkspaceDesktopActions.revealDirectory(paths.root, fileManager: fileManager) }
    func revealDefaultOutputDirectory() {
        WorkspaceDesktopActions.revealDirectory(URL(fileURLWithPath: settings.defaultOutputDirectory, isDirectory: true), fileManager: fileManager)
    }

    // MARK: - Glossaries

    @discardableResult
    func createGlossary(name: String = "新詞庫", terms: [String] = []) -> String {
        let unique = GlossaryHelper.uniqueName(name, existingNames: Set(glossaryCollection.glossaries.map(\.name)))
        let glossary = GlossaryPreset(name: unique, terms: terms)
        glossaryCollection.glossaries.append(glossary)
        persistence.persistGlossaries()
        selectGlossary(glossary.id)
        return glossary.id
    }

    @discardableResult
    func updateGlossary(id: String, name: String, termsText: String, parsedTerms: [String]? = nil, suppressAlert: Bool = false) -> Bool {
        guard let index = glossaryCollection.glossaries.firstIndex(where: { $0.id == id }) else { return false }
        if let failure = GlossaryHelper.validateName(name, excludingID: id, in: glossaryCollection.glossaries) {
            if !suppressAlert { showAlert(failure.title, failure.message) }
            return false
        }
        glossaryCollection.glossaries[index].name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        glossaryCollection.glossaries[index].terms = parsedTerms ?? TermParser.parse(termsText)
        glossaryCollection.glossaries[index].updatedAt = Date()
        persistence.persistGlossaries()
        return true
    }

    func glossaryNameValidationError(id: String, name: String) -> String? {
        GlossaryHelper.validateName(name, excludingID: id, in: glossaryCollection.glossaries)?.inlineMessage
    }

    func chooseAndImportGlossaryTerms() -> [String]? {
        beginFileImport()
        defer { endFileImport() }
        return WorkspaceDesktopActions.importGlossaryTermsWithPanel { showAlert($0, $1) }
    }

    func exportGlossaryTerms(defaultFileName: String, terms: [String]) {
        beginFileImport()
        defer { endFileImport() }
        WorkspaceDesktopActions.exportGlossaryTermsWithPanel(defaultFileName: defaultFileName, terms: terms) { showAlert($0, $1) }
    }

    func updateCommonTerms(_ termsText: String, parsedTerms: [String]? = nil) {
        glossaryCollection.commonTerms = parsedTerms ?? TermParser.parse(termsText)
        persistence.persistGlossaries()
    }

    func deleteGlossary(id: String) {
        glossaryCollection.glossaries.removeAll(where: { $0.id == id })
        if settings.lastSelectedGlossaryID == id { selectGlossary(nil) }
        persistence.persistGlossaries()
    }

    // MARK: - File intake & outputs

    func chooseAudioFiles() {
        beginFileImport()
        defer { endFileImport() }
        guard let urls = AppKitFileDialogs.chooseAudioFiles(initialDirectory: settings.lastInputDirectory) else { return }
        if let first = urls.first { setSetting(\.lastInputDirectory, to: first.deletingLastPathComponent().path as String?) }
        addFiles(urls)
    }

    func chooseAndMergeTranscriptFiles() {
        beginFileImport()
        guard let selectedURLs = AppKitFileDialogs.chooseTranscriptFilesToMerge(initialDirectory: settings.lastInputDirectory) else {
            endFileImport()
            return
        }
        WorkspaceDesktopActions.mergeTranscriptFiles(selectedURLs) { [weak self] mergeResult in
            guard let self else { return }
            self.endFileImport()
            switch mergeResult {
            case let .success(result):
                NSWorkspace.shared.activateFileViewerSelecting([result.outputURL])
                self.showAlert("文字稿已合併", "已依分段編號排序並產生新檔：\n\(result.outputURL.path)\n\n原始 TXT 未被覆寫。")
            case let .failure(error):
                self.showAlert("無法合併文字稿", error.localizedDescription)
            }
        }
    }

    func addFiles(_ urls: [URL], allowingDuplicates: Bool = false) {
        guard !isUnsuccessfulCleanupRunning, !urls.isEmpty else { return }
        let partition = JobRetentionPolicy.partitionIncomingAudioURLs(urls, existingJobs: jobs, allowingDuplicates: allowingDuplicates)
        if !partition.unsupported.isEmpty {
            let names = partition.unsupported.map(\.lastPathComponent).joined(separator: "、")
            showAlert("有些檔案未加入", "僅支援 M4A、MP3、WAV、AAC 與 FLAC：\(names)")
        }
        guard !partition.accepted.isEmpty || !partition.duplicates.isEmpty, let intake = captureIntakeContext() else { return }
        enqueueValidatedJobs(partition.accepted.map { ($0, nil) }, intake: intake)
        if !partition.duplicates.isEmpty {
            pendingDuplicateIntake = intake
            pendingDuplicateURLs = partition.duplicates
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

    private func captureIntakeContext() -> JobRetentionPolicy.IntakeContext? {
        do {
            let prompt = try buildPrompt()
            let context = settings.backendType == .localQwen ? ""
                : try CloudRecordingContext.validated(cloudRecordingContextDraft)
            return JobRetentionPolicy.IntakeContext(
                settings: settings, prompt: prompt, glossaryID: selectedGlossary?.id,
                glossaryName: selectedGlossary?.name, recordingContext: context
            )
        } catch {
            showAlert("轉錄提示無法套用", error.localizedDescription)
            return nil
        }
    }

    func enqueueValidatedJobs(_ entries: [(url: URL, sourceSlice: TranscriptionSourceSlice?)]) {
        enqueueValidatedJobs(entries, intake: nil)
    }

    private func enqueueValidatedJobs(_ entries: [(url: URL, sourceSlice: TranscriptionSourceSlice?)], intake captured: JobRetentionPolicy.IntakeContext?) {
        guard !entries.isEmpty, let intake = captured ?? captureIntakeContext() else { return }
        let batchSettings = intake.settings
        let outputDirectory: String
        if batchSettings.outputLocationMode == .askEveryTime {
            let selection: URL? = if let outputDirectoryChooser {
                outputDirectoryChooser()
            } else {
                AppKitFileDialogs.chooseDirectory(
                    title: "選擇這批錄音的輸出資料夾",
                    initialPath: batchSettings.lastOutputDirectory ?? batchSettings.defaultOutputDirectory
                )
            }
            guard let selected = selection else { return }
            outputDirectory = selected.path
            setSetting(\.lastOutputDirectory, to: selected.path as String?)
        } else {
            outputDirectory = batchSettings.defaultOutputDirectory
        }
        jobs.append(contentsOf: JobRetentionPolicy.buildQueuedJobs(
            entries: entries, batchSettings: batchSettings, currentSettings: settings,
            prompt: intake.prompt, glossaryID: intake.glossaryID, glossaryName: intake.glossaryName,
            recordingContext: intake.recordingContext, outputDirectory: outputDirectory
        ))
        pruneHistoryIfNeeded()
        persistJobs()
    }

    func revealOutput(for job: TranscriptionJob) {
        if let path = job.outputPath { NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: path)]) }
    }
    func openOutput(for job: TranscriptionJob) { openTranscript(at: job.outputPath) }
    func openPartialTranscript(for job: TranscriptionJob) {
        if let path = job.failure?.partialTranscriptPath { NSWorkspace.shared.open(URL(fileURLWithPath: path)) }
    }
    func revealRecovery(for job: TranscriptionJob) {
        if let path = job.failure?.recoveryDirectory {
            NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: path, isDirectory: true)])
        }
    }
    func revealOutput(for summary: RecentJobSummary) {
        if let path = summary.outputPath { NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: path)]) }
    }
    func openOutput(for summary: RecentJobSummary) { openTranscript(at: summary.outputPath) }

    private func openTranscript(at path: String?) {
        WorkspaceDesktopActions.openTranscript(
            at: path,
            isTerminating: { [weak self] in self?.isTerminating ?? true },
            onAlert: { [weak self] title, message in self?.showAlert(title, message) }
        )
    }

    // MARK: - Sleep, termination, notifications & persistence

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

    private var sleepIsBlocked: Bool {
        openAIBatch.confirmingAudio || credentialProbe.keyBusy || openAIBatch.reviewID != nil
            || reader?.blocksSleep == true || isTerminating || queueScheduler.queueTask != nil
            || queueScheduler.activeExecutionTask != nil || activeJobID != nil || persistence.blocksSleep
            || queuePausedForRecovery || queueScheduler.queuePausedForEnvironment
            || queueScheduler.queuePausedForPromptConsent || isGoogleAIStudioCredentialLoading
            || isGoogleAIStudioCredentialSaving || modelDownloadPhase.isBusy
            || isUnsuccessfulCleanupRunning || !splittingJobIDs.isEmpty || fileOperations > 0
            || isDuplicateConfirmationPresented || isPromptConsentPresented || jobPersistenceError != nil
            || hasQueuedJobs
    }

    func refreshQueueSleep() { queueSleep.refresh(jobs: jobs, blocked: sleepIsBlocked) }

    private func refreshDockBadge() {
        let count = isTerminating ? 0 : pendingWorkCount
        let label = count > 0 ? "\(count)" : nil
        if let app = NSApp, app.dockTile.badgeLabel != label { app.dockTile.badgeLabel = label }
    }

    func stopAllForTermination() async {
        setSleepAfterCompletion(false)
        isTerminating = true
        openAIBatch.cancelAudioBatch()
        reader?.close()
        refreshDockBadge()
        terminationGeneration += 1
        let runningTask = queueScheduler.prepareForTermination()
        flushPendingSettingsPersistence()
        await runningTask?.value
        persistJobs()
    }

    func cancelTermination() {
        isTerminating = false
        queueScheduler.manualDrainRequested = false
        refreshQueueSleep()
        refreshDockBadge()
    }

    func performCompletionActions(for job: TranscriptionJob) {
        if settings.showNotificationWhenCompleted { WorkspaceDesktopActions.postCompletionNotification(for: job) }
        if settings.revealInFinderWhenCompleted { revealOutput(for: job) }
        if settings.openTextWhenCompleted { openOutput(for: job) }
    }

    func handleNotificationActivation(jobIDString: String) {
        guard let jobID = UUID(uuidString: jobIDString) else { return }
        if let job = jobs.first(where: { $0.id == jobID }), let path = job.outputPath, fileManager.fileExists(atPath: path) {
            openOutput(for: job)
            return
        }
        if let summary = recentJobs.first(where: { $0.id == jobID }), let path = summary.outputPath, fileManager.fileExists(atPath: path) {
            openOutput(for: summary)
        }
    }

    private func requestNotificationAuthorization() {
        WorkspaceDesktopActions.requestNotificationAuthorization { [weak self] message in
            self?.showAlert("通知尚未開啟", message)
        }
    }

    func scheduleSettingsPersist() { persistence.scheduleSettingsPersist() }
    func flushPendingSettingsPersistence() { persistence.flushPendingSettingsPersistence() }
    @discardableResult func persistSettings() -> Bool { persistence.persistSettings() }
    @discardableResult func persistJobs(urgency: JobPersistenceCoordinator.Urgency = .critical) -> Bool {
        persistence.persistJobs(urgency: urgency, jobsRevision: jobsMutationRevision, recentRevision: recentJobsMutationRevision)
    }
    func finishLegacyLedgerMigration() async -> Bool { await persistence.finishLegacyLedgerMigration() }
    func flushJobPersistence(timeout: Duration = .seconds(5)) async throws { try await persistence.flushJobPersistence(timeout: timeout) }
    func saveLatestJobsForTermination(timeout: Duration = .seconds(5)) async throws {
        try await persistence.saveLatestJobsForTermination(timeout: timeout)
    }

    func retryJobPersistence() async { await persistence.retryJobPersistence() }

    func pruneHistoryIfNeeded() {
        let limit = max(settings.recentJobLimit, 0)
        jobs = JobRetentionPolicy.inMemoryJobs(jobs, terminalHistoryLimit: limit)
        recentJobs = JobRetentionPolicy.recentSummaries(recentJobs, limit: limit)
    }
}

#if DEBUG
extension AppViewModel {
    func installSnapshotFixture(
        jobs fixtureJobs: [TranscriptionJob],
        activeJobID fixtureActiveID: UUID?,
        recentJobs fixtureRecentJobs: [RecentJobSummary]? = nil
    ) {
        jobs = fixtureJobs
        queueScheduler.activeJobID = fixtureActiveID
        if let fixtureRecentJobs { recentJobs = fixtureRecentJobs }
    }
}
#endif
