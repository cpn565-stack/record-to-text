import AppKit
import RecordToTextCore
import SwiftUI

struct JobRowView: View {
    private enum SecondaryAction: Hashable {
        case quickLook
        case openText
    }
    let job: TranscriptionJob
    @ObservedObject var viewModel: AppViewModel
    @ObservedObject private var scheduler: QueueSchedulerController
    @ObservedObject private var recovery: RecoveryCleanupController
    @Binding var isLogExpanded: Bool
    var queuePosition: Int? = nil
    var isPrimaryCompleted: Bool = false
    var isPrimaryAttention: Bool = false
    var isCompletionHighlighted: Bool = false
    var onQuickLook: ((URL) -> Void)? = nil
    var onOutputAvailabilityResolved: ((UUID, Bool) -> Void)? = nil

    init(
        job: TranscriptionJob,
        viewModel: AppViewModel,
        isLogExpanded: Binding<Bool>,
        queuePosition: Int? = nil,
        isPrimaryCompleted: Bool = false,
        isPrimaryAttention: Bool = false,
        isCompletionHighlighted: Bool = false,
        onQuickLook: ((URL) -> Void)? = nil,
        onOutputAvailabilityResolved: ((UUID, Bool) -> Void)? = nil
    ) {
        self.job = job
        self.viewModel = viewModel
        self.scheduler = viewModel.queueScheduler
        self.recovery = viewModel.recoveryCleanup
        self._isLogExpanded = isLogExpanded
        self.queuePosition = queuePosition
        self.isPrimaryCompleted = isPrimaryCompleted
        self.isPrimaryAttention = isPrimaryAttention
        self.isCompletionHighlighted = isCompletionHighlighted
        self.onQuickLook = onQuickLook
        self.onOutputAvailabilityResolved = onOutputAvailabilityResolved
    }

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.accessibilityVoiceOverEnabled) private var voiceOverEnabled
    @Environment(\.openSettings) private var openSettings

    @FocusState private var focusedSecondaryAction: SecondaryAction?
    @State private var isDeleteRecoveryPresented = false
    @State private var isDeleteJobPresented = false
    @State private var isPromptPresented = false
    @State private var isDetailsExpanded = false
    @State private var isFailureDetailsExpanded = false
    @State private var isHovered = false
    @State private var completionBounceTrigger = 0

    // Cached disk/checkpoint checks — never query FileManager inside `body`.
    @State private var fileStatus: RecentJobFileStatus = .available
    @State private var sourceIsAvailable = false
    @State private var outputIsAvailable = false
    @State private var outputAvailabilityKnown = false
    @State private var cloudResumeIsAvailable = false
    @State private var localQwenResumeIsAvailable = false
    @State private var diskCheckTask: Task<Void, Never>?
    @State private var previewTask: Task<Void, Never>?

    private var isRunningJob: Bool {
        (job.id == scheduler.activeJobID && !job.stage.isTerminal)
            || (!job.stage.isTerminal && job.stage != .queued)
    }

    private var hasLogsOrDiagnostics: Bool {
        !job.logLines.isEmpty || job.cloudDiagnostics != nil
    }

    private var isOutputUnavailable: Bool {
        job.stage == .completed && (fileStatus == .outputMissing || fileStatus == .sourceAndOutputMissing)
    }

    private var completedActionDescriptor: CompletedRowActionDescriptor {
        let descriptor = RowActionVisibility.resolveCompletedRowActions(
            isOutputUnavailable: isOutputUnavailable,
            isPrimaryCompleted: isPrimaryCompleted,
            outputIsAvailable: outputIsAvailable,
            isHovered: isHovered,
            isFocused: focusedSecondaryAction != nil,
            assistiveAccessActive: voiceOverEnabled || NSApplication.shared.isFullKeyboardAccessEnabled
        )
        return HistoryCompletedActionPolicy.resolve(
            base: descriptor,
            completeness: job.resolvedOutputCompleteness,
            hasTimestampNotice: job.cloudDiagnostics?.timestampNotice != nil,
            allowsProminentOutput: viewModel.workspacePresentation.allowsProminentCompletedOutput
        )
    }

    var body: some View {
        rowSurface
            .overlay(alignment: .leading) {
                ZStack(alignment: .leading) {
                    if isRunningJob {
                        Capsule()
                            .fill(AppColors.accent)
                            .frame(width: 3)
                            .padding(.vertical, 10)
                            .padding(.leading, 2)
                            .transition(
                                AppMotion.transition(
                                    .scale(scale: 0.35, anchor: .leading).combined(with: .opacity),
                                    reduceMotion: reduceMotion
                                )
                            )
                    }
                }
                .frame(maxHeight: .infinity, alignment: .leading)
                .allowsHitTesting(false)
            }
            .animation(AppMotion.resolved(AppMotion.layout, reduceMotion: reduceMotion), value: isRunningJob)
            .animation(
                AppMotion.resolved(
                    isCompletionHighlighted ? AppMotion.celebrate : AppMotion.highlightSettle,
                    reduceMotion: reduceMotion
                ),
                value: isCompletionHighlighted
            )
            .onHover { isHovered = $0 }
            .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
                refreshCachedState()
            }
            .contextMenu {
                contextMenuItems
            }
            .sheet(isPresented: $isPromptPresented) {
                PromptPreviewView(
                    prompt: viewModel.promptPreview(for: job.snapshot),
                    termCount: job.snapshot.terms.count,
                    isJobSnapshot: true
                )
                .tint(AppColors.accent)
            }
            .confirmationDialog(
                "刪除這筆工作的復原資料？",
                isPresented: $isDeleteRecoveryPresented,
                titleVisibility: .visible
            ) {
                Button("刪除復原資料", role: .destructive) {
                    recovery.deleteRecovery(for: job)
                }
                Button("取消", role: .cancel) { recovery.discardDirectoryPreview() }
            } message: {
                Text("這個目錄中的部分稿及續跑資料將永久刪除。原始錄音和正式稿會保留。")
            }
            .confirmationDialog(
                "從列表刪除這筆工作？",
                isPresented: $isDeleteJobPresented,
                titleVisibility: .visible
            ) {
                Button("刪除", role: .destructive) {
                    recovery.removeFinishedJob(job.id)
                }
                Button("取消", role: .cancel) {}
            } message: {
                Text("只會從佇列／最近工作移除紀錄，不會刪除原始錄音或已輸出的文字檔。")
            }
    }

    @ViewBuilder
    private var rowSurface: some View {
        if job.stage.isTerminal && !job.isCloudRecoveryPaused {
            rowContent.modifier(HistoryRowSurface(
                isHighlighted: isCompletionHighlighted,
                isHovered: isHovered || focusedSecondaryAction != nil
            ))
        } else if job.stage == .queued {
            rowContent.modifier(HistoryRowSurface(isHighlighted: false, isHovered: isHovered))
        } else if job.isCloudRecoveryPaused && !isPrimaryAttention {
            rowContent.modifier(HistoryRowSurface(isHighlighted: false, isHovered: isHovered))
        } else {
            rowContent
                .padding(.horizontal, AppSpacing.md)
                .padding(.vertical, AppSpacing.md)
                .appCardSurface(
                    radius: AppRadius.card,
                    fill: rowBackground,
                    borderColor: rowBorderColor,
                    borderWidth: isCompletionHighlighted ? 1.5 : 1
                )
        }
    }

    private var rowBackground: Color {
        if isCompletionHighlighted {
            return AppColors.success.opacity(0.08)
        }
        if isRunningJob {
            return AppColors.accent.opacity(AppColors.activeRowTintOpacity)
        }
        if job.isCloudRecoveryPaused {
            return AppColors.warning.opacity(AppColors.activeRowTintOpacity)
        }
        return AppColors.cardBackground
    }

    private var rowBorderColor: Color? {
        if isCompletionHighlighted {
            return AppColors.success.opacity(0.60)
        }
        return nil
    }

    private var rowContent: some View {
        VStack(alignment: .leading, spacing: AppSpacing.sm) {
            headerRow

            if isRunningJob {
                ActiveJobProgressView(job: job, viewModel: viewModel)
            }

            if job.stage == .completed {
                completedWarningsCallout
            } else if job.stage.isTerminal || job.isCloudRecoveryPaused {
                terminalFailureOrRecoveryCallout
            }

            if isDetailsExpanded {
                if job.stage == .queued {
                    Text(job.queuedEngineStatus(activeJobID: scheduler.activeJobID, settings: viewModel.settings))
                }
                HistoryRowDetails(presentation: HistoryRowPresentation(job: job))
                    .transition(AppMotion.transition(.opacity, reduceMotion: reduceMotion))
            }

            logAndDiagnosticsSection
        }
        .onAppear(perform: refreshCachedState)
        .onDisappear {
            diskCheckTask?.cancel()
            previewTask?.cancel()
        }
        .onChange(of: job.stage) { oldStage, newStage in
            if oldStage != .completed,
               newStage == .completed,
               job.resolvedOutputCompleteness != .hasGaps,
               !isOutputUnavailable,
               !reduceMotion
            {
                completionBounceTrigger += 1
            }
            refreshCachedState()
        }
        .onChange(of: job.outputPath) { _, _ in refreshCachedState() }
        .onChange(of: job.failure) { _, _ in refreshCachedState() }
        .task(id: job.failure) {
            guard job.snapshot.backendType != .localQwen else {
                AppMotion.performWithoutAnimation {
                    cloudResumeIsAvailable = false
                }
                return
            }
            let available = await viewModel.cloudResumeAvailability(job)
            guard !Task.isCancelled else { return }
            AppMotion.performWithoutAnimation {
                cloudResumeIsAvailable = available
            }
        }
    }

    // MARK: - Header & Metadata

    @ViewBuilder
    private var headerRow: some View {
        if job.stage.isTerminal && !job.isCloudRecoveryPaused {
            let presentation = HistoryRowPresentation(job: job)
            HistoryRowHeader(
                presentation: presentation,
                statusText: isOutputUnavailable ? "文字檔已移除或搬移"
                    : (job.stage == .completed && !outputAvailabilityKnown ? "確認文字檔中…"
                        : fileStatus == .sourceMissing ? presentation.status + " · 原始錄音已移除" : presentation.status),
                statusColor: statusColor,
                isUnavailable: isOutputUnavailable,
                icon: { statusIconView },
                actions: { HStack(spacing: AppSpacing.sm) { actionButtons } }
            )
        } else {
            taskHeaderRow
        }
    }

    private var taskHeaderRow: some View {
        HStack(alignment: isOutputUnavailable ? .center : .top, spacing: AppSpacing.md) {
            statusIconView
                .frame(width: 22, height: 22)

            VStack(alignment: .leading, spacing: 4) {
                Text(job.displayName)
                    .font(isRunningJob || job.isCloudRecoveryPaused ? AppTypography.activeJobTitle : AppTypography.rowTitle)
                    .foregroundStyle(isOutputUnavailable ? .secondary : .primary)
                    .lineLimit(isRunningJob || job.isCloudRecoveryPaused ? 2 : 1)
                    .truncationMode(.middle)
                    .layoutPriority(1)
                    .help(job.displayName)

                metadataLine
            }

            Spacer(minLength: AppSpacing.sm)

            HStack(spacing: AppSpacing.sm) {
                if job.id == scheduler.activeJobID {
                    JobElapsedView(startedAt: job.startedAt)
                }
                actionButtons
            }
            .fixedSize()
        }
    }

    @ViewBuilder
    private var statusIconView: some View {
        let base = Image(systemName: statusSymbol)
            .font(.system(size: 17, weight: .semibold))
            .foregroundStyle(statusColor)
            .contentTransition(reduceMotion ? .identity : .symbolEffect(.replace))
            .symbolEffect(.bounce, value: completionBounceTrigger)

        if isRunningJob && statusSymbol == "waveform.circle.fill" {
            base.symbolEffect(.variableColor.iterative, isActive: !reduceMotion)
        } else {
            base
        }
    }

    private var metadataLine: some View {
        let backendAndModel = JobModelDisplayHelper.displayBackendAndModel(for: job)
        let text: String
        if job.id == scheduler.activeJobID && viewModel.workspacePresentation.isCancelling {
            text = "正在取消…已保留的內容不會受影響"
        } else if job.stage == .queued {
            text = queuedMetadataString(backendAndModel: backendAndModel)
        } else if isRunningJob {
            text = runningMetadataString(backendAndModel: backendAndModel)
        } else {
            text = terminalStatusLabel + " · " + backendAndModel
        }
        return Text(text)
            .font(.system(size: 12))
            .foregroundStyle(.secondary)
            .lineLimit(2)
            .fixedSize(horizontal: false, vertical: true)
            .help(JobModelDisplayHelper.fallbackTooltip(for: job) ?? text)
    }

    private func queuedMetadataString(backendAndModel: String) -> String {
        let followsSelection = job.followsQueuedEngine(activeJobID: scheduler.activeJobID)
            && job.matchesCurrentEngine(viewModel.settings)
        let position = queuePosition.map { "第 \($0) 筆等待" } ?? "等待中"
        var parts = [position, job.queuedEngineStatus(activeJobID: scheduler.activeJobID, settings: viewModel.settings)]
        if !followsSelection { parts.append(backendAndModel) }
        if !followsSelection, let thinking = JobModelDisplayHelper.thinkingBadgeText(for: job.snapshot) {
            parts.append(thinking)
        }
        if job.resumeFromRecoveryDirectory != nil {
            parts.append("檢查點續跑")
        }
        return parts.joined(separator: " · ")
    }

    private func runningMetadataString(backendAndModel: String) -> String {
        var parts = [backendAndModel]
        if let glossary = job.snapshot.glossaryName, !glossary.isEmpty {
            parts.append("詞庫：\(glossary)")
        }
        if job.resumeFromRecoveryDirectory != nil {
            parts.append("檢查點續跑")
        }
        return parts.joined(separator: " · ")
    }

    private var terminalStatusLabel: String {
        JobFailurePresentation.pausedTitle(for: job) ?? job.statusWithCompletionTime()
    }

    // MARK: - Completed Output & Warning Callouts

    @ViewBuilder
    private var completedWarningsCallout: some View {
        let gapMessage = job.failure?.userMessage
        let timestampNotice = job.cloudDiagnostics?.timestampNotice
        let hasWarnings = gapMessage != nil || timestampNotice != nil

        if hasWarnings {
            InlineCallout(color: AppColors.warning) {
                VStack(alignment: .leading, spacing: AppSpacing.xs) {
                    if let gapMessage {
                        let gaps = job.cloudDiagnostics?.segments.filter { $0.outcome == .blocked } ?? []
                        if let first = gaps.first {
                            Text(String(format: "含 %d 處缺口 · 第一處 %02d:%02d–%02d:%02d", gaps.count,
                                        Int(first.startSeconds) / 60, Int(first.startSeconds) % 60,
                                        Int(first.endSeconds) / 60, Int(first.endSeconds) % 60))
                        }
                        Text(gapMessage)
                            .font(.system(size: 12))
                            .foregroundStyle(.primary)
                    }
                    if let timestampNotice {
                        Text(timestampNotice)
                            .font(.system(size: 12))
                            .foregroundStyle(.primary)
                    }
                }
            }
        }
    }

    // MARK: - Failed / Cancelled / Interrupted Callouts

    @ViewBuilder
    private var terminalFailureOrRecoveryCallout: some View {
        let hasResultUnknown = job.networkRecovery?.resultUnknown == true
            || job.serviceRecovery?.resultUnknown == true

        if job.failure != nil || hasResultUnknown {
            let calloutColor = job.stage == .failed ? AppColors.danger : AppColors.warning
            InlineCallout(color: calloutColor) {
                VStack(alignment: .leading, spacing: AppSpacing.xs) {
                    if let failure = job.failure {
                        let presentation = JobFailurePresentation.resolve(failure: failure, backend: job.snapshot.backendType)
                        Text(presentation.title)
                            .font(.system(size: 12, weight: .medium))
                            .foregroundStyle(.primary)
                        if let guidance = presentation.guidance {
                            Text(guidance)
                                .font(.system(size: 12))
                                .foregroundStyle(.secondary)
                        }
                        if let action = presentation.action {
                            if action == .environmentCheck && viewModel.settings.backendType == job.snapshot.backendType {
                                Button("環境檢查…") {
                                    viewModel.refreshEnvironment()
                                    viewModel.isEnvironmentPresented = true
                                }
                                    .buttonStyle(.link)
                                    .font(.system(size: 12))
                            } else {
                                Button("開啟設定…") { openSettings() }
                                    .buttonStyle(.link)
                                    .font(.system(size: 12))
                            }
                        }
                        if presentation.title != failure.userMessage || failure.cloudDiagnostic != nil {
                            DisclosureGroup("原始錯誤說明", isExpanded: $isFailureDetailsExpanded) {
                                VStack(alignment: .leading, spacing: 4) {
                                    Text(failure.userMessage)
                                    if let diagnostic = failure.cloudDiagnostic {
                                        Text(diagnostic.debugSummary).font(.system(size: 12, design: .monospaced))
                                    }
                                }
                                .textSelection(.enabled)
                                .frame(maxWidth: .infinity, alignment: .leading)
                            }
                            .font(.system(size: 12))
                            .foregroundStyle(.secondary)
                        }
                    }
                    if job.isCloudRecoveryPaused {
                        let done = job.networkRecovery?.completedSegmentCount ?? job.serviceRecovery?.completedSegmentCount ?? 0
                        let noneSaved = job.snapshot.backendType == .openAI && done == 0
                            && job.unverifiedCheckpoint != true && job.networkRecovery?.stopReason != .appRestarted
                        Text(cloudResumeIsAvailable
                             ? "已核對 \(done) 段 · 只重送未完成區間"
                             : noneSaved ? "尚未保存任何片段。確認重試後會從頭轉錄。"
                             : "尚未核對可用片段，請檢查復原內容或另建工作。")
                            .font(.callout.weight(.medium))
                        if !hasResultUnknown { Text("前次結果已知").font(.caption) }
                    }
                    if hasResultUnknown {
                        Text("先前請求結果未知，重送未完成片段可能再次計費。")
                            .font(.system(size: 12))
                            .foregroundStyle(.secondary)
                    }
                    if job.failure?.partialTranscriptPath != nil {
                        Text("轉錄未完成，已保留部分內容。")
                            .font(.system(size: 12))
                            .foregroundStyle(.secondary)
                        Button("打開未完成稿") {
                            viewModel.openPartialTranscript(for: job)
                        }
                        .buttonStyle(.link)
                        .font(.system(size: 12))
                    }
                }
            }
        }
    }

    // MARK: - Logs & Diagnostics

    @ViewBuilder
    private var logAndDiagnosticsSection: some View {
        let panelTransition = AppMotion.transition(
            .appBlurScale(radius: 4, scale: 0.985, yOffset: -4),
            reduceMotion: reduceMotion
        )
        if hasLogsOrDiagnostics {
            if job.stage == .completed {
                // Completed rows omit noisy summary text unless explicitly expanded via `⋯`.
                if isLogExpanded {
                    VStack(alignment: .leading, spacing: 6) {
                        logHeaderControls
                        expandedDebugPanel
                    }
                    .transition(panelTransition)
                    .clipped()
                }
            } else if job.stage != .queued || isLogExpanded {
                VStack(alignment: .leading, spacing: 6) {
                    if isRunningJob, let status = JobDebugClipboard.statusSummary(from: job.logLines) {
                        ZStack(alignment: .leading) {
                            Text(status)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .lineLimit(3)
                                .id(status)
                                .transition(
                                    AppMotion.transition(
                                        .appBlurScale(radius: 3, scale: 0.99),
                                        reduceMotion: reduceMotion
                                    )
                                )
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .animation(
                            AppMotion.resolved(AppMotion.snappy, reduceMotion: reduceMotion),
                            value: status
                        )
                    }

                    logHeaderControls

                    if isLogExpanded {
                        expandedDebugPanel
                            .transition(panelTransition)
                    }
                }
                .clipped()
            }
        }
    }

    private var logHeaderControls: some View {
        Button {
            toggleLogExpansion()
        } label: {
            HStack(spacing: AppSpacing.xs) {
                Image(systemName: "chevron.right")
                    .font(.caption2.weight(.semibold))
                    .rotationEffect(.degrees(isLogExpanded ? 90 : 0))
                Text(
                    JobDebugClipboard.logToggleTitle(
                        isExpanded: isLogExpanded,
                        lineCount: job.logLines.count,
                        hasDiagnostics: job.cloudDiagnostics != nil
                    )
                )
                .contentTransition(reduceMotion ? .identity : .numericText())
                .animation(
                    AppMotion.resolved(AppMotion.snappy, reduceMotion: reduceMotion),
                    value: job.logLines.count
                )
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .font(.caption)
        .foregroundStyle(.secondary)
        .help(isLogExpanded ? "收合執行日誌與分段診斷" : "在畫面上展開查看完整執行日誌與分段診斷")
        .accessibilityLabel(isLogExpanded ? "收合日誌" : "展開日誌")
    }

    private var expandedDebugPanel: some View {
        let isDev = viewModel.settings.developerMode
        return ExpandableDebugTextPanel(
            text: JobDebugClipboard.expandedContent(for: job),
            showJumpToLatest: job.logLines.count > 4,
            developerJobID: isDev ? job.id : nil,
            developerBadges: isDev ? JobDebugClipboard.developerBadges(for: job) : []
        )
        .padding(.top, 2)
    }

    private func toggleLogExpansion() {
        AppMotion.perform(AppMotion.layout, reduceMotion: reduceMotion) {
            isLogExpanded.toggle()
        }
    }

    // MARK: - Explicit Action Buttons & Overflow Menu

    @ViewBuilder
    private var actionButtons: some View {
        if job.id == scheduler.activeJobID && !job.stage.isTerminal {
            EmptyView()
        } else if job.stage == .queued {
            if scheduler.splittableQueuedJobs.contains(where: { $0.id == job.id }) {
                Button("切分") { scheduler.splitQueuedAudioFileInHalf(job.id, autoStart: false) }
                    .disabled(!viewModel.canPrepareQueuedWork)
                    .help("切成前後兩份，保留待轉")
            }
            RowOverflowMenu(help: "更多佇列操作") {
                if job.keepQueuedEngine == true {
                    Button("改用 " + JobModelDisplayHelper.currentEngineSummary(viewModel.settings) + "（含音訊、詞彙及背景，雲端可能計費）") {
                        viewModel.applyCurrentEngine(job.id)
                    }
                }
                if scheduler.splittableQueuedJobs.contains(where: { $0.id == job.id }) {
                    Button {
                        scheduler.splitQueuedAudioFileInHalf(job.id, autoStart: false)
                    } label: {
                        Label("切成前後兩段（保留待轉）", systemImage: "scissors")
                    }
                    .disabled(!viewModel.canPrepareQueuedWork)
                }
                detailsMenuItem
                Button { isPromptPresented = true } label: {
                    Label("檢視轉錄提示", systemImage: "doc.text.magnifyingglass")
                }
            }

            Button {
                viewModel.removeQueuedJob(job.id)
            } label: {
                Image(systemName: "xmark")
                    .frame(minWidth: AppControlMetrics.minimumHitTarget, minHeight: AppControlMetrics.minimumHitTarget)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.borderless)
            .foregroundStyle(.secondary)
            .help("從佇列移除")
            .accessibilityLabel("從佇列移除")
        } else if job.stage == .completed {
            let descriptor = completedActionDescriptor
            if !descriptor.showsUnavailableBadge {
                let revealed = descriptor.revealsSecondaryActions

                HStack(spacing: AppSpacing.sm) {
                    TranscriptQuickLookButton(
                        outputPath: job.outputPath,
                        isOutputAvailable: descriptor.isOpenButtonEnabled,
                        isAvailabilityKnown: outputAvailabilityKnown
                    ) { url in
                        requestQuickLook(url)
                    }
                    .focused($focusedSecondaryAction, equals: .quickLook)

                    if descriptor.usesProminentOpenButton {
                        Button {
                            viewModel.read(RecentJobSummary(job: job))
                        } label: {
                            Text("閱讀逐字稿").frame(minHeight: AppControlMetrics.minimumHitTarget)
                        }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.small)
                        .focused($focusedSecondaryAction, equals: .openText)
                    } else {
                        Button {
                            viewModel.read(RecentJobSummary(job: job))
                        } label: {
                            Text("閱讀逐字稿").frame(minHeight: AppControlMetrics.minimumHitTarget)
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                        .disabled(!descriptor.isOpenButtonEnabled)
                        .focused($focusedSecondaryAction, equals: .openText)
                    }
                }
                .opacity(revealed ? 1 : 0)
                .scaleEffect(revealed || reduceMotion ? 1.0 : 0.96, anchor: .trailing)
                .allowsHitTesting(revealed)
                .animation(AppMotion.resolved(AppMotion.snappy, reduceMotion: reduceMotion), value: revealed)

            }

            // Gap recovery depends on the preserved checkpoint/source, not on
            // whether a previously generated TXT still exists.
            if job.hasPendingGapRecovery && job.snapshot.backendType != .localQwen {
                gapRecoveryButton
                    .buttonStyle(.bordered)
                    .controlSize(.small)
            }

            completedOverflowMenu
                .preference(
                    key: CompletedRowActionPreferenceKey.self,
                    value: [job.id: descriptor]
                )
        } else if job.stage == .failed || job.stage == .cancelled || job.stage == .interrupted {
            terminalPrimaryRetryButton
                .modifier(AttentionActionStyle(isProminent: isPrimaryAttention && !scheduler.hasActiveJob))

            if job.isCloudRecoveryPaused {
                Button("取消工作") {
                    viewModel.cancelNetworkPausedJob(job.id)
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
            }

            terminalOverflowMenu
        }
    }

    @ViewBuilder
    private var terminalPrimaryRetryButton: some View {
        if job.snapshot.backendType != .localQwen {
            let resendStatus = viewModel.cloudResendStatus(job.id)
            Button {
                viewModel.resendCloudJob(job.id)
            } label: {
                Label(
                    resendStatus ?? (cloudResumeIsAvailable ? "重送未完成片段" : "重試"),
                    systemImage: "arrow.clockwise"
                )
            }
            .controlSize(.small)
            .disabled(!viewModel.canPrepareQueuedWork || resendStatus != nil)
        } else if localQwenResumeIsAvailable {
            let resumeStatus = viewModel.localResumeStatus(job.id)
            Button {
                viewModel.resumeLocalQwenJobFromCheckpoint(job.id)
            } label: {
                Label(resumeStatus ?? "從檢查點續跑", systemImage: "arrow.clockwise")
            }
            .controlSize(.small)
            .disabled(!viewModel.canPrepareAndStartQueuedWork || resumeStatus != nil
                || recovery.isRecoveryDirectoryInUse(for: job))
        } else {
            Button {
                viewModel.retryJob(job.id)
            } label: {
                Label("重試", systemImage: "arrow.clockwise")
            }
            .controlSize(.small)
        }
    }

    private var completedOverflowMenu: some View {
        RowOverflowMenu {
            completedMenuItems
        }
    }

    private var gapRecoveryButton: some View {
        let resendStatus = viewModel.cloudResendStatus(job.id)
        return Button(resendStatus ?? (cloudResumeIsAvailable ? "重送未完成片段" : "重新送出")) {
            viewModel.resendCloudJob(job.id)
        }
        .disabled(!viewModel.canPrepareQueuedWork || resendStatus != nil)
    }

    @ViewBuilder
    private var completedMenuItems: some View {
        if job.stage == .completed && outputIsAvailable {
            Button("閱讀逐字稿") { viewModel.read(RecentJobSummary(job: job)) }
        }
        TranscriptOutputMenuItems(
            isAvailable: outputIsAvailable,
            onQuickLook: { if let path = job.outputPath { requestQuickLook(URL(fileURLWithPath: path)) } },
            onOpen: { viewModel.openOutput(for: job) },
            onReveal: { viewModel.revealOutput(for: job) }
        )

        if job.hasPendingGapRecovery && job.snapshot.backendType != .localQwen {
            gapRecoveryButton
            terminalRetryMenuItems(includeHeaderPrimary: true)
        }

        detailsMenuItem

        if hasLogsOrDiagnostics {
            Button {
                toggleLogExpansion()
            } label: {
                Label(
                    isLogExpanded ? "收合日誌／診斷" : "展開日誌／診斷",
                    systemImage: "text.alignleft"
                )
            }

            Button {
                JobDebugClipboard.copy(job)
            } label: {
                Label("複製除錯資訊", systemImage: "doc.on.doc")
            }
        }

        Button {
            isPromptPresented = true
        } label: {
            Label("檢視轉錄提示", systemImage: "doc.text.magnifyingglass")
        }

        if sourceIsAvailable {
            Button {
                viewModel.retryJob(job.id, usingCurrentSettings: true)
            } label: {
                Label("用目前設定建立新工作", systemImage: "plus.circle")
            }
        }

        recoveryMenuSection

        Divider()

        Button(role: .destructive) {
            isDeleteJobPresented = true
        } label: {
            Label("從列表刪除", systemImage: "trash")
        }
    }


    private var detailsMenuItem: some View {
        Button {
            AppMotion.perform(AppMotion.layout, reduceMotion: reduceMotion) {
                isDetailsExpanded.toggle()
            }
        } label: {
            Label(isDetailsExpanded ? "收合工作資訊" : "展開工作資訊", systemImage: "info.circle")
        }
        .accessibilityValue(isDetailsExpanded ? "已展開" : "已收合")
    }

    private var cloudJobDiffersFromCurrentCloudSettings: Bool {
        guard job.snapshot.backendType != .localQwen,
              viewModel.settings.backendType != .localQwen
        else {
            return false
        }
        if job.snapshot.backendType != viewModel.settings.backendType {
            return true
        }
        if job.snapshot.backendType == .openAI {
            return job.snapshot.openAI.mode != viewModel.settings.openAI.mode
        }
        if job.snapshot.requestedModelID != viewModel.settings.selectedGeminiModelID {
            return true
        }
        let jobThinking = GeminiGenerationConfig.resolvedThinkingLevel(
            job.snapshot.geminiThinkingLevel,
            modelID: job.snapshot.requestedModelID
        )
        if jobThinking != viewModel.settings.geminiThinkingLevel {
            return true
        }
        if viewModel.settings.backendType == .vertexAI {
            let jobProject = job.snapshot.vertexAIProjectID?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let currentProject = viewModel.settings.vertexAIProjectID?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            if job.snapshot.vertexAILocation != viewModel.settings.vertexAILocation || jobProject != currentProject {
                return true
            }
        }
        return false
    }

    private var originalCloudEngineLabel: String {
        "\(JobModelDisplayHelper.shortBackendName(job.snapshot.backendType)) · \(JobModelDisplayHelper.shortModelName(modelID: job.snapshot.requestedModelID, backend: job.snapshot.backendType))"
    }

    enum TerminalRetryAction: Equatable, Hashable {
        case resumeLocalCheckpoint      // 從檢查點續跑
        case restartLocalFromScratch    // 用原工作設定從頭重試
        case retryLocal                 // 用原工作設定重試（沒有檢查點時）
        case resendWithCurrentCloud     // 改用目前雲端設定續跑／重試（…）
        case resendWithOriginalCloud    // 用原工作設定重試（…）
    }

    static func terminalRetryActions(
        isCloud: Bool,
        localResumeAvailable: Bool,
        differsFromCurrentCloud: Bool,
        includeHeaderPrimary: Bool
    ) -> [TerminalRetryAction] {
        if isCloud {
            if differsFromCurrentCloud {
                return [.resendWithCurrentCloud, .resendWithOriginalCloud]
            }
            return [.resendWithOriginalCloud]
        }
        if localResumeAvailable {
            return includeHeaderPrimary
                ? [.resumeLocalCheckpoint, .restartLocalFromScratch]
                : [.restartLocalFromScratch]
        }
        return includeHeaderPrimary ? [.retryLocal] : []
    }

    @ViewBuilder
    private func terminalRetryMenuItems(includeHeaderPrimary: Bool) -> some View {
        let actions = Self.terminalRetryActions(
            isCloud: job.snapshot.backendType != .localQwen,
            localResumeAvailable: localQwenResumeIsAvailable,
            differsFromCurrentCloud: cloudJobDiffersFromCurrentCloudSettings,
            includeHeaderPrimary: includeHeaderPrimary
        )

        ForEach(actions, id: \.self) { action in
            switch action {
            case .resumeLocalCheckpoint:
                let resumeStatus = viewModel.localResumeStatus(job.id)
                Button {
                    viewModel.resumeLocalQwenJobFromCheckpoint(job.id)
                } label: {
                    Label(resumeStatus ?? "從檢查點續跑", systemImage: "arrow.clockwise")
                }
                .disabled(!viewModel.canPrepareAndStartQueuedWork || resumeStatus != nil
                    || viewModel.isRecoveryDirectoryInUse(for: job))
            case .restartLocalFromScratch:
                Button {
                    viewModel.retryJob(job.id)
                } label: {
                    Label("用原工作設定從頭重試", systemImage: "arrow.clockwise")
                }
            case .retryLocal:
                Button {
                    viewModel.retryJob(job.id)
                } label: {
                    Label("用原工作設定重試", systemImage: "arrow.clockwise")
                }
            case .resendWithCurrentCloud:
                let resendStatus = viewModel.cloudResendStatus(job.id)
                let currentSummary = JobModelDisplayHelper.currentEngineWithThinkingSummary(viewModel.settings)
                Button {
                    viewModel.resendCloudJob(job.id, routeMode: .currentSettings)
                } label: {
                    Label("改用目前雲端設定續跑／重試（\(currentSummary)）", systemImage: "arrow.triangle.2.circlepath")
                }
                .disabled(!viewModel.canPrepareQueuedWork || resendStatus != nil)
            case .resendWithOriginalCloud:
                let resendStatus = viewModel.cloudResendStatus(job.id)
                let title = cloudJobDiffersFromCurrentCloudSettings
                    ? "用原工作設定重試（\(originalCloudEngineLabel)）"
                    : "用原工作設定重試"
                Button {
                    viewModel.resendCloudJob(job.id, routeMode: .preserveOriginal)
                } label: {
                    Label(title, systemImage: "arrow.clockwise")
                }
                .disabled(!viewModel.canPrepareQueuedWork || resendStatus != nil)
            }
        }
    }

    private var terminalOverflowMenu: some View {
        RowOverflowMenu {
            terminalRetryMenuItems(includeHeaderPrimary: false)
            terminalSharedMenuItems
        }
    }

    @ViewBuilder
    private var terminalSharedMenuItems: some View {
        detailsMenuItem
        if sourceIsAvailable {
            Button {
                viewModel.retryJob(job.id, usingCurrentSettings: true)
            } label: {
                Label("用目前設定建立新工作", systemImage: "plus.circle")
            }
        }

        Button {
            isPromptPresented = true
        } label: {
            Label("檢視轉錄提示", systemImage: "doc.text.magnifyingglass")
        }

        if hasLogsOrDiagnostics {
            Button {
                toggleLogExpansion()
            } label: {
                Label(
                    isLogExpanded ? "收合日誌／診斷" : "展開日誌／診斷",
                    systemImage: "text.alignleft"
                )
            }

            Button {
                JobDebugClipboard.copy(job)
            } label: {
                Label("複製除錯資訊", systemImage: "doc.on.doc")
            }
        }

        recoveryMenuSection

        Divider()

        Button(role: .destructive) {
            isDeleteJobPresented = true
        } label: {
            Label("從列表刪除", systemImage: "trash")
        }
    }


    @ViewBuilder
    private var recoveryMenuSection: some View {
        if job.failure?.recoveryDirectory != nil {
            Section("復原資料") {
                if job.failure?.partialTranscriptPath != nil {
                    Button {
                        viewModel.openPartialTranscript(for: job)
                    } label: {
                        Label("打開未完成稿", systemImage: "doc.text")
                    }
                }
                Button {
                    viewModel.revealRecovery(for: job)
                } label: {
                    Label("在 Finder 顯示復原資料", systemImage: "folder")
                }
                Button(role: .destructive) {
                    isDeleteRecoveryPresented = recovery.freezeRecovery(job)
                } label: {
                    Label("刪除保留資料…", systemImage: "trash.slash")
                }
                .disabled(recovery.isRecoveryDirectoryInUse(for: job))
            }
        }
    }

    @ViewBuilder
    private var contextMenuItems: some View {
        if job.stage == .completed {
            completedMenuItems
        } else if job.stage.isTerminal {
            terminalRetryMenuItems(includeHeaderPrimary: true)
            if job.isCloudRecoveryPaused {
                Button("取消工作") { viewModel.cancelNetworkPausedJob(job.id) }
            }
            terminalSharedMenuItems
        } else {
            detailsMenuItem
            Button("檢視轉錄提示") { isPromptPresented = true }
            if job.stage == .queued {
                if scheduler.splittableQueuedJobs.contains(where: { $0.id == job.id }) {
                    Button("切成前後兩段（保留待轉）") {
                        scheduler.splitQueuedAudioFileInHalf(job.id, autoStart: false)
                    }
                    .disabled(!viewModel.canPrepareQueuedWork)
                }
                Button("從佇列移除") { viewModel.removeQueuedJob(job.id) }
            }
        }
    }

    private func requestQuickLook(_ url: URL) {
        previewTask?.cancel()
        previewTask = Task { @MainActor in
            let result = await HistoryOutputResolver.resolve([HistoryOutputCandidate(id: job.id, path: url.path)])
            guard !Task.isCancelled else { return }
            let available = result.availableID == job.id
            AppMotion.performWithoutAnimation {
                outputAvailabilityKnown = true
                outputIsAvailable = available
                if !available { fileStatus = sourceIsAvailable ? .outputMissing : .sourceAndOutputMissing }
                onOutputAvailabilityResolved?(job.id, available)
            }
            if available {
                onQuickLook?(url)
            } else {
                viewModel.alert = UserFacingAlert(title: "無法預覽文字稿", message: "文字檔已移除或搬移，請確認輸出位置。")
            }
        }
    }

    // MARK: - Cached State & Status Styling

    private func refreshCachedState() {
        let jobID = job.id
        let sourcePath = job.sourcePath
        let outputPath = job.outputPath
        let stage = job.stage
        let backendType = job.snapshot.backendType
        let recoveryDirectory = job.failure?.recoveryDirectory

        diskCheckTask?.cancel()
        diskCheckTask = Task { @MainActor in
            let computed = await Task.detached(priority: .utility) { () -> (
                sourceExists: Bool,
                outExists: Bool,
                status: RecentJobFileStatus,
                localResume: Bool
            ) in
                let fm = FileManager()
                let sourceExists = fm.fileExists(atPath: sourcePath)
                let outExists: Bool
                let status: RecentJobFileStatus
                if stage == .completed {
                    outExists = outputPath.map(HistoryOutputResolver.isRegularFile) ?? false
                    switch (sourceExists, outExists) {
                    case (false, false):
                        status = .sourceAndOutputMissing
                    case (false, true):
                        status = .sourceMissing
                    case (true, false):
                        status = .outputMissing
                    case (true, true):
                        status = .available
                    }
                } else {
                    outExists = false
                    status = .available
                }

                let localResume: Bool
                if backendType == .localQwen,
                   stage == .failed || stage == .cancelled || stage == .interrupted,
                   let recoveryDirectory
                {
                    localResume = LocalCheckpointValidator.containsUsableCheckpointV2(
                        in: URL(fileURLWithPath: recoveryDirectory, isDirectory: true),
                        fileManager: fm
                    )
                } else {
                    localResume = false
                }
                return (sourceExists, outExists, status, localResume)
            }.value

            guard !Task.isCancelled else { return }
            AppMotion.performWithoutAnimation {
                sourceIsAvailable = computed.sourceExists
                outputIsAvailable = computed.outExists
                outputAvailabilityKnown = true
                fileStatus = computed.status
                localQwenResumeIsAvailable = computed.localResume
                if stage == .completed {
                    onOutputAvailabilityResolved?(jobID, computed.outExists)
                }
            }
        }
    }

    private var statusSymbol: String {
        if isRunningJob {
            if job.serviceRecovery?.state == .coolingDown || job.networkRecovery?.state == .waiting {
                return "pause.circle.fill"
            }
            if job.serviceRecovery?.state == .retrying || job.networkRecovery?.state == .retrying {
                return "arrow.clockwise.circle.fill"
            }
            return "waveform.circle.fill"
        }
        if job.isCloudRecoveryPaused {
            return "pause.circle.fill"
        }
        if job.stage == .completed {
            if isOutputUnavailable {
                return "questionmark.folder"
            }
            if job.resolvedOutputCompleteness == .hasGaps {
                return "exclamationmark.triangle.fill"
            }
            return "checkmark.circle.fill"
        }
        switch job.stage {
        case .queued:
            return "clock"
        case .failed:
            return "exclamationmark.circle.fill"
        case .interrupted:
            return "arrow.clockwise.circle.fill"
        case .cancelled:
            return "minus.circle.fill"
        default:
            return "waveform.circle.fill"
        }
    }

    private var statusColor: Color {
        if isRunningJob {
            if job.serviceRecovery?.state == .coolingDown
                || job.serviceRecovery?.state == .retrying
                || job.networkRecovery?.state == .waiting
                || job.networkRecovery?.state == .retrying
            {
                return AppColors.warning
            }
            return AppColors.accent
        }
        if job.isCloudRecoveryPaused {
            return AppColors.warning
        }
        if job.stage == .completed {
            if isOutputUnavailable {
                return AppColors.neutral
            }
            if job.resolvedOutputCompleteness == .hasGaps {
                return AppColors.warning
            }
            return AppColors.success
        }
        switch job.stage {
        case .queued, .cancelled:
            return AppColors.neutral
        case .failed:
            return AppColors.danger
        case .interrupted:
            return AppColors.warning
        default:
            return AppColors.accent
        }
    }
}
