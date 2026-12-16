import AppKit
import RecordToTextCore
import SwiftUI

final class TranscriptTextView: NSTextView {
    weak var session: ReaderSession?
    private var installedActions: [String] = []

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        // SwiftUI menu items can lose their key equivalents when the toolbar
        // collapses. Keep these available while the transcript has focus.
        if window?.firstResponder === self, let session, session.canNavigateEdition {
            let flags = event.modifierFlags.intersection([.command, .option, .control, .shift, .function])
            switch (flags, event.charactersIgnoringModifiers?.lowercased()) {
            case ([.command, .option], "r"):
                if !event.isARepeat { session.setReading(!session.isReading) }
                return true
            case ([.command, .option], "s") where session.canMarkSpeakers:
                session.showingSpeakers = true
                return true
            case ([.command, .shift], "e"):
                session.showingExport = true
                return true
            default:
                break
            }
        }
        return super.performKeyEquivalent(with: event)
    }

    func updateReadingActions() {
        guard let session, session.canNavigateEdition, let edition = session.edition else {
            if !installedActions.isEmpty {
                setAccessibilityCustomActions(nil)
                installedActions = []
            }
            return
        }
        let next = !session.isReading
        var actions: [(String, (ReaderSession) -> Void)] = [
            (next ? "切換至閱讀版" : "切換至核對版", { $0.setReading(next) })
        ]
        if !edition.questions.isEmpty {
            actions.append(("上一處待確認", { $0.jumpQuestion(-1) }))
            actions.append(("下一處待確認", { $0.jumpQuestion(1) }))
        }
        if session.canMarkSpeakers {
            actions.append(("核對講者", { $0.showingSpeakers = true }))
        }
        actions.append(("另存閱讀版", { $0.showingExport = true }))
        let names = actions.map(\.0)
        guard names != installedActions else { return }
        installedActions = names
        // Register stable actions with AppKit. A sheet can open after discovery.
        setAccessibilityCustomActions(actions.map { name, perform in
            NSAccessibilityCustomAction(name: name) { [weak self] in
                guard let session = self?.session, session.canNavigateEdition else { return false }
                perform(session)
                return true
            }
        })
    }

    override func copy(_ sender: Any?) {
        guard let session,
              session.isReading,
              let edition = session.edition,
              edition.segmentCount > 1,
              !session.selected.isEmpty,
              let turn = edition.turn(at: session.selection.location, reading: true) else {
            super.copy(sender)
            return
        }
        let selected = session.selected
        let tag = "第 \(turn.segment + 1) 段・"
        let prefix = session.selection.location >= turn.display.location ? tag + turn.label + "：" : tag
        let copyText = selected.hasPrefix("[") && selected.contains("　片段 ") || session.selection.location == 0
            ? selected
            : prefix + selected
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(copyText, forType: .string)
    }
}

struct ReadingText: NSViewRepresentable {
    private static let timestampHeadingRegex = try? NSRegularExpression(pattern: #"(?m)^\[\d+:[^\]\n]+\]"#)
    private static let speakerPrefixRegex = try? NSRegularExpression(
        pattern: #"(?m)^(?:講者 [0-9]+|[^\s：:\[\]【】]{1,20})[：:]"#
    )

    @ObservedObject var session: ReaderSession

    func makeCoordinator() -> Coordinator {
        Coordinator(session)
    }

    final class Coordinator: NSObject, NSTextViewDelegate {
        let session: ReaderSession
        var offset = 0
        var syncing = false
        var highlight: NSRange?
        var visible: NSRange?
        var revision: UUID?

        init(_ session: ReaderSession) {
            self.session = session
        }

        @MainActor @objc func boundsChanged(_ notification: Notification) {
            guard !syncing,
                  let clip = notification.object as? NSClipView,
                  let view = clip.documentView as? NSTextView,
                  view.string.utf16.count > 0 else {
                return
            }
            let first = view.characterIndexForInsertion(at: CGPoint(x: 20, y: view.visibleRect.minY + 1))
            guard first != NSNotFound else { return }
            session.topOffset = first + offset
        }

        @MainActor func textView(_ textView: NSTextView, clickedOnLink link: Any, at charIndex: Int) -> Bool {
            session.focusQuestion(at: offset + charIndex)
            return true
        }

        @MainActor func textViewDidChangeSelection(_ notification: Notification) {
            guard !syncing, let view = notification.object as? NSTextView else { return }
            let range = view.selectedRange()
            guard range.location != NSNotFound else { return }
            session.topOffset = nil
            session.selection = NSRange(location: range.location + offset, length: range.length)
        }
    }

    func makeNSView(context: Context) -> NSScrollView {
        let scroll = TranscriptTextView.scrollableTextView()
        guard let text = scroll.documentView as? NSTextView else {
            return scroll
        }
        (text as? TranscriptTextView)?.session = session
        scroll.contentView.postsBoundsChangedNotifications = true
        NotificationCenter.default.addObserver(
            context.coordinator,
            selector: #selector(Coordinator.boundsChanged(_:)),
            name: NSView.boundsDidChangeNotification,
            object: scroll.contentView
        )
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
        (view as? TranscriptTextView)?.updateReadingActions()
        let range = session.displayRange
        context.coordinator.syncing = true
        defer { context.coordinator.syncing = false }
        context.coordinator.offset = range.location

        if context.coordinator.visible != range || context.coordinator.revision != session.revision {
            context.coordinator.highlight = nil
            context.coordinator.visible = range
            context.coordinator.revision = session.revision
            let chunk = (session.displayText as NSString).substring(with: range)
            let style = NSMutableParagraphStyle()
            style.lineHeightMultiple = session.isReading ? 1.23 : 1.55
            let size = max(16, NSFont.preferredFont(forTextStyle: .body).pointSize)
            let attributed = NSMutableAttributedString(
                string: chunk,
                attributes: [
                    .font: NSFont.systemFont(ofSize: size),
                    .paragraphStyle: style,
                    .foregroundColor: NSColor.textColor
                ]
            )
            let highlightStyles: [(NSRegularExpression?, NSFont)] = [
                (Self.timestampHeadingRegex, NSFont.monospacedDigitSystemFont(ofSize: size - 2, weight: .medium)),
                (Self.speakerPrefixRegex, NSFont.systemFont(ofSize: size, weight: .semibold))
            ]
            for (regex, font) in highlightStyles {
                guard let regex else { continue }
                for match in regex.matches(in: chunk, range: NSRange(location: 0, length: attributed.length)) {
                    attributed.addAttribute(.font, value: font, range: match.range)
                }
            }
            if let edition = session.edition, session.hasEdition {
                for question in edition.questions {
                    let start = question.span(reading: session.isReading).location
                    let length = "〔待確認〕".utf16.count
                    let marker = NSIntersectionRange(range, NSRange(location: start - length, length: length))
                    if marker.length > 0 {
                        attributed.addAttribute(
                            .link,
                            value: NSNumber(value: start),
                            range: NSRange(location: marker.location - range.location, length: marker.length)
                        )
                    }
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
                view.layoutManager?.addTemporaryAttribute(
                    .backgroundColor,
                    value: NSColor.findHighlightColor.withAlphaComponent(0.45),
                    forCharacterRange: highlight
                )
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
    @ObservedObject private var scheduler: QueueSchedulerController
    @ObservedObject var session: ReaderSession
    @State private var quickLook: URL?
    @FocusState private var focused: Bool
    @FocusState private var playerFocused: Bool

    init(viewModel: AppViewModel, session: ReaderSession) {
        self.viewModel = viewModel
        self.scheduler = viewModel.queueScheduler
        self.session = session
    }

    var body: some View {
        GeometryReader { geo in
            HStack(spacing: 0) {
                if geo.size.width >= 1080 {
                    sidebar
                    Divider()
                }
                VStack(alignment: .leading, spacing: 10) {
                    header
                    if session.finding { searchBar }
                    if !session.message.isEmpty {
                        Text(session.message)
                            .font(.callout)
                            .textSelection(.enabled)
                            .lineLimit(2)
                            .help(session.message)
                    }
                    if let edition = session.edition {
                        AstraReadingControls(session: session, edition: edition)
                    }
                    ReadingText(session: session)
                        .clipShape(RoundedRectangle(cornerRadius: 8))
                    editorBar
                    Divider()
                    controls
                }
                .padding(18)
            }
        }
        .transcriptQuickLookPreview($quickLook)
        .onExitCommand {
            if session.finding {
                session.finding = false
            } else {
                viewModel.leaveReader()
            }
        }
        .sheet(isPresented: $session.reviewing) {
            AstraReviewSheet(model: viewModel, session: session)
        }
        .sheet(isPresented: $session.editing) {
            VStack(alignment: .leading) {
                Text("校訂選文 · 只修改記憶體草稿").font(.headline)
                TextEditor(text: $session.editDraft)
                    .frame(width: 480, height: 160)
                HStack {
                    Spacer()
                    Button("取消") { session.editing = false }
                        .keyboardShortcut(.cancelAction)
                    Button("套用") {
                        session.edit(session.editDraft)
                        session.editing = false
                    }
                }
            }
            .padding()
        }
    }

    private var sidebar: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("最近紀錄")
                .font(.headline)
                .padding(.horizontal)
            if let job = viewModel.activeJob {
                Text(job.stage.displayName + " · " + job.displayName)
                    .lineLimit(2)
                    .padding(.horizontal)
            }
            List(viewModel.readableJobs) { summary in
                Button {
                    viewModel.read(summary)
                } label: {
                    VStack(alignment: .leading, spacing: 4) {
                        Text(HistoryRowPresentation(summary: summary).title)
                            .lineLimit(1)
                            .truncationMode(.middle)
                        Text(HistoryRowPresentation(summary: summary).status)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    .padding(.vertical, 5)
                }
                .buttonStyle(.plain)
                .listRowBackground(summary.id == session.job.id ? Color.indigo.opacity(0.13) : .clear)
            }
        }
        .padding(.top)
        .frame(width: 320)
    }

    private var header: some View {
        HStack {
            Button {
                viewModel.leaveReader()
            } label: {
                Label("返回", systemImage: "chevron.backward")
            }
            VStack(alignment: .leading) {
                Text(session.doc.file.lastPathComponent)
                    .font(.headline)
                    .lineLimit(1)
                    .truncationMode(.middle)
                Text(HistoryRowPresentation(summary: session.job).status)
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }
            Spacer()
            Button("搜尋", systemImage: "magnifyingglass") {
                session.finding = true
                Task { @MainActor in focused = true }
            }
            .keyboardShortcut("f")
            Menu("更多") {
                if session.hasEdition {
                    Button(session.isReading ? "切換至核對版" : "切換至閱讀版") {
                        session.setReading(!session.isReading)
                    }
                    .disabled(!session.canNavigateEdition)
                    Divider()
                }
                Button("快速查看") { quickLook = session.doc.file }
                Button("重新載入") { viewModel.read(session.job) }
                Button("打開文字檔") { viewModel.openOutput(for: session.job) }
                Button("在 Finder 顯示") { viewModel.revealOutput(for: session.job) }
            }
            .fixedSize()
        }
    }

    private var searchBar: some View {
        HStack {
            TextField("搜尋目前稿件", text: $session.query)
                .focused($focused)
                .onSubmit { session.jump(1) }
            Text(session.hits.isEmpty ? "無結果" : "\(session.hit + 1) / \(session.hits.count)")
                .monospacedDigit()
            Button("上一筆") { session.jump(-1) }
                .keyboardShortcut("g", modifiers: [.command, .shift])
            Button("下一筆") { session.jump(1) }
                .keyboardShortcut("g")
            Button("完成") { session.finding = false }
        }
    }

    private var editorBar: some View {
        HStack {
            if session.pages.count > 1 {
                Picker("頁", selection: Binding(get: { session.page }, set: session.choosePage)) {
                    ForEach(session.pages.indices, id: \.self) { Text("\($0 + 1)").tag($0) }
                }
                .frame(width: 90)
            }
            Button("校訂選文") {
                guard session.prepareOriginal() else { return }
                session.editDraft = session.selected
                session.editing = true
            }
            Button("復原") { session.undo() }.disabled(!session.canUndo)
            Button("重做") { session.redo() }.disabled(!session.canRedo)
            Spacer()
            Button("另存校訂副本") { session.save() }.disabled(!session.dirty || session.saving)
        }
    }

    @ViewBuilder
    private var controls: some View {
        HStack {
            Text(session.audioStatus).font(.callout)
            Spacer()
            if session.audio != nil {
                Button(session.selection.length == 0 ? "聽取此區間…" : "以 Astra 覆聽…") {
                    guard session.prepareOriginal() else { return }
                    session.stop()
                    session.reviewing = true
                }
                .disabled(session.saving || session.job.resolvedOutputCompleteness == .hasGaps)
                .help("僅在確認後送出選段。含攔截缺口的稿件保留人工核對。")
            }
            Button("指定原音…") { session.chooseAudio() }
        }
        if session.audio != nil {
            HStack {
                Button("倒退 5 秒", systemImage: "gobackward.5") { session.seek(session.position - 5000) }
                Button(session.playing ? "暫停" : "播放", systemImage: session.playing ? "pause.fill" : "play.fill") {
                    session.play()
                }
                .focused($playerFocused)
                Button("前進 5 秒", systemImage: "goforward.5") { session.seek(session.position + 5000) }
                Button("停止", systemImage: "stop.fill") {
                    session.stop()
                    session.seek(Double(session.lower))
                }
                Slider(
                    value: Binding(get: { session.position }, set: { session.seek($0) }),
                    in: Double(session.lower)...Double(session.upper)
                )
                .accessibilityLabel("原音播放位置")
                Text(AudioRange.clock(Int(session.position))).monospacedDigit()
                Picker("速度", selection: $session.rate) {
                    ForEach([Float(0.75), 1, 1.25, 1.5, 2], id: \.self) {
                        Text(String(format: "%.2g×", $0)).tag($0)
                    }
                }
                .labelsHidden()
                .frame(width: 88)
            }
            .labelStyle(.iconOnly)
            HStack {
                Text(session.origin).font(.caption)
                Button("依時間定位") { session.locate() }
                rangeField("起", $session.start)
                rangeField("訖", $session.end)
                Button("重播選段") { session.play(clip: true) }.disabled(session.interval == nil)
            }
        }
    }

    private func rangeField(_ label: String, _ binding: Binding<Int>) -> some View {
        HStack(spacing: 3) {
            Button(label) {
                binding.wrappedValue = Int(session.position)
                session.origin = "手動指定"
            }
            .help("使用目前播放位置")
            TextField("毫秒", value: binding, format: .number.grouping(.never))
                .frame(width: 82)
                .accessibilityLabel(label + "點毫秒")
                .onSubmit { session.origin = "手動指定" }
            Text("ms").font(.caption)
        }
    }
}
