import Foundation

public extension TranscriptionJob {
    var cloudContinuationID: UUID? { continuationJobID ?? networkContinuationJobID }
    var isCloudRecoveryPaused: Bool {
        continuationPending == true || (stage == .interrupted && (
            (networkRecovery != nil && networkRecovery?.state != .resolved) ||
            (serviceRecovery != nil && serviceRecovery?.state != .resolved)))
    }
}

/// Read-only validation and construction shared by every manual cloud resend.
/// The App saves the parent/child relationship before allowing execution.
public enum CloudJobContinuation {
    public static func make(
        from original: TranscriptionJob,
        paths: ApplicationPaths,
        preferredCloudSettings: AppSettings? = nil,
        preservedSnapshot: JobSnapshot? = nil
    ) throws -> TranscriptionJob {
        guard original.unverifiedCheckpoint != true else {
            throw CloudResumeCheckpointError.incompatibleRecovery("先從復原掃描取回部分稿。檢查點無法核對，如需從頭轉錄請另建工作。")
        }
        guard FileManager.default.fileExists(atPath: original.sourcePath) else {
            throw CloudResumeCheckpointError.incompatibleRecovery("找不到原始錄音")
        }
        let targetSnapshot: JobSnapshot
        if let preservedSnapshot, preservedSnapshot.backendType != .localQwen {
            targetSnapshot = original.snapshot.withCloudContinuationSnapshot(preservedSnapshot)
        } else if let preferredCloudSettings, preferredCloudSettings.backendType != .localQwen {
            targetSnapshot = original.snapshot.withCloudContinuationSettings(preferredCloudSettings)
        } else {
            targetSnapshot = original.snapshot.withGoogleAIStudioAPIKey(nil)
        }
        guard original.snapshot.outputContract == targetSnapshot.outputContract else {
            throw CloudResumeCheckpointError.incompatibleRecovery("服務或輸出格式不同。請明確建立新工作，將從頭轉錄並可能再次計費。")
        }
        let validationJob: TranscriptionJob = {
            var candidate = original
            candidate.snapshot = targetSnapshot
            return candidate
        }()
        var recoveryPath: String?
        let recordedCompletedSegmentCount = max(
            original.networkRecovery?.completedSegmentCount ?? 0,
            original.serviceRecovery?.completedSegmentCount ?? 0
        )
        let resolvedRecoveryURL = paths.resolveCloudRecoveryDirectory(
            jobID: original.id,
            explicitRecoveryPath: original.failure?.recoveryDirectory,
            inheritedRecoveryPath: original.resumeFromRecoveryDirectory,
            requireManifest: false
        )
        if let directoryURL = resolvedRecoveryURL {
            let path = directoryURL.path
            let manifestURL = directoryURL.appendingPathComponent(RecoveryScanner.segmentManifestFileName)
            if FileManager.default.fileExists(atPath: manifestURL.path) {
                let manifest = try JSONDecoder().decode(AudioSegmentManifest.self, from: Data(contentsOf: manifestURL))
                let completed = manifest.segments.filter { $0.status == .completed || $0.status == .completedWithGaps }
                if !completed.isEmpty {
                    let checkpoint = try CloudResumeCheckpointLoader.load(recoveryDirectory: directoryURL,
                        job: validationJob, sourceDuration: manifest.sourceDurationSeconds,
                        sourceTimeOffset: original.sourceSlice?.startSeconds ?? 0,
                        maximumSegmentDuration: manifest.maximumSegmentDurationSeconds, paths: paths,
                        allowCrossCloudBackend: true)
                    guard checkpoint.reusableSegments.count == completed.count else {
                        throw CloudResumeCheckpointError.invalidManifest("已完成片段的文字檔遺失或損壞；未自動從頭重做")
                    }
                    recoveryPath = path
                } else if recordedCompletedSegmentCount > 0 {
                    throw CloudResumeCheckpointError.invalidManifest("紀錄顯示已有完成片段，但檢查點沒有可沿用的片段；未自動從頭重做")
                }
            } else if recordedCompletedSegmentCount > 0 {
                throw CloudResumeCheckpointError.missingManifest
            }
        } else if recordedCompletedSegmentCount > 0 {
            throw CloudResumeCheckpointError.missingManifest
        }
        let normalizedTargetProject = targetSnapshot.vertexAIProjectID?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let normalizedOriginalProject = original.snapshot.vertexAIProjectID?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let switchedQuotaRoute = targetSnapshot.backendType != original.snapshot.backendType
            || targetSnapshot.requestedModelID != original.snapshot.requestedModelID
            || (targetSnapshot.backendType == .vertexAI && (
                targetSnapshot.vertexAILocation != original.snapshot.vertexAILocation
                || normalizedTargetProject != normalizedOriginalProject
            ))
        let switchedSettings = switchedQuotaRoute
            || targetSnapshot.geminiThinkingLevel != original.snapshot.geminiThinkingLevel
        var next = TranscriptionJob(sourcePath: original.sourcePath,
            snapshot: targetSnapshot, sourceSlice: original.sourceSlice,
            resumeFromRecoveryDirectory: recoveryPath)
        next.continuationParentJobID = original.id
        next.checkpointOwnerID = recoveryPath.flatMap { UUID(uuidString: URL(fileURLWithPath: $0).lastPathComponent) }
        next.cloudDiagnostics = original.cloudDiagnostics
        if !switchedQuotaRoute, let notBefore = original.serviceRecovery?.serverNotBefore, notBefore > Date() {
            var waiting = original.serviceRecovery!
            waiting.state = .coolingDown; waiting.stopReason = nil
            waiting.nextRetryAt = notBefore
            next.serviceRecovery = waiting
        }
        if switchedSettings {
            let thinkingSuffix: String = {
                guard targetSnapshot.backendType != .localQwen,
                      !GeminiGenerationConfig.supportedThinkingLevels(modelID: targetSnapshot.requestedModelID).isEmpty
                else {
                    return ""
                }
                let resolved = GeminiGenerationConfig.resolvedThinkingLevel(
                    targetSnapshot.geminiThinkingLevel,
                    modelID: targetSnapshot.requestedModelID
                )
                return " · 思考：\(resolved.shortDisplayName)"
            }()
            if preservedSnapshot != nil {
                next.logLines.append(
                    recoveryPath == nil
                        ? "改回原工作雲端設定（\(targetSnapshot.engineDisplayName)\(thinkingSuffix)）重新送出。"
                        : "改回原工作雲端設定（\(targetSnapshot.engineDisplayName)\(thinkingSuffix)）續跑未完成片段；已完成片段會驗證並沿用。"
                )
            } else {
                next.logLines.append(
                    recoveryPath == nil
                        ? "改用目前所選雲端設定（\(targetSnapshot.engineDisplayName)\(thinkingSuffix)）重新送出。"
                        : "改用目前所選雲端設定（\(targetSnapshot.engineDisplayName)\(thinkingSuffix)）續跑未完成片段；已完成片段會驗證並沿用。"
                )
            }
        } else {
            next.logLines.append(recoveryPath == nil ? "使用原工作設定重新送出。" : "重送未完成片段；已完成片段會驗證並沿用。")
        }
        if original.networkRecovery?.resultUnknown == true || original.serviceRecovery?.resultUnknown == true {
            next.logLines.append("先前請求結果未知，重送未完成片段可能再次計費。")
        }
        return next
    }
}
