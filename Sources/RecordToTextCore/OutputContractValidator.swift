import Foundation

public enum OutputContractValidationError: LocalizedError, Equatable {
    case utf8BOM(String)
    case nulByte(String)
    case promptEcho(String)

    public var errorDescription: String? {
        switch self {
        case let .utf8BOM(path):
            return "文字輸出含有不應存在的 UTF-8 BOM：\(path)"
        case let .nulByte(path):
            return "文字輸出含有 NUL 控制字元：\(path)"
        case let .promptEcho(path):
            return "文字輸出開頭或末尾疑似回吐了送入模型的 Prompt／詞庫：\(path)"
        }
    }
}

public enum OutputContractValidator {
    @discardableResult
    public static func readTranscript(
        at url: URL, canonicalPrompt: String, terms: [String], recordingContextBlock: String
    ) throws -> String {
        try validate(text: TextFileValidator.readNonEmptyUTF8(at: url), path: url.path,
                     canonicalPrompt: canonicalPrompt, terms: terms, recordingContextBlock: recordingContextBlock)
    }

    /// Cloud callers supply each source separately, so context cannot become glossary terms.
    @discardableResult
    public static func validate(
        text: String, path: String, canonicalPrompt: String,
        terms: [String], recordingContextBlock: String
    ) throws -> String {
        _ = try validate(text: text, path: path)
        let withoutHeadings = text.replacingOccurrences(
            of: #"(?m)^\[\d{2,}:\d{2}(?::\d{2})? - \d{2,}:\d{2}(?::\d{2})?\][\t ]*$"#,
            with: "", options: .regularExpression)
        let normalized = removingWhitespace(from: withoutHeadings)
        let contextCandidates = recordingContextEchoCandidates(from: recordingContextBlock)
        let hasContextMarkerEcho = !recordingContextBlock.isEmpty
            && withoutHeadings.contains("【錄音背景開始】")
            && withoutHeadings.contains("【錄音背景結束】")
        let hasContextEnvelopeEcho = contextCandidates.contains { candidate in
            !candidate.isEmpty && (normalized.hasPrefix(candidate) || normalized.hasSuffix(candidate))
        }
        if hasPromptEcho(text: withoutHeadings, prompt: canonicalPrompt, explicitTerms: terms)
            || hasContextMarkerEcho
            || hasContextEnvelopeEcho {
            throw OutputContractValidationError.promptEcho(path)
        }
        return text
    }

    private static func recordingContextEchoCandidates(from block: String) -> [String] {
        guard !block.isEmpty else { return [] }
        var candidates: [String] = []
        let full = removingWhitespace(from: block)
        if !full.isEmpty {
            candidates.append(full)
        }
        let startMarker = "【錄音背景開始】"
        let endMarker = "【錄音背景結束】"
        if let startRange = block.range(of: startMarker),
           let endRange = block.range(of: endMarker, options: .backwards),
           startRange.upperBound <= endRange.lowerBound
        {
            let tagged = removingWhitespace(from: String(block[startRange.lowerBound..<endRange.upperBound]))
            if !tagged.isEmpty && !candidates.contains(tagged) {
                candidates.append(tagged)
            }
            let inner = String(block[startRange.upperBound..<endRange.lowerBound])
                .trimmingCharacters(in: .whitespacesAndNewlines)
            if inner.hasPrefix("{\"recording_context\":") {
                let normalizedInner = removingWhitespace(from: inner)
                if !normalizedInner.isEmpty && !candidates.contains(normalizedInner) {
                    candidates.append(normalizedInner)
                }
            }
        }
        return candidates
    }

    @discardableResult
    public static func readTranscript(
        at url: URL,
        prompt: String? = nil
    ) throws -> String {
        let text = try TextFileValidator.readNonEmptyUTF8(at: url)
        return try validate(text: text, path: url.path, prompt: prompt)
    }

    @discardableResult
    public static func validate(
        text: String,
        path: String,
        prompt: String? = nil
    ) throws -> String {
        guard text.first != "\u{FEFF}" else {
            throw OutputContractValidationError.utf8BOM(path)
        }
        guard !text.unicodeScalars.contains(where: { $0.value == 0 }) else {
            throw OutputContractValidationError.nulByte(path)
        }
        guard TranscriptBody.containsSpeech(text) else { throw LocalMergeError.noSpeechContent }
        if let prompt, hasPromptEcho(text: text, prompt: prompt) {
            throw OutputContractValidationError.promptEcho(path)
        }
        return text
    }

    private static func hasPromptEcho(text: String, prompt: String, explicitTerms: [String]? = nil) -> Bool {
        // App-generated time headings must not hide a leading prompt/glossary echo.
        let text = text.replacingOccurrences(
            of: #"(?m)^\[\d{2,}:\d{2}(?::\d{2})? - \d{2,}:\d{2}(?::\d{2})?\][\t ]*$"#,
            with: "",
            options: .regularExpression
        )
        let trimmedPrompt = prompt.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedPrompt.isEmpty else {
            return (explicitTerms?.count ?? 0) >= 2
                && hasLeadingGlossaryEcho(text: text, terms: explicitTerms ?? [])
        }

        let promptLines = trimmedPrompt
            .components(separatedBy: .newlines)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        guard !promptLines.isEmpty else {
            return false
        }

        var candidates = [trimmedPrompt]
        if promptLines.count > 1 {
            for lineCount in stride(from: promptLines.count - 1, through: 1, by: -1) {
                let candidate = promptLines.prefix(lineCount).joined(separator: " ")
                if candidate.count >= 40 {
                    candidates.append(candidate)
                }
            }
        }

        let normalizedText = removingWhitespace(from: text)
        if candidates.enumerated().contains(where: { index, candidate in
            let normalizedCandidate = removingWhitespace(from: candidate)
            let minimumLength = index == 0 ? 1 : 40
            return normalizedCandidate.count >= minimumLength
                && (
                    normalizedText.hasPrefix(normalizedCandidate)
                        || normalizedText.hasSuffix(normalizedCandidate)
                )
        }) {
            return true
        }

        let glossaryTerms = explicitTerms ?? linesAfterGlossaryMarker(in: promptLines)
        guard glossaryTerms.count >= 2 else {
            return false
        }
        return hasLeadingGlossaryEcho(text: text, terms: glossaryTerms)
    }

    private static func linesAfterGlossaryMarker(in lines: [String]) -> [String] {
        guard let markerIndex = lines.firstIndex(where: {
            $0.contains("以下詞彙可能出現在錄音中")
        }) else {
            return []
        }

        return lines.dropFirst(markerIndex + 1)
            .filter { !$0.isEmpty }
            .flatMap(splitImplicitCJKTerms)
    }

    private static func splitImplicitCJKTerms(_ value: String) -> [String] {
        let pieces = value.split { character in
            character.unicodeScalars.allSatisfy {
                CharacterSet.whitespacesAndNewlines.contains($0)
            }
        }
        guard pieces.count >= 2,
              pieces.allSatisfy({ piece in
                  piece.unicodeScalars.allSatisfy(isCJKScalar)
              })
        else {
            return [value]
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

    private static func hasLeadingGlossaryEcho(
        text: String,
        terms: [String]
    ) -> Bool {
        guard terms.count >= 2 else {
            return false
        }
        var remainder = text.trimmingCharacters(in: .whitespacesAndNewlines)

        for (index, term) in terms.enumerated() {
            if index >= 1 {
                var consumedSeparator = false
                while let first = remainder.first,
                      isGlossaryListSeparator(first)
                {
                    remainder.removeFirst()
                    consumedSeparator = true
                }
                guard consumedSeparator else {
                    return false
                }
            }
            guard remainder.hasPrefix(term) else {
                return false
            }
            remainder.removeFirst(term.count)
        }

        var consumedTrailingSeparator = false
        var consumedBlockTerminator = false
        while let first = remainder.first,
              isGlossaryListSeparator(first) || isGlossaryBlockTerminator(first)
        {
            if isGlossaryBlockTerminator(first) {
                consumedBlockTerminator = true
            }
            consumedTrailingSeparator = true
            remainder.removeFirst()
        }

        if remainder.isEmpty {
            return true
        }
        if terms.count >= 4 {
            return consumedTrailingSeparator
        }
        return consumedBlockTerminator
    }

    private static func removingWhitespace(from value: String) -> String {
        String(
            value.unicodeScalars.filter {
                !CharacterSet.whitespacesAndNewlines.contains($0)
            }
        )
    }

    private static func isGlossaryListSeparator(_ character: Character) -> Bool {
        character.unicodeScalars.allSatisfy { scalar in
            CharacterSet.whitespacesAndNewlines.contains(scalar)
                || ",，、;；|/。．.".unicodeScalars.contains(scalar)
        }
    }

    private static func isGlossaryBlockTerminator(_ character: Character) -> Bool {
        character.unicodeScalars.allSatisfy { scalar in
            CharacterSet.newlines.contains(scalar)
                || "。．.!！?？；;".unicodeScalars.contains(scalar)
        }
    }
}
