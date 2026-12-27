import AppKit
import RecordToTextCore
import SwiftUI

struct JobLogExpansionState: Equatable, Sendable {
    private(set) var expandedIDs: Set<UUID> = []

    func isExpanded(_ id: UUID) -> Bool {
        expandedIDs.contains(id)
    }

    mutating func setExpanded(_ expanded: Bool, for id: UUID) {
        if expanded {
            expandedIDs.insert(id)
        } else {
            expandedIDs.remove(id)
        }
    }

    mutating func toggle(_ id: UUID) {
        setExpanded(!isExpanded(id), for: id)
    }

    mutating func prune(retaining ids: Set<UUID>) {
        expandedIDs.formIntersection(ids)
    }
}

struct ExpandableDebugTextPanel: View {
    let text: String
    let showJumpToLatest: Bool
    var developerJobID: UUID? = nil
    var developerBadges: [String] = []

    @Environment(\.colorSchemeContrast) private var contrast

    var body: some View {
        ScrollViewReader { proxy in
            VStack(alignment: .leading, spacing: 6) {
                if showJumpToLatest || developerJobID != nil || !developerBadges.isEmpty {
                    HStack(spacing: AppSpacing.sm) {
                        Text("完整執行日誌與診斷")
                            .font(.caption2.weight(.semibold))
                            .foregroundStyle(.secondary)

                        if let developerJobID {
                            AnimatedCopyButton(
                                title: String(developerJobID.uuidString.prefix(8)),
                                controlSize: .mini,
                                borderless: true,
                                labelFont: AppTypography.monoDetail
                            ) {
                                NSPasteboard.general.clearContents()
                                NSPasteboard.general.setString(developerJobID.uuidString, forType: .string)
                            }
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                            .help("複製工作 UUID：\(developerJobID.uuidString)")
                        }

                        ForEach(developerBadges, id: \.self) { badge in
                            StatusBadge(text: badge, color: AppColors.neutral)
                        }

                        Spacer()

                        if showJumpToLatest {
                            Button("跳至最新") {
                                proxy.scrollTo("debug-panel-bottom", anchor: .bottom)
                            }
                            .buttonStyle(.link)
                            .font(.caption2)
                            .help("捲動到最新一則日誌")
                        }
                    }
                }

                ScrollView(.vertical) {
                    VStack(alignment: .leading, spacing: 0) {
                        Text(text)
                            .font(AppTypography.monoDetail)
                            .foregroundStyle(.primary)
                            .textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .fixedSize(horizontal: false, vertical: true)
                        Color.clear
                            .frame(height: 1)
                            .id("debug-panel-bottom")
                    }
                    .padding(AppSpacing.sm)
                }
                .frame(maxHeight: 220)
                .background(
                    AppColors.insetSurface,
                    in: RoundedRectangle(cornerRadius: AppRadius.row)
                )
                .overlay {
                    RoundedRectangle(cornerRadius: AppRadius.row)
                        .stroke(AppColors.hairlineBorder(colorSchemeContrast: contrast), lineWidth: 1)
                }
            }
        }
    }
}

enum JobDebugClipboard {
    static func streamMetrics(_ attempt: CloudAttemptDiagnostic) -> String {
        var fields = [String]()
        if let seconds = attempt.firstResponseByteSeconds {
            fields.append(String(format: "首個回應位元組 %.2f 秒", seconds))
        }
        if let events = attempt.sseEventCount { fields.append("串流事件 \(events)") }
        if let bytes = attempt.receivedByteCount { fields.append("接收 \(bytes) bytes") }
        if let seconds = attempt.completedSeconds { fields.append(String(format: "耗時 %.2f 秒", seconds)) }
        return fields.joined(separator: "　")
    }

    static func dump(_ report: AstraTrial.Report) -> String {
        var lines = ["record-to-text \(bundleVersionLabel) · OpenAI · \(OpenAIMode.deep.rawValue) · 30 秒試轉"]
        if let attempt = report.attempt {
            lines.append(attempt.httpStatus.map { "HTTP \($0)" } ?? "未記錄 HTTP 狀態")
            lines.append(streamMetrics(attempt))
        }
        if let failure = report.diagnostic {
            lines.append(failure.debugSummary)
            lines.append("請求結果未知")
        } else if let failure = report.failure {
            lines.append(failure)
        } else {
            lines.append("試轉完成")
        }
        return lines.filter { !$0.isEmpty }.joined(separator: "\n")
    }

    static func copy(_ summary: RecentJobSummary) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(dump(summary), forType: .string)
    }

    static func dump(_ summary: RecentJobSummary) -> String {
        ["record-to-text 完成工作診斷", "版本：\(bundleVersionLabel)",
         "工作：\(summary.id.uuidString)",
         "狀態：\(summary.stage == .completed ? summary.resolvedOutputCompleteness.completionLabel : summary.stage.displayName)",
         summary.cloudDiagnostics?.debugSummary ?? "（舊工作未保存分段診斷）"].joined(separator: "\n")
    }

    static func copy(_ job: TranscriptionJob) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(dump(job), forType: .string)
    }

    static func logToggleTitle(isExpanded: Bool, lineCount: Int, hasDiagnostics: Bool) -> String {
        if lineCount > 0 {
            return isExpanded ? "收合日誌" : "展開日誌（\(lineCount)）"
        }
        if hasDiagnostics {
            return isExpanded ? "收合診斷" : "展開診斷"
        }
        return ""
    }

    static func recentDiagnosticsToggleTitle(isExpanded: Bool) -> String {
        isExpanded ? "收合診斷" : "展開診斷"
    }

    static func expandedContent(for job: TranscriptionJob) -> String {
        var sections: [String] = []
        if !job.logLines.isEmpty {
            sections.append(job.logLines.joined(separator: "\n"))
        }
        if let diagnostics = job.cloudDiagnostics {
            let prefix = sections.isEmpty ? "" : "--- 分段診斷 ---\n"
            sections.append(prefix + diagnostics.debugSummary)
        }
        return sections.isEmpty ? "（無）" : sections.joined(separator: "\n\n")
    }

    static func expandedContent(for summary: RecentJobSummary) -> String? {
        summary.cloudDiagnostics?.debugSummary
    }

    static func statusSummary(from lines: [String]) -> String? {
        // Scan from the newest entry and stop after two visible messages.
        // Bound presentation only; dump(_:) retains the original log verbatim.
        var human: [String] = []
        for line in lines.reversed() {
            guard !line.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                  !isDebugLine(line) else { continue }
            let prefix = String(line.prefix(240))
            human.append(prefix + (line.dropFirst(240).isEmpty ? "" : "…"))
            if human.count == 2 { break }
        }
        return human.isEmpty ? nil : human.reversed().joined(separator: "\n")
    }

    static func isDebugLine(_ line: String) -> Bool {
        let markers = [
            "HTTP ",
            "JSON ",
            "thinkingConfig",
            "實際請求",
            "response ",
            "responseId",
            "總 token",
            "thinking token",
            "promptTokenCount",
            "audioTokenCount",
            "promptFeedback",
            "rawBytes=",
            "modelVersion",
            "轉錄請求送出",
            "location global",
            "Gemini 回應無法形成逐字稿",
            "實際模型",
            "budget created",
            "budget root="
        ]
        return markers.contains { line.contains($0) }
    }

    static func redactedSourceFormat(for sourcePath: String) -> String {
        let ext = URL(fileURLWithPath: sourcePath).pathExtension
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return ext.isEmpty ? "（無副檔名）" : ".\(ext.lowercased())"
    }

    static func redactPaths(in text: String, job: TranscriptionJob) -> String {
        guard !text.isEmpty else { return text }
        var replacements: [(needle: String, replacement: String)] = []

        func addPath(_ rawPath: String?, replacement: String) {
            guard let rawPath else { return }
            let trimmed = rawPath.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty, trimmed != "/" else { return }
            replacements.append((trimmed, replacement))
            let url = URL(fileURLWithPath: trimmed).standardizedFileURL
            if url.path != "/", url.path != trimmed {
                replacements.append((url.path, replacement))
            }
            let resolved = url.resolvingSymlinksInPath().path
            if resolved != "/", resolved != url.path, resolved != trimmed {
                replacements.append((resolved, replacement))
            }
            if let userHome = extractUserHomePrefix(from: trimmed) {
                replacements.append((userHome, "<home>"))
            }
        }

        addPath(job.sourcePath, replacement: "<source>")
        addPath(job.outputPath, replacement: "<output>")
        addPath(job.rawOutputPath, replacement: "<raw-output>")
        addPath(job.failure?.partialTranscriptPath, replacement: "<partial-transcript>")
        addPath(job.failure?.recoveryDirectory, replacement: "<recovery-dir>")

        let outputDirectory = job.snapshot.outputDirectory
        if !outputDirectory.isEmpty,
           !isSharedSystemTempRoot(outputDirectory)
        {
            addPath(outputDirectory, replacement: "<output-dir>")
        }

        let sourceURL = URL(fileURLWithPath: job.sourcePath)
        let sourceDir = sourceURL.deletingLastPathComponent().path
        if !sourceDir.isEmpty,
           sourceDir != "/",
           !isSharedSystemTempRoot(sourceDir)
        {
            addPath(sourceDir, replacement: "<source-dir>")
        }

        addSystemRoots(to: &replacements)

        if let project = job.snapshot.vertexAIProjectID?.trimmingCharacters(in: .whitespacesAndNewlines),
           !project.isEmpty {
            replacements.append((project, "<vertex-project>"))
        }
        if let rawBucket = job.snapshot.vertexAIGCSBucket?.trimmingCharacters(in: .whitespacesAndNewlines),
           !rawBucket.isEmpty
        {
            var cleanBucket = rawBucket
            if cleanBucket.lowercased().hasPrefix("gs://") {
                cleanBucket = String(cleanBucket.dropFirst(5))
            }
            cleanBucket = cleanBucket.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
            if let slashIndex = cleanBucket.firstIndex(of: "/") {
                cleanBucket = String(cleanBucket[..<slashIndex])
            }
            if !cleanBucket.isEmpty {
                replacements.append(("gs://\(cleanBucket)", "gs://<gcs-bucket>"))
                replacements.append((cleanBucket, "<gcs-bucket>"))
            }
        }

        let sourceLastComponent = sourceURL.lastPathComponent
        let ext = sourceURL.pathExtension
        let stem = sourceURL.deletingPathExtension().lastPathComponent
        if !ext.isEmpty {
            replacements.append((sourceLastComponent, "<source-file>"))
        }
        if !stem.isEmpty {
            let derivedFinal = "\(stem)\(job.snapshot.outputFilenameSuffix).txt"
            replacements.append((derivedFinal, "<source-file>"))
            let derivedRaw = "\(stem)\(job.snapshot.rawFilenameSuffix).txt"
            replacements.append((derivedRaw, "<source-file>"))
            if let slice = job.sourceSlice {
                let partSuffix = "_第\(slice.partIndex)-\(slice.partCount)段"
                replacements.append(("\(stem)\(job.snapshot.outputFilenameSuffix)\(partSuffix).txt", "<source-file>"))
                replacements.append(("\(stem)\(job.snapshot.rawFilenameSuffix)\(partSuffix).txt", "<source-file>"))
                replacements.append(("\(stem)\(job.snapshot.outputFilenameSuffix)\(partSuffix)", "<source-file>"))
                replacements.append(("\(stem) · \(slice.displayName)", "<source-file>"))
            }
        }
        if let outputPath = job.outputPath {
            let outputName = URL(fileURLWithPath: outputPath).lastPathComponent
            if !URL(fileURLWithPath: outputPath).pathExtension.isEmpty, outputName.count >= 3 {
                replacements.append((outputName, "<output-file>"))
            }
        }
        if let rawOutputPath = job.rawOutputPath {
            let rawName = URL(fileURLWithPath: rawOutputPath).lastPathComponent
            if !URL(fileURLWithPath: rawOutputPath).pathExtension.isEmpty, rawName.count >= 3 {
                replacements.append((rawName, "<raw-output-file>"))
            }
        }
        if shouldRedactBareStem(stem) {
            replacements.append((stem, "<source-file>"))
        }

        return applyReplacements(replacements, to: text)
    }

    static func dump(
        _ item: RecoveryScanItem,
        systemTempRoot: String? = nil
    ) -> String {
        var replacements: [(needle: String, replacement: String)] = []

        func addPath(_ rawPath: String?, replacement: String) {
            guard let rawPath else { return }
            let trimmed = rawPath.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty, trimmed != "/" else { return }
            replacements.append((trimmed, replacement))
            let url = URL(fileURLWithPath: trimmed).standardizedFileURL
            if url.path != "/", url.path != trimmed {
                replacements.append((url.path, replacement))
            }
            let resolved = url.resolvingSymlinksInPath().path
            if resolved != "/", resolved != url.path, resolved != trimmed {
                replacements.append((resolved, replacement))
            }
            if let userHome = extractUserHomePrefix(from: trimmed) {
                replacements.append((userHome, "<home>"))
            }
        }

        if let sourcePath = item.sourcePath, !sourcePath.isEmpty {
            addPath(sourcePath, replacement: "<source>")
            let sourceURL = URL(fileURLWithPath: sourcePath)
            let sourceDir = sourceURL.deletingLastPathComponent().path
            if !sourceDir.isEmpty,
               sourceDir != "/",
               !isSharedSystemTempRoot(sourceDir)
            {
                addPath(sourceDir, replacement: "<source-dir>")
            }
            let fileName = sourceURL.lastPathComponent
            if !sourceURL.pathExtension.isEmpty {
                replacements.append((fileName, "<source-file>"))
            }
            let stem = sourceURL.deletingPathExtension().lastPathComponent
            if shouldRedactBareStem(stem) {
                replacements.append((stem, "<source-file>"))
            }
        }

        if let dirHome = extractUserHomePrefix(from: item.directoryPath) {
            replacements.append((dirHome, "<home>"))
        }

        if let systemTempRoot, !systemTempRoot.isEmpty, !isSharedSystemTempRoot(systemTempRoot) {
            addPath(systemTempRoot, replacement: "<tmp>")
        }
        addPath(RecoveryScanner.systemTempJobsRoot().path, replacement: "<tmp>")
        addSystemRoots(to: &replacements)

        var parts: [String] = []
        if let sourcePath = item.sourcePath, !sourcePath.isEmpty {
            parts.append("來源格式：\(redactedSourceFormat(for: sourcePath))")
        }
        for raw in [item.summary, item.detail, item.directoryPath] where !raw.isEmpty {
            parts.append(applyReplacements(replacements, to: raw))
        }
        return parts.joined(separator: "\n")
    }

    private static func addSystemRoots(
        to replacements: inout [(needle: String, replacement: String)]
    ) {
        let home = NSHomeDirectory().trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        if !home.isEmpty {
            replacements.append(("/\(home)", "<home>"))
        }
        let rawTemp = NSTemporaryDirectory()
        let tempTrimmed = rawTemp.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        if !tempTrimmed.isEmpty {
            let tempPath = "/\(tempTrimmed)"
            replacements.append((tempPath, "<tmp>"))
            if tempTrimmed.hasPrefix("var/") {
                replacements.append(("/private/\(tempTrimmed)", "<tmp>"))
            }
            let resolvedTemp = URL(fileURLWithPath: tempPath)
                .standardizedFileURL
                .resolvingSymlinksInPath()
                .path
            if resolvedTemp != "/", resolvedTemp != tempPath {
                replacements.append((resolvedTemp, "<tmp>"))
            }
        }
    }

    private static func extractUserHomePrefix(from path: String) -> String? {
        let components = URL(fileURLWithPath: path).standardizedFileURL.pathComponents
        if components.count >= 3, components[0] == "/", components[1] == "Users",
           !components[2].isEmpty, components[2] != "Shared"
        {
            return "/Users/\(components[2])"
        }
        return nil
    }

    private static func isSharedSystemTempRoot(_ path: String) -> Bool {
        let normalized = URL(fileURLWithPath: path).standardizedFileURL.path
        return normalized == "/" || normalized == "/tmp" || normalized == "/private/tmp"
            || normalized == "/var/tmp" || normalized == "/private/var/tmp"
    }

    private static let reservedBareStemWords: Set<String> = [
        "http", "json", "stop", "other", "error", "warning", "info", "debug",
        "fatal", "vertex", "studio", "gemini", "qwen", "audio", "segment",
        "chunk", "budget", "root", "model", "attempt", "elapsed", "remaining",
        "retry", "failed", "completed", "cancelled", "queued", "start",
        "output", "input", "source", "temp", "file", "path", "utf8",
        "開始", "完成", "失敗", "取消", "警告", "重試", "預估", "耗時",
        "狀態", "版本", "工作", "後端", "模型", "摘要", "片段", "分段",
        "音訊", "轉錄", "設定", "測試", "檢查", "錯誤", "未知", "正常",
        "等待", "暫停", "續跑", "重送", "切片", "詞庫", "提示", "環境",
        "網路", "服務", "時間", "長度", "費用", "格式", "來源", "輸出",
        "目錄", "檔案", "診斷", "日誌", "總計", "思考", "備援", "區域",
        "端點", "上傳", "下載", "驗證", "清理", "休眠", "執行日誌", "分段診斷"
    ]

    private static func shouldRedactBareStem(_ stem: String) -> Bool {
        let trimmed = stem.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }
        let hasNonASCII = trimmed.unicodeScalars.contains { !$0.isASCII }
        guard trimmed.count >= 4 || (hasNonASCII && trimmed.count >= 2) else {
            return false
        }
        let numericOrTimecodeChars = CharacterSet(charactersIn: "0123456789:-_. ")
        if trimmed.unicodeScalars.allSatisfy({ numericOrTimecodeChars.contains($0) }) {
            return false
        }
        if reservedBareStemWords.contains(trimmed.lowercased()) {
            return false
        }
        return true
    }

    private static let gcsURIWithObjectRegex = try? NSRegularExpression(
        pattern: #"gs://(?!<gcs-bucket>(?:$|/))[A-Za-z0-9._-]+/[^\s"'<>；，。、）)]+"#
    )
    private static let gcsURIBucketOnlyRegex = try? NSRegularExpression(
        pattern: #"gs://(?!<gcs-bucket>(?:$|/))[A-Za-z0-9._-]+/?"#
    )
    private static let gcsRedactedBucketObjectRegex = try? NSRegularExpression(
        pattern: #"gs://<gcs-bucket>/(?!<redacted>(?:$|[\s"'<>；，。、）)]))[^\s"'<>；，。、）)]+"#
    )
    private static let userHomePrefixRegex = try? NSRegularExpression(
        pattern: #"(?:/private)?/Users/(?!Shared(?:/|$))[A-Za-z0-9._-]+"#
    )

    private static func redactGCSURIs(in text: String) -> String {
        var result = text
        if let regex = gcsURIWithObjectRegex {
            let range = NSRange(result.startIndex..<result.endIndex, in: result)
            result = regex.stringByReplacingMatches(in: result, range: range, withTemplate: "gs://<gcs-bucket>/<redacted>")
        }
        if let regex = gcsURIBucketOnlyRegex {
            let range = NSRange(result.startIndex..<result.endIndex, in: result)
            result = regex.stringByReplacingMatches(in: result, range: range, withTemplate: "gs://<gcs-bucket>")
        }
        if let regex = gcsRedactedBucketObjectRegex {
            let range = NSRange(result.startIndex..<result.endIndex, in: result)
            result = regex.stringByReplacingMatches(in: result, range: range, withTemplate: "gs://<gcs-bucket>/<redacted>")
        }
        return result
    }

    private static func redactUserHomes(in text: String) -> String {
        guard let regex = userHomePrefixRegex else { return text }
        let range = NSRange(text.startIndex..<text.endIndex, in: text)
        return regex.stringByReplacingMatches(in: text, range: range, withTemplate: "<home>")
    }

    private static func applyReplacements(
        _ replacements: [(needle: String, replacement: String)],
        to text: String
    ) -> String {
        var seen = Set<String>()
        let ordered = replacements
            .filter { !$0.needle.isEmpty && $0.needle != "/" && seen.insert($0.needle).inserted }
            .sorted { lhs, rhs in
                if lhs.needle.count == rhs.needle.count {
                    return lhs.needle < rhs.needle
                }
                return lhs.needle.count > rhs.needle.count
            }
        var redacted = redactGCSURIs(in: text)
        for pair in ordered {
            redacted = redacted.replacingOccurrences(of: pair.needle, with: pair.replacement)
        }
        redacted = redactGCSURIs(in: redacted)
        redacted = redactUserHomes(in: redacted)
        return redacted
    }

    static func dump(_ job: TranscriptionJob) -> String {
        var lines: [String] = [
            "record-to-text 除錯資訊",
            "版本：\(bundleVersionLabel)",
            "工作：\(job.id.uuidString)",
            "來源格式：\(redactedSourceFormat(for: job.sourcePath))",
            "後端：\(job.snapshot.backendType.displayName)",
            "模型：\(job.cloudModelSummary ?? job.snapshot.requestedModelID)",
            "狀態：\(job.stage == .completed ? job.resolvedOutputCompleteness.completionLabel : job.stage.displayName)"
        ]
        if job.snapshot.backendType == .openAI {
            if job.snapshot.openAI.mode == .deep { lines.append(job.snapshot.openAI.profile.label) }
            // Restrict clipboard content to application-generated fields and counters.
            for (index, segment) in (job.cloudDiagnostics?.segments ?? []).enumerated() {
                let statuses = (segment.attempts ?? []).compactMap(\.httpStatus).map(String.init).joined(separator: ", ")
                var line = "分段 \(index + 1)　App 發送 \(segment.generationRequestCount ?? 0)"
                if !statuses.isEmpty { line += "　HTTP \(statuses)" }
                if let failure = segment.failure {
                    line += "　\(failure.stage.rawValue)　\(failure.category.rawValue)"
                    if let code = failure.errorChain.first(where: { $0.domain == NSURLErrorDomain }) {
                        line += "　NSURLErrorDomain:\(code.code)"
                    }
                }
                if let last = segment.attempts?.last, last.responseMode == .openAISSE {
                    let metrics = streamMetrics(last)
                    if !metrics.isEmpty { line += "　" + metrics }
                }
                lines.append(line)
            }
            if job.networkRecovery?.resultUnknown == true { lines.append("請求結果未知") }
            return lines.joined(separator: "\n")
        }
        if let failure = job.failure {
            lines.append("失敗：\(redactPaths(in: failure.userMessage, job: job))")
            if !failure.technicalDetails.isEmpty {
                lines.append("技術細節：\(redactPaths(in: failure.technicalDetails, job: job))")
            }
        }
        let metadata = job.resolvedCloudSegmentMetadata
        if !metadata.isEmpty {
            let usage = CloudTranscriptionMetadataAggregator.totalUsage(metadata)
            let retries = CloudTranscriptionMetadataAggregator.totalRetryCount(metadata)
            if let total = usage?.totalTokenCount {
                lines.append("總 token：\(total)")
            }
            if let thoughts = usage?.thoughtsTokenCount {
                lines.append("thinking token：\(thoughts)")
            }
            if let cost = CloudTranscriptionMetadataAggregator.totalEstimatedCostUSD(metadata) {
                lines.append("預估費用：\(CloudUsageMetadata.formatCostUSD(cost))")
            }
            if retries > 0 {
                lines.append("重試：\(retries)")
            }
        }
        if let diagnostics = job.cloudDiagnostics {
            lines.append("--- 分段診斷 ---")
            lines.append(redactPaths(in: diagnostics.debugSummary, job: job))
        }
        lines.append("--- 執行日誌 ---")
        if job.logLines.isEmpty {
            lines.append("（無）")
        } else {
            lines.append(contentsOf: job.logLines.map { redactPaths(in: $0, job: job) })
        }
        return lines.joined(separator: "\n")
    }

    static func developerBadges(for job: TranscriptionJob) -> [String] {
        let metadata = job.resolvedCloudSegmentMetadata
        guard !metadata.isEmpty else { return [] }
        var badges: [String] = []
        let retries = CloudTranscriptionMetadataAggregator.totalRetryCount(metadata)
        if retries > 0 {
            badges.append("重試 \(retries)")
        }
        if let cost = CloudTranscriptionMetadataAggregator.totalEstimatedCostUSD(metadata)
            ?? CloudTranscriptionMetadataAggregator.totalUsage(metadata)?.estimatedCostUSD(
                modelID: job.snapshot.requestedModelID
            )
        {
            badges.append("預估 \(CloudUsageMetadata.formatCostUSD(cost))")
        }
        return badges
    }

    static func developerBadges(for summary: RecentJobSummary) -> [String] {
        var badges: [String] = []
        if let retries = summary.cloudRetryCount, retries > 0 {
            badges.append("重試 \(retries)")
        }
        if let cost = summary.cloudEstimatedCostUSD
            ?? summary.cloudUsage?.estimatedCostUSD(
                modelID: summary.effectiveModelIDs?.first ?? summary.modelID
            )
        {
            badges.append("預估 \(CloudUsageMetadata.formatCostUSD(cost))")
        }
        return badges
    }

    private static var bundleVersionLabel: String {
        let info = Bundle.main.infoDictionary
        let version = info?["CFBundleShortVersionString"] as? String ?? "0.0"
        let build = info?["CFBundleVersion"] as? String ?? "?"
        return "\(version) (\(build))"
    }
}
