import Foundation

public enum GCloudAuthError: LocalizedError, Equatable {
    case gcloudNotFound
    case commandFailed(status: Int32, message: String)
    case tokenEmpty
    case projectNotFound
    case cancelled

    public var errorDescription: String? {
        switch self {
        case .gcloudNotFound:
            return "找不到 gcloud CLI 工具。請確認已安裝 Google Cloud SDK，且位於 PATH 或常用路徑（如 /opt/homebrew/bin/gcloud）。"
        case let .commandFailed(status, message):
            let trimmed = message.trimmingCharacters(in: .whitespacesAndNewlines)
            return "gcloud 執行失敗（結束碼 \(status)）：\(trimmed.isEmpty ? "未登入或憑證已過期，請於終端機執行 `gcloud auth login` 或 `gcloud auth application-default login`" : trimmed)"
        case .tokenEmpty:
            return "gcloud 回傳的 Access Token 為空。"
        case .projectNotFound:
            return "找不到當前已設定的 GCP Project ID。請於終端機執行 `gcloud config set project <PROJECT_ID>` 或於設定中手動指定。"
        case .cancelled:
            return "gcloud 驗證程序已取消。"
        }
    }
}

public final class GCloudAuthService: @unchecked Sendable {
    /// Standard gcloud user tokens live about an hour, but the CLI does not
    /// report the real expiry of the token it prints (impersonation policies
    /// can issue shorter-lived ones). Cache conservatively; anything shorter
    /// is recovered by the 401 auto-refresh path in the Vertex backend.
    private static let cachedTokenTTL: TimeInterval = 30 * 60
    public static let cachedProjectTTL: TimeInterval = 5 * 60

    private static let allowlistedEnvironmentKeys: [String] = [
        "HOME", "USER", "LOGNAME", "TMPDIR", "LANG", "LC_ALL", "TZ",
        "CLOUDSDK_CONFIG", "CLOUDSDK_PYTHON", "CLOUDSDK_PYTHON_ARGS", "CLOUDSDK_ACTIVE_CONFIG_NAME",
        "GOOGLE_APPLICATION_CREDENTIALS",
        "HTTP_PROXY", "HTTPS_PROXY", "ALL_PROXY", "NO_PROXY",
        "http_proxy", "https_proxy", "no_proxy",
        "SSL_CERT_FILE", "SSL_CERT_DIR"
    ]

    private struct CachedToken {
        let token: String
        let expiresAt: Date
    }

    private struct CachedProject {
        let projectID: String
        let expiresAt: Date
    }

    private final class AsyncSerialGate: @unchecked Sendable {
        private let lock = NSLock()
        private var isLocked = false
        private var waiters: [CheckedContinuation<Void, Never>] = []

        func withLock<T>(_ operation: () async throws -> T) async rethrows -> T {
            await acquire()
            defer { release() }
            return try await operation()
        }

        private func acquire() async {
            let acquiredImmediately = lock.withLock { () -> Bool in
                if !isLocked {
                    isLocked = true
                    return true
                }
                return false
            }
            if acquiredImmediately { return }
            await withCheckedContinuation { continuation in
                let shouldResumeNow = lock.withLock { () -> Bool in
                    if !isLocked {
                        isLocked = true
                        return true
                    }
                    waiters.append(continuation)
                    return false
                }
                if shouldResumeNow {
                    continuation.resume()
                }
            }
        }

        private func release() {
            let next = lock.withLock { () -> CheckedContinuation<Void, Never>? in
                if !waiters.isEmpty {
                    return waiters.removeFirst()
                }
                isLocked = false
                return nil
            }
            next?.resume()
        }
    }

    private struct InFlightRequest {
        let id: UUID
        let epoch: UInt64
        let startedAt: ContinuousClock.Instant
        let task: Task<String, Error>
    }

    private let runner: ProcessRunner
    private let runnerGate = AsyncSerialGate()
    private let customGCloudPath: String?
    private let inheritedEnvironmentProvider: @Sendable () -> [String: String]
    private let nowProvider: @Sendable () -> Date
    private let lock = NSLock()
    private var cachedToken: CachedToken?
    private var cachedProject: CachedProject?
    private var tokenEpoch: UInt64 = 0
    private var projectEpoch: UInt64 = 0
    private var inFlightTokenRefresh: InFlightRequest?
    private var inFlightProjectLookup: InFlightRequest?

    public var configuredCustomGCloudPath: String? {
        customGCloudPath
    }

    public init(
        customGCloudPath: String? = nil,
        runner: ProcessRunner = ProcessRunner()
    ) {
        self.customGCloudPath = customGCloudPath
        self.runner = runner
        self.inheritedEnvironmentProvider = { ProcessInfo.processInfo.environment }
        self.nowProvider = { Date() }
    }

    internal init(
        customGCloudPath: String? = nil,
        runner: ProcessRunner = ProcessRunner(),
        inheritedEnvironmentProvider: @escaping @Sendable () -> [String: String],
        nowProvider: @escaping @Sendable () -> Date = { Date() }
    ) {
        self.customGCloudPath = customGCloudPath
        self.runner = runner
        self.inheritedEnvironmentProvider = inheritedEnvironmentProvider
        self.nowProvider = nowProvider
    }

    internal func gcloudEnvironment(executableURL: URL) -> [String: String] {
        let inherited = inheritedEnvironmentProvider()
        var environment: [String: String] = [:]
        for key in Self.allowlistedEnvironmentKeys {
            if let value = inherited[key], !value.isEmpty {
                environment[key] = value
            }
        }
        var seenPaths = Set<String>()
        let pathEntries = [
            executableURL.deletingLastPathComponent().path,
            "/opt/homebrew/bin",
            "/usr/local/bin",
            "/usr/bin",
            "/bin",
            "/usr/sbin",
            "/sbin"
        ].filter { !$0.isEmpty && seenPaths.insert($0).inserted }
        environment["PATH"] = pathEntries.joined(separator: ":")
        return environment
    }

    /// 尋找系統中的 gcloud 執行檔路徑
    public func resolveGCloudURL(fileManager: FileManager = .default) -> URL? {
        if let custom = customGCloudPath, !custom.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            let customURL = URL(fileURLWithPath: (custom as NSString).expandingTildeInPath)
            if fileManager.isExecutableFile(atPath: customURL.path) {
                return customURL
            }
            return nil
        }

        let candidates = [
            "/opt/homebrew/bin/gcloud",
            "/usr/local/bin/gcloud",
            "/usr/bin/gcloud",
            (NSHomeDirectory() as NSString).appendingPathComponent("google-cloud-sdk/bin/gcloud"),
            (NSHomeDirectory() as NSString).appendingPathComponent(".google-cloud-sdk/bin/gcloud")
        ]

        for candidate in candidates {
            if fileManager.isExecutableFile(atPath: candidate) {
                return URL(fileURLWithPath: candidate)
            }
        }

        // 嘗試透過 which gcloud 搜尋
        if let pathEnv = ProcessInfo.processInfo.environment["PATH"] {
            for pathDir in pathEnv.split(separator: ":") {
                let checkURL = URL(fileURLWithPath: String(pathDir)).appendingPathComponent("gcloud")
                if fileManager.isExecutableFile(atPath: checkURL.path) {
                    return checkURL
                }
            }
        }

        return nil
    }

    /// 清除 Token 快取
    public func invalidateToken() {
        lock.withLock {
            cachedToken = nil
            tokenEpoch &+= 1
        }
    }

    /// 獲取 GCP OAuth2 Access Token (具快取與 Single-Flight 併發合併機制)
    public func getAccessToken(
        forceRefresh: Bool = false,
        timeout: TimeInterval = 30
    ) async throws -> String {
        let requestTime = ContinuousClock.now
        while true {
            try Task.checkCancellation()
            let currentNow = nowProvider()

            enum Decision {
                case cached(String)
                case join(Task<String, Error>)
                case waitPrevious(Task<String, Error>)
                case needLaunch
            }

            let initialDecision: Decision = lock.withLock {
                if !forceRefresh, let cached = cachedToken, cached.expiresAt > currentNow {
                    return .cached(cached.token)
                }
                if let inFlight = inFlightTokenRefresh {
                    if !forceRefresh && inFlight.epoch == tokenEpoch {
                        return .join(inFlight.task)
                    }
                    if forceRefresh && inFlight.startedAt >= requestTime && inFlight.epoch == tokenEpoch {
                        return .join(inFlight.task)
                    }
                    return .waitPrevious(inFlight.task)
                }
                return .needLaunch
            }

            switch initialDecision {
            case let .cached(token):
                return token
            case let .join(task):
                return try await Self.awaitWithCallerCancellation(task)
            case let .waitPrevious(task):
                do {
                    _ = try await Self.awaitWithCallerCancellation(task)
                } catch let error as GCloudAuthError where error == .cancelled {
                    throw error
                } catch {
                    // Prior refresh failed; retry fresh below.
                }
                continue
            case .needLaunch:
                break
            }

            guard let executableURL = resolveGCloudURL() else {
                throw GCloudAuthError.gcloudNotFound
            }
            let environment = gcloudEnvironment(executableURL: executableURL)

            let launchDecision: Decision = lock.withLock {
                if !forceRefresh, let cached = cachedToken, cached.expiresAt > nowProvider() {
                    return .cached(cached.token)
                }
                if let inFlight = inFlightTokenRefresh {
                    if !forceRefresh && inFlight.epoch == tokenEpoch {
                        return .join(inFlight.task)
                    }
                    if forceRefresh && inFlight.startedAt >= requestTime && inFlight.epoch == tokenEpoch {
                        return .join(inFlight.task)
                    }
                    return .waitPrevious(inFlight.task)
                }
                let id = UUID()
                let epoch = tokenEpoch
                let startedAt = ContinuousClock.now
                let task = Task.detached(priority: .userInitiated) { [self] in
                    defer {
                        self.lock.withLock {
                            if self.inFlightTokenRefresh?.id == id {
                                self.inFlightTokenRefresh = nil
                            }
                        }
                    }
                    return try await self.executeAccessTokenFetch(
                        executableURL: executableURL,
                        environment: environment,
                        timeout: timeout,
                        epoch: epoch
                    )
                }
                inFlightTokenRefresh = InFlightRequest(
                    id: id,
                    epoch: epoch,
                    startedAt: startedAt,
                    task: task
                )
                return .join(task)
            }

            switch launchDecision {
            case let .cached(token):
                return token
            case let .join(task):
                return try await Self.awaitWithCallerCancellation(task)
            case let .waitPrevious(task):
                do {
                    _ = try await Self.awaitWithCallerCancellation(task)
                } catch let error as GCloudAuthError where error == .cancelled {
                    throw error
                } catch {}
            case .needLaunch:
                continue
            }
        }
    }

    private func executeAccessTokenFetch(
        executableURL: URL,
        environment: [String: String],
        timeout: TimeInterval,
        epoch: UInt64
    ) async throws -> String {
        do {
            let result = try await runnerGate.withLock {
                try await self.runner.run(
                    executableURL: executableURL,
                    arguments: ["auth", "print-access-token"],
                    environment: environment,
                    timeout: timeout,
                    inactivityTimeout: 15
                )
            }

            let token = result.standardOutputText.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !token.isEmpty else {
                throw GCloudAuthError.tokenEmpty
            }

            let savedAt = nowProvider()
            lock.withLock {
                if tokenEpoch == epoch {
                    cachedToken = CachedToken(
                        token: token,
                        expiresAt: savedAt.addingTimeInterval(Self.cachedTokenTTL)
                    )
                }
            }

            return token
        } catch let error as ProcessRunnerError {
            if Task.isCancelled {
                throw GCloudAuthError.cancelled
            }
            switch error {
            case .cancelledBeforeLaunch:
                throw GCloudAuthError.cancelled
            case let .nonZeroExit(_, status, stderr):
                throw GCloudAuthError.commandFailed(status: status, message: stderr)
            default:
                throw GCloudAuthError.commandFailed(status: -1, message: error.localizedDescription)
            }
        } catch is CancellationError {
            throw GCloudAuthError.cancelled
        }
    }

    /// 獲取當前 gcloud active project ID（具 5 分鐘快取 TTL 與 Single-Flight 併發合併機制）
    public func getDefaultProjectID(
        forceRefresh: Bool = false,
        timeout: TimeInterval = 15
    ) async throws -> String {
        let requestTime = ContinuousClock.now
        while true {
            try Task.checkCancellation()
            let currentNow = nowProvider()

            enum Decision {
                case cached(String)
                case join(Task<String, Error>)
                case waitPrevious(Task<String, Error>)
                case needLaunch
            }

            let initialDecision: Decision = lock.withLock {
                if !forceRefresh, let cached = cachedProject, cached.expiresAt > currentNow {
                    return .cached(cached.projectID)
                }
                if let inFlight = inFlightProjectLookup {
                    if !forceRefresh && inFlight.epoch == projectEpoch {
                        return .join(inFlight.task)
                    }
                    if forceRefresh && inFlight.startedAt >= requestTime && inFlight.epoch == projectEpoch {
                        return .join(inFlight.task)
                    }
                    return .waitPrevious(inFlight.task)
                }
                return .needLaunch
            }

            switch initialDecision {
            case let .cached(project):
                return project
            case let .join(task):
                return try await Self.awaitWithCallerCancellation(task)
            case let .waitPrevious(task):
                do {
                    _ = try await Self.awaitWithCallerCancellation(task)
                } catch let error as GCloudAuthError where error == .cancelled {
                    throw error
                } catch {}
                continue
            case .needLaunch:
                break
            }

            guard let executableURL = resolveGCloudURL() else {
                throw GCloudAuthError.gcloudNotFound
            }
            let environment = gcloudEnvironment(executableURL: executableURL)

            let launchDecision: Decision = lock.withLock {
                if !forceRefresh, let cached = cachedProject, cached.expiresAt > nowProvider() {
                    return .cached(cached.projectID)
                }
                if let inFlight = inFlightProjectLookup {
                    if !forceRefresh && inFlight.epoch == projectEpoch {
                        return .join(inFlight.task)
                    }
                    if forceRefresh && inFlight.startedAt >= requestTime && inFlight.epoch == projectEpoch {
                        return .join(inFlight.task)
                    }
                    return .waitPrevious(inFlight.task)
                }
                let id = UUID()
                let epoch = projectEpoch
                let startedAt = ContinuousClock.now
                let task = Task.detached(priority: .userInitiated) { [self] in
                    defer {
                        self.lock.withLock {
                            if self.inFlightProjectLookup?.id == id {
                                self.inFlightProjectLookup = nil
                            }
                        }
                    }
                    return try await self.executeDefaultProjectFetch(
                        executableURL: executableURL,
                        environment: environment,
                        timeout: timeout,
                        epoch: epoch
                    )
                }
                inFlightProjectLookup = InFlightRequest(
                    id: id,
                    epoch: epoch,
                    startedAt: startedAt,
                    task: task
                )
                return .join(task)
            }

            switch launchDecision {
            case let .cached(project):
                return project
            case let .join(task):
                return try await Self.awaitWithCallerCancellation(task)
            case let .waitPrevious(task):
                do {
                    _ = try await Self.awaitWithCallerCancellation(task)
                } catch let error as GCloudAuthError where error == .cancelled {
                    throw error
                } catch {}
            case .needLaunch:
                continue
            }
        }
    }

    private func executeDefaultProjectFetch(
        executableURL: URL,
        environment: [String: String],
        timeout: TimeInterval,
        epoch: UInt64
    ) async throws -> String {
        do {
            let result = try await runnerGate.withLock {
                try await self.runner.run(
                    executableURL: executableURL,
                    arguments: ["config", "get-value", "project"],
                    environment: environment,
                    timeout: timeout,
                    inactivityTimeout: 10
                )
            }

            if result.terminationStatus != 0 {
                throw GCloudAuthError.commandFailed(
                    status: result.terminationStatus,
                    message: result.standardErrorText
                )
            }

            let project = result.standardOutputText.trimmingCharacters(in: .whitespacesAndNewlines)
            // gcloud 若未設定 project 會輸出 (unset)
            if project.isEmpty || project == "(unset)" {
                throw GCloudAuthError.projectNotFound
            }

            let savedAt = nowProvider()
            lock.withLock {
                if projectEpoch == epoch {
                    cachedProject = CachedProject(
                        projectID: project,
                        expiresAt: savedAt.addingTimeInterval(Self.cachedProjectTTL)
                    )
                }
            }

            return project
        } catch let error as ProcessRunnerError {
            if Task.isCancelled {
                throw GCloudAuthError.cancelled
            }
            switch error {
            case .cancelledBeforeLaunch:
                throw GCloudAuthError.cancelled
            case let .nonZeroExit(_, status, stderr):
                throw GCloudAuthError.commandFailed(status: status, message: stderr)
            default:
                throw GCloudAuthError.commandFailed(status: -1, message: error.localizedDescription)
            }
        } catch is CancellationError {
            throw GCloudAuthError.cancelled
        }
    }

    private final class ResumeOnce<T: Sendable>: @unchecked Sendable {
        private let lock = NSLock()
        private var continuation: CheckedContinuation<T, Error>?
        private var pendingResult: Result<T, Error>?

        func install(_ continuation: CheckedContinuation<T, Error>) {
            let toResume: Result<T, Error>? = lock.withLock {
                if let pending = pendingResult {
                    pendingResult = nil
                    return pending
                }
                self.continuation = continuation
                return nil
            }
            if let toResume {
                continuation.resume(with: toResume)
            }
        }

        func finish(_ result: Result<T, Error>) {
            let cont: CheckedContinuation<T, Error>? = lock.withLock {
                guard let c = continuation else {
                    if pendingResult == nil {
                        pendingResult = result
                    }
                    return nil
                }
                continuation = nil
                return c
            }
            cont?.resume(with: result)
        }
    }

    private static func awaitWithCallerCancellation<T: Sendable>(
        _ sharedTask: Task<T, Error>
    ) async throws -> T {
        if Task.isCancelled {
            throw GCloudAuthError.cancelled
        }
        let box = ResumeOnce<T>()
        let observer = Task {
            let result = await sharedTask.result
            box.finish(result)
        }
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                if Task.isCancelled {
                    observer.cancel()
                    continuation.resume(throwing: GCloudAuthError.cancelled)
                    return
                }
                box.install(continuation)
            }
        } onCancel: {
            observer.cancel()
            box.finish(.failure(GCloudAuthError.cancelled))
        }
    }

    /// 清除 Token 與 Project 快取
    public func clearCache() {
        lock.withLock {
            cachedToken = nil
            cachedProject = nil
            tokenEpoch &+= 1
            projectEpoch &+= 1
        }
    }
}
