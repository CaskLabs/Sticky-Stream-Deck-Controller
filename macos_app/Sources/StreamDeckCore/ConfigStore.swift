import Foundation

public final class ConfigStore {
    public let supportDirectoryURL: URL
    public let configFileURL: URL
    public let customImageFileURL: URL

    private let fileManager: FileManager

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

    public func loadConfig() -> AppConfig {
        let candidateURLs: [URL] = [
            configFileURL,
            URL(fileURLWithPath: fileManager.currentDirectoryPath).appendingPathComponent("streamdeck_config.json")
        ]

        for url in candidateURLs where fileManager.fileExists(atPath: url.path) {
            do {
                let data = try Data(contentsOf: url)
                let decoded = try JSONDecoder().decode(AppConfig.self, from: data)
                if url != configFileURL {
                    try? saveConfig(decoded)
                }
                return decoded
            } catch {
                continue
            }
        }

        let defaults = AppConfig.macOSDefaults()
        try? saveConfig(defaults)
        return defaults
    }

    public func saveConfig(_ config: AppConfig) throws {
        try ensureSupportDirectory()
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let data = try encoder.encode(config)
        try data.write(to: configFileURL, options: .atomic)
    }

    /// Searches standard bundle, repo, and support locations for StreamDeck_Bitmap.h.
    public func findDefaultBitmapHeaderURL() -> URL? {
        var candidates: [URL] = []

        if let bundled = Bundle.main.url(forResource: "StreamDeck_Bitmap", withExtension: "h") {
            candidates.append(bundled)
        }

        let cwd = URL(fileURLWithPath: fileManager.currentDirectoryPath, isDirectory: true)
        candidates.append(contentsOf: [
            cwd.appendingPathComponent("StreamDeck_Bitmap.h"),
            cwd.appendingPathComponent("arduino_firmware/StreamDeck_Bitmap.h"),
            cwd.appendingPathComponent("windows_app/StreamDeck_Bitmap.h"),
            cwd.deletingLastPathComponent().appendingPathComponent("arduino_firmware/StreamDeck_Bitmap.h"),
            cwd.deletingLastPathComponent().appendingPathComponent("windows_app/StreamDeck_Bitmap.h")
        ])

        let bundleParent = Bundle.main.bundleURL.deletingLastPathComponent()
        candidates.append(contentsOf: [
            bundleParent.appendingPathComponent("StreamDeck_Bitmap.h"),
            bundleParent.appendingPathComponent("arduino_firmware/StreamDeck_Bitmap.h"),
            bundleParent.deletingLastPathComponent().appendingPathComponent("arduino_firmware/StreamDeck_Bitmap.h")
        ])

        return candidates.first { fileManager.fileExists(atPath: $0.path) }
    }

    /// Searches for a saved or bundled 800x480 custom UI PNG.
    public func findCustomImageURL(configuredPath: String) -> URL? {
        var candidates: [URL] = []

        if !configuredPath.isEmpty {
            let expanded = (configuredPath as NSString).expandingTildeInPath
            candidates.append(URL(fileURLWithPath: expanded))
        }

        candidates.append(customImageFileURL)

        if let bundled = Bundle.main.url(forResource: "custom_ui_800x480", withExtension: "png") {
            candidates.append(bundled)
        }

        let cwd = URL(fileURLWithPath: fileManager.currentDirectoryPath, isDirectory: true)
        candidates.append(contentsOf: [
            cwd.appendingPathComponent("custom_ui_800x480.png"),
            cwd.appendingPathComponent("windows_app/custom_ui_800x480.png"),
            cwd.deletingLastPathComponent().appendingPathComponent("windows_app/custom_ui_800x480.png")
        ])

        return candidates.first { fileManager.fileExists(atPath: $0.path) }
    }
}
