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
