import AppKit
import StreamDeckCore
import SwiftUI
import UserNotifications

@main
@MainActor
struct ReTerminalStreamDeckLauncher {
    static func main() {
        let app = NSApplication.shared
        let delegate = AppDelegate()
        app.delegate = delegate
        withExtendedLifetime(delegate) {
            app.run()
        }
    }
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, NSWindowDelegate, NSMenuDelegate, UNUserNotificationCenterDelegate {
    private var mainWindow: NSWindow?
    private var statusItem: NSStatusItem?
    private var statusHeaderItem: NSMenuItem?
    private var connectToggleItem: NSMenuItem?
    private var windowToggleItem: NSMenuItem?
    private var triggerButtonsMenu: NSMenu?
    private var minimizeToTrayItem: NSMenuItem?
    private var startInMenuBarItem: NSMenuItem?
    private var launchAtLoginItem: NSMenuItem?
    private var appIconImage: NSImage?
    private var viewModel: StreamDeckViewModel?

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.appearance = NSAppearance(named: .darkAqua)
        self.appIconImage = loadApplicationIcon()
        if let appIconImage {
            NSApp.applicationIconImage = appIconImage
        }

        if Bundle.main.bundleURL.pathExtension == "app" && Bundle.main.bundleIdentifier != nil {
            UNUserNotificationCenter.current().delegate = self
        }

        let vm = StreamDeckViewModel()
        self.viewModel = vm

        setupMainMenu()
        setupStatusBarItem()
        setupMainWindow(viewModel: vm)

        if vm.config.startInMenuBar {
            hideMainWindowToMenuBar(logMessage: "Started silently in macOS menu bar background mode.")
        } else {
            showMainWindow()
        }
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        false
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        showMainWindow()
        return true
    }

    func applicationWillTerminate(_ notification: Notification) {
        viewModel?.shutdown()
    }

    // MARK: - UNUserNotificationCenterDelegate

    nonisolated func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        willPresent notification: UNNotification,
        withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void
    ) {
        completionHandler([.banner, .sound])
    }

    // MARK: - NSWindowDelegate

    func windowShouldClose(_ sender: NSWindow) -> Bool {
        if viewModel?.config.minimizeToTray == true {
            hideMainWindowToMenuBar(logMessage: "Running in background in the macOS menu bar. Stream Deck buttons remain active.")
            return false
        }
        NSApp.terminate(nil)
        return true
    }

    // MARK: - Window, App Icon & Menu Setup

    private func loadApplicationIcon() -> NSImage? {
        var candidates: [URL] = []
        if let icns = Bundle.main.url(forResource: "AppIcon", withExtension: "icns") {
            candidates.append(icns)
        }
        if let png = Bundle.main.url(forResource: "AppIcon", withExtension: "png") {
            candidates.append(png)
        }

        let cwd = URL(fileURLWithPath: FileManager.default.currentDirectoryPath, isDirectory: true)
        candidates.append(contentsOf: [
            cwd.appendingPathComponent("Resources/AppIcon.icns"),
            cwd.appendingPathComponent("Resources/AppIcon.png"),
            cwd.appendingPathComponent("macos_app/Resources/AppIcon.icns"),
            cwd.appendingPathComponent("macos_app/Resources/AppIcon.png")
        ])

        for url in candidates where FileManager.default.fileExists(atPath: url.path) {
            if let image = NSImage(contentsOf: url) {
                return image
            }
        }
        return nil
    }

    /// Draws a crisp 18x18pt monochrome vector Stream Deck keypad icon for the macOS menu bar.
    /// Marked as a template image so macOS adapts automatically to light/dark menu bars.
    private func makeMenuBarTemplateIcon() -> NSImage {
        let size = NSSize(width: 18, height: 18)
        let image = NSImage(size: size, flipped: false) { _ in
            NSColor.black.setStroke()
            NSColor.black.setFill()

            let frameRect = NSRect(x: 1.5, y: 2.5, width: 15.0, height: 13.0)
            let framePath = NSBezierPath(roundedRect: frameRect, xRadius: 3.0, yRadius: 3.0)
            framePath.lineWidth = 1.4
            framePath.stroke()

            // 3x4 compact tactile key dots inside the bezel
            let cols = 4
            let rows = 3
            let cellW: CGFloat = 2.2
            let cellH: CGFloat = 2.0
            let gapX: CGFloat = 1.1
            let gapY: CGFloat = 1.2
            let totalW = CGFloat(cols) * cellW + CGFloat(cols - 1) * gapX
            let totalH = CGFloat(rows) * cellH + CGFloat(rows - 1) * gapY
            let startX = frameRect.midX - totalW / 2.0
            let startY = frameRect.midY - totalH / 2.0

            for r in 0..<rows {
                for c in 0..<cols {
                    let rect = NSRect(
                        x: startX + CGFloat(c) * (cellW + gapX),
                        y: startY + CGFloat(r) * (cellH + gapY),
                        width: cellW,
                        height: cellH
                    )
                    NSBezierPath(roundedRect: rect, xRadius: 0.6, yRadius: 0.6).fill()
                }
            }
            return true
        }
        image.isTemplate = true
        return image
    }

    private func setupMainWindow(viewModel: StreamDeckViewModel) {
        let contentView = MainView(viewModel: viewModel)
        let hostingView = NSHostingView(rootView: contentView)

        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 1220, height: 800),
            styleMask: [.titled, .closable, .miniaturizable, .resizable],
            backing: .buffered,
            defer: false
        )
        window.title = "reTerminal Sticky — Stream Deck Host (macOS)"
        window.minSize = NSSize(width: 1080, height: 700)
        window.appearance = NSAppearance(named: .darkAqua)
        window.backgroundColor = NSColor(red: 9 / 255, green: 18 / 255, blue: 23 / 255, alpha: 1)
        window.contentView = hostingView
        window.delegate = self
        window.isReleasedWhenClosed = false
        window.center()

        self.mainWindow = window
    }

    private func setupStatusBarItem() {
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        if let button = item.button {
            button.image = makeMenuBarTemplateIcon()
            button.imagePosition = .imageOnly
            button.toolTip = "reTerminal Sticky Stream Deck"
        }

        let menu = NSMenu()
        menu.delegate = self

        let statusHeader = NSMenuItem(title: "Status: Disconnected", action: nil, keyEquivalent: "")
        statusHeader.isEnabled = false
        menu.addItem(statusHeader)
        self.statusHeaderItem = statusHeader

        let connectToggle = NSMenuItem(title: "Connect", action: #selector(handleToggleConnection), keyEquivalent: "")
        connectToggle.target = self
        menu.addItem(connectToggle)
        self.connectToggleItem = connectToggle

        menu.addItem(.separator())

        let windowToggle = NSMenuItem(title: "Open Manager", action: #selector(handleToggleWindow), keyEquivalent: "o")
        windowToggle.target = self
        menu.addItem(windowToggle)
        self.windowToggleItem = windowToggle

        let imageItem = NSMenuItem(title: "Customize 800×480 Image...", action: #selector(handleOpenImageManager), keyEquivalent: "")
        imageItem.target = self
        menu.addItem(imageItem)

        let triggerParent = NSMenuItem(title: "Trigger Button", action: nil, keyEquivalent: "")
        let triggerSubmenu = NSMenu(title: "Trigger Button")
        triggerParent.submenu = triggerSubmenu
        menu.addItem(triggerParent)
        self.triggerButtonsMenu = triggerSubmenu

        menu.addItem(.separator())

        let refreshItem = NSMenuItem(title: "Refresh E-Paper", action: #selector(handleRefreshEpd), keyEquivalent: "")
        refreshItem.target = self
        menu.addItem(refreshItem)

        let fastRefreshItem = NSMenuItem(title: "Fast Refresh", action: #selector(handleFastRefresh), keyEquivalent: "")
        fastRefreshItem.target = self
        menu.addItem(fastRefreshItem)

        let beepItem = NSMenuItem(title: "Test Buzzer", action: #selector(handleBeep), keyEquivalent: "")
        beepItem.target = self
        menu.addItem(beepItem)

        menu.addItem(.separator())

        let minimizeItem = NSMenuItem(title: "Run in Menu Bar on Close", action: #selector(handleToggleMinimizeToTray), keyEquivalent: "")
        minimizeItem.target = self
        menu.addItem(minimizeItem)
        self.minimizeToTrayItem = minimizeItem

        let startHiddenItem = NSMenuItem(title: "Start Hidden in Menu Bar", action: #selector(handleToggleStartInMenuBar), keyEquivalent: "")
        startHiddenItem.target = self
        menu.addItem(startHiddenItem)
        self.startInMenuBarItem = startHiddenItem

        let loginItem = NSMenuItem(title: "Launch at Login", action: #selector(handleToggleLaunchAtLogin), keyEquivalent: "")
        loginItem.target = self
        menu.addItem(loginItem)
        self.launchAtLoginItem = loginItem

        menu.addItem(.separator())

        let quitItem = NSMenuItem(title: "Quit reTerminal Sticky", action: #selector(handleQuit), keyEquivalent: "q")
        quitItem.target = self
        menu.addItem(quitItem)

        item.menu = menu
        self.statusItem = item
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        guard menu === statusItem?.menu, let vm = viewModel else { return }

        if let portName = vm.connectedPortShortName {
            statusHeaderItem?.title = "● Connected: \(portName)"
            connectToggleItem?.title = "Disconnect"
            connectToggleItem?.isEnabled = true
            statusItem?.button?.toolTip = "reTerminal Sticky — Connected (\(portName))"
        } else if vm.isConnecting {
            statusHeaderItem?.title = "◌ Verifying connection..."
            connectToggleItem?.title = "Connect"
            connectToggleItem?.isEnabled = false
            statusItem?.button?.toolTip = "reTerminal Sticky — Connecting..."
        } else {
            statusHeaderItem?.title = "○ Disconnected"
            connectToggleItem?.title = "Connect"
            connectToggleItem?.isEnabled = true
            statusItem?.button?.toolTip = "reTerminal Sticky — Disconnected"
        }

        let isWindowVisible = mainWindow?.isVisible == true
        windowToggleItem?.title = isWindowVisible ? "Hide to Menu Bar" : "Open Manager"

        minimizeToTrayItem?.state = vm.config.minimizeToTray ? .on : .off
        startInMenuBarItem?.state = vm.config.startInMenuBar ? .on : .off
        launchAtLoginItem?.state = vm.isLaunchAtLoginEnabled ? .on : .off
        launchAtLoginItem?.isEnabled = vm.isLaunchAtLoginAvailable
        if !vm.isLaunchAtLoginAvailable {
            launchAtLoginItem?.toolTip = "Available when running the packaged ReTerminalStreamDeck.app bundle."
        } else {
            launchAtLoginItem?.toolTip = nil
        }

        if let triggerButtonsMenu {
            triggerButtonsMenu.removeAllItems()
            for (index, btn) in vm.config.buttons.enumerated() {
                let title = String(format: "#%02d  %@ (%@)", btn.id, btn.name, btn.actionType.badgeTitle)
                let btnItem = NSMenuItem(title: title, action: #selector(handleTriggerMenuButton(_:)), keyEquivalent: "")
                btnItem.target = self
                btnItem.tag = index
                triggerButtonsMenu.addItem(btnItem)
            }
        }
    }

    private func setupMainMenu() {
        let mainMenu = NSMenu()

        // App Menu
        let appMenuItem = NSMenuItem()
        let appMenu = NSMenu(title: "ReTerminalStreamDeck")
        appMenu.addItem(withTitle: "Hide reTerminal Sticky", action: #selector(NSApplication.hide(_:)), keyEquivalent: "h")
        let hideOthers = appMenu.addItem(withTitle: "Hide Others", action: #selector(NSApplication.hideOtherApplications(_:)), keyEquivalent: "h")
        hideOthers.keyEquivalentModifierMask = [.command, .option]
        appMenu.addItem(withTitle: "Show All", action: #selector(NSApplication.unhideAllApplications(_:)), keyEquivalent: "")
        appMenu.addItem(.separator())
        appMenu.addItem(withTitle: "Quit reTerminal Sticky", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        appMenuItem.submenu = appMenu
        mainMenu.addItem(appMenuItem)

        // Edit Menu (enables Cmd+C/V/X/A/Z inside TextFields)
        let editMenuItem = NSMenuItem()
        let editMenu = NSMenu(title: "Edit")
        editMenu.addItem(withTitle: "Undo", action: Selector(("undo:")), keyEquivalent: "z")
        editMenu.addItem(withTitle: "Redo", action: Selector(("redo:")), keyEquivalent: "Z")
        editMenu.addItem(.separator())
        editMenu.addItem(withTitle: "Cut", action: #selector(NSText.cut(_:)), keyEquivalent: "x")
        editMenu.addItem(withTitle: "Copy", action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        editMenu.addItem(withTitle: "Paste", action: #selector(NSText.paste(_:)), keyEquivalent: "v")
        editMenu.addItem(withTitle: "Select All", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")
        editMenuItem.submenu = editMenu
        mainMenu.addItem(editMenuItem)

        // Window Menu
        let windowMenuItem = NSMenuItem()
        let windowMenu = NSMenu(title: "Window")
        windowMenu.addItem(withTitle: "Close Window", action: #selector(NSWindow.performClose(_:)), keyEquivalent: "w")
        windowMenu.addItem(withTitle: "Minimize", action: #selector(NSWindow.performMiniaturize(_:)), keyEquivalent: "m")
        windowMenuItem.submenu = windowMenu
        mainMenu.addItem(windowMenuItem)

        NSApp.mainMenu = mainMenu
    }

    // MARK: - Window Visibility & Background Policy

    private func showMainWindow() {
        NSApp.setActivationPolicy(.regular)
        if let appIconImage {
            NSApp.applicationIconImage = appIconImage
        }
        mainWindow?.orderFrontRegardless()
        mainWindow?.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    private func hideMainWindowToMenuBar(logMessage: String? = nil) {
        mainWindow?.orderOut(nil)
        NSApp.setActivationPolicy(.accessory)
        if let logMessage {
            viewModel?.log(.system, logMessage)
        }
    }

    // MARK: - Menu Bar Actions

    @objc private func handleToggleWindow() {
        if mainWindow?.isVisible == true {
            hideMainWindowToMenuBar(logMessage: "Hidden to macOS menu bar.")
        } else {
            showMainWindow()
        }
    }

    @objc private func handleToggleConnection() {
        viewModel?.toggleSerialConnection()
    }

    @objc private func handleOpenImageManager() {
        showMainWindow()
        viewModel?.isImageManagerPresented = true
    }

    @objc private func handleTriggerMenuButton(_ sender: NSMenuItem) {
        viewModel?.triggerButton(at: sender.tag, source: "Menu Bar")
    }

    @objc private func handleRefreshEpd() {
        viewModel?.sendHardwareCommand(.refresh)
    }

    @objc private func handleFastRefresh() {
        viewModel?.sendHardwareCommand(.fastRefresh)
    }

    @objc private func handleBeep() {
        viewModel?.sendHardwareCommand(.beep)
    }

    @objc private func handleToggleMinimizeToTray() {
        guard let vm = viewModel else { return }
        vm.setMinimizeToTray(!vm.config.minimizeToTray)
    }

    @objc private func handleToggleStartInMenuBar() {
        guard let vm = viewModel else { return }
        vm.setStartInMenuBar(!vm.config.startInMenuBar)
    }

    @objc private func handleToggleLaunchAtLogin() {
        guard let vm = viewModel else { return }
        vm.setLaunchAtLogin(!vm.isLaunchAtLoginEnabled)
    }

    @objc private func handleQuit() {
        NSApp.terminate(nil)
    }
}
