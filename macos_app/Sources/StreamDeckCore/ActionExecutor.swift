import AppKit
import ApplicationServices
import Foundation
import IOKit.hidsystem

public enum ActionExecutionError: LocalizedError {
    case emptyTarget(String)
    case invalidURL(String)
    case unsupportedMediaAction(String)
    case launchFailed(String)

    public var errorDescription: String? {
        switch self {
        case .emptyTarget(let buttonName):
            return "Button \"\(buttonName)\" has no target configured."
        case .invalidURL(let urlString):
            return "Invalid URL: \(urlString)"
        case .unsupportedMediaAction(let action):
            return "Unsupported media shortcut: \(action)"
        case .launchFailed(let message):
            return message
        }
    }
}

/// Executes configured Stream Deck button actions natively on macOS.
public final class ActionExecutor {
    private let workQueue = DispatchQueue(label: "com.reterminal.streamdeck.actions", qos: .userInitiated)

    public init() {}

    public static func hasAccessibilityPermission() -> Bool {
        AXIsProcessTrusted()
    }

    @discardableResult
    public static func promptForAccessibilityPermission() -> Bool {
        let key = kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String
        let options = [key: true] as CFDictionary
        return AXIsProcessTrustedWithOptions(options)
    }

    public func execute(_ button: ButtonConfig, completion: @escaping (Result<String, Error>) -> Void) {
        switch button.actionType {
        case .mediaControl:
            executeMediaControl(button: button, completion: completion)
        case .openUrl:
            executeOpenURL(button: button, completion: completion)
        case .runCommand:
            executeShellCommand(button: button, completion: completion)
        case .launchApp:
            executeLaunchApp(button: button, completion: completion)
        }
    }

    // MARK: - Launch Application

    private func executeLaunchApp(button: ButtonConfig, completion: @escaping (Result<String, Error>) -> Void) {
        let rawTarget = button.target.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !rawTarget.isEmpty else {
            completion(.failure(ActionExecutionError.emptyTarget(button.name)))
            return
        }

        let expandedTarget = expandPath(rawTarget)
        let args = ArgumentTokenizer.split(button.arguments)
        let expandedWorkDir = expandPath(button.workingDir.trimmingCharacters(in: .whitespacesAndNewlines))

        workQueue.async {
            if let appURL = self.resolveApplicationBundleURL(for: expandedTarget) {
                DispatchQueue.main.async {
                    let config = NSWorkspace.OpenConfiguration()
                    config.activates = true
                    if !args.isEmpty {
                        config.arguments = args
                    }
                    NSWorkspace.shared.openApplication(at: appURL, configuration: config) { _, error in
                        if let error {
                            completion(.failure(ActionExecutionError.launchFailed(error.localizedDescription)))
                        } else {
                            completion(.success("Launched \(appURL.lastPathComponent)"))
                        }
                    }
                }
                return
            }

            let fileManager = FileManager.default
            var isDir: ObjCBool = false
            if fileManager.fileExists(atPath: expandedTarget, isDirectory: &isDir) {
                let targetURL = URL(fileURLWithPath: expandedTarget)
                if !isDir.boolValue && fileManager.isExecutableFile(atPath: expandedTarget) {
                    self.runExecutable(
                        url: targetURL,
                        arguments: args,
                        workingDir: expandedWorkDir,
                        completion: completion
                    )
                } else {
                    DispatchQueue.main.async {
                        if NSWorkspace.shared.open(targetURL) {
                            completion(.success("Opened \(targetURL.lastPathComponent)"))
                        } else {
                            completion(.failure(ActionExecutionError.launchFailed("Could not open \(expandedTarget)")))
                        }
                    }
                }
                return
            }

            // Fallback: resolve by macOS application name using /usr/bin/open -a <name>.
            var openArgs = ["-a", expandedTarget]
            if !args.isEmpty {
                openArgs.append("--args")
                openArgs.append(contentsOf: args)
            }
            self.runExecutable(
                url: URL(fileURLWithPath: "/usr/bin/open"),
                arguments: openArgs,
                workingDir: expandedWorkDir,
                completion: completion
            )
        }
    }

    private func resolveApplicationBundleURL(for target: String) -> URL? {
        let fm = FileManager.default
        if target.hasSuffix(".app") && fm.fileExists(atPath: target) {
            return URL(fileURLWithPath: target)
        }

        if !target.contains("/") {
            let appName = target.hasSuffix(".app") ? target : "\(target).app"
            let searchDirs = [
                "/Applications",
                "\(NSHomeDirectory())/Applications",
                "/System/Applications",
                "/System/Applications/Utilities"
            ]
            for dir in searchDirs {
                let candidate = "\(dir)/\(appName)"
                if fm.fileExists(atPath: candidate) {
                    return URL(fileURLWithPath: candidate)
                }
            }
        }

        return nil
    }

    // MARK: - Open URL

    private func executeOpenURL(button: ButtonConfig, completion: @escaping (Result<String, Error>) -> Void) {
        let raw = button.target.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !raw.isEmpty else {
            completion(.failure(ActionExecutionError.emptyTarget(button.name)))
            return
        }

        let normalized = raw.contains("://") ? raw : "https://\(raw)"
        guard let url = URL(string: normalized) else {
            completion(.failure(ActionExecutionError.invalidURL(normalized)))
            return
        }

        DispatchQueue.main.async {
            if NSWorkspace.shared.open(url) {
                completion(.success("Opened \(url.absoluteString)"))
            } else {
                completion(.failure(ActionExecutionError.launchFailed("Failed to open URL: \(url.absoluteString)")))
            }
        }
    }

    // MARK: - Media Control

    private func executeMediaControl(button: ButtonConfig, completion: @escaping (Result<String, Error>) -> Void) {
        let rawAction = button.target.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let mediaAction = MediaAction(rawValue: rawAction) else {
            completion(.failure(ActionExecutionError.unsupportedMediaAction(rawAction)))
            return
        }

        switch mediaAction {
        case .volUp:
            runAppleScript(
                """
                set curVol to output volume of (get volume settings)
                if curVol > 94 then
                    set nextVol to 100
                else
                    set nextVol to curVol + 6
                end if
                set volume output muted false
                set volume output volume nextVol
                """,
                label: "Volume Up",
                completion: completion
            )
        case .volDown:
            runAppleScript(
                """
                set curVol to output volume of (get volume settings)
                if curVol < 6 then
                    set nextVol to 0
                else
                    set nextVol to curVol - 6
                end if
                set volume output volume nextVol
                """,
                label: "Volume Down",
                completion: completion
            )
        case .mute:
            runAppleScript(
                "set volume output muted (not (output muted of (get volume settings)))",
                label: "Mute Toggle",
                completion: completion
            )
        case .playPause:
            postMediaKey(Int32(NX_KEYTYPE_PLAY), label: "Play / Pause", completion: completion)
        case .nextTrack:
            postMediaKey(Int32(NX_KEYTYPE_NEXT), label: "Next Track", completion: completion)
        case .prevTrack:
            postMediaKey(Int32(NX_KEYTYPE_PREVIOUS), label: "Previous Track", completion: completion)
        }
    }

    private func postMediaKey(_ keyCode: Int32, label: String, completion: @escaping (Result<String, Error>) -> Void) {
        DispatchQueue.main.async {
            let trusted = AXIsProcessTrusted()

            func send(keyDown: Bool) -> Bool {
                let flags = NSEvent.ModifierFlags(rawValue: keyDown ? 0xA00 : 0xB00)
                let data1 = (Int(keyCode) << 16) | ((keyDown ? 0x0A : 0x0B) << 8)
                guard let nsEvent = NSEvent.otherEvent(
                    with: .systemDefined,
                    location: .zero,
                    modifierFlags: flags,
                    timestamp: 0,
                    windowNumber: 0,
                    context: nil,
                    subtype: 8,
                    data1: data1,
                    data2: -1
                ), let cgEvent = nsEvent.cgEvent else {
                    return false
                }
                cgEvent.post(tap: .cghidEventTap)
                return true
            }

            let okDown = send(keyDown: true)
            let okUp = send(keyDown: false)

            if okDown && okUp {
                if trusted {
                    completion(.success("Triggered media key: \(label)"))
                } else {
                    completion(.success("Sent \(label) (grant Accessibility permission in System Settings if macOS ignores media keys)"))
                }
            } else {
                completion(.failure(ActionExecutionError.launchFailed("Could not synthesize media key event for \(label).")))
            }
        }
    }

    private func runAppleScript(_ script: String, label: String, completion: @escaping (Result<String, Error>) -> Void) {
        workQueue.async {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
            process.arguments = ["-e", script]

            let errPipe = Pipe()
            process.standardError = errPipe
            process.standardOutput = Pipe()

            do {
                try process.run()
                process.waitUntilExit()
                if process.terminationStatus == 0 {
                    completion(.success("Triggered \(label)"))
                } else {
                    let errData = errPipe.fileHandleForReading.readDataToEndOfFile()
                    let errMsg = String(decoding: errData, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
                    completion(.failure(ActionExecutionError.launchFailed(errMsg.isEmpty ? "osascript exited with status \(process.terminationStatus)" : errMsg)))
                }
            } catch {
                completion(.failure(error))
            }
        }
    }

    // MARK: - Run Shell Command

    private func executeShellCommand(button: ButtonConfig, completion: @escaping (Result<String, Error>) -> Void) {
        let rawTarget = button.target.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !rawTarget.isEmpty else {
            completion(.failure(ActionExecutionError.emptyTarget(button.name)))
            return
        }

        let trimmedArgs = button.arguments.trimmingCharacters(in: .whitespacesAndNewlines)
        let commandLine = trimmedArgs.isEmpty ? rawTarget : "\(rawTarget) \(trimmedArgs)"
        let workingDir = expandPath(button.workingDir.trimmingCharacters(in: .whitespacesAndNewlines))

        workQueue.async {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/bin/zsh")
            process.arguments = ["-lc", commandLine]

            if !workingDir.isEmpty && FileManager.default.fileExists(atPath: workingDir) {
                process.currentDirectoryURL = URL(fileURLWithPath: workingDir)
            }

            let errPipe = Pipe()
            process.standardOutput = FileHandle.nullDevice
            process.standardError = errPipe

            do {
                try process.run()
                process.terminationHandler = { finished in
                    let errData = errPipe.fileHandleForReading.readDataToEndOfFile()
                    let errText = String(decoding: errData, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
                    if finished.terminationStatus == 0 {
                        completion(.success("Command completed: \(commandLine)"))
                    } else {
                        let detail = errText.isEmpty ? "exit code \(finished.terminationStatus)" : errText
                        completion(.failure(ActionExecutionError.launchFailed("Command failed (\(detail))")))
                    }
                }
            } catch {
                completion(.failure(error))
            }
        }
    }

    private func runExecutable(
        url: URL,
        arguments: [String],
        workingDir: String,
        completion: @escaping (Result<String, Error>) -> Void
    ) {
        let process = Process()
        process.executableURL = url
        process.arguments = arguments

        if !workingDir.isEmpty && FileManager.default.fileExists(atPath: workingDir) {
            process.currentDirectoryURL = URL(fileURLWithPath: workingDir)
        }

        let errPipe = Pipe()
        process.standardOutput = FileHandle.nullDevice
        process.standardError = errPipe

        do {
            try process.run()
            process.terminationHandler = { finished in
                let errData = errPipe.fileHandleForReading.readDataToEndOfFile()
                let errText = String(decoding: errData, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
                if finished.terminationStatus == 0 {
                    completion(.success("Launched \(url.lastPathComponent)"))
                } else {
                    let detail = errText.isEmpty ? "exit code \(finished.terminationStatus)" : errText
                    completion(.failure(ActionExecutionError.launchFailed("Failed to launch \(url.lastPathComponent): \(detail)")))
                }
            }
        } catch {
            completion(.failure(error))
        }
    }

    private func expandPath(_ path: String) -> String {
        guard !path.isEmpty else { return "" }
        return (path as NSString).expandingTildeInPath
    }
}
