import AppKit
import RecordToTextCore
import SwiftUI

struct RecentJobRow: View {
    private enum SecondaryAction: Hashable {
        case quickLook
        case openText
    }
    let summary: RecentJobSummary
    @ObservedObject var viewModel: AppViewModel
    @ObservedObject private var scheduler: QueueSchedulerController
    @Binding var isDiagnosticsExpanded: Bool
    var isPrimaryCompleted: Bool = false
    var onQuickLook: ((URL) -> Void)? = nil
    var onOutputAvailabilityResolved: ((UUID, Bool) -> Void)? = nil

    init(
        summary: RecentJobSummary,
        viewModel: AppViewModel,
        isDiagnosticsExpanded: Binding<Bool>,
        isPrimaryCompleted: Bool = false,
        onQuickLook: ((URL) -> Void)? = nil,
        onOutputAvailabilityResolved: ((UUID, Bool) -> Void)? = nil
    ) {
        self.summary = summary
        self.viewModel = viewModel
        self.scheduler = viewModel.queueScheduler
        self._isDiagnosticsExpanded = isDiagnosticsExpanded
        self.isPrimaryCompleted = isPrimaryCompleted
        self.onQuickLook = onQuickLook
        self.onOutputAvailabilityResolved = onOutputAvailabilityResolved
    }

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.accessibilityVoiceOverEnabled) private var voiceOverEnabled

    @FocusState private var focusedSecondaryAction: SecondaryAction?
    @State private var isDeletePresented = false
    @State private var isDetailsExpanded = false
    @State private var isHovered = false
    // Filesystem stats are captured once per row (and when the summary
    // changes) instead of on every render of every row.
    @State private var fileStatus: RecentJobFileStatus = .available
    @State private var sourceIsAvailable = false
    @State private var outputIsAvailable = false
    @State private var outputAvailabilityKnown = false
    @State private var availabilityTask: Task<Void, Never>?
    @State private var previewTask: Task<Void, Never>?

    private var isOutputUnavailable: Bool {
        summary.stage == .completed && (fileStatus == .outputMissing || fileStatus == .sourceAndOutputMissing)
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
            completeness: summary.resolvedOutputCompleteness,
            hasTimestampNotice: summary.cloudDiagnostics?.timestampNotice != nil,
            allowsProminentOutput: viewModel.workspacePresentation.allowsProminentCompletedOutput
        )
    }

    var body: some View {
        VStack(alignment: .leading, spacing: AppSpacing.sm) {
            headerRow
            warningsCallout
            if isDetailsExpanded {
                HistoryRowDetails(presentation: HistoryRowPresentation(summary: summary))
                    .transition(AppMotion.transition(.opacity, reduceMotion: reduceMotion))
            }
            diagnosticsSection
        }
        .modifier(HistoryRowSurface(isHighlighted: false, isHovered: isHovered || focusedSecondaryAction != nil))
        .onHover { isHovered = $0 }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            refreshAvailability()
        }
        .confirmationDialog(
            "從列表刪除這筆工作？",
            isPresented: $isDeletePresented,
            titleVisibility: .visible
        ) {
            Button("刪除", role: .destructive) {
                viewModel.removeFinishedJob(summary.id)
            }
            Button("取消", role: .cancel) {}
        } message: {
            Text("只會從最近工作移除紀錄，不會刪除原始錄音或已輸出的文字檔。")
        }
        .contextMenu { sharedMenuItems }
        .onAppear(perform: refreshAvailability)
        .onDisappear {
            availabilityTask?.cancel()
            previewTask?.cancel()
        }
        .onChange(of: summary) { _, _ in refreshAvailability() }
    }

    // MARK: - Header & Metadata

    private var headerRow: some View {
        let presentation = HistoryRowPresentation(summary: summary)
        let statusText = isOutputUnavailable ? "文字檔已移除或搬移"
            : (summary.stage == .completed && !outputAvailabilityKnown ? "確認文字檔中…"
                : fileStatus == .sourceMissing ? presentation.status + " · 原始錄音已移除" : presentation.status)
        return HistoryRowHeader(
            presentation: presentation,
            statusText: statusText,
            statusColor: statusColor,
            isUnavailable: isOutputUnavailable,
            icon: {
                Image(systemName: statusSymbol)
                    .font(.system(size: 17, weight: .semibold))
                    .foregroundStyle(statusColor)
                    .contentTransition(reduceMotion ? .identity : .symbolEffect(.replace))
            },
            actions: { HStack(spacing: AppSpacing.sm) { actionButtons } }
        )
    }

    // MARK: - Result warnings

    @ViewBuilder
    private var warningsCallout: some View {
        let gapReason = summary.outputGapReason
        let timestampNotice = summary.cloudDiagnostics?.timestampNotice
        let hasWarnings = gapReason != nil || timestampNotice != nil

        if hasWarnings {
            InlineCallout(color: AppColors.warning) {
                VStack(alignment: .leading, spacing: AppSpacing.xs) {
                    if let gapReason {
                        Text(gapReason)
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

    // MARK: - Diagnostics Section

    @ViewBuilder
    private var diagnosticsSection: some View {
        let panelTransition = AppMotion.transition(
            .appBlurScale(radius: 4, scale: 0.985, yOffset: -4),
            reduceMotion: reduceMotion
        )
        if summary.cloudDiagnostics != nil {
            if summary.stage != .completed || isDiagnosticsExpanded {
                VStack(alignment: .leading, spacing: 6) {
                    Button {
                        toggleDiagnostics()
                    } label: {
                        HStack(spacing: AppSpacing.xs) {
                            Image(systemName: "chevron.right")
                                .font(.caption2.weight(.semibold))
                                .rotationEffect(.degrees(isDiagnosticsExpanded ? 90 : 0))
                            Text(JobDebugClipboard.recentDiagnosticsToggleTitle(isExpanded: isDiagnosticsExpanded))
                        }
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .help(isDiagnosticsExpanded ? "收合完成工作分段診斷" : "在畫面上展開查看完成工作分段診斷")
                    .accessibilityLabel(isDiagnosticsExpanded ? "收合診斷" : "展開診斷")

                    if isDiagnosticsExpanded,
                       let diagnosticsText = JobDebugClipboard.expandedContent(for: summary)
                    {
                        let isDev = viewModel.settings.developerMode
                        ExpandableDebugTextPanel(
                            text: diagnosticsText,
                            showJumpToLatest: false,
                            developerJobID: isDev ? summary.id : nil,
                            developerBadges: isDev ? JobDebugClipboard.developerBadges(for: summary) : []
                        )
                        .transition(panelTransition)
                    }
                }
                .transition(panelTransition)
                .clipped()
            }
        }
    }

    private func toggleDiagnostics() {
        AppMotion.perform(AppMotion.layout, reduceMotion: reduceMotion) {
            isDiagnosticsExpanded.toggle()
        }
    }

    // MARK: - Action Buttons & Overflow Menu

    @ViewBuilder
    private var actionButtons: some View {
        if summary.stage == .completed {
            let descriptor = completedActionDescriptor
            if !descriptor.showsUnavailableBadge {
                let revealed = descriptor.revealsSecondaryActions

                HStack(spacing: AppSpacing.sm) {
                    TranscriptQuickLookButton(
                        outputPath: summary.outputPath,
                        isOutputAvailable: descriptor.isOpenButtonEnabled,
                        isAvailabilityKnown: outputAvailabilityKnown
                    ) { url in
                        requestQuickLook(url)
                    }
                    .focused($focusedSecondaryAction, equals: .quickLook)

                    if descriptor.usesProminentOpenButton {
                        Button {
                            viewModel.read(summary)
                        } label: {
                            Text("閱讀逐字稿").frame(minHeight: AppControlMetrics.minimumHitTarget)
                        }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.small)
                        .focused($focusedSecondaryAction, equals: .openText)
                    } else {
                        Button {
                            viewModel.read(summary)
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
        } else if sourceIsAvailable {
            Button {
                viewModel.retryRecentJob(summary)
            } label: {
                Label("重新加入", systemImage: "arrow.clockwise")
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
        }

        overflowMenu
            .preference(
                key: CompletedRowActionPreferenceKey.self,
                value: summary.stage == .completed ? [summary.id: completedActionDescriptor] : [:]
            )
    }

    private var overflowMenu: some View {
        RowOverflowMenu { sharedMenuItems }
    }

    @ViewBuilder
    private var sharedMenuItems: some View {
        if summary.stage == .completed && outputIsAvailable {
            Button("閱讀逐字稿") { viewModel.read(summary) }
        }
        TranscriptOutputMenuItems(
            isAvailable: summary.stage == .completed && outputIsAvailable,
            onQuickLook: { if let path = summary.outputPath { requestQuickLook(URL(fileURLWithPath: path)) } },
            onOpen: { viewModel.openOutput(for: summary) },
            onReveal: { viewModel.revealOutput(for: summary) }
        )
        Button {
            AppMotion.perform(AppMotion.layout, reduceMotion: reduceMotion) {
                isDetailsExpanded.toggle()
            }
        } label: {
            Label(isDetailsExpanded ? "收合工作資訊" : "展開工作資訊", systemImage: "info.circle")
        }
        .accessibilityValue(isDetailsExpanded ? "已展開" : "已收合")
        if summary.cloudDiagnostics != nil {
            Button { toggleDiagnostics() } label: {
                Label(JobDebugClipboard.recentDiagnosticsToggleTitle(isExpanded: isDiagnosticsExpanded), systemImage: "text.alignleft")
            }
            Button { JobDebugClipboard.copy(summary) } label: {
                Label("複製除錯資訊", systemImage: "doc.on.doc")
            }
        }
        if sourceIsAvailable {
            Button { viewModel.retryRecentJob(summary) } label: {
                Label("用目前設定建立新工作", systemImage: "plus.circle")
            }
        }
        Divider()
        Button(role: .destructive) { isDeletePresented = true } label: {
            Label("從列表刪除", systemImage: "trash")
        }
    }

    private func requestQuickLook(_ url: URL) {
        previewTask?.cancel()
        previewTask = Task { @MainActor in
            let result = await HistoryOutputResolver.resolve([HistoryOutputCandidate(id: summary.id, path: url.path)])
            guard !Task.isCancelled else { return }
            let available = result.availableID == summary.id
            AppMotion.performWithoutAnimation {
                outputAvailabilityKnown = true
                outputIsAvailable = available
                if !available { fileStatus = sourceIsAvailable ? .outputMissing : .sourceAndOutputMissing }
                onOutputAvailabilityResolved?(summary.id, available)
            }
            if available {
                onQuickLook?(url)
            } else {
                viewModel.alert = UserFacingAlert(title: "無法預覽文字稿", message: "文字檔已移除或搬移，請確認輸出位置。")
            }
        }
    }

    // MARK: - Availability & Status Styling

    private func refreshAvailability() {
        let snapshotSummary = summary
        availabilityTask?.cancel()
        availabilityTask = Task { @MainActor in
            let computed = await Task.detached(priority: .utility) { () -> (
                status: RecentJobFileStatus,
                sourceExists: Bool,
                outputExists: Bool
            ) in
                let fm = FileManager()
                let sourceExists = fm.fileExists(atPath: snapshotSummary.sourcePath)
                let outputExists: Bool
                let status: RecentJobFileStatus
                if snapshotSummary.stage == .completed {
                    outputExists = snapshotSummary.outputPath.map(HistoryOutputResolver.isRegularFile) ?? false
                    switch (sourceExists, outputExists) {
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
                    outputExists = false
                    status = sourceExists ? .available : .sourceMissing
                }
                return (status, sourceExists, outputExists)
            }.value

            guard !Task.isCancelled else { return }
            AppMotion.performWithoutAnimation {
                fileStatus = computed.status
                sourceIsAvailable = computed.sourceExists
                outputIsAvailable = computed.outputExists
                outputAvailabilityKnown = true
                if snapshotSummary.stage == .completed {
                    onOutputAvailabilityResolved?(snapshotSummary.id, computed.outputExists)
                }
            }
        }
    }

    private var statusSymbol: String {
        if summary.stage == .completed {
            if isOutputUnavailable {
                return "questionmark.folder"
            }
            if summary.resolvedOutputCompleteness == .hasGaps {
                return "exclamationmark.triangle.fill"
            }
            return "checkmark.circle.fill"
        }
        switch summary.stage {
        case .failed:
            return "exclamationmark.circle.fill"
        case .interrupted:
            return "arrow.clockwise.circle.fill"
        case .cancelled:
            return "minus.circle.fill"
        default:
            return "clock"
        }
    }

    private var statusColor: Color {
        if summary.stage == .completed {
            if isOutputUnavailable {
                return AppColors.neutral
            }
            if summary.resolvedOutputCompleteness == .hasGaps {
                return AppColors.warning
            }
            return AppColors.success
        }
        switch summary.stage {
        case .failed:
            return AppColors.danger
        case .interrupted:
            return AppColors.warning
        default:
            return AppColors.neutral
        }
    }
}
