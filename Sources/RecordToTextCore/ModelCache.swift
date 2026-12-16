import Foundation

/// Locates Hugging Face hub snapshots under the App-managed model cache.
public enum ModelCache {
    public static func hubRoot(modelsDirectory: URL) -> URL {
        modelsDirectory.appendingPathComponent("hub", isDirectory: true)
    }

    public static func defaultHuggingFaceHub(
        fileManager: FileManager = .default
    ) -> URL {
        fileManager.homeDirectoryForCurrentUser
            .appendingPathComponent(".cache", isDirectory: true)
            .appendingPathComponent("huggingface", isDirectory: true)
            .appendingPathComponent("hub", isDirectory: true)
    }

    public static func applyHuggingFaceTokenEnvironment(
        _ environment: inout [String: String],
        inherited: [String: String],
        fileManager: FileManager = .default
    ) {
        for key in ["HF_TOKEN", "HUGGING_FACE_HUB_TOKEN", "HF_TOKEN_PATH"] {
            if let value = inherited[key], !value.isEmpty {
                environment[key] = value
            }
        }
        if environment["HF_TOKEN"] == nil,
           environment["HUGGING_FACE_HUB_TOKEN"] == nil,
           environment["HF_TOKEN_PATH"] == nil
        {
            let homeURL: URL
            if let inheritedHome = inherited["HOME"], !inheritedHome.isEmpty {
                homeURL = URL(fileURLWithPath: inheritedHome, isDirectory: true)
            } else {
                homeURL = fileManager.homeDirectoryForCurrentUser
            }
            let defaultTokenURL = homeURL
                .appendingPathComponent(".cache", isDirectory: true)
                .appendingPathComponent("huggingface", isDirectory: true)
                .appendingPathComponent("token", isDirectory: false)
            var isDirectory: ObjCBool = false
            if fileManager.fileExists(atPath: defaultTokenURL.path, isDirectory: &isDirectory),
               !isDirectory.boolValue
            {
                environment["HF_TOKEN_PATH"] = defaultTokenURL.path
            }
        }
    }

    public static func repositoryFolderName(modelID: String) -> String {
        "models--" + modelID.replacingOccurrences(of: "/", with: "--")
    }

    public static func repositoryDirectory(
        modelID: String,
        hubRoot: URL
    ) -> URL {
        hubRoot.appendingPathComponent(
            repositoryFolderName(modelID: modelID),
            isDirectory: true
        )
    }

    public static func snapshotDirectory(
        modelID: String,
        revision: String?,
        hubRoot: URL,
        fileManager: FileManager = .default
    ) -> URL? {
        let snapshots = repositoryDirectory(modelID: modelID, hubRoot: hubRoot)
            .appendingPathComponent("snapshots", isDirectory: true)
        guard fileManager.fileExists(atPath: snapshots.path) else {
            return nil
        }

        if let revision, !revision.isEmpty {
            let pinned = snapshots.appendingPathComponent(revision, isDirectory: true)
            if isUsableSnapshot(pinned, fileManager: fileManager) {
                return pinned
            }
            return nil
        }

        let children = (try? fileManager.contentsOfDirectory(
            at: snapshots,
            includingPropertiesForKeys: [.isDirectoryKey],
            options: [.skipsHiddenFiles]
        )) ?? []
        return children.first { isUsableSnapshot($0, fileManager: fileManager) }
    }

    public static func isDownloaded(
        modelID: String,
        revision: String?,
        modelsDirectory: URL,
        fileManager: FileManager = .default
    ) -> Bool {
        snapshotDirectory(
            modelID: modelID,
            revision: revision,
            hubRoot: hubRoot(modelsDirectory: modelsDirectory),
            fileManager: fileManager
        ) != nil
    }

    public static func isDownloadedInDefaultCache(
        modelID: String,
        revision: String?,
        fileManager: FileManager = .default
    ) -> Bool {
        snapshotDirectory(
            modelID: modelID,
            revision: revision,
            hubRoot: defaultHuggingFaceHub(fileManager: fileManager),
            fileManager: fileManager
        ) != nil
    }

    public static func isUsableSnapshot(
        _ directory: URL,
        fileManager: FileManager = .default
    ) -> Bool {
        var isDirectory: ObjCBool = false
        guard fileManager.fileExists(
            atPath: directory.path,
            isDirectory: &isDirectory
        ), isDirectory.boolValue else {
            return false
        }

        let config = directory.appendingPathComponent("config.json")
        guard fileManager.fileExists(atPath: config.path) else {
            return false
        }

        let weightCandidates = [
            "model.safetensors",
            "model.safetensors.index.json",
            "pytorch_model.bin",
            "pytorch_model.bin.index.json"
        ]
        return weightCandidates.contains {
            fileManager.fileExists(
                atPath: directory.appendingPathComponent($0).path
            )
        }
    }

    public static func copyModelFromDefaultHFCache(
        modelID: String,
        revision: String? = nil,
        defaultHubRoot: URL? = nil,
        modelsDirectory: URL,
        fileManager: FileManager
    ) throws {
        let hubSourceRoot = defaultHubRoot ?? defaultHuggingFaceHub(fileManager: fileManager)
        let source = repositoryDirectory(modelID: modelID, hubRoot: hubSourceRoot)
        let destinationRoot = hubRoot(modelsDirectory: modelsDirectory)
        let destination = repositoryDirectory(modelID: modelID, hubRoot: destinationRoot)

        guard fileManager.fileExists(atPath: source.path) else {
            throw CocoaError(.fileNoSuchFile)
        }

        try fileManager.createDirectory(at: destinationRoot, withIntermediateDirectories: true)
        let stagingModelsDirectory = modelsDirectory.appendingPathComponent(
            ".import-\(UUID().uuidString)",
            isDirectory: true
        )
        defer {
            try? fileManager.removeItem(at: stagingModelsDirectory)
        }
        let stagingHubRoot = hubRoot(modelsDirectory: stagingModelsDirectory)
        try fileManager.createDirectory(at: stagingHubRoot, withIntermediateDirectories: true)
        let stagedRepository = repositoryDirectory(modelID: modelID, hubRoot: stagingHubRoot)
        try fileManager.copyItem(at: source, to: stagedRepository)

        guard isDownloaded(
            modelID: modelID,
            revision: revision,
            modelsDirectory: stagingModelsDirectory,
            fileManager: fileManager
        ) else {
            return
        }

        if fileManager.fileExists(atPath: destination.path) {
            _ = try fileManager.replaceItemAt(destination, withItemAt: stagedRepository)
        } else {
            try fileManager.moveItem(at: stagedRepository, to: destination)
        }
    }

    public static func modelDownloadEnvironment(
        modelsDirectory: URL,
        pythonURL: URL,
        inheritedEnvironment: [String: String] = ProcessInfo.processInfo.environment,
        fileManager: FileManager = .default
    ) -> [String: String] {
        var environment: [String: String] = [:]
        for key in [
            "HOME",
            "TMPDIR",
            "LANG",
            "LC_ALL",
            "TZ",
            "SSL_CERT_FILE",
            "SSL_CERT_DIR"
        ] {
            if let value = inheritedEnvironment[key], !value.isEmpty {
                environment[key] = value
            }
        }
        applyHuggingFaceTokenEnvironment(
            &environment,
            inherited: inheritedEnvironment,
            fileManager: fileManager
        )
        let pathParts = [
            pythonURL.deletingLastPathComponent().path,
            "/usr/bin",
            "/bin",
            "/usr/sbin",
            "/sbin"
        ]
        environment["PATH"] = pathParts.joined(separator: ":")
        environment["HF_HOME"] = modelsDirectory.path
        environment["HF_HUB_CACHE"] = hubRoot(modelsDirectory: modelsDirectory).path
        environment["PYTHONUNBUFFERED"] = "1"
        environment["PYTHONNOUSERSITE"] = "1"
        environment["PYTHONUTF8"] = "1"
        environment["HF_HUB_DISABLE_TELEMETRY"] = "1"
        environment["HF_HUB_DISABLE_PROGRESS_BARS"] = "0"
        return environment
    }
}
