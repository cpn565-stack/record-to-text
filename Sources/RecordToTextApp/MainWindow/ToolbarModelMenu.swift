import RecordToTextCore
import SwiftUI

/// Grouped provider/model selector for the unified macOS toolbar.
struct ToolbarModelMenu: View {
    @ObservedObject var viewModel: AppViewModel
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private static let aiStudioChoices: [QuickTranscriptionChoice] = [
        .aiStudioGemini4Neon,
        .aiStudioGemini4Hydrogen,
        .aiStudioGemini4Carbon,
        .aiStudioGemini4Argon
    ]

    private static let vertexChoices: [QuickTranscriptionChoice] = [
        .vertexGemini4Neon,
        .vertexGemini4Hydrogen,
        .vertexGemini4Carbon,
        .vertexGemini4Argon
    ]

    var body: some View {
        Menu {
            if Self.showsCustomSelectionHeader(for: viewModel) {
                Section("目前自訂／進階選擇") {
                    Button {} label: {
                        Label(
                            JobModelDisplayHelper.currentEngineSummary(viewModel.settings),
                            systemImage: "checkmark"
                        )
                    }
                    .disabled(true)
                }
            }

            Section("Google AI Studio") {
                ForEach(Self.aiStudioChoices) { choice in
                    choiceButton(for: choice)
                }
            }

            Section("Google Cloud Vertex AI") {
                ForEach(Self.vertexChoices) { choice in
                    choiceButton(for: choice)
                }
            }

            Section("OpenAI") {
                choiceButton(for: .openAIText)
                if viewModel.settings.openAI.enableDeep { choiceButton(for: .openAIDeep) }
            }

            Section("本機 Qwen（不上雲）") {
                ForEach(ASRModelDescriptor.currentAvailable) { model in
                    Button {
                        selectLocalModel(model.id)
                    } label: {
                        if isLocalModelSelected(model.id) {
                            Label(model.displayName, systemImage: "checkmark")
                        } else {
                            Text(model.displayName)
                        }
                    }
                }
            }

            Divider()

            SettingsLink {
                Label("更多模型與引擎設定…", systemImage: "slider.horizontal.3")
            }
        } label: {
            HStack(spacing: 6) {
                Image(systemName: JobModelDisplayHelper.backendIcon(viewModel.settings.backendType))
                    .foregroundStyle(AppColors.accent)
                    .contentTransition(reduceMotion ? .identity : .symbolEffect(.replace))
                Text(JobModelDisplayHelper.currentEngineSummary(viewModel.settings))
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .frame(maxWidth: 260, alignment: .leading)
            }
            .font(AppTypography.chipLabel)
        }
        .menuStyle(.button)
        .buttonStyle(.bordered)
        .buttonBorderShape(.capsule)
        .fixedSize(horizontal: false, vertical: true)
        .help(modelMenuHelpText)
        .accessibilityLabel("轉錄模型")
        .accessibilityValue(JobModelDisplayHelper.currentEngineSummary(viewModel.settings))
        .accessibilityHint("切換新錄音與一般等待工作的後端與模型；執行中與續跑工作保留原設定")
    }

    @ViewBuilder
    private func choiceButton(for choice: QuickTranscriptionChoice) -> some View {
        Button {
            viewModel.selectQuickTranscriptionChoice(choice)
        } label: {
            if viewModel.selectedQuickTranscriptionChoice == choice {
                Label(JobModelDisplayHelper.choiceMenuTitle(choice), systemImage: "checkmark")
            } else {
                Text(JobModelDisplayHelper.choiceMenuTitle(choice))
            }
        }
    }

    private func isLocalModelSelected(_ modelID: String) -> Bool {
        viewModel.settings.backendType == .localQwen && viewModel.settings.selectedModelID == modelID
    }

    static func showsCustomSelectionHeader(for viewModel: AppViewModel) -> Bool {
        if viewModel.selectedQuickTranscriptionChoice != nil {
            return false
        }
        if viewModel.settings.backendType == .localQwen,
           ASRModelDescriptor.currentAvailable.contains(where: { $0.id == viewModel.settings.selectedModelID })
        {
            return false
        }
        return true
    }

    private func selectLocalModel(_ modelID: String) {
        switch modelID {
        case ASRModelDescriptor.appleSiliconDefault.id:
            viewModel.selectQuickTranscriptionChoice(.qwen3ASR1_7B8bit)
        case ASRModelDescriptor.appleSiliconBF16.id:
            viewModel.selectQuickTranscriptionChoice(.qwen3ASR1_7BBF16)
        case ASRModelDescriptor.appleSilicon0_6B8bit.id:
            viewModel.selectQuickTranscriptionChoice(.qwen3ASR0_6B8bit)
        default:
            viewModel.setSetting(\.backendType, to: .localQwen)
            viewModel.setSelectedModelID(modelID)
            viewModel.refreshEnvironment()
        }
    }

    private var modelMenuHelpText: String {
        "套用至一般等待工作與下一筆錄音。執行中、檢查點與續跑工作保留原設定；詞庫、背景與輸出保留加入時內容。"
    }
}

/// Companion capsule right next to `ToolbarModelMenu` showing (and letting
/// the user switch) the active Gemini thinking level before starting jobs.
struct ToolbarThinkingMenu: View {
    @ObservedObject var viewModel: AppViewModel
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var supportedLevels: [GeminiThinkingLevel] {
        JobModelDisplayHelper.supportedThinkingLevels(viewModel.settings)
    }

    /// Gauge needle position mirrors the thinking level; xhigh keeps the warning triangle.
    static func leadingSymbolName(for level: GeminiThinkingLevel) -> String {
        switch level {
        case .low:
            return "gauge.with.dots.needle.33percent"
        case .medium:
            return "gauge.with.dots.needle.50percent"
        case .high:
            return "gauge.with.dots.needle.67percent"
        case .xhigh:
            return "exclamationmark.triangle.fill"
        }
    }

    var body: some View {
        if let badgeText = JobModelDisplayHelper.currentThinkingBadgeText(viewModel.settings) {
            let activeLevel = viewModel.settings.geminiThinkingLevel
            let isXHigh = activeLevel == .xhigh

            Menu {
                Section("Gemini 思考強度") {
                    ForEach(supportedLevels, id: \.self) { level in
                        Button {
                            viewModel.setSetting(\.geminiThinkingLevel, to: level)
                        } label: {
                            if activeLevel == level {
                                Label(level.displayName, systemImage: "checkmark")
                            } else {
                                Text(level.displayName)
                            }
                        }
                    }
                }
            } label: {
                HStack(spacing: 5) {
                    // The AppKit toolbar bridge hoists the first Image to the leading
                    // slot, so keep exactly one meaningful leading symbol per level.
                    Image(systemName: Self.leadingSymbolName(for: activeLevel))
                        .foregroundStyle(isXHigh ? AppColors.warning : .secondary)
                        .contentTransition(reduceMotion ? .identity : .symbolEffect(.replace))
                    Text(badgeText)
                        .lineLimit(1)
                }
                .font(AppTypography.chipLabel)
            }
            .menuStyle(.button)
            .buttonStyle(.bordered)
            .buttonBorderShape(.capsule)
            .fixedSize()
            .help(
                isXHigh
                    ? "目前思考強度：極高（⚠️ 長錄音易耗盡 64K 輸出上限或超時，建議改用中或高）"
                    : "套用至新錄音與一般等待工作的 Gemini 思考強度；執行中、檢查點與續跑工作保留原設定"
            )
            .accessibilityIdentifier("toolbar-thinking-level-menu")
            .accessibilityLabel("Gemini 思考強度")
            .accessibilityValue(activeLevel.displayName)
            .accessibilityHint("檢視或切換新錄音與一般等待工作的思考強度")
        }
    }
}

/// Toolbar overflow menu grouping lower-frequency utility actions.
struct ToolbarToolsMenu: View {
    @ObservedObject var viewModel: AppViewModel
    @ObservedObject private var recovery: RecoveryCleanupController

    init(viewModel: AppViewModel) {
        self.viewModel = viewModel
        self.recovery = viewModel.recoveryCleanup
    }

    var body: some View {
        Menu {
            Button {
                viewModel.chooseAndMergeTranscriptFiles()
            } label: {
                Label("合併文字稿…", systemImage: "arrow.triangle.merge")
            }

            Divider()

            Button {
                viewModel.refreshEnvironment()
                viewModel.isEnvironmentPresented = true
            } label: {
                Label("環境檢查…", systemImage: "checkmark.shield")
            }

            Button {
                recovery.refreshRecoveryScan()
            } label: {
                Label("復原掃描…", systemImage: "tray.and.arrow.down")
            }

            Divider()

            Button(role: .destructive) {
                recovery.requestUnsuccessfulCleanup()
            } label: {
                Label("清除未成功項目與殘留檔…", systemImage: "xmark.bin")
            }
            .disabled(!recovery.hasUnsuccessfulItemsToClean || recovery.isUnsuccessfulCleanupRunning)
        } label: {
            Label("工具", systemImage: "wrench.and.screwdriver")
        }
        .help("工具：合併文字稿（⌘⇧M）、環境檢查與復原掃描")
        .accessibilityLabel("工具選單")
        .accessibilityHint("開啟合併文字稿、環境檢查與復原掃描選單")
    }
}
