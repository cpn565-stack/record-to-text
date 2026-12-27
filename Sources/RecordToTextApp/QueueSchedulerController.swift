import Foundation
import RecordToTextCore

@MainActor
final class QueueSchedulerController: ObservableObject {
    @Published var activeJobID: UUID? { didSet { host?.refreshQueueSleep() } }
    @Published var manualDrainRequested = false
    @Published private(set) var continuationInFlight = Set<UUID>()
    @Published private(set) var splittingJobIDs: Set<UUID> = [] { didSet { host?.refreshQueueSleep() } }
    @Published var isPromptConsentPresented = false { didSet { host?.refreshQueueSleep() } }
    @Published var focusPausedRequest = UUID()
    @Published private(set) var cancellationRequested = Set<UUID>()
    @Published var isCredentialLoadingForQueue = true

    weak var host: AppViewModel?

    private let paths: ApplicationPaths
    private let fileManager: FileManager

    private(set) var queueTask: Task<Void, Never>?
    private(set) var activeExecutionTask: Task<PipelineResult, Error>?
    private var activeEngine: TranscriptionEngine?

    private var promptConsentJobID: UUID?
    private var allowMissingPrompt = Set<UUID>()
    private(set) var queuePausedForPromptConsent = false { didSet { host?.refreshQueueSleep() } }
    private var resumeQueueAfterPromptConsent = false
    private(set) var queuePausedForEnvironment = false { didSet { host?.refreshQueueSleep() } }

    // A start authorizes exact queued versions, never future additions.
    var runScope = [UUID: TranscriptionJob]()
    private var pausedRemainders = [UUID: [UUID: TranscriptionJob]]()
    private var queuedAlongsideContinuation = Set<UUID>()
    var authorizedContinuations = Set<UUID>()
    private var terminatingForNetwork = Set<UUID>()

    init(paths: ApplicationPaths, fileManager: FileManager) {
        self.paths = paths
        self.fileManager = fileManager
    }

    deinit {
        queueTask?.cancel()
        activeExecutionTask?.cancel()
        activeEngine?.cancelCurrentJob()
    }

    func clearRunScopeAndAuthorizedContinuations() {
        runScope.removeAll()
        authorizedContinuations.removeAll()
    }

    func clearEnvironmentPauseAndSchedule() {
        queuePausedForEnvironment = false
        scheduleQueueIfNeeded()
    }

    func cancelPendingStart() {
        if activeJobID == nil { host?.openAIBatch.cancelAudioBatch() }
    }

    var hasActiveJob: Bool { activeJobID != nil }
    var isCancellingCurrentJob: Bool { activeJobID.map { cancellationRequested.contains($0) } ?? false }
    var isWaitingForStartup: Bool { (host?.hasQueuedJobs == true) && manualDrainRequested && isCredentialLoadingForQueue }

    var queuePausedForRecovery: Bool {
        guard let host else { return false }
        return !continuationInFlight.isEmpty || host.jobs.contains(where: \.isCloudRecoveryPaused)
    }

    var splittableQueuedJobs: [TranscriptionJob] {
        (host?.jobs ?? []).filter { $0.followsQueuedEngine(activeJobID: activeJobID) && $0.sourceSlice == nil }
    }

    var nextRunnableJobID: UUID? {
        guard let host, continuationInFlight.isEmpty else { return nil }
        return host.jobs.first(where: isRunnable)?.id
    }

    func isRunnable(_ job: TranscriptionJob) -> Bool {
        guard let host else { return false }
        return job.stage == .queued && runScope[job.id] == job && !splittingJobIDs.contains(job.id)
            && (!queuePausedForRecovery || authorizedContinuations.contains(job.id))
            && CloudJobContinuation.eligibleForStart(job, in: host.jobs, paths: paths, fileManager: fileManager)
    }

    func startQueuedJobs() {
        guard let host, host.canRequestStart else { return }
        if queuePausedForRecovery {
            focusPausedRequest = UUID()
            host.showAlert(
                "請先處理暫停中的雲端工作",
                "目前有雲端工作因連線或服務限流暫停中。請先對該工作點「重送未完成片段」或「取消」，佇列中的其他待轉工作即可開始執行。"
            )
            return
        }
        let candidates = host.jobs.filter {
            $0.stage == .queued && CloudJobContinuation.eligibleForStart($0, in: host.jobs, paths: paths, fileManager: fileManager)
        }
        guard !candidates.isEmpty else {
            host.showAlert("請確認續跑資料", "檢查點或工作關係無法核對，請先確認原工作。")
            return
        }
        if candidates.contains(where: { $0.snapshot.backendType.google }),
           !host.credentialProbe.canStartGoogle(with: host.credentialProbe.googleKeyGeneration)
        {
            return
        }
        beginRun(candidates)
    }

    func beginRun(_ selected: [TranscriptionJob]) {
        guard let host else { return }
        runScope.removeAll()
        for job in selected { runScope[job.id] = job }
        if selected.contains(where: { $0.continuationParentJobID != nil }) {
            queuedAlongsideContinuation.formUnion(host.jobs.filter { $0.stage == .queued }.map(\.id))
        }
        queuePausedForEnvironment = false
        manualDrainRequested = true
        scheduleQueueIfNeeded()
    }

    func canRetryNetworkImmediately(_ jobID: UUID) -> Bool {
        guard let host else { return false }
        return !host.isTerminating && activeJobID == jobID && !cancellationRequested.contains(jobID)
            && host.jobs.first(where: { $0.id == jobID })?.networkRecovery?.state == .waiting
            && activeEngine?.canRetryNetworkImmediately(jobID: jobID) == true
    }

    func retryNetworkImmediately(_ jobID: UUID) {
        guard canRetryNetworkImmediately(jobID), activeEngine?.retryNetworkImmediately(jobID: jobID) == true else { return }
        mutateJob(jobID) { JobStateMachine.appendLog("已跳過重試倒數，準備重新連線。", to: &$0) }
    }

    func cancelCurrentJob() {
        guard let host, host.canRequestCancel else { return }
        guard let activeJobID else {
            cancelPendingStart()
            return
        }
        guard cancellationRequested.insert(activeJobID).inserted else { return }
        host.queueSleep.cancelWork(activeJobID)
        mutateJob(activeJobID) { JobStateMachine.appendLog("正在取消工作…", to: &$0) }
        activeExecutionTask?.cancel()
        activeEngine?.cancelCurrentJob()
    }

    func revokeQueuedStart(_ id: UUID) {
        runScope[id] = nil
        for parent in pausedRemainders.keys { pausedRemainders[parent]?[id] = nil }
        authorizedContinuations.remove(id)
        host?.openAIBatch.clearGrant(for: id)
        allowMissingPrompt.remove(id)
        if runScope.isEmpty && activeJobID == nil { manualDrainRequested = false }
    }

    func removeQueuedJob(_ id: UUID) {
        guard let host else { return }
        host.queueSleep.cancelWork(id)
        guard let job = host.jobs.first(where: { $0.id == id }), job.stage == .queued else { return }
        revokeQueuedStart(id)
        if let resetParentID = host.mutateJobs({ JobStateMachine.applyRemoveQueuedJob(id, in: &$0) }) {
            manualDrainRequested = false
            pausedRemainders[resetParentID] = nil
        }
        if !host.hasQueuedJobs && activeJobID == nil { manualDrainRequested = false }
        host.persistJobs()
    }

    func retryJob(_ id: UUID, usingCurrentSettings: Bool = false, permittingMissingPrompt: Bool = false) {
        guard let host, !host.recoveryCleanup.isUnsuccessfulCleanupRunning,
              let index = host.jobs.firstIndex(where: { $0.id == id }), host.jobs[index].stage.isTerminal
        else { return }
        let oldJob = host.jobs[index]
        if oldJob.snapshot.backendType != .localQwen && !usingCurrentSettings {
            resendCloudJob(id, routeMode: .preserveOriginal, permittingMissingPrompt: permittingMissingPrompt)
            return
        }
        if usingCurrentSettings, oldJob.snapshot.outputContract != oldJob.snapshot.withEngineSettings(host.settings).outputContract {
            guard JobCleanupPreview.confirmFreshTransfer(job: oldJob, currentSettings: host.settings) else { return }
        }
        if oldJob.isCloudRecoveryPaused { cancelNetworkPausedJob(id) }
        if usingCurrentSettings {
            host.enqueueValidatedJobs([(url: oldJob.sourceURL, sourceSlice: oldJob.sourceSlice)])
            return
        }
        let retry = host.mutateJobs { JobStateMachine.insertRetryJob(from: oldJob, after: index, in: &$0) }
        if permittingMissingPrompt { allowMissingPrompt.insert(retry.id) }
        host.persistJobs()
        if permittingMissingPrompt { runScope[retry.id] = retry }
        scheduleQueueIfNeeded()
    }

    func resendCloudJob(_ requestedID: UUID, routeMode: CloudResendRouteMode = .automatic, permittingMissingPrompt: Bool = false) {
        guard let host, host.canPrepareQueuedWork else { return }
        let plan = CloudJobContinuation.planCloudResend(
            requestedID: requestedID, routeMode: routeMode, jobs: host.jobs, inFlight: continuationInFlight,
            settings: host.settings, explicitCloudChanged: host.explicitCloudSelectionChangedSinceStartup, paths: paths
        )
        guard case let .ready(original, preferred, preserved, requiresAsyncProbe) = plan else {
            if case let .alert(title, message) = plan { host.showAlert(title, message) }
            else if case let .retryWithCurrentSettings(id) = plan { retryJob(id, usingCurrentSettings: true) }
            return
        }
        let keyGen = host.credentialProbe.googleKeyGeneration
        guard !original.snapshot.backendType.google || host.credentialProbe.canStartGoogle(with: keyGen) else { return }
        let paths = paths
        let prepare: @Sendable () throws -> TranscriptionJob = {
            try CloudJobContinuation.make(from: original, paths: paths, preferredCloudSettings: preferred, preservedSnapshot: preserved)
        }
        if requiresAsyncProbe {
            let gen = host.terminationGeneration
            continuationInFlight.insert(original.id)
            Task { [weak self] in
                let result = await Task.detached(priority: .userInitiated) { try prepare() }.result
                guard let self, let host = self.host else { return }
                self.continuationInFlight.remove(original.id)
                guard !host.isTerminating, gen == host.terminationGeneration, !host.recoveryCleanup.isUnsuccessfulCleanupRunning,
                      !original.snapshot.backendType.google || host.credentialProbe.canStartGoogle(with: keyGen) else { return }
                self.enqueueContinuation(result, from: original, permittingMissingPrompt: permittingMissingPrompt)
            }
        } else {
            enqueueContinuation(Result { try prepare() }, from: original, permittingMissingPrompt: permittingMissingPrompt)
        }
    }

    private func enqueueContinuation(_ result: Result<TranscriptionJob, Error>, from original: TranscriptionJob, permittingMissingPrompt: Bool) {
        guard let host else { return }
        let recomputed: TranscriptionJob
        do {
            recomputed = try result.get()
        } catch {
            host.showAlert("無法重送這筆工作", error.localizedDescription)
            return
        }
        guard let continuation = host.mutateJobs({
            CloudJobContinuation.applyOrInsertContinuation(recomputed, for: original, in: &$0)
        }) else { return }
        if permittingMissingPrompt { allowMissingPrompt.insert(continuation.id) }
        flushAndStartContinuation(parentID: original.id, child: continuation, isCloud: true)
    }

    private func flushAndStartContinuation(parentID: UUID, child: TranscriptionJob, isCloud: Bool) {
        guard let host else { return }
        continuationInFlight.insert(parentID)
        host.persistJobs()
        let terminationGen = host.terminationGeneration
        let keyGen = host.credentialProbe.googleKeyGeneration
        Task { [weak self] in
            guard let self, let host = self.host else { return }
            do {
                try await host.flushJobPersistence()
                guard !host.isTerminating, host.terminationGeneration == terminationGen,
                      CloudJobContinuation.isPendingContinuationValid(parentID: parentID, child: child, isCloud: isCloud, in: host.jobs),
                      !isCloud || !child.snapshot.backendType.google || host.credentialProbe.canStartGoogle(with: keyGen)
                else {
                    self.continuationInFlight.remove(parentID)
                    return
                }
                if isCloud {
                    host.mutateJobs { CloudJobContinuation.markParentContinuationResolved(parentID: parentID, in: &$0) }
                    self.continuationInFlight.remove(parentID)
                    self.authorizedContinuations.insert(child.id)
                    host.persistJobs()
                    guard host.jobs.contains(where: { $0.id == child.id && $0.stage == .queued }) else { return }
                } else {
                    self.continuationInFlight.remove(parentID)
                }
                self.beginRun([child])
            } catch {
                self.continuationInFlight.remove(parentID)
                if isCloud { self.manualDrainRequested = false }
                host.setJobPersistenceError(error.localizedDescription)
            }
        }
    }

    func cancelNetworkPausedJob(_ id: UUID) {
        guard let host, !host.recoveryCleanup.isUnsuccessfulCleanupRunning else { return }
        host.queueSleep.cancelWork(id)
        guard !continuationInFlight.contains(id),
              host.mutateJobs({ JobStateMachine.applyCancelNetworkPausedJob(id, in: &$0) })
        else { return }
        manualDrainRequested = false
        pausedRemainders[id] = nil
        runScope.removeAll()
        host.persistJobs()
    }

    func resumeLocalQwenJobFromCheckpoint(_ requestedID: UUID) {
        guard let host, host.canPrepareAndStartQueuedWork else { return }
        switch CloudJobContinuation.planLocalQwenResume(
            requestedID: requestedID, jobs: host.jobs, continuationInFlight: continuationInFlight, fileManager: fileManager
        ) {
        case .stopSilently:
            return
        case let .alert(title, message):
            host.showAlert(title, message)
        case let .ready(index, oldJob, recoveryDirectory):
            let resumed = host.mutateJobs {
                CloudJobContinuation.insertLocalQwenResume(from: oldJob, at: index, recoveryDirectory: recoveryDirectory, in: &$0)
            }
            flushAndStartContinuation(parentID: oldJob.id, child: resumed, isCloud: false)
        }
    }

    func retryWithoutGlossaryPrompt() {
        if let jobID = promptConsentJobID { finishPromptConsent(retryingJobID: jobID) }
    }

    func declineRetryWithoutGlossaryPrompt() {
        finishPromptConsent(retryingJobID: nil)
    }

    private func finishPromptConsent(retryingJobID: UUID?) {
        promptConsentJobID = nil
        isPromptConsentPresented = false
        queuePausedForPromptConsent = false
        if let retryingJobID { retryJob(retryingJobID, permittingMissingPrompt: true) }
        if resumeQueueAfterPromptConsent {
            manualDrainRequested = true
            scheduleQueueIfNeeded()
        }
        resumeQueueAfterPromptConsent = false
    }

    func splitQueuedAudioFileInHalf(_ id: UUID, autoStart: Bool = true) {
        guard let host, autoStart ? host.canPrepareAndStartQueuedWork : host.canPrepareQueuedWork,
              splittableQueuedJobs.contains(where: { $0.id == id }), splittingJobIDs.insert(id).inserted
        else { return }
        let keyGen = host.credentialProbe.googleKeyGeneration
        Task { @MainActor [weak self] in
            await self?.prepareAndSplitQueuedJob(id, autoStart: autoStart, keyGeneration: keyGen)
        }
    }

    private func prepareAndSplitQueuedJob(_ id: UUID, autoStart: Bool, keyGeneration: UUID) async {
        guard let host else { return }
        let generation = host.terminationGeneration
        defer { splittingJobIDs.remove(id) }
        do {
            guard let job = host.jobs.first(where: { $0.id == id }), job.stage == .queued, job.sourceSlice == nil else { return }
            let ffprobeURL = try host.localModel.resolveAudioTool(.ffprobe, settings: host.settings)
            guard let duration = try await JobStateMachine.probeSplitDuration(for: job.sourceURL, ffprobeURL: ffprobeURL) else {
                host.showAlert("音檔太短，無法切半", "音檔長度需要至少 2 秒。")
                return
            }
            guard let index = host.jobs.firstIndex(where: { $0.id == id }),
                  !host.isTerminating, generation == host.terminationGeneration,
                  splittableQueuedJobs.contains(where: { $0.id == id }), !autoStart || host.jobs[index] == job
            else { return }
            let splitJobs = JobStateMachine.buildSplitJobs(from: host.jobs[index], durationSeconds: duration)
            host.queueSleep.replaceWork(id, with: splitJobs.map(\.id))
            host.mutateJobs { $0.replaceSubrange(index...index, with: splitJobs) }
            host.persistJobs()
            guard autoStart else { return }
            do {
                try await host.flushJobPersistence()
            } catch {
                host.showAlert("切片尚未儲存", "已停止啟動，請先重試儲存。")
                return
            }
            guard generation == host.terminationGeneration, !host.isTerminating, !queuePausedForRecovery,
                  splitJobs.allSatisfy({ host.jobs.contains($0) }),
                  !job.snapshot.backendType.google || host.credentialProbe.canStartGoogle(with: keyGeneration)
            else { return }
            beginRun(splitJobs)
        } catch {
            host.showAlert("無法切分音檔", error.localizedDescription)
        }
    }

    func scheduleQueueIfNeeded() {
        guard let host, !host.recoveryCleanup.isUnsuccessfulCleanupRunning,
              !host.openAIBatch.confirmingAudio, host.openAIBatch.reviewID == nil,
              !host.isTerminating, queueTask == nil, manualDrainRequested,
              !queuePausedForEnvironment, !queuePausedForPromptConsent
        else { return }
        guard let next = nextRunnableJobID else {
            manualDrainRequested = false
            runScope.removeAll()
            host.openAIBatch.clearGrants()
            return
        }
        guard !JobStateMachine.shouldWaitForGoogleCredential(
            nextJobID: next, in: host.jobs, isCredentialLoading: host.credentialProbe.isGoogleAIStudioCredentialLoading
        ) else { return }
        queueTask = Task { [weak self] in await self?.drainQueue() }
    }

    private func drainQueue() async {
        while let host, !Task.isCancelled, !host.recoveryCleanup.isUnsuccessfulCleanupRunning,
              !host.isTerminating, manualDrainRequested, !queuePausedForEnvironment,
              !queuePausedForPromptConsent, let nextJobID = nextRunnableJobID
        {
            if JobStateMachine.shouldWaitForGoogleCredential(
                nextJobID: nextJobID, in: host.jobs, isCredentialLoading: host.credentialProbe.isGoogleAIStudioCredentialLoading
            ) {
                queueTask = nil
                return
            }
            let grant = host.openAIBatch.consumeGrant(for: nextJobID)
            if let job = host.jobs.first(where: { $0.id == nextJobID }), job.snapshot.backendType == .openAI {
                guard let grant, grant.scope.matches(job), job.snapshot.openAI.mode == .standard || host.settings.openAI.enableDeep else {
                    manualDrainRequested = false
                    host.openAIBatch.clearGrants()
                    host.openAIBatch.previewAudioBatch()
                    break
                }
            }
            let parent = runScope.removeValue(forKey: nextJobID)?.continuationParentJobID
            await runJob(nextJobID, parentID: parent, openAI: grant)
            guard !host.isTerminating, !Task.isCancelled else { break }
        }
        host?.openAIBatch.clearGrants()
        if host?.openAIBatch.confirmingAudio != true && !queuePausedForPromptConsent { runScope.removeAll() }
        manualDrainRequested = false
        queueTask = nil
        host?.refreshQueueSleep()
        if let host, !host.isTerminating && !hasActiveJob && !host.hasQueuedJobs {
            host.localModel.scheduleIdleEngineRelease()
        }
    }

    private func runJob(_ id: UUID, parentID: UUID?, openAI: OpenAIExecution?) async {
        guard let host, let initialIndex = host.jobs.firstIndex(where: { $0.id == id }) else { return }
        host.localModel.cancelIdleEngineRelease()
        authorizedContinuations.remove(id)
        let executionKey = host.jobs[initialIndex].snapshot.backendType.google ? host.settings.googleAIStudioAPIKey : nil
        host.mutateJobs { JobStateMachine.markJobValidating(at: initialIndex, in: &$0) }
        activeJobID = id
        host.persistJobs()
        do {
            try await host.flushJobPersistence()
            guard !cancellationRequested.contains(id), !Task.isCancelled else { throw CancellationError() }
            guard var currentJob = host.jobs.first(where: { $0.id == id }) else { return }
            let engine = try host.localModel.acquireEngine(for: currentJob.snapshot)
            activeEngine = engine
            if currentJob.snapshot.backendType.google {
                currentJob.snapshot = currentJob.snapshot.withGoogleAIStudioAPIKey(executionKey)
            }
            let permitsMissingPrompt = allowMissingPrompt.contains(id)
            let executionTask = Task {
                try await JobStateMachine.runEngineWithCooldown(
                    engine: engine, job: currentJob, allowMissingPrompt: permitsMissingPrompt, openAI: openAI,
                    persistCompletion: { [weak self] result in await self?.acceptCompletedResult(result, id: id) ?? false },
                    onUpdate: { [weak self] update in Task { @MainActor in self?.apply(update, to: id) } }
                )
            }
            activeExecutionTask = executionTask
            _ = try await executionTask.value
            if cancellationRequested.remove(id) != nil || executionTask.isCancelled {
                mutateJob(id) { JobStateMachine.appendLog("取消要求送達時輸出已完成，因此保留完成結果。", to: &$0) }
            }
        } catch {
            handleRunJobError(error, id: id, openAI: openAI)
        }
        allowMissingPrompt.remove(id)
        activeExecutionTask = nil
        activeEngine = nil
        if parentID != nil {
            queuedAlongsideContinuation.formUnion(host.jobs.filter { $0.stage == .queued }.map(\.id))
        }
        if !host.isTerminating, !Task.isCancelled {
            JobStateMachine.reconcileRunScopeAfterJob(
                finishedID: id, parentID: parentID, jobs: host.jobs, runScope: &runScope, pausedRemainders: &pausedRemainders
            )
        }
        host.pruneHistoryIfNeeded()
        host.persistJobs()
        if queuePausedForRecovery && nextRunnableJobID == nil {
            do { try await host.flushJobPersistence() }
            catch { host.setJobPersistenceError(error.localizedDescription) }
        }
        activeJobID = nil
        host.refreshPendingCloudDeletions()
    }

    private func handleRunJobError(_ error: Error, id: UUID, openAI: OpenAIExecution?) {
        guard let host else { return }
        if cancellationRequested.remove(id) != nil || Task.isCancelled {
            markCancelled(id, error: error)
            return
        }
        markFailed(id, error: error)
        if openAI != nil {
            manualDrainRequested = false
            host.openAIBatch.clearGrants()
        }
        if error is RuntimeEnvironmentError {
            queuePausedForEnvironment = true
            if let failedJob = host.jobs.first(where: { $0.id == id }) { host.localModel.refreshEnvironment(for: failedJob.snapshot) }
            else { host.localModel.refreshEnvironment() }
            host.showAlert("轉錄環境尚未就緒", "\(error.localizedDescription)\n\n其餘工作會留在佇列，完成環境設定後再繼續。")
        }
        if JobStateMachine.isGlossaryUnsupported(error) {
            queuePausedForPromptConsent = true
            resumeQueueAfterPromptConsent = manualDrainRequested
            promptConsentJobID = id
            isPromptConsentPresented = true
        }
    }

    func acceptCompletedResult(_ result: PipelineResult, id: UUID) async -> Bool {
        guard let host else { return false }
        if result.evidence != nil, !(await Task.detached { JobStateMachine.verifyCompletedEvidence(result) }.value) {
            host.mutateJobs { JobStateMachine.markOutputChangedInterruption(for: id, in: &$0) }
            host.persistJobs()
            return false
        }
        let activeOtherScope = host.recoveryCleanup.protectedRecoveryScope(for: host.jobs.filter { $0.id != id && !$0.stage.isTerminal })
        let committed = host.mutateJobs {
            JobStateMachine.applyCompletedJobAndPrepareCleanup(
                id: id, result: result, cancellationArrivedTooLate: cancellationRequested.contains(id),
                activeOtherScope: activeOtherScope, paths: paths, fileManager: fileManager, in: &$0
            )
        }
        guard let committed else {
            host.persistJobs()
            do { try await host.flushJobPersistence(); return true }
            catch { host.setJobPersistenceError(error.localizedDescription); return false }
        }
        host.performCompletionActions(for: committed.completedJob)
        host.persistJobs()
        do {
            try await host.flushJobPersistence()
            for dir in committed.directories where fileManager.fileExists(atPath: dir.path) { try? fileManager.removeItem(at: dir) }
            return true
        } catch {
            host.mutateJobs { CloudJobContinuation.rollbackAncestorCleanup(committed.snapshots, in: &$0) }
            host.setJobPersistenceError(error.localizedDescription)
            return false
        }
    }

    @discardableResult
    private func mutateJob<T>(_ id: UUID, _ body: (inout TranscriptionJob) -> T) -> T? {
        host?.mutateJobs { jobs in
            guard let index = jobs.firstIndex(where: { $0.id == id }) else { return nil }
            return body(&jobs[index])
        }
    }

    func apply(_ update: PipelineUpdate, to jobID: UUID) {
        if case let .log(level, _) = update, level == "cleanupWarning" || level == "cleanupFinished" {
            host?.refreshPendingCloudDeletions()
        }
        if let urgency = mutateJob(jobID, { JobStateMachine.applyUpdate(update, to: &$0) }).flatMap({ $0 }) {
            host?.persistJobs(urgency: urgency)
        }
    }

    private func markCancelled(_ id: UUID, error: Error) {
        let isNetworkTerm = terminatingForNetwork.remove(id) != nil
        if mutateJob(id, {
            JobStateMachine.applyCancelledState(
                to: &$0, error: error, terminatingForNetwork: isNetworkTerm, paths: paths, fileManager: fileManager
            )
        }) == true {
            host?.recoveryCleanup.runRecoveryScan(presentIfNonEmpty: false)
        }
    }

    private func markFailed(_ id: UUID, error: Error) {
        mutateJob(id) { JobStateMachine.applyFailedState(to: &$0, error: error, paths: paths, fileManager: fileManager) }
    }

    func prepareForTermination() -> Task<Void, Never>? {
        guard let host else { return nil }
        host.localModel.cancelIdleEngineRelease()
        pausedRemainders.removeAll()
        resumeQueueAfterPromptConsent = false
        manualDrainRequested = false
        let preserveNetworkQueue = host.mutateJobs {
            JobStateMachine.applyTerminationCancellation(
                to: &$0, activeJobID: activeJobID, queuePausedForRecovery: queuePausedForRecovery,
                queuedAlongsideContinuation: queuedAlongsideContinuation
            )
        }
        if let activeJobID {
            if preserveNetworkQueue { terminatingForNetwork.insert(activeJobID) }
            cancellationRequested.insert(activeJobID)
        }
        let runningTask = queueTask
        runningTask?.cancel()
        activeExecutionTask?.cancel()
        activeEngine?.cancelCurrentJob()
        return runningTask
    }
}
