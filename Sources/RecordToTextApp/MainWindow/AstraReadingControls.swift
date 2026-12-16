import AppKit
import SwiftUI
import RecordToTextCore

struct AstraReadingControls: View {
    @ObservedObject var session: ReaderSession
    let edition: AstraReadingEdition

    var body: some View {
        HStack(spacing: 12) {
            Picker("逐字稿檢視方式", selection: Binding(get: { session.isReading }, set: session.setReading)) {
                Text("閱讀版").tag(true)
                Text("核對版").tag(false)
            }
            .labelsHidden().pickerStyle(.segmented).fixedSize()
            .help("在正文按 ⌥⌘R 切換閱讀版與核對版。")
            .disabled(!session.hasEdition)
            if session.hasEdition {
                let count = edition.questions.count
                if count > 0 {
                    Label("待確認 \(count)", systemImage: "questionmark.circle")
                        .fixedSize()
                        .accessibilityLabel("共 \(count) 處待確認")
                        .help("依序定位原稿中的待確認發言，不會自動播放或送出。")
                    ControlGroup {
                        questionButton(-1, label: "上一處待確認", symbol: "chevron.up")
                            .keyboardShortcut(.upArrow, modifiers: [.command, .option])
                        questionButton(1, label: "下一處待確認", symbol: "chevron.down")
                            .keyboardShortcut(.downArrow, modifiers: [.command, .option])
                    }.labelStyle(.iconOnly).fixedSize()
                }
                Spacer(minLength: 0)
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 12) { actions }.fixedSize()
                    Menu("更多", systemImage: "ellipsis.circle") { actions }
                        .labelStyle(.iconOnly)
                        .accessibilityLabel("更多閱讀操作")
                        .fixedSize()
                }
            } else {
                Text("校訂期間保留原文檢視").font(.callout).foregroundStyle(.secondary)
            }
        }
        .disabled(session.saving)
        .sheet(isPresented: $session.showingSpeakers) {
            AstraSpeakerSheet(session:session, edition:edition)
        }
        .sheet(isPresented: $session.showingExport) {
            AstraReadingExport(session: session, edition: edition)
        }
    }

    private func questionButton(_ step: Int, label: String, symbol: String) -> some View {
        // AppKit reads the segment image description when the control group
        // is icon-only, even with a SwiftUI accessibility label on the button.
        Button { session.jumpQuestion(step) } label: {
            if let icon = NSImage(systemSymbolName: symbol, accessibilityDescription: label) {
                Image(nsImage: icon)
            } else {
                Text(label)
            }
        }
        .accessibilityLabel(label)
        .help(label)
    }

    @ViewBuilder private var actions: some View {
        if edition.turns.contains(where: { $0.speaker != nil }) {
            Button(session.namesPending ? "講者 •" : "講者…") { session.showingSpeakers = true }
                .accessibilityLabel(session.namesPending ? "核對講者，尚未另存" : "核對講者")
                .keyboardShortcut("s", modifiers: [.command, .option])
                .help("按片段核對講者。確認後只更新閱讀版。")
                .disabled(session.dirty)
        }
        Button("另存閱讀版…", systemImage: "square.and.arrow.down") { session.showingExport = true }
            .accessibilityLabel("另存閱讀版")
            .help("只在本機產生另一份 TXT，原稿不變。")
            .keyboardShortcut("e", modifiers: [.command, .shift])
    }
}

struct AstraReadingExport: View {
    @ObservedObject var session: ReaderSession
    let edition: AstraReadingEdition
    @State private var folder: URL
    @State private var name: String

    init(session: ReaderSession, edition: AstraReadingEdition) {
        self.session = session
        self.edition = edition
        let directory = edition.document.file.deletingLastPathComponent()
        _folder = State(initialValue: directory)
        _name = State(initialValue: edition.suggestedURL(in: directory).lastPathComponent)
    }

    private var destination: URL? {
        guard name.lowercased().hasSuffix(".txt"), name.count > 4,
              !name.contains("/"), !name.contains(":"), !name.hasPrefix("."),
              name.rangeOfCharacter(from: .controlCharacters) == nil else { return nil }
        return folder.appendingPathComponent(name, isDirectory: false)
    }
    private var exists: Bool { destination.map { FileManager.default.fileExists(atPath: $0.path) } ?? false }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("另存閱讀版").font(.title2.bold())
            Text("共 \(edition.segmentCount) 段，\(edition.questions.count) 處待確認。另存為 UTF-8 文字檔，保留原稿及其時間標記。")
                .foregroundStyle(.secondary)
            ScrollView {
                Text(verbatim: String(edition.text.prefix(1600)))
                    .frame(maxWidth: .infinity, alignment: .leading).lineSpacing(4)
                if edition.text.count > 1600 {
                    Text("僅預覽開頭，另存時包含全文。").font(.caption).foregroundStyle(.secondary)
                }
            }
            .padding(12).background(Color(nsColor: .textBackgroundColor), in: RoundedRectangle(cornerRadius: 8))
            LabeledContent("檔名") { TextField("閱讀版檔名", text: $name) }
            HStack {
                Text(folder.path).lineLimit(1).truncationMode(.middle).help(folder.path)
                Spacer()
                Button("選擇資料夾…") {
                    let panel = NSOpenPanel()
                    panel.canChooseDirectories = true
                    panel.canChooseFiles = false
                    panel.directoryURL = folder
                    panel.prompt = "選擇"
                    if panel.runModal() == .OK, let url = panel.url {
                        folder = url
                        name = edition.suggestedURL(in: url).lastPathComponent
                    }
                }
            }
            if exists {
                HStack {
                    Text("已經有同名檔案，請更換檔名。").foregroundStyle(.orange)
                    Button("使用建議檔名") {
                        name = edition.suggestedURL(in: folder).lastPathComponent
                    }
                }
            } else if destination == nil {
                Text("請輸入有效的 .txt 檔名。").foregroundStyle(.orange)
            } else if let reason = session.exportError {
                Text(reason).foregroundStyle(.red).fixedSize(horizontal: false, vertical: true)
            }
            HStack {
                Spacer()
                Button("取消") { session.showingExport = false }.keyboardShortcut(.cancelAction)
                Button("另存") {
                    if let destination { session.exportReading(to: destination) }
                }.keyboardShortcut(.defaultAction).disabled(exists || destination == nil)
            }
        }
        .disabled(session.saving)
        .onChange(of: destination) { _, _ in session.clearExportError() }
        .interactiveDismissDisabled(session.saving)
        .padding(22).frame(width: 580, height: 530)
    }
}
