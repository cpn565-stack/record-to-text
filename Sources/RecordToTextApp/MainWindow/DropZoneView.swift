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
    let showOnboardingSteps: Bool
    let chooseFiles: () -> Void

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
            return isTargeted ? AppSpacing.sm : 0
        }
    }

    private var horizontalPadding: CGFloat {
        switch mode {
        case .hero:
            return AppSpacing.lg
        case .standard, .compact:
            return isTargeted ? AppSpacing.sm : 0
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
                            : AppColors.windowBackground.opacity(0.6)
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
        .accessibilityElement(children: .combine)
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
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Button("選擇錄音檔…", action: chooseFiles)
                .buttonStyle(.borderedProminent)
                .controlSize(.large)
                .help("選擇一或多個錄音檔加入佇列（⌘O）")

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
            RoundedRectangle(cornerRadius: AppRadius.row)
                .fill(AppColors.accent.opacity(0.10))
                .frame(width: 40, height: 40)
                .overlay {
                    Image(systemName: isTargeted ? "arrow.down.doc.fill" : "waveform.badge.plus")
                        .font(.system(size: 20, weight: .regular))
                        .symbolRenderingMode(.hierarchical)
                        .foregroundStyle(AppColors.accent)
                        .contentTransition(reduceMotion ? .identity : .symbolEffect(.replace))
                        .symbolEffect(.bounce, value: dropBounceTrigger)
                }

            VStack(alignment: .leading, spacing: 2) {
                Text(isTargeted ? "放開以加入佇列" : "將錄音拖入視窗")
                    .font(.headline)
                    .contentTransition(reduceMotion ? .identity : .interpolate)
                Text("或按 ⌘O 選擇 · M4A、MP3、WAV、AAC、FLAC")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Spacer(minLength: AppSpacing.sm)

            Button("選擇錄音檔…", action: chooseFiles)
                .buttonStyle(.borderedProminent)
                .controlSize(.regular)
                .help("選擇一或多個錄音檔加入佇列（⌘O）")
        }
    }

    private var compactContent: some View {
        HStack(spacing: AppSpacing.md) {
            Image(systemName: isTargeted ? "arrow.down.doc.fill" : "waveform.badge.plus")
                .font(.system(size: 19, weight: .regular))
                .symbolRenderingMode(.hierarchical)
                .foregroundStyle(isTargeted ? AppColors.accent : AppColors.accent.opacity(0.85))
                .contentTransition(reduceMotion ? .identity : .symbolEffect(.replace))
                .symbolEffect(.bounce, value: dropBounceTrigger)

            VStack(alignment: .leading, spacing: 2) {
                Text(isTargeted ? "放開以加入佇列" : "拖入更多錄音以加入佇列")
                    .font(AppTypography.rowTitle)
                    .contentTransition(reduceMotion ? .identity : .interpolate)
                Text("M4A、MP3、WAV、AAC、FLAC")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Spacer(minLength: AppSpacing.sm)

            Button("選擇錄音檔…", action: chooseFiles)
                .buttonStyle(.bordered)
                .controlSize(.regular)
                .help("選擇更多錄音檔加入佇列（⌘O）")
        }
    }

    private func stepLabel(number: String, text: String) -> some View {
        HStack(spacing: 5) {
            Text(number)
                .font(.caption2.weight(.bold).monospacedDigit())
                .foregroundStyle(AppColors.accent)
                .frame(width: 16, height: 16)
                .background(AppColors.accent.opacity(0.12), in: Circle())
            Text(text)
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }
}
