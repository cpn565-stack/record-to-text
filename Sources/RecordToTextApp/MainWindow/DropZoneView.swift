import SwiftUI

struct DropZoneView: View {
    enum Mode: Equatable {
        case hero
        case standard
        case compact
    }

    static func resolveMode(hasQueuedOrActiveWork: Bool, hasAnyHistory: Bool) -> Mode {
        if hasQueuedOrActiveWork {
            return .compact
        }
        return hasAnyHistory ? .standard : .hero
    }

    let isTargeted: Bool
    let mode: Mode
    let isPrimaryAction: Bool
    let showOnboardingSteps: Bool
    let chooseFiles: () -> Void

    init(
        isTargeted: Bool,
        mode: Mode,
        isPrimaryAction: Bool = true,
        showOnboardingSteps: Bool,
        chooseFiles: @escaping () -> Void
    ) {
        self.isTargeted = isTargeted
        self.mode = mode
        self.isPrimaryAction = isPrimaryAction
        self.showOnboardingSteps = showOnboardingSteps
        self.chooseFiles = chooseFiles
    }

    static func usesProminentImport(mode: Mode, isPrimaryAction: Bool) -> Bool {
        isPrimaryAction && mode != .compact
    }

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.colorSchemeContrast) private var contrast
    @State private var dropBounceTrigger = 0

    private var modeTransition: AnyTransition {
        AppMotion.transition(.appBlurScale(radius: 5, scale: 0.98), reduceMotion: reduceMotion)
    }

    private var showsDropFrame: Bool {
        mode == .hero || isTargeted
    }

    private var frameCornerRadius: CGFloat {
        mode == .hero ? AppRadius.composer : AppRadius.row
    }

    private var verticalPadding: CGFloat {
        switch mode {
        case .hero:
            return AppSpacing.xxl
        case .standard, .compact:
            return AppSpacing.xs
        }
    }

    private var horizontalPadding: CGFloat {
        switch mode {
        case .hero:
            return AppSpacing.lg
        case .standard, .compact:
            return 0
        }
    }

    var body: some View {
        Group {
            switch mode {
            case .hero:
                heroContent
                    .id(Mode.hero)
                    .transition(modeTransition)
            case .standard:
                standardContent
                    .id(Mode.standard)
                    .transition(modeTransition)
            case .compact:
                compactContent
                    .id(Mode.compact)
                    .transition(modeTransition)
            }
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, verticalPadding)
        .padding(.horizontal, horizontalPadding)
        .background {
            if showsDropFrame {
                RoundedRectangle(cornerRadius: frameCornerRadius)
                    .fill(
                        isTargeted
                            ? AppColors.accent.opacity(AppColors.statusTintOpacity)
                            : AppColors.windowBackground
                    )
            }
        }
        .overlay {
            if showsDropFrame {
                RoundedRectangle(cornerRadius: frameCornerRadius)
                    .strokeBorder(
                        isTargeted ? AppColors.accent : AppColors.hairlineBorder(colorSchemeContrast: contrast),
                        style: StrokeStyle(lineWidth: isTargeted ? 2 : 1, dash: [7, 5])
                    )
            }
        }
        .scaleEffect(isTargeted && !reduceMotion ? 1.008 : 1.0)
        .contentShape(RoundedRectangle(cornerRadius: frameCornerRadius))
        .animation(AppMotion.resolved(AppMotion.celebrate, reduceMotion: reduceMotion), value: isTargeted)
        .onChange(of: isTargeted) { wasTargeted, nowTargeted in
            if !wasTargeted && nowTargeted && !reduceMotion {
                dropBounceTrigger += 1
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel(mode == .compact ? "加入更多錄音檔拖放區" : "錄音檔拖放區")
        .accessibilityValue("支援 M4A、MP3、WAV、AAC、FLAC")
        .accessibilityHint("可將錄音檔拖入視窗，或點選選擇錄音檔按鈕")
    }

    private var heroContent: some View {
        VStack(spacing: AppSpacing.md) {
            Image(systemName: isTargeted ? "arrow.down.doc.fill" : "waveform.badge.plus")
                .font(.system(size: 38, weight: .light))
                .symbolRenderingMode(.hierarchical)
                .foregroundStyle(isTargeted ? AppColors.accent : AppColors.accent.opacity(0.85))
                .contentTransition(reduceMotion ? .identity : .symbolEffect(.replace))
                .symbolEffect(.bounce, value: dropBounceTrigger)

            VStack(spacing: AppSpacing.xs) {
                Text(isTargeted ? "放開以加入佇列" : "將錄音拖入視窗")
                    .font(.title3.weight(.semibold))
                    .contentTransition(reduceMotion ? .identity : .interpolate)
                Text("M4A、MP3、WAV、AAC、FLAC")
                    .font(AppTypography.rowSecondary)
                    .foregroundStyle(.secondary)
            }

            chooseFilesButton

            if showOnboardingSteps {
                HStack(spacing: AppSpacing.sm) {
                    stepLabel(number: "1", text: "調整詞庫或背景")
                    Image(systemName: "arrow.right")
                        .font(.caption2)
                        .foregroundStyle(.tertiary)
                    stepLabel(number: "2", text: "拖入錄音")
                    Image(systemName: "arrow.right")
                        .font(.caption2)
                        .foregroundStyle(.tertiary)
                    stepLabel(number: "3", text: "點擊開始轉文字")
                }
                .padding(.top, AppSpacing.xs)
                .accessibilityElement(children: .ignore)
                .accessibilityLabel("使用步驟：一、調整詞庫或背景；二、拖入錄音；三、點擊開始轉文字")
            }
        }
    }

    private var standardContent: some View {
        HStack(spacing: AppSpacing.md) {
            importSymbol

            Text(isTargeted ? "放開以加入佇列" : "拖入下一份錄音")
                .font(AppTypography.rowTitle)
                .contentTransition(reduceMotion ? .identity : .interpolate)

            Spacer(minLength: AppSpacing.sm)

            shortcutHint
            chooseFilesButton
        }
        .help("將 M4A、MP3、WAV、AAC 或 FLAC 錄音拖入視窗；加入後按開始轉文字")
    }

    private var compactContent: some View {
        HStack(spacing: AppSpacing.md) {
            importSymbol

            Text(isTargeted ? "放開以加入佇列" : "加入更多錄音")
                .font(.body)
                .foregroundStyle(.secondary)
                .contentTransition(reduceMotion ? .identity : .interpolate)

            Spacer(minLength: AppSpacing.sm)

            shortcutHint
            chooseFilesButton
        }
        .help("支援 M4A、MP3、WAV、AAC、FLAC；拖入錄音只會加入佇列")
    }

    private var importSymbol: some View {
        Image(systemName: isTargeted ? "arrow.down.doc.fill" : "waveform.badge.plus")
            .font(.system(size: 18, weight: .regular))
            .symbolRenderingMode(.hierarchical)
            .foregroundStyle(isTargeted ? AppColors.accent : AppColors.neutral)
            .contentTransition(reduceMotion ? .identity : .symbolEffect(.replace))
            .symbolEffect(.bounce, value: dropBounceTrigger)
            .accessibilityHidden(true)
    }

    private var shortcutHint: some View {
        Text("⌘O")
            .font(AppTypography.numericCaption)
            .foregroundStyle(.secondary)
            .accessibilityHidden(true)
    }

    private var chooseFilesButton: some View {
        Group {
            if Self.usesProminentImport(mode: mode, isPrimaryAction: isPrimaryAction) {
                Button("選擇錄音檔…", action: chooseFiles)
                    .buttonStyle(.borderedProminent)
            } else {
                Button("選擇錄音檔…", action: chooseFiles)
                    .buttonStyle(.bordered)
            }
        }
        .controlSize(mode == .hero ? .large : .regular)
        .help("選擇一或多個錄音檔加入佇列（⌘O）")
        .accessibilityHint("Command O。選擇錄音只會加入佇列；按開始轉文字才開始處理")
    }

    private func stepLabel(number: String, text: String) -> some View {
        HStack(spacing: 5) {
            Text(number)
                .font(.caption2.weight(.bold).monospacedDigit())
                .foregroundStyle(AppColors.accent)
                .frame(width: 16, height: 16)
                .background(AppColors.accent.opacity(0.12), in: Circle())
            Text(text)
                .font(AppTypography.rowSecondary)
                .foregroundStyle(.secondary)
        }
    }
}
