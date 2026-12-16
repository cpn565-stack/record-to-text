import RecordToTextCore

/// Plain-language guidance derived only from persisted, typed evidence. This
/// presentation never creates retry capabilities or infers an IAM diagnosis.
struct JobFailurePresentation: Equatable {
    enum Action: Equatable {
        case settings
        case environmentCheck
    }

    let title: String
    let guidance: String?
    let action: Action?

    static func pausedTitle(for job: TranscriptionJob) -> String? {
        if job.serviceRecovery?.state == .paused {
            return "\(job.snapshot.backendType.recipient) 忙碌，已暫停"
        }
        guard let recovery = job.networkRecovery, recovery.state == .paused else { return nil }
        if job.snapshot.backendType == .openAI && recovery.resultUnknown {
            return "請求結果未知，已暫停"
        }
        return recovery.stopReason == .appRestarted ? "上次工作中斷，已暫停" : "網路恢復逾限，已暫停"
    }

    static func resolve(failure: JobFailure, backend: ASRBackendType) -> Self {
        if let diagnostic = failure.cloudDiagnostic {
            if backend == .openAI {
                // Build 33 inferred offline without a recorded transport cause.
                if diagnostic.category == .offline, diagnostic.stage == .unknown, diagnostic.errorChain.isEmpty {
                    return Self(title: "未能確認 OpenAI 的處理結果。",
                                guidance: "舊版未保留中斷原因，無法判斷是否離線。", action: nil)
                }
                let guidance: String?
                switch diagnostic.category {
                case .connectionLost, .incompleteStream, .urlSessionTimeout:
                    guidance = "請檢查網路及代理連線，並先核對 OpenAI 用量再決定是否重試。"
                case .offline, .dnsFailure, .hostUnreachable, .tlsFailure:
                    guidance = "請確認網路連線及代理設定。"
                default:
                    guidance = nil
                }
                return Self(title: diagnostic.openAIMessage, guidance: guidance, action: nil)
            }
            return resolve(diagnostic: diagnostic, fallbackMessage: failure.userMessage)
        }
        if failure.stage == .preparingRuntime, backend == .localQwen {
            return Self(
                title: "本機轉錄環境未能完成準備。",
                guidance: "請先執行環境檢查，確認所需工具與模型是否就緒。",
                action: .environmentCheck
            )
        }
        // Older records do not necessarily retain a classified cause. Preserve
        // their original message rather than guessing from arbitrary text.
        return Self(title: failure.userMessage, guidance: nil, action: nil)
    }

    static func resolve(diagnostic: CloudFailureDiagnostic, fallbackMessage: String) -> Self {
        switch diagnostic.httpStatus {
        case 401:
            return Self(title: "登入或金鑰需要更新。",
                        guidance: "請在轉錄服務設定中更新金鑰或重新登入，再使用此列提供的重試動作。",
                        action: .settings)
        case 403:
            return Self(title: "Google 拒絕這筆工作的存取要求。",
                        guidance: "請核對服務設定中的專案、位置、模型與帳號權限；詳細原因需依 Google 回應確認。",
                        action: .settings)
        case 429:
            return Self(title: "服務忙碌或配額已達限制。",
                        guidance: "請留意這筆工作的等待或重試狀態，並確認服務配額。",
                        action: nil)
        default:
            break
        }

        switch diagnostic.category {
        case .authentication, .authUnavailable:
            return Self(title: "目前無法使用 Google 登入或金鑰。",
                        guidance: "請在轉錄服務設定檢查金鑰、登入狀態與存取權限。",
                        action: .settings)
        case .rateLimited, .serverError:
            return Self(title: "服務忙碌或暫時無法處理。",
                        guidance: "請留意這筆工作的等待或重試狀態；若持續發生，再檢查服務配額與狀態。",
                        action: nil)
        case .connectionLost, .offline, .dnsFailure, .hostUnreachable, .tlsFailure:
            return Self(title: "無法完成與 Google 的連線。",
                        guidance: "請確認網路連線，再查看此列的可用操作。",
                        action: nil)
        case .urlSessionTimeout, .requestDeadlineExceeded, .segmentDeadlineExceeded, .incompleteStream:
            return Self(title: diagnostic.userMessage,
                        guidance: "這次請求未完整完成；請查看已保留的內容與此列的可用操作。",
                        action: nil)
        default:
            return Self(title: fallbackMessage, guidance: nil, action: nil)
        }
    }
}
