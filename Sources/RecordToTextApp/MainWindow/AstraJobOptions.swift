import RecordToTextCore
import SwiftUI

/// Only explicit actions replace the editor contents. Typing and IME composition
/// never trigger a rewrite. Undo is valid only while that exact result remains.
struct TermBoundaryControls: View {
    @Binding var text: String
    @Binding var splitChinese: Bool
    var saved = Set<String>()
    @State private var undo: (before: String, after: String)?
    @State private var selection = ""

    var body: some View {
        let entries = TermParser.entries(text, preserving: saved, splitChinese: splitChinese)
        let terms = TermParser.merge([entries])
        let suggestions = terms.filter { !TermParser.possibleWords($0).isEmpty }
        let spaces = terms.filter { $0.contains(where: \.isWhitespace) }
        let chosen = spaces.contains(selection) ? selection : suggestions.first ?? spaces.first
        VStack(alignment: .leading, spacing: 5) {
            HStack {
                Toggle("自動拆開新輸入的純中文空格詞", isOn: $splitChinese)
                Spacer()
                if let change = undo, text == change.after {
                    Button("復原拆分") {
                        text = change.before
                        undo = nil
                    }
                }
            }
            Text(
                "原始 \(entries.count) · 合併重複 \(entries.count - terms.count) · 使用 \(terms.count)/500 · \(terms.reduce(0) { $0 + $1.unicodeScalars.count })/8,000 字元 · \(suggestions.count) 項待核對"
            )
            .monospacedDigit()
            .foregroundStyle(.secondary)
            if let chosen {
                HStack {
                    Picker("詞界", selection: Binding(get: { chosen }, set: { selection = $0 })) {
                        ForEach(spaces, id: \.self) { word in
                            Text(word).lineLimit(1).tag(word)
                        }
                    }
                    .frame(maxWidth: 240)
                    let parts = chosen.split(whereSeparator: \.isWhitespace).map(String.init)
                    Text("可能含 \(parts.count) 個詞")
                    Button("依空格拆分") {
                        let next = entries.flatMap { $0 == chosen ? parts : [$0] }.joined(separator: "\n")
                        undo = (text, next)
                        text = next
                        selection = ""
                    }
                }
            }
        }
        .font(.caption)
        .controlSize(.small)
    }
}

struct AstraVocabulary: View {
    let terms: [String]
    let snapshot: JobSnapshot
    var sources: [[String]]? = nil
    var people: Binding<Set<String>>? = nil
    @State private var search = ""
    @State private var source = ""

    private func labels(_ index: Int) -> [String] {
        if let sources, sources.indices.contains(index) {
            return sources[index]
        }
        return snapshot.sources(for: terms[index])
    }

    var body: some View {
        let groups = Set(terms.indices.flatMap { labels($0) }).sorted()
        let shown = terms.indices.filter {
            (search.isEmpty || terms[$0].localizedCaseInsensitiveContains(search))
                && (!groups.contains(source) || labels($0).contains(source))
        }
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                TextField("搜尋詞條", text: $search)
                Picker("來源", selection: Binding(get: { groups.contains(source) ? source : "" }, set: { source = $0 })) {
                    Text("全部").tag("")
                    ForEach(groups, id: \.self) { Text($0).tag($0) }
                }
                .fixedSize()
                Text("\(shown.count)/\(terms.count)").monospacedDigit()
            }
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 5) {
                    ForEach(shown, id: \.self) { index in
                        let word = terms[index]
                        HStack {
                            if let people {
                                Toggle(
                                    "人名",
                                    isOn: Binding(
                                        get: { people.wrappedValue.contains(word) },
                                        set: { yes in
                                            if yes {
                                                people.wrappedValue.insert(word)
                                            } else {
                                                people.wrappedValue.remove(word)
                                            }
                                        }
                                    )
                                )
                                .disabled(
                                    !AstraReferences.validName(word)
                                        || (!people.wrappedValue.contains(word) && people.wrappedValue.count >= 8)
                                )
                                .accessibilityLabel("標記 \(word) 為人名")
                            }
                            Text(word).textSelection(.enabled)
                            if !TermParser.possibleWords(word).isEmpty {
                                Label("核對詞界", systemImage: "questionmark.circle").font(.caption)
                            }
                            Spacer()
                            Text(labels(index).joined(separator: "、"))
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                }
                .padding(.trailing, 6)
            }
            .frame(height: min(170, max(46, CGFloat(terms.count) * 25)))
        }
    }
}

struct AstraVocabularySummary: View {
    let scope: OpenAIScope
    var trial = false

    var body: some View {
        let refs = scope.snapshot.openAI.references
        let names = refs?.people.compactMap { scope.terms.indices.contains($0) ? scope.terms[$0] : nil } ?? []
        if scope.terms.isEmpty {
            Text("詞彙　無")
        } else {
            DisclosureGroup("本次會送出的詞彙 · \(scope.terms.count) 項") {
                AstraVocabulary(terms: scope.terms, snapshot: scope.snapshot)
            }
            if !names.isEmpty {
                Text("講者候選　" + names.joined(separator: "、"))
            }
            if !trial && refs?.carryTerms == true {
                Text("延續最近兩段的核准詞條，最多 24 項。只送詞條編號，不傳前段原句或額外音訊。")
            }
        }
    }
}

struct AstraJobOptions: View {
    let model: AppViewModel
    @ObservedObject var batch: OpenAIBatchController
    let row: OpenAIPreview
    @Environment(\.dismiss) private var dismiss
    @State private var profile: AstraProfile
    @State private var draft: String
    @State private var splitChinese = true
    @State private var carry: Bool
    @State private var suggest: Bool
    @State private var names: Set<String>
    @State private var saving = false
    @State private var problem: String?
    @State private var current: PromptBuildResult?
    @State private var shorten = false

    init(model: AppViewModel, row: OpenAIPreview) {
        self.model = model
        self.batch = model.openAIBatch
        self.row = row
        let snapshot = row.scope.snapshot
        let refs = snapshot.openAI.references ?? AstraReferences()
        _profile = State(initialValue: snapshot.openAI.profile)
        _draft = State(initialValue: row.scope.terms.joined(separator: "\n"))
        _carry = State(initialValue: refs.carryTerms)
        _suggest = State(initialValue: !refs.people.isEmpty)
        let initialNames = Set(refs.people.compactMap {
            row.scope.terms.indices.contains($0) ? row.scope.terms[$0] : nil
        })
        _names = State(initialValue: initialNames)
    }

    private var editable: Bool { row.scope.resume == nil && !row.restartsFromBeginning }
    private var saved: Set<String> { Set(current?.terms ?? row.scope.terms) }
    private var words: [String] {
        TermParser.merge([TermParser.entries(draft, preserving: saved, splitChinese: splitChinese)])
    }
    private var canShorten: Bool { row.scope.resume != nil && profile.segmentSeconds > 300 }

    private var validation: String? {
        if !editable { return nil }
        let terms = words
        if terms.count > 500 {
            return "超出 \(terms.count - 500) 個詞條，請刪減。"
        }
        let scalarCount = terms.reduce(0) { $0 + $1.unicodeScalars.count }
        if scalarCount > 8000 {
            return "超出 \(scalarCount - 8000) 個 Unicode 字元，請刪減。"
        }
        if profile.promptVersion == 2 && suggest && names.isDisjoint(with: Set(terms)) {
            return "請勾選至少一位講者，或關閉候選提示。"
        }
        return nil
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("這筆錄音的 Astra 設定").font(.title2.bold())
            Text(row.scope.source.lastPathComponent)
                .lineLimit(1)
                .truncationMode(.middle)
            Divider()
            ScrollView {
                VStack(alignment: .leading, spacing: 10) {
                    if editable {
                        editor
                    } else {
                        Text(profile.label)
                        Text("續跑保留原設定及已驗證片段。要更改詞庫、推理或指令，請另加一筆。")
                        if canShorten {
                            Toggle("只將未完成部分改成每段最長 5 分鐘", isOn: $shorten)
                            Text("保留原有長段。返回批次核對新範圍及費用後，才會送出。")
                        }
                        AstraVocabularySummary(scope: row.scope)
                    }
                }
                .padding(4)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            if let warning = validation ?? problem {
                Label(warning, systemImage: "exclamationmark.triangle").foregroundStyle(.red)
            }
            HStack {
                Text("套用後返回批次預覽，尚未送出。").font(.caption)
                Spacer()
                Button("取消") { dismiss() }.keyboardShortcut(.cancelAction)
                Button(saving ? "核對中…" : "只套用這筆") { apply() }
                    .buttonStyle(.borderedProminent)
                    .disabled(validation != nil || (!editable && !shorten))
            }
        }
        .padding(20)
        .frame(width: 590, height: 625)
        .disabled(saving)
        .interactiveDismissDisabled(saving)
    }

    @ViewBuilder
    private var editor: some View {
        AstraProfilePicker(profile: $profile)
        Divider()
        HStack {
            Text("本次會送出的詞彙").font(.headline)
            Spacer()
            if let now = try? batch.currentAstraVocabulary(), now.terms != row.scope.terms {
                Button("改用目前詞庫") {
                    current = now
                    draft = now.terms.joined(separator: "\n")
                    names = []
                    suggest = false
                }
            }
        }
        Text(current == nil ? "以加入這筆工作時的詞條為準。每行一詞，修改只影響這筆錄音。" : "已載入目前詞彙，原本勾選的人名已清除。")
            .font(.caption)
            .foregroundStyle(.secondary)
        TextEditor(text: $draft)
            .frame(height: 88)
            .accessibilityLabel("本次詞彙")
            .overlay(RoundedRectangle(cornerRadius: 5).stroke(.secondary.opacity(0.3)))
        TermBoundaryControls(text: $draft, splitChinese: $splitChinese, saved: saved)
        let terms = words
        if profile.promptVersion == 2 {
            Toggle("延續已核准詞彙", isOn: $carry).disabled(terms.isEmpty)
            if carry && !terms.isEmpty {
                Text("只附最近兩個已完成片段中用過的詞條編號，上限 24 個。先看最近一段，再按次數及詞序。編號從 0 起算，不附前段原句或音訊。")
                    .font(.caption)
            }
            let valid = terms.contains(where: AstraReferences.validName)
            Toggle("提示講者候選（已選 \(Set(terms).intersection(names).count)/8）", isOn: $suggest)
                .disabled(!valid && !suggest)
            if !valid {
                Text("請先加入可以勾選的人名。").font(.caption)
            } else if suggest {
                Text("只送下方勾選的人名編號。候選需有本段自我介紹，核對前一律保留代號。").font(.caption)
            }
        } else {
            Text("切換到會議版 v2，可選用跨段詞彙和講者候選。").font(.caption)
        }
        AstraVocabulary(
            terms: terms,
            snapshot: row.scope.snapshot,
            sources: current?.terms == terms ? current?.sources : nil,
            people: profile.promptVersion == 2 && suggest ? $names : nil
        )
        .onChange(of: terms) { _, newTerms in
            names.formIntersection(newTerms)
        }
        if !row.scope.snapshot.cloudRecordingContext.isEmpty {
            Text("錄音背景　" + row.scope.snapshot.cloudRecordingContext)
        }
    }

    private func apply() {
        guard !saving else { return }
        let terms = editable ? words : row.scope.terms
        var selected = profile
        if shorten {
            selected.segmentSeconds = 300
        }
        let refs: AstraReferences?
        if editable {
            if selected.promptVersion == 2 {
                let selectedPeople = suggest ? terms.indices.filter { names.contains(terms[$0]) } : []
                refs = AstraReferences(carryTerms: carry && !terms.isEmpty, people: selectedPeople)
            } else {
                refs = nil
            }
        } else {
            refs = row.scope.snapshot.openAI.references
        }
        saving = true
        Task {
            defer { saving = false }
            do {
                try await batch.reviseAstra(
                    row,
                    profile: selected,
                    terms: terms,
                    references: refs,
                    useCurrentSources: current?.terms == terms
                )
                dismiss()
            } catch {
                problem = error.localizedDescription
            }
        }
    }
}
