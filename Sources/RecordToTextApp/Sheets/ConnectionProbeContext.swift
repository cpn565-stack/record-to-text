import Foundation
import RecordToTextCore
import SwiftUI

/// An in-memory identity for one connection check. Never put credentials,
/// credential fragments or credential hashes in this value or in diagnostics.
struct ConnectionProbeContext: Equatable, Sendable {
    let backend: ASRBackendType
    let credentialRevision: UUID
    let modelID: String
    var projectID: String? = nil
    var location: String? = nil
    var gcloudConfigurationIdentity: String? = nil

    /// These values select the CLI configuration; none is an access token.
    /// An account changed outside this process still requires a new explicit
    /// check. This does not inspect CLI credential files or claim to track them.
    static func gcloudIdentity(
        customPath: String,
        environment: [String: String]
    ) -> String {
        [
            customPath.trimmingCharacters(in: .whitespacesAndNewlines),
            environment["CLOUDSDK_CONFIG"] ?? "",
            environment["CLOUDSDK_ACTIVE_CONFIG_NAME"] ?? ""
        ].joined(separator: "\n")
    }
}

/// Transient presentation state, deliberately not Codable. The failed-draft
/// guard survives model/project edits independently of the visible probe result.
struct SettingsConnectionTestState: Equatable, Sendable {
    private(set) var isTesting = false
    private(set) var result: String?
    private(set) var succeeded: Bool?
    private(set) var context: ConnectionProbeContext?
    private(set) var completedAt: Date?
    private(set) var needsValidation = false
    private(set) var rejectedCredentialRevision: UUID?
    private(set) var generation = UUID()

    mutating func begin(context: ConnectionProbeContext) -> UUID {
        generation = UUID()
        self.context = context
        isTesting = true
        result = nil
        succeeded = nil
        completedAt = nil
        needsValidation = false
        return generation
    }

    @discardableResult
    mutating func complete(
        generation token: UUID,
        currentContext: ConnectionProbeContext,
        succeeded: Bool,
        message: String,
        at date: Date = Date()
    ) -> Bool {
        guard isTesting, generation == token else { return false }
        guard context == currentContext else {
            // If completion runs before SwiftUI's onChange, discard the result
            // and leave the same visible state that the edit would produce.
            invalidateIfContextChanged(to: currentContext)
            return false
        }
        isTesting = false
        self.succeeded = succeeded
        result = message
        completedAt = date
        needsValidation = false
        if currentContext.backend == .googleAIStudio {
            if !succeeded {
                rejectedCredentialRevision = currentContext.credentialRevision
            } else if rejectedCredentialRevision == currentContext.credentialRevision {
                rejectedCredentialRevision = nil
            }
        }
        return true
    }

    /// A view can call this after each context edit; completion also checks the
    /// current context, so a response cannot win a race with SwiftUI onChange.
    @discardableResult
    mutating func invalidateIfContextChanged(to currentContext: ConnectionProbeContext) -> Bool {
        guard let context, context != currentContext else { return false }
        generation = UUID()
        isTesting = false
        result = nil
        succeeded = nil
        self.context = nil
        completedAt = nil
        needsValidation = true
        return true
    }

    mutating func handleCancellation(generation token: UUID) {
        guard generation == token else { return }
        generation = UUID()
        isTesting = false
        result = nil
        succeeded = nil
        context = nil
        completedAt = nil
    }

    mutating func cancelForDisappear() {
        clearResult()
        rejectedCredentialRevision = nil
    }

    mutating func clearResult() {
        generation = UUID()
        isTesting = false
        result = nil
        succeeded = nil
        context = nil
        completedAt = nil
        needsValidation = false
    }

    mutating func setImmediateFailure(_ message: String) {
        clearResult()
        result = message
        succeeded = false
    }

    func blocksAutoSave(credentialRevision: UUID) -> Bool {
        rejectedCredentialRevision == credentialRevision
    }

    var statusLabel: String {
        if isTesting { return "正在驗證這組設定…" }
        if needsValidation { return "設定已變更，請重新驗證" }
        if succeeded == true { return "這組設定連線可用" }
        if succeeded == false { return "這組設定尚未通過驗證" }
        return "尚未驗證這組設定"
    }
}

@MainActor
final class SettingsConnectionTestController: ObservableObject {
    @Published var apiKeyTestState = SettingsConnectionTestState()
    @Published var vertexAuthTestState = SettingsConnectionTestState()
    @Published private(set) var apiKeyFailureShakeTrigger = 0
    @Published private(set) var vertexFailureShakeTrigger = 0

    func recordImmediateAPIKeyFailure(_ message: String) {
        apiKeyTestState.setImmediateFailure(message)
        apiKeyFailureShakeTrigger += 1
    }

    @discardableResult
    func completeAPIKeyTest(
        generation: UUID,
        currentContext: ConnectionProbeContext,
        succeeded: Bool,
        message: String,
        at date: Date = Date()
    ) -> Bool {
        let accepted = apiKeyTestState.complete(
            generation: generation, currentContext: currentContext,
            succeeded: succeeded, message: message, at: date
        )
        if accepted && !succeeded { apiKeyFailureShakeTrigger += 1 }
        return accepted
    }

    @discardableResult
    func completeVertexTest(
        generation: UUID,
        currentContext: ConnectionProbeContext,
        succeeded: Bool,
        message: String,
        at date: Date = Date()
    ) -> Bool {
        let accepted = vertexAuthTestState.complete(
            generation: generation, currentContext: currentContext,
            succeeded: succeeded, message: message, at: date
        )
        if accepted && !succeeded { vertexFailureShakeTrigger += 1 }
        return accepted
    }
}

/// Storage and service availability are intentionally separate concepts.
struct CredentialStoragePresentation: Equatable {
    let title: String
    let symbol: String
    let needsAttention: Bool

    init(
        state: GoogleAIStudioCredentialStorageState,
        isLoading: Bool,
        isSaving: Bool,
        migrationPending: Bool
    ) {
        if isLoading {
            title = "正在讀取 Keychain"
            symbol = "hourglass"
            needsAttention = false
        } else if isSaving {
            title = "正在儲存至 Keychain"
            symbol = "hourglass"
            needsAttention = false
        } else {
            switch state {
            case .absent:
                title = "尚未儲存金鑰"
                symbol = "key"
                needsAttention = false
            case .stored:
                title = migrationPending ? "已存入 Keychain · 舊資料待清理" : "已儲存於 Keychain"
                symbol = "lock.shield"
                needsAttention = migrationPending
            case .memoryOnly:
                title = "僅本次開啟有效 · 尚未存入 Keychain"
                symbol = "exclamationmark.triangle"
                needsAttention = true
            case .unavailable:
                title = "Keychain 狀態無法確認"
                symbol = "exclamationmark.triangle"
                needsAttention = true
            }
        }
    }
}
