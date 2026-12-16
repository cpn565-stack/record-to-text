import CryptoKit
import Foundation

public struct PipelineExecutionError: LocalizedError {
    public let stage: TranscriptionStage
    public let underlying: Error
    public let recoveryDirectory: URL?
    public let cloudDiagnostics: CloudJobDiagnostics?
    public var networkRecovery: CloudNetworkRecovery? {
        let cause = (underlying as? CloudSegmentExecutionError)?.underlying ?? underlying
        return (cause as? CloudNetworkRecoveryExhausted)?.recovery
    }
    public var serviceRecovery: CloudServiceRecovery? {
        let cause = (underlying as? CloudSegmentExecutionError)?.underlying ?? underlying
        return (cause as? CloudServiceRecoveryExhausted)?.recovery
    }
    public var failureDiagnostic: CloudFailureDiagnostic? {
        if let segment = underlying as? CloudSegmentExecutionError { return segment.diagnostic }
        if let service = underlying as? CloudServiceRecoveryExhausted { return .classify(service) }
        if let network = underlying as? CloudNetworkRecoveryExhausted { return .classify(network) }
        if underlying is CloudSegmentDeadlineExceeded || underlying is CloudRequestDeadlineExceeded {
            return .classify(underlying)
        }
        return nil
    }

    public init(
        stage: TranscriptionStage,
        underlying: Error,
        recoveryDirectory: URL?,
        cloudDiagnostics: CloudJobDiagnostics? = nil
    ) {
        self.stage = stage
        self.underlying = underlying
        self.recoveryDirectory = recoveryDirectory
        self.cloudDiagnostics = cloudDiagnostics
    }

    public var errorDescription: String? {
        if let recovery = networkRecovery, recovery.stopReason == .resultUnknown {
            return (recovery.lastFailure?.openAIMessage ?? "") + recovery.message
        }
        if underlying is CloudSegmentExecutionError { return underlying.localizedDescription }
        return failureDiagnostic?.userMessage ?? underlying.localizedDescription
    }
}

private struct CloudSafetyGapSummaryError: LocalizedError {
    let segmentIndices: [Int]

    var errorDescription: String? {
        let labels = segmentIndices.map(String.init).joined(separator: "、")
        return "第 \(labels) 段遭 Google 內容安全政策攔截；其餘片段已繼續完成。"
    }
}

private final class PipelineStageTracker: @unchecked Sendable {
    private let lock = NSLock()
    private var stage: TranscriptionStage

    init(_ stage: TranscriptionStage) {
        self.stage = stage
    }

    func set(_ stage: TranscriptionStage) {
        lock.withLock {
            self.stage = stage
        }
    }

    func current() -> TranscriptionStage {
        lock.withLock { stage }
    }
}

public final class SleepPreventionService {
    private var activity: NSObjectProtocol?
    private let lock = NSLock()

    public init() {}

    public func begin() {
        lock.lock()
        defer { lock.unlock() }
        guard activity == nil else {
            return
        }
        activity = ProcessInfo.processInfo.beginActivity(
            options: [.userInitiated, .idleSystemSleepDisabled],
            reason: "record-to-text 正在進行本機語音轉錄"
        )
    }

    public func end() {
        lock.lock()
        let existing = activity
        activity = nil
        lock.unlock()

        if let existing {
            ProcessInfo.processInfo.endActivity(existing)
        }
    }

    deinit {
        end()
    }
}

public final class TranscriptionEngine {
    private static let helperLivenessTimeout: TimeInterval = 30
    private static let helperLivenessPollNanoseconds: UInt64 = 5_000_000_000

    private let runtime: ResolvedRuntime
    private let paths: ApplicationPaths
    private let runner: ProcessRunner
    private let probeRunner = ProcessRunner()
    private let authRunner = ProcessRunner()
    private let probeService: AudioProbeService
    private let ffmpegService: FFmpegService
    private let silenceDetectionService: any SilenceDetectionServicing
    private let openCCService: OpenCCService
    private let backend: HelperASRBackend
    private let googleAIStudioBackend: GoogleAIStudioBackend
    private let usesCustomGoogleAIStudioBackend: Bool
    private let vertexAIBackend: VertexAIGeminiBackend
    private let usesCustomVertexAIBackend: Bool
    private let cloudSegmentBudgetLimit: Duration?
    private let cloudNetworkEnvironment: CloudNetworkEnvironment
    private let sleepPrevention: SleepPreventionService
    private let maximumASRSegmentDuration: TimeInterval
    private let cloudAdaptiveMinimumChildDuration: TimeInterval
    private let cancellationLock = NSLock()
    private var cancellationRequested = false
    private var activeCloudNetwork: (jobID: UUID, context: CloudNetworkRecoveryContext)?
    private let onReleaseIdleResources: (() -> Void)?

    static func resolvedVertexLocation(_ rawValue: String) -> String {
        let trimmed = rawValue.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? "global" : trimmed
    }

    static func cloudSegmentStart(
        sourceSlice: TranscriptionSourceSlice?,
        plannedStart: Double
    ) -> Double {
        (sourceSlice?.startSeconds ?? 0) + plannedStart
    }

    static func isExplicitGoogleSafetyBlock(_ error: Error) -> Bool {
        if let studioError = error as? GoogleAIStudioError {
            return studioError.isExplicitSafetyPolicyBlock
        }
        if let vertexError = error as? VertexAIError {
            return vertexError.isExplicitSafetyPolicyBlock
        }
        return false
    }

    static func cloudSafetyGapMarker(for record: AudioSegmentRecord) -> String {
        let start = cloudTimestamp(record.startSeconds)
        let end = cloudTimestamp(record.endSeconds)
        return "【第 \(record.segmentIndex)/\(record.segmentCount) 段未完成｜\(start)–\(end)｜Google 內容安全政策攔截；可使用「重送未完成片段」再試】"
    }

    private static func cloudTimestamp(_ seconds: TimeInterval) -> String {
        let rounded = max(Int(seconds.rounded()), 0)
        return String(
            format: "%02d:%02d:%02d",
            rounded / 3_600,
            (rounded % 3_600) / 60,
            rounded % 60
        )
    }

    /// 先合併所有分段逐字稿，再依設定最多產生一次摘要。
    /// 摘要屬於附加功能；任何摘要錯誤都不得使已完成的逐字稿失敗。
    static func finalizeVertexTranscript(
        segmentTexts: [String],
        includeSummary: Bool,
        summarize: (_ completeTranscript: String) async throws -> String,
        update: (PipelineUpdate) -> Void
    ) async -> String {
        await finalizeVertexTranscriptDetailed(
            segmentTexts: segmentTexts,
            includeSummary: includeSummary,
            summarize: { completeTranscript in
                let text = try await summarize(completeTranscript)
                return CloudTranscriptionResult(
                    text: text,
                    metadata: CloudTranscriptionMetadata(
                        requestedModelID: "",
                        effectiveModelID: "",
                        isSummary: true
                    )
                )
            },
            update: update
        ).text
    }

    static func finalizeVertexTranscriptDetailed(
        segmentTexts: [String],
        includeSummary: Bool,
        summarize: (_ completeTranscript: String) async throws -> CloudTranscriptionResult,
        update: (PipelineUpdate) -> Void
    ) async -> (text: String, summaryMetadata: CloudTranscriptionMetadata?) {
        let completeTranscript = segmentTexts.joined(separator: "\n\n")
        guard includeSummary else {
            return (completeTranscript, nil)
        }

        do {
            let generated = try await summarize(completeTranscript)
            var summaryBody = generated.text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard summaryBody.first != "\u{FEFF}", !summaryBody.contains("\0") else {
                throw OutputContractValidationError.nulByte("Vertex AI 摘要")
            }
            if summaryBody.hasPrefix("摘要：") {
                summaryBody.removeFirst(3)
            } else if summaryBody.hasPrefix("摘要:") {
                summaryBody.removeFirst(3)
            }
            summaryBody = summaryBody.trimmingCharacters(
                in: .whitespacesAndNewlines
            )
            guard !summaryBody.isEmpty else {
                throw VertexAIError.emptyResponse
            }
            let summaryMeta = CloudTranscriptionMetadata(
                requestedModelID: generated.metadata.requestedModelID,
                effectiveModelID: generated.metadata.effectiveModelID,
                effectiveBackendType: generated.metadata.effectiveBackendType,
                modelVersion: generated.metadata.modelVersion,
                responseID: generated.metadata.responseID,
                retryCount: generated.metadata.retryCount,
                fallbackReason: generated.metadata.fallbackReason,
                thinkingLevel: generated.metadata.thinkingLevel,
                latencySeconds: generated.metadata.latencySeconds,
                usage: generated.metadata.usage,
                discardedTruncatedUsage: generated.metadata.discardedTruncatedUsage,
                isSummary: true
            )
            return ("\(completeTranscript)\n\n摘要：\(summaryBody)", summaryMeta)
        } catch {
            update(
                .warning(
                    code: "vertex_summary_failed",
                    message: "摘要產生失敗，已保留完整逐字稿：\(error.localizedDescription)"
                )
            )
            return (completeTranscript, nil)
        }
    }

    public convenience init(
        runtime: ResolvedRuntime,
        paths: ApplicationPaths,
        runner: ProcessRunner = ProcessRunner(),
        googleAIStudioBackend: GoogleAIStudioBackend? = nil,
        vertexAIBackend: VertexAIGeminiBackend? = nil,
        sleepPrevention: SleepPreventionService = SleepPreventionService(),
        maximumASRSegmentDuration: TimeInterval =
            AudioSegmentPlanner.productionMaximumDuration
    ) {
        self.init(
            runtime: runtime,
            paths: paths,
            runner: runner,
            googleAIStudioBackend: googleAIStudioBackend,
            vertexAIBackend: vertexAIBackend,
            sleepPrevention: sleepPrevention,
            maximumASRSegmentDuration: maximumASRSegmentDuration,
            cloudAdaptiveMinimumChildDuration:
                CloudAdaptiveSegmentPlanner.productionMinimumChildDuration
        )
    }

    internal init(
        cloudNetworkEnvironment: CloudNetworkEnvironment = .init(),
        runtime: ResolvedRuntime,
        paths: ApplicationPaths,
        runner: ProcessRunner = ProcessRunner(),
        probeService: AudioProbeService? = nil,
        googleAIStudioBackend: GoogleAIStudioBackend? = nil,
        vertexAIBackend: VertexAIGeminiBackend? = nil,
        sleepPrevention: SleepPreventionService = SleepPreventionService(),
        maximumASRSegmentDuration: TimeInterval =
            AudioSegmentPlanner.productionMaximumDuration,
        cloudAdaptiveMinimumChildDuration: TimeInterval =
            CloudAdaptiveSegmentPlanner.productionMinimumChildDuration,
        silenceDetectionService: (any SilenceDetectionServicing)? = nil,
        cloudSegmentBudgetLimit: Duration? = nil,
        onReleaseIdleResources: (() -> Void)? = nil
    ) {
        self.cloudSegmentBudgetLimit = cloudSegmentBudgetLimit
        self.cloudNetworkEnvironment = cloudNetworkEnvironment
        self.runtime = runtime
        self.paths = paths
        self.runner = runner
        self.probeService = probeService ?? AudioProbeService(executableURL: runtime.ffprobe, runner: probeRunner)
        self.ffmpegService = FFmpegService(executableURL: runtime.ffmpeg, runner: runner)
        self.silenceDetectionService = silenceDetectionService
            ?? SilenceDetectionService(executableURL: runtime.ffmpeg, runner: runner)
        self.openCCService = OpenCCService(executableURL: runtime.opencc, runner: runner)
        self.backend = HelperASRBackend(runtime: runtime, paths: paths, runner: runner)
        self.usesCustomGoogleAIStudioBackend = googleAIStudioBackend != nil
        self.googleAIStudioBackend = googleAIStudioBackend ?? GoogleAIStudioBackend()
        self.usesCustomVertexAIBackend = vertexAIBackend != nil
        self.vertexAIBackend = vertexAIBackend ?? VertexAIGeminiBackend(authService: GCloudAuthService(runner: authRunner))
        self.sleepPrevention = sleepPrevention
        self.maximumASRSegmentDuration = maximumASRSegmentDuration
        self.cloudAdaptiveMinimumChildDuration = cloudAdaptiveMinimumChildDuration
        self.onReleaseIdleResources = onReleaseIdleResources
    }

    public func releaseIdleResources() {
        backend.stopPersistentSession()
        onReleaseIdleResources?()
    }

    internal var hasPersistentLocalSession: Bool {
        backend.hasPersistentSession
    }

    public func run(
        job: TranscriptionJob,
        offline: Bool = false,
        allowMissingPrompt: Bool = false,
        openAI: OpenAIExecution? = nil,
        persistCompletion: ((PipelineResult) async -> Bool)? = nil,
        update: @escaping (PipelineUpdate) -> Void
    ) async throws -> PipelineResult {
        if job.snapshot.backendType != .localQwen {
            _ = try CloudRecordingContext.validated(job.snapshot.cloudRecordingContext)
        }
        cancellationLock.withLock {
            cancellationRequested = false
            activeCloudNetwork = nil
        }
        defer { cancellationLock.withLock { activeCloudNetwork = nil } }
        let startedAt = Date()
        let sourceURL = job.sourceURL.standardizedFileURL
        let workingDirectory = FileManager.default.temporaryDirectory
            .appendingPathComponent("record-to-text", isDirectory: true)
            .appendingPathComponent(job.id.uuidString, isDirectory: true)
        let recoveryDirectory = paths.tempRecovery
            .appendingPathComponent(job.id.uuidString, isDirectory: true)
        let localRecoveryDirectory: URL = {
            guard job.snapshot.backendType == .localQwen,
                  let raw = job.resumeFromRecoveryDirectory
            else {
                return recoveryDirectory
            }
            let root = paths.tempRecovery.standardizedFileURL
                .resolvingSymlinksInPath()
            let candidate = URL(fileURLWithPath: raw, isDirectory: true)
                .standardizedFileURL
                .resolvingSymlinksInPath()
            guard candidate.deletingLastPathComponent().path == root.path else {
                return recoveryDirectory
            }
            return candidate
        }()
        let localChunkCheckpointDirectory = LocalChunkCheckpoint.directory(
            in: localRecoveryDirectory
        )
        let normalizedAudioURL = workingDirectory.appendingPathComponent("normalized.wav")
        let rawTranscriptURL = workingDirectory.appendingPathComponent("raw.txt")
        let convertedTranscriptURL = workingDirectory.appendingPathComponent("traditional.txt")
        let requestURL = workingDirectory.appendingPathComponent("request.json")
        let segmentsDirectory = workingDirectory.appendingPathComponent(
            "segments",
            isDirectory: true
        )
        let segmentManifestURL = workingDirectory.appendingPathComponent(
            "segment-manifest.json"
        )
        let currentStage = PipelineStageTracker(.validating)
        let fileManager = FileManager.default
        var lease: PrivateJobLease?
        var cleanupWarningWasEmitted = false
        var shouldKeepWorkingDirectory = false

        sleepPrevention.begin()
        defer { sleepPrevention.end() }
        defer {
            if lease == nil { shouldKeepWorkingDirectory = true }
            lease = nil
            if !shouldKeepWorkingDirectory {
                try? fileManager.removeItem(at: workingDirectory.appendingPathComponent(LocalSourceVerification.snapshotFileName))
                try? fileManager.removeItem(at: requestURL)
            }
            if !shouldKeepWorkingDirectory,
               fileManager.fileExists(atPath: workingDirectory.path) {
                do {
                    try fileManager.removeItem(at: workingDirectory)
                } catch {
                    if !cleanupWarningWasEmitted {
                        update(
                            .warning(
                                code: "temporary_cleanup_failed",
                                message: "無法清除工作暫存資料：\(workingDirectory.path)"
                            )
                        )
                    }
                }
            }
        }

        do {
            try Task.checkCancellation()
            try paths.createDirectories()
            try fileManager.createDirectory(
                at: workingDirectory,
                withIntermediateDirectories: true,
                attributes: [.posixPermissions: 0o700]
            )
            lease = try PrivateJobLease.acquire(workingDirectory)
            try fileManager.setAttributes(
                [.posixPermissions: 0o700],
                ofItemAtPath: workingDirectory.path
            )

            update(.stage(.validating))
            let snapshot = workingDirectory.appendingPathComponent(LocalSourceVerification.snapshotFileName)
            let cloud = job.snapshot.backendType != .localQwen
            var job = job
            if cloud {
                try probeService.validateSnapshotSpace(sourceURL, in: workingDirectory)
                let facts = try await LocalSourceVerification.snapshotAndVerify(sourceURL: sourceURL, snapshotURL: snapshot)
                job.verifiedRecording = RecordingID(facts)
            }
            let processingSource = cloud ? snapshot : sourceURL
            let sourceMetadata = try await probeService.probe(processingSource, originalExtension: sourceURL.pathExtension)
            if let sourceSlice = job.sourceSlice {
                try sourceSlice.validate(sourceDuration: sourceMetadata.duration)
                update(
                    .log(
                        level: "info",
                        message: String(
                            format: "本工作處理來源第 %d／%d 段：%.1f–%.1f 分鐘。",
                            sourceSlice.partIndex,
                            sourceSlice.partCount,
                            sourceSlice.startSeconds / 60.0,
                            sourceSlice.endSeconds / 60.0
                        )
                    )
                )
            }
            let processingDuration = job.sourceSlice?.durationSeconds
                ?? sourceMetadata.duration
            let metadata = AudioMetadata(
                duration: processingDuration,
                codecName: sourceMetadata.codecName,
                sampleRate: sourceMetadata.sampleRate,
                channels: sourceMetadata.channels
            )
            // §2: a job that already froze a v2 plan continues on that plan.
            // Re-deriving the outer boundaries would let a changed setting or a
            // differently-behaving detector move them, and then the committed
            // root states would sit next to audio they were never made from.
            let frozenLocalManifest: LocalCheckpointManifest?
            if job.snapshot.backendType == .localQwen {
                frozenLocalManifest = try LocalCheckpointPlanner.loadFrozenManifest(
                    layout: LocalCheckpointLayout(
                        recoveryDirectory: localRecoveryDirectory
                    ),
                    fileManager: fileManager
                )
            } else {
                frozenLocalManifest = nil
            }

            var segmentPlan: AudioSegmentationPlan
            if let frozenLocalManifest {
                segmentPlan = try LocalCheckpointPlanner.segmentPlan(
                    from: frozenLocalManifest,
                    maximumSegmentDuration: maximumASRSegmentDuration
                )
                update(
                    .log(
                        level: "info",
                        message: "本次 silence_scan_count=0；沿用已凍結的 v2 分段計畫（\(frozenLocalManifest.plannerVersion)，共 \(segmentPlan.expectedSegmentCount) 段）；切點設定變更只影響新工作。"
                    )
                )
            } else {
                let initialLimit = job.snapshot.backendType == .localQwen
                    ? maximumASRSegmentDuration : cloudSegmentLimit(for: job)
                segmentPlan = try AudioSegmentPlanner.makePlan(
                    sourceDuration: metadata.duration,
                    maximumSegmentDuration: initialLimit
                )
                update(
                    .log(
                        level: "info",
                        message: String(
                            format: "分段計畫：來源 %.1f 分鐘，每段最長 %.0f 分鐘（%.0f 秒），共 %d 段。",
                            metadata.duration / 60.0,
                            initialLimit / 60.0,
                            initialLimit,
                            segmentPlan.expectedSegmentCount
                        )
                    )
                )
            }
            let outputDirectory = try resolvedOutputDirectory(
                for: sourceURL,
                snapshot: job.snapshot
            )
            try FileManager.default.createDirectory(
                at: outputDirectory,
                withIntermediateDirectories: true
            )

            if job.snapshot.backendType != .localQwen {
                try probeService.validateCloudDiskSpace(
                    for: metadata,
                    temporaryDirectory: workingDirectory,
                    outputDirectory: outputDirectory
                )
            }

            let silenceAnalysisCache = JobSilenceAnalysisCache(
                sourceURL: processingSource,
                fileManager: fileManager
            )

            defer {
                if job.snapshot.backendType != .localQwen {
                    update(.log(level: "info", message: "靜音分析統計：\(silenceAnalysisCache.metricsSummary)"))
                }
            }
            let cloudResult: PipelineResult?
            switch job.snapshot.backendType {
            case .openAI:
                guard let openAI, let verified = job.verifiedRecording, openAI.scope.matches(job),
                      try OpenAIScope(job: job, duration: sourceMetadata.duration, identity: verified) == openAI.scope
                else { throw OpenAIError.authorization }
                cloudResult = try await runCloudPipeline(job: job, startedAt: startedAt, sourceURL: processingSource,
                    workingDirectory: workingDirectory, outputDirectory: outputDirectory, metadata: metadata,
                    currentStage: currentStage, serviceDisplay: "OpenAI", modelDisplay: job.snapshot.openAI.mode.label,
                    update: update, silenceAnalysisCache: silenceAnalysisCache) { [runtime] audio, start, end, _, _, recent in
                        try await openAI.transcribe(url: audio, start: start, end: end, runtime: runtime, recent: recent)
                    }
            case .googleAIStudio:
                cloudResult = try await runGoogleAIStudioPipeline(
                    job: job,
                    startedAt: startedAt,
                    sourceURL: processingSource,
                    workingDirectory: workingDirectory,
                    outputDirectory: outputDirectory,
                    metadata: metadata,
                    currentStage: currentStage,
                    update: update,
                    silenceAnalysisCache: silenceAnalysisCache
                )
            case .vertexAI:
                cloudResult = try await runVertexAIPipeline(
                    job: job,
                    startedAt: startedAt,
                    sourceURL: processingSource,
                    workingDirectory: workingDirectory,
                    outputDirectory: outputDirectory,
                    metadata: metadata,
                    currentStage: currentStage,
                    update: update,
                    silenceAnalysisCache: silenceAnalysisCache
                )
            case .localQwen: cloudResult = nil
            }
            if let result = cloudResult {
                // The app verifies the output and attaches its evidence here.
                // Never report completion while that check is still pending.
                if let persistCompletion { shouldKeepWorkingDirectory = !(await persistCompletion(result)) }
                if !shouldKeepWorkingDirectory {
                    update(.log(level: "info", message: result.incompleteCloudSegmentIndices.isEmpty
                        ? "轉錄完成！已儲存至：\(result.outputURL.lastPathComponent)"
                        : "其餘片段已完成，未完成片段已在稿件中標記。已儲存至：\(result.outputURL.lastPathComponent)"))
                    update(.stage(.completed))
                }
                return result
            }

            if job.resumeFromRecoveryDirectory != nil,
               localRecoveryDirectory != recoveryDirectory
            {
                update(
                    .log(
                        level: "info",
                        message: "本機 Qwen 將驗證既有內部 chunk checkpoints；相容的已完成音訊不會重新推論。"
                    )
                )
            }

            // §2.1: the v2 path copies the source into App-private storage and
            // works from that snapshot, so the reservation has to cover one more
            // source-sized file. Only local jobs can take that path.
            let localV2Eligible = job.snapshot.backendType == .localQwen
            let snapshotReservation: Int64 = localV2Eligible
                ? (try? fileManager.attributesOfItem(atPath: sourceURL.path)[.size] as? Int64) ?? 0
                : 0

            try probeService.validateDiskSpace(
                for: metadata,
                temporaryDirectory: workingDirectory,
                outputDirectory: outputDirectory,
                pcmWorkingCopies: segmentPlan.requiresSplitting ? 2 : 1,
                extraTemporaryBytes: snapshotReservation
            )

            let localPreparation: LocalV2Preparation?
            if localV2Eligible {
                localPreparation = try await prepareLocalCheckpointV2(
                    job: job,
                    offline: offline,
                    sourceURL: sourceURL,
                    workingDirectory: workingDirectory,
                    update: update
                )
            } else {
                localPreparation = nil
            }

            try Task.checkCancellation()
            currentStage.set(.convertingAudio)
            update(.stage(.convertingAudio))
            // Once the snapshot is verified, every decode reads from it. Mixing
            // the original in again would let a mid-run edit reach the pipeline.
            let decodeSourceURL = localPreparation?.snapshotURL ?? sourceURL
            if let sourceSlice = job.sourceSlice {
                try await ffmpegService.extractSegment(
                    sourceURL: decodeSourceURL,
                    destinationURL: normalizedAudioURL,
                    startSeconds: sourceSlice.startSeconds,
                    durationSeconds: sourceSlice.durationSeconds
                )
                update(.progress(current: 5, total: 100, unit: "percent"))
            } else {
                try await ffmpegService.normalize(
                    sourceURL: decodeSourceURL,
                    destinationURL: normalizedAudioURL,
                    duration: metadata.duration
                ) { current, total in
                    // Audio conversion is a small prefix of overall work.
                    let fraction = total > 0 ? min(max(current / total, 0), 1) : 0
                    update(
                        .progress(
                            current: fraction * 5,
                            total: 100,
                            unit: "percent"
                        )
                    )
                }
            }

            // §3: the container duration is an estimate. Once the normalized WAV
            // exists, the plan is rebuilt from the samples the model will really
            // see, so no root is planned past the end of the audio.
            let normalizedMeasurement: LocalRootMeasurement?
            let localSilenceScan: LocalSilenceScan?
            if let localPreparation {
                let measurement = try await LocalRootMeasurer.measure(
                    wavURL: normalizedAudioURL,
                    expectedSeconds: metadata.duration
                )
                normalizedMeasurement = measurement
                if frozenLocalManifest == nil {
                    let scan = try await planLocalSilenceBoundaries(
                        job: job,
                        preparation: localPreparation,
                        measurement: measurement,
                        normalizedAudioURL: normalizedAudioURL,
                        update: update
                    )
                    localSilenceScan = scan
                    if let scan {
                        segmentPlan = scan.outerPlan
                    } else if abs(measurement.seconds - metadata.duration) > 0.001 {
                        segmentPlan = try AudioSegmentPlanner.makePlan(
                            sourceDuration: measurement.seconds,
                            maximumSegmentDuration: maximumASRSegmentDuration
                        )
                        update(
                            .log(
                                level: "info",
                                message: String(
                                    format: "以實際解碼 sample 數重算分段計畫：%.3f 秒（容器估計 %.3f 秒），共 %d 段。",
                                    measurement.seconds,
                                    metadata.duration,
                                    segmentPlan.expectedSegmentCount
                                )
                            )
                        )
                    }
                } else {
                    localSilenceScan = nil
                }
            } else {
                normalizedMeasurement = nil
                localSilenceScan = nil
            }

            if segmentPlan.requiresSplitting {
                try fileManager.createDirectory(
                    at: segmentsDirectory,
                    withIntermediateDirectories: true,
                    attributes: [.posixPermissions: 0o700]
                )
                try fileManager.setAttributes(
                    [.posixPermissions: 0o700],
                    ofItemAtPath: segmentsDirectory.path
                )
            }

            var segmentManifest = AudioSegmentManifest(
                jobID: job.id,
                sourceDurationSeconds: segmentPlan.sourceDurationSeconds,
                maximumSegmentDurationSeconds:
                    segmentPlan.maximumSegmentDurationSeconds,
                expectedSegmentCount: segmentPlan.expectedSegmentCount,
                segments: segmentPlan.segments.map { segment in
                    let audioURL = segmentPlan.requiresSplitting
                        ? segmentsDirectory.appendingPathComponent(
                            segment.audioFileName
                        )
                        : normalizedAudioURL
                    let outputURL = segmentPlan.requiresSplitting
                        ? segmentsDirectory.appendingPathComponent(
                            segment.transcriptFileName
                        )
                        : rawTranscriptURL
                    return AudioSegmentRecord(
                        segmentIndex: segment.index,
                        segmentCount: segmentPlan.expectedSegmentCount,
                        startSeconds: segment.startSeconds,
                        endSeconds: segment.endSeconds,
                        audioPath: audioURL.path,
                        outputPath: outputURL.path
                    )
                }
            )
            try writeSegmentManifest(segmentManifest, to: segmentManifestURL)

            var rootSources: [LocalRootSource] = []
            var rootMeasurementSeconds: TimeInterval = 0
            if segmentPlan.requiresSplitting {
                update(
                    .log(
                        level: "info",
                        message: "音檔超過 20 分鐘，將切成 \(segmentPlan.expectedSegmentCount) 段後逐段轉錄。"
                    )
                )
                for segment in segmentPlan.segments {
                    try Task.checkCancellation()
                    let record = segmentManifest.segments[segment.index - 1]
                    do {
                        update(
                            overallProgress(
                                segmentIndex: segment.index,
                                segmentCount: segmentPlan.expectedSegmentCount,
                                withinSegment: 0,
                                requiresSplitting: true
                            )
                        )
                        update(
                            .log(
                                level: "info",
                                message: "正在準備第 \(segment.index)／\(segmentPlan.expectedSegmentCount) 段音訊。"
                            )
                        )
                        let segmentAudioURL = URL(fileURLWithPath: record.audioPath)
                        try await ffmpegService.extractSegment(
                            sourceURL: normalizedAudioURL,
                            destinationURL: segmentAudioURL,
                            startSeconds: segment.startSeconds,
                            durationSeconds: segment.durationSeconds
                        )
                        // With v2 the decoded sample count replaces the probe as
                        // the authority on what this segment contains, so the
                        // too-long guard and the root evidence come from one
                        // measurement instead of two that could disagree.
                        var preparedDuration: Double
                        if localPreparation != nil {
                            let measureStarted = Date()
                            let measurement = try await LocalRootMeasurer.measure(
                                wavURL: segmentAudioURL,
                                expectedSeconds: segment.durationSeconds
                            )
                            rootMeasurementSeconds += Date().timeIntervalSince(measureStarted)
                            preparedDuration = measurement.seconds
                            rootSources.append(
                                LocalRootSource(
                                    order: segment.index - 1,
                                    audioURL: segmentAudioURL,
                                    sampleCount: measurement.sampleCount,
                                    pcmSHA256: measurement.pcmSHA256
                                )
                            )
                        } else {
                            preparedDuration = try await probeService.probe(
                                segmentAudioURL
                            ).duration
                        }
                        if preparedDuration
                            > maximumASRSegmentDuration + 0.01 {
                            throw AudioSegmentationError.segmentOutputTooLong(
                                index: segment.index,
                                duration: preparedDuration,
                                maximum: maximumASRSegmentDuration
                            )
                        }
                        try segmentManifest.mark(
                            segmentIndex: segment.index,
                            status: .prepared
                        )
                        try writeSegmentManifest(
                            segmentManifest,
                            to: segmentManifestURL
                        )
                    } catch {
                        try? segmentManifest.mark(
                            segmentIndex: segment.index,
                            status: .failed,
                            failureMessage: error.localizedDescription
                        )
                        try? writeSegmentManifest(
                            segmentManifest,
                            to: segmentManifestURL
                        )
                        throw error
                    }
                }
            } else {
                if let normalizedMeasurement {
                    rootSources.append(
                        LocalRootSource(
                            order: 0,
                            audioURL: normalizedAudioURL,
                            sampleCount: normalizedMeasurement.sampleCount,
                            pcmSHA256: normalizedMeasurement.pcmSHA256
                        )
                    )
                }
                try segmentManifest.mark(segmentIndex: 1, status: .prepared)
                try writeSegmentManifest(segmentManifest, to: segmentManifestURL)
            }

            _ = try LocalChunkCheckpoint.createSecureDirectory(
                in: localRecoveryDirectory,
                fileManager: fileManager
            )

            // Frozen before the first inference call, so every leaf the helper
            // commits is interpretable against this exact plan.
            let v2Plan: LocalV2Plan?
            if let localPreparation, let normalizedMeasurement {
                update(
                    .log(
                        level: "info",
                        message: String(
                            format: "§9.10 量測：root PCM hash 合計 %.2f 秒（%d 個 root）。",
                            rootMeasurementSeconds,
                            rootSources.count
                        )
                    )
                )
                v2Plan = try freezeLocalCheckpointV2(
                    preparation: localPreparation,
                    job: job,
                    allowMissingPrompt: allowMissingPrompt,
                    recoveryDirectory: localRecoveryDirectory,
                    workStartSample: try LocalAudioCoordinates.quantize(
                        seconds: job.sourceSlice?.startSeconds ?? 0
                    ),
                    normalizedSampleCount: normalizedMeasurement.sampleCount,
                    normalizedPCMSHA256: normalizedMeasurement.pcmSHA256,
                    rootSources: rootSources,
                    silenceScan: localSilenceScan,
                    outputLocatorHint: outputDirectory.path,
                    createdAt: startedAt,
                    update: update
                )
            } else {
                v2Plan = nil
            }

            var segmentTexts: [Int: String] = [:]
            for segment in segmentPlan.segments {
                try Task.checkCancellation()
                let record = segmentManifest.segments[segment.index - 1]
                let perSegmentRequestURL = segmentPlan.requiresSplitting
                    ? segmentsDirectory.appendingPathComponent(
                        segment.requestFileName
                    )
                    : requestURL
                let withinSegmentProgress = SegmentProgressBox()

                if segment.index == 1 {
                    currentStage.set(.loadingModel)
                    update(.stage(.loadingModel))
                }
                if segmentPlan.requiresSplitting {
                    update(
                        .log(
                            level: "info",
                            message: "正在轉錄第 \(segment.index)／\(segmentPlan.expectedSegmentCount) 段。"
                        )
                    )
                }
                // Start of segment N = completed N-1 segments (not N/N full bar).
                update(
                    overallProgress(
                        segmentIndex: segment.index,
                        segmentCount: segmentPlan.expectedSegmentCount,
                        withinSegment: 0,
                        requiresSplitting: segmentPlan.requiresSplitting
                    )
                )
                try segmentManifest.mark(
                    segmentIndex: segment.index,
                    status: .transcribing
                )
                try writeSegmentManifest(segmentManifest, to: segmentManifestURL)

                let request = ASRRequest(
                    jobID: String(
                        format: "%@-segment-%04d-of-%04d",
                        job.id.uuidString,
                        segment.index,
                        segmentPlan.expectedSegmentCount
                    ),
                    audioPath: record.audioPath,
                    outputPath: record.outputPath,
                    modelID: job.snapshot.modelID,
                    modelRevision: job.snapshot.modelRevision,
                    language: job.snapshot.language,
                    prompt: job.snapshot.prompt,
                    terms: job.snapshot.terms,
                    modelCacheDirectory: paths.models.path,
                    offline: offline,
                    allowMissingPrompt: allowMissingPrompt,
                    segmentIndex: segment.index,
                    segmentCount: segmentPlan.expectedSegmentCount,
                    chunkCheckpointDirectory:
                        localChunkCheckpointDirectory.path,
                    timeOffsetSeconds:
                        (job.sourceSlice?.startSeconds ?? 0) + segment.startSeconds,
                    checkpointV2: v2Plan.map {
                        localCheckpointV2Block(plan: $0, rootOrder: segment.index - 1)
                    }
                )

                let livenessMonitor = HelperLivenessMonitor()
                let livenessTask = Task {
                    while !Task.isCancelled {
                        do {
                            try await Task.sleep(
                                nanoseconds: Self.helperLivenessPollNanoseconds
                            )
                        } catch {
                            return
                        }
                        if livenessMonitor.consumeWarningIfInactive(
                            timeout: Self.helperLivenessTimeout
                        ) {
                            let segmentPrefix = segmentPlan.requiresSplitting
                                ? "第 \(segment.index)／\(segmentPlan.expectedSegmentCount) 段 "
                                : ""
                            update(
                                .warning(
                                    code: "helper_unresponsive",
                                    message: "\(segmentPrefix)ASR 已超過 30 秒沒有回報活動；工作仍在執行，可繼續等待或取消。"
                                )
                            )
                        }
                    }
                }
                do {
                    let transcriptionResult = try await backend.transcribe(
                        request: request,
                        requestURL: perSegmentRequestURL
                    ) { event in
                        livenessMonitor.recordActivity()
                        var shouldForward = true
                        if event.type == "stage",
                           let value = event.value,
                           let stage = self.helperStage(value) {
                            if
                                segmentPlan.requiresSplitting,
                                segment.index > 1,
                                stage == .loadingModel
                            {
                                shouldForward = false
                            } else {
                                currentStage.set(stage)
                            }
                        }
                        if event.type == "progress",
                           let current = event.current,
                           let total = event.total,
                           total > 0
                        {
                            withinSegmentProgress.value = min(
                                max(current / total, 0),
                                1
                            )
                            update(
                                self.overallProgress(
                                    segmentIndex: segment.index,
                                    segmentCount: segmentPlan.expectedSegmentCount,
                                    withinSegment: withinSegmentProgress.value,
                                    requiresSplitting: segmentPlan.requiresSplitting
                                )
                            )
                            shouldForward = false
                        } else if
                            segmentPlan.requiresSplitting,
                            event.type == "stage" || event.type == "heartbeat"
                        {
                            // Keep the bar at the current segment floor while
                            // waiting for finer helper progress events.
                            update(
                                self.overallProgress(
                                    segmentIndex: segment.index,
                                    segmentCount: segmentPlan.expectedSegmentCount,
                                    withinSegment: withinSegmentProgress.value,
                                    requiresSplitting: true
                                )
                            )
                        }
                        if shouldForward {
                            self.forward(
                                event: event,
                                suppressProgress: true,
                                update: update
                            )
                        }
                    }
                    livenessTask.cancel()

                    let outputURL = URL(fileURLWithPath: record.outputPath)
                    let segmentText: String
                    if let block = request.checkpointV2 {
                        segmentText = try OutputContractValidator.readLocalTranscript(
                            at: outputURL, checkpoint: block, prompt: job.snapshot.prompt
                        )
                    } else {
                        segmentText = try OutputContractValidator.readTranscript(at: outputURL, prompt: job.snapshot.prompt)
                    }
                    segmentTexts[segment.index] = segmentText
                    // The helper's `completed` event is a claim about a file it
                    // wrote; the committed root state is the evidence. Verifying
                    // here turns a silent hole into a failure for this segment
                    // instead of a transcript missing ten minutes of audio.
                    if let v2Plan {
                        _ = try verifyLocalCheckpointV2Root(
                            plan: v2Plan,
                            rootOrder: segment.index - 1
                        )
                    }
                    try segmentManifest.mark(
                        segmentIndex: segment.index,
                        status: transcriptionResult.containsSkippedAudio
                            ? .completedWithGaps
                            : .completed,
                        completedEventCount: 1
                    )
                    try writeSegmentManifest(
                        segmentManifest,
                        to: segmentManifestURL
                    )
                    update(
                        overallProgress(
                            segmentIndex: segment.index,
                            segmentCount: segmentPlan.expectedSegmentCount,
                            withinSegment: 1,
                            requiresSplitting: segmentPlan.requiresSplitting
                        )
                    )
                } catch {
                    livenessTask.cancel()
                    try? segmentManifest.mark(
                        segmentIndex: segment.index,
                        status: .failed,
                        failureMessage: error.localizedDescription
                    )
                    try? writeSegmentManifest(
                        segmentManifest,
                        to: segmentManifestURL
                    )
                    if
                        let backendError = error as? ASRBackendError,
                        case .glossaryPromptUnsupported = backendError
                    {
                        throw backendError
                    }
                    throw AudioSegmentationError.segmentTranscriptionFailed(
                        index: segment.index,
                        count: segmentPlan.expectedSegmentCount,
                        reason: error.localizedDescription
                    )
                }
            }

            let completedSegments = try segmentManifest
                .validatedCompletedSegments()
            // §6: with a v2 plan the published text is rendered from committed
            // leaf ranges in absolute coordinates. Concatenating the helper's
            // per-root files instead would double-count a display group that
            // straddles a root boundary.
            let v2Merged: LocalMergedTranscript?
            let mergedRawText: String
            if let v2Plan {
                let merged = try mergeLocalCheckpointV2(plan: v2Plan)
                v2Merged = merged
                mergedRawText = merged.text
                if merged.containsGaps {
                    update(
                        .warning(
                            code: "local_gap_retained",
                            message: String(
                                format: "已保留 %.1f 秒無法推論的缺口，缺稿位置以時間標記指出，未以鄰近文字填補。",
                                merged.gapSeconds
                            )
                        )
                    )
                }
            } else {
                v2Merged = nil
                mergedRawText = try completedSegments.map { segment in
                    guard let text = segmentTexts[segment.segmentIndex] else {
                        throw AudioSegmentationError.segmentTranscriptMissing(
                            segment.segmentIndex
                        )
                    }
                    return text
                }.joined(separator: "\n")
            }
            let validatedMergedRawText = try OutputContractValidator.validate(
                text: mergedRawText,
                path: rawTranscriptURL.path,
                prompt: job.snapshot.prompt
            )
            try AtomicFileWriter.writeText(
                validatedMergedRawText,
                to: rawTranscriptURL
            )
            update(.progress(current: 95, total: 100, unit: "percent"))

            try Task.checkCancellation()
            currentStage.set(.convertingTraditionalChinese)
            update(.stage(.convertingTraditionalChinese))
            try await openCCService.convert(
                sourceURL: rawTranscriptURL,
                destinationURL: convertedTranscriptURL
            )
            update(.progress(current: 98, total: 100, unit: "percent"))

            try Task.checkCancellation()
            currentStage.set(.writingOutput)
            update(.stage(.writingOutput))
            // §2.1 step 3: the transcript is only published as belonging to this
            // source if the source still has the bytes it had at job start. An
            // edited recording must not inherit a transcript made from the old one.
            if let localPreparation {
                _ = try await LocalSourceVerification.confirmUnchanged(
                    sourceURL: sourceURL,
                    expectedSHA256: localPreparation.sourceFacts.sha256
                )
            }
            let convertedText = try OutputContractValidator.readTranscript(
                at: convertedTranscriptURL
            )
            let localSource = try localPreparation.map { RecordingID($0.sourceFacts) } ?? RecordingID(checking: sourceURL)
            let evidence = TranscriptEvidence(source: localSource, text: convertedText, job: job, duration: metadata.duration)
            let finalOutputURL = try writeUniqueText(
                convertedText,
                sourceURL: sourceURL,
                directory: outputDirectory,
                suffix: outputSuffix(
                    job.snapshot.outputFilenameSuffix,
                    sourceSlice: job.sourceSlice
                ),
                publicationJob: job,
                publicationResult: { .init(outputURL: $0, rawOutputURL: nil, duration: Date().timeIntervalSince(startedAt), containsSkippedAudio: (v2Merged?.containsGaps ?? false) || segmentManifest.segments.contains { $0.status == .completedWithGaps }, evidence: evidence) }
            )
            update(.progress(current: 100, total: 100, unit: "percent"))

            var preservedRawURL: URL?
            if job.snapshot.keepRawTranscript {
                do {
                    let rawText = try OutputContractValidator.readTranscript(
                        at: rawTranscriptURL
                    )
                    preservedRawURL = try writeUniqueText(
                        rawText,
                        sourceURL: sourceURL,
                        directory: outputDirectory,
                        suffix: outputSuffix(
                            job.snapshot.rawFilenameSuffix,
                            sourceSlice: job.sourceSlice
                        )
                    )
                } catch {
                    update(
                        .warning(
                            code: "raw_transcript_write_failed",
                            message: "正式繁體逐字稿已完成，但無法另外保留 Qwen 原始稿：\(error.localizedDescription)"
                        )
                    )
                }
            }

            let completedResult = PipelineResult(
                outputURL: finalOutputURL, rawOutputURL: preservedRawURL,
                duration: Date().timeIntervalSince(startedAt),
                containsSkippedAudio: (v2Merged?.containsGaps ?? false) || segmentManifest.segments.contains { $0.status == .completedWithGaps }, evidence: evidence
            )
            if let persistCompletion { shouldKeepWorkingDirectory = !(await persistCompletion(completedResult)) }
            if !shouldKeepWorkingDirectory {
            do {
                if fileManager.fileExists(atPath: workingDirectory.path) { try fileManager.removeItem(at: workingDirectory) }
            } catch {
                cleanupWarningWasEmitted = true
                update(
                    .warning(
                        code: "temporary_cleanup_failed",
                        message: "逐字稿已完成，但無法清除工作暫存資料：\(workingDirectory.path)"
                    )
                )
            }
            if fileManager.fileExists(atPath: localRecoveryDirectory.path) {
                do {
                    try fileManager.removeItem(at: localRecoveryDirectory)
                } catch {
                    update(
                        .warning(
                            code: "chunk_checkpoint_cleanup_failed",
                            message: "逐字稿已完成，但無法清除內部 chunk checkpoint：\(localRecoveryDirectory.path)"
                        )
                    )
                }
            }
            }
            update(.stage(.completed))

            return completedResult
        } catch {
            let wasCancelled = error is CancellationError
                || Task.isCancelled
                || cancellationLock.withLock({ cancellationRequested })
            if wasCancelled {
                runner.cancelCurrent()

                if job.snapshot.backendType == .localQwen,
                   fileManager.fileExists(atPath: localRecoveryDirectory.path),
                   !LocalChunkCheckpoint.containsUsableCheckpoint(
                       in: localRecoveryDirectory,
                       fileManager: fileManager
                   )
                {
                    // The directory is created before helper inference so its
                    // permissions are deterministic. Do not leave an empty
                    // recovery item when cancellation happened before the
                    // first chunk completed.
                    try? fileManager.removeItem(at: localRecoveryDirectory)
                }

                // Preserve diagnostics even when no segment has completed.
                // Recovery still contains only metadata and completed text;
                // an empty checkpoint is not advertised as reusable text.
                if job.snapshot.backendType != .localQwen,
                   fileManager.fileExists(atPath: segmentManifestURL.path)
                {
                    do {
                        _ = try preserveCloudRecoveryData(
                            job: job,
                            stage: currentStage.current(),
                            error: CancellationError(),
                            segmentManifestURL: segmentManifestURL,
                            recoveryDirectory: recoveryDirectory
                        )
                    } catch {
                        shouldKeepWorkingDirectory = true
                        update(
                            .warning(
                                code: "cloud_recovery_incomplete",
                                message: "取消工作後無法完整保存雲端逐段檢查點；請立即檢查：\(workingDirectory.path)"
                            )
                        )
                    }
                }
                throw CancellationError()
            }
            var preservedRecovery: URL?
            if fileManager.fileExists(atPath: normalizedAudioURL.path) {
                do {
                    preservedRecovery = try preserveRecoveryData(
                        job: job,
                        stage: currentStage.current(),
                        error: error,
                        normalizedAudioURL: normalizedAudioURL,
                        segmentManifestURL: segmentManifestURL,
                        recoveryDirectory: localRecoveryDirectory
                    )
                } catch {
                    shouldKeepWorkingDirectory = true
                    if fileManager.fileExists(atPath: localRecoveryDirectory.path) {
                        preservedRecovery = localRecoveryDirectory
                    }
                    update(
                        .warning(
                            code: "recovery_incomplete",
                            message: "無法完整建立失敗復原資料；原工作暫存已保留供人工檢查：\(workingDirectory.path)"
                        )
                    )
                }
            } else if job.snapshot.backendType != .localQwen,
                      fileManager.fileExists(atPath: segmentManifestURL.path) {
                do {
                    preservedRecovery = try preserveCloudRecoveryData(
                        job: job,
                        stage: currentStage.current(),
                        error: error,
                        segmentManifestURL: segmentManifestURL,
                        recoveryDirectory: recoveryDirectory
                    )
                } catch {
                    shouldKeepWorkingDirectory = true
                    if fileManager.fileExists(atPath: recoveryDirectory.path) {
                        preservedRecovery = recoveryDirectory
                    }
                    update(
                        .warning(
                            code: "cloud_recovery_incomplete",
                            message: "雲端逐段檢查點無法完整移至復原區；請立即檢查：\(workingDirectory.path)"
                        )
                    )
                }
            }
            throw PipelineExecutionError(
                stage: currentStage.current(),
                underlying: error,
                recoveryDirectory: preservedRecovery,
                cloudDiagnostics: job.snapshot.backendType == .localQwen ? nil
                    : CloudJobDiagnostics.load(manifestURL: segmentManifestURL)
            )
        }
    }

    public func canRetryNetworkImmediately(jobID: UUID) -> Bool {
        let context = cancellationLock.withLock {
            !cancellationRequested && activeCloudNetwork?.jobID == jobID ? activeCloudNetwork?.context : nil
        }
        return context?.canRetryImmediately == true
    }

    @discardableResult
    public func retryNetworkImmediately(jobID: UUID) -> Bool {
        let context = cancellationLock.withLock {
            !cancellationRequested && activeCloudNetwork?.jobID == jobID ? activeCloudNetwork?.context : nil
        }
        return context?.retryImmediately() == true
    }

    public func cancelCurrentJob() {
        cancellationLock.withLock {
            cancellationRequested = true
        }
        backend.cancelCurrentJob()
        runner.cancelCurrent()
        probeRunner.cancelCurrent()
        authRunner.cancelCurrent()
    }

    private func resolvedOutputDirectory(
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

    private func outputSuffix(
        _ base: String,
        sourceSlice: TranscriptionSourceSlice?
    ) -> String {
        guard let sourceSlice else {
            return base
        }
        return "\(base)_第\(sourceSlice.partIndex)-\(sourceSlice.partCount)段"
    }

    private func runGoogleAIStudioPipeline(
        job: TranscriptionJob,
        startedAt: Date,
        sourceURL: URL,
        workingDirectory: URL,
        outputDirectory: URL,
        metadata: AudioMetadata,
        currentStage: PipelineStageTracker,
        update: @escaping (PipelineUpdate) -> Void,
        silenceAnalysisCache: JobSilenceAnalysisCache
    ) async throws -> PipelineResult {
        let currentUseFilesAPI = usesCustomGoogleAIStudioBackend
            ? googleAIStudioBackend.getConfiguration().useFilesAPI
            : true
        let currentUseStreamingSSE = usesCustomGoogleAIStudioBackend
            ? googleAIStudioBackend.getConfiguration().useStreamingSSE
            : true
        googleAIStudioBackend.updateConfiguration(
            GoogleAIStudioBackend.Configuration(
                apiKey: job.snapshot.googleAIStudioAPIKey,
                modelID: job.snapshot.googleAIStudioModelID,
                useFilesAPI: currentUseFilesAPI,
                thinkingLevel: job.snapshot.geminiThinkingLevel,
                fallbackPolicy: job.snapshot.cloudFallbackPolicy,
                useStreamingSSE: currentUseStreamingSSE
            )
        )
        let modelDisplay = job.snapshot.googleAIStudioModelID
        return try await runCloudPipeline(
            job: job,
            startedAt: startedAt,
            sourceURL: sourceURL,
            workingDirectory: workingDirectory,
            outputDirectory: outputDirectory,
            metadata: metadata,
            currentStage: currentStage,
            serviceDisplay: "Google AI Studio",
            modelDisplay: modelDisplay,
            update: update,
            silenceAnalysisCache: silenceAnalysisCache
        ) { audioFileURL, timeOffset, timeEnd, segmentLabel, speakerRoster, _ in
            try await self.transcribeGoogleAIStudioWithStatus(
                audioFileURL: audioFileURL,
                job: job,
                modelDisplay: "\(modelDisplay)\(segmentLabel)",
                timeOffset: timeOffset,
                timeEnd: timeEnd,
                speakerRoster: speakerRoster,
                workingDirectory: workingDirectory,
                update: update
            )
        }
    }

    private func transcribeGoogleAIStudioWithStatus(
        audioFileURL: URL,
        job: TranscriptionJob,
        modelDisplay: String,
        timeOffset: Double,
        timeEnd: Double,
        speakerRoster: SpeakerRoster,
        requestedModelIDOverride: String? = nil,
        priorRetryCount: Int = 0,
        routeFallbackReason: String? = nil,
        workingDirectory: URL? = nil,
        update: @escaping (PipelineUpdate) -> Void
    ) async throws -> CloudTranscriptionResult {
        let statusUpdater = makeCloudStatusTask(
            modelDisplay: modelDisplay,
            update: update
        )
        do {
            let result = try await googleAIStudioBackend.transcribeDetailed(
                audioFileURL: audioFileURL,
                mimeType: "audio/mp3",
                terms: job.snapshot.terms,
                customPrompt:
                    GeminiTranscriptPrompt.promptByAppendingTimeBounds(
                        GeminiTranscriptPrompt.promptByAppendingSpeakerContinuity(job.snapshot.prompt, roster: speakerRoster),
                        startSeconds: timeOffset, endSeconds: timeEnd
                    ),
                recordingContext: job.snapshot.cloudRecordingContext,
                timeOffsetSeconds: timeOffset,
                requestedModelIDOverride: requestedModelIDOverride,
                priorRetryCount: priorRetryCount,
                routeFallbackReason: routeFallbackReason,
                workingDirectory: workingDirectory,
                logger: { level, message in
                    update(.log(level: level, message: message))
                }
            )
            statusUpdater.cancel()
            await statusUpdater.value
            return result
        } catch {
            statusUpdater.cancel()
            await statusUpdater.value
            throw error
        }
    }

    private final class VertexJobFailoverState: @unchecked Sendable {
        enum ActiveRoute: Equatable {
            case primaryVertex
            case googleAIStudio(modelID: String)
            case backupVertex(modelID: String)
        }

        private let lock = NSLock()
        private var current: ActiveRoute = .primaryVertex

        var route: ActiveRoute {
            get { lock.withLock { current } }
            set { lock.withLock { current = newValue } }
        }
    }

    public static func backupVertexModelID(for primaryModelID: String) -> String {
        primaryModelID == "gemini-4-carbon" ? "gemini-4-neon" : "gemini-4-carbon"
    }

    static func isVertexRateLimitFailoverTrigger(_ error: Error) -> Bool {
        if let exhausted = error as? CloudServiceRecoveryExhausted {
            return exhausted.recovery.stopReason == .attemptsExhausted
                || exhausted.recovery.stopReason == .dailyQuota
        }
        if let vertexError = error as? VertexAIError {
            switch vertexError {
            case .rateLimited, .quotaExceeded:
                return true
            default:
                return false
            }
        }
        return false
    }

    static func shouldFailoverFromAIStudioToBackupVertex(_ error: Error) -> Bool {
        if error is CancellationError || Task.isCancelled {
            return false
        }
        if error is CloudOutputTruncatedError {
            return false
        }
        if error is CloudSegmentDeadlineExceeded || error is CloudRequestLimitExceeded {
            return false
        }
        if let serviceExhausted = error as? CloudServiceRecoveryExhausted {
            return serviceExhausted.recovery.stopReason != .rootDeadline
        }
        if error is CloudNetworkRecoveryExhausted {
            return false
        }
        if Self.isExplicitGoogleSafetyBlock(error) {
            return false
        }
        if error is OutputContractValidationError
            || error is AudioSegmentationError
            || error is AudioServiceError
        {
            return false
        }
        if let studioError = error as? GoogleAIStudioError {
            switch studioError {
            case .missingAPIKey, .invalidAPIKey, .permissionDenied, .modelNotFound,
                 .quotaExceeded, .rateLimited, .emptyCompletedResponse,
                 .fileUploadFailed, .fileProcessingTimedOut, .filesAPIUnsupported,
                 .invalidJSONResponse, .emptyResponse, .transportMessageTooLarge,
                 .audioPayloadTooLarge, .requestFailed:
                return true
            case .incompleteResponse:
                return !studioError.isExplicitSafetyPolicyBlock
            case .prohibitedContent, .promptBlocked, .invalidModelID, .tooManyVocabularyTerms,
                 .invalidAudioReference, .cancelled:
                return false
            }
        }
        if error is CloudEmptyResponseExhausted || error is CloudHTTPFailure {
            return true
        }
        return false
    }

    private func resolvedAIStudioFailoverKey(for job: TranscriptionJob) -> String? {
        if let snapshotKey = job.snapshot.googleAIStudioAPIKey?.trimmingCharacters(in: .whitespacesAndNewlines),
           !snapshotKey.isEmpty
        {
            return snapshotKey
        }
        if usesCustomGoogleAIStudioBackend,
           let configuredKey = googleAIStudioBackend.getConfiguration().apiKey?.trimmingCharacters(in: .whitespacesAndNewlines),
           !configuredKey.isEmpty
        {
            return configuredKey
        }
        return nil
    }

    private func runVertexAIPipeline(
        job: TranscriptionJob,
        startedAt: Date,
        sourceURL: URL,
        workingDirectory: URL,
        outputDirectory: URL,
        metadata: AudioMetadata,
        currentStage: PipelineStageTracker,
        update: @escaping (PipelineUpdate) -> Void,
        silenceAnalysisCache: JobSilenceAnalysisCache
    ) async throws -> PipelineResult {
        let resolvedLocation = Self.resolvedVertexLocation(
            job.snapshot.vertexAILocation
        )

        if !usesCustomVertexAIBackend || runtime.gcloud != nil {
            vertexAIBackend.updateAuthentication(
                customGCloudPath: runtime.gcloud?.path,
                runner: authRunner
            )
        }
        vertexAIBackend.updateConfiguration(
            VertexAIGeminiBackend.Configuration(
                projectID: job.snapshot.vertexAIProjectID,
                location: resolvedLocation,
                modelID: job.snapshot.vertexAIModelID,
                gcsBucket: job.snapshot.vertexAIGCSBucket,
                includeSummary: job.snapshot.vertexAIIncludeSummary,
                thinkingLevel: job.snapshot.geminiThinkingLevel,
                fallbackPolicy: job.snapshot.cloudFallbackPolicy,
                rateLimitFastFailover: job.snapshot.vertexFastRateLimitFailover
            )
        )
        let modelDisplay = job.snapshot.vertexAIModelID
        let failoverState = VertexJobFailoverState()
        return try await runCloudPipeline(
            job: job,
            startedAt: startedAt,
            sourceURL: sourceURL,
            workingDirectory: workingDirectory,
            outputDirectory: outputDirectory,
            metadata: metadata,
            currentStage: currentStage,
            serviceDisplay: "Google Cloud Vertex AI (\(resolvedLocation))",
            modelDisplay: modelDisplay,
            update: update,
            silenceAnalysisCache: silenceAnalysisCache,
            finalizeTranscript: { segmentTexts in
                await Self.finalizeVertexTranscriptDetailed(
                    segmentTexts: segmentTexts,
                    includeSummary: job.snapshot.vertexAIIncludeSummary,
                    summarize: { completeTranscript in
                        update(
                            .log(
                                level: "info",
                                message: "逐字稿已完整合併，正在產生一次全文摘要。"
                            )
                        )
                        return try await self.summarizeVertexTranscriptWithFailover(
                            completeTranscript: completeTranscript,
                            job: job,
                            resolvedLocation: resolvedLocation,
                            failoverState: failoverState,
                            workingDirectory: workingDirectory,
                            update: update
                        )
                    },
                    update: update
                )
            },
            transcribe: { audioFileURL, timeOffset, timeEnd, segmentLabel, speakerRoster, _ in
                try await self.transcribeVertexSegmentWithFailover(
                    audioFileURL: audioFileURL,
                    job: job,
                    resolvedLocation: resolvedLocation,
                    failoverState: failoverState,
                    timeOffset: timeOffset,
                    timeEnd: timeEnd,
                    segmentLabel: segmentLabel,
                    speakerRoster: speakerRoster,
                    workingDirectory: workingDirectory,
                    update: update
                )
            }
        )
    }

    private func summarizeVertexTranscriptWithFailover(
        completeTranscript: String,
        job: TranscriptionJob,
        resolvedLocation: String,
        failoverState: VertexJobFailoverState,
        workingDirectory: URL?,
        update: @escaping (PipelineUpdate) -> Void
    ) async throws -> CloudTranscriptionResult {
        let primaryModelID = job.snapshot.vertexAIModelID
        let backupModelID = Self.backupVertexModelID(for: primaryModelID)
        let resolvedAIStudioKey = resolvedAIStudioFailoverKey(for: job)
        let logger: (_ level: String, _ message: String) -> Void = { level, message in
            update(.log(level: level, message: message))
        }
        let summaryBudget = CloudSegmentBudget(
            limit: .seconds(300),
            now: cloudNetworkEnvironment.now
        )
        let summaryNetwork = CloudNetworkRecoveryContext(
            budget: summaryBudget,
            environment: cloudNetworkEnvironment,
            waitForCleanup: false
        )

        func runSummaryOnAIStudio(
            modelID: String,
            priorRetryCount: Int,
            routeFallbackReason: String?,
            attemptsBox: CloudModelAttempts = CloudModelAttempts()
        ) async throws -> CloudTranscriptionResult {
            let currentUseFilesAPI = usesCustomGoogleAIStudioBackend
                ? googleAIStudioBackend.getConfiguration().useFilesAPI
                : true
            let currentUseStreamingSSE = usesCustomGoogleAIStudioBackend
                ? googleAIStudioBackend.getConfiguration().useStreamingSSE
                : true
            googleAIStudioBackend.updateConfiguration(
                GoogleAIStudioBackend.Configuration(
                    apiKey: resolvedAIStudioKey,
                    modelID: modelID,
                    useFilesAPI: currentUseFilesAPI,
                    thinkingLevel: job.snapshot.effectiveThinkingLevel(forModelID: modelID),
                    fallbackPolicy: .disabled,
                    useStreamingSSE: currentUseStreamingSSE,
                    maxRateLimitSends: 2
                )
            )
            return try await CloudNetworkContext.$segmentAttempts.withValue(attemptsBox) {
                try await GeminiGenerationRetry.run(
                    preferredModelID: modelID,
                    fallbackPolicy: .disabled,
                    maxRateLimitSends: 2,
                    serviceName: "Google AI Studio 摘要",
                    logger: logger
                ) { _, _, _ in
                    try await self.googleAIStudioBackend.summarizeTranscriptDetailed(
                        completeTranscript,
                        requestedModelIDOverride: primaryModelID,
                        priorRetryCount: priorRetryCount,
                        routeFallbackReason: routeFallbackReason,
                        workingDirectory: workingDirectory,
                        logger: logger
                    )
                }
            }
        }

        func runSummaryOnVertex(
            modelID: String,
            preferredLocation: String,
            priorRetryCount: Int,
            routeFallbackReason: String?,
            fastFailover: Bool,
            attemptsBox: CloudModelAttempts = CloudModelAttempts()
        ) async throws -> CloudTranscriptionResult {
            let (compatibleLocation, didFallbackToGlobal) = VertexAIGeminiBackend.compatibleLocation(
                forModelID: modelID,
                preferredLocation: preferredLocation
            )
            if didFallbackToGlobal {
                update(
                    .log(
                        level: "info",
                        message: "備援模型 \(modelID) 不支援區域 \(preferredLocation)，已自動改用 global 端點。"
                    )
                )
            }
            vertexAIBackend.updateConfiguration(
                VertexAIGeminiBackend.Configuration(
                    projectID: job.snapshot.vertexAIProjectID,
                    location: compatibleLocation,
                    modelID: modelID,
                    gcsBucket: job.snapshot.vertexAIGCSBucket,
                    includeSummary: job.snapshot.vertexAIIncludeSummary,
                    thinkingLevel: job.snapshot.effectiveThinkingLevel(forModelID: modelID),
                    fallbackPolicy: .disabled,
                    rateLimitFastFailover: fastFailover
                )
            )
            return try await CloudNetworkContext.$segmentAttempts.withValue(attemptsBox) {
                try await GeminiGenerationRetry.run(
                    preferredModelID: modelID,
                    fallbackPolicy: .disabled,
                    maxRateLimitSends: 2,
                    serviceName: "Vertex Gemini 摘要",
                    logger: logger
                ) { _, _, _ in
                    try await self.vertexAIBackend.summarizeTranscriptDetailed(
                        completeTranscript,
                        requestedModelIDOverride: primaryModelID,
                        priorRetryCount: priorRetryCount,
                        routeFallbackReason: routeFallbackReason,
                        workingDirectory: workingDirectory,
                        logger: logger
                    )
                }
            }
        }

        return try await CloudBudgetContext.$current.withValue(summaryBudget) {
            try await CloudNetworkContext.$current.withValue(summaryNetwork) {
                switch failoverState.route {
                case .primaryVertex:
                    let primaryAttempts = CloudModelAttempts()
                    do {
                        return try await runSummaryOnVertex(
                            modelID: primaryModelID,
                            preferredLocation: resolvedLocation,
                            priorRetryCount: 0,
                            routeFallbackReason: nil,
                            fastFailover: job.snapshot.vertexFastRateLimitFailover,
                            attemptsBox: primaryAttempts
                        )
                    } catch {
                        if error is CancellationError || Task.isCancelled {
                            throw CancellationError()
                        }
                        guard job.snapshot.vertexFastRateLimitFailover,
                              Self.isVertexRateLimitFailoverTrigger(error)
                        else {
                            throw error
                        }
                        var priorSends = max(
                            primaryAttempts.totalGenerationSends,
                            max(1, (error as? CloudServiceRecoveryExhausted)?.recovery.attempts ?? 1)
                        )
                        if resolvedAIStudioKey != nil {
                            summaryNetwork.service.beginRouteFailover()
                            let studioAttempts = CloudModelAttempts()
                            do {
                                return try await runSummaryOnAIStudio(
                                    modelID: primaryModelID,
                                    priorRetryCount: priorSends,
                                    routeFallbackReason: "Vertex AI HTTP 429，自動切換至 Google AI Studio",
                                    attemptsBox: studioAttempts
                                )
                            } catch {
                                if error is CancellationError || Task.isCancelled {
                                    throw CancellationError()
                                }
                                guard Self.shouldFailoverFromAIStudioToBackupVertex(error) else {
                                    throw error
                                }
                                priorSends += max(
                                    studioAttempts.totalGenerationSends,
                                    max(1, (error as? CloudServiceRecoveryExhausted)?.recovery.attempts ?? 1)
                                )
                            }
                        }
                        summaryNetwork.service.beginRouteFailover()
                        return try await runSummaryOnVertex(
                            modelID: backupModelID,
                            preferredLocation: resolvedLocation,
                            priorRetryCount: priorSends,
                            routeFallbackReason: "Vertex AI HTTP 429，自動改用備援模型 \(backupModelID)",
                            fastFailover: false
                        )
                    }

                case let .googleAIStudio(stickyModelID):
                    let studioAttempts = CloudModelAttempts()
                    do {
                        return try await runSummaryOnAIStudio(
                            modelID: stickyModelID,
                            priorRetryCount: 0,
                            routeFallbackReason: "Vertex AI HTTP 429，自動切換至 Google AI Studio",
                            attemptsBox: studioAttempts
                        )
                    } catch {
                        if error is CancellationError || Task.isCancelled {
                            throw CancellationError()
                        }
                        guard job.snapshot.vertexFastRateLimitFailover,
                              Self.shouldFailoverFromAIStudioToBackupVertex(error)
                        else {
                            throw error
                        }
                        let priorSends = max(
                            studioAttempts.totalGenerationSends,
                            max(1, (error as? CloudServiceRecoveryExhausted)?.recovery.attempts ?? 1)
                        )
                        update(
                            .log(
                                level: "warning",
                                message: "Google AI Studio 全文摘要失敗（\(error.localizedDescription)），自動改用 Vertex AI 備援模型（\(backupModelID)）完成摘要。"
                            )
                        )
                        summaryNetwork.service.beginRouteFailover()
                        return try await runSummaryOnVertex(
                            modelID: backupModelID,
                            preferredLocation: resolvedLocation,
                            priorRetryCount: priorSends,
                            routeFallbackReason: "Vertex AI HTTP 429，自動改用備援模型 \(backupModelID)",
                            fastFailover: false
                        )
                    }

                case let .backupVertex(stickyModelID):
                    return try await runSummaryOnVertex(
                        modelID: stickyModelID,
                        preferredLocation: resolvedLocation,
                        priorRetryCount: 0,
                        routeFallbackReason: "Vertex AI HTTP 429，自動改用備援模型 \(stickyModelID)",
                        fastFailover: false
                    )
                }
            }
        }
    }

    private func transcribeVertexSegmentWithFailover(
        audioFileURL: URL,
        job: TranscriptionJob,
        resolvedLocation: String,
        failoverState: VertexJobFailoverState,
        timeOffset: Double,
        timeEnd: Double,
        segmentLabel: String,
        speakerRoster: SpeakerRoster,
        workingDirectory: URL? = nil,
        update: @escaping (PipelineUpdate) -> Void
    ) async throws -> CloudTranscriptionResult {
        let primaryModelID = job.snapshot.vertexAIModelID
        guard job.snapshot.vertexFastRateLimitFailover else {
            return try await transcribeVertexWithStatus(
                audioFileURL: audioFileURL,
                job: job,
                modelDisplay: "\(primaryModelID)\(segmentLabel)",
                timeOffset: timeOffset,
                timeEnd: timeEnd,
                speakerRoster: speakerRoster,
                workingDirectory: workingDirectory,
                update: update
            )
        }

        let backupModelID = Self.backupVertexModelID(for: primaryModelID)
        let resolvedAIStudioKey = resolvedAIStudioFailoverKey(for: job)

        func runOnAIStudio(
            modelID: String,
            priorRetryCount: Int,
            attemptsBox: CloudModelAttempts? = nil
        ) async throws -> CloudTranscriptionResult {
            let currentUseFilesAPI = usesCustomGoogleAIStudioBackend
                ? googleAIStudioBackend.getConfiguration().useFilesAPI
                : true
            let currentUseStreamingSSE = usesCustomGoogleAIStudioBackend
                ? googleAIStudioBackend.getConfiguration().useStreamingSSE
                : true
            googleAIStudioBackend.updateConfiguration(
                GoogleAIStudioBackend.Configuration(
                    apiKey: resolvedAIStudioKey,
                    modelID: modelID,
                    useFilesAPI: currentUseFilesAPI,
                    thinkingLevel: job.snapshot.effectiveThinkingLevel(forModelID: modelID),
                    fallbackPolicy: job.snapshot.cloudFallbackPolicy,
                    useStreamingSSE: currentUseStreamingSSE,
                    maxRateLimitSends: 2
                )
            )
            CloudNetworkContext.current?.service.beginRouteFailover()
            CloudDiagnosticContext.current?.retry(.modelFallback)
            CloudDiagnosticContext.current?.setModel(modelID)
            let scopedAttempts = attemptsBox ?? CloudModelAttempts()
            return try await CloudNetworkContext.$segmentAttempts.withValue(scopedAttempts) {
                try await self.transcribeGoogleAIStudioWithStatus(
                    audioFileURL: audioFileURL,
                    job: job,
                    modelDisplay: "Google AI Studio · \(modelID)\(segmentLabel)",
                    timeOffset: timeOffset,
                    timeEnd: timeEnd,
                    speakerRoster: speakerRoster,
                    requestedModelIDOverride: primaryModelID,
                    priorRetryCount: priorRetryCount,
                    routeFallbackReason: "Vertex AI HTTP 429，自動切換至 Google AI Studio",
                    workingDirectory: workingDirectory,
                    update: update
                )
            }
        }

        func runOnBackupVertex(
            modelID: String,
            priorRetryCount: Int
        ) async throws -> CloudTranscriptionResult {
            let (compatibleLocation, didFallbackToGlobal) = VertexAIGeminiBackend.compatibleLocation(
                forModelID: modelID,
                preferredLocation: resolvedLocation
            )
            if didFallbackToGlobal {
                update(
                    .log(
                        level: "info",
                        message: "備援模型 \(modelID) 不支援區域 \(resolvedLocation)，已自動改用 global 端點。"
                    )
                )
            }
            vertexAIBackend.updateConfiguration(
                VertexAIGeminiBackend.Configuration(
                    projectID: job.snapshot.vertexAIProjectID,
                    location: compatibleLocation,
                    modelID: modelID,
                    gcsBucket: job.snapshot.vertexAIGCSBucket,
                    includeSummary: job.snapshot.vertexAIIncludeSummary,
                    thinkingLevel: job.snapshot.effectiveThinkingLevel(forModelID: modelID),
                    fallbackPolicy: job.snapshot.cloudFallbackPolicy,
                    rateLimitFastFailover: false
                )
            )
            CloudNetworkContext.current?.service.beginRouteFailover()
            CloudDiagnosticContext.current?.retry(.modelFallback)
            CloudDiagnosticContext.current?.setModel(modelID)
            return try await CloudNetworkContext.$segmentAttempts.withValue(CloudModelAttempts()) {
                try await self.transcribeVertexWithStatus(
                    audioFileURL: audioFileURL,
                    job: job,
                    modelDisplay: "\(modelID)\(segmentLabel)",
                    timeOffset: timeOffset,
                    timeEnd: timeEnd,
                    speakerRoster: speakerRoster,
                    requestedModelIDOverride: primaryModelID,
                    priorRetryCount: priorRetryCount,
                    routeFallbackReason: "Vertex AI HTTP 429，自動改用備援模型 \(modelID)",
                    workingDirectory: workingDirectory,
                    update: update
                )
            }
        }

        switch failoverState.route {
        case .primaryVertex:
            vertexAIBackend.updateConfiguration(
                VertexAIGeminiBackend.Configuration(
                    projectID: job.snapshot.vertexAIProjectID,
                    location: resolvedLocation,
                    modelID: primaryModelID,
                    gcsBucket: job.snapshot.vertexAIGCSBucket,
                    includeSummary: job.snapshot.vertexAIIncludeSummary,
                    thinkingLevel: job.snapshot.geminiThinkingLevel,
                    fallbackPolicy: job.snapshot.cloudFallbackPolicy,
                    rateLimitFastFailover: true
                )
            )
            let primaryAttempts = CloudModelAttempts()
            do {
                return try await CloudNetworkContext.$segmentAttempts.withValue(primaryAttempts) {
                    try await self.transcribeVertexWithStatus(
                        audioFileURL: audioFileURL,
                        job: job,
                        modelDisplay: "\(primaryModelID)\(segmentLabel)",
                        timeOffset: timeOffset,
                        timeEnd: timeEnd,
                        speakerRoster: speakerRoster,
                        workingDirectory: workingDirectory,
                        update: update
                    )
                }
            } catch {
                if error is CancellationError || Task.isCancelled {
                    throw CancellationError()
                }
                guard Self.isVertexRateLimitFailoverTrigger(error) else {
                    throw error
                }
                var priorFailedSends = max(
                    primaryAttempts.totalGenerationSends,
                    (error as? CloudServiceRecoveryExhausted)?.recovery.attempts ?? 1
                )
                if resolvedAIStudioKey != nil {
                    update(
                        .log(
                            level: "warning",
                            message: "Vertex AI（\(primaryModelID)）連續回報 HTTP 429，自動切換至 Google AI Studio（\(primaryModelID)）接手轉錄\(segmentLabel)。"
                        )
                    )
                    let aiStudioAttempts = CloudModelAttempts()
                    do {
                        let aiStudioResult = try await runOnAIStudio(
                            modelID: primaryModelID,
                            priorRetryCount: priorFailedSends,
                            attemptsBox: aiStudioAttempts
                        )
                        failoverState.route = .googleAIStudio(modelID: primaryModelID)
                        return aiStudioResult
                    } catch {
                        if error is CancellationError || Task.isCancelled {
                            throw CancellationError()
                        }
                        if error is CloudOutputTruncatedError {
                            failoverState.route = .googleAIStudio(modelID: primaryModelID)
                        }
                        guard Self.shouldFailoverFromAIStudioToBackupVertex(error) else {
                            throw error
                        }
                        priorFailedSends += max(
                            aiStudioAttempts.totalGenerationSends,
                            (error as? CloudServiceRecoveryExhausted)?.recovery.attempts ?? 1
                        )
                        update(
                            .log(
                                level: "warning",
                                message: "Google AI Studio 備援無法完成（\(error.localizedDescription)），自動改用 Vertex AI 備援模型 \(backupModelID) 保底轉錄\(segmentLabel)。"
                            )
                        )
                    }
                } else {
                    update(
                        .log(
                            level: "warning",
                            message: "Vertex AI（\(primaryModelID)）連續回報 HTTP 429 且未設定 Google AI Studio API Key，自動改用 Vertex AI 備援模型 \(backupModelID) 保底轉錄\(segmentLabel)。"
                        )
                    )
                }
                let backupResult = try await runOnBackupVertex(
                    modelID: backupModelID,
                    priorRetryCount: priorFailedSends
                )
                failoverState.route = .backupVertex(modelID: backupModelID)
                return backupResult
            }

        case let .googleAIStudio(stickyModelID):
            update(
                .log(
                    level: "info",
                    message: "沿用本工作已切換的 Google AI Studio（\(stickyModelID)）轉錄\(segmentLabel)。"
                )
            )
            let aiStudioAttempts = CloudModelAttempts()
            do {
                return try await runOnAIStudio(
                    modelID: stickyModelID,
                    priorRetryCount: 0,
                    attemptsBox: aiStudioAttempts
                )
            } catch {
                if error is CancellationError || Task.isCancelled {
                    throw CancellationError()
                }
                guard Self.shouldFailoverFromAIStudioToBackupVertex(error) else {
                    throw error
                }
                let priorFailedSends = max(
                    aiStudioAttempts.totalGenerationSends,
                    (error as? CloudServiceRecoveryExhausted)?.recovery.attempts ?? 1
                )
                update(
                    .log(
                        level: "warning",
                        message: "Google AI Studio 轉錄無法完成（\(error.localizedDescription)），自動改用 Vertex AI 備援模型 \(backupModelID) 保底轉錄\(segmentLabel)。"
                    )
                )
                let backupResult = try await runOnBackupVertex(
                    modelID: backupModelID,
                    priorRetryCount: priorFailedSends
                )
                failoverState.route = .backupVertex(modelID: backupModelID)
                return backupResult
            }

        case let .backupVertex(stickyModelID):
            update(
                .log(
                    level: "info",
                    message: "沿用本工作已切換的 Vertex AI 備援模型（\(stickyModelID)）轉錄\(segmentLabel)。"
                )
            )
            return try await runOnBackupVertex(
                modelID: stickyModelID,
                priorRetryCount: 0
            )
        }
    }

    private func transcribeVertexWithStatus(
        audioFileURL: URL,
        job: TranscriptionJob,
        modelDisplay: String,
        timeOffset: Double,
        timeEnd: Double,
        speakerRoster: SpeakerRoster,
        requestedModelIDOverride: String? = nil,
        priorRetryCount: Int = 0,
        routeFallbackReason: String? = nil,
        workingDirectory: URL? = nil,
        update: @escaping (PipelineUpdate) -> Void
    ) async throws -> CloudTranscriptionResult {
        let statusUpdater = makeCloudStatusTask(
            modelDisplay: modelDisplay,
            update: update
        )
        do {
            let result = try await vertexAIBackend.transcribeDetailed(
                audioFileURL: audioFileURL,
                mimeType: "audio/mp3",
                terms: job.snapshot.terms,
                customPrompt:
                    GeminiTranscriptPrompt.promptByAppendingTimeBounds(
                        GeminiTranscriptPrompt.promptByAppendingSpeakerContinuity(job.snapshot.prompt, roster: speakerRoster),
                        startSeconds: timeOffset, endSeconds: timeEnd
                    ),
                recordingContext: job.snapshot.cloudRecordingContext,
                timeOffsetSeconds: timeOffset,
                requestedModelIDOverride: requestedModelIDOverride,
                priorRetryCount: priorRetryCount,
                routeFallbackReason: routeFallbackReason,
                workingDirectory: workingDirectory,
                logger: { level, message in
                    update(.log(level: level, message: message))
                }
            )
            statusUpdater.cancel()
            await statusUpdater.value
            return result
        } catch {
            statusUpdater.cancel()
            await statusUpdater.value
            throw error
        }
    }

    /// Cloud APIs do not expose reliable generation progress. Keep an
    /// indeterminate segment state and report elapsed time without fabricating
    /// percentages that imply server-side progress.
    private func makeCloudStatusTask(
        modelDisplay: String,
        update: @escaping (PipelineUpdate) -> Void
    ) -> Task<Void, Never> {
        Task {
            let statusStart = ContinuousClock.now
            while !Task.isCancelled {
                do {
                    try await Task.sleep(nanoseconds: 30_000_000_000)
                } catch {
                    return
                }
                guard !Task.isCancelled else {
                    return
                }
                let elapsedSeconds = Int(statusStart.duration(to: .now).secondsValue)
                let network = CloudNetworkContext.current?.snapshot()
                let service = CloudNetworkContext.current?.service.snapshot
                let activity: String
                if network?.state == .waiting {
                    if let retryAt = network?.nextRetryAt {
                        activity = "等待網路重試，約 \(max(0, Int(ceil(retryAt.timeIntervalSinceNow)))) 秒後再嘗試"
                    } else {
                        activity = "等待網路連線恢復"
                    }
                } else if service?.state == .coolingDown {
                    activity = "等待 Google 服務重試"
                } else if CloudNetworkContext.current?.isReceivingResponse == true {
                    activity = "正在接收 Google 回應"
                } else if network?.state == .retrying {
                    activity = "正在重新嘗試，等待 Google 回應"
                } else {
                    activity = CloudBudgetContext.current?.stage == "backoff" ? "等待重試" : "等待 Google 回應"
                }
                update(
                    .log(
                        level: "info",
                        message: "\(modelDisplay) \(activity)（已耗時 \(elapsedSeconds) 秒）。"
                    )
                )
            }
        }
    }

    func cloudSegmentLimit(for job: TranscriptionJob) -> TimeInterval {
        job.snapshot.backendType == .openAI ? min(maximumASRSegmentDuration, job.snapshot.openAI.segmentLimit) : maximumASRSegmentDuration
    }

    private func makeCloudSegmentPlan(
        job: TranscriptionJob,
        sourceURL: URL,
        metadata: AudioMetadata,
        update: (PipelineUpdate) -> Void,
        silenceAnalysisCache: JobSilenceAnalysisCache
    ) async throws -> AudioSegmentationPlan {
        let segmentLimit = cloudSegmentLimit(for: job)
        let limitDescription = String(format: "%.0f", segmentLimit / 60)
        let hardPlan = try AudioSegmentPlanner.makePlan(
            sourceDuration: metadata.duration,
            maximumSegmentDuration: segmentLimit
        )
        guard job.snapshot.silenceAwareCloudSegmentation,
              hardPlan.requiresSplitting
        else {
            return hardPlan
        }

        do {
            try Task.checkCancellation()
            update(
                .log(
                    level: "info",
                    message: "正在準備 \(limitDescription) 分鐘上限前的靜音位置；本工作已有涵蓋結果時會直接沿用。"
                )
            )
            let scanStartSeconds = job.sourceSlice?.startSeconds ?? 0
            let absoluteSilences = try await silenceAnalysisCache.cachedOrDetect(
                startSeconds: scanStartSeconds,
                durationSeconds: metadata.duration,
                detector: silenceDetectionService
            )
            let silences = absoluteSilences.map {
                DetectedSilence(
                    startSeconds: $0.startSeconds - scanStartSeconds,
                    endSeconds: $0.endSeconds - scanStartSeconds
                )
            }
            let adjusted = try SilenceAwareSegmentPlanner.makePlan(
                sourceDuration: metadata.duration,
                maximumSegmentDuration: segmentLimit,
                silences: silences
            )
            guard adjusted != hardPlan else {
                update(
                    .log(
                        level: "info",
                        message: "未找到合適靜音切點，維持 \(limitDescription) 分鐘硬切。"
                    )
                )
                return hardPlan
            }
            let boundaries = adjusted.segments.dropLast().map {
                String(format: "%.1f", $0.endSeconds)
            }.joined(separator: "、")
            update(
                .log(
                    level: "info",
                    message: "已採用靜音感知切點（秒）：\(boundaries)。每段仍不超過 \(limitDescription) 分鐘。"
                )
            )
            return adjusted
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            silenceAnalysisCache.recordFallback()
            update(
                .warning(
                    code: "silence_detection_failed",
                    message: "靜音分析失敗，已安全退回 \(limitDescription) 分鐘硬切：\(error.localizedDescription)"
                )
            )
            return hardPlan
        }
    }

    private func adaptiveCloudSplitBoundary(
        for record: AudioSegmentRecord,
        openAI: Bool,
        silenceAware: Bool,
        silenceAnalysisCache: JobSilenceAnalysisCache,
        update: @escaping (PipelineUpdate) -> Void
    ) async throws -> TimeInterval? {
        if openAI && ((record.splitDepth ?? 0) > 0 || record.durationSeconds < 60) { return nil }
        return try await CloudAdaptiveSilenceCoordinator.splitBoundary(
            duration: record.durationSeconds,
            splitDepth: record.splitDepth ?? 0,
            startSeconds: record.startSeconds,
            silenceAware: silenceAware,
            minimumChildDuration: openAI ? 30 : cloudAdaptiveMinimumChildDuration,
            cache: silenceAnalysisCache,
            detector: silenceDetectionService,
            onFallback: { error in
                update(
                    .warning(
                        code: "silence_detection_failed",
                        message: "靜音分析失敗，已安全退回中點切分：\(error.localizedDescription)"
                    )
                )
            }
        )
    }

    static func adaptiveCloudChildRecords(
        for record: AudioSegmentRecord,
        boundaryOffset: TimeInterval,
        segmentsDirectory: URL
    ) -> [AudioSegmentRecord]? {
        guard boundaryOffset > 0,
              boundaryOffset < record.durationSeconds
        else {
            return nil
        }
        let boundary = record.startSeconds + boundaryOffset
        let nextDepth = max(record.splitDepth ?? 0, 0) + 1
        let parentStem = URL(fileURLWithPath: record.outputPath)
            .deletingPathExtension()
            .lastPathComponent

        func child(
            suffix: String,
            start: TimeInterval,
            end: TimeInterval
        ) -> AudioSegmentRecord {
            AudioSegmentRecord(
                segmentIndex: 0,
                segmentCount: 0,
                startSeconds: start,
                endSeconds: end,
                audioPath: segmentsDirectory
                    .appendingPathComponent("\(parentStem)-\(suffix).mp3")
                    .path,
                outputPath: segmentsDirectory
                    .appendingPathComponent("\(parentStem)-\(suffix).txt")
                    .path,
                splitDepth: nextDepth,
                rootSegmentID: record.rootSegmentID,
                turnsPath: record.turnsPath != nil
                    ? segmentsDirectory
                        .appendingPathComponent("\(parentStem)-\(suffix).turns.json")
                        .path
                    : nil
            )
        }

        return [
            child(
                suffix: "a",
                start: record.startSeconds,
                end: boundary
            ),
            child(
                suffix: "b",
                start: boundary,
                end: record.endSeconds
            )
        ]
    }

    private func runCloudPipeline(
        job: TranscriptionJob,
        startedAt: Date,
        sourceURL: URL,
        workingDirectory: URL,
        outputDirectory: URL,
        metadata: AudioMetadata,
        currentStage: PipelineStageTracker,
        serviceDisplay: String,
        modelDisplay: String,
        update: @escaping (PipelineUpdate) -> Void,
        silenceAnalysisCache: JobSilenceAnalysisCache,
        finalizeTranscript: (([String]) async -> (text: String, summaryMetadata: CloudTranscriptionMetadata?))? = nil,
        transcribe: (
            _ audioFileURL: URL,
            _ timeOffset: Double,
            _ timeEnd: Double,
            _ segmentLabel: String,
            _ speakerRoster: SpeakerRoster,
            _ recent: [Int]
        ) async throws -> CloudTranscriptionResult
    ) async throws -> PipelineResult {
        let fileManager = FileManager.default
        let segmentLimit = cloudSegmentLimit(for: job)
        let openAI = job.snapshot.backendType == .openAI
        let isAstraDeep = openAI && job.snapshot.openAI.mode == .deep
        let carryTerms = isAstraDeep && job.snapshot.openAI.references?.carryTerms == true
        let validationPrompt = openAI ? job.snapshot.cloudRecordingContext : job.snapshot.prompt
        let validationTerms = job.snapshot.terms
        let validationContext = try CloudRecordingContext.referenceBlock(job.snapshot.cloudRecordingContext)
        let sourceTimeOffset = Self.cloudSegmentStart(
            sourceSlice: job.sourceSlice,
            plannedStart: 0
        )
        let resumeCheckpoint: CloudResumeCheckpoint?
        if let rawRecoveryPath = job.resumeFromRecoveryDirectory {
            let loaded = try CloudResumeCheckpointLoader.load(
                recoveryDirectory: URL(
                    fileURLWithPath: rawRecoveryPath,
                    isDirectory: true
                ),
                job: job,
                sourceDuration: metadata.duration,
                sourceTimeOffset: sourceTimeOffset,
                maximumSegmentDuration: segmentLimit,
                paths: paths,
                allowCrossCloudBackend: job.continuationParentJobID != nil,
                verifiedSource: job.verifiedRecording,
                fileManager: fileManager
            )
            resumeCheckpoint = loaded
            update(
                .log(
                    level: "info",
                    message: "已驗證雲端復原檢查點，將重用 \(loaded.reusableSegments.count) 個已完成片段。"
                )
            )
        } else {
            resumeCheckpoint = nil
        }
        let segmentPlan = if let resumeCheckpoint {
            resumeCheckpoint.plan
        } else {
            try await makeCloudSegmentPlan(
                job: job,
                sourceURL: sourceURL,
                metadata: metadata,
                update: update,
                silenceAnalysisCache: silenceAnalysisCache
            )
        }
        // Rebuild label hints from reusable text, never revive heuristic aliases
        // inferred by older versions of the app.
        var speakerRoster = SpeakerRoster()
        let initialTotalSegments = segmentPlan.expectedSegmentCount
        let segmentsDirectory = workingDirectory.appendingPathComponent(
            RecoveryScanner.segmentsDirectoryName,
            isDirectory: true
        )
        let segmentManifestURL = workingDirectory.appendingPathComponent(
            RecoveryScanner.segmentManifestFileName
        )
        let cloudRawURL = workingDirectory.appendingPathComponent(
            "cloud-merged-raw.txt"
        )
        let cloudTraditionalURL = workingDirectory.appendingPathComponent(
            "cloud-merged-taiwan.txt"
        )

        try fileManager.createDirectory(
            at: segmentsDirectory,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )
        try fileManager.setAttributes(
            [.posixPermissions: 0o700],
            ofItemAtPath: segmentsDirectory.path
        )

        var segmentManifest = AudioSegmentManifest(
            schemaVersion: 3,
            jobID: job.id,
            sourceDurationSeconds: segmentPlan.sourceDurationSeconds,
            maximumSegmentDurationSeconds: segmentPlan.maximumSegmentDurationSeconds,
            expectedSegmentCount: initialTotalSegments,
            segments: segmentPlan.segments.map { segment in
                let audioURL = segmentsDirectory.appendingPathComponent(
                    String(format: "segment-%04d.mp3", segment.index)
                )
                let transcriptURL = segmentsDirectory.appendingPathComponent(
                    segment.transcriptFileName
                )
                let turnsPath = isAstraDeep
                    ? segmentsDirectory.appendingPathComponent(segment.turnsFileName).path
                    : nil
                return AudioSegmentRecord(
                    segmentIndex: segment.index,
                    segmentCount: initialTotalSegments,
                    startSeconds: sourceTimeOffset + segment.startSeconds,
                    endSeconds: sourceTimeOffset + segment.endSeconds,
                    audioPath: audioURL.path,
                    outputPath: transcriptURL.path,
                    splitDepth: resumeCheckpoint?.splitDepths[segment.index],
                    rootSegmentID: resumeCheckpoint?.rootSegmentIDs[segment.index] ?? UUID(),
                    turnsPath: turnsPath
                )
            },
            speakerRoster: speakerRoster
        )
        guard let verified = job.verifiedRecording else { throw RecordingID.changed }
        segmentManifest.origin = CheckpointOrigin(job: job, source: verified)
        if let resumeCheckpoint {
            segmentManifest.discardedDiagnostics = resumeCheckpoint.discardedDiagnostics.map {
                var diagnostic = $0
                diagnostic.reusedFromCheckpoint = true
                return diagnostic
            }
            for segmentIndex in resumeCheckpoint.reusableSegments.keys.sorted() {
                guard let reusable = resumeCheckpoint.reusableSegments[segmentIndex]
                else {
                    continue
                }
                guard segmentManifest.segments.indices.contains(segmentIndex - 1) else {
                    continue
                }
                let destination = URL(
                    fileURLWithPath:
                        segmentManifest.segments[segmentIndex - 1].outputPath
                )
                let record = segmentManifest.segments[segmentIndex - 1]
                let checked = openAI
                    ? TranscriptTimestampResult(text: reusable.transcript, review: reusable.diagnostic?.timestampReview ?? .init(disposition: .unchanged, issues: []))
                    : TranscriptTimestampValidator.validate(text: reusable.transcript,
                    startSeconds: record.startSeconds, endSeconds: record.endSeconds)
                try AtomicFileWriter.writeText(checked.text, to: destination)
                segmentManifest.segments[segmentIndex - 1].transcriptHash = try FileIntegrity.sha256(of: destination)
                if let reusableTurns = reusable.astraTurns {
                    let turnsURL = segmentManifest.segments[segmentIndex - 1].turnsPath
                        .map { URL(fileURLWithPath: $0) }
                        ?? segmentsDirectory.appendingPathComponent(
                            String(format: "segment-%04d.turns.json", segmentIndex)
                        )
                    try Self.writePrivateJSON(reusableTurns, to: turnsURL)
                    segmentManifest.segments[segmentIndex - 1].turnsPath = turnsURL.path
                    segmentManifest.segments[segmentIndex - 1].turnsHash = try FileIntegrity.sha256(of: turnsURL)
                } else {
                    segmentManifest.segments[segmentIndex - 1].turnsPath = nil
                    segmentManifest.segments[segmentIndex - 1].turnsHash = nil
                }
                var diagnostic = reusable.diagnostic ?? CloudSegmentDiagnostic(
                    startSeconds: record.startSeconds, endSeconds: record.endSeconds, outcome: .completed)
                diagnostic.reusedFromCheckpoint = true
                if checked.review.needsReview || diagnostic.timestampReview == nil {
                    diagnostic.timestampReview = checked.review
                }
                segmentManifest.segments[segmentIndex - 1].diagnostic = diagnostic
                segmentManifest.segments[segmentIndex - 1].status = reusable.status
                segmentManifest.segments[segmentIndex - 1].completedEventCount = 1
                segmentManifest.segments[segmentIndex - 1].failureMessage = nil
                segmentManifest.segments[segmentIndex - 1].cloudMetadata =
                    reusable.metadata
                segmentManifest.segments[segmentIndex - 1].reusedFromCheckpoint = true
                if carryTerms {
                    let refs = AstraPriorSegment.inputs(segmentManifest.segments,before:segmentIndex-1)
                    segmentManifest.segments[segmentIndex-1].astraPrior = refs
                }
                if !openAI {
                    speakerRoster.observe(transcript: checked.text, segmentIndex: segmentIndex, knownTerms: job.snapshot.terms)
                }
            }
            segmentManifest.speakerRoster = speakerRoster
        }
        func encodedPendingDiscarded(
            _ map: [UUID: [CloudDiscardedModelUsage]]
        ) -> [String: [CloudDiscardedModelUsage]]? {
            let nonEmpty = map.filter { !$0.value.isEmpty }
            guard !nonEmpty.isEmpty else { return nil }
            return Dictionary(uniqueKeysWithValues: nonEmpty.map { ($0.key.uuidString, $0.value) })
        }
        var pendingDiscardedByRoot: [UUID: [CloudDiscardedModelUsage]] = resumeCheckpoint?.pendingDiscardedByRoot ?? [:]
        segmentManifest.pendingDiscardedByRoot = encodedPendingDiscarded(pendingDiscardedByRoot)
        try writeSegmentManifest(segmentManifest, to: segmentManifestURL)

        if segmentPlan.requiresSplitting {
            update(
                .log(
                    level: "info",
                    message: "音檔超過單段上限，將以最多 \(Int(segmentLimit / 60)) 分鐘切成 \(initialTotalSegments) 段；每段完成後會立即建立可取回的救援檢查點。"
                )
            )
        }

        let failureHistory = CloudFailureHistoryCollector(jobID: job.id, backend: job.snapshot.backendType,
            inherited: resumeCheckpoint?.failureHistory ?? job.cloudDiagnostics?.failureHistory)
        var budgets: [UUID: CloudSegmentBudget] = [:]
        var networkContexts: [UUID: CloudNetworkRecoveryContext] = [:]
        var zeroBasedIndex = 0
        while zeroBasedIndex < segmentManifest.segments.count {
            try Task.checkCancellation()
            let totalSegments = segmentManifest.expectedSegmentCount
            let record = segmentManifest.segments[zeroBasedIndex]
            let segmentIndex = record.segmentIndex
            let audioURL = URL(fileURLWithPath: record.audioPath)
            let transcriptURL = URL(fileURLWithPath: record.outputPath)
            let absoluteStart = record.startSeconds
            let baseProgress = 8.0
                + (Double(zeroBasedIndex) / Double(totalSegments)) * 80.0
            let maxProgress = 8.0
                + (Double(segmentIndex) / Double(totalSegments)) * 80.0
            let segmentLabel = totalSegments > 1
                ? " 第 \(segmentIndex)/\(totalSegments) 段"
                : ""
            let waitingUnit = "waiting|\(segmentIndex)|\(totalSegments)"

            if
                (record.status == .completed
                    || record.status == .completedWithGaps),
                record.completedEventCount == 1,
                record.reusedFromCheckpoint == true,
                (try? TextFileValidator.readNonEmptyUTF8(at: transcriptURL)) != nil
            {
                update(
                    .log(
                        level: "info",
                        message: "［第 \(segmentIndex)/\(totalSegments) 段］沿用已完成檢查點，不重新壓縮、上傳或計費轉錄。"
                    )
                )
                if let metadata = record.cloudMetadata {
                    emitCloudMetadataLog(
                        metadata,
                        segmentIndex: segmentIndex,
                        segmentCount: totalSegments,
                        update: update
                    )
                }
                update(
                    .progress(
                        current: maxProgress,
                        total: 100,
                        unit: "percent|\(segmentIndex)|\(totalSegments)"
                    )
                )
                zeroBasedIndex += 1
                continue
            }

            let rootID = record.rootSegmentID ?? UUID()
            let budget: CloudSegmentBudget
            if let existing = budgets[rootID] { budget = existing }
            else {
                let limit = cloudSegmentBudgetLimit
                    ?? (openAI ? .seconds(900) : GeminiGenerationConfig.segmentBudget(modelID: job.snapshot.requestedModelID))
                budget = CloudSegmentBudget(rootSegmentID: rootID, limit: limit,
                    now: cloudNetworkEnvironment.now, event: { update(.log(level: "info", message: $0)) })
                budgets[rootID] = budget
                update(.log(level: "info", message: "budget created root=\(rootID) limit=\(limit.secondsValue) resumed=\(resumeCheckpoint != nil)；續跑重新計時。"))
            }
            budget.setSegment(index: segmentIndex, depth: record.splitDepth ?? 0)
            let network = networkContexts[rootID] ?? CloudNetworkRecoveryContext(budget: budget, environment: cloudNetworkEnvironment, waitForCleanup: false)
            networkContexts[rootID] = network
            cancellationLock.withLock { activeCloudNetwork = (job.id, network) }
            defer { cancellationLock.withLock { activeCloudNetwork = nil } }
            network.configure(segment: segmentIndex, total: totalSegments,
                completed: segmentManifest.segments.filter { $0.completedEventCount == 1 }.count,
                observer: { update(.networkRecovery($0)) })
            network.service.configure(segment: segmentIndex, total: totalSegments,
                completed: segmentManifest.segments.filter { $0.completedEventCount == 1 }.count,
                observer: { update(.serviceRecovery($0)) })
            let diagnosticCollector = CloudDiagnosticCollector(history: failureHistory,
                rootSegmentID: rootID, segmentIndex: segmentIndex,
                completedSegmentCount: segmentManifest.segments.filter { $0.completedEventCount == 1 }.count,
                budget: budget, network: network)
            diagnosticCollector.setModel(job.snapshot.requestedModelID)
            let preparationStart = ContinuousClock.now
            var preparationSeconds: Double?
            var cloudSeconds: Double?
            func captureFailure(_ error: Error, outcome: CloudSegmentDiagnostic.Outcome) {
                let diagnostic = diagnosticCollector.failure(error, stage: .init(rawValue: budget.stage) ?? .unknown)
                segmentManifest.segments[segmentIndex - 1].diagnostic = diagnosticCollector.snapshot(
                    start: record.startSeconds, end: record.endSeconds, outcome: outcome,
                    preparation: preparationSeconds ?? preparationStart.duration(to: .now).secondsValue, cloud: cloudSeconds)
                segmentManifest.segments[segmentIndex - 1].diagnostic?.failure = diagnostic
            }
            defer {
                segmentManifest.failureHistory = failureHistory.snapshot()
                segmentManifest.networkRecovery = network.snapshot()
                segmentManifest.serviceRecovery = network.service.snapshot
                try? writeSegmentManifest(segmentManifest, to: segmentManifestURL)
            }
            do {
                try budget.checkRemaining(stage: "extract")
                currentStage.set(.convertingAudio)
                update(.stage(.convertingAudio))
                update(
                    .progress(
                        current: baseProgress,
                        total: 100,
                        unit: "preparing|\(segmentIndex)|\(totalSegments)"
                    )
                )
                update(
                    .log(
                        level: "info",
                        message: totalSegments > 1
                            ? "［第 \(segmentIndex)/\(totalSegments) 段］正在截取並壓縮音訊。"
                            : "正在壓縮音訊為 16kHz 單聲道 MP3 以傳送至 \(serviceDisplay)。"
                    )
                )

                try await budget.withDeadline(stage: "extract") { [self] in
                if totalSegments == 1, job.sourceSlice == nil, !openAI {
                    try await ffmpegService.compressForCloud(
                        sourceURL: sourceURL,
                        destinationURL: audioURL,
                        duration: metadata.duration
                    ) { current, total in
                        let fraction = total > 0
                            ? min(max(current / total, 0), 1)
                            : 0
                        update(
                            .progress(
                                current: baseProgress + fraction * 6.0,
                                total: 100,
                                unit: "preparing|\(segmentIndex)|\(totalSegments)"
                            )
                        )
                    }
                } else {
                    try await ffmpegService.extractSegmentForCloud(
                        sourceURL: sourceURL,
                        destinationURL: audioURL,
                        startSeconds: absoluteStart,
                        durationSeconds: record.durationSeconds
                    )
                }

                }
                let preparedMetadata = try await budget.withDeadline(stage: "probe") { [self] in
                    try await probeService.probe(audioURL)
                }
                guard preparedMetadata.duration
                    <= segmentLimit + 1.0
                else {
                    throw AudioSegmentationError.segmentOutputTooLong(
                        index: segmentIndex,
                        duration: preparedMetadata.duration,
                        maximum: segmentLimit
                    )
                }
                try segmentManifest.mark(
                    segmentIndex: segmentIndex,
                    status: .prepared
                )
                try writeSegmentManifest(segmentManifest, to: segmentManifestURL)

                try Task.checkCancellation()
                currentStage.set(.transcribing)
                update(.stage(.transcribing))
                update(
                    .progress(
                        current: baseProgress,
                        total: 100,
                        unit: waitingUnit
                    )
                )
                update(
                    .log(
                        level: "info",
                        message: "正在由 \(modelDisplay)\(segmentLabel) 忠實轉錄；\(serviceDisplay) 正在處理音訊，完成後會更新進度。"
                    )
                )
                try segmentManifest.mark(
                    segmentIndex: segmentIndex,
                    status: .transcribing
                )
                try writeSegmentManifest(segmentManifest, to: segmentManifestURL)

                preparationSeconds = preparationStart.duration(to: .now).secondsValue
                let cloudStart = ContinuousClock.now
                let result: CloudTranscriptionResult
                do {
                    let recent = carryTerms ? try AstraPriorSegment.terms(segmentManifest.segments, before: zeroBasedIndex,
                                                                          vocabulary:TermParser.merge([job.snapshot.terms])) : []
                    if carryTerms {
                        let refs = AstraPriorSegment.inputs(segmentManifest.segments,before:zeroBasedIndex)
                        segmentManifest.segments[zeroBasedIndex].astraPrior = refs
                    }
                    result = try await CloudDiagnosticContext.$current.withValue(diagnosticCollector) {
                        try await CloudNetworkContext.$current.withValue(network) {
                        try await CloudBudgetContext.$current.withValue(budget) {
                            try budget.checkRemaining(stage: "transcribe")
                            return try await transcribe(
                                audioURL, absoluteStart, record.endSeconds, segmentLabel, speakerRoster, recent
                            )
                        }
                        }
                    }
                } catch {
                    cloudSeconds = cloudStart.duration(to: .now).secondsValue
                    throw error
                }
                cloudSeconds = cloudStart.duration(to: .now).secondsValue
                try budget.checkRemaining(stage: "validate")
                let contractText = try OutputContractValidator.validate(
                    text: result.text,
                    path: transcriptURL.path,
                    canonicalPrompt: validationPrompt,
                    terms: validationTerms,
                    recordingContextBlock: validationContext
                )
                let checked = openAI
                    ? TranscriptTimestampResult(text: contractText, review: result.timestampReview ?? .init(disposition: .unchanged, issues: []))
                    : TranscriptTimestampValidator.validate(text: contractText,
                    startSeconds: record.startSeconds, endSeconds: record.endSeconds)
                let validatedText = checked.text
                segmentManifest.segments[segmentIndex - 1].diagnostic = diagnosticCollector.snapshot(
                    start: record.startSeconds, end: record.endSeconds, outcome: .completed,
                    preparation: preparationSeconds, cloud: cloudSeconds, review: checked.review)
                if checked.review.needsReview {
                    update(.warning(code: "timestamp_review", message: "第 \(segmentIndex) 段的段內時間待核對；全文保留，已改標實際音訊範圍。"))
                } else if checked.review.disposition == .boundsCorrected {
                    update(.log(level: "info", message: "第 \(segmentIndex) 段的時間標記已校正至實際音訊起訖。"))
                }
                if !openAI {
                    speakerRoster.observe(transcript: validatedText, segmentIndex: segmentIndex, knownTerms: job.snapshot.terms)
                }
                try budget.commit {
                try AtomicFileWriter.writeText(validatedText, to: transcriptURL)
                segmentManifest.segments[segmentIndex - 1].transcriptHash = try FileIntegrity.sha256(of: transcriptURL)
                if let segmentTurns = result.astraTurns {
                    guard segmentTurns.isValid(for: validatedText) else {
                        throw OpenAIError.invalid
                    }
                    let turnsURL = segmentManifest.segments[segmentIndex - 1].turnsPath
                        .map { URL(fileURLWithPath: $0) }
                        ?? segmentsDirectory.appendingPathComponent(
                            String(format: "segment-%04d.turns.json", segmentIndex)
                        )
                    try Self.writePrivateJSON(segmentTurns, to: turnsURL)
                    segmentManifest.segments[segmentIndex - 1].turnsPath = turnsURL.path
                    segmentManifest.segments[segmentIndex - 1].turnsHash = try FileIntegrity.sha256(of: turnsURL)
                } else {
                    segmentManifest.segments[segmentIndex - 1].turnsPath = nil
                    segmentManifest.segments[segmentIndex - 1].turnsHash = nil
                }
                let absorbedDiscarded = pendingDiscardedByRoot.removeValue(forKey: rootID)
                let recordedMetadata = result.metadata.withDiscardedTruncatedEntries(
                    absorbedDiscarded
                )
                segmentManifest.segments[segmentIndex - 1].cloudMetadata =
                    recordedMetadata
                segmentManifest.pendingDiscardedByRoot = encodedPendingDiscarded(pendingDiscardedByRoot)
                segmentManifest.speakerRoster = speakerRoster
                try segmentManifest.mark(
                    segmentIndex: segmentIndex,
                    status: .completed,
                    completedEventCount: 1
                )
                try writeSegmentManifest(segmentManifest, to: segmentManifestURL)
                }
                emitCloudMetadataLog(
                    result.metadata,
                    segmentIndex: segmentIndex,
                    segmentCount: totalSegments,
                    update: update
                )

                let checkpointStatus = NSError(
                    domain: "RecordToText.CloudCheckpoint",
                    code: 0,
                    userInfo: [
                        NSLocalizedDescriptionKey:
                            "工作仍在進行；此檔為已完成片段的自動檢查點。"
                    ]
                )
                try writePartialTranscript(
                    from: segmentManifestURL,
                    error: checkpointStatus,
                    to: workingDirectory
                )
                update(
                    .progress(
                        current: maxProgress,
                        total: 100,
                        unit: "percent|\(segmentIndex)|\(totalSegments)"
                    )
                )
                zeroBasedIndex += 1
            } catch let truncation as CloudOutputTruncatedError {
                diagnosticCollector.recordDiscardedUsage(truncation.usage)
                let truncatedModel = truncation.effectiveModelID
                    ?? diagnosticCollector.currentModelID
                    ?? job.snapshot.requestedModelID
                if let truncatedUsage = truncation.usage {
                    pendingDiscardedByRoot[rootID] = CloudTranscriptionMetadata.mergedDiscardedEntries(
                        pendingDiscardedByRoot[rootID],
                        [CloudDiscardedModelUsage(modelID: truncatedModel, usage: truncatedUsage)]
                    )
                    segmentManifest.pendingDiscardedByRoot = encodedPendingDiscarded(pendingDiscardedByRoot)
                }
                do {
                try budget.checkRemaining(stage: "split")
                let partialURL = URL(
                    fileURLWithPath: record.outputPath + ".partial.txt"
                )
                try? AtomicFileWriter.writeText(
                    truncation.partialText,
                    to: partialURL
                )

                let boundaryOffset = try await budget.withDeadline(stage: "split") { [self] in
                    try await adaptiveCloudSplitBoundary(
                    for: record, openAI: openAI,
                    silenceAware: openAI || job.snapshot.silenceAwareCloudSegmentation,
                    silenceAnalysisCache: silenceAnalysisCache,
                    update: update
                )
                }
                try budget.checkRemaining(stage: "split")
                if let boundaryOffset, !openAI || (boundaryOffset >= 30 && record.durationSeconds - boundaryOffset >= 30),
                   let children = Self.adaptiveCloudChildRecords(
                       for: record,
                       boundaryOffset: boundaryOffset,
                       segmentsDirectory: segmentsDirectory
                   )
                {
                    let diagnostic = diagnosticCollector.snapshot(start: record.startSeconds,
                        end: record.endSeconds, outcome: .split, preparation: preparationSeconds, cloud: cloudSeconds)
                    segmentManifest.discardedDiagnostics = (segmentManifest.discardedDiagnostics ?? []) + [diagnostic]
                    try segmentManifest.replaceSegment(
                        segmentIndex: segmentIndex,
                        with: children
                    )
                    try writeSegmentManifest(
                        segmentManifest,
                        to: segmentManifestURL
                    )
                    try? fileManager.removeItem(at: audioURL)
                    try? fileManager.removeItem(at: transcriptURL)
                    try? fileManager.removeItem(at: partialURL)
                    if let parentTurnsPath = record.turnsPath {
                        try? fileManager.removeItem(atPath: parentTurnsPath)
                    }
                    let boundary = record.startSeconds + boundaryOffset
                    update(
                        .warning(
                            code: "cloud_segment_split_max_tokens",
                            message: String(
                                format:
                                    openAI ? "第 %d 段達音訊或輸出上限，已捨棄未完成稿並在 %.1f 秒處切成兩段重試；目前共 %d 段。"
                                        : "第 %d 段達輸出上限，已捨棄截斷稿並在 %.1f 秒處切成兩段重試；目前共 %d 段。",
                                segmentIndex,
                                boundary,
                                segmentManifest.expectedSegmentCount
                            )
                        )
                    )
                    continue
                }

                let terminalError = CloudOutputTruncatedError(
                    partialText: truncation.partialText,
                    finishMessage: truncation.finishMessage,
                    localDetail: String(format:
                            "已停止自動重試：目前片段 %.1f 秒、切分深度 %d；最多切分 %d 層，子段不得短於 %.0f 秒。",
                            record.durationSeconds, record.splitDepth ?? 0,
                            CloudAdaptiveSegmentPlanner.productionMaximumSplitDepth,
                            cloudAdaptiveMinimumChildDuration),
                    usage: truncation.usage,
                    effectiveModelID: truncatedModel
                )
                captureFailure(terminalError, outcome: .failed)
                try? segmentManifest.mark(
                    segmentIndex: segmentIndex,
                    status: .failed,
                    failureMessage: terminalError.localizedDescription
                )
                try? writeSegmentManifest(
                    segmentManifest,
                    to: segmentManifestURL
                )
                try? writePartialTranscript(
                    from: segmentManifestURL,
                    error: terminalError,
                    to: workingDirectory
                )
                if openAI { throw OpenAIError.size }
                throw CloudSegmentExecutionError(segmentIndex: segmentIndex, segmentCount: totalSegments,
                    underlying: terminalError, diagnostic: CloudFailureDiagnostic.classify(terminalError, stage: .split))
                } catch let error as CloudSegmentDeadlineExceeded {
                    captureFailure(error, outcome: .deadlineExceeded)
                    segmentManifest.segments[segmentIndex - 1].deadlineReason = error.stage
                    try? segmentManifest.mark(segmentIndex: segmentIndex, status: .failed, failureMessage: error.localizedDescription)
                    try? writeSegmentManifest(segmentManifest, to: segmentManifestURL)
                    update(.log(level: "warning", message: "deadline exhausted root=\(rootID) stage=\(error.stage)；停止切段。"))
                    throw error
                } catch {
                    captureFailure(error, outcome: .failed)
                    try? segmentManifest.mark(segmentIndex: segmentIndex, status: .failed, failureMessage: error.localizedDescription)
                    throw error
                }
            } catch let error as CloudSegmentDeadlineExceeded {
                let terminal: Error
                if network.service.isRecovering { terminal = network.service.exhausted(.rootDeadline) }
                else if network.isWaiting || network.lastFailure != nil { terminal = network.exhausted(.rootDeadline) }
                else { terminal = error }
                captureFailure(terminal, outcome: .deadlineExceeded)
                segmentManifest.segments[segmentIndex - 1].deadlineReason = error.stage
                try? segmentManifest.mark(segmentIndex: segmentIndex, status: .failed, failureMessage: error.localizedDescription)
                try? writeSegmentManifest(segmentManifest, to: segmentManifestURL)
                update(.log(level: "warning", message: "deadline exhausted root=\(rootID) stage=\(error.stage) elapsed=\(error.elapsedSeconds) cancel requested; local completion gate closed"))
                throw terminal
            } catch is CancellationError {
                captureFailure(CancellationError(), outcome: .cancelled)
                try? segmentManifest.mark(
                    segmentIndex: segmentIndex,
                    status: .failed,
                    failureMessage: "使用者取消工作。"
                )
                try? writeSegmentManifest(segmentManifest, to: segmentManifestURL)
                throw CancellationError()
            } catch let cause {
                // Keep one typed reason for the event, checkpoint and UI. A
                // dispatched OpenAI POST is never retried by network recovery.
                let error: Error
                if openAI, let uncertain = cause as? OpenAIResultUnknown {
                    network.noteFailure(uncertain.diagnostic, generation: true)
                    error = network.exhausted(.resultUnknown)
                } else {
                    error = cause
                }
                captureFailure(error, outcome: Self.isExplicitGoogleSafetyBlock(error) ? .blocked : .failed)
                if Self.isExplicitGoogleSafetyBlock(error) {
                    segmentManifest.segments[segmentIndex - 1].diagnostic = diagnosticCollector.snapshot(
                        start: record.startSeconds, end: record.endSeconds, outcome: .blocked,
                        preparation: preparationSeconds, cloud: cloudSeconds)
                    try? segmentManifest.mark(
                        segmentIndex: segmentIndex,
                        status: .blockedBySafety,
                        failureMessage: error.localizedDescription
                    )
                    try? writeSegmentManifest(
                        segmentManifest,
                        to: segmentManifestURL
                    )
                    update(
                        .warning(
                            code: "cloud_segment_blocked_by_safety",
                            message: "第 \(segmentIndex)/\(totalSegments) 段遭 Google 內容安全政策攔截；已標記為未完成並繼續處理後續片段。"
                        )
                    )
                    update(
                        .progress(
                            current: maxProgress,
                            total: 100,
                            unit: "percent|\(segmentIndex)|\(totalSegments)"
                        )
                    )
                    zeroBasedIndex += 1
                    continue
                }
                try? segmentManifest.mark(
                    segmentIndex: segmentIndex,
                    status: .failed,
                    failureMessage: error.localizedDescription
                )
                try? writeSegmentManifest(segmentManifest, to: segmentManifestURL)
                try? writePartialTranscript(
                    from: segmentManifestURL,
                    error: error,
                    to: workingDirectory
                )
                if openAI { throw error }
                throw CloudSegmentExecutionError(segmentIndex: segmentIndex, segmentCount: totalSegments,
                    underlying: error, diagnostic: CloudFailureDiagnostic.classify(error,
                        stage: .init(rawValue: budget.stage) ?? .unknown))
            }
        }

        let postprocessingStart = ContinuousClock.now
        let mergeableSegments = try segmentManifest
            .validatedSegmentsAllowingSafetyBlocks()
        let blockedSegments = mergeableSegments.filter {
            $0.status == .blockedBySafety
        }
        let completedSegmentTexts = try mergeableSegments.map { record in
            if record.status == .blockedBySafety {
                return Self.cloudSafetyGapMarker(for: record)
            }
            return try OutputContractValidator.readTranscript(
                at: URL(fileURLWithPath: record.outputPath),
                canonicalPrompt: validationPrompt, terms: validationTerms,
                recordingContextBlock: validationContext
            )
        }
        guard mergeableSegments.contains(where: { $0.status == .completed || $0.status == .completedWithGaps }),
              completedSegmentTexts.contains(where: TranscriptBody.containsSpeech) else { throw LocalMergeError.noSpeechContent }
        var segmentMetadata = mergeableSegments.compactMap(\.cloudMetadata)
        let astraTurnSegments = (isAstraDeep && finalizeTranscript == nil && blockedSegments.isEmpty)
            ? try Self.loadAllAstraSegmentTurns(
                segments: mergeableSegments,
                texts: completedSegmentTexts
            )
            : nil

        let finalTranscribedText: String
        let turnIndex: AstraTurnIndex?
        if let astraTurnSegments {
            try Task.checkCancellation()
            currentStage.set(.convertingTraditionalChinese)
            update(.stage(.convertingTraditionalChinese))
            update(
                .progress(
                    current: 100,
                    total: 100,
                    unit: "postprocessing|\(mergeableSegments.count)|\(mergeableSegments.count)"
                )
            )
            update(
                .log(
                    level: "info",
                    message: "正在以 OpenCC 校正台灣繁體字形（保護既有繁體選字並保留原始用詞）。"
                )
            )
            let assembled = try await convertAndAssembleAstraTurns(
                job: job,
                segments: astraTurnSegments,
                cloudRawURL: cloudRawURL,
                cloudTraditionalURL: cloudTraditionalURL,
                validationPrompt: validationPrompt,
                validationTerms: validationTerms,
                validationContext: validationContext
            )
            finalTranscribedText = assembled.text
            turnIndex = assembled.index
        } else {
            let mergedText: String
            if let finalizeTranscript {
                let finalized = await finalizeTranscript(completedSegmentTexts)
                mergedText = finalized.text
                if let summaryMetadata = finalized.summaryMetadata {
                    segmentMetadata.append(summaryMetadata)
                }
            } else {
                mergedText = completedSegmentTexts.joined(separator: "\n\n")
            }

            let validatedRaw = try OutputContractValidator.validate(
                text: mergedText,
                path: cloudRawURL.path,
                canonicalPrompt: validationPrompt,
                terms: validationTerms,
                recordingContextBlock: validationContext
            )
            try AtomicFileWriter.writeText(validatedRaw, to: cloudRawURL)

            try Task.checkCancellation()
            currentStage.set(.convertingTraditionalChinese)
            update(.stage(.convertingTraditionalChinese))

            update(
                .progress(
                    current: 100,
                    total: 100,
                    unit: "postprocessing|\(mergeableSegments.count)|\(mergeableSegments.count)"
                )
            )
            update(
                .log(
                    level: "info",
                    message: "正在以 OpenCC 校正台灣繁體字形（保護既有繁體選字並保留原始用詞）。"
                )
            )
            try await openCCService.convert(
                sourceURL: cloudRawURL,
                destinationURL: cloudTraditionalURL,
                mode: .traditionalAwareTaiwan
            )
            finalTranscribedText = try OutputContractValidator.readTranscript(
                at: cloudTraditionalURL,
                canonicalPrompt: validationPrompt,
                terms: validationTerms,
                recordingContextBlock: validationContext
            )
            turnIndex = nil
        }

        try Task.checkCancellation()
        currentStage.set(.writingOutput)
        update(.stage(.writingOutput))
        update(
            .progress(
                current: 100,
                total: 100,
                unit: "postprocessing|\(mergeableSegments.count)|\(mergeableSegments.count)"
            )
        )

        var gapRecoveryDirectory: URL?
        if !blockedSegments.isEmpty {
            let blockedIndices = blockedSegments.map(\.segmentIndex)
            let hasReusableTranscript = mergeableSegments.contains {
                $0.status == .completed || $0.status == .completedWithGaps
            }
            if hasReusableTranscript {
                let recoveryDirectory = paths.tempRecovery.appendingPathComponent(
                    job.id.uuidString,
                    isDirectory: true
                )
                do {
                    gapRecoveryDirectory = try preserveCloudRecoveryData(
                        job: job,
                        stage: .transcribing,
                        error: CloudSafetyGapSummaryError(
                            segmentIndices: blockedIndices
                        ),
                        segmentManifestURL: segmentManifestURL,
                        recoveryDirectory: recoveryDirectory
                    )
                } catch {
                    update(
                        .warning(
                            code: "cloud_gap_recovery_incomplete",
                            message: "其餘片段已產生輸出，但無法保存「只重送未完成片段」的檢查點：\(error.localizedDescription)"
                        )
                    )
                }
            }
        }

        update(
            .progress(
                current: 100,
                total: 100,
                unit: "postprocessing|\(mergeableSegments.count)|\(mergeableSegments.count)"
            )
        )
        let cloudDiagnostics = CloudJobDiagnostics(audioDurationSeconds: metadata.duration,
            segments: (segmentManifest.discardedDiagnostics ?? []) + mergeableSegments.compactMap(\.diagnostic),
            postprocessingSeconds: postprocessingStart.duration(to: .now).secondsValue,
            failureHistory: failureHistory.snapshot())
        _ = try await LocalSourceVerification.confirmUnchanged(sourceURL: job.sourceURL, expectedSHA256: verified.sha256)
        let evidence = TranscriptEvidence(source: verified, text: finalTranscribedText, job: job, duration: metadata.duration)
        try Task.checkCancellation()
        if let turnIndex {
            if turnIndex.outputSHA256 == evidence.outputHash {
                do {
                    try AstraTurnIndexStore(paths: paths).save(turnIndex)
                } catch {
                    update(
                        .warning(
                            code: "astra_turn_index_write_failed",
                            message: "正式逐字稿將正常寫出，但無法保存閱讀版索引：\(error.localizedDescription)"
                        )
                    )
                }
            } else {
                update(
                    .warning(
                        code: "astra_turn_index_hash_mismatch",
                        message: "正式逐字稿將正常寫出，但閱讀版索引雜湊不一致而略過寫入。"
                    )
                )
            }
        }
        let finalOutputURL = try writeUniqueText(
            finalTranscribedText,
            sourceURL: job.sourceURL,
            directory: outputDirectory,
            suffix: outputSuffix(
                job.snapshot.outputFilenameSuffix,
                sourceSlice: job.sourceSlice
            ),
            publicationJob: job,
            publicationResult: { .init(outputURL: $0, rawOutputURL: nil, duration: Date().timeIntervalSince(startedAt), containsSkippedAudio: !blockedSegments.isEmpty, cloudSegmentMetadata: segmentMetadata, incompleteCloudSegmentIndices: blockedSegments.map(\.segmentIndex), recoveryDirectory: gapRecoveryDirectory, cloudDiagnostics: cloudDiagnostics, evidence: evidence) }
        )

        return PipelineResult(
            outputURL: finalOutputURL,
            rawOutputURL: nil,
            duration: Date().timeIntervalSince(startedAt),
            containsSkippedAudio: !blockedSegments.isEmpty,
            cloudSegmentMetadata: segmentMetadata,
            incompleteCloudSegmentIndices: blockedSegments.map(\.segmentIndex),
            recoveryDirectory: gapRecoveryDirectory,
            cloudDiagnostics: cloudDiagnostics, evidence: evidence
        )
    }

    private static func writePrivateJSON<T: Encodable>(_ value: T, to url: URL) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        let data = try encoder.encode(value)
        try AtomicFileWriter.write(data, to: url)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
    }

    private static func loadAllAstraSegmentTurns(
        segments: [AudioSegmentRecord],
        texts: [String]
    ) throws -> [(segment: AstraSegmentTurns, text: String)]? {
        guard segments.count == texts.count, !segments.isEmpty else {
            return nil
        }
        if segments.contains(where: { $0.turnsPath == nil && $0.turnsHash == nil }) {
            return nil
        }
        var loaded: [(segment: AstraSegmentTurns, text: String)] = []
        loaded.reserveCapacity(segments.count)
        for (record, text) in zip(segments, texts) {
            guard let rawPath = record.turnsPath,
                  let expectedHash = record.turnsHash else {
                throw OpenAIError.invalid
            }
            let turnsURL = URL(fileURLWithPath: rawPath)
            guard let values = try? turnsURL.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey]),
                  values.isRegularFile == true,
                  values.isSymbolicLink == false else {
                throw OpenAIError.invalid
            }
            let data = try Data(contentsOf: turnsURL)
            let actualHash = SHA256.hash(data: data)
                .map { String(format: "%02x", $0) }
                .joined()
            guard actualHash == expectedHash else {
                throw OpenAIError.invalid
            }
            let decoded = try JSONDecoder().decode(AstraSegmentTurns.self, from: data)
            let expectedBounds = AudioRange(
                Int((record.startSeconds * 1000).rounded()),
                Int((record.endSeconds * 1000).rounded())
            )
            guard decoded.bounds == expectedBounds, decoded.isValid(for: text) else {
                throw OpenAIError.invalid
            }
            loaded.append((decoded, text))
        }
        return loaded
    }

    private func convertAndAssembleAstraTurns(
        job: TranscriptionJob,
        segments: [(segment: AstraSegmentTurns, text: String)],
        cloudRawURL: URL,
        cloudTraditionalURL: URL,
        validationPrompt: String,
        validationTerms: [String],
        validationContext: String
    ) async throws -> (text: String, index: AstraTurnIndex) {
        var rawBodies: [String] = []
        var counts: [Int] = []
        counts.reserveCapacity(segments.count)
        for item in segments {
            guard let bodies = item.segment.bodies(in: item.text), !bodies.isEmpty else {
                throw OpenAIError.invalid
            }
            rawBodies.append(contentsOf: bodies)
            counts.append(bodies.count)
        }
        guard !rawBodies.isEmpty else {
            throw LocalMergeError.noSpeechContent
        }

        var marker = "<<<RTT_ASTRA_TURN_\(UUID().uuidString)>>>"
        while rawBodies.contains(where: { $0.contains(marker) }) {
            marker = "<<<RTT_ASTRA_TURN_\(UUID().uuidString)>>>"
        }
        let sentinel = "\n\(marker)\n"
        try AtomicFileWriter.writeText(rawBodies.joined(separator: sentinel), to: cloudRawURL)
        try await openCCService.convert(
            sourceURL: cloudRawURL,
            destinationURL: cloudTraditionalURL,
            mode: .traditionalAwareTaiwan
        )
        let convertedJoined = AstraTurnFormatter.normalizeLF(
            try TextFileValidator.readNonEmptyUTF8(at: cloudTraditionalURL)
        )
        let convertedBodies = convertedJoined.components(separatedBy: sentinel)
        guard convertedBodies.count == rawBodies.count else {
            throw OpenAIError.invalid
        }
        for body in convertedBodies {
            _ = try OutputContractValidator.validate(
                text: body,
                path: cloudTraditionalURL.path,
                canonicalPrompt: job.snapshot.openAI.profile.instructions,
                terms: validationTerms,
                recordingContextBlock: validationContext
            )
        }

        var cursor = 0
        var assembledInput: [(segment: AstraSegmentTurns, bodies: [String])] = []
        assembledInput.reserveCapacity(segments.count)
        for (item, count) in zip(segments, counts) {
            let slice = Array(convertedBodies[cursor..<(cursor + count)])
            cursor += count
            assembledInput.append((item.segment, slice))
        }
        let assembled = try AstraTurnFormatter.assembleDocument(
            jobID: job.id,
            contract: job.snapshot.outputContract,
            segments: assembledInput
        )
        _ = try OutputContractValidator.validate(
            text: assembled.text,
            path: cloudTraditionalURL.path,
            canonicalPrompt: validationPrompt,
            terms: validationTerms,
            recordingContextBlock: validationContext
        )
        return assembled
    }

    private func emitCloudMetadataLog(
        _ metadata: CloudTranscriptionMetadata,
        segmentIndex: Int,
        segmentCount: Int,
        update: (PipelineUpdate) -> Void
    ) {
        var details = [
            "第 \(segmentIndex)/\(segmentCount) 段實際模型 \(metadata.effectiveModelID)"
        ]
        if let version = metadata.modelVersion, !version.isEmpty {
            details.append("版本 \(version)")
        }
        if let responseID = metadata.responseID, !responseID.isEmpty {
            details.append("response \(responseID)")
        }
        if metadata.retryCount > 0 {
            details.append("重試 \(metadata.retryCount) 次")
        }
        if let usage = metadata.usage {
            if let total = usage.totalTokenCount {
                details.append("總 token \(total)")
            }
            if let thoughts = usage.thoughtsTokenCount {
                details.append("thinking token \(thoughts)")
            }
        }
        if let latency = metadata.latencySeconds {
            details.append(String(format: "API %.1f 秒", latency))
        }
        update(.log(level: "info", message: details.joined(separator: "；") + "。"))

        if metadata.usedFallback {
            update(
                .warning(
                    code: "cloud_model_fallback_used",
                    message: "本段要求 \(metadata.requestedModelID)，實際由 \(metadata.effectiveModelID) 完成。\(metadata.fallbackReason ?? "")"
                )
            )
        }
    }

    private func writeUniqueText(
        _ text: String,
        sourceURL: URL,
        directory: URL,
        suffix: String,
        publicationJob: TranscriptionJob? = nil,
        publicationResult: ((URL) -> PipelineResult)? = nil
    ) throws -> URL {
        while true {
            let candidate = OutputNameBuilder.availableOutputURL(
                sourceURL: sourceURL,
                directory: directory,
                suffix: suffix
            )
            do {
                if let publicationJob, let publicationResult {
                    try OutputPublicationStore(paths: paths).prepare(job: publicationJob, result: publicationResult(candidate), text: text)
                }
                try AtomicFileWriter.writeTextNew(text, to: candidate)
                return candidate
            } catch AtomicFileWriterError.destinationExists {
                continue
            }
        }
    }

    private func forward(
        event: HelperEvent,
        suppressProgress: Bool = false,
        update: @escaping (PipelineUpdate) -> Void
    ) {
        switch event.type {
        case "stage":
            if let value = event.value, let stage = helperStage(value) {
                update(.stage(stage))
            }
        case "progress":
            if
                !suppressProgress,
                let current = event.current,
                let total = event.total,
                let unit = event.unit
            {
                update(.progress(current: current, total: total, unit: unit))
            }
        case "log":
            update(
                .log(
                    level: event.level ?? "info",
                    message: event.message ?? ""
                )
            )
        case "warning":
            update(
                .warning(
                    code: event.code ?? "helper_warning",
                    message: event.message ?? "Helper 回報警告。"
                )
            )
        case "heartbeat":
            update(.log(level: "heartbeat", message: event.message ?? "ASR 執行中"))
        default:
            break
        }
    }

    /// Maps segment-local progress into a continuous 0…100% job bar.
    ///
    /// Budget: 0–5% conversion, 5–95% ASR (split evenly across segments),
    /// 95–100% traditional conversion and write. Starting segment N uses
    /// completed (N-1) segments so the bar is never full at the start of
    /// the final segment.
    private func overallProgress(
        segmentIndex: Int,
        segmentCount: Int,
        withinSegment: Double,
        requiresSplitting: Bool
    ) -> PipelineUpdate {
        let count = max(segmentCount, 1)
        let within = min(max(withinSegment, 0), 1)
        let asrStart = 5.0
        let asrSpan = 90.0
        let segmentSpan = asrSpan / Double(count)
        let completedSegments = Double(max(segmentIndex - 1, 0))
        let current = asrStart + (completedSegments + within) * segmentSpan
        let unit: String
        if requiresSplitting {
            unit = "percent|\(segmentIndex)|\(count)"
        } else {
            unit = "percent"
        }
        return .progress(
            current: min(max(current, 0), 95),
            total: 100,
            unit: unit
        )
    }
}

/// Thread-safe holder for in-segment progress while helper events arrive.
private final class SegmentProgressBox: @unchecked Sendable {
    private let lock = NSLock()
    private var storage = 0.0

    var value: Double {
        get { lock.withLock { storage } }
        set { lock.withLock { storage = newValue } }
    }
}

extension TranscriptionEngine {
    private func writeSegmentManifest(
        _ manifest: AudioSegmentManifest,
        to destinationURL: URL
    ) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        try AtomicFileWriter.write(
            try encoder.encode(manifest),
            to: destinationURL
        )
    }

    private func helperStage(_ value: String) -> TranscriptionStage? {
        switch value {
        case "validating":
            return .validating
        case "preparing_runtime":
            return .preparingRuntime
        case "downloading_model":
            return .downloadingModel
        case "loading_model":
            return .loadingModel
        case "transcribing":
            return .transcribing
        default:
            return nil
        }
    }

    private func preserveRecoveryData(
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
        try fileManager.setAttributes(
            [.posixPermissions: 0o700],
            ofItemAtPath: recoveryDirectory.path
        )

        let recoveredWAV = recoveryDirectory.appendingPathComponent("normalized.wav")
        if fileManager.fileExists(atPath: recoveredWAV.path) {
            try fileManager.removeItem(at: recoveredWAV)
        }
        try fileManager.moveItem(at: normalizedAudioURL, to: recoveredWAV)

        if fileManager.fileExists(atPath: segmentManifestURL.path) {
            let recoveredManifest = recoveryDirectory.appendingPathComponent(
                "segment-manifest.json"
            )
            if fileManager.fileExists(atPath: recoveredManifest.path) {
                try fileManager.removeItem(at: recoveredManifest)
            }
            try fileManager.copyItem(
                at: segmentManifestURL,
                to: recoveredManifest
            )
        }

        try writePartialTranscript(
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

    func preserveCloudRecoveryData(
        job: TranscriptionJob,
        stage: TranscriptionStage,
        error: Error,
        segmentManifestURL: URL,
        recoveryDirectory: URL
    ) throws -> URL {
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

        let fileManager = FileManager.default
        try fileManager.createDirectory(
            at: recoveryDirectory,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )
        try fileManager.setAttributes(
            [.posixPermissions: 0o700],
            ofItemAtPath: recoveryDirectory.path
        )
        let staleNormalizedAudio = recoveryDirectory.appendingPathComponent(
            RecoveryScanner.normalizedWAVFileName
        )
        if fileManager.fileExists(atPath: staleNormalizedAudio.path) {
            try fileManager.removeItem(at: staleNormalizedAudio)
        }

        // 先從工作區中的 completed segment 輸出建立人可讀的救援稿，
        // 再由外層 defer 清除工作區，避免已付費完成的片段隨失敗消失。
        let recoveredPartial = recoveryDirectory.appendingPathComponent(
            RecoveryScanner.partialTranscriptFileName
        )
        if fileManager.fileExists(atPath: recoveredPartial.path) {
            try fileManager.removeItem(at: recoveredPartial)
        }
        try writePartialTranscript(
            from: segmentManifestURL,
            error: error,
            to: recoveryDirectory
        )

        let sourceManifestData = try Data(contentsOf: segmentManifestURL)
        let sourceManifest = try JSONDecoder().decode(
            AudioSegmentManifest.self,
            from: sourceManifestData
        )
        let recoveredSegments = recoveryDirectory.appendingPathComponent(
            RecoveryScanner.segmentsDirectoryName,
            isDirectory: true
        )
        if fileManager.fileExists(atPath: recoveredSegments.path) {
            try fileManager.removeItem(at: recoveredSegments)
        }
        try fileManager.createDirectory(
            at: recoveredSegments,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )

        // Recovery keeps only completed text. MP3 segments are intentionally
        // excluded because the original sourcePath can recreate them and audio
        // retention would unnecessarily duplicate sensitive data.
        var recoveredRecords: [AudioSegmentRecord] = []
        for sourceRecord in sourceManifest.segments {
            let transcriptName = String(
                format: "segment-%04d.txt",
                sourceRecord.segmentIndex
            )
            let recoveredTranscript = recoveredSegments.appendingPathComponent(
                transcriptName
            )
            let sourceTranscript = URL(fileURLWithPath: sourceRecord.outputPath)
            if fileManager.fileExists(atPath: sourceTranscript.path) {
                try fileManager.copyItem(
                    at: sourceTranscript,
                    to: recoveredTranscript
                )
            }
            var recoveredTurnsPath: String?
            var recoveredTurnsHash: String?
            if let sourceTurnsPath = sourceRecord.turnsPath,
               let sourceTurnsHash = sourceRecord.turnsHash {
                let sourceTurns = URL(fileURLWithPath: sourceTurnsPath)
                if fileManager.fileExists(atPath: sourceTurns.path) {
                    let turnsName = String(
                        format: "segment-%04d.turns.json",
                        sourceRecord.segmentIndex
                    )
                    let recoveredTurns = recoveredSegments.appendingPathComponent(turnsName)
                    try fileManager.copyItem(at: sourceTurns, to: recoveredTurns)
                    try? fileManager.setAttributes(
                        [.posixPermissions: 0o600],
                        ofItemAtPath: recoveredTurns.path
                    )
                    recoveredTurnsPath = recoveredTurns.path
                    recoveredTurnsHash = sourceTurnsHash
                }
            }
            recoveredRecords.append(
                AudioSegmentRecord(
                    segmentIndex: sourceRecord.segmentIndex,
                    segmentCount: sourceRecord.segmentCount,
                    startSeconds: sourceRecord.startSeconds,
                    endSeconds: sourceRecord.endSeconds,
                    audioPath: "",
                    outputPath: recoveredTranscript.path,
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
            )
        }

        for i in recoveredRecords.indices {
            recoveredRecords[i].transcriptHash = sourceManifest.segments[i].transcriptHash
            recoveredRecords[i].astraPrior = sourceManifest.segments[i].astraPrior
        }
        var recoveredManifestValue = AudioSegmentManifest(
            schemaVersion: sourceManifest.schemaVersion,
            jobID: sourceManifest.jobID,
            sourceDurationSeconds: sourceManifest.sourceDurationSeconds,
            maximumSegmentDurationSeconds:
                sourceManifest.maximumSegmentDurationSeconds,
            expectedSegmentCount: sourceManifest.expectedSegmentCount,
            segments: recoveredRecords,
            speakerRoster: sourceManifest.speakerRoster
        )
        recoveredManifestValue.origin = sourceManifest.origin
        recoveredManifestValue.discardedDiagnostics = sourceManifest.discardedDiagnostics
        recoveredManifestValue.failureHistory = sourceManifest.failureHistory
        recoveredManifestValue.networkRecovery = sourceManifest.networkRecovery
        recoveredManifestValue.serviceRecovery = sourceManifest.serviceRecovery
        recoveredManifestValue.pendingDiscardedByRoot = sourceManifest.pendingDiscardedByRoot
        let recoveredManifest = recoveryDirectory.appendingPathComponent(
            RecoveryScanner.segmentManifestFileName
        )
        try writeSegmentManifest(recoveredManifestValue, to: recoveredManifest)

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
            to: recoveryDirectory.appendingPathComponent(
                RecoveryScanner.recoveryJSONFileName
            )
        )
        return recoveryDirectory
    }

    private func writePartialTranscript(
        from manifestURL: URL,
        error: Error,
        to recoveryDirectory: URL
    ) throws {
        guard
            let data = try? Data(contentsOf: manifestURL),
            let manifest = try? JSONDecoder().decode(
                AudioSegmentManifest.self,
                from: data
            )
        else {
            return
        }

        var sections: [String] = []
        let fileManager = FileManager.default
        for segment in manifest.segments.sorted(by: {
            $0.segmentIndex < $1.segmentIndex
        }) {
            let outputURL = URL(fileURLWithPath: segment.outputPath)
            let partialURL = URL(
                fileURLWithPath: segment.outputPath + ".partial.txt"
            )
            let outputText = fileManager.fileExists(atPath: outputURL.path)
                ? try? TextFileValidator.readNonEmptyUTF8(at: outputURL)
                : nil
            let partialText = fileManager.fileExists(atPath: partialURL.path)
                ? try? TextFileValidator.readNonEmptyUTF8(at: partialURL)
                : nil
            let text = outputText ?? partialText
            guard let text, !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                continue
            }

            let label: String
            switch segment.status {
            case .completed:
                label = "已完成"
            case .completedWithGaps:
                label = "完成但有缺口"
            default:
                label = "未完成草稿"
            }
            sections.append(
                "【第 \(segment.segmentIndex) 段｜\(label)】\n\(text)"
            )
        }

        guard !sections.isEmpty else {
            return
        }

        let header = """
        【未完成逐字稿｜可能缺漏】
        失敗原因：\(error.localizedDescription)
        此檔僅供救援與人工整理，不代表完整正式逐字稿。

        """
        try AtomicFileWriter.writeText(
            header + sections.joined(separator: "\n\n"),
            to: recoveryDirectory.appendingPathComponent(
                RecoveryScanner.partialTranscriptFileName
            )
        )
    }

    /// Cancellation creates recovery data only when there is actual text to
    /// retrieve. A freshly-created manifest with no completed output is not a
    /// useful checkpoint and should disappear with the normal temp cleanup.
    static func cloudCheckpointContainsRecoverableText(
        manifestURL: URL,
        fileManager: FileManager = .default
    ) -> Bool {
        guard
            let data = try? Data(contentsOf: manifestURL),
            let manifest = try? JSONDecoder().decode(
                AudioSegmentManifest.self,
                from: data
            )
        else {
            return false
        }

        return manifest.segments.contains { segment in
            let completed = URL(fileURLWithPath: segment.outputPath)
            let partial = URL(fileURLWithPath: segment.outputPath + ".partial.txt")
            return [completed, partial].contains { url in
                guard fileManager.fileExists(atPath: url.path) else {
                    return false
                }
                return (try? TextFileValidator.readNonEmptyUTF8(at: url)) != nil
            }
        }
    }
}

// MARK: - Local v2 checkpoint integration

/// Identity facts gathered before any audio is decoded.
///
/// A `nil` return from `prepareLocalCheckpointV2` means the run stays on the v1
/// path. That is not a way around verification: no v2 checkpoint is written at
/// all, so there is nothing that a later run could mistakenly resume from.
struct LocalV2Preparation {
    let sourceFacts: LocalSourceFacts
    let snapshotURL: URL
    let decoder: LocalDecoderIdentity
    let runtime: ASRRuntimeReport
    let modelManifestDigest: String
    let modelRevision: String?
}

/// A frozen plan plus the coordinates every helper invocation needs.
struct LocalV2Plan {
    let layout: LocalCheckpointLayout
    let identity: LocalIdentityDocument
    let manifest: LocalCheckpointManifest
    let roots: [LocalRootPlan]
}

/// One whole-work-range silence scan (§3.2) and everything the freeze needs to
/// turn it into a persisted plan.
///
/// The scan runs before extraction because the outer boundaries decide where
/// ffmpeg cuts; the display grid and the 120 s chunks are planned later, from
/// the roots' real decoded sample counts, which is why the inner tallies are
/// filled in by `silencePlan(inner:)` rather than here.
struct LocalSilenceScan {
    let outerPlan: AudioSegmentationPlan
    let candidates: LocalSilenceCandidateIndex
    let intervals: [LocalSilenceInterval]
    let truncated: Bool
    let thresholds: LocalSilenceThresholds
    let metrics: SilenceAnalysisMetrics
    let scanPCMSHA256: String
    let normalizationDigest: String
    let sourceSHA256: String
    let coveredStartSample: Int64
    let coveredEndSample: Int64
    let outerSilenceCuts: Int
    let outerFallbacks: Int

    func silencePlan(inner: LocalPlannerCutTally) -> LocalSilencePlan {
        LocalSilencePlan(
            thresholds: thresholds,
            coveredStartSample: coveredStartSample,
            coveredEndSample: coveredEndSample,
            scanPCMSHA256: scanPCMSHA256,
            normalizationDigest: normalizationDigest,
            sourceSHA256: sourceSHA256,
            truncated: truncated,
            // §3.7: past the cap the cut plan survives but the list does not, so
            // the helper finds no candidates and takes a legal midpoint instead.
            intervals: truncated ? [] : intervals,
            scanCount: metrics.scanCount,
            scannedAudioSeconds: metrics.scannedAudioSeconds,
            scanElapsedMilliseconds: metrics.scanElapsedMilliseconds,
            cacheHitCount: metrics.cacheHitCount,
            outerSilenceCuts: outerSilenceCuts,
            outerFallbacks: outerFallbacks,
            innerSilenceCuts: inner.innerSilenceCuts,
            innerFallbacks: inner.innerFallbacks
        )
    }
}

extension TranscriptionEngine {
    /// Swift sends no sampler overrides: the helper calls `generate()` with only
    /// `language` and `max_tokens`, which are separate identity fields. The
    /// digest describes that absence, so adding an override later changes the
    /// identity instead of slipping through unnoticed.
    static let localDefaultSamplerDigest = LocalDigest.sha256(
        CanonicalJSONEncoder.encode(.object(["overrides": .object([:])]))
    )

    static let localOpenCCConfiguration = "s2tw.json"

    /// §2.1 steps 1–2 and §4: snapshot the source, then collect every fact the
    /// frozen identity needs.
    ///
    /// An unstable source or an unverifiable snapshot is a hard stop, not a
    /// downgrade — §7 forbids a silent fallback that skips identity checks. Only
    /// "this model has no verifiable content manifest" degrades to v1, because
    /// there the correct answer is to refuse cross-run reuse, which is exactly
    /// what running without a v2 checkpoint does.
    func prepareLocalCheckpointV2(
        job: TranscriptionJob,
        offline: Bool,
        sourceURL: URL,
        workingDirectory: URL,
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
                    level: "info",
                    message: "模型內容 manifest 不可驗證（\(error.localizedDescription)）；本次不建立 local-checkpoint-v2，跨次續跑不可用。"
                )
            )
            return nil
        }
        update(
            .log(
                level: "info",
                message: "模型內容 manifest：\(modelManifest.fileCount) 個檔案，共 \(modelManifest.totalByteCount / 1_048_576) MB。"
            )
        )

        // Fixed name so RecoveryScanner's allowlist can recognize it. ffmpeg
        // detects the container by content, so dropping the source extension
        // costs nothing and keeps the temp directory free of "unknown" entries.
        let snapshotURL = workingDirectory.appendingPathComponent(
            LocalSourceVerification.snapshotFileName
        )
        let sourceFacts: LocalSourceFacts
        let snapshotStarted = Date()
        sourceFacts = try await LocalSourceVerification.snapshotAndVerify(
            sourceURL: sourceURL,
            snapshotURL: snapshotURL
        )
        // §9.10: these numbers are the measurement the spec asks for. They are
        // reported, never asserted, because the honest cost depends on the
        // volume and the recording, not on the code.
        let snapshotSeconds = Date().timeIntervalSince(snapshotStarted)
        update(
            .log(
                level: "info",
                message: String(
                    format: "來源 snapshot＋全內容 hash 完成：%.1f MB，耗時 %.2f 秒（%.1f MB/s）。後續處理改用 App 私有 snapshot。",
                    Double(sourceFacts.byteCount) / 1_048_576,
                    snapshotSeconds,
                    snapshotSeconds > 0
                        ? Double(sourceFacts.byteCount) / 1_048_576 / snapshotSeconds
                        : 0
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

    /// The thresholds §4's table is evaluated with, taken from the services this
    /// engine was actually built with rather than from the recorded defaults.
    func localSilenceThresholds() -> LocalSilenceThresholds {
        LocalSilenceThresholds.current.resolving(
            maximumRootSeconds: maximumASRSegmentDuration,
            noiseProfile: silenceDetectionService.noiseProfile,
            minimumSilenceDurationSeconds: silenceDetectionService.minimumSilenceDuration
        )
    }

    /// §3.1–§3.7: scan the whole work range once, over the PCM the model will
    /// really see, and turn it into the outer segmentation plan.
    ///
    /// `nil` means the run keeps the fixed cut points — either because the
    /// setting is off (§2) or because the scan failed (§3.6). Cancellation and
    /// checkpoint errors are rethrown instead: swallowing them as "no silence
    /// found" would let a stopped or mis-identified job continue as if it had
    /// merely found nothing.
    func planLocalSilenceBoundaries(
        job: TranscriptionJob,
        preparation: LocalV2Preparation,
        measurement: LocalRootMeasurement,
        normalizedAudioURL: URL,
        update: (PipelineUpdate) -> Void
    ) async throws -> LocalSilenceScan? {
        guard job.snapshot.localSilenceAwareSegmentation else {
            update(
                .log(
                    level: "info",
                    message: "本機靜音切點已於進階設定關閉，使用固定切點。"
                )
            )
            return nil
        }
        let thresholds = localSilenceThresholds()
        let workStartSample = try LocalAudioCoordinates.quantize(
            seconds: job.sourceSlice?.startSeconds ?? 0
        )
        let workEndSample = workStartSample + measurement.sampleCount
        let measuredSeconds = measurement.seconds

        // §3.4: keyed on the digests phase 0 already computed, not on the
        // normalized file's path or mtime.
        let cache = JobSilenceAnalysisCache(
            sourceURL: normalizedAudioURL,
            noiseProfile: thresholds.noiseProfile,
            minimumSilenceDuration: thresholds.minimumSilenceDurationSeconds,
            maximumIntervalCount: thresholds.maximumIntervalCount,
            contentIdentity: SilenceAnalysisContentIdentity(
                sourceSHA256: preparation.sourceFacts.sha256,
                pcmSHA256: measurement.pcmSHA256,
                normalizationProfile: LocalNormalizationProfile.current.version
            )
        )

        let detected: [DetectedSilence]
        do {
            detected = try await cache.cachedOrDetect(
                startSeconds: 0,
                durationSeconds: measuredSeconds,
                detector: silenceDetectionService
            )
        } catch is CancellationError {
            throw CancellationError()
        } catch let error as LocalSourceIdentityError {
            throw error
        } catch let error as LocalCheckpointError {
            throw error
        } catch let error as LocalPlannerError {
            throw error
        } catch {
            cache.recordFallback()
            update(.log(level: "info", message: "本次靜音掃描失敗：\(cache.metricsSummary)；fallback_reason=detector_error"))
            update(.warning(code: "local_silence_scan_failed", message: "靜音分析失敗，本次改用固定切點：\(error.localizedDescription)"))
            return nil
        }

        // §3.3: detector output is scan-relative seconds. Nothing downstream may
        // treat those numbers as samples or as original-recording offsets.
        let intervals = LocalSilenceScanner.absoluteIntervals(
            detected: detected,
            scanStartSample: workStartSample,
            scanEndSample: workEndSample
        )
        let candidates = LocalSilenceCandidateIndex(intervals: intervals)
        let truncated = intervals.count > thresholds.maximumIntervalCount

        let outerPlan = try LocalSilenceScanner.makeOuterPlan(
            workStartSample: workStartSample,
            sampleCount: measurement.sampleCount,
            candidates: candidates,
            thresholds: thresholds
        )
        let outer = LocalSilenceScanner.countOuterCuts(
            plan: outerPlan,
            maximumSegmentDuration: maximumASRSegmentDuration
        )
        // §7: scan cost is logged here, separately from inference time.
        update(
            .log(
                level: "info",
                message: String(
                    format: "靜音切點：以實際解碼 %.3f 秒掃描完整工作範圍，%d 段靜音、%d 個候選切點；外層 %d 段，其中 %d 個切點移到停頓、%d 個維持上限。%@",
                    measuredSeconds,
                    detected.count,
                    candidates.candidates.count,
                    outerPlan.expectedSegmentCount,
                    outer.silenceCuts,
                    outer.fallbacks,
                    truncated ? "（靜音區間超過保存上限，僅保留切點方案）" : ""
                )
            )
        )
        return LocalSilenceScan(
            outerPlan: outerPlan,
            candidates: candidates,
            intervals: intervals,
            truncated: truncated,
            thresholds: thresholds,
            metrics: cache.metrics,
            scanPCMSHA256: measurement.pcmSHA256,
            normalizationDigest: LocalDigest.sha256(
                LocalNormalizationProfile.current
            ),
            sourceSHA256: preparation.sourceFacts.sha256,
            coveredStartSample: workStartSample,
            coveredEndSample: workEndSample,
            outerSilenceCuts: outer.silenceCuts,
            outerFallbacks: outer.fallbacks
        )
    }

    /// Turn measured roots into the frozen plan (§3, §5).
    ///
    /// `workEndSample` comes from the roots' own decoded sample counts, so a cut
    /// that lands a few samples off a round number is recorded as it actually is
    /// rather than being assumed away. A disagreement with the normalized decode
    /// beyond the coordinate tolerance means audio was lost or duplicated by
    /// segmentation, which is a defect to report rather than a tail to invent.
    func freezeLocalCheckpointV2(
        preparation: LocalV2Preparation,
        job: TranscriptionJob,
        allowMissingPrompt: Bool,
        recoveryDirectory: URL,
        workStartSample: Int64,
        normalizedSampleCount: Int64,
        normalizedPCMSHA256: String? = nil,
        rootSources: [LocalRootSource],
        silenceScan: LocalSilenceScan? = nil,
        outputLocatorHint: String?,
        createdAt: Date,
        update: (PipelineUpdate) -> Void
    ) throws -> LocalV2Plan {
        let coveredSamples = rootSources.reduce(Int64(0)) { $0 + $1.sampleCount }
        if coveredSamples != normalizedSampleCount {
            let delta = abs(coveredSamples - normalizedSampleCount)
            guard delta <= LocalAudioCoordinates.sampleRate / 10 else {
                throw LocalCoordinateError.durationMismatch(
                    containerSeconds: LocalAudioCoordinates.seconds(
                        forSamples: normalizedSampleCount
                    ),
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

        // §4's mandated order: root spans, then the ten-minute display grid
        // snapped to a nearby root boundary, then the ≤120 s chunks that may
        // cross neither. Deriving the grid a second time inside `makeRootPlans`
        // would let the chunks and the headings disagree about where a group
        // starts, so the one grid computed here is handed to both.
        let thresholds = localSilenceThresholds()
        let spans = try LocalCheckpointPlanner.makeRootSpans(
            workStartSample: workStartSample,
            sources: rootSources
        )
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

        let inference = LocalInferenceIdentity(
            runtimeKind: "mlx-audio",
            modelID: job.snapshot.modelID,
            modelRevision: preparation.modelRevision,
            modelManifestDigest: preparation.modelManifestDigest,
            language: job.snapshot.language,
            promptDigest: LocalDigest.sha256(job.snapshot.prompt),
            termsDigest: LocalDigest.sha256(
                CanonicalJSONEncoder.encode(
                    .array(job.snapshot.terms.map { .string($0) })
                )
            ),
            promptChannel: LocalPromptChannel.resolve(
                prompt: job.snapshot.prompt,
                capability: preparation.runtime.capability
            ),
            allowMissingPrompt: allowMissingPrompt,
            maximumTokens: ASRRequest.defaultMaximumTokens,
            samplerDigest: Self.localDefaultSamplerDigest,
            mlxVersion: preparation.runtime.mlxVersion,
            mlxAudioVersion: preparation.runtime.mlxAudioVersion
        )
        let identity = LocalIdentityDocument(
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
                openCCConfiguration: Self.localOpenCCConfiguration,
                outputLocatorHint: outputLocatorHint,
                jobUUID: job.id.uuidString
            )
        )

        let layout = LocalCheckpointLayout(recoveryDirectory: recoveryDirectory)
        let formatter = ISO8601DateFormatter()
        let freezeStarted = Date()
        let (manifest, effectiveIdentity, loadedExisting) = try LocalCheckpointPlanner.openOrFreeze(
            layout: layout,
            identity: identity,
            roots: rootPlans,
            createdAt: formatter.string(from: createdAt),
            plannerVersion: silencePlan == nil
                ? LocalPlannerStrategy.fixed
                : LocalPlannerStrategy.silence,
            displayGroups: displayGroups,
            silencePlan: silencePlan,
            normalizedPCMSHA256: normalizedPCMSHA256
        )
        // A resume adopts the persisted plan wholesale. Keeping this run's
        // recomputed roots would let freshly measured boundaries describe audio
        // the committed root states were never made from.
        let effectiveRoots = loadedExisting ? manifest.roots : rootPlans
        let freezeSeconds = Date().timeIntervalSince(freezeStarted)
        let chunkCount = effectiveRoots.reduce(0) { $0 + $1.initialChunks.count }
        let identityBytes = (try? Data(contentsOf: layout.identityURL))?.count ?? 0
        let manifestBytes = (try? Data(contentsOf: layout.manifestURL))?.count ?? 0
        let silencePlanBytes = (try? Data(contentsOf: layout.silencePlanURL))?.count ?? 0
        let planBytes = identityBytes + manifestBytes + silencePlanBytes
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
        // §7: scan cost is reported on its own line so it is never mistaken for
        // model inference time.
        if let silencePlan {
            update(
                .log(
                    level: "info",
                    message: "靜音切點統計：\(silencePlan.metricsSummary())"
                )
            )
        }
        return LocalV2Plan(
            layout: layout,
            identity: effectiveIdentity,
            manifest: manifest,
            roots: effectiveRoots
        )
    }

    /// Coordinates for one helper invocation. `audioStartSample` is the root's
    /// own absolute start, so the helper converts to array indices by
    /// subtraction and never re-derives a boundary from `segmentIndex`.
    func localCheckpointV2Block(plan: LocalV2Plan, rootOrder: Int) -> ASRCheckpointV2 {
        let root = plan.roots[rootOrder]
        return ASRCheckpointV2(
            directory: plan.layout.root.path,
            rootID: root.rootID,
            planID: plan.manifest.planID,
            identityDigest: plan.manifest.identityDigest,
            sampleRate: plan.manifest.sampleRate,
            audioStartSample: root.startSample,
            workStartSample: plan.manifest.workStartSample,
            workEndSample: plan.manifest.workEndSample,
            promptChannel: plan.identity.inference.promptChannel
        )
    }

    /// A helper `completed` event is a claim; the committed root state is the
    /// evidence (§5.1). Coverage that is not complete means the segment is not
    /// done, whatever the event said.
    func verifyLocalCheckpointV2Root(
        plan: LocalV2Plan,
        rootOrder: Int
    ) throws -> LocalRootOutcome {
        let root = plan.roots[rootOrder]
        let state = try LocalCheckpointValidator.loadRootState(
            at: plan.layout.stateURL(rootID: root.rootID)
        )
        let outcome = try LocalCheckpointValidator.validate(
            rootState: state,
            plan: root,
            manifest: plan.manifest,
            silence: try LocalSilenceValidation.load(layout: plan.layout, manifest: plan.manifest, identity: plan.identity)
        )
        guard outcome != .incomplete else {
            throw LocalCheckpointError.coverageFailure(
                reason: "第 \(rootOrder + 1) 段回報完成，但已提交的 leaf 未精確覆蓋 "
                    + "\(LocalAudioCoordinates.formatTimestamp(samples: root.startSample))–"
                    + "\(LocalAudioCoordinates.formatTimestamp(samples: root.endSample))。"
            )
        }
        return outcome
    }

    /// Reassemble the transcript from absolute leaf ranges (§6).
    ///
    /// Positions come from the committed tree, never from `index * 120` or
    /// `segmentIndex * 1200`, and a transcript with no recognized speech fails
    /// here instead of passing on the strength of its own time headings.
    func mergeLocalCheckpointV2(plan: LocalV2Plan) throws -> LocalMergedTranscript {
        var states: [LocalRootState] = []
        states.reserveCapacity(plan.roots.count)
        for root in plan.roots {
            states.append(
                try LocalCheckpointValidator.loadRootState(
                    at: plan.layout.stateURL(rootID: root.rootID)
                )
            )
        }
        let leaves = try LocalTranscriptMerger.collectLeaves(
            from: states,
            manifest: plan.manifest,
            silence: try LocalSilenceValidation.load(layout: plan.layout, manifest: plan.manifest, identity: plan.identity)
        )
        return try LocalTranscriptMerger.render(
            leaves: leaves,
            displayGroups: plan.manifest.displayGroups,
            workSpan: plan.manifest.workSpan
        )
    }
}
