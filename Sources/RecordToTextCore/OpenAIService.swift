import Foundation

public enum OpenAIMode: String, Codable, CaseIterable, Sendable {
    case standard = "gpt-transcribe"
    case deep = "gpt-6.3-astra"

    public var label: String {
        self == .standard ? "GPT-Transcribe 一般文字稿" : "Astra 深度轉錄（實驗）"
    }

    public var note: String {
        self == .standard ? "提供分段時間，無自動講者標記" : "講者與時間為估計，建議核對"
    }

    /// New full-recording requests. Review clips have a separate, explicit scope.
    public var limit: Double {
        self == .standard ? 1200 : 300
    }

    static let legacyDeepSegmentSeconds: Double = 900
    public static let reviewLimitMS = 900_000

    public var contract: String {
        self == .standard ? "segment-text-v1" : "transcript_turns_v1"
    }
}

public struct OpenAIOptions: Codable, Equatable, Sendable {
    public var mode: OpenAIMode = .standard
    public var languages: [String] = []
    public var enableDeep = false
    public var budgetUSD: Decimal?
    private var astraProfile: AstraProfile?
    public internal(set) var references: AstraReferences?

    public mutating func preserveAstraSettings(from previous: OpenAIOptions) {
        profile = previous.profile
        references = previous.references
    }

    public var profile: AstraProfile {
        get { astraProfile ?? .init() }
        set { astraProfile = newValue == .init() ? nil : newValue }
    }

    public var segmentLimit: Double {
        mode == .deep && profile.supported ? Double(profile.segmentSeconds) : mode.limit
    }

    public init() {}
}

public extension ASRBackendType {
    var google: Bool { self == .googleAIStudio || self == .vertexAI }
    var recipient: String { google ? "Google" : self == .openAI ? "OpenAI" : "本機" }
}

public enum OpenAIError: Error, LocalizedError, Equatable {
    case key, access, missing, parameters, rate, quota, unknown
    case refusal, incomplete, invalid, size, budget, authorization, keywords, empty

    public var errorDescription: String? {
        switch self {
        case .key: return "請檢查 OpenAI 金鑰。"
        case .access: return "沒有此模型或專案的存取權，請核對權限。"
        case .missing: return "找不到模型或端點。"
        case .parameters: return "服務未接受參數，請返回調整語言、背景、詞庫或確認音訊與結構化輸出支援。"
        case .rate: return "OpenAI 速率限制，請稍後手動重送。"
        case .quota: return "請檢查 OpenAI 餘額、消費上限或專案配額。"
        case .unknown: return "前次請求結果未知，重新送出可能再次計費。"
        case .refusal: return "服務拒絕處理，請人工核對。"
        case .incomplete: return "服務未完成輸出，請縮短選段。"
        case .invalid: return "回應格式或內容不完整，未採用。"
        case .size: return "音訊或輸出過長，請縮短選段。"
        case .budget: return "可能超過本次送出限額，已暫停。請核對預算。"
        case .authorization: return "請重新確認音訊、服務與傳送範圍。"
        case .keywords: return "請先修正詞庫，每項須單行且不可有 < 或 >。"
        case .empty: return "沒有可核對的正文，請人工確認音訊。"
        }
    }
}

/// USD, short context, standard tier. No rounding until display.
public enum OpenAIPricing {
    public static let date = "2026-12-12"

    public static func usd(_ mode: OpenAIMode, ms: Int, input: Int = 0, output: Int = 0) -> Decimal {
        if mode == .standard {
            return Decimal(ms) * 45 / 600_000_000
        }
        return Decimal(ms) * 160 / 1_000_000_000 + (Decimal(input) * 8 + Decimal(output) * 40) / 1_000_000
    }

    public static func display(_ amount: Decimal) -> String {
        String(format: "US$%.4f", NSDecimalNumber(decimal: amount).doubleValue)
    }

    public static func estimate(_ mode: OpenAIMode, ms: Int, count: Int, review: Bool = false, input: Int = 1000) -> String {
        let audio = usd(mode, ms: ms)
        if mode == .standard {
            return "每分鐘 US$0.0045，約 \(display(audio))"
        }
        let out = review ? 2000 : 5000
        let total = usd(mode, ms: ms, input: count * input, output: count * out)
        return "音訊 \(display(audio))，每段假設文字 \(input)、輸出含推理 \(out) tokens，合計約 \(display(total))"
    }
}

public actor OpenAIAllowance {
    private(set) var spent: Decimal = 0
    private var counts: [UUID: Int] = [:]
    public let cap: Decimal?

    public init(_ cap: Decimal?) {
        self.cap = cap
    }

    public func reserve(root: UUID, amount: Decimal, limit: Int) throws {
        guard amount > 0,
              counts[root, default: 0] < limit,
              cap.map({ spent + amount <= $0 }) ?? true else {
            throw OpenAIError.budget
        }
        counts[root, default: 0] += 1
        spent += amount
    }

    /// Monetary reservations and attempt limits are separate. Refunding
    /// a rejection must never authorize an extra send for an adaptive root.
    fileprivate func settle(reserved: Decimal, actual: Decimal) {
        spent += actual - reserved
    }
}

public struct OpenAIReply: Sendable {
    public let status: Int
    public let body: Data
    public let retryAfter: Double?

    public init(_ status: Int, _ body: Data, retryAfter: Double? = nil) {
        self.status = status
        self.body = body
        self.retryAfter = retryAfter
    }
}

/// A POST was attempted without a reliable result. Only the sanitized
/// classification crosses the transport boundary, never a raw provider error.
struct OpenAIResultUnknown: LocalizedError, Sendable {
    let diagnostic: CloudFailureDiagnostic

    var errorDescription: String? {
        diagnostic.openAIMessage + OpenAIError.unknown.localizedDescription
    }
}

public protocol OpenAITransport: Sendable {
    func send(_ request: URLRequest) async throws -> OpenAIReply
    func upload(_ request: URLRequest, fromFile url: URL) async throws -> OpenAIReply
}

public extension OpenAITransport {
    // Preserve the request contract for injected transports.
    func upload(_ request: URLRequest, fromFile url: URL) async throws -> OpenAIReply {
        var copy = request
        copy.httpBody = try Data(contentsOf: url, options: .mappedIfSafe)
        return try await send(copy)
    }
}

public final class OfficialTransport: NSObject, OpenAITransport, URLSessionTaskDelegate, @unchecked Sendable {
    private final class RedirectBlocker: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
        func urlSession(
            _ session: URLSession,
            task: URLSessionTask,
            willPerformHTTPRedirection response: HTTPURLResponse,
            newRequest request: URLRequest,
            completionHandler: @escaping (URLRequest?) -> Void
        ) {
            completionHandler(nil)
        }
    }

    private final class DataTaskDelegate: NSObject, URLSessionDataDelegate, @unchecked Sendable {
        private static let maxUnaryBytes = 4_194_304

        private let lock = NSLock()
        private let expectedURL: URL?
        private let isStreamingRequest: Bool
        private let started: ContinuousClock.Instant

        private var continuation: CheckedContinuation<OpenAIReply, Error>?
        private var finished = false
        private var cancelled = false
        private var httpResponse: HTTPURLResponse?
        private var sseParser: AstraResponseStream?
        private var unaryBytes = Data()
        private var firstByteSeconds: Double?

        init(expectedURL: URL?, isStreamingRequest: Bool, started: ContinuousClock.Instant) {
            self.expectedURL = expectedURL
            self.isStreamingRequest = isStreamingRequest
            self.started = started
            super.init()
        }

        func start(task: URLSessionDataTask, continuation: CheckedContinuation<OpenAIReply, Error>) {
            let shouldCancel: Bool = lock.withLock {
                if cancelled || finished {
                    finished = true
                    return true
                }
                self.continuation = continuation
                return false
            }
            if shouldCancel {
                task.cancel()
                continuation.resume(throwing: CancellationError())
                return
            }
            task.resume()
        }

        func cancel(task: URLSessionDataTask) {
            let pending: CheckedContinuation<OpenAIReply, Error>? = lock.withLock {
                cancelled = true
                return takeContinuationLocked()
            }
            task.cancel()
            pending?.resume(throwing: CancellationError())
        }

        func recordDiagnostics(to diagnostics: CloudDiagnosticCollector?) {
            guard let diagnostics else { return }
            let snapshot: (status: Int?, isSSE: Bool, firstByte: Double?, received: Int, events: Int) = lock.withLock {
                (
                    status: httpResponse?.statusCode,
                    isSSE: sseParser != nil,
                    firstByte: firstByteSeconds,
                    received: sseParser?.receivedBytes ?? unaryBytes.count,
                    events: sseParser?.eventCount ?? 0
                )
            }
            if let status = snapshot.status {
                diagnostics.updateCurrentAttempt(httpStatus: status)
            }
            if snapshot.isSSE {
                diagnostics.updateCurrentAttempt(
                    firstResponseByteSeconds: snapshot.firstByte,
                    receivedByteCount: snapshot.received,
                    sseEventCount: snapshot.events
                )
            }
        }

        func urlSession(
            _ session: URLSession, task: URLSessionTask,
            willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest,
            completionHandler: @escaping (URLRequest?) -> Void
        ) {
            completionHandler(nil)
        }

        func urlSession(
            _ session: URLSession, dataTask: URLSessionDataTask,
            didReceive response: URLResponse,
            completionHandler: @escaping (URLSession.ResponseDisposition) -> Void
        ) {
            var disposition: URLSession.ResponseDisposition = .allow
            var outcome: Result<OpenAIReply, Error>?
            var pending: CheckedContinuation<OpenAIReply, Error>?

            lock.withLock {
                guard !finished else {
                    disposition = .cancel
                    return
                }
                guard let http = response as? HTTPURLResponse, http.url == expectedURL else {
                    outcome = .failure(OpenAIError.unknown)
                    pending = takeContinuationLocked()
                    disposition = .cancel
                    return
                }
                httpResponse = http
                if (200...299).contains(http.statusCode), isStreamingRequest {
                    guard http.mimeType?.lowercased() == "text/event-stream" else {
                        outcome = .failure(OpenAIResultUnknown(diagnostic: .init(category: .invalidResponse, stage: .generation)))
                        pending = takeContinuationLocked()
                        disposition = .cancel
                        return
                    }
                    sseParser = AstraResponseStream()
                }
            }
            completionHandler(disposition)
            if let pending, let outcome { pending.resume(with: outcome) }
        }

        func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
            guard !data.isEmpty else { return }
            var outcome: Result<OpenAIReply, Error>?
            var pending: CheckedContinuation<OpenAIReply, Error>?
            var shouldCancelTask = false

            lock.withLock {
                guard !finished else { return }
                if firstByteSeconds == nil { firstByteSeconds = started.duration(to: .now).secondsValue }
                if let parser = sseParser {
                    do {
                        if let terminal = try parser.appendChunk(data) {
                            outcome = .success(OpenAIReply(httpResponse?.statusCode ?? 200, terminal))
                            pending = takeContinuationLocked()
                            shouldCancelTask = true
                        }
                    } catch {
                        outcome = .failure(error)
                        pending = takeContinuationLocked()
                        shouldCancelTask = true
                    }
                } else {
                    guard unaryBytes.count + data.count <= Self.maxUnaryBytes else {
                        outcome = .failure(OpenAIError.invalid)
                        pending = takeContinuationLocked()
                        shouldCancelTask = true
                        return
                    }
                    unaryBytes.append(data)
                }
            }
            if shouldCancelTask { dataTask.cancel() }
            if let pending, let outcome { pending.resume(with: outcome) }
        }

        func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
            var outcome: Result<OpenAIReply, Error>?
            var pending: CheckedContinuation<OpenAIReply, Error>?

            lock.withLock {
                guard !finished else { return }
                if let error {
                    outcome = .failure(cancelled ? CancellationError() : error)
                    pending = takeContinuationLocked()
                    return
                }
                guard let http = httpResponse else {
                    outcome = .failure(OpenAIError.unknown)
                    pending = takeContinuationLocked()
                    return
                }
                if let parser = sseParser {
                    do { outcome = .success(OpenAIReply(http.statusCode, try parser.finish())) }
                    catch { outcome = .failure(error) }
                } else {
                    outcome = .success(OpenAIReply(http.statusCode, unaryBytes, retryAfter: Self.parseRetryAfter(from: http)))
                }
                pending = takeContinuationLocked()
            }
            if let pending, let outcome { pending.resume(with: outcome) }
        }

        private func takeContinuationLocked() -> CheckedContinuation<OpenAIReply, Error>? {
            finished = true
            let pending = continuation
            continuation = nil
            return pending
        }

        private static func parseRetryAfter(from response: HTTPURLResponse) -> Double? {
            response.value(forHTTPHeaderField: "Retry-After").flatMap { value -> Double? in
                if let seconds = Double(value), seconds.isFinite {
                    return max(0, seconds)
                }
                let formatter = DateFormatter()
                formatter.locale = Locale(identifier: "en_US_POSIX")
                formatter.dateFormat = "EEE',' dd MMM yyyy HH':'mm':'ss z"
                return formatter.date(from: value).map { max(0, $0.timeIntervalSinceNow) }
            }
        }
    }

    private let redirectBlocker: RedirectBlocker
    private let session: URLSession

    public override init() {
        let blocker = RedirectBlocker()
        self.redirectBlocker = blocker
        self.session = Self.makeSession(protocolClasses: nil, delegate: blocker)
        super.init()
    }

    init(protocolClasses: [AnyClass]) {
        let blocker = RedirectBlocker()
        self.redirectBlocker = blocker
        self.session = Self.makeSession(protocolClasses: protocolClasses, delegate: blocker)
        super.init()
    }

    deinit {
        session.invalidateAndCancel()
    }

    private static func makeSession(
        protocolClasses: [AnyClass]?,
        delegate: URLSessionTaskDelegate
    ) -> URLSession {
        let config = URLSessionConfiguration.ephemeral
        config.urlCache = nil
        config.httpCookieStorage = nil
        config.urlCredentialStorage = nil
        config.timeoutIntervalForRequest = 300
        config.timeoutIntervalForResource = 1_200
        if let protocolClasses {
            config.protocolClasses = protocolClasses
        }
        return URLSession(configuration: config, delegate: delegate, delegateQueue: nil)
    }

    public func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest,
        completionHandler: @escaping (URLRequest?) -> Void
    ) {
        completionHandler(nil)
    }

    public static func allowed(_ request: URLRequest) -> Bool {
        guard let url = request.url else { return false }
        let paths: [String]
        if request.httpMethod == "GET" {
            paths = OpenAIMode.allCases.map { "models/" + $0.rawValue }
        } else if request.httpMethod == "POST" {
            paths = ["responses", "audio/transcriptions"]
        } else {
            paths = []
        }
        return paths.contains { url.absoluteString == "https://api.openai.com/v1/" + $0 }
    }

    public func send(_ request: URLRequest) async throws -> OpenAIReply {
        try await perform(request, file: nil)
    }

    public func upload(_ request: URLRequest, fromFile url: URL) async throws -> OpenAIReply {
        try await perform(request, file: url)
    }

    private func perform(_ request: URLRequest, file: URL?) async throws -> OpenAIReply {
        guard Self.allowed(request) else {
            throw OpenAIError.authorization
        }
        try Task.checkCancellation()

        let started = ContinuousClock.now
        let diagnostics = CloudDiagnosticContext.current
        let isStreaming = request.value(forHTTPHeaderField: "Accept") == "text/event-stream"
        let task: URLSessionDataTask = file.map { session.uploadTask(with: request, fromFile: $0) } ?? session.dataTask(with: request)
        let taskDelegate = DataTaskDelegate(
            expectedURL: request.url,
            isStreamingRequest: isStreaming,
            started: started
        )
        task.delegate = taskDelegate
        defer {
            taskDelegate.recordDiagnostics(to: diagnostics)
        }
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                taskDelegate.start(task: task, continuation: continuation)
            }
        } onCancel: {
            taskDelegate.cancel(task: task)
        }
    }
}

public struct OpenAIClient: Sendable {
    let key: String
    let transport: any OpenAITransport
    let allowance: OpenAIAllowance
    let authorizePost: @Sendable () async throws -> Void
    let sleep: @Sendable (Double) async throws -> Void

    public init(
        key: String,
        transport: any OpenAITransport = OfficialTransport(),
        allowance: OpenAIAllowance = .init(nil),
        authorizePost: @escaping @Sendable () async throws -> Void = {},
        sleep: @escaping @Sendable (Double) async throws -> Void = { try await Task.sleep(for: .seconds($0)) }
    ) {
        self.key = key.trimmingCharacters(in: .whitespacesAndNewlines)
        self.transport = transport
        self.allowance = allowance
        self.authorizePost = authorizePost
        self.sleep = sleep
    }

    func request(_ path: String, method: String = "POST") throws -> URLRequest {
        guard !key.isEmpty, key.utf8.allSatisfy({ (33...126).contains($0) }) else {
            throw OpenAIError.key
        }
        guard let url = URL(string: "https://api.openai.com/v1/" + path) else {
            throw OpenAIError.authorization
        }
        var req = URLRequest(url: url)
        req.httpMethod = method
        req.setValue("Bearer " + key, forHTTPHeaderField: "Authorization")
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        guard OfficialTransport.allowed(req) else {
            throw OpenAIError.authorization
        }
        return req
    }

    public func check(_ model: OpenAIMode) async throws {
        let req = try request("models/" + model.rawValue, method: "GET")
        let data = try await send(req, amount: 0, budget: CloudSegmentBudget(limit: .seconds(30)), limit: 1)
        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              json["id"] as? String == model.rawValue else {
            throw OpenAIError.invalid
        }
    }

    func send(_ source: URLRequest, amount: Decimal, budget: CloudSegmentBudget, limit: Int,
              upload: OpenAIUpload? = nil, astra: AstraRequest? = nil) async throws -> Data {
        for attempt in 0..<limit {
            try Task.checkCancellation()
            var req = source
            let stage: CloudDiagnosticStage = req.httpMethod == "POST" ? .generation : .auth
            let streaming = req.value(forHTTPHeaderField: "Accept") == "text/event-stream"
            req.timeoutInterval = try budget.timeout(limit == 1 ? 180 : 900, stage: stage.rawValue)
            if req.httpMethod == "POST" {
                try await authorizePost()
                try Task.checkCancellation()
                try await allowance.reserve(root: budget.rootSegmentID, amount: amount, limit: limit)
                if Task.isCancelled {
                    await allowance.settle(reserved: amount, actual: 0)
                    throw CancellationError()
                }
            }
            let diagnostics = CloudDiagnosticContext.current
            let attemptID = diagnostics?.requestStarted(stage: stage, responseMode: streaming ? .openAISSE : .unaryJSON)
            let began = ContinuousClock.now
            let response: OpenAIReply
            do {
                let fixed = req
                response = try await budget.withDeadline(stage: stage.rawValue) {
                    if let upload { return try await transport.upload(fixed, fromFile: upload.url) }
                    return try await transport.send(fixed)
                }
            } catch {
                // A timeout or broken stream after POST may still be billed.
                if stage == .generation, error as? OpenAIError == .authorization {
                    await allowance.settle(reserved: amount, actual: 0)
                }
                try Task.checkCancellation()
                diagnostics?.updateCurrentAttempt(
                    attemptID: attemptID,
                    completedSeconds: began.duration(to: .now).secondsValue
                )
                if let known = error as? OpenAIError, known != .unknown { throw known }
                if let uncertain = error as? OpenAIResultUnknown { throw uncertain }
                guard stage == .generation else { throw OpenAIError.unknown }
                throw OpenAIResultUnknown(diagnostic: .classify(error, stage: stage))
            }
            if stage == .generation {
                if (400...499).contains(response.status), response.status != 408 {
                    await allowance.settle(reserved: amount, actual: 0)
                } else if (200...299).contains(response.status), response.body.count <= 4_194_304,
                          let astra, let actual = astra.reportedCost(response.body) {
                    await allowance.settle(reserved: amount, actual: actual)
                }
            }
            try Task.checkCancellation()
            diagnostics?.updateCurrentAttempt(
                attemptID: attemptID,
                httpStatus: response.status,
                completedSeconds: began.duration(to: .now).secondsValue,
                receivedByteCount: streaming && (200...299).contains(response.status) ? nil : response.body.count
            )
            guard response.body.count <= 4_194_304 else {
                throw OpenAIError.invalid
            }
            if (200...299).contains(response.status) {
                return response.body
            }
            try await handleNonSuccessResponse(
                response,
                attempt: attempt,
                limit: limit,
                stage: stage,
                budget: budget
            )
        }
        throw OpenAIError.rate
    }

    private func handleNonSuccessResponse(
        _ response: OpenAIReply,
        attempt: Int,
        limit: Int,
        stage: CloudDiagnosticStage,
        budget: CloudSegmentBudget
    ) async throws {
        let json = try? JSONSerialization.jsonObject(with: response.body) as? [String: Any]
        let detail = json?["error"] as? [String: Any]
        let code = detail?["code"] as? String ?? ""
        switch response.status {
        case 413:
            throw OpenAIError.size
        case 400, 422:
            if code == "audio_too_large" { throw OpenAIError.size }
            if code == "content_policy_violation" { throw OpenAIError.refusal }
            throw OpenAIError.parameters
        case 401:
            throw OpenAIError.key
        case 403:
            throw OpenAIError.access
        case 404:
            throw OpenAIError.missing
        case 429:
            guard code == "rate_limit_exceeded" else { throw OpenAIError.quota }
            let delay = response.retryAfter ?? (pow(2.0, Double(attempt + 1)) + Double.random(in: 0...0.25))
            guard attempt + 1 < limit, delay < budget.remaining().secondsValue else { throw OpenAIError.rate }
            try await sleep(delay)
        case 408, 500...599:
            guard stage == .generation else { throw OpenAIError.unknown }
            throw OpenAIResultUnknown(diagnostic: .http(response.status, stage: stage))
        default:
            throw OpenAIError.invalid
        }
    }
}
