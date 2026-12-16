import CryptoKit
import Foundation

public struct AstraTurnIndex: Codable, Equatable, Sendable {
    public static let currentSchemaVersion = 1

    public struct SegmentEntry: Codable, Equatable, Sendable {
        public let bounds: AudioRange
        public let timestampNeedsReview: Bool
        public let turns: [TurnEntry]

        public init(
            bounds: AudioRange,
            timestampNeedsReview: Bool,
            turns: [TurnEntry]
        ) {
            self.bounds = bounds
            self.timestampNeedsReview = timestampNeedsReview
            self.turns = turns
        }
    }

    public struct TurnEntry: Codable, Equatable, Sendable {
        public let speaker: Int?
        public let startMs: Int?
        public let endMs: Int?
        public let uncertain: Bool
        public let sourceLocation: Int
        public let sourceLength: Int
        public let candidateName: String?

        public var sourceRange: NSRange {
            NSRange(location: sourceLocation, length: sourceLength)
        }

        public init(
            speaker: Int?,
            startMs: Int?,
            endMs: Int?,
            uncertain: Bool,
            sourceLocation: Int,
            sourceLength: Int,
            candidateName: String? = nil
        ) {
            self.speaker = speaker
            self.startMs = startMs
            self.endMs = endMs
            self.uncertain = uncertain
            self.sourceLocation = sourceLocation
            self.sourceLength = sourceLength
            self.candidateName = candidateName
        }
    }

    public let schemaVersion: Int
    public let jobID: UUID
    public let outputSHA256: String
    public let contract: String
    public let segments: [SegmentEntry]

    public init(
        schemaVersion: Int = Self.currentSchemaVersion,
        jobID: UUID,
        outputSHA256: String,
        contract: String,
        segments: [SegmentEntry]
    ) {
        self.schemaVersion = schemaVersion
        self.jobID = jobID
        self.outputSHA256 = outputSHA256
        self.contract = contract
        self.segments = segments
    }
}

public struct AstraSegmentTurns: Codable, Equatable, Sendable {
    public static let currentSchemaVersion = 1

    public let schemaVersion: Int
    public let bounds: AudioRange
    public let timestampNeedsReview: Bool
    public let turns: [AstraTurnIndex.TurnEntry]

    public init(
        schemaVersion: Int = Self.currentSchemaVersion,
        bounds: AudioRange,
        timestampNeedsReview: Bool,
        turns: [AstraTurnIndex.TurnEntry]
    ) {
        self.schemaVersion = schemaVersion
        self.bounds = bounds
        self.timestampNeedsReview = timestampNeedsReview
        self.turns = turns
    }

    public func isValid(for segmentText: String) -> Bool {
        guard schemaVersion == Self.currentSchemaVersion, !turns.isEmpty else {
            return false
        }
        let ns = segmentText as NSString
        var previousEnd = 0
        var previousStart = -1
        for turn in turns {
            if let speaker = turn.speaker, speaker <= 0 {
                return false
            }
            if timestampNeedsReview {
                guard turn.startMs == nil, turn.endMs == nil else {
                    return false
                }
            } else {
                guard let start = turn.startMs,
                      let end = turn.endMs,
                      start >= bounds.start,
                      end > start,
                      end <= bounds.end,
                      start >= previousStart else {
                    return false
                }
                previousStart = start
            }
            guard turn.sourceLocation >= previousEnd,
                  turn.sourceLength > 0,
                  turn.sourceLocation <= ns.length - turn.sourceLength else {
                return false
            }
            let range = turn.sourceRange
            guard ns.rangeOfComposedCharacterSequences(for: range) == range else {
                return false
            }
            let body = ns.substring(with: range)
            guard !body.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                return false
            }
            if let candidate = turn.candidateName, !AstraReferences.validName(candidate) {
                return false
            }
            previousEnd = NSMaxRange(range)
        }
        return true
    }

    public func bodies(in segmentText: String) -> [String]? {
        guard isValid(for: segmentText) else {
            return nil
        }
        let ns = segmentText as NSString
        return turns.map { ns.substring(with: $0.sourceRange) }
    }
}

public enum AstraTurnFormatter {
    public struct DraftTurn: Equatable, Sendable {
        public let speaker: Int?
        public let startMs: Int?
        public let endMs: Int?
        public let uncertain: Bool
        public let body: String
        public let candidateName: String?

        public init(
            speaker: Int?,
            startMs: Int?,
            endMs: Int?,
            uncertain: Bool,
            body: String,
            candidateName: String? = nil
        ) {
            self.speaker = speaker
            self.startMs = startMs
            self.endMs = endMs
            self.uncertain = uncertain
            self.body = body
            self.candidateName = candidateName
        }
    }

    public static func normalizeLF(_ text: String) -> String {
        text
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
    }

    public static func formatSegment(
        bounds: AudioRange,
        timestampNeedsReview: Bool,
        turns: [DraftTurn],
        startingUTF16Offset: Int = 0
    ) throws -> (text: String, entries: [AstraTurnIndex.TurnEntry]) {
        guard !turns.isEmpty else {
            throw OpenAIError.empty
        }
        let formatted = timestampNeedsReview
            ? try formatReviewSegment(bounds: bounds, turns: turns, startingUTF16Offset: startingUTF16Offset)
            : try formatTimedSegment(bounds: bounds, turns: turns, startingUTF16Offset: startingUTF16Offset)
        try verifyRanges(
            entries: formatted.entries,
            expectedBodies: formatted.bodies,
            in: formatted.text,
            baseOffset: startingUTF16Offset
        )
        return (formatted.text, formatted.entries)
    }

    private static func formatReviewSegment(
        bounds: AudioRange,
        turns: [DraftTurn],
        startingUTF16Offset: Int
    ) throws -> (text: String, entries: [AstraTurnIndex.TurnEntry], bodies: [String]) {
        var output = ""
        var offset = startingUTF16Offset
        func append(_ chunk: String) {
            output += chunk
            offset += chunk.utf16.count
        }
        var entries: [AstraTurnIndex.TurnEntry] = []
        var normalizedBodies: [String] = []
        entries.reserveCapacity(turns.count)
        normalizedBodies.reserveCapacity(turns.count)

        append(bounds.heading)
        append("\n" + TranscriptTimestampValidator.reviewNotice)
        for turn in turns {
            let body = normalizeLF(turn.body)
            guard !body.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                throw OpenAIError.empty
            }
            let label = speakerLabel(speaker: turn.speaker, bounds: bounds)
            let warning = turn.uncertain ? "〔待確認〕" : ""
            append("\n" + label + "：" + warning)
            let location = offset
            append(body)
            entries.append(
                AstraTurnIndex.TurnEntry(
                    speaker: turn.speaker,
                    startMs: nil,
                    endMs: nil,
                    uncertain: turn.uncertain,
                    sourceLocation: location,
                    sourceLength: body.utf16.count,
                    candidateName: turn.candidateName
                )
            )
            normalizedBodies.append(body)
        }
        return (output, entries, normalizedBodies)
    }

    private static func formatTimedSegment(
        bounds: AudioRange,
        turns: [DraftTurn],
        startingUTF16Offset: Int
    ) throws -> (text: String, entries: [AstraTurnIndex.TurnEntry], bodies: [String]) {
        var output = ""
        var offset = startingUTF16Offset
        func append(_ chunk: String) {
            output += chunk
            offset += chunk.utf16.count
        }
        var entries: [AstraTurnIndex.TurnEntry] = []
        var normalizedBodies: [String] = []
        entries.reserveCapacity(turns.count)
        normalizedBodies.reserveCapacity(turns.count)

        var lastBucket = -1
        for turn in turns {
            guard let start = turn.startMs,
                  let end = turn.endMs,
                  start >= bounds.start,
                  end > start,
                  end <= bounds.end else {
                throw OpenAIError.invalid
            }
            let bucket = (start - bounds.start) / 300_000
            if bucket != lastBucket {
                let bucketStart = bounds.start + bucket * 300_000
                guard let section = AudioRange(bucketStart, min(bounds.end, bucketStart + 300_000)) else {
                    throw OpenAIError.invalid
                }
                if !output.isEmpty {
                    append("\n")
                }
                append(section.heading)
                lastBucket = bucket
            }
            let body = normalizeLF(turn.body)
            guard !body.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                throw OpenAIError.empty
            }
            let label = speakerLabel(speaker: turn.speaker, bounds: bounds)
            let warning = turn.uncertain ? "〔待確認〕" : ""
            append("\n約 " + AudioRange.clock(start) + "　" + label + "：" + warning)
            let location = offset
            append(body)
            entries.append(
                AstraTurnIndex.TurnEntry(
                    speaker: turn.speaker,
                    startMs: start,
                    endMs: end,
                    uncertain: turn.uncertain,
                    sourceLocation: location,
                    sourceLength: body.utf16.count,
                    candidateName: turn.candidateName
                )
            )
            normalizedBodies.append(body)
        }
        return (output, entries, normalizedBodies)
    }

    public static func assembleDocument(
        jobID: UUID,
        contract: String,
        segments: [(segment: AstraSegmentTurns, bodies: [String])]
    ) throws -> (text: String, index: AstraTurnIndex) {
        guard !segments.isEmpty else {
            throw OpenAIError.empty
        }
        var output = ""
        var offset = 0
        var segmentEntries: [AstraTurnIndex.SegmentEntry] = []
        var allEntries: [AstraTurnIndex.TurnEntry] = []
        var allBodies: [String] = []
        segmentEntries.reserveCapacity(segments.count)

        for (segmentIndex, item) in segments.enumerated() {
            guard item.segment.turns.count == item.bodies.count, !item.bodies.isEmpty else {
                throw OpenAIError.invalid
            }
            if segmentIndex > 0 {
                output += "\n\n"
                offset += 2
            }
            let drafts = zip(item.segment.turns, item.bodies).map { turn, body in
                DraftTurn(
                    speaker: turn.speaker,
                    startMs: item.segment.timestampNeedsReview ? nil : turn.startMs,
                    endMs: item.segment.timestampNeedsReview ? nil : turn.endMs,
                    uncertain: turn.uncertain,
                    body: body,
                    candidateName: turn.candidateName
                )
            }
            let formatted = try formatSegment(
                bounds: item.segment.bounds,
                timestampNeedsReview: item.segment.timestampNeedsReview,
                turns: drafts,
                startingUTF16Offset: offset
            )
            output += formatted.text
            offset += formatted.text.utf16.count
            segmentEntries.append(
                AstraTurnIndex.SegmentEntry(
                    bounds: item.segment.bounds,
                    timestampNeedsReview: item.segment.timestampNeedsReview,
                    turns: formatted.entries
                )
            )
            allEntries.append(contentsOf: formatted.entries)
            allBodies.append(contentsOf: item.bodies.map(normalizeLF))
        }

        try verifyRanges(
            entries: allEntries,
            expectedBodies: allBodies,
            in: output,
            baseOffset: 0
        )
        let digest = SHA256.hash(data: Data(output.utf8))
            .map { String(format: "%02x", $0) }
            .joined()
        let index = AstraTurnIndex(
            schemaVersion: AstraTurnIndex.currentSchemaVersion,
            jobID: jobID,
            outputSHA256: digest,
            contract: contract,
            segments: segmentEntries
        )
        return (output, index)
    }

    private static func speakerLabel(speaker: Int?, bounds: AudioRange) -> String {
        if let speaker {
            return "片段 \(AudioRange.clock(bounds.start)) · S\(speaker)"
        }
        return "講者不明"
    }

    private static func verifyRanges(
        entries: [AstraTurnIndex.TurnEntry],
        expectedBodies: [String],
        in text: String,
        baseOffset: Int
    ) throws {
        let ns = text as NSString
        var previousEnd = 0
        for (entry, expected) in zip(entries, expectedBodies) {
            let localRange = NSRange(
                location: entry.sourceLocation - baseOffset,
                length: entry.sourceLength
            )
            guard localRange.location >= previousEnd,
                  localRange.length > 0,
                  localRange.location <= ns.length - localRange.length,
                  ns.rangeOfComposedCharacterSequences(for: localRange) == localRange,
                  ns.substring(with: localRange).utf8.elementsEqual(expected.utf8) else {
                throw OpenAIError.invalid
            }
            previousEnd = NSMaxRange(localRange)
        }
    }
}

public struct AstraTurnIndexStore: Sendable {
    private let paths: ApplicationPaths

    public init(paths: ApplicationPaths) {
        self.paths = paths
    }

    public func fileURL(for jobID: UUID) -> URL {
        paths.turnIndexes.appendingPathComponent("\(jobID.uuidString).json")
    }

    public func save(_ index: AstraTurnIndex) throws {
        let fm = FileManager.default
        if fm.fileExists(atPath: paths.turnIndexes.path) {
            let dirValues = try paths.turnIndexes.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
            guard dirValues.isDirectory == true, dirValues.isSymbolicLink == false else {
                throw CocoaError(.fileWriteNoPermission)
            }
        } else {
            try fm.createDirectory(
                at: paths.turnIndexes,
                withIntermediateDirectories: true,
                attributes: [.posixPermissions: 0o700]
            )
        }
        try fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: paths.turnIndexes.path)

        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        let data = try encoder.encode(index)
        let destination = fileURL(for: index.jobID)
        try AtomicFileWriter.write(data, to: destination)
        try fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: destination.path)
    }

    public func load(jobID: UUID) -> AstraTurnIndex? {
        let fm = FileManager.default
        guard fm.fileExists(atPath: paths.turnIndexes.path),
              let dirValues = try? paths.turnIndexes.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey]),
              dirValues.isDirectory == true,
              dirValues.isSymbolicLink == false else {
            return nil
        }
        let url = fileURL(for: jobID)
        guard let values = try? url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey]),
              values.isRegularFile == true,
              values.isSymbolicLink == false,
              let data = try? Data(contentsOf: url),
              let index = try? JSONDecoder().decode(AstraTurnIndex.self, from: data),
              index.schemaVersion == AstraTurnIndex.currentSchemaVersion,
              index.jobID == jobID else {
            return nil
        }
        return index
    }

    public func remove(jobIDs: Set<UUID>) {
        guard !jobIDs.isEmpty else { return }
        let fm = FileManager.default
        guard fm.fileExists(atPath: paths.turnIndexes.path),
              let dirValues = try? paths.turnIndexes.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey]),
              dirValues.isDirectory == true,
              dirValues.isSymbolicLink == false else {
            return
        }
        for id in jobIDs {
            let url = fileURL(for: id)
            try? fm.removeItem(at: url)
        }
    }

    public func prune(after snapshot: PersistenceSnapshot) {
        let fm = FileManager.default
        guard fm.fileExists(atPath: paths.turnIndexes.path),
              let dirValues = try? paths.turnIndexes.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey]),
              dirValues.isDirectory == true,
              dirValues.isSymbolicLink == false,
              let entries = try? fm.contentsOfDirectory(at: paths.turnIndexes, includingPropertiesForKeys: nil) else {
            return
        }
        let canonical = snapshot.canonical()
        let retained = Set(canonical.jobs.map(\.id)).union(canonical.recentJobs.map(\.id))
        for entry in entries where entry.pathExtension == "json" {
            guard let id = UUID(uuidString: entry.deletingPathExtension().lastPathComponent),
                  !retained.contains(id) else {
                continue
            }
            try? fm.removeItem(at: entry)
        }
    }

    func saveIfMatching(
        _ turnIndex: AstraTurnIndex?,
        evidence: TranscriptEvidence,
        update: (PipelineUpdate) -> Void
    ) {
        guard let turnIndex else { return }
        guard turnIndex.outputSHA256 == evidence.outputHash else {
            update(.warning(code: "astra_turn_index_hash_mismatch", message: "正式逐字稿將正常寫出，但閱讀版索引雜湊不一致而略過寫入。"))
            return
        }
        do {
            try save(turnIndex)
        } catch {
            update(.warning(code: "astra_turn_index_write_failed", message: "正式逐字稿將正常寫出，但無法保存閱讀版索引：\(error.localizedDescription)"))
        }
    }
}
