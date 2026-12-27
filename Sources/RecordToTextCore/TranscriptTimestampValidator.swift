import Foundation

public enum TranscriptTimestampIssue: String, Codable, Equatable, Sendable {
    case missingIntervals
    case invalidOrder
    case outsideSegment
    case malformedMarker
}

public struct TranscriptTimestampReview: Codable, Equatable, Sendable {
    public enum Disposition: String, Codable, Sendable {
        case unchanged
        case boundsCorrected
        case segmentRangeOnly
    }
    public let disposition: Disposition
    public let issues: [TranscriptTimestampIssue]
    // Optional, absolute, numeric-only metadata. Older TXT files only have starts.
    public var astraIntervals: [AudioRange]? = nil
    public var astraCandidates: [AstraCandidate]? = nil
    public var discardedCandidateCount: Int? = nil
    /// Absolute seconds of the last heading when the model stopped well before
    /// the audio did. A separate optional field, not a new disposition, so an
    /// older build can still read the same journal after a rollback.
    public var possibleOmissionStart: Double? = nil
    public var missingEarlierHeadings: Bool? = nil
    public var needsReview: Bool { disposition == .segmentRangeOnly || missingEarlierHeadings == true }
    public var suspectsOmission: Bool { possibleOmissionStart != nil }
}

public struct TranscriptTimestampResult: Equatable, Sendable {
    public let text: String
    public let review: TranscriptTimestampReview
}

/// Checks heading structure, not acoustic alignment or transcript completeness.
/// Only audio boundaries are authoritative; missing internal alignment is never invented.
public enum TranscriptTimestampValidator {
    public static let reviewNotice = "[時間標記提示：本段時間標記不完整或不可靠，以下僅標示實際音訊範圍；段內時間待核對。]"
    /// A shorter gap stays a timing question: the last heading often closes at
    /// the final utterance instead of the end of the audio.
    public static let omissionThresholdSeconds = 30.0
    private static let omissionMarker = try? NSRegularExpression(
        pattern: #"^\s*\[漏稿提示：約 (\d{1,6}:\d{2}) 之後可能漏稿，[^\]]*\]\s*$"#
    )
    private static let marker = try? NSRegularExpression(
        pattern: #"^\s*\[(\d{1,6}:\d{2}(?::\d{2})?)\s*[-–—－]\s*(\d{1,6}:\d{2}(?::\d{2})?)\]\s*$"#
    )
    private static let markerLike = try? NSRegularExpression(
        pattern: #"^\s*\[\d[^\]]*[:：][^\]]*[-–—－][^\]]*\]\s*$"#
    )

    public static func timestamp(_ seconds: Double) -> String {
        let value = Int(max(0, seconds).rounded(.down))
        return String(format: "%02d:%02d", value / 60, value % 60)
    }

    public static func range(start: Double, end: Double) -> String {
        "[\(timestamp(start)) - \(timestamp(end))]"
    }

    public static func omissionNotice(after: Double, end: Double) -> String {
        "[漏稿提示：約 \(timestamp(after)) 之後可能漏稿，本段音訊到 \(timestamp(end))，請核對錄音。]"
    }

    public static func validate(text: String, startSeconds: Double, endSeconds: Double) -> TranscriptTimestampResult {
        // Invalid media bounds are handled by the audio planner, never guessed here.
        guard startSeconds.isFinite, endSeconds.isFinite, startSeconds >= 0,
              endSeconds > startSeconds, endSeconds < Double(Int.max / 2) else {
            return .init(text: text, review: .init(disposition: .unchanged, issues: []))
        }
        let start = floor(startSeconds)
        let end = floor(endSeconds)
        var lines = text.components(separatedBy: "\n")
        var headings: [(line: Int, start: Double, end: Double)] = []
        var headingLines = Set<Int>()
        var omissionLines = Set<Int>()
        var recordedOmission: Double?
        var issues: [TranscriptTimestampIssue] = []
        func flag(_ issue: TranscriptTimestampIssue) {
            if !issues.contains(issue) { issues.append(issue) }
        }
        for (index, line) in lines.enumerated() {
            let nsRange = NSRange(line.startIndex..., in: line)
            if line.trimmingCharacters(in: .whitespacesAndNewlines) == reviewNotice {
                headingLines.insert(index)
                flag(.missingIntervals)
            } else if let match = omissionMarker?.firstMatch(in: line, range: nsRange) {
                // Written by an earlier pass over the same text, for example
                // before a checkpoint was reused.
                omissionLines.insert(index)
                recordedOmission = Range(match.range(at: 1), in: line).flatMap { seconds(String(line[$0])) }
            } else if let match = marker?.firstMatch(in: line, range: nsRange) {
                headingLines.insert(index)
                guard let a = Range(match.range(at: 1), in: line),
                      let b = Range(match.range(at: 2), in: line),
                      let from = seconds(String(line[a])), let to = seconds(String(line[b])) else {
                    flag(.malformedMarker)
                    continue
                }
                headings.append((index, from, to))
            } else if markerLike?.firstMatch(in: line, range: nsRange) != nil {
                headingLines.insert(index)
                flag(.malformedMarker)
            }
        }

        if headings.isEmpty { flag(.missingIntervals) }
        var corrected = false
        for index in headings.indices {
            let original = headings[index]
            // Only the outer endpoints can be corrected without guessing which
            // utterance belongs to an internal five-minute boundary.
            // A small lead-in is common at a cut. A clock restarted at zero
            // is not reliable evidence of the absolute end of the speech.
            if index == 0, abs(original.start - start) <= 1 ||
                (original.start > 0 && original.start < start && start - original.start <= 15 && original.end > start) {
                headings[index].start = start
            }
            if index == headings.count - 1, original.end >= end - 1 {
                headings[index].end = end
            }
            let item = headings[index]
            if item.start < start || item.start >= end || item.end > end {
                flag(.outsideSegment)
            }
            if item.end <= item.start { flag(.invalidOrder) }
            if item.end - item.start > 301 { flag(.missingIntervals) }
            if index > 0 {
                let previous = headings[index - 1]
                if item.start < previous.end { flag(.invalidOrder) }
                if item.start > previous.end { flag(.missingIntervals) }
            }
            if item.start != original.start || item.end != original.end {
                lines[item.line] = range(start: item.start, end: item.end)
                corrected = true
            }
        }
        if let first = headings.first {
            if first.start != start { flag(.missingIntervals) }
            if lines[..<first.line].contains(where: { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }) {
                flag(.missingIntervals)
            }
        }
        if let last = headings.last, last.end != end { flag(.missingIntervals) }

        let omission = recordedOmission.flatMap { $0 > start && $0 < end ? $0 : nil }
            ?? earlyStop(headings.map { ($0.start, $0.end) }, start: start, end: end, issues: issues)
        if let omission, !issues.contains(where: { $0 != .missingIntervals }) {
            // The headings are in order and inside the audio. Collapsing them to
            // the whole range would hide the only clue about where it stopped.
            let body = lines.enumerated().filter { !omissionLines.contains($0.offset) }
                .map(\.element).joined(separator: "\n")
                .trimmingCharacters(in: .newlines)
            // An earlier pass may already have reduced the headings to the range.
            let rangeOnly = headings.count == 1 && headings[0].start == start && headings[0].end == end
            var review = TranscriptTimestampReview(
                disposition: rangeOnly ? .segmentRangeOnly : corrected ? .boundsCorrected : .unchanged, issues: issues)
            // A missing prefix or a hole between headings is independent
            // of the trailing omission. Keep the usable headings in the TXT.
            if let first = headings.first,
               first.start > start || zip(headings, headings.dropFirst()).contains(where: { $0.end < $1.start }) ||
                lines[..<first.line].contains(where: { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }) {
                review.missingEarlierHeadings = true
            }
            review.possibleOmissionStart = omission
            return .init(text: body + "\n\n" + omissionNotice(after: omission, end: end), review: review)
        }

        guard issues.isEmpty else {
            // Preserve every non-heading line in order, including speaker labels,
            // blank lines and incomplete utterances. This operation is idempotent.
            let body = lines.enumerated()
                .filter { !headingLines.contains($0.offset) && !omissionLines.contains($0.offset) }
                .map(\.element).joined(separator: "\n")
                .trimmingCharacters(in: .newlines)
            var review = TranscriptTimestampReview(disposition: .segmentRangeOnly, issues: issues)
            review.possibleOmissionStart = omission
            let tail = omission.map { "\n\n" + omissionNotice(after: $0, end: end) } ?? ""
            return .init(text: "\(range(start: start, end: end))\n\n\(reviewNotice)\n\n\(body)\(tail)",
                         review: review)
        }
        return .init(text: corrected ? lines.joined(separator: "\n") : text,
                     review: .init(disposition: corrected ? .boundsCorrected : .unchanged, issues: []))
    }

    /// Headings are the only evidence of how far the model listened, so this
    /// reports a suspicion and never a confirmed gap.
    private static func earlyStop(_ headings: [(start: Double, end: Double)], start: Double, end: Double,
                                  issues: [TranscriptTimestampIssue]) -> Double? {
        // A start before this segment means the model restarted its clock, and an
        // unreadable heading may be the one that reached the end.
        guard let reached = headings.map(\.end).max(), headings.allSatisfy({ $0.start >= start }),
              !issues.contains(.malformedMarker),
              reached > start, end - reached >= omissionThresholdSeconds else { return nil }
        return reached
    }

    private static func seconds(_ value: String) -> Double? {
        let parts = value.split(separator: ":").compactMap { Int($0) }
        guard (2...3).contains(parts.count), parts.last! < 60,
              parts.count == 2 || parts[1] < 60 else { return nil }
        return Double(parts.reduce(0) { $0 * 60 + $1 })
    }
}
