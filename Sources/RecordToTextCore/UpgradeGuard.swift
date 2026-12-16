import Darwin
import Foundation

/// Runs before startup repair or the first writer.
///
/// Validates persisted files against unknown future schemas/backends and creates
/// a single on-demand `Schema-Backup/` only when an actual schema upgrade or
/// legacy dual-file ledger migration is about to occur. Existing legacy backup
/// folders (`Before-Reader-v1`, `Before-Astra-v2`) are never removed.
public enum UpgradeGuard {
    public static let folder = "Schema-Backup"

    private static var targetSchemaVersions: [String: Int] {
        [
            "settings": AppSettings.currentSchemaVersion,
            "jobJournal": PersistenceSnapshot.currentSchemaVersion
        ]
    }

    public static func prepare(_ paths: ApplicationPaths) throws {
        let fm = FileManager.default
        let backup = paths.root.appendingPathComponent(folder)
        let main = [paths.settings, paths.jobLedger, paths.recentJobs, paths.glossaries, paths.jobJournal]

        try validateExistingStateFiles(main, paths: paths, fileManager: fm)
        guard needsSchemaMigration(paths: paths, fileManager: fm) else {
            return
        }
        guard !hasCompletedBackup(at: backup, fileManager: fm) else {
            return
        }

        let staging = paths.root.appendingPathComponent(".upgrade-" + UUID().uuidString)
        try fm.createDirectory(at: staging, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? fm.removeItem(at: staging) }

        let entries = try collectBackupEntries(main: main, paths: paths, fileManager: fm)
        try writeBackupEntries(entries, paths: paths, staging: staging, fileManager: fm)
        try replaceBackupDirectory(from: staging, to: backup, fileManager: fm)
    }

    private static func needsSchemaMigration(
        paths: ApplicationPaths,
        fileManager fm: FileManager
    ) -> Bool {
        let hasLegacyLedger = fm.fileExists(atPath: paths.jobLedger.path)
            || fm.fileExists(atPath: paths.recentJobs.path)
        if !fm.fileExists(atPath: paths.jobJournal.path), hasLegacyLedger {
            return true
        }

        let versionedFiles: [(url: URL, currentVersion: Int)] = [
            (paths.settings, AppSettings.currentSchemaVersion),
            (paths.jobJournal, PersistenceSnapshot.currentSchemaVersion)
        ]
        for (url, currentVersion) in versionedFiles where fm.fileExists(atPath: url.path) {
            guard let bytes = try? Data(contentsOf: url),
                  let object = try? JSONSerialization.jsonObject(with: bytes) as? [String: Any]
            else {
                continue
            }
            let storedVersion = (object["schemaVersion"] as? Int) ?? 1
            if storedVersion < currentVersion {
                return true
            }
        }
        return false
    }

    private static func hasCompletedBackup(at backup: URL, fileManager fm: FileManager) -> Bool {
        let indexURL = backup.appendingPathComponent("backup-index.json")
        guard fm.fileExists(atPath: indexURL.path),
              let data = try? Data(contentsOf: indexURL),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              (object["version"] as? Int) == 1,
              (object["incomplete"] as? Bool) == false,
              (object["generation"] as? String) == folder,
              let storedTargets = object["targetSchemaVersions"] as? [String: Int],
              storedTargets == targetSchemaVersions
        else {
            return false
        }
        return true
    }

    private static func collectBackupEntries(
        main: [URL],
        paths: ApplicationPaths,
        fileManager fm: FileManager
    ) throws -> [URL] {
        var entries = main
        let previousJournal = paths.root.appendingPathComponent("job-journal.previous.json")
        if fm.fileExists(atPath: previousJournal.path) {
            entries.append(previousJournal)
        }
        for root in [paths.tempRecovery, paths.root.appendingPathComponent("Publication-Receipts")]
        where fm.fileExists(atPath: root.path) {
            guard try root.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink == false else {
                throw CocoaError(.fileReadNoPermission)
            }
            var failure: Error?
            let walker = fm.enumerator(
                at: root,
                includingPropertiesForKeys: [.isRegularFileKey],
                errorHandler: { _, error in
                    failure = error
                    return false
                }
            )
            while let entry = walker?.nextObject() as? URL {
                if ["txt", "json"].contains(entry.pathExtension) {
                    entries.append(entry)
                }
            }
            if let failure { throw failure }
        }
        return entries
    }

    private static func replaceBackupDirectory(
        from staging: URL,
        to backup: URL,
        fileManager fm: FileManager
    ) throws {
        if !fm.fileExists(atPath: backup.path) {
            try fm.moveItem(at: staging, to: backup)
            return
        }
        let swapResult: Int32 = staging.withUnsafeFileSystemRepresentation { src in
            backup.withUnsafeFileSystemRepresentation { dst in
                guard let src, let dst else { return -1 }
                return Darwin.renamex_np(src, dst, UInt32(RENAME_SWAP))
            }
        }
        guard swapResult == 0 else {
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
        }
    }

    private static func validateExistingStateFiles(
        _ files: [URL],
        paths: ApplicationPaths,
        fileManager fm: FileManager
    ) throws {
        for url in files where fm.fileExists(atPath: url.path) {
            guard try url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey]).isSymbolicLink == false else {
                throw CocoaError(.fileReadNoPermission)
            }
            let bytes = try Data(contentsOf: url)
            guard let object = try? JSONSerialization.jsonObject(with: bytes) as? [String: Any] else { continue }
            let maximum: Int
            if url == paths.settings {
                maximum = AppSettings.currentSchemaVersion
            } else if url == paths.jobJournal {
                maximum = PersistenceSnapshot.currentSchemaVersion
            } else if [paths.jobLedger, paths.recentJobs].contains(url) {
                maximum = 2
            } else {
                maximum = 1
            }
            if let raw = object["schemaVersion"] {
                guard let version = raw as? Int, (1...maximum).contains(version) else {
                    throw CloudResumeCheckpointError.incompatibleRecovery(
                        "不支援 \(url.lastPathComponent) 資料版本，已停止寫入。"
                    )
                }
            }
            // One malformed legacy element must not suppress the check for a
            // newer service in the other rows before the lenient loader runs.
            let jobs = ["jobs", "recentJobs"].flatMap { key in
                (object[key] as? [Any] ?? []).compactMap { $0 as? [String: Any] }
            }
            for row in jobs + [object] {
                let snap = row["snapshot"] as? [String: Any] ?? row
                let id = row["id"] as? String ?? url.lastPathComponent
                if let code = snap["backendType"] as? String, ASRBackendType(rawValue: code) == nil {
                    throw CloudResumeCheckpointError.incompatibleRecovery("不支援服務，保留原始資料並停用寫入。\(id)")
                }
                if let options = snap["openAI"] as? [String: Any] {
                    guard let optionBytes = try? JSONSerialization.data(withJSONObject: options),
                          (try? JSONDecoder().decode(OpenAIOptions.self, from: optionBytes)) != nil else {
                        throw CloudResumeCheckpointError.incompatibleRecovery("不支援的模式，保留原始資料。\(id)")
                    }
                } else if snap["backendType"] as? String == "openAI",
                          row["snapshot"] != nil || url == paths.settings {
                    throw CloudResumeCheckpointError.incompatibleRecovery("缺少模式，保留原始資料。\(id)")
                }
            }
        }
    }

    private static func writeBackupEntries(
        _ entries: [URL],
        paths: ApplicationPaths,
        staging: URL,
        fileManager fm: FileManager
    ) throws {
        var removedCredential = false
        let secretKeys: Set<String> = ["googleAIStudioAPIKey", "openAIKey", "openAIAPIKey", "access_token"]
        func stripped(_ value: Any) -> Any {
            if let dictionary = value as? [String: Any] {
                return dictionary.filter { key, _ in
                    if secretKeys.contains(key) {
                        removedCredential = true
                        return false
                    }
                    return true
                }.mapValues(stripped)
            }
            if let list = value as? [Any] { return list.map(stripped) }
            return value
        }

        var checksums = [String: String]()
        var incomplete = false
        let base = paths.root.standardizedFileURL.resolvingSymlinksInPath().pathComponents
        for url in entries where fm.fileExists(atPath: url.path) {
            let attributes = try url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])
            guard attributes.isRegularFile == true, attributes.isSymbolicLink == false else {
                throw CocoaError(.fileReadNoPermission)
            }
            let source = url.standardizedFileURL.resolvingSymlinksInPath().pathComponents
            guard source.starts(with: base), source.count > base.count else {
                throw CocoaError(.fileReadNoPermission)
            }
            let relative = source.dropFirst(base.count)
            let destination = relative.reduce(staging) { $0.appendingPathComponent($1) }
            try ensurePrivateParentDirectories(of: destination, inside: staging, fileManager: fm)
            let data = try Data(contentsOf: url)
            if url.pathExtension == "json" {
                guard let json = try? JSONSerialization.jsonObject(with: data) else {
                    incomplete = true
                    continue
                }
                removedCredential = false
                let sanitized = stripped(json)
                // A manifest binds the original bytes of the identity and silence
                // plan. Re-encoding an already clean checkpoint breaks rollback.
                let checkpoint = relative.first == paths.tempRecovery.lastPathComponent
                    && relative.dropFirst(2).first.map(RecoveryScanner.isCheckpointEntry) == true
                if checkpoint && !removedCredential {
                    try AtomicFileWriter.writeNew(data, to: destination)
                } else {
                    let safe = try JSONSerialization.data(withJSONObject: sanitized, options: [.sortedKeys])
                    try AtomicFileWriter.writeNew(safe, to: destination)
                }
            } else {
                try AtomicFileWriter.writeNew(data, to: destination)
            }
            checksums[relative.joined(separator: "/")] = try FileIntegrity.sha256(of: destination)
        }
        let manifest = try JSONSerialization.data(
            withJSONObject: [
                "version": 1,
                "files": checksums,
                "incomplete": incomplete,
                "generation": folder,
                "targetSchemaVersions": targetSchemaVersions
            ],
            options: [.sortedKeys]
        )
        try AtomicFileWriter.writeNew(manifest, to: staging.appendingPathComponent("backup-index.json"))
    }

    private static func ensurePrivateParentDirectories(
        of destination: URL,
        inside staging: URL,
        fileManager fm: FileManager
    ) throws {
        let parent = destination.deletingLastPathComponent()
        guard parent.path != staging.path else { return }
        try fm.createDirectory(
            at: parent,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )
        var current = parent
        while current.path.hasPrefix(staging.path), current.path != staging.path {
            try fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: current.path)
            current = current.deletingLastPathComponent()
        }
    }
}
