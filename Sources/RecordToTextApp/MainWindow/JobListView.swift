import AppKit
import RecordToTextCore
import SwiftUI

/// Borderless sectioned job list placed directly on the window background:
/// 進行中 (Active) -> 等待中 (Queued) -> 已結束 (Finished, with collapsible older history).
struct JobListView: View {
    @ObservedObject var viewModel: AppViewModel
    @Binding var logExpansion: JobLogExpansionState
    @Binding var recentDiagnosticsExpansion: JobLogExpansionState
    var onAvailableCompletedOutputChanged: (UUID?) -> Void = { _ in }

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Namespace private var jobCardNamespace

    @State private var previewURL: URL?
    @State private var isClearFinishedJobsPresented = false
    @State private var isOlderHistoryExpanded = false
    @State private var previousActiveJobID: UUID?
    @State private var recentlyCompletedHighlightID: UUID?
    @State private var highlightClearTask: Task<Void, Never>?
    @State private var missingOutputIDs: Set<UUID> = []
    @State private var preferredOutputID: UUID?
    @State private var lastReportedOutputID: UUID?
    @State private var hasReportedOutput = false
    @State private var outputLookupTask: Task<Void, Never>?
    @State private var historyOrderCache = HistoryOrderCache()
    @State private var historyDateLabelCache = HistoryDateLabelCache()

    struct ListStructureSignature: Equatable {
        let activeIDs: [UUID]
        let attentionIDs: [UUID]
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

        var recordedDate: Date? {
            switch self {
            case let .live(job): return job.completedAt ?? job.startedAt ?? job.createdAt
            case let .archived(summary): return summary.completedAt ?? summary.startedAt
            }
        }

        var presentation: HistoryRowPresentation {
            switch self {
            case let .live(job): return HistoryRowPresentation(job: job)
            case let .archived(summary): return HistoryRowPresentation(summary: summary)
            }
        }

        var outputPath: String? {
            switch self {
            case let .live(job): return job.outputPath
            case let .archived(summary): return summary.outputPath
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
        let processing = active.filter { !$0.isCloudRecoveryPaused }
        let attention = active.filter(\.isCloudRecoveryPaused)
        let queued = Self.queuedJobs(for: viewModel)
        let finished = Self.finishedItems(for: viewModel, orderCache: historyOrderCache)
        // Row promotion and the workspace import CTA share the same confirmed
        // result. A row-local stat must not create a second primary action.
        let primaryCompletedID = preferredOutputID
        let outputCandidates = finished.filter(\.isSeamlessCompleted).map {
            HistoryOutputCandidate(id: $0.id, path: $0.outputPath)
        }
        let structureSignature = Self.makeStructureSignature(
            active: active, queued: queued, finished: finished,
            primaryCompletedID: primaryCompletedID,
            hasUnsuccessfulItemsToClean: viewModel.hasUnsuccessfulItemsToClean
        )
        let rowTransition = AppMotion.transition(.opacity, reduceMotion: reduceMotion)

        VStack(alignment: .leading, spacing: AppSpacing.xl) {
            if !processing.isEmpty {
                VStack(alignment: .leading, spacing: AppSpacing.sm) {
                    sectionTitle("目前工作")
                    ForEach(processing) { job in
                        JobRowView(
                            job: job, viewModel: viewModel,
                            isLogExpanded: expansionBinding(in: $logExpansion, for: job.id),
                            onQuickLook: { previewURL = $0 }
                        )
                        .matchedGeometryEffect(id: job.id, in: jobCardNamespace)
                        .transition(rowTransition)
                    }
                }
            }

            if !attention.isEmpty {
                VStack(alignment: .leading, spacing: AppSpacing.sm) {
                    sectionTitle(attention.count > 1 ? "需處理 · \(attention.count)" : "需處理")
                    ForEach(attention) { job in
                        JobRowView(
                            job: job, viewModel: viewModel,
                            isLogExpanded: expansionBinding(in: $logExpansion, for: job.id),
                            isPrimaryAttention: attention.first?.id == job.id
                                && viewModel.workspacePresentation.primaryAction(hasAvailableCompletedOutput: preferredOutputID != nil) == .resolveAttention,
                            onQuickLook: { previewURL = $0 }
                        )
                        .matchedGeometryEffect(id: job.id, in: jobCardNamespace)
                        .transition(rowTransition)
                    }
                }
            }

            if !queued.isEmpty {
                VStack(alignment: .leading, spacing: AppSpacing.sm) {
                    sectionTitle("等待中 · \(queued.count)")
                    VStack(spacing: 0) {
                        ForEach(Array(queued.enumerated()), id: \.element.id) { index, job in
                            JobRowView(
                                job: job, viewModel: viewModel,
                                isLogExpanded: expansionBinding(in: $logExpansion, for: job.id),
                                queuePosition: index + 1,
                                onQuickLook: { previewURL = $0 }
                            )
                            .matchedGeometryEffect(id: job.id, in: jobCardNamespace)
                            .transition(rowTransition)
                        }
                    }
                }
            }

            if !finished.isEmpty {
                let primarySlice = Array(finished.prefix(Self.visibleFinishedLimit))
                let olderSlice = Array(finished.dropFirst(Self.visibleFinishedLimit))
                VStack(alignment: .leading, spacing: AppSpacing.sm) {
                    HStack(spacing: AppSpacing.md) {
                        sectionTitle("最近紀錄 · \(finished.count)")
                        Spacer()
                        organizeMenu
                    }

                    if let preferredOutputID,
                       !isOlderHistoryExpanded,
                       let olderResult = olderSlice.first(where: { $0.id == preferredOutputID }) {
                        olderOutputShortcut(olderResult)
                    }

                    ForEach(Self.dateSections(primarySlice, labelCache: historyDateLabelCache)) { section in
                        historyDateHeading(section.bucket.title)
                        VStack(spacing: 0) {
                            ForEach(section.items) { item in
                                finishedRow(for: item, primaryCompletedID: primaryCompletedID)
                                    .matchedGeometryEffect(id: item.id, in: jobCardNamespace)
                                    .transition(rowTransition)
                            }
                        }
                    }

                    if !olderSlice.isEmpty {
                        Button {
                            AppMotion.perform(AppMotion.layout, reduceMotion: reduceMotion) {
                                isOlderHistoryExpanded.toggle()
                            }
                        } label: {
                            Label(
                                isOlderHistoryExpanded ? "收合較早紀錄（\(olderSlice.count)）" : "顯示較早紀錄（\(olderSlice.count)）",
                                systemImage: isOlderHistoryExpanded ? "chevron.down" : "chevron.right"
                            )
                            .font(.subheadline.weight(.medium))
                            .frame(minHeight: 28)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .foregroundStyle(.secondary)
                        .accessibilityValue(isOlderHistoryExpanded ? "已展開" : "已收合")
                        if isOlderHistoryExpanded {
                            LazyVStack(alignment: .leading, spacing: 0) {
                                ForEach(Self.dateSections(olderSlice, labelCache: historyDateLabelCache)) { section in
                                    historyDateHeading(section.bucket.title)
                                    ForEach(section.items) { item in
                                        finishedRow(for: item, primaryCompletedID: primaryCompletedID)
                                    }
                                }
                            }
                            .transition(rowTransition)
                        }
                    }
                }
            } else if viewModel.hasUnsuccessfulItemsToClean {
                residualCleanupBanner
            }
        }
        .animation(AppMotion.resolved(AppMotion.layout, reduceMotion: reduceMotion), value: structureSignature)
        .transcriptQuickLookPreview($previewURL)
        .onAppear {
            previousActiveJobID = viewModel.activeJobID
            refreshPreferredOutput(outputCandidates)
        }
        .onChange(of: outputCandidates) { _, candidates in
            refreshPreferredOutput(candidates)
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            refreshPreferredOutput(outputCandidates)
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
            outputLookupTask?.cancel()
        }
        .confirmationDialog(
            "刪除全部已結束的工作？",
            isPresented: $isClearFinishedJobsPresented,
            titleVisibility: .visible
        ) {
            Button("刪除全部已結束", role: .destructive) { viewModel.removeAllFinishedJobs() }
            Button("取消", role: .cancel) {}
        } message: {
            Text(viewModel.finishedCleanupPreview.message)
        }
    }

    private func sectionTitle(_ title: String) -> some View {
        Text(title).font(AppTypography.sectionTitle)
    }

    private func historyDateHeading(_ title: String) -> some View {
        Text(title)
            .font(.system(size: 12, weight: .medium))
            .foregroundStyle(.secondary)
            .padding(.leading, AppSpacing.md)
            .padding(.top, AppSpacing.sm)
            .padding(.bottom, 4)
    }

    private struct DateSection: Identifiable {
        let bucket: HistoryDateBucket
        var items: [FinishedJobItem]
        var id: Date? { bucket.id }
    }

    private static func dateSections(_ items: [FinishedJobItem], labelCache: HistoryDateLabelCache) -> [DateSection] {
        var sections: [DateSection] = []
        let now = Date()
        let calendar = Calendar.current
        let buckets = labelCache.buckets(for: items.map(\.recordedDate), now: now, calendar: calendar)
        for (item, bucket) in zip(items, buckets) {
            if sections.last?.bucket.id == bucket.id, !sections.isEmpty {
                sections[sections.count - 1].items.append(item)
            } else {
                sections.append(DateSection(bucket: bucket, items: [item]))
            }
        }
        return sections
    }

    private var organizeMenu: some View {
        Menu {
            if viewModel.hasUnsuccessfulItemsToClean {
                Button { viewModel.requestUnsuccessfulCleanup() } label: {
                    Label(unsuccessfulCleanupButtonTitle + "…", systemImage: "xmark.bin")
                }
                .disabled(viewModel.isUnsuccessfulCleanupRunning)
            }
            if viewModel.hasUnsuccessfulItemsToClean && viewModel.hasClearableFinishedJobs { Divider() }
            if viewModel.hasClearableFinishedJobs {
                Button(role: .destructive) { viewModel.freezeFinished(); isClearFinishedJobsPresented = true } label: {
                    Label("刪除全部已結束…", systemImage: "trash")
                }
            }
        } label: {
            Text(organizeMenuTitle)
        }
        .menuStyle(.borderlessButton)
        .fixedSize()
        .font(.callout)
        .help("清除未成功項目與殘留暫存，或只移除已結束紀錄；確認前會列出暫停工作影響")
        .accessibilityLabel("整理工作紀錄")
    }

    private func olderOutputShortcut(_ item: FinishedJobItem) -> some View {
        HStack(spacing: AppSpacing.sm) {
            Image(systemName: "doc.text").foregroundStyle(.secondary)
            VStack(alignment: .leading, spacing: 2) {
                Text("較早紀錄中的可用文字稿").font(.system(size: 12)).foregroundStyle(.secondary)
                Text(item.presentation.title)
                    .font(.subheadline).lineLimit(1).truncationMode(.middle)
                    .help(item.presentation.title)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            Button("打開文字檔") { openOutput(item) }
                .modifier(AttentionActionStyle(isProminent: viewModel.workspacePresentation.allowsProminentCompletedOutput))
                .controlSize(.small)
            Button("顯示紀錄") { isOlderHistoryExpanded = true }
                .buttonStyle(.borderless)
                .controlSize(.small)
        }
        .padding(.horizontal, AppSpacing.md)
        .padding(.vertical, 8)
    }

    private func openOutput(_ item: FinishedJobItem) {
        switch item {
        case let .live(job): viewModel.openOutput(for: job)
        case let .archived(summary): viewModel.openOutput(for: summary)
        }
    }

    private func refreshPreferredOutput(_ candidates: [HistoryOutputCandidate]) {
        outputLookupTask?.cancel()
        if let preferredOutputID, !candidates.contains(where: { $0.id == preferredOutputID }) {
            reportPreferredOutput(nil)
        }
        outputLookupTask = Task { @MainActor in
            let result = await HistoryOutputResolver.resolve(candidates)
            guard !Task.isCancelled else { return }
            AppMotion.performWithoutAnimation {
                for (id, available) in result.checked {
                    if available { missingOutputIDs.remove(id) } else { missingOutputIDs.insert(id) }
                }
                reportPreferredOutput(result.availableID)
            }
        }
    }

    private func reportPreferredOutput(_ id: UUID?) {
        preferredOutputID = id
        if !hasReportedOutput || lastReportedOutputID != id {
            hasReportedOutput = true
            lastReportedOutputID = id
            onAvailableCompletedOutputChanged(id)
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
        if !isAvailable && preferredOutputID == id {
            reportPreferredOutput(nil)
            let candidates = Self.finishedItems(for: viewModel, orderCache: historyOrderCache)
                .filter(\.isSeamlessCompleted)
                .map { HistoryOutputCandidate(id: $0.id, path: $0.outputPath) }
            refreshPreferredOutput(candidates)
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
            attentionIDs: active.filter(\.isCloudRecoveryPaused).map(\.id),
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

    private static func finishedItems(
        for viewModel: AppViewModel,
        orderCache: HistoryOrderCache? = nil
    ) -> [FinishedJobItem] {
        let activeID = viewModel.activeJobID
        let liveIDs = Set(viewModel.jobs.map(\.id))
        let liveFinished = viewModel.jobs
            .filter { !isActiveSectionJob($0, activeJobID: activeID) && $0.stage.isTerminal }
            .map(FinishedJobItem.live)
        let archivedFinished = viewModel.recentJobs
            .filter { !liveIDs.contains($0.id) }
            .map(FinishedJobItem.archived)

        let items = liveFinished + archivedFinished
        if let orderCache {
            let indexed = Dictionary(uniqueKeysWithValues: items.map { ($0.id, $0) })
            return orderCache.orderedIDs(for: items.map { HistoryOrderingEntry(id: $0.id, date: $0.sortDate) })
                .compactMap { indexed[$0] }
        }
        return items.sorted { lhs, rhs in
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
