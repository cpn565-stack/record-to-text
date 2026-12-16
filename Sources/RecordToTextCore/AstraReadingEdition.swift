import Foundation

/// Keys are scoped to a single verified document and never serialized.
public struct AstraSpeakerKey: Hashable, Sendable {
    public let segment: Int
    public let speaker: Int
    public var label: String { "片段 \(segment + 1) · 講者 \(speaker)" }
}

/// An immutable projection of a verified Astra TXT. NSTextView and both sides
/// of each mapping use UTF-16 offsets. The original text is always authoritative.
public struct AstraReadingEdition: Sendable {
    public struct Turn: Sendable {
        public let segment: Int
        public let bounds: AudioRange
        public let speaker: Int?
        public let candidate: String?
        public let confirmed: String?
        public var key: AstraSpeakerKey? { speaker.map { .init(segment:segment,speaker:$0) } }
        public let start: Int?
        public let end: Int?
        public let uncertain: Bool
        public let source: NSRange
        public let display: NSRange

        public func span(reading: Bool) -> NSRange { reading ? display : source }
        public var label: String { confirmed ?? speaker.map { "講者 \($0)" } ?? "講者不明" }
    }

    public let text: String
    public let turns: [Turn]
    public let questions: [Turn]
    public let pages: [NSRange]
    public let segmentCount: Int
    public let document: ReadingDocument

    public init?(job: RecentJobSummary, document: ReadingDocument, confirmed: [AstraSpeakerKey:String] = [:]) {
        guard job.backendType == .openAI, job.modelID == OpenAIMode.deep.rawValue,
              job.stage == .completed, job.resolvedOutputCompleteness != .hasGaps,
              let evidence = job.evidence, document.matches(evidence),
              evidence.source.bytes > 0, [OpenAIMode.deep.contract, "transcript_turns_v2"].contains(evidence.contract),
              evidence.endMs < 1_000_000_000_000,
              let audio = AudioRange(evidence.startMs, evidence.endMs),
              let segments = Self.segments(for: job, audio: audio),
              let rows = Self.parse(document.text, segments: segments) else { return nil }
        let source = document.text as NSString
        var output = segments.count > 1 ? "講者編號依片段重新起算" : ""
        var count = output.utf16.count
        func append(_ s: String) { count += s.utf16.count; output += s }
        var spans = [Turn]()
        var groupSize = 0, groupLength = 0
        for (index, row) in rows.enumerated() {
            if Task.isCancelled { return nil }
            let body = source.substring(with: row.source)
            let key = row.speaker.map { AstraSpeakerKey(segment:row.segment,speaker:$0) }
            let name = key.flatMap { confirmed[$0] }
            if let name, !AstraReferences.validName(name) { return nil }
            if let heading = row.heading {
                if !output.isEmpty { append("\n\n") }
                append("\(heading)　片段 \(row.segment + 1)")
                if row.start == nil { append("\n" + TranscriptTimestampValidator.reviewNotice) }
            }
            let gap = Self.requiresSpace(output.utf8.last, body.utf8.first) ? " " : ""
            let nextLength = groupLength + gap.count + body.count
            if index > 0, groupSize < 4, nextLength <= 120, row.canJoin(rows[index - 1]) {
                append(gap)
                groupSize += 1
                groupLength = nextLength
            } else {
                append("\n\n" + (name ?? row.speaker.map { "講者 \($0)" } ?? "講者不明") + "：")
                if row.uncertain { append(Self.marker) }
                groupSize = 1
                groupLength = body.count
            }
            let display = NSRange(location: count, length: row.source.length)
            append(body)
            spans.append(Turn(segment: row.segment, bounds: segments[row.segment].range, speaker: row.speaker,
                              candidate: evidence.contract == "transcript_turns_v2" ? row.candidate : nil, confirmed:name,
                              start: row.start, end: row.end, uncertain: row.uncertain,
                              source: row.source, display: display))
        }
        // A composed character must never cross an insertion or label boundary.
        let shown = output as NSString
        for span in spans {
            guard shown.rangeOfComposedCharacterSequences(for: span.display) == span.display,
                  shown.substring(with: span.display).utf8.elementsEqual(source.substring(with: span.source).utf8)
            else { return nil }
        }
        self.document = document
        text = output
        turns = spans
        questions = spans.filter(\.uncertain)
        pages = ReadingDocument.pageRanges(in: output)
        segmentCount = segments.count
    }

    public func suggestedURL(in directory: URL) -> URL {
        OutputNameBuilder.availableOutputURL(sourceURL: document.file, directory: directory, suffix: "_閱讀版")
    }

    public func export(to url: URL) throws {
        try export(to: url, checkpoint: nil)
    }

    func export(to url: URL, checkpoint: ((String) throws -> Void)?) throws {
        guard url.isFileURL, url.pathExtension.lowercased() == "txt",
              url.standardizedFileURL != document.file.standardizedFileURL else { throw ReaderError.invalid }
        try document.verify()
        try Task.checkCancellation()
        // The projection already uses LF. A user-selected folder may have
        // disappeared since preview. Never recreate it on a different volume.
        try AtomicFileWriter.writeNewInExistingDirectory(Data(text.utf8), to: url) { stage in
            try checkpoint?(stage)
            if stage == "beforeRename" { try document.verify() }
            try Task.checkCancellation()
        }
    }

    /// A selection crossing even a single synthetic separator has no safe edit range.
    public func translated(_ selection: NSRange, fromReading: Bool) -> NSRange? {
        guard let turn = turn(at: selection.location, reading: fromReading) else { return nil }
        let old = turn.span(reading: fromReading)
        guard selection.location >= old.location, selection.length >= 0,
              selection.length <= NSMaxRange(old) - selection.location else { return nil }
        let range = NSRange(location: turn.span(reading: !fromReading).location + (selection.location - old.location),
                            length: selection.length)
        let ns = (fromReading ? document.text : text) as NSString
        if range.length > 0 {
            guard ns.rangeOfComposedCharacterSequences(for: range) == range else { return nil }
        } else if range.location < ns.length, ns.rangeOfComposedCharacterSequence(at: range.location).location != range.location {
            return nil
        }
        return range
    }

    public func turn(at offset: Int, reading: Bool) -> Turn? {
        guard offset >= 0, offset != NSNotFound else { return nil }
        var lo = 0, hi = turns.count
        while lo < hi {
            let mid = (lo + hi) / 2
            if NSMaxRange(turns[mid].span(reading: reading)) <= offset { lo = mid + 1 } else { hi = mid }
        }
        return lo < turns.count ? turns[lo] : turns.last
    }

    private struct Segment {
        let range: AudioRange
        let review: TranscriptTimestampReview?
    }
    private struct Row {
        let heading: String?
        let segment: Int
        let speaker: Int?
        let start: Int?
        var end: Int?
        let source: NSRange
        let uncertain: Bool
        let afterBlank: Bool
        var candidate: String? = nil

        func canJoin(_ previous: Self) -> Bool {
            guard heading == nil, !afterBlank, previous.segment == segment, speaker != nil, speaker == previous.speaker,
                  !uncertain, !previous.uncertain, let start, let before = previous.start else { return false }
            if let stop = previous.end { return (0...1200).contains(start - stop) }
            return (1...2000).contains(start - before)
        }
    }

    private static func requiresSpace(_ a: UInt8?, _ b: UInt8?) -> Bool {
        func alphanumeric(_ c: UInt8?) -> Bool {
            guard let c else { return false }
            return (48...57).contains(c) || (65...90).contains(c) || (97...122).contains(c)
        }
        return alphanumeric(a) && alphanumeric(b)
    }

    private static func segments(for job: RecentJobSummary, audio: AudioRange) -> [Segment]? {
        let completed = job.cloudDiagnostics?.segments.filter { $0.outcome == .completed } ?? []
        if completed.isEmpty { return [Segment(range: audio, review: nil)] }
        var result = [Segment]()
        var next = audio.start
        for s in completed.sorted(by: { $0.startSeconds < $1.startSeconds }) {
            guard (0..<1e9).contains(s.startSeconds), (0..<1e9).contains(s.endSeconds),
                  let r = AudioRange(Int((s.startSeconds * 1000).rounded()), Int((s.endSeconds * 1000).rounded())),
                  r.start == next, r.end <= audio.end else { return nil }
            result.append(Segment(range: r, review: s.timestampReview))
            next = r.end
        }
        return next == audio.end ? result : nil
    }

    private static let marker = "〔待確認〕"
    private static let clock = #"[0-9]{2,6}:[0-5][0-9]:[0-5][0-9]\.[0-9]{3}"#
    private static let prefix = try! NSRegularExpression(pattern:
        #"^(?:約 (\#(clock))　)?(?:片段 (\#(clock)) · S([1-9][0-9]{0,6})|講者不明)：(〔待確認〕)?"#)
    private static func time(_ string: String) -> Int? {
        let fields = string.split(whereSeparator: { $0 == ":" || $0 == "." }).compactMap { Int($0) }
        guard fields.count == 4 else { return nil }
        return ((fields[0] * 60 + fields[1]) * 60 + fields[2]) * 1000 + fields[3]
    }

    private static func parse(_ text: String, segments: [Segment]) -> [Row]? {
        let ns = text as NSString
        var rows = [Row](), segment = 0, offset = 0
        var heading: String?, warning = false, blank = false
        var title: String?, lastBucket = -1
        while offset < ns.length {
            if Task.isCancelled { return nil }
            var end = 0, next = 0
            ns.getLineStart(nil, end: &next, contentsEnd: &end, for: NSRange(location: offset, length: 0))
            let range = NSRange(location: offset, length: end - offset)
            offset = next
            if range.length == 0 { blank = true; continue }
            let line = ns.substring(with: range)
            if line == TranscriptTimestampValidator.reviewNotice {
                guard heading != nil, !warning else { return nil }
                warning = true
                continue
            }
            if line.first == "[" {
                guard heading == nil, !warning else { return nil }
                heading = line
                continue
            }
            guard let match = prefix.firstMatch(in: line, options: [.anchored],
                    range: NSRange(location:0,length:range.length)) else { return nil }
            func field(_ i: Int) -> String? {
                let r = match.range(at: i)
                return r.location == NSNotFound ? nil : (line as NSString).substring(with:r)
            }
            let start = field(1).flatMap(time)
            let base = field(2).flatMap(time)
            if let heading {
                if !rows.isEmpty, segment + 1 < segments.count {
                    let candidate = segments[segment + 1].range
                    if base == candidate.start || (base == nil && (start.map { $0 >= candidate.start } ?? (candidate.heading == heading))) {
                        segment += 1
                        lastBucket = -1
                    }
                }
                let span = segments[segment].range
                let bucket: Int
                if let start, !warning, start >= span.start, start < span.end {
                    bucket = (start - span.start) / 300000
                    let a = span.start + bucket * 300000
                    guard AudioRange(a, min(span.end, a + 300000))?.heading == heading else { return nil }
                } else {
                    guard warning, start == nil, span.heading == heading else { return nil }
                    bucket = 0
                }
                guard bucket > lastBucket, segments[segment].review.map({ $0.needsReview == warning }) ?? true else { return nil }
                lastBucket = bucket
                title = heading
            }
            let bounds = segments[segment].range
            guard title != nil, base == nil || base == bounds.start else { return nil }
            if let start {
                guard start >= bounds.start, start < bounds.end, (start - bounds.start) / 300000 == lastBucket,
                      heading != nil || rows.last?.start != nil, start >= (rows.last?.start ?? 0) else { return nil }
            } else if !warning && (heading != nil || rows.last?.start != nil) { return nil }
            let body = NSRange(location: range.location + match.range.length, length: range.length - match.range.length)
            guard body.length > 0, ns.rangeOfComposedCharacterSequences(for: body) == body,
                  !ns.substring(with: body).trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
            rows.append(Row(heading: heading, segment: segment, speaker: field(3).flatMap(Int.init),
                            start: start, end: nil, source: body, uncertain: field(4) != nil, afterBlank:blank))
            blank = false
            heading = nil
            warning = false
        }
        guard !rows.isEmpty, segment == segments.count - 1, heading == nil else { return nil }
        var first = 0
        for (index, s) in segments.enumerated() {
            var last = first
            while last < rows.count && rows[last].segment == index { last += 1 }
            guard last > first else { return nil }
            if let hints = s.review?.astraCandidates, hints.count <= 8 {
                for hint in hints where (0..<(last-first)).contains(hint.row) {
                    let i = first + hint.row
                    guard rows[i].speaker != nil, !rows[i].uncertain else { continue }
                    let body = ns.substring(with:rows[i].source)
                    rows[i].candidate = hint.verifiedName(in:body)
                }
            }
            if let times = s.review?.astraIntervals, times.count == last - first,
               times.enumerated().allSatisfy({ i, t in
                   t.start == rows[first + i].start && t.end > t.start && t.end <= s.range.end
               }) {
                for (i, t) in times.enumerated() { rows[first + i].end = t.end }
            }
            first = last
        }
        return rows
    }
}
