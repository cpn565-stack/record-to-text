import Foundation
import XCTest
@testable import RecordToTextApp
@testable import RecordToTextCore

private struct Batch2CredentialStore: GoogleAIStudioCredentialStoring {
    func loadAPIKey() throws -> String? { nil }
    func saveAPIKey(_ apiKey: String?) throws {}
}

final class OptimizationSpec20261208Batch2Tests: XCTestCase {
    private static var repoRoot: URL {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
    }

    private static var resourcesDir: URL {
        repoRoot
            .appendingPathComponent("Sources")
            .appendingPathComponent("RecordToTextApp")
            .appendingPathComponent("Resources")
    }

    private func resolveTool(_ name: String) throws -> URL {
        for candidate in ["/opt/homebrew/bin/\(name)", "/usr/local/bin/\(name)", "/usr/bin/\(name)"] {
            if FileManager.default.isExecutableFile(atPath: candidate) {
                return URL(fileURLWithPath: candidate)
            }
        }
        throw XCTSkip("\(name) is required")
    }

    // MARK: - AC-04

    @MainActor
    func testAC04_ContainsUsableCheckpointV2DetectsV2WithoutV1AndKeepsDetectLegacyV1Nil() async throws {
        let root = try TestSupport.makeTemporaryDirectory()
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        let paths = ApplicationPaths(root: root.appendingPathComponent("Support"))
        try paths.createDirectories()

        let recoveryDir = paths.tempRecovery.appendingPathComponent(UUID().uuidString, isDirectory: true)
        let layout = LocalCheckpointLayout(recoveryDirectory: recoveryDir)

        let workEnd = Int64(4 * 16_000)
        let identity = makeSampleIdentity(jobID: UUID().uuidString, workStart: 0, workEnd: workEnd)
        let pcmSHA = String(repeating: "a", count: 64)
        let rootPlan = LocalRootPlan(
            rootID: "root-0001",
            order: 0,
            startSample: 0,
            endSample: workEnd,
            pcmSHA256: pcmSHA,
            audioRelativePath: "audio/root-0001.wav",
            stateRelativePath: "roots/root-0001.json",
            initialChunks: [
                LocalChunkPlan(nodeID: "c1", startSample: 0, endSample: workEnd / 2),
                LocalChunkPlan(nodeID: "c2", startSample: workEnd / 2, endSample: workEnd)
            ]
        )
        let manifest = try LocalCheckpointPlanner.freeze(
            layout: layout,
            identity: identity,
            roots: [rootPlan],
            createdAt: "2026-12-08T00:00:00Z"
        )

        // Before any leaf completes: not usable yet.
        XCTAssertFalse(LocalCheckpointValidator.containsUsableCheckpointV2(in: recoveryDir))
        XCTAssertFalse(LocalChunkCheckpoint.containsUsableCheckpoint(in: recoveryDir))

        // Commit 1 completed leaf + 1 pending leaf in root state.
        let completedText = "第一葉完成內容"
        let completedNode = LocalCheckpointNode(
            nodeID: "c1",
            parentID: nil,
            startSample: 0,
            endSample: workEnd / 2,
            splitDepth: 0,
            state: .completed,
            childrenIDs: [],
            result: LocalLeafResult(
                text: completedText,
                textSHA256: LocalDigest.sha256(completedText),
                pcmSHA256: pcmSHA,
                finishEvidence: LocalFinishEvidence(
                    generationTokens: 12,
                    maximumTokens: 16_384,
                    reachedTokenLimit: false,
                    finishReason: "natural"
                ),
                silenceEvidence: nil,
                gapReason: nil
            )
        )
        let pendingNode = LocalCheckpointNode(
            nodeID: "c2",
            parentID: nil,
            startSample: workEnd / 2,
            endSample: workEnd,
            splitDepth: 0,
            state: .pending,
            childrenIDs: [],
            result: nil
        )
        let rootState = LocalRootState(
            schemaVersion: LocalCheckpointSchema.version,
            identityDigest: manifest.identityDigest,
            planID: manifest.planID,
            rootID: rootPlan.rootID,
            revision: 1,
            nodes: [completedNode, pendingNode]
        )
        try AtomicFileWriter.write(try JSONEncoder().encode(rootState), to: layout.stateURL(rootID: rootPlan.rootID))

        XCTAssertTrue(LocalCheckpointValidator.containsUsableCheckpointV2(in: recoveryDir))
        XCTAssertTrue(LocalChunkCheckpoint.containsUsableCheckpoint(in: recoveryDir))
        XCTAssertFalse(LocalChunkCheckpoint.containsUsableV1Checkpoint(in: recoveryDir))
        XCTAssertNil(LocalCheckpointValidator.detectLegacyV1(in: recoveryDir))

        let model = AppViewModel(paths: paths, credentialStore: Batch2CredentialStore())
        awaitWaitFreeCheck: do {
            var job = TranscriptionJob(
                sourcePath: root.appendingPathComponent("audio.wav").path,
                snapshot: JobSnapshot(
                    modelID: ASRModelDescriptor.appleSiliconDefault.id,
                    glossaryID: nil, glossaryName: nil, terms: [], prompt: "",
                    outputLocationMode: .fixedDirectory, outputDirectory: root.path,
                    keepRawTranscript: false, backendType: .localQwen
                ),
                stage: .cancelled
            )
            job.failure = JobFailure(
                stage: .cancelled, userMessage: "cancelled", technicalDetails: "",
                recoverable: true, recoveryDirectory: recoveryDir.path
            )
            XCTAssertTrue(model.canResumeLocalQwenJob(job))
        }
        await model.stopAllForTermination()
    }

    func testAC04_CancelMidV2PreservesCheckpointAndCrossJobResumeReusesCompletedRoot() async throws {
        let root = try TestSupport.makeTemporaryDirectory()
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        let paths = ApplicationPaths(root: root.appendingPathComponent("Support"))
        try paths.createDirectories()

        let ffmpeg = try resolveTool("ffmpeg")
        let ffprobe = try resolveTool("ffprobe")
        let opencc = try resolveTool("opencc")
        let python = try resolveTool("python3")

        let sourceURL = root.appendingPathComponent("four-seconds.wav")
        _ = try await ProcessRunner().run(
            executableURL: ffmpeg,
            arguments: ["-hide_banner", "-loglevel", "error", "-y", "-f", "lavfi", "-i", "sine=frequency=440:duration=4", sourceURL.path]
        )

        let modelID = "mlx-community/Qwen3-ASR-1.7B-8bit"
        let revision = "rev-ac04"
        let snapshotDir = LocalModelManifestStore.snapshotDirectory(
            cacheDirectory: ModelCache.hubRoot(modelsDirectory: paths.models),
            modelID: modelID,
            revision: revision
        )
        try FileManager.default.createDirectory(at: snapshotDir, withIntermediateDirectories: true)
        try Data("weights".utf8).write(to: snapshotDir.appendingPathComponent("weights.safetensors"))

        let helperDir = root.appendingPathComponent("helper", isDirectory: true)
        try FileManager.default.createDirectory(at: helperDir, withIntermediateDirectories: true)
        let helperURL = helperDir.appendingPathComponent("qwen_asr_mlx_runner.py")
        let root1DoneFlag = root.appendingPathComponent("root1-done.flag")
        let generatesLog = root.appendingPathComponent("generates.log")
        let modeFile = root.appendingPathComponent("mode.txt")
        try "cancel-on-root2".write(to: modeFile, atomically: true, encoding: .utf8)

        let escapedResources = Self.resourcesDir.path.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"")
        let escapedFlag = root1DoneFlag.path.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"")
        let escapedLog = generatesLog.path.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"")
        let escapedMode = modeFile.path.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"")

        let helperScript = """
        import sys, time
        from pathlib import Path

        sys.path.insert(0, "\(escapedResources)")
        import qwen_asr_local_checkpoint as checkpoint
        import qwen_asr_mlx_runner as real

        if "--report-runtime" in sys.argv:
            sys.exit(real.main())

        def transcribe(request):
            block = request["checkpointV2"]
            real.validate_checkpoint_v2(block)
            _identity, identity_digest = checkpoint.load_identity(Path(block["directory"]))
            manifest = checkpoint.load_manifest(Path(block["directory"]), identity_digest=identity_digest)
            plan = checkpoint.find_root_plan(manifest, block["rootID"])
            mode = Path("\(escapedMode)").read_text().strip()

            class Audio:
                def __init__(self, start, count): self.start, self.count = start, count
                def __len__(self): return self.count
                def __getitem__(self, key):
                    b = 0 if key.start is None else key.start
                    e = self.count if key.stop is None else key.stop
                    return Audio(self.start + b, e - b)

            class Result:
                generation_tokens = 5
                def __init__(self, text): self.text = text

            class Model:
                def generate(self, span, **kwargs):
                    if mode == "cancel-on-root2" and plan["order"] == 1:
                        Path("\(escapedFlag)").write_text("ready")
                        time.sleep(10)
                    with open("\(escapedLog)", "a") as f:
                        f.write(f"order={plan['order']},start={span.start}\\n")
                    return Result(f"段落{plan['order'] + 1}文字")

            real.transcribe_v2(
                request=request, block=block, model=Model(), generation_arguments={"max_tokens": 16384},
                sample_rate=16000, maximum_tokens=16384, min_split_seconds=30,
                audio=Audio(plan["startSample"], plan["endSample"] - plan["startSample"]),
                prompt=request["prompt"], terms=request["terms"], output=Path(request["outputPath"]), started=0,
            )

        real.transcribe = transcribe
        sys.exit(real.main())
        """
        try helperScript.write(to: helperURL, atomically: true, encoding: .utf8)

        let runtime = ResolvedRuntime(
            python: python, ffmpeg: ffmpeg, ffprobe: ffprobe, opencc: opencc,
            helper: helperURL, isDeveloperRuntime: true
        )
        let engine = TranscriptionEngine(
            runtime: runtime,
            paths: paths,
            maximumASRSegmentDuration: 2.0
        )

        let snapshot = JobSnapshot(
            modelID: modelID,
            modelRevision: revision,
            glossaryID: nil, glossaryName: nil, terms: ["測試詞"], prompt: "請轉錄",
            outputLocationMode: .fixedDirectory, outputDirectory: root.path,
            keepRawTranscript: false, backendType: .localQwen,
            localSilenceAwareSegmentation: false
        )
        let job1 = TranscriptionJob(sourcePath: sourceURL.path, snapshot: snapshot)

        // Run 1: cancel when root 2 starts, after root 1 is committed.
        let run1Task = Task {
            try await engine.run(job: job1, offline: true, allowMissingPrompt: true) { _ in }
        }
        let deadline = ContinuousClock.now.advanced(by: .seconds(15))
        while !FileManager.default.fileExists(atPath: root1DoneFlag.path) {
            if ContinuousClock.now >= deadline {
                run1Task.cancel()
                engine.cancelCurrentJob()
                let outcome = await run1Task.result
                XCTFail("Timed out waiting for root 1 to finish and root 2 to start; run1 result=\(outcome)")
                return
            }
            try await Task.sleep(for: .milliseconds(30))
        }
        run1Task.cancel()
        engine.cancelCurrentJob()

        do {
            _ = try await run1Task.value
            XCTFail("Expected cancellation")
        } catch is CancellationError {
            // expected
        } catch let error as PipelineExecutionError where error.underlying is CancellationError {
            // expected
        }

        let recoveryDir = paths.tempRecovery.appendingPathComponent(job1.id.uuidString, isDirectory: true)
        XCTAssertTrue(FileManager.default.fileExists(atPath: recoveryDir.appendingPathComponent("local-checkpoint-v2").path),
                      "Cancelling mid-v2 must preserve local-checkpoint-v2")
        XCTAssertTrue(LocalChunkCheckpoint.containsUsableCheckpoint(in: recoveryDir))

        // Verify mismatched inference identity still throws frozenIdentityChanged.
        let layout = LocalCheckpointLayout(recoveryDirectory: recoveryDir)
        let loadedIdentity = try LocalCheckpointValidator.loadIdentity(at: layout.identityURL).document
        let alteredInference = LocalInferenceIdentity(
            runtimeKind: loadedIdentity.inference.runtimeKind,
            modelID: loadedIdentity.inference.modelID,
            modelRevision: loadedIdentity.inference.modelRevision,
            modelManifestDigest: loadedIdentity.inference.modelManifestDigest,
            language: loadedIdentity.inference.language,
            promptDigest: loadedIdentity.inference.promptDigest,
            termsDigest: String(repeating: "f", count: 64),
            promptChannel: loadedIdentity.inference.promptChannel,
            allowMissingPrompt: loadedIdentity.inference.allowMissingPrompt,
            maximumTokens: loadedIdentity.inference.maximumTokens,
            samplerDigest: loadedIdentity.inference.samplerDigest,
            mlxVersion: loadedIdentity.inference.mlxVersion,
            mlxAudioVersion: loadedIdentity.inference.mlxAudioVersion
        )
        let alteredIdentity = LocalIdentityDocument(
            jobID: UUID().uuidString,
            source: loadedIdentity.source,
            normalizationProfile: loadedIdentity.normalizationProfile,
            inference: alteredInference,
            presentation: loadedIdentity.presentation
        )
        XCTAssertFalse(loadedIdentity.isResumeCompatible(with: alteredIdentity))

        // Run 2: brand-new job UUID resuming from job1's recovery directory.
        try "complete".write(to: modeFile, atomically: true, encoding: .utf8)
        let job2 = TranscriptionJob(
            sourcePath: sourceURL.path,
            snapshot: snapshot,
            resumeFromRecoveryDirectory: recoveryDir.path
        )
        XCTAssertNotEqual(job1.id, job2.id)

        let result2 = try await engine.run(job: job2, offline: true, allowMissingPrompt: true) { _ in }
        let merged = try String(contentsOf: result2.outputURL, encoding: .utf8)
        XCTAssertTrue(merged.contains("段落1文字"))
        XCTAssertTrue(merged.contains("段落2文字"))

        // Root 1 (order=0) must only have been generated ONCE (reused on resume)!
        let genLines = try String(contentsOf: generatesLog, encoding: .utf8)
            .split(whereSeparator: \.isNewline).map(String.init)
        XCTAssertEqual(genLines.filter { $0.hasPrefix("order=0,") }.count, 1)
        XCTAssertEqual(genLines.filter { $0.hasPrefix("order=1,") }.count, 1)
    }

    // MARK: - AC-06 (Swift)

    func testAC06_OutputContractValidatorSpeakerColonAndShortGlossaryRules() throws {
        // 1. Speaker colon with 2-term interview glossary must PASS (both with [MM:SS - MM:SS] heading and without).
        let interviewText = "[00:00 - 05:00]\n王小明：李大華，你好，今天討論預算。"
        XCTAssertEqual(
            try OutputContractValidator.validate(
                text: interviewText,
                path: "/tmp/interview.txt",
                canonicalPrompt: "以下詞彙可能出現在錄音中：\n\n王小明\n李大華",
                terms: ["王小明", "李大華"],
                recordingContextBlock: ""
            ),
            interviewText
        )

        // 2. Natural greeting with 2-term glossary followed by comma and same-sentence dialogue must PASS.
        let greeting = "早安，大家好，今天我們開始開會。"
        XCTAssertEqual(
            try OutputContractValidator.validate(
                text: greeting,
                path: "/tmp/greeting.txt",
                canonicalPrompt: "",
                terms: ["早安", "大家好"],
                recordingContextBlock: ""
            ),
            greeting
        )

        // 3. Standalone glossary-only output must still throw .promptEcho.
        XCTAssertThrowsError(
            try OutputContractValidator.validate(
                text: "早安、大家好。",
                path: "/tmp/only-glossary.txt",
                canonicalPrompt: "",
                terms: ["早安", "大家好"],
                recordingContextBlock: ""
            )
        ) { error in
            XCTAssertEqual(error as? OutputContractValidationError, .promptEcho("/tmp/only-glossary.txt"))
        }

        // 4. Standalone sentence/line glossary block before dialogue must still throw .promptEcho.
        XCTAssertThrowsError(
            try OutputContractValidator.validate(
                text: "[00:00 - 05:00]\n王小明、李大華。\n王小明：你好。",
                path: "/tmp/block-glossary.txt",
                canonicalPrompt: "以下詞彙可能出現在錄音中：\n\n王小明\n李大華",
                terms: ["王小明", "李大華"],
                recordingContextBlock: ""
            )
        ) { error in
            XCTAssertEqual(error as? OutputContractValidationError, .promptEcho("/tmp/block-glossary.txt"))
        }

        // 5. 4+ term glossary echo with comma separator is rejected, while colon is excluded.
        XCTAssertThrowsError(
            try OutputContractValidator.validate(
                text: "甲、乙、丙、丁，後面正文開始。",
                path: "/tmp/four-terms.txt",
                canonicalPrompt: "",
                terms: ["甲", "乙", "丙", "丁"],
                recordingContextBlock: ""
            )
        ) { error in
            XCTAssertEqual(error as? OutputContractValidationError, .promptEcho("/tmp/four-terms.txt"))
        }
        XCTAssertNoThrow(
            try OutputContractValidator.validate(
                text: "甲：乙、丙、丁，後面正文開始。",
                path: "/tmp/four-terms-colon.txt",
                canonicalPrompt: "",
                terms: ["甲", "乙", "丙", "丁"],
                recordingContextBlock: ""
            )
        )
    }

    // MARK: - AC-15 (Helper & Runtime)

    func testAC15_HelperCancelCurrentJobRecyclesPersistentSessionAndNextJobUsesFreshProcess() async throws {
        let root = try TestSupport.makeTemporaryDirectory()
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        let python = try resolveTool("python3")
        let ffmpeg = try resolveTool("ffmpeg")
        let ffprobe = try resolveTool("ffprobe")
        let opencc = try resolveTool("opencc")

        let helperURL = root.appendingPathComponent("qwen_asr_mlx_runner.py")
        let slowStartedFlag = root.appendingPathComponent("slow-started.flag")
        let escapedSlowFlag = slowStartedFlag.path.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"")

        let serverScript = """
        import json, os, sys, time
        from pathlib import Path

        def emit(obj):
            sys.stdout.write(json.dumps(obj) + "\\n")
            sys.stdout.flush()

        for line in sys.stdin:
            line = line.strip()
            if not line:
                continue
            req = json.loads(line)
            if "slow" in req["audioPath"]:
                Path("\(escapedSlowFlag)").write_text(str(os.getpid()))
                time.sleep(30)
            out = Path(req["outputPath"])
            out.write_text(f"pid={os.getpid()}", encoding="utf-8")
            emit({"type": "completed", "outputPath": str(out), "capability": {"supportsSystemPrompt": True, "supportsContext": False}})
        """
        try serverScript.write(to: helperURL, atomically: true, encoding: .utf8)

        let paths = ApplicationPaths(root: root.appendingPathComponent("Support"))
        try paths.createDirectories()
        let runtime = ResolvedRuntime(
            python: python, ffmpeg: ffmpeg, ffprobe: ffprobe, opencc: opencc,
            helper: helperURL, isDeveloperRuntime: true
        )
        let backend = HelperASRBackend(runtime: runtime, paths: paths, runner: ProcessRunner())
        defer { backend.stopPersistentSession() }

        let fastAudio = root.appendingPathComponent("fast.wav")
        let slowAudio = root.appendingPathComponent("slow.wav")
        try Data("a".utf8).write(to: fastAudio)
        try Data("b".utf8).write(to: slowAudio)

        // 1. First request creates persistent session and writes pid1.
        let out1 = root.appendingPathComponent("out1.txt")
        _ = try await backend.transcribe(
            request: ASRRequest(
                jobID: UUID().uuidString,
                audioPath: fastAudio.path, outputPath: out1.path,
                modelID: "m", language: "Chinese", prompt: "", terms: [],
                modelCacheDirectory: root.path, offline: true
            ),
            requestURL: root.appendingPathComponent("req1.json"),
            eventHandler: { _ in }
        )
        XCTAssertTrue(backend.hasPersistentSession)
        let pid1 = try String(contentsOf: out1, encoding: .utf8)

        // 2. Second request blocks on slow audio; cancelCurrentJob() must immediately recycle persistentSession.
        let out2 = root.appendingPathComponent("out2.txt")
        let slowTask = Task {
            try await backend.transcribe(
                request: ASRRequest(
                    jobID: UUID().uuidString,
                    audioPath: slowAudio.path, outputPath: out2.path,
                    modelID: "m", language: "Chinese", prompt: "", terms: [],
                    modelCacheDirectory: root.path, offline: true
                ),
                requestURL: root.appendingPathComponent("req2.json"),
                eventHandler: { _ in }
            )
        }
        let waitDeadline = ContinuousClock.now.advanced(by: .seconds(5))
        while !FileManager.default.fileExists(atPath: slowStartedFlag.path) {
            if ContinuousClock.now >= waitDeadline {
                slowTask.cancel()
                XCTFail("Timed out waiting for slow request")
                return
            }
            try await Task.sleep(for: .milliseconds(20))
        }

        backend.cancelCurrentJob()
        XCTAssertFalse(backend.hasPersistentSession, "cancelCurrentJob must recycle persistentSession immediately")
        slowTask.cancel()
        _ = try? await slowTask.value

        // 3. Immediate next request succeeds on a fresh persistent helper process with a new PID.
        let out3 = root.appendingPathComponent("out3.txt")
        _ = try await backend.transcribe(
            request: ASRRequest(
                jobID: UUID().uuidString,
                audioPath: fastAudio.path, outputPath: out3.path,
                modelID: "m", language: "Chinese", prompt: "", terms: [],
                modelCacheDirectory: root.path, offline: true
            ),
            requestURL: root.appendingPathComponent("req3.json"),
            eventHandler: { _ in }
        )
        let pid3 = try String(contentsOf: out3, encoding: .utf8)
        XCTAssertNotEqual(pid1, pid3, "Subsequent request after cancel must use a freshly spawned helper process")
    }

    @MainActor
    func testAC15_ResolveComponentAndAppViewModelBlockUnverifiedManagedPythonAndFFprobe() async throws {
        let root = try TestSupport.makeTemporaryDirectory()
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        let paths = ApplicationPaths(root: root.appendingPathComponent("Support"))
        try paths.createDirectories()

        let managedBin = paths.runtimes
            .appendingPathComponent("current", isDirectory: true)
            .appendingPathComponent("bin", isDirectory: true)
        try FileManager.default.createDirectory(at: managedBin, withIntermediateDirectories: true)

        let pythonMarker = root.appendingPathComponent("python-ran.txt")
        let ffprobeMarker = root.appendingPathComponent("ffprobe-ran.txt")
        let fakePython = managedBin.appendingPathComponent("python")
        let fakeFFprobe = managedBin.appendingPathComponent("ffprobe")
        try "#!/bin/sh\necho ran > '\(pythonMarker.path)'\n".write(to: fakePython, atomically: true, encoding: .utf8)
        try "#!/bin/sh\necho ran > '\(ffprobeMarker.path)'\n".write(to: fakeFFprobe, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: fakePython.path)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: fakeFFprobe.path)

        var settings = AppSettings.defaultValue(developerMode: false)
        settings.backendType = .localQwen
        settings.selectedModels[CPUArchitecture.current.rawValue] = "mlx-community/test-unverified-model"
        try JSONRepository<AppSettings>(url: paths.settings).save(settings)

        // Direct RuntimeEnvironment.resolveComponent verification
        XCTAssertThrowsError(
            try RuntimeEnvironment.resolveComponent(
                .python, paths: paths, settings: settings, bundledHelperURL: nil, includeSystemAudioTools: false
            )
        ) { error in
            guard case RuntimeEnvironmentError.releaseRuntimeNotVerified = error else {
                return XCTFail("Expected releaseRuntimeNotVerified, got \(error)")
            }
        }
        XCTAssertThrowsError(
            try RuntimeEnvironment.resolveComponent(
                .ffprobe, paths: paths, settings: settings, bundledHelperURL: nil, includeSystemAudioTools: false
            )
        ) { error in
            guard case RuntimeEnvironmentError.releaseRuntimeNotVerified = error else {
                return XCTFail("Expected releaseRuntimeNotVerified, got \(error)")
            }
        }
        // When a verifier approves, resolveComponent returns the URL.
        let verifiedPython = try RuntimeEnvironment.resolveComponent(
            .python, paths: paths, settings: settings, bundledHelperURL: nil,
            includeSystemAudioTools: false, releaseRuntimeVerifier: { _ in }
        )
        XCTAssertEqual(verifiedPython.path, fakePython.path)

        // AppViewModel wiring: performModelDownload & prepareAndSplitQueuedJob must both fail closed without executing fake binaries.
        let audioFile = root.appendingPathComponent("sample.wav")
        try Data("fake-audio".utf8).write(to: audioFile)

        let model = AppViewModel(
            paths: paths,
            credentialStore: Batch2CredentialStore(),
            includeSystemAudioTools: false
        )
        await model.waitForCredentialLoading()

        model.downloadSelectedModel()
        try await TestSupport.eventually {
            if case .failed = model.modelDownloadPhase { return true }
            return false
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: pythonMarker.path), "Unverified managed python must never execute")

        model.addFiles([audioFile])
        let jobID = try XCTUnwrap(model.jobs.first?.id)
        model.splitQueuedAudioFileInHalf(jobID, autoStart: false)
        try await TestSupport.eventually { model.alert != nil }
        XCTAssertEqual(model.alert?.title, "無法切分音檔")
        XCTAssertFalse(FileManager.default.fileExists(atPath: ffprobeMarker.path), "Unverified managed ffprobe must never execute")
        await model.stopAllForTermination()
    }

    // MARK: - Helpers

    private func makeSampleIdentity(jobID: String, workStart: Int64, workEnd: Int64) -> LocalIdentityDocument {
        let hex = String(repeating: "1", count: 64)
        return LocalIdentityDocument(
            jobID: jobID,
            source: LocalSourceIdentity(
                sourceSHA256: hex,
                sourceByteCount: 1024,
                sourceLocator: "/tmp/sample.wav",
                normalizationProfile: .current,
                decoder: LocalDecoderIdentity(executablePath: "/opt/homebrew/bin/ffmpeg", versionLine: "ffmpeg 9.0", signature: "sig"),
                sliceStartSeconds: nil,
                workStartSample: workStart,
                workEndSample: workEnd
            ),
            normalizationProfile: .current,
            inference: LocalInferenceIdentity(
                runtimeKind: "mlx-audio",
                modelID: ASRModelDescriptor.appleSiliconDefault.id,
                modelRevision: "rev1",
                modelManifestDigest: hex,
                language: "Chinese",
                promptDigest: hex,
                termsDigest: hex,
                promptChannel: "none",
                allowMissingPrompt: false,
                maximumTokens: 16_384,
                samplerDigest: hex,
                mlxVersion: "0.1",
                mlxAudioVersion: "0.1"
            ),
            presentation: LocalPresentationOptions(
                openCCConfiguration: "s2tw.json",
                outputLocatorHint: "/tmp/out.txt",
                jobUUID: jobID
            )
        )
    }
}
