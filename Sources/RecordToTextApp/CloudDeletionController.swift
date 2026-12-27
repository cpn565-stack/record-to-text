import Foundation
import RecordToTextCore

extension AppViewModel {
    /// A running job still needs its own upload, so only older entries count.
    private var cloudDeletionCutoff: Date {
        guard let activeJobID else { return Date() }
        return jobs.first { $0.id == activeJobID }?.startedAt ?? .distantPast
    }

    func refreshPendingCloudDeletions() {
        pendingCloudDeletions = CloudCleanupLedger(paths: paths).entries(before: cloudDeletionCutoff, includingReleased: true)
    }

    func forgetCloudDeletion(_ entry: CloudCleanupLedger.Entry) throws {
        guard !isRetryingCloudDeletions, entry.createdAt < cloudDeletionCutoff || entry.deletionFailed == true else { return }
        try CloudCleanupLedger(paths: paths).forget(entry)
        refreshPendingCloudDeletions()
    }

    func retryPendingCloudDeletions() async {
        refreshPendingCloudDeletions()
        guard pendingCloudDeletionCount > 0, !isRetryingCloudDeletions else { return }
        isRetryingCloudDeletions = true
        defer { isRetryingCloudDeletions = false }
        let cutoff = cloudDeletionCutoff
        let session = GeminiTransportHelper.makeInteractiveProbeSession()
        defer { session.finishTasksAndInvalidate() }
        if let key = settings.googleAIStudioAPIKey, !key.isEmpty {
            await GoogleAIStudioBackend(
                urlSession: session, configuration: .init(apiKey: key),
                cleanupLedger: CloudCleanupLedger(paths: paths)
            ).retryPendingDeletions(before: cutoff, includingReleased: true)
        }
        await VertexAIGeminiBackend(
            authService: GCloudAuthService(customGCloudPath: settings.customGCloudPath),
            urlSession: session,
            cleanupLedger: GCSCleanupLedger(paths: paths)
        ).retryPendingDeletions(before: cutoff, includingReleased: true)
        refreshPendingCloudDeletions()
    }
}
