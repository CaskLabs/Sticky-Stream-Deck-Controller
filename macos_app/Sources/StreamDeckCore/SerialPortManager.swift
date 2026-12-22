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
/// All internal state is guarded by a single non-recursive NSLock; methods never re-acquire
/// `lock` recursively. The file descriptor is closed exactly once after both the DispatchSource
/// cancel handler and all active write leases complete.
private final class ActiveSerialConnection: @unchecked Sendable {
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

    // Protocol & verification state (all accessed strictly under `lock`)
    private var verified: Bool
    private var uploading = false
    private var readySemaphore: DispatchSemaphore?
    private var doneSemaphore: DispatchSemaphore?
    private var verifySemaphore: DispatchSemaphore?
    private var uploadDeviceError: String?

    init(path: String, fd: Int32, isVerified: Bool, verifySemaphore: DispatchSemaphore?) {
        self.path = path
        self.fd = fd
        self.verified = isVerified
        self.verifySemaphore = verifySemaphore
        closeGroup.enter()
    }

    var isClosedOrInvalidated: Bool {
        lock.lock()
        defer { lock.unlock() }
        return isInvalidated
    }

    var isActiveAndVerified: Bool {
        lock.lock()
        defer { lock.unlock() }
        return !isInvalidated && verified
    }

    /// Attaches and resumes the read source BEFORE the connection is published to any other thread.
    func attachAndResume(readSource: DispatchSourceRead) {
        lock.lock()
        self.readSource = readSource
        lock.unlock()

        // Capture `self` strongly so descriptor cleanup finishes even after SerialPortManager.deinit.
        readSource.setCancelHandler {
            self.markReadSourceCancelled()
        }
        readSource.resume()
    }

    /// Synchronously invalidates this connection, wakes all waiters, and cancels the active read source.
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

    func clearVerifySemaphore() {
        lock.lock()
        verifySemaphore = nil
        lock.unlock()
    }

    func commandAdmissionError() -> SerialPortError? {
        lock.lock()
        defer { lock.unlock() }
        if isInvalidated || !verified {
            return .notConnected
        }
        if uploading {
            return .alreadyUploading
        }
        return nil
    }

    func reserveUpload() -> SerialPortError? {
        lock.lock()
        defer { lock.unlock() }
        if isInvalidated || !verified {
            return .notConnected
        }
        if uploading {
            return .alreadyUploading
        }
        uploading = true
        return nil
    }

    func installUploadWaiters(ready: DispatchSemaphore, done: DispatchSemaphore) {
        lock.lock()
        readySemaphore = ready
        doneSemaphore = done
        uploadDeviceError = nil
        let alreadyDead = isInvalidated
        lock.unlock()

        if alreadyDead {
            ready.signal()
            done.signal()
        }
    }

    func finishUpload() {
        lock.lock()
        uploading = false
        readySemaphore = nil
        doneSemaphore = nil
        uploadDeviceError = nil
        lock.unlock()
    }

    func uploadAbortError() -> SerialPortError? {
        lock.lock()
        defer { lock.unlock() }
        if isInvalidated {
            return .uploadCancelled
        }
        if let errMsg = uploadDeviceError {
            return .deviceReportedError(errMsg)
        }
        return nil
    }

    struct IncomingTransition {
        let shouldForwardEvent: Bool
        let clearsPortCooldown: Bool
    }

    /// Processes an incoming serial event under a single non-recursive lock acquisition.
    /// Suppresses all button presses until explicit HELP verification has completed.
    func handleIncomingEvent(_ event: SerialIncomingEvent) -> IncomingTransition {
        var signalVerify: DispatchSemaphore?
        var signalReady: DispatchSemaphore?
        var signalDone: DispatchSemaphore?
        var shouldForward = false
        var clearsCooldown = false

        lock.lock()
        switch event {
        case .firmwareHelpBanner:
            if !isInvalidated && !verified {
                verified = true
                signalVerify = verifySemaphore
            }
            shouldForward = !isInvalidated && verified

        case .buttonPressed:
            // Never mark an unverified port as verified on a button message.
            shouldForward = !isInvalidated && verified

        case .readyForBitmap:
            if !isInvalidated && uploading {
                signalReady = readySemaphore
            }
            shouldForward = !isInvalidated && verified

        case .bitmapUploadSuccess:
            clearsCooldown = true
            if !isInvalidated && uploading {
                signalDone = doneSemaphore
            }
            shouldForward = !isInvalidated && verified

        case .commandError(let msg):
            clearsCooldown = true
            if !isInvalidated && uploading {
                uploadDeviceError = msg
                signalReady = readySemaphore
                signalDone = doneSemaphore
            }
            shouldForward = !isInvalidated && verified

        case .hardwareLog:
            shouldForward = !isInvalidated && verified
        }
        lock.unlock()

        signalVerify?.signal()
        signalReady?.signal()
        signalDone?.signal()
        return IncomingTransition(shouldForwardEvent: shouldForward, clearsPortCooldown: clearsCooldown)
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
public final class SerialPortManager: @unchecked Sendable {
    private var _onEventReceived: ((SerialIncomingEvent) -> Void)?
    private var _onConnectionChanged: ((String?) -> Void)?
    private var _onLog: ((LogCategory, String) -> Void)?

    public var onEventReceived: ((SerialIncomingEvent) -> Void)? {
        get { withManagerLock { _onEventReceived } }
        set { withManagerLock { _onEventReceived = newValue } }
    }

    public var onConnectionChanged: ((String?) -> Void)? {
        get { withManagerLock { _onConnectionChanged } }
        set { withManagerLock { _onConnectionChanged = newValue } }
    }

    public var onLog: ((LogCategory, String) -> Void)? {
        get { withManagerLock { _onLog } }
        set { withManagerLock { _onLog = newValue } }
    }

    private let readQueue = DispatchQueue(label: "com.reterminal.streamdeck.serial.read", qos: .userInitiated)
    private let writeQueue = DispatchQueue(label: "com.reterminal.streamdeck.serial.write", qos: .userInitiated)
    private let callbackQueue = DispatchQueue(label: "com.reterminal.streamdeck.serial.callbacks", qos: .userInitiated)
    private let managerLock = NSLock()

    private var activeConnection: ActiveSerialConnection?
    private var publishedConnectionID: UUID?
    private var pendingClosingConnections: [ActiveSerialConnection] = []
    private var portCooldownUntil: [String: Date] = [:]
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
            activeConnection?.isActiveAndVerified ?? false
        }
    }

    public var currentPortPath: String? {
        withManagerLock {
            guard let conn = activeConnection, conn.isActiveAndVerified else { return nil }
            return conn.path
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

            // Tear down any active connection and wait for ALL pending closures on this port
            // so TIOCEXCL is guaranteed released before Darwin.open().
            self.teardownActiveConnection(notifyDisconnect: false)

            // Do not probe with HELP while the firmware may still be inside its 8s UPLOAD_BITMAP loop.
            if verifyFirmware, let cooldownErr = self.cooldownError(forPath: path) {
                completion(.failure(cooldownErr))
                return
            }

            guard self.waitForPendingClosures(forPath: path, timeout: 2.5) else {
                completion(.failure(SerialPortError.portBusy(path: path)))
                return
            }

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
            _ = Darwin.ioctl(fd, TIOCSDTR)
            Darwin.tcflush(fd, TCIOFLUSH)

            let verifySem = verifyFirmware ? DispatchSemaphore(value: 0) : nil
            let connection = ActiveSerialConnection(
                path: path,
                fd: fd,
                isVerified: !verifyFirmware,
                verifySemaphore: verifySem
            )

            self.readQueue.sync {
                self.lineBuffer.reset()
            }

            // Configure and resume readSource BEFORE publishing `activeConnection` so disconnect()
            // can never invalidate an unattached or suspended source.
            let source = DispatchSource.makeReadSource(fileDescriptor: fd, queue: self.readQueue)
            source.setEventHandler { [weak self, weak connection] in
                guard let self, let connection else { return }
                self.handleReadable(connection: connection, fd: fd)
            }
            connection.attachAndResume(readSource: source)

            self.withManagerLock {
                self.activeConnection = connection
            }

            if verifyFirmware, let verifySem {
                let verified = self.probeFirmwareIdentity(
                    on: connection,
                    semaphore: verifySem,
                    timeout: verificationTimeout
                )
                connection.clearVerifySemaphore()

                guard verified else {
                    self.teardownIfCurrent(connection, notifyDisconnect: false)
                    _ = self.waitForPendingClosures(forPath: path, timeout: 2.0)
                    completion(.failure(SerialPortError.firmwareVerificationFailed(path: path)))
                    return
                }
            }

            // Atomically check connection identity and enqueue connect notifications on serial `callbackQueue`
            // so a concurrent hangup/disconnect can never be overwritten by a stale connect event.
            let didPublish: Bool = self.withManagerLock {
                guard self.activeConnection?.id == connection.id && connection.isActiveAndVerified else {
                    return false
                }
                self.publishedConnectionID = connection.id
                let callback = self._onConnectionChanged
                self.callbackQueue.async {
                    callback?(path)
                    completion(.success(path))
                }
                return true
            }
            if !didPublish {
                self.teardownIfCurrent(connection, notifyDisconnect: false)
                completion(.failure(SerialPortError.notConnected))
            }
        }
    }

    public func disconnect() {
        teardownActiveConnection(notifyDisconnect: true)
    }

    // MARK: - Commands & Bitmap Streaming (Serialized on writeQueue)

    public func sendCommand(_ command: SerialCommand, completion: ((Result<Void, Error>) -> Void)? = nil) {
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

            if let stateError = connection.commandAdmissionError() {
                completion?(.failure(stateError))
                return
            }
            if let cooldownErr = self.cooldownError(forPath: connection.path) {
                completion?(.failure(cooldownErr))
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

        let reservation: Result<ActiveSerialConnection, SerialPortError> = withManagerLock {
            guard let conn = activeConnection, !conn.isClosedOrInvalidated else {
                return .failure(.notConnected)
            }
            if let cooldown = activeCooldownErrorLocked(forPath: conn.path) {
                return .failure(cooldown)
            }
            if let err = conn.reserveUpload() {
                return .failure(err)
            }
            return .success(conn)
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
                connection.finishUpload()
                return
            }

            let outcome: Result<Void, Error> = self.performUploadTransaction(
                on: connection,
                epdBytes: epdBytes,
                chunkSize: chunkSize,
                chunkDelayMicroseconds: chunkDelayMicroseconds,
                readyTimeout: readyTimeout,
                ackTimeout: ackTimeout,
                onProgress: onProgress
            )
            // Cleanup inside `performUploadTransaction` completes BEFORE invoking completion.
            completion(outcome)
        }
    }

    private func performUploadTransaction(
        on connection: ActiveSerialConnection,
        epdBytes: Data,
        chunkSize: Int,
        chunkDelayMicroseconds: useconds_t,
        readyTimeout: TimeInterval,
        ackTimeout: TimeInterval,
        onProgress: @escaping (Double) -> Void
    ) -> Result<Void, Error> {
        let readySem = DispatchSemaphore(value: 0)
        let doneSem = DispatchSemaphore(value: 0)
        connection.installUploadWaiters(ready: readySem, done: doneSem)

        var headerSent = false
        var firmwareConfirmedCompletion = false

        defer {
            if headerSent && !firmwareConfirmedCompletion {
                // Preserve per-port 8.5s recovery cooldown across retries & reconnects because
                // firmware consumes bytes for up to 8s once UPLOAD_BITMAP is parsed.
                setPortCooldown(forPath: connection.path, duration: 8.5)
            }
            connection.finishUpload()
        }

        do {
            onLog?(.serial, "Initiating UPLOAD_BITMAP (48,000 bytes)...")
            let headerCmd = SerialCommand.uploadBitmap(byteCount: epdBytes.count)
            try writeAll(on: connection, data: headerCmd.wireData, timeoutMs: 2_000)
            headerSent = true

            // Wait for ESP32 firmware handshake: "[CMD] READY_FOR_BITMAP"
            let readyResult = readySem.wait(timeout: .now() + readyTimeout)
            if let failure = connection.uploadAbortError() {
                if case .deviceReportedError = failure {
                    firmwareConfirmedCompletion = true
                }
                throw failure
            }
            if readyResult == .timedOut {
                throw SerialPortError.deviceNotReady
            }

            // Stream 48,000 bytes in 256-byte paced chunks matching ESP32-S3 HWCDC RX queue.
            let safeChunkSize = max(64, chunkSize)
            var offset = 0
            while offset < epdBytes.count {
                if let failure = connection.uploadAbortError() {
                    if case .deviceReportedError = failure {
                        firmwareConfirmedCompletion = true
                    }
                    throw failure
                }

                let end = min(offset + safeChunkSize, epdBytes.count)
                let chunk = epdBytes.subdata(in: offset..<end)
                try writeAll(on: connection, data: chunk, timeoutMs: 4_000)

                offset = end
                onProgress(Double(offset) / Double(epdBytes.count))
                if chunkDelayMicroseconds > 0 && offset < epdBytes.count {
                    usleep(chunkDelayMicroseconds)
                }
            }

            // Wait for firmware confirmation: "[CMD] BITMAP_UPLOAD_SUCCESS"
            let ackResult = doneSem.wait(timeout: .now() + ackTimeout)
            if let failure = connection.uploadAbortError() {
                if case .deviceReportedError = failure {
                    firmwareConfirmedCompletion = true
                }
                throw failure
            }
            if ackResult == .timedOut {
                throw SerialPortError.uploadAckTimeout
            }

            firmwareConfirmedCompletion = true
            clearPortCooldown(forPath: connection.path)
            onLog?(.serial, "Streamed 48,000 bytes successfully. Screen refreshing...")
            return .success(())
        } catch {
            return .failure(error)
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
            return connection.isActiveAndVerified
        }

        if connection.isClosedOrInvalidated {
            return false
        }

        // Retry once in case the device was mid-boot or finishing a full E-Paper refresh.
        do {
            try writeAll(on: connection, data: SerialCommand.help.wireData, timeoutMs: 1_000)
        } catch {
            return false
        }

        _ = semaphore.wait(timeout: .now() + secondWait)
        return connection.isActiveAndVerified
    }

    // MARK: - Private Read / Write Helpers

    private func handleReadable(connection: ActiveSerialConnection, fd: Int32) {
        guard !connection.isClosedOrInvalidated else { return }

        var chunk = [UInt8](repeating: 0, count: 1024)

        while !connection.isClosedOrInvalidated {
            let bytesRead = Darwin.read(fd, &chunk, chunk.count)
            if bytesRead > 0 {
                let data = Data(chunk[0..<bytesRead])
                let lines = lineBuffer.append(data)
                for line in lines {
                    guard let event = SerialProtocol.parseLine(line) else { continue }
                    let transition = connection.handleIncomingEvent(event)
                    if transition.clearsPortCooldown {
                        clearPortCooldown(forPath: connection.path)
                    }
                    if transition.shouldForwardEvent {
                        onEventReceived?(event)
                    }
                }
            } else if bytesRead == 0 {
                // With VMIN = 1 and O_NONBLOCK, 0 indicates genuine EOF / hangup.
                onLog?(.serial, "Serial device disconnected.")
                teardownIfCurrent(connection, notifyDisconnect: true)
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
                teardownIfCurrent(connection, notifyDisconnect: true)
                return
            }
        }
    }

    private func preflightCommandError() -> SerialPortError? {
        withManagerLock {
            guard let conn = activeConnection, !conn.isClosedOrInvalidated else {
                return .notConnected
            }
            if let err = conn.commandAdmissionError() {
                return err
            }
            return activeCooldownErrorLocked(forPath: conn.path)
        }
    }

    private func currentActiveConnection() -> ActiveSerialConnection? {
        withManagerLock {
            guard let conn = activeConnection, !conn.isClosedOrInvalidated else { return nil }
            return conn
        }
    }

    private func teardownActiveConnection(notifyDisconnect: Bool) {
        let detached: ActiveSerialConnection? = withManagerLock {
            guard let conn = activeConnection else {
                return nil
            }
            activeConnection = nil
            pendingClosingConnections.append(conn)
            if publishedConnectionID == conn.id {
                publishedConnectionID = nil
                if notifyDisconnect {
                    let callback = _onConnectionChanged
                    callbackQueue.async {
                        callback?(nil)
                    }
                }
            }
            return conn
        }

        guard let conn = detached else { return }
        scheduleCleanupTracking(for: conn)
        conn.invalidate()
    }

    private func teardownIfCurrent(_ connection: ActiveSerialConnection, notifyDisconnect: Bool) {
        let wasCurrent: Bool = withManagerLock {
            guard activeConnection?.id == connection.id else {
                return false
            }
            activeConnection = nil
            pendingClosingConnections.append(connection)
            if publishedConnectionID == connection.id {
                publishedConnectionID = nil
                if notifyDisconnect {
                    let callback = _onConnectionChanged
                    callbackQueue.async {
                        callback?(nil)
                    }
                }
            }
            return true
        }

        if wasCurrent {
            scheduleCleanupTracking(for: connection)
        }
        connection.invalidate()
    }

    private func scheduleCleanupTracking(for connection: ActiveSerialConnection) {
        connection.closeGroup.notify(queue: DispatchQueue.global(qos: .utility)) { [weak self] in
            guard let self else { return }
            self.withManagerLock {
                self.pendingClosingConnections.removeAll { $0.id == connection.id }
            }
        }
    }

    private func waitForPendingClosures(forPath path: String, timeout: TimeInterval) -> Bool {
        let matching: [ActiveSerialConnection] = withManagerLock {
            pendingClosingConnections.filter { $0.path == path }
        }
        guard !matching.isEmpty else { return true }

        let deadline = Date().addingTimeInterval(timeout)
        for conn in matching {
            let remaining = deadline.timeIntervalSinceNow
            guard remaining > 0 else { return false }
            if conn.closeGroup.wait(timeout: .now() + remaining) == .timedOut {
                return false
            }
        }
        return true
    }

    private func setPortCooldown(forPath path: String, duration: TimeInterval) {
        withManagerLock {
            portCooldownUntil[path] = Date().addingTimeInterval(duration)
        }
    }

    private func clearPortCooldown(forPath path: String) {
        withManagerLock {
            portCooldownUntil.removeValue(forKey: path)
        }
    }

    private func cooldownError(forPath path: String) -> SerialPortError? {
        withManagerLock {
            activeCooldownErrorLocked(forPath: path)
        }
    }

    private func activeCooldownErrorLocked(forPath path: String) -> SerialPortError? {
        guard let until = portCooldownUntil[path] else { return nil }
        let remaining = until.timeIntervalSinceNow
        if remaining > 0 {
            return .deviceSyncCooldown(remainingSeconds: max(1, Int(ceil(remaining))))
        }
        portCooldownUntil.removeValue(forKey: path)
        return nil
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
                if connection.isClosedOrInvalidated {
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
