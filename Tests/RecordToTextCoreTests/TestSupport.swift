import Foundation
@testable import RecordToTextCore

enum TestSupport {
    @MainActor
    static func eventually(_ predicate: () async -> Bool) async throws {
        let deadline = ContinuousClock.now.advanced(by: .seconds(5))
        while !(await predicate()) {
            guard ContinuousClock.now < deadline else { throw TestTimeout() }
            try await Task.sleep(for: .milliseconds(5))
        }
    }
    private struct TestTimeout: Error {}
    static func makeTemporaryDirectory() throws -> URL {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent(
                "record-to-text-tests-\(UUID().uuidString)",
                isDirectory: true
            )
        try FileManager.default.createDirectory(
            at: directory,
            withIntermediateDirectories: true
        )
        return directory
    }

    static func writeUsableLocalV2Checkpoint(
        in recoveryDirectory: URL,
        jobID: UUID = UUID(),
        completedText: String = "已完成一段。"
    ) throws {
        let layout = LocalCheckpointLayout(recoveryDirectory: recoveryDirectory)
        let workEnd = Int64(4 * 16_000)
        let hex = String(repeating: "a", count: 64)
        let identity = LocalIdentityDocument(
            jobID: jobID.uuidString,
            source: LocalSourceIdentity(
                sourceSHA256: hex,
                sourceByteCount: 1_024,
                sourceLocator: "/tmp/sample.wav",
                normalizationProfile: .current,
                decoder: LocalDecoderIdentity(
                    executablePath: "/opt/homebrew/bin/ffmpeg",
                    versionLine: "ffmpeg 9.0",
                    signature: "sig"
                ),
                sliceStartSeconds: nil,
                workStartSample: 0,
                workEndSample: workEnd
            ),
            normalizationProfile: .current,
            inference: LocalInferenceIdentity(
                runtimeKind: "mlx-audio",
                modelID: ASRModelDescriptor.appleSiliconDefault.id,
                modelRevision: ASRModelDescriptor.appleSiliconDefault.revision ?? "rev1",
                modelManifestDigest: hex,
                language: "Chinese",
                promptDigest: hex,
                termsDigest: hex,
                promptChannel: LocalPromptChannel.none,
                allowMissingPrompt: false,
                maximumTokens: ASRRequest.defaultMaximumTokens,
                samplerDigest: hex,
                mlxVersion: "0.1",
                mlxAudioVersion: "0.1"
            ),
            presentation: LocalPresentationOptions(
                openCCConfiguration: "s2tw.json",
                outputLocatorHint: "/tmp/out.txt",
                jobUUID: jobID.uuidString
            )
        )
        let rootPlan = LocalRootPlan(
            rootID: "root-0001",
            order: 0,
            startSample: 0,
            endSample: workEnd,
            pcmSHA256: hex,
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
            createdAt: "2026-12-16T00:00:00Z"
        )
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
                pcmSHA256: hex,
                finishEvidence: LocalFinishEvidence(
                    generationTokens: 12,
                    maximumTokens: ASRRequest.defaultMaximumTokens,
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
        try AtomicFileWriter.write(
            try JSONEncoder().encode(rootState),
            to: layout.stateURL(rootID: rootPlan.rootID)
        )
    }
}

/// Suspends a fake countdown or final flush until the test explicitly releases
/// it. Cancellation removes the waiter, so stale callbacks can be tested too.
actor RecoveryTestGate {
    private var waiters: [UUID: CheckedContinuation<Void, Error>] = [:]
    private(set) var calls = 0
    func wait() async throws {
        let id = UUID()
        try await withTaskCancellationHandler {
            try Task.checkCancellation()
            try await withCheckedThrowingContinuation { continuation in
                calls += 1
                waiters[id] = continuation
            }
        } onCancel: { Task { await self.cancel(id) } }
    }
    func release() {
        let pending = waiters.values
        waiters.removeAll()
        for waiter in pending { waiter.resume() }
    }
    private func cancel(_ id: UUID) { waiters.removeValue(forKey: id)?.resume(throwing: CancellationError()) }
}
