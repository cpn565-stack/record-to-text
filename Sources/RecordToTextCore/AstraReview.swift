import Foundation

public struct AstraReview: Sendable {
    struct Response: Decodable, Sendable {
        let result: String
        let items: [Item]
    }

    public struct Item: Decodable, Sendable {
        public let block_id: String
        public let original: String
        public let suggestion: String
        public let kind: String
        public let note: String
        public let start_ms: Int?
        public let end_ms: Int?
    }

    public struct Difference: Sendable {
        public let item: Item
        public let audio: AudioRange?
        public fileprivate(set) var location: NSRange?
    }

    public let result: String
    public let differences: [Difference]
    public let usage: CloudUsageMetadata?
    private let base: String

    init(
        response: Response,
        text: String,
        range: NSRange,
        clip: AudioRange,
        usage: CloudUsageMetadata?
    ) throws {
        let items = response.items
        guard let selected = Range(range, in: text), items.count <= 512 else {
            throw OpenAIError.invalid
        }
        let block = String(text[selected])
        result = response.result
        if result == "no_speech" || result == "no_change" {
            guard items.isEmpty else { throw OpenAIError.invalid }
        } else if result == "changes" {
            guard items.contains(where: { $0.suggestion != $0.original && (!$0.original.isEmpty || $0.kind == "omission") }) else {
                throw OpenAIError.invalid
            }
        }
        base = text
        self.usage = usage
        var changes: [Difference] = []
        let ns = text as NSString
        // Match the entire line prefix even when the user selected just one
        // digit of a speaker label. Astra timestamps contain colons themselves.
        let clock = #"\d{2,}:\d\d:\d\d\.\d{3}"#
        let label = #"(?m)^\h*(?:\[[^\]\r\n]+\]\h*)?(?:約\h+\#(clock)\h+)?(?:片段\h+\#(clock)\h+·\h+)?[^\r\n：:【】\[\]]{1,40}[：:]"#
        let protected = try NSRegularExpression(pattern: label + #"|【[^】\r\n]+】|\[[^\]\r\n]+\]"#)
            .matches(in: text, range: ns.lineRange(for: range))
            .map(\.range)
        let forbidden = CharacterSet(charactersIn: "\r\n【】[]：:")

        for item in items {
            try Task.checkCancellation()
            var location: NSRange?
            if response.result == "changes",
               item.block_id == "b1",
               item.original != item.suggestion,
               !["omission", "uncertain", "speaker"].contains(item.kind),
               !item.original.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
               (item.original + item.suggestion).rangeOfCharacter(from: forbidden) == nil {
                let hits = try ReadingDocument.hits(item.original, in: block, exact: true)
                if hits.count == 1 {
                    let found = NSRange(location: range.location + hits[0].location, length: hits[0].length)
                    let intersectsProtected = protected.contains { NSIntersectionRange(found, $0).length > 0 }
                    if Range(found, in: text) != nil && !intersectsProtected {
                        location = found
                    }
                }
            }
            changes.append(.init(item: item, audio: clip.relative(item.start_ms, item.end_ms), location: location))
        }

        let locations = changes.map(\.location)
        for (index, candidate) in locations.enumerated() {
            if let candidate,
               locations.enumerated().contains(where: { otherIndex, other in
                   otherIndex != index && (other.map { NSIntersectionRange(candidate, $0).length > 0 } ?? false)
               }) {
                changes[index].location = nil
            }
        }
        differences = changes
    }

    public func applying(_ indices: Set<Int>) throws -> String {
        let edits: [(NSRange, String)] = try indices.map { index in
            guard differences.indices.contains(index),
                  let range = differences[index].location else {
                throw ReaderError.invalid
            }
            return (range, differences[index].item.suggestion)
        }
        let copy = NSMutableString(string: base)
        for (range, replacement) in edits.sorted(by: { $0.0.location > $1.0.location }) {
            copy.replaceCharacters(in: range, with: replacement)
        }
        return copy as String
    }
}

extension OpenAIClient {
    public func review(
        audio: Data,
        clip: AudioRange,
        text: String,
        selection: NSRange,
        keywords: [String],
        background: String
    ) async throws -> AstraReview {
        guard (1000...OpenAIMode.reviewLimitMS).contains(clip.duration),
              let range = Range(selection, in: text),
              background.unicodeScalars.count <= 500 else {
            throw OpenAIError.parameters
        }
        var context: [String: Any] = [
            "mode": "review",
            "clip_ms": clip.duration,
            "blocks": [["id": "b1", "text": String(text[range])]],
            "keywords": keywords
        ]
        if !background.isEmpty {
            context["background"] = background
        }
        let request = try AstraRequest(.review, ms: clip.duration, context: context)
        let (response, usage) = try await respond(
            audio: audio,
            request: request,
            budget: CloudSegmentBudget(limit: .seconds(180)),
            as: AstraReview.Response.self
        )
        return try AstraReview(response: response, text: text, range: selection, clip: clip, usage: usage)
    }
}
