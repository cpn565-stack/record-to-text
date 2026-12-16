import Foundation

/// Never persists transcript bytes, a scan report, or a fresh authorization.
public struct CleanupIntent: Codable, Sendable {
    public let id: UUID
    public let revision: UInt64
    public let records: Set<UUID>
    public var remaining: [CleanupDirectory]
    public init(revision: UInt64, records: Set<UUID>, remaining: [CleanupDirectory]) {
        id = UUID()
        self.revision = revision
        self.records = records
        self.remaining = remaining
    }
}

public struct CleanupDirectory: Codable, Equatable, Sendable {
    public let path: String
    public let jobID: UUID
    public let kind: RecoveryItemKind
    public let digest: String
    public let partial: Bool

    public init?(_ item: RecoveryScanItem, paths: ApplicationPaths, temp: URL?) {
        let fm = FileManager.default
        guard item.retention == nil,
              let dir = try? RecoveryScanner.validatedManagedJobDirectory(for: item, paths: paths,
                fileManager: fm, systemTempRoot: temp),
              let id = UUID(uuidString: dir.lastPathComponent),
              id == item.jobID,
              (try? URL(fileURLWithPath: item.directoryPath).resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink) == false
        else { return nil }
        var fragments = [String]()
        var hasText = item.hasPartialTranscript
        func visit(_ url: URL, depth: Int) throws {
            let attrs = try fm.attributesOfItem(atPath: url.path)
            guard depth < 10, let inode = attrs[.systemFileNumber], let device = attrs[.systemNumber],
                  let type = attrs[.type] as? FileAttributeType else { throw CocoaError(.fileReadUnknown) }
            guard !RecoveryScanner.isCheckpointEntry(url.lastPathComponent),
                  url.lastPathComponent != PrivateJobLease.name else { throw CocoaError(.fileReadNoPermission) }
            fragments.append("\(device):\(inode):\(try LocalSourceVerification.attributeSignature(of: url)):\(url.lastPathComponent)")
            switch type {
            case .typeDirectory:
                for name in try fm.contentsOfDirectory(atPath: url.path).sorted() {
                    try visit(url.appendingPathComponent(name), depth: depth + 1)
                }
            case .typeRegular:
                guard (attrs[.referenceCount] as? NSNumber)?.intValue == 1 else { throw CocoaError(.fileReadNoPermission) }
                if url.pathExtension.lowercased() == "txt" { hasText = true }
                if ["json", "txt", "jsonl"].contains(url.pathExtension) {
                    fragments.append(try FileIntegrity.sha256(of: url))
                }
            default: throw CocoaError(.fileReadUnknown)
            }
        }
        do { try visit(dir, depth: 0) } catch { return nil }
        path = item.directoryPath
        jobID = id
        kind = item.kind
        digest = LocalDigest.sha256(fragments.joined(separator: "\u{0}"))
        partial = hasText
    }
}

public struct ProtectedRecoveryScope: Sendable {
    public let jobIDs: Set<UUID>
    public let standardizedPaths: Set<String>

    public init(jobIDs: Set<UUID>, standardizedPaths: Set<String>) {
        self.jobIDs = jobIDs
        self.standardizedPaths = standardizedPaths
    }
}

public enum RecoveryProtectionPolicy {
    public static func normalizedDirectoryPaths(_ rawPath: String?) -> Set<String> {
        guard let rawPath, !rawPath.isEmpty else { return [] }
        let url = URL(fileURLWithPath: rawPath, isDirectory: true).standardizedFileURL
        return [url.path, url.resolvingSymlinksInPath().path]
    }

    public static func linkedJobIDs(from seeds: Set<UUID>, in jobs: [TranscriptionJob]) -> Set<UUID> {
        var ids = seeds
        var count = -1
        while count != ids.count {
            count = ids.count
            for job in jobs {
                let family = [
                    job.id,
                    job.continuationParentJobID,
                    job.continuationJobID,
                    job.networkContinuationJobID,
                    job.checkpointOwnerID,
                    job.resumeFromRecoveryDirectory.flatMap { UUID(uuidString: URL(fileURLWithPath: $0).lastPathComponent) },
                    job.failure?.recoveryDirectory.flatMap { UUID(uuidString: URL(fileURLWithPath: $0).lastPathComponent) }
                ].compactMap { $0 }
                if !ids.isDisjoint(with: family) { ids.formUnion(family) }
            }
        }
        return ids
    }

    public static func protectedJobIDsForUnsuccessfulCleanup(
        jobs: [TranscriptionJob],
        continuationInFlight: Set<UUID>,
        authorizedContinuations: Set<UUID>,
        recoveryScanReport: RecoveryScanReport?
    ) -> Set<UUID> {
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
            if !retained.isEmpty { protected.formUnion(linkedJobIDs(from: retained, in: jobs)) }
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

    public static func protectedRecoveryScope(
        for retainedJobs: [TranscriptionJob],
        paths: ApplicationPaths,
        systemTempRoot: URL?,
        fileManager: FileManager = .default
    ) -> ProtectedRecoveryScope {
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

    public static func isRecoveryItemProtected(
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

    public static func isRecoveryDirectoryInUse(
        for job: TranscriptionJob,
        in jobs: [TranscriptionJob],
        continuationInFlight: Set<UUID>
    ) -> Bool {
        if continuationInFlight.contains(job.id) { return true }
        let candidatePaths = normalizedDirectoryPaths(job.failure?.recoveryDirectory)
        return jobs.contains { other in
            guard !other.stage.isTerminal else { return false }
            if other.id == job.id { return true }
            guard !candidatePaths.isEmpty else { return false }
            let otherResumePaths = normalizedDirectoryPaths(other.resumeFromRecoveryDirectory)
            return !candidatePaths.isDisjoint(with: otherResumePaths)
        }
    }

    public static func filterAllowedDirectories(
        _ directories: [CleanupDirectory],
        jobs: [TranscriptionJob],
        recentJobs: [RecentJobSummary],
        protectedJobIDs: Set<UUID>,
        requireUnreferenced: Bool,
        paths: ApplicationPaths,
        systemTempRoot: URL?,
        fileManager: FileManager = .default
    ) -> [CleanupDirectory] {
        let scope = protectedRecoveryScope(
            for: jobs.filter { requireUnreferenced || protectedJobIDs.contains($0.id) },
            paths: paths,
            systemTempRoot: systemTempRoot,
            fileManager: fileManager
        )
        let references = Set(jobs.flatMap { job in
            [
                job.checkpointOwnerID,
                job.continuationParentJobID,
                job.continuationJobID,
                job.networkContinuationJobID,
                job.resumeFromRecoveryDirectory.flatMap { UUID(uuidString: URL(fileURLWithPath: $0).lastPathComponent) }
            ].compactMap { $0 }
        })
        let excluded = (
            jobs.flatMap { [$0.sourcePath, $0.outputPath, $0.rawOutputPath].compactMap { $0 } }
                + recentJobs.flatMap { [$0.sourcePath, $0.outputPath].compactMap { $0 } }
        ).map { URL(fileURLWithPath: $0).standardizedFileURL.resolvingSymlinksInPath().path }

        return directories.filter { entry in
            let path = URL(fileURLWithPath: entry.path).resolvingSymlinksInPath().path
            return !references.contains(entry.jobID)
                && !scope.jobIDs.contains(entry.jobID)
                && !scope.standardizedPaths.contains(path)
                && !excluded.contains(where: { $0.hasPrefix(path + "/") })
        }
    }

    public static func isUnsuccessfulStage(_ stage: TranscriptionStage) -> Bool {
        stage == .failed || stage == .cancelled || stage == .interrupted
    }

    public struct CleanupTargetSets: Sendable {
        public let liveIDs: Set<UUID>
        public let recentIDs: Set<UUID>
        public let pausedIDs: Set<UUID>

        public init(liveIDs: Set<UUID>, recentIDs: Set<UUID>, pausedIDs: Set<UUID>) {
            self.liveIDs = liveIDs
            self.recentIDs = recentIDs
            self.pausedIDs = pausedIDs
        }

        public var recordCount: Int { liveIDs.union(recentIDs).count }
    }

    public static func finishedCleanupTargets(
        jobs: [TranscriptionJob],
        recentJobs: [RecentJobSummary],
        continuationInFlight: Set<UUID>
    ) -> CleanupTargetSets {
        let protected = JobRetentionPolicy.continuationAncestorIDs(jobs).union(continuationInFlight)
        let liveIDs = Set(jobs.filter { $0.stage.isTerminal && !protected.contains($0.id) }.map(\.id))
        let retainedTerminalIDs = Set(jobs.filter { $0.stage.isTerminal && protected.contains($0.id) }.map(\.id))
        return CleanupTargetSets(
            liveIDs: liveIDs,
            recentIDs: Set(recentJobs.map(\.id)).subtracting(retainedTerminalIDs),
            pausedIDs: Set(jobs.filter { liveIDs.contains($0.id) && $0.isCloudRecoveryPaused }.map(\.id))
        )
    }

    public static func unsuccessfulCleanupTargets(
        jobs: [TranscriptionJob],
        recentJobs: [RecentJobSummary],
        protectedJobIDs: Set<UUID>
    ) -> CleanupTargetSets {
        let liveIDs = Set(jobs.filter { !protectedJobIDs.contains($0.id) }.map(\.id))
        return CleanupTargetSets(
            liveIDs: liveIDs,
            recentIDs: Set(recentJobs.filter {
                !protectedJobIDs.contains($0.id) && isUnsuccessfulStage($0.stage)
            }.map(\.id)),
            pausedIDs: Set(jobs.filter { liveIDs.contains($0.id) && $0.isCloudRecoveryPaused }.map(\.id))
        )
    }

    public static func resolveValidRemovalBatch(
        frozenJobs: [TranscriptionJob],
        frozenRecent: [RecentJobSummary],
        currentJobs: [TranscriptionJob],
        currentRecent: [RecentJobSummary],
        ids: Set<UUID>,
        directories: [CleanupDirectory],
        items: [RecoveryScanItem],
        latestTargets: CleanupTargetSets,
        latestDirectories: [CleanupDirectory]
    ) -> (remove: Set<UUID>, targets: [CleanupDirectory]) {
        let allowed = latestTargets.liveIDs.union(latestTargets.recentIDs)
        var changed = Set(directories.filter { !latestDirectories.contains($0) }.map(\.jobID))
        for item in items where !directories.contains(where: { $0.path == item.directoryPath }) {
            if let id = item.jobID { changed.insert(id) }
        }
        for id in ids where !allowed.contains(id)
            || frozenJobs.first(where: { $0.id == id }) != currentJobs.first(where: { $0.id == id })
            || frozenRecent.first(where: { $0.id == id }) != currentRecent.first(where: { $0.id == id })
        {
            changed.insert(id)
        }
        changed = linkedJobIDs(from: changed, in: currentJobs)
        let remove = ids.subtracting(changed)
        let targets = directories.filter { !changed.contains($0.jobID) && latestDirectories.contains($0) }
        return (remove, targets)
    }

    public static func cleanupDisplayNames(
        selectedIDs: Set<UUID>,
        selectedDirectories: [CleanupDirectory],
        jobs: [TranscriptionJob],
        recentJobs: [RecentJobSummary]
    ) -> [String] {
        let names = jobs.filter { selectedIDs.contains($0.id) }.map(\.displayName)
        let archivedNames = recentJobs
            .filter { entry in selectedIDs.contains(entry.id) && !jobs.contains { $0.id == entry.id } }
            .map(\.displayName)
        let dirNames = selectedDirectories.map {
            URL(fileURLWithPath: $0.path).lastPathComponent + ($0.partial ? " · 部分稿" : "")
        }
        return names + archivedNames + dirNames
    }

    public static func deleteVerifiedDirectory(
        _ item: RecoveryScanItem,
        approved target: CleanupDirectory,
        paths: ApplicationPaths,
        systemTempRoot: URL?
    ) -> Int {
        guard CleanupDirectory(item, paths: paths, temp: systemTempRoot) == target else { return 0 }
        do {
            try RecoveryScanner.deleteItem(
                item,
                paths: paths,
                fileManager: FileManager(),
                systemTempRoot: systemTempRoot,
                approved: target
            )
            return 1
        } catch {
            return -1
        }
    }
}
