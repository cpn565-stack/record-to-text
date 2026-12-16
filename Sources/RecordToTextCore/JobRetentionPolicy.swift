import Foundation

public enum JobRetentionPolicy {
    public static func recentSummaries(
        _ summaries: [RecentJobSummary],
        limit: Int
    ) -> [RecentJobSummary] {
        let normalizedLimit = max(limit, 0)
        guard normalizedLimit > 0 else {
            return []
        }
        return summaries.enumerated()
            .sorted { lhs, rhs in
                let leftDate = summaryDate(lhs.element)
                let rightDate = summaryDate(rhs.element)
                if leftDate == rightDate {
                    return lhs.offset < rhs.offset
                }
                return leftDate < rightDate
            }
            .suffix(normalizedLimit)
            .map { $0.element }
    }

    public static func ledgerJobs(
        _ jobs: [TranscriptionJob],
        terminalHistoryLimit: Int,
        maximumLogLines: Int = 100
    ) -> [TranscriptionJob] {
        let durableIDs = Set(
            jobs.lazy
                .filter(isDurableAcrossRestarts)
                .map(\.id)
        )
        let retryableTerminal = jobs.filter {
            $0.stage.isTerminal
                && $0.stage != .completed
                && $0.stage != .interrupted
        }
        let terminalIDs = newestJobIDs(
            retryableTerminal,
            limit: terminalHistoryLimit
        )
        let retainedIDs = durableIDs.union(terminalIDs).union(continuationAncestorIDs(jobs))
        let logLimit = max(maximumLogLines, 0)

        return jobs.compactMap { job in
            guard retainedIDs.contains(job.id) else {
                return nil
            }
            var retained = job
            if retained.logLines.count > logLimit {
                retained.logLines = Array(retained.logLines.suffix(logLimit))
            }
            return retained
        }
    }

    public static func inMemoryJobs(
        _ jobs: [TranscriptionJob],
        terminalHistoryLimit: Int
    ) -> [TranscriptionJob] {
        let durableIDs = Set(
            jobs.lazy
                .filter(isDurableAcrossRestarts)
                .map(\.id)
        )
        let terminalHistory = jobs.filter {
            $0.stage.isTerminal && $0.stage != .interrupted && !$0.hasPendingGapRecovery
        }
        let terminalIDs = newestJobIDs(
            terminalHistory,
            limit: terminalHistoryLimit
        )
        let retainedIDs = durableIDs.union(terminalIDs).union(continuationAncestorIDs(jobs))
        return jobs.filter { retainedIDs.contains($0.id) }
    }

    public static func isDurableAcrossRestarts(
        _ job: TranscriptionJob
    ) -> Bool {
        !job.stage.isTerminal || job.stage == .interrupted || job.hasPendingGapRecovery || job.continuationPending == true ||
            (job.continuationParentJobID != nil && job.stage != .completed && job.continuationCompleted != true)
    }

    /// Preserve the route to a pending continuation even with history limit 0.
    /// Older ledgers may have only the forward networkContinuationJobID link.
    public static func continuationAncestorIDs(_ jobs: [TranscriptionJob]) -> Set<UUID> {
        var retained = Set(jobs.filter(isDurableAcrossRestarts).map(\.id))
        var ancestors = Set<UUID>()
        var changed = true
        while changed {
            changed = false
            for job in jobs {
                guard let child = job.cloudContinuationID, retained.contains(child) else { continue }
                ancestors.insert(job.id)
                if retained.insert(job.id).inserted { changed = true }
            }
        }
        return ancestors
    }

    private static func newestJobIDs(
        _ jobs: [TranscriptionJob],
        limit: Int
    ) -> Set<UUID> {
        let normalizedLimit = max(limit, 0)
        guard normalizedLimit > 0 else {
            return []
        }
        let newest = jobs.enumerated()
            .sorted { lhs, rhs in
                let leftDate = jobDate(lhs.element)
                let rightDate = jobDate(rhs.element)
                if leftDate == rightDate {
                    return lhs.offset < rhs.offset
                }
                return leftDate < rightDate
            }
            .suffix(normalizedLimit)
        return Set(newest.map { $0.element.id })
    }

    private static func jobDate(_ job: TranscriptionJob) -> Date {
        job.completedAt ?? job.startedAt ?? job.createdAt
    }

    private static func summaryDate(_ summary: RecentJobSummary) -> Date {
        summary.completedAt ?? summary.startedAt ?? .distantPast
    }

    public struct FileIntakePartition: Sendable {
        public let accepted: [URL]
        public let unsupported: [URL]
        public let duplicates: [URL]
    }

    public static func partitionIncomingAudioURLs(
        _ urls: [URL],
        existingJobs: [TranscriptionJob],
        allowingDuplicates: Bool
    ) -> FileIntakePartition {
        var accepted: [URL] = []
        var unsupported: [URL] = []
        var duplicates: [URL] = []
        var seenIncoming = Set<String>()
        let queuedPaths = Set(
            existingJobs
                .filter { !$0.stage.isTerminal }
                .map { $0.sourceURL.standardizedFileURL.resolvingSymlinksInPath().path }
        )
        for url in urls {
            let normalizedURL = url.standardizedFileURL
            let key = normalizedURL.resolvingSymlinksInPath().path
            let supported = normalizedURL.isFileURL
                && AudioProbeService.supportedExtensions.contains(normalizedURL.pathExtension.lowercased())
            guard supported else {
                unsupported.append(normalizedURL)
                continue
            }
            if !allowingDuplicates, queuedPaths.contains(key) || !seenIncoming.insert(key).inserted {
                duplicates.append(normalizedURL)
            } else {
                seenIncoming.insert(key)
                accepted.append(normalizedURL)
            }
        }
        return FileIntakePartition(accepted: accepted, unsupported: unsupported, duplicates: duplicates)
    }

    public static func buildQueuedJobs(
        entries: [(url: URL, sourceSlice: TranscriptionSourceSlice?)],
        batchSettings: AppSettings,
        currentSettings: AppSettings,
        prompt: PromptBuildResult,
        glossaryID: String?,
        glossaryName: String?,
        recordingContext: String,
        outputDirectory: String
    ) -> [TranscriptionJob] {
        entries.map { entry in
            let snapshot = JobSnapshot(
                engine: batchSettings.snapshotEngineConfiguration,
                glossaryID: glossaryID,
                glossaryName: glossaryName,
                terms: prompt.terms,
                prompt: prompt.prompt,
                termSources: prompt.sources,
                cloudRecordingContext: recordingContext,
                outputLocationMode: batchSettings.outputLocationMode,
                outputDirectory: outputDirectory,
                keepRawTranscript: batchSettings.keepRawTranscript,
                outputFilenameSuffix: batchSettings.resolvedOutputFilenameSuffix,
                rawFilenameSuffix: batchSettings.resolvedRawFilenameSuffix
            )
            var job = TranscriptionJob(
                sourcePath: entry.url.standardizedFileURL.path,
                snapshot: snapshot,
                sourceSlice: entry.sourceSlice
            )
            if let slice = entry.sourceSlice {
                job.logLines.append("來源切片：\(slice.displayName)，將依佇列順序逐段處理。")
            }
            if snapshot.backendType.recipient != currentSettings.backendType.recipient
                || snapshot.outputContract != snapshot.withEngineSettings(currentSettings).outputContract
            {
                job.keepQueuedEngine = true
            }
            return job
        }
    }

    public static func synchronizeQueuedEngineSettings(
        in jobs: inout [TranscriptionJob],
        settings: AppSettings,
        activeJobID: UUID?,
        approvedRoutes: Set<UUID>
    ) -> [UUID] {
        var changedIDs: [UUID] = []
        for index in jobs.indices where jobs[index].keepQueuedEngine != true
            && jobs[index].canUpdateQueuedEngine(activeJobID: activeJobID)
        {
            let previous = jobs[index].snapshot
            var next = previous.withEngineSettings(settings)
            if previous.backendType == .openAI, previous.openAI.mode == .deep,
               next.backendType == .openAI, next.openAI.mode == .deep
            {
                next.openAI.preserveAstraSettings(from: previous.openAI)
            }
            if previous.backendType.recipient != next.backendType.recipient
                || previous.outputContract != next.outputContract
            {
                guard approvedRoutes.contains(jobs[index].id) else { continue }
            }
            if previous != next {
                jobs[index].snapshot = next
                changedIDs.append(jobs[index].id)
            }
        }
        return changedIDs
    }

    public static func readableCompletedSummaries(
        jobs: [TranscriptionJob],
        recentJobs: [RecentJobSummary]
    ) -> [RecentJobSummary] {
        var seen = Set<UUID>()
        return (jobs.map(RecentJobSummary.init(job:)) + recentJobs)
            .filter { $0.stage == .completed && $0.outputPath != nil && seen.insert($0.id).inserted }
            .sorted { ($0.completedAt ?? .distantPast) > ($1.completedAt ?? .distantPast) }
    }

    public static func syncedRecentSummaries(
        jobs: [TranscriptionJob],
        recentJobs: [RecentJobSummary]
    ) -> [RecentJobSummary] {
        var terminal: [RecentJobSummary] = []
        terminal.reserveCapacity(jobs.count)
        var terminalIDs = Set<UUID>(minimumCapacity: jobs.count)
        for job in jobs where job.stage.isTerminal {
            terminal.append(RecentJobSummary(job: job))
            terminalIDs.insert(job.id)
        }
        return recentJobs.filter { !terminalIDs.contains($0.id) } + terminal
    }

    public struct IntakeContext {
        public var settings: AppSettings
        public let prompt: PromptBuildResult
        public let glossaryID: String?
        public let glossaryName: String?
        public let recordingContext: String

        public init(
            settings: AppSettings,
            prompt: PromptBuildResult,
            glossaryID: String?,
            glossaryName: String?,
            recordingContext: String
        ) {
            self.settings = settings
            self.prompt = prompt
            self.glossaryID = glossaryID
            self.glossaryName = glossaryName
            self.recordingContext = recordingContext
        }

        public mutating func synchronizeEngineSettings(from current: AppSettings) {
            settings.selectedModels = current.selectedModels
            settings.engine = current.engine
        }
    }

    public static func isCloudRouteSetting(_ keyPath: AnyKeyPath) -> Bool {
        let cloudRouteKeys: [AnyKeyPath] = [
            \AppSettings.backendType,
            \AppSettings.googleAIStudioModelID,
            \AppSettings.vertexAIModelID,
            \AppSettings.vertexAIProjectID,
            \AppSettings.vertexAILocation,
            \AppSettings.geminiThinkingLevel,
            \AppSettings.geminiThinkingLevelsByModel
        ]
        return cloudRouteKeys.contains(keyPath)
    }

    public static func jobsAffectedByRouteSwitch(
        jobs: [TranscriptionJob],
        activeJobID: UUID?,
        nextSettings: AppSettings
    ) -> [TranscriptionJob] {
        jobs.filter {
            $0.keepQueuedEngine != true
                && $0.canUpdateQueuedEngine(activeJobID: activeJobID)
                && (
                    $0.snapshot.backendType.recipient != nextSettings.backendType.recipient
                        || ($0.snapshot.backendType == .openAI && $0.snapshot.openAI.mode != nextSettings.openAI.mode)
                )
        }
    }
}
