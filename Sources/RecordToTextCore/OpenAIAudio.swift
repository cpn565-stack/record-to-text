import Foundation
import Darwin

public enum OpenAIAudio {
    // Only the owner of the advisory lock can clear a crashed review.
    static func root(_ paths: ApplicationPaths) -> URL { paths.root.appendingPathComponent(".review-temp") }

    public static func sweep(_ paths: ApplicationPaths) {
        let folder = root(paths), fm = FileManager.default
        guard (try? folder.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink) == false,
              let list = try? fm.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil) else { return }
        for dir in list where UUID(uuidString: dir.lastPathComponent) != nil {
            guard (try? dir.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink) == false else { continue }
            let fd = open(dir.appendingPathComponent("lease").path, O_RDWR | O_NOFOLLOW | O_CLOEXEC)
            guard fd >= 0 else { continue }
            defer { close(fd) }
            guard flock(fd, LOCK_EX | LOCK_NB) == 0 else { continue }
            for name in ["clip.mp3", "source", "lease"] { unlink(dir.appendingPathComponent(name).path) }
            rmdir(dir.path)
        }
    }

    static func validated(_ url: URL, ms: Int, ffmpeg: URL, ffprobe: URL, mode: OpenAIMode,
                          review: Bool = false, profile: AstraProfile = .init()) async throws -> Data {
        if mode == .deep && !review && !profile.supported { throw OpenAIError.parameters }
        let limit = mode == .deep ? profile.segmentSeconds : Int(mode.limit)
        let fm = FileManager.default
        try fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
        guard let bytes = try url.resourceValues(forKeys: [.fileSizeKey]).fileSize,
              bytes <= (mode == .standard ? 24_000_000 : 37_000_000),
              ms <= (review ? OpenAIMode.reviewLimitMS : limit * 1000) else { throw OpenAIError.size }
        let info = try await AudioProbeService(executableURL: ffprobe).probe(url)
        guard bytes > 100, ms > 0, info.codecName == "mp3", info.sampleRate == 16000, info.channels == 1,
              abs(info.duration - Double(ms) / 1000) <= 0.15 else { throw OpenAIError.invalid }
        _ = try await ProcessRunner().run(executableURL: ffmpeg,
            arguments: ["-nostdin","-v","error","-xerror","-i",url.path,"-f","null","-"], timeout: 120)
        try Task.checkCancellation()
        return try Data(contentsOf: url)
    }

    public static func prepareReview(source: URL, identity: RecordingID, clip: AudioRange,
                                     runtime: ResolvedRuntime, paths: ApplicationPaths) async throws -> Data {
        try await prepareReview(source: source, identity: identity, clip: clip,
                               ffmpeg: runtime.ffmpeg, ffprobe: runtime.ffprobe, paths: paths)
    }

    public static func prepareReview(source: URL, identity: RecordingID, clip: AudioRange,
                                     ffmpeg: URL, ffprobe: URL, paths: ApplicationPaths) async throws -> Data {
        guard (1000...OpenAIMode.reviewLimitMS).contains(clip.duration) else { throw OpenAIError.size }
        return try await prepareClip(source: source, identity: identity, clip: clip,
                                     ffmpeg: ffmpeg, ffprobe: ffprobe, paths: paths, review: true)
    }

    static func prepareClip(source: URL, identity: RecordingID, clip: AudioRange,
                            ffmpeg: URL, ffprobe: URL, paths: ApplicationPaths, review: Bool) async throws -> Data {
        try Task.checkCancellation()
        let fm = FileManager.default, folder = root(paths)
        try fm.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        guard try folder.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink == false else { throw ReaderError.invalid }
        let dir = folder.appendingPathComponent(UUID().uuidString)
        try fm.createDirectory(at: dir, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        let fd = open(dir.appendingPathComponent("lease").path, O_RDWR | O_CREAT | O_EXCL | O_CLOEXEC, 0o600)
        defer { try? fm.removeItem(at: dir); if fd >= 0 { close(fd) } }
        guard fd >= 0, flock(fd, LOCK_EX | LOCK_NB) == 0 else { throw ReaderError.invalid }
        let local = dir.appendingPathComponent("source"), mp3 = dir.appendingPathComponent("clip.mp3")
        let probe = AudioProbeService(executableURL: ffprobe)
        try probe.validateSnapshotSpace(source, in: dir)
        let facts = try await LocalSourceVerification.snapshotAndVerify(sourceURL: source, snapshotURL: local)
        guard identity == RecordingID(facts) else { throw RecordingID.changed }
        let info = try await probe.probe(local, originalExtension: source.pathExtension)
        guard Double(clip.end) <= info.duration * 1000 + 1 else { throw ReaderError.invalid }
        try await FFmpegService(executableURL: ffmpeg, runner: ProcessRunner())
            .extractSegmentForCloud(sourceURL: local, destinationURL: mp3,
                                    startSeconds: Double(clip.start)/1000, durationSeconds: Double(clip.duration)/1000)
        return try await validated(mp3, ms: clip.duration, ffmpeg: ffmpeg, ffprobe: ffprobe, mode: .deep, review: review)
    }
}
