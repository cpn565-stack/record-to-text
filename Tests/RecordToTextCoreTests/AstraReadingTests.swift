import Foundation
import XCTest
@testable import RecordToTextCore
@testable import RecordToTextApp

private struct ReadingTestCredentials: GoogleAIStudioCredentialStoring {
    func loadAPIKey() throws -> String? { nil }
    func saveAPIKey(_ apiKey: String?) throws {}
}

struct AstraReadingFixture {
    static let text = """
    [00:00 - 05:00]
    約 00:00:01.000　片段 00:00:00.000 · S1：先看 Q3。
    約 00:00:02.500　片段 00:00:00.000 · S1：不是 15%，是 50%。
    約 00:00:04.200　片段 00:00:00.000 · S2：〔待確認〕是北區嗎？
    約 00:00:05.000　片段 00:00:00.000 · S2：還是南區？
    約 00:00:06.000　講者不明：我再問問。
    約 00:00:07.000　片段 00:00:00.000 · S1：對，對。
    約 00:00:08.000　片段 00:00:00.000 · S1：我們先把時程確認好。

    [05:00 - 05:30]
    \(TranscriptTimestampValidator.reviewNotice)
    片段 00:05:00.000 · S1：〔待確認〕第二次會議在週四。
    片段 00:05:00.000 · S1：時間再確認。
    """

    static let defaultSegments: [(bounds: AudioRange, timestampNeedsReview: Bool, turns: [AstraTurnFormatter.DraftTurn])] = [
        (
            bounds: AudioRange(0, 300_000)!,
            timestampNeedsReview: false,
            turns: [
                .init(speaker: 1, startMs: 1_000, endMs: 2_000, uncertain: false, body: "先看 Q3。"),
                .init(speaker: 1, startMs: 2_500, endMs: 4_000, uncertain: false, body: "不是 15%，是 50%。"),
                .init(speaker: 2, startMs: 4_200, endMs: 4_800, uncertain: true, body: "是北區嗎？"),
                .init(speaker: 2, startMs: 5_000, endMs: 5_800, uncertain: false, body: "還是南區？"),
                .init(speaker: nil, startMs: 6_000, endMs: 6_800, uncertain: false, body: "我再問問。"),
                .init(speaker: 1, startMs: 7_000, endMs: 7_800, uncertain: false, body: "對，對。"),
                .init(speaker: 1, startMs: 8_000, endMs: 9_000, uncertain: false, body: "我們先把時程確認好。")
            ]
        ),
        (
            bounds: AudioRange(300_000, 330_000)!,
            timestampNeedsReview: true,
            turns: [
                .init(speaker: 1, startMs: nil, endMs: nil, uncertain: true, body: "第二次會議在週四。"),
                .init(speaker: 1, startMs: nil, endMs: nil, uncertain: false, body: "時間再確認。")
            ]
        )
    ]

    let job: RecentJobSummary
    let doc: ReadingDocument
    let index: AstraTurnIndex

    init(
        _ root: URL,
        segments: [(bounds: AudioRange, timestampNeedsReview: Bool, turns: [AstraTurnFormatter.DraftTurn])] = Self.defaultSegments,
        contract: String = OpenAIMode.deep.contract,
        fileName: String = "合成會議_逐字稿.txt"
    ) throws {
        let jobID = UUID()
        var formattedSegments: [(segment: AstraSegmentTurns, bodies: [String])] = []
        var diagnostics: [CloudSegmentDiagnostic] = []
        for seg in segments {
            let formatted = try AstraTurnFormatter.formatSegment(
                bounds: seg.bounds,
                timestampNeedsReview: seg.timestampNeedsReview,
                turns: seg.turns
            )
            let segTurns = AstraSegmentTurns(
                bounds: seg.bounds,
                timestampNeedsReview: seg.timestampNeedsReview,
                turns: formatted.entries
            )
            formattedSegments.append((segTurns, seg.turns.map(\.body)))
            let review: TranscriptTimestampReview? = seg.timestampNeedsReview
                ? .init(disposition: .segmentRangeOnly, issues: [.missingIntervals])
                : .init(disposition: .unchanged, issues: [])
            diagnostics.append(
                .init(
                    startSeconds: Double(seg.bounds.start) / 1000,
                    endSeconds: Double(seg.bounds.end) / 1000,
                    outcome: .completed,
                    timestampReview: review
                )
            )
        }
        let assembled = try AstraTurnFormatter.assembleDocument(
            jobID: jobID,
            contract: contract,
            segments: formattedSegments
        )
        let file = root.appendingPathComponent(fileName)
        try AtomicFileWriter.writeText(assembled.text, to: file)
        doc = try ReadingDocument(file: file)
        index = assembled.index
        let startMS = segments.first?.bounds.start ?? 0
        let endMS = segments.last?.bounds.end ?? 0
        var summary = RecentJobSummary(
            id: jobID,
            sourcePath: root.appendingPathComponent("missing.wav").path,
            outputPath: file.path,
            stage: .completed,
            startedAt: nil,
            completedAt: nil,
            modelID: OpenAIMode.deep.rawValue,
            glossaryName: nil,
            backendType: .openAI,
            outputCompleteness: .complete,
            cloudDiagnostics: .init(
                audioDurationSeconds: Double(endMS - startMS) / 1000,
                segments: diagnostics,
                postprocessingSeconds: 0
            )
        )
        let payload: [String: Any] = [
            "source": ["bytes": 10, "sha256": String(repeating: "a", count: 64)],
            "contract": contract,
            "startMs": startMS,
            "endMs": endMS,
            "outputHash": doc.version
        ]
        summary.evidence = try JSONDecoder().decode(
            TranscriptEvidence.self,
            from: JSONSerialization.data(withJSONObject: payload)
        )
        job = summary
    }

    func writeIndex(to paths: ApplicationPaths) throws {
        try AstraTurnIndexStore(paths: paths).save(index)
    }
}

final class AstraReadingTests: XCTestCase {
    @MainActor func testC01ManualNamesStayWithinOriginalSegment() async throws {
        let root = try TestSupport.makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let f = try AstraReadingFixture(root)
        XCTAssertEqual(f.doc.text, AstraReadingFixture.text)
        let session = ReaderSession(job: f.job, document: f.doc, index: f.index)
        defer { session.close() }
        let e = try XCTUnwrap(session.edition)
        let key = try XCTUnwrap(e.turns.first?.key)
        session.selection = e.turns[1].display
        try await session.applyNames([key: "青禾"])
        XCTAssertEqual(session.selected, "不是 15%，是 50%。")
        XCTAssertEqual(session.edition?.turns[0].label, "青禾")
        XCTAssertEqual(session.edition?.turns.last?.label, "講者 1")
        session.setReading(false)
        XCTAssertEqual(session.displayText, f.doc.text)
        try await session.applyNames([:])
        XCTAssertEqual(session.displayText, e.text)
        XCTAssertFalse(session.namesPending)
    }

    private func timed(_ root: URL, _ utterances: [(Int, Int, String)]) throws -> AstraReadingFixture {
        let turns = utterances.map { start, end, body in
            AstraTurnFormatter.DraftTurn(
                speaker: 1,
                startMs: start,
                endMs: end,
                uncertain: false,
                body: body
            )
        }
        return try AstraReadingFixture(
            root,
            segments: [(bounds: AudioRange(0, 300_000)!, timestampNeedsReview: false, turns: turns)]
        )
    }

    func testRD02JoinLimitsAndUnknownTimestamps() throws {
        let root = try TestSupport.makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let x = String(repeating: "文", count: 119)
        let f = try timed(root, [
            (0, 5000, "開始"), (6200, 7000, "繼續"), (8201, 8500, "另外"),
            (8500, 9000, "一"), (9100, 9300, "二"), (9400, 9500, "三"), (9600, 9700, "四"),
            (11000, 11200, x), (11250, 11400, "五"), (11410, 11500, "六")
        ])
        let e = try XCTUnwrap(AstraReadingEdition(job: f.job, document: f.doc, index: f.index))
        XCTAssertTrue(e.text.contains("開始繼續\n\n講者 1：另外一二三\n\n講者 1：四"))
        XCTAssertTrue(e.text.contains(x + "五\n\n講者 1：六"))

        let english = try timed(root, [(0, 1000, "Hello"), (2200, 2500, "world"), (3701, 4000, "OK")])
        let englishEdition = try XCTUnwrap(AstraReadingEdition(job: english.job, document: english.doc, index: english.index))
        XCTAssertTrue(englishEdition.text.contains("Hello world\n\n講者 1：OK"))
    }

    func testRD03NeverJoinOverlapOrMisparseQuotedLabels() throws {
        let root = try TestSupport.makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let f = try timed(root, [(0, 900, "對。"), (600, 1250, "對。"), (1300, 1550, "原話：〔待確認〕[00:00 - 05:00]")])
        let e = try XCTUnwrap(AstraReadingEdition(job: f.job, document: f.doc, index: f.index))
        XCTAssertEqual(e.questions.count, 0)
        XCTAssertTrue(e.text.contains("講者 1：對。\n\n講者 1：對。原話：〔待確認〕[00:00 - 05:00]"))

        XCTAssertNil(AstraReadingEdition(job: f.job, document: f.doc, index: nil))

        let wrongJobID = AstraTurnIndex(
            jobID: UUID(),
            outputSHA256: f.index.outputSHA256,
            contract: f.index.contract,
            segments: f.index.segments
        )
        XCTAssertNil(AstraReadingEdition(job: f.job, document: f.doc, index: wrongJobID))

        let wrongSchema = AstraTurnIndex(
            schemaVersion: 2,
            jobID: f.index.jobID,
            outputSHA256: f.index.outputSHA256,
            contract: f.index.contract,
            segments: f.index.segments
        )
        XCTAssertNil(AstraReadingEdition(job: f.job, document: f.doc, index: wrongSchema))

        let wrongHash = AstraTurnIndex(
            jobID: f.index.jobID,
            outputSHA256: String(repeating: "0", count: 64),
            contract: f.index.contract,
            segments: f.index.segments
        )
        XCTAssertNil(AstraReadingEdition(job: f.job, document: f.doc, index: wrongHash))

        let outOfBoundsTurn = AstraTurnIndex.TurnEntry(
            speaker: 1,
            startMs: 0,
            endMs: 900,
            uncertain: false,
            sourceLocation: f.doc.text.utf16.count + 5,
            sourceLength: 2
        )
        let badBounds = AstraTurnIndex(
            jobID: f.index.jobID,
            outputSHA256: f.index.outputSHA256,
            contract: f.index.contract,
            segments: [.init(bounds: AudioRange(0, 300_000)!, timestampNeedsReview: false, turns: [outOfBoundsTurn])]
        )
        XCTAssertNil(AstraReadingEdition(job: f.job, document: f.doc, index: badBounds))

        var unknown = f.job
        unknown.evidence = nil
        XCTAssertNil(AstraReadingEdition(job: unknown, document: f.doc, index: f.index))
    }

    @MainActor func testRD04UnicodeAndRepeatedSearchSelectTheSameOriginal() async throws {
        let root = try TestSupport.makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let phrase = "測試👩🏽‍💻e\u{301}"
        let f = try timed(root, [(1000, 1500, phrase), (1600, 2100, phrase)])
        let reader = ReaderSession(job: f.job, document: f.doc, index: f.index)
        defer { reader.close() }
        let e = try XCTUnwrap(reader.edition)
        reader.query = phrase
        try await TestSupport.eventually { reader.hits.count == 2 }
        reader.jump(1)
        XCTAssertEqual(reader.selection, e.turns[1].display)
        XCTAssertTrue(reader.prepareOriginal())
        try await TestSupport.eventually { reader.hits.count == 2 }
        XCTAssertEqual(reader.hit, 1)
        XCTAssertEqual(reader.selection, e.turns[1].source)
        reader.edit("第二次")
        XCTAssertTrue(reader.dirty)
        reader.setReading(true)
        XCTAssertFalse(reader.isReading)
        XCTAssertTrue(reader.text.hasSuffix("第二次"))
        reader.undo()
        reader.setReading(true)
        reader.selection = NSUnionRange(e.turns[0].display, e.turns[1].display)
        XCTAssertFalse(reader.prepareOriginal())
        XCTAssertFalse(reader.isReading)
        XCTAssertEqual(reader.selection.length, 0)
        XCTAssertEqual(reader.text, f.doc.text)

        let crlf = f.doc.text.replacingOccurrences(of: "\n", with: "\r\n")
        try Data(crlf.utf8).write(to: f.doc.file)
        let d = try ReadingDocument(file: f.doc.file)
        let crlfEdition = try XCTUnwrap(AstraReadingEdition(job: f.job, document: d, index: f.index))
        XCTAssertEqual(crlfEdition.text, e.text)
        let mappedToOriginal = try XCTUnwrap(crlfEdition.translated(crlfEdition.turns[1].display, fromReading: true))
        XCTAssertEqual((d.text as NSString).substring(with: mappedToOriginal), phrase)
        let mappedBackToReading = try XCTUnwrap(crlfEdition.translated(mappedToOriginal, fromReading: false))
        XCTAssertEqual(mappedBackToReading, crlfEdition.turns[1].display)
    }

    @MainActor func testRD05ExactBoundsUnaffectedByWarningOrSliceOffset() async throws {
        let root = try TestSupport.makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let f = try AstraReadingFixture(
            root,
            segments: [
                (
                    bounds: AudioRange(2_700_000, 3_000_000)!,
                    timestampNeedsReview: false,
                    turns: [.init(speaker: 1, startMs: 2_712_500, endMs: 2_714_000, uncertain: false, body: "開始")]
                ),
                (
                    bounds: AudioRange(3_000_000, 3_030_000)!,
                    timestampNeedsReview: true,
                    turns: [.init(speaker: 1, startMs: nil, endMs: nil, uncertain: true, body: "下一段。")]
                )
            ]
        )
        let reader = ReaderSession(job: f.job, document: f.doc, index: f.index)
        defer { reader.close() }
        reader.lower = 2_700_000
        reader.upper = 3_030_000
        reader.selection = try XCTUnwrap(reader.edition?.turns.first?.display)
        reader.locate()
        XCTAssertEqual(reader.interval, AudioRange(2_712_500, 2_714_000))
        reader.jumpQuestion(1)
        reader.locate()
        XCTAssertEqual(reader.interval, AudioRange(3_000_000, 3_030_000))
        XCTAssertFalse(reader.playing)
    }

    @MainActor func testRD01ModesNavigateWithoutEditingOrReplaying() async throws {
        let root = try TestSupport.makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let f = try AstraReadingFixture(root)
        let s = ReaderSession(job: f.job, document: f.doc, index: f.index)
        defer { s.close() }
        XCTAssertTrue(s.isReading)
        XCTAssertEqual(s.edition?.turns.count, 9)
        XCTAssertEqual(s.edition?.questions.count, 2)
        XCTAssertTrue(s.displayText.contains("講者 1：先看 Q3。不是 15%，是 50%。"))
        XCTAssertTrue(s.displayText.contains("講者 2：〔待確認〕是北區嗎？\n\n講者 2：還是南區？"))
        XCTAssertTrue(s.displayText.contains(TranscriptTimestampValidator.reviewNotice))
        XCTAssertTrue(s.displayText.contains("第 2 段") || s.displayText.contains("片段 2"))
        XCTAssertTrue(s.displayText.contains("講者 1：〔待確認〕第二次會議在週四。\n\n講者 1：時間再確認。"))
        s.jumpQuestion(1)
        XCTAssertEqual(s.selected, "是北區嗎？")
        for _ in 0..<20 {
            s.setReading(!s.isReading)
            XCTAssertEqual(s.selected, "是北區嗎？")
        }
        s.jumpQuestion(-1)
        XCTAssertEqual(s.selected, "第二次會議在週四。")
        XCTAssertFalse(s.dirty)
        XCTAssertFalse(s.playing)
        XCTAssertFalse(s.canUndo)
        XCTAssertFalse(s.reviewing)
        XCTAssertEqual(s.text, f.doc.text)
        try f.doc.verify()
    }

    func testRD06ExclusiveExportAndChangedFiles() throws {
        let root = try TestSupport.makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let f = try AstraReadingFixture(root)
        let edition = try XCTUnwrap(AstraReadingEdition(job: f.job, document: f.doc, index: f.index))
        let out = edition.suggestedURL(in: root)
        XCTAssertEqual(out.lastPathComponent, "合成會議_逐字稿_閱讀版.txt")
        try edition.export(to: out)
        XCTAssertEqual(try String(contentsOf: out), edition.text)
        XCTAssertThrowsError(try edition.export(to: out))
        XCTAssertThrowsError(try edition.export(to: f.doc.file))
        let second = edition.suggestedURL(in: root)
        XCTAssertNotEqual(out, second)
        try f.doc.verify()
        try AtomicFileWriter.writeText("外部改檔", to: f.doc.file)
        XCTAssertThrowsError(try edition.export(to: second))
        XCTAssertFalse(FileManager.default.fileExists(atPath: second.path))
        XCTAssertNil(AstraReadingEdition(job: f.job, document: try ReadingDocument(file: f.doc.file), index: f.index))
    }

    @MainActor func testLegacyWithoutTurnIndexFallsBackToOriginalView() async throws {
        let root = try TestSupport.makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let f = try AstraReadingFixture(root)
        let supportPaths = ApplicationPaths(root: root.appendingPathComponent("Support"))
        let model = AppViewModel(
            paths: supportPaths,
            systemTempRoot: root.appendingPathComponent("temp"),
            credentialStore: ReadingTestCredentials()
        )
        await model.waitForCredentialLoading()
        model.read(f.job)
        try await TestSupport.eventually { model.reader != nil }
        let session = try XCTUnwrap(model.reader)
        XCTAssertNil(session.edition)
        XCTAssertFalse(session.isReading)
        XCTAssertEqual(session.displayText, f.doc.text)
        XCTAssertFalse(session.externalChange)
        XCTAssertTrue(session.message.contains("原文檢視"))
        model.leaveReader()
        await model.stopAllForTermination()
    }

    @MainActor func testExternalOneByteModificationFallsBackToOriginalView() async throws {
        let root = try TestSupport.makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let f = try AstraReadingFixture(root)
        let supportPaths = ApplicationPaths(root: root.appendingPathComponent("Support"))
        try f.writeIndex(to: supportPaths)
        var bytes = try Data(contentsOf: f.doc.file)
        bytes.append(UInt8(ascii: " "))
        try bytes.write(to: f.doc.file, options: .atomic)

        let model = AppViewModel(
            paths: supportPaths,
            systemTempRoot: root.appendingPathComponent("temp"),
            credentialStore: ReadingTestCredentials()
        )
        await model.waitForCredentialLoading()
        model.read(f.job)
        try await TestSupport.eventually { model.reader != nil }
        let session = try XCTUnwrap(model.reader)
        XCTAssertNil(session.edition)
        XCTAssertFalse(session.isReading)
        XCTAssertTrue(session.externalChange)
        XCTAssertEqual(session.displayText, String(decoding: bytes, as: UTF8.self))
        model.leaveReader()
        await model.stopAllForTermination()
    }

    @MainActor func testHistoryRemovalAndCleanupDeleteTurnIndexWhilePreservingOutputTXT() async throws {
        let root = try TestSupport.makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let supportPaths = ApplicationPaths(root: root.appendingPathComponent("Support"))
        try supportPaths.createDirectories()
        let f1 = try AstraReadingFixture(root, fileName: "稿件一.txt")
        let f2 = try AstraReadingFixture(root, fileName: "稿件二.txt")
        let f3 = try AstraReadingFixture(root, fileName: "稿件三.txt")
        try f1.writeIndex(to: supportPaths)
        try f2.writeIndex(to: supportPaths)
        try f3.writeIndex(to: supportPaths)

        let store = AstraTurnIndexStore(paths: supportPaths)
        let fm = FileManager.default
        XCTAssertTrue(fm.fileExists(atPath: store.fileURL(for: f1.job.id).path))
        XCTAssertTrue(fm.fileExists(atPath: store.fileURL(for: f2.job.id).path))
        XCTAssertTrue(fm.fileExists(atPath: store.fileURL(for: f3.job.id).path))

        let model = AppViewModel(
            paths: supportPaths,
            systemTempRoot: root.appendingPathComponent("temp"),
            credentialStore: ReadingTestCredentials()
        )
        await model.waitForCredentialLoading()
        model.installSnapshotFixture(jobs: [], activeJobID: nil, recentJobs: [f1.job, f2.job])

        model.removeFinishedJob(f1.job.id)
        XCTAssertFalse(fm.fileExists(atPath: store.fileURL(for: f1.job.id).path))
        XCTAssertTrue(fm.fileExists(atPath: f1.doc.file.path))
        XCTAssertTrue(fm.fileExists(atPath: store.fileURL(for: f2.job.id).path))

        model.removeAllFinishedJobs()
        XCTAssertFalse(fm.fileExists(atPath: store.fileURL(for: f2.job.id).path))
        XCTAssertTrue(fm.fileExists(atPath: f2.doc.file.path))

        let activeSnapshot = JobSnapshot(
            modelID: OpenAIMode.deep.rawValue,
            glossaryID: nil,
            glossaryName: nil,
            terms: [],
            prompt: "",
            outputLocationMode: .fixedDirectory,
            outputDirectory: root.path,
            keepRawTranscript: false,
            backendType: .openAI
        )
        let activeJob = TranscriptionJob(
            id: f3.job.id,
            sourcePath: root.appendingPathComponent("active.wav").path,
            snapshot: activeSnapshot,
            stage: .transcribing
        )
        let prunedFixture = try AstraReadingFixture(root, fileName: "稿件四.txt")
        try prunedFixture.writeIndex(to: supportPaths)
        let persistenceSnapshot = PersistenceSnapshot(
            revision: 1,
            jobs: [activeJob],
            recentJobs: [prunedFixture.job],
            recentHistoryLimit: 0
        )
        store.prune(after: persistenceSnapshot)
        XCTAssertFalse(fm.fileExists(atPath: store.fileURL(for: prunedFixture.job.id).path))
        XCTAssertTrue(fm.fileExists(atPath: prunedFixture.doc.file.path))
        XCTAssertTrue(fm.fileExists(atPath: store.fileURL(for: f3.job.id).path))

        await model.stopAllForTermination()
    }
}
