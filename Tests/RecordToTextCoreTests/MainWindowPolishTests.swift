import AppKit
import SwiftUI
import XCTest
@testable import RecordToTextApp
@testable import RecordToTextCore

private struct PolishTestCredentialStore: GoogleAIStudioCredentialStoring {
    func loadAPIKey() throws -> String? { nil }
    func saveAPIKey(_ apiKey: String?) throws {}
}

@MainActor
final class MainWindowPolishTests: XCTestCase {
    func testDropZoneResolveModeCoversAllFourCombinations() {
        XCTAssertEqual(
            DropZoneView.resolveMode(hasQueuedOrActiveWork: false, hasAnyHistory: false),
            .hero
        )
        XCTAssertEqual(
            DropZoneView.resolveMode(hasQueuedOrActiveWork: false, hasAnyHistory: true),
            .standard
        )
        XCTAssertEqual(
            DropZoneView.resolveMode(hasQueuedOrActiveWork: true, hasAnyHistory: false),
            .compact
        )
        XCTAssertEqual(
            DropZoneView.resolveMode(hasQueuedOrActiveWork: true, hasAnyHistory: true),
            .compact
        )
    }

    func testRowActionVisibilityTruthTable() {
        for isPrimary in [false, true] {
            for isHovered in [false, true] {
                for isFocused in [false, true] {
                    for assistive in [false, true] {
                        let expected = isPrimary || isHovered || isFocused || assistive
                        XCTAssertEqual(
                            RowActionVisibility.revealsSecondaryActions(
                                isPrimary: isPrimary,
                                isHovered: isHovered,
                                isFocused: isFocused,
                                assistiveAccessActive: assistive
                            ),
                            expected,
                            "Mismatch for isPrimary=\(isPrimary), isHovered=\(isHovered), isFocused=\(isFocused), assistive=\(assistive)"
                        )
                    }
                }
            }
        }
    }

    func testResolvePrimaryCompletedIDSkipsMissingAndNonSeamlessRows() {
        let first = UUID()
        let second = UUID()
        let third = UUID()

        // (a) First available seamless row wins.
        XCTAssertEqual(
            JobListView.resolvePrimaryCompletedID(
                candidates: [
                    (id: first, isSeamlessCompleted: true),
                    (id: second, isSeamlessCompleted: true)
                ],
                missingOutputIDs: []
            ),
            first
        )

        // (b) When the newest completed row's output is missing, pick the next available one.
        XCTAssertEqual(
            JobListView.resolvePrimaryCompletedID(
                candidates: [
                    (id: first, isSeamlessCompleted: true),
                    (id: second, isSeamlessCompleted: true)
                ],
                missingOutputIDs: [first]
            ),
            second
        )

        // (c) Skip non-seamless rows (e.g. completed with gaps or failed).
        XCTAssertEqual(
            JobListView.resolvePrimaryCompletedID(
                candidates: [
                    (id: first, isSeamlessCompleted: false),
                    (id: second, isSeamlessCompleted: true)
                ],
                missingOutputIDs: []
            ),
            second
        )

        // (d) Return nil when all seamless rows are missing or none exist.
        XCTAssertNil(
            JobListView.resolvePrimaryCompletedID(
                candidates: [
                    (id: first, isSeamlessCompleted: true),
                    (id: second, isSeamlessCompleted: false),
                    (id: third, isSeamlessCompleted: true)
                ],
                missingOutputIDs: [first, third]
            )
        )
    }

    func testOrganizeMenuTitleAndPausedCount() async throws {
        XCTAssertEqual(
            JobListView.organizeMenuTitle(finishedUnsuccessfulCount: 3, cleanableRecoveryItemCount: 0),
            "整理 · 3 筆未成功"
        )
        XCTAssertEqual(
            JobListView.organizeMenuTitle(finishedUnsuccessfulCount: 0, cleanableRecoveryItemCount: 2),
            "整理 · 2 項暫存"
        )
        XCTAssertEqual(
            JobListView.organizeMenuTitle(finishedUnsuccessfulCount: 0, cleanableRecoveryItemCount: 0),
            "整理"
        )
        XCTAssertEqual(
            JobListView.organizeMenuTitle(finishedUnsuccessfulCount: 1, cleanableRecoveryItemCount: 5),
            "整理 · 1 筆未成功"
        )

        let root = try TestSupport.makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let paths = ApplicationPaths(root: root.appendingPathComponent("Support", isDirectory: true))
        let isolatedTemp = root.appendingPathComponent("SysTemp", isDirectory: true)
        try paths.createDirectories()
        try FileManager.default.createDirectory(at: isolatedTemp, withIntermediateDirectories: true)

        let snapshot = JobSnapshot(
            modelID: ASRModelDescriptor.appleSiliconDefault.id,
            glossaryID: nil,
            glossaryName: nil,
            terms: [],
            prompt: "",
            outputLocationMode: .fixedDirectory,
            outputDirectory: root.path,
            keepRawTranscript: false,
            backendType: .googleAIStudio,
            googleAIStudioModelID: "gemini-4-carbon"
        )

        var interruptedCloud = TranscriptionJob(
            sourcePath: root.appendingPathComponent("paused-cloud.m4a").path,
            snapshot: snapshot,
            stage: .transcribing
        )
        interruptedCloud.startedAt = Date().addingTimeInterval(-120)

        var completed = TranscriptionJob(
            sourcePath: root.appendingPathComponent("done-cloud.m4a").path,
            snapshot: snapshot,
            stage: .completed
        )
        completed.startedAt = Date().addingTimeInterval(-300)
        completed.completedAt = Date().addingTimeInterval(-200)
        completed.outputPath = root.appendingPathComponent("done-cloud_逐字稿.txt").path
        completed.outputCompleteness = .complete

        try JobPersistenceStore(ledgerURL: paths.jobLedger, recentURL: paths.recentJobs).write(
            .init(
                revision: 1,
                jobs: [interruptedCloud, completed],
                recentJobs: [],
                recentHistoryLimit: 20
            )
        )

        let model = AppViewModel(
            paths: paths,
            systemTempRoot: isolatedTemp,
            credentialStore: PolishTestCredentialStore()
        )
        await model.waitForCredentialLoading()

        XCTAssertEqual(model.pausedUnsuccessfulJobCount, 1)
        XCTAssertEqual(model.unsuccessfulJobCount - model.pausedUnsuccessfulJobCount, 0)

        await model.stopAllForTermination()
    }

    func testTerminalRetryActionsMatrix() {
        XCTAssertEqual(
            JobRowView.terminalRetryActions(
                isCloud: true,
                localResumeAvailable: false,
                differsFromCurrentCloud: true,
                includeHeaderPrimary: false
            ),
            [.resendWithCurrentCloud, .resendWithOriginalCloud]
        )
        XCTAssertEqual(
            JobRowView.terminalRetryActions(
                isCloud: true,
                localResumeAvailable: false,
                differsFromCurrentCloud: true,
                includeHeaderPrimary: true
            ),
            [.resendWithCurrentCloud, .resendWithOriginalCloud]
        )
        XCTAssertEqual(
            JobRowView.terminalRetryActions(
                isCloud: true,
                localResumeAvailable: false,
                differsFromCurrentCloud: false,
                includeHeaderPrimary: false
            ),
            [.resendWithOriginalCloud]
        )
        XCTAssertEqual(
            JobRowView.terminalRetryActions(
                isCloud: true,
                localResumeAvailable: false,
                differsFromCurrentCloud: false,
                includeHeaderPrimary: true
            ),
            [.resendWithOriginalCloud]
        )
        XCTAssertEqual(
            JobRowView.terminalRetryActions(
                isCloud: false,
                localResumeAvailable: true,
                differsFromCurrentCloud: false,
                includeHeaderPrimary: false
            ),
            [.restartLocalFromScratch]
        )
        XCTAssertEqual(
            JobRowView.terminalRetryActions(
                isCloud: false,
                localResumeAvailable: true,
                differsFromCurrentCloud: false,
                includeHeaderPrimary: true
            ),
            [.resumeLocalCheckpoint, .restartLocalFromScratch]
        )
        XCTAssertEqual(
            JobRowView.terminalRetryActions(
                isCloud: false,
                localResumeAvailable: false,
                differsFromCurrentCloud: false,
                includeHeaderPrimary: false
            ),
            []
        )
        XCTAssertEqual(
            JobRowView.terminalRetryActions(
                isCloud: false,
                localResumeAvailable: false,
                differsFromCurrentCloud: false,
                includeHeaderPrimary: true
            ),
            [.retryLocal]
        )
    }

    func testSnapshotFixtureKeepsRunningStateForRendering() async throws {
        let root = try TestSupport.makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }

        let model = try await makeQueuedActiveScenarioModel(root: root)
        XCTAssertEqual(model.jobs.first?.stage, .transcribing)
        XCTAssertEqual(model.activeJobID, model.jobs.first?.id)
        XCTAssertTrue(QueueActionBar.shouldShow(for: model))

        await model.stopAllForTermination()
    }

    func testThinkingCapsuleLeadingSymbolTracksLevelAndExists() {
        XCTAssertEqual(ToolbarThinkingMenu.leadingSymbolName(for: .low), "gauge.with.dots.needle.33percent")
        XCTAssertEqual(ToolbarThinkingMenu.leadingSymbolName(for: .medium), "gauge.with.dots.needle.50percent")
        XCTAssertEqual(ToolbarThinkingMenu.leadingSymbolName(for: .high), "gauge.with.dots.needle.67percent")
        XCTAssertEqual(ToolbarThinkingMenu.leadingSymbolName(for: .xhigh), "exclamationmark.triangle.fill")
        for level in GeminiThinkingLevel.allCases {
            let name = ToolbarThinkingMenu.leadingSymbolName(for: level)
            XCTAssertNotNil(
                NSImage(systemSymbolName: name, accessibilityDescription: nil),
                "SF Symbol \(name) must exist on the macOS 14+ runtime"
            )
        }
    }

    func testMainViewRendersPolishedHistoryStatesAtMinimumAndDefaultWindowSizes() async throws {
        let root = try TestSupport.makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }

        let model = try await makeHistoryScenarioModel(root: root)

        let composerHosting = NSHostingView(
            rootView: ComposerView(viewModel: model, isDropTargeted: false)
                .frame(width: 852)
        )
        composerHosting.frame = NSRect(x: 0, y: 0, width: 852, height: 200)
        composerHosting.layoutSubtreeIfNeeded()
        XCTAssertGreaterThan(composerHosting.fittingSize.height, 0)
        XCTAssertLessThanOrEqual(
            composerHosting.fittingSize.height,
            150,
            "Standard mode ComposerView (including chips) should stay compact (<= 150pt)"
        )

        for size in [NSSize(width: 760, height: 680), NSSize(width: 900, height: 780)] {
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
            let hosting = NSHostingView(rootView: MainView(viewModel: model))
            hosting.frame = rect
            window.contentView = hosting
            hosting.layoutSubtreeIfNeeded()
            try await settleAsyncRowChecks(duration: 0.15)
            hosting.layoutSubtreeIfNeeded()

            XCTAssertGreaterThan(hosting.fittingSize.height, 0)

            window.contentView = nil
            window.close()
        }

        await model.stopAllForTermination()
    }

    func testWriteVisualSnapshots() async throws {
        let rawDir = ProcessInfo.processInfo.environment["RECORD_TO_TEXT_UI_SNAPSHOT_DIR"]?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard !rawDir.isEmpty else {
            throw XCTSkip("Set RECORD_TO_TEXT_UI_SNAPSHOT_DIR to export visual snapshots.")
        }

        let outputDir = URL(fileURLWithPath: rawDir, isDirectory: true)
        try FileManager.default.createDirectory(at: outputDir, withIntermediateDirectories: true)

        let root = try TestSupport.makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }

        let emptyModel = try await makeEmptyScenarioModel(
            root: root.appendingPathComponent("empty", isDirectory: true)
        )
        let historyModel = try await makeHistoryScenarioModel(
            root: root.appendingPathComponent("history", isDirectory: true)
        )
        let queuedActiveModel = try await makeQueuedActiveScenarioModel(
            root: root.appendingPathComponent("queued-active", isDirectory: true)
        )
        let pausedModel = try await makePausedScenarioModel(
            root: root.appendingPathComponent("paused", isDirectory: true)
        )

        let scenarios: [(name: String, model: AppViewModel)] = [
            ("empty", emptyModel),
            ("history", historyModel),
            ("queued-active", queuedActiveModel),
            ("paused", pausedModel)
        ]

        let appearances: [(suffix: String, name: NSAppearance.Name, isDark: Bool)] = [
            ("light", .aqua, false),
            ("dark", .darkAqua, true)
        ]

        for scenario in scenarios {
            for variant in appearances {
                let appearance = try XCTUnwrap(NSAppearance(named: variant.name))
                let fileURL = outputDir.appendingPathComponent("\(scenario.name)-\(variant.suffix).png")
                try await writeSnapshotPNG(
                    for: scenario.model,
                    appearance: appearance,
                    isDark: variant.isDark,
                    size: NSSize(width: 900, height: 780),
                    to: fileURL
                )
                let attributes = try FileManager.default.attributesOfItem(atPath: fileURL.path)
                let byteCount = (attributes[.size] as? NSNumber)?.intValue ?? 0
                XCTAssertGreaterThan(byteCount, 0, "Expected non-empty PNG at \(fileURL.path)")
            }
        }

        await emptyModel.stopAllForTermination()
        await historyModel.stopAllForTermination()
        await queuedActiveModel.stopAllForTermination()
        await pausedModel.stopAllForTermination()
    }

    // MARK: - Fixture Builders (Synthetic Names Only)

    private func makeEmptyScenarioModel(root: URL) async throws -> AppViewModel {
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let paths = ApplicationPaths(root: root.appendingPathComponent("Support", isDirectory: true))
        let isolatedTemp = root.appendingPathComponent("SysTemp", isDirectory: true)
        try FileManager.default.createDirectory(at: isolatedTemp, withIntermediateDirectories: true)

        let model = AppViewModel(
            paths: paths,
            systemTempRoot: isolatedTemp,
            credentialStore: PolishTestCredentialStore()
        )
        await model.waitForCredentialLoading()
        model.selectQuickTranscriptionChoice(.aiStudioGemini4Carbon)
        return model
    }

    private func makeHistoryScenarioModel(root: URL) async throws -> AppViewModel {
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let paths = ApplicationPaths(root: root.appendingPathComponent("Support", isDirectory: true))
        let isolatedTemp = root.appendingPathComponent("SysTemp", isDirectory: true)
        try paths.createDirectories()
        try FileManager.default.createDirectory(at: isolatedTemp, withIntermediateDirectories: true)

        let now = Date()
        let snapshot = JobSnapshot(
            modelID: ASRModelDescriptor.appleSiliconDefault.id,
            glossaryID: nil,
            glossaryName: "技術詞庫",
            terms: ["CoWoS", "HBM4"],
            prompt: "CoWoS、HBM4",
            outputLocationMode: .fixedDirectory,
            outputDirectory: root.path,
            keepRawTranscript: false,
            backendType: .googleAIStudio,
            googleAIStudioModelID: "gemini-4-carbon"
        )

        let usageMeta = CloudTranscriptionMetadata(
            requestedModelID: "gemini-4-carbon",
            effectiveModelID: "gemini-4-carbon",
            usage: CloudUsageMetadata(
                promptTokenCount: 74_200,
                candidatesTokenCount: 33_300,
                totalTokenCount: 107_500
            )
        )

        // 1. Completed (both source and output exist) — next available row becomes primary
        let sourceA = root.appendingPathComponent("interview-a.m4a")
        let outputA = root.appendingPathComponent("interview-a_逐字稿.txt")
        try Data("synthetic-audio-a".utf8).write(to: sourceA)
        try Data("synthetic-transcript-a".utf8).write(to: outputA)

        var completedAvailable = TranscriptionJob(
            sourcePath: sourceA.path,
            snapshot: snapshot,
            stage: .completed,
            cloudSegmentMetadata: [usageMeta]
        )
        completedAvailable.startedAt = now.addingTimeInterval(-420)
        completedAvailable.completedAt = now.addingTimeInterval(-60)
        completedAvailable.outputPath = outputA.path
        completedAvailable.outputCompleteness = .complete

        // 2. Completed (source missing, output exists) -> .sourceMissing
        let missingSourceB = root.appendingPathComponent("interview-b.m4a")
        let outputB = root.appendingPathComponent("interview-b_逐字稿.txt")
        try Data("synthetic-transcript-b".utf8).write(to: outputB)

        var completedSourceMissing = TranscriptionJob(
            sourcePath: missingSourceB.path,
            snapshot: snapshot,
            stage: .completed,
            cloudSegmentMetadata: [usageMeta]
        )
        completedSourceMissing.startedAt = now.addingTimeInterval(-900)
        completedSourceMissing.completedAt = now.addingTimeInterval(-660)
        completedSourceMissing.outputPath = outputB.path
        completedSourceMissing.outputCompleteness = .complete

        // 3. Completed (output missing, newest) -> unavailable row so completedAvailable stays promoted
        let missingSourceC = root.appendingPathComponent("seminar-c.m4a")
        let missingOutputC = root.appendingPathComponent("seminar-c_逐字稿.txt")
        var completedOutputMissing = TranscriptionJob(
            sourcePath: missingSourceC.path,
            snapshot: snapshot,
            stage: .completed,
            cloudSegmentMetadata: [usageMeta]
        )
        completedOutputMissing.startedAt = now.addingTimeInterval(-120)
        completedOutputMissing.completedAt = now.addingTimeInterval(-30)
        completedOutputMissing.outputPath = missingOutputC.path
        completedOutputMissing.outputCompleteness = .complete

        // 4. Failed (with recoveryDirectory and partialTranscriptPath + logLines)
        let sourceD = root.appendingPathComponent("panel-d.m4a")
        try Data("synthetic-audio-d".utf8).write(to: sourceD)
        let failedRecoveryDir = paths.tempRecovery.appendingPathComponent("failed-fixture", isDirectory: true)
        try FileManager.default.createDirectory(at: failedRecoveryDir, withIntermediateDirectories: true)
        let partialPath = failedRecoveryDir.appendingPathComponent(RecoveryScanner.partialTranscriptFileName)
        try Data("synthetic-partial-transcript".utf8).write(to: partialPath)

        var failedWithRecovery = TranscriptionJob(
            sourcePath: sourceD.path,
            snapshot: snapshot,
            stage: .failed
        )
        failedWithRecovery.startedAt = now.addingTimeInterval(-2_100)
        failedWithRecovery.completedAt = now.addingTimeInterval(-1_800)
        failedWithRecovery.logLines = [
            "第 1/3 段已完成並保存檢查點。",
            "第 2/3 段連線逾時，保留復原目錄待續跑。"
        ]
        failedWithRecovery.failure = JobFailure(
            stage: .transcribing,
            userMessage: "雲端請求逾時，已保留已完成段落與未完成草稿。",
            technicalDetails: "synthetic-timeout",
            recoverable: true,
            recoveryDirectory: failedRecoveryDir.path,
            partialTranscriptPath: partialPath.path
        )

        // 5. Completed with gaps (output exists + recoveryDirectory)
        let sourceE = root.appendingPathComponent("workshop-e.m4a")
        let outputE = root.appendingPathComponent("workshop-e_逐字稿.txt")
        try Data("synthetic-audio-e".utf8).write(to: sourceE)
        try Data("synthetic-gap-transcript-e".utf8).write(to: outputE)
        let gapRecoveryDir = paths.tempRecovery.appendingPathComponent("gap-fixture", isDirectory: true)
        try FileManager.default.createDirectory(at: gapRecoveryDir, withIntermediateDirectories: true)

        var completedHasGaps = TranscriptionJob(
            sourcePath: sourceE.path,
            snapshot: snapshot,
            stage: .completed,
            cloudSegmentMetadata: [usageMeta]
        )
        completedHasGaps.startedAt = now.addingTimeInterval(-2_700)
        completedHasGaps.completedAt = now.addingTimeInterval(-2_400)
        completedHasGaps.outputPath = outputE.path
        completedHasGaps.outputCompleteness = .hasGaps
        completedHasGaps.failure = JobFailure(
            stage: .completed,
            userMessage: "第 2 段未取得有效輸出，可重送未完成片段。",
            technicalDetails: "synthetic-gap",
            recoverable: true,
            recoveryDirectory: gapRecoveryDir.path
        )

        // 6. Older archived RecentJobSummary with .outputMissing (source exists, output missing)
        let sourceF = root.appendingPathComponent("archive-f.m4a")
        try Data("synthetic-audio-f".utf8).write(to: sourceF)
        let archivedOutputMissing = RecentJobSummary(
            id: UUID(),
            sourcePath: sourceF.path,
            outputPath: root.appendingPathComponent("archive-f_逐字稿.txt").path,
            stage: .completed,
            startedAt: now.addingTimeInterval(-3_600),
            completedAt: now.addingTimeInterval(-3_300),
            modelID: "gemini-4-carbon",
            glossaryName: "技術詞庫",
            backendType: .googleAIStudio,
            outputCompleteness: .complete
        )

        let liveJobs = [
            completedAvailable,
            completedSourceMissing,
            completedOutputMissing,
            failedWithRecovery,
            completedHasGaps
        ]
        let recentJobs = liveJobs.map(RecentJobSummary.init(job:)) + [archivedOutputMissing]

        try JobPersistenceStore(ledgerURL: paths.jobLedger, recentURL: paths.recentJobs).write(
            .init(
                revision: 1,
                jobs: liveJobs,
                recentJobs: recentJobs,
                recentHistoryLimit: 20
            )
        )

        let model = AppViewModel(
            paths: paths,
            systemTempRoot: isolatedTemp,
            credentialStore: PolishTestCredentialStore()
        )
        await model.waitForCredentialLoading()
        model.selectQuickTranscriptionChoice(.aiStudioGemini4Carbon)
        return model
    }

    private func makeQueuedActiveScenarioModel(root: URL) async throws -> AppViewModel {
        let fixture = try makePendingScenarioComponents(root: root)
        try JobPersistenceStore(ledgerURL: fixture.paths.jobLedger, recentURL: fixture.paths.recentJobs).write(
            .init(
                revision: 1,
                jobs: [],
                recentJobs: [fixture.archivedDone],
                recentHistoryLimit: 20
            )
        )

        let model = AppViewModel(
            paths: fixture.paths,
            systemTempRoot: fixture.isolatedTemp,
            credentialStore: PolishTestCredentialStore()
        )
        await model.waitForCredentialLoading()
        model.selectQuickTranscriptionChoice(.aiStudioGemini4Carbon)
        model.installSnapshotFixture(
            jobs: [fixture.runningJob, fixture.queuedOne, fixture.queuedTwo],
            activeJobID: fixture.runningJob.id
        )
        return model
    }

    private func makePausedScenarioModel(root: URL) async throws -> AppViewModel {
        let fixture = try makePendingScenarioComponents(root: root)
        try JobPersistenceStore(ledgerURL: fixture.paths.jobLedger, recentURL: fixture.paths.recentJobs).write(
            .init(
                revision: 1,
                jobs: [fixture.runningJob, fixture.queuedOne, fixture.queuedTwo],
                recentJobs: [fixture.archivedDone],
                recentHistoryLimit: 20
            )
        )

        let model = AppViewModel(
            paths: fixture.paths,
            systemTempRoot: fixture.isolatedTemp,
            credentialStore: PolishTestCredentialStore()
        )
        await model.waitForCredentialLoading()
        model.selectQuickTranscriptionChoice(.aiStudioGemini4Carbon)
        return model
    }

    private func makePendingScenarioComponents(root: URL) throws -> (
        paths: ApplicationPaths,
        isolatedTemp: URL,
        runningJob: TranscriptionJob,
        queuedOne: TranscriptionJob,
        queuedTwo: TranscriptionJob,
        archivedDone: RecentJobSummary
    ) {
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let paths = ApplicationPaths(root: root.appendingPathComponent("Support", isDirectory: true))
        let isolatedTemp = root.appendingPathComponent("SysTemp", isDirectory: true)
        try paths.createDirectories()
        try FileManager.default.createDirectory(at: isolatedTemp, withIntermediateDirectories: true)

        let now = Date()
        let snapshot = JobSnapshot(
            modelID: ASRModelDescriptor.appleSiliconDefault.id,
            glossaryID: nil,
            glossaryName: "技術詞庫",
            terms: ["CoWoS"],
            prompt: "CoWoS",
            outputLocationMode: .fixedDirectory,
            outputDirectory: root.path,
            keepRawTranscript: false,
            backendType: .googleAIStudio,
            googleAIStudioModelID: "gemini-4-carbon"
        )

        var runningJob = TranscriptionJob(
            sourcePath: root.appendingPathComponent("active-session.m4a").path,
            snapshot: snapshot,
            stage: .transcribing
        )
        runningJob.startedAt = now.addingTimeInterval(-85)
        runningJob.progressUnit = "waiting|2|4"
        runningJob.logLines = ["正在轉錄第 2/4 段音訊…"]

        let queuedOne = TranscriptionJob(
            sourcePath: root.appendingPathComponent("queue-1.m4a").path,
            snapshot: snapshot,
            stage: .queued
        )
        let queuedTwo = TranscriptionJob(
            sourcePath: root.appendingPathComponent("queue-2.m4a").path,
            snapshot: snapshot,
            stage: .queued
        )

        let doneSource = root.appendingPathComponent("interview-prev.m4a")
        let doneOutput = root.appendingPathComponent("interview-prev_逐字稿.txt")
        try Data("synthetic-audio".utf8).write(to: doneSource)
        try Data("synthetic-transcript".utf8).write(to: doneOutput)
        let archivedDone = RecentJobSummary(
            id: UUID(),
            sourcePath: doneSource.path,
            outputPath: doneOutput.path,
            stage: .completed,
            startedAt: now.addingTimeInterval(-900),
            completedAt: now.addingTimeInterval(-600),
            modelID: "gemini-4-carbon",
            glossaryName: "技術詞庫",
            backendType: .googleAIStudio,
            outputCompleteness: .complete
        )

        return (paths, isolatedTemp, runningJob, queuedOne, queuedTwo, archivedDone)
    }

    // MARK: - Offscreen Snapshot Helper

    private func settleAsyncRowChecks(duration: TimeInterval) async throws {
        let milliseconds = max(1, Int((duration * 1_000).rounded()))
        try await Task.sleep(for: .milliseconds(milliseconds))
        await Task.yield()
    }

    private func writeSnapshotPNG(
        for viewModel: AppViewModel,
        appearance: NSAppearance,
        isDark: Bool,
        size: NSSize,
        to fileURL: URL
    ) async throws {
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
        window.appearance = appearance

        let hosting = NSHostingView(
            rootView: MainView(viewModel: viewModel)
                .environment(\.colorScheme, isDark ? .dark : .light)
        )
        hosting.appearance = appearance
        hosting.frame = rect
        window.contentView = hosting
        hosting.layoutSubtreeIfNeeded()

        // Spin the run loop ~0.55s so asynchronous row fileStatus checks finish.
        try await settleAsyncRowChecks(duration: 0.55)

        var capturedData: Data?
        appearance.performAsCurrentDrawingAppearance {
            hosting.layoutSubtreeIfNeeded()
            hosting.displayIfNeeded()
            if let rep = hosting.bitmapImageRepForCachingDisplay(in: hosting.bounds) {
                hosting.cacheDisplay(in: hosting.bounds, to: rep)
                capturedData = rep.representation(using: .png, properties: [:])
            }
        }

        window.contentView = nil
        window.close()

        let pngData = try XCTUnwrap(capturedData, "Failed to render PNG bitmap for \(fileURL.lastPathComponent)")
        try pngData.write(to: fileURL, options: .atomic)
    }
}
