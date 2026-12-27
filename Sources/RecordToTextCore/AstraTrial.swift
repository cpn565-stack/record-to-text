import Foundation

/// A sample is never a queue job or a checkpoint. Its response and diagnostics
/// live only while the user has the confirmation sheet open.
public struct AstraTrial: Sendable {
    public static let durationMS = 30_000
    public let scope: OpenAIScope
    public let windows: [AudioRange]
    public private(set) var clip: AudioRange
    private let request: AstraRequest

    public var inputEstimate: Int { request.inputEstimate }
    public var reservation: Decimal { request.reservation }
    public var estimate: Decimal {
        OpenAIPricing.usd(.deep, ms: clip.duration, input: request.inputEstimate, output: 5000)
    }

    public init(scope: OpenAIScope, pending: [AudioRange]) throws {
        let windows = pending.filter { $0.duration >= Self.durationMS }
        guard scope.snapshot.openAI.mode == .deep,
              windows.allSatisfy({ scope.range.start <= $0.start && $0.end <= scope.range.end }),
              let start = windows.first?.start,
              let clip = AudioRange(start, start + Self.durationMS) else {
            throw OpenAIError.authorization
        }
        self.scope = scope
        self.windows = windows
        self.clip = clip
        self.request = try .transcription(snapshot: scope.snapshot, ms: clip.duration, trial: true)
    }

    /// Keep the entire clip inside a single unfinished interval, including on
    /// a resumed recording whose time coordinates start at a nonzero offset.
    public mutating func select(startMS: Int) throws {
        guard windows.contains(where: { $0.start <= startMS && startMS <= $0.end - Self.durationMS }),
              let range = AudioRange(startMS, startMS + Self.durationMS) else {
            throw OpenAIError.authorization
        }
        clip = range
    }

    public struct Report: Sendable {
        public let transcript: String?
        public let usage: CloudUsageMetadata?
        public let attempt: CloudAttemptDiagnostic?
        public let failure: String?
        public let diagnostic: CloudFailureDiagnostic?
    }

    public func run(
        paths: ApplicationPaths,
        ffmpeg: URL,
        ffprobe: URL,
        client: OpenAIClient,
        validate: @MainActor @Sendable () throws -> Void
    ) async throws -> Report {
        if let cap = client.allowance.cap, cap < reservation {
            throw OpenAIError.budget
        }
        let audio = try await OpenAIAudio.prepareClip(
            source: scope.source,
            identity: scope.identity,
            clip: clip,
            ffmpeg: ffmpeg,
            ffprobe: ffprobe,
            paths: paths,
            review: false,
            verifiedAttributeSignature: scope.verifiedAttributeSignature
        )
        try await validate()
        try Task.checkCancellation()

        let collector = CloudDiagnosticCollector()
        collector.setModel(OpenAIMode.deep.rawValue)
        do {
            let result = try await CloudDiagnosticContext.$current.withValue(collector) {
                try await client.transcribeTurns(
                    audio,
                    snapshot: scope.snapshot,
                    range: clip,
                    request: request,
                    budget: .init(limit: .seconds(180))
                )
            }
            try Task.checkCancellation()
            return Report(
                transcript: result.text,
                usage: result.metadata.usage,
                attempt: collector.lastAttempt,
                failure: nil,
                diagnostic: nil
            )
        } catch {
            try Task.checkCancellation()
            let unknown = error as? OpenAIResultUnknown
            let message = unknown?.localizedDescription
                ?? (error as? OpenAIError)?.localizedDescription
                ?? OpenAIError.invalid.localizedDescription
            return Report(
                transcript: nil,
                usage: nil,
                attempt: collector.lastAttempt,
                failure: message,
                diagnostic: unknown?.diagnostic
            )
        }
    }
}
