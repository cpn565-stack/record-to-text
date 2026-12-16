import SwiftUI

struct CleanupSheet: View {
    @ObservedObject var viewModel: AppViewModel
    @Environment(\.dismiss) var dismiss

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("清理未成功紀錄與暫存").font(.title2.bold())
            Text(viewModel.unsuccessfulCleanupPreview.message)
                .fixedSize(horizontal: false, vertical: true)
            Toggle(
                "一併刪除可取回文字與相關續跑入口（\(viewModel.partialCount) 個目錄）",
                isOn: $viewModel.includePartialTranscripts
            )
            .disabled(viewModel.partialCount == 0)
            DisclosureGroup("檢視清單") {
                List(Array(viewModel.cleanupNames.enumerated()), id: \.offset) {
                    Text($0.element)
                }
                .frame(height: 144)
            }
            HStack {
                Spacer()
                Button("取消") {
                    viewModel.discardCleanupPreview()
                    dismiss()
                }
                .keyboardShortcut(.cancelAction)
                Button("確認清理", role: .destructive) {
                    Task {
                        await viewModel.cleanUpUnsuccessfulJobsAndResidualFiles()
                        dismiss()
                    }
                }
                .disabled(viewModel.isUnsuccessfulCleanupRunning || viewModel.cleanupNames.isEmpty)
            }
        }
        .padding(24)
        .frame(width: 500)
        .interactiveDismissDisabled()
    }
}
