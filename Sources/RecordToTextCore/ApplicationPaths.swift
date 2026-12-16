import Foundation

public struct ApplicationPaths: Equatable, Sendable {
    public let root: URL
    public let models: URL
    public let runtimes: URL
    public let logs: URL
    public let tempRecovery: URL
    public let turnIndexes: URL
    public let settings: URL
    public let glossaries: URL
    public let jobJournal: URL
    /// Legacy dual-file paths retained only for one-time startup migration and test fixtures.
    public let recentJobs: URL
    public let jobLedger: URL

    public init(root: URL) {
        self.root = root
        self.models = root.appendingPathComponent("Models", isDirectory: true)
        self.runtimes = root.appendingPathComponent("Runtimes", isDirectory: true)
        self.logs = root.appendingPathComponent("Logs", isDirectory: true)
        self.tempRecovery = root.appendingPathComponent("Temp-Recovery", isDirectory: true)
        self.turnIndexes = root.appendingPathComponent("Turn-Indexes", isDirectory: true)
        self.settings = root.appendingPathComponent("settings.json")
        self.glossaries = root.appendingPathComponent("glossaries.json")
        self.jobJournal = root.appendingPathComponent("job-journal.json")
        self.recentJobs = root.appendingPathComponent("recent-jobs.json")
        self.jobLedger = root.appendingPathComponent("job-ledger.json")
    }

    public static func live(fileManager: FileManager = .default) -> ApplicationPaths {
        let support = fileManager.urls(
            for: .applicationSupportDirectory,
            in: .userDomainMask
        ).first ?? fileManager.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support", isDirectory: true)

        return ApplicationPaths(
            root: support.appendingPathComponent("record-to-text", isDirectory: true)
        )
    }

    public func createDirectories(fileManager: FileManager = .default) throws {
        for directory in [root, models, runtimes, logs, tempRecovery] {
            try fileManager.createDirectory(
                at: directory,
                withIntermediateDirectories: true
            )
        }
        try fileManager.createDirectory(
            at: turnIndexes,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )
        try fileManager.setAttributes(
            [.posixPermissions: 0o700],
            ofItemAtPath: turnIndexes.path
        )
    }
}

public extension ApplicationPaths {
    /// Validates that `path` is a direct `<Temp-Recovery>/<UUID>` child managed by this app.
    func managedTempRecoveryDirectory(at path: String?) -> URL? {
        guard let path, !path.isEmpty else { return nil }
        let managedRoot = tempRecovery.standardizedFileURL.resolvingSymlinksInPath()
        let candidate = URL(fileURLWithPath: path, isDirectory: true)
            .standardizedFileURL
            .resolvingSymlinksInPath()
        guard candidate.deletingLastPathComponent().path == managedRoot.path,
              UUID(uuidString: candidate.lastPathComponent) != nil
        else {
            return nil
        }
        return tempRecovery.appendingPathComponent(candidate.lastPathComponent, isDirectory: true)
    }

    /// Resolves the best available cloud recovery directory for a job:
    /// prefers `explicitRecoveryPath` or `<Temp-Recovery>/<jobID>` when it contains
    /// `segment-manifest.json`, then falls back to `inheritedRecoveryPath` if valid and containing
    /// `segment-manifest.json`, and finally to any existing managed candidate directory.
    func resolveCloudRecoveryDirectory(
        jobID: UUID,
        explicitRecoveryPath: String? = nil,
        inheritedRecoveryPath: String? = nil,
        requireManifest: Bool = false,
        fileManager: FileManager = .default
    ) -> URL? {
        let ownDir = tempRecovery.appendingPathComponent(jobID.uuidString, isDirectory: true)
        let candidates: [URL] = [
            managedTempRecoveryDirectory(at: explicitRecoveryPath),
            ownDir,
            managedTempRecoveryDirectory(at: inheritedRecoveryPath)
        ].compactMap { $0 }

        var seen = Set<String>()
        let uniqueCandidates = candidates.filter {
            seen.insert($0.standardizedFileURL.resolvingSymlinksInPath().path).inserted
        }

        if let withManifest = uniqueCandidates.first(where: {
            fileManager.fileExists(
                atPath: $0.appendingPathComponent(RecoveryScanner.segmentManifestFileName).path
            )
        }) {
            return withManifest
        }
        guard !requireManifest else { return nil }
        return uniqueCandidates.first(where: { fileManager.fileExists(atPath: $0.path) })
    }
}
