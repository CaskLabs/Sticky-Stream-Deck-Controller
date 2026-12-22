import StreamDeckCore
import SwiftUI

struct ButtonInspectorView: View {
    @ObservedObject var viewModel: StreamDeckViewModel

    private var targetLabel: String {
        switch viewModel.draftActionType {
        case .launchApp:
            return "Application Path or Name"
        case .openUrl:
            return "Website URL (e.g. https://...)"
        case .mediaControl:
            return "Media Shortcut Function"
        case .runCommand:
            return "Shell Command or Script"
        }
    }

    private var targetPlaceholder: String {
        switch viewModel.draftActionType {
        case .launchApp:
            return "/Applications/Visual Studio Code.app"
        case .openUrl:
            return "https://github.com"
        case .mediaControl:
            return ""
        case .runCommand:
            return "open -a Terminal ~/Projects"
        }
    }

    private var needsAccessibilityForDraft: Bool {
        guard viewModel.draftActionType == .mediaControl else { return false }
        switch viewModel.draftMediaAction {
        case .playPause, .nextTrack, .prevTrack:
            return !viewModel.hasAccessibilityPermission
        case .volUp, .volDown, .mute:
            return false
        }
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                VStack(alignment: .leading, spacing: 4) {
                    HStack {
                        Text("BUTTON INSPECTOR")
                            .font(.system(size: 11, weight: .bold))
                            .foregroundColor(SeeedTheme.textSecondary)
                        Spacer()
                        if viewModel.hasUnsavedInspectorChanges {
                            Text("UNSAVED")
                                .font(.system(size: 9, weight: .bold))
                                .foregroundColor(SeeedTheme.accentAmber)
                                .padding(.horizontal, 6)
                                .padding(.vertical, 2)
                                .background(
                                    RoundedRectangle(cornerRadius: 4)
                                        .fill(SeeedTheme.accentAmber.opacity(0.15))
                                )
                        }
                    }

                    Text(String(format: "Button #%02d — %@", viewModel.selectedButton.id, viewModel.selectedButton.name))
                        .font(.system(size: 18, weight: .bold))
                        .foregroundColor(SeeedTheme.textPrimary)
                        .lineLimit(1)
                        .truncationMode(.tail)
                }
                .padding(.bottom, 4)

                // Button Name
                InspectorField(label: "Button Name") {
                    TextField("", text: $viewModel.draftName, prompt: Text("e.g. VS Code").foregroundColor(SeeedTheme.textMuted))
                        .textFieldStyle(SeeedTextFieldStyle())
                }

                // Action Type
                InspectorField(label: "Action Type") {
                    Picker("", selection: $viewModel.draftActionType) {
                        ForEach(ActionType.allCases) { type in
                            Text(type.displayName).tag(type)
                        }
                    }
                    .labelsHidden()
                    .pickerStyle(.menu)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 5)
                    .background(SeeedTheme.bgInput)
                    .overlay(
                        RoundedRectangle(cornerRadius: 6)
                            .stroke(SeeedTheme.borderInput, lineWidth: 1)
                    )
                    .clipShape(RoundedRectangle(cornerRadius: 6))
                }

                // Target / Media Action
                InspectorField(label: targetLabel) {
                    if viewModel.draftActionType == .mediaControl {
                        Picker("", selection: $viewModel.draftMediaAction) {
                            ForEach(MediaAction.allCases) { media in
                                Text("\(media.displayName) (\(media.rawValue))").tag(media)
                            }
                        }
                        .labelsHidden()
                        .pickerStyle(.menu)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 5)
                        .background(SeeedTheme.bgInput)
                        .overlay(
                            RoundedRectangle(cornerRadius: 6)
                                .stroke(SeeedTheme.borderInput, lineWidth: 1)
                        )
                        .clipShape(RoundedRectangle(cornerRadius: 6))
                    } else {
                        HStack(spacing: 8) {
                            TextField(
                                "",
                                text: $viewModel.draftTarget,
                                prompt: Text(targetPlaceholder).foregroundColor(SeeedTheme.textMuted)
                            )
                            .textFieldStyle(SeeedTextFieldStyle())

                            if viewModel.draftActionType == .launchApp {
                                Button("Browse") {
                                    viewModel.browseForApplication()
                                }
                                .buttonStyle(SeeedButtonStyle(variant: .secondary, compact: true))
                            }
                        }
                    }
                }

                if needsAccessibilityForDraft {
                    VStack(alignment: .leading, spacing: 6) {
                        Label("Playback keys need Accessibility permission", systemImage: "hand.raised.fill")
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundColor(SeeedTheme.accentAmber)
                        Text("Volume & Mute work immediately. Play/Pause and Track Skip require macOS Accessibility permission.")
                            .font(.system(size: 11))
                            .foregroundColor(SeeedTheme.textSecondary)
                            .fixedSize(horizontal: false, vertical: true)
                        Button("Grant Accessibility Permission...") {
                            viewModel.requestAccessibilityPermission()
                        }
                        .buttonStyle(SeeedButtonStyle(variant: .ghost, compact: true))
                    }
                    .padding(10)
                    .background(
                        RoundedRectangle(cornerRadius: 8)
                            .fill(SeeedTheme.accentAmber.opacity(0.08))
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: 8)
                            .stroke(SeeedTheme.accentAmber.opacity(0.35), lineWidth: 1)
                    )
                }

                if viewModel.draftActionType == .launchApp || viewModel.draftActionType == .runCommand {
                    InspectorField(label: "Arguments (Optional)") {
                        TextField(
                            "",
                            text: $viewModel.draftArguments,
                            prompt: Text("Optional CLI flags or arguments").foregroundColor(SeeedTheme.textMuted)
                        )
                        .textFieldStyle(SeeedTextFieldStyle())
                    }

                    InspectorField(label: "Working Directory (Optional)") {
                        HStack(spacing: 8) {
                            TextField(
                                "",
                                text: $viewModel.draftWorkingDir,
                                prompt: Text("~/Projects").foregroundColor(SeeedTheme.textMuted)
                            )
                            .textFieldStyle(SeeedTextFieldStyle())

                            Button("Browse") {
                                viewModel.browseForWorkingDirectory()
                            }
                            .buttonStyle(SeeedButtonStyle(variant: .secondary, compact: true))
                        }
                    }
                }

                HStack(spacing: 10) {
                    Button {
                        viewModel.saveCurrentButton()
                    } label: {
                        Label("Save Changes", systemImage: "checkmark.circle.fill")
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(SeeedButtonStyle(variant: .primary))

                    Button {
                        viewModel.testCurrentButton()
                    } label: {
                        Label("Test Launch", systemImage: "play.fill")
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(SeeedButtonStyle(variant: .secondary))
                }
                .padding(.top, 8)
            }
            .padding(20)
        }
        .background(SeeedTheme.bgSidebar)
    }
}

private struct InspectorField<Content: View>: View {
    let label: String
    @ViewBuilder let content: Content

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(label)
                .font(.system(size: 12, weight: .semibold))
                .foregroundColor(SeeedTheme.textSecondary)
            content
        }
    }
}
