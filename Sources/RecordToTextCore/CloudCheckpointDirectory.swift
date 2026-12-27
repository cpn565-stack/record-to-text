import Darwin
import Foundation

/// Publish a complete text-only checkpoint in one rename. Keep the previous
/// generation intact if writing the next segment runs out of space.
enum CloudCheckpointDirectory {
    static func publish(to final: URL, jobID: UUID, write: (URL) throws -> Void) throws {
        let fm = FileManager.default
        let parent = final.deletingLastPathComponent()
        try fm.createDirectory(at: parent, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        guard try parent.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink == false else {
            throw CocoaError(.fileWriteNoPermission)
        }
        let staging = parent.appendingPathComponent(".checkpoint-" + UUID().uuidString, isDirectory: true)
        try fm.createDirectory(at: staging, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? fm.removeItem(at: staging) }
        try write(staging)
        let exists = fm.fileExists(atPath: final.path)
        if exists { try verifyOwned(final, jobID: jobID) }
        let flags = exists ? RENAME_SWAP : RENAME_EXCL
        guard renamex_np(staging.path, final.path, UInt32(flags)) == 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
    }

    static func discard(_ directory: URL, jobID: UUID) throws {
        guard FileManager.default.fileExists(atPath: directory.path) else { return }
        try verifyOwned(directory, jobID: jobID)
        try FileManager.default.removeItem(at: directory)
    }

    /// A stale, mixed or redirected directory may hold the user's only copy.
    private static func verifyOwned(_ directory: URL, jobID: UUID) throws {
        let fm = FileManager.default
        let manifestURL = directory.appendingPathComponent(RecoveryScanner.segmentManifestFileName)
        let segments = directory.appendingPathComponent(RecoveryScanner.segmentsDirectoryName)
        let allowed: Set<String> = [RecoveryScanner.segmentManifestFileName, RecoveryScanner.recoveryJSONFileName,
                                    RecoveryScanner.segmentsDirectoryName, RecoveryScanner.partialTranscriptFileName]
        func safe(_ url: URL, folder: Bool) throws -> Bool {
            let attributes = try url.resourceValues(forKeys: [.isSymbolicLinkKey, .isDirectoryKey, .isRegularFileKey])
            return attributes.isSymbolicLink == false && (folder ? attributes.isDirectory == true : attributes.isRegularFile == true)
        }
        guard try safe(directory, folder: true), try safe(segments, folder: true) else {
            throw CocoaError(.fileWriteNoPermission)
        }
        for url in try fm.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil) {
            guard allowed.contains(url.lastPathComponent), try safe(url, folder: url.lastPathComponent == segments.lastPathComponent)
            else { throw CocoaError(.fileWriteNoPermission) }
        }
        let manifest = try JSONDecoder().decode(AudioSegmentManifest.self, from: Data(contentsOf: manifestURL))
        guard manifest.jobID == jobID else { throw CocoaError(.fileWriteNoPermission) }
        let names = Set(manifest.segments.flatMap { record in
            var names = [String(format: "segment-%04d.txt", record.segmentIndex)]
            if record.turnsHash != nil { names.append(String(format: "segment-%04d.turns.json", record.segmentIndex)) }
            return names
        })
        for url in try fm.contentsOfDirectory(at: segments, includingPropertiesForKeys: nil) {
            guard names.contains(url.lastPathComponent), try safe(url, folder: false) else {
                throw CocoaError(.fileWriteNoPermission)
            }
        }
    }
}
