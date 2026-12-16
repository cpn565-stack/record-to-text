import AppKit
import Foundation
import RecordToTextCore

@MainActor
final class RecoveryCleanupController: ObservableObject {
    struct PartialPreview: Identifiable {
        let id = UUID()
        let text: String
    }

    private struct RemovalPlan {
        let jobs: [TranscriptionJob]
        let recent: [RecentJobSummary]
        let targets: RecoveryProtectionPolicy.CleanupTargetSets
        let directories: [CleanupDirectory]
    }

    private enum DirectoryAction: Equatable {
        case job(UUID, String)
        case scanItem(String)
        case nonRecoverable
    }

    @Published private(set) var recoveryScanReport: RecoveryScanReport?
    @Published private(set) var isRecoveryScanRunning = false
    @Published var isRecoveryScanPresented = false
    @Published var recoveryItemPendingDeletion: RecoveryScanItem?
    @Published var isBulkCleanupConfirmationPresented = false
    @Published var isUnsuccessfulCleanupConfirmationPresented = false
    @Published private(set) var isUnsuccessfulCleanupRunning = false { didSet { host?.refreshQueueSleep() } }
    @Published private(set) var isPreparingUnsuccessfulCleanup = false
    @Published var includePartialTranscripts = false
    @Published private(set) var pendingCleanup: CleanupIntent?
    @Published var partialPreview: PartialPreview?

    weak var host: AppViewModel?

    private let paths: ApplicationPaths
    private let systemTempRoot: URL?
    private let fileManager: FileManager

    private var removalPlan: RemovalPlan?
    private var finishedPlan: RemovalPlan?
    private var directoryPreview: (action: DirectoryAction, targets: [CleanupDirectory])?
    private var recoveryScanTask: Task<Void, Never>?
    private var recoveryScanGeneration = 0

    init(paths: ApplicationPaths, systemTempRoot: URL?, fileManager: FileManager) {
        self.paths = paths
        self.systemTempRoot = systemTempRoot
        self.fileManager = fileManager
    }

    deinit {
        recoveryScanTask?.cancel()
    }

    func setInitialPendingCleanup(_ intent: CleanupIntent?) { pendingCleanup = intent }
    var recoveryMessage: String? { StartupInventory.recoverySummaryMessage(for: recoveryScanReport) }
    var bulkCleanupCount: Int {
        directoryPreview?.action == .nonRecoverable ? directoryPreview?.targets.count ?? 0 : 0
    }

    func discardDirectoryPreview() {
        directoryPreview = nil
        isBulkCleanupConfirmationPresented = false
        recoveryItemPendingDeletion = nil
    }

    func clearRecentJobs() { removeAllFinishedJobs() }

    func removeFinishedJob(_ id: UUID) {
        guard let host, !isUnsuccessfulCleanupRunning else { return }
        guard !host.queueScheduler.continuationInFlight.contains(id),
              !JobRetentionPolicy.continuationAncestorIDs(host.jobs).contains(id)
        else { return }
        if let job = host.jobs.first(where: { $0.id == id }) {
            guard job.stage.isTerminal else { return }
            if job.isCloudRecoveryPaused { host.queueScheduler.manualDrainRequested = false }
            host.queueSleep.cancelWork(id)
            host.mutateJobs { $0.removeAll(where: { $0.id == id }) }
        }
        host.mutateRecentJobs { $0.removeAll(where: { $0.id == id }) }
        if !host.jobs.contains(where: { $0.id == id }) && !host.recentJobs.contains(where: { $0.id == id }) {
            AstraTurnIndexStore(paths: paths).remove(jobIDs: [id])
        }
        host.persistJobs()
    }

    func freezeFinished() {
        guard let host else { return }
        finishedPlan = RemovalPlan(jobs: host.jobs, recent: host.recentJobs, targets: finishedCleanupTargets, directories: [])
    }

    func removeAllFinishedJobs() {
        guard let host, !isUnsuccessfulCleanupRunning else { return }
        defer { finishedPlan = nil }
        if host.queueScheduler.queuePausedForRecovery { host.queueScheduler.manualDrainRequested = false }
        let targets = finishedCleanupTargets
        if let plan = finishedPlan {
            guard plan.jobs == host.jobs, plan.recent == host.recentJobs,
                  targets.liveIDs == plan.targets.liveIDs, targets.recentIDs == plan.targets.recentIDs
            else {
                host.showAlert("紀錄已變更", "請重新預覽。")
                return
            }
        }
        for id in targets.liveIDs { host.queueSleep.cancelWork(id) }
        host.mutateJobs { $0.removeAll(where: { targets.liveIDs.contains($0.id) }) }
        host.mutateRecentJobs { $0.removeAll(where: { targets.recentIDs.contains($0.id) }) }
        let remainingIDs = Set(host.jobs.map(\.id)).union(host.recentJobs.map(\.id))
        AstraTurnIndexStore(paths: paths).remove(jobIDs: targets.liveIDs.union(targets.recentIDs).subtracting(remainingIDs))
        host.persistJobs()
    }

    private var finishedCleanupTargets: RecoveryProtectionPolicy.CleanupTargetSets {
        guard let host else { return .init(liveIDs: [], recentIDs: [], pausedIDs: []) }
        return RecoveryProtectionPolicy.finishedCleanupTargets(
            jobs: host.jobs, recentJobs: host.recentJobs, continuationInFlight: host.queueScheduler.continuationInFlight
        )
    }

    var finishedCleanupPreview: JobCleanupPreview {
        guard let host else { return .init(kind: .finishedRecords, recordCount: 0, pausedCount: 0, recoveryDirectoryCount: 0) }
        return .finished(jobs: host.jobs, recentJobs: host.recentJobs, targets: finishedCleanupTargets)
    }

    var hasFinishedJobs: Bool {
        guard let host else { return false }
        return host.jobs.contains(where: { $0.stage.isTerminal }) || !host.recentJobs.isEmpty
    }

    var hasClearableFinishedJobs: Bool { finishedCleanupTargets.recordCount > 0 }
    static func isUnsuccessfulStage(_ stage: TranscriptionStage) -> Bool { RecoveryProtectionPolicy.isUnsuccessfulStage(stage) }
    var unsuccessfulJobCount: Int { unsuccessfulCleanupTargets.recordCount }
    var pausedUnsuccessfulJobCount: Int { unsuccessfulCleanupTargets.pausedIDs.count }

    private var unsuccessfulCleanupTargets: RecoveryProtectionPolicy.CleanupTargetSets {
        guard let host else { return .init(liveIDs: [], recentIDs: [], pausedIDs: []) }
        return RecoveryProtectionPolicy.unsuccessfulCleanupTargets(
            jobs: host.jobs, recentJobs: host.recentJobs, protectedJobIDs: protectedJobIDsForUnsuccessfulCleanup()
        )
    }

    var unsuccessfulCleanupPreview: JobCleanupPreview {
        if let plan = removalPlan {
            return .unsuccessfulSelection(
                pausedIDs: plan.targets.pausedIDs, selectedIDs: selection.ids, selectedDirectoryCount: selection.dirs.count
            )
        }
        return .unsuccessful(targets: unsuccessfulCleanupTargets, cleanableRecoveryCount: cleanableRecoveryItemCount)
    }

    var cleanableRecoveryItemCount: Int {
        guard let host, let report = recoveryScanReport else { return 0 }
        let protectedIDs = protectedJobIDsForUnsuccessfulCleanup()
        let protected = protectedRecoveryScope(for: host.jobs.filter { protectedIDs.contains($0.id) })
        return report.items.filter {
            $0.retention == nil && !RecoveryProtectionPolicy.isRecoveryItemProtected($0, scope: protected)
        }.count
    }

    var hasUnsuccessfulItemsToClean: Bool { unsuccessfulJobCount > 0 || cleanableRecoveryItemCount > 0 }

    private func scanCleanupDirectories() async -> (RecoveryScanReport, [CleanupDirectory]) {
        let scanPaths = paths
        let scanTemp = systemTempRoot
        return await Task.detached(priority: .utility) {
            let report = RecoveryScanner.scan(paths: scanPaths, fileManager: FileManager(), systemTempRoot: scanTemp)
            return (report, report.items.compactMap { CleanupDirectory($0, paths: scanPaths, temp: scanTemp) })
        }.value
    }

    func requestUnsuccessfulCleanup(onPrepared: (@MainActor () -> Void)? = nil) {
        guard hasUnsuccessfulItemsToClean, !isUnsuccessfulCleanupRunning, !isPreparingUnsuccessfulCleanup else { return }
        discardDirectoryPreview()
        removalPlan = nil
        includePartialTranscripts = false
        isPreparingUnsuccessfulCleanup = true
        recoveryScanTask?.cancel()
        recoveryScanGeneration += 1
        let generation = recoveryScanGeneration
        isRecoveryScanRunning = true
        recoveryScanTask = Task { @MainActor [weak self] in
            guard let self else { return }
            let (report, directories) = await self.scanCleanupDirectories()
            guard !Task.isCancelled, generation == self.recoveryScanGeneration else { return }
            self.recoveryScanReport = report
            self.removalPlan = self.plan(directories)
            self.isPreparingUnsuccessfulCleanup = false
            self.isRecoveryScanRunning = false
            guard self.host?.isTerminating != true else { return }
            if let onPrepared { onPrepared() } else { self.isUnsuccessfulCleanupConfirmationPresented = true }
        }
    }

    private func plan(_ directories: [CleanupDirectory], requireUnreferenced: Bool = false) -> RemovalPlan {
        guard let host else {
            return RemovalPlan(jobs: [], recent: [], targets: .init(liveIDs: [], recentIDs: [], pausedIDs: []), directories: [])
        }
        let allowed = RecoveryProtectionPolicy.filterAllowedDirectories(
            directories, jobs: host.jobs, recentJobs: host.recentJobs,
            protectedJobIDs: protectedJobIDsForUnsuccessfulCleanup(),
            requireUnreferenced: requireUnreferenced, paths: paths,
            systemTempRoot: systemTempRoot, fileManager: fileManager
        )
        return RemovalPlan(jobs: host.jobs, recent: host.recentJobs, targets: unsuccessfulCleanupTargets, directories: allowed)
    }

    private var selection: (ids: Set<UUID>, dirs: [CleanupDirectory]) {
        guard let host, let plan = removalPlan else { return ([], []) }
        let keep = includePartialTranscripts ? Set<UUID>() : RecoveryProtectionPolicy.linkedJobIDs(
            from: Set(plan.directories.filter(\.partial).map(\.jobID)), in: host.jobs
        )
        return (plan.targets.liveIDs.union(plan.targets.recentIDs).subtracting(keep),
                plan.directories.filter { !keep.contains($0.jobID) })
    }

    var cleanupNames: [String] {
        guard let host else { return [] }
        return RecoveryProtectionPolicy.cleanupDisplayNames(
            selectedIDs: selection.ids, selectedDirectories: selection.dirs, jobs: host.jobs, recentJobs: host.recentJobs
        )
    }

    var partialCount: Int { removalPlan?.directories.filter(\.partial).count ?? 0 }
    func discardCleanupPreview() {
        removalPlan = nil
        includePartialTranscripts = false
    }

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
        _ = await commitRemoval(frozen: plan(pending.remaining), ids: [], directories: pending.remaining, requireUnreferenced: true)
    }

    private func commitRemoval(
        frozen: RemovalPlan,
        ids: Set<UUID>,
        directories: [CleanupDirectory],
        requireUnreferenced: Bool = false
    ) async -> (removedRecords: Int, deletedDirectories: Int) {
        guard let host else { return (0, 0) }
        guard host.openAIBatch.reviewID == nil, !isUnsuccessfulCleanupRunning, !host.isTerminating,
              host.queueScheduler.continuationInFlight.isEmpty, host.queueScheduler.activeJobID == nil,
              host.queueScheduler.splittingJobIDs.isEmpty
        else {
            host.showAlert("工作進行中", "請在工作結束後重新確認清理範圍。")
            return (0, 0)
        }
        isUnsuccessfulCleanupRunning = true
        defer {
            isUnsuccessfulCleanupRunning = false
            runRecoveryScan(presentIfNonEmpty: false)
        }

        let (report, current) = await scanCleanupDirectories()
        recoveryScanReport = report
        let latest = plan(current, requireUnreferenced: requireUnreferenced)
        let (remove, targets) = RecoveryProtectionPolicy.resolveValidRemovalBatch(
            frozenJobs: frozen.jobs, frozenRecent: frozen.recent, currentJobs: host.jobs, currentRecent: host.recentJobs,
            ids: ids, directories: directories, items: report.items, latestTargets: latest.targets, latestDirectories: latest.directories
        )
        guard await persistRemovalIntent(remove: remove, targets: targets) else { return (0, 0) }
        for id in remove {
            host.queueSleep.cancelWork(id)
            host.queueScheduler.authorizedContinuations.remove(id)
        }
        let remainingAfterRemove = Set(host.jobs.map(\.id)).union(host.recentJobs.map(\.id))
        AstraTurnIndexStore(paths: paths).remove(jobIDs: remove.subtracting(remainingAfterRemove))
        let (deleted, failed) = await deleteApprovedDirectories(targets, items: report.items, requireUnreferenced: requireUnreferenced)
        if pendingCleanup?.remaining.isEmpty == true { pendingCleanup = nil }
        host.persistJobs()
        do {
            try await host.flushJobPersistence()
        } catch {
            host.showAlert("清理結果待核對", "請重試儲存，重新開啟後再核對剩餘目錄。")
            return (remove.count, deleted)
        }
        host.showAlert(
            "清理結果",
            "已移除 \(remove.count) 筆紀錄、清理 \(deleted) 個目錄。保留 \(report.items.count - deleted) 個目錄，跳過 \(directories.count - deleted - failed) 個，失敗 \(failed) 個。"
        )
        return (remove.count, deleted)
    }

    private func persistRemovalIntent(remove: Set<UUID>, targets: [CleanupDirectory]) async -> Bool {
        guard let host else { return false }
        let oldJobs = host.jobs
        let oldRecent = host.recentJobs
        let oldIntent = pendingCleanup
        let intent = CleanupIntent(revision: host.persistenceRevision + 1, records: remove, remaining: targets)
        pendingCleanup = intent
        host.mutateJobs { $0.removeAll { remove.contains($0.id) } }
        host.mutateRecentJobs { $0.removeAll { remove.contains($0.id) } }
        let store = JobPersistenceStore(ledgerURL: paths.jobLedger, recentURL: paths.recentJobs)
        do {
            guard host.persistJobs() else { throw CocoaError(.fileWriteUnknown) }
            try await host.flushJobPersistence()
            let saved = try await Task.detached { try store.recover(repairOutputs: false) }.value
            guard saved?.pendingCleanup?.id == intent.id, !host.isTerminating, !Task.isCancelled else { throw CancellationError() }
            return true
        } catch {
            let saved = try? store.recover()
            if saved?.pendingCleanup?.id != intent.id {
                host.replaceJobsAndRecent(jobs: oldJobs, recentJobs: oldRecent)
                pendingCleanup = oldIntent
                host.persistJobs()
            }
            host.showAlert("已停止清理，保留復原資料", "請確認磁碟空間並重試儲存。")
            return false
        }
    }

    private func deleteApprovedDirectories(
        _ targets: [CleanupDirectory],
        items: [RecoveryScanItem],
        requireUnreferenced: Bool
    ) async -> (deleted: Int, failed: Int) {
        guard let host else { return (0, 0) }
        let scanPaths = paths
        let scanTemp = systemTempRoot
        var deleted = 0
        var failed = 0
        for target in targets {
            if host.isTerminating || Task.isCancelled { break }
            guard let item = items.first(where: { $0.directoryPath == target.path }),
                  plan([target], requireUnreferenced: requireUnreferenced).directories.contains(target)
            else {
                pendingCleanup?.remaining.removeAll { $0 == target }
                continue
            }
            let outcome = await Task.detached(priority: .utility) {
                RecoveryProtectionPolicy.deleteVerifiedDirectory(item, approved: target, paths: scanPaths, systemTempRoot: scanTemp)
            }.value
            if outcome == 1 {
                deleted += 1
                host.mutateJobs { JobStateMachine.clearDeletedRecoveryPath(target.path, in: &$0) }
            } else if outcome < 0 {
                failed += 1
            }
            pendingCleanup?.remaining.removeAll { $0 == target }
        }
        return (deleted, failed)
    }

    func protectedJobIDsForUnsuccessfulCleanup() -> Set<UUID> {
        guard let host else { return [] }
        return RecoveryProtectionPolicy.protectedJobIDsForUnsuccessfulCleanup(
            jobs: host.jobs,
            continuationInFlight: host.queueScheduler.continuationInFlight,
            authorizedContinuations: host.queueScheduler.authorizedContinuations,
            recoveryScanReport: recoveryScanReport
        )
    }

    func protectedRecoveryScope(for retainedJobs: [TranscriptionJob]) -> ProtectedRecoveryScope {
        RecoveryProtectionPolicy.protectedRecoveryScope(
            for: retainedJobs, paths: paths, systemTempRoot: systemTempRoot, fileManager: fileManager
        )
    }

    func isRecoveryDirectoryInUse(for job: TranscriptionJob) -> Bool {
        guard let host else { return false }
        return RecoveryProtectionPolicy.isRecoveryDirectoryInUse(
            for: job, in: host.jobs, continuationInFlight: host.queueScheduler.continuationInFlight
        )
    }

    func freezeRecovery(_ job: TranscriptionJob) -> Bool {
        discardDirectoryPreview()
        guard let path = job.failure?.recoveryDirectory else { return false }
        let report = RecoveryScanner.scan(paths: paths, fileManager: fileManager, systemTempRoot: systemTempRoot)
        let targetPath = URL(fileURLWithPath: path).standardizedFileURL.path
        let targets = report.items
            .filter { URL(fileURLWithPath: $0.directoryPath).standardizedFileURL.path == targetPath }
            .compactMap { CleanupDirectory($0, paths: paths, temp: systemTempRoot) }
        guard !targets.isEmpty else {
            host?.showAlert("已保留復原資料", "有本機分段或無法核對目錄，請在復原掃描查看。")
            return false
        }
        directoryPreview = (.job(job.id, path), targets)
        return true
    }

    func deleteRecovery(for job: TranscriptionJob) {
        guard let host, let path = job.failure?.recoveryDirectory else { return }
        if isRecoveryDirectoryInUse(for: job) {
            host.showAlert("復原資料使用中", "目前有佇列中或進行中的續跑工作正在使用此復原目錄，請等待完成或先取消續跑後再刪除。")
            return
        }
        guard StartupInventory.isManagedJobRecoveryDirectory(path, for: job, paths: paths) else {
            host.showAlert("拒絕刪除", "復原資料路徑不在 record-to-text 管理的範圍內。")
            return
        }
        commitDirectorySelection(.job(job.id, path))
    }

    func refreshRecoveryScan() {
        discardDirectoryPreview()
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
                for: item, paths: paths, fileManager: fileManager, systemTempRoot: systemTempRoot
            )
            NSWorkspace.shared.activateFileViewerSelecting([target])
        } catch {
            host?.showAlert("拒絕開啟", error.localizedDescription)
        }
    }

    func openRecoveryPartialTranscript(_ item: RecoveryScanItem) {
        guard let host else { return }
        if item.retention == .localCheckpoint {
            let scanPaths = paths
            let scanTemp = systemTempRoot
            let generation = recoveryScanGeneration
            Task { [weak self] in
                let text = await Task.detached(priority: .userInitiated) {
                    try? RecoveryScanner.localPartialText(item, paths: scanPaths, systemTempRoot: scanTemp)
                }.value
                guard let self, generation == self.recoveryScanGeneration,
                      self.isRecoveryScanPresented, self.host?.isTerminating != true
                else { return }
                if let text { self.partialPreview = PartialPreview(text: text) }
                else { self.host?.showAlert("分段無法讀取", "已保留復原資料，請重新掃描。") }
            }
            return
        }
        do {
            guard let partialURL = try StartupInventory.validatedPartialTranscriptURL(
                for: item, paths: paths, fileManager: fileManager, systemTempRoot: systemTempRoot
            ) else {
                host.showAlert("找不到部分稿", "此復原目錄內未找到 \(RecoveryScanner.partialTranscriptFileName)。")
                return
            }
            NSWorkspace.shared.open(partialURL)
        } catch {
            host.showAlert("拒絕開啟部分稿", error.localizedDescription)
        }
    }

    func requestDeleteRecoveryScanItem(_ item: RecoveryScanItem) {
        discardDirectoryPreview()
        guard let target = CleanupDirectory(item, paths: paths, temp: systemTempRoot) else {
            host?.showAlert("無法核對復原資料", "請重新掃描後再選擇要刪除的目錄。")
            return
        }
        directoryPreview = (.scanItem(item.directoryPath), [target])
        recoveryItemPendingDeletion = item
    }

    func cancelDeleteRecoveryScanItem() {
        if recoveryItemPendingDeletion != nil { discardDirectoryPreview() }
    }

    func confirmDeleteRecoveryScanItem() {
        guard let host, let item = recoveryItemPendingDeletion else { return }
        recoveryItemPendingDeletion = nil
        let activeJobs = host.jobs.filter { !$0.stage.isTerminal || host.queueScheduler.continuationInFlight.contains($0.id) }
        if RecoveryProtectionPolicy.isRecoveryItemProtected(item, scope: protectedRecoveryScope(for: activeJobs)) {
            discardDirectoryPreview()
            host.showAlert("復原資料使用中", "此復原目錄目前正由佇列中或進行中的工作引用，無法刪除。")
            return
        }
        commitDirectorySelection(.scanItem(item.directoryPath))
    }

    func requestBulkCleanupNonRecoverable() {
        discardDirectoryPreview()
        let candidates = (recoveryScanReport?.items ?? [])
            .filter { $0.kind != .recoverable && $0.retention == nil }
            .compactMap { CleanupDirectory($0, paths: paths, temp: systemTempRoot) }
            .filter { !$0.partial }
        let targets = plan(candidates, requireUnreferenced: true).directories
        guard !targets.isEmpty else {
            host?.showAlert("沒有可清除的目錄", "已保留部分稿、使用中或無法核對的項目。")
            return
        }
        directoryPreview = (.nonRecoverable, targets)
        isBulkCleanupConfirmationPresented = true
    }

    func confirmBulkCleanupNonRecoverable() { commitDirectorySelection(.nonRecoverable) }

    private func commitDirectorySelection(_ action: DirectoryAction) {
        guard let preview = directoryPreview, preview.action == action else { return }
        discardDirectoryPreview()
        let orphansOnly = action == .nonRecoverable
        let frozen = plan(preview.targets, requireUnreferenced: orphansOnly)
        guard !frozen.directories.isEmpty else {
            host?.showAlert("已保留復原資料", "工作引用或保護範圍已變更，請重新掃描。")
            return
        }
        Task { [weak self] in
            _ = await self?.commitRemoval(
                frozen: frozen, ids: [], directories: frozen.directories, requireUnreferenced: orphansOnly
            )
        }
    }

    func requeueRecoverableSource(_ item: RecoveryScanItem) {
        guard let host, !isUnsuccessfulCleanupRunning, item.kind == .recoverable else { return }
        guard let sourcePath = item.sourcePath, !sourcePath.isEmpty else {
            host.showAlert("無法重新加入", "這筆復原資料沒有記錄來源音檔路徑。")
            return
        }
        let url = URL(fileURLWithPath: sourcePath)
        guard fileManager.fileExists(atPath: url.path) else {
            host.showAlert("來源音檔不存在", "找不到：\(sourcePath)\n可先在 Finder 顯示復原資料，或重新選擇原始音檔。")
            return
        }
        isRecoveryScanPresented = false
        host.enqueueValidatedJobs([(url: url, sourceSlice: item.sourceSlice)])
    }

    func runRecoveryScan(presentIfNonEmpty: Bool) {
        guard let host, !isPreparingUnsuccessfulCleanup else { return }
        let excluded = StartupInventory.recoveryScanExcludedPaths(
            jobs: host.jobs, paths: paths, includeCompletedAncestors: presentIfNonEmpty
        )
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
                    activeRecoveryDirectoryPaths: excluded.active,
                    completedAncestorDirectoryPaths: excluded.completedAncestors,
                    fileManager: FileManager(),
                    systemTempRoot: scanSystemTemp
                )
            }.value
            guard let self, !Task.isCancelled, generation == self.recoveryScanGeneration else { return }
            self.recoveryScanReport = scannedReport
            self.isRecoveryScanRunning = false
        }
    }
}
