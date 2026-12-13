import Foundation
import XCTest
@testable import RecordToTextApp
@testable import RecordToTextCore

private struct Build28FixedCredentialStore: GoogleAIStudioCredentialStoring {
    let key: String?
    func loadAPIKey() throws -> String? { key }
    func saveAPIKey(_ apiKey: String?) throws {}
}

private final class SlowSerialCredentialStore: GoogleAIStudioCredentialStoring, @unchecked Sendable {
    private let lock = NSLock()
    private var _stored: String?
    private var _savedSequence: [String?] = []
    private var firstSaveDelayed = false
    let firstSaveDelaySeconds: TimeInterval

    init(initialKey: String? = nil, firstSaveDelaySeconds: TimeInterval = 0.08) {
        self._stored = initialKey
        self.firstSaveDelaySeconds = firstSaveDelaySeconds
    }

    var storedAPIKey: String? { lock.withLock { _stored } }
    var savedSequence: [String?] { lock.withLock { _savedSequence } }

    func loadAPIKey() throws -> String? {
        lock.withLock { _stored }
    }

    func saveAPIKey(_ apiKey: String?) throws {
        let shouldDelay: Bool = lock.withLock {
            if !firstSaveDelayed {
                firstSaveDelayed = true
                return true
            }
            return false
        }
        if shouldDelay && firstSaveDelaySeconds > 0 {
            Thread.sleep(forTimeInterval: firstSaveDelaySeconds)
        }
        lock.withLock {
            _stored = apiKey
            _savedSequence.append(apiKey)
        }
    }
}

@MainActor
final class OptimizationSpec20261208Build28Tests: XCTestCase {
    private let busy429JSON = Data(
        #"{"error":{"code":429,"status":"RESOURCE_EXHAUSTED","message":"Resource exhausted"}}"#.utf8
    )
    private let unavailable503JSON = Data(
        #"{"error":{"code":503,"status":"UNAVAILABLE","message":"Service unavailable"}}"#.utf8
    )
    private let prohibitedJSON = Data(
        #"{"candidates":[{"finishReason":"PROHIBITED_CONTENT","content":{"parts":[]}}]}"#.utf8
    )

    private struct CloudFixture {
        let root: URL
        let paths: ApplicationPaths
        let source: URL
        let fakeGCloud: URL
        let runtime: ResolvedRuntime
    }

    private func makeCloudFixture(
        durationSeconds: Int = 2,
        vertexLocation: String = "global",
        vertexModelID: String = "gemini-4-neon"
    ) async throws -> CloudFixture {
        let root = try TestSupport.makeTemporaryDirectory()
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        let paths = ApplicationPaths(root: root.appendingPathComponent("Support"))
        let fakeGCloud = root.appendingPathComponent("fake-gcloud")
        try "#!/bin/sh\necho fixture-vertex-token\n".write(to: fakeGCloud, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: fakeGCloud.path)

        var settings = AppSettings.defaultValue(developerMode: true)
        settings.customGCloudPath = fakeGCloud.path
        settings.showNotificationWhenCompleted = false
        settings.revealInFinderWhenCompleted = false
        settings.openTextWhenCompleted = false
        settings.backendType = .vertexAI
        settings.vertexAIProjectID = "fixture-project"
        settings.vertexAILocation = vertexLocation
        settings.vertexAIModelID = vertexModelID
        try paths.createDirectories()
        try JSONRepository<AppSettings>(url: paths.settings).save(settings)

        let runtime = RuntimeEnvironment.candidate(paths: paths, settings: settings, bundledHelperURL: nil)
        let source = root.appendingPathComponent("fixture.wav")
        _ = try await ProcessRunner().run(
            executableURL: runtime.ffmpeg,
            arguments: [
                "-nostdin", "-hide_banner", "-loglevel", "error", "-y",
                "-f", "lavfi", "-i", "sine=frequency=440:duration=\(durationSeconds)",
                source.path
            ]
        )
        return CloudFixture(root: root, paths: paths, source: source, fakeGCloud: fakeGCloud, runtime: runtime)
    }

    private func makeSession() -> URLSession {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [RecoveryURLProtocol.self]
        return URLSession(configuration: config)
    }

    private func makeCloudCheckpoint(
        jobID: UUID,
        paths: ApplicationPaths,
        sourcePath: String,
        backendType: ASRBackendType,
        modelID: String,
        completedSegments: Int,
        totalSegments: Int
    ) throws -> (directory: URL, partialURL: URL) {
        let directory = paths.tempRecovery.appendingPathComponent(jobID.uuidString, isDirectory: true)
        let segmentsDir = directory.appendingPathComponent(RecoveryScanner.segmentsDirectoryName, isDirectory: true)
        try FileManager.default.createDirectory(at: segmentsDir, withIntermediateDirectories: true)

        var segmentRecords: [AudioSegmentRecord] = []
        var partialChunks: [String] = []
        for idx in 1...totalSegments {
            let start = Double((idx - 1) * 1_200)
            let end = Double(idx * 1_200)
            let outURL = segmentsDir.appendingPathComponent(String(format: "segment-%04d.txt", idx))
            if idx <= completedSegments {
                let text = "[00:00 - 20:00]\n講者 1：第 \(idx) 段已完成。"
                try Data(text.utf8).write(to: outURL)
                partialChunks.append(text)
                segmentRecords.append(
                    AudioSegmentRecord(
                        segmentIndex: idx,
                        segmentCount: totalSegments,
                        startSeconds: start,
                        endSeconds: end,
                        audioPath: "",
                        outputPath: outURL.path,
                        status: .completed,
                        completedEventCount: 1,
                        cloudMetadata: CloudTranscriptionMetadata(
                            requestedModelID: modelID,
                            effectiveModelID: modelID,
                            effectiveBackendType: backendType
                        ),
                        diagnostic: CloudSegmentDiagnostic(
                            startSeconds: start,
                            endSeconds: end,
                            outcome: .completed
                        )
                    )
                )
            } else {
                segmentRecords.append(
                    AudioSegmentRecord(
                        segmentIndex: idx,
                        segmentCount: totalSegments,
                        startSeconds: start,
                        endSeconds: end,
                        audioPath: "",
                        outputPath: outURL.path,
                        status: idx == completedSegments + 1 ? .failed : .planned,
                        failureMessage: idx == completedSegments + 1 ? "HTTP 429" : nil
                    )
                )
            }
        }

        let snapshot = makeCloudSnapshot(backendType:backendType, modelID:modelID,outputDirectory:paths.root.path)
        let owner = TranscriptionJob(sourcePath:sourcePath,snapshot:snapshot)
        for i in segmentRecords.indices where segmentRecords[i].status == .completed {
            segmentRecords[i].transcriptHash = try FileIntegrity.sha256(of:URL(fileURLWithPath:segmentRecords[i].outputPath))
        }
        var manifest = AudioSegmentManifest(
            schemaVersion: 3,
            jobID: jobID,
            sourceDurationSeconds: Double(totalSegments * 1_200),
            maximumSegmentDurationSeconds: 1_200,
            expectedSegmentCount: totalSegments,
            segments: segmentRecords
        )
        manifest.origin = CheckpointOrigin(job:owner,source:try RecordingID(checking: owner.sourceURL))
        try JSONEncoder().encode(manifest).write(
            to: directory.appendingPathComponent(RecoveryScanner.segmentManifestFileName)
        )

        let partialURL = directory.appendingPathComponent(RecoveryScanner.partialTranscriptFileName)
        try Data(partialChunks.joined(separator: "\n\n").utf8).write(to: partialURL)

        let metadata = RecoveryScanner.RecoveryMetadata(
            schemaVersion: 2,
            jobID: jobID,
            sourcePath: sourcePath,
            sourceSlice: nil,
            failureStage: TranscriptionStage.transcribing.rawValue,
            createdAt: Date(),
            technicalError: "HTTP 429",
            recoveryKind: "cloudCheckpoint",
            backendType: backendType,
            checkpointFile: RecoveryScanner.segmentManifestFileName,
            segmentsDirectory: RecoveryScanner.segmentsDirectoryName,
            partialTranscriptFile: RecoveryScanner.partialTranscriptFileName
        )
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        try encoder.encode(metadata).write(
            to: directory.appendingPathComponent(RecoveryScanner.recoveryJSONFileName)
        )
        return (directory, partialURL)
    }

    private func makeCloudSnapshot(
        backendType: ASRBackendType,
        modelID: String,
        thinkingLevel: GeminiThinkingLevel = .high,
        outputDirectory: String = "/tmp",
        includeSummary: Bool = false,
        fastFailover: Bool = true
    ) -> JobSnapshot {
        JobSnapshot(
            modelID: "local-placeholder",
            glossaryID: nil,
            glossaryName: nil,
            terms: [],
            prompt: "忠實轉錄",
            outputLocationMode: .fixedDirectory,
            outputDirectory: outputDirectory,
            keepRawTranscript: false,
            backendType: backendType,
            googleAIStudioModelID: backendType == .googleAIStudio ? modelID : "gemini-4-neon",
            vertexAIProjectID: "fixture-project",
            vertexAILocation: "global",
            vertexAIModelID: backendType == .vertexAI ? modelID : "gemini-4-neon",
            vertexAIIncludeSummary: includeSummary,
            geminiThinkingLevel: thinkingLevel,
            cloudFallbackPolicy: .disabled,
            vertexFastRateLimitFailover: fastFailover
        )
    }

    private func makeUnaryResponseJSON(
        text: String,
        finishReason: String = "STOP",
        promptTokens: Int = 1_000,
        candidatesTokens: Int = 500,
        thoughtsTokens: Int? = nil
    ) -> Data {
        var usageParts = [
            "\"promptTokenCount\":\(promptTokens)",
            "\"candidatesTokenCount\":\(candidatesTokens)",
            "\"totalTokenCount\":\(promptTokens + candidatesTokens + (thoughtsTokens ?? 0))"
        ]
        if let thoughtsTokens {
            usageParts.append("\"thoughtsTokenCount\":\(thoughtsTokens)")
        }
        let escapedText = text
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
            .replacingOccurrences(of: "\n", with: "\\n")
        let json = """
        {
          "candidates": [{
            "finishReason": "\(finishReason)",
            "content": {"parts": [{"text": "\(escapedText)"}]}
          }],
          "usageMetadata": {\(usageParts.joined(separator: ","))}
        }
        """
        return Data(json.utf8)
    }

    // MARK: - AC-01: Recovery Directory Inheritance

    func testAC01_CoolingDownRestartInheritsParentRecoveryAndAllowsThirdGenResend() async throws {
        let root = try TestSupport.makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let paths = ApplicationPaths(root: root.appendingPathComponent("Support"))
        try paths.createDirectories()
        let sourceURL = root.appendingPathComponent("interview.m4a")
        try Data("audio-placeholder".utf8).write(to: sourceURL)

        let snapshot = makeCloudSnapshot(backendType: .googleAIStudio, modelID: "gemini-4-neon", outputDirectory: root.path)
        var parent = TranscriptionJob(sourcePath: sourceURL.path, snapshot: snapshot, stage: .interrupted)
        let checkpoint = try makeCloudCheckpoint(
            jobID: parent.id,
            paths: paths,
            sourcePath: sourceURL.path,
            backendType: .googleAIStudio,
            modelID: "gemini-4-neon",
            completedSegments: 1,
            totalSegments: 2
        )
        parent.failure = JobFailure(
            stage: .transcribing,
            userMessage: "HTTP 429",
            technicalDetails: "HTTP 429",
            recoverable: true,
            recoveryDirectory: checkpoint.directory.path,
            partialTranscriptPath: checkpoint.partialURL.path
        )
        var parentRecovery = CloudServiceRecovery()
        parentRecovery.state = .paused
        parentRecovery.attempts = 2
        parentRecovery.waitedSeconds = 30
        parentRecovery.nextRetryAt = Date().addingTimeInterval(120)
        parentRecovery.serverNotBefore = Date().addingTimeInterval(120)
        parentRecovery.segmentIndex = 2
        parentRecovery.segmentCount = 2
        parentRecovery.completedSegmentCount = 1
        parentRecovery.resultUnknown = false
        parentRecovery.stopReason = .attemptsExhausted
        parent.serviceRecovery = parentRecovery
        parent.cloudDiagnostics = CloudJobDiagnostics.load(
            manifestURL: checkpoint.directory.appendingPathComponent(RecoveryScanner.segmentManifestFileName)
        )

        var child = try CloudJobContinuation.make(from: parent, paths: paths)
        XCTAssertEqual(child.resumeFromRecoveryDirectory, checkpoint.directory.path)
        XCTAssertEqual(child.serviceRecovery?.state, .coolingDown)
        XCTAssertEqual(child.serviceRecovery?.completedSegmentCount, 1)

        // Simulate app quitting while child is active in cooldown (Temp-Recovery/<childID> does NOT exist).
        child.stage = .validating
        parent.continuationJobID = child.id
        try JobPersistenceStore(ledgerURL: paths.jobLedger, recentURL: paths.recentJobs)
            .write(.init(revision: 1, jobs: [parent, child], recentJobs: [], recentHistoryLimit: 10))

        let restarted = AppViewModel(
            paths: paths,
            credentialStore: Build28FixedCredentialStore(key: "AIzaFixtureKey")
        )
        await restarted.waitForCredentialLoading()
        defer { Task { await restarted.stopAllForTermination() } }

        let interruptedChild = try XCTUnwrap(restarted.jobs.first(where: { $0.id == child.id }))
        XCTAssertEqual(interruptedChild.stage, .interrupted)
        XCTAssertEqual(interruptedChild.failure?.recoveryDirectory, checkpoint.directory.path)
        XCTAssertEqual(interruptedChild.failure?.partialTranscriptPath, checkpoint.partialURL.path)

        let thirdGen = try CloudJobContinuation.make(from: interruptedChild, paths: paths)
        XCTAssertEqual(thirdGen.resumeFromRecoveryDirectory, checkpoint.directory.path)
        XCTAssertEqual(thirdGen.continuationParentJobID, child.id)

        // Pre-upgrade broken ledger record (failure.recoveryDirectory == nil) also self-heals via resumeFromRecoveryDirectory.
        var preUpgradeBroken = interruptedChild
        preUpgradeBroken.failure = JobFailure(
            stage: .interrupted,
            userMessage: "interrupted",
            technicalDetails: "legacy",
            recoverable: true,
            recoveryDirectory: nil
        )
        let selfHealed = try CloudJobContinuation.make(from: preUpgradeBroken, paths: paths)
        XCTAssertEqual(selfHealed.resumeFromRecoveryDirectory, checkpoint.directory.path)

        await restarted.stopAllForTermination()
    }

    func testAC01_CancelDuringCooldownPreservesParentRecoveryAndOwnManifestTakesPriority() async throws {
        let fixture = try await makeCloudFixture(durationSeconds: 2)
        let paths = fixture.paths
        let snapshot = makeCloudSnapshot(backendType: .googleAIStudio, modelID: "gemini-4-neon", outputDirectory: fixture.root.path)

        var parent = TranscriptionJob(sourcePath: fixture.source.path, snapshot: snapshot, stage: .interrupted)
        let parentCheckpoint = try makeCloudCheckpoint(
            jobID: parent.id,
            paths: paths,
            sourcePath: fixture.source.path,
            backendType: .googleAIStudio,
            modelID: "gemini-4-neon",
            completedSegments: 1,
            totalSegments: 3
        )
        parent.failure = JobFailure(
            stage: .transcribing,
            userMessage: "429",
            technicalDetails: "429",
            recoverable: true,
            recoveryDirectory: parentCheckpoint.directory.path,
            partialTranscriptPath: parentCheckpoint.partialURL.path
        )
        var parentRecovery = CloudServiceRecovery()
        parentRecovery.state = .paused
        parentRecovery.attempts = 2
        parentRecovery.waitedSeconds = 30
        parentRecovery.nextRetryAt = Date().addingTimeInterval(60)
        parentRecovery.serverNotBefore = Date().addingTimeInterval(60)
        parentRecovery.segmentIndex = 2
        parentRecovery.segmentCount = 3
        parentRecovery.completedSegmentCount = 1
        parentRecovery.resultUnknown = false
        parentRecovery.stopReason = .attemptsExhausted
        parent.serviceRecovery = parentRecovery
        parent.cloudDiagnostics = CloudJobDiagnostics.load(
            manifestURL: parentCheckpoint.directory.appendingPathComponent(RecoveryScanner.segmentManifestFileName)
        )

        let child = try CloudJobContinuation.make(from: parent, paths: paths)
        // Direct helper check: metadata.jobID == parentID must pass when directory matches preferredRecoveryDirectory.
        let inheritedFailure = AppViewModel.cancellationRecoveryFailure(
            jobID: child.id,
            paths: paths,
            preferredRecoveryDirectory: child.resumeFromRecoveryDirectory
        )
        XCTAssertEqual(inheritedFailure?.recoveryDirectory, parentCheckpoint.directory.path)
        XCTAssertEqual(inheritedFailure?.partialTranscriptPath, parentCheckpoint.partialURL.path)

        // End-to-end cancel during cooldown via AppViewModel.resendCloudJob.
        try JobPersistenceStore(ledgerURL: paths.jobLedger, recentURL: paths.recentJobs)
            .write(.init(revision: 1, jobs: [parent], recentJobs: [], recentHistoryLimit: 10))
        let model = AppViewModel(
            paths: paths,
            credentialStore: Build28FixedCredentialStore(key: "AIzaFixtureKey")
        )
        await model.waitForCredentialLoading()
        model.resendCloudJob(parent.id, routeMode: .preserveOriginal)
        try await TestSupport.eventually { model.jobs.contains { $0.continuationParentJobID == parent.id } }
        let activeChildID = try XCTUnwrap(model.jobs.first(where: { $0.continuationParentJobID == parent.id })?.id)
        try await TestSupport.eventually {
            model.activeJobID == activeChildID
        }
        model.cancelCurrentJob()
        try await TestSupport.eventually {
            model.jobs.first(where: { $0.id == activeChildID })?.stage == .cancelled && model.activeJobID == nil
        }

        let cancelledChild = try XCTUnwrap(model.jobs.first(where: { $0.id == activeChildID }))
        XCTAssertEqual(cancelledChild.failure?.recoveryDirectory, parentCheckpoint.directory.path)
        XCTAssertEqual(cancelledChild.failure?.partialTranscriptPath, parentCheckpoint.partialURL.path)
        XCTAssertNotNil(cancelledChild.cloudDiagnostics, "Inherited cloudDiagnostics must not be wiped on cooldown cancel")

        let resent = try CloudJobContinuation.make(from: cancelledChild, paths: paths)
        XCTAssertEqual(resent.resumeFromRecoveryDirectory, parentCheckpoint.directory.path)

        // Empty own directory without manifest still falls back to parent directory.
        let emptyOwnDir = paths.tempRecovery.appendingPathComponent(child.id.uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: emptyOwnDir, withIntermediateDirectories: true)
        XCTAssertEqual(
            paths.resolveCloudRecoveryDirectory(
                jobID: child.id,
                inheritedRecoveryPath: parentCheckpoint.directory.path
            )?.path,
            parentCheckpoint.directory.path
        )

        // Once child writes its own valid checkpoint (e.g. 2/3 completed), child directory wins over parent.
        let childCheckpoint = try makeCloudCheckpoint(
            jobID: child.id,
            paths: paths,
            sourcePath: fixture.source.path,
            backendType: .googleAIStudio,
            modelID: "gemini-4-neon",
            completedSegments: 2,
            totalSegments: 3
        )
        let ownWinsFailure = AppViewModel.cancellationRecoveryFailure(
            jobID: child.id,
            paths: paths,
            preferredRecoveryDirectory: parentCheckpoint.directory.path
        )
        XCTAssertEqual(ownWinsFailure?.recoveryDirectory, childCheckpoint.directory.path)
        XCTAssertEqual(
            paths.resolveCloudRecoveryDirectory(
                jobID: child.id,
                inheritedRecoveryPath: parentCheckpoint.directory.path
            )?.path,
            childCheckpoint.directory.path
        )

        await model.stopAllForTermination()
    }

    func testAC01_PrePipelineFailurePreservesInheritedCloudAndLocalRecovery() async throws {
        let root = try TestSupport.makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let paths = ApplicationPaths(root: root.appendingPathComponent("Support"))
        try paths.createDirectories()
        let sourceURL = root.appendingPathComponent("meeting.wav")
        try Data("audio-placeholder".utf8).write(to: sourceURL)

        // 1) Cloud continuation child fails before TranscriptionEngine (missing ffmpeg -> RuntimeEnvironmentError).
        var brokenSettings = AppSettings.defaultValue(developerMode: true)
        brokenSettings.customPythonPath = root.appendingPathComponent("missing-python").path
        brokenSettings.customHelperPath = root.appendingPathComponent("missing-helper.py").path
        brokenSettings.showNotificationWhenCompleted = false
        try JSONRepository<AppSettings>(url: paths.settings).save(brokenSettings)

        let cloudSnapshot = makeCloudSnapshot(backendType: .googleAIStudio, modelID: "gemini-4-neon", outputDirectory: root.path)
        let cloudParentID = UUID()
        let cloudParentCP = try makeCloudCheckpoint(
            jobID: cloudParentID,
            paths: paths,
            sourcePath: sourceURL.path,
            backendType: .googleAIStudio,
            modelID: "gemini-4-neon",
            completedSegments: 1,
            totalSegments: 2
        )
        var cloudChild = TranscriptionJob(
            sourcePath: sourceURL.path,
            snapshot: cloudSnapshot,
            stage: .queued,
            resumeFromRecoveryDirectory: cloudParentCP.directory.path
        )
        cloudChild.continuationParentJobID = cloudParentID
        cloudChild.checkpointOwnerID = cloudParentID
        cloudChild.cloudDiagnostics = CloudJobDiagnostics.load(
            manifestURL: cloudParentCP.directory.appendingPathComponent(RecoveryScanner.segmentManifestFileName)
        )

        // 2) Local Qwen continuation child with valid chunk checkpoint in parent directory fails before engine.
        let localParentID = UUID()
        let localParentDir = paths.tempRecovery.appendingPathComponent(localParentID.uuidString, isDirectory: true)
        let localChunksDir = try LocalChunkCheckpoint.createSecureDirectory(in: localParentDir)
        try Data(
            """
            {
              "schemaVersion": 1,
              "fingerprint": "\(String(repeating: "a", count: 64))",
              "totalChunks": 3,
              "completedChunks": [
                {"index": 0, "text": "第一塊已完成。", "containsSkippedAudio": false}
              ]
            }
            """.utf8
        ).write(to: localChunksDir.appendingPathComponent("segment-0001-of-0001.chunks.json"))

        let localSnapshot = JobSnapshot(
            modelID: "mlx-community/Qwen3-ASR-1.7B-8bit",
            glossaryID: nil,
            glossaryName: nil,
            terms: [],
            prompt: "",
            outputLocationMode: .fixedDirectory,
            outputDirectory: root.path,
            keepRawTranscript: false,
            backendType: .localQwen
        )
        var localChild = TranscriptionJob(
            sourcePath: sourceURL.path,
            snapshot: localSnapshot,
            stage: .queued,
            resumeFromRecoveryDirectory: localParentDir.path
        )

        try JobPersistenceStore(ledgerURL: paths.jobLedger, recentURL: paths.recentJobs)
            .write(.init(revision: 1, jobs: [cloudChild, localChild], recentJobs: [], recentHistoryLimit: 10))

        // The old fixture omitted both parents. The new scheduler must retain the
        // recoverable data without treating missing links as authority to run.
        let unlinked = AppViewModel(
            paths: paths,
            credentialStore: Build28FixedCredentialStore(key: "AIzaFixtureKey"),
            includeSystemAudioTools: false
        )
        await unlinked.waitForCredentialLoading()
        unlinked.startQueuedJobs()
        XCTAssertFalse(unlinked.manualDrainRequested)
        XCTAssertNil(unlinked.activeJobID)
        XCTAssertEqual(unlinked.jobs.filter { $0.stage == .queued && $0.startedAt == nil }.count, 2)
        await unlinked.stopAllForTermination()

        // Restore a valid ledger and require explicit consent for the pending cloud child.
        var cloudParent = TranscriptionJob(id: cloudParentID, sourcePath: sourceURL.path,
            snapshot: cloudSnapshot, stage: .failed)
        cloudParent.failure = JobFailure(stage: .transcribing, userMessage: "fixture", technicalDetails: "",
            recoverable: true, recoveryDirectory: cloudParentCP.directory.path,
            partialTranscriptPath: cloudParentCP.partialURL.path)
        cloudParent.continuationJobID = cloudChild.id
        cloudParent.continuationPending = true
        var localParent = TranscriptionJob(id: localParentID, sourcePath: sourceURL.path,
            snapshot: localSnapshot, stage: .failed)
        localParent.failure = JobFailure(stage: .transcribing, userMessage: "fixture", technicalDetails: "",
            recoverable: true, recoveryDirectory: localParentDir.path)
        localParent.continuationJobID = localChild.id
        localChild.continuationParentJobID = localParentID
        try JobPersistenceStore(ledgerURL: paths.jobLedger, recentURL: paths.recentJobs)
            .write(.init(revision: 20, jobs: [cloudParent, cloudChild, localParent, localChild],
                         recentJobs: [], recentHistoryLimit: 10))

        // Pass includeSystemAudioTools: false so RuntimeEnvironment.resolve fails before TranscriptionEngine.
        let model = AppViewModel(
            paths: paths,
            credentialStore: Build28FixedCredentialStore(key: "AIzaFixtureKey"),
            includeSystemAudioTools: false
        )
        await model.waitForCredentialLoading()

        XCTAssertTrue(model.queuePausedForRecovery)
        model.startQueuedJobs()
        XCTAssertFalse(model.manualDrainRequested)
        model.resendCloudJob(cloudParentID, routeMode: .preserveOriginal)
        try await TestSupport.eventually {
            model.jobs.first(where: { $0.id == cloudChild.id })?.stage == .failed &&
                model.activeJobID == nil && model.canRequestStart
        }

        let failedCloud = try XCTUnwrap(model.jobs.first(where: { $0.id == cloudChild.id }))
        XCTAssertEqual(failedCloud.failure?.recoveryDirectory, cloudParentCP.directory.path)
        XCTAssertEqual(failedCloud.failure?.partialTranscriptPath, cloudParentCP.partialURL.path)
        XCTAssertNotNil(failedCloud.cloudDiagnostics)
        XCTAssertTrue(CloudResumeCheckpointLoader.containsUsableCheckpoint(for: failedCloud, paths: paths))

        // Now run the local child (which also fails RuntimeEnvironment.resolve before engine).
        model.startQueuedJobs()
        try await TestSupport.eventually {
            model.jobs.first(where: { $0.id == localChild.id })?.stage == .failed && model.activeJobID == nil
        }

        let failedLocal = try XCTUnwrap(model.jobs.first(where: { $0.id == localChild.id }))
        XCTAssertEqual(failedLocal.failure?.recoveryDirectory, localParentDir.path)
        XCTAssertTrue(model.canResumeLocalQwenJob(failedLocal))

        await model.stopAllForTermination()
    }

    // MARK: - AC-02: ProcessRunner stdin & ffmpeg -nostdin

    func testAC02_ProcessRunnerClosesStdinImmediatelyForCat() async throws {
        let runner = ProcessRunner()
        let start = Date()
        let result = try await runner.run(
            executableURL: URL(fileURLWithPath: "/bin/cat"),
            arguments: [],
            timeout: 5
        )
        let elapsed = Date().timeIntervalSince(start)
        XCTAssertEqual(result.terminationStatus, 0)
        XCTAssertTrue(result.standardOutput.isEmpty)
        XCTAssertLessThan(elapsed, 3.0, "/bin/cat must hit immediate EOF on /dev/null stdin")
    }

    func testAC02_LocalDecoderIdentityUnchangedAndSilenceDetectSucceeds() async throws {
        let fixture = try await makeCloudFixture(durationSeconds: 2)
        let identity = try await LocalDecoderIdentity.capture(
            ffmpegURL: fixture.runtime.ffmpeg,
            runner: ProcessRunner()
        )
        XCTAssertFalse(identity.versionLine.isEmpty)
        XCTAssertEqual(identity.signature.count, 64)

        let detector = SilenceDetectionService(executableURL: fixture.runtime.ffmpeg, runner: ProcessRunner())
        let silences = try await detector.detect(sourceURL: fixture.source, durationSeconds: 2)
        XCTAssertEqual(silences.count, 0, "Continuous 440Hz sine should have no silence")
    }

    // MARK: - AC-03: Multi-gen Preserve Original Snapshot Restoration

    func testAC03_MultiGenPreserveOriginalRestoresClickedAncestorSettingsAndClearsStaleCooldown() async throws {
        let root = try TestSupport.makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let paths = ApplicationPaths(root: root.appendingPathComponent("Support"))
        try paths.createDirectories()
        let sourceURL = root.appendingPathComponent("long-recording.m4a")
        try Data("audio-placeholder".utf8).write(to: sourceURL)

        // Job A: Vertex AI · gemini-4-neon · high (completed 1/3)
        let snapshotA = makeCloudSnapshot(
            backendType: .vertexAI,
            modelID: "gemini-4-neon",
            thinkingLevel: .high,
            outputDirectory: root.path
        )
        var jobA = TranscriptionJob(sourcePath: sourceURL.path, snapshot: snapshotA, stage: .failed)
        let cpA = try makeCloudCheckpoint(
            jobID: jobA.id,
            paths: paths,
            sourcePath: sourceURL.path,
            backendType: .vertexAI,
            modelID: "gemini-4-neon",
            completedSegments: 1,
            totalSegments: 3
        )
        jobA.failure = JobFailure(
            stage: .transcribing,
            userMessage: "429",
            technicalDetails: "429",
            recoverable: true,
            recoveryDirectory: cpA.directory.path,
            partialTranscriptPath: cpA.partialURL.path
        )

        // Job B: continuation switched to Google AI Studio · gemini-4-carbon · medium (completed 2/3, failed with AI Studio cooldown)
        let snapshotB = makeCloudSnapshot(
            backendType: .googleAIStudio,
            modelID: "gemini-4-carbon",
            thinkingLevel: .medium,
            outputDirectory: root.path
        )
        var jobB = TranscriptionJob(
            sourcePath: sourceURL.path,
            snapshot: snapshotB,
            stage: .interrupted,
            resumeFromRecoveryDirectory: cpA.directory.path
        )
        jobB.continuationParentJobID = jobA.id
        jobA.continuationJobID = jobB.id
        let cpB = try makeCloudCheckpoint(
            jobID: jobB.id,
            paths: paths,
            sourcePath: sourceURL.path,
            backendType: .googleAIStudio,
            modelID: "gemini-4-carbon",
            completedSegments: 2,
            totalSegments: 3
        )
        jobB.failure = JobFailure(
            stage: .transcribing,
            userMessage: "AI Studio 429",
            technicalDetails: "AI Studio 429",
            recoverable: true,
            recoveryDirectory: cpB.directory.path,
            partialTranscriptPath: cpB.partialURL.path
        )
        let futureCooldown = Date().addingTimeInterval(180)
        var jobBRecovery = CloudServiceRecovery()
        jobBRecovery.state = .paused
        jobBRecovery.attempts = 2
        jobBRecovery.waitedSeconds = 30
        jobBRecovery.nextRetryAt = futureCooldown
        jobBRecovery.serverNotBefore = futureCooldown
        jobBRecovery.segmentIndex = 3
        jobBRecovery.segmentCount = 3
        jobBRecovery.completedSegmentCount = 2
        jobBRecovery.resultUnknown = false
        jobBRecovery.stopReason = .attemptsExhausted
        jobB.serviceRecovery = jobBRecovery

        // Case 1: Click Job A's「用原工作設定重試」
        try JobPersistenceStore(ledgerURL: paths.jobLedger, recentURL: paths.recentJobs)
            .write(.init(revision: 1, jobs: [jobA, jobB], recentJobs: [], recentHistoryLimit: 10))

        let model1 = AppViewModel(
            paths: paths,
            credentialStore: Build28FixedCredentialStore(key: "AIzaFixtureKey")
        )
        await model1.waitForCredentialLoading()
        // Prevent auto-execution so we can inspect the queued continuation Job C cleanly
        model1.setSetting(\.customGCloudPath, to: root.appendingPathComponent("nonexistent-gcloud").path)
        model1.resendCloudJob(jobA.id, routeMode: .preserveOriginal)
        try await TestSupport.eventually { model1.jobs.contains { $0.continuationParentJobID == jobB.id } }

        let jobCFromA = try XCTUnwrap(model1.jobs.first(where: { $0.continuationParentJobID == jobB.id }))
        XCTAssertEqual(jobCFromA.resumeFromRecoveryDirectory, cpB.directory.path, "Must keep Job B's newer 2/3 checkpoint")
        XCTAssertEqual(jobCFromA.snapshot.backendType, .vertexAI)
        XCTAssertEqual(jobCFromA.snapshot.vertexAIModelID, "gemini-4-neon")
        XCTAssertEqual(jobCFromA.snapshot.geminiThinkingLevel, .high)
        XCTAssertNil(jobCFromA.serviceRecovery, "Switching quota route back to Vertex AI must clear AI Studio cooldown")
        XCTAssertTrue(jobCFromA.logLines.contains(where: { $0.contains("改回原工作雲端設定") }))
        await model1.stopAllForTermination()
        // Both cases use the same verified segment URLs. Complete the real quit
        // sequence before resetting the fixture so no previous writer can win.
        try await model1.saveLatestJobsForTermination()

        // Case 2: Click Job B's「用原工作設定重試」
        try JobPersistenceStore(ledgerURL: paths.jobLedger, recentURL: paths.recentJobs)
            .write(.init(revision: 1, jobs: [jobA, jobB], recentJobs: [], recentHistoryLimit: 10))
        let model2 = AppViewModel(
            paths: paths,
            credentialStore: Build28FixedCredentialStore(key: "AIzaFixtureKey")
        )
        await model2.waitForCredentialLoading()
        model2.resendCloudJob(jobB.id, routeMode: .preserveOriginal)
        try await TestSupport.eventually { model2.jobs.contains { $0.continuationParentJobID == jobB.id } }

        let jobCFromB = try XCTUnwrap(model2.jobs.first(where: { $0.continuationParentJobID == jobB.id }))
        XCTAssertEqual(jobCFromB.resumeFromRecoveryDirectory, cpB.directory.path)
        XCTAssertEqual(jobCFromB.snapshot.backendType, .googleAIStudio)
        XCTAssertEqual(jobCFromB.snapshot.googleAIStudioModelID, "gemini-4-carbon")
        XCTAssertEqual(jobCFromB.snapshot.geminiThinkingLevel, .medium)
        XCTAssertEqual(jobCFromB.serviceRecovery?.state, .coolingDown, "Same AI Studio quota route must retain cooldown")
        await model2.stopAllForTermination()
        try await model2.saveLatestJobsForTermination()
    }

    // MARK: - AC-04: Vertex Summary Sticky AI Studio Failover & Retry Count

    func testAC04_StickyAIStudioSummaryFailsOverToBackupVertexAndStopsOnSafetyBlock() async throws {
        // Subcase 1: Seg 1 switches to sticky AI Studio, summary hits AI Studio 429 -> fails over to Tier-2 Vertex Carbon.
        let fixture = try await makeCloudFixture(durationSeconds: 2, vertexModelID: "gemini-4-neon")
        let session = makeSession()
        defer { session.invalidateAndCancel(); RecoveryURLProtocol.handler = nil }

        let clock = RecoveryClock()
        let events = RecoveryValue<[String]>([])
        let aiStudioCalls = RecoveryValue<Int>(0)
        RecoveryURLProtocol.handler = { request in
            let url = request.url!.absoluteString
            if url.contains("aiplatform.googleapis.com") && url.contains("gemini-4-neon") {
                events.value.append("vertex-neon-429")
                return (429, self.busy429JSON)
            }
            if url.contains("generativelanguage.googleapis.com") && url.contains("gemini-4-neon:generateContent") {
                aiStudioCalls.value += 1
                if aiStudioCalls.value == 1 {
                    events.value.append("aistudio-seg1-ok")
                    return (200, self.makeUnaryResponseJSON(text: "[00:00 - 00:02]\n講者 1：這是第一段逐字稿。"))
                } else {
                    events.value.append("aistudio-summary-429")
                    return (429, self.busy429JSON)
                }
            }
            if url.contains("aiplatform.googleapis.com") && url.contains("gemini-4-carbon") {
                events.value.append("vertex-carbon-summary-ok")
                return (200, self.makeUnaryResponseJSON(text: "這是 Vertex Carbon 備援完成的摘要。"))
            }
            return (404, Data())
        }

        let aiStudioBackend = GoogleAIStudioBackend(
            networkEnvironment: clock.environment(),
            urlSession: session,
            configuration: .init(apiKey: "AIzaKey", useFilesAPI: false, useStreamingSSE: false)
        )
        let vertexBackend = VertexAIGeminiBackend(
            networkEnvironment: clock.environment(),
            authService: GCloudAuthService(customGCloudPath: fixture.fakeGCloud.path),
            urlSession: session,
            configuration: .init(
                projectID: "fixture-project",
                modelID: "gemini-4-neon",
                includeSummary: true,
                rateLimitFastFailover: true
            )
        )
        let engine = TranscriptionEngine(
            cloudNetworkEnvironment: clock.environment(),
            runtime: fixture.runtime,
            paths: fixture.paths,
            googleAIStudioBackend: aiStudioBackend,
            vertexAIBackend: vertexBackend,
            cloudAdaptiveMinimumChildDuration: 1
        )
        var snapshot = makeCloudSnapshot(
            backendType: .vertexAI,
            modelID: "gemini-4-neon",
            outputDirectory: fixture.root.path,
            includeSummary: true,
            fastFailover: true
        )
        snapshot = snapshot.withGoogleAIStudioAPIKey("AIzaKey")
        let job = TranscriptionJob(sourcePath: fixture.source.path, snapshot: snapshot)

        let result = try await engine.run(job: job, persistCompletion: { _ in false }) { _ in }
        let outText = try String(contentsOf: result.outputURL, encoding: .utf8)
        XCTAssertTrue(outText.contains("這是 Vertex Carbon 備援完成的摘要。"))
        XCTAssertTrue(outText.contains("這是第一段逐字稿。"))
        XCTAssertEqual(
            events.value,
            [
                "vertex-neon-429", "vertex-neon-429",
                "aistudio-seg1-ok",
                "aistudio-summary-429", "aistudio-summary-429",
                "vertex-carbon-summary-ok"
            ]
        )
        let summaryMeta = try XCTUnwrap(result.cloudSegmentMetadata.first(where: { $0.isSummary == true }))
        XCTAssertEqual(summaryMeta.effectiveModelID, "gemini-4-carbon")
        XCTAssertEqual(summaryMeta.effectiveBackendType, .vertexAI)
        XCTAssertEqual(summaryMeta.retryCount, 2, "Two failed sticky AI Studio sends become priorRetryCount=2")

        // Subcase 2: Sticky AI Studio summary hits prohibitedContent -> must NOT fall back to Vertex Carbon.
        let safetyEvents = RecoveryValue<[String]>([])
        let safetyAIStudioCalls = RecoveryValue<Int>(0)
        RecoveryURLProtocol.handler = { request in
            let url = request.url!.absoluteString
            if url.contains("aiplatform.googleapis.com") && url.contains("gemini-4-neon") {
                return (429, self.busy429JSON)
            }
            if url.contains("generativelanguage.googleapis.com") && url.contains("gemini-4-neon:generateContent") {
                safetyAIStudioCalls.value += 1
                if safetyAIStudioCalls.value == 1 {
                    return (200, self.makeUnaryResponseJSON(text: "[00:00 - 00:02]\n講者 1：正常逐字稿。"))
                }
                safetyEvents.value.append("aistudio-summary-prohibited")
                return (200, self.prohibitedJSON)
            }
            if url.contains("aiplatform.googleapis.com") && url.contains("gemini-4-carbon") {
                safetyEvents.value.append("vertex-carbon-should-not-run")
                return (200, self.makeUnaryResponseJSON(text: "不應執行"))
            }
            return (404, Data())
        }

        let job2 = TranscriptionJob(sourcePath: fixture.source.path, snapshot: snapshot)
        let result2 = try await engine.run(job: job2, persistCompletion: { _ in false }) { _ in }
        XCTAssertEqual(safetyEvents.value, ["aistudio-summary-prohibited"])
        let outText2 = try String(contentsOf: result2.outputURL, encoding: .utf8)
        XCTAssertFalse(outText2.contains("不應執行"))
        XCTAssertTrue(outText2.contains("正常逐字稿"))
    }

    func testAC04_SummaryRetryCountExactForSameBackendAndCrossRouteFailover() async throws {
        let fixture = try await makeCloudFixture(durationSeconds: 2, vertexModelID: "gemini-4-neon")
        let session = makeSession()
        defer { session.invalidateAndCancel(); RecoveryURLProtocol.handler = nil }

        let clock = RecoveryClock()
        let aiStudioBackend = GoogleAIStudioBackend(
            networkEnvironment: clock.environment(),
            urlSession: session,
            configuration: .init(apiKey: "AIzaKey", useFilesAPI: false, useStreamingSSE: false)
        )
        let vertexBackend = VertexAIGeminiBackend(
            networkEnvironment: clock.environment(),
            authService: GCloudAuthService(customGCloudPath: fixture.fakeGCloud.path),
            urlSession: session,
            configuration: .init(
                projectID: "fixture-project",
                modelID: "gemini-4-neon",
                includeSummary: true,
                rateLimitFastFailover: true
            )
        )
        let engine = TranscriptionEngine(
            cloudNetworkEnvironment: clock.environment(),
            runtime: fixture.runtime,
            paths: fixture.paths,
            googleAIStudioBackend: aiStudioBackend,
            vertexAIBackend: vertexBackend,
            cloudAdaptiveMinimumChildDuration: 1
        )
        var snapshot = makeCloudSnapshot(
            backendType: .vertexAI,
            modelID: "gemini-4-neon",
            outputDirectory: fixture.root.path,
            includeSummary: true,
            fastFailover: true
        )
        snapshot = snapshot.withGoogleAIStudioAPIKey("AIzaKey")

        // Case 1: Same-backend 1 HTTP 503 retry -> summary retryCount == 1 (NOT 2).
        let vertexCalls = RecoveryValue<Int>(0)
        RecoveryURLProtocol.handler = { request in
            let url = request.url!.absoluteString
            if url.contains("aiplatform.googleapis.com") && url.contains("gemini-4-neon") {
                vertexCalls.value += 1
                if vertexCalls.value == 1 {
                    return (200, Data("data: {\"candidates\":[{\"finishReason\":\"STOP\",\"content\":{\"parts\":[{\"text\":\"[00:00 - 00:02]\\n講者 1：逐字稿內容。\"}]}}]}\n\n".utf8))
                } else if vertexCalls.value == 2 {
                    return (503, self.unavailable503JSON)
                } else {
                    return (200, self.makeUnaryResponseJSON(text: "重試一次成功的摘要。"))
                }
            }
            return (404, Data())
        }
        let job1 = TranscriptionJob(sourcePath: fixture.source.path, snapshot: snapshot)
        let res1 = try await engine.run(job: job1, persistCompletion: { _ in false }) { _ in }
        let summaryMeta1 = try XCTUnwrap(res1.cloudSegmentMetadata.first(where: { $0.isSummary == true }))
        XCTAssertEqual(summaryMeta1.retryCount, 1, "Single 503 retry must record retryCount=1, not 2")

        // Case 2: Primary Vertex summary fails 2 sends (429) -> AI Studio fails 1 send (503) then succeeds -> retryCount == 3.
        let vertexCalls2 = RecoveryValue<Int>(0)
        let studioCalls2 = RecoveryValue<Int>(0)
        RecoveryURLProtocol.handler = { request in
            let url = request.url!.absoluteString
            if url.contains("aiplatform.googleapis.com") && url.contains("gemini-4-neon") {
                vertexCalls2.value += 1
                if vertexCalls2.value == 1 {
                    return (200, Data("data: {\"candidates\":[{\"finishReason\":\"STOP\",\"content\":{\"parts\":[{\"text\":\"[00:00 - 00:02]\\n講者 1：第二份逐字稿。\"}]}}]}\n\n".utf8))
                }
                return (429, self.busy429JSON)
            }
            if url.contains("generativelanguage.googleapis.com") && url.contains("gemini-4-neon:generateContent") {
                studioCalls2.value += 1
                if studioCalls2.value == 1 {
                    return (503, self.unavailable503JSON)
                }
                return (200, self.makeUnaryResponseJSON(text: "跨路由且重試一次的摘要。"))
            }
            return (404, Data())
        }
        let job2 = TranscriptionJob(sourcePath: fixture.source.path, snapshot: snapshot)
        let res2 = try await engine.run(job: job2, persistCompletion: { _ in false }) { _ in }
        let summaryMeta2 = try XCTUnwrap(res2.cloudSegmentMetadata.first(where: { $0.isSummary == true }))
        XCTAssertEqual(summaryMeta2.effectiveBackendType, .googleAIStudio)
        XCTAssertEqual(summaryMeta2.retryCount, 3, "2 failed Vertex sends + 1 AI Studio 503 retry must equal 3")
    }

    // MARK: - AC-06.1 & AC-06.2: Cross-Model & Cross-Pause Truncated Cost Accounting

    func testAC06_1_CrossModelDiscardedTruncatedCostUsesOriginalModelRate() throws {
        // Priced models: parent gemini-3.1-pro (high rate) truncated -> two gemini-3.6-flash (low rate) children.
        let parentDiscardedUsage = CloudUsageMetadata(
            promptTokenCount: 10_000,
            candidatesTokenCount: 64_000,
            totalTokenCount: 74_000
        )
        let childUsage = CloudUsageMetadata(
            promptTokenCount: 5_000,
            candidatesTokenCount: 8_000,
            totalTokenCount: 13_000
        )

        let child1 = CloudTranscriptionMetadata(
            requestedModelID: "gemini-3.1-pro",
            effectiveModelID: "gemini-3.6-flash",
            usage: childUsage
        ).withDiscardedTruncatedEntries([
            CloudDiscardedModelUsage(modelID: "gemini-3.1-pro", usage: parentDiscardedUsage)
        ])
        let child2 = CloudTranscriptionMetadata(
            requestedModelID: "gemini-3.1-pro",
            effectiveModelID: "gemini-3.6-flash",
            usage: childUsage
        )

        let actualTotal = try XCTUnwrap(CloudTranscriptionMetadataAggregator.totalEstimatedCostUSD([child1, child2]))
        let expectedTotal = try XCTUnwrap(parentDiscardedUsage.estimatedCostUSD(modelID: "gemini-3.1-pro"))
            + 2 * (try XCTUnwrap(childUsage.estimatedCostUSD(modelID: "gemini-3.6-flash")))
        XCTAssertEqual(actualTotal, expectedTotal, accuracy: 1e-12)

        let underestimatedAtChildRate = try XCTUnwrap(parentDiscardedUsage.estimatedCostUSD(modelID: "gemini-3.6-flash"))
            + 2 * (try XCTUnwrap(childUsage.estimatedCostUSD(modelID: "gemini-3.6-flash")))
        XCTAssertGreaterThan(actualTotal, underestimatedAtChildRate + 0.25)

        // JSON round-trip preserves discardedTruncatedByModel and backward-compatible discardedTruncatedUsage.
        let roundTripped = try JSONDecoder().decode(CloudTranscriptionMetadata.self, from: JSONEncoder().encode(child1))
        XCTAssertEqual(roundTripped, child1)
        XCTAssertEqual(roundTripped.discardedTruncatedUsage, parentDiscardedUsage)

        // Unpriced Gemini 4 discarded parent must NOT be mispriced at a priced child's rate.
        let unpricedChild = CloudTranscriptionMetadata(
            requestedModelID: "gemini-4-neon",
            effectiveModelID: "gemini-3.6-flash",
            usage: childUsage
        ).withDiscardedTruncatedEntries([
            CloudDiscardedModelUsage(modelID: "gemini-4-neon", usage: parentDiscardedUsage)
        ])
        XCTAssertNil(CloudTranscriptionMetadataAggregator.totalEstimatedCostUSD([unpricedChild]))
        XCTAssertEqual(unpricedChild.discardedTruncatedByModel?.first?.modelID, "gemini-4-neon")
        let totalUsage = CloudTranscriptionMetadataAggregator.totalUsage([unpricedChild])
        XCTAssertEqual(totalUsage?.totalTokenCount, 87_000)

        // Legacy metadata without discardedTruncatedByModel still bills discardedTruncatedUsage at effectiveModelID.
        let legacyMeta = CloudTranscriptionMetadata(
            requestedModelID: "gemini-3.8-flash",
            effectiveModelID: "gemini-3.8-flash",
            usage: childUsage,
            discardedTruncatedUsage: parentDiscardedUsage
        )
        let legacyCost = try XCTUnwrap(CloudTranscriptionMetadataAggregator.totalEstimatedCostUSD([legacyMeta]))
        let expectedLegacy = try XCTUnwrap(childUsage.estimatedCostUSD(modelID: "gemini-3.8-flash"))
            + (try XCTUnwrap(parentDiscardedUsage.estimatedCostUSD(modelID: "gemini-3.8-flash")))
        XCTAssertEqual(legacyCost, expectedLegacy, accuracy: 1e-12)
    }

    func testAC06_2_CrossPauseResumePreservesPendingDiscardedUsageExactlyOnce() async throws {
        let fixture = try await makeCloudFixture(durationSeconds: 4)
        let session = makeSession()
        defer { session.invalidateAndCancel(); RecoveryURLProtocol.handler = nil }

        let clock = RecoveryClock()
        let aiStudioBackend = GoogleAIStudioBackend(
            networkEnvironment: clock.environment(),
            urlSession: session,
            configuration: .init(apiKey: "AIzaKey", modelID: "gemini-3.8-flash", useFilesAPI: false, useStreamingSSE: false)
        )
        let engine = TranscriptionEngine(
            cloudNetworkEnvironment: clock.environment(),
            runtime: fixture.runtime,
            paths: fixture.paths,
            googleAIStudioBackend: aiStudioBackend,
            maximumASRSegmentDuration: 2,
            cloudAdaptiveMinimumChildDuration: 0.5
        )

        let seg1Usage = CloudUsageMetadata(promptTokenCount: 2_000, candidatesTokenCount: 1_000, totalTokenCount: 3_000)
        let parentTruncatedUsage = CloudUsageMetadata(promptTokenCount: 10_000, candidatesTokenCount: 64_000, totalTokenCount: 74_000)
        let childUsage = CloudUsageMetadata(promptTokenCount: 5_000, candidatesTokenCount: 8_000, totalTokenCount: 13_000)

        // Run 1 (gemini-3.8-flash):
        // Call 1 (Seg 1) -> STOP
        // Call 2 (Seg 2 parent) -> MAX_TOKENS (splits into Seg 2 & Seg 3)
        // Call 3+ (Seg 2 first split child) -> 402 billing failure (pauses/fails immediately, preserving manifest)
        let run1Calls = RecoveryValue<Int>(0)
        RecoveryURLProtocol.handler = { _ in
            run1Calls.value += 1
            switch run1Calls.value {
            case 1:
                return (200, self.makeUnaryResponseJSON(
                    text: "[00:00 - 00:02]\n講者 1：第一段完成。",
                    promptTokens: 2_000,
                    candidatesTokens: 1_000
                ))
            case 2:
                return (200, self.makeUnaryResponseJSON(
                    text: "[00:02 - 00:04]\n講者 1：截斷內容",
                    finishReason: "MAX_TOKENS",
                    promptTokens: 10_000,
                    candidatesTokens: 64_000
                ))
            default:
                return (402, Data(#"{"error":{"code":402,"message":"Billing paused"}}"#.utf8))
            }
        }

        var job1Snapshot = makeCloudSnapshot(
            backendType: .googleAIStudio,
            modelID: "gemini-3.8-flash",
            outputDirectory: fixture.root.path
        )
        job1Snapshot = job1Snapshot.withGoogleAIStudioAPIKey("AIzaKey")
        var job1 = TranscriptionJob(sourcePath: fixture.source.path, snapshot: job1Snapshot)

        var preservedRecoveryURL: URL?
        do {
            _ = try await engine.run(job: job1, persistCompletion: { _ in false }) { _ in }
            XCTFail("Expected Run 1 to stop after MAX_TOKENS split and child failure")
        } catch let error as PipelineExecutionError {
            preservedRecoveryURL = error.recoveryDirectory
            job1.stage = .failed
            job1.failure = JobFailure(
                stage: error.stage,
                userMessage: error.localizedDescription,
                technicalDetails: "paused",
                recoverable: true,
                recoveryDirectory: error.recoveryDirectory?.path
            )
        }

        let recoveryDir = try XCTUnwrap(preservedRecoveryURL)
        let manifestURL = recoveryDir.appendingPathComponent(RecoveryScanner.segmentManifestFileName)
        let savedManifest = try JSONDecoder().decode(AudioSegmentManifest.self, from: Data(contentsOf: manifestURL))
        XCTAssertEqual(savedManifest.segments.count, 3, "Seg 2 must have been split into Seg 2 & Seg 3")
        let pending = try XCTUnwrap(savedManifest.pendingDiscardedByRoot)
        XCTAssertEqual(pending.count, 1)
        let pendingEntry = try XCTUnwrap(pending.values.first?.first)
        XCTAssertEqual(pendingEntry.modelID, "gemini-3.8-flash")
        XCTAssertEqual(pendingEntry.usage, parentTruncatedUsage)

        // Run 2: Resume with downgraded model gemini-3.6-flash and complete Seg 2 & Seg 3.
        var downgradedSettings = AppSettings.defaultValue(developerMode: true)
        downgradedSettings.backendType = .googleAIStudio
        downgradedSettings.googleAIStudioModelID = "gemini-3.6-flash"
        var resumedJob = try CloudJobContinuation.make(
            from: job1,
            paths: fixture.paths,
            preferredCloudSettings: downgradedSettings
        )
        resumedJob.snapshot = resumedJob.snapshot.withGoogleAIStudioAPIKey("AIzaKey")

        let run2Calls = RecoveryValue<Int>(0)
        RecoveryURLProtocol.handler = { _ in
            run2Calls.value += 1
            let text = run2Calls.value == 1
                ? "[00:02 - 00:03]\n講者 1：第二段前半完成。"
                : "[00:03 - 00:04]\n講者 1：第二段後半完成。"
            return (200, self.makeUnaryResponseJSON(
                text: text,
                promptTokens: 5_000,
                candidatesTokens: 8_000
            ))
        }

        let finalResult = try await engine.run(job: resumedJob, persistCompletion: { _ in false }) { _ in }
        XCTAssertEqual(run2Calls.value, 2, "Segment 1 must be reused from checkpoint")

        let allMetadata = finalResult.cloudSegmentMetadata
        XCTAssertEqual(allMetadata.count, 3)

        // Pending discarded usage from Run 1 must be absorbed EXACTLY ONCE (on seg 2) with original gemini-3.8-flash model.
        let discardedEntries: [CloudDiscardedModelUsage] = allMetadata
            .compactMap { $0.discardedTruncatedByModel }
            .flatMap { $0 }
        XCTAssertEqual(discardedEntries.count, 1)
        XCTAssertEqual(discardedEntries[0].modelID, "gemini-3.8-flash")
        XCTAssertEqual(discardedEntries[0].usage, parentTruncatedUsage)

        let totalUsage = try XCTUnwrap(CloudTranscriptionMetadataAggregator.totalUsage(allMetadata))
        XCTAssertEqual(
            totalUsage.totalTokenCount,
            (seg1Usage.totalTokenCount ?? 0) + (parentTruncatedUsage.totalTokenCount ?? 0) + 2 * (childUsage.totalTokenCount ?? 0)
        )

        let actualCost = try XCTUnwrap(CloudTranscriptionMetadataAggregator.totalEstimatedCostUSD(allMetadata))
        let expectedCost = try XCTUnwrap(seg1Usage.estimatedCostUSD(modelID: "gemini-3.8-flash"))
            + (try XCTUnwrap(parentTruncatedUsage.estimatedCostUSD(modelID: "gemini-3.8-flash")))
            + 2 * (try XCTUnwrap(childUsage.estimatedCostUSD(modelID: "gemini-3.6-flash")))
        XCTAssertEqual(actualCost, expectedCost, accuracy: 1e-12)
    }

    // MARK: - AC-05: Failed API Key Draft Protection, Copy Consistency & Serialized Saves

    func testAC05_ConfirmedFailedDraftBlocksAutoSaveAndNoStaleManualSaveCopyRemains() throws {
        var testState = SettingsConnectionTestState()
        let failedContext = ConnectionProbeContext(
            backend: .googleAIStudio, credentialRevision: UUID(), modelID: "gemini-test"
        )
        let editedContext = ConnectionProbeContext(
            backend: .googleAIStudio, credentialRevision: UUID(), modelID: "gemini-test"
        )
        let token = testState.begin(context: failedContext)
        testState.complete(
            generation: token, currentContext: failedContext, succeeded: false, message: "驗證失敗：HTTP 403"
        )

        XCTAssertTrue(
            GoogleAIStudioAPIKeyDraftPolicy.isConfirmedFailedDraft(
                normalizedDraft: "AIzaBrokenKey222",
                credentialRevision: failedContext.credentialRevision,
                testState: testState
            )
        )
        XCTAssertNil(
            GoogleAIStudioAPIKeyDraftPolicy.pendingAutoSaveDraft(
                normalizedDraft: "AIzaBrokenKey222",
                normalizedInMemoryAPIKey: "AIzaValidKey111",
                credentialRevision: failedContext.credentialRevision,
                testState: testState
            ),
            "Confirmed failed draft must NOT overwrite existing Keychain key on window close"
        )
        let failedHint = try XCTUnwrap(
            GoogleAIStudioAPIKeyDraftPolicy.unsavedDraftHint(
                normalizedDraft: "AIzaBrokenKey222",
                normalizedInMemoryAPIKey: "AIzaValidKey111",
                credentialRevision: failedContext.credentialRevision,
                testState: testState
            )
        )
        XCTAssertTrue(failedHint.contains("關閉視窗不會自動覆蓋原設定"))

        // Editing the draft resumes auto-save eligibility.
        XCTAssertEqual(
            GoogleAIStudioAPIKeyDraftPolicy.pendingAutoSaveDraft(
                normalizedDraft: "AIzaEditedKey333",
                normalizedInMemoryAPIKey: "AIzaValidKey111",
                credentialRevision: editedContext.credentialRevision,
                testState: testState
            ),
            "AIzaEditedKey333"
        )
        let editedHint = try XCTUnwrap(
            GoogleAIStudioAPIKeyDraftPolicy.unsavedDraftHint(
                normalizedDraft: "AIzaEditedKey333",
                normalizedInMemoryAPIKey: "AIzaValidKey111",
                credentialRevision: editedContext.credentialRevision,
                testState: testState
            )
        )
        XCTAssertTrue(editedHint.contains("自動寫入 Keychain"))

        // Successful test on a draft still allows auto-save.
        let token2 = testState.begin(context: editedContext)
        testState.complete(generation: token2, currentContext: editedContext, succeeded: true, message: "連線成功")
        XCTAssertEqual(
            GoogleAIStudioAPIKeyDraftPolicy.pendingAutoSaveDraft(
                normalizedDraft: "AIzaEditedKey333",
                normalizedInMemoryAPIKey: "AIzaValidKey111",
                credentialRevision: editedContext.credentialRevision,
                testState: testState
            ),
            "AIzaEditedKey333"
        )

        testState.cancelForDisappear()
        XCTAssertNil(testState.context)

        // Verify stale manual-save copy is completely removed from Sources/.
        let repoRoot = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let sourcesDir = repoRoot.appendingPathComponent("Sources")
        let enumerator = try XCTUnwrap(FileManager.default.enumerator(at: sourcesDir, includingPropertiesForKeys: nil))
        let forbiddenPhrases = [
            "請記得按「儲存到 Keychain」",
            "貼上後請按「儲存到 Keychain」"
        ]
        for case let fileURL as URL in enumerator where fileURL.pathExtension == "swift" {
            let content = try String(contentsOf: fileURL, encoding: .utf8)
            for phrase in forbiddenPhrases {
                XCTAssertFalse(
                    content.contains(phrase),
                    "Stale copy '\(phrase)' must not remain in \(fileURL.lastPathComponent)"
                )
            }
        }
    }

    func testAC05_ConcurrentSetGoogleAIStudioAPIKeySerializesWithoutDroppingRequests() async throws {
        let root = try TestSupport.makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let paths = ApplicationPaths(root: root.appendingPathComponent("Support"))
        try paths.createDirectories()

        let store = SlowSerialCredentialStore(initialKey: nil, firstSaveDelaySeconds: 0.08)
        let model = AppViewModel(paths: paths, credentialStore: store)
        await model.waitForCredentialLoading()
        XCTAssertTrue(model.googleAIStudioCredentialStorageDescription.contains("關閉視窗即自動儲存"))

        let firstTask = Task { @MainActor in
            await model.setGoogleAIStudioAPIKey("AIzaFirst")
        }
        await Task.yield()
        let secondTask = Task { @MainActor in
            await model.setGoogleAIStudioAPIKey("AIzaSecond")
        }
        let firstResult = await firstTask.value
        let secondResult = await secondTask.value

        XCTAssertTrue(firstResult)
        XCTAssertTrue(secondResult, "Second concurrent save must NOT be dropped")
        XCTAssertEqual(store.savedSequence, ["AIzaFirst", "AIzaSecond"])
        XCTAssertEqual(store.storedAPIKey, "AIzaSecond")
        XCTAssertEqual(model.settings.googleAIStudioAPIKey, "AIzaSecond")
        XCTAssertFalse(model.isGoogleAIStudioCredentialSaving)

        // Verify waitForPendingCredentialSaves awaits an in-flight save before returning.
        let slowStore2 = SlowSerialCredentialStore(initialKey: "AIzaOld", firstSaveDelaySeconds: 0.08)
        let model2 = AppViewModel(paths: paths, credentialStore: slowStore2)
        await model2.waitForCredentialLoading()
        let bgSave = Task { @MainActor in
            await model2.setGoogleAIStudioAPIKey("AIzaFresh")
        }
        await Task.yield()
        await model2.waitForPendingCredentialSaves()
        XCTAssertEqual(model2.settings.googleAIStudioAPIKey, "AIzaFresh")
        XCTAssertEqual(slowStore2.storedAPIKey, "AIzaFresh")
        _ = await bgSave.value

        await model.stopAllForTermination()
        await model2.stopAllForTermination()
    }

    // MARK: - AC-06.3 & AC-06.4: RecentJobSummary Cost Badge & Privacy Redaction

    func testAC06_3_RecentJobSummaryDeveloperBadgesUseStoredMultiModelCost() throws {
        let proUsage = CloudUsageMetadata(promptTokenCount: 10_000, candidatesTokenCount: 64_000, totalTokenCount: 74_000)
        let flashUsage = CloudUsageMetadata(promptTokenCount: 5_000, candidatesTokenCount: 8_000, totalTokenCount: 13_000)
        let seg1 = CloudTranscriptionMetadata(
            requestedModelID: "gemini-3.1-pro",
            effectiveModelID: "gemini-3.6-flash",
            retryCount: 1,
            usage: flashUsage
        ).withDiscardedTruncatedEntries([
            CloudDiscardedModelUsage(modelID: "gemini-3.1-pro", usage: proUsage)
        ])
        let seg2 = CloudTranscriptionMetadata(
            requestedModelID: "gemini-3.1-pro",
            effectiveModelID: "gemini-3.6-flash",
            usage: flashUsage
        )

        let snapshot = makeCloudSnapshot(backendType: .googleAIStudio, modelID: "gemini-3.1-pro")
        var job = TranscriptionJob(sourcePath: "/tmp/fixture.m4a", snapshot: snapshot, stage: .completed)
        job.cloudSegmentMetadata = [seg1, seg2]

        let summary = RecentJobSummary(job: job)
        let expectedCost = try XCTUnwrap(CloudTranscriptionMetadataAggregator.totalEstimatedCostUSD([seg1, seg2]))
        XCTAssertEqual(try XCTUnwrap(summary.cloudEstimatedCostUSD), expectedCost, accuracy: 1e-12)

        let jobBadges = JobDebugClipboard.developerBadges(for: job)
        let summaryBadges = JobDebugClipboard.developerBadges(for: summary)
        XCTAssertEqual(summaryBadges, jobBadges)
        XCTAssertTrue(summaryBadges.contains("預估 \(CloudUsageMetadata.formatCostUSD(expectedCost))"))

        // Confirm it did NOT fall back to single-model gemini-3.6-flash rate.
        let wrongSingleModelCost = try XCTUnwrap(summary.cloudUsage?.estimatedCostUSD(modelID: "gemini-3.6-flash"))
        XCTAssertNotEqual(
            CloudUsageMetadata.formatCostUSD(expectedCost),
            CloudUsageMetadata.formatCostUSD(wrongSingleModelCost)
        )
    }

    func testAC06_4_DebugClipboardRedactsGCSBucketSliceDerivedNamesTwoCharChineseAndOrphanRecoveryHome() throws {
        let snapshot = JobSnapshot(
            modelID: "local-placeholder",
            glossaryID: nil,
            glossaryName: nil,
            terms: [],
            prompt: "",
            outputLocationMode: .fixedDirectory,
            outputDirectory: "/Users/chen/機密輸出",
            keepRawTranscript: false,
            outputFilenameSuffix: "_逐字稿",
            backendType: .vertexAI,
            vertexAIProjectID: "proj-1",
            vertexAILocation: "global",
            vertexAIModelID: "gemini-4-neon",
            vertexAIGCSBucket: "corp-secret-audio-bucket"
        )
        let slice = TranscriptionSourceSlice(startSeconds: 0, durationSeconds: 600, partIndex: 1, partCount: 2)
        var job = TranscriptionJob(
            sourcePath: "/Users/chen/機密客戶/王總.m4a",
            snapshot: snapshot,
            sourceSlice: slice,
            stage: .failed
        )
        job.failure = JobFailure(
            stage: .transcribing,
            userMessage: "上傳失敗：王總_逐字稿_第1-2段.txt",
            technicalDetails: "上傳至 gs://corp-secret-audio-bucket/jobs/123/王總.mp3 失敗；備援 gs://another-bucket/path/file.mp3；裸桶 corp-secret-audio-bucket；目標輸出 王總_逐字稿_第1-2段.txt；裸名 王總",
            recoverable: true
        )
        job.logLines = [
            "上傳至 gs://corp-secret-audio-bucket/jobs/123/王總.mp3 失敗；目標輸出 王總_逐字稿_第1-2段.txt；裸名 王總；摘要狀態檢查完成"
        ]

        let dumped = JobDebugClipboard.dump(job)
        for forbidden in [
            "chen",
            "機密客戶",
            "機密輸出",
            "corp-secret-audio-bucket",
            "another-bucket",
            "王總_逐字稿_第1-2段.txt",
            "王總"
        ] {
            XCTAssertFalse(dumped.contains(forbidden), "Redacted dump must not leak '\(forbidden)'")
        }
        XCTAssertTrue(dumped.contains("狀態：失敗"))
        XCTAssertTrue(dumped.contains("模型："))
        XCTAssertTrue(dumped.contains("摘要"))
        XCTAssertTrue(dumped.contains("gs://<gcs-bucket>/<redacted>"))

        // Reserved 2-char Chinese stem ("狀態.m4a") must redact filename while keeping "狀態：" header intact.
        var reservedJob = TranscriptionJob(sourcePath: "/Users/chen/狀態.m4a", snapshot: snapshot, stage: .failed)
        reservedJob.logLines = ["處理 狀態.m4a 時模型檢查失敗"]
        let reservedDump = JobDebugClipboard.dump(reservedJob)
        XCTAssertFalse(reservedDump.contains("狀態.m4a"))
        XCTAssertTrue(reservedDump.contains("狀態：失敗"))

        // Orphan RecoveryScanItem (sourcePath == nil) redacts /Users/<otheruser> and custom systemTempRoot.
        let orphanID = UUID()
        let orphanItem = RecoveryScanItem(
            jobID: orphanID,
            location: .tempRecovery,
            kind: .orphaned,
            directoryPath: "/Users/otheruser/Library/Application Support/record-to-text/Temp-Recovery/\(orphanID.uuidString)",
            summary: "孤立目錄位於 /Volumes/WorkScratch/rec2t-tmp/\(orphanID.uuidString)",
            detail: "額外參考路徑 /Users/thirduser/Desktop/secret.wav 與 /Users/Shared/public.wav",
            sourcePath: nil,
            hasNormalizedWAV: false,
            hasRecoveryJSON: false,
            hasSegmentManifest: false,
            recognizedFileNames: [],
            unknownEntryNames: []
        )
        let orphanDump = JobDebugClipboard.dump(orphanItem, systemTempRoot: "/Volumes/WorkScratch/rec2t-tmp")
        XCTAssertFalse(orphanDump.contains("otheruser"))
        XCTAssertFalse(orphanDump.contains("thirduser"))
        XCTAssertFalse(orphanDump.contains("WorkScratch"))
        XCTAssertTrue(orphanDump.contains("<home>/Library/Application Support/record-to-text/Temp-Recovery/"))
        XCTAssertTrue(orphanDump.contains("<tmp>/\(orphanID.uuidString)"))
        XCTAssertTrue(orphanDump.contains("/Users/Shared/public.wav"), "/Users/Shared must stay unredacted")
    }
}
