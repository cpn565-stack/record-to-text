import SwiftUI
import XCTest
@testable import RecordToTextApp
@testable import RecordToTextCore

@MainActor
final class WorkspaceProgressPresentationTests: XCTestCase {
    func testCloudSegmentEventsDescribeObservedProcessedQuantity() throws {
        for unit in ["preparing|3|5", "waiting|3|5"] {
            let state = try XCTUnwrap(CloudSegmentProgressState(unit: unit))
            XCTAssertEqual(state.currentSegment, 3)
            XCTAssertEqual(state.processedSegments, 2)
            XCTAssertEqual(state.totalSegments, 5)
            XCTAssertEqual(state.quantityLabel, "已處理 2／5 段")
        }

        let processed = try XCTUnwrap(CloudSegmentProgressState(unit: "percent|3|5"))
        XCTAssertEqual(processed.processedSegments, 3)
        XCTAssertEqual(processed.phase, .processed)
        // The engine emits this event for success AND skipped safety-blocked segments.
        // The presentation must not promise that all processed segments succeeded.
        XCTAssertEqual(processed.quantityLabel, "已處理 3／5 段")
        XCTAssertFalse(processed.quantityLabel.contains("完成"))
    }

    func testInvalidOrInconsistentSegmentEventsAreIndeterminate() {
        let invalid: [String?] = [
            nil, "", "percent", "percent|0|5", "waiting|6|5", "preparing|1|0",
            "waiting|-1|5", "waiting|a|5", "percent|1|2|3", "unknown|1|5",
            "waiting|999999999999999999999999|5", "postprocessing|2|5"
        ]
        for unit in invalid {
            XCTAssertNil(CloudSegmentProgressState(unit: unit), "Unexpected event: \(unit ?? "nil")")
        }
    }

    func testLastProcessedSegmentDoesNotMeanOutputIsComplete() throws {
        let processed = try XCTUnwrap(CloudSegmentProgressState(unit: "percent|5|5"))
        XCTAssertEqual(processed.processedSegments, 5)
        XCTAssertEqual(processed.activityLabel(stage: .transcribing), "片段處理結束，準備後續處理")
        XCTAssertEqual(StageStepperView.milestoneIndex(for: .transcribing), 1)
        XCTAssertEqual(processed.activityLabel(stage: .writingOutput), TranscriptionStage.writingOutput.displayName)
        XCTAssertEqual(StageStepperView.milestoneIndex(for: .writingOutput), 3)
        XCTAssertEqual(StageStepperView.milestoneIndex(for: .completed), 4)
    }

    func testPostprocessingUsesActualStageEvenIfLastSegmentEventIsStale() throws {
        let waiting = try XCTUnwrap(CloudSegmentProgressState(unit: "waiting|5|5"))
        XCTAssertEqual(waiting.activityLabel(stage: .convertingTraditionalChinese), TranscriptionStage.convertingTraditionalChinese.displayName)
        XCTAssertEqual(waiting.activityLabel(stage: .writingOutput), TranscriptionStage.writingOutput.displayName)
        let postprocessing = try XCTUnwrap(CloudSegmentProgressState(unit: "postprocessing|5|5"))
        XCTAssertEqual(postprocessing.processedSegments, 5)
        XCTAssertEqual(postprocessing.phase, .postProcessing)
    }

    func testRecoveryPrecedenceIsServiceThenNetworkThenObservedSegments() {
        var job = makeJob()
        job.progressUnit = "waiting|3|5"
        XCTAssertEqual(ActiveJobProgressMode.resolve(for: job), .cloudSegments)
        job.networkRecovery = makeNetworkRecovery()
        XCTAssertEqual(ActiveJobProgressMode.resolve(for: job), .networkRecovery(.waiting))

        var service = CloudServiceRecovery()
        service.state = .coolingDown
        job.serviceRecovery = service
        XCTAssertEqual(ActiveJobProgressMode.resolve(for: job), .serviceRecovery(.coolingDown))
        job.serviceRecovery?.state = .retrying
        XCTAssertEqual(ActiveJobProgressMode.resolve(for: job), .serviceRecovery(.retrying))
        job.serviceRecovery?.state = .resolved
        XCTAssertEqual(ActiveJobProgressMode.resolve(for: job), .networkRecovery(.waiting))
        job.networkRecovery?.state = .retrying
        XCTAssertEqual(ActiveJobProgressMode.resolve(for: job), .networkRecovery(.retrying))
        job.networkRecovery?.state = .resolved
        XCTAssertEqual(ActiveJobProgressMode.resolve(for: job), .cloudSegments)
    }

    func testLocalWeightedPercentageOnlyDescribesCurrentSegmentActivity() {
        var job = makeJob(backend: .localQwen)
        job.progressCurrent = 58
        job.progressTotal = 100
        job.progressUnit = "percent|3|5"
        XCTAssertEqual(ActiveJobProgressMode.resolve(for: job), .localSegments)
        XCTAssertEqual(ActiveJobProgressAnnouncement.text(for: job), job.stage.displayName)

        job.progressCurrent = 95
        XCTAssertEqual(ActiveJobProgressMode.resolve(for: job), .localSegments)
        XCTAssertEqual(ActiveJobProgressAnnouncement.text(for: job), job.stage.displayName)
        job.stage = .writingOutput
        XCTAssertEqual(ActiveJobProgressMode.resolve(for: job), .indeterminate)
        job.stage = .transcribing
        job.progressUnit = "percent"
        XCTAssertEqual(ActiveJobProgressMode.resolve(for: job), .indeterminate)
    }

    func testUnknownNumericProgressDoesNotBecomeTotalCompletion() {
        var job = makeJob()
        for current in [0, 50, 100, Double.infinity, Double.nan] {
            job.progressCurrent = current
            job.progressTotal = 100
            job.progressUnit = "percent"
            XCTAssertEqual(ActiveJobProgressMode.resolve(for: job), .indeterminate)
            XCTAssertEqual(ActiveJobProgressAnnouncement.text(for: job), job.stage.displayName)
        }
    }

    func testAnnouncementChangesForMilestonesAndObservedQuantityNotClockTicks() {
        var job = makeJob()
        job.progressUnit = "percent|2|5"
        let afterSecondSegment = ActiveJobProgressAnnouncement.text(for: job)
        job.progressCurrent = 50
        job.progressTotal = 100
        job.startedAt = Date(timeIntervalSince1970: 1)
        job.progressUnit = "preparing|3|5"
        XCTAssertEqual(ActiveJobProgressAnnouncement.text(for: job), afterSecondSegment)
        job.progressUnit = "waiting|3|5"
        XCTAssertEqual(ActiveJobProgressAnnouncement.text(for: job), afterSecondSegment)
        job.progressUnit = "percent|3|5"
        XCTAssertNotEqual(ActiveJobProgressAnnouncement.text(for: job), afterSecondSegment)
        let afterThirdSegment = ActiveJobProgressAnnouncement.text(for: job)
        job.stage = .convertingTraditionalChinese
        XCTAssertNotEqual(ActiveJobProgressAnnouncement.text(for: job), afterThirdSegment)
    }

    func testRecoveryCountdownDoesNotAnnounceButUnknownResultDoes() {
        var job = makeJob()
        job.networkRecovery = makeNetworkRecovery()
        let waiting = ActiveJobProgressAnnouncement.text(for: job)
        job.networkRecovery?.nextRetryAt = Date().addingTimeInterval(10)
        job.networkRecovery?.waitedSeconds = 40
        job.networkRecovery?.remainingWaitSeconds = 260
        XCTAssertEqual(ActiveJobProgressAnnouncement.text(for: job), waiting)
        job.networkRecovery?.resultUnknown = true
        XCTAssertNotEqual(ActiveJobProgressAnnouncement.text(for: job), waiting)
        XCTAssertTrue(ActiveJobProgressAnnouncement.text(for: job).contains(ActiveJobProgressAnnouncement.resultUnknownNotice))

        var service = CloudServiceRecovery()
        service.state = .coolingDown
        job.serviceRecovery = service
        let coolingDown = ActiveJobProgressAnnouncement.text(for: job)
        job.serviceRecovery?.nextRetryAt = Date().addingTimeInterval(30)
        job.serviceRecovery?.waitedSeconds = 20
        job.serviceRecovery?.attempts = 2
        XCTAssertEqual(ActiveJobProgressAnnouncement.text(for: job), coolingDown)
        job.serviceRecovery?.resultUnknown = true
        XCTAssertTrue(ActiveJobProgressAnnouncement.text(for: job).contains(ActiveJobProgressAnnouncement.resultUnknownNotice))
    }

    func testTerminalMilestonesNeverDescribeRestartedPreparation() {
        for stage in [TranscriptionStage.failed, .cancelled, .interrupted] {
            XCTAssertNil(StageStepperView.milestoneIndex(for: stage))
            XCTAssertEqual(StageStepperView.accessibilityDescription(for: stage), stage.displayName)
        }
        XCTAssertEqual(StageStepperView.accessibilityDescription(for: .completed), TranscriptionStage.completed.displayName)
        XCTAssertEqual(StageStepperView.accessibilityDescription(for: .convertingAudio), "準備音訊")
        XCTAssertEqual(StageStepperView.accessibilityDescription(for: .convertingTraditionalChinese), "繁體校正")
    }

    func testImportProminenceHonorsWindowPolicyAndNeverCompetesInCompactMode() {
        for mode in [DropZoneView.Mode.hero, .standard, .compact] {
            XCTAssertFalse(DropZoneView.usesProminentImport(mode: mode, isPrimaryAction: false))
        }
        XCTAssertTrue(DropZoneView.usesProminentImport(mode: .hero, isPrimaryAction: true))
        XCTAssertTrue(DropZoneView.usesProminentImport(mode: .standard, isPrimaryAction: true))
        XCTAssertFalse(DropZoneView.usesProminentImport(mode: .compact, isPrimaryAction: true))
    }

    func testMaterialFallsBackForEitherAccessibilityPreference() {
        XCTAssertFalse(AppSurfacePolicy.usesOpaqueBackground(reduceTransparency: false, contrast: .standard))
        XCTAssertTrue(AppSurfacePolicy.usesOpaqueBackground(reduceTransparency: true, contrast: .standard))
        XCTAssertTrue(AppSurfacePolicy.usesOpaqueBackground(reduceTransparency: false, contrast: .increased))
        XCTAssertTrue(AppSurfacePolicy.usesOpaqueBackground(reduceTransparency: true, contrast: .increased))
    }

    private func makeJob(backend: ASRBackendType = .googleAIStudio) -> TranscriptionJob {
        let snapshot = JobSnapshot(
            modelID: ASRModelDescriptor.appleSiliconDefault.id,
            glossaryID: nil,
            glossaryName: nil,
            terms: [],
            prompt: "",
            outputLocationMode: .sameAsSource,
            outputDirectory: "",
            keepRawTranscript: false,
            backendType: backend
        )
        return TranscriptionJob(sourcePath: "/tmp/workspace-progress-test.m4a", snapshot: snapshot, stage: .transcribing)
    }

    private func makeNetworkRecovery() -> CloudNetworkRecovery {
        CloudNetworkRecovery(
            state: .waiting,
            waitedSeconds: 0,
            remainingWaitSeconds: 300,
            segmentIndex: 3,
            segmentCount: 5,
            completedSegmentCount: 2,
            resultUnknown: false
        )
    }
}
