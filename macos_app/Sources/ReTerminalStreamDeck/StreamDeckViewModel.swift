import AppKit
import Combine
import CoreGraphics
import Foundation
import ServiceManagement
import StreamDeckCore
import UniformTypeIdentifiers
import UserNotifications

struct ButtonDraft: Equatable {
    var name: String
    var actionType: ActionType
    var launchAppTarget: String
    var launchAppArguments: String
    var launchAppWorkingDir: String
    var openUrlTarget: String
    var mediaAction: MediaAction
    var runCommandTarget: String
    var runCommandArguments: String
    var runCommandWorkingDir: String

    init(from button: ButtonConfig) {
        self.name = button.name
        self.actionType = button.actionType
        self.launchAppTarget = button.actionType == .launchApp ? button.target : ""
        self.launchAppArguments = button.actionType == .launchApp ? button.arguments : ""
        self.launchAppWorkingDir = button.actionType == .launchApp ? button.workingDir : ""
        self.openUrlTarget = button.actionType == .openUrl ? button.target : ""
        self.mediaAction = button.actionType == .mediaControl ? (MediaAction(rawValue: button.target) ?? .playPause) : .playPause
        self.runCommandTarget = button.actionType == .runCommand ? button.target : ""
        self.runCommandArguments = button.actionType == .runCommand ? button.arguments : ""
        self.runCommandWorkingDir = button.actionType == .runCommand ? button.workingDir : ""
    }

    var activeTarget: String {
        get {
            switch actionType {
            case .launchApp: return launchAppTarget
            case .openUrl: return openUrlTarget
            case .mediaControl: return mediaAction.rawValue
            case .runCommand: return runCommandTarget
            }
        }
        set {
            switch actionType {
            case .launchApp: launchAppTarget = newValue
            case .openUrl: openUrlTarget = newValue
            case .mediaControl: mediaAction = MediaAction(rawValue: newValue) ?? .playPause
            case .runCommand: runCommandTarget = newValue
            }
        }
    }

    var activeArguments: String {
        get {
            switch actionType {
            case .launchApp: return launchAppArguments
            case .runCommand: return runCommandArguments
            case .openUrl, .mediaControl: return ""
            }
        }
        set {
            switch actionType {
            case .launchApp: launchAppArguments = newValue
            case .runCommand: runCommandArguments = newValue
            case .openUrl, .mediaControl: break
            }
        }
    }

    var activeWorkingDir: String {
        get {
            switch actionType {
            case .launchApp: return launchAppWorkingDir
            case .runCommand: return runCommandWorkingDir
            case .openUrl, .mediaControl: return ""
            }
        }
        set {
            switch actionType {
            case .launchApp: launchAppWorkingDir = newValue
            case .runCommand: runCommandWorkingDir = newValue
            case .openUrl, .mediaControl: break
            }
        }
    }

    func toButtonConfig(id: Int) -> ButtonConfig {
        let trimmedName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let resolvedName = trimmedName.isEmpty ? "Button #\(id)" : trimmedName

        switch actionType {
        case .mediaControl:
            return ButtonConfig(
                id: id,
                name: resolvedName,
                actionType: .mediaControl,
                target: mediaAction.rawValue,
                arguments: "",
                workingDir: ""
            )
        case .openUrl:
            return ButtonConfig(
                id: id,
                name: resolvedName,
                actionType: .openUrl,
                target: openUrlTarget.trimmingCharacters(in: .whitespacesAndNewlines),
                arguments: "",
                workingDir: ""
            )
        case .launchApp:
            return ButtonConfig(
                id: id,
                name: resolvedName,
                actionType: .launchApp,
                target: launchAppTarget.trimmingCharacters(in: .whitespacesAndNewlines),
                arguments: launchAppArguments.trimmingCharacters(in: .whitespacesAndNewlines),
                workingDir: launchAppWorkingDir.trimmingCharacters(in: .whitespacesAndNewlines)
            )
        case .runCommand:
            return ButtonConfig(
                id: id,
                name: resolvedName,
                actionType: .runCommand,
                target: runCommandTarget.trimmingCharacters(in: .whitespacesAndNewlines),
                arguments: runCommandArguments.trimmingCharacters(in: .whitespacesAndNewlines),
                workingDir: runCommandWorkingDir.trimmingCharacters(in: .whitespacesAndNewlines)
            )
        }
    }
}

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
    @Published var isProcessingImage: Bool = false
    @Published var isUploadingBitmap: Bool = false
    @Published var uploadProgress: Double = 0
    @Published var imageStatusMessage: String = ""
    @Published var imageStatusIsError: Bool = false

    // Per-button draft state (preserves unsaved edits across key switches and action type changes)
    @Published var buttonDrafts: [Int: ButtonDraft] = [:]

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
    private var rejectedAutoPorts: Set<String> = []
    private var imageLoadGeneration: UInt64 = 0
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

        let loadResult = configStore.loadConfigWithStatus()
        self.config = loadResult.config

        if loadResult.config.lastSerialPort != "AUTO" && !loadResult.config.lastSerialPort.isEmpty {
            self.selectedPortOption = loadResult.config.lastSerialPort
        } else {
            self.selectedPortOption = "AUTO"
        }

        setupSerialCallbacks()
        rebuildDraftsFromConfig()
        loadInitialBitmap()
        selectButton(0)

        log(.system, "reTerminal Sticky Host Manager initialized (macOS Edition).")
        log(.system, "Listening for 15 buttons via USB Serial CDC (115200 baud).")

        if let warning = loadResult.warning {
            log(.error, warning)
            alertMessage = warning
        }

        if config.showNotifications && isRunningInAppBundle {
            requestNotificationAuthorizationIfBundled()
        }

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

    var currentDraft: ButtonDraft {
        get {
            buttonDrafts[selectedButtonIndex] ?? ButtonDraft(from: selectedButton)
        }
        set {
            buttonDrafts[selectedButtonIndex] = newValue
        }
    }

    var isDraftTargetingAppBundle: Bool {
        guard currentDraft.actionType == .launchApp else { return false }
        let trimmed = currentDraft.launchAppTarget.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.hasSuffix(".app")
    }

    func hasUnsavedChanges(for index: Int) -> Bool {
        guard index >= 0, index < config.buttons.count,
              let draft = buttonDrafts[index] else {
            return false
        }
        return draft.toButtonConfig(id: config.buttons[index].id) != config.buttons[index]
    }

    var hasUnsavedInspectorChanges: Bool {
        hasUnsavedChanges(for: selectedButtonIndex)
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
        if buttonDrafts[index] == nil {
            buttonDrafts[index] = ButtonDraft(from: config.buttons[index])
        }
        selectedButtonIndex = index
        hasAccessibilityPermission = ActionExecutor.hasAccessibilityPermission()
    }

    func saveCurrentButton() {
        guard selectedButtonIndex >= 0, selectedButtonIndex < config.buttons.count else { return }
        let updated = currentDraft.toButtonConfig(id: selectedButton.id)
        config.buttons[selectedButtonIndex] = updated
        buttonDrafts[selectedButtonIndex] = ButtonDraft(from: updated)
        persistConfig()
        log(.config, "Saved Button #\(updated.id) (\(updated.name)) -> \(updated.actionType.rawValue) [\(updated.target)]")
    }

    func discardCurrentButtonDraft() {
        guard selectedButtonIndex >= 0, selectedButtonIndex < config.buttons.count else { return }
        buttonDrafts[selectedButtonIndex] = ButtonDraft(from: config.buttons[selectedButtonIndex])
    }

    func testCurrentButton() {
        let draftConfig = currentDraft.toButtonConfig(id: selectedButton.id)
        executeButtonConfig(draftConfig, source: "Test Launch", bypassDebounce: true)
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
            var draft = currentDraft
            draft.launchAppTarget = url.path
            if draft.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || draft.name.hasPrefix("Button #") {
                draft.name = url.deletingPathExtension().lastPathComponent
            }
            if url.pathExtension == "app" {
                draft.launchAppWorkingDir = ""
            } else if draft.launchAppWorkingDir.isEmpty {
                draft.launchAppWorkingDir = url.deletingLastPathComponent().path
            }
            currentDraft = draft
        }
    }

    func browseForWorkingDirectory() {
        let panel = NSOpenPanel()
        panel.title = "Select Working Directory"
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = false
        let currentDir = currentDraft.activeWorkingDir
        if !currentDir.isEmpty {
            panel.directoryURL = URL(fileURLWithPath: (currentDir as NSString).expandingTildeInPath, isDirectory: true)
        }
        if panel.runModal() == .OK, let url = panel.url {
            var draft = currentDraft
            draft.activeWorkingDir = url.path
            currentDraft = draft
        }
    }

    func importConfigFromPanel() {
        let panel = NSOpenPanel()
        panel.title = "Import streamdeck_config.json"
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        panel.allowedContentTypes = [.json]

        guard panel.runModal() == .OK, let url = panel.url else { return }

        do {
            let imported = try configStore.importConfig(from: url)
            // Cancel any in-flight image dithering so it cannot overwrite the imported config later.
            imageLoadGeneration &+= 1
            isProcessingImage = false

            config = imported
            persistConfig()
            rebuildDraftsFromConfig()
            selectButton(0)
            loadInitialBitmap()
            log(.config, "Imported configuration from \(url.lastPathComponent).")
        } catch {
            let message = "Failed to import configuration: \(error.localizedDescription)"
            log(.error, message)
            alertMessage = message
        }
    }

    func resetDefaults() {
        let preservedPort = config.lastSerialPort
        let preservedTray = config.minimizeToTray
        let preservedStartInMenuBar = config.startInMenuBar
        let preservedNotifications = config.showNotifications
        let preservedUseCustom = config.useCustomImage
        let preservedImagePath = config.customImagePath

        config = AppConfig.macOSDefaults()
        config.lastSerialPort = preservedPort
        config.minimizeToTray = preservedTray
        config.startInMenuBar = preservedStartInMenuBar
        config.showNotifications = preservedNotifications
        config.useCustomImage = preservedUseCustom
        config.customImagePath = preservedImagePath

        persistConfig()
        rebuildDraftsFromConfig()
        selectButton(0)
        log(.config, "All 15 buttons reset to macOS defaults.")
    }

    func setMinimizeToTray(_ enabled: Bool) {
        config.minimizeToTray = enabled
        persistConfig()
    }

    func setStartInMenuBar(_ enabled: Bool) {
        config.startInMenuBar = enabled
        if enabled && !config.minimizeToTray {
            config.minimizeToTray = true
        }
        persistConfig()
    }

    func setShowNotifications(_ enabled: Bool) {
        config.showNotifications = enabled
        persistConfig()
        if enabled {
            requestNotificationAuthorizationIfBundled()
        }
    }

    var isLaunchAtLoginAvailable: Bool {
        isRunningInAppBundle
    }

    var isLaunchAtLoginEnabled: Bool {
        guard isRunningInAppBundle else { return false }
        return SMAppService.mainApp.status == .enabled
    }

    func setLaunchAtLogin(_ enabled: Bool) {
        guard isRunningInAppBundle else {
            log(.system, "Launch at Login requires running the packaged ReTerminalStreamDeck.app bundle.")
            return
        }
        do {
            if enabled {
                try SMAppService.mainApp.register()
                log(.config, "Enabled Launch at Login.")
            } else {
                try SMAppService.mainApp.unregister()
                log(.config, "Disabled Launch at Login.")
            }
            objectWillChange.send()
        } catch {
            let message = "Could not update Launch at Login: \(error.localizedDescription)"
            log(.error, message)
            alertMessage = message
        }
    }

    func triggerButton(at index: Int, source: String = "Menu Bar") {
        guard index >= 0, index < config.buttons.count else { return }
        executeButtonConfig(config.buttons[index], source: source, bypassDebounce: true)
    }

    func requestAccessibilityPermission() {
        hasAccessibilityPermission = ActionExecutor.promptForAccessibilityPermission()
        if hasAccessibilityPermission {
            log(.system, "Accessibility permission is already granted.")
        } else {
            log(.system, "Opened Accessibility permission prompt. Enable ReTerminalStreamDeck in System Settings -> Privacy & Security -> Accessibility.")
        }
    }

    private func rebuildDraftsFromConfig() {
        var drafts: [Int: ButtonDraft] = [:]
        for (index, button) in config.buttons.enumerated() {
            drafts[index] = ButtonDraft(from: button)
        }
        buttonDrafts = drafts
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

                let previousPaths = Set(self.availablePorts.map(\.path))
                let currentPaths = Set(ports.map(\.path))
                if previousPaths != currentPaths {
                    // Device topology changed (plugged/unplugged) — allow retrying previously rejected ports.
                    self.rejectedAutoPorts.removeAll()
                }

                self.availablePorts = ports

                if self.selectedPortOption != "AUTO" && !ports.contains(where: { $0.path == self.selectedPortOption }) {
                    if self.connectedPortPath != self.selectedPortOption {
                        // Keep explicit user choice if disconnected so auto-connect does not jump to another port.
                    }
                }

                if triggerAutoConnect,
                   !self.isConnected,
                   !self.isConnecting,
                   self.config.autoConnectSerial,
                   !self.userManuallyDisconnected {
                    self.autoConnectIfPossible(showAlertIfNone: false)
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
            rejectedAutoPorts.removeAll()
            if selectedPortOption == "AUTO" {
                autoConnectIfPossible(showAlertIfNone: true)
            } else {
                connect(to: selectedPortOption, isAutomatic: false, remainingAutoCandidates: [])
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

    private func autoConnectIfPossible(showAlertIfNone: Bool) {
        guard !isConnecting, !isConnected else { return }

        // Respect explicit manual port selection during automatic polling.
        if selectedPortOption != "AUTO" {
            if availablePorts.contains(where: { $0.path == selectedPortOption }),
               !rejectedAutoPorts.contains(selectedPortOption) {
                connect(to: selectedPortOption, isAutomatic: !showAlertIfNone, remainingAutoCandidates: [])
            } else if showAlertIfNone {
                alertMessage = "Selected serial port (\(selectedPortOption)) is currently unavailable."
            }
            return
        }

        var candidates: [String] = []
        if config.lastSerialPort != "AUTO" && !config.lastSerialPort.isEmpty,
           availablePorts.contains(where: { $0.path == config.lastSerialPort }),
           !rejectedAutoPorts.contains(config.lastSerialPort) {
            candidates.append(config.lastSerialPort)
        }

        for port in availablePorts where port.isLikelyReTerminal {
            if !candidates.contains(port.path) && !rejectedAutoPorts.contains(port.path) {
                candidates.append(port.path)
            }
        }

        if let first = candidates.first {
            let remaining = Array(candidates.dropFirst())
            connect(to: first, isAutomatic: true, remainingAutoCandidates: remaining, showAlertIfAllFail: showAlertIfNone)
        } else if showAlertIfNone {
            alertMessage = "No verified reTerminal Sticky USB serial port found.\nPlug in your reTerminal Sticky with a data-capable USB-C cable and try again."
        }
    }

    private func connect(
        to path: String,
        isAutomatic: Bool,
        remainingAutoCandidates: [String],
        showAlertIfAllFail: Bool = false
    ) {
        guard !isConnecting else { return }
        isConnecting = true

        serialManager.connect(to: path, verifyFirmware: true) { [weak self] result in
            Task { @MainActor in
                guard let self else { return }
                self.isConnecting = false
                switch result {
                case .success(let openedPath):
                    self.connectedPortPath = self.serialManager.currentPortPath
                    self.rejectedAutoPorts.remove(openedPath)
                    self.config.lastSerialPort = openedPath
                    self.persistConfig()
                    self.log(.serial, "Connected and verified reTerminal Sticky on \(openedPath) (115200 baud)")
                case .failure(let error):
                    self.connectedPortPath = self.serialManager.currentPortPath
                    let isTemporaryCooldown: Bool
                    if case SerialPortError.deviceSyncCooldown = error {
                        isTemporaryCooldown = true
                    } else {
                        isTemporaryCooldown = false
                    }
                    if isAutomatic {
                        if !isTemporaryCooldown {
                            self.rejectedAutoPorts.insert(path)
                        }
                        self.log(.serial, "Skipped \(URL(fileURLWithPath: path).lastPathComponent): \(error.localizedDescription)")
                        if let nextCandidate = remainingAutoCandidates.first {
                            self.connect(
                                to: nextCandidate,
                                isAutomatic: true,
                                remainingAutoCandidates: Array(remainingAutoCandidates.dropFirst()),
                                showAlertIfAllFail: showAlertIfAllFail
                            )
                        } else if showAlertIfAllFail {
                            self.alertMessage = isTemporaryCooldown
                                ? error.localizedDescription
                                : "No connected serial device responded as reTerminal Sticky Stream Deck firmware."
                        }
                    } else {
                        self.log(.error, error.localizedDescription)
                        self.alertMessage = error.localizedDescription
                    }
                }
            }
        }
    }

    private func setupSerialCallbacks() {
        serialManager.onConnectionChanged = { [weak self] _ in
            Task { @MainActor in
                guard let self else { return }
                self.connectedPortPath = self.serialManager.currentPortPath
                if self.connectedPortPath == nil {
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
                case .firmwareHelpBanner(let banner):
                    self.log(.hardware, banner)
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
        if config.useCustomImage,
           let customURL = configStore.findCustomImageURL(configuredPath: config.customImagePath, useCustomImage: true),
           let loaded = try? EpdBitmapEngine.loadAndDitherImage(from: customURL) {
            applyMasterBitmap(loaded, persistAsCustom: false)
            log(.system, "Loaded custom 800x480 E-Paper UI from \(customURL.lastPathComponent)")
            return
        }

        if let headerURL = configStore.findDefaultBitmapHeaderURL(),
           let loaded = try? EpdBitmapEngine.loadBitmapFromHeader(at: headerURL) {
            applyMasterBitmap(loaded, persistAsCustom: false)
            log(.system, "Loaded factory 800x480 E-Paper UI from \(headerURL.lastPathComponent)")
            return
        }

        log(.system, "No StreamDeck_Bitmap.h found; using default key placeholders.")
    }

    func chooseCustomEpdImage() {
        guard !isUploadingBitmap else { return }

        let panel = NSOpenPanel()
        panel.title = "Select 800x480 Image for E-Paper Display"
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        panel.allowedContentTypes = [.png, .jpeg, .bmp, .tiff, .heic, .gif]

        guard panel.runModal() == .OK, let url = panel.url else { return }

        imageLoadGeneration &+= 1
        let expectedGeneration = imageLoadGeneration
        isProcessingImage = true
        imageStatusMessage = "Processing and dithering \(url.lastPathComponent)..."
        imageStatusIsError = false

        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            do {
                let dithered = try EpdBitmapEngine.loadAndDitherImage(from: url)
                Task { @MainActor in
                    guard let self, self.imageLoadGeneration == expectedGeneration else { return }
                    self.isProcessingImage = false
                    self.applyMasterBitmap(dithered, persistAsCustom: true)
                    self.imageStatusMessage = "Loaded and dithered: \(url.lastPathComponent)"
                    self.imageStatusIsError = false
                    self.log(.config, "Loaded and dithered custom 800x480 image: \(url.lastPathComponent)")
                }
            } catch {
                Task { @MainActor in
                    guard let self, self.imageLoadGeneration == expectedGeneration else { return }
                    self.isProcessingImage = false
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
        guard !isUploadingBitmap && !isProcessingImage else { return }

        isUploadingBitmap = true
        uploadProgress = 0
        imageStatusMessage = "Preparing 48KB 1-bit E-Paper buffer..."
        imageStatusIsError = false

        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let encodedBytes = EpdBitmapEngine.convertToEpd1BitBytes(from: masterBitmap)
            Task { @MainActor in
                guard let self else { return }
                guard let epdBytes = encodedBytes else {
                    self.isUploadingBitmap = false
                    self.imageStatusMessage = "Failed to encode 1-bit E-Paper buffer."
                    self.imageStatusIsError = true
                    return
                }

                self.imageStatusMessage = "Streaming 48KB bitmap to reTerminal Sticky..."
                self.serialManager.uploadBitmap(
                    epdBytes,
                    onProgress: { [weak self] progress in
                        Task { @MainActor in
                            guard let self else { return }
                            self.uploadProgress = progress
                            let pct = Int((progress * 100).rounded())
                            self.imageStatusMessage = "Uploading... \(pct)%"
                        }
                    },
                    completion: { [weak self] result in
                        Task { @MainActor in
                            guard let self else { return }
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
    }

    func saveBitmapHeaderWithPanel() {
        guard let masterBitmap, !isProcessingImage else { return }

        let panel = NSSavePanel()
        panel.title = "Save Arduino Header (StreamDeck_Bitmap.h)"
        panel.nameFieldStringValue = "StreamDeck_Bitmap.h"
        panel.directoryURL = configStore.suggestedHeaderExportDirectoryURL()

        guard panel.runModal() == .OK, let destination = panel.url else { return }

        if configStore.isInsideApplicationBundle(destination) {
            let message = "Cannot save inside the signed application bundle. Choose your Arduino firmware folder or Documents instead."
            imageStatusMessage = message
            imageStatusIsError = true
            log(.error, message)
            return
        }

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
        guard let masterBitmap, !isProcessingImage else { return }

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
        guard !isUploadingBitmap else { return }

        imageLoadGeneration &+= 1
        isProcessingImage = false

        guard let headerURL = configStore.findDefaultBitmapHeaderURL() else {
            imageStatusMessage = "Default StreamDeck_Bitmap.h was not found."
            imageStatusIsError = true
            return
        }

        do {
            let defaultImage = try EpdBitmapEngine.loadBitmapFromHeader(at: headerURL)
            applyMasterBitmap(defaultImage, persistAsCustom: false)
            config.useCustomImage = false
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
                config.useCustomImage = true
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
        UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound]) { [weak self] granted, error in
            Task { @MainActor in
                guard let self else { return }
                if let error {
                    self.log(.error, "Notification authorization failed: \(error.localizedDescription)")
                } else if !granted {
                    self.log(.system, "Desktop notifications were denied. Enable them in System Settings -> Notifications.")
                }
            }
        }
    }

    private func postNotification(title: String, body: String) {
        guard isRunningInAppBundle else { return }
        let content = UNMutableNotificationContent()
        content.title = title
        content.body = body
        let request = UNNotificationRequest(identifier: UUID().uuidString, content: content, trigger: nil)
        UNUserNotificationCenter.current().add(request) { [weak self] error in
            if let error {
                Task { @MainActor in
                    self?.log(.error, "Notification delivery failed: \(error.localizedDescription)")
                }
            }
        }
    }
}
