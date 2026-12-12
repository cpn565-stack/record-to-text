import Foundation
import XCTest
@testable import RecordToTextCore

final class CloudResumeCheckpointTests: XCTestCase {
    func testManualResendPreservesSnapshotAndRejectsDamagedCompletedCheckpoint() throws {
        let fixture = try makeFixture()
        var failed = fixture.job
        failed.stage = .failed
        failed.failure = .init(stage: .transcribing, userMessage: "fixture", technicalDetails: "fixture",
            recoverable: true, recoveryDirectory: fixture.recoveryDirectory.path)
        let next = try CloudJobContinuation.make(from: failed, paths: fixture.paths)
        XCTAssertEqual(next.snapshot, failed.snapshot)
        XCTAssertEqual(next.continuationParentJobID, failed.id)
        XCTAssertEqual(next.resumeFromRecoveryDirectory, fixture.recoveryDirectory.path)
        let segment = fixture.recoveryDirectory.appendingPathComponent("segments/segment-0001.txt")
        try Data().write(to: segment)
        XCTAssertThrowsError(try CloudJobContinuation.make(from: failed, paths: fixture.paths))
        try FileManager.default.removeItem(at: failed.sourceURL)
        XCTAssertThrowsError(try CloudJobContinuation.make(from: failed, paths: fixture.paths))
    }

    func testManualResendNeverDiscardsCompletedEvidenceWithoutManifest() throws {
        let fixture = try makeFixture()
        var failed = fixture.job
        failed.stage = .failed
        failed.networkRecovery = .init(state: .resolved, waitedSeconds: 0, remainingWaitSeconds: 300,
            segmentIndex: 1, segmentCount: 2, completedSegmentCount: 0, resultUnknown: false)
        failed.serviceRecovery = CloudServiceRecovery()
        failed.serviceRecovery?.completedSegmentCount = 1
        try FileManager.default.removeItem(at: fixture.recoveryDirectory.appendingPathComponent("segment-manifest.json"))
        // An existing directory with missing manifest must also fail closed.
        XCTAssertThrowsError(try CloudJobContinuation.make(from: failed, paths: fixture.paths))
        failed.failure = .init(stage: .transcribing, userMessage: "fixture", technicalDetails: "fixture",
            recoverable: true, recoveryDirectory: fixture.recoveryDirectory.path)
        XCTAssertThrowsError(try CloudJobContinuation.make(from: failed, paths: fixture.paths))
    }

    func testLoadsOnlyCompletedNonEmptyManagedSegments() throws {
        let fixture = try makeFixture()
        let checkpoint = try CloudResumeCheckpointLoader.load(
            recoveryDirectory: fixture.recoveryDirectory,
            job: fixture.job,
            sourceDuration: 2_400,
            sourceTimeOffset: 0,
            maximumSegmentDuration: 1_200,
            paths: fixture.paths
        )

        XCTAssertEqual(checkpoint.plan.expectedSegmentCount, 2)
        XCTAssertEqual(
            checkpoint.reusableSegments[1]?.transcript,
            "第一段已完成"
        )
        XCTAssertEqual(
            checkpoint.reusableSegments[1]?.metadata?.effectiveModelID,
            "gemini-3.7-flash"
        )
        XCTAssertNil(checkpoint.reusableSegments[2])
        XCTAssertEqual(
            checkpoint.speakerRoster?.identities.first?.canonicalLabel,
            "講者甲"
        )
    }

    func testRejectsDifferentSourceBackendAndOutsideDirectory() throws {
        let fixture = try makeFixture()
        var differentSnapshot = fixture.job.snapshot
        differentSnapshot = JobSnapshot(
            modelID: differentSnapshot.modelID,
            glossaryID: differentSnapshot.glossaryID,
            glossaryName: differentSnapshot.glossaryName,
            terms: differentSnapshot.terms,
            prompt: differentSnapshot.prompt,
            outputLocationMode: differentSnapshot.outputLocationMode,
            outputDirectory: differentSnapshot.outputDirectory,
            keepRawTranscript: differentSnapshot.keepRawTranscript,
            backendType: .vertexAI
        )
        let differentJob = TranscriptionJob(
            sourcePath: fixture.job.sourcePath,
            snapshot: differentSnapshot
        )
        XCTAssertThrowsError(
            try CloudResumeCheckpointLoader.load(
                recoveryDirectory: fixture.recoveryDirectory,
                job: differentJob,
                sourceDuration: 2_400,
                sourceTimeOffset: 0,
                maximumSegmentDuration: 1_200,
                paths: fixture.paths
            )
        )

        let outside = fixture.root.appendingPathComponent(
            "outside",
            isDirectory: true
        )
        try FileManager.default.createDirectory(
            at: outside,
            withIntermediateDirectories: true
        )
        XCTAssertThrowsError(
            try CloudResumeCheckpointLoader.load(
                recoveryDirectory: outside,
                job: fixture.job,
                sourceDuration: 2_400,
                sourceTimeOffset: 0,
                maximumSegmentDuration: 1_200,
                paths: fixture.paths
            )
        ) { error in
            XCTAssertEqual(
                error as? CloudResumeCheckpointError,
                .outsideManagedRecoveryRoot
            )
        }
    }

    func testRejectChangedSliceMissingSourceAndCrossContractResume() throws {
        let f = try makeFixture()
        let slice = TranscriptionSourceSlice(startSeconds: 0.1, durationSeconds: 2400, partIndex: 2, partCount: 2)
        let moved = TranscriptionJob(id: f.job.id, sourcePath: f.job.sourcePath,
                                     snapshot: f.job.snapshot, sourceSlice: slice)
        XCTAssertThrowsError(try CloudJobContinuation.make(from: moved, paths: f.paths))
        var service = AppSettings.defaultValue()
        service.backendType = .openAI
        service.openAI.enableDeep = true
        for mode in OpenAIMode.allCases {
            service.openAI.mode = mode
            XCTAssertThrowsError(try CloudJobContinuation.make(from: f.job, paths: f.paths, preferredCloudSettings: service)) {
                XCTAssertTrue($0.localizedDescription.contains("從頭轉錄"))
            }
            var openAIJob = f.job
            openAIJob.snapshot = f.job.snapshot.withEngineSettings(service)
            var other = service
            other.openAI.mode = mode == .standard ? .deep : .standard
            XCTAssertThrowsError(try CloudJobContinuation.make(from: openAIJob, paths: f.paths, preferredCloudSettings: other)) {
                XCTAssertTrue($0.localizedDescription.contains("從頭轉錄"))
            }
        }
        XCTAssertNotNil(try CloudJobContinuation.make(from: f.job, paths: f.paths).resumeFromRecoveryDirectory)
        try FileManager.default.removeItem(at: f.job.sourceURL)
        XCTAssertThrowsError(try CloudJobContinuation.make(from: f.job, paths: f.paths)) {
            XCTAssertTrue($0.localizedDescription.contains("找不到原始錄音"))
        }
        XCTAssertTrue(FileManager.default.fileExists(atPath: f.recoveryDirectory.path))
    }

    func testBlankCompletedSegmentIsNotReusable() throws {
        let fixture = try makeFixture(firstTranscript: "   \n")
        XCTAssertThrowsError(
            try CloudResumeCheckpointLoader.load(
                recoveryDirectory: fixture.recoveryDirectory,
                job: fixture.job,
                sourceDuration: 2_400,
                sourceTimeOffset: 0,
                maximumSegmentDuration: 1_200,
                paths: fixture.paths
            )
        ) { error in
            XCTAssertEqual(
                error as? CloudResumeCheckpointError,
                .noReusableSegments
            )
        }
    }

    func testLegacyUnknownOwnerAndEditedCheckpointAreRetrievalOnly() throws {
        let fixture = try makeFixture()
        var job = fixture.job
        job.stage = .failed
        job.failure = .init(stage: .transcribing, userMessage: "fixture", technicalDetails: "fixture",
            recoverable: true, recoveryDirectory: fixture.recoveryDirectory.path)
        let manifestURL = fixture.recoveryDirectory.appendingPathComponent(RecoveryScanner.segmentManifestFileName)
        let saved = try Data(contentsOf: manifestURL)
        var manifest = try JSONDecoder().decode(AudioSegmentManifest.self, from: saved)
        manifest.origin = nil
        try JSONEncoder().encode(manifest).write(to: manifestURL)
        XCTAssertThrowsError(try CloudJobContinuation.make(from: job, paths: fixture.paths))
        try saved.write(to: manifestURL)
        let txt = URL(fileURLWithPath: manifest.segments[0].outputPath)
        try Data("另一段".utf8).write(to: txt)
        XCTAssertThrowsError(try CloudJobContinuation.make(from: job, paths: fixture.paths))
        XCTAssertEqual(try String(contentsOf: txt), "另一段")
    }

    private struct Fixture {
        let root: URL
        let paths: ApplicationPaths
        let recoveryDirectory: URL
        let job: TranscriptionJob
    }

    private func makeFixture(
        firstTranscript: String = "第一段已完成"
    ) throws -> Fixture {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent(
                "record-to-text-resume-\(UUID().uuidString)",
                isDirectory: true
            )
        let paths = ApplicationPaths(root: root)
        try paths.createDirectories()
        let oldJobID = UUID()
        let recovery = paths.tempRecovery.appendingPathComponent(
            oldJobID.uuidString,
            isDirectory: true
        )
        let segments = recovery.appendingPathComponent(
            RecoveryScanner.segmentsDirectoryName,
            isDirectory: true
        )
        try FileManager.default.createDirectory(
            at: segments,
            withIntermediateDirectories: true
        )
        addTeardownBlock {
            try? FileManager.default.removeItem(at: root)
        }

        let sourcePath = root.appendingPathComponent("source.m4a").path
        try Data("source".utf8).write(to: URL(fileURLWithPath: sourcePath))
        let firstURL = segments.appendingPathComponent("segment-0001.txt")
        try Data(firstTranscript.utf8).write(to: firstURL)
        let secondURL = segments.appendingPathComponent("segment-0002.txt")

        let metadata = RecoveryScanner.RecoveryMetadata(
            schemaVersion: 2,
            jobID: oldJobID,
            sourcePath: sourcePath,
            sourceSlice: nil,
            failureStage: TranscriptionStage.transcribing.rawValue,
            createdAt: Date(),
            technicalError: "HTTP 503",
            recoveryKind: "cloudCheckpoint",
            backendType: .googleAIStudio,
            checkpointFile: RecoveryScanner.segmentManifestFileName,
            segmentsDirectory: RecoveryScanner.segmentsDirectoryName,
            partialTranscriptFile: RecoveryScanner.partialTranscriptFileName
        )
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        try encoder.encode(metadata).write(
            to: recovery.appendingPathComponent(
                RecoveryScanner.recoveryJSONFileName
            )
        )

        let cloudMetadata = CloudTranscriptionMetadata(
            requestedModelID: "gemini-3.7-flash",
            effectiveModelID: "gemini-3.7-flash",
            modelVersion: "gemini-3.7-flash-test"
        )
        var manifest = AudioSegmentManifest(
            jobID: oldJobID,
            sourceDurationSeconds: 2_400,
            maximumSegmentDurationSeconds: 1_200,
            expectedSegmentCount: 2,
            segments: [
                AudioSegmentRecord(
                    segmentIndex: 1,
                    segmentCount: 2,
                    startSeconds: 0,
                    endSeconds: 1_200,
                    audioPath: "",
                    outputPath: firstURL.path,
                    status: .completed,
                    completedEventCount: 1,
                    cloudMetadata: cloudMetadata
                ),
                AudioSegmentRecord(
                    segmentIndex: 2,
                    segmentCount: 2,
                    startSeconds: 1_200,
                    endSeconds: 2_400,
                    audioPath: "",
                    outputPath: secondURL.path,
                    status: .failed,
                    failureMessage: "HTTP 503"
                )
            ],
            speakerRoster: SpeakerRoster(
                identities: [
                    SpeakerIdentity(
                        canonicalLabel: "講者甲",
                        firstSeenSegment: 1,
                        confidence: .inferred
                    )
                ]
            )
        )
        let snapshot = JobSnapshot(
            modelID: "local-placeholder",
            glossaryID: nil,
            glossaryName: nil,
            terms: [],
            prompt: "prompt",
            outputLocationMode: .sameAsSource,
            outputDirectory: "",
            keepRawTranscript: false,
            backendType: .googleAIStudio,
            googleAIStudioModelID: "gemini-3.7-flash"
        )
        let job = TranscriptionJob(id: oldJobID, sourcePath: sourcePath, snapshot: snapshot)
        manifest.origin = CheckpointOrigin(job: job, source: try RecordingID(checking: job.sourceURL))
        manifest.segments[0].transcriptHash = try FileIntegrity.sha256(of: firstURL)
        try JSONEncoder().encode(manifest).write(to: recovery.appendingPathComponent(RecoveryScanner.segmentManifestFileName))
        return Fixture(root: root, paths: paths, recoveryDirectory: recovery, job: job)
    }
}
