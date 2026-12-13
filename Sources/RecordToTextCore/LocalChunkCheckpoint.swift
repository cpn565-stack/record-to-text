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
}
