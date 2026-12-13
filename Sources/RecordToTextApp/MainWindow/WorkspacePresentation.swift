import Foundation
import RecordToTextCore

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
}
