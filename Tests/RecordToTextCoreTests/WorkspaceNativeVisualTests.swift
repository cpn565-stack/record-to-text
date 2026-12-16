import AppKit
import SwiftUI
import XCTest
@testable import RecordToTextApp
@testable import RecordToTextCore

private struct VisualFixtureCredentialStore: GoogleAIStudioCredentialStoring {
    func loadAPIKey() throws -> String? { nil }
    func saveAPIKey(_ apiKey: String?) throws {}
}

/// Real AppKit/SwiftUI rendering with isolated synthetic files. The exported
/// pixels are review evidence, not a substitute for keyboard/VoiceOver testing.
@MainActor
final class WorkspaceNativeVisualTests: XCTestCase {
    func testAstraJobOptionsAndSpeakerAttribution() async throws {
        let root = try TestSupport.makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let f = try await OpenAIFixture(root:root,seconds:35,mode:.deep)
        let model = AppViewModel(paths:f.paths,systemTempRoot:root.appendingPathComponent("temp"),
                                 credentialStore:VisualFixtureCredentialStore())
        await model.waitForCredentialLoading()
        let body = #"{"result":"speech","turns":[{"speaker":"S4","start_ms":100,"end_ms":2300,"text":"大家好，我是 Aster。","uncertain":false},{"speaker":"S2","start_ms":2400,"end_ms":3400,"text":"謝謝，今天開始吧。","uncertain":false}],"speaker_links":[{"speaker":"S4","person_id":"P1","turn_index":0,"quote":"我是 Aster"}]}"#
        let mock = FixtureOpenAI([try responseFixture(body)])
        model.openAITransport = mock
        await model.updateOpenAIKey("fixture",action:.session)
        model.setSetting(\.showNotificationWhenCompleted,to:false)
        model.setSetting(\.revealInFinderWhenCompleted,to:false)
        model.setSetting(\.openTextWhenCompleted,to:false)
        model.setSetting(\.outputLocationMode,to:.fixedDirectory)
        model.setSetting(\.defaultOutputDirectory,to:root.path)
        model.setSetting(\.openAI.enableDeep,to:true)
        model.selectQuickTranscriptionChoice(.openAIDeep)
        model.addFiles([f.job.sourceURL])
        model.startQueuedJobs()
        try await TestSupport.eventually { model.batchPreview.count == 1 }
        let row = try XCTUnwrap(model.batchPreview.first)
        let terms = ["Aster","青禾 星橋 OKR 北辰","One Team One Goal","KPI"]
        let profile = AstraProfile(promptVersion:2,effort:"medium",segmentSeconds:600)
        try await model.reviseAstra(row,profile:profile,terms:terms,references:.init(carryTerms:true,people:[0]))
        let fresh = try XCTUnwrap(model.batchPreview.first)
        XCTAssertEqual(fresh.scope.terms,terms)
        XCTAssertEqual(fresh.scope.snapshot.openAI.profile,profile)
        XCTAssertEqual(model.settings.openAI.profile,AstraProfile())
        XCTAssertNil(model.settings.openAI.references)
        do {
            try await model.reviseAstra(row,profile:.init(),terms:[],references:nil)
            XCTFail("Stale preview must not be able to overwrite this selection")
        } catch OpenAIError.authorization {}
        let directory = ProcessInfo.processInfo.environment["RECORD_TO_TEXT_UI_SNAPSHOT_DIR"].map { URL(fileURLWithPath:$0) }
        if let directory {
            try FileManager.default.createDirectory(at:directory,withIntermediateDirectories:true)
            try await render(model,size:.init(width:590,height:625),appearance:.aqua,name:"astra-job",
                exportDirectory:directory,content:AnyView(AstraJobOptions(model:model,row:fresh)))
            try await render(model,size:.init(width:614,height:560),appearance:.darkAqua,name:"astra-batch-v2",
                exportDirectory:directory,content:AnyView(AudioBatchSheet(model:model)))
        }
        model.previewAstraTrial(row.id)
        XCTAssertEqual(model.astraTrial?.scope,fresh.scope)
        model.returnToBatchPreview()
        let before = await mock.requests
        XCTAssertTrue(before.isEmpty)
        model.addFiles([f.job.sourceURL],allowingDuplicates:true)
        model.confirmAudioBatch()
        try await TestSupport.eventually { !model.manualDrainRequested && model.activeJobID == nil }
        let wire = await mock.requests
        XCTAssertEqual(wire.count,1)
        let data = try XCTUnwrap(wire.first?.httpBody)
        let o = try XCTUnwrap(JSONSerialization.jsonObject(with:data) as? [String:Any])
        XCTAssertEqual((o["reasoning"] as? [String:String])?["effort"],"medium")
        let message = try XCTUnwrap((o["input"] as? [[String:Any]])?.first)
        let text = try XCTUnwrap((message["content"] as? [[String:String]])?.last?["text"])
        let fields = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String:Any])
        XCTAssertEqual(fields["keywords"] as? [String],terms)
        XCTAssertEqual(model.jobs.map(\.stage),[.completed,.queued])
        XCTAssertNil(model.jobs.last?.snapshot.openAI.references)
        let summary = try XCTUnwrap(model.readableJobs.first)
        let restored = try JSONDecoder().decode(RecentJobSummary.self,from:JSONEncoder().encode(summary))
        model.read(restored)
        try await TestSupport.eventually { model.reader != nil }
        let session = try XCTUnwrap(model.reader)
        let edition = try XCTUnwrap(session.edition)
        let turn = try XCTUnwrap(edition.turns.first)
        let key = try XCTUnwrap(turn.key)
        XCTAssertEqual(turn.candidate,"Aster")
        XCTAssertEqual(turn.speaker,1)
        XCTAssertEqual(turn.label,"講者 1")
        if let directory {
            try await render(model,size:.init(width:580,height:550),appearance:.aqua,name:"astra-speaker",
                exportDirectory:directory,content:AnyView(AstraSpeakerSheet(session:session,edition:edition)))
        }
        try await session.applyNames([key:"Aster"])
        XCTAssertTrue(session.displayText.contains("Aster：大家好"))
        XCTAssertTrue(session.namesPending)
        XCTAssertTrue(session.blocksSleep)
        XCTAssertFalse(session.prepareOriginal())
        XCTAssertEqual(session.text,edition.document.text)
        let dest = edition.suggestedURL(in:root)
        session.exportReading(to:dest)
        try await TestSupport.eventually { !session.saving }
        XCTAssertFalse(session.namesPending)
        XCTAssertEqual(try String(contentsOf:dest),session.displayText)
        try edition.document.verify()
        XCTAssertFalse(edition.document.text.contains("Aster："))
        model.leaveReader()
        await model.stopAllForTermination()
    }

    func testAstraReadingModesAndExport() async throws {
        let root = try TestSupport.makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at:root) }
        let f = try AstraReadingFixture(root)
        let supportPaths = ApplicationPaths(root: root.appendingPathComponent("Support"))
        try f.writeIndex(to: supportPaths)
        let model = AppViewModel(paths: supportPaths,
                                 systemTempRoot: root.appendingPathComponent("temp"), credentialStore: VisualFixtureCredentialStore())
        await model.waitForCredentialLoading()
        let stub = AstraLostConnection()
        model.openAITransport = stub
        model.read(f.job)
        try await TestSupport.eventually { model.reader?.edition != nil }
        let session = try XCTUnwrap(model.reader)
        let edition = try XCTUnwrap(session.edition)
        XCTAssertTrue(session.isReading)
        XCTAssertTrue(TranscriptTextView.scrollableTextView().documentView is TranscriptTextView)
        let directory = ProcessInfo.processInfo.environment["RECORD_TO_TEXT_UI_SNAPSHOT_DIR"]
            .map { URL(fileURLWithPath:$0,isDirectory:true) }
        if let directory {
            try FileManager.default.createDirectory(at:directory,withIntermediateDirectories:true)
            try await render(model,size:.init(width:760,height:680),appearance:.aqua,
                name:"astra-reading",exportDirectory:directory,content:AnyView(TranscriptReader(viewModel:model,session:session)))
            try await render(model, size: .init(width: 452, height: 76), appearance: .darkAqua,
                name: "astra-reader-compact", exportDirectory: directory,
                content: AnyView(AstraReadingControls(session: session, edition: edition).font(.system(size: 18)).padding(8)))
        }
        session.jumpQuestion(1)
        session.setReading(false)
        if let directory {
            try await render(model,size:.init(width:760,height:680),appearance:.darkAqua,
                name:"astra-check",exportDirectory:directory,content:AnyView(TranscriptReader(viewModel:model,session:session)))
            try await render(model,size:.init(width:580,height:530),appearance:.aqua,
                name:"astra-export",exportDirectory:directory,content:AnyView(AstraReadingExport(session:session,edition:edition)))
            session.showingExport = true
            session.exportReading(to: root.appendingPathComponent("gone/export.txt"))
            try await TestSupport.eventually { !session.saving }
            XCTAssertNotNil(session.exportError)
            try await render(model, size: .init(width: 580, height: 530), appearance: .darkAqua,
                name: "astra-export-retry", exportDirectory: directory,
                content: AnyView(AstraReadingExport(session: session, edition: edition)))
            session.showingExport = false
        }
        let dest = edition.suggestedURL(in:root)
        session.exportReading(to:dest)
        try await TestSupport.eventually { !session.saving }
        XCTAssertEqual(try String(contentsOf:dest),edition.text)
        model.leaveReader()
        let sent = await stub.sent
        XCTAssertEqual(sent,0)
        await model.stopAllForTermination()
    }
    func testAstraLongRecordingDisconnectAndRetryPreview() async throws {
        let root = try TestSupport.makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let f = try await OpenAIFixture(root: root, seconds: 4124.117, mode: .deep)
        let source = root.appendingPathComponent("合成測試會議.wav")
        try FileManager.default.moveItem(at: f.job.sourceURL, to: source)
        let model = AppViewModel(paths: f.paths, systemTempRoot: root.appendingPathComponent("temp"),
                                 credentialStore: VisualFixtureCredentialStore())
        await model.waitForCredentialLoading()
        let stub = AstraLostConnection()
        model.openAITransport = stub
        await model.updateOpenAIKey("fixture", action: .session)
        model.setSetting(\.showNotificationWhenCompleted, to: false)
        model.setSetting(\.revealInFinderWhenCompleted, to: false)
        model.setSetting(\.openTextWhenCompleted, to: false)
        model.completeOnboarding()
        model.setSetting(\.outputLocationMode, to: .fixedDirectory)
        model.setSetting(\.defaultOutputDirectory, to: root.path)
        model.setSetting(\.openAI.enableDeep, to: true)
        model.selectQuickTranscriptionChoice(.openAIDeep)
        model.addFiles([source])
        model.startQueuedJobs()
        try await TestSupport.eventually { model.batchPreview.count == 1 }
        let first = try XCTUnwrap(model.batchPreview.first)
        XCTAssertEqual(first.count, 14)
        XCTAssertEqual(first.ms, 4_124_117)
        XCTAssertFalse(first.restartsFromBeginning)
        model.confirmAudioBatch()
        let deadline = ContinuousClock.now.advanced(by: .seconds(30))
        while model.jobs.first?.stage.isTerminal != true && ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(50))
        }
        let job = try XCTUnwrap(model.jobs.first)
        XCTAssertEqual(job.stage, .interrupted)
        XCTAssertEqual(job.networkRecovery?.completedSegmentCount, 0)
        XCTAssertEqual(job.networkRecovery?.segmentCount, 14)
        let directory = ProcessInfo.processInfo.environment["RECORD_TO_TEXT_UI_SNAPSHOT_DIR"]
            .map { URL(fileURLWithPath: $0, isDirectory: true) }
        if let directory {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            try await render(model, size: .init(width: 900, height: 780), appearance: .darkAqua,
                             name: "astra-connection-loss", exportDirectory: directory)
        }
        model.retryJob(job.id)
        try await TestSupport.eventually { model.batchPreview.count == 1 }
        XCTAssertEqual(model.batchPreview.first?.count, first.count)
        XCTAssertEqual(model.batchPreview.first?.estimate, first.estimate)
        if let directory {
            try await render(model, size: .init(width: 760, height: 680), appearance: .aqua,
                             name: "astra-retry-preview", exportDirectory: directory, content: AnyView(AudioBatchSheet(model: model)))
        }
        let retry = try XCTUnwrap(model.batchPreview.first)
        XCTAssertTrue(retry.restartsFromBeginning)
        model.previewAstraTrial(retry.id)
        model.selectTrialStart(60_000)
        XCTAssertEqual(model.astraTrial?.clip, AudioRange(60_000, 90_000))
        if let directory {
            try await render(model, size: .init(width: 614, height: 560), appearance: .aqua,
                             name: "astra-trial-preview", exportDirectory: directory, content: AnyView(AudioBatchSheet(model: model)))
        }
        let mock = FixtureOpenAI([try responseFixture(#"{"result":"speech","turns":[{"speaker":"S1","start_ms":200,"end_ms":1200,"text":"大家好，今天先確認會議時間。","uncertain":false}]}"#)])
        model.openAITransport = mock
        model.confirmAstraTrial()
        try await TestSupport.eventually { !model.trialState.isRunning }
        guard case .finished(let report) = model.trialState else { return XCTFail("Retry trial did not finish") }
        XCTAssertTrue(try XCTUnwrap(report.transcript).contains("00:01:00.200"))
        XCTAssertEqual(model.jobs.first(where: { $0.id == retry.id })?.stage, .queued)
        XCTAssertEqual(model.batchPreview.first?.estimate, first.estimate)
        if let directory {
            try await render(model, size: .init(width: 614, height: 560), appearance: .darkAqua,
                             name: "astra-trial-result", exportDirectory: directory, content: AnyView(AudioBatchSheet(model: model)))
        }
        let trialSends = await mock.requests
        XCTAssertEqual(trialSends.count, 1)
        model.cancelAudioBatch()
        let sends = await stub.sent
        XCTAssertEqual(sends, 1)
        await model.stopAllForTermination()
    }

    func testNativeWorkspaceStateAndSizeMatrix() async throws {
        let allowForeground = ProcessInfo.processInfo.environment["RECORD_TO_TEXT_ALLOW_FOREGROUND_UI_TESTS"] == "1"
        let application = NSApplication.shared
        let originalActivationPolicy = application.activationPolicy()
        if allowForeground {
            _ = application.setActivationPolicy(.regular)
        }
        defer {
            if allowForeground {
                _ = application.setActivationPolicy(originalActivationPolicy)
            }
        }
        let root = try TestSupport.makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let paths = ApplicationPaths(root: root.appendingPathComponent("Support"))
        let temporary = root.appendingPathComponent("SystemTemp")
        try FileManager.default.createDirectory(at: temporary, withIntermediateDirectories: true)
        let model = AppViewModel(paths: paths, systemTempRoot: temporary,
            credentialStore: VisualFixtureCredentialStore())
        await model.waitForCredentialLoading()
        model.setSetting(\.showNotificationWhenCompleted, to: false)
        model.setSetting(\.revealInFinderWhenCompleted, to: false)
        model.setSetting(\.openTextWhenCompleted, to: false)
        model.completeOnboarding()
        XCTAssertFalse(model.isOnboardingPresented)
        model.setSetting(\.googleAIStudioModelID, to: "custom-model-with-a-deliberately-long-name-for-toolbar-overflow-verification")
        let snapshot = JobSnapshot(modelID: ASRModelDescriptor.appleSiliconDefault.id,
            glossaryID: "interviews", glossaryName: "訪談詞庫", terms: ["合成測試詞彙"], prompt: "合成提示",
            cloudRecordingContext: "產品研究訪談", outputLocationMode: .fixedDirectory,
            outputDirectory: root.path, keepRawTranscript: false, backendType: .googleAIStudio)
        let longName = String(repeating: "產品研究訪談", count: 10) + "錄音.m4a"
        XCTAssertGreaterThanOrEqual(longName.count, 60)
        let source = root.appendingPathComponent(longName)
        try Data("Synthetic fixture; no audio sent to a service".utf8).write(to: source)
        var completed: [TranscriptionJob] = []
        for index in 0..<6 {
            var job = TranscriptionJob(sourcePath: source.path, snapshot: snapshot, stage: .completed)
            job.startedAt = Date().addingTimeInterval(Double(-index * 86_400 - 120))
            job.completedAt = job.startedAt?.addingTimeInterval(90)
            job.outputCompleteness = .complete
            let output = root.appendingPathComponent("訪談成果-\(index)-逐字稿.txt")
            try "這是原生畫面驗證用的合成文字稿。\n".write(to: output, atomically: true, encoding: .utf8)
            job.outputPath = output.path
            completed.append(job)
        }
        let queued = TranscriptionJob(sourcePath: source.path, snapshot: snapshot)
        var active = queued
        active.stage = .transcribing
        active.startedAt = Date().addingTimeInterval(-30)
        active.progressCurrent = 2
        active.progressTotal = 5
        active.progressUnit = "waiting|3|5"
        var paused = active
        paused.stage = .interrupted
        paused.networkRecovery = CloudNetworkRecovery(state: .paused, waitedSeconds: 600,
            remainingWaitSeconds: 0, segmentIndex: 3, segmentCount: 5, completedSegmentCount: 2,
            resultUnknown: true)
        var warning = completed[0]
        warning.outputCompleteness = .hasGaps
        warning.failure = JobFailure(stage: .completed,
            userMessage: "逐字稿已產生，部分區間缺少內容。請檢視缺口，再確認是否需要補齊。",
            technicalDetails: "Synthetic warning", recoverable: false, recoveryDirectory: nil)
        var missing = completed[0]
        missing.outputPath = root.appendingPathComponent("已搬移的文字稿.txt").path
        let states: [(String, [TranscriptionJob], UUID?)] = [
            ("empty", [], nil), ("queued", [queued] + Array(completed.prefix(5)), nil),
            ("active-queued", [active, TranscriptionJob(sourcePath: source.path, snapshot: snapshot)] + Array(completed.prefix(5)), active.id),
            ("paused", [paused, TranscriptionJob(sourcePath: source.path, snapshot: snapshot)], nil),
            ("completed", Array(completed.prefix(5)), nil), ("warning", [warning], nil),
            ("missing-output", [missing], nil)
        ]
        let exportDirectory = ProcessInfo.processInfo.environment["RECORD_TO_TEXT_UI_SNAPSHOT_DIR"]
            .map { URL(fileURLWithPath: $0, isDirectory: true) }
        if let exportDirectory {
            try FileManager.default.createDirectory(at: exportDirectory, withIntermediateDirectories: true)
        }
        let appearances: [(String, NSAppearance.Name)] = [("light", .aqua), ("dark", .darkAqua)]
        for (state, jobs, activeID) in states {
            model.installSnapshotFixture(jobs: jobs, activeJobID: activeID, recentJobs: [])
            if state == "active-queued" {
                XCTAssertEqual(model.activeJob?.stage, .transcribing, "Render a real active fixture, not a restart-paused job")
            }
            for (theme, appearance) in appearances {
                try await render(model, size: NSSize(width: 760, height: 680), appearance: appearance,
                    name: "\(state)-760x680-\(theme)", exportDirectory: exportDirectory)
            }
        }
        model.installSnapshotFixture(jobs: [active, TranscriptionJob(sourcePath: source.path, snapshot: snapshot)] + completed,
            activeJobID: active.id, recentJobs: [])
        for size in [NSSize(width: 900, height: 780), NSSize(width: 1200, height: 900)] {
            for (theme, appearance) in appearances {
                try await render(model, size: size, appearance: appearance,
                    name: "active-\(Int(size.width))x\(Int(size.height))-\(theme)", exportDirectory: exportDirectory)
            }
        }
        // Keep a real queue bar pinned while exercising a tall document. The
        // final result row has actions, so a clipped bottom is visible in PNGs.
        let waiting = (0..<12).map { _ in TranscriptionJob(sourcePath: source.path, snapshot: snapshot) }
        model.installSnapshotFixture(jobs: [active] + waiting + Array(completed.prefix(5)), activeJobID: active.id, recentJobs: [])
        for size in [NSSize(width: 760, height: 680), NSSize(width: 900, height: 780), NSSize(width: 1200, height: 900)] {
            for (theme, appearance) in appearances {
                for (position, fraction) in [("middle", CGFloat(0.5)), ("bottom", CGFloat(1))] {
                    try await render(model, size: size, appearance: appearance,
                        name: "scroll-\(position)-\(Int(size.width))x\(Int(size.height))-\(theme)",
                        exportDirectory: exportDirectory, scrollFraction: fraction)
                }
            }
        }
        model.installSnapshotFixture(jobs: [warning], activeJobID: nil, recentJobs: [])
        try await render(model, size: NSSize(width: 760, height: 680), appearance: .accessibilityHighContrastDarkAqua,
            name: "warning-760x680-high-contrast-appearance-attempt", exportDirectory: exportDirectory)
        model.installSnapshotFixture(jobs: [], activeJobID: nil, recentJobs: completed.map(RecentJobSummary.init(job:)))
        try await render(model, size: NSSize(width: 760, height: 680), appearance: .aqua,
            name: "archived-760x680-light", exportDirectory: exportDirectory)
        if let exportDirectory {
            let fixture = try await OpenAIFixture(root:root,seconds:36)
            let sampleURL = root.appendingPathComponent("產品訪談-合成範例-逐字稿.txt")
            let lines = """
            [00:00 - 00:36]
            講者 1：我們今天先確認下一季的預算和交付日期。
            講者 2：這次上修到十五萬。
            講者 1：六月底前，我們還需要安排兩次測試。
            講者 2：好。我來準備一份中文和英文的說明。
            """
            try AtomicFileWriter.writeText(lines,to:sampleURL)
            var readingJob = fixture.job
            readingJob.stage = .completed
            readingJob.outputPath = sampleURL.path
            readingJob.outputCompleteness = .complete
            readingJob.evidence = TranscriptEvidence(source:fixture.scope.identity,text:lines,job:readingJob,duration:36)
            model.installSnapshotFixture(jobs:[readingJob] + completed,activeJobID:nil,recentJobs:[])
            let reader = ReaderSession(job:RecentJobSummary(job:readingJob),document:try ReadingDocument(file:sampleURL))
            model.reader = reader
            reader.finding = true
            reader.query = "十五萬"
            try await TestSupport.eventually { reader.audio != nil && reader.hits.count == 1 }
            reader.setRange(AudioRange(2000,34000),label:"手動指定")
            reader.seek(12500)
            for size in [NSSize(width:760,height:680),NSSize(width:900,height:780),NSSize(width:1200,height:900)] {
                for (theme,appearance) in appearances {
                    try await render(model,size:size,appearance:appearance,
                        name:"reader-\(Int(size.width))x\(Int(size.height))-\(theme)",exportDirectory:exportDirectory)
                }
            }
            await model.updateOpenAIKey("fixture",action:.session)
            let item = AstraReview.Item(block_id:"b1",original:"十五萬",suggestion:"五十萬",kind:"number",note:"請重聽數字先後順序。",start_ms:11300,end_ms:13400)
            let sample = try AstraReview(response:.init(result:"changes",items:[item]),text:lines,range:reader.selection,
                                         clip:AudioRange(2000,34000)!,usage:nil)
            let screens: [(String,AnyView)] = [
                ("review-confirm",AnyView(AstraReviewSheet(model:model,session:reader))),
                ("review-changes",AnyView(AstraReviewSheet(model:model,session:reader,initial:sample))),
                ("review-budget",AnyView(AstraReviewSheet(model:model,session:reader,message:OpenAIError.budget.localizedDescription))),
                ("review-cancel",AnyView(AstraReviewSheet(model:model,session:reader,message:"已取消。若服務已收到請求，仍可能計費。")))
            ]
            for (name,screen) in screens {
                for (theme,appearance) in appearances {
                    try await render(model,size:NSSize(width:760,height:680),appearance:appearance,
                        name:name+"-"+theme,exportDirectory:exportDirectory,content:screen)
                }
            }
            reader.close()
            model.reader = nil
            model.installSnapshotFixture(jobs:[fixture.job],activeJobID:nil,recentJobs:[])
            model.openAITransport = FixtureOpenAI([])
            model.startQueuedJobs()
            try await TestSupport.eventually { model.batchPreview.count == 1 }
            try await render(model,size:NSSize(width:760,height:680),appearance:.aqua,
                name:"batch-confirm",exportDirectory:exportDirectory,content:AnyView(AudioBatchSheet(model:model)))
            model.cancelAudioBatch()
            var failed = queued
            failed.stage = .failed
            model.installSnapshotFixture(jobs:[failed],activeJobID:nil,recentJobs:[])
            model.requestUnsuccessfulCleanup()
            try await TestSupport.eventually { !model.isPreparingUnsuccessfulCleanup }
            try await render(model,size:NSSize(width:760,height:680),appearance:.darkAqua,
                name:"cleanup-confirm",exportDirectory:exportDirectory,content:AnyView(CleanupSheet(viewModel:model)))
            model.discardCleanupPreview()
            let legacy = ReaderSession(job:RecentJobSummary(job:completed[0]),document:try ReadingDocument(file:sampleURL))
            model.reader = legacy
            try await render(model,size:NSSize(width:760,height:680),appearance:.aqua,
                name:"reader-legacy",exportDirectory:exportDirectory,content:AnyView(TranscriptReader(viewModel:model,session:legacy)))
        }
        await model.stopAllForTermination()
    }

    private func render(_ model: AppViewModel, size: NSSize, appearance: NSAppearance.Name,
                        name: String, exportDirectory: URL?, content: AnyView? = nil, scrollFraction: CGFloat? = nil) async throws {
        let allowForeground = ProcessInfo.processInfo.environment["RECORD_TO_TEXT_ALLOW_FOREGROUND_UI_TESTS"] == "1"
        let origin = allowForeground ? NSPoint.zero : NSPoint(x: -16_000, y: -16_000)
        let window = NSWindow(contentRect: NSRect(origin: origin, size: size),
            styleMask: [.titled, .closable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.appearance = NSAppearance(named: appearance)
        let hosting = NSHostingView(rootView: (content ?? AnyView(MainView(viewModel: model)))
            .tint(AppColors.accent).frame(width: size.width, height: size.height)
            .background(Color(nsColor: .windowBackgroundColor)))
        hosting.frame = NSRect(origin: .zero, size: size)
        let container = NSView(frame: hosting.frame)
        container.addSubview(hosting)
        window.contentView = container
        if allowForeground {
            window.makeKeyAndOrderFront(nil)
            NSApplication.shared.activate(ignoringOtherApps: true)
        } else {
            window.alphaValue = 0
            window.ignoresMouseEvents = true
            window.animationBehavior = .none
            window.collectionBehavior = [.transient, .ignoresCycle]
            window.orderBack(nil)
        }
        XCTAssertTrue(window.isVisible)
        defer { window.orderOut(nil); window.contentView = nil; window.close() }
        hosting.layoutSubtreeIfNeeded()
        // Let background availability and the native layout settle; no engine is running.
        try await Task.sleep(for: .milliseconds(450))
        hosting.layoutSubtreeIfNeeded()
        if let scrollFraction {
            var candidates: [NSScrollView] = []
            func collect(_ view: NSView) {
                if let scroll = view as? NSScrollView { candidates.append(scroll) }
                view.subviews.forEach(collect)
            }
            collect(hosting)
            let scroll = try XCTUnwrap(candidates.max { $0.contentSize.height < $1.contentSize.height })
            let document = try XCTUnwrap(scroll.documentView)
            let fraction = document.isFlipped ? scrollFraction : 1 - scrollFraction
            // A SwiftUI safe-area inset can extend the clip's native range
            // beyond documentHeight - viewportHeight. Ask AppKit for both ends.
            func target() -> CGFloat {
                let clip = scroll.contentView
                var proposal = clip.bounds
                proposal.origin.y = -document.bounds.height
                let low = clip.constrainBoundsRect(proposal).minY
                proposal.origin.y = document.bounds.height
                let high = clip.constrainBoundsRect(proposal).minY
                XCTAssertGreaterThan(high - low, 100, name)
                return low + (high - low) * fraction
            }
            for _ in 0..<2 {
                scroll.contentView.scroll(to: NSPoint(x: 0, y: target()))
                scroll.reflectScrolledClipView(scroll.contentView)
                try await Task.sleep(for: .milliseconds(100))
                hosting.layoutSubtreeIfNeeded()
            }
            XCTAssertEqual(scroll.contentView.bounds.minY, target(), accuracy: 2, name)
        }
        let bitmap = try XCTUnwrap(hosting.bitmapImageRepForCachingDisplay(in: hosting.bounds))
        hosting.cacheDisplay(in: hosting.bounds, to: bitmap)
        let png = try XCTUnwrap(bitmap.representation(using: .png, properties: [:]))
        XCTAssertGreaterThan(png.count, 1_000, "Expected rendered native content for \(name)")
        assertNoHorizontalOverflow(in: hosting, name: name)
        if let exportDirectory {
            try png.write(to: exportDirectory.appendingPathComponent(name + ".png"))
            // Keep activation evidence beside pixels: an inactive CI window
            // must not be mistaken for the app's foreground accent rendering.
            let context: [String: Any] = [
                "name": name, "width_points": size.width, "height_points": size.height,
                "appearance": appearance.rawValue, "window_visible": window.isVisible,
                "window_key": window.isKeyWindow, "application_active": NSApplication.shared.isActive,
                "scope": "SwiftUI hosting content; native titlebar and toolbar excluded"
            ]
            let data = try JSONSerialization.data(withJSONObject: context, options: [.prettyPrinted, .sortedKeys])
            try data.write(to: exportDirectory.appendingPathComponent(name + ".json"))
        }
    }

    private func assertNoHorizontalOverflow(in view: NSView, name: String) {
        if let scroll = view as? NSScrollView, let document = scroll.documentView {
            XCTAssertLessThanOrEqual(document.frame.width, scroll.contentSize.width + 2,
                "Unexpected horizontal content overflow in \(name)")
        }
        view.subviews.forEach { assertNoHorizontalOverflow(in: $0, name: name) }
    }
}
