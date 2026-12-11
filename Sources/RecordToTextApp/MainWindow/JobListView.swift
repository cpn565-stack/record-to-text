import RecordToTextCore
import SwiftUI

/// Borderless sectioned job list placed directly on the window background:
/// 進行中 (Active) -> 等待中 (Queued) -> 已結束 (Finished, with collapsible older history).
struct JobListView: View {
    @ObservedObject var viewModel: AppViewModel
    @Binding var logExpansion: JobLogExpansionState
    @Binding var recentDiagnosticsExpansion: JobLogExpansionState

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Namespace private var jobCardNamespace

    @State private var previewURL: URL?
    @State private var isClearFinishedJobsPresented = false
    @State private var isOlderHistoryExpanded = false
    @State private var previousActiveJobID: UUID?
    @State private var recentlyCompletedHighlightID: UUID?
    @State private var highlightClearTask: Task<Void, Never>?
    @State private var missingOutputIDs: Set<UUID> = []

    struct ListStructureSignature: Equatable {
        let activeIDs: [UUID]
        let queuedIDs: [UUID]
        let primaryFinishedIDs: [UUID]
        let olderFinishedCount: Int
        let primaryCompletedID: UUID?
        let hasResidualBanner: Bool
    }

    private static let visibleFinishedLimit = 5

    private enum FinishedJobItem: Identifiable {
        case live(TranscriptionJob)
        case archived(RecentJobSummary)

        var id: UUID {
            switch self {
            case let .live(job):
                return job.id
            case let .archived(summary):
                return summary.id
            }
        }

        var sortDate: Date {
            switch self {
            case let .live(job):
                return job.completedAt ?? job.startedAt ?? job.createdAt
            case let .archived(summary):
                return summary.completedAt ?? summary.startedAt ?? .distantPast
            }
        }

        var isSeamlessCompleted: Bool {
            switch self {
            case let .live(job):
                return job.stage == .completed && job.resolvedOutputCompleteness != .hasGaps
            case let .archived(summary):
                return summary.stage == .completed && summary.resolvedOutputCompleteness != .hasGaps
            }
        }
    }

    var body: some View {
        let active = Self.activeJobs(for: viewModel)
        let queued = Self.queuedJobs(for: viewModel)
        let finished = Self.finishedItems(for: viewModel)
        let primaryCompletedID = Self.resolvePrimaryCompletedID(
            candidates: finished.map { (id: $0.id, isSeamlessCompleted: $0.isSeamlessCompleted) },
            missingOutputIDs: missingOutputIDs
        )
        let structureSignature = Self.makeStructureSignature(
            active: active,
            queued: queued,
            finished: finished,
            primaryCompletedID: primaryCompletedID,
            hasUnsuccessfulItemsToClean: viewModel.hasUnsuccessfulItemsToClean
        )
        let rowTransition = AppMotion.transition(
            .appBlurScale(radius: 4, scale: 0.975, yOffset: 6),
            reduceMotion: reduceMotion
        )
        let sectionTransition = AppMotion.transition(
            .appBlurScale(radius: 4, scale: 0.99),
            reduceMotion: reduceMotion
        )

        VStack(alignment: .leading, spacing: AppSpacing.xl) {
            if !active.isEmpty {
                VStack(alignment: .leading, spacing: AppSpacing.sm) {
                    Text(active.count > 1 ? "進行中 · \(active.count)" : "進行中")
                        .font(AppTypography.sectionTitle)
                        .contentTransition(reduceMotion ? .identity : .numericText())
                        .animation(
                            AppMotion.resolved(AppMotion.snappy, reduceMotion: reduceMotion),
                            value: active.count
                        )

                    VStack(spacing: AppSpacing.sm) {
                        ForEach(active) { job in
                            JobRowView(
                                job: job,
                                viewModel: viewModel,
                                isLogExpanded: expansionBinding(in: $logExpansion, for: job.id),
                                onQuickLook: { previewURL = $0 }
                            )
                            .matchedGeometryEffect(id: job.id, in: jobCardNamespace)
                            .transition(rowTransition)
                        }
                    }
                }
                .transition(sectionTransition)
            }

            if !queued.isEmpty {
                VStack(alignment: .leading, spacing: AppSpacing.sm) {
                    Text("等待中 · \(queued.count)")
                        .font(AppTypography.sectionTitle)
                        .contentTransition(reduceMotion ? .identity : .numericText())
                        .animation(
                            AppMotion.resolved(AppMotion.snappy, reduceMotion: reduceMotion),
                            value: queued.count
                        )

                    VStack(spacing: AppSpacing.sm) {
                        ForEach(queued) { job in
                            JobRowView(
                                job: job,
                                viewModel: viewModel,
                                isLogExpanded: expansionBinding(in: $logExpansion, for: job.id),
                                onQuickLook: { previewURL = $0 }
                            )
                            .matchedGeometryEffect(id: job.id, in: jobCardNamespace)
                            .transition(rowTransition)
                        }
                    }
                }
                .transition(sectionTransition)
            }

            if !finished.isEmpty {
                let primarySlice = Array(finished.prefix(Self.visibleFinishedLimit))
                let olderSlice = Array(finished.dropFirst(Self.visibleFinishedLimit))

                VStack(alignment: .leading, spacing: AppSpacing.sm) {
                    HStack(alignment: .center, spacing: AppSpacing.md) {
                        Text("已結束 · \(finished.count)")
                            .font(AppTypography.sectionTitle)
                            .contentTransition(reduceMotion ? .identity : .numericText())
                            .animation(
                                AppMotion.resolved(AppMotion.snappy, reduceMotion: reduceMotion),
                                value: finished.count
                            )

                        Spacer()

                        if viewModel.hasUnsuccessfulItemsToClean || viewModel.hasFinishedJobs {
                            Menu {
                                if viewModel.hasUnsuccessfulItemsToClean {
                                    Button {
                                        viewModel.requestUnsuccessfulCleanup()
                                    } label: {
                                        Label(unsuccessfulCleanupButtonTitle + "…", systemImage: "xmark.bin")
                                    }
                                    .disabled(viewModel.isUnsuccessfulCleanupRunning)
                                }
                                if viewModel.hasUnsuccessfulItemsToClean && viewModel.hasFinishedJobs {
                                    Divider()
                                }
                                if viewModel.hasFinishedJobs {
                                    Button(role: .destructive) {
                                        isClearFinishedJobsPresented = true
                                    } label: {
                                        Label("刪除全部已結束…", systemImage: "trash")
                                    }
                                }
                            } label: {
                                Text(organizeMenuTitle)
                                    .contentTransition(reduceMotion ? .identity : .numericText())
                                    .animation(
                                        AppMotion.resolved(AppMotion.snappy, reduceMotion: reduceMotion),
                                        value: organizeMenuTitle
                                    )
                            }
                            // Deliberately retain accent tint on borderlessButton so the section action stands out (deviation from UI-06).
                            .menuStyle(.borderlessButton)
                            .fixedSize()
                            .font(.callout)
                            .help("清除未成功項目與殘留暫存，或從列表移除全部已結束紀錄（不刪檔案）")
                            .accessibilityLabel("整理已結束紀錄")
                        }
                    }

                    VStack(spacing: AppSpacing.sm) {
                        ForEach(primarySlice) { item in
                            finishedRow(for: item, primaryCompletedID: primaryCompletedID)
                                .matchedGeometryEffect(id: item.id, in: jobCardNamespace)
                                .transition(rowTransition)
                        }
                    }

                    if !olderSlice.isEmpty {
                        VStack(alignment: .leading, spacing: 0) {
                            Button {
                                AppMotion.perform(AppMotion.layout, reduceMotion: reduceMotion) {
                                    isOlderHistoryExpanded.toggle()
                                }
                            } label: {
                                HStack(spacing: AppSpacing.xs) {
                                    Image(systemName: "chevron.right")
                                        .font(.caption.weight(.semibold))
                                        .foregroundStyle(.secondary)
                                        .rotationEffect(.degrees(isOlderHistoryExpanded ? 90 : 0))
                                    Text("較早紀錄（\(olderSlice.count)）")
                                        .font(.subheadline.weight(.medium))
                                        .foregroundStyle(.secondary)
                                        .contentTransition(reduceMotion ? .identity : .numericText())
                                        .animation(
                                            AppMotion.resolved(AppMotion.snappy, reduceMotion: reduceMotion),
                                            value: olderSlice.count
                                        )
                                }
                                .padding(.vertical, 2)
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .help(isOlderHistoryExpanded ? "收合較早的已結束紀錄" : "展開查看較早的已結束紀錄")
                            .accessibilityLabel(
                                isOlderHistoryExpanded
                                    ? "收合較早紀錄，共 \(olderSlice.count) 筆"
                                    : "展開較早紀錄，共 \(olderSlice.count) 筆"
                            )
                            .accessibilityValue(isOlderHistoryExpanded ? "已展開" : "已收合")

                            VStack(alignment: .leading, spacing: 0) {
                                if isOlderHistoryExpanded {
                                    LazyVStack(spacing: AppSpacing.sm) {
                                        ForEach(olderSlice) { item in
                                            finishedRow(for: item, primaryCompletedID: primaryCompletedID)
                                        }
                                    }
                                    .padding(.top, AppSpacing.sm)
                                    .padding(.horizontal, 6)
                                    .padding(.bottom, 6)
                                    .transition(
                                        AppMotion.transition(
                                            .appBlurScale(radius: 4, scale: 0.99, yOffset: -6),
                                            reduceMotion: reduceMotion
                                        )
                                    )
                                }
                            }
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .clipped()
                            .padding(.horizontal, -6)
                            .padding(.bottom, isOlderHistoryExpanded ? -6 : 0)
                        }
                        .padding(.top, AppSpacing.xs)
                    }
                }
                .transition(sectionTransition)
            } else if viewModel.hasUnsuccessfulItemsToClean {
                residualCleanupBanner
                    .transition(sectionTransition)
            }
        }
        .animation(AppMotion.resolved(AppMotion.layout, reduceMotion: reduceMotion), value: structureSignature)
        .transcriptQuickLookPreview($previewURL)
        .onAppear {
            previousActiveJobID = viewModel.activeJobID
        }
        .onChange(of: viewModel.activeJobID) { oldID, newID in
            previousActiveJobID = newID
            handlePotentialCompletionTransition(from: oldID, to: newID)
        }
        .onChange(of: Set(viewModel.jobs.map(\.id))) { _, liveIDs in
            logExpansion.prune(retaining: liveIDs)
            pruneMissingOutputIDs()
        }
        .onChange(of: Set(viewModel.recentJobs.map(\.id))) { _, recentIDs in
            recentDiagnosticsExpansion.prune(retaining: recentIDs)
            pruneMissingOutputIDs()
        }
        .onDisappear {
            highlightClearTask?.cancel()
        }
        .confirmationDialog(
            "刪除全部已結束的工作？",
            isPresented: $isClearFinishedJobsPresented,
            titleVisibility: .visible
        ) {
            Button("刪除全部已結束", role: .destructive) {
                viewModel.removeAllFinishedJobs()
            }
            Button("取消", role: .cancel) {}
        } message: {
            Text("會從佇列與最近工作移除所有失敗、取消、中斷與已完成的項目。不會刪除原始錄音或已輸出的文字檔。進行中與排隊中的工作會保留。")
        }
    }

    @ViewBuilder
    private func finishedRow(
        for item: FinishedJobItem,
        primaryCompletedID: UUID?
    ) -> some View {
        switch item {
        case let .live(job):
            JobRowView(
                job: job,
                viewModel: viewModel,
                isLogExpanded: expansionBinding(in: $logExpansion, for: job.id),
                isPrimaryCompleted: job.id == primaryCompletedID,
                isCompletionHighlighted: job.id == recentlyCompletedHighlightID,
                onQuickLook: { previewURL = $0 },
                onOutputAvailabilityResolved: handleOutputAvailabilityResolved
            )
        case let .archived(summary):
            RecentJobRow(
                summary: summary,
                viewModel: viewModel,
                isDiagnosticsExpanded: expansionBinding(in: $recentDiagnosticsExpansion, for: summary.id),
                isPrimaryCompleted: summary.id == primaryCompletedID,
                onQuickLook: { previewURL = $0 },
                onOutputAvailabilityResolved: handleOutputAvailabilityResolved
            )
        }
    }

    static func resolvePrimaryCompletedID(
        candidates: [(id: UUID, isSeamlessCompleted: Bool)],
        missingOutputIDs: Set<UUID>
    ) -> UUID? {
        candidates.first { $0.isSeamlessCompleted && !missingOutputIDs.contains($0.id) }?.id
    }

    private func handleOutputAvailabilityResolved(_ id: UUID, isAvailable: Bool) {
        if isAvailable {
            if missingOutputIDs.contains(id) {
                missingOutputIDs.remove(id)
            }
        } else if !missingOutputIDs.contains(id) {
            missingOutputIDs.insert(id)
        }
    }

    private func pruneMissingOutputIDs() {
        let validIDs = Set(viewModel.jobs.map(\.id)).union(viewModel.recentJobs.map(\.id))
        missingOutputIDs.formIntersection(validIDs)
    }

    // MARK: - Section Partitioning & Formal Structure Signature

    static func makeStructureSignature(
        for viewModel: AppViewModel,
        missingOutputIDs: Set<UUID> = []
    ) -> ListStructureSignature {
        let active = activeJobs(for: viewModel)
        let queued = queuedJobs(for: viewModel)
        let finished = finishedItems(for: viewModel)
        let primaryCompletedID = resolvePrimaryCompletedID(
            candidates: finished.map { (id: $0.id, isSeamlessCompleted: $0.isSeamlessCompleted) },
            missingOutputIDs: missingOutputIDs
        )
        return makeStructureSignature(
            active: active,
            queued: queued,
            finished: finished,
            primaryCompletedID: primaryCompletedID,
            hasUnsuccessfulItemsToClean: viewModel.hasUnsuccessfulItemsToClean
        )
    }

    private static func makeStructureSignature(
        active: [TranscriptionJob],
        queued: [TranscriptionJob],
        finished: [FinishedJobItem],
        primaryCompletedID: UUID?,
        hasUnsuccessfulItemsToClean: Bool
    ) -> ListStructureSignature {
        ListStructureSignature(
            activeIDs: active.map(\.id),
            queuedIDs: queued.map(\.id),
            primaryFinishedIDs: finished.prefix(visibleFinishedLimit).map(\.id),
            olderFinishedCount: max(0, finished.count - visibleFinishedLimit),
            primaryCompletedID: primaryCompletedID,
            hasResidualBanner: finished.isEmpty && hasUnsuccessfulItemsToClean
        )
    }

    private static func isActiveSectionJob(_ job: TranscriptionJob, activeJobID: UUID?) -> Bool {
        (job.id == activeJobID && !job.stage.isTerminal)
            || job.isCloudRecoveryPaused
            || (!job.stage.isTerminal && job.stage != .queued)
    }

    private static func activeJobs(for viewModel: AppViewModel) -> [TranscriptionJob] {
        let activeID = viewModel.activeJobID
        return viewModel.jobs.filter { isActiveSectionJob($0, activeJobID: activeID) }
    }

    private static func queuedJobs(for viewModel: AppViewModel) -> [TranscriptionJob] {
        let activeID = viewModel.activeJobID
        return viewModel.jobs.filter { !isActiveSectionJob($0, activeJobID: activeID) && $0.stage == .queued }
    }

    private static func finishedItems(for viewModel: AppViewModel) -> [FinishedJobItem] {
        let activeID = viewModel.activeJobID
        let liveIDs = Set(viewModel.jobs.map(\.id))
        let liveFinished = viewModel.jobs
            .filter { !isActiveSectionJob($0, activeJobID: activeID) && $0.stage.isTerminal }
            .map(FinishedJobItem.live)
        let archivedFinished = viewModel.recentJobs
            .filter { !liveIDs.contains($0.id) }
            .map(FinishedJobItem.archived)

        return (liveFinished + archivedFinished).sorted { lhs, rhs in
            if lhs.sortDate != rhs.sortDate {
                return lhs.sortDate > rhs.sortDate
            }
            return lhs.id.uuidString < rhs.id.uuidString
        }
    }

    // MARK: - Completion Highlight & Expansion Bindings

    private func handlePotentialCompletionTransition(from oldID: UUID?, to newID: UUID?) {
        guard let completedID = oldID,
              completedID != newID,
              let job = viewModel.jobs.first(where: { $0.id == completedID }),
              job.stage == .completed,
              job.resolvedOutputCompleteness != .hasGaps
        else {
            return
        }

        highlightClearTask?.cancel()
        AppMotion.perform(AppMotion.celebrate, reduceMotion: reduceMotion) {
            recentlyCompletedHighlightID = completedID
        }

        highlightClearTask = Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(1400))
            guard !Task.isCancelled else { return }
            AppMotion.perform(AppMotion.highlightSettle, reduceMotion: reduceMotion) {
                if recentlyCompletedHighlightID == completedID {
                    recentlyCompletedHighlightID = nil
                }
            }
        }
    }

    private func expansionBinding(
        in storage: Binding<JobLogExpansionState>,
        for id: UUID
    ) -> Binding<Bool> {
        Binding(
            get: { storage.wrappedValue.isExpanded(id) },
            set: { storage.wrappedValue.setExpanded($0, for: id) }
        )
    }

    static func organizeMenuTitle(finishedUnsuccessfulCount: Int, cleanableRecoveryItemCount: Int) -> String {
        if finishedUnsuccessfulCount > 0 {
            return "整理 · \(finishedUnsuccessfulCount) 筆未成功"
        }
        if cleanableRecoveryItemCount > 0 {
            return "整理 · \(cleanableRecoveryItemCount) 項暫存"
        }
        return "整理"
    }

    private var organizeMenuTitle: String {
        let finishedUnsuccessfulCount = max(0, viewModel.unsuccessfulJobCount - viewModel.pausedUnsuccessfulJobCount)
        return Self.organizeMenuTitle(
            finishedUnsuccessfulCount: finishedUnsuccessfulCount,
            cleanableRecoveryItemCount: viewModel.cleanableRecoveryItemCount
        )
    }

    private var unsuccessfulCleanupButtonTitle: String {
        let records = viewModel.unsuccessfulJobCount
        if records > 0 {
            let paused = viewModel.pausedUnsuccessfulJobCount
            let pausedSuffix = paused > 0 ? "（含 \(paused) 筆暫停中）" : ""
            return "清除未成功項目（\(records)）\(pausedSuffix)"
        }
        return "清除殘留暫存（\(viewModel.cleanableRecoveryItemCount)）"
    }

    private var residualCleanupBanner: some View {
        InlineCallout(color: AppColors.warning) {
            HStack(alignment: .center, spacing: AppSpacing.md) {
                Image(systemName: "xmark.bin")
                    .foregroundStyle(AppColors.warning)

                VStack(alignment: .leading, spacing: 2) {
                    Text(
                        viewModel.unsuccessfulJobCount > 0
                            ? "有 \(viewModel.unsuccessfulJobCount) 筆未完成／暫停紀錄與殘留暫存可清理"
                            : "偵測到 \(viewModel.cleanableRecoveryItemCount) 項先前未完成留下的暫存／復原目錄"
                    )
                    .font(.caption.weight(.semibold))
                    Text("一鍵清除不會動到原始錄音或已完成的文字稿。")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }

                Spacer()

                Button("檢視詳情…") {
                    viewModel.refreshRecoveryScan()
                }
                .buttonStyle(.borderless)
                .font(.caption)

                Button(role: .destructive) {
                    viewModel.requestUnsuccessfulCleanup()
                } label: {
                    Text("一鍵清除")
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .disabled(viewModel.isUnsuccessfulCleanupRunning)
            }
        }
    }
}
