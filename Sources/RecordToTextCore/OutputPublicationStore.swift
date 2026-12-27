import CryptoKit
import Foundation

/// An intent is durable before the exclusive atomic TXT publication. Recovery
/// requires both the expected bytes and an already-known job, so a leftover
/// intent can neither promote a partial file nor resurrect a deleted job.
public struct OutputPublicationIntent: Codable, Sendable {
    public let jobID: UUID
    public let sourcePath: String
    public let result: PipelineResult
    public let sha256: String
    public let completedAt: Date
}

public struct OutputPublicationStore: Sendable {
    private let directory: URL
    public init(paths: ApplicationPaths) {
        directory = paths.root.appendingPathComponent("Publication-Receipts", isDirectory: true)
    }
    private func url(_ id: UUID) -> URL { directory.appendingPathComponent("\(id.uuidString).json") }
    public func prepare(job: TranscriptionJob, result: PipelineResult, text: String) throws {
        guard result.validatesPublishedText(text) else { throw LocalMergeError.noSpeechContent }
        var normalized = text.replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\r", with: "\n")
        if normalized.unicodeScalars.first?.value == 0xFEFF { normalized.removeFirst() }
        let intent = OutputPublicationIntent(jobID: job.id, sourcePath: job.sourcePath,
            result: result, sha256: Self.digest(Data(normalized.utf8)), completedAt: Date())
        try JSONRepository<OutputPublicationIntent>(url: url(job.id)).save(intent)
    }
    public func recover(job: TranscriptionJob) throws -> TranscriptionJob? {
        guard !job.stage.isTerminal || job.stage == .interrupted,
              FileManager.default.fileExists(atPath: url(job.id).path) else { return nil }
        let data = try Data(contentsOf: url(job.id))
        // Repository uses ISO dates; default value is never used for an existing intent.
        let repository = JSONRepository<OutputPublicationIntent>(url: url(job.id))
        let fallback = OutputPublicationIntent(jobID: job.id, sourcePath: "", result: .init(outputURL: url(job.id), rawOutputURL: nil, duration: 0), sha256: "", completedAt: .distantPast)
        guard !data.isEmpty else { return nil }
        let intent = try repository.load(default: fallback)
        guard intent.jobID == job.id, intent.sourcePath == job.sourcePath,
              let output = try? Data(contentsOf: intent.result.outputURL),
              !output.isEmpty, Self.digest(output) == intent.sha256 else { return nil }
        guard let text = String(data: output, encoding: .utf8),
              intent.result.validatesPublishedText(text) else { return nil }
        if let proof = intent.result.evidence {
            guard proof.outputHash == intent.sha256, proof.contract == job.snapshot.outputContract else { return nil }
            // A moved recording cannot be checked again; a different one is refused.
            if FileManager.default.fileExists(atPath: job.sourcePath) {
                guard (try? RecordingID(checking: job.sourceURL)) == proof.source else { return nil }
            }
        }
        var recovered = job
        recovered.evidence = intent.result.evidence
        recovered.stage = .completed
        recovered.outputCompleteness = intent.result.containsSkippedAudio ? .hasGaps : .complete
        recovered.outputPath = intent.result.outputURL.path
        recovered.rawOutputPath = intent.result.rawOutputURL?.path
        recovered.completedAt = intent.completedAt
        recovered.progressCurrent = nil; recovered.progressTotal = nil; recovered.progressUnit = nil
        recovered.cloudSegmentMetadata = intent.result.cloudSegmentMetadata
        recovered.cloudDiagnostics = intent.result.cloudDiagnostics
        recovered.failure = nil
        if intent.result.containsSkippedAudio {
            recovered.failure = JobFailure(stage: .completed,
                userMessage: "已找回完成稿；" + (intent.result.gapMessage ?? "稿件含未完成音訊的缺口標記。"),
                technicalDetails: "Recovered publication with audio gaps.", recoverable: intent.result.recoveryDirectory != nil || intent.result.cloudDiagnostics?.omissionNotice != nil,
                recoveryDirectory: intent.result.recoveryDirectory?.path, partialTranscriptPath: nil)
        }
        recovered.logLines.append("已核對輸出雜湊，找回上次完成但尚未保存工作紀錄的正式稿。")
        return recovered
    }
    public func recoverKnownJobs(_ jobs: [TranscriptionJob]) throws -> [TranscriptionJob] {
        try jobs.map { try recover(job: $0) ?? $0 }
    }
    /// Run on the writer queue only after a journal commit. Pending known jobs
    /// retain their intents; completed/deleted jobs no longer need them.
    public func prune(after snapshot: PersistenceSnapshot) {
        let pending = Set(snapshot.jobs.filter { !$0.stage.isTerminal || $0.stage == .interrupted }.map(\.id))
        guard let entries = try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil) else { return }
        for entry in entries where entry.pathExtension == "json" {
            guard let id = UUID(uuidString: entry.deletingPathExtension().lastPathComponent), !pending.contains(id) else { continue }
            let work = FileManager.default.temporaryDirectory.appendingPathComponent("record-to-text", isDirectory: true).appendingPathComponent(id.uuidString, isDirectory: true)
            do {
                if snapshot.jobs.contains(where: { $0.id == id && $0.stage == .completed }), FileManager.default.fileExists(atPath: work.path) { try FileManager.default.removeItem(at: work) }
                try FileManager.default.removeItem(at: entry)
            } catch { /* Keep the intent so a later durable snapshot can retry cleanup. */ }
        }
    }
    private static func digest(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    static func resolvedOutputDirectory(
        for sourceURL: URL,
        snapshot: JobSnapshot
    ) throws -> URL {
        switch snapshot.outputLocationMode {
        case .sameAsSource:
            return sourceURL.deletingLastPathComponent()
        case .fixedDirectory, .askEveryTime:
            guard !snapshot.outputDirectory.isEmpty else {
                throw CocoaError(.fileNoSuchFile)
            }
            return URL(fileURLWithPath: snapshot.outputDirectory, isDirectory: true)
        }
    }

    static func outputSuffix(
        _ base: String,
        sourceSlice: TranscriptionSourceSlice?
    ) -> String {
        guard let sourceSlice else {
            return base
        }
        return "\(base)_第\(sourceSlice.partIndex)-\(sourceSlice.partCount)段"
    }

    static let sourceUnavailableWarning = PipelineUpdate.warning(
        code: "source_unavailable_at_publish",
        message: "原始錄音已移動、改名或無法讀取，未能再次核對。逐字稿依開始時的錄音副本完成，已保留轉錄結果。"
    )

    func writeUniqueText(
        _ text: String,
        sourceURL: URL,
        directory: URL,
        suffix: String,
        publicationJob: TranscriptionJob? = nil,
        update: ((PipelineUpdate) -> Void)? = nil,
        publicationResult: ((URL) -> PipelineResult)? = nil
    ) throws -> URL {
        var directory = directory
        let besideSource = publicationJob?.snapshot.outputLocationMode == .sameAsSource
        var redirected = false
        while true {
            let candidate = OutputNameBuilder.availableOutputURL(
                sourceURL: sourceURL,
                directory: directory,
                suffix: suffix
            )
            do {
                if let publicationJob, let publicationResult {
                    try prepare(job: publicationJob, result: publicationResult(candidate), text: text)
                }
                try AtomicFileWriter.writeTextNew(text, to: candidate, createParent: !besideSource && publicationJob != nil)
                if redirected {
                    update?(.warning(code: "output_directory_moved",
                        message: "原錄音資料夾已移動，逐字稿已另存至：\(candidate.path)"))
                }
                return candidate
            } catch AtomicFileWriterError.posix(_, let code) where code == ENOENT && besideSource && !redirected {
                guard let path = publicationJob?.snapshot.outputDirectory, !path.isEmpty else {
                    throw CocoaError(.fileNoSuchFile)
                }
                let fallback = URL(fileURLWithPath: path, isDirectory: true).standardizedFileURL
                let old = directory.standardizedFileURL.path
                guard fallback.path != old, !fallback.path.hasPrefix(old + "/") else {
                    throw CocoaError(.fileNoSuchFile)
                }
                try FileManager.default.createDirectory(at: fallback, withIntermediateDirectories: true)
                directory = fallback
                redirected = true
            } catch AtomicFileWriterError.destinationExists {
                continue
            }
        }
    }

    static func writeSegmentManifest(
        _ manifest: AudioSegmentManifest,
        to destinationURL: URL
    ) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        try AtomicFileWriter.write(try encoder.encode(manifest), to: destinationURL)
    }

    static func writePrivateJSON<T: Encodable>(_ value: T, to url: URL) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        try AtomicFileWriter.write(try encoder.encode(value), to: url)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
    }

    static func writePartialTranscript(
        from manifestURL: URL,
        error: Error,
        to recoveryDirectory: URL
    ) throws {
        guard let data = try? Data(contentsOf: manifestURL),
              let manifest = try? JSONDecoder().decode(AudioSegmentManifest.self, from: data)
        else {
            return
        }
        var sections: [String] = []
        let fileManager = FileManager.default
        for segment in manifest.segments.sorted(by: { $0.segmentIndex < $1.segmentIndex }) {
            let outputURL = URL(fileURLWithPath: segment.outputPath)
            let partialURL = URL(fileURLWithPath: segment.outputPath + ".partial.txt")
            let outputText = fileManager.fileExists(atPath: outputURL.path)
                ? try? TextFileValidator.readNonEmptyUTF8(at: outputURL) : nil
            let partialText = fileManager.fileExists(atPath: partialURL.path)
                ? try? TextFileValidator.readNonEmptyUTF8(at: partialURL) : nil
            guard let text = outputText ?? partialText,
                  !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            else {
                continue
            }
            let label: String
            switch segment.status {
            case .completed: label = "已完成"
            case .completedWithGaps: label = "完成但有缺口"
            default: label = "未完成草稿"
            }
            sections.append("【第 \(segment.segmentIndex) 段｜\(label)】\n\(text)")
        }
        guard !sections.isEmpty else { return }
        let header = """
        【未完成逐字稿｜可能缺漏】
        失敗原因：\(error.localizedDescription)
        此檔僅供救援與人工整理，不代表完整正式逐字稿。

        """
        try AtomicFileWriter.writeText(
            header + sections.joined(separator: "\n\n"),
            to: recoveryDirectory.appendingPathComponent(RecoveryScanner.partialTranscriptFileName)
        )
    }

    static func preserveCloudRecoveryData(
        job: TranscriptionJob,
        stage: TranscriptionStage,
        error: Error,
        segmentManifestURL: URL,
        recoveryDirectory: URL,
        resending: Set<Int> = []
    ) throws -> URL {
        try CloudCheckpointDirectory.publish(to: recoveryDirectory, jobID: job.id) { staging in
            try writeCloudCheckpoint(job: job, stage: stage, error: error, segmentManifestURL: segmentManifestURL,
                                     staging: staging, final: recoveryDirectory, resending: resending)
        }
        return recoveryDirectory
    }

    private static func writeCloudCheckpoint(job: TranscriptionJob, stage: TranscriptionStage, error: Error,
                                      segmentManifestURL: URL, staging recoveryDirectory: URL, final: URL,
                                      resending: Set<Int>) throws {
        let fileManager = FileManager.default
        try writePartialTranscript(from: segmentManifestURL, error: error, to: recoveryDirectory)

        let sourceManifest = try JSONDecoder().decode(
            AudioSegmentManifest.self,
            from: try Data(contentsOf: segmentManifestURL)
        )
        let recoveredSegments = recoveryDirectory.appendingPathComponent(
            RecoveryScanner.segmentsDirectoryName,
            isDirectory: true
        )
        try fileManager.createDirectory(
            at: recoveredSegments,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )
        var recoveredRecords = try copyRecoveredCloudSegments(
            from: sourceManifest,
            to: recoveredSegments, final: final.appendingPathComponent(RecoveryScanner.segmentsDirectoryName),
            fileManager: fileManager
        )
        for i in recoveredRecords.indices where resending.contains(recoveredRecords[i].segmentIndex) {
            recoveredRecords[i].status = .failed
            recoveredRecords[i].completedEventCount = 0
            recoveredRecords[i].failureMessage = "可能漏稿"
        }
        var recoveredManifest = AudioSegmentManifest(
            schemaVersion: sourceManifest.schemaVersion,
            jobID: sourceManifest.jobID,
            sourceDurationSeconds: sourceManifest.sourceDurationSeconds,
            maximumSegmentDurationSeconds: sourceManifest.maximumSegmentDurationSeconds,
            expectedSegmentCount: sourceManifest.expectedSegmentCount,
            segments: recoveredRecords,
            speakerRoster: sourceManifest.speakerRoster
        )
        recoveredManifest.origin = sourceManifest.origin
        recoveredManifest.discardedDiagnostics = sourceManifest.discardedDiagnostics
        recoveredManifest.failureHistory = sourceManifest.failureHistory
        recoveredManifest.networkRecovery = sourceManifest.networkRecovery
        recoveredManifest.serviceRecovery = sourceManifest.serviceRecovery
        recoveredManifest.pendingDiscardedByRoot = sourceManifest.pendingDiscardedByRoot
        try writeSegmentManifest(
            recoveredManifest,
            to: recoveryDirectory.appendingPathComponent(RecoveryScanner.segmentManifestFileName)
        )
        try writeCloudRecoveryMetadata(job: job, stage: stage, error: error, to: recoveryDirectory)
    }

    private static func copyRecoveredCloudSegments(
        from sourceManifest: AudioSegmentManifest,
        to recoveredSegments: URL, final: URL,
        fileManager: FileManager
    ) throws -> [AudioSegmentRecord] {
        // Recovery keeps only completed text; MP3 segments are excluded so
        // audio retention does not duplicate sensitive source recordings.
        var recoveredRecords: [AudioSegmentRecord] = []
        for sourceRecord in sourceManifest.segments {
            let recoveredTranscript = recoveredSegments.appendingPathComponent(
                String(format: "segment-%04d.txt", sourceRecord.segmentIndex)
            )
            let sourceTranscript = URL(fileURLWithPath: sourceRecord.outputPath)
            if fileManager.fileExists(atPath: sourceTranscript.path) {
                try fileManager.copyItem(at: sourceTranscript, to: recoveredTranscript)
            }
            var recoveredTurnsPath: String?
            var recoveredTurnsHash: String?
            if let sourceTurnsPath = sourceRecord.turnsPath,
               let sourceTurnsHash = sourceRecord.turnsHash {
                let sourceTurns = URL(fileURLWithPath: sourceTurnsPath)
                if fileManager.fileExists(atPath: sourceTurns.path) {
                    let recoveredTurns = recoveredSegments.appendingPathComponent(
                        String(format: "segment-%04d.turns.json", sourceRecord.segmentIndex)
                    )
                    try fileManager.copyItem(at: sourceTurns, to: recoveredTurns)
                    try? fileManager.setAttributes([.posixPermissions: 0o600], ofItemAtPath: recoveredTurns.path)
                    recoveredTurnsPath = final.appendingPathComponent(recoveredTurns.lastPathComponent).path
                    recoveredTurnsHash = sourceTurnsHash
                }
            }
            var record = AudioSegmentRecord(
                segmentIndex: sourceRecord.segmentIndex,
                segmentCount: sourceRecord.segmentCount,
                startSeconds: sourceRecord.startSeconds,
                endSeconds: sourceRecord.endSeconds,
                audioPath: "",
                outputPath: final.appendingPathComponent(recoveredTranscript.lastPathComponent).path,
                status: sourceRecord.status,
                completedEventCount: sourceRecord.completedEventCount,
                failureMessage: sourceRecord.failureMessage,
                cloudMetadata: sourceRecord.cloudMetadata,
                reusedFromCheckpoint: sourceRecord.reusedFromCheckpoint,
                splitDepth: sourceRecord.splitDepth,
                rootSegmentID: sourceRecord.rootSegmentID,
                deadlineReason: sourceRecord.deadlineReason,
                diagnostic: sourceRecord.diagnostic,
                turnsPath: recoveredTurnsPath,
                turnsHash: recoveredTurnsHash
            )
            record.transcriptHash = sourceRecord.transcriptHash
            record.astraPrior = sourceRecord.astraPrior
            recoveredRecords.append(record)
        }
        return recoveredRecords
    }

    private static func writeCloudRecoveryMetadata(
        job: TranscriptionJob,
        stage: TranscriptionStage,
        error: Error,
        to recoveryDirectory: URL
    ) throws {
        struct CloudRecoveryMetadata: Codable {
            let schemaVersion: Int
            let recoveryKind: String
            let jobID: UUID
            let sourcePath: String
            let sourceSlice: TranscriptionSourceSlice?
            let backendType: ASRBackendType
            let failureStage: String
            let createdAt: Date
            let technicalError: String
            let checkpointFile: String
            let segmentsDirectory: String
            let partialTranscriptFile: String
        }
        let metadata = CloudRecoveryMetadata(
            schemaVersion: 2,
            recoveryKind: "cloudCheckpoint",
            jobID: job.id,
            sourcePath: job.sourcePath,
            sourceSlice: job.sourceSlice,
            backendType: job.snapshot.backendType,
            failureStage: stage.rawValue,
            createdAt: Date(),
            technicalError: error.localizedDescription,
            checkpointFile: RecoveryScanner.segmentManifestFileName,
            segmentsDirectory: RecoveryScanner.segmentsDirectoryName,
            partialTranscriptFile: RecoveryScanner.partialTranscriptFileName
        )
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        encoder.dateEncodingStrategy = .iso8601
        try AtomicFileWriter.write(
            try encoder.encode(metadata),
            to: recoveryDirectory.appendingPathComponent(RecoveryScanner.recoveryJSONFileName)
        )
    }

    func writePreservedRawTranscript(
        job: TranscriptionJob,
        sourceURL: URL,
        rawTranscriptURL: URL,
        outputDirectory: URL,
        update: (PipelineUpdate) -> Void
    ) -> URL? {
        guard job.snapshot.keepRawTranscript else { return nil }
        do {
            let rawText = try OutputContractValidator.readTranscript(at: rawTranscriptURL)
            return try writeUniqueText(
                rawText, sourceURL: sourceURL, directory: outputDirectory,
                suffix: Self.outputSuffix(job.snapshot.rawFilenameSuffix, sourceSlice: job.sourceSlice)
            )
        } catch {
            update(.warning(
                code: "raw_transcript_write_failed",
                message: "正式繁體逐字稿已完成，但無法另外保留 Qwen 原始稿：\(error.localizedDescription)"
            ))
            return nil
        }
    }

    static func preserveCloudSafetyGapRecoveryIfNeeded(
        blockedSegments: [AudioSegmentRecord],
        mergeableSegments: [AudioSegmentRecord],
        job: TranscriptionJob,
        segmentManifestURL: URL,
        paths: ApplicationPaths,
        update: (PipelineUpdate) -> Void
    ) -> URL? {
        let omissions = mergeableSegments.filter { $0.diagnostic?.timestampReview?.suspectsOmission == true }.map(\.segmentIndex)
        guard !blockedSegments.isEmpty || !omissions.isEmpty,
              mergeableSegments.contains(where: { ($0.status == .completed || $0.status == .completedWithGaps)
                  && $0.diagnostic?.timestampReview?.suspectsOmission != true })
        else { return nil }
        let recoveryDirectory = paths.tempRecovery.appendingPathComponent(job.id.uuidString, isDirectory: true)
        do {
            return try preserveCloudRecoveryData(
                job: job, stage: .transcribing,
                error: CloudGapSummaryError(blockedIndices: blockedSegments.map(\.segmentIndex), omissionIndices: omissions),
                segmentManifestURL: segmentManifestURL, recoveryDirectory: recoveryDirectory, resending: Set(omissions)
            )
        } catch {
            update(.warning(
                code: "cloud_gap_recovery_incomplete",
                message: "其餘片段已產生輸出，但無法保存「只重送未完成片段」的檢查點：\(error.localizedDescription)"
            ))
            return nil
        }
    }
}

private struct CloudGapSummaryError: LocalizedError {
    let blockedIndices: [Int]
    let omissionIndices: [Int]

    var errorDescription: String? {
        func labels(_ indices: [Int]) -> String { indices.map(String.init).joined(separator: "、") }
        var parts: [String] = []
        if !blockedIndices.isEmpty { parts.append("第 \(labels(blockedIndices)) 段遭 Google 內容安全政策攔截") }
        if !omissionIndices.isEmpty { parts.append("第 \(labels(omissionIndices)) 段可能漏稿") }
        return parts.joined(separator: "；") + "；其餘片段已繼續完成。"
    }
}
