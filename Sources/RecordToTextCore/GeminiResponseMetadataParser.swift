import Foundation

public enum GeminiResponseMetadataParser {
    public static func parseUsage(from data: Data) -> CloudUsageMetadata? {
        let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
        return parseUsage(fromJSON: json)
    }

    public static func parseUsage(fromJSON json: [String: Any]?) -> CloudUsageMetadata? {
        let usageObject = json?["usageMetadata"] as? [String: Any]

        func integer(_ key: String) -> Int? {
            if let number = usageObject?[key] as? NSNumber {
                return number.intValue
            }
            return usageObject?[key] as? Int
        }

        let prompt = integer("promptTokenCount")
        let cached = integer("cachedContentTokenCount")
        let candidates = integer("candidatesTokenCount")
        let thoughts = integer("thoughtsTokenCount")
        let total = integer("totalTokenCount")
        let serviceTier = usageObject?["trafficType"] as? String
            ?? json?["serviceTier"] as? String
        if prompt == nil,
           cached == nil,
           candidates == nil,
           thoughts == nil,
           total == nil,
           serviceTier == nil
        {
            return nil
        }
        return CloudUsageMetadata(
            promptTokenCount: prompt,
            cachedContentTokenCount: cached,
            candidatesTokenCount: candidates,
            thoughtsTokenCount: thoughts,
            totalTokenCount: total,
            serviceTier: serviceTier
        )
    }

    public static func makeMetadata(
        from data: Data,
        requestedModelID: String,
        effectiveModelID: String,
        effectiveBackendType: ASRBackendType? = nil,
        retryCount: Int,
        fallbackReason: String?,
        thinkingLevel: GeminiThinkingLevel,
        latencySeconds: Double,
        discardedTruncatedUsage: CloudUsageMetadata? = nil,
        isSummary: Bool? = nil
    ) -> CloudTranscriptionMetadata {
        let json = (try? JSONSerialization.jsonObject(with: data))
            as? [String: Any]
        return makeMetadata(
            fromJSON: json,
            requestedModelID: requestedModelID,
            effectiveModelID: effectiveModelID,
            effectiveBackendType: effectiveBackendType,
            retryCount: retryCount,
            fallbackReason: fallbackReason,
            thinkingLevel: thinkingLevel,
            latencySeconds: latencySeconds,
            discardedTruncatedUsage: discardedTruncatedUsage,
            isSummary: isSummary
        )
    }

    public static func makeMetadata(
        fromJSON json: [String: Any]?,
        requestedModelID: String,
        effectiveModelID: String,
        effectiveBackendType: ASRBackendType? = nil,
        retryCount: Int,
        fallbackReason: String?,
        thinkingLevel: GeminiThinkingLevel,
        latencySeconds: Double,
        discardedTruncatedUsage: CloudUsageMetadata? = nil,
        isSummary: Bool? = nil
    ) -> CloudTranscriptionMetadata {
        let usage = parseUsage(fromJSON: json)
        return CloudTranscriptionMetadata(
            requestedModelID: requestedModelID,
            effectiveModelID: effectiveModelID,
            effectiveBackendType: effectiveBackendType,
            modelVersion: json?["modelVersion"] as? String,
            responseID: json?["responseId"] as? String,
            retryCount: retryCount,
            fallbackReason: fallbackReason,
            thinkingLevel: thinkingLevel,
            latencySeconds: latencySeconds,
            usage: usage,
            discardedTruncatedUsage: discardedTruncatedUsage,
            isSummary: isSummary
        )
    }
}
