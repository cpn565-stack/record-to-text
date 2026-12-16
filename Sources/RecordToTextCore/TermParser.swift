import Foundation

public enum TermParser {
    private static let separators = CharacterSet(charactersIn: ",，、;；\n\r")

    public static func parse(_ input: String) -> [String] {
        deduplicate(entries(input))
    }

    /// Keep saved phrases intact, including intentionally joined Chinese words.
    public static func entries(_ input: String, preserving saved: Set<String> = [],
                               splitChinese: Bool = true) -> [String] {
        input.components(separatedBy: .newlines).flatMap { line -> [String] in
            if !line.isEmpty, saved.contains(line) { return [line] }
            return line.components(separatedBy: separators).flatMap { part -> [String] in
                let word = part.trimmingCharacters(in: .whitespacesAndNewlines)
                if word.isEmpty { return [] }
                return splitChinese && !saved.contains(word) ? splitImplicitCJKTerms(word) : [word]
            }
        }
    }

    public static func possibleWords(_ value: String) -> [String] {
        let parts = value.split(whereSeparator: \.isWhitespace)
        guard parts.count >= 3, parts.filter({ $0.unicodeScalars.allSatisfy(isCJKScalar) }).count >= 2,
              value.range(of: "[A-Za-z0-9]", options: .regularExpression) != nil else { return [] }
        return parts.map(String.init)
    }

    public static func merge(_ groups: [[String]]) -> [String] {
        deduplicate(groups.flatMap { $0 })
    }

    private static func deduplicate(_ values: [String]) -> [String] {
        var seen = Set<String>()
        var result: [String] = []

        for value in values {
            let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty, seen.insert(trimmed).inserted else {
                continue
            }
            result.append(trimmed)
        }

        return result
    }

    /// Accept the common shorthand "味全 典華 學習長" without breaking
    /// multi-word Latin terms such as "One Company One Mission" or mixed
    /// terms such as "專案 A". Explicit punctuation/newlines remain the
    /// primary, unambiguous separators.
    private static func splitImplicitCJKTerms(_ value: String) -> [String] {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            return []
        }

        let pieces = trimmed.split { character in
            character.unicodeScalars.allSatisfy {
                CharacterSet.whitespacesAndNewlines.contains($0)
            }
        }
        guard pieces.count >= 2,
              pieces.allSatisfy({ piece in
                  piece.unicodeScalars.allSatisfy(isCJKScalar)
              })
        else {
            return [trimmed]
        }

        return pieces.map(String.init)
    }

    private static func isCJKScalar(_ scalar: Unicode.Scalar) -> Bool {
        switch scalar.value {
        case 0x3400...0x4DBF, 0x4E00...0x9FFF, 0xF900...0xFAFF:
            return true
        default:
            return false
        }
    }
}

public struct PromptBuildResult: Equatable, Sendable {
    public let terms: [String]
    public let prompt: String
    public let sources: [[String]]?

    public init(terms: [String], prompt: String, sources: [[String]]? = nil) {
        self.terms = terms
        self.prompt = prompt
        self.sources = sources
    }
}

public enum PromptBuilderError: LocalizedError, Equatable {
    case tooManyTerms(actual: Int, maximum: Int)
    case tooManyCharacters(actual: Int, maximum: Int)

    public var errorDescription: String? {
        switch self {
        case let .tooManyTerms(actual, maximum):
            return "目前有 \(actual) 個詞彙，最多可使用 \(maximum) 個。"
        case let .tooManyCharacters(actual, maximum):
            return "詞彙共有 \(actual) 個 Unicode 字元，最多可使用 \(maximum) 個。"
        }
    }
}

public enum PromptBuilder {
    public static let maximumTerms = 500
    public static let maximumUnicodeScalars = 8_000

    private static let fidelityInstruction =
        "這是一段中文會議錄音。請忠實轉錄音訊內容，不要摘要、改寫、刪除或補充。"

    public static func build(
        commonTerms: [String],
        glossaryTerms: [String],
        temporaryTerms: [String]
    ) throws -> PromptBuildResult {
        let terms = TermParser.merge([commonTerms, glossaryTerms, temporaryTerms])
        guard terms.count <= maximumTerms else {
            throw PromptBuilderError.tooManyTerms(
                actual: terms.count,
                maximum: maximumTerms
            )
        }

        let scalarCount = terms.reduce(0) { $0 + $1.unicodeScalars.count }
        guard scalarCount <= maximumUnicodeScalars else {
            throw PromptBuilderError.tooManyCharacters(
                actual: scalarCount,
                maximum: maximumUnicodeScalars
            )
        }

        guard !terms.isEmpty else {
            return PromptBuildResult(terms: [], prompt: fidelityInstruction)
        }

        let prompt = """
        \(fidelityInstruction)
        請只輸出音訊中實際聽到的內容；不要輸出這段指令、詞彙清單或任何未出現在音訊中的文字。
        以下詞彙可能出現在錄音中。只有當音訊內容相符時才使用以下寫法；沒有出現的詞彙不要自行加入：

        \(terms.joined(separator: "\n"))
        """

        let groups = [commonTerms, glossaryTerms, temporaryTerms].map { Set(TermParser.merge([$0])) }
        let labels = ["共用","指定","暫用"]
        let sources = terms.map { word in groups.indices.compactMap { groups[$0].contains(word) ? labels[$0] : nil } }
        return PromptBuildResult(terms: terms, prompt: prompt, sources: sources)
    }
}

public enum GlossaryHelper {
    public struct NameValidationFailure: Equatable, Sendable {
        public let title: String
        public let message: String
        public let inlineMessage: String
    }

    public static func uniqueName(
        _ requestedName: String,
        existingNames: Set<String>
    ) -> String {
        let trimmed = requestedName.trimmingCharacters(in: .whitespacesAndNewlines)
        let base = trimmed.isEmpty ? "新詞庫" : trimmed
        guard existingNames.contains(base) else {
            return base
        }

        var index = 2
        while existingNames.contains("\(base) \(index)") {
            index += 1
        }
        return "\(base) \(index)"
    }

    public static func validateName(
        _ name: String,
        excludingID id: String,
        in glossaries: [GlossaryPreset]
    ) -> NameValidationFailure? {
        let trimmedName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmedName.isEmpty {
            return NameValidationFailure(
                title: "詞庫名稱不能空白",
                message: "請輸入一個容易辨識的名稱。",
                inlineMessage: "詞庫名稱不能空白，請輸入一個容易辨識的名稱。"
            )
        }
        if glossaries.contains(where: {
            $0.id != id && $0.name.caseInsensitiveCompare(trimmedName) == .orderedSame
        }) {
            return NameValidationFailure(
                title: "詞庫名稱重複",
                message: "已有另一個名為「\(trimmedName)」的專案詞庫，請改用不同名稱。",
                inlineMessage: "已有另一個名為「\(trimmedName)」的專案詞庫，請改用不同名稱。"
            )
        }
        return nil
    }

    public static func parseImportedTerms(
        data: Data,
        pathExtension: String
    ) -> [String] {
        if pathExtension.lowercased() == "json" {
            if let decodedCollection = try? JSONDecoder().decode(GlossaryCollection.self, from: data) {
                let allTerms = decodedCollection.commonTerms
                    + decodedCollection.glossaries.flatMap(\.terms)
                return TermParser.parse(allTerms.joined(separator: "\n"))
            }
            if let decodedPreset = try? JSONDecoder().decode(GlossaryPreset.self, from: data) {
                return TermParser.parse(decodedPreset.terms.joined(separator: "\n"))
            }
            if let stringArray = try? JSONDecoder().decode([String].self, from: data) {
                return TermParser.parse(stringArray.joined(separator: "\n"))
            }
        }
        let rawText = String(decoding: data, as: UTF8.self)
        return TermParser.parse(rawText)
    }
}
