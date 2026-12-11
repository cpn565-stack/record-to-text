import Foundation
import XCTest
@testable import RecordToTextApp
@testable import RecordToTextCore

final class HistoryPresentationTests: XCTestCase {
    func testLiveAndArchivedHistoryUseRecordedOutputAndEngineMetadata() {
        var job = completedJob()
        job.cloudSegmentMetadata = [CloudTranscriptionMetadata(
            requestedModelID: job.snapshot.requestedModelID,
            effectiveModelID: "gemini-4-hydrogen",
            effectiveBackendType: .vertexAI
        )]
        let live = HistoryRowPresentation(job: job)
        let archived = HistoryRowPresentation(summary: RecentJobSummary(job: job))

        XCTAssertEqual(live.id, archived.id)
        XCTAssertEqual(live.title, "interview_逐字稿.txt")
        XCTAssertEqual(live.title, archived.title)
        XCTAssertEqual(live.status, archived.status)
        XCTAssertEqual(live.date, archived.date)
        XCTAssertEqual(live.requestedEngine, archived.requestedEngine)
        XCTAssertEqual(live.actualEngine, archived.actualEngine)
        XCTAssertTrue(live.actualEngine.contains("Vertex AI"))
        XCTAssertNotEqual(live.requestedEngine, live.actualEngine)
        XCTAssertEqual(live.termCount, 2)
        XCTAssertEqual(live.recordingContext, "技術訪談")
        XCTAssertNil(archived.termCount, "Archives do not preserve the full glossary snapshot")
        XCTAssertNil(archived.recordingContext)
        XCTAssertNil(archived.thinking)
        XCTAssertFalse(String(reflecting: live).contains("history-test-secret"))
    }

    func testLegacyArchiveDoesNotInventActualEngineOrTimestamp() {
        let summary = RecentJobSummary(
            id: UUID(), sourcePath: "/audio/legacy.m4a", outputPath: "/output/legacy.txt",
            stage: .completed, startedAt: nil, completedAt: nil,
            modelID: "legacy-model", glossaryName: nil
        )
        let presentation = HistoryRowPresentation(summary: summary)

        XCTAssertEqual(presentation.title, "legacy.txt")
        XCTAssertEqual(presentation.actualEngine, "未記錄")
        XCTAssertTrue(presentation.requestedEngine.contains("服務未記錄"))
        XCTAssertNil(presentation.date)
        XCTAssertEqual(HistoryDateBucket.resolve(presentation.date).title, "時間未記錄")
    }

    func testGapAndTimestampReviewRemainDifferentCompletionStates() {
        var job = completedJob()
        job.cloudDiagnostics = CloudJobDiagnostics(
            audioDurationSeconds: 60,
            segments: [CloudSegmentDiagnostic(
                startSeconds: 0, endSeconds: 60, outcome: .completed,
                timestampReview: TranscriptTimestampReview(disposition: .segmentRangeOnly, issues: [.missingIntervals])
            )],
            postprocessingSeconds: 0,
            failureHistory: nil
        )
        XCTAssertEqual(HistoryRowPresentation(job: job).status, "完成 · 時間待核對")
        XCTAssertEqual(HistoryRowPresentation(summary: RecentJobSummary(job: job)).status, "完成 · 時間待核對")

        job.outputCompleteness = .hasGaps
        XCTAssertEqual(HistoryRowPresentation(job: job).status, "完成（含缺口）")
        XCTAssertEqual(HistoryRowPresentation(summary: RecentJobSummary(job: job)).status, "完成（含缺口）")
    }

    func testAvailableWarningOutputsKeepSecondaryActionsVisibleWithoutHover() {
        let ordinary = RowActionVisibility.resolveCompletedRowActions(
            isOutputUnavailable: false, isPrimaryCompleted: false, outputIsAvailable: true,
            isHovered: false, isFocused: false, assistiveAccessActive: false
        )
        for (completeness, hasTimestampNotice) in [(OutputCompleteness.hasGaps, false), (.complete, true)] {
            let warning = HistoryCompletedActionPolicy.resolve(
                base: ordinary, completeness: completeness, hasTimestampNotice: hasTimestampNotice,
                allowsProminentOutput: true
            )
            XCTAssertTrue(warning.revealsSecondaryActions)
            XCTAssertTrue(warning.isOpenButtonEnabled)
            XCTAssertFalse(warning.usesProminentOpenButton)

            let missing = RowActionVisibility.resolveCompletedRowActions(
                isOutputUnavailable: true, isPrimaryCompleted: false, outputIsAvailable: false,
                isHovered: false, isFocused: true, assistiveAccessActive: true
            )
            XCTAssertEqual(HistoryCompletedActionPolicy.resolve(
                base: missing, completeness: completeness, hasTimestampNotice: hasTimestampNotice,
                allowsProminentOutput: true
            ), missing)
        }
        let primary = RowActionVisibility.resolveCompletedRowActions(
            isOutputUnavailable: false, isPrimaryCompleted: true, outputIsAvailable: true,
            isHovered: false, isFocused: false, assistiveAccessActive: false
        )
        XCTAssertEqual(HistoryCompletedActionPolicy.resolve(
            base: primary, completeness: .complete, hasTimestampNotice: false, allowsProminentOutput: true
        ), primary)
        let timestampReview = HistoryCompletedActionPolicy.resolve(
            base: primary, completeness: .complete, hasTimestampNotice: true, allowsProminentOutput: true
        )
        XCTAssertTrue(timestampReview.revealsSecondaryActions)
        XCTAssertFalse(timestampReview.usesProminentOpenButton)
    }

    func testDateGroupsUseTheUsersCalendarAcrossMidnight() throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = try XCTUnwrap(TimeZone(identifier: "Asia/Taipei"))
        let now = try XCTUnwrap(calendar.date(from: DateComponents(year: 2026, month: 12, day: 11, hour: 0, minute: 5)))
        let justBeforeMidnight = now.addingTimeInterval(-600)

        XCTAssertEqual(HistoryDateBucket.resolve(now, now: now, calendar: calendar).title, "今天")
        XCTAssertEqual(HistoryDateBucket.resolve(justBeforeMidnight, now: now, calendar: calendar).title, "昨天")
        let earlier = try XCTUnwrap(calendar.date(from: DateComponents(year: 2026, month: 12, day: 8)))
        XCTAssertEqual(HistoryDateBucket.resolve(earlier, now: now, calendar: calendar).title, "12月8日")
        let lastYear = try XCTUnwrap(calendar.date(from: DateComponents(year: 2025, month: 12, day: 11)))
        XCTAssertEqual(HistoryDateBucket.resolve(lastYear, now: now, calendar: calendar).title, "2025年12月11日")
    }

    func testAvailabilityLookupFindsSixthResultOffMainThreadAndStopsThere() async {
        let candidates = (0..<8).map { HistoryOutputCandidate(id: UUID(), path: "/output/\($0).txt") }
        let result = await HistoryOutputResolver.resolve(candidates) { path in
            !Thread.isMainThread && path == "/output/5.txt"
        }

        XCTAssertEqual(result.availableID, candidates[5].id)
        XCTAssertEqual(Set(result.checked.keys), Set(candidates.prefix(6).map(\.id)))
        XCTAssertEqual(result.checked[candidates[5].id], true)
        XCTAssertTrue(candidates.prefix(5).allSatisfy { result.checked[$0.id] == false })
        XCTAssertNil(result.checked[candidates[6].id], "Lookup must stop once the first available output is found")
    }

    func testAvailabilityLookupTreatsMissingPathsAndDirectoriesAsUnavailable() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let output = root.appendingPathComponent("complete.txt")
        try Data("test transcript".utf8).write(to: output)
        let candidates = [
            HistoryOutputCandidate(id: UUID(), path: nil),
            HistoryOutputCandidate(id: UUID(), path: root.path),
            HistoryOutputCandidate(id: UUID(), path: root.appendingPathComponent("missing.txt").path),
            HistoryOutputCandidate(id: UUID(), path: output.path)
        ]
        let result = await HistoryOutputResolver.resolve(candidates)

        XCTAssertEqual(result.availableID, candidates[3].id)
        XCTAssertTrue(candidates.prefix(3).allSatisfy { result.checked[$0.id] == false })
        let unavailable = await HistoryOutputResolver.resolve(Array(candidates.prefix(3)))
        XCTAssertNil(unavailable.availableID)
        XCTAssertEqual(unavailable.checked.count, 3)
    }

    func testHistoryOrderingDoesNotResortUnchangedIDsAndDates() {
        let early = HistoryOrderingEntry(id: UUID(), date: Date(timeIntervalSince1970: 1))
        let late = HistoryOrderingEntry(id: UUID(), date: Date(timeIntervalSince1970: 2))
        let cache = HistoryOrderCache()
        XCTAssertEqual(cache.orderedIDs(for: [early, late]), [late.id, early.id])
        let firstRevision = cache.sortingRevision
        for _ in 0..<50 {
            XCTAssertEqual(cache.orderedIDs(for: [early, late]), [late.id, early.id])
        }
        XCTAssertEqual(cache.sortingRevision, firstRevision)

        let changedDate = HistoryOrderingEntry(id: early.id, date: Date(timeIntervalSince1970: 3))
        XCTAssertEqual(cache.orderedIDs(for: [changedDate, late]), [early.id, late.id])
        XCTAssertEqual(cache.sortingRevision, firstRevision + 1)
        XCTAssertEqual(cache.orderedIDs(for: []), [])
    }

    private func completedJob() -> TranscriptionJob {
        let snapshot = JobSnapshot(
            modelID: ASRModelDescriptor.appleSiliconDefault.id,
            glossaryID: nil, glossaryName: "技術詞庫", terms: ["CoWoS", "HBM4"], prompt: "CoWoS、HBM4",
            cloudRecordingContext: "技術訪談",
            outputLocationMode: .fixedDirectory, outputDirectory: "/output", keepRawTranscript: false,
            backendType: .googleAIStudio, googleAIStudioAPIKey: "history-test-secret",
            googleAIStudioModelID: "gemini-4-carbon"
        )
        var job = TranscriptionJob(sourcePath: "/audio/interview.m4a", snapshot: snapshot, stage: .completed)
        job.outputPath = "/output/interview_逐字稿.txt"
        job.startedAt = Date(timeIntervalSince1970: 1_700_000_000)
        job.completedAt = job.startedAt?.addingTimeInterval(65)
        job.outputCompleteness = .complete
        return job
    }
}
