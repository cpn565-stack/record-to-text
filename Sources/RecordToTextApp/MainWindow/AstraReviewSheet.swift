import RecordToTextCore
import SwiftUI

struct AstraReviewSheet: View {
    let model: AppViewModel
    @ObservedObject var batch: OpenAIBatchController
    @ObservedObject var credentials: CredentialProbeController
    @ObservedObject var session: ReaderSession
    @State private var terms = ""
    @State private var context = ""
    @State private var includeTerms = false
    @State private var includeContext = false
    @State private var operation: UUID?
    @State private var review: AstraReview?
    @State private var accepted = Set<Int>()
    @State private var kept = Set<Int>()
    @State private var status = ""
    @State private var writing = false
    @State private var revision = UUID()
    @State private var sent: AudioRange?

    init(model: AppViewModel, session: ReaderSession, initial: AstraReview? = nil, message: String = "") {
        self.model = model
        self.batch = model.openAIBatch
        self.credentials = model.credentialProbe
        self.session = session
        _review = State(initialValue: initial)
        _revision = State(initialValue: session.revision)
        _sent = State(initialValue: session.interval)
        _status = State(initialValue: message)
    }

    private var keywords: [String] {
        includeTerms ? terms.split(separator: "、").map(String.init) : []
    }
    private var background: String { includeContext ? context : "" }
    private var valid: Bool {
        (1000...OpenAIMode.reviewLimitMS).contains(session.interval?.duration ?? 0)
            && background.unicodeScalars.count <= 500
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("以 Astra 覆聽").font(.title2.weight(.semibold))
            Text(session.audio?.lastPathComponent ?? "找不到原音")
                .lineLimit(1)
                .truncationMode(.middle)
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    if let review {
                        results(review)
                    } else {
                        preview.disabled(operation != nil)
                    }
                }
                .padding(4)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            if !status.isEmpty {
                Text(status)
                    .textSelection(.enabled)
                    .lineLimit(3)
                    .help(status)
            }
            HStack {
                if operation != nil {
                    ProgressView().controlSize(.small)
                }
                Spacer()
                Button(operation != nil ? "取消請求" : review == nil ? "取消" : "關閉") {
                    if operation != nil {
                        cancel()
                    } else {
                        session.reviewing = false
                    }
                }
                .keyboardShortcut(.cancelAction)
                .disabled(writing)
                if review == nil {
                    Button("送出選段", action: send)
                        .buttonStyle(.borderedProminent)
                        .disabled(!valid || !batch.canReview || credentials.openAIKey == nil || operation != nil)
                } else {
                    Button("另存獨立建議", action: export)
                        .disabled(writing || review?.differences.isEmpty != false)
                    Button("另存校訂副本") {
                        session.save { session.reviewing = false }
                    }
                    .disabled(!session.dirty || writing || session.saving)
                }
            }
            if !session.message.isEmpty {
                Text(session.message)
                    .lineLimit(2)
                    .font(.callout)
                    .textSelection(.enabled)
            }
        }
        .padding(20)
        .frame(width: 610, height: 568)
        .onDisappear {
            cancel()
            session.stop()
        }
    }

    private var preview: some View {
        Group {
            Text("將傳送至 OpenAI · gpt-6.3-astra").font(.headline)
            adjustment("起點", $session.start)
            adjustment("終點", $session.end)
            HStack {
                Button(session.playing ? "暫停" : "試聽選段") {
                    if session.playing {
                        session.stop()
                    } else {
                        session.play(clip: true)
                    }
                }
                .disabled(session.interval == nil)
                if let clip = session.interval {
                    Text(clip.label + String(format: " · %.3f 秒", Double(clip.duration) / 1000))
                        .monospacedDigit()
                }
            }
            Text(session.selected.isEmpty ? "未選取文字，僅供獨立建議，不自動插入。" : "原句")
                .font(.headline)
            if !session.selected.isEmpty {
                Text(verbatim: session.selected).textSelection(.enabled)
            }
            HStack {
                Toggle("附上詞彙", isOn: $includeTerms)
                TextField("只輸入要傳送的詞，以頓號分隔", text: $terms).disabled(!includeTerms)
            }
            HStack {
                Toggle("附上背景", isOn: $includeContext)
                TextField("至多 500 字元", text: $context).disabled(!includeContext)
            }
            if !valid {
                Text("請分次選取 1 至 900 秒，並確認背景長度。").foregroundStyle(.orange)
            }
            if let clip = session.interval {
                let estimatedInput = 1000 + session.selected.utf8.count
                    + keywords.joined().utf8.count + background.utf8.count
                Text(OpenAIPricing.estimate(.deep, ms: clip.duration, count: 1, review: true, input: estimatedInput))
                if let cap = model.settings.openAI.budgetUSD {
                    Text("送出限額估算 " + OpenAIPricing.display(cap))
                }
            }
            Text("僅送選段、所選原句與勾選資料。每次確認最多一次請求，重送可能再次計費。估價日 2026-12-12，未含稅與重送。已停用儲存回應，服務的濫用監控資料仍可能保留 30 天。")
                .font(.callout)
                .foregroundStyle(.secondary)
            if credentials.openAIKey == nil {
                Text("請先到設定提供 OpenAI 金鑰。")
            } else if !batch.canReview && operation == nil {
                Text("目前正在轉錄或處理其他工作，結束後可送出。")
            }
        }
    }

    private func adjustment(_ name: String, _ binding: Binding<Int>) -> some View {
        HStack {
            Text(name)
            Slider(
                value: Binding(
                    get: { Double(max(session.lower, min(binding.wrappedValue, session.upper))) },
                    set: { value in
                        binding.wrappedValue = Int(value)
                        session.stop()
                    }
                ),
                in: Double(session.lower)...Double(session.upper)
            )
            .accessibilityLabel(name)
            TextField(name, value: binding, format: .number.grouping(.never)).frame(width: 92)
            Text("毫秒")
        }
    }

    @ViewBuilder
    private func results(_ result: AstraReview) -> some View {
        let labels = [
            "changes": "請逐項核對",
            "no_speech": "未辨識出語音，請重聽",
            "no_change": "沒有提出差異",
            "uncertain": "原音不清，待人工確認"
        ]
        Text(sent?.label ?? "").monospacedDigit()
        Text(labels[result.result] ?? "無法判斷").font(.headline)
        Text("已採用 \(accepted.count) · 保留 \(kept.count) · 待確認 \(result.differences.count - accepted.count - kept.count)（保留原文）")
        Text(result.usage?.totalTokenCount.map { "服務回報 \($0) tokens" } ?? "部分用量未知").font(.callout)
        ForEach(result.differences.indices, id: \.self) { index in
            let diff = result.differences[index]
            Divider()
            Text(verbatim: "原句　" + diff.item.original).textSelection(.enabled)
            Text(verbatim: "建議　" + (diff.item.suggestion.isEmpty ? "刪除" : diff.item.suggestion))
                .bold()
                .foregroundStyle(.indigo)
                .textSelection(.enabled)
            Text(verbatim: "依據　" + diff.item.note).textSelection(.enabled)
            Text(diff.audio?.label ?? "時間待核對，重播本次選段").font(.caption)
            if diff.location == nil {
                Text("需手動比對或插入，無法自動採用。")
            }
            HStack {
                Button("再聽一次") {
                    session.setRange(diff.audio ?? sent, label: "覆聽 · 約")
                    session.play(clip: true)
                }
                Spacer()
                Button(kept.contains(index) ? "已保留原文" : "保留原文") {
                    decide(index, false, result)
                }
                .disabled(writing)
                Button(accepted.contains(index) ? "已採用" : "採用") {
                    decide(index, true, result)
                }
                .disabled(diff.location == nil || writing)
            }
        }
    }

    private func decide(_ index: Int, _ adopt: Bool, _ result: AstraReview) {
        var next = accepted
        if adopt {
            next.insert(index)
        } else {
            next.remove(index)
        }
        writing = true
        let doc = session.doc
        let chosen = next
        Task {
            defer { writing = false }
            do {
                let candidate = try await Task.detached {
                    try doc.verify()
                    return try result.applying(chosen)
                }.value
                guard session.reviewing, session === model.reader, revision == session.revision else {
                    throw ReaderError.changed
                }
                if candidate != session.text {
                    session.change(candidate)
                    revision = session.revision
                }
                accepted = chosen
                if adopt {
                    kept.remove(index)
                } else {
                    kept.insert(index)
                }
                status = "只更新記憶體草稿，可於閱讀器復原。"
            } catch {
                status = error.localizedDescription
            }
        }
    }

    private func export() {
        guard let review else { return }
        let doc = session.doc
        let notes = review.differences.map {
            "原句　\($0.item.original)\n建議　\($0.item.suggestion)\n依據　\($0.item.note)"
        }.joined(separator: "\n\n")
        writing = true
        Task {
            defer { writing = false }
            do {
                status = try await Task.detached {
                    try doc.saving(notes, suffix: "_建議", standalone: true).path
                }.value
            } catch {
                status = error.localizedDescription
            }
        }
    }

    private func cancel() {
        session.reviewTask?.cancel()
        operation = nil
        session.reviewTask = nil
        status = "已取消。若服務已收到請求，仍可能計費。"
    }

    private func send() {
        guard operation == nil, batch.canReview, valid else { return }
        let token = UUID()
        let selectedTerms = keywords
        let selectedContext = background
        operation = token
        revision = session.revision
        sent = session.interval
        session.stop()
        status = "準備選段並等待服務回應…"
        session.reviewTask = Task {
            guard !Task.isCancelled,
                  operation == token,
                  revision == session.revision,
                  sent == session.interval else {
                return
            }
            defer {
                if operation == token {
                    operation = nil
                    session.reviewTask = nil
                }
            }
            do {
                let value = try await batch.review(
                    session,
                    id: token,
                    keywords: selectedTerms,
                    background: selectedContext
                )
                guard operation == token, !Task.isCancelled else { return }
                review = value
                status = ""
            } catch {
                if operation == token {
                    status = error.localizedDescription
                }
            }
        }
    }
}
