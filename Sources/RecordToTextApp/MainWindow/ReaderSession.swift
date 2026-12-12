import AppKit
import AVFoundation
import RecordToTextCore
import SwiftUI
import UniformTypeIdentifiers

@MainActor final class ReaderSession: ObservableObject, Identifiable {
    let id = UUID()
    let job: RecentJobSummary
    let doc: ReadingDocument
    let externalChange: Bool
    @Published private(set) var text: String
    private(set) var pages: [NSRange]
    @Published var query = "" { didSet { search() } }
    @Published var finding = false
    @Published var hits = [NSRange]()
    @Published var hit = 0
    @Published var selection = NSRange(location: 0, length: 0)
    @Published var page = 0
    @Published var message = ""
    @Published var audioStatus = "核對原始錄音中…"
    @Published var audio: URL?
    @Published var recording: RecordingID?
    @Published var position = 0.0
    @Published var start = 0
    @Published var end = 0
    @Published var lower = 0
    @Published var upper = 0
    @Published var rate: Float = 1 { didSet { player?.rate = rate } }
    @Published var playing = false
    @Published var origin = "手動指定"
    @Published var saving = false { didSet { activityChanged() } }
    @Published var revision = UUID()
    @Published var editDraft = ""
    @Published var editing = false { didSet { activityChanged() } }
    @Published var reviewing = false { didSet { activityChanged() } }
    private var saved: String
    private var undoStack = [String]()
    private var redoStack = [String]()
    private var player: AVAudioPlayer?
    var reviewTask: Task<Void,Never>?
    private var timer: Task<Void, Never>?
    private var audioTask: Task<Void, Never>?
    private var searchTask: Task<Void, Never>?
    var activityChanged: () -> Void = {}
    var dirty: Bool { !text.utf8.elementsEqual(saved.utf8) }
    var blocksSleep: Bool { editing || saving || reviewing || dirty }
    var canUndo: Bool { !undoStack.isEmpty }
    var canRedo: Bool { !redoStack.isEmpty }
    var interval: AudioRange? {
        guard start >= lower, end <= upper else { return nil }
        return AudioRange(start, end)
    }
    var selected: String {
        guard NSMaxRange(selection) <= text.utf16.count else { return "" }
        return (text as NSString).substring(with: selection)
    }
    var displayRange: NSRange {
        guard pages.indices.contains(page) else { return NSRange(location: 0, length: 0) }
        return NSUnionRange(pages[page], selection)
    }

    init(job: RecentJobSummary, document: ReadingDocument) {
        self.job = job
        doc = document
        text = document.text
        pages = document.pages
        saved = document.text
        externalChange = job.evidence.map { $0.outputHash != document.version } ?? false
        if externalChange { message = "檔案曾變更，請手動選擇原音範圍。" }
        if job.evidence != nil { loadAudio(URL(fileURLWithPath: job.sourcePath)) }
        else { audioStatus = "舊版紀錄，需手動指定原音" }
    }
    func loadAudio(_ url: URL) {
        stop()
        audioTask?.cancel()
        audio = nil
        player = nil
        recording = nil
        audioStatus = "核對原始錄音中…"
        let known = job.evidence
        audioTask = Task { [weak self] in
            do {
                let work = Task.detached { try RecordingID(checking: url) }
                let identity = try await withTaskCancellationHandler { try await work.value } onCancel: { work.cancel() }
                try Task.checkCancellation()
                guard let self else { return }
                guard known == nil || known?.source == identity else { throw RecordingID.changed }
                let p = try AVAudioPlayer(contentsOf: url)
                p.enableRate = true
                p.rate = rate
                player = p
                lower = known?.startMs ?? 0
                upper = min(known?.endMs ?? Int.max, Int((p.duration * 1000).rounded()))
                guard upper > lower else { throw ReaderError.invalid }
                recording = identity
                audio = url
                audioStatus = known == nil ? "手動指定，無法比對舊檔內容" : "已核對原音"
                setRange(AudioRange(lower, upper), label: known == nil ? "手動指定" : "原音範圍")
                if !externalChange, let warning = job.cloudDiagnostics?.segments.first(where: { $0.timestampReview?.needsReview == true }) {
                    setRange(AudioRange(Int(warning.startSeconds * 1000), Int(warning.endSeconds * 1000)), label: "實際切段 · 時間待核對")
                }
            } catch {
                if !Task.isCancelled { self?.audioStatus = "原始錄音無法使用 · " + (error is CloudResumeCheckpointError ? "來源已變更" : "請檢查檔案或權限") }
            }
        }
    }
    func chooseAudio() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.audio, .movie]
        guard panel.runModal() == .OK, let url = panel.url else { return }
        if job.evidence == nil {
            let alert = NSAlert()
            alert.messageText = "手動指定，無法比對舊檔內容"
            alert.informativeText = "僅供這次閱讀比對，不能用於斷點續跑。"
            alert.addButton(withTitle: "使用這份錄音")
            alert.addButton(withTitle: "取消")
            guard alert.runModal() == .alertFirstButtonReturn else { return }
        }
        loadAudio(url)
    }
    func setRange(_ range: AudioRange?, label: String) {
        guard let range, range.start >= lower, range.end <= upper else { return }
        stop()
        start = range.start
        end = range.end
        origin = label
        seek(Double(start))
    }
    func locate() {
        guard !externalChange, text.utf8.elementsEqual(doc.text.utf8), job.cloudDiagnostics?.timestampNotice == nil,
              let anchor = doc.anchors.last(where: { $0.offset <= selection.location }) else {
            origin = "請手動選擇範圍"; return
        }
        if job.backendType == .openAI, job.modelID == OpenAIMode.deep.rawValue,
           let estimate = doc.estimatedTurnStart(at: selection.location),
           estimate >= max(lower, anchor.range.start), estimate < min(upper, anchor.range.end) {
            setRange(AudioRange(estimate, min(upper, anchor.range.end)), label: "約從發言起點到段末")
            return
        }
        let actual = job.cloudDiagnostics?.segments.first {
            abs($0.startSeconds * 1000 - Double(anchor.range.start)) <= 500 &&
            abs($0.endSeconds * 1000 - Double(anchor.range.end)) <= 500
        }
        if let actual {
            setRange(AudioRange(Int((actual.startSeconds * 1000).rounded()), Int((actual.endSeconds * 1000).rounded())), label: "實際切段")
        } else if anchor.range.start >= lower && anchor.range.end <= upper {
            setRange(anchor.range, label: "稿件標題 · 約")
        } else {
            origin = "請手動選擇範圍"
        }
    }
    func seek(_ ms: Double) {
        position = min(Double(upper), max(Double(lower), ms))
        player?.currentTime = position / 1000
    }
    func stop() { timer?.cancel(); player?.pause(); playing = false }
    func close() {
        stop()
        reviewTask?.cancel()
        reviewTask = nil
        reviewing = false
        searchTask?.cancel()
        audioTask?.cancel()
        player = nil
    }
    func play(clip: Bool = false) {
        if playing && !clip { stop(); return }
        guard let player, !clip || interval != nil else { return }
        stop()
        if clip { seek(Double(start)) }
        if position >= Double(upper) { seek(Double(lower)) }
        let until = Double(clip ? end : upper)
        playing = player.play()
        timer = Task { [weak self] in
            while !Task.isCancelled {
                do { try await Task.sleep(for: .milliseconds(25)) } catch { return }
                guard let self else { return }
                position = player.currentTime * 1000
                if !player.isPlaying || position >= until {
                    stop()
                    seek(until)
                    return
                }
            }
        }
    }
    func search() {
        searchTask?.cancel()
        hits = []
        hit = 0
        let q = query, content = text, initialSelection = selection
        guard !q.isEmpty else { return }
        searchTask = Task { [weak self] in
            let worker = Task.detached { try ReadingDocument.hits(q, in: content) }
            let found = try? await withTaskCancellationHandler { try await worker.value } onCancel: { worker.cancel() }
            guard !Task.isCancelled, let self else { return }
            hits = found ?? []
            if !editing && !reviewing && selection == initialSelection { jump(0) }
        }
    }
    func jump(_ step: Int) {
        guard !hits.isEmpty else { return }
        hit = (hit + step + hits.count) % hits.count
        selection = hits[hit]
        page = pages.lastIndex(where: { $0.location <= selection.location }) ?? 0
    }
    func choosePage(_ number: Int) {
        guard pages.indices.contains(number) else { return }
        selection = NSRange(location: pages[number].location, length: 0)
        page = number
    }
    func edit(_ replacement: String) {
        guard let range = Range(selection, in: text) else { return }
        change(text.replacingCharacters(in: range, with: replacement))
    }
    func change(_ value: String, remember: Bool = true) {
        if remember { undoStack.append(text); redoStack.removeAll() }
        let offset = min(selection.location, value.utf16.count)
        pages = ReadingDocument.pageRanges(in: value)
        text = value
        revision = UUID()
        page = pages.lastIndex(where: { $0.location <= offset }) ?? 0
        let insertion = offset < value.utf16.count
            ? (value as NSString).rangeOfComposedCharacterSequence(at: offset).location : offset
        selection = .init(location: insertion, length: 0)
        activityChanged()
        search()
    }
    func undo() { if let old = undoStack.popLast() { redoStack.append(text); change(old, remember: false) } }
    func redo() { if let next = redoStack.popLast() { undoStack.append(text); change(next, remember: false) } }
    func save(then: (() -> Void)? = nil) {
        guard !saving else { return }
        saving = true
        let copy = text, document = doc
        Task {
            do {
                let url = try await Task.detached { try document.saving(copy) }.value
                saved = copy
                message = "已另存至 " + url.path
                saving = false
                if !dirty { then?() }
            } catch {
                message = error.localizedDescription
                saving = false
            }
        }
    }
}
