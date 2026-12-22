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
    private var viewModel: StreamDeckViewModel?

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.regular)
        NSApp.appearance = NSAppearance(named: .darkAqua)

        if Bundle.main.bundleURL.pathExtension == "app" && Bundle.main.bundleIdentifier != nil {
            UNUserNotificationCenter.current().delegate = self
        }

        let vm = StreamDeckViewModel()
        self.viewModel = vm

        setupMainMenu()
        setupStatusBarItem()
        setupMainWindow(viewModel: vm)

        NSApp.activate(ignoringOtherApps: true)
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
            sender.orderOut(nil)
            viewModel?.log(.system, "Minimized to macOS menu bar. Stream Deck buttons remain active.")
            return false
        }
        NSApp.terminate(nil)
        return true
    }

    // MARK: - Window & Menu Setup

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
        window.makeKeyAndOrderFront(nil)

        self.mainWindow = window
    }

    private func setupStatusBarItem() {
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        if let button = item.button {
            if let icon = NSImage(systemSymbolName: "square.grid.3x3.fill", accessibilityDescription: "reTerminal Sticky") {
                icon.isTemplate = true
                button.image = icon
            } else {
                button.title = "SD"
            }
            button.toolTip = "reTerminal Sticky Stream Deck"
        }

        let menu = NSMenu()
        menu.delegate = self

        let statusHeader = NSMenuItem(title: "Status: Disconnected", action: nil, keyEquivalent: "")
        statusHeader.isEnabled = false
        menu.addItem(statusHeader)
        self.statusHeaderItem = statusHeader

        menu.addItem(.separator())

        let openItem = NSMenuItem(title: "Open Manager", action: #selector(handleOpenManager), keyEquivalent: "o")
        openItem.target = self
        menu.addItem(openItem)

        let imageItem = NSMenuItem(title: "Customize 800×480 Image...", action: #selector(handleOpenImageManager), keyEquivalent: "")
        imageItem.target = self
        menu.addItem(imageItem)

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

        let quitItem = NSMenuItem(title: "Quit reTerminal Sticky", action: #selector(handleQuit), keyEquivalent: "q")
        quitItem.target = self
        menu.addItem(quitItem)

        item.menu = menu
        self.statusItem = item
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        if let portName = viewModel?.connectedPortShortName {
            statusHeaderItem?.title = "Status: Connected (\(portName))"
        } else {
            statusHeaderItem?.title = "Status: Disconnected"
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

    // MARK: - Actions

    private func showMainWindow() {
        mainWindow?.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    @objc private func handleOpenManager() {
        showMainWindow()
    }

    @objc private func handleOpenImageManager() {
        showMainWindow()
        viewModel?.isImageManagerPresented = true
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

    @objc private func handleQuit() {
        NSApp.terminate(nil)
    }
}
