import AppKit
import AVFoundation
import RecordToTextCore
import SwiftUI
import UniformTypeIdentifiers

@MainActor
final class ReaderSession: ObservableObject, Identifiable {
    static let maxUndoDepth = 30

    let id = UUID()
    let job: RecentJobSummary
    let doc: ReadingDocument
    @Published private(set) var edition: AstraReadingEdition?
    @Published var showingSpeakers = false {
        didSet { activityChanged() }
    }
    @Published private(set) var speakerNames = [AstraSpeakerKey: String]()
    @Published private var exportedNames = [AstraSpeakerKey: String]()
    var savedNames: [AstraSpeakerKey: String] { exportedNames }
    var namesPending: Bool { speakerNames != exportedNames }
    @Published private(set) var isReading: Bool
    @Published var showingExport = false {
        didSet {
            if !showingExport { exportError = nil }
            activityChanged()
        }
    }
    @Published private(set) var exportError: String?
    var displayText: String { isReading ? edition?.text ?? text : text }
    var original: Bool { text.utf8.elementsEqual(doc.text.utf8) }
    var hasEdition: Bool { edition != nil && original && !externalChange }
    var canNavigateEdition: Bool {
        hasEdition && !saving && !editing && !reviewing && !showingSpeakers && !showingExport
    }
    var canMarkSpeakers: Bool {
        canNavigateEdition && !dirty && edition?.turns.contains(where: { $0.speaker != nil }) == true
    }
    var topOffset: Int?
    let externalChange: Bool
    @Published private(set) var text: String
    private(set) var pages: [NSRange]
    @Published var query = "" {
        didSet { search() }
    }
    @Published var finding = false
    @Published var hits = [NSRange]()
    @Published var hit = 0
    @Published var selection = NSRange(location: 0, length: 0)
    @Published var page = 0
    @Published var message = ""
    @Published var audioStatus = "核對原始錄音中…"
    @Published var audio: URL?
    @Published var recording: RecordingID?
    private(set) var verifiedAudioSignature: String?
    @Published var position = 0.0
    @Published var start = 0
    @Published var end = 0
    @Published var lower = 0
    @Published var upper = 0
    @Published var rate: Float = 1 {
        didSet { player?.rate = rate }
    }
    @Published var playing = false
    @Published var origin = "手動指定"
    @Published var saving = false {
        didSet { activityChanged() }
    }
    @Published var revision = UUID()
    @Published var editDraft = ""
    @Published var editing = false {
        didSet { activityChanged() }
    }
    @Published var reviewing = false {
        didSet { activityChanged() }
    }
    private var saved: String
    private var undoStack = [String]()
    private var redoStack = [String]()
    private var player: AVAudioPlayer?
    var reviewTask: Task<Void, Never>?
    private var timer: Task<Void, Never>?
    private var audioTask: Task<Void, Never>?
    private var searchTask: Task<Void, Never>?
    var activityChanged: () -> Void = {}
    var dirty: Bool { !text.utf8.elementsEqual(saved.utf8) }
    var blocksSleep: Bool {
        editing || saving || reviewing || dirty || showingExport || showingSpeakers || namesPending
    }
    var canUndo: Bool { !undoStack.isEmpty && !namesPending }
    var canRedo: Bool { !redoStack.isEmpty && !namesPending }
    var interval: AudioRange? {
        guard start >= lower, end <= upper else { return nil }
        return AudioRange(start, end)
    }
    var selected: String {
        guard selection.location != NSNotFound,
              NSMaxRange(selection) <= displayText.utf16.count else {
            return ""
        }
        return (displayText as NSString).substring(with: selection)
    }
    var displayRange: NSRange {
        guard pages.indices.contains(page) else {
            return NSRange(location: 0, length: 0)
        }
        return NSUnionRange(pages[page], selection)
    }

    convenience init(job: RecentJobSummary, document: ReadingDocument) {
        self.init(job: job, document: document, edition: AstraReadingEdition(job: job, document: document))
    }

    init(job: RecentJobSummary, document: ReadingDocument, edition: AstraReadingEdition?) {
        self.job = job
        self.doc = document
        self.edition = edition
        self.isReading = edition != nil
        self.text = document.text
        self.pages = edition?.pages ?? document.pages
        self.saved = document.text
        self.externalChange = job.evidence.map { !document.matches($0) } ?? false
        if externalChange {
            message = "檔案曾變更，請手動選擇原音範圍。"
        } else if job.backendType == .openAI, job.modelID == OpenAIMode.deep.rawValue, edition == nil {
            message = "無法核對原稿格式或分段，已保留原文檢視。"
        }
        if job.evidence != nil {
            loadAudio(URL(fileURLWithPath: job.sourcePath))
        } else {
            audioStatus = "舊版紀錄，需手動指定原音"
        }
    }

    func setReading(_ enabled: Bool) {
        guard enabled != isReading, let edition, canNavigateEdition else { return }
        let anchor = selection.length == 0 ? topOffset ?? selection.location : selection.location
        let old = NSRange(location: anchor, length: selection.length)
        let mapped = edition.translated(old, fromReading: isReading)
        let nearest = edition.turn(at: anchor, reading: isReading)?.span(reading: enabled).location ?? 0
        isReading = enabled
        topOffset = nil
        pages = enabled ? edition.pages : doc.pages
        revision = UUID()
        select(mapped ?? NSRange(location: nearest, length: 0))
        if old.length > 0 && mapped == nil {
            message = "選文跨越不同話輪或標籤，請在原句重新選取。"
        }
        search(keepPosition: true)
    }

    func prepareOriginal() -> Bool {
        if namesPending {
            message = "請先另存閱讀版，或在「講者」還原這次標記，再校訂原文。"
            return false
        }
        guard !isReading || hasEdition, !saving, !editing, !reviewing else { return false }
        if job.backendType == .openAI, job.modelID == OpenAIMode.deep.rawValue {
            do {
                try doc.verify()
            } catch {
                message = "原稿已變更或無法讀取，請重新載入。"
                return false
            }
        }
        guard isReading else { return true }
        let allowed = selection.length == 0 || edition?.translated(selection, fromReading: true) != nil
        topOffset = nil
        setReading(false)
        return allowed && !isReading
    }

    private func select(_ range: NSRange) {
        selection = range
        page = pages.lastIndex(where: { $0.location <= range.location }) ?? 0
    }

    func jumpQuestion(_ step: Int) {
        guard let edition, canNavigateEdition, !edition.questions.isEmpty else { return }
        let choices = edition.questions.map { $0.span(reading: isReading) }
        let target: NSRange
        if step < 0 {
            target = choices.last { $0.location < selection.location } ?? choices[choices.count - 1]
        } else {
            target = choices.first { $0.location > selection.location } ?? choices[0]
        }
        select(target)
        if audio != nil { locate() }
    }

    func focusQuestion(at offset: Int) {
        guard let edition, hasEdition,
              let turn = edition.turn(at: offset, reading: isReading),
              turn.uncertain else {
            return
        }
        select(turn.span(reading: isReading))
        if audio != nil { locate() }
    }

    func focusSpeaker(_ turn: AstraReadingEdition.Turn, playAudio: Bool) {
        guard hasEdition, !saving else { return }
        select(turn.span(reading: isReading))
        guard audio != nil,
              (try? doc.verify()) != nil,
              turn.bounds.start >= lower,
              turn.bounds.end <= upper else {
            return
        }
        locate()
        if playAudio { play(clip: true) }
    }

    func applyNames(_ names: [AstraSpeakerKey: String]) async throws {
        guard hasEdition,
              let old = edition,
              !saving,
              !editing,
              !dirty,
              !reviewing,
              Set(names.keys).isSubset(of: Set(old.turns.compactMap(\.key))) else {
            throw ReaderError.invalid
        }
        let job = self.job
        let doc = self.doc
        saving = true
        defer { saving = false }
        let projection = try await Task.detached {
            try doc.verify()
            guard let result = AstraReadingEdition(job: job, document: doc, confirmed: names) else {
                throw ReaderError.invalid
            }
            return result
        }.value
        let anchor = selection.length == 0 ? topOffset ?? selection.location : selection.location
        let originalRange = isReading
            ? old.translated(.init(location: anchor, length: selection.length), fromReading: true)
            : NSRange(location: anchor, length: selection.length)
        let fallback = old.turn(at: anchor, reading: isReading)?.source.location ?? 0
        let source = originalRange ?? NSRange(location: fallback, length: 0)
        speakerNames = names
        edition = projection
        isReading = true
        pages = projection.pages
        topOffset = nil
        revision = UUID()
        let nextRange = projection.translated(source, fromReading: false)
            ?? NSRange(location: projection.turn(at: fallback, reading: false)?.display.location ?? 0, length: 0)
        select(nextRange)
        search(keepPosition: true)
        message = namesPending ? "講者標記只用於這次閱讀，請另存閱讀版保留。" : ""
    }

    func clearExportError() {
        if exportError != nil { exportError = nil }
    }

    func exportReading(to destination: URL) {
        guard let edition, hasEdition, !saving, !editing, !reviewing else { return }
        clearExportError()
        saving = true
        Task {
            defer { saving = false }
            do {
                try await Task.detached { try edition.export(to: destination) }.value
                exportedNames = speakerNames
                message = "已另存閱讀版至 " + destination.path
                showingExport = false
            } catch {
                let reason = Self.exportFailure(error)
                if showingExport {
                    exportError = reason
                } else {
                    message = reason
                }
            }
        }
    }

    static func exportFailure(_ error: Error) -> String {
        switch error {
        case ReaderError.changed:
            return "原稿已變更，請取消另存並重新載入原稿。"
        case AtomicFileWriterError.destinationExists:
            return "檔名已被使用，請更換檔名。"
        case AtomicFileWriterError.posix(_, ENOSPC), AtomicFileWriterError.posix(_, EDQUOT),
             CocoaError.fileWriteOutOfSpace, POSIXError.ENOSPC, POSIXError.EDQUOT:
            return "儲存空間不足，請清出空間或選擇其他磁碟。"
        case AtomicFileWriterError.posix(_, EACCES), AtomicFileWriterError.posix(_, EPERM),
             AtomicFileWriterError.posix(_, EROFS), CocoaError.fileWriteNoPermission,
             CocoaError.fileWriteVolumeReadOnly:
            return "無法寫入這個資料夾，請檢查權限或選擇其他位置。"
        case AtomicFileWriterError.posix(_, ENOENT), AtomicFileWriterError.posix(_, ENOTDIR):
            return "找不到指定的資料夾，請重新選擇儲存位置。"
        default:
            return "未能另存閱讀版。\(error.localizedDescription)"
        }
    }

    func loadAudio(_ url: URL) {
        stop()
        audioTask?.cancel()
        audio = nil
        player = nil
        recording = nil
        verifiedAudioSignature = nil
        audioStatus = "核對原始錄音中…"
        let known = job.evidence
        audioTask = Task { [weak self] in
            do {
                let work = Task.detached { try RecordingID.verify(checking: url) }
                let verified = try await withTaskCancellationHandler {
                    try await work.value
                } onCancel: {
                    work.cancel()
                }
                try Task.checkCancellation()
                guard let self else { return }
                guard known == nil || known?.source == verified.identity else {
                    throw RecordingID.changed
                }
                let audioPlayer = try AVAudioPlayer(contentsOf: url)
                audioPlayer.enableRate = true
                audioPlayer.rate = rate
                player = audioPlayer
                lower = known?.startMs ?? 0
                upper = min(known?.endMs ?? Int.max, Int((audioPlayer.duration * 1000).rounded()))
                guard upper > lower else { throw ReaderError.invalid }
                recording = verified.identity
                verifiedAudioSignature = verified.attributeSignature
                audio = url
                audioStatus = known == nil ? "手動指定，無法比對舊檔內容" : "已核對原音"
                setRange(AudioRange(lower, upper), label: known == nil ? "手動指定" : "原音範圍")
                if !externalChange, let (stop, end) = job.cloudDiagnostics?.segments.lazy
                    .compactMap({ s in s.timestampReview?.possibleOmissionStart.map { ($0, s.endSeconds) } }).first {
                    setRange(AudioRange(Int(stop * 1000), Int(end * 1000)), label: "可能漏稿 · 請核對")
                } else if !externalChange, let warning = job.cloudDiagnostics?.segments.first(where: { $0.timestampReview?.needsReview == true }) {
                    setRange(AudioRange(Int(warning.startSeconds * 1000), Int(warning.endSeconds * 1000)), label: "實際切段 · 時間待核對")
                }
            } catch {
                if !Task.isCancelled {
                    let detail = error is CloudResumeCheckpointError ? "來源已變更" : "請檢查檔案或權限"
                    self?.audioStatus = "原始錄音無法使用 · " + detail
                }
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
        if let edition, hasEdition,
           let turn = edition.turn(at: selection.location, reading: isReading) {
            guard (try? doc.verify()) != nil,
                  turn.bounds.start >= lower,
                  turn.bounds.end <= upper else {
                origin = "請手動選擇範圍"
                return
            }
            if let start = turn.start {
                setRange(
                    AudioRange(start, turn.end ?? turn.bounds.end),
                    label: turn.end == nil ? "約從發言起點到段末" : "約略發言區間"
                )
            } else {
                setRange(turn.bounds, label: "實際切段 · 時間待核對")
            }
            return
        }
        guard !externalChange,
              text.utf8.elementsEqual(doc.text.utf8),
              job.cloudDiagnostics?.timestampNotice == nil,
              let anchor = doc.anchors.last(where: { $0.offset <= selection.location }) else {
            origin = "請手動選擇範圍"
            return
        }
        if job.backendType == .openAI,
           job.modelID == OpenAIMode.deep.rawValue,
           let estimate = doc.estimatedTurnStart(at: selection.location),
           estimate >= max(lower, anchor.range.start),
           estimate < min(upper, anchor.range.end) {
            setRange(AudioRange(estimate, min(upper, anchor.range.end)), label: "約從發言起點到段末")
            return
        }
        let actual = job.cloudDiagnostics?.segments.first {
            abs($0.startSeconds * 1000 - Double(anchor.range.start)) <= 500 &&
                abs($0.endSeconds * 1000 - Double(anchor.range.end)) <= 500
        }
        if let actual {
            setRange(
                AudioRange(Int((actual.startSeconds * 1000).rounded()), Int((actual.endSeconds * 1000).rounded())),
                label: "實際切段"
            )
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

    func stop() {
        timer?.cancel()
        player?.pause()
        playing = false
    }

    func close() {
        stop()
        reviewTask?.cancel()
        reviewTask = nil
        reviewing = false
        searchTask?.cancel()
        audioTask?.cancel()
        player = nil
        undoStack.removeAll()
        redoStack.removeAll()
        editDraft = ""
        hits = []
        verifiedAudioSignature = nil
    }

    func play(clip: Bool = false) {
        if playing && !clip {
            stop()
            return
        }
        guard let player, !clip || interval != nil else { return }
        stop()
        if clip { seek(Double(start)) }
        if position >= Double(upper) { seek(Double(lower)) }
        let until = Double(clip ? end : upper)
        playing = player.play()
        timer = Task { [weak self] in
            while !Task.isCancelled {
                do {
                    try await Task.sleep(for: .milliseconds(25))
                } catch {
                    return
                }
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

    func search(keepPosition: Bool = false) {
        searchTask?.cancel()
        hits = []
        hit = 0
        let queryText = query
        let content = displayText
        let initialSelection = selection
        guard !queryText.isEmpty else { return }
        searchTask = Task { [weak self] in
            let worker = Task.detached { try ReadingDocument.hits(queryText, in: content) }
            let found = try? await withTaskCancellationHandler {
                try await worker.value
            } onCancel: {
                worker.cancel()
            }
            guard !Task.isCancelled, let self else { return }
            hits = found ?? []
            if keepPosition {
                hit = hits.lastIndex { $0.location <= self.selection.location } ?? 0
            } else if !editing && !reviewing && selection == initialSelection {
                jump(0)
            }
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
        if isReading && !prepareOriginal() { return }
        guard let range = Range(selection, in: text) else { return }
        change(text.replacingCharacters(in: range, with: replacement))
    }

    func change(_ value: String, remember: Bool = true) {
        // The supplied value is a full canonical draft, including when a review
        // sheet still holds the mode switch locked. Never discard that draft.
        let canonicalOffset = isReading
            ? edition?.translated(selection, fromReading: true)?.location ?? 0
            : selection.location
        isReading = false
        topOffset = nil
        if remember {
            pushUndo(text)
            redoStack.removeAll()
        }
        let offset = min(canonicalOffset, value.utf16.count)
        pages = ReadingDocument.pageRanges(in: value)
        text = value
        revision = UUID()
        page = pages.lastIndex(where: { $0.location <= offset }) ?? 0
        let insertion = offset < value.utf16.count
            ? (value as NSString).rangeOfComposedCharacterSequence(at: offset).location
            : offset
        selection = .init(location: insertion, length: 0)
        activityChanged()
        search()
    }

    private func pushUndo(_ snapshot: String) {
        undoStack.append(snapshot)
        if undoStack.count > Self.maxUndoDepth {
            undoStack.removeFirst(undoStack.count - Self.maxUndoDepth)
        }
    }

    func undo() {
        guard canUndo, let old = undoStack.popLast() else { return }
        redoStack.append(text)
        change(old, remember: false)
    }

    func redo() {
        guard canRedo, let next = redoStack.popLast() else { return }
        pushUndo(text)
        change(next, remember: false)
    }

    func save(then: (() -> Void)? = nil) {
        guard !saving, !isReading else { return }
        saving = true
        let copy = text
        let document = doc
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
