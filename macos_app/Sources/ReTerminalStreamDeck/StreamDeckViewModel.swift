import AppKit
import CoreGraphics
import Foundation
import StreamDeckCore
import UniformTypeIdentifiers
import UserNotifications

@MainActor
final class StreamDeckViewModel: ObservableObject {
    @Published var config: AppConfig
    @Published var selectedButtonIndex: Int = 0
    @Published var availablePorts: [SerialPortInfo] = []
    @Published var selectedPortOption: String = "AUTO"
    @Published var connectedPortPath: String?
    @Published var isConnecting: Bool = false
    @Published var logs: [LogEntry] = []

    // E-Paper Bitmap State
    @Published var masterBitmap: CGImage?
    @Published var buttonThumbnails: [Int: NSImage] = [:]
    @Published var isImageManagerPresented: Bool = false
    @Published var isUploadingBitmap: Bool = false
    @Published var uploadProgress: Double = 0
    @Published var imageStatusMessage: String = ""
    @Published var imageStatusIsError: Bool = false

    // Inspector Draft Fields
    @Published var draftName: String = ""
    @Published var draftActionType: ActionType = .launchApp
    @Published var draftTarget: String = ""
    @Published var draftMediaAction: MediaAction = .playPause
    @Published var draftArguments: String = ""
    @Published var draftWorkingDir: String = ""

    // UI Alerts & Dialogs
    @Published var showResetConfirmation: Bool = false
    @Published var alertMessage: String?
    @Published var hasAccessibilityPermission: Bool = ActionExecutor.hasAccessibilityPermission()

    private let configStore: ConfigStore
    private let serialManager: SerialPortManager
    private let actionExecutor: ActionExecutor
    private var pollTimer: Timer?
    private var userManuallyDisconnected = false
    private var isDiscoveringPorts = false
    private var lastTriggerDate: Date = .distantPast
    private var lastTriggerIndex: Int = -1
    private let maxLogEntries = 500

    init(
        configStore: ConfigStore = ConfigStore(),
        serialManager: SerialPortManager = SerialPortManager(),
        actionExecutor: ActionExecutor = ActionExecutor()
    ) {
        self.configStore = configStore
        self.serialManager = serialManager
        self.actionExecutor = actionExecutor
        self.config = configStore.loadConfig()

        if config.lastSerialPort != "AUTO" && !config.lastSerialPort.isEmpty {
            self.selectedPortOption = config.lastSerialPort
        } else {
            self.selectedPortOption = "AUTO"
        }

        setupSerialCallbacks()
        loadInitialBitmap()
        selectButton(0)

        log(.system, "reTerminal Sticky Host Manager initialized (macOS Edition).")
        log(.system, "Listening for 15 buttons via USB Serial CDC (115200 baud).")

        startPortPolling()
    }

    var isConnected: Bool {
        connectedPortPath != nil
    }

    var connectedPortShortName: String? {
        connectedPortPath.map { URL(fileURLWithPath: $0).lastPathComponent }
    }

    var selectedButton: ButtonConfig {
        let safeIdx = max(0, min(selectedButtonIndex, config.buttons.count - 1))
        return config.buttons[safeIdx]
    }

    var hasUnsavedInspectorChanges: Bool {
        let current = selectedButton
        let draft = makeDraftButtonConfig()
        return current != draft
    }

    // MARK: - Lifecycle

    func shutdown() {
        pollTimer?.invalidate()
        pollTimer = nil
        serialManager.disconnect()
    }

    // MARK: - Selection & Inspector Editing

    func selectButton(_ index: Int) {
        guard index >= 0, index < config.buttons.count else { return }
        selectedButtonIndex = index
        let btn = config.buttons[index]
        draftName = btn.name
        draftActionType = btn.actionType
        if btn.actionType == .mediaControl {
            draftMediaAction = MediaAction(rawValue: btn.target) ?? .playPause
            draftTarget = ""
        } else {
            draftTarget = btn.target
            draftMediaAction = .playPause
        }
        draftArguments = btn.arguments
        draftWorkingDir = btn.workingDir
        hasAccessibilityPermission = ActionExecutor.hasAccessibilityPermission()
    }

    func makeDraftButtonConfig() -> ButtonConfig {
        let id = selectedButton.id
        let trimmedName = draftName.trimmingCharacters(in: .whitespacesAndNewlines)
        let resolvedName = trimmedName.isEmpty ? "Button #\(id)" : trimmedName
        let resolvedTarget: String
        let resolvedArgs: String
        let resolvedWorkDir: String

        switch draftActionType {
        case .mediaControl:
            resolvedTarget = draftMediaAction.rawValue
            resolvedArgs = ""
            resolvedWorkDir = ""
        case .openUrl:
            resolvedTarget = draftTarget.trimmingCharacters(in: .whitespacesAndNewlines)
            resolvedArgs = ""
            resolvedWorkDir = ""
        case .launchApp, .runCommand:
            resolvedTarget = draftTarget.trimmingCharacters(in: .whitespacesAndNewlines)
            resolvedArgs = draftArguments.trimmingCharacters(in: .whitespacesAndNewlines)
            resolvedWorkDir = draftWorkingDir.trimmingCharacters(in: .whitespacesAndNewlines)
        }

        return ButtonConfig(
            id: id,
            name: resolvedName,
            actionType: draftActionType,
            target: resolvedTarget,
            arguments: resolvedArgs,
            workingDir: resolvedWorkDir
        )
    }

    func saveCurrentButton() {
        guard selectedButtonIndex >= 0, selectedButtonIndex < config.buttons.count else { return }
        let updated = makeDraftButtonConfig()
        config.buttons[selectedButtonIndex] = updated
        draftName = updated.name
        persistConfig()
        log(.config, "Saved Button #\(updated.id) (\(updated.name)) -> \(updated.actionType.rawValue) [\(updated.target)]")
    }

    func testCurrentButton() {
        let draft = makeDraftButtonConfig()
        executeButtonConfig(draft, source: "Test Launch", bypassDebounce: true)
    }

    func browseForApplication() {
        let panel = NSOpenPanel()
        panel.title = "Select Application or Executable"
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        panel.treatsFilePackagesAsDirectories = false
        panel.directoryURL = URL(fileURLWithPath: "/Applications", isDirectory: true)
        panel.allowedContentTypes = [.application, .unixExecutable, .shellScript, .item]

        if panel.runModal() == .OK, let url = panel.url {
            draftTarget = url.path
            if draftName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || draftName.hasPrefix("Button #") {
                draftName = url.deletingPathExtension().lastPathComponent
            }
            if draftWorkingDir.isEmpty && url.pathExtension != "app" {
                draftWorkingDir = url.deletingLastPathComponent().path
            }
        }
    }

    func browseForWorkingDirectory() {
        let panel = NSOpenPanel()
        panel.title = "Select Working Directory"
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = false
        if !draftWorkingDir.isEmpty {
            panel.directoryURL = URL(fileURLWithPath: (draftWorkingDir as NSString).expandingTildeInPath, isDirectory: true)
        }
        if panel.runModal() == .OK, let url = panel.url {
            draftWorkingDir = url.path
        }
    }

    func resetDefaults() {
        let preservedPort = config.lastSerialPort
        let preservedTray = config.minimizeToTray
        let preservedNotifications = config.showNotifications
        let preservedImagePath = config.customImagePath

        config = AppConfig.macOSDefaults()
        config.lastSerialPort = preservedPort
        config.minimizeToTray = preservedTray
        config.showNotifications = preservedNotifications
        config.customImagePath = preservedImagePath

        persistConfig()
        selectButton(0)
        log(.config, "All 15 buttons reset to macOS defaults.")
    }

    func setMinimizeToTray(_ enabled: Bool) {
        config.minimizeToTray = enabled
        persistConfig()
    }

    func setShowNotifications(_ enabled: Bool) {
        config.showNotifications = enabled
        persistConfig()
        if enabled {
            requestNotificationAuthorizationIfBundled()
        }
    }

    func requestAccessibilityPermission() {
        hasAccessibilityPermission = ActionExecutor.promptForAccessibilityPermission()
        if hasAccessibilityPermission {
            log(.system, "Accessibility permission is already granted.")
        } else {
            log(.system, "Opened Accessibility permission prompt. Enable ReTerminalStreamDeck in System Settings -> Privacy & Security -> Accessibility.")
        }
    }

    // MARK: - Serial Connection Management

    func refreshSerialPorts(triggerAutoConnect: Bool = false) {
        guard !isDiscoveringPorts else { return }
        isDiscoveringPorts = true

        DispatchQueue.global(qos: .utility).async { [weak self] in
            let ports = SerialPortManager.discoverPorts()
            DispatchQueue.main.async {
                guard let self else { return }
                self.isDiscoveringPorts = false
                self.availablePorts = ports

                if self.selectedPortOption != "AUTO" && !ports.contains(where: { $0.path == self.selectedPortOption }) {
                    if self.connectedPortPath != self.selectedPortOption {
                        self.selectedPortOption = "AUTO"
                    }
                }

                if triggerAutoConnect,
                   !self.isConnected,
                   !self.isConnecting,
                   self.config.autoConnectSerial,
                   !self.userManuallyDisconnected {
                    self.autoConnectIfPossible()
                }
            }
        }
    }

    func toggleSerialConnection() {
        if isConnected {
            userManuallyDisconnected = true
            serialManager.disconnect()
            log(.serial, "Serial port disconnected by user.")
        } else {
            userManuallyDisconnected = false
            if selectedPortOption == "AUTO" {
                autoConnectIfPossible(showAlertIfNone: true)
            } else {
                connect(to: selectedPortOption)
            }
        }
    }

    func sendHardwareCommand(_ command: SerialCommand) {
        guard isConnected else {
            alertMessage = "Serial port is not connected.\nPlease connect your reTerminal Sticky via USB-C first."
            return
        }

        serialManager.sendCommand(command) { [weak self] result in
            Task { @MainActor in
                guard let self else { return }
                switch result {
                case .success:
                    self.log(.command, "Sent: \(command.commandText)")
                case .failure(let error):
                    self.log(.error, "Serial write error: \(error.localizedDescription)")
                }
            }
        }
    }

    private func startPortPolling() {
        refreshSerialPorts(triggerAutoConnect: true)

        pollTimer = Timer.scheduledTimer(withTimeInterval: 2.5, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.hasAccessibilityPermission = ActionExecutor.hasAccessibilityPermission()
                if !self.isConnected {
                    self.refreshSerialPorts(triggerAutoConnect: true)
                }
            }
        }
    }

    private func autoConnectIfPossible(showAlertIfNone: Bool = false) {
        guard !isConnecting, !isConnected else { return }

        var targetPath: String?
        if config.lastSerialPort != "AUTO" && !config.lastSerialPort.isEmpty,
           availablePorts.contains(where: { $0.path == config.lastSerialPort }) {
            targetPath = config.lastSerialPort
        } else if let likelyPort = availablePorts.first(where: { $0.isLikelyReTerminal }) {
            targetPath = likelyPort.path
        } else if showAlertIfNone, let firstPort = availablePorts.first {
            targetPath = firstPort.path
        }

        if let path = targetPath {
            connect(to: path)
        } else if showAlertIfNone {
            alertMessage = "No USB serial port found.\nPlug in your reTerminal Sticky with a data-capable USB-C cable and try again."
        }
    }

    private func connect(to path: String) {
        guard !isConnecting else { return }
        isConnecting = true

        serialManager.connect(to: path) { [weak self] result in
            Task { @MainActor in
                guard let self else { return }
                self.isConnecting = false
                switch result {
                case .success(let openedPath):
                    self.connectedPortPath = openedPath
                    self.config.lastSerialPort = openedPath
                    self.persistConfig()
                    self.log(.serial, "Connected to reTerminal Sticky on \(openedPath) (115200 baud)")
                case .failure(let error):
                    self.connectedPortPath = nil
                    self.log(.error, error.localizedDescription)
                }
            }
        }
    }

    private func setupSerialCallbacks() {
        serialManager.onConnectionChanged = { [weak self] path in
            Task { @MainActor in
                guard let self else { return }
                self.connectedPortPath = path
                if path == nil {
                    self.refreshSerialPorts(triggerAutoConnect: false)
                }
            }
        }

        serialManager.onLog = { [weak self] category, message in
            Task { @MainActor in
                self?.log(category, message)
            }
        }

        serialManager.onEventReceived = { [weak self] event in
            Task { @MainActor in
                guard let self else { return }
                switch event {
                case .buttonPressed(let buttonNumber, _):
                    let idx = buttonNumber - 1
                    guard idx >= 0, idx < self.config.buttons.count else { return }
                    self.executeButtonConfig(self.config.buttons[idx], source: "Serial CDC", bypassDebounce: false)
                case .readyForBitmap:
                    self.log(.hardware, "[CMD] READY_FOR_BITMAP")
                case .bitmapUploadSuccess:
                    self.log(.hardware, "[CMD] BITMAP_UPLOAD_SUCCESS")
                case .commandError(let msg):
                    self.log(.error, "Hardware error: \(msg)")
                case .hardwareLog(let line):
                    self.log(.hardware, line)
                }
            }
        }
    }

    // MARK: - Action Dispatch

    private func executeButtonConfig(_ button: ButtonConfig, source: String, bypassDebounce: Bool) {
        let index = button.id - 1
        if !bypassDebounce {
            let now = Date()
            if index == lastTriggerIndex && now.timeIntervalSince(lastTriggerDate) < 0.25 {
                return
            }
            lastTriggerDate = now
            lastTriggerIndex = index
        }

        log(.action, "[\(source)] Button #\(button.id) (\(button.name)) -> \(button.actionType.rawValue)")

        if config.showNotifications {
            postNotification(title: "reTerminal Sticky", body: "Button #\(button.id): \(button.name)")
        }

        actionExecutor.execute(button) { [weak self] result in
            Task { @MainActor in
                guard let self else { return }
                switch result {
                case .success(let detail):
                    self.log(.action, detail)
                case .failure(let error):
                    self.log(.error, "Button #\(button.id) failed: \(error.localizedDescription)")
                }
            }
        }
    }

    // MARK: - 800x480 E-Paper Bitmap Management

    func loadInitialBitmap() {
        if let customURL = configStore.findCustomImageURL(configuredPath: config.customImagePath),
           let loaded = try? EpdBitmapEngine.loadAndDitherImage(from: customURL) {
            applyMasterBitmap(loaded, persistAsCustom: false)
            log(.system, "Loaded custom 800x480 E-Paper UI from \(customURL.lastPathComponent)")
            return
        }

        if let headerURL = configStore.findDefaultBitmapHeaderURL(),
           let loaded = try? EpdBitmapEngine.loadBitmapFromHeader(at: headerURL) {
            applyMasterBitmap(loaded, persistAsCustom: false)
            log(.system, "Loaded default 800x480 E-Paper UI from \(headerURL.lastPathComponent)")
            return
        }

        log(.system, "No StreamDeck_Bitmap.h or custom_ui_800x480.png found; using default key placeholders.")
    }

    func chooseCustomEpdImage() {
        let panel = NSOpenPanel()
        panel.title = "Select 800x480 Image for E-Paper Display"
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        panel.allowedContentTypes = [.png, .jpeg, .bmp, .tiff, .heic, .gif]

        guard panel.runModal() == .OK, let url = panel.url else { return }

        imageStatusMessage = "Processing and dithering \(url.lastPathComponent)..."
        imageStatusIsError = false

        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            do {
                let dithered = try EpdBitmapEngine.loadAndDitherImage(from: url)
                Task { @MainActor in
                    guard let self else { return }
                    self.applyMasterBitmap(dithered, persistAsCustom: true)
                    self.imageStatusMessage = "Loaded and dithered: \(url.lastPathComponent)"
                    self.imageStatusIsError = false
                    self.log(.config, "Loaded and dithered custom 800x480 image: \(url.lastPathComponent)")
                }
            } catch {
                Task { @MainActor in
                    guard let self else { return }
                    self.imageStatusMessage = "Error processing image: \(error.localizedDescription)"
                    self.imageStatusIsError = true
                    self.log(.error, "Image processing failed: \(error.localizedDescription)")
                }
            }
        }
    }

    func uploadCurrentBitmapToDevice() {
        guard let masterBitmap else {
            imageStatusMessage = "No 800x480 image is loaded."
            imageStatusIsError = true
            return
        }
        guard isConnected else {
            imageStatusMessage = "Device is disconnected. Connect via USB-C first."
            imageStatusIsError = true
            return
        }
        guard !isUploadingBitmap else { return }

        isUploadingBitmap = true
        uploadProgress = 0
        imageStatusMessage = "Streaming 48KB bitmap to reTerminal Sticky..."
        imageStatusIsError = false

        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            guard let self else { return }
            guard let epdBytes = EpdBitmapEngine.convertToEpd1BitBytes(from: masterBitmap) else {
                Task { @MainActor in
                    self.isUploadingBitmap = false
                    self.imageStatusMessage = "Failed to encode 1-bit E-Paper buffer."
                    self.imageStatusIsError = true
                }
                return
            }

            self.serialManager.uploadBitmap(
                epdBytes,
                onProgress: { progress in
                    Task { @MainActor in
                        self.uploadProgress = progress
                        let pct = Int((progress * 100).rounded())
                        self.imageStatusMessage = "Uploading... \(pct)%"
                    }
                },
                completion: { result in
                    Task { @MainActor in
                        self.isUploadingBitmap = false
                        switch result {
                        case .success:
                            self.uploadProgress = 1.0
                            self.imageStatusMessage = "Upload complete! E-Paper display refreshing."
                            self.imageStatusIsError = false
                        case .failure(let error):
                            self.imageStatusMessage = error.localizedDescription
                            self.imageStatusIsError = true
                            self.log(.error, "Bitmap upload failed: \(error.localizedDescription)")
                        }
                    }
                }
            )
        }
    }

    func saveBitmapHeaderWithPanel() {
        guard let masterBitmap else { return }

        let panel = NSSavePanel()
        panel.title = "Save Arduino Header (StreamDeck_Bitmap.h)"
        panel.nameFieldStringValue = "StreamDeck_Bitmap.h"
        if let existingHeader = configStore.findDefaultBitmapHeaderURL() {
            panel.directoryURL = existingHeader.deletingLastPathComponent()
        }

        guard panel.runModal() == .OK, let destination = panel.url else { return }

        do {
            guard let epdBytes = EpdBitmapEngine.convertToEpd1BitBytes(from: masterBitmap) else {
                throw EpdBitmapError.invalidImage
            }
            try EpdBitmapEngine.writeBitmapHeader(epdBytes, to: destination)
            imageStatusMessage = "Saved \(destination.lastPathComponent) (reflash firmware to make permanent)."
            imageStatusIsError = false
            log(.config, "Exported C header to \(destination.path)")
        } catch {
            imageStatusMessage = "Failed to save header: \(error.localizedDescription)"
            imageStatusIsError = true
            log(.error, "Failed to save StreamDeck_Bitmap.h: \(error.localizedDescription)")
        }
    }

    func exportPNGWithPanel() {
        guard let masterBitmap else { return }

        let panel = NSSavePanel()
        panel.title = "Export 800x480 Monochrome PNG"
        panel.nameFieldStringValue = "StreamDeck_UI_800x480.png"
        panel.allowedContentTypes = [.png]

        guard panel.runModal() == .OK, let destination = panel.url else { return }

        do {
            try EpdBitmapEngine.exportPNG(masterBitmap, to: destination)
            imageStatusMessage = "Exported PNG to \(destination.lastPathComponent)"
            imageStatusIsError = false
            log(.config, "Exported 800x480 PNG to \(destination.path)")
        } catch {
            imageStatusMessage = "Export failed: \(error.localizedDescription)"
            imageStatusIsError = true
            log(.error, "PNG export failed: \(error.localizedDescription)")
        }
    }

    func resetBitmapToDefault() {
        guard let headerURL = configStore.findDefaultBitmapHeaderURL() else {
            imageStatusMessage = "Default StreamDeck_Bitmap.h was not found."
            imageStatusIsError = true
            return
        }

        do {
            let defaultImage = try EpdBitmapEngine.loadBitmapFromHeader(at: headerURL)
            applyMasterBitmap(defaultImage, persistAsCustom: false)
            config.customImagePath = ""
            persistConfig()
            imageStatusMessage = "Restored factory default bitmap from StreamDeck_Bitmap.h"
            imageStatusIsError = false
            log(.config, "Restored factory default 800x480 bitmap.")
        } catch {
            imageStatusMessage = "Failed to restore default bitmap: \(error.localizedDescription)"
            imageStatusIsError = true
        }
    }

    private func applyMasterBitmap(_ image: CGImage, persistAsCustom: Bool) {
        masterBitmap = image

        var thumbs: [Int: NSImage] = [:]
        for index in 0..<AppConfig.buttonCount {
            if let cropped = EpdBitmapEngine.croppedButtonImage(from: image, buttonIndex: index) {
                thumbs[index] = NSImage(
                    cgImage: cropped,
                    size: NSSize(width: cropped.width, height: cropped.height)
                )
            }
        }
        buttonThumbnails = thumbs

        if persistAsCustom {
            do {
                try configStore.ensureSupportDirectory()
                try EpdBitmapEngine.exportPNG(image, to: configStore.customImageFileURL)
                config.customImagePath = configStore.customImageFileURL.path
                persistConfig()
            } catch {
                log(.error, "Could not save custom preview PNG: \(error.localizedDescription)")
            }
        }
    }

    // MARK: - Logging & Notifications

    func log(_ category: LogCategory, _ message: String) {
        logs.append(LogEntry(category: category, message: message))
        if logs.count > maxLogEntries {
            logs.removeFirst(logs.count - maxLogEntries)
        }
    }

    func clearLogs() {
        logs.removeAll()
    }

    private func persistConfig() {
        do {
            try configStore.saveConfig(config)
        } catch {
            log(.error, "Failed to save config: \(error.localizedDescription)")
        }
    }

    private var isRunningInAppBundle: Bool {
        Bundle.main.bundleURL.pathExtension == "app" && Bundle.main.bundleIdentifier != nil
    }

    private func requestNotificationAuthorizationIfBundled() {
        guard isRunningInAppBundle else {
            log(.system, "Desktop notifications require running the packaged ReTerminalStreamDeck.app bundle.")
            return
        }
        UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound]) { _, _ in }
    }

    private func postNotification(title: String, body: String) {
        guard isRunningInAppBundle else { return }
        let content = UNMutableNotificationContent()
        content.title = title
        content.body = body
        let request = UNNotificationRequest(identifier: UUID().uuidString, content: content, trigger: nil)
        UNUserNotificationCenter.current().add(request)
    }
}
