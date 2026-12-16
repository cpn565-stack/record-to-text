import RecordToTextCore
import SwiftUI

/// Four real milestones, observed segment quantities, and recoverable interruptions.
/// Pipeline percentages are weighted estimates and deliberately are not shown as total completion.
struct ActiveJobProgressView: View {
    let job: TranscriptionJob
    let viewModel: AppViewModel
    @ObservedObject private var scheduler: QueueSchedulerController

    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    init(job: TranscriptionJob, viewModel: AppViewModel) {
        self.job = job
        self.viewModel = viewModel
        self.scheduler = viewModel.queueScheduler
    }

    private var progressDisplayMode: ActiveJobProgressMode {
        ActiveJobProgressMode.resolve(for: job)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: AppSpacing.md) {
            DisclosureGroup("詳情") { StageStepperView(stage: job.stage) }.font(.callout)

            ZStack(alignment: .leading) {
                progressOrRecoveryBody
                    .id(progressDisplayMode)
                    .transition(.opacity)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .animation(
                AppMotion.resolved(AppMotion.snappy, reduceMotion: reduceMotion),
                value: progressDisplayMode
            )
        }
        .onChange(of: ActiveJobProgressAnnouncement.text(for: job)) { _, announcement in
            // Only milestones, observed segment changes, and important recovery messages
            // can change this value. Elapsed seconds and retry countdowns never announce.
            AccessibilityNotification.Announcement(announcement).post()
        }
    }

    @ViewBuilder
    private var progressOrRecoveryBody: some View {
        switch progressDisplayMode {
        case .serviceRecovery:
            if let recovery = job.serviceRecovery {
                serviceRecoveryCallout(recovery)
            }
        case .networkRecovery:
            if let recovery = job.networkRecovery {
                networkRecoveryCallout(recovery)
            }
        case .cloudSegments:
            if let progress = CloudSegmentProgressState(unit: job.progressUnit) {
                cloudSegmentProgress(progress)
            }
        case .localSegments:
            if let progress = CloudSegmentProgressState(unit: job.progressUnit) {
                activity(label: "正在轉錄第 \(progress.currentSegment)／\(progress.totalSegments) 段")
            }
        case .indeterminate:
            activity(label: job.stage.displayName)
        }
    }

    private func activity(label: String) -> some View {
        HStack(spacing: AppSpacing.sm) {
            ProgressView()
                .controlSize(.small)
                .accessibilityHidden(true)
            Text(label)
                .font(AppTypography.rowSecondary)
                .foregroundStyle(.secondary)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("目前階段")
        .accessibilityValue(label)
    }

    private func serviceRecoveryCallout(_ recovery: CloudServiceRecovery) -> some View {
        InlineCallout(color: AppColors.warning) {
            HStack(alignment: .top, spacing: AppSpacing.sm) {
                Image(systemName: recovery.state == .coolingDown ? "pause.circle.fill" : "arrow.clockwise.circle.fill")
                    .foregroundStyle(AppColors.warning)
                    .accessibilityHidden(true)

                VStack(alignment: .leading, spacing: AppSpacing.xs) {
                    Text(recovery.message)
                        .font(AppTypography.statusLabel)
                    if recovery.resultUnknown {
                        resultUnknownNotice
                    }
                    if let retryAt = recovery.nextRetryAt {
                        TimelineView(.periodic(from: .now, by: 1)) { context in
                            let remaining = max(0, Int(ceil(retryAt.timeIntervalSince(context.date))))
                            Text("約 \(remaining) 秒後再嘗試 · 已發送 \(recovery.attempts) 次")
                                .font(AppTypography.numericCaption)
                                .foregroundStyle(.secondary)
                        }
                    }
                }
            }
        }
    }

    private func networkRecoveryCallout(_ recovery: CloudNetworkRecovery) -> some View {
        InlineCallout(color: AppColors.warning) {
            HStack(alignment: .center, spacing: AppSpacing.md) {
                Image(systemName: recovery.state == .waiting ? "wifi.exclamationmark" : "arrow.clockwise.circle.fill")
                    .foregroundStyle(AppColors.warning)
                    .accessibilityHidden(true)

                VStack(alignment: .leading, spacing: AppSpacing.xs) {
                    Text(recovery.message)
                        .font(AppTypography.statusLabel)
                    if recovery.resultUnknown {
                        resultUnknownNotice
                    }
                    if let retryAt = recovery.nextRetryAt {
                        TimelineView(.periodic(from: .now, by: 1)) { context in
                            let remaining = max(0, Int(ceil(retryAt.timeIntervalSince(context.date))))
                            Text("約 \(remaining) 秒後重試")
                                .font(AppTypography.numericCaption)
                                .foregroundStyle(.secondary)
                        }
                    }
                }

                Spacer(minLength: AppSpacing.sm)

                if recovery.state == .waiting, job.id == scheduler.activeJobID {
                    Button("立刻重試") {
                        scheduler.retryNetworkImmediately(job.id)
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.regular)
                    .disabled(!scheduler.canRetryNetworkImmediately(job.id))
                    .help("跳過目前的網路等待倒數，重新嘗試目前片段")
                }
            }
        }
    }

    private var resultUnknownNotice: some View {
        Text(ActiveJobProgressAnnouncement.resultUnknownNotice)
            .font(AppTypography.warning)
            .foregroundStyle(.secondary)
    }

    private func cloudSegmentProgress(_ progress: CloudSegmentProgressState) -> some View {
        VStack(alignment: .leading, spacing: AppSpacing.sm) {
            HStack(alignment: .firstTextBaseline, spacing: AppSpacing.md) {
                Text(progress.activityLabel(stage: job.stage) + "，共 \(progress.totalSegments) 段")
                    .font(AppTypography.rowSecondary)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 0)
                Text("已處理 \(progress.processedSegments) 段")
                    .font(AppTypography.numericCaption)
                    .foregroundStyle(.secondary)
                    .fixedSize()
            }
            .accessibilityElement(children: .combine)

            ProgressView(value: Double(progress.processedSegments), total: Double(progress.totalSegments))
                .progressViewStyle(.linear)
                .tint(AppColors.accent)
                .transaction { transaction in
                    // A new observation changes the quantity. Time passing does not.
                    transaction.animation = nil
                    transaction.disablesAnimations = true
                }
                .accessibilityLabel("片段處理數量")
                .accessibilityValue(progress.quantityLabel)
                .help("表示已處理片段數，不代表整體耗時或輸出完整度")
        }
    }
}

/// Stable mode identity keeps per-second or within-segment updates out of layout animation.
enum ActiveJobProgressMode: Hashable {
    case serviceRecovery(CloudServiceRecovery.State)
    case networkRecovery(CloudNetworkRecovery.State)
    case cloudSegments
    case localSegments
    case indeterminate

    static func resolve(for job: TranscriptionJob) -> Self {
        if let recovery = job.serviceRecovery,
           recovery.state == .coolingDown || recovery.state == .retrying {
            return .serviceRecovery(recovery.state)
        }
        if let recovery = job.networkRecovery,
           recovery.state == .waiting || recovery.state == .retrying {
            return .networkRecovery(recovery.state)
        }
        if CloudSegmentProgressState(unit: job.progressUnit) != nil {
            if job.snapshot.backendType != .localQwen {
                return .cloudSegments
            }
            // Local `percent|N|T` is within-segment, weighted overall progress.
            // Its segment identity is usable, but N must never mean completed work.
            if job.stage == .transcribing, job.progressUnit?.hasPrefix("percent|") == true {
                return .localSegments
            }
        }
        return .indeterminate
    }
}

/// Accessibility messages are intentionally independent of clocks and synthetic percentage values.
enum ActiveJobProgressAnnouncement {
    static let resultUnknownNotice = "前次請求的結果未知；重送可能產生重複費用。"

    static func text(for job: TranscriptionJob) -> String {
        switch ActiveJobProgressMode.resolve(for: job) {
        case .serviceRecovery:
            if let recovery = job.serviceRecovery {
                return recovery.message + (recovery.resultUnknown ? resultUnknownNotice : "")
            }
        case .networkRecovery:
            if let recovery = job.networkRecovery {
                return recovery.message + (recovery.resultUnknown ? resultUnknownNotice : "")
            }
        case .cloudSegments:
            if let progress = CloudSegmentProgressState(unit: job.progressUnit) {
                return "\(job.stage.displayName)，\(progress.quantityLabel)"
            }
        case .localSegments, .indeterminate:
            break
        }
        return job.stage.displayName
    }
}

/// Maps granular pipeline stages into four milestones without treating interruption as a restart.
struct StageStepperView: View {
    let stage: TranscriptionStage

    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private static let titles = ["準備音訊", "模型轉錄", "繁體校正", "寫入檔案"]

    static func milestoneIndex(for stage: TranscriptionStage) -> Int? {
        switch stage {
        case .queued, .validating, .preparingRuntime, .downloadingModel, .convertingAudio, .loadingModel:
            return 0
        case .transcribing:
            return 1
        case .convertingTraditionalChinese:
            return 2
        case .writingOutput:
            return 3
        case .completed:
            return 4
        case .failed, .cancelled, .interrupted:
            return nil
        }
    }

    static func accessibilityDescription(for stage: TranscriptionStage) -> String {
        guard let index = milestoneIndex(for: stage), index < titles.count else {
            return stage.displayName
        }
        return titles[index]
    }

    private var activeIndex: Int { Self.milestoneIndex(for: stage) ?? -1 }

    var body: some View {
        ViewThatFits(in: .horizontal) {
            fullStepper
            Text(Self.accessibilityDescription(for: stage))
                .font(AppTypography.statusLabel)
                .foregroundStyle(.primary)
        }
        .animation(AppMotion.resolved(AppMotion.snappy, reduceMotion: reduceMotion), value: activeIndex)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("轉錄階段")
        .accessibilityValue(Self.accessibilityDescription(for: stage))
    }

    private var fullStepper: some View {
        HStack(spacing: AppSpacing.sm) {
            ForEach(0..<Self.titles.count, id: \.self) { index in
                HStack(spacing: AppSpacing.xs) {
                    Image(systemName: symbolName(for: index))
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(symbolColor(for: index))
                        .contentTransition(reduceMotion ? .identity : .symbolEffect(.replace))
                    Text(Self.titles[index])
                        .font(AppTypography.rowSecondary.weight(index == activeIndex ? .semibold : .regular))
                        .foregroundStyle(index == activeIndex ? .primary : .secondary)
                        .fixedSize()
                }

                if index < Self.titles.count - 1 {
                    Capsule()
                        .fill(index < activeIndex ? AppColors.success : Color(nsColor: .separatorColor))
                        .frame(maxWidth: 26, maxHeight: 1)
                }
            }
        }
    }

    private func symbolName(for index: Int) -> String {
        if index < activeIndex { return "checkmark.circle.fill" }
        if index == activeIndex { return "record.circle.fill" }
        return "circle"
    }

    private func symbolColor(for index: Int) -> Color {
        if index < activeIndex { return AppColors.success }
        if index == activeIndex { return AppColors.accent }
        return .secondary
    }
}

/// Decodes observed cloud segment events without treating segments as equal-duration work.
/// `percent|N|T` is also emitted for safety-blocked segments. N is a processed count,
/// not a success count, and the last processed segment is not a completed output file.
struct CloudSegmentProgressState: Equatable {
    enum Phase: Equatable {
        case preparing
        case waiting
        case processed
        case postProcessing
    }

    let currentSegment: Int
    let processedSegments: Int
    let totalSegments: Int
    let phase: Phase

    init?(unit: String?) {
        let parts = (unit ?? "").split(separator: "|", omittingEmptySubsequences: false)
        guard parts.count == 3,
              let segment = Int(parts[1]),
              let total = Int(parts[2]),
              total > 0,
              segment >= 1,
              segment <= total else {
            return nil
        }

        switch parts[0] {
        case "preparing":
            phase = .preparing
            processedSegments = segment - 1
        case "waiting":
            phase = .waiting
            processedSegments = segment - 1
        case "percent":
            phase = .processed
            processedSegments = segment
        case "postprocessing":
            guard segment == total else { return nil }
            phase = .postProcessing
            processedSegments = total
        default:
            return nil
        }
        currentSegment = segment
        totalSegments = total
    }

    var quantityLabel: String { "已處理 \(processedSegments)／\(totalSegments) 段" }

    func activityLabel(stage: TranscriptionStage) -> String {
        if stage == .convertingTraditionalChinese || stage == .writingOutput || stage.isTerminal {
            return stage.displayName
        }
        switch phase {
        case .preparing:
            return "正在準備第 \(currentSegment) 段"
        case .waiting:
            return "正在轉錄第 \(currentSegment) 段"
        case .processed:
            return processedSegments == totalSegments
                ? "片段處理結束，準備後續處理"
                : "第 \(currentSegment) 段已處理，準備下一段"
        case .postProcessing:
            return "正在整理轉錄結果"
        }
    }
}

struct JobElapsedView: View {
    let startedAt: Date?

    var body: some View {
        if let startedAt {
            TimelineView(.periodic(from: .now, by: 1)) { context in
                let elapsedSeconds = Int(max(context.date.timeIntervalSince(startedAt), 0))
                Text(Self.formatter.string(from: TimeInterval(elapsedSeconds)) ?? "")
                    .font(AppTypography.numericCaption)
                    .foregroundStyle(.secondary)
                    .accessibilityLabel("已耗時")
                    .accessibilityValue(Self.formatter.string(from: TimeInterval(elapsedSeconds)) ?? "")
            }
        }
    }

    private static let formatter: DateComponentsFormatter = {
        let formatter = DateComponentsFormatter()
        formatter.allowedUnits = [.hour, .minute, .second]
        formatter.unitsStyle = .positional
        formatter.zeroFormattingBehavior = .pad
        return formatter
    }()
}
