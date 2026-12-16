import Foundation

/// Keys are scoped to a single verified document and never serialized.
public struct AstraSpeakerKey: Hashable, Sendable {
    public let segment: Int
    public let speaker: Int
    public var label: String { "片段 \(segment + 1) · 講者 \(speaker)" }
}

/// An immutable projection of a verified Astra TXT driven strictly by its
/// verified `AstraTurnIndex`. NSTextView and both sides of each mapping use
/// UTF-16 offsets. The original text is always authoritative.
public struct AstraReadingEdition: Sendable {
    public struct Turn: Sendable {
        public let segment: Int
        public let bounds: AudioRange
        public let speaker: Int?
        public let candidate: String?
        public let confirmed: String?
        public var key: AstraSpeakerKey? {
            speaker.map { .init(segment: segment, speaker: $0) }
        }
        public let start: Int?
        public let end: Int?
        public let uncertain: Bool
        public let source: NSRange
        public let display: NSRange

        public func span(reading: Bool) -> NSRange {
            reading ? display : source
        }

        public var label: String {
            confirmed ?? speaker.map { "講者 \($0)" } ?? "講者不明"
        }
    }

    public let text: String
    public let turns: [Turn]
    public let questions: [Turn]
    public let pages: [NSRange]
    public let segmentCount: Int
    public let document: ReadingDocument
    public let index: AstraTurnIndex

    public init?(
        job: RecentJobSummary,
        document: ReadingDocument,
        index: AstraTurnIndex?,
        confirmed: [AstraSpeakerKey: String] = [:]
    ) {
        guard job.backendType == .openAI,
              job.modelID == OpenAIMode.deep.rawValue,
              job.stage == .completed,
              job.resolvedOutputCompleteness != .hasGaps,
              let evidence = job.evidence,
              document.matches(evidence),
              evidence.source.bytes > 0,
              [OpenAIMode.deep.contract, "transcript_turns_v2"].contains(evidence.contract),
              evidence.endMs < 1_000_000_000_000,
              let audio = AudioRange(evidence.startMs, evidence.endMs),
              let index,
              index.schemaVersion == AstraTurnIndex.currentSchemaVersion,
              index.jobID == job.id,
              index.contract == evidence.contract,
              document.version == index.outputSHA256 || document.normalizedVersion == index.outputSHA256,
              let rows = Self.buildRows(
                from: index,
                audio: audio,
                contract: evidence.contract,
                document: document
              ) else {
            return nil
        }

        guard let projected = Self.project(
            rows: rows,
            segments: index.segments,
            document: document,
            confirmed: confirmed
        ) else {
            return nil
        }

        self.document = document
        self.index = index
        self.text = projected.text
        self.turns = projected.turns
        self.questions = projected.turns.filter(\.uncertain)
        self.pages = ReadingDocument.pageRanges(in: projected.text)
        self.segmentCount = index.segments.count
    }

    public func suggestedURL(in directory: URL) -> URL {
        OutputNameBuilder.availableOutputURL(sourceURL: document.file, directory: directory, suffix: "_閱讀版")
    }

    public func export(to url: URL) throws {
        try export(to: url, checkpoint: nil)
    }

    func export(to url: URL, checkpoint: ((String) throws -> Void)?) throws {
        guard url.isFileURL,
              url.pathExtension.lowercased() == "txt",
              url.standardizedFileURL != document.file.standardizedFileURL else {
            throw ReaderError.invalid
        }
        try document.verify()
        try Task.checkCancellation()
        // The projection already uses LF. A user-selected folder may have
        // disappeared since preview. Never recreate it on a different volume.
        try AtomicFileWriter.writeNewInExistingDirectory(Data(text.utf8), to: url) { stage in
            try checkpoint?(stage)
            if stage == "beforeRename" {
                try document.verify()
            }
            try Task.checkCancellation()
        }
    }

    /// A selection crossing even a single synthetic separator has no safe edit range.
    public func translated(_ selection: NSRange, fromReading: Bool) -> NSRange? {
        guard let turn = turn(at: selection.location, reading: fromReading) else { return nil }
        let old = turn.span(reading: fromReading)
        guard selection.location >= old.location,
              selection.length >= 0,
              selection.length <= NSMaxRange(old) - selection.location else {
            return nil
        }
        let range = NSRange(
            location: turn.span(reading: !fromReading).location + (selection.location - old.location),
            length: selection.length
        )
        let ns = (fromReading ? document.text : text) as NSString
        if range.length > 0 {
            guard ns.rangeOfComposedCharacterSequences(for: range) == range else { return nil }
        } else if range.location < ns.length,
                  ns.rangeOfComposedCharacterSequence(at: range.location).location != range.location {
            return nil
        }
        return range
    }

    public func turn(at offset: Int, reading: Bool) -> Turn? {
        guard offset >= 0, offset != NSNotFound else { return nil }
        var lo = 0
        var hi = turns.count
        while lo < hi {
            let mid = (lo + hi) / 2
            if NSMaxRange(turns[mid].span(reading: reading)) <= offset {
                lo = mid + 1
            } else {
                hi = mid
            }
        }
        return lo < turns.count ? turns[lo] : turns.last
    }

    private struct Row {
        let heading: String?
        let segment: Int
        let speaker: Int?
        let start: Int?
        let end: Int?
        let source: NSRange
        let uncertain: Bool
        let candidate: String?

        func canJoin(_ previous: Self) -> Bool {
            guard heading == nil,
                  previous.segment == segment,
                  speaker != nil,
                  speaker == previous.speaker,
                  !uncertain,
                  !previous.uncertain,
                  let start,
                  let stop = previous.end else {
                return false
            }
            return (0...1200).contains(start - stop)
        }
    }

    private static let marker = "〔待確認〕"

    private static func requiresSpace(_ a: UInt8?, _ b: UInt8?) -> Bool {
        func alphanumeric(_ c: UInt8?) -> Bool {
            guard let c else { return false }
            return (48...57).contains(c) || (65...90).contains(c) || (97...122).contains(c)
        }
        return alphanumeric(a) && alphanumeric(b)
    }

    private static func project(
        rows: [Row],
        segments: [AstraTurnIndex.SegmentEntry],
        document: ReadingDocument,
        confirmed: [AstraSpeakerKey: String]
    ) -> (text: String, turns: [Turn])? {
        let source = document.text as NSString
        var output = segments.count > 1 ? "講者編號依片段重新起算" : ""
        var count = output.utf16.count
        func append(_ chunk: String) {
            count += chunk.utf16.count
            output += chunk
        }

        var spans = [Turn]()
        spans.reserveCapacity(rows.count)
        var groupSize = 0
        var groupLength = 0
        for (rowIndex, row) in rows.enumerated() {
            if Task.isCancelled { return nil }
            let body = source.substring(with: row.source)
            let key = row.speaker.map { AstraSpeakerKey(segment: row.segment, speaker: $0) }
            let name = key.flatMap { confirmed[$0] }
            if let name, !AstraReferences.validName(name) { return nil }
            if let heading = row.heading {
                if !output.isEmpty { append("\n\n") }
                append("\(heading)　片段 \(row.segment + 1)")
                if row.start == nil {
                    append("\n" + TranscriptTimestampValidator.reviewNotice)
                }
            }
            let gap = requiresSpace(output.utf8.last, body.utf8.first) ? " " : ""
            let nextLength = groupLength + gap.count + body.count
            if rowIndex > 0, groupSize < 4, nextLength <= 120, row.canJoin(rows[rowIndex - 1]) {
                append(gap)
                groupSize += 1
                groupLength = nextLength
            } else {
                append("\n\n" + (name ?? row.speaker.map { "講者 \($0)" } ?? "講者不明") + "：")
                if row.uncertain { append(marker) }
                groupSize = 1
                groupLength = body.count
            }
            let display = NSRange(location: count, length: row.source.length)
            append(body)
            spans.append(
                Turn(
                    segment: row.segment,
                    bounds: segments[row.segment].bounds,
                    speaker: row.speaker,
                    candidate: row.candidate,
                    confirmed: name,
                    start: row.start,
                    end: row.end,
                    uncertain: row.uncertain,
                    source: row.source,
                    display: display
                )
            )
        }

        // A composed character must never cross an insertion or label boundary.
        let shown = output as NSString
        for span in spans {
            guard shown.rangeOfComposedCharacterSequences(for: span.display) == span.display,
                  shown.substring(with: span.display).utf8.elementsEqual(source.substring(with: span.source).utf8) else {
                return nil
            }
        }
        return (output, spans)
    }

    private static func buildRows(
        from index: AstraTurnIndex,
        audio: AudioRange,
        contract: String,
        document: ReadingDocument
    ) -> [Row]? {
        guard !index.segments.isEmpty else { return nil }
        var expectedStart = audio.start
        var normalizedRanges = [NSRange]()
        for segment in index.segments {
            guard !segment.turns.isEmpty,
                  segment.bounds.start == expectedStart,
                  segment.bounds.end <= audio.end else {
                return nil
            }
            expectedStart = segment.bounds.end
            for turn in segment.turns {
                normalizedRanges.append(turn.sourceRange)
            }
        }
        guard expectedStart == audio.end, !normalizedRanges.isEmpty else { return nil }

        let needsCRLFMap = document.version != index.outputSHA256 && document.normalizedVersion == index.outputSHA256
        let rawRanges: [NSRange]
        if needsCRLFMap {
            guard let mapped = mapNormalizedRanges(normalizedRanges, in: document.text) else { return nil }
            rawRanges = mapped
        } else {
            rawRanges = normalizedRanges
        }

        let source = document.text as NSString
        var rows = [Row]()
        rows.reserveCapacity(rawRanges.count)
        var cursor = 0
        var previousRawEnd = 0

        for (segmentIndex, segment) in index.segments.enumerated() {
            var lastBucket = -1
            var previousStart = -1
            for (turnIndex, turn) in segment.turns.enumerated() {
                if Task.isCancelled { return nil }
                if let speaker = turn.speaker, speaker <= 0 { return nil }
                let rawRange = rawRanges[cursor]
                cursor += 1
                guard rawRange.location >= previousRawEnd,
                      rawRange.length > 0,
                      rawRange.location <= source.length - rawRange.length,
                      source.rangeOfComposedCharacterSequences(for: rawRange) == rawRange,
                      !source.substring(with: rawRange).trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                    return nil
                }
                previousRawEnd = NSMaxRange(rawRange)

                guard let headingResult = resolveHeading(
                    for: turn,
                    turnIndex: turnIndex,
                    segment: segment,
                    lastBucket: lastBucket,
                    previousStart: previousStart
                ) else {
                    return nil
                }
                lastBucket = headingResult.lastBucket
                previousStart = headingResult.previousStart

                guard let candidate = resolveCandidate(for: turn, contract: contract) else {
                    return nil
                }

                rows.append(
                    Row(
                        heading: headingResult.heading,
                        segment: segmentIndex,
                        speaker: turn.speaker,
                        start: turn.startMs,
                        end: turn.endMs,
                        source: rawRange,
                        uncertain: turn.uncertain,
                        candidate: candidate.value
                    )
                )
            }
        }
        return rows
    }

    private static func resolveHeading(
        for turn: AstraTurnIndex.TurnEntry,
        turnIndex: Int,
        segment: AstraTurnIndex.SegmentEntry,
        lastBucket: Int,
        previousStart: Int
    ) -> (heading: String?, lastBucket: Int, previousStart: Int)? {
        if segment.timestampNeedsReview {
            guard turn.startMs == nil, turn.endMs == nil else { return nil }
            return (turnIndex == 0 ? segment.bounds.heading : nil, lastBucket, previousStart)
        }
        guard let start = turn.startMs,
              let end = turn.endMs,
              start >= segment.bounds.start,
              end > start,
              end <= segment.bounds.end,
              start >= previousStart else {
            return nil
        }
        let bucket = (start - segment.bounds.start) / 300_000
        if turnIndex == 0 || bucket != lastBucket {
            let bucketStart = segment.bounds.start + bucket * 300_000
            guard let section = AudioRange(bucketStart, min(segment.bounds.end, bucketStart + 300_000)) else {
                return nil
            }
            return (section.heading, bucket, start)
        }
        return (nil, lastBucket, start)
    }

    private static func resolveCandidate(
        for turn: AstraTurnIndex.TurnEntry,
        contract: String
    ) -> (value: String?, Void)? {
        guard let rawCandidate = turn.candidateName else {
            return (nil, ())
        }
        guard AstraReferences.validName(rawCandidate) else {
            return nil
        }
        let allowed = contract == "transcript_turns_v2" && turn.speaker != nil && !turn.uncertain
        return (allowed ? rawCandidate : nil, ())
    }

    private static func mapNormalizedRanges(_ ranges: [NSRange], in rawText: String) -> [NSRange]? {
        let units = rawText.utf16
        var idx = units.startIndex
        var rawPos = 0
        var lfPos = 0

        func advance(to targetLF: Int) -> Int? {
            guard targetLF >= lfPos else { return nil }
            while lfPos < targetLF {
                guard idx < units.endIndex else { return nil }
                let unit = units[idx]
                idx = units.index(after: idx)
                rawPos += 1
                if unit == 0x000D, idx < units.endIndex, units[idx] == 0x000A {
                    idx = units.index(after: idx)
                    rawPos += 1
                }
                lfPos += 1
            }
            return rawPos
        }

        var mapped = [NSRange]()
        mapped.reserveCapacity(ranges.count)
        var previousEnd = 0
        for range in ranges {
            guard range.location >= previousEnd,
                  range.length > 0,
                  let rawStart = advance(to: range.location),
                  let rawEnd = advance(to: NSMaxRange(range)),
                  rawEnd > rawStart else {
                return nil
            }
            mapped.append(NSRange(location: rawStart, length: rawEnd - rawStart))
            previousEnd = NSMaxRange(range)
        }
        return mapped
    }
}
