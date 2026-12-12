import AppKit
import SwiftUI
import RecordToTextCore

struct ReadingText: NSViewRepresentable {
    @ObservedObject var session: ReaderSession
    func makeCoordinator() -> Coordinator { Coordinator(session) }
    final class Coordinator: NSObject, NSTextViewDelegate {
        let session: ReaderSession
        var offset = 0
        var syncing = false
        var highlight: NSRange?
        var visible: NSRange?
        var revision: UUID?
        init(_ session: ReaderSession) { self.session = session }
        @MainActor func textViewDidChangeSelection(_ notification: Notification) {
            guard !syncing, let view = notification.object as? NSTextView else { return }
            let r = view.selectedRange()
            guard r.location != NSNotFound else { return }
            session.selection = NSRange(location: r.location + offset, length: r.length)
        }
    }
    func makeNSView(context: Context) -> NSScrollView {
        let scroll = NSTextView.scrollableTextView()
        let text = scroll.documentView as! NSTextView
        text.isEditable = false
        text.isSelectable = true
        text.textContainerInset = NSSize(width: 18, height: 16)
        text.backgroundColor = .textBackgroundColor
        text.delegate = context.coordinator
        text.setAccessibilityLabel("逐字稿正文")
        return scroll
    }
    func updateNSView(_ scroll: NSScrollView, context: Context) {
        guard let view = scroll.documentView as? NSTextView else { return }
        let range = session.displayRange
        context.coordinator.syncing = true
        defer { context.coordinator.syncing = false }
        context.coordinator.offset = range.location
        if context.coordinator.visible != range || context.coordinator.revision != session.revision {
            context.coordinator.highlight = nil
            context.coordinator.visible = range
            context.coordinator.revision = session.revision
            let chunk = (session.text as NSString).substring(with: range)
            let style = NSMutableParagraphStyle()
            style.lineHeightMultiple = 1.55
            let size = max(16, NSFont.preferredFont(forTextStyle: .body).pointSize)
            let attributed = NSMutableAttributedString(string: chunk, attributes: [
                .font: NSFont.systemFont(ofSize: size), .paragraphStyle: style, .foregroundColor: NSColor.textColor])
            for (pattern, font) in [(#"(?m)^\[\d+:[^\]\n]+\]"#, NSFont.monospacedDigitSystemFont(ofSize: size - 2, weight: .medium)),
                                    (#"(?m)^[^\s：:\[\]【】]{1,20}[：:]"#, NSFont.systemFont(ofSize: size, weight: .semibold))] {
                let re = try! NSRegularExpression(pattern: pattern)
                for m in re.matches(in: chunk, range: NSRange(location: 0, length: attributed.length)) {
                    attributed.addAttribute(.font, value: font, range: m.range)
                }
            }
            view.textStorage?.setAttributedString(attributed)
        }
        let local = NSRange(location: session.selection.location - range.location, length: session.selection.length)
        let match = session.hits.indices.contains(session.hit) && session.hits[session.hit] == session.selection
        let highlight = match ? local : nil
        if highlight != context.coordinator.highlight {
            if let previous = context.coordinator.highlight, NSMaxRange(previous) <= view.string.utf16.count {
                view.layoutManager?.removeTemporaryAttribute(.backgroundColor, forCharacterRange: previous)
            }
            if let highlight {
                view.layoutManager?.addTemporaryAttribute(.backgroundColor,
                    value: NSColor.findHighlightColor.withAlphaComponent(0.45), forCharacterRange: highlight)
            }
            context.coordinator.highlight = highlight
        }
        if view.selectedRange() != local {
            view.setSelectedRange(local)
            view.scrollRangeToVisible(local)
        }
    }
}

struct TranscriptReader: View {
    @ObservedObject var viewModel: AppViewModel
    @ObservedObject var session: ReaderSession
    @State private var quickLook: URL?
    @FocusState private var focused: Bool
    @FocusState private var playerFocused: Bool

    var body: some View {
        GeometryReader { geo in
            HStack(spacing: 0) {
                if geo.size.width >= 1080 {
                    VStack(alignment: .leading, spacing: 8) {
                        Text("最近紀錄").font(.headline).padding(.horizontal)
                        if let job = viewModel.activeJob { Text(job.stage.displayName + " · " + job.displayName).lineLimit(2).padding(.horizontal) }
                        List(viewModel.readableJobs) { summary in
                            Button { viewModel.read(summary) } label: {
                                VStack(alignment: .leading, spacing: 4) {
                                    Text(HistoryRowPresentation(summary: summary).title).lineLimit(1).truncationMode(.middle)
                                    Text(HistoryRowPresentation(summary: summary).status).font(.caption).foregroundStyle(.secondary)
                                }.padding(.vertical, 5)
                            }.buttonStyle(.plain).listRowBackground(summary.id == session.job.id ? Color.indigo.opacity(0.13) : .clear)
                        }
                    }.padding(.top).frame(width: 320)
                    Divider()
                }
                VStack(alignment: .leading, spacing: 10) {
                    HStack {
                        Button { viewModel.leaveReader() } label: { Label("返回", systemImage: "chevron.backward") }
                        VStack(alignment: .leading) {
                            Text(session.doc.file.lastPathComponent).font(.headline).lineLimit(1).truncationMode(.middle)
                            Text(HistoryRowPresentation(summary: session.job).status).font(.callout).foregroundStyle(.secondary)
                        }
                        Spacer()
                        Button("搜尋", systemImage: "magnifyingglass") { session.finding = true; Task { @MainActor in focused = true } }.keyboardShortcut("f")
                        Menu("更多") {
                            Button("快速查看") { quickLook = session.doc.file }
                            Button("重新載入") { viewModel.read(session.job) }
                            Button("打開文字檔") { viewModel.openOutput(for: session.job) }
                            Button("在 Finder 顯示") { viewModel.revealOutput(for: session.job) }
                        }.fixedSize()
                    }
                    if session.finding {
                        HStack {
                            TextField("搜尋目前稿件", text: $session.query).focused($focused).onSubmit { session.jump(1) }
                            Text(session.hits.isEmpty ? "無結果" : "\(session.hit + 1) / \(session.hits.count)").monospacedDigit()
                            Button("上一筆") { session.jump(-1) }.keyboardShortcut("g", modifiers: [.command,.shift])
                            Button("下一筆") { session.jump(1) }.keyboardShortcut("g")
                            Button("完成") { session.finding = false }
                        }
                    }
                    if !session.message.isEmpty { Text(session.message).font(.callout).textSelection(.enabled).lineLimit(2).help(session.message) }
                    ReadingText(session: session).clipShape(RoundedRectangle(cornerRadius: 8))
                    HStack {
                        if session.doc.pages.count > 1 && session.text == session.doc.text {
                            Picker("頁", selection: $session.page) {
                                ForEach(session.doc.pages.indices, id: \.self) { Text("\($0+1)").tag($0) }
                            }.frame(width: 90).onChange(of: session.page) { _, page in
                                let range = session.doc.pages[page]
                                if !NSLocationInRange(session.selection.location, range) { session.selection = .init(location: range.location, length: 0) }
                            }
                        }
                        Button("校訂選文") { session.editDraft = session.selected; session.editing = true }
                        Button("復原") { session.undo() }.disabled(!session.canUndo)
                        Button("重做") { session.redo() }.disabled(!session.canRedo)
                        Spacer()
                        Button("另存校訂副本") { session.save() }.disabled(!session.dirty || session.saving)
                    }
                    Divider()
                    controls
                }.padding(18)
            }
        }
        .transcriptQuickLookPreview($quickLook)
        .onExitCommand { if session.finding { session.finding = false } else { viewModel.leaveReader() } }
        .sheet(isPresented: $session.reviewing) {
            AstraReviewSheet(model: viewModel, session: session)
        }
        .sheet(isPresented: $session.editing) {
            VStack(alignment: .leading) {
                Text("校訂選文 · 只修改記憶體草稿").font(.headline)
                TextEditor(text: $session.editDraft).frame(width: 480, height: 160)
                HStack {
                    Spacer()
                    Button("取消") { session.editing = false }.keyboardShortcut(.cancelAction)
                    Button("套用") { session.edit(session.editDraft); session.editing = false }
                }
            }.padding()
        }
    }

    @ViewBuilder private var controls: some View {
        HStack {
            Text(session.audioStatus).font(.callout)
            Spacer()
            if session.audio != nil {
                Button(session.selection.length == 0 ? "聽取此區間…" : "以 Astra 覆聽…") {
                    session.stop()
                    session.reviewing = true
                }.disabled(session.saving || session.job.resolvedOutputCompleteness == .hasGaps)
                    .help("僅在確認後送出選段。含攔截缺口的稿件保留人工核對。")
            }
            Button("指定原音…") { session.chooseAudio() }
        }
        if session.audio != nil {
            HStack {
                Button("倒退 5 秒", systemImage: "gobackward.5") { session.seek(session.position - 5000) }
                Button(session.playing ? "暫停" : "播放", systemImage: session.playing ? "pause.fill" : "play.fill") { session.play() }
                    .focused($playerFocused)
                Button("前進 5 秒", systemImage: "goforward.5") { session.seek(session.position + 5000) }
                Button("停止", systemImage: "stop.fill") { session.stop(); session.seek(Double(session.lower)) }
                Slider(value: Binding(get: { session.position }, set: { session.seek($0) }),
                       in: Double(session.lower)...Double(session.upper)).accessibilityLabel("原音播放位置")
                Text(AudioRange.clock(Int(session.position))).monospacedDigit()
                Picker("速度", selection: $session.rate) {
                    ForEach([Float(0.75),1,1.25,1.5,2], id: \.self) { Text(String(format:"%.2g×", $0)).tag($0) }
                }.labelsHidden().frame(width: 88)
            }.labelStyle(.iconOnly)
            HStack {
                Text(session.origin).font(.caption)
                Button("依標題定位") { session.locate() }
                rangeField("起", $session.start)
                rangeField("訖", $session.end)
                Button("重播選段") { session.play(clip: true) }.disabled(session.interval == nil)
            }
        }
    }
    private func rangeField(_ label: String, _ binding: Binding<Int>) -> some View {
        HStack(spacing: 3) {
            Button(label) { binding.wrappedValue = Int(session.position); session.origin = "手動指定" }.help("使用目前播放位置")
            TextField("毫秒", value: binding, format: .number.grouping(.never)).frame(width: 82)
                .accessibilityLabel(label + "點毫秒").onSubmit { session.origin = "手動指定" }
            Text("ms").font(.caption)
        }
    }
}
