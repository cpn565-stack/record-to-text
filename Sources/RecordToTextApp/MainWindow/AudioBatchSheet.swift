import SwiftUI
import RecordToTextCore

struct OpenAIPreview: Identifiable, Sendable {
    let scope: OpenAIScope
    let reusing: Int
    let pending: [AudioRange]
    var id: UUID { scope.id }
    var ms: Int { pending.reduce(0) { $0 + $1.duration } }
    var count: Int { scope.resume == nil ? scope.count : pending.count }
    var estimate: Decimal {
        OpenAIPricing.usd(scope.snapshot.openAI.mode, ms: ms, input: count * scope.inputEstimate, output: count * 5000)
    }
    struct Disabled: LocalizedError {
        var errorDescription: String? { "深度轉錄已停用，請先在進階設定開啟。原有成果及已保存片段仍會保留。" }
    }

    static func prepare(_ job: TranscriptionJob, paths: ApplicationPaths, ffprobe: URL) async throws -> Self {
        let identity = try RecordingID(checking: job.sourceURL)
        let metadata = try await AudioProbeService(executableURL: ffprobe).probe(job.sourceURL)
        let scope = try OpenAIScope(job: job, duration: metadata.duration, identity: identity)
        guard let path = scope.resume else { return Self(scope: scope, reusing: 0, pending: [scope.range]) }
        let checkpoint = try CloudResumeCheckpointLoader.load(recoveryDirectory: URL(fileURLWithPath: path), job: job,
            sourceDuration: job.sourceSlice?.durationSeconds ?? metadata.duration, sourceTimeOffset: job.sourceSlice?.startSeconds ?? 0,
            maximumSegmentDuration: job.snapshot.openAI.mode.limit, paths: paths, verifiedSource: identity)
        let offset = job.sourceSlice?.startSeconds ?? 0
        let ranges = try checkpoint.plan.segments.enumerated().compactMap { i, segment -> AudioRange? in
            if checkpoint.reusableSegments[i+1] != nil { return nil }
            guard let range = AudioRange(Int(((offset+segment.startSeconds)*1000).rounded()),Int(((offset+segment.endSeconds)*1000).rounded()))
            else { throw OpenAIError.authorization }
            return range
        }
        return Self(scope: scope, reusing: checkpoint.reusableSegments.count, pending: ranges)
    }
}

struct AudioBatchSheet: View {
    @ObservedObject var model: AppViewModel
    var body: some View {
        let rows = model.batchPreview
        VStack(alignment: .leading, spacing: 12) {
            Text("確認傳送這批錄音").font(.title2.bold())
            if rows.isEmpty {
                ProgressView("正在本機核對檔案與時間…").frame(maxWidth:.infinity, maxHeight:.infinity)
            } else {
                Text("OpenAI · \(rows.count) 筆 · \(AudioRange.clock(rows.reduce(0) { $0 + $1.ms })) · 預估 " +
                    OpenAIPricing.display(rows.reduce(0) { $0 + $1.estimate })).font(.headline)
                ScrollView {
                    VStack(alignment: .leading, spacing: 10) {
                        ForEach(rows) { row in
                            let scope = row.scope
                            let mode = scope.snapshot.openAI.mode
                            Divider()
                            Text(scope.source.lastPathComponent).font(.headline)
                            Text(mode.rawValue + " · " + mode.note)
                            Text(scope.range.label + " · 至少 \(row.count) 次請求")
                            if scope.resume != nil {
                                Text("重用 \(row.reusing) 段。只送 " + row.pending.map(\.label).joined(separator: "、"))
                            }
                            Text("詞彙　" + (scope.terms.isEmpty ? "無" : scope.terms.joined(separator: "、")))
                            Text("背景　" + (scope.snapshot.cloudRecordingContext.isEmpty ? "無" : scope.snapshot.cloudRecordingContext))
                            if mode == .standard { Text("語言提示　" + (scope.snapshot.openAI.languages.isEmpty ? "自動" : scope.snapshot.openAI.languages.joined(separator: "、"))) }
                            Text(OpenAIPricing.estimate(mode, ms: row.ms, count: row.count, input: scope.inputEstimate))
                        }
                    }.textSelection(.enabled).frame(maxWidth:.infinity, alignment:.leading).padding(4)
                }
                Text("僅本批有效。2026-12-12 美元估價未含稅與重試。靜音切分可能增加請求。每根片段含重試與縮段最多 4 次，結果未知時重新送出可能再次計費。")
                if let cap = model.settings.openAI.budgetUSD {
                    Text("本批送出限額 " + OpenAIPricing.display(cap) + "，按保守輸入及輸出上限檢查，帳單依實際計價。").bold()
                }
                Text("一般轉錄端點的濫用監控及應用狀態列為無留存。深度轉錄停用儲存回應，濫用監控仍可能保留 30 天。以組織政策及例外為準。").font(.callout).foregroundStyle(.secondary)
            }
            HStack {
                Spacer()
                Button("取消") { model.cancelAudioBatch() }.keyboardShortcut(.cancelAction)
                Button("確認送出") { model.confirmAudioBatch() }.buttonStyle(.borderedProminent).disabled(rows.isEmpty)
            }
        }.padding(20).frame(width: 614, height: 560)
    }
}
