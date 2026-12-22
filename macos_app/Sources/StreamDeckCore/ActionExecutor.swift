import AppKit
import ApplicationServices
import Darwin
import Foundation
import IOKit.hidsystem

public enum ActionExecutionError: LocalizedError, Equatable {
    case emptyTarget(String)
    case invalidURL(String)
    case invalidWorkingDirectory(String)
    case unsupportedMediaAction(String)
    case launchFailed(String)

    public var errorDescription: String? {
        switch self {
        case .emptyTarget(let buttonName):
            return "Button \"\(buttonName)\" has no target configured."
        case .invalidURL(let urlString):
            return "Invalid URL: \(urlString)"
        case .invalidWorkingDirectory(let path):
            return "Working directory does not exist or is not a folder: \(path)"
        case .unsupportedMediaAction(let action):
            return "Unsupported media shortcut: \(action)"
        case .launchFailed(let message):
            return message
        }
    }
}

/// Bounded byte accumulator used exclusively on a single serial stderr reader queue.
private final class BoundedDataAccumulator: @unchecked Sendable {
    private let maxBytes: Int
    private var storage = Data()
    private var truncated = false
    var sourceClosed = false

    init(maxBytes: Int = 16_384) {
        self.maxBytes = maxBytes
    }

    func append(_ chunk: Data) {
        guard !chunk.isEmpty else { return }

        let remaining = maxBytes - storage.count
        if remaining > 0 {
            if chunk.count <= remaining {
                storage.append(chunk)
            } else {
                storage.append(chunk.prefix(remaining))
                truncated = true
            }
        } else {
            truncated = true
        }
    }

    func snapshotText() -> String {
        let text = String(decoding: storage, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        if truncated {
            return text.isEmpty ? "[stderr truncated]" : "\(text) [stderr truncated]"
        }
        return text
    }
}

/// Executes configured Stream Deck button actions natively on macOS.
public final class ActionExecutor: @unchecked Sendable {
    private let workQueue = DispatchQueue(label: "com.reterminal.streamdeck.actions", qos: .userInitiated)
    private let stderrQueue = DispatchQueue(label: "com.reterminal.streamdeck.actions.stderr", qos: .utility)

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

    /// Normalizes a user-entered URL string while preserving both `scheme://...` and
    /// opaque custom schemes such as `mailto:123@example.com` or `tel:+49123456`.
    public static func normalizeURL(_ raw: String) -> URL? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }

        if trimmed.contains("://") {
            return URL(string: trimmed)
        }

        if looksLikeHostAndPort(trimmed) {
            return URL(string: "https://\(trimmed)")
        }

        if let components = URLComponents(string: trimmed),
           let scheme = components.scheme,
           isValidURLScheme(scheme),
           let directURL = URL(string: trimmed) {
            return directURL
        }

        return URL(string: "https://\(trimmed)")
    }

    /// Matches bare host:port targets such as `localhost:3000/api` or `example.com:8080`,
    /// without misclassifying opaque schemes like `mailto:123@example.com` or `tel:12345`.
    private static func looksLikeHostAndPort(_ input: String) -> Bool {
        guard let colonIndex = input.firstIndex(of: ":") else { return false }
        let hostPart = input[..<colonIndex]
        let afterColon = input[input.index(after: colonIndex)...]

        guard !hostPart.isEmpty, !afterColon.isEmpty else { return false }

        let lowerHost = hostPart.lowercased()
        let isHostLike = (lowerHost == "localhost") || hostPart.contains(".")
        guard isHostLike else { return false }

        let portDigits = afterColon.prefix { $0.isASCII && $0.isNumber }
        guard (1...5).contains(portDigits.count),
              let port = Int(portDigits),
              (1...65_535).contains(port) else {
            return false
        }

        let afterPortIndex = afterColon.index(afterColon.startIndex, offsetBy: portDigits.count)
        if afterPortIndex == afterColon.endIndex {
            return true
        }
        let nextChar = afterColon[afterPortIndex]
        return nextChar == "/" || nextChar == "?" || nextChar == "#"
    }

    private static func isValidURLScheme(_ scheme: String) -> Bool {
        guard let first = scheme.first, first.isASCII && first.isLetter else { return false }
        return scheme.allSatisfy { ch in
            ch.isASCII && (ch.isLetter || ch.isNumber || ch == "+" || ch == "-" || ch == ".")
        }
    }

    public func execute(_ button: ButtonConfig, completion: @escaping @Sendable (Result<String, Error>) -> Void) {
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

    private func executeLaunchApp(button: ButtonConfig, completion: @escaping @Sendable (Result<String, Error>) -> Void) {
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
                        } else if !expandedWorkDir.isEmpty {
                            completion(.success("Launched \(appURL.lastPathComponent) (note: working directory is not applied to .app bundles)"))
                        } else {
                            completion(.success("Launched \(appURL.lastPathComponent)"))
                        }
                    }
                }
                return
            }

            let workingDirURL: URL?
            do {
                workingDirURL = try self.validatedWorkingDirectoryURL(expandedWorkDir)
            } catch {
                completion(.failure(error))
                return
            }

            let fileManager = FileManager.default
            var isDir: ObjCBool = false
            if fileManager.fileExists(atPath: expandedTarget, isDirectory: &isDir) {
                let targetURL = URL(fileURLWithPath: expandedTarget)
                if !isDir.boolValue && fileManager.isExecutableFile(atPath: expandedTarget) {
                    self.runProcessWithBoundedStderr(
                        executableURL: targetURL,
                        arguments: args,
                        workingDirectoryURL: workingDirURL,
                        successMessage: "Launched \(targetURL.lastPathComponent)",
                        failurePrefix: "Failed to launch \(targetURL.lastPathComponent)",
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
            self.runProcessWithBoundedStderr(
                executableURL: URL(fileURLWithPath: "/usr/bin/open"),
                arguments: openArgs,
                workingDirectoryURL: workingDirURL,
                successMessage: "Launched \(expandedTarget)",
                failurePrefix: "Failed to launch \(expandedTarget)",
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

    private func executeOpenURL(button: ButtonConfig, completion: @escaping @Sendable (Result<String, Error>) -> Void) {
        let raw = button.target.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !raw.isEmpty else {
            completion(.failure(ActionExecutionError.emptyTarget(button.name)))
            return
        }

        guard let url = Self.normalizeURL(raw) else {
            completion(.failure(ActionExecutionError.invalidURL(raw)))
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

    private func executeMediaControl(button: ButtonConfig, completion: @escaping @Sendable (Result<String, Error>) -> Void) {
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

    private func postMediaKey(_ keyCode: Int32, label: String, completion: @escaping @Sendable (Result<String, Error>) -> Void) {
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

    private func runAppleScript(_ script: String, label: String, completion: @escaping @Sendable (Result<String, Error>) -> Void) {
        workQueue.async {
            self.runProcessWithBoundedStderr(
                executableURL: URL(fileURLWithPath: "/usr/bin/osascript"),
                arguments: ["-e", script],
                workingDirectoryURL: nil,
                successMessage: "Triggered \(label)",
                failurePrefix: "AppleScript failed for \(label)",
                completion: completion
            )
        }
    }

    // MARK: - Run Shell Command

    private func executeShellCommand(button: ButtonConfig, completion: @escaping @Sendable (Result<String, Error>) -> Void) {
        let rawTarget = button.target.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !rawTarget.isEmpty else {
            completion(.failure(ActionExecutionError.emptyTarget(button.name)))
            return
        }

        let trimmedArgs = button.arguments.trimmingCharacters(in: .whitespacesAndNewlines)
        let commandLine = trimmedArgs.isEmpty ? rawTarget : "\(rawTarget) \(trimmedArgs)"
        let workingDir = expandPath(button.workingDir.trimmingCharacters(in: .whitespacesAndNewlines))

        workQueue.async {
            let workingDirURL: URL?
            do {
                workingDirURL = try self.validatedWorkingDirectoryURL(workingDir)
            } catch {
                completion(.failure(error))
                return
            }

            self.runProcessWithBoundedStderr(
                executableURL: URL(fileURLWithPath: "/bin/zsh"),
                arguments: ["-lc", commandLine],
                workingDirectoryURL: workingDirURL,
                successMessage: "Command completed: \(commandLine)",
                failurePrefix: "Command failed",
                completion: completion
            )
        }
    }

    // MARK: - Process Runner (Serialized Deadlock-Free Bounded Stderr Drain)

    private func runProcessWithBoundedStderr(
        executableURL: URL,
        arguments: [String],
        workingDirectoryURL: URL?,
        successMessage: String,
        failurePrefix: String,
        completion: @escaping @Sendable (Result<String, Error>) -> Void
    ) {
        let process = Process()
        process.executableURL = executableURL
        process.arguments = arguments
        if let workingDirectoryURL {
            process.currentDirectoryURL = workingDirectoryURL
        }

        let errPipe = Pipe()
        let readHandle = errPipe.fileHandleForReading
        let writeHandle = errPipe.fileHandleForWriting
        let readFD = readHandle.fileDescriptor
        let accumulator = BoundedDataAccumulator(maxBytes: 16_384)

        let existingFlags = Darwin.fcntl(readFD, F_GETFL)
        if existingFlags != -1 {
            _ = Darwin.fcntl(readFD, F_SETFL, existingFlags | O_NONBLOCK)
        }

        process.standardInput = FileHandle.nullDevice
        process.standardOutput = FileHandle.nullDevice
        process.standardError = errPipe

        // Serialize reading, final draining, snapshotting, and fd closure strictly on `stderrQueue`.
        let errSource = DispatchSource.makeReadSource(fileDescriptor: readFD, queue: stderrQueue)

        func drainAvailableOnStderrQueue() {
            var buf = [UInt8](repeating: 0, count: 4096)
            while true {
                let count = Darwin.read(readFD, &buf, buf.count)
                if count > 0 {
                    accumulator.append(Data(buf[0..<count]))
                } else if count == 0 {
                    if !accumulator.sourceClosed {
                        accumulator.sourceClosed = true
                        errSource.cancel()
                    }
                    return
                } else {
                    if errno == EINTR { continue }
                    return // EAGAIN / EWOULDBLOCK or closed
                }
            }
        }

        errSource.setEventHandler {
            drainAvailableOnStderrQueue()
        }
        errSource.setCancelHandler {
            try? readHandle.close()
        }

        // Install terminationHandler BEFORE calling process.run().
        process.terminationHandler = { [stderrQueue] finished in
            let exitStatus = finished.terminationStatus
            stderrQueue.async {
                if !accumulator.sourceClosed {
                    drainAvailableOnStderrQueue()
                    accumulator.sourceClosed = true
                    errSource.cancel()
                }

                let errText = accumulator.snapshotText()
                if exitStatus == 0 {
                    completion(.success(successMessage))
                } else {
                    let detail = errText.isEmpty ? "exit code \(exitStatus)" : errText
                    completion(.failure(ActionExecutionError.launchFailed("\(failurePrefix) (\(detail))")))
                }
            }
        }

        errSource.resume()

        do {
            try process.run()
            // Close the parent's write end so EOF arrives when the child closes stderr.
            try? writeHandle.close()
        } catch {
            try? writeHandle.close()
            stderrQueue.async {
                if !accumulator.sourceClosed {
                    accumulator.sourceClosed = true
                    errSource.cancel()
                }
            }
            completion(.failure(error))
        }
    }

    private func validatedWorkingDirectoryURL(_ expandedPath: String) throws -> URL? {
        guard !expandedPath.isEmpty else { return nil }
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: expandedPath, isDirectory: &isDir), isDir.boolValue else {
            throw ActionExecutionError.invalidWorkingDirectory(expandedPath)
        }
        return URL(fileURLWithPath: expandedPath, isDirectory: true)
    }

    private func expandPath(_ path: String) -> String {
        guard !path.isEmpty else { return "" }
        return (path as NSString).expandingTildeInPath
    }
}
