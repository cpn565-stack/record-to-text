import Foundation

/// The original on-disk schema remains readable by build 38. An empty bucket
/// denotes a generated Files API resource, which older GCS filters ignore.
public struct CloudCleanupLedger: Sendable {
    public struct Entry: Codable, Equatable, Sendable, Identifiable {
        public let bucket: String
        public let objectName: String
        public let createdAt: Date
        // A failed DELETE has released the upload even if a later segment of
        // the same job is still running. Older ledgers lack this field.
        public internal(set) var deletionFailed: Bool? = nil
        public var isStudio: Bool { bucket.isEmpty }
        public var id: String { isStudio ? objectName : "gs://\(bucket)/\(objectName)" }

        fileprivate var isManaged: Bool {
            if isStudio {
                return (try? GoogleAIStudioBackend.validateRemoteFileName(objectName)) != nil
            }
            return objectName.range(of: #"^record_to_text_[A-Za-z0-9-]+\.mp3$"#, options: .regularExpression) != nil
        }
    }

    static let objectPrefix = "record_to_text_"
    private static let lock = NSLock()
    private let url: URL

    public init(paths: ApplicationPaths) {
        url = paths.root.appendingPathComponent("gcs-pending-deletions.json")
    }

    /// The cutoff excludes the running job. GCS has no default expiry.
    public func entries(before cutoff: Date, includingReleased: Bool = false) -> [Entry] {
        Self.lock.withLock {
            guard let all = try? read() else { return [] }
            let expiry = Date().addingTimeInterval(-48 * 3600)
            let current = all.filter { !$0.isStudio || $0.createdAt > expiry }
            if current.count != all.count { try? write(current) }
            return current.filter { $0.isManaged && ($0.createdAt < cutoff || ($0.deletionFailed == true && includingReleased)) }
        }
    }

    func add(bucket: String, objectName: String, createdAt: Date = Date()) throws {
        try Self.lock.withLock {
            let current = try read()
            guard !current.contains(where: { $0.bucket == bucket && $0.objectName == objectName }) else { return }
            try write(current + [Entry(bucket: bucket, objectName: objectName, createdAt: createdAt)])
        }
    }

    /// Forget only the confirmed row. Never issues a remote request.
    public func forget(_ entry: Entry) throws {
        try Self.lock.withLock {
            let current = try read()
            guard current.contains(entry) else { return }
            try write(current.filter { $0 != entry })
        }
    }

    func markFailed(bucket: String, objectName: String) {
        Self.lock.withLock {
            guard var entries = try? read(),
                  let index = entries.firstIndex(where: { $0.bucket == bucket && $0.objectName == objectName }),
                  entries[index].deletionFailed != true else { return }
            entries[index].deletionFailed = true
            try? write(entries)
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

public typealias GCSCleanupLedger = CloudCleanupLedger
