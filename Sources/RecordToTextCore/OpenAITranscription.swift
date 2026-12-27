import Foundation

/// Ephemeral consent. Neither this value nor the client is encodable.
public struct OpenAIScope: Identifiable, Sendable, Equatable {
    public let id: UUID
    public let snapshot: JobSnapshot
    public let source: URL
    public let identity: RecordingID
    public let verifiedAttributeSignature: String?
    public let range: AudioRange
    public let slice: TranscriptionSourceSlice?
    public let resume: String?
    public let inputEstimate: Int

    public var count: Int {
        max(1, Int(ceil(Double(range.duration) / 1000 / snapshot.openAI.segmentLimit)))
    }

    public var terms: [String] {
        TermParser.merge([snapshot.terms])
    }

    public var estimate: Decimal {
        let mode = snapshot.openAI.mode
        return OpenAIPricing.usd(mode, ms: range.duration, input: inputEstimate * count, output: count * 5000)
    }

    public init(
        job: TranscriptionJob,
        duration: Double,
        identity: RecordingID,
        verifiedAttributeSignature: String? = nil
    ) throws {
        guard duration.isFinite,
              duration > 0,
              duration < 1e9,
              job.snapshot.backendType == .openAI else {
            throw OpenAIError.authorization
        }
        try job.sourceSlice?.validate(sourceDuration: duration)
        let start = job.sourceSlice?.startSeconds ?? 0
        let end = start + (job.sourceSlice?.durationSeconds ?? duration)
        guard let range = AudioRange(Int((start * 1000).rounded()), Int((end * 1000).rounded())) else {
            throw OpenAIError.authorization
        }
        self.range = range
        self.id = job.id
        self.snapshot = job.snapshot
        self.slice = job.sourceSlice
        self.resume = job.resumeFromRecoveryDirectory
        self.source = job.sourceURL
        self.identity = identity
        self.verifiedAttributeSignature = verifiedAttributeSignature
        try Self.validateFields(snapshot)
        if snapshot.openAI.mode == .deep {
            let length = min(range.duration, snapshot.openAI.profile.segmentSeconds * 1000)
            inputEstimate = try AstraRequest.transcription(snapshot: snapshot, ms: length).inputEstimate
                + (snapshot.openAI.references?.carryTerms == true ? 2048 : 0)
        } else {
            inputEstimate = 0
        }
    }

    public static func == (lhs: OpenAIScope, rhs: OpenAIScope) -> Bool {
        lhs.id == rhs.id
            && lhs.snapshot == rhs.snapshot
            && lhs.source == rhs.source
            && lhs.identity == rhs.identity
            && lhs.range == rhs.range
            && lhs.slice == rhs.slice
            && lhs.resume == rhs.resume
            && lhs.inputEstimate == rhs.inputEstimate
    }

    public static func validateFields(_ snapshot: JobSnapshot) throws {
        _ = try CloudRecordingContext.validated(snapshot.cloudRecordingContext)
        if snapshot.openAI.mode == .deep, !snapshot.openAI.profile.supported {
            throw OpenAIError.parameters
        }
        if snapshot.openAI.mode == .standard {
            let forbidden = CharacterSet(charactersIn: "<>\r\n\0")
            guard snapshot.terms.allSatisfy({ $0.rangeOfCharacter(from: forbidden) == nil }) else {
                throw OpenAIError.keywords
            }
            guard snapshot.openAI.languages.allSatisfy({
                $0.utf8.count == 2 && $0.utf8.allSatisfy { (97...122).contains($0) }
            }) else {
                throw OpenAIError.parameters
            }
        }
    }

    public func matches(_ job: TranscriptionJob) -> Bool {
        job.id == id
            && job.snapshot == snapshot
            && job.sourceSlice == slice
            && job.sourceURL == source
            && job.resumeFromRecoveryDirectory == resume
            && snapshot.outputContract == job.snapshot.outputContract
    }
}

public struct OpenAIExecution: Sendable {
    public let scope: OpenAIScope
    let client: OpenAIClient
    let allowed: [AudioRange]

    public init(scope: OpenAIScope, client: OpenAIClient, pending: [AudioRange]? = nil) {
        self.allowed = pending ?? [scope.range]
        self.scope = scope
        self.client = client
    }

    func transcribe(
        url: URL,
        start: Double,
        end: Double,
        runtime: ResolvedRuntime,
        recent: [Int] = []
    ) async throws -> CloudTranscriptionResult {
        guard let range = AudioRange(Int((start * 1000).rounded()), Int((end * 1000).rounded())),
              range.start >= scope.range.start,
              range.end <= scope.range.end,
              allowed.contains(where: { $0.start <= range.start && range.end <= $0.end }),
              let budget = CloudBudgetContext.current else {
            throw OpenAIError.authorization
        }
        let snapshot = scope.snapshot
        do {
            let data = try await OpenAIAudio.validated(
                url,
                ms: range.duration,
                ffmpeg: runtime.ffmpeg,
                ffprobe: runtime.ffprobe,
                mode: snapshot.openAI.mode,
                profile: snapshot.openAI.profile
            )
            switch snapshot.openAI.mode {
            case .standard:
                return try await client.standard(data, snapshot: snapshot, range: range, budget: budget)
            case .deep:
                return try await client.deep(data, snapshot: snapshot, range: range, budget: budget, recent: recent)
            }
        } catch OpenAIError.size {
            throw CloudOutputTruncatedError(partialText: "", effectiveModelID: snapshot.requestedModelID)
        }
    }
}

extension AudioRange {
    var heading: String {
        func stamp(_ seconds: Int) -> String {
            String(format: "%02d:%02d", seconds / 60, seconds % 60)
        }
        return "[\(stamp(start / 1000)) - \(stamp((end + 999) / 1000))]"
    }
}

extension OpenAIClient {
    func standard(
        _ data: Data,
        snapshot: JobSnapshot,
        range: AudioRange,
        budget: CloudSegmentBudget
    ) async throws -> CloudTranscriptionResult {
        try OpenAIScope.validateFields(snapshot)
        guard !data.isEmpty, data.count <= 24_000_000, range.duration <= 1_200_000 else {
            throw OpenAIError.size
        }
        let boundary = "rtt-" + UUID().uuidString
        var body = Data()
        func append(_ value: String) {
            body.append(contentsOf: value.utf8)
        }
        func field(_ name: String, _ value: String) {
            append("--\(boundary)\r\nContent-Disposition: form-data; name=\"\(name)\"\r\n\r\n\(value)\r\n")
        }
        let model = OpenAIMode.standard.rawValue
        field("model", model)
        field("response_format", "json")
        for language in TermParser.merge([snapshot.openAI.languages]) {
            field("languages[]", language)
        }
        for word in TermParser.merge([snapshot.terms]) {
            field("keywords[]", word)
        }
        let context = try CloudRecordingContext.validated(snapshot.cloudRecordingContext)
        if !context.isEmpty {
            field("prompt", context)
        }
        append("--\(boundary)\r\nContent-Disposition: form-data; name=\"file\"; filename=\"segment-0001.mp3\"\r\nContent-Type: audio/mpeg\r\n\r\n")
        let upload = try OpenAIUpload { file in
            try file.write(contentsOf: body)
            try file.write(contentsOf: data)
            try file.write(contentsOf: Data("\r\n--\(boundary)--\r\n".utf8))
        }

        var req = try request("audio/transcriptions")
        req.setValue("multipart/form-data; boundary=" + boundary, forHTTPHeaderField: "Content-Type")
        let reply = try await send(
            req,
            amount: OpenAIPricing.usd(.standard, ms: range.duration),
            budget: budget,
            limit: 4, upload: upload
        )
        guard let json = try? JSONSerialization.jsonObject(with: reply) as? [String: Any],
              json["error"] == nil || json["error"] is NSNull,
              let text = json["text"] as? String,
              TranscriptBody.containsSpeech(text) else {
            throw OpenAIError.empty
        }
        _ = try OutputContractValidator.validate(
            text: text,
            path: "OpenAI",
            canonicalPrompt: context,
            terms: snapshot.terms,
            recordingContextBlock: CloudRecordingContext.referenceBlock(context)
        )
        let languages = (json["languages"] as? [[String: Any]])?
            .compactMap { $0["code"] as? String }
            .filter { $0.range(of: "^[a-z]{2,3}$", options: .regularExpression) != nil }
        var metadata = CloudTranscriptionMetadata(
            requestedModelID: model,
            effectiveModelID: model,
            effectiveBackendType: .openAI,
            usage: AstraResponses.usage(json)
        )
        metadata.languageCodes = languages.map { Array($0.prefix(32)) }
        return .init(text: range.heading + "\n【分段時間】\n" + text, metadata: metadata)
    }
}
