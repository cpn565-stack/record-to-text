import AppKit
import RecordToTextCore
import SwiftUI
import UniformTypeIdentifiers

struct MainView: View {
    @ObservedObject var viewModel: AppViewModel
    @ObservedObject private var scheduler: QueueSchedulerController
    @ObservedObject private var recovery: RecoveryCleanupController
    @ObservedObject private var batch: OpenAIBatchController
    @ObservedObject private var queueSleep: QueueCompletionSleepCoordinator
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var isDropTargeted = false
    @State private var logExpansion = JobLogExpansionState()
    @State private var recentDiagnosticsExpansion = JobLogExpansionState()
    @State private var availableCompletedOutputID: UUID?

    init(viewModel: AppViewModel) {
        self.viewModel = viewModel
        self.scheduler = viewModel.queueScheduler
        self.recovery = viewModel.recoveryCleanup
        self.batch = viewModel.openAIBatch
        self.queueSleep = viewModel.queueSleep
    }

    var body: some View {
        let showsQueueActionBar = QueueActionBar.shouldShow(for: viewModel)

        ZStack {
        ScrollViewReader { proxy in
        ScrollView {
            VStack(alignment: .leading, spacing: AppSpacing.xl) {
                if let pending = recovery.pendingCleanup, !recovery.isUnsuccessfulCleanupRunning {
                    HStack {
                        Label("上次清理中斷，尚有 \(pending.remaining.count) 個目錄待核對", systemImage: "exclamationmark.triangle")
                        Spacer()
                        Button("核對並繼續清理") { Task { await recovery.reconcileCleanup() } }
                    }
                }
                if let message = recovery.recoveryMessage {
                    HStack {
                        Label(message, systemImage: "arrow.counterclockwise")
                        Spacer()
                        Button("查看復原清單") { recovery.refreshRecoveryScan() }
                    }.font(.callout)
                }
                if let error = viewModel.jobPersistenceError {
                    persistenceErrorCallout(error)
                }

                if scheduler.isWaitingForStartup {
                    waitingForStartupCallout
                }

                ComposerView(
                    viewModel: viewModel,
                    isDropTargeted: isDropTargeted,
                    hasAvailableCompletedOutput: availableCompletedOutputID != nil
                )

                JobListView(
                    viewModel: viewModel,
                    logExpansion: $logExpansion,
                    recentDiagnosticsExpansion: $recentDiagnosticsExpansion,
                    onAvailableCompletedOutputChanged: { availableCompletedOutputID = $0 }
                )
            }
            .frame(maxWidth: 920, alignment: .leading)
            .padding(.horizontal, AppSpacing.xxl)
            .padding(.vertical, AppSpacing.xl)
            .frame(maxWidth: .infinity)
        }
        .onChange(of: scheduler.focusPausedRequest) { _, _ in
            if let id = viewModel.jobs.first(where: \.isCloudRecoveryPaused)?.id { proxy.scrollTo(id, anchor: .center) }
        }
        .onChange(of: viewModel.returningToRow) { _, id in
            if let id { proxy.scrollTo(id, anchor: .center) }
        }
        }
        .opacity(viewModel.reader == nil ? 1 : 0)
        .allowsHitTesting(viewModel.reader == nil)
        .accessibilityHidden(viewModel.reader != nil)
        .disabled(viewModel.reader != nil)
        if let reader = viewModel.reader { TranscriptReader(viewModel: viewModel, session: reader).id(reader.id) }
        }
        .background(AppColors.canvas)
        .sheet(isPresented: Binding(get: { batch.confirmingAudio }, set: { if !$0 { batch.cancelAudioBatch() } })) {
            AudioBatchSheet(model: viewModel)
        }
        .onDisappear { viewModel.reader?.stop(); viewModel.reader?.reviewTask?.cancel() }
        .safeAreaInset(edge: .bottom, spacing: 0) {
            ZStack(alignment: .bottom) {
                if showsQueueActionBar {
                    QueueActionBar(viewModel: viewModel)
                        .transition(
                            AppMotion.transition(
                                .move(edge: .bottom).combined(with: .opacity),
                                reduceMotion: reduceMotion
                            )
                        )
                }
            }
            .animation(AppMotion.resolved(AppMotion.layout, reduceMotion: reduceMotion), value: showsQueueActionBar)
        }
        .contentShape(Rectangle())
        // Keep one file-drop destination on the entire viewport, including
        // the queue and empty margins. Finder supplies `public.file-url`;
        // preserve the explicit provider decoding used by the import flow.
        .onDrop(of: [UTType.fileURL], isTargeted: $isDropTargeted) { providers in
            handleFileDrop(providers)
        }
        .overlay {
            ZStack(alignment: .top) {
                if isDropTargeted {
                    RoundedRectangle(cornerRadius: AppRadius.composer)
                        .strokeBorder(AppColors.accent, lineWidth: 2)
                        .padding(AppSpacing.xs)
                        .transition(.opacity)

                    Label("放開以加入錄音佇列", systemImage: "arrow.down.doc.fill")
                        .font(.callout.weight(.semibold))
                        .foregroundStyle(AppColors.accent)
                        .padding(.horizontal, AppSpacing.lg)
                        .padding(.vertical, 10)
                        .adaptiveGlassSurface(in: Capsule())
                        .padding(.top, AppSpacing.md + AppSpacing.xs)
                        .transition(
                            AppMotion.transition(
                                .appBlurScale(radius: 6, scale: 0.94, yOffset: -8),
                                reduceMotion: reduceMotion
                            )
                        )
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
            .allowsHitTesting(false)
            .accessibilityHidden(true)
            .animation(AppMotion.resolved(AppMotion.snappy, reduceMotion: reduceMotion), value: isDropTargeted)
        }
        .navigationSubtitle(navigationSubtitleText)
        .toolbar {
            ToolbarItemGroup(placement: .primaryAction) {
                HStack(spacing: 6) {
                    ToolbarModelMenu(viewModel: viewModel)
                    ToolbarThinkingMenu(viewModel: viewModel)
                }

                Button {
                    viewModel.isGlossaryManagerPresented = true
                } label: {
                    Label("詞庫管理", systemImage: "text.book.closed")
                }
                .help("詞庫管理（⌘⇧L）：編輯共用詞彙與專案詞庫")
                .accessibilityLabel("詞庫管理")
                .accessibilityHint("開啟詞庫管理視窗")

                ToolbarToolsMenu(viewModel: viewModel)

                SettingsLink {
                    Label("設定", systemImage: "gearshape")
                }
                .help("設定（⌘,）：輸出位置、轉錄引擎、模型與進階選項")
                .accessibilityLabel("設定")
                .accessibilityHint("開啟 App 設定")
            }
        }
        .sheet(isPresented: $viewModel.isPromptPreviewPresented) {
            PromptPreviewView(
                prompt: viewModel.promptPreview,
                termCount: viewModel.promptTermCount
            )
            .tint(AppColors.accent)
        }
        .sheet(isPresented: $viewModel.isGlossaryManagerPresented) {
            GlossaryManagerView(viewModel: viewModel)
                .tint(AppColors.accent)
        }
        .sheet(isPresented: $viewModel.isEnvironmentPresented) {
            EnvironmentCheckView(viewModel: viewModel)
                .tint(AppColors.accent)
        }
        .sheet(isPresented: $recovery.isRecoveryScanPresented) {
            RecoveryScanView(viewModel: viewModel)
                .tint(AppColors.accent)
        }
        .sheet(isPresented: $viewModel.isOnboardingPresented) {
            OnboardingView(viewModel: viewModel)
                .tint(AppColors.accent)
                .interactiveDismissDisabled()
        }
        .alert(item: $viewModel.alert) { item in
            Alert(
                title: Text(item.title),
                message: Text(item.message),
                dismissButton: .default(Text("好"))
            )
        }
        .confirmationDialog(
            "這些檔案已在佇列中",
            isPresented: $viewModel.isDuplicateConfirmationPresented,
            titleVisibility: .visible
        ) {
            Button("仍然加入") {
                viewModel.confirmDuplicateFiles()
            }
            Button("略過重複檔案", role: .cancel) {
                viewModel.discardDuplicateFiles()
            }
        } message: {
            Text("重複加入會各自產生一份工作與輸出檔。")
        }
        .confirmationDialog(
            "目前後端不支援專有名詞提示",
            isPresented: Binding(
                get: { scheduler.isPromptConsentPresented },
                set: { isPresented in
                    if !isPresented, scheduler.isPromptConsentPresented {
                        scheduler.declineRetryWithoutGlossaryPrompt()
                    }
                }
            ),
            titleVisibility: .visible
        ) {
            Button("不用詞庫重試") {
                scheduler.retryWithoutGlossaryPrompt()
            }
            Button("保留失敗狀態", role: .cancel) {
                scheduler.declineRetryWithoutGlossaryPrompt()
            }
        } message: {
            Text("只有明確選擇後，record-to-text 才會在不套用專有名詞的情況下重試。")
        }
        .sheet(isPresented: $recovery.isUnsuccessfulCleanupConfirmationPresented) {
            CleanupSheet(viewModel: viewModel)
        }
        .tint(AppColors.accent)
    }

    private var navigationSubtitleText: String {
        if scheduler.isWaitingForStartup {
            return "正在載入啟動資料，完成後會開始"
        }
        if let active = viewModel.activeJob {
            if scheduler.isCancellingCurrentJob { return "正在取消：\(active.displayName)" }
            let totalPending = max(1, 1 + viewModel.queuedJobCount)
            if totalPending > 1 {
                return "轉錄中（1／\(totalPending)）：\(active.displayName)"
            }
            return "轉錄中：\(active.displayName)"
        }
        if viewModel.jobs.contains(where: \.isCloudRecoveryPaused) {
            return "已暫停 · 等待恢復或手動重送"
        }
        if viewModel.hasQueuedJobs {
            return viewModel.queueSettingsSummary.text
        }
        return recovery.hasFinishedJobs ? "最近的轉錄紀錄" : "加入錄音，開始轉文字"
    }

    private func persistenceErrorCallout(_ error: String) -> some View {
        InlineCallout(color: AppColors.warning) {
            HStack(alignment: .center, spacing: AppSpacing.md) {
                Image(systemName: "exclamationmark.triangle.fill")
                    .foregroundStyle(AppColors.warning)
                VStack(alignment: .leading, spacing: 3) {
                    Text("工作紀錄尚未儲存")
                        .font(.subheadline.weight(.semibold))
                    Text(error)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .textSelection(.enabled)
                }
                Spacer()
                Button("重試儲存") {
                    Task { await viewModel.retryJobPersistence() }
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
            }
        }
    }

    private var waitingForStartupCallout: some View {
        InlineCallout(color: AppColors.accent) {
            HStack(spacing: AppSpacing.md) {
                ProgressView()
                    .controlSize(.small)
                Text("正在載入啟動資料，完成後會開始")
                    .font(AppTypography.rowMeta)
                Spacer()
                Button("取消開始", action: scheduler.cancelPendingStart)
                    .buttonStyle(.bordered)
                    .controlSize(.small)
            }
        }
    }

    private func handleFileDrop(_ providers: [NSItemProvider]) -> Bool {
        guard !providers.isEmpty else {
            return false
        }

        viewModel.beginFileImport()
        Task { @MainActor in
            defer { viewModel.endFileImport() }
            let urls = await Self.fileURLs(from: providers)
            viewModel.addFiles(urls)
        }
        return true
    }

    private static func fileURLs(from providers: [NSItemProvider]) async -> [URL] {
        var urls: [URL] = []
        for provider in providers {
            guard let url = await fileURL(from: provider) else {
                continue
            }
            urls.append(url)
        }
        return urls
    }

    private static func fileURL(from provider: NSItemProvider) async -> URL? {
        guard provider.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier) else {
            return nil
        }

        return await withCheckedContinuation { continuation in
            provider.loadItem(
                forTypeIdentifier: UTType.fileURL.identifier,
                options: nil
            ) { item, _ in
                continuation.resume(returning: parseDroppedFileURL(item))
            }
        }
    }

    private static func parseDroppedFileURL(_ item: NSSecureCoding?) -> URL? {
        if let url = item as? URL, url.isFileURL {
            return url
        }
        if let url = item as? NSURL, url.isFileURL {
            return url as URL
        }
        if let string = item as? String {
            return parseDroppedFileURLString(string)
        }
        if let data = item as? Data {
            return parseDroppedFileURLString(String(decoding: data, as: UTF8.self))
        }
        return nil
    }

    private static func parseDroppedFileURLString(_ value: String) -> URL? {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            return nil
        }
        if let url = URL(string: trimmed), url.isFileURL {
            return url
        }
        let url = URL(fileURLWithPath: trimmed)
        return url.isFileURL ? url : nil
    }
}
