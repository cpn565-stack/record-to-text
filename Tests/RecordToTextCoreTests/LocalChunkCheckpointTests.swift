import Foundation
import XCTest
@testable import RecordToTextCore

final class LocalChunkCheckpointTests: XCTestCase {
    private var root: URL!

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent(
            "local-chunk-checkpoint-\(UUID().uuidString)",
            isDirectory: true
        )
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: root)
    }

    func testReadOnlyV1DetectionAndSalvageRejectAutomaticResumeAndFreeze() throws {
        let checkpointDirectory = LocalChunkCheckpoint.directory(in: root)
        try FileManager.default.createDirectory(
            at: checkpointDirectory,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )

        let checkpoint = checkpointDirectory.appendingPathComponent(
            "segment-0001-of-0001.chunks.json"
        )
        try Data(
            """
            {
              "schemaVersion": 1,
              "fingerprint": "\(String(repeating: "a", count: 64))",
              "totalChunks": 2,
              "completedChunks": [
                {"index": 0, "text": "已完成。", "containsSkippedAudio": false}
              ]
            }
            """.utf8
        ).write(to: checkpoint)

        // R19: read-only salvage and legacy V1 detection remain active.
        XCTAssertTrue(LocalChunkCheckpoint.containsUsableV1Checkpoint(in: root))
        XCTAssertEqual(
            LocalCheckpointValidator.detectLegacyV1(in: root)?.standardizedFileURL.path,
            checkpointDirectory.standardizedFileURL.path
        )
        XCTAssertEqual(
            LocalChunkCheckpoint.recoveredParts(in: root, fileManager: .default),
            ["已完成。"]
        )

        // R08: V1 is never treated as resumable V2 and openOrFreeze refuses to overwrite it.
        XCTAssertFalse(LocalCheckpointValidator.containsUsableCheckpointV2(in: root))
        var legacyJob = TranscriptionJob(
            sourcePath: "/tmp/sample.wav",
            snapshot: JobSnapshot(
                modelID: ASRModelDescriptor.appleSiliconDefault.id,
                glossaryID: nil, glossaryName: nil, terms: [], prompt: "",
                outputLocationMode: .fixedDirectory, outputDirectory: root.path,
                keepRawTranscript: false, backendType: .localQwen
            ),
            stage: .failed
        )
        legacyJob.failure = JobFailure(
            stage: .transcribing, userMessage: "legacy", technicalDetails: "",
            recoverable: true, recoveryDirectory: root.path
        )
        XCTAssertFalse(CloudJobContinuation.canResumeLocalQwenJob(legacyJob))

        let workEnd = Int64(2 * 16_000)
        let hex = String(repeating: "1", count: 64)
        let identity = LocalIdentityDocument(
            jobID: legacyJob.id.uuidString,
            source: LocalSourceIdentity(
                sourceSHA256: hex, sourceByteCount: 1_024, sourceLocator: "/tmp/sample.wav",
                normalizationProfile: .current,
                decoder: LocalDecoderIdentity(executablePath: "/opt/homebrew/bin/ffmpeg", versionLine: "ffmpeg", signature: "sig"),
                sliceStartSeconds: nil, workStartSample: 0, workEndSample: workEnd
            ),
            normalizationProfile: .current,
            inference: LocalInferenceIdentity(
                runtimeKind: "mlx-audio", modelID: ASRModelDescriptor.appleSiliconDefault.id,
                modelRevision: "rev1", modelManifestDigest: hex, language: "Chinese",
                promptDigest: hex, termsDigest: hex, promptChannel: LocalPromptChannel.none,
                allowMissingPrompt: false, maximumTokens: ASRRequest.defaultMaximumTokens,
                samplerDigest: hex, mlxVersion: "0.1", mlxAudioVersion: "0.1"
            ),
            presentation: LocalPresentationOptions(
                openCCConfiguration: "s2tw.json", outputLocatorHint: "/tmp/out.txt", jobUUID: legacyJob.id.uuidString
            )
        )
        let rootPlan = LocalRootPlan(
            rootID: "root-0001", order: 0, startSample: 0, endSample: workEnd, pcmSHA256: hex,
            audioRelativePath: "audio/root-0001.wav", stateRelativePath: "roots/root-0001.json",
            initialChunks: [LocalChunkPlan(nodeID: "c1", startSample: 0, endSample: workEnd)]
        )
        XCTAssertThrowsError(
            try LocalCheckpointPlanner.openOrFreeze(
                layout: LocalCheckpointLayout(recoveryDirectory: root),
                identity: identity,
                roots: [rootPlan],
                createdAt: "2026-12-16T00:00:00Z"
            )
        ) { error in
            guard case LocalCheckpointError.legacyV1Detected = error else {
                return XCTFail("Expected legacyV1Detected, got \(error)")
            }
        }
    }

    func testRejectsEmptyMalformedAndNonContiguousV1Checkpoints() throws {
        let directory = LocalChunkCheckpoint.directory(in: root)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try Data("{}".utf8).write(
            to: directory.appendingPathComponent("broken.chunks.json")
        )
        XCTAssertFalse(LocalChunkCheckpoint.containsUsableV1Checkpoint(in: root))

        try Data(
            """
            {
              "schemaVersion": 1,
              "fingerprint": "\(String(repeating: "b", count: 64))",
              "totalChunks": 2,
              "completedChunks": [
                {"index": 1, "text": "不連續。", "containsSkippedAudio": false}
              ]
            }
            """.utf8
        ).write(to: directory.appendingPathComponent("invalid.chunks.json"))
        XCTAssertFalse(LocalChunkCheckpoint.containsUsableV1Checkpoint(in: root))
    }
}
