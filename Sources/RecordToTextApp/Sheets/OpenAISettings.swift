import RecordToTextCore
import SwiftUI

struct OpenAISettings: View {
    @ObservedObject var viewModel: AppViewModel
    @ObservedObject private var credentials: CredentialProbeController
    @State private var draft = ""
    @State private var status = ""
    @State private var probe: Task<Void, Never>?
    @State private var generation = UUID()
    @State private var checking = OpenAIMode.deep
    @State private var budget = ""

    init(viewModel: AppViewModel) {
        self.viewModel = viewModel
        self.credentials = viewModel.credentialProbe
    }

    private var options: OpenAIOptions { viewModel.settings.openAI }
    private var empty: Bool { draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }

    var body: some View {
        Section("OpenAI · 自備 API 金鑰") {
            SecureField("新金鑰（僅明確儲存才會寫入）", text: $draft)
            Text(credentials.openAIKeyStatus).font(.callout)
            HStack {
                Button("儲存到 Keychain") { save(.save) }.disabled(empty)
                Button("僅本次使用") { save(.session) }.disabled(empty)
                Button("清除 OpenAI 金鑰", role: .destructive) { save(.clear) }
            }
            .disabled(credentials.keyBusy)
            HStack {
                Picker("檢查模型", selection: $checking) {
                    ForEach(OpenAIMode.allCases, id: \.self) { Text($0.rawValue).tag($0) }
                }
                Button("檢查模型存取") { check() }
                    .disabled(credentials.keyBusy || (empty && credentials.openAIKey == nil))
            }
            if !status.isEmpty {
                Text(status).font(.caption)
            }
        }
        .onChange(of: draft) { invalidate() }
        .onChange(of: checking) { invalidate() }
        .onChange(of: options.mode) { invalidate() }
        .onDisappear {
            invalidate()
            draft = ""
        }

        Section("整場錄音 · OpenAI") {
            Picker(
                "轉錄模式",
                selection: Binding(get: { options.mode }, set: { viewModel.setSetting(\.openAI.mode, to: $0) })
            ) {
                Text(OpenAIMode.standard.label).tag(OpenAIMode.standard)
                if options.enableDeep {
                    Text(OpenAIMode.deep.label).tag(OpenAIMode.deep)
                }
            }
            Text(options.mode.note).font(.callout)
            if options.mode == .standard {
                Text("語言提示 · 不選即自動辨識").font(.caption)
                ForEach(["zh", "en", "ja"], id: \.self) { code in
                    Toggle(
                        code,
                        isOn: Binding(
                            get: { options.languages.contains(code) },
                            set: { use in
                                let list = options.languages.filter { $0 != code } + (use ? [code] : [])
                                viewModel.setSetting(\.openAI.languages, to: list)
                            }
                        )
                    )
                }
            } else {
                AstraProfilePicker(
                    profile: Binding(get: { options.profile }, set: { viewModel.setSetting(\.openAI.profile, to: $0) })
                )
                Text("套用到新錄音。已加入的工作保留原設定，可在工作列明確更新。推理強度與分段長度可能影響等待、截斷和費用。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            HStack {
                TextField("送出限額 USD（可留白）", text: $budget).frame(width: 190)
                Button("套用限額") {
                    if budget.isEmpty {
                        viewModel.setSetting(\.openAI.budgetUSD, to: nil)
                    } else if let amount = Decimal(string: budget, locale: Locale(identifier: "en_US_POSIX")),
                              amount > 0,
                              budget.range(of: #"^\d+(\.\d+)?$"#, options: .regularExpression) != nil {
                        viewModel.setSetting(\.openAI.budgetUSD, to: amount)
                    } else {
                        status = "請填入正確的美元金額。"
                    }
                }
                Text(options.budgetUSD.map { OpenAIPricing.display($0) } ?? "未設定").font(.caption)
            }
            Text("每批轉錄、每次試轉及覆聽各自計算限額。整批轉錄包含自動重試。實際費用以帳單為準。").font(.caption)
        }
    }

    private func invalidate() {
        generation = UUID()
        probe?.cancel()
        status = ""
    }

    private func save(_ action: AppViewModel.KeyAction) {
        invalidate()
        let value = draft
        Task {
            await credentials.updateOpenAIKey(value, action: action)
            if value == draft && !credentials.openAIKeyStatus.contains("失敗") {
                draft = ""
            }
        }
    }

    private func check() {
        invalidate()
        let token = generation
        let model = checking
        let client = OpenAIClient(
            key: empty ? credentials.openAIKey ?? "" : draft,
            transport: viewModel.openAITransport
        )
        status = "正在檢查模型資訊…"
        probe = Task {
            do {
                try await client.check(model)
                guard generation == token, !Task.isCancelled else { return }
                status = "可讀取模型資訊，音訊轉錄尚未驗證"
            } catch {
                if generation == token && !Task.isCancelled {
                    let detail = (error as? OpenAIError)?.localizedDescription ?? "連線未完成"
                    status = "無法讀取模型資訊。推論權限可能不同。" + detail
                }
            }
        }
    }
}

struct AstraProfilePicker: View {
    @Binding var profile: AstraProfile

    var body: some View {
        if profile.supported {
            Picker("轉錄指令", selection: $profile.promptVersion) {
                Text("原版 v1").tag(1)
                Text("會議版 v2（試驗）").tag(2)
            }
            if profile.promptVersion == 2 {
                Text("保留中英文原詞、專名、否定及數字更正。辨識結果仍需核對原音。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Picker("推理強度", selection: $profile.effort) {
                Text("Low · 預設").tag("low")
                Text("Medium · 試驗").tag("medium")
                Text("High · 試驗").tag("high")
            }
            if profile.effort != "low" {
                Text("推理可能增加等待、截斷風險與費用，辨識準確度仍需實測。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Picker("每段音訊上限", selection: $profile.segmentSeconds) {
                Text("5 分鐘 · 預設").tag(300)
                Text("10 分鐘 · 試驗").tag(600)
                Text("15 分鐘 · 試驗").tag(900)
            }
            if profile.segmentSeconds > 300 {
                Label("等待時間可能變長。中斷後需重新確認，未完成範圍可能再次計費。", systemImage: "exclamationmark.triangle")
                    .font(.callout)
            }
        } else {
            Text(profile.label)
            Button("為新工作恢復原版設定") { profile = .init() }
        }
    }
}
