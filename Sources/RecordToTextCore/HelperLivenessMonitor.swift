import Foundation

public final class HelperLivenessMonitor: @unchecked Sendable {
    private let lock = NSLock()
    private var lastActivityAt: Date
    private var hasEmittedWarning = false

    public init(startedAt: Date = Date()) {
        self.lastActivityAt = startedAt
    }

    public func recordActivity(at date: Date = Date()) {
        lock.withLock {
            lastActivityAt = date
            hasEmittedWarning = false
        }
    }

    public func consumeWarningIfInactive(
        now: Date = Date(),
        timeout: TimeInterval
    ) -> Bool {
        lock.withLock {
            guard !hasEmittedWarning else {
                return false
            }
            guard now.timeIntervalSince(lastActivityAt) >= timeout else {
                return false
            }
            hasEmittedWarning = true
            return true
        }
    }

    public func isInactive(
        now: Date = Date(),
        timeout: TimeInterval
    ) -> Bool {
        lock.withLock {
            now.timeIntervalSince(lastActivityAt) >= timeout
        }
    }

    static func helperStage(_ value: String) -> TranscriptionStage? {
        switch value {
        case "validating": return .validating
        case "preparing_runtime": return .preparingRuntime
        case "downloading_model": return .downloadingModel
        case "loading_model": return .loadingModel
        case "transcribing": return .transcribing
        default: return nil
        }
    }

    static func forward(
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
            if !suppressProgress,
               let current = event.current,
               let total = event.total,
               let unit = event.unit {
                update(.progress(current: current, total: total, unit: unit))
            }
        case "log":
            update(.log(level: event.level ?? "info", message: event.message ?? ""))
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
    static func overallProgress(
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
        let unit = requiresSplitting ? "percent|\(segmentIndex)|\(count)" : "percent"
        return .progress(current: min(max(current, 0), 95), total: 100, unit: unit)
    }

    static func makeLivenessTask(
        monitor: HelperLivenessMonitor,
        segmentIndex: Int,
        segmentCount: Int,
        requiresSplitting: Bool,
        pollNanoseconds: UInt64 = 5_000_000_000,
        timeout: TimeInterval = 30,
        update: @escaping (PipelineUpdate) -> Void
    ) -> Task<Void, Never> {
        Task {
            while !Task.isCancelled {
                do { try await Task.sleep(nanoseconds: pollNanoseconds) }
                catch { return }
                if monitor.consumeWarningIfInactive(timeout: timeout) {
                    let prefix = requiresSplitting ? "第 \(segmentIndex)／\(segmentCount) 段 " : ""
                    update(.warning(
                        code: "helper_unresponsive",
                        message: "\(prefix)ASR 已超過 30 秒沒有回報活動；工作仍在執行，可繼續等待或取消。"
                    ))
                }
            }
        }
    }

    static func handleEvent(
        _ event: HelperEvent,
        monitor: HelperLivenessMonitor,
        withinSegmentProgress: SegmentProgressBox,
        segmentIndex: Int,
        segmentCount: Int,
        requiresSplitting: Bool,
        currentStage: PipelineStageTracker,
        update: @escaping (PipelineUpdate) -> Void
    ) {
        monitor.recordActivity()
        var shouldForward = true
        if event.type == "stage", let value = event.value, let stage = helperStage(value) {
            if requiresSplitting, segmentIndex > 1, stage == .loadingModel {
                shouldForward = false
            } else {
                currentStage.set(stage)
            }
        }
        if event.type == "progress", let current = event.current, let total = event.total, total > 0 {
            withinSegmentProgress.value = min(max(current / total, 0), 1)
            update(overallProgress(
                segmentIndex: segmentIndex, segmentCount: segmentCount,
                withinSegment: withinSegmentProgress.value, requiresSplitting: requiresSplitting
            ))
            shouldForward = false
        } else if requiresSplitting, event.type == "stage" || event.type == "heartbeat" {
            update(overallProgress(
                segmentIndex: segmentIndex, segmentCount: segmentCount,
                withinSegment: withinSegmentProgress.value, requiresSplitting: true
            ))
        }
        if shouldForward {
            forward(event: event, suppressProgress: true, update: update)
        }
    }
}

/// Thread-safe holder for in-segment progress while helper events arrive.
final class SegmentProgressBox: @unchecked Sendable {
    private let lock = NSLock()
    private var storage = 0.0

    var value: Double {
        get { lock.withLock { storage } }
        set { lock.withLock { storage = newValue } }
    }
}
