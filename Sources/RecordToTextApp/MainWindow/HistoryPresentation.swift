import AppKit
import Foundation
import RecordToTextCore
import SwiftUI

/// Display-only values shared by live and archived records. No credential or
/// synthetic JobSnapshot is retained by the history presentation layer.
struct HistoryRowPresentation: Equatable {
    let id: UUID
    let title: String
    let sourcePath: String
    let outputPath: String?
    let status: String
    let date: Date?
    let requestedEngine: String
    let actualEngine: String
    let glossary: String?
    let usage: String?
    let duration: String?
    let thinking: String?
    let recordingContext: String?
    let termCount: Int?

    init(job: TranscriptionJob) {
        id = job.id
        title = Self.title(stage: job.stage, outputPath: job.outputPath, sourceName: job.displayName)
        sourcePath = job.sourcePath
        outputPath = job.outputPath
        status = Self.status(stage: job.stage, completeness: job.resolvedOutputCompleteness,
                             timestampNotice: job.cloudDiagnostics?.timestampNotice, model: job.snapshot.requestedModelID)
        date = job.completedAt ?? job.startedAt
        requestedEngine = Self.engine(backend: job.snapshot.backendType, modelID: job.snapshot.requestedModelID)
        let metadata = job.resolvedCloudSegmentMetadata
        actualEngine = Self.actualEngine(
            backends: CloudTranscriptionMetadataAggregator.uniqueEffectiveBackendTypes(
                metadata, defaultBackend: job.snapshot.backendType),
            models: CloudTranscriptionMetadataAggregator.uniqueEffectiveModelIDs(metadata)
        )
        glossary = job.snapshot.glossaryName
        usage = job.cloudTokenSummary
        duration = JobModelDisplayHelper.formattedDuration(startedAt: job.startedAt, completedAt: job.completedAt)
        thinking = job.snapshot.backendType == .openAI && job.snapshot.openAI.mode == .deep
            ? job.snapshot.openAI.profile.label : JobModelDisplayHelper.thinkingBadgeText(for: job.snapshot)
        recordingContext = job.snapshot.cloudRecordingContext.isEmpty ? nil : job.snapshot.cloudRecordingContext
        termCount = job.snapshot.terms.count
    }

    init(summary: RecentJobSummary) {
        id = summary.id
        title = Self.title(stage: summary.stage, outputPath: summary.outputPath, sourceName: summary.displayName)
        sourcePath = summary.sourcePath
        outputPath = summary.outputPath
        status = Self.status(stage: summary.stage, completeness: summary.resolvedOutputCompleteness,
                             timestampNotice: summary.cloudDiagnostics?.timestampNotice, model: summary.modelID)
        date = summary.completedAt ?? summary.startedAt
        requestedEngine = Self.engine(backend: summary.backendType, modelID: summary.modelID)
        actualEngine = Self.actualEngine(backends: summary.effectiveBackendTypes ?? [],
                                         models: summary.effectiveModelIDs ?? [])
        glossary = summary.glossaryName
        usage = summary.cloudTokenSummary
        duration = JobModelDisplayHelper.formattedDuration(startedAt: summary.startedAt, completedAt: summary.completedAt)
        thinking = summary.astraProfile?.label
        recordingContext = nil
        termCount = nil
    }

    private static func title(stage: TranscriptionStage, outputPath: String?, sourceName: String) -> String {
        guard stage == .completed, let outputPath, !outputPath.isEmpty else { return sourceName }
        return URL(fileURLWithPath: outputPath).lastPathComponent
    }

    private static func status(stage: TranscriptionStage, completeness: OutputCompleteness,
                               timestampNotice: String?, model: String) -> String {
        guard stage == .completed else { return stage.displayName }
        if completeness == .unknown { return "舊版紀錄 · 完整性待確認" }
        if completeness == .hasGaps { return "完成（含缺口）" }
        if timestampNotice != nil { return "完成 · 時間待核對" }
        if model == OpenAIMode.standard.rawValue { return "文字稿 · 僅分段時間" }
        if model == OpenAIMode.deep.rawValue { return "深度稿 · 講者與時間為估計" }
        return "完成"
    }

    private static func engine(backend: ASRBackendType?, modelID: String) -> String {
        let provider = backend.map(JobModelDisplayHelper.shortBackendName) ?? "服務未記錄"
        let model = modelID.isEmpty ? "模型未記錄" : JobModelDisplayHelper.shortModelName(modelID: modelID, backend: backend)
        return "\(provider) · \(model)"
    }

    private static func actualEngine(backends: [ASRBackendType], models: [String]) -> String {
        // A requested model is not evidence of the actual cloud route. In
        // particular, legacy archives must never borrow the current selection.
        guard !models.isEmpty else { return "未記錄" }
        let providers = backends.isEmpty ? "服務未記錄" : backends.map(JobModelDisplayHelper.shortBackendName).joined(separator: "／")
        let names = models.map { JobModelDisplayHelper.shortModelName(modelID: $0, backend: backends.first) }
        return "\(providers) · \(names.joined(separator: "／"))"
    }
}

struct HistoryDateBucket: Hashable, Identifiable {
    let day: Date?
    let title: String
    var id: Date? { day }

    static func resolve(_ date: Date?, now: Date = Date(), calendar: Calendar = .current) -> Self {
        guard let date else { return Self(day: nil, title: "時間未記錄") }
        let day = calendar.startOfDay(for: date)
        if calendar.isDate(date, inSameDayAs: now) { return Self(day: day, title: "今天") }
        if let yesterday = calendar.date(byAdding: .day, value: -1, to: now),
           calendar.isDate(date, inSameDayAs: yesterday) {
            return Self(day: day, title: "昨天")
        }
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "zh_Hant_TW")
        formatter.calendar = calendar
        formatter.timeZone = calendar.timeZone
        formatter.dateFormat = calendar.isDate(date, equalTo: now, toGranularity: .year) ? "M月d日" : "yyyy年M月d日"
        return Self(day: day, title: formatter.string(from: date))
    }
}

/// One view's bounded memo of date labels, never job data or persisted UI state.
/// Calendar equality includes its time zone and locale. Re-evaluating the local
/// day on each grouping pass also invalidates relative labels after midnight.
final class HistoryDateLabelCache {
    private struct Context: Equatable {
        let localDay: Date
        let calendar: Calendar
    }

    private let capacity: Int
    private var context: Context?
    private var labels: [Date: HistoryDateBucket] = [:]
    private var insertionOrder: [Date] = []
    private(set) var labelResolutionCount = 0

    var cachedDayCount: Int { labels.count }

    init(capacity: Int = 512) {
        self.capacity = max(1, capacity)
    }

    func buckets(
        for dates: [Date?],
        now: Date = Date(),
        calendar: Calendar = .current
    ) -> [HistoryDateBucket] {
        let currentContext = Context(localDay: calendar.startOfDay(for: now), calendar: calendar)
        if currentContext != context {
            context = currentContext
            labels.removeAll(keepingCapacity: true)
            insertionOrder.removeAll(keepingCapacity: true)
        }

        return dates.map { date in
            guard let date else { return HistoryDateBucket(day: nil, title: "時間未記錄") }
            let day = calendar.startOfDay(for: date)
            if let cached = labels[day] { return cached }

            let bucket = HistoryDateBucket.resolve(date, now: now, calendar: calendar)
            labelResolutionCount += 1
            if labels.count == capacity {
                labels.removeValue(forKey: insertionOrder.removeFirst())
            }
            labels[day] = bucket
            insertionOrder.append(day)
            return bucket
        }
    }
}

/// Reviewable results retain a discoverable document action even when they are
/// not the recommended complete output. Availability and keyboard disclosure
/// continue to come from the common row policy.
enum HistoryCompletedActionPolicy {
    static func eligible(_ stage: TranscriptionStage, _ completeness: OutputCompleteness, _ warning: Bool) -> Bool {
        stage == .completed && completeness == .complete && !warning
    }
    static func resolve(
        base: CompletedRowActionDescriptor,
        completeness: OutputCompleteness,
        hasTimestampNotice: Bool,
        allowsProminentOutput: Bool
    ) -> CompletedRowActionDescriptor {
        let needsReview = !eligible(.completed, completeness, hasTimestampNotice)
        let showsReviewActions = needsReview && base.isOpenButtonEnabled && !base.showsUnavailableBadge
        return CompletedRowActionDescriptor(
            showsUnavailableBadge: base.showsUnavailableBadge,
            revealsSecondaryActions: base.revealsSecondaryActions || showsReviewActions,
            usesProminentOpenButton: base.usesProminentOpenButton && allowsProminentOutput && !needsReview,
            isOpenButtonEnabled: base.isOpenButtonEnabled
        )
    }
}

struct HistoryRowHeader<Icon: View, Actions: View>: View {
    let presentation: HistoryRowPresentation
    let statusText: String
    let statusColor: Color
    let isUnavailable: Bool
    @ViewBuilder var icon: () -> Icon
    @ViewBuilder var actions: () -> Actions

    var body: some View {
        HStack(alignment: .center, spacing: AppSpacing.md) {
            icon().frame(width: 22, height: 22)
            VStack(alignment: .leading, spacing: 4) {
                Text(presentation.title)
                    .font(AppTypography.rowTitle)
                    .foregroundStyle(isUnavailable ? .secondary : .primary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .layoutPriority(1)
                    .help(presentation.title)
                    .accessibilityLabel(presentation.title)
                HStack(spacing: 8) {
                    Text(statusText)
                        .foregroundStyle(.secondary)
                    if let date = presentation.date {
                        Text(date, style: .time)
                            .monospacedDigit()
                            .foregroundStyle(.secondary)
                    } else {
                        Text("時間未記錄").foregroundStyle(.secondary)
                    }
                }
                .font(.system(size: 12))
                .fixedSize(horizontal: false, vertical: true)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .layoutPriority(1)
            actions().fixedSize(horizontal: true, vertical: false)
        }
    }
}

/// One shared details layout; each row keeps its own legal actions and diagnostics.
struct HistoryRowDetails: View {
    let presentation: HistoryRowPresentation

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            detail("要求設定", presentation.requestedEngine)
            detail("實際使用", presentation.actualEngine)
            if let thinking = presentation.thinking { detail("思考設定", thinking) }
            if let duration = presentation.duration { detail("處理時間", duration) }
            if let glossary = presentation.glossary, !glossary.isEmpty { detail("詞庫", glossary) }
            if let usage = presentation.usage, !usage.isEmpty { detail("用量", usage) }
            if let count = presentation.termCount, count > 0 { detail("套用詞彙", "\(count) 個；完整內容可由「檢視轉錄提示」查看") }
            if let context = presentation.recordingContext { detail("錄音背景", context) }
            detail("原始錄音", presentation.sourcePath)
            if let path = presentation.outputPath { detail("輸出位置", path) }
        }
        .font(.system(size: 12))
        .padding(.leading, 34)
        .padding(.vertical, 6)
        .textSelection(.enabled)
    }

    private func detail(_ label: String, _ value: String) -> some View {
        HStack(alignment: .top, spacing: 12) {
            Text(label).foregroundStyle(.secondary).frame(width: 60, alignment: .leading)
            Text(value).frame(maxWidth: .infinity, alignment: .leading)
                .fixedSize(horizontal: false, vertical: true)
        }
    }
}

struct HistoryRowSurface: ViewModifier {
    let isHighlighted: Bool
    let isHovered: Bool
    @Environment(\.colorSchemeContrast) private var contrast

    func body(content: Content) -> some View {
        content
            .padding(.horizontal, AppSpacing.md)
            .padding(.vertical, 10)
            .background(
                isHighlighted ? AppColors.success.opacity(0.08)
                    : isHovered ? Color.primary.opacity(0.035) : Color.clear,
                in: RoundedRectangle(cornerRadius: AppRadius.badge)
            )
            .overlay(alignment: .bottom) {
                Rectangle().fill(AppColors.hairlineBorder(colorSchemeContrast: contrast))
                    .frame(height: 1)
                    .padding(.leading, 46)
            }
    }
}

struct AttentionActionStyle: ViewModifier {
    let isProminent: Bool

    @ViewBuilder
    func body(content: Content) -> some View {
        if isProminent {
            content.buttonStyle(.borderedProminent)
        } else {
            content.buttonStyle(.bordered)
        }
    }
}

/// Both context and overflow menus reuse these native document actions.
struct TranscriptOutputMenuItems: View {
    let isAvailable: Bool
    let onQuickLook: () -> Void
    let onOpen: () -> Void
    let onReveal: () -> Void

    var body: some View {
        if isAvailable {
            Button(action: onQuickLook) { Label("快速預覽文字稿", systemImage: "eye") }
            Button(action: onOpen) { Label("打開文字檔", systemImage: "doc.text") }
            Button(action: onReveal) { Label("在 Finder 顯示", systemImage: "folder") }
        }
    }
}

struct HistoryOutputCandidate: Equatable, Sendable {
    let id: UUID
    let path: String?
}

struct HistoryOrderingEntry: Equatable {
    let id: UUID
    let date: Date
}

/// The values displayed by a row can update without sorting the entire history
/// again on every progress/log notification from the shared AppViewModel.
final class HistoryOrderCache {
    private var signature: [HistoryOrderingEntry] = []
    private var order: [UUID] = []
    private(set) var sortingRevision = 0

    func orderedIDs(for entries: [HistoryOrderingEntry]) -> [UUID] {
        guard entries != signature else { return order }
        signature = entries
        order = entries.sorted {
            $0.date == $1.date ? $0.id.uuidString < $1.id.uuidString : $0.date > $1.date
        }.map(\.id)
        sortingRevision += 1
        return order
    }
}

struct HistoryOutputResolution: Sendable {
    let availableID: UUID?
    let checked: [UUID: Bool]
}

enum HistoryOutputResolver {
    static func isRegularFile(_ path: String) -> Bool {
        let url = URL(fileURLWithPath: path)
        guard let values = try? url.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey, .isReadableKey]),
              values.isRegularFile == true, values.isReadable == true, (values.fileSize ?? 0) > 0,
              let file = try? FileHandle(forReadingFrom: url) else { return false }
        defer { try? file.close() }
        return (try? file.read(upToCount: 1))?.count == 1
    }

    /// Checks candidates in display order off the main thread and stops at the
    /// first usable transcript. Cancelling a lookup also cancels its worker.
    static func resolve(
        _ candidates: [HistoryOutputCandidate],
        fileExists: @escaping @Sendable (String) -> Bool = { isRegularFile($0) }
    ) async -> HistoryOutputResolution {
        let worker = Task.detached(priority: .utility) {
            var checked: [UUID: Bool] = [:]
            for candidate in candidates {
                guard !Task.isCancelled else { break }
                let available = candidate.path.map(fileExists) ?? false
                checked[candidate.id] = available
                if available { return HistoryOutputResolution(availableID: candidate.id, checked: checked) }
            }
            return HistoryOutputResolution(availableID: nil, checked: checked)
        }
        return await withTaskCancellationHandler {
            await worker.value
        } onCancel: {
            worker.cancel()
        }
    }
}
