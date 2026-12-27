import Darwin
import Foundation

/// What one run proved about the recording it is working from.
public struct LocalSourceFacts: Equatable, Sendable {
    /// SHA-256 over every byte of the source file, never a header or a sample.
    public let sha256: String
    public let byteCount: Int64
    /// Auxiliary stability check only. Two runs must never skip the content hash
    /// because this happens to match.
    public let attributeSignature: String
}

public enum LocalSourceVerificationError: LocalizedError, Equatable {
    case attributesChanged(path: String, before: String, after: String)
    case snapshotContentDiffers(path: String, sourceSHA256: String, snapshotSHA256: String)
    case snapshotSizeDiffers(path: String, source: Int64, snapshot: Int64)
    case sourceChanged(path: String, expected: String, actual: String)

    public var code: String {
        switch self {
        case .attributesChanged, .snapshotContentDiffers, .snapshotSizeDiffers, .sourceChanged:
            return "local_source_changed"
        }
    }

    public var errorDescription: String? {
        switch self {
        case let .attributesChanged(path, before, after):
            return "來源音檔在複製／hash 期間屬性改變（\(before.prefix(12))… → \(after.prefix(12))…），已停止：\(path)"
        case let .snapshotContentDiffers(path, sourceSHA256, snapshotSHA256):
            return "來源 snapshot 內容與原檔不符（原檔 \(sourceSHA256.prefix(12))…，snapshot \(snapshotSHA256.prefix(12))…），已停止：\(path)"
        case let .snapshotSizeDiffers(path, source, snapshot):
            return "來源 snapshot 大小 \(snapshot) bytes 與原檔 \(source) bytes 不符：\(path)"
        case let .sourceChanged(path, expected, actual):
            return "原始音檔在處理期間被改動（記錄 \(expected.prefix(12))…，目前 \(actual.prefix(12))…）；已提交的結果保留，但不得宣稱已為新來源完成：\(path)"
        }
    }
}

/// Establishes and re-checks source identity for the local pipeline.
///
/// Phase 0 §2.1: work from an app-private snapshot so the pipeline never
/// re-reads a file an external process can overwrite mid-run, prove the copy is
/// byte-identical with two independent reads, and re-verify the original before
/// publishing anything.
public enum LocalSourceVerification {

    /// Fixed name for the §2.1 source snapshot inside a job working directory.
    ///
    /// Extensionless on purpose: `RecoveryScanner` matches temp entries by exact
    /// name, and ffmpeg identifies the container from content, so keeping the
    /// source's extension would only turn the snapshot into an "unknown" entry.
    public static let snapshotFileName = "source-snapshot"

    /// Size, nanosecond timestamps, inode, device, flags and mode digested into one comparable string.
    public static func attributeSignature(
        of url: URL,
        fileManager: FileManager = .default
    ) throws -> String {
        let attributes = try fileManager.attributesOfItem(atPath: url.path)
        var st = stat()
        let status = url.withUnsafeFileSystemRepresentation { path -> Int32 in
            guard let path else { return -1 }
            return Darwin.lstat(path, &st)
        }
        guard status == 0 else {
            throw NSError(
                domain: NSPOSIXErrorDomain,
                code: Int(errno),
                userInfo: [NSFilePathErrorKey: url.path]
            )
        }
        func value(_ key: FileAttributeKey) -> String {
            (attributes[key] as? NSObject)?.description ?? "-"
        }
        let payload = [
            value(.size),
            value(.modificationDate),
            value(.creationDate),
            value(.posixPermissions),
            value(.systemNumber),
            // Without the inode, a rename-swap that happens to land on the same
            // size and timestamp looks identical. Attributes stay auxiliary —
            // the content digest is what decides — but this closes the cheapest
            // hole in them.
            value(.systemFileNumber),
            value(.referenceCount),
            value(.type),
            String(st.st_dev),
            String(st.st_ino),
            String(st.st_mode),
            String(st.st_nlink),
            String(st.st_size),
            "\(st.st_mtimespec.tv_sec).\(st.st_mtimespec.tv_nsec)",
            "\(st.st_ctimespec.tv_sec).\(st.st_ctimespec.tv_nsec)",
            "\(st.st_birthtimespec.tv_sec).\(st.st_birthtimespec.tv_nsec)",
            String(st.st_flags),
            String(st.st_gen)
        ].joined(separator: "\u{0000}")
        return LocalDigest.sha256(payload)
    }

    /// §2.1 steps 1–2: snapshot, then prove the snapshot and the source agree.
    ///
    /// Hashing the copy and the original separately and requiring equality is
    /// what makes a single unstable read unacceptable: a file being rewritten
    /// underneath the copy shows up either as an attribute change or as two
    /// digests that do not match.
    public static func snapshotAndVerify(
        sourceURL: URL,
        snapshotURL: URL,
        fileManager: FileManager = .default
    ) async throws -> LocalSourceFacts {
        try Task.checkCancellation()
        let before = try attributeSignature(of: sourceURL, fileManager: fileManager)
        let sourceByteCount = try byteCount(of: sourceURL, fileManager: fileManager)

        try LocalSourceSnapshot.create(
            from: sourceURL,
            to: snapshotURL,
            fileManager: fileManager
        )
        try Task.checkCancellation()

        let afterCopy = try attributeSignature(of: sourceURL, fileManager: fileManager)
        guard afterCopy == before else {
            throw LocalSourceVerificationError.attributesChanged(
                path: sourceURL.path, before: before, after: afterCopy
            )
        }

        let snapshotSHA256 = try await LocalContentHasher.sha256(
            of: snapshotURL, fileManager: fileManager
        )
        try Task.checkCancellation()
        let sourceSHA256 = try await LocalContentHasher.sha256(
            of: sourceURL, fileManager: fileManager
        )
        guard snapshotSHA256 == sourceSHA256 else {
            throw LocalSourceVerificationError.snapshotContentDiffers(
                path: sourceURL.path,
                sourceSHA256: sourceSHA256,
                snapshotSHA256: snapshotSHA256
            )
        }

        let snapshotByteCount = try byteCount(of: snapshotURL, fileManager: fileManager)
        guard snapshotByteCount == sourceByteCount else {
            throw LocalSourceVerificationError.snapshotSizeDiffers(
                path: snapshotURL.path,
                source: sourceByteCount,
                snapshot: snapshotByteCount
            )
        }

        let afterHash = try attributeSignature(of: sourceURL, fileManager: fileManager)
        guard afterHash == afterCopy else {
            throw LocalSourceVerificationError.attributesChanged(
                path: sourceURL.path, before: afterCopy, after: afterHash
            )
        }
        return LocalSourceFacts(
            sha256: sourceSHA256,
            byteCount: sourceByteCount,
            attributeSignature: afterHash
        )
    }

    /// §2.1 step 3: the original must still be the bytes the plan was frozen for.
    ///
    /// Called again before a new official transcript is published. A changed
    /// source keeps the snapshot's committed results but must not be reported as
    /// finished work for the new content.
    public static func confirmUnchanged(
        sourceURL: URL,
        expectedSHA256: String,
        fileManager: FileManager = .default
    ) async throws -> LocalSourceFacts {
        try Task.checkCancellation()
        let actual = try await LocalContentHasher.sha256(
            of: sourceURL, fileManager: fileManager
        )
        guard actual == expectedSHA256 else {
            throw LocalSourceVerificationError.sourceChanged(
                path: sourceURL.path,
                expected: expectedSHA256,
                actual: actual
            )
        }
        return LocalSourceFacts(
            sha256: actual,
            byteCount: try byteCount(of: sourceURL, fileManager: fileManager),
            attributeSignature: try attributeSignature(of: sourceURL, fileManager: fileManager)
        )
    }

    /// Publication check. The transcript was made from a verified private
    /// snapshot, so an original that was moved or cannot be read does not make it
    /// wrong. Only an original with different bytes does.
    ///
    /// Returns `false` when the original could not be read again.
    public static func confirmNotReplaced(
        sourceURL: URL,
        expectedSHA256: String,
        fileManager: FileManager = .default
    ) async throws -> Bool {
        do {
            _ = try await confirmUnchanged(
                sourceURL: sourceURL, expectedSHA256: expectedSHA256, fileManager: fileManager
            )
            return true
        } catch let error as LocalSourceVerificationError {
            throw error
        } catch {
            // A cancelled read must stop the job, not pass as an unreadable file.
            if error is CancellationError { throw error }
            try Task.checkCancellation()
            return false
        }
    }

    private static func byteCount(of url: URL, fileManager: FileManager) throws -> Int64 {
        let attributes = try fileManager.attributesOfItem(atPath: url.path)
        return (attributes[.size] as? NSNumber)?.int64Value ?? 0
    }

    /// §2.1 steps 1–2 and §4: snapshot the source, then collect every fact the
    /// frozen identity needs.
    ///
    /// An unstable source, unverifiable snapshot, or missing/unpinned model
    /// manifest is a hard stop — §7 forbids a silent fallback that skips
    /// identity checks, and `qwen_asr_mlx_runner.py` requires v2 checkpoints.
    /// Only non-MLX test helpers return `nil`.
    static func prepareLocalCheckpointV2(
        job: TranscriptionJob,
        offline: Bool,
        sourceURL: URL,
        workingDirectory: URL,
        runtime: ResolvedRuntime,
        paths: ApplicationPaths,
        ffmpegService: FFmpegService,
        backend: HelperASRBackend,
        update: (PipelineUpdate) -> Void
    ) async throws -> LocalV2Preparation? {
        guard runtime.helper.lastPathComponent == "qwen_asr_mlx_runner.py" else {
            update(
                .log(
                    level: "info",
                    message: "目前使用的 ASR helper 不支援 v2 音訊身分契約；本次不建立 local-checkpoint-v2，跨次續跑不可用。"
                )
            )
            return nil
        }

        let modelManifest: LocalModelManifest
        do {
            modelManifest = try await LocalModelManifestStore.compute(
                modelID: job.snapshot.modelID,
                revision: job.snapshot.modelRevision,
                cacheDirectory: ModelCache.hubRoot(modelsDirectory: paths.models)
            )
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            update(
                .log(
                    level: "error",
                    message: "模型內容 manifest 不可驗證（\(error.localizedDescription)）；無法建立 local-checkpoint-v2，已中止轉錄。"
                )
            )
            throw error
        }
        update(
            .log(
                level: "info",
                message: "模型內容 manifest：\(modelManifest.fileCount) 個檔案，共 \(modelManifest.totalByteCount / 1_048_576) MB。"
            )
        )

        let snapshotURL = workingDirectory.appendingPathComponent(snapshotFileName)
        let snapshotStarted = Date()
        let sourceFacts = try await snapshotAndVerify(sourceURL: sourceURL, snapshotURL: snapshotURL)
        let snapshotSeconds = Date().timeIntervalSince(snapshotStarted)
        update(
            .log(
                level: "info",
                message: String(
                    format: "來源 snapshot＋全內容 hash 完成：%.1f MB，耗時 %.2f 秒（%.1f MB/s）。後續處理改用 App 私有 snapshot。",
                    Double(sourceFacts.byteCount) / 1_048_576,
                    snapshotSeconds,
                    snapshotSeconds > 0 ? Double(sourceFacts.byteCount) / 1_048_576 / snapshotSeconds : 0
                )
            )
        )

        let decoder = try await ffmpegService.decoderIdentity()
        let helperRuntime = try await backend.reportRuntime(
            modelCacheDirectory: paths.models.path,
            offline: offline
        )
        update(
            .log(
                level: "info",
                message: "本機 runtime：mlx \(helperRuntime.mlxVersion ?? "未知")、mlx-audio \(helperRuntime.mlxAudioVersion ?? "未知")。"
            )
        )
        return LocalV2Preparation(
            sourceFacts: sourceFacts,
            snapshotURL: snapshotURL,
            decoder: decoder,
            runtime: helperRuntime,
            modelManifestDigest: modelManifest.digest,
            modelRevision: modelManifest.revision
        )
    }

    static let localDefaultSamplerDigest = LocalDigest.sha256(
        CanonicalJSONEncoder.encode(.object(["overrides": .object([:])]))
    )
    static let localOpenCCConfiguration = "s2tw.json"

    /// Turn measured roots into the frozen plan (§3, §5).
    static func freezeLocalCheckpointV2(
        preparation: LocalV2Preparation,
        job: TranscriptionJob,
        allowMissingPrompt: Bool,
        recoveryDirectory: URL,
        workStartSample: Int64,
        normalizedSampleCount: Int64,
        normalizedPCMSHA256: String? = nil,
        rootSources: [LocalRootSource],
        silenceScan: LocalSilenceScan? = nil,
        thresholds: LocalSilenceThresholds,
        outputLocatorHint: String?,
        createdAt: Date,
        update: (PipelineUpdate) -> Void
    ) throws -> LocalV2Plan {
        let coveredSamples = rootSources.reduce(Int64(0)) { $0 + $1.sampleCount }
        if coveredSamples != normalizedSampleCount {
            let delta = abs(coveredSamples - normalizedSampleCount)
            guard delta <= LocalAudioCoordinates.sampleRate / 10 else {
                throw LocalCoordinateError.durationMismatch(
                    containerSeconds: LocalAudioCoordinates.seconds(forSamples: normalizedSampleCount),
                    decodedSeconds: LocalAudioCoordinates.seconds(forSamples: coveredSamples)
                )
            }
            update(
                .log(
                    level: "info",
                    message: "分段解碼合計與整檔解碼相差 \(delta) 個 sample（約 \(String(format: "%.1f", Double(delta) / 16_000 * 1_000)) 毫秒），以實際分段解碼結果為工作終點。"
                )
            )
        }
        let workEndSample = workStartSample + coveredSamples
        let spans = try LocalCheckpointPlanner.makeRootSpans(workStartSample: workStartSample, sources: rootSources)
        let candidates = silenceScan?.candidates ?? .empty
        var tally: LocalPlannerCutTally? = LocalPlannerCutTally()
        let displayGroups = try LocalCheckpointPlanner.makeDisplayGroups(
            workStartSample: workStartSample,
            workEndSample: workEndSample,
            rootBoundaries: spans.dropFirst().map(\.startSample),
            candidates: candidates,
            thresholds: thresholds,
            tally: &tally
        )
        let rootPlans = try LocalCheckpointPlanner.makeRootPlans(
            workStartSample: workStartSample,
            sources: rootSources,
            chunkSeconds: ASRRequest.defaultChunkDurationSeconds,
            displayGroups: displayGroups,
            candidates: candidates,
            thresholds: thresholds,
            tally: &tally
        )
        let silencePlan = silenceScan?.silencePlan(inner: tally ?? LocalPlannerCutTally())
        let identity = buildLocalIdentityDocument(
            preparation: preparation,
            job: job,
            allowMissingPrompt: allowMissingPrompt,
            workStartSample: workStartSample,
            workEndSample: workEndSample,
            outputLocatorHint: outputLocatorHint
        )
        let layout = LocalCheckpointLayout(recoveryDirectory: recoveryDirectory)
        let freezeStarted = Date()
        let (manifest, effectiveIdentity, loadedExisting) = try LocalCheckpointPlanner.openOrFreeze(
            layout: layout,
            identity: identity,
            roots: rootPlans,
            createdAt: ISO8601DateFormatter().string(from: createdAt),
            plannerVersion: silencePlan == nil ? LocalPlannerStrategy.fixed : LocalPlannerStrategy.silence,
            displayGroups: displayGroups,
            silencePlan: silencePlan,
            normalizedPCMSHA256: normalizedPCMSHA256
        )
        let effectiveRoots = loadedExisting ? manifest.roots : rootPlans
        logFrozenPlan(
            layout: layout,
            manifest: manifest,
            effectiveRoots: effectiveRoots,
            workStartSample: workStartSample,
            workEndSample: workEndSample,
            freezeSeconds: Date().timeIntervalSince(freezeStarted),
            loadedExisting: loadedExisting,
            silencePlan: silencePlan,
            update: update
        )
        return LocalV2Plan(layout: layout, identity: effectiveIdentity, manifest: manifest, roots: effectiveRoots)
    }

    private static func buildLocalIdentityDocument(
        preparation: LocalV2Preparation,
        job: TranscriptionJob,
        allowMissingPrompt: Bool,
        workStartSample: Int64,
        workEndSample: Int64,
        outputLocatorHint: String?
    ) -> LocalIdentityDocument {
        let inference = LocalInferenceIdentity(
            runtimeKind: "mlx-audio",
            modelID: job.snapshot.modelID,
            modelRevision: preparation.modelRevision,
            modelManifestDigest: preparation.modelManifestDigest,
            language: job.snapshot.language,
            promptDigest: LocalDigest.sha256(job.snapshot.prompt),
            termsDigest: LocalDigest.sha256(
                CanonicalJSONEncoder.encode(.array(job.snapshot.terms.map { .string($0) }))
            ),
            promptChannel: LocalPromptChannel.resolve(
                prompt: job.snapshot.prompt,
                capability: preparation.runtime.capability
            ),
            allowMissingPrompt: allowMissingPrompt,
            maximumTokens: ASRRequest.defaultMaximumTokens,
            samplerDigest: localDefaultSamplerDigest,
            mlxVersion: preparation.runtime.mlxVersion,
            mlxAudioVersion: preparation.runtime.mlxAudioVersion
        )
        return LocalIdentityDocument(
            jobID: job.id.uuidString,
            source: LocalSourceIdentity(
                sourceSHA256: preparation.sourceFacts.sha256,
                sourceByteCount: preparation.sourceFacts.byteCount,
                sourceLocator: job.sourcePath,
                normalizationProfile: .current,
                decoder: preparation.decoder,
                sliceStartSeconds: job.sourceSlice?.startSeconds,
                workStartSample: workStartSample,
                workEndSample: workEndSample
            ),
            normalizationProfile: .current,
            inference: inference,
            presentation: LocalPresentationOptions(
                openCCConfiguration: localOpenCCConfiguration,
                outputLocatorHint: outputLocatorHint,
                jobUUID: job.id.uuidString
            )
        )
    }

    private static func logFrozenPlan(
        layout: LocalCheckpointLayout,
        manifest: LocalCheckpointManifest,
        effectiveRoots: [LocalRootPlan],
        workStartSample: Int64,
        workEndSample: Int64,
        freezeSeconds: TimeInterval,
        loadedExisting: Bool,
        silencePlan: LocalSilencePlan?,
        update: (PipelineUpdate) -> Void
    ) {
        let chunkCount = effectiveRoots.reduce(0) { $0 + $1.initialChunks.count }
        let planBytes = ((try? Data(contentsOf: layout.identityURL))?.count ?? 0)
            + ((try? Data(contentsOf: layout.manifestURL))?.count ?? 0)
            + ((try? Data(contentsOf: layout.silencePlanURL))?.count ?? 0)
        update(
            .log(
                level: "info",
                message: String(
                    format: "v2 checkpoint：%@ 個 root、%@ 個初始 chunk，工作範圍 %@–%@；凍結耗時 %.3f 秒，計畫檔 %.1f KB（%@）。",
                    "\(effectiveRoots.count)",
                    "\(chunkCount)",
                    LocalAudioCoordinates.formatTimestamp(samples: workStartSample),
                    LocalAudioCoordinates.formatTimestamp(samples: workEndSample),
                    freezeSeconds,
                    Double(planBytes) / 1_024,
                    loadedExisting ? "沿用既有計畫" : manifest.plannerVersion
                )
            )
        )
        if let silencePlan {
            update(.log(level: "info", message: "靜音切點統計：\(silencePlan.metricsSummary())"))
        }
    }
}

/// Identity facts gathered before any audio is decoded.
///
/// A `nil` return from `prepareLocalCheckpointV2` occurs only for non-MLX test
/// helpers that do not implement the v2 checkpoint contract.
struct LocalV2Preparation {
    let sourceFacts: LocalSourceFacts
    let snapshotURL: URL
    let decoder: LocalDecoderIdentity
    let runtime: ASRRuntimeReport
    let modelManifestDigest: String
    let modelRevision: String?
}

/// A frozen v2 local plan plus the coordinates every helper invocation needs.
struct LocalV2Plan {
    let layout: LocalCheckpointLayout
    let identity: LocalIdentityDocument
    let manifest: LocalCheckpointManifest
    let roots: [LocalRootPlan]
}

/// Measured facts about one decoded root WAV.
public struct LocalRootMeasurement: Equatable, Sendable {
    public let sampleCount: Int64
    public let pcmSHA256: String

    public var seconds: Double {
        LocalAudioCoordinates.seconds(forSamples: sampleCount)
    }
}

public enum LocalRootMeasurer {
    /// Measure the samples the model will actually see.
    ///
    /// `expectedSeconds` is a probe-derived estimate used only for the §3 sanity
    /// check: a decode that comes out far shorter or longer than the container
    /// claims is a defect to report, not a tail to invent or discard. Pass `nil`
    /// to skip the comparison.
    public static func measure(
        wavURL: URL,
        expectedSeconds: Double?,
        fileManager: FileManager = .default
    ) async throws -> LocalRootMeasurement {
        let layout = try WavePCMLayout.parse(at: wavURL, fileManager: fileManager)
        guard layout.sampleRate == LocalAudioCoordinates.sampleRate else {
            throw LocalSourceIdentityError.pcmMismatch(
                field: wavURL.lastPathComponent,
                expected: "\(LocalAudioCoordinates.sampleRate) Hz",
                actual: "\(layout.sampleRate) Hz"
            )
        }
        guard layout.channels == 1, layout.bitsPerSample == 16 else {
            throw LocalSourceIdentityError.unexpectedWaveLayout(
                path: wavURL.path,
                reason: "root 必須是 16 kHz 單聲道 signed PCM16，實際 \(layout.channels) 聲道 \(layout.bitsPerSample) bits。"
            )
        }
        if let expectedSeconds, expectedSeconds.isFinite {
            let decoded = LocalAudioCoordinates.seconds(forSamples: layout.sampleCount)
            guard abs(decoded - expectedSeconds)
                <= LocalAudioCoordinates.maximumDurationMismatchSeconds
            else {
                throw LocalCoordinateError.durationMismatch(
                    containerSeconds: expectedSeconds,
                    decodedSeconds: decoded
                )
            }
        }
        let digest = try await layout.pcmSHA256(at: wavURL)
        try Task.checkCancellation()
        return LocalRootMeasurement(sampleCount: layout.sampleCount, pcmSHA256: digest)
    }
}
