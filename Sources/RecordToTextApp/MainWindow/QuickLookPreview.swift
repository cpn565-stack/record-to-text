import QuickLook
import SwiftUI

extension View {
    /// Attaches SwiftUI's native Quick Look sheet/panel for completed transcript files.
    func transcriptQuickLookPreview(_ previewURL: Binding<URL?>) -> some View {
        self.quickLookPreview(previewURL)
    }
}

/// Standardized Quick Look eye button with disabled tooltip support.
struct TranscriptQuickLookButton: View {
    let outputPath: String?
    let isOutputAvailable: Bool
    var isAvailabilityKnown = true
    let onPreview: (URL) -> Void

    var body: some View {
        Group {
            if let outputPath, isOutputAvailable {
                Button {
                    onPreview(URL(fileURLWithPath: outputPath))
                } label: {
                    Image(systemName: "eye")
                        .frame(minWidth: AppControlMetrics.minimumHitTarget, minHeight: AppControlMetrics.minimumHitTarget)
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .help("快速預覽文字稿（Quick Look）")
                .accessibilityLabel("快速預覽文字稿")
            } else {
                Button {} label: {
                    Image(systemName: "eye")
                        .frame(minWidth: AppControlMetrics.minimumHitTarget, minHeight: AppControlMetrics.minimumHitTarget)
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .disabled(true)
                .overlay {
                    Color.clear
                        .contentShape(Rectangle())
                        .help(isAvailabilityKnown ? "文字檔已移動或刪除" : "正在確認文字檔是否可用")
                }
                .accessibilityLabel(isAvailabilityKnown ? "快速預覽文字稿（不可用）" : "快速預覽文字稿（確認檔案中）")
            }
        }
    }
}
