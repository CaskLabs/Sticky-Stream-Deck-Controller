import StreamDeckCore
import SwiftUI

struct MainView: View {
    @ObservedObject var viewModel: StreamDeckViewModel

    private static let timeFormatter: DateFormatter = {
        let df = DateFormatter()
        df.dateFormat = "HH:mm:ss"
        return df
    }()

    var body: some View {
        VStack(spacing: 0) {
            headerToolbar
            Divider().overlay(SeeedTheme.borderSubtle)

            HStack(spacing: 0) {
                keypadGridPanel
                Divider().overlay(SeeedTheme.borderSubtle)
                ButtonInspectorView(viewModel: viewModel)
                    .frame(width: 390)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)

            Divider().overlay(SeeedTheme.borderSubtle)
            activityConsole
                .frame(height: 148)
        }
        .background(SeeedTheme.bgWindow)
        .preferredColorScheme(.dark)
        .sheet(isPresented: $viewModel.isImageManagerPresented) {
            EpdImageManagerView(viewModel: viewModel)
        }
        .confirmationDialog(
            "Reset all 15 buttons to macOS defaults?",
            isPresented: $viewModel.showResetConfirmation,
            titleVisibility: .visible
        ) {
            Button("Reset Defaults", role: .destructive) {
                viewModel.resetDefaults()
            }
            Button("Cancel", role: .cancel) {}
        }
        .alert(
            "reTerminal Sticky",
            isPresented: Binding(
                get: { viewModel.alertMessage != nil },
                set: { if !$0 { viewModel.alertMessage = nil } }
            )
        ) {
            Button("OK", role: .cancel) {
                viewModel.alertMessage = nil
            }
        } message: {
            Text(viewModel.alertMessage ?? "")
        }
    }

    // MARK: - Top Header Toolbar

    private var headerToolbar: some View {
        HStack(spacing: 10) {
            VStack(alignment: .leading, spacing: 2) {
                Text("reTerminal Sticky")
                    .font(.system(size: 17, weight: .bold))
                    .foregroundColor(SeeedTheme.textPrimary)
                    .lineLimit(1)
                Text("Seeed Studio Stream Deck • 15-Key USB Controller")
                    .font(.system(size: 11))
                    .foregroundColor(SeeedTheme.textSecondary)
                    .lineLimit(1)
            }
            .fixedSize(horizontal: true, vertical: false)

            Spacer(minLength: 8)

            // Connection Status Indicator
            HStack(spacing: 6) {
                Circle()
                    .fill(viewModel.isConnected ? SeeedTheme.seeedGreen : (viewModel.isConnecting ? SeeedTheme.accentAmber : SeeedTheme.textMuted))
                    .frame(width: 8, height: 8)
                Text(connectionStatusText)
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundColor(viewModel.isConnected ? SeeedTheme.seeedGreen : SeeedTheme.textSecondary)
                    .lineLimit(1)
            }
            .fixedSize(horizontal: true, vertical: false)

            // Serial Port Picker
            HStack(spacing: 4) {
                Picker("", selection: $viewModel.selectedPortOption) {
                    Text("AUTO").tag("AUTO")
                    ForEach(viewModel.availablePorts) { port in
                        Text(port.displayName).tag(port.path)
                    }
                    if viewModel.selectedPortOption != "AUTO",
                       !viewModel.availablePorts.contains(where: { $0.path == viewModel.selectedPortOption }) {
                        Text("\(URL(fileURLWithPath: viewModel.selectedPortOption).lastPathComponent) (Offline)")
                            .tag(viewModel.selectedPortOption)
                    }
                }
                .labelsHidden()
                .pickerStyle(.menu)
                .frame(width: 130)
                .padding(.horizontal, 6)
                .padding(.vertical, 3)
                .background(SeeedTheme.bgInput)
                .overlay(
                    RoundedRectangle(cornerRadius: 6)
                        .stroke(SeeedTheme.borderInput, lineWidth: 1)
                )
                .clipShape(RoundedRectangle(cornerRadius: 6))

                Button {
                    viewModel.refreshSerialPorts(triggerAutoConnect: false)
                } label: {
                    Image(systemName: "arrow.clockwise")
                }
                .buttonStyle(SeeedButtonStyle(variant: .ghost, compact: true))
                .help("Rescan USB serial ports")
            }

            Button(viewModel.isConnected ? "Disconnect" : "Connect") {
                viewModel.toggleSerialConnection()
            }
            .buttonStyle(SeeedButtonStyle(variant: viewModel.isConnected ? .danger : .primary))
            .fixedSize(horizontal: true, vertical: false)
            .disabled(viewModel.isConnecting)

            Button {
                viewModel.isImageManagerPresented = true
            } label: {
                Label("800×480 E-Paper Image", systemImage: "photo")
            }
            .buttonStyle(SeeedButtonStyle(variant: .primary))
            .fixedSize(horizontal: true, vertical: false)

            HStack(spacing: 6) {
                Button {
                    viewModel.sendHardwareCommand(.refresh)
                } label: {
                    Label("Refresh", systemImage: "arrow.triangle.2.circlepath")
                }
                .buttonStyle(SeeedButtonStyle(variant: .secondary, compact: true))
                .fixedSize(horizontal: true, vertical: false)
                .help("Full E-Paper refresh (redraws flash firmware bitmap)")

                Button {
                    viewModel.sendHardwareCommand(.fastRefresh)
                } label: {
                    Label("Fast", systemImage: "bolt.fill")
                }
                .buttonStyle(SeeedButtonStyle(variant: .secondary, compact: true))
                .fixedSize(horizontal: true, vertical: false)
                .help("Fast partial E-Paper refresh (redraws flash firmware bitmap)")

                Button {
                    viewModel.sendHardwareCommand(.beep)
                } label: {
                    Label("Buzzer", systemImage: "bell.fill")
                }
                .buttonStyle(SeeedButtonStyle(variant: .secondary, compact: true))
                .fixedSize(horizontal: true, vertical: false)
                .help("Play test tone on reTerminal buzzer")
            }
        }
        .padding(.horizontal, 18)
        .padding(.vertical, 14)
        .background(SeeedTheme.bgHeader)
    }

    private var connectionStatusText: String {
        if let port = viewModel.connectedPortShortName {
            return "Connected: \(port)"
        }
        if viewModel.isConnecting {
            return "Verifying..."
        }
        return "Disconnected"
    }

    // MARK: - 3x5 Keypad Grid

    private var keypadGridPanel: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("HARDWARE KEYPAD (Select key to configure)")
                .font(.system(size: 11, weight: .bold))
                .foregroundColor(SeeedTheme.textSecondary)

            Grid(horizontalSpacing: 10, verticalSpacing: 10) {
                ForEach(0..<3, id: \.self) { row in
                    GridRow {
                        ForEach(0..<5, id: \.self) { col in
                            let index = row * 5 + col
                            if index < viewModel.config.buttons.count {
                                KeyTileView(
                                    index: index,
                                    button: viewModel.config.buttons[index],
                                    thumbnail: viewModel.buttonThumbnails[index],
                                    isSelected: viewModel.selectedButtonIndex == index,
                                    hasUnsavedChanges: viewModel.hasUnsavedChanges(for: index)
                                ) {
                                    viewModel.selectButton(index)
                                }
                            }
                        }
                    }
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .padding(18)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(SeeedTheme.bgWindow)
    }

    // MARK: - Bottom Activity Console

    private var activityConsole: some View {
        VStack(spacing: 8) {
            HStack(spacing: 14) {
                Text("ACTIVITY CONSOLE")
                    .font(.system(size: 11, weight: .bold))
                    .foregroundColor(SeeedTheme.textSecondary)

                Toggle(
                    "Run in menu bar on close",
                    isOn: Binding(
                        get: { viewModel.config.minimizeToTray },
                        set: { viewModel.setMinimizeToTray($0) }
                    )
                )
                .toggleStyle(.checkbox)
                .font(.system(size: 11))
                .foregroundColor(SeeedTheme.textSecondary)

                Toggle(
                    "Start hidden in menu bar",
                    isOn: Binding(
                        get: { viewModel.config.startInMenuBar },
                        set: { viewModel.setStartInMenuBar($0) }
                    )
                )
                .toggleStyle(.checkbox)
                .font(.system(size: 11))
                .foregroundColor(SeeedTheme.textSecondary)

                Toggle(
                    "Desktop notifications",
                    isOn: Binding(
                        get: { viewModel.config.showNotifications },
                        set: { viewModel.setShowNotifications($0) }
                    )
                )
                .toggleStyle(.checkbox)
                .font(.system(size: 11))
                .foregroundColor(SeeedTheme.textSecondary)

                Spacer()

                Button("Import Config...") {
                    viewModel.importConfigFromPanel()
                }
                .buttonStyle(SeeedButtonStyle(variant: .ghost, compact: true))

                Button("Clear") {
                    viewModel.clearLogs()
                }
                .buttonStyle(SeeedButtonStyle(variant: .ghost, compact: true))

                Button("Reset Defaults") {
                    viewModel.showResetConfirmation = true
                }
                .buttonStyle(SeeedButtonStyle(variant: .ghost, compact: true))
            }

            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 3) {
                        ForEach(viewModel.logs) { entry in
                            HStack(alignment: .firstTextBaseline, spacing: 6) {
                                Text("[\(Self.timeFormatter.string(from: entry.timestamp))]")
                                    .foregroundColor(SeeedTheme.textMuted)
                                Text("[\(entry.category.rawValue)]")
                                    .foregroundColor(color(for: entry.category))
                                    .fontWeight(.semibold)
                                Text(entry.message)
                                    .foregroundColor(SeeedTheme.textPrimary)
                                    .textSelection(.enabled)
                            }
                            .font(.system(size: 11, design: .monospaced))
                            .id(entry.id)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(8)
                }
                .background(SeeedTheme.bgWindow)
                .clipShape(RoundedRectangle(cornerRadius: 6))
                .overlay(
                    RoundedRectangle(cornerRadius: 6)
                        .stroke(SeeedTheme.borderSubtle, lineWidth: 1)
                )
                .onChange(of: viewModel.logs.last?.id) { lastID in
                    if let lastID {
                        proxy.scrollTo(lastID, anchor: .bottom)
                    }
                }
            }
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 10)
        .background(SeeedTheme.bgHeader)
    }

    private func color(for category: LogCategory) -> Color {
        switch category {
        case .action: return SeeedTheme.seeedGreen
        case .serial: return SeeedTheme.accentSky
        case .hardware: return SeeedTheme.accentPurple
        case .error: return SeeedTheme.accentRose
        case .command: return SeeedTheme.accentAmber
        case .config, .system: return SeeedTheme.textSecondary
        }
    }
}

// MARK: - Shared Seeed Studio Control Styles

struct SeeedButtonStyle: ButtonStyle {
    enum Variant {
        case primary
        case secondary
        case danger
        case ghost
    }

    let variant: Variant
    var compact: Bool = false

    @Environment(\.isEnabled) private var isEnabled

    func makeBody(configuration: Configuration) -> some View {
        let colors = palette(pressed: configuration.isPressed)
        return configuration.label
            .lineLimit(1)
            .font(.system(size: compact ? 11.5 : 12.5, weight: .semibold))
            .foregroundColor(colors.fg)
            .padding(.horizontal, compact ? 10 : 14)
            .padding(.vertical, compact ? 6 : 8)
            .background(
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .fill(colors.bg)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .stroke(colors.border, lineWidth: 1)
            )
            .opacity(isEnabled ? 1.0 : 0.45)
    }

    private func palette(pressed: Bool) -> (bg: Color, fg: Color, border: Color) {
        switch variant {
        case .primary:
            let bg = pressed ? SeeedTheme.seeedGreen.opacity(0.82) : SeeedTheme.seeedGreen
            return (bg, SeeedTheme.deepInk, bg)
        case .secondary:
            let bg = pressed ? SeeedTheme.seeedBlue.opacity(0.8) : SeeedTheme.seeedBlue
            return (bg, .white, Color(red: 0 / 255, green: 85 / 255, blue: 108 / 255))
        case .danger:
            let bg = pressed ? Color(red: 153 / 255, green: 27 / 255, blue: 27 / 255) : Color(red: 220 / 255, green: 38 / 255, blue: 38 / 255)
            return (bg, .white, bg)
        case .ghost:
            let bg = pressed ? SeeedTheme.bgInput : Color(red: 14 / 255, green: 30 / 255, blue: 38 / 255)
            return (bg, SeeedTheme.textSecondary, SeeedTheme.borderCard)
        }
    }
}

struct SeeedTextFieldStyle: TextFieldStyle {
    func _body(configuration: TextField<Self._Label>) -> some View {
        configuration
            .textFieldStyle(.plain)
            .font(.system(size: 12.5))
            .foregroundColor(SeeedTheme.textPrimary)
            .padding(.horizontal, 9)
            .padding(.vertical, 7)
            .background(SeeedTheme.bgInput)
            .overlay(
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .stroke(SeeedTheme.borderInput, lineWidth: 1)
            )
            .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
    }
}
