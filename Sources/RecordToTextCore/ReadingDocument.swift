import CryptoKit
import Foundation

public struct AudioRange: Codable, Equatable, Hashable, Sendable {
    public let start: Int
    public let end: Int

    public init?(_ start: Int, _ end: Int) {
        guard start >= 0, end > start else { return nil }
        self.start = start
        self.end = end
    }

    public var duration: Int { end - start }

    public func relative(_ a: Int?, _ b: Int?) -> Self? {
        guard let a, let b, a >= 0, a < b, b <= duration else { return nil }
        return Self(start + a, start + b)
    }

    public static func clock(_ ms: Int) -> String {
        String(format: "%02d:%02d:%02d.%03d", ms / 3_600_000, ms / 60_000 % 60, ms / 1000 % 60, ms % 1000)
    }

    public var label: String { Self.clock(start) + " – " + Self.clock(end) }
}

public struct ReadingDocument: Sendable {
    public struct Anchor: Sendable {
        public let offset: Int
        public let range: AudioRange
    }

    public let file: URL
    public let version: String
    public let normalizedVersion: String
    public let text: String
    public let pages: [NSRange]
    public let anchors: [Anchor]
    private let turnStarts: [Int: Int]

    // Page boundaries and NSTextView selections both use UTF-16 offsets.
    // Only examine the grapheme at the proposed break, including after edits.
    public static func pageRanges(in text: String) -> [NSRange] {
        let ns = text as NSString
        var spans = [NSRange]()
        var start = 0
        while start < ns.length {
            let proposed = min(start + 24_000, ns.length)
            let end = NSMaxRange(ns.rangeOfComposedCharacterSequence(at: proposed - 1))
            spans.append(NSRange(location: start, length: end - start))
            start = end
        }
        return spans
    }

    public func estimatedTurnStart(at offset: Int) -> Int? {
        guard !turnStarts.isEmpty, offset >= 0, offset < text.utf16.count else { return nil }
        let line = (text as NSString).lineRange(for: NSRange(location: offset, length: 0))
        return turnStarts[line.location]
    }

    public init(file: URL) throws {
        let data = try Data(contentsOf: file)
        guard let content = String(data: data, encoding: .utf8), !content.isEmpty else {
            throw CocoaError(.fileReadCorruptFile)
        }
        self.file = file
        version = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
        if content.utf8.contains(13) {
            let normalized = content
                .replacingOccurrences(of: "\r\n", with: "\n")
                .replacingOccurrences(of: "\r", with: "\n")
            normalizedVersion = SHA256.hash(data: Data(normalized.utf8)).map { String(format: "%02x", $0) }.joined()
        } else {
            normalizedVersion = version
        }
        text = content
        let ns = content as NSString
        try Task.checkCancellation()
        pages = Self.pageRanges(in: content)

        // AstraTurns renders absolute, not slice-relative, turn starts. A
        // start is only an estimate and never supplies the end of a sentence.
        let turnRegex = try NSRegularExpression(
            pattern: #"(?m)^約 (\d{2,6}):([0-5]\d):([0-5]\d)\.(\d{3})　(?:片段 |講者不明：)"#
        )
        var starts = [Int: Int]()
        for match in turnRegex.matches(in: content, range: NSRange(location: 0, length: ns.length)) {
            try Task.checkCancellation()
            let fields = (1...4).compactMap { Int(ns.substring(with: match.range(at: $0))) }
            guard fields.count == 4 else { continue }
            starts[match.range.location] = ((fields[0] * 60 + fields[1]) * 60 + fields[2]) * 1000 + fields[3]
        }
        turnStarts = starts

        let anchorRegex = try NSRegularExpression(
            pattern: #"(?m)^\[(\d+(?::\d\d){1,2})\s*[-–]\s*(\d+(?::\d\d){1,2})\]"#
        )
        anchors = anchorRegex.matches(in: content, range: NSRange(location: 0, length: ns.length)).compactMap { match in
            func ms(_ index: Int) -> Int? {
                let parts = ns.substring(with: match.range(at: index)).split(separator: ":").compactMap { Int($0) }
                guard parts.count >= 2,
                      parts[0] < 100_000,
                      parts.dropFirst().allSatisfy({ $0 < 60 }) else {
                    return nil
                }
                return parts.reduce(0) { $0 * 60 + $1 } * 1000
            }
            guard let startMS = ms(1), let endMS = ms(2), let range = AudioRange(startMS, endMS) else {
                return nil
            }
            return Anchor(offset: match.range.location, range: range)
        }
    }

    public static func hits(_ query: String, in text: String, exact: Bool = false) throws -> [NSRange] {
        guard !query.isEmpty else { return [] }
        let ns = text as NSString
        var ranges = [NSRange]()
        var start = 0
        while start < ns.length {
            try Task.checkCancellation()
            let found = ns.range(
                of: query,
                options: exact ? [.literal] : [.caseInsensitive],
                range: NSRange(location: start, length: ns.length - start)
            )
            guard found.location != NSNotFound, found.length > 0 else { break }
            ranges.append(found)
            start = exact ? found.location + 1 : NSMaxRange(found)
        }
        return ranges
    }

    public func verify() throws {
        guard try FileIntegrity.sha256(of: file) == version else {
            throw ReaderError.changed
        }
    }

    public func matches(_ evidence: TranscriptEvidence) -> Bool {
        evidence.outputHash == version || evidence.outputHash == normalizedVersion
    }

    public func saving(_ copy: String, suffix: String = "_校訂", standalone: Bool = false) throws -> URL {
        if !standalone { try verify() }
        guard !copy.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw ReaderError.invalid
        }
        for _ in 0..<100 {
            let url = OutputNameBuilder.availableOutputURL(
                sourceURL: file,
                directory: file.deletingLastPathComponent(),
                suffix: suffix
            )
            try Task.checkCancellation()
            do {
                try AtomicFileWriter.writeTextNew(copy, to: url)
                return url
            } catch AtomicFileWriterError.destinationExists {
                continue
            }
        }
        throw CocoaError(.fileWriteFileExists)
    }
}

public enum ReaderError: LocalizedError {
    case changed
    case invalid

    public var errorDescription: String? {
        self == .changed ? "原稿已變更，請重新載入或另存獨立建議。" : "請先確認選段及內容。"
    }
}
