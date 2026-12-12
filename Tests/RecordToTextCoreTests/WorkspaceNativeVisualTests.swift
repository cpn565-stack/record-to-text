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
    func testNativeWorkspaceStateAndSizeMatrix() async throws {
        let application = NSApplication.shared
        let originalActivationPolicy = application.activationPolicy()
        _ = application.setActivationPolicy(.regular)
        defer { _ = application.setActivationPolicy(originalActivationPolicy) }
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
        let window = NSWindow(contentRect: NSRect(origin: .zero, size: size),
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
        window.makeKeyAndOrderFront(nil)
        NSApplication.shared.activate(ignoringOtherApps: true)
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
