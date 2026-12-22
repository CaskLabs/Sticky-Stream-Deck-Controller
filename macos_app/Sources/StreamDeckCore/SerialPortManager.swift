import Darwin
import Foundation
import IOKit
import IOKit.serial

public enum SerialPortError: LocalizedError, Equatable {
    case notConnected
    case alreadyUploading
    case deviceSyncCooldown(remainingSeconds: Int)
    case openFailed(path: String, code: Int32)
    case portBusy(path: String)
    case configurationFailed(code: Int32)
    case firmwareVerificationFailed(path: String)
    case writeFailed(code: Int32)
    case writeTimeout
    case invalidBitmapSize(Int)
    case deviceNotReady
    case uploadAckTimeout
    case deviceReportedError(String)
    case uploadCancelled

    public var errorDescription: String? {
        switch self {
        case .notConnected:
            return "Serial port is not connected."
        case .alreadyUploading:
            return "A bitmap upload is already in progress."
        case .deviceSyncCooldown(let remaining):
            return "Waiting \(remaining)s for device upload timeout recovery before sending new commands."
        case .openFailed(let path, let code):
            return "Could not open \(path): \(String(cString: strerror(code))) (errno \(code))."
        case .portBusy(let path):
            return "Serial port \(path) is already in use by another application."
        case .configurationFailed(let code):
            return "Failed to configure 115200 8N1 serial settings: \(String(cString: strerror(code)))."
        case .firmwareVerificationFailed(let path):
            return "Device on \(path) did not respond to HELP with the reTerminal Sticky Stream Deck firmware signature."
        case .writeFailed(let code):
            return "Serial write failed: \(String(cString: strerror(code)))."
        case .writeTimeout:
            return "Timed out waiting to write to serial port."
        case .invalidBitmapSize(let count):
            return "Expected 48,000 bitmap bytes, received \(count)."
        case .deviceNotReady:
            return "Device did not respond with READY_FOR_BITMAP. Ensure the reTerminal Sticky firmware is running."
        case .uploadAckTimeout:
            return "Timed out waiting for BITMAP_UPLOAD_SUCCESS confirmation from reTerminal Sticky."
        case .deviceReportedError(let message):
            return "Device error: \(message)"
        case .uploadCancelled:
            return "Bitmap upload was interrupted because the serial connection closed."
        }
    }
}

/// Lifetime-owning serial connection object.
/// Guarantees that the file descriptor is closed exactly once only after both
/// the DispatchSource cancellation handler and all active write leases finish.
private final class ActiveSerialConnection {
    let id = UUID()
    let path: String
    let closeGroup = DispatchGroup()

    private let lock = NSLock()
    private var fd: Int32
    private var readSource: DispatchSourceRead?
    private var isInvalidated = false
    private var readSourceCancelled = false
    private var activeWriteLeases = 0
    private var hasClosedDescriptor = false

    // Synchronized protocol & verification state
    var isVerified: Bool
    var isUploading = false
    var syncCooldownUntil: Date?
    var readySemaphore: DispatchSemaphore?
    var doneSemaphore: DispatchSemaphore?
    var verifySemaphore: DispatchSemaphore?
    var uploadDeviceError: String?

    init(path: String, fd: Int32, isVerified: Bool) {
        self.path = path
        self.fd = fd
        self.isVerified = isVerified
        closeGroup.enter()
    }

    var invalidated: Bool {
        lock.lock()
        defer { lock.unlock() }
        return isInvalidated
    }

    func attachAndStart(readSource: DispatchSourceRead) {
        lock.lock()
        if isInvalidated {
            readSourceCancelled = true
            closeIfIdleLocked()
            lock.unlock()
            return
        }
        self.readSource = readSource
        lock.unlock()

        // Capture `self` strongly so fd cleanup completes even if SerialPortManager is deallocated.
        readSource.setCancelHandler {
            self.markReadSourceCancelled()
        }
        readSource.resume()
    }

    /// Synchronously marks this connection invalid, wakes all waiters, and triggers readSource cancellation.
    func invalidate() {
        lock.lock()
        if isInvalidated {
            lock.unlock()
            return
        }
        isInvalidated = true
        let sourceToCancel = readSource
        readSource = nil

        let readySem = readySemaphore
        let doneSem = doneSemaphore
        let verifySem = verifySemaphore

        if sourceToCancel == nil {
            readSourceCancelled = true
            closeIfIdleLocked()
        }
        lock.unlock()

        readySem?.signal()
        doneSem?.signal()
        verifySem?.signal()
        sourceToCancel?.cancel()
    }

    func beginWriteLease() -> Int32? {
        lock.lock()
        defer { lock.unlock() }
        guard !isInvalidated, fd >= 0 else { return nil }
        activeWriteLeases += 1
        return fd
    }

    func endWriteLease() {
        lock.lock()
        activeWriteLeases = max(0, activeWriteLeases - 1)
        closeIfIdleLocked()
        lock.unlock()
    }

    func withStateLock<T>(_ body: () throws -> T) rethrows -> T {
        lock.lock()
        defer { lock.unlock() }
        return try body()
    }

    private func markReadSourceCancelled() {
        lock.lock()
        readSourceCancelled = true
        closeIfIdleLocked()
        lock.unlock()
    }

    private func closeIfIdleLocked() {
        guard isInvalidated, readSourceCancelled, activeWriteLeases == 0, !hasClosedDescriptor else {
            return
        }
        hasClosedDescriptor = true
        if fd >= 0 {
            Darwin.close(fd)
            fd = -1
        }
        closeGroup.leave()
    }
}

/// Native macOS POSIX + IOKit USB CDC Serial Manager (115200 baud, 8N1).
public final class SerialPortManager {
    public var onEventReceived: ((SerialIncomingEvent) -> Void)?
    public var onConnectionChanged: ((String?) -> Void)?
    public var onLog: ((LogCategory, String) -> Void)?

    private let readQueue = DispatchQueue(label: "com.reterminal.streamdeck.serial.read", qos: .userInitiated)
    private let writeQueue = DispatchQueue(label: "com.reterminal.streamdeck.serial.write", qos: .userInitiated)
    private let managerLock = NSLock()

    private var activeConnection: ActiveSerialConnection?
    private var lineBuffer = SerialLineBuffer()

    public init() {}

    deinit {
        let connectionToClose: ActiveSerialConnection? = withManagerLock {
            let conn = activeConnection
            activeConnection = nil
            return conn
        }
        connectionToClose?.invalidate()
    }

    public var isConnected: Bool {
        withManagerLock {
            guard let conn = activeConnection, !conn.invalidated else { return false }
            return conn.withStateLock { conn.isVerified }
        }
    }

    public var currentPortPath: String? {
        withManagerLock {
            guard let conn = activeConnection, !conn.invalidated else { return nil }
            return conn.withStateLock { conn.isVerified ? conn.path : nil }
        }
    }

    // MARK: - Port Discovery (IOKit + /dev/cu.*)

    public static func discoverPorts() -> [SerialPortInfo] {
        var foundByPath: [String: SerialPortInfo] = [:]

        if let matching = IOServiceMatching(kIOSerialBSDServiceValue) {
            let dict = matching as NSMutableDictionary
            dict[kIOSerialBSDTypeKey] = kIOSerialBSDAllTypes

            var iterator: io_iterator_t = 0
            if IOServiceGetMatchingServices(kIOMainPortDefault, matching, &iterator) == KERN_SUCCESS {
                defer { IOObjectRelease(iterator) }

                while true {
                    let service = IOIteratorNext(iterator)
                    if service == 0 { break }
                    defer { IOObjectRelease(service) }

                    guard let path = registryProperty(service: service, key: kIOCalloutDeviceKey) as? String,
                          !shouldIgnorePort(path) else {
                        continue
                    }

                    let vendorID = (parentRegistryProperty(service: service, key: "idVendor") as? NSNumber)?.intValue
                    let productID = (parentRegistryProperty(service: service, key: "idProduct") as? NSNumber)?.intValue
                    let productName = (parentRegistryProperty(service: service, key: "USB Product Name") as? String)
                        ?? (parentRegistryProperty(service: service, key: "Product Name") as? String)

                    foundByPath[path] = SerialPortInfo(
                        path: path,
                        productName: productName,
                        vendorID: vendorID,
                        productID: productID
                    )
                }
            }
        }

        // Fallback scan of /dev/cu.* in case any USB serial port wasn't reported by IOKit.
        if let devEntries = try? FileManager.default.contentsOfDirectory(atPath: "/dev") {
            for entry in devEntries where entry.hasPrefix("cu.") {
                let fullPath = "/dev/\(entry)"
                if foundByPath[fullPath] == nil && !shouldIgnorePort(fullPath) {
                    foundByPath[fullPath] = SerialPortInfo(path: fullPath)
                }
            }
        }

        return foundByPath.values.sorted { lhs, rhs in
            if lhs.autoConnectPriority != rhs.autoConnectPriority {
                return lhs.autoConnectPriority < rhs.autoConnectPriority
            }
            return lhs.path.localizedStandardCompare(rhs.path) == .orderedAscending
        }
    }

    private static func shouldIgnorePort(_ path: String) -> Bool {
        let lower = path.lowercased()
        return lower.contains("bluetooth") ||
            lower.contains("debug-console") ||
            lower.contains("wlan-debug") ||
            lower.contains("airpods")
    }

    private static func registryProperty(service: io_object_t, key: String) -> Any? {
        IORegistryEntryCreateCFProperty(service, key as CFString, kCFAllocatorDefault, 0)?.takeRetainedValue()
    }

    private static func parentRegistryProperty(service: io_object_t, key: String) -> Any? {
        let options = IOOptionBits(kIORegistryIterateRecursively | kIORegistryIterateParents)
        // IORegistryEntrySearchCFProperty returns a managed CFTypeRef! in Swift.
        return IORegistryEntrySearchCFProperty(service, kIOServicePlane, key as CFString, kCFAllocatorDefault, options)
    }

    // MARK: - Connect / Disconnect

    public func connect(
        to path: String,
        verifyFirmware: Bool = true,
        verificationTimeout: TimeInterval = 4.5,
        completion: @escaping (Result<String, Error>) -> Void
    ) {
        writeQueue.async { [weak self] in
            guard let self else { return }

            // Tear down any previous connection and wait for fd release before reopening exclusive port.
            self.teardownActiveConnection(notifyDisconnect: false, waitForClose: true)

            let fd = Darwin.open(path, O_RDWR | O_NOCTTY | O_NONBLOCK)
            guard fd >= 0 else {
                let err = errno
                completion(.failure(SerialPortError.openFailed(path: path, code: err)))
                return
            }

            if Darwin.ioctl(fd, TIOCEXCL) == -1 {
                let err = errno
                Darwin.close(fd)
                if err == EBUSY {
                    completion(.failure(SerialPortError.portBusy(path: path)))
                } else {
                    completion(.failure(SerialPortError.openFailed(path: path, code: err)))
                }
                return
            }

            var tty = termios()
            guard Darwin.tcgetattr(fd, &tty) == 0 else {
                let err = errno
                Darwin.close(fd)
                completion(.failure(SerialPortError.configurationFailed(code: err)))
                return
            }

            Darwin.cfmakeraw(&tty)
            if Darwin.cfsetspeed(&tty, speed_t(B115200)) != 0 {
                let err = errno
                Darwin.close(fd)
                completion(.failure(SerialPortError.configurationFailed(code: err)))
                return
            }

            tty.c_cflag |= tcflag_t(CS8 | CLOCAL | CREAD)
            tty.c_cflag &= ~tcflag_t(PARENB | CSTOPB | CRTSCTS)
            // Keep VMIN = 1, VTIME = 0 with O_NONBLOCK so Darwin returns EAGAIN (not 0/EOF) when drained.
            withUnsafeMutableBytes(of: &tty.c_cc) { ccBuffer in
                ccBuffer[Int(VMIN)] = 1
                ccBuffer[Int(VTIME)] = 0
            }

            guard Darwin.tcsetattr(fd, TCSANOW, &tty) == 0 else {
                let err = errno
                Darwin.close(fd)
                completion(.failure(SerialPortError.configurationFailed(code: err)))
                return
            }

            // Assert DTR for ESP32-S3 TinyUSB/HWCDC host-present detection without toggling RTS.
            // Ignore errors on virtual PTYs where TIOCSDTR is unsupported.
            _ = Darwin.ioctl(fd, TIOCSDTR)
            Darwin.tcflush(fd, TCIOFLUSH)

            let connection = ActiveSerialConnection(path: path, fd: fd, isVerified: !verifyFirmware)
            let verifySem = verifyFirmware ? DispatchSemaphore(value: 0) : nil
            if let verifySem {
                connection.withStateLock {
                    connection.verifySemaphore = verifySem
                }
            }

            self.readQueue.sync {
                self.lineBuffer.reset()
            }

            let source = DispatchSource.makeReadSource(fileDescriptor: fd, queue: self.readQueue)
            source.setEventHandler { [weak self, weak connection] in
                guard let self, let connection else { return }
                self.handleReadable(connection: connection, fd: fd)
            }

            self.withManagerLock {
                self.activeConnection = connection
            }
            connection.attachAndStart(readSource: source)

            if verifyFirmware, let verifySem {
                let verified = self.probeFirmwareIdentity(
                    on: connection,
                    semaphore: verifySem,
                    timeout: verificationTimeout
                )
                connection.withStateLock {
                    connection.verifySemaphore = nil
                }

                guard verified, !connection.invalidated else {
                    self.teardownIfCurrent(connection, notifyDisconnect: false, waitForClose: true)
                    completion(.failure(SerialPortError.firmwareVerificationFailed(path: path)))
                    return
                }
            }

            self.onConnectionChanged?(path)
            completion(.success(path))
        }
    }

    public func disconnect() {
        let removed = detachActiveConnection()
        if let conn = removed.connection {
            conn.invalidate()
            if removed.wasVerified {
                onConnectionChanged?(nil)
            }
        }
    }

    // MARK: - Commands & Bitmap Streaming (Serialized on writeQueue)

    public func sendCommand(_ command: SerialCommand, completion: ((Result<Void, Error>) -> Void)? = nil) {
        // Fast-reject commands submitted while a bitmap upload is actively occupying writeQueue.
        if let preflightError = preflightCommandError() {
            completion?(.failure(preflightError))
            return
        }

        writeQueue.async { [weak self] in
            guard let self else { return }

            guard let connection = self.currentActiveConnection() else {
                completion?(.failure(SerialPortError.notConnected))
                return
            }

            let stateError: SerialPortError? = connection.withStateLock {
                if !connection.isVerified {
                    return .notConnected
                }
                if connection.isUploading {
                    return .alreadyUploading
                }
                if let cooldownUntil = connection.syncCooldownUntil, cooldownUntil > Date() {
                    let remaining = max(1, Int(ceil(cooldownUntil.timeIntervalSinceNow)))
                    return .deviceSyncCooldown(remainingSeconds: remaining)
                }
                return nil
            }

            if let stateError {
                completion?(.failure(stateError))
                return
            }

            do {
                try self.writeAll(on: connection, data: command.wireData, timeoutMs: 2_000)
                completion?(.success(()))
            } catch {
                completion?(.failure(error))
            }
        }
    }

    /// Streams a 48,000-byte 1-bit monochrome bitmap using the firmware's UPLOAD_BITMAP handshake.
    /// Serialized on `writeQueue` so no text commands can ever interleave with the binary stream.
    public func uploadBitmap(
        _ epdBytes: Data,
        chunkSize: Int = 256,
        chunkDelayMicroseconds: useconds_t = 4_000,
        readyTimeout: TimeInterval = 5.0,
        ackTimeout: TimeInterval = 10.0,
        onProgress: @escaping (Double) -> Void,
        completion: @escaping (Result<Void, Error>) -> Void
    ) {
        guard epdBytes.count == EpdBitmapEngine.byteCount else {
            completion(.failure(SerialPortError.invalidBitmapSize(epdBytes.count)))
            return
        }

        // Reserve upload admission atomically before enqueueing on writeQueue.
        let reservation: Result<ActiveSerialConnection, SerialPortError> = withManagerLock {
            guard let conn = activeConnection, !conn.invalidated else {
                return .failure(.notConnected)
            }
            return conn.withStateLock {
                guard conn.isVerified else { return .failure(.notConnected) }
                guard !conn.isUploading else { return .failure(.alreadyUploading) }
                if let cooldownUntil = conn.syncCooldownUntil, cooldownUntil > Date() {
                    let remaining = max(1, Int(ceil(cooldownUntil.timeIntervalSinceNow)))
                    return .failure(.deviceSyncCooldown(remainingSeconds: remaining))
                }
                conn.isUploading = true
                return .success(conn)
            }
        }

        let connection: ActiveSerialConnection
        switch reservation {
        case .success(let conn):
            connection = conn
        case .failure(let err):
            completion(.failure(err))
            return
        }

        writeQueue.async { [weak self] in
            guard let self else {
                connection.withStateLock { connection.isUploading = false }
                return
            }

            let readySem = DispatchSemaphore(value: 0)
            let doneSem = DispatchSemaphore(value: 0)

            connection.withStateLock {
                connection.readySemaphore = readySem
                connection.doneSemaphore = doneSem
                connection.uploadDeviceError = nil
            }

            var firmwareEnteredReceiveLoop = false
            var firmwareReportedExplicitOutcome = false

            defer {
                connection.withStateLock {
                    if firmwareEnteredReceiveLoop && !firmwareReportedExplicitOutcome && !connection.invalidated {
                        // Firmware read loop times out after 8 seconds of inactivity; protect serial stream.
                        connection.syncCooldownUntil = Date().addingTimeInterval(8.5)
                    }
                    connection.isUploading = false
                    connection.readySemaphore = nil
                    connection.doneSemaphore = nil
                    connection.uploadDeviceError = nil
                }
            }

            do {
                self.onLog?(.serial, "Initiating UPLOAD_BITMAP (48,000 bytes)...")
                let headerCmd = SerialCommand.uploadBitmap(byteCount: epdBytes.count)
                try self.writeAll(on: connection, data: headerCmd.wireData, timeoutMs: 2_000)

                // Wait for ESP32 firmware handshake: "[CMD] READY_FOR_BITMAP"
                let readyDeadline = DispatchTime.now() + readyTimeout
                let readyResult = readySem.wait(timeout: readyDeadline)
                if let failure = self.checkUploadAbortState(on: connection) {
                    if case SerialPortError.deviceReportedError = failure {
                        firmwareReportedExplicitOutcome = true
                    }
                    throw failure
                }
                if readyResult == .timedOut {
                    throw SerialPortError.deviceNotReady
                }

                firmwareEnteredReceiveLoop = true

                // Stream 48,000 bytes in 256-byte paced chunks matching ESP32-S3 HWCDC RX queue.
                let safeChunkSize = max(64, chunkSize)
                var offset = 0
                while offset < epdBytes.count {
                    if let failure = self.checkUploadAbortState(on: connection) {
                        if case SerialPortError.deviceReportedError = failure {
                            firmwareReportedExplicitOutcome = true
                        }
                        throw failure
                    }

                    let end = min(offset + safeChunkSize, epdBytes.count)
                    let chunk = epdBytes.subdata(in: offset..<end)
                    try self.writeAll(on: connection, data: chunk, timeoutMs: 4_000)

                    offset = end
                    onProgress(Double(offset) / Double(epdBytes.count))
                    if chunkDelayMicroseconds > 0 && offset < epdBytes.count {
                        usleep(chunkDelayMicroseconds)
                    }
                }

                // Wait for firmware confirmation: "[CMD] BITMAP_UPLOAD_SUCCESS"
                let ackResult = doneSem.wait(timeout: .now() + ackTimeout)
                if let failure = self.checkUploadAbortState(on: connection) {
                    if case SerialPortError.deviceReportedError = failure {
                        firmwareReportedExplicitOutcome = true
                    }
                    throw failure
                }
                if ackResult == .timedOut {
                    throw SerialPortError.uploadAckTimeout
                }

                firmwareReportedExplicitOutcome = true
                self.onLog?(.serial, "Streamed 48,000 bytes successfully. Screen refreshing...")
                completion(.success(()))
            } catch {
                completion(.failure(error))
            }
        }
    }

    // MARK: - Firmware Verification

    private func probeFirmwareIdentity(
        on connection: ActiveSerialConnection,
        semaphore: DispatchSemaphore,
        timeout: TimeInterval
    ) -> Bool {
        let totalTimeout = max(0.2, timeout)
        let firstWait = min(1.5, totalTimeout * 0.45)
        let secondWait = max(0.05, totalTimeout - firstWait)

        do {
            try writeAll(on: connection, data: SerialCommand.help.wireData, timeoutMs: 1_000)
        } catch {
            return false
        }

        if semaphore.wait(timeout: .now() + firstWait) == .success {
            return connection.withStateLock { connection.isVerified && !connection.invalidated }
        }

        if connection.invalidated {
            return false
        }

        // Retry once in case the device was mid-boot or finishing a full E-Paper refresh.
        do {
            try writeAll(on: connection, data: SerialCommand.help.wireData, timeoutMs: 1_000)
        } catch {
            return false
        }

        _ = semaphore.wait(timeout: .now() + secondWait)
        return connection.withStateLock { connection.isVerified && !connection.invalidated }
    }

    // MARK: - Private Read / Write Helpers

    private func handleReadable(connection: ActiveSerialConnection, fd: Int32) {
        guard !connection.invalidated else { return }

        var chunk = [UInt8](repeating: 0, count: 1024)

        while !connection.invalidated {
            let bytesRead = Darwin.read(fd, &chunk, chunk.count)
            if bytesRead > 0 {
                let data = Data(chunk[0..<bytesRead])
                let lines = lineBuffer.append(data)
                for line in lines {
                    guard let event = SerialProtocol.parseLine(line) else { continue }
                    let shouldEmit = processIncomingEvent(event, on: connection)
                    if shouldEmit {
                        onEventReceived?(event)
                    }
                }
            } else if bytesRead == 0 {
                // With VMIN = 1 and O_NONBLOCK, 0 indicates genuine EOF / hangup.
                onLog?(.serial, "Serial device disconnected.")
                teardownIfCurrent(connection, notifyDisconnect: true, waitForClose: false)
                return
            } else {
                let err = errno
                if err == EAGAIN || err == EWOULDBLOCK {
                    return
                }
                if err == EINTR {
                    continue
                }
                onLog?(.error, "Serial read error: \(String(cString: strerror(err)))")
                teardownIfCurrent(connection, notifyDisconnect: true, waitForClose: false)
                return
            }
        }
    }

    /// Updates firmware verification / upload handshake state and returns whether the event
    /// should be forwarded to app consumers (button actions are suppressed until verified).
    private func processIncomingEvent(_ event: SerialIncomingEvent, on connection: ActiveSerialConnection) -> Bool {
        var signalVerify: DispatchSemaphore?
        var signalReady: DispatchSemaphore?
        var signalDone: DispatchSemaphore?
        var shouldForward = false

        connection.withStateLock {
            switch event {
            case .firmwareIdentified:
                if !connection.isVerified {
                    connection.isVerified = true
                    signalVerify = connection.verifySemaphore
                }
                shouldForward = true

            case .buttonPressed:
                if !connection.isVerified {
                    connection.isVerified = true
                    signalVerify = connection.verifySemaphore
                }
                shouldForward = connection.isVerified

            case .readyForBitmap:
                if connection.isUploading {
                    signalReady = connection.readySemaphore
                }
                shouldForward = connection.isVerified

            case .bitmapUploadSuccess:
                connection.syncCooldownUntil = nil
                if connection.isUploading {
                    signalDone = connection.doneSemaphore
                }
                shouldForward = connection.isVerified

            case .commandError(let msg):
                connection.syncCooldownUntil = nil
                if connection.isUploading {
                    connection.uploadDeviceError = msg
                    signalReady = connection.readySemaphore
                    signalDone = connection.doneSemaphore
                }
                shouldForward = connection.isVerified

            case .hardwareLog:
                shouldForward = connection.isVerified
            }
        }

        signalVerify?.signal()
        signalReady?.signal()
        signalDone?.signal()
        return shouldForward
    }

    private func checkUploadAbortState(on connection: ActiveSerialConnection) -> Error? {
        if connection.invalidated {
            return SerialPortError.uploadCancelled
        }
        return connection.withStateLock {
            if let errMsg = connection.uploadDeviceError {
                return SerialPortError.deviceReportedError(errMsg)
            }
            return nil
        }
    }

    private func preflightCommandError() -> SerialPortError? {
        withManagerLock {
            guard let conn = activeConnection, !conn.invalidated else {
                return .notConnected
            }
            return conn.withStateLock {
                if !conn.isVerified { return .notConnected }
                if conn.isUploading { return .alreadyUploading }
                if let cooldownUntil = conn.syncCooldownUntil, cooldownUntil > Date() {
                    let remaining = max(1, Int(ceil(cooldownUntil.timeIntervalSinceNow)))
                    return .deviceSyncCooldown(remainingSeconds: remaining)
                }
                return nil
            }
        }
    }

    private func currentActiveConnection() -> ActiveSerialConnection? {
        withManagerLock {
            guard let conn = activeConnection, !conn.invalidated else { return nil }
            return conn
        }
    }

    private func detachActiveConnection() -> (connection: ActiveSerialConnection?, wasVerified: Bool) {
        withManagerLock {
            guard let conn = activeConnection else {
                return (nil, false)
            }
            activeConnection = nil
            let verified = conn.withStateLock { conn.isVerified }
            return (conn, verified)
        }
    }

    private func teardownActiveConnection(notifyDisconnect: Bool, waitForClose: Bool) {
        let detached = detachActiveConnection()
        guard let conn = detached.connection else { return }
        conn.invalidate()
        if waitForClose {
            _ = conn.closeGroup.wait(timeout: .now() + .seconds(2))
        }
        if notifyDisconnect && detached.wasVerified {
            onConnectionChanged?(nil)
        }
    }

    private func teardownIfCurrent(
        _ connection: ActiveSerialConnection,
        notifyDisconnect: Bool,
        waitForClose: Bool
    ) {
        let wasCurrentAndVerified: (isCurrent: Bool, wasVerified: Bool) = withManagerLock {
            guard activeConnection?.id == connection.id else {
                return (false, false)
            }
            activeConnection = nil
            let verified = connection.withStateLock { connection.isVerified }
            return (true, verified)
        }

        connection.invalidate()
        if waitForClose {
            _ = connection.closeGroup.wait(timeout: .now() + .seconds(2))
        }
        if notifyDisconnect && wasCurrentAndVerified.isCurrent && wasCurrentAndVerified.wasVerified {
            onConnectionChanged?(nil)
        }
    }

    private func writeAll(on connection: ActiveSerialConnection, data: Data, timeoutMs: Int) throws {
        guard let fd = connection.beginWriteLease() else {
            throw SerialPortError.notConnected
        }
        defer { connection.endWriteLease() }

        var totalWritten = 0
        let totalCount = data.count
        let deadline = Date().addingTimeInterval(Double(timeoutMs) / 1000.0)

        try data.withUnsafeBytes { rawBuffer in
            guard let basePtr = rawBuffer.baseAddress else { return }

            while totalWritten < totalCount {
                if connection.invalidated {
                    throw SerialPortError.uploadCancelled
                }

                let remaining = totalCount - totalWritten
                let written = Darwin.write(fd, basePtr.advanced(by: totalWritten), remaining)
                if written > 0 {
                    totalWritten += written
                    continue
                }

                let err = errno
                if written == -1 && err == EINTR {
                    continue
                }

                if written == -1 && (err == EAGAIN || err == EWOULDBLOCK) {
                    let remainingMs = Int(deadline.timeIntervalSinceNow * 1000.0)
                    if remainingMs <= 0 {
                        throw SerialPortError.writeTimeout
                    }
                    let sliceMs = Int32(min(50, remainingMs))
                    var pfd = pollfd(fd: fd, events: Int16(POLLOUT), revents: 0)
                    let pollResult = Darwin.poll(&pfd, 1, sliceMs)
                    if pollResult < 0 {
                        if errno == EINTR { continue }
                        throw SerialPortError.writeFailed(code: errno)
                    }
                    if (pfd.revents & Int16(POLLERR | POLLHUP | POLLNVAL)) != 0 {
                        throw SerialPortError.uploadCancelled
                    }
                    continue
                }

                throw SerialPortError.writeFailed(code: err)
            }
        }
    }

    private func withManagerLock<T>(_ body: () throws -> T) rethrows -> T {
        managerLock.lock()
        defer { managerLock.unlock() }
        return try body()
    }
}
