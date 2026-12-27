import AppKit
import Darwin
import SwiftUI
import UserNotifications

@MainActor
final class RecordToTextAppDelegate: NSObject, NSApplicationDelegate, UNUserNotificationCenterDelegate {
    weak var viewModel: AppViewModel?
    private var terminationPending = false

    func applicationDidFinishLaunching(_ notification: Notification) {
        if Bundle.main.bundleIdentifier != nil {
            UNUserNotificationCenter.current().delegate = self
        }
    }

    nonisolated func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        willPresent notification: UNNotification,
        withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void
    ) {
        completionHandler([.banner, .sound])
    }

    nonisolated func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        didReceive response: UNNotificationResponse,
        withCompletionHandler completionHandler: @escaping () -> Void
    ) {
        let identifier = response.notification.request.identifier
        Task { @MainActor [weak self] in
            NSApp?.activate(ignoringOtherApps: true)
            self?.viewModel?.handleNotificationActivation(jobIDString: identifier)
            completionHandler()
        }
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        if terminationPending { return .terminateLater }
        guard let viewModel else {
            return .terminateNow
        }
        guard viewModel.mayLeaveReader() else { return .terminateCancel }
        if viewModel.hasActiveJob || viewModel.trialState.isRunning {
            let alert = NSAlert()
            alert.alertStyle = .warning
            alert.messageText = "轉錄仍在進行"
            alert.informativeText = viewModel.trialState.isRunning
                ? "離開會停止試轉。若 OpenAI 已收到請求，仍可能計費。"
                : "現在離開會停止目前工作。佇列中的其他工作也不會繼續執行。"
            alert.addButton(withTitle: "繼續轉錄")
            alert.addButton(withTitle: "停止工作並離開")

            guard alert.runModal() == .alertSecondButtonReturn else {
                return .terminateCancel
            }
        }
        terminationPending = true
        Task { @MainActor in
            await viewModel.stopAllForTermination()
            while true {
                do {
                    try await viewModel.saveLatestJobsForTermination()
                    sender.reply(toApplicationShouldTerminate: true)
                    return
                } catch {
                    let alert = NSAlert()
                    alert.alertStyle = .warning
                    alert.messageText = "工作紀錄尚未儲存"
                    alert.informativeText = "\(error.localizedDescription)\n\n仍然退出可能遺失最新工作狀態；已輸出的文字檔不會因此刪除。"
                    alert.addButton(withTitle: "重試儲存")
                    alert.addButton(withTitle: "取消退出")
                    alert.addButton(withTitle: "仍然退出")
                    switch alert.runModal() {
                    case .alertFirstButtonReturn: continue
                    case .alertSecondButtonReturn:
                        viewModel.cancelTermination()
                        self.terminationPending = false
                        sender.reply(toApplicationShouldTerminate: false)
                    default: sender.reply(toApplicationShouldTerminate: true)
                    }
                    return
                }
            }
        }
        return .terminateLater
    }
}

@main
@MainActor
struct RecordToTextApp: App {
    init() {
        // A helper can exit between checking the pipe and writing a request.
        signal(SIGPIPE, SIG_IGN)
    }

    @NSApplicationDelegateAdaptor(RecordToTextAppDelegate.self)
    private var appDelegate

    @Environment(\.openWindow) private var openWindow
    @StateObject private var viewModel = AppViewModel(openAIStore: KeychainGoogleAIStudioCredentialStore(account: "openai-api-key"))

    var body: some Scene {
        Window("record-to-text", id: "main") {
            MainView(viewModel: viewModel)
                .tint(AppColors.accent)
                .frame(minWidth: 760, minHeight: 680)
                .onAppear {
                    appDelegate.viewModel = viewModel
                }
                .onDisappear {
                    guard !viewModel.isTerminating, let reader = viewModel.reader else { return }
                    reader.stop()
                    reader.reviewTask?.cancel()
                    // Keep the single window and its editing session available after
                    // cancelling a close or if an asynchronous save fails.
                    viewModel.leaveReader()
                    if viewModel.reader === reader {
                        Task { @MainActor in
                            await Task.yield()
                            if viewModel.reader === reader { openWindow(id: "main") }
                        }
                    }
                }
        }
        .defaultSize(width: 900, height: 780)
        .commands {
            CommandGroup(replacing: .newItem) {
                Button("選擇錄音檔…") {
                    viewModel.chooseAudioFiles()
                }
                .keyboardShortcut("o", modifiers: .command)
            }

            CommandMenu("轉錄") {
                TranscriptionMenuCommands(viewModel: viewModel)
            }
        }

        Settings {
            SettingsView(viewModel: viewModel)
                .tint(AppColors.accent)
        }
    }
}

private struct TranscriptionMenuCommands: View {
    @ObservedObject var viewModel: AppViewModel
    @ObservedObject private var scheduler: QueueSchedulerController
    @ObservedObject private var recovery: RecoveryCleanupController
    @ObservedObject private var batch: OpenAIBatchController

    init(viewModel: AppViewModel) {
        self.viewModel = viewModel
        self.scheduler = viewModel.queueScheduler
        self.recovery = viewModel.recoveryCleanup
        self.batch = viewModel.openAIBatch
    }

    var body: some View {
        Button("開始轉文字") {
            scheduler.startQueuedJobs()
        }
        .keyboardShortcut(.return, modifiers: .command)
        .disabled(!viewModel.canRequestStart)

        Button("取消目前工作") {
            scheduler.cancelCurrentJob()
        }
        .keyboardShortcut(".", modifiers: .command)
        .disabled(!viewModel.canRequestCancel)

        Divider()

        Button("詞庫管理…") {
            viewModel.isGlossaryManagerPresented = true
        }
        .keyboardShortcut("l", modifiers: [.command, .shift])

        Button("合併文字稿…") {
            viewModel.chooseAndMergeTranscriptFiles()
        }
        .keyboardShortcut("m", modifiers: [.command, .shift])

        if let reader = viewModel.reader, reader.edition != nil {
            Divider()
            ReaderModeCommand(session: reader)
        }

        Divider()

        Button("環境檢查…") {
            viewModel.refreshEnvironment()
            viewModel.isEnvironmentPresented = true
        }

        Button("復原掃描…") {
            recovery.refreshRecoveryScan()
        }

        Button("清除未成功項目與殘留檔…") {
            recovery.requestUnsuccessfulCleanup()
        }
        .disabled(!recovery.hasUnsuccessfulItemsToClean || recovery.isUnsuccessfulCleanupRunning)
    }
}

private struct ReaderModeCommand: View {
    @ObservedObject var session: ReaderSession

    var body: some View {
        Button(session.isReading ? "切換至核對版" : "切換至閱讀版") {
            session.setReading(!session.isReading)
        }
        .keyboardShortcut("r", modifiers: [.command, .option])
        .disabled(!session.canNavigateEdition)
    }
}
