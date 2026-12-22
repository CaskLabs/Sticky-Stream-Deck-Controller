import AppKit
import StreamDeckCore
import SwiftUI

struct KeyTileView: View {
    let index: Int
    let button: ButtonConfig
    let thumbnail: NSImage?
    let isSelected: Bool
    let hasUnsavedChanges: Bool
    let onSelect: () -> Void

    @State private var isHovered = false

    private var badgeColors: (bg: Color, fg: Color) {
        switch button.actionType {
        case .launchApp:
            return (Color(red: 16 / 255, green: 40 / 255, blue: 52 / 255), SeeedTheme.accentSky)
        case .openUrl:
            return (Color(red: 15 / 255, green: 45 / 255, blue: 30 / 255), SeeedTheme.seeedGreen)
        case .mediaControl:
            return (Color(red: 42 / 255, green: 22 / 255, blue: 58 / 255), SeeedTheme.accentPurple)
        case .runCommand:
            return (Color(red: 50 / 255, green: 32 / 255, blue: 14 / 255), SeeedTheme.accentAmber)
        }
    }

    private var fallbackSymbol: String {
        switch button.actionType {
        case .launchApp: return "app.badge"
        case .openUrl: return "globe"
        case .mediaControl: return "playpause.fill"
        case .runCommand: return "terminal.fill"
        }
    }

    var body: some View {
        Button(action: onSelect) {
            VStack(spacing: 6) {
                HStack {
                    Text(String(format: "#%02d", index + 1))
                        .font(.system(size: 11, weight: .bold, design: .monospaced))
                        .foregroundColor(isSelected ? SeeedTheme.seeedGreen : SeeedTheme.textSecondary)
                    Spacer()
                    if hasUnsavedChanges {
                        Circle()
                            .fill(SeeedTheme.accentAmber)
                            .frame(width: 7, height: 7)
                            .help("Unsaved changes")
                    }
                }

                Spacer(minLength: 0)

                Group {
                    if let thumbnail {
                        Image(nsImage: thumbnail)
                            .resizable()
                            .interpolation(.high)
                            .aspectRatio(contentMode: .fit)
                            .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                            .overlay(
                                RoundedRectangle(cornerRadius: 8, style: .continuous)
                                    .stroke(Color(red: 45 / 255, green: 75 / 255, blue: 90 / 255), lineWidth: 1)
                            )
                    } else {
                        RoundedRectangle(cornerRadius: 8, style: .continuous)
                            .fill(Color.black)
                            .overlay(
                                Image(systemName: fallbackSymbol)
                                    .font(.system(size: 24, weight: .medium))
                                    .foregroundColor(.white.opacity(0.85))
                            )
                            .overlay(
                                RoundedRectangle(cornerRadius: 8, style: .continuous)
                                    .stroke(SeeedTheme.borderCard, lineWidth: 1)
                            )
                    }
                }
                .frame(width: 64, height: 64)

                Text(button.name.isEmpty ? "Button #\(index + 1)" : button.name)
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundColor(SeeedTheme.textPrimary)
                    .lineLimit(1)
                    .truncationMode(.tail)

                Spacer(minLength: 0)

                HStack(spacing: 5) {
                    Text(button.actionType.badgeTitle)
                        .font(.system(size: 9, weight: .bold))
                        .foregroundColor(badgeColors.fg)
                        .padding(.horizontal, 5)
                        .padding(.vertical, 2)
                        .background(
                            RoundedRectangle(cornerRadius: 4, style: .continuous)
                                .fill(badgeColors.bg)
                        )

                    Text(button.targetPreview)
                        .font(.system(size: 10))
                        .foregroundColor(SeeedTheme.textMuted)
                        .lineLimit(1)
                        .truncationMode(.tail)

                    Spacer(minLength: 0)
                }
            }
            .padding(9)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(
                RoundedRectangle(cornerRadius: 11, style: .continuous)
                    .fill(isSelected ? SeeedTheme.bgCardActive : (isHovered ? SeeedTheme.bgCardHover : SeeedTheme.bgCard))
            )
            .overlay(
                RoundedRectangle(cornerRadius: 11, style: .continuous)
                    .stroke(
                        isSelected ? SeeedTheme.seeedGreen : (isHovered ? SeeedTheme.borderInput : SeeedTheme.borderCard),
                        lineWidth: isSelected ? 2 : 1
                    )
            )
        }
        .buttonStyle(.plain)
        .onHover { hovering in
            isHovered = hovering
        }
    }
}
