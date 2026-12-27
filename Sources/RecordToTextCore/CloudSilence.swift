import Foundation

/// Only a local scan can authorize a silence marker. Ordinary model responses
/// still pass through the speech, glossary and prompt-echo validators.
extension CloudSegmentDiagnostic {
    var silenceMarker: String? {
        guard verifiedSilence == true, outcome == .completed else { return nil }
        return TranscriptTimestampValidator.range(start: startSeconds, end: endSeconds) + "\n[無語音]"
    }
}

extension PipelineResult {
    public func validatesPublishedText(_ text: String) -> Bool {
        if (try? OutputContractValidator.validate(text: text, path: outputURL.path)) != nil { return true }
        guard !containsSkippedAudio, let segments = cloudDiagnostics?.segments.filter({ $0.outcome == .completed }),
              !segments.isEmpty, segments.allSatisfy({ $0.silenceMarker != nil }) else { return false }
        return text == segments.compactMap(\.silenceMarker).joined(separator: "\n\n")
    }
}

extension SilenceDetectionService {
    /// The normal pause threshold is suitable for choosing cuts, but could
    /// discard quiet voices. Check the immutable original at a much lower
    /// threshold and require a single interval covering the entire range.
    static func confirmsSilence(source: URL, record: AudioSegmentRecord,
                                ffmpeg: URL, runner: ProcessRunner) async throws -> Bool {
        let detector = SilenceDetectionService(executableURL: ffmpeg, runner: runner,
                                               noiseProfile: "-90dB", minimumSilenceDuration: 0.05)
        do {
            let intervals = try await detector.detect(sourceURL: source, startSeconds: record.startSeconds,
                                                       durationSeconds: record.durationSeconds)
            return intervals.count == 1 && intervals[0].startSeconds == 0
                && intervals[0].endSeconds >= record.durationSeconds - 0.001
        } catch {
            try Task.checkCancellation()
            if error is CancellationError { throw error }
            // Inconclusive analysis never skips audio.
            return false
        }
    }
}
