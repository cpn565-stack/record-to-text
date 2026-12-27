import Foundation

private enum AudioProcessTimeouts {
    static let minimumTemporaryReserve: Int64 = 64 * 1_024 * 1_024
    static let minimumOutputReserve: Int64 = 32 * 1_024 * 1_024
    static let probe: TimeInterval = 30
    static let probeInactivity: TimeInterval = 15
    static let lengthScan: TimeInterval = 5 * 60
    static let ffmpegInactivity: TimeInterval = 5 * 60
    static let openCC: TimeInterval = 10 * 60

    static func ffmpeg(for duration: Double) -> TimeInterval {
        // A generous upper bound for slow disks or very long recordings,
        // while still preventing a wedged ffmpeg from living forever.
        max(2 * 60, duration * 10 + 2 * 60)
    }
}

public enum AudioServiceError: LocalizedError {
    case unsupportedExtension(String)
    case noAudioStream
    case invalidProbeResponse
    case unverifiableDuration
    case insufficientDiskSpace(required: Int64, available: Int64)
    case insufficientDiskSpaceAt(path: String, required: Int64, available: Int64)
    case outputMissing(String)
    case outputEmpty(String)
    case outputInvalidUTF8(String)

    public var errorDescription: String? {
        switch self {
        case let .unsupportedExtension(fileExtension):
            return "不支援 .\(fileExtension) 音檔。請使用 M4A、MP3、WAV、AAC 或 FLAC。"
        case .noAudioStream:
            return "檔案中找不到可讀取的音訊軌。"
        case .invalidProbeResponse:
            return "ffprobe 回傳的音檔資訊無法解讀。"
        case .unverifiableDuration:
            return "無法確認音檔的實際長度。為避免漏掉後段，已停止處理，請先轉成 M4A 或 WAV 再試。"
        case let .insufficientDiskSpace(required, available):
            return "磁碟空間不足。需要約 \(required) bytes，目前可用 \(available) bytes。"
        case let .insufficientDiskSpaceAt(path, required, available):
            return "磁碟空間不足：\(path)。至少需要約 \(required) bytes，目前可用 \(available) bytes。"
        case let .outputMissing(path):
            return "外部程序結束後找不到預期輸出：\(path)"
        case let .outputEmpty(path):
            return "外部程序產生了空白或截斷的輸出：\(path)"
        case let .outputInvalidUTF8(path):
            return "外部程序產生的文字不是有效的 UTF-8：\(path)"
        }
    }
}

public final class AudioProbeService {
    public static let supportedExtensions: Set<String> = [
        "m4a", "mp3", "wav", "aac", "flac"
    ]

    /// Bare streams carry no reliable total. ffprobe then extrapolates from the
    /// bitrate, and everything past that estimate would never be sent.
    private static let estimatedLengthFormats: Set<String> = ["aac", "mp3"]
    /// Encoder delay and padding stay below this, so a correct header still wins
    /// and existing checkpoints keep the length they were created with.
    private static let headerTolerance = 0.25

    private let executableURL: URL
    private let runner: ProcessRunner
    private let capacityProvider: ((URL) throws -> Int64?)?

    public init(executableURL: URL, runner: ProcessRunner = ProcessRunner()) {
        self.executableURL = executableURL
        self.runner = runner
        self.capacityProvider = nil
    }

    internal init(
        executableURL: URL,
        runner: ProcessRunner = ProcessRunner(),
        capacityProvider: ((URL) throws -> Int64?)?
    ) {
        self.executableURL = executableURL
        self.runner = runner
        self.capacityProvider = capacityProvider
    }

    public func probe(_ sourceURL: URL, originalExtension: String? = nil, generatedSegment: Bool = false) async throws -> AudioMetadata {
        let fileExtension = (originalExtension ?? sourceURL.pathExtension).lowercased()
        guard Self.supportedExtensions.contains(fileExtension) else {
            throw AudioServiceError.unsupportedExtension(fileExtension)
        }

        let result = try await runner.run(
            executableURL: executableURL,
            arguments: [
                "-v", "error",
                "-select_streams", "a:0",
                "-show_entries", "stream=codec_name,sample_rate,channels:format=duration,format_name",
                "-of", "json",
                sourceURL.path
            ],
            timeout: AudioProcessTimeouts.probe,
            inactivityTimeout: AudioProcessTimeouts.probeInactivity
        )

        struct Probe: Decodable {
            struct Stream: Decodable {
                let codec_name: String?
                let sample_rate: String?
                let channels: Int?
            }

            struct Format: Decodable {
                let duration: String?
                let format_name: String?
            }

            let streams: [Stream]
            let format: Format?
        }

        let decoded: Probe
        do {
            decoded = try JSONDecoder().decode(Probe.self, from: result.standardOutput)
        } catch {
            throw AudioServiceError.invalidProbeResponse
        }

        guard let stream = decoded.streams.first else {
            throw AudioServiceError.noAudioStream
        }
        let header = decoded.format?.duration.flatMap(Double.init).flatMap { $0.isFinite && $0 > 0 ? $0 : nil }
        let bareStream = Self.estimatedLengthFormats.contains(decoded.format?.format_name ?? fileExtension)
        let measured: Double
        if header == nil || (bareStream && !generatedSegment) {
            let actual = try await packetEnd(of: sourceURL)
            if let header, abs(actual - header) <= Self.headerTolerance {
                measured = header
            } else {
                measured = actual
            }
        } else if let header {
            measured = header
        } else {
            throw AudioServiceError.invalidProbeResponse
        }

        return AudioMetadata(
            duration: measured,
            codecName: stream.codec_name ?? "unknown",
            sampleRate: Int(stream.sample_rate ?? "") ?? 0,
            channels: stream.channels ?? 0
        )
    }

    /// Reads packet times without decoding, which takes under a second for hours of audio.
    private func packetEnd(of sourceURL: URL) async throws -> Double {
        let result = try await runner.run(
            executableURL: executableURL,
            arguments: [
                "-v", "error",
                "-select_streams", "a:0",
                "-show_entries", "packet=pts_time,duration_time",
                "-of", "csv=p=0",
                sourceURL.path
            ],
            // A damaged trailer may give ffprobe a nonzero status. Require
            // actual packet evidence below even when the header looks valid.
            requireSuccess: false,
            timeout: AudioProcessTimeouts.lengthScan,
            inactivityTimeout: AudioProcessTimeouts.probeInactivity
        )
        // Long recordings exceed the capture limit, which keeps the latest output.
        let ends = String(decoding: result.standardOutput.suffix(4_096), as: UTF8.self)
            .split(whereSeparator: \.isNewline).suffix(20)
            .compactMap { line -> Double? in
                let fields = line.split(separator: ",", omittingEmptySubsequences: false)
                guard fields.count >= 2, let pts = Double(fields[0]), pts.isFinite,
                      let duration = Double(fields[1]), duration.isFinite, duration > 0 else { return nil }
                return pts + duration
            }
        guard let end = ends.max(), end.isFinite, end > 0 else {
            throw AudioServiceError.unverifiableDuration
        }
        return end
    }

    public func validateDiskSpace(
        for metadata: AudioMetadata,
        temporaryDirectory: URL,
        outputDirectory: URL,
        pcmWorkingCopies: Int = 1,
        extraTemporaryBytes: Int64 = 0
    ) throws {
        let copyCount = Int64(max(pcmWorkingCopies, 1))
        let multiplication = metadata.estimatedPCMBytes.multipliedReportingOverflow(
            by: copyCount
        )
        let pcmBytes = multiplication.overflow
            ? Int64.max
            : multiplication.partialValue
        let withExtra = pcmBytes.addingReportingOverflow(max(extraTemporaryBytes, 0))
        let pcmPlusExtra = withExtra.overflow ? Int64.max : withExtra.partialValue
        let temporaryRequired = pcmPlusExtra.addingReportingOverflow(
            AudioProcessTimeouts.minimumTemporaryReserve
        )
        let requiredTemporary = temporaryRequired.overflow
            ? Int64.max
            : temporaryRequired.partialValue

        if let available = try availableCapacity(at: temporaryDirectory),
           available < requiredTemporary
        {
            throw AudioServiceError.insufficientDiskSpace(
                required: requiredTemporary,
                available: available
            )
        }

        guard let outputAvailable = try availableCapacity(at: outputDirectory) else {
            // Some File Provider and sandboxed volumes do not report capacity.
            // The write itself remains the authoritative failure boundary.
            return
        }
        guard outputAvailable >= AudioProcessTimeouts.minimumOutputReserve else {
            throw AudioServiceError.insufficientDiskSpaceAt(
                path: outputDirectory.path,
                required: AudioProcessTimeouts.minimumOutputReserve,
                available: outputAvailable
            )
        }
    }

    func validateSnapshotSpace(_ source: URL, in directory: URL) throws {
        let size = try source.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0
        let required = Int64(size) + AudioProcessTimeouts.minimumTemporaryReserve
        if let available = try availableCapacity(at: directory), available < required {
            throw AudioServiceError.insufficientDiskSpace(required: required, available: available)
        }
    }

    public func validateCloudDiskSpace(
        for metadata: AudioMetadata,
        temporaryDirectory: URL,
        outputDirectory: URL
    ) throws {
        let roundedSeconds: Int64
        if !metadata.duration.isFinite || metadata.duration <= 0 {
            roundedSeconds = 0
        } else {
            let ceiled = ceil(metadata.duration)
            roundedSeconds = ceiled >= Double(Int64.max) ? Int64.max : Int64(ceiled)
        }
        // Cloud compressed audio is 16kHz mono 24kbps MP3 (~3,000 bytes/sec).
        // Peak working estimate = ceil(duration) * 6,000 (segment MP3 + slice buffer)
        // + 32 MiB (inline base64 JSON request file + merged transcript buffer) + minimumTemporaryReserve.
        let mp3Working = roundedSeconds.multipliedReportingOverflow(by: 6_000)
        let mp3Bytes = mp3Working.overflow ? Int64.max : mp3Working.partialValue
        let jsonAndMergeBuffer: Int64 = 33_554_432
        let withBuffer = mp3Bytes.addingReportingOverflow(jsonAndMergeBuffer)
        let subtotal = withBuffer.overflow ? Int64.max : withBuffer.partialValue
        let temporaryRequired = subtotal.addingReportingOverflow(
            AudioProcessTimeouts.minimumTemporaryReserve
        )
        let requiredTemporary = temporaryRequired.overflow
            ? Int64.max
            : temporaryRequired.partialValue

        if let available = try availableCapacity(at: temporaryDirectory),
           available < requiredTemporary
        {
            throw AudioServiceError.insufficientDiskSpace(
                required: requiredTemporary,
                available: available
            )
        }

        guard let outputAvailable = try availableCapacity(at: outputDirectory) else {
            return
        }
        guard outputAvailable >= AudioProcessTimeouts.minimumOutputReserve else {
            throw AudioServiceError.insufficientDiskSpaceAt(
                path: outputDirectory.path,
                required: AudioProcessTimeouts.minimumOutputReserve,
                available: outputAvailable
            )
        }
    }

    private func availableCapacity(at directory: URL) throws -> Int64? {
        if let capacityProvider {
            return try capacityProvider(directory)
        }
        let values = try directory.resourceValues(
            forKeys: [
                .volumeAvailableCapacityForImportantUsageKey,
                .volumeAvailableCapacityKey
            ]
        )
        // On some macOS volumes (including temporary/sandbox locations), the
        // important-usage value is reported as zero even when the standard
        // capacity is available. Treat non-positive values as unavailable so
        // a transient resource-value quirk does not reject every recording.
        let important = values.volumeAvailableCapacityForImportantUsage
            .flatMap { $0 > 0 ? $0 : nil }
        let standard = values.volumeAvailableCapacity
            .flatMap { $0 > 0 ? Int64($0) : nil }
        return [important, standard].compactMap { $0 }.min()
    }
}

public final class FFmpegService {
    private let executableURL: URL
    private let runner: ProcessRunner

    public init(executableURL: URL, runner: ProcessRunner) {
        self.executableURL = executableURL
        self.runner = runner
    }

    /// Identity of the decoder that will actually run, captured from the same
    /// executable and runner this service uses.
    ///
    /// The local v2 checkpoint freezes which ffmpeg produced the samples, so a
    /// later decode that shifts every boundary is a hard stop rather than a
    /// silent resume.
    public func decoderIdentity() async throws -> LocalDecoderIdentity {
        try await LocalDecoderIdentity.capture(ffmpegURL: executableURL, runner: runner)
    }

    public func normalize(
        sourceURL: URL,
        destinationURL: URL,
        duration: Double,
        progress: @escaping (Double, Double) -> Void
    ) async throws {
        try FileManager.default.createDirectory(
            at: destinationURL.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )

        _ = try await runner.run(
            executableURL: executableURL,
            arguments: [
                "-nostdin",
                "-hide_banner",
                "-loglevel", "error",
                "-y",
                "-i", sourceURL.path,
                "-vn",
                "-ar", "16000",
                "-ac", "1",
                "-c:a", "pcm_s16le",
                "-progress", "pipe:1",
                "-nostats",
                destinationURL.path
            ],
            timeout: AudioProcessTimeouts.ffmpeg(for: duration),
            inactivityTimeout: AudioProcessTimeouts.ffmpegInactivity,
            stdoutLineHandler: { line in
                let parts = line.split(separator: "=", maxSplits: 1).map(String.init)
                guard parts.count == 2 else {
                    return
                }

                if parts[0] == "out_time_us", let microseconds = Double(parts[1]) {
                    progress(min(microseconds / 1_000_000, duration), duration)
                } else if parts[0] == "out_time_ms", let microseconds = Double(parts[1]) {
                    // ffmpeg historically labels microseconds as out_time_ms.
                    progress(min(microseconds / 1_000_000, duration), duration)
                }
            }
        )

        guard FileManager.default.fileExists(atPath: destinationURL.path) else {
            throw AudioServiceError.outputMissing(destinationURL.path)
        }
        let attributes = try FileManager.default.attributesOfItem(
            atPath: destinationURL.path
        )
        let byteCount = (attributes[.size] as? NSNumber)?.int64Value ?? 0
        guard byteCount > 44 else {
            throw AudioServiceError.outputEmpty(destinationURL.path)
        }
    }

    public func extractSegment(
        sourceURL: URL,
        destinationURL: URL,
        startSeconds: Double,
        durationSeconds: Double
    ) async throws {
        try FileManager.default.createDirectory(
            at: destinationURL.deletingLastPathComponent(),
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )

        _ = try await runner.run(
            executableURL: executableURL,
            arguments: [
                "-nostdin",
                "-hide_banner",
                "-loglevel", "error",
                "-y",
                "-ss", Self.ffmpegTime(startSeconds),
                "-i", sourceURL.path,
                "-t", Self.ffmpegTime(durationSeconds),
                "-vn",
                "-ar", "16000",
                "-ac", "1",
                "-c:a", "pcm_s16le",
                destinationURL.path
            ],
            timeout: AudioProcessTimeouts.ffmpeg(for: durationSeconds),
            inactivityTimeout: AudioProcessTimeouts.ffmpegInactivity
        )

        guard FileManager.default.fileExists(atPath: destinationURL.path) else {
            throw AudioServiceError.outputMissing(destinationURL.path)
        }
        let attributes = try FileManager.default.attributesOfItem(
            atPath: destinationURL.path
        )
        let byteCount = (attributes[.size] as? NSNumber)?.int64Value ?? 0
        guard byteCount > 44 else {
            throw AudioServiceError.outputEmpty(destinationURL.path)
        }
    }

    /// 將音訊轉為輕量 16kHz 單聲道 MP3 格式（約 24kbps），以供雲端 API 快速上傳
    public func compressForCloud(
        sourceURL: URL,
        destinationURL: URL,
        duration: Double,
        progress: @escaping (Double, Double) -> Void
    ) async throws {
        try FileManager.default.createDirectory(
            at: destinationURL.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )

        _ = try await runner.run(
            executableURL: executableURL,
            arguments: [
                "-nostdin",
                "-hide_banner",
                "-loglevel", "error",
                "-y",
                "-i", sourceURL.path,
                "-vn",
                "-ar", "16000",
                "-ac", "1",
                "-b:a", "24k",
                "-c:a", "libmp3lame",
                "-progress", "pipe:1",
                "-nostats",
                destinationURL.path
            ],
            timeout: AudioProcessTimeouts.ffmpeg(for: duration),
            inactivityTimeout: AudioProcessTimeouts.ffmpegInactivity,
            stdoutLineHandler: { line in
                let parts = line.split(separator: "=", maxSplits: 1).map(String.init)
                guard parts.count == 2 else {
                    return
                }

                if parts[0] == "out_time_us", let microseconds = Double(parts[1]) {
                    progress(min(microseconds / 1_000_000, duration), duration)
                } else if parts[0] == "out_time_ms", let microseconds = Double(parts[1]) {
                    progress(min(microseconds / 1_000_000, duration), duration)
                }
            }
        )

        guard FileManager.default.fileExists(atPath: destinationURL.path) else {
            throw AudioServiceError.outputMissing(destinationURL.path)
        }
        let attributes = try FileManager.default.attributesOfItem(
            atPath: destinationURL.path
        )
        let byteCount = (attributes[.size] as? NSNumber)?.int64Value ?? 0
        guard byteCount > 100 else {
            throw AudioServiceError.outputEmpty(destinationURL.path)
        }
    }

    /// 截取特定時間區段並壓縮為輕量 16kHz 單聲道 MP3 格式（約 24kbps）以供雲端傳輸
    public func extractSegmentForCloud(
        sourceURL: URL,
        destinationURL: URL,
        startSeconds: Double,
        durationSeconds: Double
    ) async throws {
        try FileManager.default.createDirectory(
            at: destinationURL.deletingLastPathComponent(),
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )

        _ = try await runner.run(
            executableURL: executableURL,
            arguments: [
                "-nostdin",
                "-hide_banner",
                "-loglevel", "error",
                "-y",
                "-ss", Self.ffmpegTime(startSeconds),
                "-i", sourceURL.path,
                "-t", Self.ffmpegTime(durationSeconds),
                "-vn",
                "-ar", "16000",
                "-ac", "1",
                "-b:a", "24k",
                "-c:a", "libmp3lame",
                destinationURL.path
            ],
            timeout: AudioProcessTimeouts.ffmpeg(for: durationSeconds),
            inactivityTimeout: AudioProcessTimeouts.ffmpegInactivity
        )

        guard FileManager.default.fileExists(atPath: destinationURL.path) else {
            throw AudioServiceError.outputMissing(destinationURL.path)
        }
        let attributes = try FileManager.default.attributesOfItem(
            atPath: destinationURL.path
        )
        let byteCount = (attributes[.size] as? NSNumber)?.int64Value ?? 0
        guard byteCount > 100 else {
            throw AudioServiceError.outputEmpty(destinationURL.path)
        }
    }

    private static func ffmpegTime(_ seconds: Double) -> String {
        String(format: "%.6f", locale: Locale(identifier: "en_US_POSIX"), seconds)
    }
}

public final class OpenCCService {
    private let executableURL: URL
    private let runner: ProcessRunner

    public init(executableURL: URL, runner: ProcessRunner) {
        self.executableURL = executableURL
        self.runner = runner
    }

    public func convert(
        sourceURL: URL,
        destinationURL: URL,
        mode: OpenCCConversionMode = .simplifiedToTaiwan
    ) async throws {
        switch mode {
        case .simplifiedToTaiwan:
            try await runOpenCC(
                sourceURL: sourceURL,
                destinationURL: destinationURL,
                config: "s2tw.json"
            )
            let converted = try readValidatedOutput(at: destinationURL)
            let repaired = OpenCCOrthographyGuard.repairGreedyMisconversions(converted)
            if repaired != converted {
                try AtomicFileWriter.writeText(repaired, to: destinationURL)
            }

        case .traditionalAwareTaiwan:
            guard let sourceText = try? TextFileValidator.readNonEmptyUTF8(at: sourceURL) else {
                try await runOpenCC(
                    sourceURL: sourceURL,
                    destinationURL: destinationURL,
                    config: "t2tw.json"
                )
                _ = try readValidatedOutput(at: destinationURL)
                return
            }

            if !OpenCCOrthographyGuard.containsSimplifiedIndicators(sourceText) {
                try await runOpenCC(
                    sourceURL: sourceURL,
                    destinationURL: destinationURL,
                    config: "t2tw.json"
                )
                let converted = try readValidatedOutput(at: destinationURL)
                let repaired = OpenCCOrthographyGuard.repairGreedyMisconversions(converted)
                if repaired != converted {
                    try AtomicFileWriter.writeText(repaired, to: destinationURL)
                }
                return
            }

            try await convertMixedTraditionalAndSimplified(
                sourceText: sourceText,
                fallbackSourceURL: sourceURL,
                destinationURL: destinationURL
            )
        }
    }

    private func convertMixedTraditionalAndSimplified(
        sourceText: String,
        fallbackSourceURL: URL,
        destinationURL: URL
    ) async throws {
        let pieces = OpenCCOrthographyGuard.splitPreservingDelimiters(sourceText)
        var tradIndices: [Int] = []
        var simpIndices: [Int] = []
        for (idx, piece) in pieces.enumerated() where !piece.clause.isEmpty {
            if OpenCCOrthographyGuard.containsSimplifiedIndicators(piece.clause) {
                simpIndices.append(idx)
            } else {
                tradIndices.append(idx)
            }
        }

        var sentinel = "\n<<<RTT_OPENCC_SEG>>>\n"
        while sourceText.contains(sentinel) {
            sentinel = "\n<<<RTT_\(UUID().uuidString)>>>\n"
        }

        let parentDir = destinationURL.deletingLastPathComponent()
        let scratchDir = parentDir.appendingPathComponent(
            ".opencc-\(UUID().uuidString)",
            isDirectory: true
        )
        try FileManager.default.createDirectory(
            at: scratchDir,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )
        defer {
            try? FileManager.default.removeItem(at: scratchDir)
        }

        var updatedClauses = pieces.map(\.clause)

        if !tradIndices.isEmpty {
            let joinedTrad = tradIndices.map { pieces[$0].clause }.joined(separator: sentinel)
            let tradIn = scratchDir.appendingPathComponent("trad-in.txt")
            let tradOut = scratchDir.appendingPathComponent("trad-out.txt")
            try AtomicFileWriter.writeText(joinedTrad, to: tradIn)
            try await runOpenCC(sourceURL: tradIn, destinationURL: tradOut, config: "t2tw.json")
            let convertedTrad = try readValidatedOutput(at: tradOut)
            let parts = convertedTrad.components(separatedBy: sentinel)
            guard parts.count == tradIndices.count else {
                try await fallbackWholeFileT2TW(sourceURL: fallbackSourceURL, destinationURL: destinationURL)
                return
            }
            for (offset, pieceIndex) in tradIndices.enumerated() {
                updatedClauses[pieceIndex] = parts[offset]
            }
        }

        if !simpIndices.isEmpty {
            let joinedSimp = simpIndices.map { pieces[$0].clause }.joined(separator: sentinel)
            let simpIn = scratchDir.appendingPathComponent("simp-in.txt")
            let simpMid = scratchDir.appendingPathComponent("simp-t2s.txt")
            let simpOut = scratchDir.appendingPathComponent("simp-s2tw.txt")
            try AtomicFileWriter.writeText(joinedSimp, to: simpIn)
            try await runOpenCC(sourceURL: simpIn, destinationURL: simpMid, config: "t2s.json")
            try await runOpenCC(sourceURL: simpMid, destinationURL: simpOut, config: "s2tw.json")
            let convertedSimp = try readValidatedOutput(at: simpOut)
            let parts = convertedSimp.components(separatedBy: sentinel)
            guard parts.count == simpIndices.count else {
                try await fallbackWholeFileT2TW(sourceURL: fallbackSourceURL, destinationURL: destinationURL)
                return
            }
            for (offset, pieceIndex) in simpIndices.enumerated() {
                updatedClauses[pieceIndex] = parts[offset]
            }
        }

        var reassembled = ""
        reassembled.reserveCapacity(sourceText.utf8.count)
        for (idx, piece) in pieces.enumerated() {
            reassembled.append(updatedClauses[idx])
            reassembled.append(piece.delimiter)
        }

        let repaired = OpenCCOrthographyGuard.repairGreedyMisconversions(reassembled)
        try AtomicFileWriter.writeText(repaired, to: destinationURL)
        _ = try readValidatedOutput(at: destinationURL)
    }

    private func fallbackWholeFileT2TW(sourceURL: URL, destinationURL: URL) async throws {
        try await runOpenCC(sourceURL: sourceURL, destinationURL: destinationURL, config: "t2tw.json")
        let converted = try readValidatedOutput(at: destinationURL)
        let repaired = OpenCCOrthographyGuard.repairGreedyMisconversions(converted)
        if repaired != converted {
            try AtomicFileWriter.writeText(repaired, to: destinationURL)
        }
    }

    private func runOpenCC(
        sourceURL: URL,
        destinationURL: URL,
        config: String
    ) async throws {
        _ = try await runner.run(
            executableURL: executableURL,
            arguments: [
                "-i", sourceURL.path,
                "-o", destinationURL.path,
                "-c", config
            ],
            timeout: AudioProcessTimeouts.openCC
        )
    }

    private func readValidatedOutput(at url: URL) throws -> String {
        do {
            return try TextFileValidator.readNonEmptyUTF8(at: url)
        } catch TextFileValidationError.missing {
            throw AudioServiceError.outputMissing(url.path)
        } catch TextFileValidationError.empty {
            throw AudioServiceError.outputEmpty(url.path)
        } catch TextFileValidationError.invalidUTF8 {
            throw AudioServiceError.outputInvalidUTF8(url.path)
        }
    }
}
