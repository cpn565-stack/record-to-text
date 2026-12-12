import SwiftUI
import RecordToTextCore

struct OpenAISettings: View {
    @ObservedObject var viewModel: AppViewModel
    @State private var draft = ""
    @State private var status = ""
    @State private var probe: Task<Void, Never>?
    @State private var generation = UUID()
    @State private var checking = OpenAIMode.deep
    @State private var budget = ""
    private var options: OpenAIOptions { viewModel.settings.openAI }
    private var empty: Bool { draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }

    var body: some View {
        Section("OpenAI · 自備 API 金鑰") {
            SecureField("新金鑰（僅明確儲存才會寫入）", text: $draft)
            Text(viewModel.openAIKeyStatus).font(.callout)
            HStack {
                Button("儲存到 Keychain") { save(.save) }.disabled(empty)
                Button("僅本次使用") { save(.session) }.disabled(empty)
                Button("清除 OpenAI 金鑰", role: .destructive) { save(.clear) }
            }.disabled(viewModel.keyBusy)
            HStack {
                Picker("檢查模型", selection: $checking) {
                    ForEach(OpenAIMode.allCases, id: \.self) { Text($0.rawValue).tag($0) }
                }
                Button("檢查模型存取") { check() }
                    .disabled(viewModel.keyBusy || (empty && viewModel.openAIKey == nil))
            }
            if !status.isEmpty { Text(status).font(.caption) }
        }
        .onChange(of: draft) { invalidate() }
        .onChange(of: checking) { invalidate() }
        .onChange(of: options.mode) { invalidate() }
        .onDisappear { invalidate(); draft = "" }

        Section("整場錄音 · OpenAI") {
            Picker("轉錄模式", selection: Binding(get: { options.mode }, set: { viewModel.setSetting(\.openAI.mode, to: $0) })) {
                Text(OpenAIMode.standard.label).tag(OpenAIMode.standard)
                if options.enableDeep { Text(OpenAIMode.deep.label).tag(OpenAIMode.deep) }
            }
            Text(options.mode.note).font(.callout)
            if options.mode == .standard {
                Text("語言提示 · 不選即自動辨識").font(.caption)
                ForEach(["zh", "en", "ja"], id: \.self) { code in
                    Toggle(code, isOn: Binding(get: { options.languages.contains(code) }, set: { use in
                        let list = options.languages.filter { $0 != code } + (use ? [code] : [])
                        viewModel.setSetting(\.openAI.languages, to: list)
                    }))
                }
            }
            HStack {
                TextField("送出限額 USD（可留白）", text: $budget).frame(width: 190)
                Button("套用限額") {
                    if budget.isEmpty { viewModel.setSetting(\.openAI.budgetUSD, to: nil) }
                    else if let amount = Decimal(string: budget, locale: Locale(identifier: "en_US_POSIX")),
                            amount > 0, budget.range(of: #"^\d+(\.\d+)?$"#, options: .regularExpression) != nil {
                        viewModel.setSetting(\.openAI.budgetUSD, to: amount)
                    } else { status = "請填入正確的美元金額。" }
                }
                Text(options.budgetUSD.map { OpenAIPricing.display($0) } ?? "未設定").font(.caption)
            }
            Text("每批或每次覆聽獨立估算，含自動重試。實際費用以帳單為準。").font(.caption)
        }
    }
    private func invalidate() { generation = UUID(); probe?.cancel(); status = "" }
    private func save(_ action: AppViewModel.KeyAction) {
        invalidate()
        let value = draft
        Task {
            await viewModel.updateOpenAIKey(value, action: action)
            if value == draft && !viewModel.openAIKeyStatus.contains("失敗") { draft = "" }
        }
    }
    private func check() {
        invalidate()
        let token = generation, model = checking
        let client = OpenAIClient(key: empty ? viewModel.openAIKey ?? "" : draft, transport: viewModel.openAITransport)
        status = "正在檢查模型資訊…"
        probe = Task {
            do {
                try await client.check(model)
                guard generation == token, !Task.isCancelled else { return }
                status = "可讀取模型資訊，音訊轉錄尚未驗證"
            } catch {
                if generation == token && !Task.isCancelled {
                    status = "無法讀取模型資訊。推論權限可能不同。" + ((error as? OpenAIError)?.localizedDescription ?? "連線未完成")
                }
            }
        }
    }
}
