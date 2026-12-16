import CryptoKit
import Foundation

/// These selections belong to one job. They never become defaults for another recording.
public struct AstraReferences: Codable, Equatable, Sendable {
    public var carryTerms: Bool
    public var people: [Int]

    public init(carryTerms: Bool = false, people: [Int] = []) {
        self.carryTerms = carryTerms
        self.people = people
    }

    func context(terms: [String], recent: [Int]) throws -> [String: Any] {
        guard people.count <= 8,
              Set(people).count == people.count,
              people.allSatisfy({ terms.indices.contains($0) && Self.validName(terms[$0]) }),
              recent.allSatisfy(terms.indices.contains) else {
            throw OpenAIError.parameters
        }
        var result = [String: Any]()
        if !people.isEmpty {
            result["people"] = people.enumerated().map { offset, index -> [String: Any] in
                ["person_id": "P\(offset + 1)", "keyword_index": index]
            }
        }
        if carryTerms && !recent.isEmpty {
            var used = Set<Int>()
            result["recent_keyword_indexes"] = Array(recent.filter { used.insert($0).inserted }.prefix(24))
        }
        guard try JSONSerialization.data(withJSONObject: result).count <= 2048 else {
            throw OpenAIError.parameters
        }
        return result
    }

    public static func validName(_ name: String) -> Bool {
        (1...40).contains(name.count)
            && name.rangeOfCharacter(from: .letters) != nil
            && name.rangeOfCharacter(from: .controlCharacters.union(.newlines)) == nil
            && name.range(of: #"[:：\[\]【】〔〕]"#, options: .regularExpression) == nil
    }

    /// Match only verified non-uncertain turn bodies produced by AstraTurns.
    /// Never inspect labels, marginalia, or uncertain turns. Only existing keyword indices leave the device.
    static func matches(bodies: [String], terms: [String]) -> [Int] {
        let lines = bodies
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
            .joined(separator: "\n")
            .precomposedStringWithCanonicalMapping
        guard !lines.isEmpty else { return [] }

        let span = NSRange(location: 0, length: lines.utf16.count)
        let edge = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789_")
        return terms.enumerated().compactMap { index, term -> (Int, Int)? in
            let word = term.precomposedStringWithCanonicalMapping
            guard !word.isEmpty, !word.contains("\n"), lines.contains(word) else { return nil }
            let left = word.unicodeScalars.first.map(edge.contains) == true ? "(?<![A-Za-z0-9_])" : ""
            let right = word.unicodeScalars.last.map(edge.contains) == true ? "(?![A-Za-z0-9_])" : ""
            let pattern = left + NSRegularExpression.escapedPattern(for: word) + right
            let count = (try? NSRegularExpression(pattern: pattern).numberOfMatches(in: lines, range: span)) ?? 0
            return count == 0 ? nil : (index, count)
        }.sorted { lhs, rhs in
            lhs.1 == rhs.1 ? lhs.0 < rhs.0 : lhs.1 > rhs.1
        }.map(\.0)
    }

    static func matches(turns: AstraSegmentTurns, segmentText: String, terms: [String]) -> [Int]? {
        guard turns.isValid(for: segmentText) else { return nil }
        let ns = segmentText as NSString
        let certainBodies = turns.turns
            .filter { !$0.uncertain }
            .map { ns.substring(with: $0.sourceRange) }
        return matches(bodies: certainBodies, terms: terms)
    }

    static func candidates(links: [AstraSpeakerLink], turns: [AstraTurns.Turn], people: [String]) -> [AstraCandidate] {
        guard links.count <= 8 else { return [] }
        let speakers = Dictionary(grouping: links, by: \.speaker)
        let ids = Dictionary(grouping: links, by: \.person_id)
        return links.compactMap { link in
            guard speakers[link.speaker]?.count == 1,
                  ids[link.person_id]?.count == 1,
                  let personIndex = people.indices.first(where: { "P\($0 + 1)" == link.person_id }),
                  turns.indices.contains(link.turn_index) else {
                return nil
            }
            let turn = turns[link.turn_index]
            let name = people[personIndex]
            let utterance = turn.text.trimmingCharacters(in: .whitespaces)
            let escaped = NSRegularExpression.escapedPattern(for: name)
            guard !turn.uncertain,
                  turn.speaker == link.speaker,
                  !link.speaker.isEmpty,
                  link.quote.range(of: "(?:我是|我叫|我的名字是) *\(escaped)", options: .regularExpression) != nil,
                  turn.text.components(separatedBy: link.quote).count == 2,
                  turn.text.components(separatedBy: name).count == 2,
                  utterance.range(
                    of: "^(?:(?:大家好|你好|您好|嗨|哈囉)[，,。！! ]*)?(?:我是|我叫|我的名字是) *\(escaped) *(?:[。！!，,.]|$)",
                    options: .regularExpression
                  ) != nil,
                  let range = turn.text.range(of: name) else {
                return nil
            }
            let nsRange = NSRange(range, in: turn.text)
            return .init(
                row: link.turn_index,
                location: nsRange.location,
                length: nsRange.length,
                digest: AstraCandidate.hash(name),
                name: name
            )
        }
    }
}

struct AstraSpeakerLink: Decodable, Sendable {
    let speaker: String
    let person_id: String
    let turn_index: Int
    let quote: String
}

public struct AstraCandidate: Codable, Equatable, Sendable {
    let row: Int
    let location: Int
    let length: Int
    let digest: String
    let name: String

    static func hash(_ name: String) -> String {
        SHA256.hash(data: Data(name.utf8)).map { String(format: "%02x", $0) }.joined()
    }
}

/// Local-only dependency on a previously committed, contiguous segment.
public struct AstraPriorSegment: Equatable, Codable, Sendable {
    let range: AudioRange
    let hash: String

    static func inputs(_ records: [AudioSegmentRecord], before index: Int) -> [Self] {
        var result = [Self]()
        guard index > 0, records.indices.contains(index) else { return result }
        for position in (max(0, index - 2)..<index).reversed() {
            let record = records[position]
            guard record.status == .completed,
                  record.completedEventCount == 1,
                  let hash = record.transcriptHash,
                  record.startSeconds >= 0,
                  record.endSeconds < 1e9,
                  abs(record.endSeconds - records[position + 1].startSeconds) <= 0.001,
                  let span = AudioRange(
                    Int((record.startSeconds * 1000).rounded()),
                    Int((record.endSeconds * 1000).rounded())
                  ) else {
                break
            }
            result.append(Self(range: span, hash: hash))
        }
        return result
    }

    static func terms(_ records: [AudioSegmentRecord], before index: Int, vocabulary: [String]) throws -> [Int] {
        var recent = [Int]()
        var seen = Set<Int>()
        for (offset, input) in inputs(records, before: index).enumerated() {
            try Task.checkCancellation()
            let record = records[index - offset - 1]
            let textURL = URL(fileURLWithPath: record.outputPath)
            guard let textValues = try? textURL.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey]),
                  textValues.isRegularFile == true,
                  textValues.isSymbolicLink == false else {
                throw CloudResumeCheckpointError.noReusableSegments
            }
            let data = try Data(contentsOf: textURL)
            let digest = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
            guard digest == input.hash, let text = String(data: data, encoding: .utf8) else {
                throw CloudResumeCheckpointError.noReusableSegments
            }
            if record.turnsPath == nil && record.turnsHash == nil {
                continue
            }
            guard let turnsPath = record.turnsPath,
                  let expectedTurnsHash = record.turnsHash else {
                throw CloudResumeCheckpointError.noReusableSegments
            }
            let turnsURL = URL(fileURLWithPath: turnsPath)
            guard let turnsValues = try? turnsURL.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey]),
                  turnsValues.isRegularFile == true,
                  turnsValues.isSymbolicLink == false,
                  let turnsData = try? Data(contentsOf: turnsURL),
                  SHA256.hash(data: turnsData).map({ String(format: "%02x", $0) }).joined() == expectedTurnsHash,
                  let segmentTurns = try? JSONDecoder().decode(AstraSegmentTurns.self, from: turnsData),
                  segmentTurns.bounds == input.range,
                  let matched = AstraReferences.matches(turns: segmentTurns, segmentText: text, terms: vocabulary) else {
                throw CloudResumeCheckpointError.noReusableSegments
            }
            for termIndex in matched where seen.insert(termIndex).inserted {
                recent.append(termIndex)
                if recent.count >= 24 {
                    return recent
                }
            }
        }
        return recent
    }
}
