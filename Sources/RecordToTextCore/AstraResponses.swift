import Foundation

enum AstraResponses {
    static func usage(_ json: [String: Any]) -> CloudUsageMetadata? {
        guard let usage = json["usage"] as? [String: Any] else { return nil }
        func count(_ key: String) -> Int? {
            guard let number = usage[key] as? Int, (0...100_000_000).contains(number) else { return nil }
            return number
        }
        return .init(promptTokenCount: count("input_tokens"), candidatesTokenCount: count("output_tokens"),
                     totalTokenCount: count("total_tokens"))
    }

    static func unpack(_ data: Data) throws -> (Data, CloudUsageMetadata?) {
        guard let body = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              body["error"] == nil || body["error"] is NSNull else { throw OpenAIError.invalid }
        let detail = body["incomplete_details"] as? [String: Any]
        if body["status"] as? String == "incomplete" {
            if detail?["reason"] as? String == "max_output_tokens" { throw OpenAIError.size }
            if detail?["reason"] as? String == "content_filter" { throw OpenAIError.refusal }
            throw OpenAIError.incomplete
        }
        guard body["status"] as? String == "completed", body["incomplete_details"] == nil || body["incomplete_details"] is NSNull,
              let output = body["output"] as? [[String: Any]] else { throw OpenAIError.invalid }
        var result: Data?
        for item in output {
            if item["type"] as? String == "reasoning" { continue }
            guard item["type"] as? String == "message", item["role"] as? String == "assistant",
                  item["status"] == nil || item["status"] as? String == "completed",
                  let content = item["content"] as? [[String: Any]] else { throw OpenAIError.invalid }
            for part in content {
                if part["type"] as? String == "refusal" { throw OpenAIError.refusal }
                guard part["type"] as? String == "output_text", let text = part["text"] as? String,
                      result == nil else { throw OpenAIError.invalid }
                result = Data(text.utf8)
            }
        }
        guard let result, !result.isEmpty else { throw OpenAIError.empty }
        return (result, usage(body))
    }

    // The format sent to the service is also the local allowlist.
    static func matches(_ value: Any, _ schema: [String: Any]) -> Bool {
        let types = schema["type"] as? [String] ?? [schema["type"] as? String ?? ""]
        if value is NSNull { return types.contains("null") }
        switch types.first {
        case "object":
            guard let row = value as? [String: Any], let properties = schema["properties"] as? [String: [String: Any]],
                  Set(row.keys) == Set(properties.keys) else { return false }
            return row.allSatisfy { matches($0.value, properties[$0.key]!) }
        case "array":
            guard let list = value as? [Any], let item = schema["items"] as? [String: Any] else { return false }
            return list.allSatisfy { matches($0, item) }
        case "string":
            guard let text = value as? String else { return false }
            return (schema["enum"] as? [String])?.contains(text) ?? true
        case "integer", "boolean":
            guard let n = value as? NSNumber else { return false }
            let boolean = CFGetTypeID(n) == CFBooleanGetTypeID()
            return types.first == "boolean" ? boolean : !boolean && value is Int
        default: return false
        }
    }
}

extension OpenAIClient {
    func respond<T: Decodable & Sendable>(audio: Data, ms: Int, context: [String: Any],
            instructions: String, format: String, review: Bool, budget: CloudSegmentBudget,
            as: T.Type) async throws -> (T, CloudUsageMetadata?) {
        try Task.checkCancellation()
        let prefix = "data:audio/mpeg;base64,"
        guard ms > 0, ms <= 900_000, ms * 32 <= 64 << 20, !audio.isEmpty,
              (audio.count + 2) / 3 * 4 + prefix.utf8.count <= 50 << 20 else { throw OpenAIError.size }
        let params = try JSONSerialization.data(withJSONObject: context, options: .sortedKeys)
        guard params.count < 131072, let spec = try JSONSerialization.jsonObject(with: Data(format.utf8)) as? [String: Any],
              let schema = spec["schema"] as? [String: Any] else { throw OpenAIError.parameters }
        let maxOutput = review ? 8192 : 32768
        let content = [["type":"input_audio", "audio_url":prefix + audio.base64EncodedString()],
                       ["type":"input_text", "text":String(decoding: params, as: UTF8.self)]]
        let message: [String: Any] = ["role":"user", "content":content]
        let payload: [String: Any] = [
            "model":OpenAIMode.deep.rawValue, "store":false, "stream":false, "instructions":instructions,
            "input":[message], "reasoning":["effort":"low"], "max_output_tokens":maxOutput, "text":["format":spec]
        ]
        var req = try request("responses")
        req.httpBody = try JSONSerialization.data(withJSONObject: payload)
        let cost = OpenAIPricing.usd(.deep, ms: ms, input: params.count + instructions.utf8.count + format.utf8.count + 256, output: maxOutput)
        let data = try await send(req, amount: cost, budget: budget, limit: review ? 1 : 4)
        try Task.checkCancellation()
        let body: Data
        let usage: CloudUsageMetadata?
        do { (body, usage) = try AstraResponses.unpack(data) }
        catch OpenAIError.size where !review {
            let raw = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
            throw CloudOutputTruncatedError(partialText: "", usage: raw.flatMap(AstraResponses.usage),
                                            effectiveModelID: OpenAIMode.deep.rawValue)
        }
        guard let json = try? JSONSerialization.jsonObject(with: body), AstraResponses.matches(json, schema),
              let parsed = try? JSONDecoder().decode(T.self, from: body) else { throw OpenAIError.invalid }
        try Task.checkCancellation()
        return (parsed, usage)
    }
}
