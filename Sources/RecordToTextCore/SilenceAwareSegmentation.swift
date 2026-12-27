import Foundation

public struct DetectedSilence: Codable, Equatable, Sendable {
    public let startSeconds: Double
    public let endSeconds: Double

    public init(startSeconds: Double, endSeconds: Double) {
        self.startSeconds = startSeconds
        self.endSeconds = endSeconds
    }

    public var durationSeconds: Double {
        max(endSeconds - startSeconds, 0)
    }

    public var midpointSeconds: Double {
        startSeconds + durationSeconds / 2
    }
}

public enum SilenceDetectionParser {
    public static func parse(_ stderr: String) -> [DetectedSilence] {
        var pendingStart: Double?
        var result: [DetectedSilence] = []

        for line in stderr.components(separatedBy: .newlines) {
            if let start = value(after: "silence_start:", in: line) {
                pendingStart = start
                continue
            }
            guard let end = value(after: "silence_end:", in: line),
                  let start = pendingStart,
                  end >= start
            else {
                continue
            }
            result.append(
                DetectedSilence(startSeconds: start, endSeconds: end)
            )
            pendingStart = nil
        }

        return result.sorted {
            if $0.startSeconds == $1.startSeconds {
                return $0.endSeconds < $1.endSeconds
            }
            return $0.startSeconds < $1.startSeconds
        }
    }

    private static func value(after marker: String, in line: String) -> Double? {
        guard let range = line.range(of: marker) else {
            return nil
        }
        let tail = line[range.upperBound...]
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let token = tail.prefix { character in
            character.isNumber || character == "." || character == "-"
        }
        return Double(token)
    }
}

public enum SilenceAwareSegmentPlanner {
    public static let defaultSearchWindow: TimeInterval = 30
    public static let defaultMinimumSilenceDuration: TimeInterval = 0.35
    public static let defaultMinimumSegmentDuration: TimeInterval = 60

    public static func makePlan(
        sourceDuration: TimeInterval,
        maximumSegmentDuration: TimeInterval,
        silences: [DetectedSilence],
        searchWindow: TimeInterval = defaultSearchWindow,
        minimumSilenceDuration: TimeInterval = defaultMinimumSilenceDuration,
        minimumSegmentDuration: TimeInterval = defaultMinimumSegmentDuration
    ) throws -> AudioSegmentationPlan {
        let hardPlan = try AudioSegmentPlanner.makePlan(
            sourceDuration: sourceDuration,
            maximumSegmentDuration: maximumSegmentDuration
        )
        guard hardPlan.requiresSplitting else {
            return hardPlan
        }

        let eligible = silences.filter {
            $0.startSeconds.isFinite
                && $0.endSeconds.isFinite
                && $0.startSeconds >= 0
                && $0.endSeconds <= sourceDuration + 0.5
                && $0.durationSeconds >= minimumSilenceDuration
        }
        guard !eligible.isEmpty else {
            return hardPlan
        }

        var segments: [PlannedAudioSegment] = []
        var segmentStart = 0.0
        var index = 1

        while sourceDuration - segmentStart > maximumSegmentDuration {
            let nominalBoundary = segmentStart + maximumSegmentDuration
            let windowStart = max(
                segmentStart + minimumSegmentDuration,
                nominalBoundary - max(searchWindow, 0)
            )
            let boundary = eligible
                .filter {
                    $0.midpointSeconds >= windowStart
                        && $0.midpointSeconds <= nominalBoundary
                }
                .max { $0.midpointSeconds < $1.midpointSeconds }?
                .midpointSeconds
                ?? nominalBoundary

            let duration = boundary - segmentStart
            guard duration > 0, duration <= maximumSegmentDuration + 0.001 else {
                return hardPlan
            }
            segments.append(
                PlannedAudioSegment(
                    index: index,
                    startSeconds: segmentStart,
                    durationSeconds: duration
                )
            )
            index += 1
            segmentStart = boundary
        }

        let finalDuration = sourceDuration - segmentStart
        guard finalDuration > 0,
              finalDuration <= maximumSegmentDuration + 0.001
        else {
            return hardPlan
        }
        segments.append(
            PlannedAudioSegment(
                index: index,
                startSeconds: segmentStart,
                durationSeconds: finalDuration
            )
        )

        return AudioSegmentationPlan(
            sourceDurationSeconds: sourceDuration,
            maximumSegmentDurationSeconds: maximumSegmentDuration,
            segments: segments
        )
    }

    static func makeCloudSegmentPlan(
        job: TranscriptionJob,
        segmentLimit: TimeInterval,
        metadata: AudioMetadata,
        silenceDetectionService: any SilenceDetectionServicing,
        update: (PipelineUpdate) -> Void,
        silenceAnalysisCache: JobSilenceAnalysisCache
    ) async throws -> AudioSegmentationPlan {
        let limitDescription = String(format: "%.0f", segmentLimit / 60)
        let hardPlan = try AudioSegmentPlanner.makePlan(
            sourceDuration: metadata.duration,
            maximumSegmentDuration: segmentLimit
        )
        guard job.snapshot.silenceAwareCloudSegmentation, hardPlan.requiresSplitting else {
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
                update(.log(level: "info", message: "未找到合適靜音切點，維持 \(limitDescription) 分鐘硬切。"))
                return hardPlan
            }
            let boundaries = adjusted.segments.dropLast()
                .map { String(format: "%.1f", $0.endSeconds) }
                .joined(separator: "、")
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

    static func adaptiveCloudSplitBoundary(
        for record: AudioSegmentRecord,
        openAI: Bool,
        silenceAware: Bool,
        minimumChildDuration: TimeInterval,
        silenceAnalysisCache: JobSilenceAnalysisCache,
        silenceDetectionService: any SilenceDetectionServicing,
        update: @escaping (PipelineUpdate) -> Void
    ) async throws -> TimeInterval? {
        if openAI && ((record.splitDepth ?? 0) > 0 || record.durationSeconds < 60) {
            return nil
        }
        return try await CloudAdaptiveSilenceCoordinator.splitBoundary(
            duration: record.durationSeconds,
            splitDepth: record.splitDepth ?? 0,
            startSeconds: record.startSeconds,
            silenceAware: silenceAware,
            minimumChildDuration: openAI ? 30 : minimumChildDuration,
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
        guard boundaryOffset > 0, boundaryOffset < record.durationSeconds else {
            return nil
        }
        let boundary = record.startSeconds + boundaryOffset
        let nextDepth = max(record.splitDepth ?? 0, 0) + 1
        let parentStem = URL(fileURLWithPath: record.outputPath)
            .deletingPathExtension()
            .lastPathComponent

        func child(suffix: String, start: TimeInterval, end: TimeInterval) -> AudioSegmentRecord {
            AudioSegmentRecord(
                segmentIndex: 0,
                segmentCount: 0,
                startSeconds: start,
                endSeconds: end,
                audioPath: segmentsDirectory.appendingPathComponent("\(parentStem)-\(suffix).mp3").path,
                outputPath: segmentsDirectory.appendingPathComponent("\(parentStem)-\(suffix).txt").path,
                splitDepth: nextDepth,
                rootSegmentID: record.rootSegmentID,
                turnsPath: record.turnsPath != nil
                    ? segmentsDirectory.appendingPathComponent("\(parentStem)-\(suffix).turns.json").path
                    : nil
            )
        }

        return [
            child(suffix: "a", start: record.startSeconds, end: boundary),
            child(suffix: "b", start: boundary, end: record.endSeconds)
        ]
    }

    static func prepareCloudSegmentAudio(
        record: AudioSegmentRecord,
        totalSegments: Int,
        baseProgress: Double,
        job: TranscriptionJob,
        sourceURL: URL,
        metadata: AudioMetadata,
        segmentLimit: TimeInterval,
        openAI: Bool,
        serviceDisplay: String,
        segmentManifest: inout AudioSegmentManifest,
        segmentManifestURL: URL,
        currentStage: PipelineStageTracker,
        budget: CloudSegmentBudget,
        ffmpegService: FFmpegService,
        probeService: AudioProbeService,
        update: @escaping (PipelineUpdate) -> Void
    ) async throws {
        let segmentIndex = record.segmentIndex
        let audioURL = URL(fileURLWithPath: record.audioPath)
        try budget.checkRemaining(stage: "extract")
        currentStage.set(.convertingAudio)
        update(.stage(.convertingAudio))
        update(.progress(current: baseProgress, total: 100, unit: "preparing|\(segmentIndex)|\(totalSegments)"))
        update(.log(level: "info", message: totalSegments > 1
            ? "［第 \(segmentIndex)/\(totalSegments) 段］正在截取並壓縮音訊。"
            : "正在壓縮音訊為 16kHz 單聲道 MP3 以傳送至 \(serviceDisplay)。"))
        try await budget.withDeadline(stage: "extract") {
            if totalSegments == 1, job.sourceSlice == nil, !openAI {
                try await ffmpegService.compressForCloud(
                    sourceURL: sourceURL, destinationURL: audioURL, duration: metadata.duration
                ) { current, total in
                    let fraction = total > 0 ? min(max(current / total, 0), 1) : 0
                    update(.progress(current: baseProgress + fraction * 6.0, total: 100, unit: "preparing|\(segmentIndex)|\(totalSegments)"))
                }
            } else {
                try await ffmpegService.extractSegmentForCloud(
                    sourceURL: sourceURL, destinationURL: audioURL,
                    startSeconds: record.startSeconds, durationSeconds: record.durationSeconds
                )
            }
        }
        let preparedMetadata = try await budget.withDeadline(stage: "probe") {
            try await probeService.probe(audioURL, generatedSegment: true)
        }
        guard preparedMetadata.duration <= segmentLimit + 1.0 else {
            throw AudioSegmentationError.segmentOutputTooLong(
                index: segmentIndex, duration: preparedMetadata.duration, maximum: segmentLimit
            )
        }
        try segmentManifest.mark(segmentIndex: segmentIndex, status: .prepared)
        try OutputPublicationStore.writeSegmentManifest(segmentManifest, to: segmentManifestURL)
    }

    static func commitAdaptiveCloudSplit(
        record: AudioSegmentRecord,
        boundaryOffset: TimeInterval,
        children: [AudioSegmentRecord],
        openAI: Bool,
        partialURL: URL,
        diagnostic: CloudSegmentDiagnostic,
        segmentManifest: inout AudioSegmentManifest,
        segmentManifestURL: URL,
        update: (PipelineUpdate) -> Void
    ) throws {
        let segmentIndex = record.segmentIndex
        segmentManifest.discardedDiagnostics = (segmentManifest.discardedDiagnostics ?? []) + [diagnostic]
        try segmentManifest.replaceSegment(segmentIndex: segmentIndex, with: children)
        try OutputPublicationStore.writeSegmentManifest(segmentManifest, to: segmentManifestURL)
        let fileManager = FileManager.default
        try? fileManager.removeItem(atPath: record.audioPath)
        try? fileManager.removeItem(atPath: record.outputPath)
        try? fileManager.removeItem(at: partialURL)
        if let parentTurnsPath = record.turnsPath { try? fileManager.removeItem(atPath: parentTurnsPath) }
        update(.warning(
            code: "cloud_segment_split_max_tokens",
            message: String(
                format: openAI
                    ? "第 %d 段達音訊或輸出上限，已捨棄未完成稿並在 %.1f 秒處切成兩段重試；目前共 %d 段。"
                    : "第 %d 段達輸出上限，已捨棄截斷稿並在 %.1f 秒處切成兩段重試；目前共 %d 段。",
                segmentIndex, record.startSeconds + boundaryOffset, segmentManifest.expectedSegmentCount
            )
        ))
    }

    static func terminalTruncationError(
        from truncation: CloudOutputTruncatedError,
        record: AudioSegmentRecord,
        truncatedModel: String,
        minimumChildDuration: TimeInterval
    ) -> CloudOutputTruncatedError {
        CloudOutputTruncatedError(
            partialText: truncation.partialText,
            finishMessage: truncation.finishMessage,
            localDetail: String(
                format: "已停止自動重試：目前片段 %.1f 秒、切分深度 %d；最多切分 %d 層，子段不得短於 %.0f 秒。",
                record.durationSeconds, record.splitDepth ?? 0,
                CloudAdaptiveSegmentPlanner.productionMaximumSplitDepth, minimumChildDuration
            ),
            usage: truncation.usage,
            effectiveModelID: truncatedModel
        )
    }
}

public protocol SilenceDetectionServicing {
    /// The `-35dB`-style threshold the detector actually runs with.
    ///
    /// Phase 1 §3.2 persists the thresholds a plan was built from, and a
    /// recorded number that differs from the filter ffmpeg received would be
    /// false provenance. Defaults keep existing mocks honest without forcing
    /// every conformer to restate them.
    var noiseProfile: String { get }
    var minimumSilenceDuration: TimeInterval { get }

    func detect(
        sourceURL: URL,
        startSeconds: Double,
        durationSeconds: Double
    ) async throws -> [DetectedSilence]
}

public extension SilenceDetectionServicing {
    var noiseProfile: String { JobSilenceAnalysisCache.defaultNoiseProfile }
    var minimumSilenceDuration: TimeInterval {
        JobSilenceAnalysisCache.defaultMinimumSilenceDuration
    }
}

public final class SilenceDetectionService: SilenceDetectionServicing {
    private let executableURL: URL
    private let runner: ProcessRunner
    public let noiseProfile: String
    public let minimumSilenceDuration: TimeInterval

    public init(
        executableURL: URL,
        runner: ProcessRunner,
        noiseProfile: String = JobSilenceAnalysisCache.defaultNoiseProfile,
        minimumSilenceDuration: TimeInterval =
            JobSilenceAnalysisCache.defaultMinimumSilenceDuration
    ) {
        self.executableURL = executableURL
        self.runner = runner
        self.noiseProfile = noiseProfile
        self.minimumSilenceDuration = minimumSilenceDuration
    }

    public func detect(
        sourceURL: URL,
        startSeconds: Double = 0,
        durationSeconds: Double
    ) async throws -> [DetectedSilence] {
        var arguments = ["-nostdin", "-hide_banner", "-nostats"]
        if startSeconds > 0 {
            arguments += ["-ss", Self.seconds(startSeconds)]
        }
        arguments += ["-i", sourceURL.path]
        if durationSeconds > 0 {
            arguments += ["-t", Self.seconds(durationSeconds)]
        }
        arguments += [
            "-vn",
            "-af", "silencedetect=noise=\(noiseProfile):d=\(Self.seconds(minimumSilenceDuration))",
            "-f", "null",
            "-"
        ]

        let result = try await runner.run(
            executableURL: executableURL,
            arguments: arguments,
            timeout: max(120, durationSeconds * 3 + 120),
            inactivityTimeout: 5 * 60
        )
        return SilenceDetectionParser.parse(result.standardErrorText)
    }

    private static func seconds(_ value: Double) -> String {
        String(format: "%.3f", value)
    }
}
