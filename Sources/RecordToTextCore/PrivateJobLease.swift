import CryptoKit
import Darwin
import Foundation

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
        guard try directory.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink == false else {
            throw CocoaError(.fileReadNoPermission)
        }
        let handle = open(marker.path, flags, 0o600)
        guard handle >= 0 else {
            throw CocoaError(.fileWriteNoPermission)
        }
        guard flock(handle, LOCK_EX | LOCK_NB) == 0 else {
            close(handle)
            throw CocoaError(.fileWriteNoPermission)
        }
        fd = handle
    }

    static func acquire(_ directory: URL) throws -> PrivateJobLease {
        try PrivateJobLease(directory: directory, create: true)
    }

    public static func sweep(root: URL, paths: ApplicationPaths, jobs: [TranscriptionJob]) -> Set<UUID> {
        var unresolved = Set<UUID>()
        guard (try? root.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink) == false else {
            return []
        }
        for job in jobs {
            let folder = root.appendingPathComponent(job.id.uuidString)
            guard let lock = try? PrivateJobLease(directory: folder, create: false) else { continue }
            withExtendedLifetime(lock) {
                lock.scrub()
                if !job.stage.isTerminal, job.stage != .queued, job.snapshot.backendType != .localQwen {
                    do {
                        try lock.salvage(job: job, paths: paths)
                    } catch {
                        unresolved.insert(job.id)
                    }
                }
            }
        }
        return unresolved
    }

    /// Rebuild only text and the manifest. A subsequent resume must verify
    /// audio identity again. Never replace a pre-existing recovery directory.
    private func salvage(job: TranscriptionJob, paths: ApplicationPaths) throws {
        let fm = FileManager.default
        let final = paths.tempRecovery.appendingPathComponent(job.id.uuidString)
        let manifestName = RecoveryScanner.segmentManifestFileName
        let manifestURL = directory.appendingPathComponent(manifestName)
        guard fm.fileExists(atPath: manifestURL.path), !fm.fileExists(atPath: final.path) else {
            return
        }

        func regular(_ url: URL) throws -> Data {
            let values = try url.resourceValues(forKeys: [.isSymbolicLinkKey, .isRegularFileKey])
            guard values.isSymbolicLink == false, values.isRegularFile == true else {
                throw CocoaError(.fileReadCorruptFile)
            }
            return try Data(contentsOf: url)
        }

        var manifest = try JSONDecoder().decode(AudioSegmentManifest.self, from: regular(manifestURL))
        let segments = directory.appendingPathComponent("segments")
        guard manifest.jobID == job.id,
              manifest.origin?.backend == job.snapshot.backendType,
              manifest.origin?.contract == job.snapshot.outputContract,
              try segments.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink == false,
              try paths.tempRecovery.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink == false else {
            throw CocoaError(.fileReadCorruptFile)
        }

        let staging = paths.tempRecovery.appendingPathComponent(".rescue-" + UUID().uuidString)
        let target = staging.appendingPathComponent("segments")
        try fm.createDirectory(at: staging, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? fm.removeItem(at: staging) }
        try fm.createDirectory(at: target, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])

        var parts = [String]()
        for index in manifest.segments.indices {
            let row = manifest.segments[index]
            let filename = String(format: "segment-%04d.txt", index + 1)
            if row.status == .completed || row.status == .completedWithGaps {
                let url = URL(fileURLWithPath: row.outputPath).standardizedFileURL
                guard row.completedEventCount == 1,
                      url.deletingLastPathComponent().resolvingSymlinksInPath().path == segments.resolvingSymlinksInPath().path,
                      url.pathExtension == "txt" else {
                    throw CocoaError(.fileReadCorruptFile)
                }
                let data = try regular(url)
                let digest = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
                guard let text = String(data: data, encoding: .utf8),
                      row.transcriptHash == digest else {
                    throw CocoaError(.fileReadCorruptFile)
                }
                if row.diagnostic?.silenceMarker != text {
                    try OutputContractValidator.validate(
                        text: text, path: filename, canonicalPrompt: job.snapshot.prompt,
                        terms: job.snapshot.terms,
                        recordingContextBlock: CloudRecordingContext.referenceBlock(job.snapshot.cloudRecordingContext)
                    )
                }
                try AtomicFileWriter.writeNew(data, to: target.appendingPathComponent(filename))
                parts.append(text)
            }
            var copy = AudioSegmentRecord(
                segmentIndex: row.segmentIndex,
                segmentCount: row.segmentCount,
                startSeconds: row.startSeconds,
                endSeconds: row.endSeconds,
                audioPath: "",
                outputPath: final.appendingPathComponent("segments").appendingPathComponent(filename).path,
                status: row.status,
                completedEventCount: row.completedEventCount,
                cloudMetadata: row.cloudMetadata,
                reusedFromCheckpoint: row.reusedFromCheckpoint,
                splitDepth: row.splitDepth,
                rootSegmentID: row.rootSegmentID,
                deadlineReason: row.deadlineReason,
                diagnostic: row.diagnostic
            )
            copy.transcriptHash = row.transcriptHash
            copy.astraPrior = row.astraPrior
            manifest.segments[index] = copy
        }

        guard !parts.isEmpty else { return }
        try AtomicFileWriter.writeNew(JSONEncoder().encode(manifest), to: staging.appendingPathComponent(manifestName))
        try AtomicFileWriter.writeTextNew(
            "【工作中斷，以下為已完成片段】\n\n" + parts.joined(separator: "\n\n"),
            to: staging.appendingPathComponent(RecoveryScanner.partialTranscriptFileName)
        )
        let metadata = RecoveryScanner.RecoveryMetadata(
            schemaVersion: 2,
            jobID: job.id,
            sourcePath: job.sourcePath,
            sourceSlice: job.sourceSlice,
            failureStage: job.stage.rawValue,
            createdAt: Date(),
            technicalError: "appRestarted",
            recoveryKind: "cloudCheckpoint",
            backendType: job.snapshot.backendType,
            checkpointFile: manifestName,
            segmentsDirectory: "segments",
            partialTranscriptFile: RecoveryScanner.partialTranscriptFileName
        )
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        try AtomicFileWriter.writeNew(
            encoder.encode(metadata),
            to: staging.appendingPathComponent(RecoveryScanner.recoveryJSONFileName)
        )
        try fm.moveItem(at: staging, to: final)
    }

    private func scrub() {
        for name in [LocalSourceVerification.snapshotFileName, "request.json", "normalized.wav"] {
            unlink(directory.appendingPathComponent(name).path)
        }
        let segments = directory.appendingPathComponent("segments")
        guard (try? segments.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink) == false,
              let list = try? FileManager.default.contentsOfDirectory(at: segments, includingPropertiesForKeys: nil) else {
            return
        }
        let pattern = #"^segment-\d+(?:-[a-zA-Z0-9]+)*(?:\.(?:mp3|wav)|-request\.json)$"#
        for url in list where url.lastPathComponent.range(of: pattern, options: .regularExpression) != nil {
            unlink(url.path)
        }
    }

    deinit {
        scrub()
        unlink(directory.appendingPathComponent(Self.name).path)
        close(fd)
    }
}
