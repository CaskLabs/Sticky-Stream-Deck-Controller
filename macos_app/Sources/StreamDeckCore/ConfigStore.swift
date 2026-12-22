import Foundation

public struct ConfigLoadResult: Sendable {
    public let config: AppConfig
    public let warning: String?
    public let hasCorruptedConfigOnDisk: Bool

    public init(config: AppConfig, warning: String?, hasCorruptedConfigOnDisk: Bool) {
        self.config = config
        self.warning = warning
        self.hasCorruptedConfigOnDisk = hasCorruptedConfigOnDisk
    }
}

public final class ConfigStore {
    public let supportDirectoryURL: URL
    public let configFileURL: URL
    public let customImageFileURL: URL

    private let fileManager: FileManager
    private var needsBackupBeforeNextSave = false

    public init(baseDirectoryURL: URL? = nil, fileManager: FileManager = .default) {
        self.fileManager = fileManager
        if let baseDirectoryURL {
            self.supportDirectoryURL = baseDirectoryURL
        } else {
            let appSupport = fileManager.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
                ?? fileManager.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support", isDirectory: true)
            self.supportDirectoryURL = appSupport.appendingPathComponent("ReTerminalStreamDeck", isDirectory: true)
        }
        self.configFileURL = supportDirectoryURL.appendingPathComponent("streamdeck_config.json")
        self.customImageFileURL = supportDirectoryURL.appendingPathComponent("custom_ui_800x480.png")
    }

    public func ensureSupportDirectory() throws {
        if !fileManager.fileExists(atPath: supportDirectoryURL.path) {
            try fileManager.createDirectory(at: supportDirectoryURL, withIntermediateDirectories: true)
        }
    }

    /// Loads configuration strictly from the trusted Application Support location.
    /// If the existing file is corrupted, it is preserved untouched on disk instead of overwritten.
    public func loadConfigWithStatus() -> ConfigLoadResult {
        if fileManager.fileExists(atPath: configFileURL.path) {
            do {
                let data = try Data(contentsOf: configFileURL)
                let decoded = try JSONDecoder().decode(AppConfig.self, from: data)
                needsBackupBeforeNextSave = false
                return ConfigLoadResult(config: decoded, warning: nil, hasCorruptedConfigOnDisk: false)
            } catch {
                needsBackupBeforeNextSave = true
                let warning = "Existing config at \(configFileURL.path) could not be parsed (\(error.localizedDescription)). Loaded defaults in memory and left the existing file untouched."
                return ConfigLoadResult(
                    config: AppConfig.macOSDefaults(),
                    warning: warning,
                    hasCorruptedConfigOnDisk: true
                )
            }
        }

        let defaults = AppConfig.macOSDefaults()
        try? saveConfig(defaults)
        return ConfigLoadResult(config: defaults, warning: nil, hasCorruptedConfigOnDisk: false)
    }

    public func loadConfig() -> AppConfig {
        loadConfigWithStatus().config
    }

    /// Explicitly imports a user-chosen configuration JSON file.
    public func importConfig(from url: URL) throws -> AppConfig {
        let data = try Data(contentsOf: url)
        return try JSONDecoder().decode(AppConfig.self, from: data)
    }

    public func saveConfig(_ config: AppConfig) throws {
        try ensureSupportDirectory()

        if needsBackupBeforeNextSave && fileManager.fileExists(atPath: configFileURL.path) {
            let stamp = Int(Date().timeIntervalSince1970)
            let uniqueSuffix = String(UUID().uuidString.prefix(8)).lowercased()
            let backupURL = supportDirectoryURL.appendingPathComponent(
                "streamdeck_config.corrupted-\(stamp)-\(uniqueSuffix).json"
            )
            // Propagate backup errors so the original corrupted file is never overwritten without a saved copy.
            try fileManager.copyItem(at: configFileURL, to: backupURL)
            needsBackupBeforeNextSave = false
        }

        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let data = try encoder.encode(config)
        try data.write(to: configFileURL, options: .atomic)
    }

    /// Searches standard bundle and repository locations for the factory StreamDeck_Bitmap.h.
    public func findDefaultBitmapHeaderURL() -> URL? {
        var candidates: [URL] = []

        if let bundled = Bundle.main.url(forResource: "StreamDeck_Bitmap", withExtension: "h") {
            candidates.append(bundled)
        }

        candidates.append(contentsOf: externalFirmwareHeaderCandidates())
        return candidates.first { fileManager.fileExists(atPath: $0.path) }
    }

    /// Returns a safe writable directory for NSSavePanel when exporting StreamDeck_Bitmap.h.
    /// Never points inside the signed .app bundle.
    public func suggestedHeaderExportDirectoryURL() -> URL {
        if let repoHeader = externalFirmwareHeaderCandidates().first(where: { fileManager.fileExists(atPath: $0.path) }) {
            return repoHeader.deletingLastPathComponent()
        }
        return fileManager.urls(for: .documentDirectory, in: .userDomainMask).first
            ?? fileManager.homeDirectoryForCurrentUser
    }

    /// Returns true if a URL lies inside the running .app bundle (which should never be mutated).
    public func isInsideApplicationBundle(_ url: URL) -> Bool {
        guard Bundle.main.bundleURL.pathExtension == "app" else { return false }
        let bundlePath = Bundle.main.bundleURL.standardizedFileURL.path
        let targetPath = url.standardizedFileURL.path
        return targetPath == bundlePath || targetPath.hasPrefix(bundlePath + "/")
    }

    /// Returns the active custom 800x480 image URL ONLY when custom image mode is enabled.
    public func findCustomImageURL(configuredPath: String, useCustomImage: Bool) -> URL? {
        guard useCustomImage else { return nil }

        var candidates: [URL] = []
        if !configuredPath.isEmpty {
            let expanded = (configuredPath as NSString).expandingTildeInPath
            candidates.append(URL(fileURLWithPath: expanded))
        }
        candidates.append(customImageFileURL)

        return candidates.first { fileManager.fileExists(atPath: $0.path) }
    }

    private func externalFirmwareHeaderCandidates() -> [URL] {
        let cwd = URL(fileURLWithPath: fileManager.currentDirectoryPath, isDirectory: true)
        let bundleParent = Bundle.main.bundleURL.deletingLastPathComponent()

        let candidates: [URL] = [
            cwd.appendingPathComponent("arduino_firmware/StreamDeck_Bitmap.h"),
            cwd.deletingLastPathComponent().appendingPathComponent("arduino_firmware/StreamDeck_Bitmap.h"),
            bundleParent.appendingPathComponent("arduino_firmware/StreamDeck_Bitmap.h"),
            bundleParent.deletingLastPathComponent().appendingPathComponent("arduino_firmware/StreamDeck_Bitmap.h"),
            cwd.appendingPathComponent("StreamDeck_Bitmap.h"),
            cwd.appendingPathComponent("windows_app/StreamDeck_Bitmap.h"),
            cwd.deletingLastPathComponent().appendingPathComponent("windows_app/StreamDeck_Bitmap.h"),
            bundleParent.appendingPathComponent("StreamDeck_Bitmap.h")
        ]

        return candidates.filter { !isInsideApplicationBundle($0) }
    }
}
