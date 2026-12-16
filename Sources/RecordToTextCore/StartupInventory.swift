import Foundation

public struct ModelCacheInventory: Equatable, Sendable {
    public let isAppManagedModelAvailable: Bool
    public let isDefaultCacheModelAvailable: Bool

    public init(
        isAppManagedModelAvailable: Bool,
        isDefaultCacheModelAvailable: Bool
    ) {
        self.isAppManagedModelAvailable = isAppManagedModelAvailable
        self.isDefaultCacheModelAvailable = isDefaultCacheModelAvailable
    }
}

/// Filesystem inventory used after the first App frame.
///
/// These operations are synchronous by design so callers can choose their own
/// executor. The App runs them in utility-priority detached tasks and only
/// publishes the finished value on the main actor.
public enum StartupInventory {
    public static func modelCache(
        modelID: String,
        revision: String?,
        modelsDirectory: URL,
        fileManager: FileManager = .default
    ) -> ModelCacheInventory {
        ModelCacheInventory(
            isAppManagedModelAvailable: ModelCache.isDownloaded(
                modelID: modelID,
                revision: revision,
                modelsDirectory: modelsDirectory,
                fileManager: fileManager
            ),
            isDefaultCacheModelAvailable:
                ModelCache.isDownloadedInDefaultCache(
                    modelID: modelID,
                    revision: revision,
                    fileManager: fileManager
                )
        )
    }

    public static func recoveryReport(
        paths: ApplicationPaths,
        activeRecoveryDirectoryPaths: Set<String>,
        completedAncestorDirectoryPaths: Set<String> = [],
        fileManager: FileManager = .default,
        systemTempRoot: URL? = nil
    ) -> RecoveryScanReport {
        excludingActiveRecoveryDirectories(
            from: RecoveryScanner.scan(
                paths: paths,
                fileManager: fileManager,
                systemTempRoot: systemTempRoot
            ),
            activeRecoveryDirectoryPaths: activeRecoveryDirectoryPaths.union(
                completedAncestorDirectoryPaths
            )
        )
    }

    public static func excludingActiveRecoveryDirectories(
        from report: RecoveryScanReport,
        activeRecoveryDirectoryPaths: Set<String>
    ) -> RecoveryScanReport {
        guard !activeRecoveryDirectoryPaths.isEmpty else {
            return report
        }
        var normalizedExcluded = Set<String>()
        for rawPath in activeRecoveryDirectoryPaths where !rawPath.isEmpty {
            let url = URL(fileURLWithPath: rawPath, isDirectory: true).standardizedFileURL
            normalizedExcluded.insert(url.path)
            normalizedExcluded.insert(url.resolvingSymlinksInPath().path)
        }
        return RecoveryScanReport(
            scannedAt: report.scannedAt,
            systemTempRoot: report.systemTempRoot,
            tempRecoveryRoot: report.tempRecoveryRoot,
            items: report.items.filter { item in
                guard item.location == .tempRecovery else {
                    return true
                }
                let url = URL(
                    fileURLWithPath: item.directoryPath,
                    isDirectory: true
                ).standardizedFileURL
                return !normalizedExcluded.contains(url.path)
                    && !normalizedExcluded.contains(url.resolvingSymlinksInPath().path)
            },
            ignoredNonUUIDDirectoryCount:
                report.ignoredNonUUIDDirectoryCount
        )
    }

    public static func recoverySummaryMessage(for report: RecoveryScanReport?) -> String? {
        guard let report else { return nil }
        var seen = Set<String>()
        var partial = 0
        var requeue = 0
        var other = 0
        for item in report.items.sorted(by: { $0.hasPartialTranscript && !$1.hasPartialTranscript }) {
            guard seen.insert(item.jobID?.uuidString ?? item.directoryPath).inserted else { continue }
            if item.hasPartialTranscript {
                partial += 1
            } else if item.kind == .recoverable && item.sourcePath != nil {
                requeue += 1
            } else {
                other += 1
            }
        }
        let parts = [
            partial > 0 ? "有 \(partial) 份部分稿可取回" : nil,
            requeue > 0 ? "\(requeue) 筆可重新加入" : nil,
            other > 0 ? "\(other) 個暫存目錄" : nil
        ].compactMap { $0 }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }

    public static func recoveryScanExcludedPaths(
        jobs: [TranscriptionJob],
        paths: ApplicationPaths,
        includeCompletedAncestors: Bool
    ) -> (active: Set<String>, completedAncestors: Set<String>) {
        let active = Set(
            jobs.lazy.filter { !$0.stage.isTerminal }.map { job in
                if let resumedDirectory = job.resumeFromRecoveryDirectory {
                    return URL(fileURLWithPath: resumedDirectory, isDirectory: true).standardizedFileURL.path
                }
                return paths.tempRecovery
                    .appendingPathComponent(job.id.uuidString, isDirectory: true)
                    .standardizedFileURL.path
            }
        )
        guard includeCompletedAncestors else { return (active, []) }
        var completedPaths = Set<String>()
        for job in jobs where job.continuationCompleted == true {
            let defaultDir = paths.tempRecovery
                .appendingPathComponent(job.id.uuidString, isDirectory: true)
                .standardizedFileURL
            completedPaths.insert(defaultDir.path)
            completedPaths.insert(defaultDir.resolvingSymlinksInPath().path)
            if let explicitDir = job.failure?.recoveryDirectory, !explicitDir.isEmpty {
                let url = URL(fileURLWithPath: explicitDir, isDirectory: true).standardizedFileURL
                completedPaths.insert(url.path)
                completedPaths.insert(url.resolvingSymlinksInPath().path)
            }
        }
        return (active, completedPaths)
    }

    public static func isManagedJobRecoveryDirectory(
        _ path: String,
        for job: TranscriptionJob,
        paths: ApplicationPaths
    ) -> Bool {
        let root = paths.tempRecovery.standardizedFileURL.resolvingSymlinksInPath()
        let target = URL(fileURLWithPath: path, isDirectory: true)
            .standardizedFileURL
            .resolvingSymlinksInPath()
        let inherited = paths.managedTempRecoveryDirectory(at: job.resumeFromRecoveryDirectory)
        return target.deletingLastPathComponent().path == root.path
            && (target.lastPathComponent == job.id.uuidString || inherited?.path == target.path)
    }

    public static func validatedPartialTranscriptURL(
        for item: RecoveryScanItem,
        paths: ApplicationPaths,
        fileManager: FileManager = .default,
        systemTempRoot: URL? = nil
    ) throws -> URL? {
        let targetDir = try RecoveryScanner.validatedManagedJobDirectory(
            for: item,
            paths: paths,
            fileManager: fileManager,
            systemTempRoot: systemTempRoot
        )
        let partialURL = targetDir.appendingPathComponent(RecoveryScanner.partialTranscriptFileName)
        guard (try? fileManager.attributesOfItem(atPath: partialURL.path)[.type] as? FileAttributeType) == .typeRegular else {
            return nil
        }
        return partialURL
    }

    public struct PersistedStartupState {
        public let settings: AppSettings
        public let glossaries: GlossaryCollection
        public let jobs: [TranscriptionJob]
        public let recentJobs: [RecentJobSummary]
        public let pendingCleanup: CleanupIntent?
        public let revision: UInt64
        public let settingsBlocked: Bool
        public let glossariesBlocked: Bool
        public let jobsBlocked: Bool
        public let jobsFailure: String?
        public let jobError: String?
        public let legacySettingsAPIKey: String?
        public let legacyLedgerAPIKey: String?
        public let messages: [String]
        public let needsPersist: Bool
    }

    public static func loadPersistedState(
        paths: ApplicationPaths,
        systemTempRoot: URL?,
        fileManager: FileManager = .default,
        settingsRepository: JSONRepository<AppSettings>,
        glossaryRepository: JSONRepository<GlossaryCollection>
    ) -> PersistedStartupState {
        var messages: [String] = []
        do { try paths.createDirectories(fileManager: fileManager) }
        catch { messages.append("無法建立 App 資料夾：\(error.localizedDescription)") }
        OpenAIAudio.sweep(paths)

        var upgradeBlocked = false
        var jobsFailure: String?
        do { try UpgradeGuard.prepare(paths) } catch {
            upgradeBlocked = true
            jobsFailure = error.localizedDescription
            messages.append("保留資料，已停用轉錄及寫入。" + error.localizedDescription)
        }

        let settingsOutcome = LenientCollectionLoader.loadOrQuarantine(
            from: settingsRepository, default: AppSettings.defaultValue(fileManager: fileManager),
            label: "設定檔", writeTargetLabel: "設定", fallbackDescription: "改用預設值",
            alreadyBlocked: upgradeBlocked, fileManager: fileManager
        )
        var loadedSettings = settingsOutcome.value
        if let msg = settingsOutcome.diagnosticMessage { messages.append(msg) }

        let glossaryOutcome = LenientCollectionLoader.loadOrQuarantine(
            from: glossaryRepository, default: GlossaryCollection(),
            label: "詞庫", writeTargetLabel: "詞庫", fallbackDescription: "改用空白清單",
            alreadyBlocked: upgradeBlocked, fileManager: fileManager
        )
        if let msg = glossaryOutcome.diagnosticMessage { messages.append(msg) }

        let jobLoad = loadJobsFromJournalOrLegacy(
            paths: paths, upgradeBlocked: upgradeBlocked,
            initialFailure: jobsFailure, fileManager: fileManager
        )
        messages.append(contentsOf: jobLoad.messages)
        var loadedJobs = jobLoad.jobs

        let legacySettingsKey = normalizedAPIKey(loadedSettings.googleAIStudioAPIKey)
        let legacyLedgerKey = loadedJobs.lazy.compactMap { normalizedAPIKey($0.snapshot.googleAIStudioAPIKey) }.first
        loadedSettings.googleAIStudioAPIKey = legacySettingsKey ?? legacyLedgerKey

        let beforePub = loadedJobs
        var didRecoverPub = false
        do {
            loadedJobs = try OutputPublicationStore(paths: paths).recoverKnownJobs(loadedJobs)
            didRecoverPub = loadedJobs != beforePub
        } catch {
            messages.append("輸出發布紀錄核對失敗，已保留原檔：\(error.localizedDescription)")
        }

        let unresolved = jobLoad.blocked ? Set<UUID>() : PrivateJobLease.sweep(
            root: systemTempRoot ?? RecoveryScanner.systemTempJobsRoot(), paths: paths, jobs: loadedJobs
        )
        if !unresolved.isEmpty { messages.append("有未能重建的檢查點，請從復原掃描取回部分稿。") }

        let repaired = JobRecoveryHelper.repairInterruptedJobsOnStartup(
            jobs: loadedJobs, recentJobs: jobLoad.recentJobs,
            unresolvedLeaseIDs: unresolved, paths: paths, fileManager: fileManager
        )
        return PersistedStartupState(
            settings: loadedSettings, glossaries: glossaryOutcome.value,
            jobs: repaired.jobs, recentJobs: repaired.recentJobs,
            pendingCleanup: jobLoad.pendingCleanup, revision: jobLoad.revision,
            settingsBlocked: settingsOutcome.blocked, glossariesBlocked: glossaryOutcome.blocked,
            jobsBlocked: jobLoad.blocked, jobsFailure: jobLoad.failure, jobError: jobLoad.error,
            legacySettingsAPIKey: legacySettingsKey, legacyLedgerAPIKey: legacyLedgerKey,
            messages: messages, needsPersist: !jobLoad.blocked && (repaired.didInterruptJobs || didRecoverPub || jobLoad.migratedFromLegacy)
        )
    }

    private static func loadJobsFromJournalOrLegacy(
        paths: ApplicationPaths,
        upgradeBlocked: Bool,
        initialFailure: String?,
        fileManager: FileManager
    ) -> (
        jobs: [TranscriptionJob],
        recentJobs: [RecentJobSummary],
        pendingCleanup: CleanupIntent?,
        revision: UInt64,
        blocked: Bool,
        failure: String?,
        error: String?,
        messages: [String],
        migratedFromLegacy: Bool
    ) {
        var blocked = upgradeBlocked
        var failure = initialFailure
        var jobError: String?
        var messages: [String] = []
        var pendingCleanup: CleanupIntent?
        var revision: UInt64 = 0
        var recoveredJournal: PersistenceSnapshot?

        do {
            if blocked { throw CocoaError(.fileReadNoPermission) }
            recoveredJournal = try JobPersistenceStore(journalURL: paths.jobJournal).recover()
            pendingCleanup = recoveredJournal?.pendingCleanup
            revision = recoveredJournal?.revision ?? 0
        } catch {
            blocked = true
            failure = error.localizedDescription
            let message = "工作 journal 無法復原；已保留原始紀錄，停止覆寫：\(error.localizedDescription)"
            jobError = message
            messages.append(message)
        }

        if let recoveredJournal {
            return (recoveredJournal.jobs, recoveredJournal.recentJobs, pendingCleanup, revision, blocked, failure, jobError, messages, false)
        }
        guard !blocked else {
            return ([], [], pendingCleanup, revision, blocked, failure, jobError, messages, false)
        }
        let hasLegacyFiles = fileManager.fileExists(atPath: paths.jobLedger.path)
            || fileManager.fileExists(atPath: paths.recentJobs.path)
        guard hasLegacyFiles else {
            return ([], [], pendingCleanup, revision, blocked, failure, jobError, messages, false)
        }
        let recentOutcome = LenientCollectionLoader.loadRecentJobs(at: paths.recentJobs, fileManager: fileManager)
        if let msg = recentOutcome.diagnosticMessage { messages.append(msg) }
        let ledgerOutcome = LenientCollectionLoader.loadJobLedger(at: paths.jobLedger, fileManager: fileManager)
        if let msg = ledgerOutcome.diagnosticMessage { messages.append(msg) }
        return (ledgerOutcome.value.jobs, recentOutcome.value.jobs, pendingCleanup, revision, blocked, failure, jobError, messages, true)
    }

    private static func normalizedAPIKey(_ value: String?) -> String? {
        guard let trimmed = value?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else {
            return nil
        }
        return trimmed
    }
}
