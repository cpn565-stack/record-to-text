import Darwin
import Foundation

public enum AtomicFileWriterError: LocalizedError {
    case posix(operation: String, code: Int32)
    case destinationExists(String)

    public var errorDescription: String? {
        switch self {
        case let .posix(operation, code):
            return "\(operation) 失敗：\(String(cString: strerror(code)))"
        case let .destinationExists(path):
            return "目的檔案已存在，為避免覆寫已停止：\(path)"
        }
    }
}

public enum AtomicFileWriter {
    public static func write(_ data: Data, to destination: URL, checkpoint: ((String) throws -> Void)? = nil) throws {
        try write(data, to: destination, replaceExisting: true, checkpoint: checkpoint)
    }

    public static func writeNew(_ data: Data, to destination: URL) throws {
        try write(data, to: destination, replaceExisting: false)
    }

    static func writeNewInExistingDirectory(
        _ data: Data, to destination: URL, checkpoint: @escaping (String) throws -> Void
    ) throws {
        try write(data, to: destination, replaceExisting: false, createParent: false, checkpoint: checkpoint)
    }

    private static func write(
        _ data: Data,
        to destination: URL,
        replaceExisting: Bool,
        createParent: Bool = true,
        checkpoint: ((String) throws -> Void)? = nil
    ) throws {
        let fileManager = FileManager.default
        let directory = destination.deletingLastPathComponent()
        if createParent {
            try fileManager.createDirectory(at: directory, withIntermediateDirectories: true)
        }

        // A legal destination may already use the entire filename limit. Keep
        // the private temporary name short and write through the exclusive fd.
        let temporary = directory.appendingPathComponent(".\(UUID().uuidString).tmp")
        let handle = try temporary.withUnsafeFileSystemRepresentation { path -> FileHandle in
            guard let path else { throw CocoaError(.fileWriteInvalidFileName) }
            let fd = Darwin.open(path, O_CREAT | O_EXCL | O_WRONLY | O_CLOEXEC, mode_t(0o600))
            guard fd >= 0 else {
                throw AtomicFileWriterError.posix(operation: "建立暫存檔", code: errno)
            }
            return FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        }
        var shouldRemoveTemporary = true
        defer {
            if shouldRemoveTemporary {
                _ = Darwin.unlink(temporary.path)
            }
        }

        do {
            try checkpoint?("temporaryCreated")
            try handle.write(contentsOf: data)
            try handle.synchronize()
            try handle.close()
        } catch {
            try? handle.close()
            throw error
        }

        try checkpoint?("beforeRename")
        let renameResult: Int32 = temporary.withUnsafeFileSystemRepresentation { sourcePath in
            destination.withUnsafeFileSystemRepresentation { destinationPath in
                if replaceExisting {
                    return Darwin.rename(sourcePath, destinationPath)
                }
                return Darwin.renamex_np(
                    sourcePath,
                    destinationPath,
                    UInt32(RENAME_EXCL)
                )
            }
        }
        guard renameResult == 0 else {
            let code = errno
            if !replaceExisting, code == EEXIST {
                throw AtomicFileWriterError.destinationExists(destination.path)
            }
            throw AtomicFileWriterError.posix(operation: "完成原子寫入", code: code)
        }

        shouldRemoveTemporary = false
    }

    public static func writeText(_ text: String, to destination: URL) throws {
        try writeText(text, to: destination, replaceExisting: true)
    }

    public static func writeTextNew(_ text: String, to destination: URL, createParent: Bool = true) throws {
        try writeText(text, to: destination, replaceExisting: false, createParent: createParent)
    }

    private static func writeText(
        _ text: String,
        to destination: URL,
        replaceExisting: Bool,
        createParent: Bool = true
    ) throws {
        var normalized = text
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")

        if normalized.unicodeScalars.first?.value == 0xFEFF {
            normalized.removeFirst()
        }

        guard let data = normalized.data(using: .utf8) else {
            throw CocoaError(.fileWriteInapplicableStringEncoding)
        }
        try write(data, to: destination, replaceExisting: replaceExisting, createParent: createParent)
    }
}
