import Foundation
import RecordToTextCore

enum ModelDownloadPhase: Equatable {
    case idle
    case importingLocal
    case downloading
    case succeeded(String)
    case failed(String)

    var isBusy: Bool {
        switch self {
        case .importingLocal, .downloading:
            return true
        case .idle, .succeeded, .failed:
            return false
        }
    }
}

@MainActor
final class LocalModelController: ObservableObject {
    static let modelDownloadHardTimeout: TimeInterval = 7_200
    static let modelDownloadInactivityTimeout: TimeInterval = 300

    @Published private(set) var environmentReport: EnvironmentReport?
    @Published private(set) var isSelectedModelCached = false
    @Published private(set) var isSelectedModelInDefaultHFCache = false
    @Published private(set) var isModelCacheStatusRefreshing = false
    @Published private(set) var modelDownloadPhase: ModelDownloadPhase = .idle {
        didSet { host?.refreshQueueSleep() }
    }
    @Published private(set) var modelDownloadProgressLine: String = ""

    weak var host: AppViewModel?

    private let paths: ApplicationPaths
    private let fileManager: FileManager
    private let modelDownloadRunner: ProcessRunner
    private let includeSystemAudioTools: Bool
    private let engineFactory: ((ResolvedRuntime) -> TranscriptionEngine)?
    private let idleEngineReleaseDelay: Duration

    private var modelDownloadTask: Task<Void, Never>?
    private var modelCacheStatusTask: Task<Void, Never>?
    private var modelCacheRefreshGeneration = 0
    private var reusableEngine: TranscriptionEngine?
    private var reusableEngineRuntime: ResolvedRuntime?
    private var idleEngineReleaseTask: Task<Void, Never>?

    init(
        paths: ApplicationPaths,
        fileManager: FileManager,
        modelDownloadRunner: ProcessRunner,
        includeSystemAudioTools: Bool,
        engineFactory: ((ResolvedRuntime) -> TranscriptionEngine)?,
        idleEngineReleaseDelay: Duration
    ) {
        self.paths = paths
        self.fileManager = fileManager
        self.modelDownloadRunner = modelDownloadRunner
        self.includeSystemAudioTools = includeSystemAudioTools
        self.engineFactory = engineFactory
        self.idleEngineReleaseDelay = idleEngineReleaseDelay
    }

    deinit {
        modelDownloadTask?.cancel()
        modelCacheStatusTask?.cancel()
        modelDownloadRunner.cancelCurrent()
        reusableEngine?.cancelCurrentJob()
        idleEngineReleaseTask?.cancel()
    }

    var modelDownloadButtonTitle: String {
        if modelDownloadPhase.isBusy {
            return modelDownloadPhase == .importingLocal ? "匯入中…" : "下載中…"
        }
        if isSelectedModelCached {
            return "已下載"
        }
        if isSelectedModelInDefaultHFCache {
            return "匯入本機模型"
        }
        return "下載模型"
    }

    var canDownloadSelectedModel: Bool {
        !modelDownloadPhase.isBusy && !isSelectedModelCached
    }

    private var selectedModelRevision: String? {
        guard let host else { return nil }
        return ASRModelDescriptor.revision(forModelID: host.settings.selectedModelID)
    }

    func clearCompletedDownloadStatus() {
        switch modelDownloadPhase {
        case .succeeded, .failed:
            modelDownloadPhase = .idle
            modelDownloadProgressLine = ""
        case .idle, .importingLocal, .downloading:
            break
        }
    }

    func refreshSelectedModelCacheStatus() {
        guard let host else { return }
        let modelID = host.settings.selectedModelID
        let revision = selectedModelRevision
        let modelsDirectory = paths.models
        modelCacheStatusTask?.cancel()
        modelCacheRefreshGeneration += 1
        let generation = modelCacheRefreshGeneration
        isModelCacheStatusRefreshing = true
        modelCacheStatusTask = Task { [weak self] in
            let status = await Task.detached(priority: .utility) {
                StartupInventory.modelCache(
                    modelID: modelID,
                    revision: revision,
                    modelsDirectory: modelsDirectory,
                    fileManager: FileManager()
                )
            }.value
            guard let self,
                  !Task.isCancelled,
                  generation == self.modelCacheRefreshGeneration
            else {
                return
            }
            self.isSelectedModelCached = status.isAppManagedModelAvailable
            self.isSelectedModelInDefaultHFCache = status.isDefaultCacheModelAvailable
            self.isModelCacheStatusRefreshing = false
        }
    }

    func downloadSelectedModel() {
        guard let host, canDownloadSelectedModel else { return }
        guard !modelDownloadRunner.isRunning else {
            host.alert = UserFacingAlert(
                title: "模型下載忙碌中",
                message: "已有模型下載程序在執行。"
            )
            return
        }

        let modelID = host.settings.selectedModelID
        let revision = selectedModelRevision
        modelDownloadTask?.cancel()
        modelDownloadTask = Task { [weak self] in
            await self?.performModelDownload(modelID: modelID, revision: revision)
        }
    }

    func cancelModelDownload() {
        modelDownloadRunner.cancelCurrent()
        modelDownloadTask?.cancel()
        modelDownloadPhase = .idle
        modelDownloadProgressLine = "已取消下載。"
        refreshSelectedModelCacheStatus()
    }

    func refreshEnvironment() {
        guard let host else { return }
        environmentReport = RuntimeEnvironment.inspect(
            runtimeCandidate(),
            backendType: host.settings.backendType,
            customGCloudPath: host.settings.customGCloudPath
        )
        if environmentReport?.isReady == true {
            host.queueScheduler.clearEnvironmentPauseAndSchedule()
        }
    }

    func refreshEnvironment(for snapshot: JobSnapshot) {
        let resolved = runtimeSettings(for: snapshot)
        let candidate = RuntimeEnvironment.candidate(
            paths: paths,
            settings: resolved,
            bundledHelperURL: bundledHelperURL,
            bundledFFmpegURL: bundledFFmpegURL,
            bundledFFprobeURL: bundledFFprobeURL,
            fileManager: fileManager
        )
        environmentReport = RuntimeEnvironment.inspect(
            candidate,
            backendType: snapshot.backendType,
            customGCloudPath: resolved.customGCloudPath
        )
    }

    func runtimeCandidate() -> ResolvedRuntime {
        let currentSettings = host?.settings ?? AppSettings.defaultValue(fileManager: fileManager)
        return RuntimeEnvironment.candidate(
            paths: paths,
            settings: currentSettings,
            bundledHelperURL: bundledHelperURL,
            bundledFFmpegURL: bundledFFmpegURL,
            bundledFFprobeURL: bundledFFprobeURL,
            includeSystemAudioTools: includeSystemAudioTools,
            fileManager: fileManager
        )
    }

    func runtimeSettings(for snapshot: JobSnapshot) -> AppSettings {
        let currentSettings = host?.settings ?? AppSettings.defaultValue(fileManager: fileManager)
        return currentSettings.applyingRuntimeConfiguration(from: snapshot)
    }

    func resolveRuntime(for snapshot: JobSnapshot) throws -> ResolvedRuntime {
        try RuntimeEnvironment.resolve(
            paths: paths,
            settings: runtimeSettings(for: snapshot),
            bundledHelperURL: bundledHelperURL,
            bundledFFmpegURL: bundledFFmpegURL,
            bundledFFprobeURL: bundledFFprobeURL
        )
    }

    func acquireEngine(for snapshot: JobSnapshot) throws -> TranscriptionEngine {
        let runtime = try resolveRuntime(for: snapshot)
        if let reusableEngine, reusableEngineRuntime == runtime {
            return reusableEngine
        }
        let engine = engineFactory?(runtime) ?? TranscriptionEngine(runtime: runtime, paths: paths)
        reusableEngine = engine
        reusableEngineRuntime = runtime
        return engine
    }

    func cancelIdleEngineRelease() {
        idleEngineReleaseTask?.cancel()
        idleEngineReleaseTask = nil
    }

    func releaseIdleResourcesIfInactive() {
        guard host?.queueScheduler.activeJobID == nil else { return }
        cancelIdleEngineRelease()
        reusableEngine?.releaseIdleResources()
    }

    func scheduleIdleEngineRelease() {
        idleEngineReleaseTask?.cancel()
        let delay = idleEngineReleaseDelay
        idleEngineReleaseTask = Task { [weak self] in
            try? await Task.sleep(for: delay)
            guard let self, let host = self.host, !Task.isCancelled,
                  !host.isTerminating, !host.queueScheduler.hasActiveJob, !host.hasQueuedJobs
            else { return }
            self.reusableEngine?.releaseIdleResources()
            self.idleEngineReleaseTask = nil
        }
    }

    func resolveAudioTool(_ component: RuntimeComponent, settings: AppSettings) throws -> URL {
        try RuntimeEnvironment.resolveComponent(
            component,
            paths: paths,
            settings: settings,
            bundledHelperURL: bundledHelperURL,
            bundledFFmpegURL: bundledFFmpegURL,
            bundledFFprobeURL: bundledFFprobeURL,
            includeSystemAudioTools: includeSystemAudioTools,
            fileManager: fileManager
        )
    }

    func modelDownloadEnvironment(
        modelsDirectory: URL,
        inheritedEnvironment: [String: String] = ProcessInfo.processInfo.environment,
        fileManager: FileManager? = nil,
        pythonURL: URL? = nil
    ) -> [String: String] {
        ModelCache.modelDownloadEnvironment(
            modelsDirectory: modelsDirectory,
            pythonURL: pythonURL ?? runtimeCandidate().python,
            inheritedEnvironment: inheritedEnvironment,
            fileManager: fileManager ?? self.fileManager
        )
    }

    private func performModelDownload(modelID: String, revision: String?) async {
        modelDownloadProgressLine = ""
        let precheck = await precheckModelCache(modelID: modelID, revision: revision)
        guard !Task.isCancelled else {
            modelDownloadPhase = .idle
            modelDownloadProgressLine = "已取消下載。"
            return
        }

        let inDefaultCache: Bool
        switch precheck {
        case let .failure(error):
            modelDownloadPhase = .failed("無法建立模型資料夾：\(error.localizedDescription)")
            return
        case let .success(status):
            if status.alreadyCached {
                if host?.settings.selectedModelID == modelID { isSelectedModelCached = true }
                modelDownloadPhase = .succeeded("App 模型目錄已有此模型。")
                modelDownloadProgressLine = ""
                refreshSelectedModelCacheStatus()
                return
            }
            inDefaultCache = status.inDefaultCache
        }

        if inDefaultCache, await importFromDefaultHFCache(modelID: modelID, revision: revision) {
            return
        }
        guard !Task.isCancelled else {
            modelDownloadPhase = .idle
            modelDownloadProgressLine = "已取消下載。"
            refreshSelectedModelCacheStatus()
            return
        }

        await runPythonModelDownload(modelID: modelID, revision: revision)
    }

    private func precheckModelCache(
        modelID: String,
        revision: String?
    ) async -> Result<(alreadyCached: Bool, inDefaultCache: Bool), Error> {
        let appPaths = paths
        let modelsDirectory = paths.models
        return await Task.detached(priority: .utility) {
            let fm = FileManager()
            do {
                try appPaths.createDirectories(fileManager: fm)
                let alreadyCached = ModelCache.isDownloaded(
                    modelID: modelID,
                    revision: revision,
                    modelsDirectory: modelsDirectory,
                    fileManager: fm
                )
                if alreadyCached { return .success((true, false)) }
                let inDefaultCache = ModelCache.isDownloadedInDefaultCache(
                    modelID: modelID,
                    revision: revision,
                    fileManager: fm
                )
                return .success((false, inDefaultCache))
            } catch {
                return .failure(error)
            }
        }.value
    }

    private func importFromDefaultHFCache(modelID: String, revision: String?) async -> Bool {
        let modelsDirectory = paths.models
        modelDownloadPhase = .importingLocal
        modelDownloadProgressLine = "正在從 ~/.cache/huggingface 匯入…"
        let importOutcome: Result<Bool, Error> = await Task.detached(priority: .utility) {
            let fm = FileManager()
            do {
                try ModelCache.copyModelFromDefaultHFCache(
                    modelID: modelID,
                    revision: revision,
                    modelsDirectory: modelsDirectory,
                    fileManager: fm
                )
                let imported = ModelCache.isDownloaded(
                    modelID: modelID,
                    revision: revision,
                    modelsDirectory: modelsDirectory,
                    fileManager: fm
                )
                return .success(imported)
            } catch {
                return .failure(error)
            }
        }.value

        guard !Task.isCancelled else { return false }

        switch importOutcome {
        case let .success(imported) where imported:
            if host?.settings.selectedModelID == modelID { isSelectedModelCached = true }
            modelDownloadPhase = .succeeded("已從本機 Hugging Face cache 匯入。")
            modelDownloadProgressLine = ""
            refreshSelectedModelCacheStatus()
            return true
        case .success:
            modelDownloadProgressLine = "本機快取未含完整模型 snapshot，改從網路下載…"
            return false
        case let .failure(error):
            modelDownloadProgressLine = "本機匯入失敗，改從網路下載：\(error.localizedDescription)"
            return false
        }
    }

    private func resolveDownloadPythonURL(settings: AppSettings) -> URL? {
        do {
            return try resolveAudioTool(.python, settings: settings)
        } catch let error as RuntimeEnvironmentError {
            if case .missingComponents = error {
                let candidatePython = runtimeCandidate().python
                modelDownloadPhase = .failed(
                    "找不到 Python（\(candidatePython.path)）。請開啟 Developer Mode 並準備 mlx-audio-env。"
                )
            } else {
                modelDownloadPhase = .failed(error.localizedDescription)
            }
            return nil
        } catch {
            modelDownloadPhase = .failed(error.localizedDescription)
            return nil
        }
    }

    private func verifyDownloadedSnapshot(modelID: String, revision: String?, modelsDirectory: URL) async {
        let isDownloadedNow = await Task.detached(priority: .utility) {
            ModelCache.isDownloaded(
                modelID: modelID,
                revision: revision,
                modelsDirectory: modelsDirectory,
                fileManager: FileManager()
            )
        }.value
        if isDownloadedNow {
            if host?.settings.selectedModelID == modelID { isSelectedModelCached = true }
            modelDownloadPhase = .succeeded("模型已下載到 App 模型目錄。")
        } else {
            modelDownloadPhase = .failed("下載程序結束，但 App 模型目錄仍找不到完整 snapshot。請再試一次。")
        }
    }

    private func runPythonModelDownload(modelID: String, revision: String?) async {
        guard let host else { return }
        let modelsDirectory = paths.models
        modelDownloadPhase = .downloading
        if modelDownloadProgressLine.isEmpty {
            modelDownloadProgressLine = "正在下載 \(modelID)…"
        }
        guard let pythonURL = resolveDownloadPythonURL(settings: host.settings) else { return }

        let script = """
        import sys
        from huggingface_hub import snapshot_download

        repo_id = sys.argv[1]
        revision = sys.argv[2] if len(sys.argv) > 2 and sys.argv[2] else None
        kwargs = {"repo_id": repo_id}
        if revision:
            kwargs["revision"] = revision
        path = snapshot_download(**kwargs)
        print(path)
        """
        let environment = modelDownloadEnvironment(modelsDirectory: modelsDirectory, pythonURL: pythonURL)
        let arguments = ["-u", "-c", script, modelID, revision ?? ""]

        do {
            _ = try await modelDownloadRunner.run(
                executableURL: pythonURL,
                arguments: arguments,
                environment: environment,
                requireSuccess: true,
                timeout: Self.modelDownloadHardTimeout,
                inactivityTimeout: Self.modelDownloadInactivityTimeout,
                stdoutLineHandler: { [weak self] line in
                    Task { @MainActor in self?.modelDownloadProgressLine = line }
                },
                stderrLineHandler: { [weak self] line in
                    Task { @MainActor in
                        let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
                        guard !trimmed.isEmpty else { return }
                        self?.modelDownloadProgressLine = trimmed
                    }
                }
            )
            await verifyDownloadedSnapshot(modelID: modelID, revision: revision, modelsDirectory: modelsDirectory)
        } catch is CancellationError {
            modelDownloadPhase = .idle
            modelDownloadProgressLine = "已取消下載。"
        } catch {
            if Task.isCancelled {
                modelDownloadPhase = .idle
                modelDownloadProgressLine = "已取消下載。"
            } else {
                modelDownloadPhase = .failed(error.localizedDescription)
            }
        }
        refreshSelectedModelCacheStatus()
    }

    private var bundledFFmpegURL: URL? { bundledAuxiliaryExecutable(named: "ffmpeg") }
    private var bundledFFprobeURL: URL? { bundledAuxiliaryExecutable(named: "ffprobe") }

    private func bundledAuxiliaryExecutable(named name: String) -> URL? {
        let candidates: [URL] = [
            Bundle.main.url(forAuxiliaryExecutable: name),
            Bundle.main.bundleURL.appendingPathComponent("Contents/Helpers/\(name)", isDirectory: false),
            URL(fileURLWithPath: CommandLine.arguments[0])
                .deletingLastPathComponent()
                .appendingPathComponent("Helpers/\(name)")
        ].compactMap { $0 }
        return candidates.first(where: { fileManager.isExecutableFile(atPath: $0.path) })
    }

    private var bundledHelperURL: URL? {
        let helperName = CPUArchitecture.current == .x86_64
            ? "qwen_asr_transformers_runner"
            : "qwen_asr_mlx_runner"
        let resourceBundleName = "record-to-text_RecordToTextApp"
        let candidates = [
            Bundle.main.resourceURL?.appendingPathComponent("\(resourceBundleName).bundle"),
            Bundle.main.bundleURL.appendingPathComponent("\(resourceBundleName).bundle"),
            URL(fileURLWithPath: CommandLine.arguments[0])
                .deletingLastPathComponent()
                .appendingPathComponent("\(resourceBundleName).bundle")
        ].compactMap { $0 }

        for candidate in candidates {
            if let bundle = Bundle(url: candidate),
               let helper = bundle.url(forResource: helperName, withExtension: "py")
            {
                return helper
            }
        }
        return nil
    }
}
