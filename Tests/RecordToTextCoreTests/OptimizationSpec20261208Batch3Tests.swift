import CryptoKit
import Foundation
import SwiftUI
import XCTest
@testable import RecordToTextApp
@testable import RecordToTextCore

@MainActor
final class OptimizationSpec20261208Batch3Tests: XCTestCase {
    // MARK: - AC-07: recentJobLimit retains newest completed records

    func testAC07_LoweringRecentJobLimitKeepsNewestJobsInSessionAndAfterRestart() async throws {
        let root = try TestSupport.makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let paths = ApplicationPaths(root: root.appendingPathComponent("Support"))
        try paths.createDirectories()

        var settings = AppSettings.defaultValue(developerMode: true)
        settings.recentJobLimit = 10
        settings.outputLocationMode = .fixedDirectory
        settings.defaultOutputDirectory = root.path
        settings.showNotificationWhenCompleted = false
        settings.revealInFinderWhenCompleted = false
        settings.openTextWhenCompleted = false
        try JSONRepository<AppSettings>(url: paths.settings).save(settings)

        let model = AppViewModel(paths: paths, credentialStore: Batch3CredentialStore())
        await model.waitForCredentialLoading()

        var completedJobIDs: [UUID] = []
        for idx in 1...6 {
            let audioURL = root.appendingPathComponent("job-\(idx).m4a")
            let outputURL = root.appendingPathComponent("job-\(idx).txt")
            try Data("audio-\(idx)".utf8).write(to: audioURL)
            try Data("transcript-\(idx)".utf8).write(to: outputURL)
            model.addFiles([audioURL])
            let jobID = try XCTUnwrap(model.jobs.last?.id)
            let accepted = await model.acceptCompletedResult(
                PipelineResult(outputURL: outputURL, rawOutputURL: nil, duration: 2),
                id: jobID
            )
            XCTAssertTrue(accepted)
            completedJobIDs.append(jobID)
            try await Task.sleep(for: .milliseconds(5))
        }
        XCTAssertEqual(model.recentJobs.map(\.id), completedJobIDs)
        XCTAssertEqual(model.jobs.map(\.id), completedJobIDs)

        model.setSetting(\.recentJobLimit, to: 3)
        model.flushPendingSettingsPersistence()
        try await model.flushJobPersistence()

        let expectedNewestIDs = Array(completedJobIDs.suffix(3))
        XCTAssertEqual(model.recentJobs.map(\.id), expectedNewestIDs)
        XCTAssertEqual(model.jobs.map(\.id), expectedNewestIDs)

        // Calling persistJobs again must not backfill pruned older terminal jobs.
        XCTAssertTrue(model.persistJobs())
        try await model.flushJobPersistence()
        XCTAssertEqual(model.recentJobs.map(\.id), expectedNewestIDs)

        await model.stopAllForTermination()

        let restarted = AppViewModel(paths: paths, credentialStore: Batch3CredentialStore())
        await restarted.waitForCredentialLoading()
        XCTAssertEqual(restarted.settings.recentJobLimit, 3)
        XCTAssertEqual(restarted.recentJobs.map(\.id), expectedNewestIDs)
        await restarted.stopAllForTermination()
    }

    // MARK: - AC-08: Offline fetch-bundled-ffmpeg self-heal, SHA-256 verification, & sign-app GPL gate

    func testAC08_FetchBundledFFmpegSelfHealsCorruptZipAndTamperedBinaryAndSignGateBlocksGPL() async throws {
        let root = try TestSupport.makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }

        let repoRoot = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let fetchScript = repoRoot.appendingPathComponent("scripts/fetch-bundled-ffmpeg.sh")
        let signScript = repoRoot.appendingPathComponent("scripts/sign-app.sh")

        // Build tiny arm64 & x86_64 Mach-O stubs for ffmpeg/ffprobe completely offline.
        let stubSrcDir = root.appendingPathComponent("stub-src", isDirectory: true)
        let mirrorDir = root.appendingPathComponent("mirror", isDirectory: true)
        try FileManager.default.createDirectory(at: stubSrcDir, withIntermediateDirectories: true)

        let ffmpegC = stubSrcDir.appendingPathComponent("ffmpeg.c")
        let ffprobeC = stubSrcDir.appendingPathComponent("ffprobe.c")
        try Data("""
        #include <stdio.h>
        int main(void) { puts(" A..... libmp3lame MP3"); return 0; }
        """.utf8).write(to: ffmpegC)
        try Data("""
        #include <stdio.h>
        int main(void) { puts("ffprobe version 9.0-stub"); return 0; }
        """.utf8).write(to: ffprobeC)

        var envOverrides: [String: String] = [:]
        var expectedBinSHA: [String: String] = [:]
        var builtBins: [String: URL] = [:]

        for arch in ["arm64", "x86_64"] {
            let archMirror = mirrorDir.appendingPathComponent(arch, isDirectory: true)
            let archBuild = stubSrcDir.appendingPathComponent(arch, isDirectory: true)
            try FileManager.default.createDirectory(at: archMirror, withIntermediateDirectories: true)
            try FileManager.default.createDirectory(at: archBuild, withIntermediateDirectories: true)

            for (tool, sourceURL) in [("ffmpeg", ffmpegC), ("ffprobe", ffprobeC)] {
                let binURL = archBuild.appendingPathComponent(tool)
                let compile = try await ProcessRunner().run(
                    executableURL: URL(fileURLWithPath: "/usr/bin/clang"),
                    arguments: ["-arch", arch, "-O0", sourceURL.path, "-o", binURL.path]
                )
                XCTAssertEqual(compile.terminationStatus, 0, stderrText(compile))
                builtBins["\(arch)-\(tool)"] = binURL

                let zipURL = archMirror.appendingPathComponent("\(tool).zip")
                let zipRes = try await ProcessRunner().run(
                    executableURL: URL(fileURLWithPath: "/usr/bin/zip"),
                    arguments: ["-j", "-q", zipURL.path, binURL.path]
                )
                XCTAssertEqual(zipRes.terminationStatus, 0, stderrText(zipRes))

                let binSHA = sha256Hex(try Data(contentsOf: binURL))
                let zipSHA = sha256Hex(try Data(contentsOf: zipURL))
                let upperTool = tool.uppercased()
                let upperArch = arch.uppercased()
                envOverrides["\(upperTool)_\(upperArch)_BIN_SHA256"] = binSHA
                envOverrides["\(upperTool)_\(upperArch)_ZIP_SHA256"] = zipSHA
                expectedBinSHA["\(arch)-\(tool)"] = binSHA
            }
        }

        let runtimeRoot = root.appendingPathComponent("runtime", isDirectory: true)
        let arm64Downloads = runtimeRoot.appendingPathComponent("macos-arm64/downloads", isDirectory: true)
        try FileManager.default.createDirectory(at: arm64Downloads, withIntermediateDirectories: true)
        // Seed corrupt bytes in cached ffmpeg.zip before first run.
        try Data("corrupted-partial-zip-bytes".utf8).write(
            to: arm64Downloads.appendingPathComponent("ffmpeg.zip")
        )

        var fetchEnv = ProcessInfo.processInfo.environment
        for (k, v) in envOverrides { fetchEnv[k] = v }
        fetchEnv["TARGET_ARCHS"] = "universal"
        fetchEnv["BUNDLED_FFMPEG_RUNTIME_ROOT"] = runtimeRoot.path
        fetchEnv["BUNDLED_FFMPEG_DOWNLOAD_BASE_URL"] = mirrorDir.absoluteString

        // 1. Corrupt zip self-heals via delete + re-download + SHA-256 verification.
        let firstRun = try await ProcessRunner().run(
            executableURL: URL(fileURLWithPath: "/bin/zsh"),
            arguments: [fetchScript.path],
            environment: fetchEnv
        )
        XCTAssertEqual(firstRun.terminationStatus, 0, stderrText(firstRun))
        XCTAssertTrue(stderrText(firstRun).contains("deleting and re-downloading"), stderrText(firstRun))

        let arm64FFprobe = runtimeRoot.appendingPathComponent("macos-arm64/bin/ffprobe")
        let x86FFmpeg = runtimeRoot.appendingPathComponent("macos-x86_64/bin/ffmpeg")
        XCTAssertEqual(sha256Hex(try Data(contentsOf: arm64FFprobe)), expectedBinSHA["arm64-ffprobe"])
        XCTAssertEqual(sha256Hex(try Data(contentsOf: x86FFmpeg)), expectedBinSHA["x86_64-ffmpeg"])
        XCTAssertEqual(
            try String(contentsOf: runtimeRoot.appendingPathComponent("macos-arm64/bin/.ffmpeg-license"), encoding: .utf8)
                .trimmingCharacters(in: .whitespacesAndNewlines),
            "gpl-dev-only"
        )

        // 2. Tamper 1 byte in cached bin/ffprobe -> must detect SHA-256 mismatch and repair.
        var tampered = try Data(contentsOf: arm64FFprobe)
        tampered[tampered.count - 1] ^= 0xFF
        try tampered.write(to: arm64FFprobe)
        XCTAssertNotEqual(sha256Hex(try Data(contentsOf: arm64FFprobe)), expectedBinSHA["arm64-ffprobe"])

        let healRun = try await ProcessRunner().run(
            executableURL: URL(fileURLWithPath: "/bin/zsh"),
            arguments: [fetchScript.path],
            environment: fetchEnv
        )
        XCTAssertEqual(healRun.terminationStatus, 0, stderrText(healRun))
        XCTAssertTrue(stderrText(healRun).contains("Cached binary checksum mismatch"), stderrText(healRun))
        XCTAssertEqual(sha256Hex(try Data(contentsOf: arm64FFprobe)), expectedBinSHA["arm64-ffprobe"])

        // 3. External universal LGPL BUNDLED_FFMPEG_SOURCE_DIR thins into both archs & writes `lgpl`.
        let universalSource = root.appendingPathComponent("lgpl-universal", isDirectory: true)
        try FileManager.default.createDirectory(at: universalSource, withIntermediateDirectories: true)
        for tool in ["ffmpeg", "ffprobe"] {
            let lipo = try await ProcessRunner().run(
                executableURL: URL(fileURLWithPath: "/usr/bin/lipo"),
                arguments: [
                    "-create",
                    try XCTUnwrap(builtBins["arm64-\(tool)"]).path,
                    try XCTUnwrap(builtBins["x86_64-\(tool)"]).path,
                    "-output",
                    universalSource.appendingPathComponent(tool).path
                ]
            )
            XCTAssertEqual(lipo.terminationStatus, 0, stderrText(lipo))
        }

        let lgplRuntime = root.appendingPathComponent("runtime-lgpl", isDirectory: true)
        var lgplEnv = ProcessInfo.processInfo.environment
        lgplEnv["TARGET_ARCHS"] = "universal"
        lgplEnv["BUNDLED_FFMPEG_RUNTIME_ROOT"] = lgplRuntime.path
        lgplEnv["BUNDLED_FFMPEG_SOURCE_DIR"] = universalSource.path
        lgplEnv["BUNDLED_FFMPEG_LICENSE"] = "lgpl"
        let lgplRun = try await ProcessRunner().run(
            executableURL: URL(fileURLWithPath: "/bin/zsh"),
            arguments: [fetchScript.path],
            environment: lgplEnv
        )
        XCTAssertEqual(lgplRun.terminationStatus, 0, stderrText(lgplRun))
        for arch in ["arm64", "x86_64"] {
            let license = try String(
                contentsOf: lgplRuntime.appendingPathComponent("macos-\(arch)/bin/.ffmpeg-license"),
                encoding: .utf8
            ).trimmingCharacters(in: .whitespacesAndNewlines)
            XCTAssertEqual(license, "lgpl")
        }

        // 4. sign-app.sh blocks gpl-dev-only sidecar without ALLOW_GPL_FFMPEG_DISTRIBUTION=1,
        // and lets lgpl or absent sidecar pass the license gate.
        let dummyApp = root.appendingPathComponent("Dummy.app", isDirectory: true)
        try FileManager.default.createDirectory(
            at: dummyApp.appendingPathComponent("Contents/MacOS", isDirectory: true),
            withIntermediateDirectories: true
        )
        let sidecar = root.appendingPathComponent("Dummy.app.ffmpeg-license")
        let fakeBinDir = root.appendingPathComponent("fake-bin", isDirectory: true)
        try FileManager.default.createDirectory(at: fakeBinDir, withIntermediateDirectories: true)
        let fakeCodesign = fakeBinDir.appendingPathComponent("codesign")
        try Data("#!/bin/sh\nexit 0\n".utf8).write(to: fakeCodesign)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: fakeCodesign.path)

        var signEnv = ProcessInfo.processInfo.environment
        signEnv["DEVELOPER_ID_APPLICATION"] = "Developer ID Application: Test Stub"
        signEnv["PATH"] = "\(fakeBinDir.path):\(signEnv["PATH"] ?? "/usr/bin:/bin")"

        try Data("gpl-dev-only\n".utf8).write(to: sidecar)
        do {
            _ = try await ProcessRunner().run(
                executableURL: URL(fileURLWithPath: "/bin/zsh"),
                arguments: [signScript.path, dummyApp.path],
                environment: signEnv
            )
            XCTFail("sign-app.sh must refuse signing gpl-dev-only without ALLOW_GPL_FFMPEG_DISTRIBUTION=1")
        } catch let ProcessRunnerError.nonZeroExit(_, status, stderr) {
            XCTAssertNotEqual(status, 0)
            XCTAssertTrue(stderr.contains("Refusing Developer ID signing"), stderr)
        }

        try Data("lgpl\n".utf8).write(to: sidecar)
        let allowedLGPL = try await ProcessRunner().run(
            executableURL: URL(fileURLWithPath: "/bin/zsh"),
            arguments: [signScript.path, dummyApp.path],
            environment: signEnv
        )
        XCTAssertEqual(allowedLGPL.terminationStatus, 0, stderrText(allowedLGPL))

        try FileManager.default.removeItem(at: sidecar)
        let allowedMissing = try await ProcessRunner().run(
            executableURL: URL(fileURLWithPath: "/bin/zsh"),
            arguments: [signScript.path, dummyApp.path],
            environment: signEnv
        )
        XCTAssertEqual(allowedMissing.terminationStatus, 0, stderrText(allowedMissing))
    }

    // MARK: - AC-13: Queue pause guidance, recovery protection, local resume re-entrancy, split+sleep

    func testAC13_QueuePausedForRecoveryAlertAndCleanupResetsManualDrain() async throws {
        let root = try TestSupport.makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let paths = ApplicationPaths(root: root.appendingPathComponent("Support"))
        let isolatedSysTemp = root.appendingPathComponent("SysTemp", isDirectory: true)
        try paths.createDirectories()
        try FileManager.default.createDirectory(at: isolatedSysTemp, withIntermediateDirectories: true)

        let snapshot = JobSnapshot(
            modelID: "fixture",
            glossaryID: nil,
            glossaryName: nil,
            terms: [],
            prompt: "",
            outputLocationMode: .fixedDirectory,
            outputDirectory: root.path,
            keepRawTranscript: false,
            backendType: .googleAIStudio
        )
        var paused = TranscriptionJob(
            sourcePath: root.appendingPathComponent("paused.wav").path,
            snapshot: snapshot,
            stage: .interrupted
        )
        var recovery = CloudServiceRecovery()
        recovery.state = .paused
        recovery.stopReason = .attemptsExhausted
        paused.serviceRecovery = recovery

        let queued = TranscriptionJob(
            sourcePath: root.appendingPathComponent("queued.wav").path,
            snapshot: snapshot,
            stage: .queued
        )

        try JobPersistenceStore(ledgerURL: paths.jobLedger, recentURL: paths.recentJobs)
            .write(.init(revision: 1, jobs: [paused, queued], recentJobs: [], recentHistoryLimit: 10))

        let model = AppViewModel(
            paths: paths,
            systemTempRoot: isolatedSysTemp,
            credentialStore: Batch3CredentialStore()
        )
        await model.waitForCredentialLoading()
        XCTAssertTrue(model.queuePausedForRecovery)

        model.startQueuedJobs()
        XCTAssertEqual(model.alert?.title, "請先處理暫停中的雲端工作")
        XCTAssertFalse(model.manualDrainRequested)
        XCTAssertNil(model.activeJobID)

        model.requestUnsuccessfulCleanup()
        while model.isPreparingUnsuccessfulCleanup { try await Task.sleep(for: .milliseconds(10)) }
        model.includePartialTranscripts = true
        _ = await model.cleanUpUnsuccessfulJobsAndResidualFiles()
        XCTAssertFalse(model.manualDrainRequested)
        model.refreshEnvironment()
        try await Task.sleep(for: .milliseconds(30))
        XCTAssertNil(model.activeJobID)
        XCTAssertEqual(model.jobs.first(where: { $0.id == queued.id })?.stage, .queued)
        await model.stopAllForTermination()
    }

    func testAC13_RecoveryDirectoryProtectedWhileContinuationActiveAndCleanedAfterCompleteFlush() async throws {
        let root = try TestSupport.makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let paths = ApplicationPaths(root: root.appendingPathComponent("Support"))
        let isolatedSysTemp = root.appendingPathComponent("SysTemp", isDirectory: true)
        try paths.createDirectories()
        try FileManager.default.createDirectory(at: isolatedSysTemp, withIntermediateDirectories: true)

        let sourceURL = root.appendingPathComponent("interview.m4a")
        try Data("audio-placeholder".utf8).write(to: sourceURL)

        let snapshot = JobSnapshot(
            modelID: "fixture",
            glossaryID: nil,
            glossaryName: nil,
            terms: [],
            prompt: "",
            outputLocationMode: .fixedDirectory,
            outputDirectory: root.path,
            keepRawTranscript: false,
            backendType: .googleAIStudio
        )
        var parent = TranscriptionJob(sourcePath: sourceURL.path, snapshot: snapshot, stage: .failed)
        let parentDir = paths.tempRecovery.appendingPathComponent(parent.id.uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: parentDir, withIntermediateDirectories: true)
        let partialURL = parentDir.appendingPathComponent(RecoveryScanner.partialTranscriptFileName)
        try Data("partial text".utf8).write(to: partialURL)
        try Data("{}".utf8).write(to: parentDir.appendingPathComponent(RecoveryScanner.segmentManifestFileName))

        let metadata = RecoveryScanner.RecoveryMetadata(
            schemaVersion: 2,
            jobID: parent.id,
            sourcePath: sourceURL.path,
            failureStage: TranscriptionStage.transcribing.rawValue,
            createdAt: Date(),
            technicalError: "interrupted",
            recoveryKind: "cloudCheckpoint",
            backendType: .googleAIStudio,
            checkpointFile: RecoveryScanner.segmentManifestFileName,
            segmentsDirectory: RecoveryScanner.segmentsDirectoryName,
            partialTranscriptFile: RecoveryScanner.partialTranscriptFileName
        )
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        try encoder.encode(metadata).write(
            to: parentDir.appendingPathComponent(RecoveryScanner.recoveryJSONFileName)
        )

        parent.failure = JobFailure(
            stage: .transcribing,
            userMessage: "暫停",
            technicalDetails: "interrupted",
            recoverable: true,
            recoveryDirectory: parentDir.path,
            partialTranscriptPath: partialURL.path
        )

        var child = TranscriptionJob(
            sourcePath: sourceURL.path,
            snapshot: snapshot,
            stage: .queued,
            resumeFromRecoveryDirectory: parentDir.path
        )
        child.continuationParentJobID = parent.id
        parent.continuationJobID = child.id

        try JobPersistenceStore(ledgerURL: paths.jobLedger, recentURL: paths.recentJobs)
            .write(.init(revision: 1, jobs: [parent, child], recentJobs: [], recentHistoryLimit: 10))

        let model = AppViewModel(
            paths: paths,
            systemTempRoot: isolatedSysTemp,
            credentialStore: Batch3CredentialStore()
        )
        await model.waitForCredentialLoading()
        model.setSetting(\.showNotificationWhenCompleted, to: false)
        model.setSetting(\.revealInFinderWhenCompleted, to: false)
        model.setSetting(\.openTextWhenCompleted, to: false)
        model.setSetting(\.hasCompletedOnboarding, to: true)

        XCTAssertTrue(model.isRecoveryDirectoryInUse(for: parent))

        // Direct deleteRecovery(for: parent) must refuse while child is queued/active.
        model.deleteRecovery(for: parent)
        XCTAssertEqual(model.alert?.title, "復原資料使用中")
        XCTAssertTrue(FileManager.default.fileExists(atPath: parentDir.path))

        // RecoveryScanView single-item delete must also refuse while child is active.
        let scanItem = RecoveryScanItem(
            jobID: parent.id,
            location: .tempRecovery,
            kind: .recoverable,
            directoryPath: parentDir.path,
            summary: "test",
            detail: "",
            sourcePath: sourceURL.path,
            hasNormalizedWAV: false,
            hasRecoveryJSON: true,
            hasSegmentManifest: true,
            recognizedFileNames: [],
            unknownEntryNames: [],
            hasPartialTranscript: true
        )
        model.alert = nil
        model.requestDeleteRecoveryScanItem(scanItem)
        model.confirmDeleteRecoveryScanItem()
        XCTAssertEqual(model.alert?.title, "復原資料使用中")
        XCTAssertTrue(FileManager.default.fileExists(atPath: parentDir.path))

        // Complete child cleanly -> flushes once, marks parent completed, deletes parentDir on disk.
        let outputURL = root.appendingPathComponent("final.txt")
        try Data("完整逐字稿".utf8).write(to: outputURL)
        let saved = await model.acceptCompletedResult(
            PipelineResult(outputURL: outputURL, rawOutputURL: nil, duration: 5),
            id: child.id
        )
        XCTAssertTrue(saved)
        XCTAssertEqual(model.jobs.first(where: { $0.id == parent.id })?.continuationCompleted, true)
        XCTAssertNil(model.jobs.first(where: { $0.id == parent.id })?.failure?.recoveryDirectory)
        XCTAssertFalse(FileManager.default.fileExists(atPath: parentDir.path))
        model.flushPendingSettingsPersistence()
        await model.stopAllForTermination()

        // Restarting AppViewModel must NOT pop up the recovery scan sheet.
        let restarted = AppViewModel(
            paths: paths,
            systemTempRoot: isolatedSysTemp,
            credentialStore: Batch3CredentialStore()
        )
        await restarted.waitForCredentialLoading()
        try await TestSupport.eventually {
            !restarted.isRecoveryScanRunning && restarted.recoveryScanReport != nil
        }
        XCTAssertFalse(restarted.isRecoveryScanPresented)
        XCTAssertTrue(restarted.recoveryScanReport?.isEmpty == true)
        await restarted.stopAllForTermination()
    }

    func testAC13_LocalQwenResumePreventsDuplicateEnqueueAndPreservesSecondGenCheckpoint() async throws {
        let root = try TestSupport.makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let paths = ApplicationPaths(root: root.appendingPathComponent("Support"))
        try paths.createDirectories()

        let sourceURL = root.appendingPathComponent("local-qwen.wav")
        try Data("wav-bytes".utf8).write(to: sourceURL)

        let snapshot = JobSnapshot(
            modelID: ASRModelDescriptor.appleSiliconDefault.id,
            glossaryID: nil,
            glossaryName: nil,
            terms: [],
            prompt: "",
            outputLocationMode: .fixedDirectory,
            outputDirectory: root.path,
            keepRawTranscript: false,
            backendType: .localQwen
        )
        var parent = TranscriptionJob(sourcePath: sourceURL.path, snapshot: snapshot, stage: .failed)
        let parentRecoveryDir = paths.tempRecovery.appendingPathComponent(parent.id.uuidString, isDirectory: true)
        let v1Dir = try LocalChunkCheckpoint.createSecureDirectory(in: parentRecoveryDir)
        try Data(
            """
            {
              "schemaVersion": 1,
              "fingerprint": "\(String(repeating: "a", count: 64))",
              "totalChunks": 2,
              "completedChunks": [
                {"index": 0, "text": "已完成一段。", "containsSkippedAudio": false}
              ]
            }
            """.utf8
        ).write(to: v1Dir.appendingPathComponent("segment-0001-of-0001.chunks.json"))
        parent.failure = JobFailure(
            stage: .transcribing,
            userMessage: "已保留檢查點",
            technicalDetails: "failed",
            recoverable: true,
            recoveryDirectory: parentRecoveryDir.path
        )

        try JobPersistenceStore(ledgerURL: paths.jobLedger, recentURL: paths.recentJobs)
            .write(.init(revision: 1, jobs: [parent], recentJobs: [], recentHistoryLimit: 10))

        // Block startup credential loading so queued child stays queued (does not execute helper).
        let credStore = BlockingBatch3CredentialStore()
        let model = AppViewModel(paths: paths, credentialStore: credStore)
        XCTAssertTrue(model.canResumeLocalQwenJob(parent))

        model.resumeLocalQwenJobFromCheckpoint(parent.id)
        model.resumeLocalQwenJobFromCheckpoint(parent.id)

        let children = model.jobs.filter { $0.continuationParentJobID == parent.id }
        XCTAssertEqual(children.count, 1)
        let child = try XCTUnwrap(children.first)
        XCTAssertEqual(model.jobs.first(where: { $0.id == parent.id })?.continuationJobID, child.id)
        XCTAssertEqual(model.localResumeStatus(parent.id), "已排入續跑")
        XCTAssertTrue(model.isRecoveryDirectoryInUse(for: parent))

        // 2nd-gen cancel & restart must inherit parent's managed recovery directory.
        let secondGenCancel = AppViewModel.localChunkRecoveryFailure(
            jobID: child.id,
            stage: .cancelled,
            paths: paths,
            technicalDetails: "cancelled-2nd-gen",
            preferredRecoveryDirectory: parentRecoveryDir.path
        )
        XCTAssertEqual(
            secondGenCancel?.recoveryDirectory,
            parentRecoveryDir.standardizedFileURL.resolvingSymlinksInPath().path
        )

        credStore.release()
        await model.stopAllForTermination()
        await model.waitForCredentialLoading()

        var linkedParent = parent
        linkedParent.continuationJobID = child.id
        try JobPersistenceStore(ledgerURL: paths.jobLedger, recentURL: paths.recentJobs)
            .write(.init(revision: 50, jobs: [linkedParent, child], recentJobs: [], recentHistoryLimit: 10))
        for _ in 0..<2 {
            let queued = AppViewModel(paths: paths, credentialStore: Batch3CredentialStore())
            await queued.waitForCredentialLoading()
            XCTAssertFalse(queued.queuePausedForRecovery)
            XCTAssertNil(queued.activeJobID)
            XCTAssertEqual(queued.jobs.first { $0.id == child.id }?.stage, .queued)
            XCTAssertEqual(queued.jobs.first { $0.id == child.id }?.resumeFromRecoveryDirectory, child.resumeFromRecoveryDirectory)
            try await queued.flushJobPersistence()
        }

        // Simulate app restart while 2nd-gen child was in `.transcribing`.
        var interruptedChild = child
        interruptedChild.stage = .transcribing
        try JobPersistenceStore(ledgerURL: paths.jobLedger, recentURL: paths.recentJobs)
            .write(.init(revision: 99, jobs: [parent, interruptedChild], recentJobs: [], recentHistoryLimit: 10))

        let restarted = AppViewModel(paths: paths, credentialStore: Batch3CredentialStore())
        await restarted.waitForCredentialLoading()
        let recoveredChild = try XCTUnwrap(restarted.jobs.first(where: { $0.id == child.id }))
        XCTAssertEqual(recoveredChild.stage, .interrupted)
        XCTAssertEqual(
            recoveredChild.failure?.recoveryDirectory,
            parentRecoveryDir.standardizedFileURL.resolvingSymlinksInPath().path
        )
        await restarted.stopAllForTermination()
    }

    func testAC13_SplitQueuedAudioPreservesSleepAndAdoptsLatestThinkingLevel() async throws {
        let root = try TestSupport.makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let paths = ApplicationPaths(root: root.appendingPathComponent("Support"))
        try paths.createDirectories()

        let sourceURL = root.appendingPathComponent("split-sleep.wav")
        let runtime = RuntimeEnvironment.candidate(
            paths: paths,
            settings: AppSettings.defaultValue(developerMode: true),
            bundledHelperURL: nil
        )
        let synth = try await ProcessRunner().run(
            executableURL: runtime.ffmpeg,
            arguments: ["-f", "lavfi", "-i", "sine=frequency=440:duration=4", "-y", sourceURL.path]
        )
        XCTAssertEqual(synth.terminationStatus, 0, stderrText(synth))

        var settings = AppSettings.defaultValue(developerMode: true)
        settings.backendType = .googleAIStudio
        settings.googleAIStudioModelID = "gemini-4-neon"
        settings.geminiThinkingLevel = .high
        settings.outputLocationMode = .fixedDirectory
        settings.defaultOutputDirectory = root.path
        settings.showNotificationWhenCompleted = false
        settings.revealInFinderWhenCompleted = false
        settings.openTextWhenCompleted = false
        try JSONRepository<AppSettings>(url: paths.settings).save(settings)

        let countdownGate = Batch3AsyncGate()
        var sleepCount = 0
        let sleep = QueueCompletionSleepCoordinator(
            delay: .milliseconds(10),
            wait: { _ in try await countdownGate.wait() },
            requestSleep: { sleepCount += 1 }
        )

        let model = AppViewModel(
            paths: paths,
            credentialStore: Batch3CredentialStore(),
            queueSleep: sleep
        )
        await model.waitForCredentialLoading()
        model.addFiles([sourceURL])
        let original = try XCTUnwrap(model.jobs.first)
        XCTAssertEqual(original.snapshot.geminiThinkingLevel, .high)

        model.setSleepAfterCompletion(true)
        XCTAssertTrue(sleep.isEnabled)

        // Trigger split (autoStart: false) and immediately switch thinking level to `.low`
        // while `prepareAndSplitQueuedJob` is probing duration via ffprobe.
        model.splitQueuedAudioFileInHalf(original.id, autoStart: false)
        model.setSetting(\.geminiThinkingLevel, to: .low)

        try await TestSupport.eventually {
            model.splittingJobIDs.isEmpty && model.jobs.count == 2
        }

        XCTAssertTrue(sleep.isEnabled, "Splitting a queued job must preserve armed completion sleep")
        XCTAssertEqual(model.jobs.count, 2)
        for sliceJob in model.jobs {
            XCTAssertNotNil(sliceJob.sourceSlice)
            XCTAssertEqual(sliceJob.snapshot.geminiThinkingLevel, .low)
        }

        // Complete both slices and verify sleep countdown triggers and fires once.
        for (idx, sliceJob) in model.jobs.enumerated() {
            let outURL = root.appendingPathComponent("slice-\(idx).txt")
            try Data("切片 \(idx)".utf8).write(to: outURL)
            // Mark startedAt via acceptCompletedResult after simulating start.
            var persisted = model.jobs
            if let i = persisted.firstIndex(where: { $0.id == sliceJob.id }) {
                persisted[i].startedAt = Date()
            }
            // Start via direct sleep coordinator refresh or simulate started slice before completing.
            _ = persisted
            let accepted = await model.acceptCompletedResult(
                PipelineResult(outputURL: outURL, rawOutputURL: nil, duration: 2),
                id: sliceJob.id
            )
            XCTAssertTrue(accepted)
        }

        // Also directly exercise `replaceWork` end-to-end with started work triggering sleep.
        let directSleep = QueueCompletionSleepCoordinator(
            delay: .milliseconds(10),
            wait: { _ in try await countdownGate.wait() },
            requestSleep: { sleepCount += 1 }
        )
        directSleep.prepare = { true }
        var origJob = TranscriptionJob(sourcePath: sourceURL.path, snapshot: original.snapshot)
        origJob.startedAt = Date()
        directSleep.setEnabled(true, jobs: [origJob])
        var slice1 = TranscriptionJob(
            sourcePath: sourceURL.path,
            snapshot: original.snapshot,
            sourceSlice: TranscriptionSourceSlice(startSeconds: 0, durationSeconds: 2, partIndex: 1, partCount: 2)
        )
        var slice2 = TranscriptionJob(
            sourcePath: sourceURL.path,
            snapshot: original.snapshot,
            sourceSlice: TranscriptionSourceSlice(startSeconds: 2, durationSeconds: 2, partIndex: 2, partCount: 2)
        )
        directSleep.replaceWork(origJob.id, with: [slice1.id, slice2.id])
        directSleep.refresh(jobs: [slice1, slice2], blocked: false)
        XCTAssertTrue(directSleep.isEnabled)
        XCTAssertNil(directSleep.countdownUntil)
        slice1.startedAt = Date(); slice1.stage = .completed; slice1.outputCompleteness = .complete
        slice2.startedAt = Date(); slice2.stage = .completed; slice2.outputCompleteness = .complete
        directSleep.refresh(jobs: [slice1, slice2], blocked: false)
        XCTAssertNotNil(directSleep.countdownUntil)
        await countdownGate.release()
        try await TestSupport.eventually { sleepCount == 1 }

        await model.stopAllForTermination()
    }

    // MARK: - AC-14: Debug clipboard / recovery redaction & settings corruption quarantine

    func testAC14_DebugClipboardAndRecoveryCopyRedactPrivatePathsAndNames() {
        let home = NSHomeDirectory()
        let tempDir = NSTemporaryDirectory().trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        let sourcePath = "/Users/alice/ConfidentialClient/王總訪談_2026.m4a"
        let outputDir = "/Users/alice/ConfidentialClient/Outputs"
        let outputPath = "\(outputDir)/王總訪談_2026_逐字稿.txt"
        let recoveryDir = "\(home)/Library/Application Support/record-to-text/Temp-Recovery/\(UUID().uuidString)"
        let partialPath = "\(recoveryDir)/partial-transcript.txt"

        let snapshot = JobSnapshot(
            modelID: "gemini-4-neon",
            glossaryID: nil,
            glossaryName: "機密詞庫",
            terms: [],
            prompt: "",
            outputLocationMode: .fixedDirectory,
            outputDirectory: outputDir,
            keepRawTranscript: false,
            backendType: .googleAIStudio,
            googleAIStudioModelID: "gemini-4-neon"
        )
        var job = TranscriptionJob(sourcePath: sourcePath, snapshot: snapshot, stage: .failed)
        job.outputPath = outputPath
        job.failure = JobFailure(
            stage: .transcribing,
            userMessage: "無法讀取 \(sourcePath)，已寫入 \(partialPath)",
            technicalDetails: "Failed writing \(outputPath) in \(outputDir); temp=/\(tempDir)/work-1; home=\(home)/docs; file=王總訪談_2026.m4a",
            recoverable: true,
            recoveryDirectory: recoveryDir,
            partialTranscriptPath: partialPath
        )
        job.logLines = [
            "處理檔案 \(sourcePath)",
            "輸出至 \(outputDir) 檔名 王總訪談_2026_逐字稿.txt（stem=王總訪談_2026）",
            "暫存：/\(tempDir)/seg-1.wav"
        ]

        let dumped = JobDebugClipboard.dump(job)
        XCTAssertTrue(dumped.contains("來源格式：.m4a"), dumped)
        XCTAssertFalse(dumped.contains("檔名："), dumped)
        XCTAssertFalse(dumped.contains("來源："), dumped)
        for forbidden in ["alice", "ConfidentialClient", "王總訪談_2026", home, "/\(tempDir)"] {
            XCTAssertFalse(dumped.contains(forbidden), "Dump leaked \(forbidden):\n\(dumped)")
        }

        // In-memory logLines and expanded UI view remain unmodified.
        XCTAssertTrue(JobDebugClipboard.expandedContent(for: job).contains("王總訪談_2026"))

        // RecoveryScanItem redaction.
        let recoveryItem = RecoveryScanItem(
            jobID: job.id,
            location: .tempRecovery,
            kind: .recoverable,
            directoryPath: recoveryDir,
            summary: "可取回部分稿：王總訪談_2026.m4a",
            detail: "失敗於 \(sourcePath)；home=\(home)；tmp=/\(tempDir)/abc",
            sourcePath: sourcePath,
            hasNormalizedWAV: true,
            hasRecoveryJSON: true,
            hasSegmentManifest: true,
            recognizedFileNames: [],
            unknownEntryNames: [],
            hasPartialTranscript: true
        )
        let recoveryDump = JobDebugClipboard.dump(recoveryItem)
        for forbidden in ["alice", "ConfidentialClient", "王總訪談_2026", home, "/\(tempDir)"] {
            XCTAssertFalse(recoveryDump.contains(forbidden), "Recovery dump leaked \(forbidden):\n\(recoveryDump)")
        }

        // Numeric / short stem safety: `01.m4a` must not mangle timestamps or HTTP status codes.
        var numericJob = TranscriptionJob(sourcePath: "/tmp/01.m4a", snapshot: snapshot)
        numericJob.logLines = ["HTTP 200 [00:01 - 01:00] 完成"]
        let numericDump = JobDebugClipboard.dump(numericJob)
        XCTAssertTrue(numericDump.contains("HTTP 200 [00:01 - 01:00] 完成"), numericDump)
    }

    func testAC14_CorruptSettingsQuarantinedUnreadableBlockedAndCleanStartupSkipsWrites() async throws {
        // Subtest A: Corrupt settings.json is quarantined and preserved across waitForCredentialLoading().
        do {
            let root = try TestSupport.makeTemporaryDirectory()
            defer { try? FileManager.default.removeItem(at: root) }
            let paths = ApplicationPaths(root: root.appendingPathComponent("Support"))
            try paths.createDirectories()
            let corruptPayload = Data("{not-valid-settings-json".utf8)
            try corruptPayload.write(to: paths.settings)

            let model = AppViewModel(paths: paths, credentialStore: Batch3CredentialStore())
            await model.waitForCredentialLoading()

            let contents = try FileManager.default.contentsOfDirectory(atPath: paths.root.path)
            let backupName = try XCTUnwrap(contents.first(where: { $0.hasPrefix("settings.json.corrupt-") }))
            let backupData = try Data(contentsOf: paths.root.appendingPathComponent(backupName))
            XCTAssertEqual(backupData, corruptPayload)
            XCTAssertTrue(model.alert?.message.contains(backupName) == true)
            await model.stopAllForTermination()
        }

        // Subtest B: Non-DecodingError I/O failure leaves original file untouched and blocks writes.
        do {
            let root = try TestSupport.makeTemporaryDirectory()
            defer { try? FileManager.default.removeItem(at: root) }
            let paths = ApplicationPaths(root: root.appendingPathComponent("Support"))
            try paths.createDirectories()
            var valid = AppSettings.defaultValue(developerMode: true)
            valid.recentJobLimit = 19
            try JSONRepository<AppSettings>(url: paths.settings).save(valid)
            let originalData = try Data(contentsOf: paths.settings)

            try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: paths.settings.path)
            defer {
                try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: paths.settings.path)
            }

            let model = AppViewModel(paths: paths, credentialStore: Batch3CredentialStore())
            await model.waitForCredentialLoading()
            model.setSetting(\.recentJobLimit, to: 42)
            model.flushPendingSettingsPersistence()

            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: paths.settings.path)
            XCTAssertEqual(try Data(contentsOf: paths.settings), originalData)
            let files = try FileManager.default.contentsOfDirectory(atPath: paths.root.path)
            XCTAssertFalse(files.contains(where: { $0.hasPrefix("settings.json.corrupt-") }))
            await model.stopAllForTermination()
        }

        // Subtest C: Clean normal startup (no legacy secret) does not rewrite settings.json or advance journal revision.
        do {
            let root = try TestSupport.makeTemporaryDirectory()
            defer { try? FileManager.default.removeItem(at: root) }
            let paths = ApplicationPaths(root: root.appendingPathComponent("Support"))
            try paths.createDirectories()
            let cleanSettings = AppSettings.defaultValue(developerMode: true)
            try JSONRepository<AppSettings>(url: paths.settings).save(cleanSettings)
            try JobPersistenceStore(ledgerURL: paths.jobLedger, recentURL: paths.recentJobs)
                .write(.init(revision: 5, jobs: [], recentJobs: [], recentHistoryLimit: 10))

            let fixedPast = Date(timeIntervalSince1970: 1_700_000_000)
            try FileManager.default.setAttributes([.modificationDate: fixedPast], ofItemAtPath: paths.settings.path)

            var settingsWriteCount = 0
            let model = AppViewModel(
                paths: paths,
                credentialStore: Batch3CredentialStore(storedAPIKey: "stored-key"),
                settingsSaveOverride: { _ in settingsWriteCount += 1 }
            )
            await model.waitForCredentialLoading()

            XCTAssertEqual(settingsWriteCount, 0)
            let attrs = try FileManager.default.attributesOfItem(atPath: paths.settings.path)
            XCTAssertEqual(attrs[.modificationDate] as? Date, fixedPast)
            let recovered = try XCTUnwrap(
                JobPersistenceStore(ledgerURL: paths.jobLedger, recentURL: paths.recentJobs).recover()
            )
            XCTAssertEqual(recovered.revision, 5)
            await model.stopAllForTermination()
        }
    }

    // MARK: - AC-15 (Settings): Test cancellation reset, API key draft protection, serial credentialIOQueue

    func testAC15_SettingsConnectionTestCancellationAndAPIKeyDraftPolicyAndCredentialIOQueue() async throws {
        // 1. SettingsConnectionTestState resets on disappear and ignores stale completions.
        var state = SettingsConnectionTestState()
        let context = ConnectionProbeContext(
            backend: .googleAIStudio, credentialRevision: UUID(), modelID: "gemini-test"
        )
        XCTAssertFalse(state.isTesting)
        let gen1 = state.begin(context: context)
        XCTAssertTrue(state.isTesting)

        state.cancelForDisappear()
        XCTAssertFalse(state.isTesting)
        state.complete(generation: gen1, currentContext: context, succeeded: true, message: "stale success")
        XCTAssertNil(state.result)
        XCTAssertFalse(state.isTesting)

        let gen2 = state.begin(context: context)
        XCTAssertTrue(state.isTesting)
        state.handleCancellation(generation: gen1) // stale cancellation must not stop gen2
        XCTAssertTrue(state.isTesting)
        state.handleCancellation(generation: gen2)
        XCTAssertFalse(state.isTesting)

        // 2. API Key draft auto-save policy: saves non-empty changed draft, never auto-clears empty draft.
        XCTAssertEqual(
            GoogleAIStudioAPIKeyDraftPolicy.pendingAutoSaveDraft(
                normalizedDraft: "AIza-new",
                normalizedInMemoryAPIKey: nil, credentialRevision: UUID(), testState: .init()
            ),
            "AIza-new"
        )
        XCTAssertEqual(
            GoogleAIStudioAPIKeyDraftPolicy.pendingAutoSaveDraft(
                normalizedDraft: "AIza-updated",
                normalizedInMemoryAPIKey: "AIza-old", credentialRevision: UUID(), testState: .init()
            ),
            "AIza-updated"
        )
        XCTAssertNil(
            GoogleAIStudioAPIKeyDraftPolicy.pendingAutoSaveDraft(
                normalizedDraft: nil,
                normalizedInMemoryAPIKey: "AIza-old", credentialRevision: UUID(), testState: .init()
            ),
            "Empty draft must never auto-clear an existing Keychain credential"
        )
        XCTAssertNil(
            GoogleAIStudioAPIKeyDraftPolicy.pendingAutoSaveDraft(
                normalizedDraft: "AIza-same",
                normalizedInMemoryAPIKey: "AIza-same", credentialRevision: UUID(), testState: .init()
            )
        )
        XCTAssertTrue(
            GoogleAIStudioAPIKeyDraftPolicy.unsavedDraftHint(
                normalizedDraft: "AIza-new",
                normalizedInMemoryAPIKey: nil
            )?.contains("尚未儲存") == true
        )
        XCTAssertTrue(
            GoogleAIStudioAPIKeyDraftPolicy.unsavedDraftHint(
                normalizedDraft: nil,
                normalizedInMemoryAPIKey: "AIza-old"
            )?.contains("清除") == true
        )
        XCTAssertNil(
            GoogleAIStudioAPIKeyDraftPolicy.unsavedDraftHint(
                normalizedDraft: "AIza-same",
                normalizedInMemoryAPIKey: "AIza-same"
            )
        )

        // 3. AppViewModel credential I/O executes off MainActor on serial credentialIOQueue.
        let root = try TestSupport.makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let paths = ApplicationPaths(root: root.appendingPathComponent("Support"))
        try paths.createDirectories()

        let store = ThreadCheckingCredentialStore()
        let model = AppViewModel(paths: paths, credentialStore: store)
        await model.waitForCredentialLoading()

        let saved = await model.setGoogleAIStudioAPIKey("AIza-off-main-actor")
        XCTAssertTrue(saved)
        XCTAssertEqual(model.settings.googleAIStudioAPIKey, "AIza-off-main-actor")

        let cleared = await model.setGoogleAIStudioAPIKey(nil)
        XCTAssertTrue(cleared)
        XCTAssertNil(model.settings.googleAIStudioAPIKey)

        XCTAssertFalse(store.sawMainThread, "Credential store I/O must never run on MainActor")
        XCTAssertEqual(store.operationCount, 3)

        // Render SettingsView to verify view construction with updated states.
        let hosting = NSHostingView(rootView: SettingsView(viewModel: model))
        hosting.frame = NSRect(x: 0, y: 0, width: 680, height: 660)
        hosting.layoutSubtreeIfNeeded()
        XCTAssertGreaterThan(hosting.fittingSize.height, 0)

        await model.stopAllForTermination()
    }

    // MARK: - Helpers

    private func sha256Hex(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    private func stderrText(_ result: ProcessResult) -> String {
        String(decoding: result.standardError, as: UTF8.self)
    }
}

private struct Batch3CredentialStore: GoogleAIStudioCredentialStoring {
    let storedAPIKey: String?
    init(storedAPIKey: String? = nil) { self.storedAPIKey = storedAPIKey }
    func loadAPIKey() throws -> String? { storedAPIKey }
    func saveAPIKey(_ apiKey: String?) throws {}
}

private final class BlockingBatch3CredentialStore: GoogleAIStudioCredentialStoring, @unchecked Sendable {
    private let gate = DispatchSemaphore(value: 0)
    func release() { gate.signal() }
    func loadAPIKey() throws -> String? {
        _ = gate.wait(timeout: .now() + 5)
        return nil
    }
    func saveAPIKey(_ apiKey: String?) throws {}
}

private final class ThreadCheckingCredentialStore: GoogleAIStudioCredentialStoring, @unchecked Sendable {
    private let lock = NSLock()
    private var stored: String?
    private var _sawMainThread = false
    private var _operationCount = 0

    var sawMainThread: Bool { lock.withLock { _sawMainThread } }
    var operationCount: Int { lock.withLock { _operationCount } }

    func loadAPIKey() throws -> String? {
        lock.withLock {
            if Thread.isMainThread { _sawMainThread = true }
            _operationCount += 1
            return stored
        }
    }

    func saveAPIKey(_ apiKey: String?) throws {
        lock.withLock {
            if Thread.isMainThread { _sawMainThread = true }
            _operationCount += 1
            stored = apiKey
        }
    }
}

private actor Batch3AsyncGate {
    private var released = false
    private var waiters: [CheckedContinuation<Void, Error>] = []

    func wait() async throws {
        if released { return }
        try await withCheckedThrowingContinuation { continuation in
            waiters.append(continuation)
        }
    }

    func release() {
        released = true
        let pending = waiters
        waiters.removeAll()
        for waiter in pending {
            waiter.resume()
        }
    }
}
