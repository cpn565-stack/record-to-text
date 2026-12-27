import CryptoKit
import Foundation

public struct RecordingID: Codable, Equatable, Sendable {
    public let sha256: String
    public let bytes: Int64

    public init(_ facts: LocalSourceFacts) {
        sha256 = facts.sha256
        bytes = facts.byteCount
    }

    private init(sha256: String, bytes: Int64) {
        self.sha256 = sha256
        self.bytes = bytes
    }

    public init(checking url: URL) throws {
        self = try Self.verify(checking: url).identity
    }

    public static func verify(checking url: URL) throws -> (identity: RecordingID, attributeSignature: String) {
        try Task.checkCancellation()
        let before = try LocalSourceVerification.attributeSignature(of: url)
        let bytes = try Int64(url.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? -1)
        let sha256 = try FileIntegrity.sha256(of: url)
        let after = try LocalSourceVerification.attributeSignature(of: url)
        guard after == before, bytes > 0 else {
            throw Self.changed
        }
        return (RecordingID(sha256: sha256, bytes: bytes), after)
    }

    public static var changed: CloudResumeCheckpointError {
        .incompatibleRecovery("來源錄音已變更，請重新選擇原檔或建立新工作")
    }
}

public struct TranscriptEvidence: Codable, Equatable, Sendable {
    public let source: RecordingID
    public let outputHash: String
    public let startMs: Int
    public let endMs: Int
    public let contract: String

    init(source: RecordingID, text: String, job: TranscriptionJob, duration: Double) {
        self.source = source
        startMs = Int(((job.sourceSlice?.startSeconds ?? 0) * 1000).rounded())
        endMs = startMs + Int((duration * 1000).rounded())
        contract = job.snapshot.outputContract
        let normalized = text
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
        outputHash = SHA256.hash(data: Data(normalized.utf8))
            .map { String(format: "%02x", $0) }
            .joined()
    }
}

extension JobSnapshot {
    public var outputContract: String {
        if backendType == .openAI, openAI.mode == .deep, openAI.references?.people.isEmpty == false {
            return "transcript_turns_v2"
        }
        if backendType == .openAI {
            return openAI.mode.contract
        }
        return backendType == .localQwen ? "local-v1" : "gemini-v1"
    }
}

public struct CheckpointOrigin: Codable, Equatable, Sendable {
    let version: Int
    let coordinate: String
    let source: RecordingID
    let parent: UUID?
    let backend: ASRBackendType
    let model: String
    let contract: String
    let astraRequestDigest: String?

    func matchesProfile(_ snapshot: JobSnapshot) -> Bool {
        guard snapshot.backendType == .openAI, snapshot.openAI.mode == .deep else {
            return true
        }
        guard snapshot.openAI.profile.supported else {
            return false
        }
        guard let astraRequestDigest else {
            return snapshot.openAI.profile == AstraProfile() && snapshot.openAI.references == nil
        }
        return astraRequestDigest == snapshot.astraRequestDigest
    }

    init(job: TranscriptionJob, source: RecordingID) {
        version = 1
        coordinate = "absolute-seconds"
        self.source = source
        parent = job.continuationParentJobID
        backend = job.snapshot.backendType
        model = job.snapshot.requestedModelID
        contract = job.snapshot.outputContract
        astraRequestDigest = job.snapshot.astraRequestDigest
    }
}

public enum TranscriptBody {
    // Inspect a copy. A plain date, number or spoken time is content.
    private static let furniture: NSRegularExpression? = try? NSRegularExpression(
        pattern: #"(?i)^\s*(?:[\[【]\s*\d+:\d\d(?::\d\d)?(?:[.,]\d+)?\s*[-–—~至]\s*\d+:\d\d(?::\d\d)?(?:[.,]\d+)?\s*[\]】]|[\[【](?:第\s*\d+/\d+\s*段未完成｜[^】]+|此處約缺少[^】]+|時間標記提示：[^\]]+|漏稿提示：[^\]]+|靜音|無語音|缺口|聽不清楚|分段時間)[\]】]|(?:講者|說話者|发言人|發言人|Speaker|S)\s*[A-Za-z0-9甲乙丙丁一二三四]*\s*[:：]|無人說話[。.]?$|未偵測到可辨識語音[。.]?$)\s*"#
    )

    public static func containsSpeech(_ text: String) -> Bool {
        for line in text.split(whereSeparator: \.isNewline) {
            var cleaned = String(
                String.UnicodeScalarView(
                    line.unicodeScalars.filter { $0.properties.generalCategory != .format }
                )
            ).trimmingCharacters(in: .whitespacesAndNewlines)
            if cleaned.hasPrefix("【摘要】") || cleaned.hasPrefix("摘要：") || cleaned.hasPrefix("## 摘要") {
                break
            }
            if let regex = furniture {
                while let match = regex.firstMatch(in: cleaned, range: NSRange(cleaned.startIndex..., in: cleaned)),
                      let range = Range(match.range, in: cleaned) {
                    cleaned.removeSubrange(range)
                }
            }
            if cleaned.rangeOfCharacter(from: .alphanumerics) != nil {
                return true
            }
        }
        return false
    }
}
