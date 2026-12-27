import Foundation
import CryptoKit

public struct ReusableCloudSegment: Equatable, Sendable {
    public let segmentIndex: Int
    public let transcript: String
    public let status: AudioSegmentStatus
    public let metadata: CloudTranscriptionMetadata?
    public let diagnostic: CloudSegmentDiagnostic?
    public let astraTurns: AstraSegmentTurns?

    public init(
        segmentIndex: Int,
        transcript: String,
        status: AudioSegmentStatus,
        metadata: CloudTranscriptionMetadata?,
        diagnostic: CloudSegmentDiagnostic? = nil,
        astraTurns: AstraSegmentTurns? = nil
    ) {
        self.segmentIndex = segmentIndex
        self.transcript = transcript
        self.status = status
        self.metadata = metadata
        self.diagnostic = diagnostic
        self.astraTurns = astraTurns
    }
}

public struct CloudResumeCheckpoint: Equatable, Sendable {
    public let recoveryDirectory: URL
    public let plan: AudioSegmentationPlan
    public let reusableSegments: [Int: ReusableCloudSegment]
    public var rootSegmentIDs: [Int: UUID] = [:]
    public var discardedDiagnostics: [CloudSegmentDiagnostic] = []
    public var failureHistory: CloudFailureHistory?
    public var pendingDiscardedByRoot: [UUID: [CloudDiscardedModelUsage]] = [:]
    public let splitDepths: [Int: Int]
    public let speakerRoster: SpeakerRoster?

    public init(
        recoveryDirectory: URL,
        plan: AudioSegmentationPlan,
        reusableSegments: [Int: ReusableCloudSegment],
        splitDepths: [Int: Int] = [:],
        speakerRoster: SpeakerRoster? = nil
    ) {
        self.recoveryDirectory = recoveryDirectory
        self.plan = plan
        self.reusableSegments = reusableSegments
        self.splitDepths = splitDepths
        self.speakerRoster = speakerRoster
    }
}

public enum CloudResumeCheckpointError: LocalizedError, Equatable {
    case outsideManagedRecoveryRoot
    case missingRecoveryMetadata
    case incompatibleRecovery(String)
    case missingManifest
    case invalidManifest(String)
    case noReusableSegments

    public var errorDescription: String? {
        switch self {
        case .outsideManagedRecoveryRoot:
            return "復原資料不在 record-to-text 管理的 Temp-Recovery 範圍內。"
        case .missingRecoveryMetadata:
            return "復原資料缺少有效的 recovery.json。"
        case let .incompatibleRecovery(reason):
            return "復原資料與目前工作不相容：\(reason)"
        case .missingManifest:
            return "復原資料缺少 segment-manifest.json。"
        case let .invalidManifest(reason):
            return "復原分段紀錄無法安全續跑：\(reason)"
        case .noReusableSegments:
            return "復原資料中沒有可安全重用的已完成片段。"
        }
    }
}

public enum CloudResumeCheckpointLoader {
    /// Read-only presentation check. Execution rechecks against probed audio.
    public static func containsUsableCheckpoint(
        for job: TranscriptionJob, paths: ApplicationPaths
    ) -> Bool {
        guard job.snapshot.backendType != .localQwen, job.stage.isTerminal,
              let path = job.failure?.recoveryDirectory,
              FileManager.default.fileExists(atPath: job.sourcePath) else { return false }
        let directory = URL(fileURLWithPath: path).standardizedFileURL.resolvingSymlinksInPath()
        guard directory.deletingLastPathComponent() == paths.tempRecovery.standardizedFileURL.resolvingSymlinksInPath(),
              let data = try? Data(contentsOf: directory.appendingPathComponent(RecoveryScanner.segmentManifestFileName)),
              let manifest = try? JSONDecoder().decode(AudioSegmentManifest.self, from: data),
              let checkpoint = try? load(recoveryDirectory: directory, job: job,
                  sourceDuration: manifest.sourceDurationSeconds,
                  sourceTimeOffset: job.sourceSlice?.startSeconds ?? 0,
                  maximumSegmentDuration: manifest.maximumSegmentDurationSeconds, paths: paths,
                  allowCrossCloudBackend: job.continuationParentJobID != nil)
        else { return false }
        return job.stage != .completed || checkpoint.reusableSegments.count < checkpoint.plan.expectedSegmentCount
    }

    public static func load(
        recoveryDirectory: URL,
        job: TranscriptionJob,
        sourceDuration: TimeInterval,
        sourceTimeOffset: TimeInterval,
        maximumSegmentDuration: TimeInterval,
        paths: ApplicationPaths,
        allowCrossCloudBackend: Bool = false,
        verifiedSource: RecordingID? = nil,
        fileManager: FileManager = .default
    ) throws -> CloudResumeCheckpoint {
        let managedRoot = paths.tempRecovery
            .standardizedFileURL
            .resolvingSymlinksInPath()
        let resolvedDirectory = recoveryDirectory
            .standardizedFileURL
            .resolvingSymlinksInPath()
        guard resolvedDirectory.deletingLastPathComponent().path
            == managedRoot.path
        else {
            throw CloudResumeCheckpointError.outsideManagedRecoveryRoot
        }

        let metadataURL = resolvedDirectory.appendingPathComponent(
            RecoveryScanner.recoveryJSONFileName
        )
        guard let metadataData = try? Data(contentsOf: metadataURL) else {
            throw CloudResumeCheckpointError.missingRecoveryMetadata
        }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        guard let metadata = try? decoder.decode(
            RecoveryScanner.RecoveryMetadata.self,
            from: metadataData
        ) else {
            throw CloudResumeCheckpointError.missingRecoveryMetadata
        }
        guard metadata.schemaVersion >= 2,
              metadata.recoveryKind == "cloudCheckpoint"
        else {
            throw CloudResumeCheckpointError.incompatibleRecovery(
                "不是可續跑的雲端片段檢查點"
            )
        }
        guard standardizedPath(metadata.sourcePath) == standardizedPath(job.sourcePath) else {
            throw CloudResumeCheckpointError.incompatibleRecovery(
                "來源錄音路徑不同"
            )
        }
        guard metadata.sourceSlice == job.sourceSlice else {
            throw CloudResumeCheckpointError.incompatibleRecovery(
                "來源時間範圍不同"
            )
        }
        let backendCompatible: Bool
        if allowCrossCloudBackend {
            backendCompatible = metadata.backendType == job.snapshot.backendType && job.snapshot.backendType != .localQwen ||
                ([.vertexAI, .googleAIStudio].contains(job.snapshot.backendType) &&
                 [.vertexAI, .googleAIStudio].contains(metadata.backendType))
        } else {
            backendCompatible = metadata.backendType == job.snapshot.backendType && job.snapshot.backendType != .localQwen
        }
        guard backendCompatible else {
            throw CloudResumeCheckpointError.incompatibleRecovery(
                "雲端後端不同"
            )
        }

        let manifestURL = resolvedDirectory.appendingPathComponent(
            RecoveryScanner.segmentManifestFileName
        )
        guard let manifestData = try? Data(contentsOf: manifestURL),
              let manifest = try? JSONDecoder().decode(
                  AudioSegmentManifest.self,
                  from: manifestData
              )
        else {
            throw CloudResumeCheckpointError.missingManifest
        }
        guard let origin = manifest.origin, origin.version == 1,
              origin.coordinate == "absolute-seconds", origin.contract == job.snapshot.outputContract,
              origin.matchesProfile(job.snapshot),
              origin.backend == metadata.backendType,
              origin.backend != .openAI || origin.model == job.snapshot.requestedModelID,
              UUID(uuidString: resolvedDirectory.lastPathComponent) == metadata.jobID,
              metadata.jobID == manifest.jobID,
              manifest.jobID == job.id || manifest.jobID == (job.checkpointOwnerID ?? job.continuationParentJobID),
              !((try? recoveryDirectory.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink) ?? true)
        else { throw CloudResumeCheckpointError.incompatibleRecovery("來源或工作關係無法驗證，請取回部分稿或另建工作。") }
        let actual = try verifiedSource ?? RecordingID(checking: job.sourceURL)
        guard origin.source == actual else { throw RecordingID.changed }
        guard manifest.expectedSegmentCount > 0,
              manifest.segments.count == manifest.expectedSegmentCount
        else {
            throw CloudResumeCheckpointError.invalidManifest(
                "分段數量不一致"
            )
        }
        guard abs(manifest.sourceDurationSeconds - sourceDuration) <= 0.001 else {
            throw CloudResumeCheckpointError.incompatibleRecovery(
                "來源長度與檢查點不同，舊檢查點可能沒有涵蓋整份錄音，請另建工作從頭轉錄"
            )
        }
        // Build 33 recorded 15-minute segments. New long plans also have a
        // request digest. Apply an approved shorter cap only to pending audio.
        let storedLimit = manifest.maximumSegmentDurationSeconds
        let shortenPending = job.snapshot.backendType == .openAI && job.snapshot.openAI.mode == .deep
            && (storedLimit == OpenAIMode.legacyDeepSegmentSeconds || (origin.astraRequestDigest != nil && storedLimit == 600))
            && maximumSegmentDuration == OpenAIMode.deep.limit
        guard shortenPending || abs(storedLimit - maximumSegmentDuration) <= 0.001 else {
            throw CloudResumeCheckpointError.incompatibleRecovery(
                "分段上限已改變"
            )
        }

        let ordered = manifest.segments.sorted {
            $0.segmentIndex < $1.segmentIndex
        }
        var planSegments: [PlannedAudioSegment] = []
        var reusable: [Int: ReusableCloudSegment] = [:]
        var rootSegmentIDs: [Int: UUID] = [:]
        var splitDepths: [Int: Int] = [:]
        var expectedAbsoluteStart = sourceTimeOffset
        let recoverySegmentsDirectory = resolvedDirectory
            .appendingPathComponent(
                RecoveryScanner.segmentsDirectoryName,
                isDirectory: true
            )
            .standardizedFileURL
            .resolvingSymlinksInPath()

        for (zeroBasedIndex, record) in ordered.enumerated() {
            let expectedIndex = zeroBasedIndex + 1
            guard record.segmentIndex == expectedIndex,
                  record.segmentCount == manifest.expectedSegmentCount,
                  record.startSeconds.isFinite,
                  record.endSeconds.isFinite,
                  abs(record.startSeconds - expectedAbsoluteStart) <= 0.001,
                  record.endSeconds > record.startSeconds
            else {
                throw CloudResumeCheckpointError.invalidManifest(
                    "分段編號、順序或邊界不連續"
                )
            }
            let duration = record.endSeconds - record.startSeconds
            guard duration <= (shortenPending ? storedLimit : maximumSegmentDuration) + 0.001 else {
                throw CloudResumeCheckpointError.invalidManifest(
                    "第 \(record.segmentIndex) 段超過目前上限"
                )
            }
            let relativeStart = record.startSeconds - sourceTimeOffset
            guard relativeStart >= -0.001 else {
                throw CloudResumeCheckpointError.invalidManifest(
                    "第 \(record.segmentIndex) 段起點早於來源範圍"
                )
            }
            let completed = record.status == .completed || record.status == .completedWithGaps
            let plannedIndex = planSegments.count + 1
            let pieces = shortenPending && !completed ? max(1, Int(ceil(duration / maximumSegmentDuration))) : 1
            for piece in 0..<pieces {
                let index = planSegments.count + 1
                let start = duration * Double(piece) / Double(pieces)
                let end = duration * Double(piece + 1) / Double(pieces)
                planSegments.append(.init(index: index, startSeconds: max(relativeStart, 0) + start,
                                          durationSeconds: end - start))
                // Keep the root allowance and any prior discarded usage shared.
                rootSegmentIDs[index] = record.rootSegmentID
                splitDepths[index] = max(record.splitDepth ?? 0, 0)
            }
            expectedAbsoluteStart = record.endSeconds

            guard completed, record.completedEventCount == 1 else {
                continue
            }
            let transcriptURL = URL(fileURLWithPath: record.outputPath)
                .standardizedFileURL
                .resolvingSymlinksInPath()
            guard recoverySegmentsDirectory.deletingLastPathComponent().path == resolvedDirectory.path,
                  transcriptURL.deletingLastPathComponent().path
                    == recoverySegmentsDirectory.path,
                  (try? transcriptURL.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true,
                  let data = try? Data(contentsOf: transcriptURL),
                  record.transcriptHash == SHA256.hash(data: data).map({ String(format: "%02x", $0) }).joined(),
                  let transcript = String(data: data, encoding: .utf8)
            else {
                continue
            }
            if let diagnostic = record.diagnostic, let marker = diagnostic.silenceMarker {
                guard marker == transcript, diagnostic.startSeconds == record.startSeconds,
                      diagnostic.endSeconds == record.endSeconds else { throw CloudResumeCheckpointError.noReusableSegments }
            } else {
                do {
                    _ = try OutputContractValidator.validate(text: transcript, path: transcriptURL.path,
                        canonicalPrompt: job.snapshot.prompt, terms: job.snapshot.terms,
                        recordingContextBlock: CloudRecordingContext.referenceBlock(job.snapshot.cloudRecordingContext))
                } catch {
                    throw CloudResumeCheckpointError.noReusableSegments
                }
            }
            if job.snapshot.openAI.references?.carryTerms == true, job.snapshot.backendType == .openAI {
                let inputs = AstraPriorSegment.inputs(ordered,before:zeroBasedIndex)
                guard record.astraPrior == inputs, inputs.count == min(2, zeroBasedIndex) else {
                    throw CloudResumeCheckpointError.incompatibleRecovery("詞彙參照的來源片段已變更，請先取回已完成的內容。")
                }
            }
            let loadedTurns = try loadReusableTurns(
                for: record,
                transcript: transcript,
                recoverySegmentsDirectory: recoverySegmentsDirectory
            )
            reusable[plannedIndex] = ReusableCloudSegment(
                segmentIndex: plannedIndex,
                transcript: transcript,
                status: record.status,
                metadata: record.cloudMetadata,
                diagnostic: record.diagnostic,
                astraTurns: loadedTurns
            )
        }

        guard reusable.count == ordered.filter({ $0.status == .completed || $0.status == .completedWithGaps }).count else {
            throw CloudResumeCheckpointError.noReusableSegments
        }
        guard abs(
            expectedAbsoluteStart
                - (sourceTimeOffset + sourceDuration)
        ) <= 0.001 else {
            throw CloudResumeCheckpointError.invalidManifest(
                "最後一段沒有覆蓋到來源結尾"
            )
        }
        guard !reusable.isEmpty else {
            throw CloudResumeCheckpointError.noReusableSegments
        }

        var checkpoint = CloudResumeCheckpoint(
            recoveryDirectory: resolvedDirectory,
            plan: AudioSegmentationPlan(
                sourceDurationSeconds: sourceDuration,
                // A resumed manifest can still contain long verified segments.
                maximumSegmentDurationSeconds: shortenPending ? storedLimit : maximumSegmentDuration,
                segments: planSegments
            ),
            reusableSegments: reusable,
            splitDepths: splitDepths,
            speakerRoster: manifest.speakerRoster
        )
        checkpoint.rootSegmentIDs = rootSegmentIDs
        checkpoint.discardedDiagnostics = manifest.discardedDiagnostics ?? []
        checkpoint.failureHistory = manifest.failureHistory
        if let storedPending = manifest.pendingDiscardedByRoot {
            var parsed: [UUID: [CloudDiscardedModelUsage]] = [:]
            for (key, entries) in storedPending {
                guard let uuid = UUID(uuidString: key), !entries.isEmpty else { continue }
                parsed[uuid] = CloudTranscriptionMetadata.mergedDiscardedEntries(parsed[uuid], entries)
            }
            checkpoint.pendingDiscardedByRoot = parsed
        } else if let discardedDiagnostics = manifest.discardedDiagnostics, !discardedDiagnostics.isEmpty {
            var recovered: [UUID: [CloudDiscardedModelUsage]] = [:]
            for diag in discardedDiagnostics where diag.outcome == .split {
                guard let usage = diag.discardedUsage else { continue }
                let covering = ordered.filter { record in
                    record.startSeconds >= diag.startSeconds - 0.001
                        && record.endSeconds <= diag.endSeconds + 0.001
                }
                let rootIDs = Set(covering.compactMap(\.rootSegmentID))
                guard rootIDs.count == 1, let rootID = rootIDs.first else { continue }
                let alreadyAbsorbed = covering.contains { record in
                    guard record.status == .completed || record.status == .completedWithGaps else { return false }
                    return record.cloudMetadata?.discardedTruncatedUsage != nil
                        || !(record.cloudMetadata?.discardedTruncatedByModel?.isEmpty ?? true)
                }
                guard !alreadyAbsorbed else { continue }
                let inferredModel = diag.attempts?.last(where: { $0.modelID != nil })?.modelID
                    ?? job.snapshot.requestedModelID
                recovered[rootID] = CloudTranscriptionMetadata.mergedDiscardedEntries(
                    recovered[rootID],
                    [CloudDiscardedModelUsage(modelID: inferredModel, usage: usage)]
                )
            }
            checkpoint.pendingDiscardedByRoot = recovered
        }
        return checkpoint
    }

    private static func loadReusableTurns(
        for record: AudioSegmentRecord,
        transcript: String,
        recoverySegmentsDirectory: URL
    ) throws -> AstraSegmentTurns? {
        guard record.turnsPath != nil || record.turnsHash != nil else {
            return nil
        }
        guard let rawTurnsPath = record.turnsPath,
              let expectedHash = record.turnsHash else {
            throw CloudResumeCheckpointError.noReusableSegments
        }
        let rawURL = URL(fileURLWithPath: rawTurnsPath)
        let candidateInDir = recoverySegmentsDirectory.appendingPathComponent(rawURL.lastPathComponent)
        let resolvedRaw = rawURL.standardizedFileURL.resolvingSymlinksInPath()
        let resolvedCandidate = candidateInDir.standardizedFileURL.resolvingSymlinksInPath()
        let values = try? candidateInDir.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])
        guard resolvedRaw.path == resolvedCandidate.path,
              resolvedCandidate.deletingLastPathComponent().path == recoverySegmentsDirectory.path,
              values?.isRegularFile == true,
              values?.isSymbolicLink == false,
              let turnsData = try? Data(contentsOf: candidateInDir),
              SHA256.hash(data: turnsData).map({ String(format: "%02x", $0) }).joined() == expectedHash,
              let decoded = try? JSONDecoder().decode(AstraSegmentTurns.self, from: turnsData),
              decoded.isValid(for: transcript) else {
            throw CloudResumeCheckpointError.noReusableSegments
        }
        let expectedBounds = AudioRange(
            Int((record.startSeconds * 1000).rounded()),
            Int((record.endSeconds * 1000).rounded())
        )
        guard decoded.bounds == expectedBounds else {
            throw CloudResumeCheckpointError.noReusableSegments
        }
        if let review = record.diagnostic?.timestampReview,
           review.needsReview != decoded.timestampNeedsReview {
            throw CloudResumeCheckpointError.noReusableSegments
        }
        return decoded
    }

    private static func standardizedPath(_ path: String) -> String {
        URL(fileURLWithPath: path).standardizedFileURL.path
    }

    /// Cancellation creates recovery data only when there is actual text to
    /// retrieve. A freshly-created manifest with no completed output is not a
    /// useful checkpoint and should disappear with the normal temp cleanup.
    static func containsRecoverableText(
        manifestURL: URL,
        fileManager: FileManager = .default
    ) -> Bool {
        guard let data = try? Data(contentsOf: manifestURL),
              let manifest = try? JSONDecoder().decode(AudioSegmentManifest.self, from: data)
        else {
            return false
        }
        return manifest.segments.contains { segment in
            let completed = URL(fileURLWithPath: segment.outputPath)
            let partial = URL(fileURLWithPath: segment.outputPath + ".partial.txt")
            return [completed, partial].contains { url in
                fileManager.fileExists(atPath: url.path)
                    && (try? TextFileValidator.readNonEmptyUTF8(at: url)) != nil
            }
        }
    }

    static func loadForExecution(
        job: TranscriptionJob,
        metadata: AudioMetadata,
        sourceTimeOffset: Double,
        segmentLimit: TimeInterval,
        paths: ApplicationPaths,
        update: (PipelineUpdate) -> Void
    ) throws -> CloudResumeCheckpoint? {
        guard let rawRecoveryPath = job.resumeFromRecoveryDirectory else { return nil }
        let loaded = try load(
            recoveryDirectory: URL(fileURLWithPath: rawRecoveryPath, isDirectory: true),
            job: job, sourceDuration: metadata.duration, sourceTimeOffset: sourceTimeOffset,
            maximumSegmentDuration: segmentLimit, paths: paths,
            allowCrossCloudBackend: job.continuationParentJobID != nil,
            verifiedSource: job.verifiedRecording, fileManager: FileManager.default
        )
        update(.log(level: "info", message: "已驗證雲端復原檢查點，將重用 \(loaded.reusableSegments.count) 個已完成片段。"))
        return loaded
    }

    static func seedReusableSegments(
        from checkpoint: CloudResumeCheckpoint,
        into manifest: inout AudioSegmentManifest,
        speakerRoster: inout SpeakerRoster,
        segmentsDirectory: URL,
        openAI: Bool,
        carryTerms: Bool,
        terms: [String]
    ) throws {
        manifest.discardedDiagnostics = checkpoint.discardedDiagnostics.map {
            var diagnostic = $0
            diagnostic.reusedFromCheckpoint = true
            return diagnostic
        }
        for segmentIndex in checkpoint.reusableSegments.keys.sorted() {
            guard let reusable = checkpoint.reusableSegments[segmentIndex],
                  manifest.segments.indices.contains(segmentIndex - 1)
            else { continue }
            let idx = segmentIndex - 1
            let record = manifest.segments[idx]
            let destination = URL(fileURLWithPath: record.outputPath)
            let checked = openAI || reusable.diagnostic?.verifiedSilence == true
                ? TranscriptTimestampResult(text: reusable.transcript, review: reusable.diagnostic?.timestampReview ?? .init(disposition: .unchanged, issues: []))
                : TranscriptTimestampValidator.validate(text: reusable.transcript, startSeconds: record.startSeconds, endSeconds: record.endSeconds)
            try AtomicFileWriter.writeText(checked.text, to: destination)
            manifest.segments[idx].transcriptHash = try FileIntegrity.sha256(of: destination)
            if let reusableTurns = reusable.astraTurns {
                let turnsURL = record.turnsPath.map { URL(fileURLWithPath: $0) }
                    ?? segmentsDirectory.appendingPathComponent(String(format: "segment-%04d.turns.json", segmentIndex))
                try OutputPublicationStore.writePrivateJSON(reusableTurns, to: turnsURL)
                manifest.segments[idx].turnsPath = turnsURL.path
                manifest.segments[idx].turnsHash = try FileIntegrity.sha256(of: turnsURL)
            } else {
                manifest.segments[idx].turnsPath = nil
                manifest.segments[idx].turnsHash = nil
            }
            var diagnostic = reusable.diagnostic ?? CloudSegmentDiagnostic(
                startSeconds: record.startSeconds, endSeconds: record.endSeconds, outcome: .completed
            )
            diagnostic.reusedFromCheckpoint = true
            if checked.review.needsReview || checked.review.suspectsOmission || diagnostic.timestampReview == nil { diagnostic.timestampReview = checked.review }
            manifest.segments[idx].diagnostic = diagnostic
            manifest.segments[idx].status = reusable.status
            manifest.segments[idx].completedEventCount = 1
            manifest.segments[idx].failureMessage = nil
            manifest.segments[idx].cloudMetadata = reusable.metadata
            manifest.segments[idx].reusedFromCheckpoint = true
            if carryTerms {
                manifest.segments[idx].astraPrior = AstraPriorSegment.inputs(manifest.segments, before: idx)
            }
            if !openAI {
                speakerRoster.observe(transcript: checked.text, segmentIndex: segmentIndex, knownTerms: terms)
            }
        }
        manifest.speakerRoster = speakerRoster
    }

    static func reuseCompletedSegmentIfPresent(
        at zeroBasedIndex: Int,
        manifest: AudioSegmentManifest,
        update: (PipelineUpdate) -> Void
    ) -> Bool {
        let totalSegments = manifest.expectedSegmentCount
        let record = manifest.segments[zeroBasedIndex]
        let transcriptURL = URL(fileURLWithPath: record.outputPath)
        guard (record.status == .completed || record.status == .completedWithGaps),
              record.completedEventCount == 1,
              record.reusedFromCheckpoint == true,
              (try? TextFileValidator.readNonEmptyUTF8(at: transcriptURL)) != nil
        else { return false }
        let segmentIndex = record.segmentIndex
        let maxProgress = 8.0 + (Double(segmentIndex) / Double(totalSegments)) * 80.0
        update(.log(level: "info", message: "［第 \(segmentIndex)/\(totalSegments) 段］沿用已完成檢查點，不重新壓縮、上傳或計費轉錄。"))
        if let metadata = record.cloudMetadata {
            CloudFailureDiagnostic.emitCloudMetadataLog(metadata, segmentIndex: segmentIndex, segmentCount: totalSegments, update: update)
        }
        update(.progress(current: maxProgress, total: 100, unit: "percent|\(segmentIndex)|\(totalSegments)"))
        return true
    }
}
