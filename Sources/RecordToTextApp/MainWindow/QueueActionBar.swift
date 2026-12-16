import RecordToTextCore
import SwiftUI

/// Sticky bottom bar appearing only when queue work, active execution, or sleep notifications exist.
struct QueueActionBar: View {
    @ObservedObject var viewModel: AppViewModel
    @ObservedObject private var scheduler: QueueSchedulerController
    @ObservedObject private var batch: OpenAIBatchController
    @ObservedObject private var recovery: RecoveryCleanupController
    @ObservedObject private var queueSleep: QueueCompletionSleepCoordinator

    @Environment(\.colorSchemeContrast) private var contrast
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    init(viewModel: AppViewModel) {
        self.viewModel = viewModel
        self.scheduler = viewModel.queueScheduler
        self.batch = viewModel.openAIBatch
        self.recovery = viewModel.recoveryCleanup
        self.queueSleep = viewModel.queueSleep
    }

    enum BarMode: Equatable {
        case active
        case queued
        case sleepOnly
    }

    static func resolveBarMode(hasActiveJob: Bool, hasQueuedJobs: Bool) -> BarMode {
        if hasActiveJob {
            return .active
        }
        if hasQueuedJobs {
            return .queued
        }
        return .sleepOnly
    }

    static func resolveBarMode(for viewModel: AppViewModel) -> BarMode {
        resolveBarMode(hasActiveJob: viewModel.hasActiveJob, hasQueuedJobs: viewModel.hasQueuedJobs)
    }

    private var barMode: BarMode {
        Self.resolveBarMode(for: viewModel)
    }

    static func shouldShow(for viewModel: AppViewModel) -> Bool {
        viewModel.hasQueuedJobs
            || viewModel.hasActiveJob
            || viewModel.queueSleep.countdownUntil != nil
            || viewModel.queueSleep.message != nil
    }

    var body: some View {
        VStack(spacing: 0) {
            Rectangle()
                .fill(AppColors.hairlineBorder(colorSchemeContrast: contrast))
                .frame(height: 1)

            VStack(alignment: .leading, spacing: AppSpacing.sm) {
                if let until = queueSleep.countdownUntil {
                    sleepCountdownBanner(until: until)
                        .transition(
                            AppMotion.transition(
                                .appBlurScale(radius: 4, scale: 0.98, yOffset: 4),
                                reduceMotion: reduceMotion
                            )
                        )
                } else if let sleepMessage = queueSleep.message {
                    sleepMessageBanner(message: sleepMessage)
                        .transition(
                            AppMotion.transition(
                                .appBlurScale(radius: 4, scale: 0.98, yOffset: 4),
                                reduceMotion: reduceMotion
                            )
                        )
                }

                switch barMode {
                case .active:
                    activeBarContent
                        .transition(
                            AppMotion.transition(
                                .appBlurScale(radius: 4, scale: 0.985),
                                reduceMotion: reduceMotion
                            )
                        )
                case .queued:
                    queuedBarContent
                        .transition(
                            AppMotion.transition(
                                .appBlurScale(radius: 4, scale: 0.985),
                                reduceMotion: reduceMotion
                            )
                        )
                case .sleepOnly:
                    EmptyView()
                }
            }
            .frame(maxWidth: 920, alignment: .leading)
            .padding(.horizontal, AppSpacing.xxl)
            .padding(.vertical, AppSpacing.md)
            .frame(maxWidth: .infinity)
            .clipped()
            .animation(AppMotion.resolved(AppMotion.layout, reduceMotion: reduceMotion), value: barMode)
            .animation(
                AppMotion.resolved(AppMotion.layout, reduceMotion: reduceMotion),
                value: queueSleep.countdownUntil != nil
            )
            .animation(
                AppMotion.resolved(AppMotion.layout, reduceMotion: reduceMotion),
                value: queueSleep.message
            )
            .animation(
                AppMotion.resolved(AppMotion.layout, reduceMotion: reduceMotion),
                value: hasCloudRecoveryPausedJob
            )
            .animation(
                AppMotion.resolved(AppMotion.layout, reduceMotion: reduceMotion),
                value: isSplittingAudio
            )
        }
        .background(Color(nsColor: .windowBackgroundColor).opacity(1))
    }

    // MARK: - Scenario A: Queued work waiting to start

    private var isSplittingAudio: Bool {
        !scheduler.splittingJobIDs.isEmpty
    }

    private var hasCloudRecoveryPausedJob: Bool {
        viewModel.jobs.contains(where: \.isCloudRecoveryPaused)
    }

    private var queuedBarContent: some View {
        ViewThatFits(in: .horizontal) {
            HStack(alignment: .center, spacing: AppSpacing.md) {
                queuedSummary
                Spacer(minLength: AppSpacing.md)
                queuedActions
            }
            VStack(alignment: .leading, spacing: AppSpacing.md) {
                queuedSummary
                HStack { Spacer(); queuedActions }
            }
        }
    }

    private var queuedSummary: some View {
        let summary = viewModel.queueSettingsSummary
        return VStack(alignment: .leading, spacing: AppSpacing.sm) {
            VStack(alignment: .leading, spacing: 3) {
                Text(
                    isSplittingAudio
                        ? "正在切分音檔…"
                        : summary.text
                )
                    .font(AppTypography.rowMeta)
                    .foregroundStyle(.primary)
                    .lineLimit(2)
                    .fixedSize(horizontal: false, vertical: true)
                    .help(summary.help)
                    .contentTransition(reduceMotion ? .identity : .numericText())
                    .animation(AppMotion.resolved(AppMotion.snappy, reduceMotion: reduceMotion), value: summary.count)

                if hasCloudRecoveryPausedJob {
                    Label(
                        "請先處理上方暫停工作，再開始等待佇列",
                        systemImage: "pause.circle.fill"
                    )
                    .font(AppTypography.rowMeta)
                    .foregroundStyle(AppColors.warning)
                    .lineLimit(2)
                    .transition(
                        AppMotion.transition(
                            .appBlurScale(radius: 4, scale: 0.98, yOffset: 4),
                            reduceMotion: reduceMotion
                        )
                    )
                }

            }
            sleepCheckbox
        }
    }

    private var queuedActions: some View {
        HStack(spacing: AppSpacing.sm) {
            splitQueuedAction
            if viewModel.workspacePresentation.allowsProminentStart {
                startButton.buttonStyle(.borderedProminent)
            } else {
                startButton.buttonStyle(.bordered)
            }
        }
        .fixedSize()
    }

    private var startButton: some View {
        Button { viewModel.startQueuedJobs() } label: {
            Label(hasCloudRecoveryPausedJob ? "處理暫停工作" : "開始轉文字", systemImage: hasCloudRecoveryPausedJob ? "arrow.up.circle" : "play.fill")
        }
        .controlSize(.large)
        .disabled(!viewModel.canRequestStart)
        .help("開始依序處理佇列中等待的錄音（⌘↩）；若有暫停工作，會先提供處理指引")
        .accessibilityIdentifier("workspace-start-transcription")
    }

    // MARK: - Scenario B: Active work in progress

    private var activeBarContent: some View {
        let queuedCount = viewModel.queuedJobCount

        return HStack(alignment: .center, spacing: AppSpacing.md) {
            VStack(alignment: .leading, spacing: 3) {
                if viewModel.activeJob != nil {
                    Text(
                        queuedCount > 0
                            ? "目前工作進行中 · 另有 \(queuedCount) 筆等待"
                            : "目前工作進行中"
                    )
                    .font(AppTypography.rowMeta)
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
                    .truncationMode(.middle)
                    .contentTransition(reduceMotion ? .identity : .numericText())
                    .animation(AppMotion.resolved(AppMotion.snappy, reduceMotion: reduceMotion), value: queuedCount)
                }

                if isSplittingAudio {
                    Text("正在切分音檔…")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .transition(
                            AppMotion.transition(
                                .appBlurScale(radius: 4, scale: 0.98, yOffset: 4),
                                reduceMotion: reduceMotion
                            )
                        )
                }

                sleepCheckbox
            }

            Spacer(minLength: AppSpacing.md)

            HStack(spacing: AppSpacing.sm) {

                Button(role: .destructive) {
                    scheduler.cancelCurrentJob()
                } label: {
                    Label(scheduler.isCancellingCurrentJob ? "正在取消…" : "取消目前工作", systemImage: "stop.fill")
                }
                .buttonStyle(.bordered)
                .controlSize(.regular)
                .disabled(!viewModel.canRequestCancel)
                .help("停止目前進行中的轉錄工作（⌘.）")
            }
            .fixedSize()
        }
    }

    // MARK: - Scenario C: Sleep countdown & status

    private func sleepCountdownBanner(until: Date) -> some View {
        HStack(spacing: AppSpacing.sm) {
            Image(systemName: "moon.zzz.fill")
                .foregroundStyle(AppColors.warning)
            (Text("轉檔已全部成功，") + Text(until, style: .timer).monospacedDigit() + Text(" 後休眠"))
                .font(AppTypography.rowMeta.weight(.medium))
            Spacer()
            Button("取消休眠") {
                viewModel.setSleepAfterCompletion(false)
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
        }
    }

    private func sleepMessageBanner(message: String) -> some View {
        HStack(spacing: AppSpacing.sm) {
            Image(systemName: "moon.stars")
                .foregroundStyle(.secondary)
            Text(message)
                .font(AppTypography.rowMeta)
                .foregroundStyle(.secondary)
                .textSelection(.enabled)
            Spacer()
            Button("關閉") {
                viewModel.setSleepAfterCompletion(false)
            }
            .buttonStyle(.borderless)
            .font(.caption)
        }
    }

    private var sleepCheckbox: some View {
        Toggle(
            "完成後讓電腦休眠",
            isOn: Binding(
                get: { queueSleep.isEnabled },
                set: viewModel.setSleepAfterCompletion
            )
        )
        .toggleStyle(.checkbox)
        .font(.caption)
        .help("僅本次有效；佇列全部無缺口成功完成後自動休眠，若有失敗、缺口或暫停則不會休眠")
    }

    @ViewBuilder
    private var splitQueuedAction: some View {
        let splittable = scheduler.splittableQueuedJobs
        if let job = splittable.first,
           splittable.count == 1
        {
            Button {
                scheduler.splitQueuedAudioFileInHalf(job.id)
            } label: {
                Label("切分再依序轉", systemImage: "scissors")
            }
            .buttonStyle(.bordered)
            .controlSize(scheduler.hasActiveJob ? .regular : .large)
            .disabled(!viewModel.canPrepareAndStartQueuedWork)
            .help("把已加入佇列的錄音切成前後兩段；第一段先處理，第二段排在後面")
        } else if !splittable.isEmpty {
            Menu {
                ForEach(splittable) { job in
                    Button {
                        scheduler.splitQueuedAudioFileInHalf(job.id)
                    } label: {
                        Label(job.displayName, systemImage: "scissors")
                    }
                }
            } label: {
                Label("切分再依序轉", systemImage: "scissors")
            }
            .buttonStyle(.bordered)
            .controlSize(scheduler.hasActiveJob ? .regular : .large)
            .disabled(!viewModel.canPrepareAndStartQueuedWork)
            .help("選擇已加入佇列的錄音，切成前後兩段並依序處理")
        }
    }
}
