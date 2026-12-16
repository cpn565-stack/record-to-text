import Foundation

/// Discovery and filesystem rules for resumable local-Qwen chunk checkpoints.
///
/// The Python helper remains responsible for checking the full fingerprint
/// against the current audio/model/prompt before reusing any text. Swift only
/// performs a conservative structural check to decide whether the resume UI
/// should be offered.
public enum LocalChunkCheckpoint {
    public static let directoryName = "chunk-checkpoints"
    public static let fileSuffix = ".chunks.json"

    public static func directory(
        in recoveryDirectory: URL
    ) -> URL {
        recoveryDirectory.appendingPathComponent(directoryName, isDirectory: true)
    }

    public static func createSecureDirectory(
        in recoveryDirectory: URL,
        fileManager: FileManager = .default
    ) throws -> URL {
        let checkpointDirectory = directory(in: recoveryDirectory)
        try fileManager.createDirectory(
            at: checkpointDirectory,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )
        // createDirectory may reuse an existing directory, so always enforce
        // the permissions after creation too.
        try fileManager.setAttributes(
            [.posixPermissions: 0o700],
            ofItemAtPath: checkpointDirectory.path
        )
        return checkpointDirectory
    }

    public static func containsUsableV1Checkpoint(
        in recoveryDirectory: URL,
        fileManager: FileManager = .default
    ) -> Bool {
        let checkpointDirectory = directory(in: recoveryDirectory)
        guard let entries = try? fileManager.contentsOfDirectory(
            at: checkpointDirectory,
            includingPropertiesForKeys: [.isRegularFileKey],
            options: [.skipsHiddenFiles]
        ) else {
            return false
        }
        return entries.contains { url in
            url.lastPathComponent.hasSuffix(fileSuffix)
                && readPayload(url, fileManager: fileManager) != nil
        }
    }

    public static func containsUsableCheckpoint(
        in recoveryDirectory: URL,
        fileManager: FileManager = .default
    ) -> Bool {
        containsUsableV1Checkpoint(
            in: recoveryDirectory,
            fileManager: fileManager
        ) || LocalCheckpointValidator.containsUsableCheckpointV2(
            in: recoveryDirectory,
            fileManager: fileManager
        )
    }

    private struct Payload: Decodable {
        struct CompletedChunk: Decodable {
            let index: Int
            let text: String
            let containsSkippedAudio: Bool
        }

        let schemaVersion: Int
        let fingerprint: String
        let totalChunks: Int
        let completedChunks: [CompletedChunk]
    }

    /// Read-only salvage. Neither a model identity nor permission to resume is inferred.
    /// An empty list represents progress (e.g. verified silence) without readable speech.
    static func recoveredParts(in directory: URL, fileManager: FileManager) -> [String]? {
        var parts: [String] = []
        if let files = try? fileManager.contentsOfDirectory(at: self.directory(in: directory),
                                                            includingPropertiesForKeys: nil) {
            for file in files.sorted(by: { $0.lastPathComponent < $1.lastPathComponent })
                where file.lastPathComponent.hasSuffix(fileSuffix) {
                if let payload = readPayload(file, fileManager: fileManager) {
                    parts.append(contentsOf: payload.completedChunks.map(\.text))
                }
            }
        }
        let leaves = LocalCheckpointValidator.recoveredLeaves(in: directory, fileManager: fileManager)
        guard !parts.isEmpty || !leaves.isEmpty else { return nil }
        for leaf in leaves where leaf.state == .completed {
            if let text = leaf.result?.text, !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                let start = LocalAudioCoordinates.formatTimestamp(samples: leaf.startSample)
                let end = LocalAudioCoordinates.formatTimestamp(samples: leaf.endSample)
                parts.append("[\(start) - \(end)]\n" + text)
            }
        }
        return parts
    }

    private static func readPayload(
        _ url: URL,
        fileManager: FileManager
    ) -> Payload? {
        var isDirectory: ObjCBool = false
        guard fileManager.fileExists(atPath: url.path, isDirectory: &isDirectory),
              !isDirectory.boolValue,
              let data = try? Data(contentsOf: url),
              let payload = try? JSONDecoder().decode(Payload.self, from: data),
              payload.schemaVersion == 1,
              payload.totalChunks > 0,
              !payload.completedChunks.isEmpty,
              payload.completedChunks.count <= payload.totalChunks,
              payload.fingerprint.count == 64,
              payload.fingerprint.allSatisfy({ $0.isHexDigit })
        else {
            return nil
        }

        let valid = payload.completedChunks.enumerated().allSatisfy { offset, chunk in
            chunk.index == offset && !chunk.text.trimmingCharacters(
                in: .whitespacesAndNewlines
            ).isEmpty
        }
        return valid ? payload : nil
    }

    static func preserveRecoveryData(
        job: TranscriptionJob,
        stage: TranscriptionStage,
        error: Error,
        normalizedAudioURL: URL,
        segmentManifestURL: URL,
        recoveryDirectory: URL
    ) throws -> URL {
        struct RecoveryMetadata: Codable {
            let schemaVersion: Int
            let jobID: UUID
            let sourcePath: String
            let sourceSlice: TranscriptionSourceSlice?
            let failureStage: String
            let createdAt: Date
            let technicalError: String
        }

        let fileManager = FileManager.default
        try fileManager.createDirectory(
            at: recoveryDirectory,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )
        try fileManager.setAttributes([.posixPermissions: 0o700], ofItemAtPath: recoveryDirectory.path)

        let recoveredWAV = recoveryDirectory.appendingPathComponent("normalized.wav")
        if fileManager.fileExists(atPath: recoveredWAV.path) {
            try fileManager.removeItem(at: recoveredWAV)
        }
        try fileManager.moveItem(at: normalizedAudioURL, to: recoveredWAV)

        if fileManager.fileExists(atPath: segmentManifestURL.path) {
            let recoveredManifest = recoveryDirectory.appendingPathComponent("segment-manifest.json")
            if fileManager.fileExists(atPath: recoveredManifest.path) {
                try fileManager.removeItem(at: recoveredManifest)
            }
            try fileManager.copyItem(at: segmentManifestURL, to: recoveredManifest)
        }

        try OutputPublicationStore.writePartialTranscript(
            from: segmentManifestURL,
            error: error,
            to: recoveryDirectory
        )

        let metadata = RecoveryMetadata(
            schemaVersion: 1,
            jobID: UUID(uuidString: recoveryDirectory.lastPathComponent) ?? job.id,
            sourcePath: job.sourcePath,
            sourceSlice: job.sourceSlice,
            failureStage: stage.rawValue,
            createdAt: Date(),
            technicalError: error.localizedDescription
        )
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        encoder.dateEncodingStrategy = .iso8601
        try AtomicFileWriter.write(
            try encoder.encode(metadata),
            to: recoveryDirectory.appendingPathComponent("recovery.json")
        )
        return recoveryDirectory
    }

    static func cleanupCompletedDirectories(
        workingDirectory: URL,
        localRecoveryDirectory: URL,
        update: (PipelineUpdate) -> Void
    ) -> Bool {
        let fileManager = FileManager.default
        var cleanupWarningEmitted = false
        do {
            if fileManager.fileExists(atPath: workingDirectory.path) {
                try fileManager.removeItem(at: workingDirectory)
            }
        } catch {
            cleanupWarningEmitted = true
            update(.warning(code: "temporary_cleanup_failed", message: "逐字稿已完成，但無法清除工作暫存資料：\(workingDirectory.path)"))
        }
        if fileManager.fileExists(atPath: localRecoveryDirectory.path) {
            do { try fileManager.removeItem(at: localRecoveryDirectory) }
            catch {
                update(.warning(code: "chunk_checkpoint_cleanup_failed", message: "逐字稿已完成，但無法清除內部 chunk checkpoint：\(localRecoveryDirectory.path)"))
            }
        }
        return cleanupWarningEmitted
    }
}
