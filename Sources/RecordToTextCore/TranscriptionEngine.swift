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

final class PipelineStageTracker: @unchecked Sendable {
    private let lock = NSLock()
    private var stage: TranscriptionStage

    init(_ stage: TranscriptionStage) {
        self.stage = stage
    }

    func set(_ stage: TranscriptionStage) {
        lock.withLock { self.stage = stage }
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
        guard activity == nil else { return }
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

    public convenience init(
        runtime: ResolvedRuntime,
        paths: ApplicationPaths,
        runner: ProcessRunner = ProcessRunner(),
        googleAIStudioBackend: GoogleAIStudioBackend? = nil,
        vertexAIBackend: VertexAIGeminiBackend? = nil,
        sleepPrevention: SleepPreventionService = SleepPreventionService(),
        maximumASRSegmentDuration: TimeInterval = AudioSegmentPlanner.productionMaximumDuration
    ) {
        self.init(
            runtime: runtime,
            paths: paths,
            runner: runner,
            googleAIStudioBackend: googleAIStudioBackend,
            vertexAIBackend: vertexAIBackend,
            sleepPrevention: sleepPrevention,
            maximumASRSegmentDuration: maximumASRSegmentDuration,
            cloudAdaptiveMinimumChildDuration: CloudAdaptiveSegmentPlanner.productionMinimumChildDuration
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
        maximumASRSegmentDuration: TimeInterval = AudioSegmentPlanner.productionMaximumDuration,
        cloudAdaptiveMinimumChildDuration: TimeInterval = CloudAdaptiveSegmentPlanner.productionMinimumChildDuration,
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
        self.googleAIStudioBackend = googleAIStudioBackend ?? GoogleAIStudioBackend(cleanupLedger: CloudCleanupLedger(paths: paths))
        self.usesCustomVertexAIBackend = vertexAIBackend != nil
        self.vertexAIBackend = vertexAIBackend ?? VertexAIGeminiBackend(authService: GCloudAuthService(runner: authRunner), cleanupLedger: CloudCleanupLedger(paths: paths))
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
        cancellationLock.withLock { cancellationRequested = true }
        backend.cancelCurrentJob()
        runner.cancelCurrent()
        probeRunner.cancelCurrent()
        authRunner.cancelCurrent()
    }

    func cloudSegmentLimit(for job: TranscriptionJob) -> TimeInterval {
        job.snapshot.backendType == .openAI
            ? min(maximumASRSegmentDuration, job.snapshot.openAI.segmentLimit)
            : maximumASRSegmentDuration
    }

    private var localPipeline: LocalQwenPipeline {
        LocalQwenPipeline(
            runtime: runtime,
            paths: paths,
            probeService: probeService,
            ffmpegService: ffmpegService,
            silenceDetectionService: silenceDetectionService,
            openCCService: openCCService,
            backend: backend,
            maximumASRSegmentDuration: maximumASRSegmentDuration
        )
    }

    private var cloudCoordinator: CloudSegmentCoordinator {
        CloudSegmentCoordinator(
            paths: paths, ffmpeg: runtime.ffmpeg, runner: runner,
            probeService: probeService,
            ffmpegService: ffmpegService,
            silenceDetectionService: silenceDetectionService,
            openCCService: openCCService,
            cloudSegmentBudgetLimit: cloudSegmentBudgetLimit,
            cloudNetworkEnvironment: cloudNetworkEnvironment,
            maximumASRSegmentDuration: maximumASRSegmentDuration,
            cloudAdaptiveMinimumChildDuration: cloudAdaptiveMinimumChildDuration,
            registerActiveNetwork: { [weak self] jobID, network in
                self?.cancellationLock.withLock {
                    self?.activeCloudNetwork = network.map { (jobID, $0) }
                }
            }
        )
    }

    private var vertexFailoverCoordinator: VertexFailoverCoordinator {
        VertexFailoverCoordinator(
            runtime: runtime,
            authRunner: authRunner,
            googleAIStudioBackend: googleAIStudioBackend,
            usesCustomGoogleAIStudioBackend: usesCustomGoogleAIStudioBackend,
            vertexAIBackend: vertexAIBackend,
            usesCustomVertexAIBackend: usesCustomVertexAIBackend,
            cloudNetworkEnvironment: cloudNetworkEnvironment,
            cloudCoordinator: cloudCoordinator
        )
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
        let fileManager = FileManager.default
        let workingDirectory = fileManager.temporaryDirectory
            .appendingPathComponent("record-to-text", isDirectory: true)
            .appendingPathComponent(job.id.uuidString, isDirectory: true)
        let recoveryDirectory = paths.tempRecovery.appendingPathComponent(job.id.uuidString, isDirectory: true)
        let localRecoveryDirectory = resolveLocalRecoveryDirectory(for: job, defaultDirectory: recoveryDirectory)
        let currentStage = PipelineStageTracker(.validating)
        var lease: PrivateJobLease?
        var cleanupWarningWasEmitted = false
        var shouldKeepWorkingDirectory = false

        sleepPrevention.begin()
        defer { sleepPrevention.end() }
        defer {
            if lease == nil { shouldKeepWorkingDirectory = true }
            lease = nil
            cleanupTemporaryWorkspace(
                workingDirectory: workingDirectory,
                shouldKeep: shouldKeepWorkingDirectory,
                cleanupWarningAlreadyEmitted: cleanupWarningWasEmitted,
                update: update
            )
        }

        do {
            try Task.checkCancellation()
            try paths.createDirectories()
            try fileManager.createDirectory(at: workingDirectory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            lease = try PrivateJobLease.acquire(workingDirectory)
            try fileManager.setAttributes([.posixPermissions: 0o700], ofItemAtPath: workingDirectory.path)

            let prepared = try await prepareExecution(
                job: job, sourceURL: sourceURL, workingDirectory: workingDirectory,
                localRecoveryDirectory: localRecoveryDirectory, update: update
            )
            if prepared.job.snapshot.backendType != .localQwen {
                let result = try await runCloudBackend(
                    prepared: prepared, startedAt: startedAt, workingDirectory: workingDirectory,
                    currentStage: currentStage, openAI: openAI, update: update
                )
                if let persistCompletion { shouldKeepWorkingDirectory = !(await persistCompletion(result)) }
                if !shouldKeepWorkingDirectory {
                    if result.recoveryDirectory == nil {
                        do { try CloudCheckpointDirectory.discard(recoveryDirectory, jobID: job.id) }
                        catch { update(.warning(code: "cloud_checkpoint_cleanup_failed", message: "已完成輸出，復原檢查點尚未清除。")) }
                    }
                    update(.log(level: "info", message: !result.containsSkippedAudio
                        ? "轉錄完成！已儲存至：\(result.outputURL.lastPathComponent)"
                        : "其餘片段已完成，未完成片段已在稿件中標記。已儲存至：\(result.outputURL.lastPathComponent)"))
                    update(.stage(.completed))
                }
                return result
            }
            let outcome = try await localPipeline.run(
                context: LocalQwenPipeline.RunContext(
                    job: prepared.job, offline: offline, allowMissingPrompt: allowMissingPrompt,
                    startedAt: startedAt, sourceURL: sourceURL, workingDirectory: workingDirectory,
                    recoveryDirectory: recoveryDirectory, localRecoveryDirectory: localRecoveryDirectory,
                    outputDirectory: prepared.outputDirectory, metadata: prepared.metadata,
                    frozenLocalManifest: prepared.frozenLocalManifest, initialSegmentPlan: prepared.segmentPlan,
                    currentStage: currentStage
                ),
                persistCompletion: persistCompletion,
                update: update
            )
            shouldKeepWorkingDirectory = outcome.shouldKeepWorkingDirectory
            cleanupWarningWasEmitted = outcome.cleanupWarningEmitted
            return outcome.result
        } catch {
            try handleRunFailure(
                error: error, job: job, currentStage: currentStage.current(),
                workingDirectory: workingDirectory, recoveryDirectory: recoveryDirectory,
                localRecoveryDirectory: localRecoveryDirectory,
                shouldKeepWorkingDirectory: &shouldKeepWorkingDirectory, update: update
            )
        }
    }

    private struct PreparedExecution {
        let job: TranscriptionJob
        let processingSource: URL
        let sourceDuration: Double
        let metadata: AudioMetadata
        let outputDirectory: URL
        let frozenLocalManifest: LocalCheckpointManifest?
        let segmentPlan: AudioSegmentationPlan
    }

    private func resolveLocalRecoveryDirectory(for job: TranscriptionJob, defaultDirectory: URL) -> URL {
        guard job.snapshot.backendType == .localQwen, let raw = job.resumeFromRecoveryDirectory else {
            return defaultDirectory
        }
        let root = paths.tempRecovery.standardizedFileURL.resolvingSymlinksInPath()
        let candidate = URL(fileURLWithPath: raw, isDirectory: true).standardizedFileURL.resolvingSymlinksInPath()
        return candidate.deletingLastPathComponent().path == root.path ? candidate : defaultDirectory
    }

    private func cleanupTemporaryWorkspace(
        workingDirectory: URL,
        shouldKeep: Bool,
        cleanupWarningAlreadyEmitted: Bool,
        update: (PipelineUpdate) -> Void
    ) {
        let fileManager = FileManager.default
        guard !shouldKeep else { return }
        try? fileManager.removeItem(at: workingDirectory.appendingPathComponent(LocalSourceVerification.snapshotFileName))
        try? fileManager.removeItem(at: workingDirectory.appendingPathComponent("request.json"))
        guard fileManager.fileExists(atPath: workingDirectory.path) else { return }
        do {
            try fileManager.removeItem(at: workingDirectory)
        } catch {
            if !cleanupWarningAlreadyEmitted {
                update(.warning(code: "temporary_cleanup_failed", message: "無法清除工作暫存資料：\(workingDirectory.path)"))
            }
        }
    }

    private func prepareExecution(
        job initialJob: TranscriptionJob,
        sourceURL: URL,
        workingDirectory: URL,
        localRecoveryDirectory: URL,
        update: (PipelineUpdate) -> Void
    ) async throws -> PreparedExecution {
        let fileManager = FileManager.default
        update(.stage(.validating))
        let snapshot = workingDirectory.appendingPathComponent(LocalSourceVerification.snapshotFileName)
        let isCloud = initialJob.snapshot.backendType != .localQwen
        var job = initialJob
        if isCloud {
            try probeService.validateSnapshotSpace(sourceURL, in: workingDirectory)
            let facts = try await LocalSourceVerification.snapshotAndVerify(sourceURL: sourceURL, snapshotURL: snapshot)
            job.verifiedRecording = RecordingID(facts)
        }
        let processingSource = isCloud ? snapshot : sourceURL
        let sourceMetadata = try await probeService.probe(processingSource, originalExtension: sourceURL.pathExtension)
        if let sourceSlice = job.sourceSlice {
            try sourceSlice.validate(sourceDuration: sourceMetadata.duration)
            update(.log(level: "info", message: String(
                format: "本工作處理來源第 %d／%d 段：%.1f–%.1f 分鐘。",
                sourceSlice.partIndex, sourceSlice.partCount,
                sourceSlice.startSeconds / 60.0, sourceSlice.endSeconds / 60.0
            )))
        }
        let metadata = AudioMetadata(
            duration: job.sourceSlice?.durationSeconds ?? sourceMetadata.duration,
            codecName: sourceMetadata.codecName,
            sampleRate: sourceMetadata.sampleRate,
            channels: sourceMetadata.channels
        )
        let frozenLocalManifest: LocalCheckpointManifest? = isCloud
            ? nil
            : try LocalCheckpointPlanner.loadFrozenManifest(
                layout: LocalCheckpointLayout(recoveryDirectory: localRecoveryDirectory),
                fileManager: fileManager
            )
        let segmentPlan: AudioSegmentationPlan
        if let frozenLocalManifest {
            segmentPlan = try LocalCheckpointPlanner.segmentPlan(
                from: frozenLocalManifest,
                maximumSegmentDuration: maximumASRSegmentDuration
            )
            update(.log(level: "info", message: "本次 silence_scan_count=0；沿用已凍結的 v2 分段計畫（\(frozenLocalManifest.plannerVersion)，共 \(segmentPlan.expectedSegmentCount) 段）；切點設定變更只影響新工作。"))
        } else {
            let initialLimit = isCloud ? cloudSegmentLimit(for: job) : maximumASRSegmentDuration
            segmentPlan = try AudioSegmentPlanner.makePlan(sourceDuration: metadata.duration, maximumSegmentDuration: initialLimit)
            update(.log(level: "info", message: String(
                format: "分段計畫：來源 %.1f 分鐘，每段最長 %.0f 分鐘（%.0f 秒），共 %d 段。",
                metadata.duration / 60.0, initialLimit / 60.0, initialLimit, segmentPlan.expectedSegmentCount
            )))
        }
        let outputDirectory = try OutputPublicationStore.resolvedOutputDirectory(for: sourceURL, snapshot: job.snapshot)
        if job.snapshot.outputLocationMode != .sameAsSource {
            try fileManager.createDirectory(at: outputDirectory, withIntermediateDirectories: true)
        }
        if isCloud {
            try probeService.validateCloudDiskSpace(for: metadata, temporaryDirectory: workingDirectory, outputDirectory: outputDirectory)
        }
        return PreparedExecution(
            job: job, processingSource: processingSource, sourceDuration: sourceMetadata.duration,
            metadata: metadata, outputDirectory: outputDirectory,
            frozenLocalManifest: frozenLocalManifest, segmentPlan: segmentPlan
        )
    }

    private func runCloudBackend(
        prepared: PreparedExecution,
        startedAt: Date,
        workingDirectory: URL,
        currentStage: PipelineStageTracker,
        openAI: OpenAIExecution?,
        update: @escaping (PipelineUpdate) -> Void
    ) async throws -> PipelineResult {
        let silenceAnalysisCache = JobSilenceAnalysisCache(sourceURL: prepared.processingSource, fileManager: .default)
        defer { update(.log(level: "info", message: "靜音分析統計：\(silenceAnalysisCache.metricsSummary)")) }
        let request = CloudPipelineRequest(
            job: prepared.job, startedAt: startedAt, sourceURL: prepared.processingSource,
            workingDirectory: workingDirectory, outputDirectory: prepared.outputDirectory,
            metadata: prepared.metadata, currentStage: currentStage, silenceAnalysisCache: silenceAnalysisCache
        )
        switch prepared.job.snapshot.backendType {
        case .openAI:
            guard let openAI, let verified = prepared.job.verifiedRecording, openAI.scope.matches(prepared.job),
                  try OpenAIScope(job: prepared.job, duration: prepared.sourceDuration, identity: verified) == openAI.scope
            else { throw OpenAIError.authorization }
            return try await cloudCoordinator.run(
                request: request, serviceDisplay: "OpenAI",
                modelDisplay: prepared.job.snapshot.openAI.mode.label, update: update
            ) { [runtime] audio, start, end, _, _, recent in
                try await openAI.transcribe(url: audio, start: start, end: end, runtime: runtime, recent: recent)
            }
        case .googleAIStudio:
            return try await vertexFailoverCoordinator.runGoogleAIStudioPipeline(request: request, update: update)
        case .vertexAI:
            return try await vertexFailoverCoordinator.runVertexAIPipeline(request: request, update: update)
        case .localQwen:
            throw OpenAIError.authorization
        }
    }

    private func handleRunFailure(
        error: Error,
        job: TranscriptionJob,
        currentStage: TranscriptionStage,
        workingDirectory: URL,
        recoveryDirectory: URL,
        localRecoveryDirectory: URL,
        shouldKeepWorkingDirectory: inout Bool,
        update: (PipelineUpdate) -> Void
    ) throws -> Never {
        let fileManager = FileManager.default
        let normalizedAudioURL = workingDirectory.appendingPathComponent("normalized.wav")
        let segmentManifestURL = workingDirectory.appendingPathComponent("segment-manifest.json")
        let wasCancelled = error is CancellationError
            || Task.isCancelled
            || cancellationLock.withLock({ cancellationRequested })
        if wasCancelled {
            runner.cancelCurrent()
            if job.snapshot.backendType == .localQwen,
               fileManager.fileExists(atPath: localRecoveryDirectory.path),
               !LocalCheckpointValidator.containsUsableCheckpointV2(in: localRecoveryDirectory, fileManager: fileManager),
               !LocalChunkCheckpoint.containsUsableV1Checkpoint(in: localRecoveryDirectory, fileManager: fileManager) {
                try? fileManager.removeItem(at: localRecoveryDirectory)
            }
            if job.snapshot.backendType != .localQwen, fileManager.fileExists(atPath: segmentManifestURL.path) {
                do {
                    _ = try OutputPublicationStore.preserveCloudRecoveryData(
                        job: job, stage: currentStage, error: CancellationError(),
                        segmentManifestURL: segmentManifestURL, recoveryDirectory: recoveryDirectory
                    )
                } catch {
                    shouldKeepWorkingDirectory = true
                    update(.warning(code: "cloud_recovery_incomplete", message: "取消工作後無法完整保存雲端逐段檢查點；請立即檢查：\(workingDirectory.path)"))
                }
            }
            throw CancellationError()
        }
        var preservedRecovery: URL?
        if fileManager.fileExists(atPath: normalizedAudioURL.path) {
            do {
                preservedRecovery = try LocalChunkCheckpoint.preserveRecoveryData(
                    job: job, stage: currentStage, error: error, normalizedAudioURL: normalizedAudioURL,
                    segmentManifestURL: segmentManifestURL, recoveryDirectory: localRecoveryDirectory
                )
            } catch {
                shouldKeepWorkingDirectory = true
                if fileManager.fileExists(atPath: localRecoveryDirectory.path) { preservedRecovery = localRecoveryDirectory }
                update(.warning(code: "recovery_incomplete", message: "無法完整建立失敗復原資料；原工作暫存已保留供人工檢查：\(workingDirectory.path)"))
            }
        } else if job.snapshot.backendType != .localQwen, fileManager.fileExists(atPath: segmentManifestURL.path) {
            do {
                preservedRecovery = try OutputPublicationStore.preserveCloudRecoveryData(
                    job: job, stage: currentStage, error: error,
                    segmentManifestURL: segmentManifestURL, recoveryDirectory: recoveryDirectory
                )
            } catch {
                shouldKeepWorkingDirectory = true
                if fileManager.fileExists(atPath: recoveryDirectory.path) { preservedRecovery = recoveryDirectory }
                update(.warning(code: "cloud_recovery_incomplete", message: "雲端逐段檢查點無法完整移至復原區；請立即檢查：\(workingDirectory.path)"))
            }
        }
        throw PipelineExecutionError(
            stage: currentStage, underlying: error, recoveryDirectory: preservedRecovery,
            cloudDiagnostics: job.snapshot.backendType == .localQwen ? nil : CloudJobDiagnostics.load(manifestURL: segmentManifestURL)
        )
    }
}

// MARK: - @testable internal & public forwarding facades

extension TranscriptionEngine {
    public static func backupVertexModelID(for primaryModelID: String) -> String {
        VertexFailoverCoordinator.backupVertexModelID(for: primaryModelID)
    }

    static func resolvedVertexLocation(_ rawValue: String) -> String {
        VertexFailoverCoordinator.resolvedVertexLocation(rawValue)
    }

    static func shouldFailoverFromAIStudioToBackupVertex(_ error: Error) -> Bool {
        VertexFailoverCoordinator.shouldFailoverFromAIStudioToBackupVertex(error)
    }

    static func finalizeVertexTranscript(
        segmentTexts: [String],
        includeSummary: Bool,
        summarize: (_ completeTranscript: String) async throws -> String,
        update: (PipelineUpdate) -> Void
    ) async -> String {
        await VertexFailoverCoordinator.finalizeVertexTranscript(
            segmentTexts: segmentTexts, includeSummary: includeSummary, summarize: summarize, update: update
        )
    }

    static func isExplicitGoogleSafetyBlock(_ error: Error) -> Bool {
        CloudSegmentCoordinator.isExplicitGoogleSafetyBlock(error)
    }

    static func cloudSafetyGapMarker(for record: AudioSegmentRecord) -> String {
        CloudSegmentCoordinator.cloudSafetyGapMarker(for: record)
    }

    static func cloudSegmentStart(sourceSlice: TranscriptionSourceSlice?, plannedStart: Double) -> Double {
        CloudSegmentCoordinator.cloudSegmentStart(sourceSlice: sourceSlice, plannedStart: plannedStart)
    }

    static func cloudCheckpointContainsRecoverableText(
        manifestURL: URL,
        fileManager: FileManager = .default
    ) -> Bool {
        CloudResumeCheckpointLoader.containsRecoverableText(manifestURL: manifestURL, fileManager: fileManager)
    }

    func preserveCloudRecoveryData(
        job: TranscriptionJob,
        stage: TranscriptionStage,
        error: Error,
        segmentManifestURL: URL,
        recoveryDirectory: URL
    ) throws -> URL {
        try OutputPublicationStore.preserveCloudRecoveryData(
            job: job, stage: stage, error: error,
            segmentManifestURL: segmentManifestURL, recoveryDirectory: recoveryDirectory
        )
    }

    static func adaptiveCloudChildRecords(
        for record: AudioSegmentRecord,
        boundaryOffset: TimeInterval,
        segmentsDirectory: URL
    ) -> [AudioSegmentRecord]? {
        SilenceAwareSegmentPlanner.adaptiveCloudChildRecords(
            for: record, boundaryOffset: boundaryOffset, segmentsDirectory: segmentsDirectory
        )
    }

    func prepareLocalCheckpointV2(
        job: TranscriptionJob,
        offline: Bool,
        sourceURL: URL,
        workingDirectory: URL,
        update: (PipelineUpdate) -> Void
    ) async throws -> LocalV2Preparation? {
        try await LocalSourceVerification.prepareLocalCheckpointV2(
            job: job, offline: offline, sourceURL: sourceURL, workingDirectory: workingDirectory,
            runtime: runtime, paths: paths, ffmpegService: ffmpegService, backend: backend, update: update
        )
    }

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
        try LocalSourceVerification.freezeLocalCheckpointV2(
            preparation: preparation, job: job, allowMissingPrompt: allowMissingPrompt,
            recoveryDirectory: recoveryDirectory, workStartSample: workStartSample,
            normalizedSampleCount: normalizedSampleCount, normalizedPCMSHA256: normalizedPCMSHA256,
            rootSources: rootSources, silenceScan: silenceScan,
            thresholds: localPipeline.localSilenceThresholds(),
            outputLocatorHint: outputLocatorHint, createdAt: createdAt, update: update
        )
    }

    func localCheckpointV2Block(plan: LocalV2Plan, rootOrder: Int) -> ASRCheckpointV2 {
        LocalTranscriptMerger.checkpointV2Block(plan: plan, rootOrder: rootOrder)
    }

    func verifyLocalCheckpointV2Root(plan: LocalV2Plan, rootOrder: Int) throws -> LocalRootOutcome {
        try LocalTranscriptMerger.verifyCheckpointV2Root(plan: plan, rootOrder: rootOrder)
    }

    func mergeLocalCheckpointV2(plan: LocalV2Plan) throws -> LocalMergedTranscript {
        try LocalTranscriptMerger.mergeCheckpointV2(plan: plan)
    }
}
