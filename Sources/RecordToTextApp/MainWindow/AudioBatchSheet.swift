import RecordToTextCore
import SwiftUI

struct OpenAIPreview: Identifiable, Sendable {
    let scope: OpenAIScope
    let reusing: Int
    let pending: [AudioRange]
    let restartsFromBeginning: Bool

    var id: UUID { scope.id }
    var ms: Int { pending.reduce(0) { $0 + $1.duration } }
    var count: Int { scope.resume == nil ? scope.count : pending.count }
    var canTrial: Bool {
        scope.snapshot.openAI.mode == .deep && pending.contains { $0.duration >= AstraTrial.durationMS }
    }
    var estimate: Decimal {
        OpenAIPricing.usd(
            scope.snapshot.openAI.mode,
            ms: ms,
            input: count * scope.inputEstimate,
            output: count * 5000
        )
    }

    struct Disabled: LocalizedError {
        var errorDescription: String? {
            "深度轉錄已停用，請先在進階設定開啟。原有成果及已保存片段仍會保留。"
        }
    }

    static func prepare(_ job: TranscriptionJob, paths: ApplicationPaths, ffprobe: URL) async throws -> Self {
        let verified = try RecordingID.verify(checking: job.sourceURL)
        let metadata = try await AudioProbeService(executableURL: ffprobe).probe(job.sourceURL)
        let scope = try OpenAIScope(
            job: job,
            duration: metadata.duration,
            identity: verified.identity,
            verifiedAttributeSignature: verified.attributeSignature
        )
        guard let path = scope.resume else {
            return Self(
                scope: scope,
                reusing: 0,
                pending: [scope.range],
                restartsFromBeginning: job.continuationParentJobID != nil
            )
        }
        let checkpoint = try CloudResumeCheckpointLoader.load(
            recoveryDirectory: URL(fileURLWithPath: path),
            job: job,
            sourceDuration: job.sourceSlice?.durationSeconds ?? metadata.duration,
            sourceTimeOffset: job.sourceSlice?.startSeconds ?? 0,
            maximumSegmentDuration: job.snapshot.openAI.segmentLimit,
            paths: paths,
            verifiedSource: verified.identity
        )
        let offset = job.sourceSlice?.startSeconds ?? 0
        let ranges = try checkpoint.plan.segments.enumerated().compactMap { index, segment -> AudioRange? in
            if checkpoint.reusableSegments[index + 1] != nil { return nil }
            let startMS = Int(((offset + segment.startSeconds) * 1000).rounded())
            let endMS = Int(((offset + segment.endSeconds) * 1000).rounded())
            guard let range = AudioRange(startMS, endMS) else {
                throw OpenAIError.authorization
            }
            return range
        }
        return Self(
            scope: scope,
            reusing: checkpoint.reusableSegments.count,
            pending: ranges,
            restartsFromBeginning: false
        )
    }
}

struct AudioBatchSheet: View {
    let model: AppViewModel
    @ObservedObject var batch: OpenAIBatchController
    @State private var editing: OpenAIPreview?

    init(model: AppViewModel) {
        self.model = model
        self.batch = model.openAIBatch
    }

    var body: some View {
        Group {
            if let trial = batch.astraTrial {
                AstraTrialView(model: model, trial: trial)
            } else {
                batchContent
            }
        }
        .padding(20)
        .frame(width: 614, height: 560)
        .interactiveDismissDisabled(batch.trialState.isRunning)
        .sheet(item: $editing) { row in
            AstraJobOptions(model: model, row: row)
        }
    }

    private var batchContent: some View {
        let rows = batch.batchPreview
        return VStack(alignment: .leading, spacing: 12) {
            Text("確認傳送這批錄音").font(.title2.bold())
            if rows.isEmpty {
                ProgressView("正在本機核對檔案與時間…")
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                Text(
                    "OpenAI · \(rows.count) 筆 · \(AudioRange.clock(rows.reduce(0) { $0 + $1.ms })) · 預估 " +
                        OpenAIPricing.display(rows.reduce(0) { $0 + $1.estimate })
                )
                .font(.headline)
                if Set(rows.filter { $0.scope.snapshot.openAI.mode == .deep }.map { $0.scope.snapshot.openAI.profile }).count > 1 {
                    Text("本批混用多組 Astra 設定，請逐筆核對。").font(.callout)
                }
                ScrollView {
                    VStack(alignment: .leading, spacing: 10) {
                        ForEach(rows) { row in
                            batchRow(row)
                        }
                    }
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(4)
                }
                Text("僅本批有效。2026-12-12 美元估價未含稅與重試。試轉過的範圍會再送。靜音切分可能增加請求。每個原始片段含重試與縮段最多 4 次，重送可能再次計費。")
                if let cap = model.settings.openAI.budgetUSD {
                    Text("本批送出限額 " + OpenAIPricing.display(cap) + "，按保守輸入及輸出上限檢查，帳單依實際計價。").bold()
                }
                Text("一般轉錄端點的濫用監控及應用狀態列為無留存。深度轉錄停用儲存回應，濫用監控仍可能保留 30 天。以組織政策及例外為準。")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }
            HStack {
                Spacer()
                Button("取消") { batch.cancelAudioBatch() }
                    .keyboardShortcut(.cancelAction)
                Button("確認送出本批") { batch.confirmAudioBatch() }
                    .buttonStyle(.borderedProminent)
                    .disabled(rows.isEmpty)
            }
        }
    }

    @ViewBuilder
    private func batchRow(_ row: OpenAIPreview) -> some View {
        let scope = row.scope
        let mode = scope.snapshot.openAI.mode
        Divider()
        HStack {
            Text(scope.source.lastPathComponent)
                .font(.headline)
                .lineLimit(2)
                .truncationMode(.middle)
            Spacer()
            if mode == .deep {
                Button("詞彙與設定…") { editing = row }
                    .accessibilityHint(Text(scope.source.lastPathComponent))
            }
            if row.canTrial {
                Button("預覽 30 秒試轉…") { batch.previewAstraTrial(row.id) }
                    .help("先選擇這筆錄音的試轉範圍並核對費用，尚不會傳送。")
                    .accessibilityHint(Text(scope.source.lastPathComponent))
            }
        }
        Text(mode.rawValue + " · " + mode.note)
        if mode == .deep {
            Text(scope.snapshot.openAI.profile.label).fontWeight(.medium)
            Text("串流接收，收到完整結果後才保存該段。")
        }
        Text(scope.range.label + " · 至少 \(row.count) 次請求")
        if row.restartsFromBeginning {
            Label("沒有可沿用的片段。本批會從頭轉錄這筆錄音，可能再次計費。", systemImage: "exclamationmark.triangle")
                .fontWeight(.medium)
        } else if scope.resume != nil {
            Text("重用 \(row.reusing) 段。只送 " + row.pending.map(\.label).joined(separator: "、"))
        }
        if mode == .deep {
            AstraVocabularySummary(scope: scope)
        } else {
            Text("詞彙　" + (scope.terms.isEmpty ? "無" : scope.terms.joined(separator: "、")))
        }
        Text("背景　" + (scope.snapshot.cloudRecordingContext.isEmpty ? "無" : scope.snapshot.cloudRecordingContext))
        if mode == .standard {
            Text("語言提示　" + (scope.snapshot.openAI.languages.isEmpty ? "自動" : scope.snapshot.openAI.languages.joined(separator: "、")))
        }
        Text(OpenAIPricing.estimate(mode, ms: row.ms, count: row.count, input: scope.inputEstimate))
        if mode == .deep {
            let reserve = OpenAIPricing.usd(.deep, ms: row.ms, input: row.count * scope.inputEstimate, output: row.count * 32768)
            Text("初始限額檢查約 \(OpenAIPricing.display(reserve))，每次按 32,768 輸出上限預留。實際送出前逐段重算。")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }
}
