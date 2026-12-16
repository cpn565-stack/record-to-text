import Foundation
import CryptoKit

/// These selections belong to one job. They never become defaults for another recording.
public struct AstraReferences: Codable, Equatable, Sendable {
    public var carryTerms: Bool
    public var people: [Int]
    public init(carryTerms: Bool = false, people: [Int] = []) {
        self.carryTerms = carryTerms
        self.people = people
    }

    func context(terms: [String], recent: [Int]) throws -> [String:Any] {
        guard people.count <= 8, Set(people).count == people.count,
              people.allSatisfy({ terms.indices.contains($0) && Self.validName(terms[$0]) }),
              recent.allSatisfy(terms.indices.contains) else { throw OpenAIError.parameters }
        var result = [String:Any]()
        if !people.isEmpty {
            result["people"] = people.enumerated().map { n, index -> [String:Any] in
                ["person_id":"P\(n + 1)", "keyword_index":index]
            }
        }
        if carryTerms && !recent.isEmpty {
            var used = Set<Int>()
            result["recent_keyword_indexes"] = Array(recent.filter { used.insert($0).inserted }.prefix(24))
        }
        guard try JSONSerialization.data(withJSONObject:result).count <= 2048 else { throw OpenAIError.parameters }
        return result
    }

    public static func validName(_ name: String) -> Bool {
        (1...40).contains(name.count) && name.rangeOfCharacter(from: .letters) != nil &&
            name.rangeOfCharacter(from: .controlCharacters.union(.newlines)) == nil &&
            name.range(of: #"[:：\[\]【】〔〕]"#, options:.regularExpression) == nil
    }

    /// Match only canonical speaker lines produced by AstraTurns. Never search
    /// labels, marginalia, or uncertain turns. Only existing keyword indices leave the device.
    static func matches(text: String, terms: [String]) -> [Int] {
        let lines = text.split(separator:"\n").compactMap { line -> String? in
            guard let split = line.firstIndex(of:"："),
                  line.hasPrefix("約 ") || line.hasPrefix("片段 ") || line.hasPrefix("講者不明：") else { return nil }
            let phrase = line[line.index(after: split)...]
            return phrase.hasPrefix("〔待確認〕") ? nil : String(phrase)
        }.joined(separator:"\n").precomposedStringWithCanonicalMapping
        let span = NSRange(location:0, length:lines.utf16.count)
        return terms.enumerated().compactMap { i, term -> (Int, Int)? in
            let word = term.precomposedStringWithCanonicalMapping
            guard !word.isEmpty, !word.contains("\n"), lines.contains(word) else { return nil }
            let edge = CharacterSet(charactersIn:"abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789_")
            let left = word.unicodeScalars.first.map(edge.contains) == true ? "(?<![A-Za-z0-9_])" : ""
            let right = word.unicodeScalars.last.map(edge.contains) == true ? "(?![A-Za-z0-9_])" : ""
            let pattern = left + NSRegularExpression.escapedPattern(for: word) + right
            let count = (try? NSRegularExpression(pattern:pattern).numberOfMatches(in:lines,range:span)) ?? 0
            return count == 0 ? nil : (i, count)
        }.sorted { $0.1 == $1.1 ? $0.0 < $1.0 : $0.1 > $1.1 }.map(\.0)
    }

    static func candidates(links: [AstraSpeakerLink], turns: [AstraTurns.Turn], people: [String]) -> [AstraCandidate] {
        guard links.count <= 8 else { return [] }
        let speakers = Dictionary(grouping:links,by:\.speaker)
        let ids = Dictionary(grouping:links,by:\.person_id)
        return links.compactMap { link in
            guard speakers[link.speaker]?.count == 1, ids[link.person_id]?.count == 1,
                  let i = people.indices.first(where:{ "P\($0+1)" == link.person_id }),
                  turns.indices.contains(link.turn_index) else { return nil }
            let turn = turns[link.turn_index], name = people[i]
            let utterance = turn.text.trimmingCharacters(in:.whitespaces)
            let escaped = NSRegularExpression.escapedPattern(for:name)
            guard !turn.uncertain, turn.speaker == link.speaker, !link.speaker.isEmpty,
                  link.quote.range(of:"(?:我是|我叫|我的名字是) *\(escaped)",options:.regularExpression) != nil,
                  turn.text.components(separatedBy:link.quote).count == 2,
                  turn.text.components(separatedBy:name).count == 2,
                  utterance.range(of:"^(?:(?:大家好|你好|您好|嗨|哈囉)[，,。！! ]*)?(?:我是|我叫|我的名字是) *\(escaped) *(?:[。！!，,.]|$)",
                                    options:.regularExpression) != nil,
                  let range = turn.text.range(of:name) else { return nil }
            let r = NSRange(range,in:turn.text)
            return .init(row:link.turn_index, location:r.location, length:r.length, digest:AstraCandidate.hash(name))
        }
    }
}

struct AstraSpeakerLink: Decodable, Sendable {
    let speaker, person_id: String
    let turn_index: Int
    let quote: String
}

public struct AstraCandidate: Codable, Equatable, Sendable {
    let row: Int
    let location: Int
    let length: Int
    let digest: String

    static func hash(_ name: String) -> String {
        SHA256.hash(data:Data(name.utf8)).map { String(format:"%02x",$0) }.joined()
    }

    func verifiedName(in body: String) -> String? {
        let ns = body as NSString
        guard location >= 0, location <= ns.length, length > 0, length <= ns.length - location else { return nil }
        let name = ns.substring(with:NSRange(location:location,length:length))
        return Self.hash(name) == digest && AstraReferences.validName(name) ? name : nil
    }
}

/// Local-only dependency on a previously committed, contiguous segment.
public struct AstraPriorSegment: Equatable, Codable, Sendable {
    let range: AudioRange
    let hash: String

    static func inputs(_ records: [AudioSegmentRecord], before index: Int) -> [Self] {
        var result = [Self]()
        guard index > 0, records.indices.contains(index) else { return result }
        for i in (max(0,index-2)..<index).reversed() {
            let r = records[i]
            guard r.status == .completed, r.completedEventCount == 1, let hash = r.transcriptHash,
                  r.startSeconds >= 0, r.endSeconds < 1e9, abs(r.endSeconds - records[i+1].startSeconds) <= 0.001,
                  let span = AudioRange(Int((r.startSeconds*1000).rounded()),Int((r.endSeconds*1000).rounded())) else { break }
            result.append(Self(range:span, hash:hash))
        }
        return result
    }

    static func terms(_ records: [AudioSegmentRecord], before index: Int, vocabulary: [String]) throws -> [Int] {
        var recent = [Int]()
        for (offset, input) in inputs(records,before:index).enumerated() {
            try Task.checkCancellation()
            let url = URL(fileURLWithPath:records[index-offset-1].outputPath)
            let data = try Data(contentsOf:url)
            guard SHA256.hash(data:data).map({ String(format:"%02x",$0) }).joined() == input.hash,
                  let text = String(data:data,encoding:.utf8) else { throw CloudResumeCheckpointError.noReusableSegments }
            recent.append(contentsOf:AstraReferences.matches(text:text,terms:vocabulary))
        }
        return recent
    }
}
