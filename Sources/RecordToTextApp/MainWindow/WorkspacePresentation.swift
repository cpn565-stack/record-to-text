import AppKit
import Foundation
import RecordToTextCore
import UniformTypeIdentifiers
import UserNotifications

/// A read-only projection of the existing scheduler. It never starts or persists work.
struct WorkspacePresentation: Equatable {
    enum PrimaryAction: Equatable {
        case none, resolveAttention, start, openCompleted, importAudio
    }

    let hasActiveJob: Bool
    let hasQueuedJobs: Bool
    let hasPausedJob: Bool
    let isWaitingForStartup: Bool
    let isSplitting: Bool
    let isSavingContinuation: Bool
    let isCancelling: Bool

    var canStart: Bool {
        hasQueuedJobs && !hasActiveJob && !isWaitingForStartup
            && !isSplitting && !isSavingContinuation
    }

    var allowsProminentStart: Bool { canStart && !hasPausedJob }

    var allowsProminentCompletedOutput: Bool {
        !hasActiveJob && !hasQueuedJobs && !hasPausedJob
            && !isWaitingForStartup && !isSplitting && !isSavingContinuation
    }

    func primaryAction(hasAvailableCompletedOutput: Bool) -> PrimaryAction {
        if hasActiveJob || isWaitingForStartup || isSplitting || isSavingContinuation {
            return .none
        }
        if hasPausedJob { return .resolveAttention }
        if hasQueuedJobs { return .start }
        return hasAvailableCompletedOutput ? .openCompleted : .importAudio
    }
}

/// Only execution choices participate. Prompt, glossary, paths and credentials are
/// intentionally absent; changing the toolbar must not recapture intake content.
struct QueuedEngineConfiguration: Equatable {
    let backend: ASRBackendType
    let modelID: String
    let revision: String?
    let openAI: OpenAIOptions?
    let thinking: GeminiThinkingLevel?
    let project: String?
    let location: String?
    let bucket: String?
    let fallback: CloudFallbackPolicy?
    let fallbackModelID: String?
    let fallbackThinking: GeminiThinkingLevel?
    let fastFailover: Bool
    let includeSummary: Bool
    let silenceAwareSegmentation: Bool

    init(_ snapshot: JobSnapshot) {
        backend = snapshot.backendType
        modelID = snapshot.requestedModelID
        openAI = backend == .openAI ? snapshot.openAI : nil
        revision = backend == .localQwen ? snapshot.modelRevision : nil
        thinking = backend.google ? snapshot.effectiveThinkingLevel(forModelID: modelID) : nil
        project = backend == .vertexAI ? snapshot.vertexAIProjectID : nil
        location = backend == .vertexAI ? snapshot.vertexAILocation : nil
        bucket = backend == .vertexAI ? snapshot.vertexAIGCSBucket : nil
        fallback = backend == .localQwen ? nil : snapshot.cloudFallbackPolicy
        fastFailover = backend == .vertexAI && snapshot.vertexFastRateLimitFailover
        // Vertex -> AI Studio uses the SAME primary model. Its subsequent
        // Vertex backup is selected by the engine's existing route policy,
        // independently of the legacy 3.x model fallback flag.
        let backup = fastFailover ? TranscriptionEngine.backupVertexModelID(for: modelID) : nil
        fallbackModelID = backup
        fallbackThinking = backup.map { snapshot.effectiveThinkingLevel(forModelID: $0) }
        includeSummary = backend == .vertexAI && snapshot.vertexAIIncludeSummary
        silenceAwareSegmentation = backend == .localQwen
            ? snapshot.localSilenceAwareSegmentation : snapshot.silenceAwareCloudSegmentation
    }
}

extension TranscriptionJob {
    func followsQueuedEngine(activeJobID: UUID?) -> Bool {
        keepQueuedEngine != true && canUpdateQueuedEngine(activeJobID: activeJobID)
    }

    func matchesCurrentEngine(_ settings: AppSettings) -> Bool {
        QueuedEngineConfiguration(snapshot) == QueuedEngineConfiguration(snapshot.withEngineSettings(settings))
    }

    func queuedEngineStatus(activeJobID: UUID?, settings: AppSettings) -> String {
        guard followsQueuedEngine(activeJobID: activeJobID) else {
            return continuationParentJobID != nil || resumeFromRecoveryDirectory != nil
                ? "續跑，保留原設定" : "保留原設定"
        }
        return matchesCurrentEngine(settings) ? "使用目前選擇" : "與目前選擇不同，套用至待轉時會更新"
    }
}

struct QueueSettingsSummary: Equatable {
    enum Configuration: Equatable {
        case currentSelection, differsFromSelection, preserved, partiallyPreserved, different
    }

    let count: Int
    let preservedCount: Int
    let configuration: Configuration

    init(jobs: [TranscriptionJob], activeJobID: UUID?, settings: AppSettings) {
        let queued = jobs.filter { $0.stage == .queued }
        count = queued.count
        preservedCount = queued.filter { !$0.followsQueuedEngine(activeJobID: activeJobID) }.count
        let configurations = queued.map { QueuedEngineConfiguration($0.snapshot) }
        let isHomogeneous = configurations.first.map { first in configurations.allSatisfy { $0 == first } } ?? true
        let usesCurrentSelection = queued.allSatisfy {
            $0.matchesCurrentEngine(settings)
        }
        if !isHomogeneous {
            configuration = .different
        } else if count > 0 && preservedCount == count {
            configuration = .preserved
        } else if preservedCount > 0 {
            configuration = .partiallyPreserved
        } else {
            configuration = usesCurrentSelection ? .currentSelection : .differsFromSelection
        }
    }

    var text: String {
        let detail: String
        switch configuration {
        case .currentSelection: detail = "使用目前選擇"
        case .differsFromSelection: detail = "與目前選擇不同，套用至待轉時會更新"
        case .preserved: detail = "保留原工作設定"
        case .partiallyPreserved: detail = "其中 \(preservedCount) 筆保留原設定"
        case .different: detail = "使用不同工作設定"
        }
        return "等待 \(count) 筆 · \(detail)"
    }

    var help: String {
        "工具列變更會套用至一般等待工作。執行中、檢查點與續跑工作保留原設定；每筆錄音的詞庫、背景與輸出位置保留加入時內容。"
    }
}

/// The confirmation and deletion paths share the same record sets. No path is
/// inferred from a section title, and duplicate live/archive IDs count once.
struct JobCleanupTargets {
    let liveIDs: Set<UUID>
    let recentIDs: Set<UUID>
    let pausedIDs: Set<UUID>

    var recordCount: Int { liveIDs.union(recentIDs).count }
}

struct JobCleanupPreview: Equatable {
    enum Kind: Equatable { case unsuccessfulAndResidualFiles, finishedRecords }

    let kind: Kind
    let recordCount: Int
    let pausedCount: Int
    let recoveryDirectoryCount: Int
    var retainedHistoryCopyCount = 0

    var message: String {
        switch kind {
        case .unsuccessfulAndResidualFiles:
            let paused = pausedCount > 0
                ? "其中 \(pausedCount) 筆是「需處理」的暫停工作，移除紀錄與復原資料後將無法從原工作續跑。" : ""
            return "將移除 \(recordCount) 筆工作紀錄（未成功工作及其未啟動的續跑占位紀錄），並清除目前掃描到的 \(recoveryDirectoryCount) 個未受保護暫存／Temp-Recovery 目錄。\(paused)\n\n執行時會重新確認保護範圍；正在使用的復原資料不會刪除。所有完成紀錄（含缺口）、正式 TXT 及來源錄音均保留。"
        case .finishedRecords:
            let paused = pausedCount > 0
                ? "其中 \(pausedCount) 筆是「需處理」的暫停工作，移除後會失去原列的續跑入口；復原資料仍保留，可由復原掃描檢視。" : ""
            let copies = retainedHistoryCopyCount > 0
                ? "另有 \(retainedHistoryCopyCount) 筆受保護的原工作與最近紀錄會保留，續跑入口仍可使用。" : ""
            return "將移除 \(recordCount) 筆已結束與最近紀錄。\(paused)\(copies)\n\n來源錄音、輸出文字檔與復原資料目錄均保留。執行中、等待中的工作及受保護的續跑來源工作仍保留。"
        }
    }

    static func finished(
        jobs: [TranscriptionJob],
        recentJobs: [RecentJobSummary],
        targets: RecoveryProtectionPolicy.CleanupTargetSets
    ) -> JobCleanupPreview {
        let retainedLiveIDs = Set(jobs.map(\.id)).subtracting(targets.liveIDs)
        let retainedCopies = Set(recentJobs.map(\.id))
            .intersection(retainedLiveIDs)
            .subtracting(targets.recentIDs).count
        return JobCleanupPreview(
            kind: .finishedRecords,
            recordCount: targets.recordCount,
            pausedCount: targets.pausedIDs.count,
            recoveryDirectoryCount: 0,
            retainedHistoryCopyCount: retainedCopies
        )
    }

    static func unsuccessful(
        targets: RecoveryProtectionPolicy.CleanupTargetSets,
        cleanableRecoveryCount: Int
    ) -> JobCleanupPreview {
        JobCleanupPreview(
            kind: .unsuccessfulAndResidualFiles,
            recordCount: targets.recordCount,
            pausedCount: targets.pausedIDs.count,
            recoveryDirectoryCount: cleanableRecoveryCount
        )
    }

    static func unsuccessfulSelection(
        pausedIDs: Set<UUID>,
        selectedIDs: Set<UUID>,
        selectedDirectoryCount: Int
    ) -> JobCleanupPreview {
        JobCleanupPreview(
            kind: .unsuccessfulAndResidualFiles,
            recordCount: selectedIDs.count,
            pausedCount: pausedIDs.intersection(selectedIDs).count,
            recoveryDirectoryCount: selectedDirectoryCount
        )
    }

    @MainActor
    static func confirmFreshTransfer(job: TranscriptionJob, currentSettings: AppSettings) -> Bool {
        let dialog = NSAlert()
        dialog.messageText = "從頭轉錄並產生新檔？"
        dialog.informativeText = "\(job.displayName)\n\(job.snapshot.engineDisplayName) → \(JobModelDisplayHelper.currentEngineSummary(currentSettings))\n不沿用舊片段。雲端會收到音訊、詞彙與背景，可能再次計費。"
        dialog.addButton(withTitle: "取消")
        dialog.addButton(withTitle: "另建工作")
        return dialog.runModal() == .alertSecondButtonReturn
    }
}

enum ReaderLeaveDecision {
    case exportOrSave
    case discard
    case stay
}

@MainActor
enum AppKitFileDialogs {
    static func chooseDirectory(title: String, initialPath: String?) -> URL? {
        let panel = NSOpenPanel()
        panel.title = title
        panel.prompt = "選擇"
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = true
        panel.allowsMultipleSelection = false
        if let initialPath, !initialPath.isEmpty {
            panel.directoryURL = URL(fileURLWithPath: initialPath, isDirectory: true)
        }
        return panel.runModal() == .OK ? panel.url : nil
    }

    static func chooseAudioFiles(initialDirectory: String?) -> [URL]? {
        let panel = NSOpenPanel()
        panel.title = "選擇會議錄音"
        panel.prompt = "加入佇列"
        panel.canChooseDirectories = false
        panel.canChooseFiles = true
        panel.allowsMultipleSelection = true
        panel.resolvesAliases = true
        panel.allowedContentTypes = AudioProbeService.supportedExtensions.compactMap { UTType(filenameExtension: $0) }
        if let initialDirectory {
            panel.directoryURL = URL(fileURLWithPath: initialDirectory, isDirectory: true)
        }
        return panel.runModal() == .OK ? panel.urls : nil
    }

    static func chooseTranscriptFilesToMerge(initialDirectory: String?) -> [URL]? {
        let panel = NSOpenPanel()
        panel.title = "選擇要合併的文字稿"
        panel.prompt = "合併文字稿"
        panel.canChooseDirectories = false
        panel.canChooseFiles = true
        panel.allowsMultipleSelection = true
        panel.resolvesAliases = true
        panel.allowedContentTypes = [.plainText]
        if let initialDirectory {
            panel.directoryURL = URL(fileURLWithPath: initialDirectory, isDirectory: true)
        }
        return panel.runModal() == .OK ? panel.urls : nil
    }

    static func chooseGlossaryImportFile() -> URL? {
        let panel = NSOpenPanel()
        panel.title = "匯入詞彙檔案（TXT 或 JSON）"
        panel.prompt = "匯入詞彙"
        panel.canChooseDirectories = false
        panel.canChooseFiles = true
        panel.allowsMultipleSelection = false
        panel.allowedContentTypes = [.plainText, .json]
        return panel.runModal() == .OK ? panel.url : nil
    }

    static func chooseGlossaryExportFile(defaultFileName: String) -> URL? {
        let panel = NSSavePanel()
        panel.title = "匯出詞彙清單"
        panel.prompt = "匯出"
        panel.nameFieldStringValue = "\(defaultFileName).txt"
        panel.allowedContentTypes = [.plainText]
        return panel.runModal() == .OK ? panel.url : nil
    }

    static func confirmRouteSwitch(
        nextSettings: AppSettings,
        affectedJobs: [TranscriptionJob],
        duplicateNames: [String]
    ) -> AppViewModel.RouteChoice {
        let count = affectedJobs.count + duplicateNames.count
        let dialog = NSAlert()
        dialog.messageText = "切換至 " + JobModelDisplayHelper.currentEngineSummary(nextSettings)
        let rows = affectedJobs.map { $0.displayName + " · " + $0.snapshot.backendType.recipient }
        let pending = duplicateNames.map { $0 + " · 待確認的重複項目" }
        dialog.informativeText = (rows + pending).joined(separator: "\n")
            + "\n\n只影響上述 \(count) 筆，排除執行中、續跑及保留設定的工作。雲端會傳送音訊、詞庫與背景，可能產生費用。"
        dialog.addButton(withTitle: "僅供新錄音")
        dialog.addButton(withTitle: "一併套用到這 \(count) 筆")
        dialog.addButton(withTitle: "取消")
        let result = dialog.runModal()
        if result == .alertFirstButtonReturn { return .future }
        if result == .alertSecondButtonReturn { return .apply }
        return .cancel
    }

    static func confirmLeaveReaderNames() -> ReaderLeaveDecision {
        let alert = NSAlert()
        alert.messageText = "講者標記尚未另存"
        alert.informativeText = "離開後會清除這次標記，原稿保持不變。"
        alert.addButton(withTitle: "另存閱讀版")
        alert.addButton(withTitle: "放棄這次標記")
        alert.addButton(withTitle: "繼續核對")
        switch alert.runModal() {
        case .alertFirstButtonReturn: return .exportOrSave
        case .alertSecondButtonReturn: return .discard
        default: return .stay
        }
    }

    static func confirmLeaveReaderDirty() -> ReaderLeaveDecision {
        let alert = NSAlert()
        alert.messageText = "校訂尚未另存"
        alert.addButton(withTitle: "另存副本")
        alert.addButton(withTitle: "放棄修改")
        alert.addButton(withTitle: "繼續編輯")
        switch alert.runModal() {
        case .alertFirstButtonReturn: return .exportOrSave
        case .alertSecondButtonReturn: return .discard
        default: return .stay
        }
    }
}

@MainActor
enum WorkspaceDesktopActions {
    static func revealDirectory(_ url: URL, fileManager: FileManager) {
        try? fileManager.createDirectory(at: url, withIntermediateDirectories: true)
        NSWorkspace.shared.activateFileViewerSelecting([url])
    }

    static func postCompletionNotification(for job: TranscriptionJob) {
        let content = UNMutableNotificationContent()
        content.title = "轉錄\(job.resolvedOutputCompleteness.completionLabel)"
        content.body = job.resolvedOutputCompleteness == .hasGaps
            ? "\(job.displayName) 已產生文字檔，但含缺口，請查看工作紀錄。"
            : "\(job.displayName) 已產生台灣繁體文字檔。"
        content.sound = .default
        UNUserNotificationCenter.current().add(
            UNNotificationRequest(identifier: job.id.uuidString, content: content, trigger: nil)
        )
    }

    static func requestNotificationAuthorization(onDenied: @escaping @MainActor (String) -> Void) {
        UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound]) { granted, error in
            guard !granted || error != nil else { return }
            let message = error?.localizedDescription
                ?? "可稍後到「系統設定・通知」允許 record-to-text 顯示完成通知。"
            Task { @MainActor in onDenied(message) }
        }
    }

    static func openTranscript(
        at path: String?,
        isTerminating: @escaping @MainActor () -> Bool,
        onAlert: @escaping @MainActor (String, String) -> Void
    ) {
        guard let path else { return }
        Task { @MainActor in
            let exists = await Task.detached(priority: .userInitiated) {
                HistoryOutputResolver.isRegularFile(path)
            }.value
            guard !isTerminating() else { return }
            guard exists else {
                onAlert("文字檔已移除或搬移", "找不到這筆工作的輸出文字檔。來源錄音與工作紀錄的狀態不受影響。")
                return
            }
            if !NSWorkspace.shared.open(URL(fileURLWithPath: path)) {
                onAlert("無法打開文字檔", "請在 Finder 檢查檔案權限，或為 TXT 檔案選擇可開啟的應用程式。")
            }
        }
    }

    static func mergeTranscriptFiles(
        _ selectedURLs: [URL],
        onFinished: @escaping @MainActor (Result<TranscriptMergeResult, Error>) -> Void
    ) {
        Task { @MainActor in
            let mergeResult: Result<TranscriptMergeResult, Error> = await Task.detached(priority: .userInitiated) {
                Result { try TranscriptMerger.merge(selectedURLs) }
            }.value
            onFinished(mergeResult)
        }
    }

    static func loadReadingEdition(
        for summary: RecentJobSummary,
        path: String,
        paths: ApplicationPaths
    ) async throws -> (ReadingDocument, AstraReadingEdition?) {
        try await Task.detached(priority: .userInitiated) {
            guard HistoryOutputResolver.isRegularFile(path) else { throw CocoaError(.fileReadNoSuchFile) }
            let doc = try ReadingDocument(file: URL(fileURLWithPath: path))
            let index = AstraTurnIndexStore(paths: paths).load(jobID: summary.id)
            return (doc, AstraReadingEdition(job: summary, document: doc, index: index))
        }.value
    }

    static func importGlossaryTermsWithPanel(onAlert: (String, String) -> Void) -> [String]? {
        guard let url = AppKitFileDialogs.chooseGlossaryImportFile() else { return nil }
        do {
            return GlossaryHelper.parseImportedTerms(
                data: try Data(contentsOf: url),
                pathExtension: url.pathExtension
            )
        } catch {
            onAlert("無法匯入詞彙", error.localizedDescription)
            return nil
        }
    }

    static func exportGlossaryTermsWithPanel(
        defaultFileName: String,
        terms: [String],
        onAlert: (String, String) -> Void
    ) {
        guard let url = AppKitFileDialogs.chooseGlossaryExportFile(defaultFileName: defaultFileName) else { return }
        do {
            let content = terms.joined(separator: "\n") + (terms.isEmpty ? "" : "\n")
            try AtomicFileWriter.writeText(content, to: url)
        } catch {
            onAlert("無法匯出詞彙", error.localizedDescription)
        }
    }
}
