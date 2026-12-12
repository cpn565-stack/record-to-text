import Foundation
import Darwin

/// A lock survives directory renames but is released on process death. A later
/// launch can purge only known private inputs belonging to its journal.
public final class PrivateJobLease {
    static let name = ".rtt-lease"
    private let fd: Int32
    private let directory: URL

    private init(directory: URL, create: Bool) throws {
        self.directory = directory
        let marker = directory.appendingPathComponent(Self.name)
        let flags = O_RDWR | O_CLOEXEC | O_NOFOLLOW | (create ? O_CREAT | O_EXCL : 0)
        guard try directory.resourceValues(forKeys:[.isSymbolicLinkKey]).isSymbolicLink == false else {
            throw CocoaError(.fileReadNoPermission)
        }
        let handle = open(marker.path, flags, 0o600)
        guard handle >= 0 else { throw CocoaError(.fileWriteNoPermission) }
        guard flock(handle, LOCK_EX | LOCK_NB) == 0 else { close(handle); throw CocoaError(.fileWriteNoPermission) }
        fd = handle
    }

    static func acquire(_ directory: URL) throws -> PrivateJobLease {
        try PrivateJobLease(directory: directory, create: true)
    }

    public static func sweep(root: URL, jobs: [TranscriptionJob]) {
        guard (try? root.resourceValues(forKeys:[.isSymbolicLinkKey]).isSymbolicLink) == false else { return }
        for job in jobs {
            let folder = root.appendingPathComponent(job.id.uuidString)
            guard let lock = try? PrivateJobLease(directory: folder, create: false) else { continue }
            withExtendedLifetime(lock) { lock.scrub() }
        }
    }

    private func scrub() {
        for name in [LocalSourceVerification.snapshotFileName, "request.json", "normalized.wav"] {
            unlink(directory.appendingPathComponent(name).path)
        }
        let segments = directory.appendingPathComponent("segments")
        guard (try? segments.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink) == false,
              let list = try? FileManager.default.contentsOfDirectory(at: segments, includingPropertiesForKeys:nil) else { return }
        for url in list where url.lastPathComponent.range(of: #"^segment-\d+(?:-[a-zA-Z0-9]+)*(?:\.(?:mp3|wav)|-request\.json)$"#,
                                                         options: .regularExpression) != nil {
            unlink(url.path)
        }
    }

    deinit {
        scrub()
        unlink(directory.appendingPathComponent(Self.name).path)
        close(fd)
    }
}
