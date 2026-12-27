import Foundation

enum AstraResponses {
    static func usage(_ json: [String: Any]) -> CloudUsageMetadata? {
        guard let usage = json["usage"] as? [String: Any] else { return nil }
        func count(_ key: String, in source: [String: Any]? = nil) -> Int? {
            guard let raw = (source ?? usage)[key] as? NSNumber,
                  CFGetTypeID(raw) != CFBooleanGetTypeID(),
                  let number = raw as? Int,
                  (0...100_000_000).contains(number) else {
                return nil
            }
            return number
        }
        let output = count("output_tokens")
        let reasoning = (usage["output_tokens_details"] as? [String: Any])
            .flatMap { count("reasoning_tokens", in: $0) }
            .flatMap { n in n <= (output ?? Int.max) ? n : nil }
        // Reasoning is a subset of the reported output and is never added again.
        return .init(
            promptTokenCount: count("input_tokens"),
            candidatesTokenCount: output,
            thoughtsTokenCount: reasoning,
            totalTokenCount: count("total_tokens")
        )
    }

    static func unpack(_ data: Data) throws -> (Data, CloudUsageMetadata?) {
        guard let body = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              body["error"] == nil || body["error"] is NSNull else {
            throw OpenAIError.invalid
        }
        let detail = body["incomplete_details"] as? [String: Any]
        if body["status"] as? String == "incomplete" {
            if detail?["reason"] as? String == "max_output_tokens" { throw OpenAIError.size }
            if detail?["reason"] as? String == "content_filter" { throw OpenAIError.refusal }
            throw OpenAIError.incomplete
        }
        guard body["status"] as? String == "completed",
              body["incomplete_details"] == nil || body["incomplete_details"] is NSNull,
              let output = body["output"] as? [[String: Any]] else {
            throw OpenAIError.invalid
        }
        var result: Data?
        for item in output {
            if item["type"] as? String == "reasoning" { continue }
            guard item["type"] as? String == "message",
                  item["role"] as? String == "assistant",
                  item["status"] == nil || item["status"] as? String == "completed",
                  let content = item["content"] as? [[String: Any]] else {
                throw OpenAIError.invalid
            }
            for part in content {
                if part["type"] as? String == "refusal" { throw OpenAIError.refusal }
                guard part["type"] as? String == "output_text",
                      let text = part["text"] as? String,
                      result == nil else {
                    throw OpenAIError.invalid
                }
                result = Data(text.utf8)
            }
        }
        guard let result, !result.isEmpty else {
            throw OpenAIError.empty
        }
        return (result, usage(body))
    }

    // The format sent to the service is also the local allowlist.
    static func matches(_ value: Any, _ schema: [String: Any]) -> Bool {
        let types = schema["type"] as? [String] ?? [schema["type"] as? String ?? ""]
        if value is NSNull { return types.contains("null") }
        switch types.first {
        case "object":
            guard let row = value as? [String: Any],
                  let properties = schema["properties"] as? [String: [String: Any]],
                  Set(row.keys) == Set(properties.keys) else {
                return false
            }
            return row.allSatisfy { key, element in
                guard let propertySchema = properties[key] else { return false }
                return matches(element, propertySchema)
            }
        case "array":
            guard let list = value as? [Any],
                  let item = schema["items"] as? [String: Any] else {
                return false
            }
            return list.allSatisfy { matches($0, item) }
        case "string":
            guard let text = value as? String else { return false }
            return (schema["enum"] as? [String])?.contains(text) ?? true
        case "integer", "boolean":
            guard let n = value as? NSNumber else { return false }
            let boolean = CFGetTypeID(n) == CFBooleanGetTypeID()
            return types.first == "boolean" ? boolean : !boolean && value is Int
        default:
            return false
        }
    }
}

/// The confirmation sheet and the sender share the serialized text input and
/// the output ceiling. Only regular transcription can retry or split a segment.
struct AstraRequest: Sendable {
    enum Purpose: Sendable {
        case transcription
        case trial
        case review
    }

    let purpose: Purpose
    let ms: Int
    let params: Data
    let profile: AstraProfile
    let instructions: String
    var effort: String { profile.effort }
    let format: String
    var maxOutput: Int { purpose == .review ? 8192 : 32768 }
    var inputEstimate: Int { params.count + instructions.utf8.count + format.utf8.count + 256 }
    var reservation: Decimal { OpenAIPricing.usd(.deep, ms: ms, input: inputEstimate, output: maxOutput) }

    func reportedCost(_ data: Data) -> Decimal? {
        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let usage = AstraResponses.usage(json),
              let input = usage.promptTokenCount, let output = usage.candidatesTokenCount else { return nil }
        // Audio is priced by duration. Reasoning is already included in output.
        let details = (json["usage"] as? [String: Any])?["input_tokens_details"] as? [String: Any]
        let audio = details?["audio_tokens"] as? Int ?? 0
        guard (0...input).contains(audio) else { return nil }
        return OpenAIPricing.usd(.deep, ms: ms, input: input - audio, output: output)
    }

    init(
        _ purpose: Purpose,
        ms: Int,
        context: [String: Any],
        profile: AstraProfile = .init(),
        withPeople: Bool = false,
        carryTerms: Bool = false
    ) throws {
        self.profile = purpose == .review ? .init() : profile
        guard self.profile.supported else {
            throw OpenAIError.parameters
        }
        var rules = profile.instructions
        if carryTerms {
            rules += "\nrecent_keyword_indexes 為前段出現的 keywords 索引，從 0 起算。僅本段有明確原音佐證才採用。"
        }
        if withPeople {
            rules += "\npeople 的 keyword_index 從 0 起算。只在本段本人自報該姓名時填 speaker_links，引用完整原句片段 quote 和從 0 起算的 turn_index、speaker、person_id。轉述、否認、稱呼他人或無把握時回傳空陣列。"
        }
        instructions = purpose == .review ? AstraContract.instructions : rules
        format = purpose == .review ? AstraContract.format : (withPeople ? AstraTurns.linkedFormat : AstraTurns.format)
        let limit = purpose == .review ? OpenAIMode.reviewLimitMS : profile.segmentSeconds * 1000
        guard ms > 0,
              ms <= limit,
              ms * 32 <= 64 << 20,
              purpose != .trial || ms == AstraTrial.durationMS else {
            throw OpenAIError.size
        }
        self.purpose = purpose
        self.ms = ms
        params = try JSONSerialization.data(withJSONObject: context, options: .sortedKeys)
        guard params.count < 131072 else {
            throw OpenAIError.parameters
        }
    }
}

extension OpenAIClient {
    /// Chunk size for incremental Base64 encoding (768 KiB, exact multiple of 3).
    private static let audioBase64ChunkSize = 786_432

    func respond<T: Decodable & Sendable>(
        audio: Data,
        request specRequest: AstraRequest,
        budget: CloudSegmentBudget,
        as: T.Type
    ) async throws -> (T, CloudUsageMetadata?) {
        try Task.checkCancellation()
        let prefix = "data:audio/mpeg;base64,"
        let encodedAudioLength = ((audio.count + 2) / 3) * 4
        guard !audio.isEmpty, encodedAudioLength + prefix.utf8.count <= 50 << 20 else {
            throw OpenAIError.size
        }
        guard let spec = try JSONSerialization.jsonObject(with: Data(specRequest.format.utf8)) as? [String: Any],
              let schema = spec["schema"] as? [String: Any] else {
            throw OpenAIError.parameters
        }

        let body = try Self.buildResponsesRequestBody(
            audio: audio,
            prefix: prefix,
            specRequest: specRequest,
            formatSpec: spec
        )
        var req = try request("responses")
        req.setValue("text/event-stream", forHTTPHeaderField: "Accept")

        let data = try await send(
            req,
            amount: specRequest.reservation,
            budget: budget,
            limit: specRequest.purpose == .transcription ? 4 : 1, upload: body, astra: specRequest
        )
        try Task.checkCancellation()

        let unpackedBody: Data
        let usage: CloudUsageMetadata?
        do {
            (unpackedBody, usage) = try AstraResponses.unpack(data)
        } catch OpenAIError.size where specRequest.purpose == .transcription {
            let raw = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
            throw CloudOutputTruncatedError(
                partialText: "",
                usage: raw.flatMap(AstraResponses.usage),
                effectiveModelID: OpenAIMode.deep.rawValue
            )
        }
        guard let json = try? JSONSerialization.jsonObject(with: unpackedBody),
              AstraResponses.matches(json, schema),
              let parsed = try? JSONDecoder().decode(T.self, from: unpackedBody) else {
            throw OpenAIError.invalid
        }
        try Task.checkCancellation()
        return (parsed, usage)
    }

    private static func buildResponsesRequestBody(
        audio: Data,
        prefix: String,
        specRequest: AstraRequest,
        formatSpec: [String: Any]
    ) throws -> OpenAIUpload {
        let token = "__RTT_AUDIO_\(UUID().uuidString)__"
        let content: [[String: Any]] = [
            ["type": "input_audio", "audio_url": token],
            ["type": "input_text", "text": String(decoding: specRequest.params, as: UTF8.self)]
        ]
        let payload: [String: Any] = [
            "model": OpenAIMode.deep.rawValue,
            "store": false,
            "stream": true,
            "instructions": specRequest.instructions,
            "input": [["role": "user", "content": content]],
            "reasoning": ["effort": specRequest.effort],
            "max_output_tokens": specRequest.maxOutput,
            "text": ["format": formatSpec]
        ]
        let shell = try JSONSerialization.data(withJSONObject: payload)
        let tokenData = Data(token.utf8)
        guard let tokenRange = shell.range(of: tokenData) else {
            throw OpenAIError.invalid
        }

        return try OpenAIUpload { file in
            try file.write(contentsOf: shell[..<tokenRange.lowerBound])
            try file.write(contentsOf: Data(prefix.utf8))
            var offset = audio.startIndex
            while offset < audio.endIndex {
                try Task.checkCancellation()
                let end = min(offset + audioBase64ChunkSize, audio.endIndex)
                try file.write(contentsOf: audio[offset..<end].base64EncodedData())
                offset = end
            }
            try file.write(contentsOf: shell[tokenRange.upperBound...])
        }
    }
}
