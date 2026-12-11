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
    @Binding var isDiagnosticsExpanded: Bool
    var isPrimaryCompleted: Bool = false
    var onQuickLook: ((URL) -> Void)? = nil
    var onOutputAvailabilityResolved: ((UUID, Bool) -> Void)? = nil

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.accessibilityVoiceOverEnabled) private var voiceOverEnabled

    @FocusState private var focusedSecondaryAction: SecondaryAction?
    @State private var isDeletePresented = false
    @State private var isHovered = false
    // Filesystem stats are captured once per row (and when the summary
    // changes) instead of on every render of every row.
    @State private var fileStatus: RecentJobFileStatus = .available
    @State private var sourceIsAvailable = false
    @State private var outputIsAvailable = false
    @State private var availabilityTask: Task<Void, Never>?

    private var isOutputUnavailable: Bool {
        summary.stage == .completed && (fileStatus == .outputMissing || fileStatus == .sourceAndOutputMissing)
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
        if let tokens = summary.cloudTokenSummary, !tokens.isEmpty {
            extras.append(tokens)
        }
        if let glossaryName = summary.glossaryName, !glossaryName.isEmpty {
            extras.append("詞庫：\(glossaryName)")
        }
        return extras
    }

    var body: some View {
        VStack(alignment: .leading, spacing: AppSpacing.sm) {
            headerRow
            if !isOutputUnavailable {
                completedOutputLine
                warningsCallout
            }
            diagnosticsSection
        }
        .padding(.horizontal, AppSpacing.md)
        .padding(.vertical, isOutputUnavailable ? AppSpacing.sm : AppSpacing.md)
        .appCardSurface(radius: AppRadius.row)
        .onHover { isHovered = $0 }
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
        .contextMenu {
            if let outputPath = summary.outputPath, outputIsAvailable {
                Button("快速預覽（Quick Look）") {
                    onQuickLook?(URL(fileURLWithPath: outputPath))
                }
                Button("打開文字檔") {
                    viewModel.openOutput(for: summary)
                }
                Button("在 Finder 顯示") {
                    viewModel.revealOutput(for: summary)
                }
            }
            if sourceIsAvailable {
                Button("用目前設定建立新工作") {
                    viewModel.retryRecentJob(summary)
                }
            }
            if summary.cloudDiagnostics != nil {
                Button(JobDebugClipboard.recentDiagnosticsToggleTitle(isExpanded: isDiagnosticsExpanded)) {
                    toggleDiagnostics()
                }
                Button("複製除錯資訊") {
                    JobDebugClipboard.copy(summary)
                }
            }
            Divider()
            Button("從列表刪除", role: .destructive) {
                isDeletePresented = true
            }
        }
        .onAppear(perform: refreshAvailability)
        .onDisappear { availabilityTask?.cancel() }
        .onChange(of: summary) { _, _ in refreshAvailability() }
    }

    // MARK: - Header & Metadata

    private var headerRow: some View {
        HStack(alignment: isOutputUnavailable ? .center : .top, spacing: AppSpacing.md) {
            Image(systemName: statusSymbol)
                .font(.system(size: 17, weight: .semibold))
                .foregroundStyle(statusColor)
                .contentTransition(reduceMotion ? .identity : .symbolEffect(.replace))
                .frame(width: 22, height: 22)

            VStack(alignment: .leading, spacing: 4) {
                Text(summary.displayName)
                    .font(AppTypography.rowTitle)
                    .foregroundStyle(isOutputUnavailable ? .secondary : .primary)
                    .lineLimit(1)
                    .truncationMode(.middle)

                metadataLine
            }

            Spacer(minLength: AppSpacing.sm)

            HStack(spacing: AppSpacing.sm) {
                actionButtons
            }
            .fixedSize()
        }
    }

    @ViewBuilder
    private var metadataLine: some View {
        let backendAndModel = JobModelDisplayHelper.displayBackendAndModel(for: summary)
        let fallbackHelp = JobModelDisplayHelper.fallbackTooltip(for: summary)

        if isOutputUnavailable {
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
        } else {
            HStack(spacing: 0) {
                Text(summary.statusWithCompletionTime())
                    .foregroundStyle(statusColor)
                    .fontWeight(.medium)
                Text(trailingMetadata(backendAndModel: backendAndModel))
                    .foregroundStyle(.secondary)
            }
            .font(.caption)
            .lineLimit(1)
            .truncationMode(.tail)
            .help(fallbackHelp ?? "")
        }
    }

    private func unavailableMetadataSummary(backendAndModel: String) -> String {
        guard !backendAndModel.isEmpty else {
            return summary.statusWithCompletionTime()
        }
        return "\(summary.statusWithCompletionTime()) · \(backendAndModel)"
    }

    private func trailingMetadata(backendAndModel: String) -> String {
        var parts: [String] = []
        if summary.stage == .completed {
            if let duration = JobModelDisplayHelper.formattedDuration(
                startedAt: summary.startedAt,
                completedAt: summary.completedAt
            ) {
                parts.append("耗時 \(duration)")
            }
            if !backendAndModel.isEmpty {
                parts.append(backendAndModel)
            }
        } else {
            if !backendAndModel.isEmpty {
                parts.append(backendAndModel)
            }
            if let tokens = summary.cloudTokenSummary {
                parts.append(tokens)
            }
            if let glossaryName = summary.glossaryName, !glossaryName.isEmpty {
                parts.append("詞庫：\(glossaryName)")
            }
        }
        return parts.isEmpty ? "" : " · " + parts.joined(separator: " · ")
    }

    // MARK: - Output Line & Warnings

    @ViewBuilder
    private var completedOutputLine: some View {
        if summary.stage == .completed, let outputPath = summary.outputPath {
            let outputName = URL(fileURLWithPath: outputPath).lastPathComponent
            let extras = completedExtras
            HStack(spacing: AppSpacing.xs) {
                Image(systemName: "doc.text")
                    .font(.caption2)
                    .foregroundStyle(.tertiary)
                HStack(spacing: 0) {
                    if outputIsAvailable {
                        Button {
                            viewModel.openOutput(for: summary)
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
    private var warningsCallout: some View {
        let gapReason = summary.outputGapReason
        let timestampNotice = summary.cloudDiagnostics?.timestampNotice
        let hasWarnings = gapReason != nil || timestampNotice != nil

        if hasWarnings {
            InlineCallout(color: AppColors.warning) {
                VStack(alignment: .leading, spacing: AppSpacing.xs) {
                    if let gapReason {
                        Text(gapReason)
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
                        isOutputAvailable: descriptor.isOpenButtonEnabled
                    ) { url in
                        onQuickLook?(url)
                    }
                    .focused($focusedSecondaryAction, equals: .quickLook)

                    if descriptor.usesProminentOpenButton {
                        Button("打開文字檔") {
                            viewModel.openOutput(for: summary)
                        }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.small)
                        .focused($focusedSecondaryAction, equals: .openText)
                    } else {
                        Button("打開文字檔") {
                            viewModel.openOutput(for: summary)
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
        RowOverflowMenu {
            if outputIsAvailable {
                Button {
                    viewModel.revealOutput(for: summary)
                } label: {
                    Label("在 Finder 顯示", systemImage: "folder")
                }
            }

            if summary.cloudDiagnostics != nil {
                Button {
                    toggleDiagnostics()
                } label: {
                    Label(
                        JobDebugClipboard.recentDiagnosticsToggleTitle(isExpanded: isDiagnosticsExpanded),
                        systemImage: "text.alignleft"
                    )
                }

                Button {
                    JobDebugClipboard.copy(summary)
                } label: {
                    Label("複製除錯資訊", systemImage: "doc.on.doc")
                }
            }

            if sourceIsAvailable {
                Button {
                    viewModel.retryRecentJob(summary)
                } label: {
                    Label("用目前設定建立新工作", systemImage: "plus.circle")
                }
            }

            Divider()

            Button(role: .destructive) {
                isDeletePresented = true
            } label: {
                Label("從列表刪除", systemImage: "trash")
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
                    outputExists = snapshotSummary.outputPath.map { fm.fileExists(atPath: $0) } ?? false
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
