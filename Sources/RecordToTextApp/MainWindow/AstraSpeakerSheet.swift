import RecordToTextCore
import SwiftUI

struct AstraSpeakerSheet: View {
    @ObservedObject var session: ReaderSession
    let edition: AstraReadingEdition
    private let examples: [AstraReadingEdition.Turn]
    @State private var draft: [AstraSpeakerKey: String]
    @State private var conflict = false
    @State private var errorMessage: String?
    @State private var search = ""

    init(session: ReaderSession, edition: AstraReadingEdition) {
        self.session = session
        self.edition = edition
        _draft = State(initialValue: session.speakerNames)
        var examples = [AstraSpeakerKey: AstraReadingEdition.Turn]()
        for turn in edition.turns {
            guard let key = turn.key else { continue }
            if examples[key] == nil || turn.candidate != nil {
                examples[key] = turn
            }
        }
        self.examples = examples.values.sorted { lhs, rhs in
            if let name = lhs.candidate, let other = rhs.candidate, name != other {
                return name < other
            }
            if (lhs.candidate == nil) != (rhs.candidate == nil) {
                return lhs.candidate != nil
            }
            return lhs.source.location < rhs.source.location
        }
    }

    private var names: [AstraSpeakerKey: String] {
        draft
            .mapValues { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.value.isEmpty }
    }

    private var valid: Bool {
        names.values.allSatisfy(AstraReferences.validName)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("核對講者").font(.title2.bold())
            Text("代號只在同一片段有效。可逐一採用候選或輸入姓名，留空就保留代號。確認後只套用到這次閱讀，另存閱讀版才能保留。")
                .foregroundStyle(.secondary)
            HStack {
                TextField("搜尋片段、講者或候選人", text: $search)
                if session.playing {
                    Button("停止播放") { session.stop() }
                }
                if session.namesPending && !session.savedNames.isEmpty {
                    Button("還原已另存標記") { draft = session.savedNames }
                }
                Button("全部改回代號") { draft = [:] }
            }
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 10) {
                    ForEach(examples, id: \.source.location) { turn in
                        if let key = turn.key,
                           search.isEmpty || [key.label, turn.candidate ?? "", session.speakerNames[key] ?? ""]
                           .contains(where: { $0.localizedCaseInsensitiveContains(search) }) {
                            entry(turn, key)
                            Divider()
                        }
                    }
                }
                .padding(3)
            }
            if !valid {
                Text("每個姓名須有文字，最多 40 字，不可含換行、冒號或方括號。")
                    .foregroundStyle(.red)
            }
            if let errorMessage {
                Text(errorMessage).foregroundStyle(.red)
            }
            HStack {
                Text("已填 \(names.count) / \(examples.count)")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Spacer()
                Button("取消") { session.showingSpeakers = false }
                    .keyboardShortcut(.cancelAction)
                Button("確認標記") {
                    let groups = Dictionary(grouping: names.keys, by: \.segment)
                    if groups.values.contains(where: { Set($0.compactMap { names[$0] }).count < $0.count }) {
                        conflict = true
                    } else {
                        save()
                    }
                }
                .buttonStyle(.borderedProminent)
                .disabled(!valid)
            }
        }
        .padding(20)
        .frame(width: 580, height: 550)
        .disabled(session.saving)
        .interactiveDismissDisabled(session.saving)
        .onDisappear { session.stop() }
        .alert("同一片段中有不同代號使用同一姓名", isPresented: $conflict) {
            Button("返回核對", role: .cancel) {}
            Button("確認使用相同姓名") { save() }
        } message: {
            Text("不同代號仍會保留各自的發言邊界。")
        }
    }

    private func entry(_ turn: AstraReadingEdition.Turn, _ key: AstraSpeakerKey) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text(key.label).font(.headline)
                Text(turn.start.map { "約 " + AudioRange.clock($0) } ?? "時間待核對")
                    .font(.caption.monospacedDigit())
                Spacer()
                Button("定位原句") {
                    session.focusSpeaker(turn, playAudio: false)
                    session.showingSpeakers = false
                }
                .disabled(names != session.speakerNames)
                .help("請先確認修改的標記")
                Button("回聽") { session.focusSpeaker(turn, playAudio: true) }
                    .disabled(session.audio == nil)
            }
            Text(verbatim: (edition.document.text as NSString).substring(with: turn.source))
                .textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
            HStack {
                if let name = turn.candidate {
                    Text("可能是 \(name)").foregroundStyle(.secondary)
                    Button("採用") { draft[key] = name }
                }
                TextField(
                    "保留代號",
                    text: Binding(get: { draft[key] ?? "" }, set: { draft[key] = $0 })
                )
                .accessibilityLabel(key.label + "的姓名")
                Button("清除") { draft[key] = nil }
                    .disabled(draft[key]?.isEmpty != false)
            }
        }
        .controlSize(.small)
    }

    private func save() {
        Task {
            do {
                try await session.applyNames(names)
                session.showingSpeakers = false
            } catch {
                errorMessage = error.localizedDescription
            }
        }
    }
}
