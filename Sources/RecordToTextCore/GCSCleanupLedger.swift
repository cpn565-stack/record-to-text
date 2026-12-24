import Foundation

/// Recordings uploaded to the user's own bucket that are not confirmed deleted.
///
/// An entry is written before the upload starts, so a crash, a lost connection
/// or a rejected DELETE leaves something to act on. Nothing expires these
/// objects on the server unless the user configured a lifecycle rule.
public struct GCSCleanupLedger: Sendable {
    public struct Entry: Codable, Equatable, Sendable {
        public let bucket: String
        public let objectName: String
        public let createdAt: Date
    }

    static let objectPrefix = "record_to_text_"
    // Engine, backend and settings each hold a value over the same file.
    private static let lock = NSLock()
    private let url: URL

    public init(paths: ApplicationPaths) {
        url = paths.root.appendingPathComponent("gcs-pending-deletions.json")
    }

    /// `cutoff` keeps the object a running job is still using out of reach.
    /// Only names this app generates are returned.
    public func entries(before cutoff: Date) -> [Entry] {
        Self.lock.withLock { (try? read()) ?? [] }
            .filter { $0.createdAt < cutoff && $0.objectName.hasPrefix(Self.objectPrefix) }
    }

    func add(bucket: String, objectName: String) throws {
        try Self.lock.withLock {
            // An unreadable list is replaced rather than blocking every upload.
            let current = (try? read()) ?? []
            try write(current + [Entry(bucket: bucket, objectName: objectName, createdAt: Date())])
        }
    }

    func remove(bucket: String, objectName: String) {
        Self.lock.withLock {
            guard let current = try? read() else { return }
            let remaining = current.filter { $0.bucket != bucket || $0.objectName != objectName }
            if remaining.count != current.count { try? write(remaining) }
        }
    }

    private func read() throws -> [Entry] {
        try JSONRepository<[Entry]>(url: url).load(default: [])
    }

    private func write(_ entries: [Entry]) throws {
        try JSONRepository<[Entry]>(url: url).save(entries)
    }
}
