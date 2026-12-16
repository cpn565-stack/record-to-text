import Foundation

/// Runs before startup repair or the first writer. The old application never
/// opens the upgraded tree during rollback.
public enum UpgradeGuard {
    public enum Backup: String, Sendable {
        case reader = "Before-Reader-v1"
        case astra = "Before-Astra-v2"
    }

    public static let folder = Backup.reader.rawValue

    public static func prepare(_ paths: ApplicationPaths, backupFor generation: Backup = .reader) throws {
        let fm = FileManager.default
        let backup = paths.root.appendingPathComponent(generation.rawValue)
        let journal = paths.root.appendingPathComponent("job-journal.json")
        let previous = paths.root.appendingPathComponent("job-journal.previous.json")
        let main = [paths.settings, paths.jobLedger, paths.recentJobs, paths.glossaries, journal]

        try validateExistingStateFiles(main, paths: paths, fileManager: fm)
        guard !fm.fileExists(atPath: backup.path),
              main.contains(where: { fm.fileExists(atPath: $0.path) }) else {
            return
        }

        let staging = paths.root.appendingPathComponent(".upgrade-" + UUID().uuidString)
        try fm.createDirectory(at: staging, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? fm.removeItem(at: staging) }

        var entries = main + [previous]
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

        try writeBackupEntries(entries, paths: paths, staging: staging, generation: generation, fileManager: fm)
        try fm.moveItem(at: staging, to: backup)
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
            // Compatibility views are v2 even when the canonical journal is v1.
            let maximum = url == paths.settings
                ? AppSettings.currentSchemaVersion
                : [paths.jobLedger, paths.recentJobs].contains(url) ? 2 : 1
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
        generation: Backup,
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
                "generation": generation.rawValue
            ],
            options: [.sortedKeys]
        )
        try AtomicFileWriter.writeNew(manifest, to: staging.appendingPathComponent("backup-index.json"))
    }
}
