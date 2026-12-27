import Darwin
import Foundation

/// Build the wire body a chunk at a time. The same private file can be
/// replayed after a 429 without retaining a second copy of the audio in RAM.
final class OpenAIUpload: @unchecked Sendable {
    private static var root: URL {
        FileManager.default.temporaryDirectory.appendingPathComponent("record-to-text-uploads", isDirectory: true)
    }
    let url: URL
    private let handle: FileHandle

    init(write: (FileHandle) throws -> Void) throws {
        let root = Self.root
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        guard try root.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink == false else {
            throw CocoaError(.fileWriteNoPermission)
        }
        url = root.appendingPathComponent(UUID().uuidString)
        let fd = open(url.path, O_WRONLY | O_CLOEXEC | O_EXCL | O_CREAT | O_NOFOLLOW, 0o600)
        guard fd >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        do {
            guard flock(fd, LOCK_EX | LOCK_NB) == 0 else { throw CocoaError(.fileWriteNoPermission) }
            try write(handle)
        } catch {
            unlink(url.path)
            throw error
        }
    }

    deinit { unlink(url.path) }

    static func sweep() {
        guard (try? root.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink) == false,
              let files = try? FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil) else { return }
        for file in files where UUID(uuidString: file.lastPathComponent) != nil {
            let fd = open(file.path, O_RDONLY | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK)
            guard fd >= 0 else { continue }
            defer { close(fd) }
            if flock(fd, LOCK_EX | LOCK_NB) == 0 { unlink(file.path) }
        }
    }
}
