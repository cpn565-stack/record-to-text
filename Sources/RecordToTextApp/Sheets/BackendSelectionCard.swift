import RecordToTextCore
import SwiftUI

/// Adaptive service selector shared by `SettingsView` ("轉錄引擎" tab) and `OnboardingView` (Step 1).
struct BackendSelectionRow: View {
    @ObservedObject var viewModel: AppViewModel
    @ObservedObject private var credentials: CredentialProbeController
    @ObservedObject private var localModel: LocalModelController
    var compact: Bool = false

    @Namespace private var backendSelectionNamespace
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    init(viewModel: AppViewModel, compact: Bool = false) {
        self.viewModel = viewModel
        self.credentials = viewModel.credentialProbe
        self.localModel = viewModel.localModel
        self.compact = compact
    }

    var body: some View {
        if compact {
            HStack {
                Picker("轉錄服務", selection: Binding(get: { viewModel.settings.backendType }, set: { backend in
                    viewModel.setSetting(\.backendType, to: backend)
                    if backend == .localQwen { localModel.refreshSelectedModelCacheStatus() }
                    localModel.refreshEnvironment()
                })) {
                    ForEach(ASRBackendType.allCases, id: \.self) { backend in
                        Text(backend.displayName).tag(backend)
                    }
                }.pickerStyle(.menu)
                let status = statusBadge(for: viewModel.settings.backendType)
                StatusBadge(text: status.text, color: status.color)
            }
        } else {
        LazyVGrid(columns: [GridItem(.adaptive(minimum: 245))], spacing: 8) {
            ForEach(ASRBackendType.allCases, id: \.self) { backend in
                BackendSelectionCard(
                    backend: backend,
                    isSelected: viewModel.settings.backendType == backend,
                    badge: statusBadge(for: backend),
                    compact: compact,
                    selectionNamespace: backendSelectionNamespace
                ) {
                    guard viewModel.settings.backendType != backend else { return }
                    AppMotion.perform(AppMotion.snappy, reduceMotion: reduceMotion) {
                        viewModel.setSetting(\.backendType, to: backend)
                    }
                    if backend == .localQwen {
                        localModel.refreshSelectedModelCacheStatus()
                    }
                    localModel.refreshEnvironment()
                }
            }
        }
        .fixedSize(horizontal: false, vertical: true)
        }
    }

    private func statusBadge(for backend: ASRBackendType) -> (text: String, color: Color) {
        switch backend {
        case .googleAIStudio:
            if credentials.isGoogleAIStudioCredentialLoading {
                return ("讀取中", AppColors.neutral)
            }
            switch credentials.googleAIStudioCredentialStorageState {
            case .stored:
                return ("已存 Key", AppColors.success)
            case .memoryOnly:
                return ("暫存 Key", AppColors.warning)
            case .absent, .unavailable:
                let hasInMemory = !(viewModel.settings.googleAIStudioAPIKey?
                    .trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true)
                return hasInMemory ? ("暫存 Key", AppColors.warning) : ("未設定", AppColors.warning)
            }

        case .vertexAI:
            let hasExplicitProject = !(viewModel.settings.vertexAIProjectID?
                .trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true)
            if hasExplicitProject {
                return ("已設定專案", AppColors.success)
            }
            if let report = localModel.environmentReport,
               report.backendType == .vertexAI,
               let gcloud = report.components.first(where: { $0.component == .gcloud }),
               !gcloud.isAvailable
            {
                return ("缺少 gcloud", AppColors.warning)
            }
            return ("gcloud 自動", AppColors.accent)

        case .openAI: return (credentials.openAIKey == nil ? "未設定" : "已提供", AppColors.accent)
        case .localQwen:
            if localModel.isSelectedModelCached {
                return ("模型就緒", AppColors.success)
            }
            if localModel.isSelectedModelInDefaultHFCache {
                return ("可本機匯入", AppColors.accent)
            }
            return ("本機離線", AppColors.neutral)
        }
    }
}

struct BackendSelectionCard: View {
    let backend: ASRBackendType
    let isSelected: Bool
    let badge: (text: String, color: Color)
    var compact: Bool = false
    let selectionNamespace: Namespace.ID
    let action: () -> Void

    @Environment(\.colorSchemeContrast) private var contrast
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var isHovered = false

    var body: some View {
        Button {
            action()
        } label: {
            Group {
                if compact {
                    compactContent
                } else {
                    regularContent
                }
            }
            .background {
                ZStack {
                    RoundedRectangle(cornerRadius: AppRadius.card)
                        .fill(AppColors.cardBackground)

                    if isSelected {
                        RoundedRectangle(cornerRadius: AppRadius.card)
                            .fill(AppColors.accent.opacity(0.07))
                            .overlay {
                                RoundedRectangle(cornerRadius: AppRadius.card)
                                    .stroke(AppColors.accent, lineWidth: 1.5)
                            }
                            .matchedGeometryEffect(id: "selectedBackendCard", in: selectionNamespace)
                    }
                }
            }
            .overlay {
                if !isSelected {
                    RoundedRectangle(cornerRadius: AppRadius.card)
                        .stroke(unselectedBorderColor, lineWidth: 1)
                }
            }
            .contentShape(RoundedRectangle(cornerRadius: AppRadius.card))
        }
        .buttonStyle(TactileSurfaceButtonStyle(pressedScale: 0.985))
        .onHover { isHovered = $0 }
        .animation(AppMotion.resolved(AppMotion.snappy, reduceMotion: reduceMotion), value: isHovered)
        .accessibilityElement(children: .combine)
        .accessibilityLabel("\(shortTitle)，\(badge.text)")
        .accessibilityHint(subtitle)
        .accessibilityAddTraits(isSelected ? [.isButton, .isSelected] : .isButton)
    }

    private var compactContent: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                Image(systemName: iconName)
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(isSelected ? AppColors.accent : .secondary)
                    .frame(width: 18, height: 18)

                Text(shortTitle)
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.primary)
                    .lineLimit(1)

                Spacer(minLength: 0)
            }

            HStack(spacing: 6) {
                StatusBadge(text: badge.text, color: badge.color)

                Text(compactHint)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
        .frame(maxWidth: .infinity, alignment: .topLeading)
    }

    private var regularContent: some View {
        VStack(alignment: .leading, spacing: AppSpacing.sm) {
            HStack(spacing: AppSpacing.sm) {
                Image(systemName: iconName)
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundStyle(isSelected ? AppColors.accent : .secondary)
                    .frame(width: 22, height: 22)

                Spacer(minLength: 4)

                StatusBadge(text: badge.text, color: badge.color)
            }

            Text(shortTitle)
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(.primary)
                .lineLimit(1)

            Text(subtitle)
                .font(.caption)
                .foregroundStyle(.secondary)
                .lineLimit(2)
                .fixedSize(horizontal: false, vertical: true)
                .multilineTextAlignment(.leading)
        }
        .padding(AppSpacing.md)
        .frame(maxWidth: .infinity, minHeight: 92, alignment: .topLeading)
    }

    private var compactHint: String {
        switch backend {
        case .googleAIStudio:
            return "免裝 gcloud"
        case .vertexAI:
            return "GCP 憑證串流"
        case .openAI: return "音訊傳至 OpenAI"
        case .localQwen:
            return "完全離線"
        }
    }

    private var shortTitle: String {
        switch backend {
        case .googleAIStudio:
            return "Google AI Studio"
        case .vertexAI:
            return "Vertex AI"
        case .openAI: return "OpenAI"
        case .localQwen:
            return "本機 Qwen"
        }
    }

    private var subtitle: String {
        switch backend {
        case .googleAIStudio:
            return "使用 API Key 雲端轉錄，免裝 gcloud。"
        case .vertexAI:
            return "使用 GCP 專案與 gcloud 憑證串流轉錄。"
        case .openAI: return "需獨立 API Key，送出前確認費用。"
        case .localQwen:
            return "錄音與模型留在這台 Mac，完全離線。"
        }
    }

    private var iconName: String {
        switch backend {
        case .googleAIStudio:
            return "sparkles"
        case .vertexAI:
            return "cloud.fill"
        case .openAI: return "waveform"
        case .localQwen:
            return CPUArchitecture.current == .x86_64 ? "cpu" : "apple.logo"
        }
    }

    private var unselectedBorderColor: Color {
        if isHovered && !isSelected {
            return Color(nsColor: .separatorColor).opacity(contrast == .increased ? 0.95 : 0.78)
        }
        return AppColors.hairlineBorder(colorSchemeContrast: contrast)
    }
}
