import Foundation
import XCTest
@testable import RecordToTextApp
@testable import RecordToTextCore

private struct FixedKeyCredentialStore: GoogleAIStudioCredentialStoring {
    let key: String?
    func loadAPIKey() throws -> String? { key }
    func saveAPIKey(_ apiKey: String?) throws {}
}

@MainActor
final class VertexFailoverAndContinuationTests: XCTestCase {
    private let busyJSON = Data(#"{"error":{"code":429,"status":"RESOURCE_EXHAUSTED","message":"Resource exhausted"}}"#.utf8)
    private let billing402JSON = Data(#"{"error":{"code":402,"message":"Billing account delinquent"}}"#.utf8)
    private let aiStudioSuccess = Data(
        #"{"candidates":[{"finishReason":"STOP","content":{"parts":[{"text":"[00:00 - 00:02]\n講者 1：AI Studio 接手成功。"}]}}]}"#.utf8
    )
    private let vertexCarbonSuccess = Data(
        "data: {\"candidates\":[{\"finishReason\":\"STOP\",\"content\":{\"parts\":[{\"text\":\"[00:00 - 00:02]\\n講者 1：Vertex Carbon 保底成功。\"}]}}]}\n\n".utf8
    )

    private struct FailoverFixture {
        let root: URL
        let paths: ApplicationPaths
        let source: URL
        let fakeGCloud: URL
    }

    private func makeFixture(durationSeconds: Int = 2) async throws -> FailoverFixture {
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
        settings.vertexAILocation = "global"
        settings.vertexAIModelID = "gemini-4-neon"
        try JSONRepository<AppSettings>(url: paths.settings).save(settings)

        let runtime = RuntimeEnvironment.candidate(paths: paths, settings: settings, bundledHelperURL: nil)
        let source = root.appendingPathComponent("fixture.wav")
        _ = try await ProcessRunner().run(
            executableURL: runtime.ffmpeg,
            arguments: ["-f", "lavfi", "-i", "sine=frequency=440:duration=\(durationSeconds)", "-y", source.path]
        )
        return FailoverFixture(root: root, paths: paths, source: source, fakeGCloud: fakeGCloud)
    }

    private func makeSession() -> URLSession {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [RecoveryURLProtocol.self]
        return URLSession(configuration: config)
    }

    func testVertex429RetriesOnceThenFailsOverToGoogleAIStudio() async throws {
        let fixture = try await makeFixture()
        let session = makeSession()
        defer { session.invalidateAndCancel(); RecoveryURLProtocol.handler = nil }

        let clock = RecoveryClock()
        let events = RecoveryValue<[String]>([])
        RecoveryURLProtocol.handler = { request in
            let url = request.url!.absoluteString
            if url.contains("aiplatform.googleapis.com") && url.contains("gemini-4-neon") {
                events.value.append("vertex-neon@\(Int(clock.seconds))")
                return (429, self.busyJSON)
            }
            if url.contains("generativelanguage.googleapis.com") && url.contains("gemini-4-neon:generateContent") {
                events.value.append("aistudio-neon@\(Int(clock.seconds))")
                return (200, self.aiStudioSuccess)
            }
            return (404, Data())
        }

        let aiStudioBackend = GoogleAIStudioBackend(
            networkEnvironment: clock.environment(),
            urlSession: session,
            configuration: .init(apiKey: "keychain-ai-studio-key", useFilesAPI: false, useStreamingSSE: false)
        )
        let vertexBackend = VertexAIGeminiBackend(
            networkEnvironment: clock.environment(),
            authService: GCloudAuthService(customGCloudPath: fixture.fakeGCloud.path),
            urlSession: session,
            configuration: .init(projectID: "fixture-project", modelID: "gemini-4-neon", rateLimitFastFailover: true)
        )
        let credStore = FixedKeyCredentialStore(key: "keychain-ai-studio-key")

        let model = AppViewModel(
            paths: fixture.paths,
            credentialStore: credStore,
            engineFactory: { runtime in
                TranscriptionEngine(
                    cloudNetworkEnvironment: clock.environment(),
                    runtime: runtime,
                    paths: fixture.paths,
                    googleAIStudioBackend: aiStudioBackend,
                    vertexAIBackend: vertexBackend,
                    cloudAdaptiveMinimumChildDuration: 1
                )
            }
        )
        await model.waitForCredentialLoading()
        model.setSetting(\.outputLocationMode, to: .fixedDirectory)
        model.setSetting(\.defaultOutputDirectory, to: fixture.root.path)
        model.addFiles([fixture.source])
        let jobID = try XCTUnwrap(model.jobs.first?.id)

        model.startQueuedJobs()
        try await TestSupport.eventually {
            model.jobs.first(where: { $0.id == jobID })?.stage == .completed && model.activeJobID == nil
        }

        XCTAssertEqual(events.value, ["vertex-neon@0", "vertex-neon@30", "aistudio-neon@30"])
        let completed = try XCTUnwrap(model.jobs.first(where: { $0.id == jobID }))
        let outputPath = try XCTUnwrap(completed.outputPath)
        let outText = try String(contentsOfFile: outputPath, encoding: .utf8)
        XCTAssertTrue(outText.contains("AI Studio 接手成功"))

        try await model.flushJobPersistence()
        let journalText = try String(contentsOf: fixture.paths.jobJournal, encoding: .utf8)
        XCTAssertFalse(journalText.contains("keychain-ai-studio-key"), "API key must never be persisted to job journal")
        await model.stopAllForTermination()
    }

    func testVertex429FallsBackToVertexCarbonWhenAIStudioReturns402() async throws {
        let fixture = try await makeFixture()
        let session = makeSession()
        defer { session.invalidateAndCancel(); RecoveryURLProtocol.handler = nil }

        let clock = RecoveryClock()
        let events = RecoveryValue<[String]>([])
        RecoveryURLProtocol.handler = { request in
            let url = request.url!.absoluteString
            if url.contains("aiplatform.googleapis.com") && url.contains("gemini-4-hydrogen") {
                events.value.append("vertex-hydrogen@\(Int(clock.seconds))")
                return (429, self.busyJSON)
            }
            if url.contains("generativelanguage.googleapis.com") && url.contains("gemini-4-hydrogen:generateContent") {
                events.value.append("aistudio-402@\(Int(clock.seconds))")
                return (402, self.billing402JSON)
            }
            if url.contains("aiplatform.googleapis.com") && url.contains("gemini-4-carbon") {
                events.value.append("vertex-carbon@\(Int(clock.seconds))")
                return (200, self.vertexCarbonSuccess)
            }
            return (404, Data())
        }

        let aiStudioBackend = GoogleAIStudioBackend(
            networkEnvironment: clock.environment(),
            urlSession: session,
            configuration: .init(apiKey: "keychain-ai-studio-key", useFilesAPI: false, useStreamingSSE: false)
        )
        let vertexBackend = VertexAIGeminiBackend(
            networkEnvironment: clock.environment(),
            authService: GCloudAuthService(customGCloudPath: fixture.fakeGCloud.path),
            urlSession: session,
            configuration: .init(projectID: "fixture-project", modelID: "gemini-4-hydrogen", thinkingLevel: .xhigh, rateLimitFastFailover: true)
        )
        let credStore = FixedKeyCredentialStore(key: "keychain-ai-studio-key")

        let model = AppViewModel(
            paths: fixture.paths,
            credentialStore: credStore,
            engineFactory: { runtime in
                TranscriptionEngine(
                    cloudNetworkEnvironment: clock.environment(),
                    runtime: runtime,
                    paths: fixture.paths,
                    googleAIStudioBackend: aiStudioBackend,
                    vertexAIBackend: vertexBackend,
                    cloudAdaptiveMinimumChildDuration: 1
                )
            }
        )
        await model.waitForCredentialLoading()
        model.setSetting(\.outputLocationMode, to: .fixedDirectory)
        model.setSetting(\.defaultOutputDirectory, to: fixture.root.path)
        model.setSetting(\.vertexAIModelID, to: "gemini-4-hydrogen")
        model.addFiles([fixture.source])
        let jobID = try XCTUnwrap(model.jobs.first?.id)

        model.startQueuedJobs()
        try await TestSupport.eventually {
            model.jobs.first(where: { $0.id == jobID })?.stage == .completed && model.activeJobID == nil
        }

        XCTAssertEqual(events.value, ["vertex-hydrogen@0", "vertex-hydrogen@30", "aistudio-402@30", "vertex-carbon@30"])
        let completed = try XCTUnwrap(model.jobs.first(where: { $0.id == jobID }))
        let outputPath = try XCTUnwrap(completed.outputPath)
        let outText = try String(contentsOfFile: outputPath, encoding: .utf8)
        XCTAssertTrue(outText.contains("Vertex Carbon 保底成功"))
        await model.stopAllForTermination()
    }

    func testManualContinuationAppliesUpdatedCloudBackendAndReusesCompletedVertexCheckpoint() async throws {
        let fixture = try await makeFixture(durationSeconds: 4)
        let recoveryDir = fixture.paths.tempRecovery.appendingPathComponent(UUID().uuidString, isDirectory: true)
        let segmentsDir = recoveryDir.appendingPathComponent("segments", isDirectory: true)
        try FileManager.default.createDirectory(at: segmentsDir, withIntermediateDirectories: true)

        let seg1Txt = segmentsDir.appendingPathComponent("segment-0001.txt")
        let seg2Txt = segmentsDir.appendingPathComponent("segment-0002.txt")
        try "[00:00 - 00:02]\n講者 1：第一段已完成保留。".write(to: seg1Txt, atomically: true, encoding: .utf8)

        let metadata = RecoveryScanner.RecoveryMetadata(
            schemaVersion: 2,
            jobID: UUID(uuidString: recoveryDir.lastPathComponent)!,
            sourcePath: fixture.source.path,
            sourceSlice: nil,
            failureStage: TranscriptionStage.transcribing.rawValue,
            createdAt: Date(),
            technicalError: "HTTP 429",
            recoveryKind: "cloudCheckpoint",
            backendType: .vertexAI,
            checkpointFile: RecoveryScanner.segmentManifestFileName,
            segmentsDirectory: RecoveryScanner.segmentsDirectoryName,
            partialTranscriptFile: RecoveryScanner.partialTranscriptFileName
        )
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        try encoder.encode(metadata).write(to: recoveryDir.appendingPathComponent(RecoveryScanner.recoveryJSONFileName))

        var manifest = AudioSegmentManifest(
            schemaVersion: 3,
            jobID: metadata.jobID,
            sourceDurationSeconds: 4,
            maximumSegmentDurationSeconds: 2,
            expectedSegmentCount: 2,
            segments: [
                AudioSegmentRecord(
                    segmentIndex: 1,
                    segmentCount: 2,
                    startSeconds: 0,
                    endSeconds: 2,
                    audioPath: segmentsDir.appendingPathComponent("segment-0001.mp3").path,
                    outputPath: seg1Txt.path,
                    status: .completed,
                    completedEventCount: 1,
                    cloudMetadata: .init(requestedModelID: "gemini-4-neon", effectiveModelID: "gemini-4-neon")
                ),
                AudioSegmentRecord(
                    segmentIndex: 2,
                    segmentCount: 2,
                    startSeconds: 2,
                    endSeconds: 4,
                    audioPath: segmentsDir.appendingPathComponent("segment-0002.mp3").path,
                    outputPath: seg2Txt.path,
                    status: .transcribing,
                    completedEventCount: 0
                )
            ]
        )


        let vertexSnapshot = JobSnapshot(
            modelID: "fixture",
            glossaryID: nil,
            glossaryName: nil,
            terms: [],
            prompt: "fixture",
            outputLocationMode: .fixedDirectory,
            outputDirectory: fixture.root.path,
            keepRawTranscript: false,
            backendType: .vertexAI,
            vertexAIProjectID: "fixture-project",
            vertexAILocation: "global",
            vertexAIModelID: "gemini-4-neon"
        )
        var pausedJob = TranscriptionJob(id: metadata.jobID, sourcePath: fixture.source.path, snapshot: vertexSnapshot)
        manifest.origin = CheckpointOrigin(job: pausedJob, source: try RecordingID(checking: fixture.source))
        manifest.segments[0].transcriptHash = try FileIntegrity.sha256(of: seg1Txt)
        try JSONEncoder().encode(manifest).write(to: recoveryDir.appendingPathComponent(RecoveryScanner.segmentManifestFileName))
        pausedJob.stage = .interrupted
        var recovery = CloudServiceRecovery()
        recovery.state = .paused
        recovery.stopReason = .attemptsExhausted
        recovery.completedSegmentCount = 1
        recovery.segmentCount = 2
        recovery.serverNotBefore = Date().addingTimeInterval(180)
        pausedJob.serviceRecovery = recovery
        pausedJob.failure = .init(
            stage: .transcribing,
            userMessage: "Google 仍忙碌",
            technicalDetails: "429",
            recoverable: true,
            recoveryDirectory: recoveryDir.path
        )

        var newSettings = AppSettings.defaultValue(developerMode: true)
        newSettings.backendType = .googleAIStudio
        newSettings.googleAIStudioModelID = "gemini-4-carbon"

        let continued = try CloudJobContinuation.make(
            from: pausedJob,
            paths: fixture.paths,
            preferredCloudSettings: newSettings
        )
        XCTAssertEqual(continued.snapshot.backendType, .googleAIStudio)
        XCTAssertEqual(continued.snapshot.googleAIStudioModelID, "gemini-4-carbon")
        XCTAssertEqual(continued.resumeFromRecoveryDirectory, recoveryDir.path)
        XCTAssertNil(continued.serviceRecovery, "Switching route must clear old Vertex serverNotBefore cooldown")

        let loaded = try CloudResumeCheckpointLoader.load(
            recoveryDirectory: recoveryDir,
            job: continued,
            sourceDuration: 4,
            sourceTimeOffset: 0,
            maximumSegmentDuration: 2,
            paths: fixture.paths,
            allowCrossCloudBackend: continued.continuationParentJobID != nil
        )
        XCTAssertEqual(loaded.reusableSegments.count, 1)
        XCTAssertEqual(loaded.reusableSegments[1]?.transcript, "[00:00 - 00:02]\n講者 1：第一段已完成保留。")
    }
}
