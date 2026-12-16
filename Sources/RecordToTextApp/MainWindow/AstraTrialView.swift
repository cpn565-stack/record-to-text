import SwiftUI
import RecordToTextCore

enum AstraTrialState {
    case ready, running, stopped(String), finished(AstraTrial.Report)

    var isRunning: Bool {
        if case .running = self { return true }
        return false
    }
}

struct AstraTrialView: View {
    let model: AppViewModel
    @ObservedObject var batch: OpenAIBatchController
    let trial: AstraTrial
    @State private var copied = false

    init(model: AppViewModel, trial: AstraTrial) {
        self.model = model
        self.batch = model.openAIBatch
        self.trial = trial
    }

    private var cap: Decimal? { model.settings.openAI.budgetUSD }
    private var overBudget: Bool { cap.map { $0 < trial.reservation } ?? false }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("試轉 30 秒").font(.title2.bold())
            Text(trial.scope.source.lastPathComponent).font(.headline).lineLimit(1).truncationMode(.middle)
            Text("OpenAI · \(OpenAIMode.deep.rawValue) · 深度轉錄 · 最多 1 次請求")
            Divider()
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    Text(trial.clip.label).font(.headline.monospacedDigit())
                    Text(trial.scope.snapshot.openAI.profile.label)
                    Text("只試選取的 30 秒，無法驗證跨段延續及長段連線。").font(.caption).foregroundStyle(.secondary)
                    switch batch.trialState {
                    case .ready:
                        selection
                        price
                        AstraVocabularySummary(scope:trial.scope,trial:true)
                        let background = trial.scope.snapshot.cloudRecordingContext
                        Text("背景　" + (background.isEmpty ? "無" : background))
                        Text("只傳送這 30 秒音訊及上述詞彙、背景。已停用儲存回應，服務仍可能保留濫用監控資料 30 天。")
                            .font(.callout).foregroundStyle(.secondary)
                    case .running:
                        HStack {
                            ProgressView().controlSize(.small)
                            Text("正在準備選段並等待完整回應…")
                        }
                        Text("取消會停止等待，已送出的請求仍可能計費。")
                    case .stopped(let message):
                        Text(message)
                    case .finished(let report):
                        result(report)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading).padding(4)
            }
            Divider()
            Text("試轉結果只在此顯示，佇列仍維持待轉。日後送出本批時，這段音訊會再傳送一次，可能再次計費。")
                .font(.callout)
            controls
        }
    }

    @ViewBuilder private var selection: some View {
        if let window = trial.windows.first(where: { $0.start <= trial.clip.start && trial.clip.end <= $0.end }) {
            if trial.windows.count > 1 {
                Picker("未完成範圍", selection: Binding(get: { window.start }, set: batch.selectTrialStart)) {
                    ForEach(trial.windows, id: \.self) { range in Text(range.label).tag(range.start) }
                }
            }
            let last = (window.duration - AstraTrial.durationMS) / 1000
            if last > 0 {
                let offset = Binding<Int>(get: { (trial.clip.start - window.start) / 1000 },
                                          set: { batch.selectTrialStart(window.start + $0 * 1000) })
                HStack {
                    Text("調整起點")
                    Slider(value: Binding(get: { Double(offset.wrappedValue) }, set: { offset.wrappedValue = Int($0.rounded()) }),
                           in: 0...Double(last))
                        .accessibilityLabel("試轉起點").accessibilityValue(AudioRange.clock(trial.clip.start))
                    Stepper("每次調整一秒", value: offset, in: 0...last).labelsHidden()
                }
            }
        }
    }

    @ViewBuilder private var price: some View {
        HStack {
            Text("預估 " + OpenAIPricing.display(trial.estimate)).font(.headline)
            Spacer()
            Text("限額檢查 US$" + NSDecimalNumber(decimal: trial.reservation).stringValue)
        }
        Text("預估按 \(trial.inputEstimate) 個文字輸入、5,000 個輸出 tokens 計算。App 以完整提示和 32,768 個輸出 tokens 的上限檢查額度，實際費用以帳單為準。")
            .font(.callout).foregroundStyle(.secondary)
        if let cap {
            Text("本次送出限額 US$" + NSDecimalNumber(decimal: cap).stringValue + (overBudget ? "，低於檢查金額。若要調整，請關閉後回到設定。" : ""))
                .fontWeight(.medium)
        } else {
            Text("未設定送出限額。試轉和整批轉錄各自計算額度。").font(.callout)
        }
    }

    @ViewBuilder private func result(_ report: AstraTrial.Report) -> some View {
        if let failure = report.failure {
            Label("試轉未完成", systemImage: "exclamationmark.triangle").font(.headline)
            Text(failure).textSelection(.enabled)
        } else if let transcript = report.transcript {
            Label("試轉完成", systemImage: "checkmark.circle").font(.headline)
            Text(verbatim: transcript).textSelection(.enabled)
            Text(CloudUsageMetadata.astraSummary(report.usage))
        }
        if let attempt = report.attempt {
            Divider()
            Text([attempt.httpStatus.map { "HTTP \($0)" } ?? "未記錄 HTTP 狀態",
                  JobDebugClipboard.streamMetrics(attempt), report.diagnostic?.debugSummary]
                .compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: "\n"))
                .font(.callout).foregroundStyle(.secondary).textSelection(.enabled)
        }
        Button(copied ? "已複製診斷" : "複製診斷") {
            NSPasteboard.general.clearContents()
            copied = NSPasteboard.general.setString(JobDebugClipboard.dump(report), forType: .string)
        }.help("只複製版本、模型、請求狀態和統計資料，會排除檔名、逐字稿與金鑰。")
    }

    private var controls: some View {
        HStack {
            if !batch.trialState.isRunning {
                Button("返回批次確認") { batch.returnToBatchPreview() }
            }
            Spacer()
            if batch.trialState.isRunning {
                Button("取消試轉") { batch.cancelAstraTrial() }.keyboardShortcut(.cancelAction)
            } else {
                Button("關閉") { batch.cancelAudioBatch() }.keyboardShortcut(.cancelAction)
                if case .ready = batch.trialState {
                    Button("只送出這 30 秒") { batch.confirmAstraTrial() }
                        .buttonStyle(.borderedProminent).disabled(overBudget)
                }
            }
        }
    }
}
