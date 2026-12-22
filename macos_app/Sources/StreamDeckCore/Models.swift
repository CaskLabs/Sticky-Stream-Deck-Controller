import Foundation

public enum ActionType: String, Codable, CaseIterable, Identifiable, Sendable {
    case launchApp = "LaunchApp"
    case openUrl = "OpenUrl"
    case mediaControl = "MediaControl"
    case runCommand = "RunCommand"

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .launchApp:
            return "Launch Application (.app / executable)"
        case .openUrl:
            return "Open Website URL"
        case .mediaControl:
            return "Media Control Shortcut"
        case .runCommand:
            return "Run Shell Command"
        }
    }

    public var badgeTitle: String {
        switch self {
        case .launchApp:
            return "APP"
        case .openUrl:
            return "WEB"
        case .mediaControl:
            return "MEDIA"
        case .runCommand:
            return "CMD"
        }
    }
}

public enum MediaAction: String, Codable, CaseIterable, Identifiable, Sendable {
    case playPause = "PLAY_PAUSE"
    case nextTrack = "NEXT_TRACK"
    case prevTrack = "PREV_TRACK"
    case volUp = "VOL_UP"
    case volDown = "VOL_DOWN"
    case mute = "MUTE"

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .playPause:
            return "Play / Pause"
        case .nextTrack:
            return "Next Track"
        case .prevTrack:
            return "Previous Track"
        case .volUp:
            return "Volume Up"
        case .volDown:
            return "Volume Down"
        case .mute:
            return "Mute Toggle"
        }
    }
}

public struct ButtonConfig: Codable, Equatable, Identifiable, Sendable {
    public var id: Int
    public var name: String
    public var actionType: ActionType
    public var target: String
    public var arguments: String
    public var workingDir: String

    public init(
        id: Int,
        name: String = "Unnamed",
        actionType: ActionType = .launchApp,
        target: String = "",
        arguments: String = "",
        workingDir: String = ""
    ) {
        self.id = id
        self.name = name
        self.actionType = actionType
        self.target = target
        self.arguments = arguments
        self.workingDir = workingDir
    }

    private enum CodingKeys: String, CodingKey {
        case id, name, actionType, target, arguments, workingDir
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.id = try container.decodeIfPresent(Int.self, forKey: .id) ?? 0
        self.name = try container.decodeIfPresent(String.self, forKey: .name) ?? (id > 0 ? "Button #\(id)" : "Unnamed")
        if let rawType = try container.decodeIfPresent(String.self, forKey: .actionType),
           let parsedType = ActionType(rawValue: rawType) {
            self.actionType = parsedType
        } else {
            self.actionType = .launchApp
        }
        self.target = try container.decodeIfPresent(String.self, forKey: .target) ?? ""
        self.arguments = try container.decodeIfPresent(String.self, forKey: .arguments) ?? ""
        self.workingDir = try container.decodeIfPresent(String.self, forKey: .workingDir) ?? ""
    }

    public var targetPreview: String {
        switch actionType {
        case .mediaControl:
            return MediaAction(rawValue: target)?.displayName ?? (target.isEmpty ? "Play / Pause" : target)
        case .openUrl:
            let cleaned = target
                .replacingOccurrences(of: "https://", with: "")
                .replacingOccurrences(of: "http://", with: "")
            return cleaned.isEmpty ? "Not configured" : cleaned
        case .launchApp, .runCommand:
            if target.isEmpty {
                return "Not configured"
            }
            let fileName = URL(fileURLWithPath: target).lastPathComponent
            return fileName.isEmpty ? target : fileName
        }
    }
}

public struct AppConfig: Codable, Equatable, Sendable {
    public static let buttonCount = 15

    public var autoConnectSerial: Bool
    public var lastSerialPort: String
    public var minimizeToTray: Bool
    public var startInMenuBar: Bool
    public var showNotifications: Bool
    public var useCustomImage: Bool
    public var customImagePath: String
    public var buttons: [ButtonConfig]

    public init(
        autoConnectSerial: Bool = true,
        lastSerialPort: String = "AUTO",
        minimizeToTray: Bool = true,
        startInMenuBar: Bool = false,
        showNotifications: Bool = false,
        useCustomImage: Bool = false,
        customImagePath: String = "",
        buttons: [ButtonConfig] = []
    ) {
        self.autoConnectSerial = autoConnectSerial
        self.lastSerialPort = lastSerialPort
        self.minimizeToTray = minimizeToTray
        self.startInMenuBar = startInMenuBar
        self.showNotifications = showNotifications
        self.useCustomImage = useCustomImage
        self.customImagePath = customImagePath
        self.buttons = buttons
        normalizeButtons()
    }

    private enum CodingKeys: String, CodingKey {
        case autoConnectSerial
        case lastSerialPort
        case lastComPort
        case minimizeToTray
        case startInMenuBar
        case showNotifications
        case useCustomImage
        case customImagePath
        case buttons
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.autoConnectSerial = try container.decodeIfPresent(Bool.self, forKey: .autoConnectSerial) ?? true
        if let macPort = try container.decodeIfPresent(String.self, forKey: .lastSerialPort), !macPort.isEmpty {
            self.lastSerialPort = macPort
        } else if let winPort = try container.decodeIfPresent(String.self, forKey: .lastComPort), !winPort.isEmpty {
            // Keep AUTO when importing a Windows COM port name (e.g. COM14) on macOS.
            self.lastSerialPort = winPort.hasPrefix("/dev/") ? winPort : "AUTO"
        } else {
            self.lastSerialPort = "AUTO"
        }
        self.minimizeToTray = try container.decodeIfPresent(Bool.self, forKey: .minimizeToTray) ?? true
        self.startInMenuBar = try container.decodeIfPresent(Bool.self, forKey: .startInMenuBar) ?? false
        self.showNotifications = try container.decodeIfPresent(Bool.self, forKey: .showNotifications) ?? false
        let decodedPath = try container.decodeIfPresent(String.self, forKey: .customImagePath) ?? ""
        self.customImagePath = decodedPath
        if let explicitUseCustom = try container.decodeIfPresent(Bool.self, forKey: .useCustomImage) {
            self.useCustomImage = explicitUseCustom
        } else {
            self.useCustomImage = !decodedPath.isEmpty
        }
        self.buttons = try container.decodeIfPresent([ButtonConfig].self, forKey: .buttons) ?? []
        normalizeButtons()
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(autoConnectSerial, forKey: .autoConnectSerial)
        try container.encode(lastSerialPort, forKey: .lastSerialPort)
        try container.encode(minimizeToTray, forKey: .minimizeToTray)
        try container.encode(startInMenuBar, forKey: .startInMenuBar)
        try container.encode(showNotifications, forKey: .showNotifications)
        try container.encode(useCustomImage, forKey: .useCustomImage)
        try container.encode(customImagePath, forKey: .customImagePath)
        try container.encode(buttons, forKey: .buttons)
    }

    /// Normalizes the button array to exactly 15 entries keyed by unique valid IDs (1...15).
    /// Missing button IDs receive clean empty placeholders rather than duplicating adjacent buttons.
    public mutating func normalizeButtons() {
        var byID: [Int: ButtonConfig] = [:]
        for button in buttons where (1...Self.buttonCount).contains(button.id) {
            if byID[button.id] == nil {
                byID[button.id] = button
            }
        }

        var normalized: [ButtonConfig] = []
        normalized.reserveCapacity(Self.buttonCount)

        for expectedID in 1...Self.buttonCount {
            if let existing = byID[expectedID] {
                normalized.append(existing)
            } else {
                normalized.append(
                    ButtonConfig(
                        id: expectedID,
                        name: "Button #\(expectedID)",
                        actionType: .launchApp
                    )
                )
            }
        }

        buttons = normalized
    }

    public static func macOSDefaults() -> AppConfig {
        let defaultButtons: [ButtonConfig] = [
            ButtonConfig(id: 1,  name: "Discord",            actionType: .launchApp,    target: "/Applications/Discord.app"),
            ButtonConfig(id: 2,  name: "WhatsApp",           actionType: .openUrl,      target: "https://web.whatsapp.com"),
            ButtonConfig(id: 3,  name: "Autodesk / CAD",     actionType: .launchApp,    target: ""),
            ButtonConfig(id: 4,  name: "Google Chrome",      actionType: .launchApp,    target: "/Applications/Google Chrome.app"),
            ButtonConfig(id: 5,  name: "Brave Browser",      actionType: .launchApp,    target: "/Applications/Brave Browser.app"),

            ButtonConfig(id: 6,  name: "Inkscape",           actionType: .launchApp,    target: "/Applications/Inkscape.app"),
            ButtonConfig(id: 7,  name: "Visual Studio Code", actionType: .launchApp,    target: "/Applications/Visual Studio Code.app"),
            ButtonConfig(id: 8,  name: "DaVinci Resolve",    actionType: .launchApp,    target: "/Applications/DaVinci Resolve/DaVinci Resolve.app"),
            ButtonConfig(id: 9,  name: "KiCad",              actionType: .launchApp,    target: "/Applications/KiCad/KiCad.app"),
            ButtonConfig(id: 10, name: "WeChat",             actionType: .launchApp,    target: "/Applications/WeChat.app"),

            ButtonConfig(id: 11, name: "Previous Track",     actionType: .mediaControl, target: MediaAction.prevTrack.rawValue),
            ButtonConfig(id: 12, name: "Play / Pause",       actionType: .mediaControl, target: MediaAction.playPause.rawValue),
            ButtonConfig(id: 13, name: "Next Track",         actionType: .mediaControl, target: MediaAction.nextTrack.rawValue),
            ButtonConfig(id: 14, name: "Volume Down",        actionType: .mediaControl, target: MediaAction.volDown.rawValue),
            ButtonConfig(id: 15, name: "Volume Up",          actionType: .mediaControl, target: MediaAction.volUp.rawValue)
        ]

        return AppConfig(
            autoConnectSerial: true,
            lastSerialPort: "AUTO",
            minimizeToTray: true,
            startInMenuBar: false,
            showNotifications: false,
            useCustomImage: false,
            customImagePath: "",
            buttons: defaultButtons
        )
    }
}

public struct SerialPortInfo: Identifiable, Hashable, Sendable {
    public var id: String { path }
    public let path: String
    public let productName: String?
    public let vendorID: Int?
    public let productID: Int?

    public init(path: String, productName: String? = nil, vendorID: Int? = nil, productID: Int? = nil) {
        self.path = path
        self.productName = productName
        self.vendorID = vendorID
        self.productID = productID
    }

    public var shortName: String {
        URL(fileURLWithPath: path).lastPathComponent
    }

    public var displayName: String {
        if let productName, !productName.isEmpty {
            return "\(shortName) (\(productName))"
        }
        return shortName
    }

    /// Espressif (0x303A) or Seeed Studio (0x2886) USB CDC devices, or standard macOS usbmodem ports.
    public var isLikelyReTerminal: Bool {
        if vendorID == 0x303A || vendorID == 0x2886 {
            return true
        }
        let lower = shortName.lowercased()
        return lower.contains("usbmodem") || lower.contains("usbserial") || lower.contains("slab_usbtouart")
    }

    public var autoConnectPriority: Int {
        if vendorID == 0x2886 { return 0 } // Seeed Studio
        if vendorID == 0x303A { return 1 } // Espressif ESP32-S3
        let lower = shortName.lowercased()
        if lower.contains("usbmodem") { return 2 }
        if lower.contains("usbserial") || lower.contains("wchusbserial") || lower.contains("slab_usbtouart") { return 3 }
        return 10
    }
}

public enum LogCategory: String, Sendable {
    case system = "SYSTEM"
    case serial = "SERIAL"
    case hardware = "HARDWARE"
    case action = "ACTION"
    case command = "COMMAND"
    case config = "CONFIG"
    case error = "ERROR"
}

public struct LogEntry: Identifiable, Equatable, Sendable {
    public let id: UUID
    public let timestamp: Date
    public let category: LogCategory
    public let message: String

    public init(id: UUID = UUID(), timestamp: Date = Date(), category: LogCategory, message: String) {
        self.id = id
        self.timestamp = timestamp
        self.category = category
        self.message = message
    }
}
