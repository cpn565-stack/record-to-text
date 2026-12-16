import AppKit
import Darwin
import Dispatch
import SwiftUI
import XCTest
@testable import RecordToTextApp
@testable import RecordToTextCore

private struct PerformanceCredentialStore: GoogleAIStudioCredentialStoring {
    func loadAPIKey() throws -> String? { nil }
    func saveAPIKey(_ apiKey: String?) throws {}
}

private final class PerformanceMountProbe {
    var didAppear = false
}

/// The v3 runner copies this file into isolated measurement worktrees and seeds
/// the common older-history State to true there. Product defaults stay intact.
@MainActor
final class WorkspacePerformanceTests: XCTestCase {
    func testMeasureWorkspacePresentation() async throws {
        let environment = ProcessInfo.processInfo.environment
        guard environment["RECORD_TO_TEXT_PERF"] == "1" else {
            throw XCTSkip("Opt-in native performance harness; see docs/performance-measurement.md")
        }
        #if !DEBUG
        throw XCTSkip("Build Release tests with -Xswiftc -DDEBUG for the existing fixture seam")
        #else
        let historyCount = try XCTUnwrap(environment["RECORD_TO_TEXT_PERF_HISTORY_COUNT"].flatMap(Int.init))
        guard [100, 500].contains(historyCount) else {
            XCTFail("Use exactly 100 or 500 synthetic history rows")
            return
        }
        let resultPath = try XCTUnwrap(environment["RECORD_TO_TEXT_PERF_RESULT"])
        let sourceFixture = try XCTUnwrap(environment["RECORD_TO_TEXT_PERF_SOURCE_FIXTURE"])
        guard sourceFixture == "initially-expanded-v3" else {
            XCTFail("Use the audited v3 runner's initially-expanded source fixture")
            return
        }
        let uiPatchHash = try XCTUnwrap(environment["RECORD_TO_TEXT_PERF_UI_PATCH_SHA256"])
        let packagePatchHash = try XCTUnwrap(environment["RECORD_TO_TEXT_PERF_PACKAGE_PATCH_SHA256"])
        let epoch = try XCTUnwrap(environment["RECORD_TO_TEXT_PERF_FIXTURE_EPOCH"].flatMap(Double.init))
        let anchor = Date(timeIntervalSince1970: epoch)
        XCTAssertEqual(pthread_main_np(), 1)
        _ = NSApplication.shared
        let reduceMotion = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion

        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("record-to-text-perf-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let paths = ApplicationPaths(root: root.appendingPathComponent("Support"))
        try paths.createDirectories()
        let temporary = root.appendingPathComponent("SystemTemp", isDirectory: true)
        try FileManager.default.createDirectory(at: temporary, withIntermediateDirectories: true)

        // Seed isolated settings before initialization: no first-run sheets,
        // notification authorization, Finder/open actions or settings-save task.
        let settings = AppSettings(defaultOutputDirectory: root.path,
            revealInFinderWhenCompleted: false, openTextWhenCompleted: false,
            showNotificationWhenCompleted: false, recentJobLimit: 500,
            hasCompletedOnboarding: true, backendType: .googleAIStudio)
        try JSONRepository<AppSettings>(url: paths.settings).save(settings)
        let model = AppViewModel(paths: paths, systemTempRoot: temporary,
            credentialStore: PerformanceCredentialStore(), includeSystemAudioTools: false)
        await model.waitForCredentialLoading()
        model.setSleepAfterCompletion(false)
        XCTAssertFalse(model.isOnboardingPresented)
        XCTAssertNil(model.alert)
        let inventorySettled = await waitForStartupInventory(model)

        let source = root.appendingPathComponent("合成效能測試錄音.m4a")
        try Data("Synthetic fixture, never transcribed".utf8).write(to: source)
        let snapshot = JobSnapshot(modelID: ASRModelDescriptor.appleSiliconDefault.id,
            glossaryID: "performance", glossaryName: "合成詞庫", terms: ["效能測試"],
            prompt: "Synthetic performance fixture", cloudRecordingContext: "合成訪談",
            outputLocationMode: .fixedDirectory, outputDirectory: root.path,
            keepRawTranscript: false, backendType: .googleAIStudio)
        var jobs: [TranscriptionJob] = []
        var active = TranscriptionJob(id: fixtureID(0), sourcePath: source.path,
            snapshot: snapshot, stage: .transcribing, createdAt: anchor)
        active.startedAt = anchor.addingTimeInterval(-30)
        active.progressCurrent = 1
        active.progressTotal = 100
        active.progressUnit = "waiting|1|100"
        jobs.append(active)
        for index in 1...historyCount {
            let date = anchor.addingTimeInterval(-Double(index) * 3_600)
            var job = TranscriptionJob(id: fixtureID(index), sourcePath: source.path,
                snapshot: snapshot, stage: .completed, createdAt: date)
            job.startedAt = date
            job.completedAt = date.addingTimeInterval(20)
            job.outputCompleteness = .complete
            let output = root.appendingPathComponent(String(format: "合成逐字稿-%04d.txt", index))
            try "只有合成文字，供檔案可用性與畫面呈現測試。\n".write(to: output, atomically: true, encoding: .utf8)
            job.outputPath = output.path
            jobs.append(job)
        }
        model.installSnapshotFixture(jobs: jobs, activeJobID: active.id)
        XCTAssertEqual(model.jobs.count, historyCount + 1)
        XCTAssertEqual(model.activeJob?.stage, .transcribing)
        XCTAssertFalse(model.manualDrainRequested)

        let peakBeforeMount = peakRSSBytes()
        // A conservative 20 pt per row verifies the document after scrolling.
        // Lazy stacks may underestimate total height before rows are visited.
        let minimumScrollRange = Double(historyCount) * 20
        let mountStart = clock()
        let size = NSSize(width: 900, height: 780)
        let window = NSWindow(contentRect: NSRect(origin: NSPoint(x: -16_000, y: -16_000), size: size),
            styleMask: [.titled, .closable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.alphaValue = 0
        window.ignoresMouseEvents = true
        window.animationBehavior = .none
        window.collectionBehavior = [.transient, .ignoresCycle]
        window.appearance = NSAppearance(named: .aqua)
        let mountProbe = PerformanceMountProbe()
        let hosting = NSHostingView(rootView: MainView(viewModel: model)
            .environment(\.colorScheme, .light)
            .onAppear { mountProbe.didAppear = true }
            .frame(width: size.width, height: size.height))
        hosting.frame = NSRect(origin: .zero, size: size)
        hosting.autoresizingMask = [.width, .height]
        let container = NSView(frame: hosting.frame)
        container.addSubview(hosting)
        window.contentView = container
        window.orderBack(nil)
        let constructMS = milliseconds(since: mountStart)
        defer { window.orderOut(nil); window.contentView = nil; window.close() }
        var mountLayoutMS: [Double] = []
        let mountDeadline = ProcessInfo.processInfo.systemUptime + 10
        var mountReady = false
        repeat {
            // Give AppKit/SwiftUI a real scheduler turn. The wall-clock proxy
            // includes these 1 ms polls; synchronous-section samples do not.
            try await Task.sleep(for: .milliseconds(1))
            let layoutStart = clock()
            container.layoutSubtreeIfNeeded()
            hosting.layoutSubtreeIfNeeded()
            window.displayIfNeeded()
            mountLayoutMS.append(milliseconds(since: layoutStart))
            mountReady = window.isVisible && mountProbe.didAppear
                && hasVisibleScrollableViewport(largestScrollView(in: hosting))
            if mountReady { break }
        } while ProcessInfo.processInfo.systemUptime < mountDeadline
        let drawStart = clock()
        let bitmapBytes = try drawOnce(hosting)
        mountLayoutMS.append(milliseconds(since: drawStart))
        let mountMS = milliseconds(since: mountStart)
        let peakAfterMount = peakRSSBytes()
        let mountedScroll = largestScrollView(in: hosting)
        let mountViewportSize = mountedScroll?.contentView.bounds.size ?? .zero
        let mountScrollRange = nativeScrollRange(mountedScroll)
        let keyWindowAtMount = window.isKeyWindow
        let applicationActiveAtMount = NSApplication.shared.isActive

        // Fixed unmeasured settling time, not part of the render-ready proxy.
        // It permits background file availability and initial SwiftUI work.
        try await Task.sleep(for: .milliseconds(250))
        hosting.layoutSubtreeIfNeeded()
        let scroll = largestScrollView(in: hosting)
        let initialScrollRange = nativeScrollRange(scroll)
        if let scroll { moveScroll(scroll, fraction: 0); hosting.layoutSubtreeIfNeeded() }
        try await Task.sleep(for: .milliseconds(100))

        var publishMS: [Double] = []
        var layoutMS: [Double] = []
        var updateToLayoutMS: [Double] = []
        for index in 1...10 {
            // The shared DEBUG seam publishes the array and same active ID.
            // This is a presentation update proxy, not the private engine sink.
            jobs[0].progressCurrent = Double(index + 1)
            jobs[0].progressUnit = "waiting|\(index + 1)|100"
            let updateStart = clock()
            model.installSnapshotFixture(jobs: jobs, activeJobID: active.id)
            publishMS.append(milliseconds(since: updateStart))
            await Task.yield()
            let layoutStart = clock()
            hosting.needsLayout = true
            hosting.layoutSubtreeIfNeeded()
            hosting.displayIfNeeded()
            layoutMS.append(milliseconds(since: layoutStart))
            updateToLayoutMS.append(milliseconds(since: updateStart))
            // A separate scheduler turn; never include this pacing delay in a sample.
            try await Task.sleep(for: .milliseconds(10))
        }
        let peakAfterProgress = peakRSSBytes()

        var scrollLayoutMS: [Double] = []
        var scrollPositions: [Double] = []
        var scrollRange: Double = 0
        if let scroll {
            for index in 0..<30 {
                let step = index % 10
                let fraction = CGFloat(step <= 5 ? step : 10 - step) / 5
                let start = clock()
                moveScroll(scroll, fraction: fraction)
                hosting.needsLayout = true
                hosting.layoutSubtreeIfNeeded()
                hosting.displayIfNeeded()
                scrollLayoutMS.append(milliseconds(since: start))
                scrollPositions.append(Double(scroll.contentView.bounds.origin.y))
                scrollRange = max(scrollRange, nativeScrollRange(scroll))
                try await Task.sleep(for: .milliseconds(10))
            }
        }
        let peakAfterScroll = peakRSSBytes()
        XCTAssertFalse(model.manualDrainRequested)
        XCTAssertEqual(model.activeJob?.stage, .transcribing)
        let positionChanges = zip(scrollPositions, scrollPositions.dropFirst()).filter { abs($0.0 - $0.1) > 0.5 }.count
        let observedScrollSpan = (scrollPositions.max() ?? 0) - (scrollPositions.min() ?? 0)
        let historyExpanded = scrollRange >= minimumScrollRange && positionChanges >= 20
            && observedScrollSpan >= minimumScrollRange * 0.5
        let maximumSyncMS = ([constructMS] + mountLayoutMS + publishMS + layoutMS + scrollLayoutMS).max() ?? constructMS

        let report: [String: Any] = [
            "schema_version": 3,
            "harness_version": "workspace-presentation-v3",
            "variant": environment["RECORD_TO_TEXT_PERF_VARIANT"] ?? "unspecified",
            "round": Int(environment["RECORD_TO_TEXT_PERF_ROUND"] ?? "0") ?? 0,
            "history_count": historyCount,
            "process_id": Int(getpid()),
            "recorded_at": ISO8601DateFormatter().string(from: Date()),
            "environment": [
                "os": "macOS", "os_version": ProcessInfo.processInfo.operatingSystemVersionString,
                "architecture": architecture, "hardware_model": sysctlString("hw.model") ?? "unavailable",
                "physical_memory_bytes": ProcessInfo.processInfo.physicalMemory,
                "logical_cpu_count": ProcessInfo.processInfo.processorCount,
                "thermal_state": ProcessInfo.processInfo.thermalState.rawValue
            ] as [String: Any],
            "configuration": [
                "build": "release-optimized-with-DEBUG-test-seam",
                "width_points": 900, "height_points": 780,
                "appearance": "aqua", "reduce_motion": reduceMotion,
                "scene": "initially-expanded workspace",
                "source_fixture": sourceFixture,
                "ui_patch_sha256": uiPatchHash, "package_patch_sha256": packagePatchHash,
                "history_visibility": historyExpanded ? "initially_expanded_verified" : "initially_expanded_unverified",
                "progress_updates": 10, "requested_scroll_samples": 30,
                "minimum_scroll_range_points": minimumScrollRange,
                "fixture_epoch": epoch, "fixture_source": "live completed jobs plus one synthetic active job",
                "initial_settle_ms": 250, "inter_sample_pacing_ms": 10, "mount_poll_ms": 1
            ] as [String: Any],
            "metrics": [
                "initially_expanded_render_proxy_ms": mountMS,
                "mount_construct_sync_ms": constructMS,
                "mount_layout_and_draw_sections_ms": mountLayoutMS,
                "active_progress_publish_ms": publishMS,
                "active_progress_layout_ms": layoutMS,
                "active_update_to_layout_wall_proxy_ms": updateToLayoutMS,
                "scroll_layout_ms": scrollLayoutMS,
                "max_instrumented_sync_section_ms": maximumSyncMS,
                "peak_rss_before_mount_bytes": peakBeforeMount,
                "peak_rss_after_mount_bytes": peakAfterMount,
                "peak_rss_after_progress_bytes": peakAfterProgress,
                "peak_rss_process_bytes": peakAfterScroll
            ] as [String: Any],
            "quality": [
                "startup_inventory_settled": inventorySettled,
                "visible_window": window.isVisible,
                "mount_readiness_verified": mountReady,
                "view_did_appear": mountProbe.didAppear,
                "mount_viewport_width_points": Double(mountViewportSize.width),
                "mount_viewport_height_points": Double(mountViewportSize.height),
                "mount_scroll_range_points": mountScrollRange,
                "main_thread_confirmed": pthread_main_np() == 1,
                "window_key_at_mount": keyWindowAtMount,
                "application_active_at_mount": applicationActiveAtMount,
                "window_key_at_end": window.isKeyWindow,
                "application_active_at_end": NSApplication.shared.isActive,
                "reduce_motion_preference_unchanged": reduceMotion == NSWorkspace.shared.accessibilityDisplayShouldReduceMotion,
                "history_expanded": historyExpanded,
                "native_scroll_found": scroll != nil,
                "initial_scroll_range_points": initialScrollRange,
                "scroll_range_points": scrollRange,
                "scroll_observed_span_points": observedScrollSpan,
                "scroll_position_changes": positionChanges,
                "first_bitmap_bytes": bitmapBytes,
                "manual_queue_start_requested": model.manualDrainRequested
            ] as [String: Any],
            "metric_definitions": [
                "initially_expanded_render_proxy_ms": "Initially-expanded first-visible-content wall time from visible NSWindow/fixed-container/NSHostingView construction until onAppear plus a nonzero native clip viewport and positive scroll range, then bitmap cacheDisplay. Initial lazy document-height estimates need not cover every row; the unchanged post-scroll extent/span/movement checks separately verify the expanded fixture. This is not the default collapsed workspace or launch-to-first-interaction. Includes 1 ms readiness polling, excludes fixture preparation and later async availability.",
                "active_progress_publish_ms": "10 MainActor synchronous array/active-ID publications through the shared DEBUG fixture seam in the initially-expanded workspace; engine execution is absent.",
                "active_progress_layout_ms": "10 MainActor synchronous forced layoutSubtreeIfNeeded + displayIfNeeded sections after one Task.yield per update; deferred SwiftUI/CA work outside the section is excluded.",
                "active_update_to_layout_wall_proxy_ms": "Publication-to-layout wall time including Task.yield scheduling; not continuous main-thread blocking.",
                "scroll_layout_ms": "Native clip-view position change + reflectScrolledClipView + forced synchronous layout/display; excludes human input, compositor frame pacing and inter-sample delay.",
                "peak_rss_process_bytes": "Darwin getrusage(RUSAGE_SELF).ru_maxrss in bytes, measured before teardown; process lifetime includes the isolated harness XCTest target, synthetic files, fixture objects and AppKit. Not app-only footprint.",
                "max_instrumented_sync_section_ms": "Maximum separately instrumented synchronous mount, publish, progress-layout or scroll-layout section. Does not cover every run-loop callback."
            ],
            "limitations": [
                "Fresh XCTest process, not cold filesystem/page caches or a production app launch.",
                "First render-ready proxy is not first user-interactive time.",
                "Older history starts expanded only in the runner's temporary instrumented worktrees; the shipped product default is unchanged.",
                "Visible native window content rendering does not measure first human interaction, WindowServer frame presentation, toolbar overflow, keyboard navigation or VoiceOver.",
                "Actual key-window and application-active values are recorded; a visible background window is not foreground interaction evidence.",
                "UI updates use the common fixture seam, not an engine callback; normal animation transactions may defer work beyond timed sections.",
                "No full UXR-18 pass/fail may be inferred from these proxies."
            ]
        ]
        let resultURL = URL(fileURLWithPath: resultPath)
        try FileManager.default.createDirectory(at: resultURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        let data = try JSONSerialization.data(withJSONObject: report, options: [.prettyPrinted, .sortedKeys])
        try data.write(to: resultURL, options: .atomic)
        await model.stopAllForTermination()
        #endif
    }

    private func waitForStartupInventory(_ model: AppViewModel) async -> Bool {
        let deadline = ProcessInfo.processInfo.systemUptime + 5
        repeat {
            if model.recoveryScanReport != nil && !model.isRecoveryScanRunning && !model.isModelCacheStatusRefreshing { return true }
            try? await Task.sleep(for: .milliseconds(20))
        } while ProcessInfo.processInfo.systemUptime < deadline
        return false
    }

    private func fixtureID(_ number: Int) -> UUID {
        UUID(uuidString: String(format: "00000000-0000-4000-8000-%012llx", UInt64(number)))!
    }

    private func clock() -> UInt64 { DispatchTime.now().uptimeNanoseconds }
    private func milliseconds(since start: UInt64) -> Double { Double(clock() - start) / 1_000_000 }

    private func drawOnce(_ view: NSView) throws -> Int {
        try autoreleasepool {
            let bitmap = try XCTUnwrap(view.bitmapImageRepForCachingDisplay(in: view.bounds))
            view.cacheDisplay(in: view.bounds, to: bitmap)
            XCTAssertGreaterThan(bitmap.pixelsWide, 0)
            XCTAssertGreaterThan(bitmap.pixelsHigh, 0)
            return bitmap.bytesPerRow * bitmap.pixelsHigh
        }
    }

    private func largestScrollView(in root: NSView) -> NSScrollView? {
        var candidates: [NSScrollView] = []
        func visit(_ view: NSView) {
            if let scroll = view as? NSScrollView { candidates.append(scroll) }
            view.subviews.forEach(visit)
        }
        visit(root)
        return candidates.max { $0.contentSize.width * $0.contentSize.height < $1.contentSize.width * $1.contentSize.height }
    }

    private func moveScroll(_ scroll: NSScrollView, fraction: CGFloat) {
        guard let document = scroll.documentView else { return }
        let range = max(0, document.bounds.height - scroll.contentView.bounds.height)
        let y = document.isFlipped ? range * fraction : range * (1 - fraction)
        scroll.contentView.scroll(to: NSPoint(x: 0, y: y))
        scroll.reflectScrolledClipView(scroll.contentView)
    }

    private func nativeScrollRange(_ scroll: NSScrollView?) -> Double {
        guard let scroll, let document = scroll.documentView else { return 0 }
        return Double(max(0, document.bounds.height - scroll.contentView.bounds.height))
    }

    private func hasVisibleScrollableViewport(_ scroll: NSScrollView?) -> Bool {
        guard let scroll else { return false }
        return scroll.contentView.bounds.width > 0 && scroll.contentView.bounds.height > 0
            && nativeScrollRange(scroll) > 0
    }

    private func peakRSSBytes() -> Int64 {
        var usage = rusage()
        guard getrusage(RUSAGE_SELF, &usage) == 0 else { return -1 }
        return Int64(usage.ru_maxrss) // Darwin bytes, not Linux KiB.
    }

    private func sysctlString(_ name: String) -> String? {
        var size = 0
        guard sysctlbyname(name, nil, &size, nil, 0) == 0, size > 0 else { return nil }
        var bytes = [CChar](repeating: 0, count: size)
        let status = bytes.withUnsafeMutableBufferPointer { buffer in
            sysctlbyname(name, buffer.baseAddress, &size, nil, 0)
        }
        return status == 0 ? String(cString: bytes) : nil
    }

    private var architecture: String {
        #if arch(arm64)
        return "arm64"
        #elseif arch(x86_64)
        return "x86_64"
        #else
        return "other"
        #endif
    }
}
