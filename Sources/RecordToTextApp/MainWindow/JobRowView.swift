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
    @Binding var isLogExpanded: Bool
    var isPrimaryCompleted: Bool = false
    var isCompletionHighlighted: Bool = false
    var onQuickLook: ((URL) -> Void)? = nil
    var onOutputAvailabilityResolved: ((UUID, Bool) -> Void)? = nil

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.accessibilityVoiceOverEnabled) private var voiceOverEnabled

    @FocusState private var focusedSecondaryAction: SecondaryAction?
    @State private var isDeleteRecoveryPresented = false
    @State private var isDeleteJobPresented = false
    @State private var isPromptPresented = false
    @State private var isHovered = false
    @State private var completionBounceTrigger = 0

    // Cached disk/checkpoint checks — never query FileManager inside `body`.
    @State private var fileStatus: RecentJobFileStatus = .available
    @State private var sourceIsAvailable = false
    @State private var outputIsAvailable = false
    @State private var cloudResumeIsAvailable = false
    @State private var localQwenResumeIsAvailable = false
    @State private var diskCheckTask: Task<Void, Never>?

    private var isRunningJob: Bool {
        (job.id == viewModel.activeJobID && !job.stage.isTerminal)
            || (!job.stage.isTerminal && job.stage != .queued)
    }

    private var hasLogsOrDiagnostics: Bool {
        !job.logLines.isEmpty || job.cloudDiagnostics != nil
    }

    private var isOutputUnavailable: Bool {
        job.stage == .completed && (fileStatus == .outputMissing || fileStatus == .sourceAndOutputMissing)
    }

    private var completedActionDescriptor: CompletedRowActionDescriptor {
        RowActionVisibility.resolveCompletedRowActions(
            isOutputUnavailable: isOutputUnavailable,
            isPrimaryCompleted: isPrimaryCompleted,
            outputIsAvailable: outputIsAvailable,
            isHovered: isHovered,
            isFocused: focusedSecondaryAction != nil,
            assistiveAccessActive: voiceOverEnabled || NSApplication.shared.isFullKeyboardAccessEnabled
        )
    }

    private var completedExtras: [String] {
        var extras: [String] = []
        if let tokens = job.cloudTokenSummary, !tokens.isEmpty {
            extras.append(tokens)
        }
        if let glossary = job.snapshot.glossaryName, !glossary.isEmpty {
            extras.append("詞庫：\(glossary)")
        }
        return extras
    }

    var body: some View {
        rowContent
            .padding(.horizontal, AppSpacing.md)
            .padding(.vertical, isOutputUnavailable ? AppSpacing.sm : AppSpacing.md)
            .appCardSurface(
                radius: AppRadius.row,
                fill: rowBackground,
                borderColor: rowBorderColor,
                borderWidth: isCompletionHighlighted ? 1.5 : 1
            )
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
                    viewModel.deleteRecovery(for: job)
                }
                Button("取消", role: .cancel) {}
            } message: {
                Text("只會刪除 record-to-text 管理的復原資料，不會刪除原始錄音或文字稿。")
            }
            .confirmationDialog(
                "從列表刪除這筆工作？",
                isPresented: $isDeleteJobPresented,
                titleVisibility: .visible
            ) {
                Button("刪除", role: .destructive) {
                    viewModel.removeFinishedJob(job.id)
                }
                Button("取消", role: .cancel) {}
            } message: {
                Text("只會從佇列／最近工作移除紀錄，不會刪除原始錄音或已輸出的文字檔。")
            }
    }

    private var rowBackground: Color {
        if isCompletionHighlighted {
            return AppColors.success.opacity(0.08)
        }
        if isRunningJob {
            return AppColors.accent.opacity(AppColors.activeRowTintOpacity)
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
                if !isOutputUnavailable {
                    completedOutputLine
                    completedWarningsCallout
                }
            } else if job.stage.isTerminal || job.isCloudRecoveryPaused {
                terminalFailureOrRecoveryCallout
            }

            logAndDiagnosticsSection
        }
        .onAppear(perform: refreshCachedState)
        .onDisappear { diskCheckTask?.cancel() }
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

    private var headerRow: some View {
        HStack(alignment: isOutputUnavailable ? .center : .top, spacing: AppSpacing.md) {
            statusIconView
                .frame(width: 22, height: 22)

            VStack(alignment: .leading, spacing: 4) {
                Text(job.displayName)
                    .font(AppTypography.rowTitle)
                    .foregroundStyle(isOutputUnavailable ? .secondary : .primary)
                    .lineLimit(1)
                    .truncationMode(.middle)

                metadataLine
            }

            Spacer(minLength: AppSpacing.sm)

            HStack(spacing: AppSpacing.sm) {
                if job.id == viewModel.activeJobID {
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

    @ViewBuilder
    private var metadataLine: some View {
        let backendAndModel = JobModelDisplayHelper.displayBackendAndModel(for: job)
        let fallbackHelp = JobModelDisplayHelper.fallbackTooltip(for: job)

        if job.stage == .queued {
            Text(queuedMetadataString(backendAndModel: backendAndModel))
                .font(.caption)
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .truncationMode(.tail)
        } else if isRunningJob {
            Text(runningMetadataString(backendAndModel: backendAndModel))
                .font(.caption)
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .truncationMode(.tail)
                .help(fallbackHelp ?? "")
        } else if isOutputUnavailable {
            HStack(spacing: 0) {
                StatusBadge(
                    text: fileStatus == .outputMissing ? "文字檔已移除" : "檔案已移除",
                    color: AppColors.neutral
                )
                Text(" " + unavailableMetadataSummary(backendAndModel: backendAndModel))
                    .font(.caption)
                    .foregroundStyle(.tertiary)
                    .lineLimit(1)
                    .truncationMode(.tail)
            }
            .help(fallbackHelp ?? "")
        } else if job.stage == .completed {
            HStack(spacing: 0) {
                Text(job.statusWithCompletionTime())
                    .foregroundStyle(statusColor)
                    .fontWeight(.medium)
                Text(completedTrailingMetadata(backendAndModel: backendAndModel))
                    .foregroundStyle(.secondary)
            }
            .font(.caption)
            .lineLimit(1)
            .truncationMode(.tail)
            .help(fallbackHelp ?? "")
        } else {
            HStack(spacing: 0) {
                Text(terminalStatusLabel)
                    .foregroundStyle(statusColor)
                    .fontWeight(.medium)
                Text(nonCompletedTrailingMetadata(backendAndModel: backendAndModel))
                    .foregroundStyle(.secondary)
            }
            .font(.caption)
            .lineLimit(1)
            .truncationMode(.tail)
            .help(fallbackHelp ?? "")
        }
    }

    private func queuedMetadataString(backendAndModel: String) -> String {
        var parts = ["等待中", backendAndModel]
        if let thinking = JobModelDisplayHelper.thinkingBadgeText(for: job.snapshot) {
            parts.append(thinking)
        }
        if let glossary = job.snapshot.glossaryName, !glossary.isEmpty {
            parts.append("詞庫：\(glossary)")
        }
        if job.resumeFromRecoveryDirectory != nil {
            parts.append("檢查點續跑")
        }
        return parts.joined(separator: " · ")
    }

    private func runningMetadataString(backendAndModel: String) -> String {
        var parts = [backendAndModel]
        if let seg = CloudSegmentProgressState(unit: job.progressUnit) {
            parts.append("第 \(seg.currentSegment)／\(seg.totalSegments) 段")
        }
        if let glossary = job.snapshot.glossaryName, !glossary.isEmpty {
            parts.append("詞庫：\(glossary)")
        }
        if job.resumeFromRecoveryDirectory != nil {
            parts.append("檢查點續跑")
        }
        return parts.joined(separator: " · ")
    }

    private func unavailableMetadataSummary(backendAndModel: String) -> String {
        guard !backendAndModel.isEmpty else {
            return job.statusWithCompletionTime()
        }
        return "\(job.statusWithCompletionTime()) · \(backendAndModel)"
    }

    private func completedTrailingMetadata(backendAndModel: String) -> String {
        var parts: [String] = []
        if let duration = JobModelDisplayHelper.formattedDuration(
            startedAt: job.startedAt,
            completedAt: job.completedAt
        ) {
            parts.append("耗時 \(duration)")
        }
        if !backendAndModel.isEmpty {
            parts.append(backendAndModel)
        }
        return parts.isEmpty ? "" : " · " + parts.joined(separator: " · ")
    }

    private func nonCompletedTrailingMetadata(backendAndModel: String) -> String {
        var parts = [backendAndModel]
        if let tokens = job.cloudTokenSummary {
            parts.append(tokens)
        }
        if let glossary = job.snapshot.glossaryName, !glossary.isEmpty {
            parts.append("詞庫：\(glossary)")
        }
        return " · " + parts.joined(separator: " · ")
    }

    private var terminalStatusLabel: String {
        if job.serviceRecovery?.state == .paused {
            return "Google 忙碌，已暫停"
        }
        if job.networkRecovery?.state == .paused {
            return "網路恢復逾限，已暫停"
        }
        return job.statusWithCompletionTime()
    }

    // MARK: - Completed Output & Warning Callouts

    @ViewBuilder
    private var completedOutputLine: some View {
        if let outputPath = job.outputPath {
            let outputName = URL(fileURLWithPath: outputPath).lastPathComponent
            let extras = completedExtras
            HStack(spacing: AppSpacing.xs) {
                Image(systemName: "doc.text")
                    .font(.caption2)
                    .foregroundStyle(.tertiary)
                HStack(spacing: 0) {
                    if outputIsAvailable {
                        Button {
                            viewModel.openOutput(for: job)
                        } label: {
                            Text("輸出：\(outputName)")
                                .lineLimit(1)
                                .truncationMode(.middle)
                        }
                        .buttonStyle(.plain)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .layoutPriority(1)
                        .help(outputPath)
                    } else {
                        Text("輸出：\(outputName)")
                            .font(.caption)
                            .foregroundStyle(.tertiary)
                            .lineLimit(1)
                            .truncationMode(.middle)
                            .layoutPriority(1)
                    }

                    if !extras.isEmpty {
                        Text(" · " + extras.joined(separator: " · "))
                            .font(.caption)
                            .foregroundStyle(.tertiary)
                            .lineLimit(1)
                            .help(extras.joined(separator: " · "))
                    }
                }

                if fileStatus == .sourceMissing {
                    StatusBadge(text: "原始錄音已移除", color: AppColors.neutral)
                }
            }
            .padding(.leading, 34)
        }
    }

    @ViewBuilder
    private var completedWarningsCallout: some View {
        let gapMessage = job.failure?.userMessage
        let timestampNotice = job.cloudDiagnostics?.timestampNotice
        let hasWarnings = gapMessage != nil || timestampNotice != nil

        if hasWarnings {
            InlineCallout(color: AppColors.warning) {
                VStack(alignment: .leading, spacing: AppSpacing.xs) {
                    if let gapMessage {
                        Text(gapMessage)
                            .font(.caption)
                            .foregroundStyle(AppColors.warning)
                    }
                    if let timestampNotice {
                        Text(timestampNotice)
                            .font(.caption)
                            .foregroundStyle(AppColors.warning)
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
                        Text(failure.userMessage)
                            .font(.caption.weight(.medium))
                            .foregroundStyle(job.stage == .failed ? AppColors.danger : .primary)
                    }
                    if hasResultUnknown {
                        Text("先前請求結果未知，重送未完成片段可能再次計費。")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                    if job.failure?.partialTranscriptPath != nil {
                        Button("打開未完成稿") {
                            viewModel.openPartialTranscript(for: job)
                        }
                        .buttonStyle(.link)
                        .font(.caption)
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
        if job.id == viewModel.activeJobID && !job.stage.isTerminal {
            Button {
                viewModel.cancelCurrentJob()
            } label: {
                Image(systemName: "stop.fill")
                    .foregroundStyle(AppColors.danger)
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
            .help("取消目前工作（⌘.）")
            .accessibilityLabel("取消目前工作")
        } else if job.stage == .queued {
            if job.sourceSlice == nil {
                RowOverflowMenu(help: "更多佇列操作") {
                    Button {
                        viewModel.splitQueuedAudioFileInHalf(job.id, autoStart: false)
                    } label: {
                        Label("切成前後兩段（保留待轉）", systemImage: "scissors")
                    }
                    .disabled(viewModel.splittingJobIDs.contains(job.id))
                    Button {
                        isPromptPresented = true
                    } label: {
                        Label("檢視轉錄提示", systemImage: "doc.text.magnifyingglass")
                    }
                }
            }

            Button {
                viewModel.removeQueuedJob(job.id)
            } label: {
                Image(systemName: "xmark")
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
                        isOutputAvailable: descriptor.isOpenButtonEnabled
                    ) { url in
                        onQuickLook?(url)
                    }
                    .focused($focusedSecondaryAction, equals: .quickLook)

                    if descriptor.usesProminentOpenButton {
                        Button("打開文字檔") {
                            viewModel.openOutput(for: job)
                        }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.small)
                        .focused($focusedSecondaryAction, equals: .openText)
                    } else {
                        Button("打開文字檔") {
                            viewModel.openOutput(for: job)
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

                if job.hasPendingGapRecovery && job.snapshot.backendType != .localQwen {
                    let resendStatus = viewModel.cloudResendStatus(job.id)
                    Button(resendStatus ?? (cloudResumeIsAvailable ? "重送未完成片段" : "重新送出")) {
                        viewModel.resendCloudJob(job.id)
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .disabled(resendStatus != nil)
                }
            }

            completedOverflowMenu
                .preference(
                    key: CompletedRowActionPreferenceKey.self,
                    value: [job.id: descriptor]
                )
        } else if job.stage == .failed || job.stage == .cancelled || job.stage == .interrupted {
            terminalPrimaryRetryButton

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
            .buttonStyle(.bordered)
            .controlSize(.small)
            .disabled(resendStatus != nil)
        } else if localQwenResumeIsAvailable {
            let resumeStatus = viewModel.localResumeStatus(job.id)
            Button {
                viewModel.resumeLocalQwenJobFromCheckpoint(job.id)
            } label: {
                Label(resumeStatus ?? "從檢查點續跑", systemImage: "arrow.clockwise")
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
            .disabled(resumeStatus != nil || viewModel.isRecoveryDirectoryInUse(for: job))
        } else {
            Button {
                viewModel.retryJob(job.id)
            } label: {
                Label("重試", systemImage: "arrow.clockwise")
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
        }
    }

    private var completedOverflowMenu: some View {
        RowOverflowMenu {
            if outputIsAvailable {
                Button {
                    viewModel.revealOutput(for: job)
                } label: {
                    Label("在 Finder 顯示", systemImage: "folder")
                }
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
                .disabled(resumeStatus != nil || viewModel.isRecoveryDirectoryInUse(for: job))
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
                .disabled(resendStatus != nil)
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
                .disabled(resendStatus != nil)
            }
        }
    }

    private var terminalOverflowMenu: some View {
        RowOverflowMenu {
            terminalRetryMenuItems(includeHeaderPrimary: false)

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
                    isDeleteRecoveryPresented = true
                } label: {
                    Label("刪除保留資料…", systemImage: "trash.slash")
                }
                .disabled(viewModel.isRecoveryDirectoryInUse(for: job))
            }
        }
    }

    @ViewBuilder
    private var contextMenuItems: some View {
        Button("檢視轉錄提示") {
            isPromptPresented = true
        }
        if job.stage == .completed {
            if let outputPath = job.outputPath, outputIsAvailable {
                Button("快速預覽（Quick Look）") {
                    onQuickLook?(URL(fileURLWithPath: outputPath))
                }
                Button("打開文字檔") {
                    viewModel.openOutput(for: job)
                }
                Button("在 Finder 顯示") {
                    viewModel.revealOutput(for: job)
                }
            }
            if sourceIsAvailable {
                Button("用目前設定建立新工作") {
                    viewModel.retryJob(job.id, usingCurrentSettings: true)
                }
            }
        }
        if job.stage == .failed || job.stage == .cancelled || job.stage == .interrupted {
            terminalRetryMenuItems(includeHeaderPrimary: true)
            if sourceIsAvailable {
                Button("用目前設定建立新工作") {
                    viewModel.retryJob(job.id, usingCurrentSettings: true)
                }
            }
        }
        if hasLogsOrDiagnostics {
            Button(isLogExpanded ? "收合日誌／診斷" : "展開日誌／診斷") {
                toggleLogExpansion()
            }
            Button("複製除錯資訊") {
                JobDebugClipboard.copy(job)
            }
        }
        if job.failure?.recoveryDirectory != nil {
            Divider()
            if job.failure?.partialTranscriptPath != nil {
                Button("打開未完成稿") {
                    viewModel.openPartialTranscript(for: job)
                }
            }
            Button("在 Finder 顯示復原資料") {
                viewModel.revealRecovery(for: job)
            }
            Button("刪除保留資料…", role: .destructive) {
                isDeleteRecoveryPresented = true
            }
            .disabled(viewModel.isRecoveryDirectoryInUse(for: job))
        }
        if job.stage.isTerminal {
            Divider()
            Button("從列表刪除", role: .destructive) {
                isDeleteJobPresented = true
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
                    outExists = outputPath.map { fm.fileExists(atPath: $0) } ?? false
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
                    localResume = LocalChunkCheckpoint.containsUsableCheckpoint(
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
