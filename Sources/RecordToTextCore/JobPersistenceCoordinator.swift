import Foundation

public struct PersistenceSnapshot: Codable, Sendable {
    public static let currentSchemaVersion = 1

    public var pendingCleanup: CleanupIntent?
    public var schemaVersion = PersistenceSnapshot.currentSchemaVersion
    public let revision: UInt64
    public var jobs: [TranscriptionJob]
    public var recentJobs: [RecentJobSummary]
    public let recentHistoryLimit: Int
    public var timestamp = Date()
    public init(revision: UInt64, jobs: [TranscriptionJob], recentJobs: [RecentJobSummary], recentHistoryLimit: Int) {
        self.revision = revision; self.jobs = jobs; self.recentJobs = recentJobs
        self.recentHistoryLimit = recentHistoryLimit
    }
    public func canonical() -> Self {
        var copy = self
        let terminal = jobs.filter { $0.stage.isTerminal }.map(RecentJobSummary.init(job:))
        let ids = Set(terminal.map(\.id))
        copy.recentJobs = JobRetentionPolicy.recentSummaries(
            recentJobs.filter { !ids.contains($0.id) } + terminal, limit: recentHistoryLimit)
        copy.jobs = JobRetentionPolicy.ledgerJobs(jobs, terminalHistoryLimit: recentHistoryLimit)
        return copy
    }
}

/// Called only on the coordinator's serial I/O queue (or once during startup).
/// `job-journal.json` is the single authoritative persisted job store.
public final class JobPersistenceStore: @unchecked Sendable {
    public let journalURL: URL
    private let checkpoint: ((String) throws -> Void)?

    public init(journalURL: URL, checkpoint: ((String) throws -> Void)? = nil) {
        self.journalURL = journalURL
        self.checkpoint = checkpoint
    }

    public convenience init(paths: ApplicationPaths, checkpoint: ((String) throws -> Void)? = nil) {
        self.init(journalURL: paths.jobJournal, checkpoint: checkpoint)
    }

    public convenience init(ledgerURL: URL, recentURL: URL, checkpoint: ((String) throws -> Void)? = nil) {
        _ = recentURL
        self.init(
            journalURL: ledgerURL.deletingLastPathComponent().appendingPathComponent("job-journal.json"),
            checkpoint: checkpoint
        )
    }

    public func write(_ input: PersistenceSnapshot) throws {
        let snapshot = input.canonical()
        try checkpoint?("beforeJournal")
        try JSONRepository<PersistenceSnapshot>(url: journalURL).save(snapshot) { stage in
            try self.checkpoint?("journal-\(stage)")
        }
        try checkpoint?("afterJournal")
    }

    public func recover() throws -> PersistenceSnapshot? {
        guard FileManager.default.fileExists(atPath: journalURL.path) else { return nil }
        let rawData = try Data(contentsOf: journalURL)
        if let object = try? JSONSerialization.jsonObject(with: rawData) as? [String: Any],
           let rawVersion = object["schemaVersion"]
        {
            guard let version = rawVersion as? Int,
                  (1...PersistenceSnapshot.currentSchemaVersion).contains(version)
            else {
                throw CloudResumeCheckpointError.incompatibleRecovery(
                    "不支援 \(journalURL.lastPathComponent) 資料版本，已停止寫入。"
                )
            }
        }
        let snapshot = try JSONRepository<PersistenceSnapshot>(url: journalURL).load(
            default: PersistenceSnapshot(revision: 0, jobs: [], recentJobs: [], recentHistoryLimit: 0)
        )
        guard (1...PersistenceSnapshot.currentSchemaVersion).contains(snapshot.schemaVersion) else {
            throw CloudResumeCheckpointError.incompatibleRecovery(
                "不支援 \(journalURL.lastPathComponent) 資料版本，已停止寫入。"
            )
        }
        return snapshot
    }
}

public actor JobPersistenceCoordinator {
    public enum Urgency: Sendable { case coalescible, critical }
    public struct DurableReceipt: Sendable { public let revision: UInt64 }
    public struct Status: Sendable {
        public let lastDurableRevision: UInt64
        public let pendingRevision: UInt64?
        public let error: String?
    }
    private let queue = DispatchQueue(label: "record-to-text.job-persistence", qos: .utility)
    private let writer: @Sendable (PersistenceSnapshot) throws -> Void
    private var pending: PersistenceSnapshot?
    private var writingRevision: UInt64?
    private var lastDurableRevision: UInt64
    private var lastError: String?
    private var scheduled: Task<Void, Never>?
    private var firstPendingAt: ContinuousClock.Instant?
    private var failures = 0
    private var waiters: [(revision: UInt64, continuation: CheckedContinuation<Void, Error>, id: UUID)] = []
    private let observer: (@Sendable (Status) -> Void)?
    public init(initialRevision: UInt64 = 0, writer: @escaping @Sendable (PersistenceSnapshot) throws -> Void,
                observer: (@Sendable (Status) -> Void)? = nil) {
        lastDurableRevision = initialRevision; self.writer = writer; self.observer = observer
    }
    public var status: Status {
        Status(lastDurableRevision: lastDurableRevision, pendingRevision: pending?.revision ?? writingRevision, error: lastError)
    }
    public func submit(_ snapshot: PersistenceSnapshot, urgency: Urgency) {
        guard snapshot.revision > lastDurableRevision,
              snapshot.revision > (writingRevision ?? 0),
              snapshot.revision >= (pending?.revision ?? 0) else { return }
        pending = snapshot
        if firstPendingAt == nil { firstPendingAt = .now }
        if urgency == .critical { scheduled?.cancel(); scheduled = nil; startWrite() }
        else if writingRevision == nil {
            scheduled?.cancel()
            let delay = min(Duration.milliseconds(250), max(.zero, ContinuousClock.now.duration(to: firstPendingAt!.advanced(by: .seconds(1)))))
            schedule(after: delay)
        }
    }
    public func submitCritical(_ snapshot: PersistenceSnapshot) async throws -> DurableReceipt {
        submit(snapshot, urgency: .critical)
        try await flush(throughRevision: snapshot.revision)
        return DurableReceipt(revision: lastDurableRevision)
    }
    public func flush(throughRevision revision: UInt64) async throws {
        if lastDurableRevision >= revision { return }
        scheduled?.cancel(); scheduled = nil
        failures = 0
        let id = UUID()
        try await withTaskCancellationHandler {
            try Task.checkCancellation()
            try await withCheckedThrowingContinuation { continuation in
                waiters.append((revision, continuation, id))
                startWrite()
            }
        } onCancel: {
            Task { await self.cancelWaiter(id) }
        }
    }
    private func cancelWaiter(_ id: UUID) {
        guard let index = waiters.firstIndex(where: { $0.id == id }) else { return }
        waiters.remove(at: index).continuation.resume(throwing: CancellationError())
    }
    private func schedule(after delay: Duration) {
        scheduled = Task {
            do { try await Task.sleep(for: delay) } catch { return }
            self.startWrite()
        }
    }
    private func startWrite() {
        guard writingRevision == nil, let snapshot = pending else { return }
        pending = nil; firstPendingAt = nil; writingRevision = snapshot.revision
        let writer = writer
        queue.async {
            let result = Result { try writer(snapshot) }
            Task { await self.finished(snapshot, result: result) }
        }
    }
    private func finished(_ snapshot: PersistenceSnapshot, result: Result<Void, Error>) {
        writingRevision = nil
        switch result {
        case .success:
            lastDurableRevision = snapshot.revision; lastError = nil; failures = 0
            let ready = waiters.filter { $0.0 <= lastDurableRevision }
            waiters.removeAll { $0.0 <= lastDurableRevision }
            ready.forEach { $0.1.resume() }
            observer?(status)
            startWrite()
        case let .failure(error):
            if pending == nil { pending = snapshot }
            lastError = error.localizedDescription
            failures += 1
            observer?(status)
            if failures <= 3 { schedule(after: .seconds(1 << (failures - 1))) }
            else {
                let failed = waiters; waiters.removeAll()
                failed.forEach { $0.1.resume(throwing: error) }
            }
        }
    }
}

public enum JobRecoveryHelper {
    public struct StartupRepairResult {
        public let jobs: [TranscriptionJob]
        public let recentJobs: [RecentJobSummary]
        public let didInterruptJobs: Bool
    }

    public static func repairInterruptedJobsOnStartup(
        jobs inputJobs: [TranscriptionJob],
        recentJobs inputRecent: [RecentJobSummary],
        unresolvedLeaseIDs: Set<UUID>,
        paths: ApplicationPaths,
        fileManager: FileManager = .default
    ) -> StartupRepairResult {
        var jobs = inputJobs
        var summaries = inputRecent
        var didInterruptJobs = repairTerminalContinuations(&jobs)

        for index in jobs.indices where !jobs[index].stage.isTerminal {
            if jobs[index].stage == .queued { continue }
            repairNonTerminalJob(
                &jobs[index],
                unresolvedLeaseIDs: unresolvedLeaseIDs,
                paths: paths,
                fileManager: fileManager
            )
            let summary = RecentJobSummary(job: jobs[index])
            summaries.removeAll(where: { $0.id == summary.id })
            summaries.append(summary)
            didInterruptJobs = true
        }

        return StartupRepairResult(
            jobs: jobs,
            recentJobs: summaries,
            didInterruptJobs: didInterruptJobs
        )
    }

    private static func repairTerminalContinuations(_ jobs: inout [TranscriptionJob]) -> Bool {
        var changed = false
        for index in jobs.indices where jobs[index].stage.isTerminal {
            let job = jobs[index]
            if let childID = job.cloudContinuationID,
               let child = jobs.firstIndex(where: { $0.id == childID }),
               jobs[child].continuationParentJobID == nil
            {
                jobs[child].continuationParentJobID = job.id
                changed = true
            }
            let continuationNotStarted = job.cloudContinuationID.map { id in
                jobs.contains { $0.id == id && $0.stage == .queued }
            } == true
            if job.snapshot.backendType == .localQwen {
                if job.continuationPending == true {
                    jobs[index].continuationPending = false
                    changed = true
                }
                continue
            }
            if continuationNotStarted { jobs[index].continuationPending = true }
            if job.serviceRecovery?.state == .unknown || continuationNotStarted {
                jobs[index].serviceRecovery?.state = .paused
                jobs[index].serviceRecovery?.stopReason = .appRestarted
                changed = true
            }
            if job.networkRecovery?.state == .unknown || continuationNotStarted {
                jobs[index].networkRecovery?.state = .paused
                jobs[index].networkRecovery?.stopReason = .appRestarted
                changed = true
            }
        }
        return changed
    }

    private static func repairNonTerminalJob(
        _ job: inout TranscriptionJob,
        unresolvedLeaseIDs: Set<UUID>,
        paths: ApplicationPaths,
        fileManager: FileManager
    ) {
        let interruptedJob = job
        job.stage = .interrupted
        job.completedAt = Date()
        job.logLines.append("App 上次結束時工作尚未完成。")

        if interruptedJob.snapshot.backendType != .localQwen {
            if var service = interruptedJob.serviceRecovery {
                service.state = .paused
                service.stopReason = .appRestarted
                job.serviceRecovery = service
            } else {
                var recovery = interruptedJob.networkRecovery ?? CloudNetworkRecovery(
                    state: .paused,
                    waitedSeconds: 0,
                    remainingWaitSeconds: 300,
                    segmentIndex: 1,
                    segmentCount: 1,
                    completedSegmentCount: 0,
                    resultUnknown: true
                )
                recovery.state = .paused
                recovery.stopReason = .appRestarted
                if interruptedJob.snapshot.backendType == .openAI { recovery.resultUnknown = true }
                if unresolvedLeaseIDs.contains(interruptedJob.id) { job.unverifiedCheckpoint = true }
                job.networkRecovery = recovery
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
            job.failure = JobFailure(
                stage: .interrupted,
                userMessage: interruptedJob.snapshot.backendType == .openAI
                    ? OpenAIError.unknown.localizedDescription
                    : "上次雲端工作尚未完成，已保留工作；請手動重新嘗試或續跑。",
                technicalDetails: "Cloud job interrupted by app restart.",
                recoverable: true,
                recoveryDirectory: resolvedDirectory?.path,
                partialTranscriptPath: partialTranscriptPath
            )
        } else {
            let candidateDirectories: [URL] = [
                paths.managedTempRecoveryDirectory(at: interruptedJob.resumeFromRecoveryDirectory),
                paths.tempRecovery.appendingPathComponent(interruptedJob.id.uuidString, isDirectory: true)
            ].compactMap { $0 }
            if let directory = candidateDirectories.first(where: {
                LocalCheckpointValidator.containsUsableCheckpointV2(in: $0, fileManager: fileManager)
            }) {
                job.failure = JobFailure(
                    stage: .interrupted,
                    userMessage: "App 上次結束時 Qwen 工作尚未完成；已找到可驗證的 chunk checkpoint。",
                    technicalDetails: "Recovered local Qwen chunk checkpoint after interrupted app session.",
                    recoverable: true,
                    recoveryDirectory: directory.path,
                    partialTranscriptPath: nil
                )
                job.logLines.append("已找到本機 Qwen chunk checkpoint，可從已完成 chunk 續跑。")
            }
        }
    }

    public static func cancellationRecoveryFailure(
        jobID: UUID,
        paths: ApplicationPaths,
        fileManager: FileManager = .default,
        technicalDetails: String = "CancellationError",
        preferredRecoveryDirectory: String? = nil
    ) -> JobFailure? {
        let ownDirectory = paths.tempRecovery.appendingPathComponent(jobID.uuidString, isDirectory: true)
        let inheritedDirectory = paths.managedTempRecoveryDirectory(at: preferredRecoveryDirectory)
        var seen = Set<String>()
        let candidateDirectories = [ownDirectory, inheritedDirectory]
            .compactMap { $0 }
            .filter { seen.insert($0.standardizedFileURL.resolvingSymlinksInPath().path).inserted }

        let inheritedResolvedPath = inheritedDirectory?.standardizedFileURL.resolvingSymlinksInPath().path
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601

        for directory in candidateDirectories {
            let metadataURL = directory.appendingPathComponent(RecoveryScanner.recoveryJSONFileName)
            let manifestURL = directory.appendingPathComponent(RecoveryScanner.segmentManifestFileName)
            let partialURL = directory.appendingPathComponent(RecoveryScanner.partialTranscriptFileName)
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
                let metadata = try? decoder.decode(RecoveryScanner.RecoveryMetadata.self, from: metadataData),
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

    public static func localChunkRecoveryFailure(
        jobID: UUID,
        stage: TranscriptionStage,
        paths: ApplicationPaths,
        fileManager: FileManager = .default,
        technicalDetails: String,
        preferredRecoveryDirectory: String? = nil
    ) -> JobFailure? {
        let candidateDirectories: [URL] = [
            paths.managedTempRecoveryDirectory(at: preferredRecoveryDirectory),
            paths.tempRecovery.appendingPathComponent(jobID.uuidString, isDirectory: true)
        ].compactMap { $0 }
        guard let directory = candidateDirectories.first(where: {
            LocalCheckpointValidator.containsUsableCheckpointV2(in: $0, fileManager: fileManager)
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
}
