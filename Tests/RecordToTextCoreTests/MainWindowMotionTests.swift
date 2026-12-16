import AppKit
import SwiftUI
import XCTest
@testable import RecordToTextApp
@testable import RecordToTextCore

private struct MotionTestCredentialStore: GoogleAIStudioCredentialStoring {
    func loadAPIKey() throws -> String? { nil }
    func saveAPIKey(_ apiKey: String?) throws {}
}

private final class TransitionHarnessState: ObservableObject {
    @Published var isVisible: Bool = false
    @Published var step: Int = 0
}

private final class TransactionRecorder {
    struct Entry {
        let animation: Animation?
        let disablesAnimations: Bool
    }

    var entries: [Entry] = []
    var renderedSteps: [Int] = []

    func clear() {
        entries.removeAll()
        renderedSteps.removeAll()
    }
}

private struct TransactionProbeView: View {
    @ObservedObject var state: TransitionHarnessState
    let recorder: TransactionRecorder

    var body: some View {
        RenderedStepTransactionProbe(step: state.step, recorder: recorder)
    }
}

/// Observe the transaction that actually applies a new revision to a native view.
/// A `.transaction` modifier also runs for host measurement/display transactions;
/// those unrelated passes do not inherit a previous mutation's disablesAnimations.
private struct RenderedStepTransactionProbe: NSViewRepresentable {
    let step: Int
    let recorder: TransactionRecorder

    final class Coordinator {
        var renderedStep: Int?
    }

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSView(context: Context) -> NSTextField {
        NSTextField(labelWithString: "")
    }

    func updateNSView(_ view: NSTextField, context: Context) {
        guard context.coordinator.renderedStep != step else { return }
        context.coordinator.renderedStep = step
        view.stringValue = "step-\(step)"
        recorder.renderedSteps.append(step)
        recorder.entries.append(.init(
            animation: context.transaction.animation,
            disablesAnimations: context.transaction.disablesAnimations
        ))
    }
}

private struct TransitionHarnessView: View {
    @ObservedObject var state: TransitionHarnessState
    let reduceMotion: Bool

    var body: some View {
        VStack {
            if state.isVisible {
                Text("interview-a.m4a")
                    .padding(8)
                    .transition(
                        AppMotion.transition(
                            .appBlurScale(radius: 5, scale: 0.98, yOffset: 4),
                            reduceMotion: reduceMotion
                        )
                    )
            }
        }
        .frame(width: 240)
    }
}

private struct DiskWritebackHarnessView: View {
    @ObservedObject var viewModel: AppViewModel
    let recorder: TransactionRecorder
    let onAvailabilityEvent: (UUID, Bool) -> Void
    let onActionDescriptorsChanged: ([UUID: CompletedRowActionDescriptor]) -> Void
    @State private var logExpansion = JobLogExpansionState()
    @State private var recentDiagnosticsExpansion = JobLogExpansionState()

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            JobListView(
                viewModel: viewModel,
                logExpansion: $logExpansion,
                recentDiagnosticsExpansion: $recentDiagnosticsExpansion
            )
            .onPreferenceChange(CompletedRowActionPreferenceKey.self, perform: onActionDescriptorsChanged)

            // Also mount standalone live & archived rows wired to explicit callbacks so
            // we directly observe both `JobRowView.refreshCachedState` and
            // `RecentJobRow.refreshAvailability` synchronous callback transactions.
            ForEach(viewModel.jobs) { job in
                JobRowView(
                    job: job,
                    viewModel: viewModel,
                    isLogExpanded: .constant(false),
                    onOutputAvailabilityResolved: onAvailabilityEvent
                )
            }

            ForEach(viewModel.recentJobs) { summary in
                RecentJobRow(
                    summary: summary,
                    viewModel: viewModel,
                    isDiagnosticsExpanded: .constant(false),
                    onOutputAvailabilityResolved: onAvailabilityEvent
                )
            }
        }
        .transaction { transaction in
            recorder.entries.append(
                .init(
                    animation: transaction.animation,
                    disablesAnimations: transaction.disablesAnimations
                )
            )
        }
    }
}

@MainActor
final class MainWindowMotionTests: XCTestCase {
    // MARK: - AC-UIM-01: AppMotion Accessibility Gateways

    func testAppMotionResolvedReturnsNilOnlyWhenReduceMotionIsEnabled() {
        let tokens: [Animation] = [
            AppMotion.snappy,
            AppMotion.layout,
            AppMotion.celebrate,
            AppMotion.highlightSettle,
            AppMotion.progressGlide,
            AppMotion.press
        ]

        for token in tokens {
            XCTAssertNil(AppMotion.resolved(token, reduceMotion: true))
            XCTAssertEqual(AppMotion.resolved(token, reduceMotion: false), token)
        }
    }

    func testAppMotionPerformExecutesUpdatesSynchronouslyOnceInBothModes() async throws {
        let state = TransitionHarnessState()
        let recorder = TransactionRecorder()
        let hosting = NSHostingView(rootView: TransactionProbeView(state: state, recorder: recorder))
        let window = mountHostingView(hosting, size: NSSize(width: 120, height: 40))
        defer { closeHostingWindow(window) }
        try await settleHostingView(hosting, minimumMilliseconds: 100)
        recorder.clear()

        var reducedCounter = 0
        AppMotion.perform(AppMotion.snappy, reduceMotion: true) {
            reducedCounter += 1
            state.step += 1
        }
        XCTAssertEqual(reducedCounter, 1)
        XCTAssertEqual(state.step, 1)
        try await settleHostingView(hosting, until: { !recorder.entries.isEmpty })
        XCTAssertEqual(recorder.renderedSteps, [1], "Capture the rendered state mutation, not a layout-only pass")
        XCTAssertFalse(recorder.entries.isEmpty)
        XCTAssertTrue(recorder.entries.allSatisfy { $0.animation == nil })

        recorder.clear()
        var animatedCounter = 0
        AppMotion.perform(AppMotion.layout, reduceMotion: false) {
            animatedCounter += 1
            state.step += 1
        }
        XCTAssertEqual(animatedCounter, 1)
        XCTAssertEqual(state.step, 2)
        try await settleHostingView(hosting, minimumMilliseconds: 450, until: { !recorder.entries.isEmpty })
        XCTAssertEqual(recorder.renderedSteps, [2])
        XCTAssertTrue(recorder.entries.contains { $0.animation == AppMotion.layout })

        recorder.clear()
        AppMotion.performWithoutAnimation {
            state.step += 1
        }
        try await settleHostingView(hosting, until: { !recorder.entries.isEmpty })
        XCTAssertEqual(recorder.renderedSteps, [3])
        XCTAssertFalse(recorder.entries.isEmpty)
        XCTAssertTrue(
            recorder.entries.allSatisfy { $0.disablesAnimations && $0.animation == nil },
            "performWithoutAnimation must propagate disablesAnimations == true and nil animation to the rendered mutation: \(recorder.entries)"
        )
    }

    func testAppMotionTransitionSelectsOpacityFallbackUnderReduceMotionAndRendersBothPaths() async throws {
        XCTAssertEqual(AppMotion.transitionDisposition(reduceMotion: true), .opacityOnly)
        XCTAssertEqual(AppMotion.transitionDisposition(reduceMotion: false), .spatial)

        let activeModifier = AppBlurScaleModifier.active(radius: 5, scale: 0.98, yOffset: -4)
        XCTAssertEqual(activeModifier.blurRadius, 5)
        XCTAssertEqual(activeModifier.scale, 0.98)
        XCTAssertEqual(activeModifier.opacity, 0)
        XCTAssertEqual(activeModifier.yOffset, -4)
        XCTAssertEqual(
            AppBlurScaleModifier.identity,
            AppBlurScaleModifier(blurRadius: 0, scale: 1, opacity: 1, yOffset: 0)
        )

        for reduceMotion in [false, true] {
            let state = TransitionHarnessState()
            let hosting = NSHostingView(
                rootView: TransitionHarnessView(state: state, reduceMotion: reduceMotion)
            )
            let window = mountHostingView(hosting, size: NSSize(width: 240, height: 80))
            defer { closeHostingWindow(window) }
            try await settleHostingView(hosting, minimumMilliseconds: 100)
            let collapsedHeight = hosting.fittingSize.height

            AppMotion.perform(AppMotion.snappy, reduceMotion: reduceMotion) {
                state.isVisible = true
            }
            try await settleHostingView(hosting, minimumMilliseconds: 450, until: {
                hosting.fittingSize.height > collapsedHeight
            })
            let expandedHeight = hosting.fittingSize.height
            XCTAssertGreaterThan(expandedHeight, collapsedHeight)

            AppMotion.perform(AppMotion.snappy, reduceMotion: reduceMotion) {
                state.isVisible = false
            }
            try await settleHostingView(hosting, minimumMilliseconds: 450, until: {
                abs(hosting.fittingSize.height - collapsedHeight) < 0.5
            })
            XCTAssertLessThanOrEqual(hosting.fittingSize.height, expandedHeight)
            XCTAssertEqual(hosting.fittingSize.height, collapsedHeight, accuracy: 0.5)
        }
    }

    // MARK: - AC-UIM-02 / 08: Persistent NSHostingView Mode Morphing, Cross-Section Glide & Settings Shake

    func testPersistentComposerAndMainViewTransitionsMaintainLayoutContracts() async throws {
        let root = try TestSupport.makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }

        let (model, snapshot) = try await makeIsolatedViewModel(root: root)

        // 1. Persistently mounted ComposerView: .hero -> .standard -> .compact
        let composerHosting = NSHostingView(
            rootView: ComposerView(viewModel: model, isDropTargeted: false)
                .frame(width: 852)
        )
        let composerWindow = mountHostingView(composerHosting, size: NSSize(width: 852, height: 340))
        defer { closeHostingWindow(composerWindow) }
        try await settleHostingView(composerHosting, minimumMilliseconds: 100)

        XCTAssertEqual(
            DropZoneView.resolveMode(
                hasQueuedOrActiveWork: model.hasQueuedJobs || model.hasActiveJob,
                hasAnyHistory: !(model.jobs.isEmpty && model.recentJobs.isEmpty)
            ),
            .hero
        )
        let heroSize = composerHosting.fittingSize
        XCTAssertGreaterThan(heroSize.width, 0)
        XCTAssertGreaterThan(heroSize.height, 0)

        let sourceHistory = root.appendingPathComponent("history-seed.m4a")
        let outputHistory = root.appendingPathComponent("history-seed_逐字稿.txt")
        try Data("synthetic-audio".utf8).write(to: sourceHistory)
        try Data("synthetic-transcript".utf8).write(to: outputHistory)

        var historyJob = TranscriptionJob(
            sourcePath: sourceHistory.path,
            snapshot: snapshot,
            stage: .completed
        )
        historyJob.startedAt = Date().addingTimeInterval(-120)
        historyJob.completedAt = Date().addingTimeInterval(-40)
        historyJob.outputPath = outputHistory.path
        historyJob.outputCompleteness = .complete

        model.installSnapshotFixture(jobs: [historyJob], activeJobID: nil)
        try await settleHostingView(composerHosting, minimumMilliseconds: 450, until: {
            composerHosting.fittingSize.height < heroSize.height
        })
        XCTAssertEqual(
            DropZoneView.resolveMode(
                hasQueuedOrActiveWork: model.hasQueuedJobs || model.hasActiveJob,
                hasAnyHistory: !(model.jobs.isEmpty && model.recentJobs.isEmpty)
            ),
            .standard
        )
        let standardSize = composerHosting.fittingSize
        XCTAssertGreaterThan(standardSize.width, 0)
        XCTAssertGreaterThan(standardSize.height, 0)
        XCTAssertLessThanOrEqual(
            standardSize.height,
            150,
            "Standard mode ComposerView stationary fittingSize.height must stay <= 150pt"
        )
        XCTAssertLessThan(standardSize.height, heroSize.height)

        let sourceTracked = root.appendingPathComponent("interview-a.m4a")
        let outputTracked = root.appendingPathComponent("interview-a_逐字稿.txt")
        try Data("synthetic-audio-a".utf8).write(to: sourceTracked)
        try Data("synthetic-transcript-a".utf8).write(to: outputTracked)

        var trackedJob = TranscriptionJob(
            sourcePath: sourceTracked.path,
            snapshot: snapshot,
            stage: .queued
        )
        model.installSnapshotFixture(jobs: [trackedJob, historyJob], activeJobID: nil)
        try await settleHostingView(composerHosting, minimumMilliseconds: 450)
        XCTAssertEqual(
            DropZoneView.resolveMode(
                hasQueuedOrActiveWork: model.hasQueuedJobs || model.hasActiveJob,
                hasAnyHistory: !(model.jobs.isEmpty && model.recentJobs.isEmpty)
            ),
            .compact
        )
        let compactSize = composerHosting.fittingSize
        XCTAssertGreaterThan(compactSize.width, 0)
        XCTAssertGreaterThan(compactSize.height, 0)

        // 2. Persistently mounted MainView driving the SAME job UUID across queued -> active -> completed
        let mainHosting = NSHostingView(rootView: MainView(viewModel: model))
        let window = mountHostingView(mainHosting, size: NSSize(width: 900, height: 780))
        defer { closeHostingWindow(window) }
        try await settleHostingView(mainHosting, minimumMilliseconds: 100)
        XCTAssertGreaterThan(mainHosting.fittingSize.height, 0)
        XCTAssertEqual(JobListView.makeStructureSignature(for: model).queuedIDs, [trackedJob.id])

        // queued -> active (same UUID)
        trackedJob.stage = .transcribing
        trackedJob.startedAt = Date().addingTimeInterval(-15)
        trackedJob.progressUnit = "waiting|1|3"
        trackedJob.logLines = ["正在轉錄第 1/3 段…"]
        model.installSnapshotFixture(jobs: [trackedJob, historyJob], activeJobID: trackedJob.id)
        try await settleHostingView(mainHosting, minimumMilliseconds: 450)
        XCTAssertGreaterThan(mainHosting.fittingSize.height, 0)
        XCTAssertEqual(JobListView.makeStructureSignature(for: model).activeIDs, [trackedJob.id])

        // active -> completed (same UUID)
        trackedJob.stage = .completed
        trackedJob.completedAt = Date()
        trackedJob.outputPath = outputTracked.path
        trackedJob.outputCompleteness = .complete
        model.installSnapshotFixture(jobs: [trackedJob, historyJob], activeJobID: nil)
        try await settleHostingView(mainHosting, minimumMilliseconds: 450)
        XCTAssertGreaterThan(mainHosting.fittingSize.height, 0)
        XCTAssertTrue(JobListView.makeStructureSignature(for: model).primaryFinishedIDs.contains(trackedJob.id))

        await model.stopAllForTermination()
    }

    func testBackendSelectionRowAndSettingsErrorShakeAcrossReduceMotionModes() async throws {
        let root = try TestSupport.makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }

        let (model, _) = try await makeIsolatedViewModel(root: root)

        // 1. Persistently mounted BackendSelectionRow cycling all 3 backends & keeping compact height < 85pt
        let compactRowHosting = NSHostingView(
            rootView: BackendSelectionRow(viewModel: model, compact: true)
                .frame(width: 640)
        )
        compactRowHosting.frame = NSRect(x: 0, y: 0, width: 640, height: 100)
        compactRowHosting.layoutSubtreeIfNeeded()

        for backend in [ASRBackendType.googleAIStudio, .vertexAI, .localQwen, .googleAIStudio] {
            AppMotion.perform(AppMotion.snappy, reduceMotion: false) {
                model.setSetting(\.backendType, to: backend)
            }
            compactRowHosting.layoutSubtreeIfNeeded()
            XCTAssertEqual(model.settings.backendType, backend)
            XCTAssertGreaterThan(compactRowHosting.fittingSize.height, 0)
            XCTAssertLessThan(
                compactRowHosting.fittingSize.height,
                85,
                "Compact BackendSelectionRow height must remain < 85pt for \(backend)"
            )
        }

        // 2. SettingsView failure triggers & appErrorShake layout under both reduceMotion == false and true
        for reduceMotion in [false, true] {
            model.setSetting(\.backendType, to: .googleAIStudio)
            let controller = SettingsConnectionTestController()
            let settingsHosting = NSHostingView(
                rootView: SettingsView(
                    viewModel: model,
                    connectionController: controller,
                    reduceMotionOverride: reduceMotion
                )
                .tint(AppColors.accent)
            )
            settingsHosting.frame = NSRect(x: 0, y: 0, width: 680, height: 580)
            settingsHosting.layoutSubtreeIfNeeded()
            XCTAssertGreaterThan(settingsHosting.fittingSize.width, 0)
            XCTAssertEqual(controller.apiKeyFailureShakeTrigger, 0)
            XCTAssertEqual(controller.vertexFailureShakeTrigger, 0)

            // Immediate validation failure increments AI Studio trigger
            controller.recordImmediateAPIKeyFailure("請先輸入 API Key")
            settingsHosting.layoutSubtreeIfNeeded()
            XCTAssertEqual(controller.apiKeyFailureShakeTrigger, 1)
            XCTAssertEqual(controller.vertexFailureShakeTrigger, 0)

            // Stale generation, cancellation, and success must NOT increment trigger
            let staleToken = UUID()
            let apiKeyContext = ConnectionProbeContext(
                backend: .googleAIStudio, credentialRevision: UUID(), modelID: model.settings.googleAIStudioModelID
            )
            let cancelledToken = controller.apiKeyTestState.begin(context: apiKeyContext)
            XCTAssertFalse(
                controller.completeAPIKeyTest(
                    generation: staleToken,
                    currentContext: apiKeyContext,
                    succeeded: false,
                    message: "過期回應"
                )
            )
            controller.apiKeyTestState.handleCancellation(generation: cancelledToken)
            let successToken = controller.apiKeyTestState.begin(context: apiKeyContext)
            XCTAssertTrue(
                controller.completeAPIKeyTest(
                    generation: successToken,
                    currentContext: apiKeyContext,
                    succeeded: true,
                    message: "連線成功"
                )
            )
            settingsHosting.layoutSubtreeIfNeeded()
            XCTAssertEqual(controller.apiKeyFailureShakeTrigger, 1)

            // Current valid request failure increments AI Studio trigger
            let failedToken = controller.apiKeyTestState.begin(context: apiKeyContext)
            XCTAssertTrue(
                controller.completeAPIKeyTest(
                    generation: failedToken,
                    currentContext: apiKeyContext,
                    succeeded: false,
                    message: "驗證失敗：本機模擬錯誤"
                )
            )
            settingsHosting.layoutSubtreeIfNeeded()
            XCTAssertEqual(controller.apiKeyFailureShakeTrigger, 2)
            XCTAssertEqual(controller.vertexFailureShakeTrigger, 0)

            // Switch to Vertex AI on the same mounted SettingsView and test independent Vertex shake trigger
            AppMotion.perform(AppMotion.snappy, reduceMotion: reduceMotion) {
                model.setSetting(\.backendType, to: .vertexAI)
            }
            settingsHosting.layoutSubtreeIfNeeded()

            let vertexContext = ConnectionProbeContext(
                backend: .vertexAI, credentialRevision: UUID(), modelID: model.settings.vertexAIModelID,
                projectID: "motion-test-project", location: "global", gcloudConfigurationIdentity: "test-config"
            )
            let vertexCancelled = controller.vertexAuthTestState.begin(context: vertexContext)
            XCTAssertFalse(
                controller.completeVertexTest(
                    generation: UUID(),
                    currentContext: vertexContext,
                    succeeded: false,
                    message: "過期 Vertex 回應"
                )
            )
            controller.vertexAuthTestState.handleCancellation(generation: vertexCancelled)
            let vertexSuccess = controller.vertexAuthTestState.begin(context: vertexContext)
            XCTAssertTrue(
                controller.completeVertexTest(
                    generation: vertexSuccess,
                    currentContext: vertexContext,
                    succeeded: true,
                    message: "驗證成功"
                )
            )
            XCTAssertEqual(controller.vertexFailureShakeTrigger, 0)

            let vertexFailed = controller.vertexAuthTestState.begin(context: vertexContext)
            XCTAssertTrue(
                controller.completeVertexTest(
                    generation: vertexFailed,
                    currentContext: vertexContext,
                    succeeded: false,
                    message: "驗證失敗：本機模擬憑證缺失"
                )
            )
            settingsHosting.layoutSubtreeIfNeeded()
            XCTAssertEqual(controller.vertexFailureShakeTrigger, 1)
            XCTAssertEqual(controller.apiKeyFailureShakeTrigger, 2)
            XCTAssertGreaterThan(settingsHosting.fittingSize.width, 0)
        }

        await model.stopAllForTermination()
    }

    // MARK: - AC-UIM-03: QueueActionBar BarMode Truth Table & High-Frequency Stability

    func testQueueActionBarResolveBarModeTruthTableAndLifecycleConditions() async throws {
        XCTAssertEqual(
            QueueActionBar.resolveBarMode(hasActiveJob: false, hasQueuedJobs: false),
            .sleepOnly
        )
        XCTAssertEqual(
            QueueActionBar.resolveBarMode(hasActiveJob: false, hasQueuedJobs: true),
            .queued
        )
        XCTAssertEqual(
            QueueActionBar.resolveBarMode(hasActiveJob: true, hasQueuedJobs: false),
            .active
        )
        XCTAssertEqual(
            QueueActionBar.resolveBarMode(hasActiveJob: true, hasQueuedJobs: true),
            .active
        )

        let root = try TestSupport.makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }

        let (model, snapshot) = try await makeIsolatedViewModel(root: root)

        // Hidden when no queued, active, or sleep notification exists
        XCTAssertFalse(QueueActionBar.shouldShow(for: model))
        XCTAssertEqual(QueueActionBar.resolveBarMode(for: model), .sleepOnly)

        // Queued condition
        let queuedJob = TranscriptionJob(
            sourcePath: root.appendingPathComponent("queue-1.m4a").path,
            snapshot: snapshot,
            stage: .queued
        )
        model.installSnapshotFixture(jobs: [queuedJob], activeJobID: nil)
        XCTAssertTrue(QueueActionBar.shouldShow(for: model))
        XCTAssertEqual(QueueActionBar.resolveBarMode(for: model), .queued)

        // Active condition remains .active across repeated progress updates
        var activeJob = TranscriptionJob(
            sourcePath: root.appendingPathComponent("active-1.m4a").path,
            snapshot: snapshot,
            stage: .transcribing
        )
        activeJob.startedAt = Date().addingTimeInterval(-30)

        for tick in 1...25 {
            activeJob.progressCurrent = Double(tick * 4)
            activeJob.progressTotal = 100
            activeJob.progressUnit = "waiting|\((tick % 3) + 1)|3"
            activeJob.logLines.append("進度更新 \(tick)")
            model.installSnapshotFixture(jobs: [activeJob, queuedJob], activeJobID: activeJob.id)
            XCTAssertTrue(QueueActionBar.shouldShow(for: model))
            XCTAssertEqual(QueueActionBar.resolveBarMode(for: model), .active)
        }

        // Pure sleepOnly condition (countdown active while no queued/active jobs remain)
        var finishedOne = activeJob
        finishedOne.stage = .completed
        finishedOne.completedAt = Date()
        finishedOne.outputCompleteness = .complete

        var finishedTwo = queuedJob
        finishedTwo.startedAt = Date().addingTimeInterval(-10)
        finishedTwo.stage = .completed
        finishedTwo.completedAt = Date()
        finishedTwo.outputCompleteness = .complete

        model.queueSleep.prepare = { true }
        model.queueSleep.setEnabled(true, jobs: [activeJob, queuedJob])
        model.installSnapshotFixture(jobs: [finishedOne, finishedTwo], activeJobID: nil)
        model.queueSleep.refresh(jobs: [finishedOne, finishedTwo], blocked: false)

        try await TestSupport.eventually { model.queueSleep.countdownUntil != nil }
        XCTAssertTrue(QueueActionBar.shouldShow(for: model))
        XCTAssertEqual(QueueActionBar.resolveBarMode(for: model), .sleepOnly)

        // Immediately cancel sleep countdown so no system sleep is ever requested
        model.setSleepAfterCompletion(false)
        XCTAssertFalse(QueueActionBar.shouldShow(for: model))

        await model.stopAllForTermination()
    }

    func testQueueActionBarSleepCheckboxHitTestAndObservation() async throws {
        _ = NSApplication.shared

        let root = try TestSupport.makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }

        let (model, snapshot) = try await makeIsolatedViewModel(root: root)

        let queuedJob = TranscriptionJob(
            sourcePath: root.appendingPathComponent("interview-a.m4a").path,
            snapshot: snapshot,
            stage: .queued
        )
        model.installSnapshotFixture(jobs: [queuedJob], activeJobID: nil)

        func renderPatch(in hosting: NSHostingView<MainView>, rect: NSRect) throws -> Data {
            let rep = try XCTUnwrap(hosting.bitmapImageRepForCachingDisplay(in: rect))
            hosting.cacheDisplay(in: rect, to: rep)
            return try XCTUnwrap(rep.representation(using: .png, properties: [:]))
        }

        func findCheckboxButtons(in view: NSView) -> [NSButton] {
            var results: [NSButton] = []
            if let button = view as? NSButton,
               !(view is NSPopUpButton),
               String(describing: type(of: view)).contains("FocusRingNSButton")
            {
                results.append(button)
            }
            for sub in view.subviews {
                results.append(contentsOf: findCheckboxButtons(in: sub))
            }
            return results
        }

        let windowRect = NSRect(x: -16_000, y: -16_000, width: 900, height: 780)
        let window = NSWindow(
            contentRect: windowRect,
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        window.isReleasedWhenClosed = false
        window.alphaValue = 0
        window.ignoresMouseEvents = true
        window.animationBehavior = .none
        let mainHosting = NSHostingView(rootView: MainView(viewModel: model))
        mainHosting.frame = NSRect(origin: .zero, size: windowRect.size)
        window.contentView = mainHosting
        mainHosting.layoutSubtreeIfNeeded()
        try await settleRunLoop(milliseconds: 120)
        mainHosting.layoutSubtreeIfNeeded()

        let checkbox = try XCTUnwrap(findCheckboxButtons(in: mainHosting).first)
        let checkboxRectInHosting = checkbox.convert(checkbox.bounds, to: mainHosting).insetBy(dx: -2, dy: -2)
        let pngUnchecked = try renderPatch(in: mainHosting, rect: checkboxRectInHosting)

        // Mutate ONLY queueSleep via setSleepAfterCompletion(true) while MainView remains mounted
        model.setSleepAfterCompletion(true)
        try await settleRunLoop(milliseconds: 120)
        mainHosting.layoutSubtreeIfNeeded()
        let pngChecked = try renderPatch(in: mainHosting, rect: checkboxRectInHosting)
        XCTAssertNotEqual(
            pngUnchecked,
            pngChecked,
            "Persistently mounted MainView must re-render QueueActionBar checkbox pixels when setSleepAfterCompletion(true) is invoked"
        )

        // Disarm sleep -> pixels return to unchecked state
        model.setSleepAfterCompletion(false)
        try await settleRunLoop(milliseconds: 120)
        mainHosting.layoutSubtreeIfNeeded()
        let pngReverted = try renderPatch(in: mainHosting, rect: checkboxRectInHosting)
        XCTAssertNotEqual(pngChecked, pngReverted)

        // Re-arm and complete all work so QueueActionBar transitions to .sleepOnly countdown banner
        model.setSleepAfterCompletion(true)
        var finishedJob = queuedJob
        finishedJob.startedAt = Date().addingTimeInterval(-10)
        finishedJob.stage = .completed
        finishedJob.completedAt = Date()
        finishedJob.outputCompleteness = .complete
        model.queueSleep.prepare = { true }
        model.installSnapshotFixture(jobs: [finishedJob], activeJobID: nil)
        model.queueSleep.refresh(jobs: [finishedJob], blocked: false)
        try await TestSupport.eventually { model.queueSleep.countdownUntil != nil }
        try await settleRunLoop(milliseconds: 200)
        mainHosting.layoutSubtreeIfNeeded()

        let bottomBarRectInHosting = NSRect(x: 0, y: 720, width: 900, height: 60)
        let pngWithCountdownBanner = try renderPatch(in: mainHosting, rect: bottomBarRectInHosting)

        // Cancel sleep while no queued/active jobs remain -> MainView must observe queueSleep and hide QueueActionBar
        model.setSleepAfterCompletion(false)
        try await settleRunLoop(milliseconds: 450)
        mainHosting.layoutSubtreeIfNeeded()
        let pngAfterCountdownDismissed = try renderPatch(in: mainHosting, rect: bottomBarRectInHosting)
        XCTAssertNotEqual(
            pngWithCountdownBanner,
            pngAfterCountdownDismissed,
            "Persistently mounted MainView must dismiss .sleepOnly QueueActionBar when sleep countdown is cancelled"
        )

        window.contentView = nil
        window.close()
        await model.stopAllForTermination()
    }

    // MARK: - AC-UIM-04: ListStructureSignature High-Frequency Isolation (50 Ticks)

    func testListStructureSignatureIgnores50HighFrequencyUpdatesAndDetectsStructuralChanges() async throws {
        let root = try TestSupport.makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }

        let (model, snapshot) = try await makeIsolatedViewModel(root: root)

        var activeJob = TranscriptionJob(
            sourcePath: root.appendingPathComponent("interview-a.m4a").path,
            snapshot: snapshot,
            stage: .transcribing
        )
        activeJob.startedAt = Date().addingTimeInterval(-45)
        activeJob.progressCurrent = 0
        activeJob.progressTotal = 100
        activeJob.progressUnit = "preparing|1|4"

        let queuedOne = TranscriptionJob(
            sourcePath: root.appendingPathComponent("queue-1.m4a").path,
            snapshot: snapshot,
            stage: .queued
        )

        var completedSeed = TranscriptionJob(
            sourcePath: root.appendingPathComponent("done-0.m4a").path,
            snapshot: snapshot,
            stage: .completed
        )
        completedSeed.startedAt = Date().addingTimeInterval(-300)
        completedSeed.completedAt = Date().addingTimeInterval(-200)
        completedSeed.outputPath = root.appendingPathComponent("done-0_逐字稿.txt").path
        completedSeed.outputCompleteness = .complete

        model.installSnapshotFixture(jobs: [activeJob, queuedOne, completedSeed], activeJobID: activeJob.id)
        let baselineSignature = JobListView.makeStructureSignature(for: model)

        for step in 1...50 {
            activeJob.progressCurrent = Double(step * 2)
            activeJob.progressUnit = "waiting|\((step % 4) + 1)|4"
            activeJob.logLines.append("正在處理第 \(step) 個片段狀態摘要…")
            model.installSnapshotFixture(jobs: [activeJob, queuedOne, completedSeed], activeJobID: activeJob.id)

            let updatedSignature = JobListView.makeStructureSignature(for: model)
            XCTAssertEqual(
                updatedSignature,
                baselineSignature,
                "High-frequency update #\(step) must not alter ListStructureSignature"
            )
        }

        // Structural change 1: Enqueue a new job
        let queuedTwo = TranscriptionJob(
            sourcePath: root.appendingPathComponent("queue-2.m4a").path,
            snapshot: snapshot,
            stage: .queued
        )
        model.installSnapshotFixture(
            jobs: [activeJob, queuedOne, queuedTwo, completedSeed],
            activeJobID: activeJob.id
        )
        let afterEnqueueSignature = JobListView.makeStructureSignature(for: model)
        XCTAssertNotEqual(afterEnqueueSignature, baselineSignature)
        XCTAssertEqual(afterEnqueueSignature.queuedIDs, [queuedOne.id, queuedTwo.id])

        // Structural change 2: Complete activeJob and promote queuedOne to active
        activeJob.stage = .completed
        activeJob.completedAt = Date().addingTimeInterval(-2)
        activeJob.outputPath = root.appendingPathComponent("interview-a_逐字稿.txt").path
        activeJob.outputCompleteness = .complete

        var promotedActive = queuedOne
        promotedActive.stage = .transcribing
        promotedActive.startedAt = Date().addingTimeInterval(-1)
        model.installSnapshotFixture(
            jobs: [activeJob, promotedActive, queuedTwo, completedSeed],
            activeJobID: promotedActive.id
        )
        let afterPromoteSignature = JobListView.makeStructureSignature(for: model)
        XCTAssertNotEqual(afterPromoteSignature, afterEnqueueSignature)
        XCTAssertEqual(afterPromoteSignature.activeIDs, [promotedActive.id])
        XCTAssertEqual(afterPromoteSignature.queuedIDs, [queuedTwo.id])

        // Structural change 3: Complete promotedActive
        promotedActive.stage = .completed
        promotedActive.completedAt = Date()
        promotedActive.outputPath = root.appendingPathComponent("queue-1_逐字稿.txt").path
        promotedActive.outputCompleteness = .complete
        model.installSnapshotFixture(
            jobs: [activeJob, promotedActive, queuedTwo, completedSeed],
            activeJobID: nil
        )
        let afterCompleteSignature = JobListView.makeStructureSignature(for: model)
        XCTAssertNotEqual(afterCompleteSignature, afterPromoteSignature)
        XCTAssertTrue(afterCompleteSignature.activeIDs.isEmpty)
        XCTAssertEqual(afterCompleteSignature.primaryCompletedID, promotedActive.id)

        await model.stopAllForTermination()
    }

    // MARK: - Disk Writeback Regression: Disabled-Animation Transaction & Primary Promotion

    func testDiskWritebackPromotesNextAvailableRowWithoutAnimationForLiveAndArchivedRows() async throws {
        let root = try TestSupport.makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }

        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let paths = ApplicationPaths(root: root.appendingPathComponent("Support", isDirectory: true))
        let isolatedTemp = root.appendingPathComponent("SysTemp", isDirectory: true)
        try paths.createDirectories()
        try FileManager.default.createDirectory(at: isolatedTemp, withIntermediateDirectories: true)

        let now = Date()
        let snapshot = makeSyntheticSnapshot(outputDirectory: root.path)

        // Live newest completed job with MISSING output
        var liveNewestMissing = TranscriptionJob(
            sourcePath: root.appendingPathComponent("seminar-c.m4a").path,
            snapshot: snapshot,
            stage: .completed
        )
        liveNewestMissing.startedAt = now.addingTimeInterval(-120)
        liveNewestMissing.completedAt = now.addingTimeInterval(-20)
        liveNewestMissing.outputPath = root.appendingPathComponent("seminar-c_逐字稿.txt").path
        liveNewestMissing.outputCompleteness = .complete

        // Live next completed job with AVAILABLE output (should immediately promote to primary)
        let liveSourceA = root.appendingPathComponent("interview-a.m4a")
        let liveOutputA = root.appendingPathComponent("interview-a_逐字稿.txt")
        try Data("synthetic-audio-a".utf8).write(to: liveSourceA)
        try Data("synthetic-transcript-a".utf8).write(to: liveOutputA)

        var liveNextAvailable = TranscriptionJob(
            sourcePath: liveSourceA.path,
            snapshot: snapshot,
            stage: .completed
        )
        liveNextAvailable.startedAt = now.addingTimeInterval(-300)
        liveNextAvailable.completedAt = now.addingTimeInterval(-60)
        liveNextAvailable.outputPath = liveOutputA.path
        liveNextAvailable.outputCompleteness = .complete

        // Archived newest completed summary with MISSING output
        let archivedNewestMissing = RecentJobSummary(
            id: UUID(),
            sourcePath: root.appendingPathComponent("archive-missing.m4a").path,
            outputPath: root.appendingPathComponent("archive-missing_逐字稿.txt").path,
            stage: .completed,
            startedAt: now.addingTimeInterval(-500),
            completedAt: now.addingTimeInterval(-400),
            modelID: "gemini-4-carbon",
            glossaryName: nil,
            backendType: .googleAIStudio,
            outputCompleteness: .complete
        )

        // Archived next completed summary with AVAILABLE output
        let archivedSourceB = root.appendingPathComponent("archive-available.m4a")
        let archivedOutputB = root.appendingPathComponent("archive-available_逐字稿.txt")
        try Data("synthetic-audio-b".utf8).write(to: archivedSourceB)
        try Data("synthetic-transcript-b".utf8).write(to: archivedOutputB)
        let archivedNextAvailable = RecentJobSummary(
            id: UUID(),
            sourcePath: archivedSourceB.path,
            outputPath: archivedOutputB.path,
            stage: .completed,
            startedAt: now.addingTimeInterval(-800),
            completedAt: now.addingTimeInterval(-700),
            modelID: "gemini-4-carbon",
            glossaryName: nil,
            backendType: .googleAIStudio,
            outputCompleteness: .complete
        )

        try JobPersistenceStore(ledgerURL: paths.jobLedger, recentURL: paths.recentJobs).write(
            .init(
                revision: 1,
                jobs: [liveNewestMissing, liveNextAvailable],
                recentJobs: [
                    RecentJobSummary(job: liveNewestMissing),
                    RecentJobSummary(job: liveNextAvailable),
                    archivedNewestMissing,
                    archivedNextAvailable
                ],
                recentHistoryLimit: 20
            )
        )

        let model = AppViewModel(
            paths: paths,
            systemTempRoot: isolatedTemp,
            credentialStore: MotionTestCredentialStore()
        )
        await model.waitForCredentialLoading()
        try await TestSupport.eventually {
            !model.isRecoveryScanRunning && model.recoveryScanReport != nil
        }

        let recorder = TransactionRecorder()
        var availabilityByID: [UUID: Bool] = [:]
        var callbackDisablesAnimationsFlags: [UUID: Bool] = [:]
        var actionDescriptors: [UUID: CompletedRowActionDescriptor] = [:]

        let rect = NSRect(x: 0, y: 0, width: 900, height: 900)
        let window = NSWindow(
            contentRect: NSRect(origin: NSPoint(x: -16_000, y: -16_000), size: rect.size),
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        window.isReleasedWhenClosed = false
        window.alphaValue = 0
        window.ignoresMouseEvents = true
        window.animationBehavior = .none
        let hosting = NSHostingView(
            rootView: DiskWritebackHarnessView(
                viewModel: model,
                recorder: recorder,
                onAvailabilityEvent: { id, isAvailable in
                    availabilityByID[id] = isAvailable
                    callbackDisablesAnimationsFlags[id] = AppMotion.withoutAnimationDepth > 0
                },
                onActionDescriptorsChanged: { updated in
                    actionDescriptors = updated
                }
            )
        )
        hosting.frame = rect
        window.contentView = hosting
        hosting.layoutSubtreeIfNeeded()

        // Clear initial mount render entries so we strictly audit the asynchronous disk writeback transactions.
        recorder.clear()

        try await TestSupport.eventually {
            hosting.layoutSubtreeIfNeeded()
            return availabilityByID[liveNewestMissing.id] == false
                && availabilityByID[liveNextAvailable.id] == true
                && availabilityByID[archivedNewestMissing.id] == false
                && availabilityByID[archivedNextAvailable.id] == true
                && actionDescriptors[liveNextAvailable.id]?.usesProminentOpenButton == true
        }
        hosting.layoutSubtreeIfNeeded()

        // 1. Both live (`JobRowView.refreshCachedState`) and archived (`RecentJobRow.refreshAvailability`)
        //    callbacks reported accurate disk availability inside `performWithoutAnimation`.
        XCTAssertEqual(availabilityByID[liveNewestMissing.id], false)
        XCTAssertEqual(availabilityByID[liveNextAvailable.id], true)
        XCTAssertEqual(availabilityByID[archivedNewestMissing.id], false)
        XCTAssertEqual(availabilityByID[archivedNextAvailable.id], true)
        XCTAssertEqual(callbackDisablesAnimationsFlags[liveNewestMissing.id], true)
        XCTAssertEqual(callbackDisablesAnimationsFlags[liveNextAvailable.id], true)
        XCTAssertEqual(callbackDisablesAnimationsFlags[archivedNewestMissing.id], true)
        XCTAssertEqual(callbackDisablesAnimationsFlags[archivedNextAvailable.id], true)

        // 2. Formal primary resolution immediately promotes the next available row in both live+archived
        //    and archived-only candidate sets.
        let resolvedMissingSet = Set(availabilityByID.filter { !$0.value }.map(\.key))
        XCTAssertEqual(
            JobListView.makeStructureSignature(for: model, missingOutputIDs: resolvedMissingSet).primaryCompletedID,
            liveNextAvailable.id
        )
        XCTAssertEqual(
            JobListView.resolvePrimaryCompletedID(
                candidates: [
                    (id: archivedNewestMissing.id, isSeamlessCompleted: true),
                    (id: archivedNextAvailable.id, isSeamlessCompleted: true)
                ],
                missingOutputIDs: resolvedMissingSet
            ),
            archivedNextAvailable.id
        )

        // 3. Hosted `JobListView` updated row button states immediately:
        //    - Newest missing-output rows switched to unavailable badge and hid/disabled open button
        //    - Promoted next-available live row enabled & promoted its "打開文字檔" button to prominent primary CTA
        XCTAssertEqual(
            actionDescriptors[liveNewestMissing.id],
            CompletedRowActionDescriptor(
                showsUnavailableBadge: true,
                revealsSecondaryActions: false,
                usesProminentOpenButton: false,
                isOpenButtonEnabled: false
            )
        )
        XCTAssertEqual(
            actionDescriptors[liveNextAvailable.id],
            CompletedRowActionDescriptor(
                showsUnavailableBadge: false,
                revealsSecondaryActions: true,
                usesProminentOpenButton: true,
                isOpenButtonEnabled: true
            )
        )
        XCTAssertEqual(
            actionDescriptors[archivedNewestMissing.id],
            CompletedRowActionDescriptor(
                showsUnavailableBadge: true,
                revealsSecondaryActions: false,
                usesProminentOpenButton: false,
                isOpenButtonEnabled: false
            )
        )
        XCTAssertEqual(
            actionDescriptors[archivedNextAvailable.id]?.isOpenButtonEnabled,
            true
        )

        // 4. Every SwiftUI transaction recorded during asynchronous disk writebacks had no animation,
        //    and disk-writeback transactions carried disablesAnimations == true.
        XCTAssertFalse(
            recorder.entries.isEmpty,
            "Expected to capture SwiftUI view transactions emitted during disk writeback"
        )
        XCTAssertTrue(
            recorder.entries.allSatisfy { $0.animation == nil },
            "No disk writeback transaction may carry an active animation: \(recorder.entries)"
        )
        XCTAssertTrue(
            recorder.entries.contains(where: \.disablesAnimations),
            "Disk writeback transactions must propagate disablesAnimations == true: \(recorder.entries)"
        )

        window.contentView = nil
        window.close()
        await model.stopAllForTermination()
    }

    // MARK: - AC-UIM-09: Static Source Audit for `.animation(..., value:)` & Legacy Curves

    func testAllAnimationModifiersInRecordToTextAppSpecifyExplicitValueArgument() throws {
        let packageRoot = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let appRoot = packageRoot.appendingPathComponent("Sources/RecordToTextApp", isDirectory: true)

        let enumerator = try XCTUnwrap(
            FileManager.default.enumerator(
                at: appRoot,
                includingPropertiesForKeys: [.isRegularFileKey]
            )
        )

        var swiftFiles: [URL] = []
        for case let fileURL as URL in enumerator where fileURL.pathExtension == "swift" {
            swiftFiles.append(fileURL)
        }
        swiftFiles.sort { $0.path < $1.path }
        XCTAssertFalse(swiftFiles.isEmpty, "Expected Swift source files under Sources/RecordToTextApp")

        var totalAnimationCalls = 0
        var violations: [String] = []

        for fileURL in swiftFiles {
            let rawSource = try String(contentsOf: fileURL, encoding: .utf8)
            let stripped = Self.stripCommentsAndStringLiterals(from: rawSource)
            let relativePath = fileURL.path.replacingOccurrences(of: packageRoot.path + "/", with: "")

            let calls = Self.extractDotAnimationCalls(from: stripped)
            totalAnimationCalls += calls.count

            for call in calls where !call.hasTopLevelValueLabel {
                violations.append("\(relativePath):\(call.line): `.animation(...)` missing top-level `value:` argument")
            }

            // Every curve belongs in AppMotion; progress has no decorative repeating glow.
            for legacy in [".easeOut(", ".easeInOut(", ".easeIn("] where stripped.contains(legacy) {
                violations.append("\(relativePath): unexpected legacy curve `\(legacy)`")
            }
        }

        XCTAssertGreaterThan(totalAnimationCalls, 0, "Scanner must locate `.animation(...)` calls in RecordToTextApp")
        XCTAssertTrue(violations.isEmpty, "Animation contract violations:\n" + violations.joined(separator: "\n"))
    }

    // MARK: - Helpers

    private func makeSyntheticSnapshot(outputDirectory: String) -> JobSnapshot {
        JobSnapshot(
            modelID: ASRModelDescriptor.appleSiliconDefault.id,
            glossaryID: nil,
            glossaryName: "技術詞庫",
            terms: ["CoWoS"],
            prompt: "CoWoS",
            outputLocationMode: .fixedDirectory,
            outputDirectory: outputDirectory,
            keepRawTranscript: false,
            backendType: .googleAIStudio,
            googleAIStudioModelID: "gemini-4-carbon"
        )
    }

    private func makeIsolatedViewModel(root: URL) async throws -> (AppViewModel, JobSnapshot) {
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let paths = ApplicationPaths(root: root.appendingPathComponent("Support", isDirectory: true))
        let isolatedTemp = root.appendingPathComponent("SysTemp", isDirectory: true)
        try paths.createDirectories()
        try FileManager.default.createDirectory(at: isolatedTemp, withIntermediateDirectories: true)

        let model = AppViewModel(
            paths: paths,
            systemTempRoot: isolatedTemp,
            credentialStore: MotionTestCredentialStore()
        )
        await model.waitForCredentialLoading()
        // A mounted MainView must exercise the workspace, not an onboarding sheet
        // or a system notification permission prompt from the fresh test settings.
        model.setSetting(\.showNotificationWhenCompleted, to: false)
        model.completeOnboarding()
        XCTAssertFalse(model.isOnboardingPresented)
        model.selectQuickTranscriptionChoice(.aiStudioGemini4Carbon)
        return (model, makeSyntheticSnapshot(outputDirectory: root.path))
    }

    /// Keep a real AppKit viewport alive while SwiftUI schedules observable-object
    /// invalidations. A bare, off-window hosting view can retain its previous graph
    /// even after layoutSubtreeIfNeeded(), especially for unanimated mutations.
    private func mountHostingView<Content: View>(
        _ hosting: NSHostingView<Content>,
        size: NSSize
    ) -> NSWindow {
        _ = NSApplication.shared
        let rect = NSRect(origin: .zero, size: size)
        let window = NSWindow(
            contentRect: NSRect(origin: NSPoint(x: -16_000, y: -16_000), size: size),
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        window.isReleasedWhenClosed = false
        window.alphaValue = 0
        window.ignoresMouseEvents = true
        window.animationBehavior = .none
        window.collectionBehavior = [.transient, .ignoresCycle]

        // The container owns the fixed viewport. Setting an empty SwiftUI host
        // directly as contentView can project a zero contentMaxSize onto the window.
        let container = NSView(frame: rect)
        hosting.frame = container.bounds
        hosting.autoresizingMask = [.width, .height]
        container.addSubview(hosting)
        window.contentView = container
        window.orderBack(nil)
        container.layoutSubtreeIfNeeded()
        window.displayIfNeeded()
        return window
    }

    private func closeHostingWindow(_ window: NSWindow) {
        window.orderOut(nil)
        window.contentView = nil
        window.close()
    }

    /// Await actual render opportunities and a stationary measured size rather
    /// than measuring the old graph immediately after publishing a new state.
    /// The minimum interval lets removal transitions finish; the deadline reports
    /// a failed update instead of weakening the caller's layout assertions.
    private func settleHostingView<Content: View>(
        _ hosting: NSHostingView<Content>,
        minimumMilliseconds: Int = 0,
        until predicate: () -> Bool = { true },
        file: StaticString = #filePath,
        line: UInt = #line
    ) async throws {
        let window = try XCTUnwrap(hosting.window, "Expected a mounted NSHostingView", file: file, line: line)
        XCTAssertTrue(window.isVisible, "The hosting fixture must participate in window rendering", file: file, line: line)
        let clock = ContinuousClock()
        let start = clock.now
        let readyAfter = start.advanced(by: .milliseconds(max(0, minimumMilliseconds)))
        let deadline = start.advanced(by: .seconds(3))
        var previousSize: NSSize?
        var stableSamples = 0

        while clock.now < deadline {
            // Suspending the MainActor permits SwiftUI/AppKit's queued graph update.
            try await settleRunLoop(milliseconds: 20)
            window.contentView?.layoutSubtreeIfNeeded()
            hosting.layoutSubtreeIfNeeded()
            window.displayIfNeeded()
            let size = hosting.fittingSize
            if size.width.isFinite, size.height.isFinite,
               size == previousSize, clock.now >= readyAfter, predicate() {
                stableSamples += 1
                if stableSamples >= 3 { return }
            } else {
                stableSamples = 0
            }
            previousSize = size
        }

        XCTFail("Mounted SwiftUI content did not settle; last fitting size: \(String(describing: previousSize))", file: file, line: line)
    }

    private func settleRunLoop(milliseconds: Int) async throws {
        try await Task.sleep(for: .milliseconds(max(1, milliseconds)))
        await Task.yield()
    }

    // MARK: - Zero-Dependency Swift Comment/String Stripper & `.animation(...)` Parser

    private struct AnimationCallSite {
        let line: Int
        let hasTopLevelValueLabel: Bool
    }

    /// Replaces comments and string literal contents with spaces while preserving line breaks
    /// and string interpolation expressions `\(...)`.
    private static func stripCommentsAndStringLiterals(from source: String) -> String {
        let chars = Array(source)
        var out = Array<Character>()
        out.reserveCapacity(chars.count)

        var i = 0
        let n = chars.count

        func skipStringLiteral(rawHashes: Int, multiline: Bool) {
            while i < n {
                let c = chars[i]
                if c == "\n" {
                    out.append("\n")
                    i += 1
                    continue
                }
                // Escape or interpolation `\#*(`
                if c == "\\" {
                    var hashes = 0
                    var cursor = i + 1
                    while cursor < n && chars[cursor] == "#" && hashes < rawHashes {
                        hashes += 1
                        cursor += 1
                    }
                    if hashes == rawHashes && cursor < n {
                        if chars[cursor] == "(" {
                            // Keep interpolation expression code intact!
                            for _ in i...cursor {
                                out.append(" ")
                            }
                            i = cursor + 1
                            var parenDepth = 1
                            while i < n && parenDepth > 0 {
                                let ic = chars[i]
                                if ic == "(" {
                                    parenDepth += 1
                                    out.append(ic)
                                    i += 1
                                } else if ic == ")" {
                                    parenDepth -= 1
                                    out.append(parenDepth == 0 ? " " : ")")
                                    i += 1
                                } else if ic == "\"" || ic == "#" || ic == "/" {
                                    // Conservatively copy character inside interpolation
                                    out.append(ic)
                                    i += 1
                                } else {
                                    out.append(ic)
                                    i += 1
                                }
                            }
                            continue
                        } else {
                            // Escaped character
                            out.append(" ")
                            if chars[cursor] == "\n" {
                                out.append("\n")
                            } else {
                                out.append(" ")
                            }
                            for _ in 0..<hashes {
                                out.append(" ")
                            }
                            i = cursor + 1
                            continue
                        }
                    }
                }

                // Closing delimiter
                if multiline {
                    if i + 2 + rawHashes < n,
                       chars[i] == "\"",
                       chars[i + 1] == "\"",
                       chars[i + 2] == "\""
                    {
                        var matchedHashes = true
                        for h in 0..<rawHashes where chars[i + 3 + h] != "#" {
                            matchedHashes = false
                            break
                        }
                        if matchedHashes {
                            for _ in 0..<(3 + rawHashes) {
                                out.append(" ")
                            }
                            i += 3 + rawHashes
                            return
                        }
                    }
                } else if c == "\"" {
                    var matchedHashes = true
                    if i + rawHashes >= n {
                        matchedHashes = false
                    } else {
                        for h in 0..<rawHashes where chars[i + 1 + h] != "#" {
                            matchedHashes = false
                            break
                        }
                    }
                    if matchedHashes {
                        for _ in 0..<(1 + rawHashes) {
                            out.append(" ")
                        }
                        i += 1 + rawHashes
                        return
                    }
                }

                out.append(" ")
                i += 1
            }
        }

        while i < n {
            let c = chars[i]

            // Single-line comment `//`
            if c == "/", i + 1 < n, chars[i + 1] == "/" {
                out.append(" ")
                out.append(" ")
                i += 2
                while i < n && chars[i] != "\n" {
                    out.append(" ")
                    i += 1
                }
                continue
            }

            // Nested multi-line block comment `/* ... */`
            if c == "/", i + 1 < n, chars[i + 1] == "*" {
                out.append(" ")
                out.append(" ")
                i += 2
                var depth = 1
                while i < n && depth > 0 {
                    if chars[i] == "/", i + 1 < n, chars[i + 1] == "*" {
                        depth += 1
                        out.append(" ")
                        out.append(" ")
                        i += 2
                    } else if chars[i] == "*", i + 1 < n, chars[i + 1] == "/" {
                        depth -= 1
                        out.append(" ")
                        out.append(" ")
                        i += 2
                    } else {
                        out.append(chars[i] == "\n" ? "\n" : " ")
                        i += 1
                    }
                }
                continue
            }

            // Raw or standard string literal `#*"...` or `#*"""...`
            if c == "#" || c == "\"" {
                var hashes = 0
                var cursor = i
                while cursor < n && chars[cursor] == "#" {
                    hashes += 1
                    cursor += 1
                }
                if cursor < n && chars[cursor] == "\"" {
                    let isMultiline = (cursor + 2 < n && chars[cursor + 1] == "\"" && chars[cursor + 2] == "\"")
                    let openLen = hashes + (isMultiline ? 3 : 1)
                    for _ in 0..<openLen {
                        out.append(" ")
                    }
                    i += openLen
                    skipStringLiteral(rawHashes: hashes, multiline: isMultiline)
                    continue
                }
            }

            out.append(c)
            i += 1
        }

        return String(out)
    }

    private static func extractDotAnimationCalls(from strippedSource: String) -> [AnimationCallSite] {
        let chars = Array(strippedSource)
        let n = chars.count
        var lineNumbers = Array(repeating: 1, count: n + 1)
        var currentLine = 1
        for idx in 0..<n {
            lineNumbers[idx] = currentLine
            if chars[idx] == "\n" {
                currentLine += 1
            }
        }
        lineNumbers[n] = currentLine

        let target = Array("animation")
        var results: [AnimationCallSite] = []
        var i = 0

        func isIdentifierChar(_ ch: Character) -> Bool {
            ch.isLetter || ch.isNumber || ch == "_"
        }

        while i < n {
            if chars[i] == "." {
                let dotLine = lineNumbers[i]
                var cursor = i + 1
                while cursor < n && chars[cursor].isWhitespace {
                    cursor += 1
                }
                if cursor + target.count <= n,
                   Array(chars[cursor..<(cursor + target.count)]) == target
                {
                    let afterName = cursor + target.count
                    if afterName >= n || !isIdentifierChar(chars[afterName]) {
                        var openParen = afterName
                        while openParen < n && chars[openParen].isWhitespace {
                            openParen += 1
                        }
                        if openParen < n && chars[openParen] == "(" {
                            // Parse balanced parentheses and split top-level arguments at depth == 1
                            var depth = 1
                            var p = openParen + 1
                            var topLevelSegments: [String] = []
                            var currentSegment: [Character] = []

                            while p < n && depth > 0 {
                                let ch = chars[p]
                                if ch == "(" || ch == "[" || ch == "{" {
                                    depth += 1
                                    currentSegment.append(ch)
                                } else if ch == ")" || ch == "]" || ch == "}" {
                                    depth -= 1
                                    if depth == 0 {
                                        topLevelSegments.append(String(currentSegment))
                                        p += 1
                                        break
                                    } else {
                                        currentSegment.append(ch)
                                    }
                                } else if ch == "," && depth == 1 {
                                    topLevelSegments.append(String(currentSegment))
                                    currentSegment.removeAll(keepingCapacity: true)
                                } else {
                                    currentSegment.append(ch)
                                }
                                p += 1
                            }

                            let hasValueArg = topLevelSegments.contains { segment in
                                let trimmed = segment.trimmingCharacters(in: .whitespacesAndNewlines)
                                guard trimmed.hasPrefix("value") else { return false }
                                let rest = trimmed.dropFirst("value".count)
                                    .trimmingCharacters(in: .whitespacesAndNewlines)
                                return rest.hasPrefix(":")
                            }
                            results.append(
                                AnimationCallSite(
                                    line: dotLine,
                                    hasTopLevelValueLabel: hasValueArg
                                )
                            )
                            i = p
                            continue
                        }
                    }
                }
            }
            i += 1
        }

        return results
    }
}
