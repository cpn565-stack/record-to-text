import SwiftUI

struct CleanupSheet: View {
    let viewModel: AppViewModel
    @ObservedObject var recovery: RecoveryCleanupController
    @Environment(\.dismiss) var dismiss

    init(viewModel: AppViewModel) {
        self.viewModel = viewModel
        self.recovery = viewModel.recoveryCleanup
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("清理未成功紀錄與暫存").font(.title2.bold())
            Text(recovery.unsuccessfulCleanupPreview.message)
                .fixedSize(horizontal: false, vertical: true)
            Toggle(
                "一併刪除可取回文字與相關續跑入口（\(recovery.partialCount) 個目錄）",
                isOn: $recovery.includePartialTranscripts
            )
            .disabled(recovery.partialCount == 0)
            DisclosureGroup("檢視清單") {
                List(Array(recovery.cleanupNames.enumerated()), id: \.offset) {
                    Text($0.element)
                }
                .frame(height: 144)
            }
            HStack {
                Spacer()
                Button("取消") {
                    recovery.discardCleanupPreview()
                    dismiss()
                }
                .keyboardShortcut(.cancelAction)
                Button("確認清理", role: .destructive) {
                    Task {
                        await recovery.cleanUpUnsuccessfulJobsAndResidualFiles()
                        dismiss()
                    }
                }
                .disabled(recovery.isUnsuccessfulCleanupRunning || recovery.cleanupNames.isEmpty)
            }
        }
        .padding(24)
        .frame(width: 500)
        .interactiveDismissDisabled()
    }
}
