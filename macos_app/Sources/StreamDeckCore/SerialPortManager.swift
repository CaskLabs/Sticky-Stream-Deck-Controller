import Darwin
import Foundation
import IOKit
import IOKit.serial

public enum SerialPortError: LocalizedError {
    case notConnected
    case alreadyUploading
    case openFailed(path: String, code: Int32)
    case portBusy(path: String)
    case configurationFailed(code: Int32)
    case writeFailed(code: Int32)
    case writeTimeout
    case invalidBitmapSize(Int)
    case deviceNotReady
    case deviceReportedError(String)
    case uploadCancelled

    public var errorDescription: String? {
        switch self {
        case .notConnected:
            return "Serial port is not connected."
        case .alreadyUploading:
            return "A bitmap upload is already in progress."
        case .openFailed(let path, let code):
            return "Could not open \(path): \(String(cString: strerror(code))) (errno \(code))."
        case .portBusy(let path):
            return "Serial port \(path) is already in use by another application."
        case .configurationFailed(let code):
            return "Failed to configure 115200 8N1 serial settings: \(String(cString: strerror(code)))."
        case .writeFailed(let code):
            return "Serial write failed: \(String(cString: strerror(code)))."
        case .writeTimeout:
            return "Timed out waiting to write to serial port."
        case .invalidBitmapSize(let count):
            return "Expected 48,000 bitmap bytes, received \(count)."
        case .deviceNotReady:
            return "Device did not respond with READY_FOR_BITMAP. Ensure the reTerminal Sticky firmware is running."
        case .deviceReportedError(let message):
            return "Device error: \(message)"
        case .uploadCancelled:
            return "Bitmap upload was interrupted because the serial connection closed."
        }
    }
}

/// Native macOS POSIX + IOKit USB CDC Serial Manager (115200 baud, 8N1).
public final class SerialPortManager {
    public var onEventReceived: ((SerialIncomingEvent) -> Void)?
    public var onConnectionChanged: ((String?) -> Void)?
    public var onLog: ((LogCategory, String) -> Void)?

    private let ioQueue = DispatchQueue(label: "com.reterminal.streamdeck.serial.io", qos: .userInitiated)
    private let uploadQueue = DispatchQueue(label: "com.reterminal.streamdeck.serial.upload", qos: .userInitiated)
    private let stateLock = NSLock()

    private var fileDescriptor: Int32 = -1
    private var readSource: DispatchSourceRead?
    private var lineBuffer = SerialLineBuffer()
    private var connectedPath: String?

    // Upload handshake state (protected by stateLock)
    private var isUploading = false
    private var readySemaphore: DispatchSemaphore?
    private var doneSemaphore: DispatchSemaphore?
    private var uploadDeviceError: String?
    private var uploadWasCancelled = false

    public init() {}

    deinit {
        disconnect()
    }

    public var isConnected: Bool {
        stateLock.lock()
        defer { stateLock.unlock() }
        return fileDescriptor >= 0
    }

    public var currentPortPath: String? {
        stateLock.lock()
        defer { stateLock.unlock() }
        return connectedPath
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
        return IORegistryEntrySearchCFProperty(service, kIOServicePlane, key as CFString, kCFAllocatorDefault, options)?.takeRetainedValue()
    }

    // MARK: - Connect / Disconnect

    public func connect(to path: String, completion: @escaping (Result<String, Error>) -> Void) {
        ioQueue.async { [weak self] in
            guard let self else { return }

            self.teardownLockedOnIOQueue(notifyDisconnect: false)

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
            withUnsafeMutableBytes(of: &tty.c_cc) { ccBuffer in
                ccBuffer[Int(VMIN)] = 0
                ccBuffer[Int(VTIME)] = 0
            }

            guard Darwin.tcsetattr(fd, TCSANOW, &tty) == 0 else {
                let err = errno
                Darwin.close(fd)
                completion(.failure(SerialPortError.configurationFailed(code: err)))
                return
            }

            Darwin.tcflush(fd, TCIOFLUSH)

            let source = DispatchSource.makeReadSource(fileDescriptor: fd, queue: self.ioQueue)
            source.setEventHandler { [weak self] in
                self?.handleReadable(fd: fd)
            }
            source.setCancelHandler { [weak self] in
                self?.closeDescriptorSafely(fd)
            }

            self.stateLock.lock()
            self.fileDescriptor = fd
            self.connectedPath = path
            self.readSource = source
            self.lineBuffer.reset()
            self.stateLock.unlock()

            source.resume()

            self.onConnectionChanged?(path)
            completion(.success(path))
        }
    }

    public func disconnect() {
        ioQueue.async { [weak self] in
            self?.teardownLockedOnIOQueue(notifyDisconnect: true)
        }
    }

    // MARK: - Commands & Bitmap Streaming

    public func sendCommand(_ command: SerialCommand, completion: ((Result<Void, Error>) -> Void)? = nil) {
        ioQueue.async { [weak self] in
            guard let self else { return }

            self.stateLock.lock()
            let fd = self.fileDescriptor
            let uploading = self.isUploading
            self.stateLock.unlock()

            guard fd >= 0 else {
                completion?(.failure(SerialPortError.notConnected))
                return
            }
            guard !uploading else {
                completion?(.failure(SerialPortError.alreadyUploading))
                return
            }

            do {
                try self.writeAll(data: command.wireData, expectedFD: fd, timeoutMs: 2_000)
                completion?(.success(()))
            } catch {
                completion?(.failure(error))
            }
        }
    }

    /// Streams a 48,000-byte 1-bit monochrome bitmap using the firmware's UPLOAD_BITMAP handshake.
    public func uploadBitmap(
        _ epdBytes: Data,
        onProgress: @escaping (Double) -> Void,
        completion: @escaping (Result<Void, Error>) -> Void
    ) {
        guard epdBytes.count == EpdBitmapEngine.byteCount else {
            completion(.failure(SerialPortError.invalidBitmapSize(epdBytes.count)))
            return
        }

        uploadQueue.async { [weak self] in
            guard let self else { return }

            let readySem = DispatchSemaphore(value: 0)
            let doneSem = DispatchSemaphore(value: 0)

            self.stateLock.lock()
            guard self.fileDescriptor >= 0 else {
                self.stateLock.unlock()
                completion(.failure(SerialPortError.notConnected))
                return
            }
            guard !self.isUploading else {
                self.stateLock.unlock()
                completion(.failure(SerialPortError.alreadyUploading))
                return
            }
            let currentFD = self.fileDescriptor
            self.isUploading = true
            self.readySemaphore = readySem
            self.doneSemaphore = doneSem
            self.uploadDeviceError = nil
            self.uploadWasCancelled = false
            self.stateLock.unlock()

            defer {
                self.stateLock.lock()
                self.isUploading = false
                self.readySemaphore = nil
                self.doneSemaphore = nil
                self.uploadDeviceError = nil
                self.uploadWasCancelled = false
                self.stateLock.unlock()
            }

            do {
                self.onLog?(.serial, "Initiating UPLOAD_BITMAP (48,000 bytes)...")
                let headerCmd = SerialCommand.uploadBitmap(byteCount: epdBytes.count)
                try self.writeAll(data: headerCmd.wireData, expectedFD: currentFD, timeoutMs: 2_000)

                // Wait for ESP32 firmware handshake: "[CMD] READY_FOR_BITMAP"
                let readyResult = readySem.wait(timeout: .now() + .milliseconds(2_500))
                if let failure = self.checkUploadAbortState() {
                    throw failure
                }
                if readyResult == .timedOut {
                    throw SerialPortError.deviceNotReady
                }

                // Stream 48,000 bytes in 1,000-byte paced chunks to keep ESP32-S3 USB CDC RX happy.
                let chunkSize = 1_000
                var offset = 0
                while offset < epdBytes.count {
                    if let failure = self.checkUploadAbortState() {
                        throw failure
                    }

                    let end = min(offset + chunkSize, epdBytes.count)
                    let chunk = epdBytes.subdata(in: offset..<end)
                    try self.writeAll(data: chunk, expectedFD: currentFD, timeoutMs: 4_000)

                    offset = end
                    onProgress(Double(offset) / Double(epdBytes.count))
                    usleep(10_000) // 10ms pacing matches firmware USB CDC receive cadence
                }

                // Wait for firmware confirmation: "[CMD] BITMAP_UPLOAD_SUCCESS"
                let doneResult = doneSem.wait(timeout: .now() + .seconds(10))
                if let failure = self.checkUploadAbortState() {
                    throw failure
                }
                if doneResult == .timedOut {
                    self.onLog?(.serial, "Streamed 48,000 bytes (awaiting screen refresh).")
                } else {
                    self.onLog?(.serial, "Streamed 48,000 bytes successfully. Screen refreshing...")
                }

                completion(.success(()))
            } catch {
                completion(.failure(error))
            }
        }
    }

    // MARK: - Private I/O Helpers

    private func handleReadable(fd: Int32) {
        var chunk = [UInt8](repeating: 0, count: 1024)

        while true {
            let bytesRead = Darwin.read(fd, &chunk, chunk.count)
            if bytesRead > 0 {
                let data = Data(chunk[0..<bytesRead])
                let lines = lineBuffer.append(data)
                for line in lines {
                    guard let event = SerialProtocol.parseLine(line) else { continue }
                    handleHandshakeSignalIfNeeded(event)
                    onEventReceived?(event)
                }
            } else if bytesRead == 0 {
                // EOF: USB CDC device disconnected.
                onLog?(.serial, "Serial device disconnected.")
                teardownLockedOnIOQueue(notifyDisconnect: true)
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
                teardownLockedOnIOQueue(notifyDisconnect: true)
                return
            }
        }
    }

    private func handleHandshakeSignalIfNeeded(_ event: SerialIncomingEvent) {
        stateLock.lock()
        defer { stateLock.unlock() }
        guard isUploading else { return }

        switch event {
        case .readyForBitmap:
            readySemaphore?.signal()
        case .bitmapUploadSuccess:
            doneSemaphore?.signal()
        case .commandError(let msg):
            uploadDeviceError = msg
            readySemaphore?.signal()
            doneSemaphore?.signal()
        default:
            break
        }
    }

    private func checkUploadAbortState() -> Error? {
        stateLock.lock()
        defer { stateLock.unlock() }

        if uploadWasCancelled || fileDescriptor < 0 {
            return SerialPortError.uploadCancelled
        }
        if let errMsg = uploadDeviceError {
            return SerialPortError.deviceReportedError(errMsg)
        }
        return nil
    }

    private func teardownLockedOnIOQueue(notifyDisconnect: Bool) {
        stateLock.lock()
        let hadConnection = (fileDescriptor >= 0 || connectedPath != nil)
        let source = readSource
        readSource = nil
        connectedPath = nil
        if isUploading {
            uploadWasCancelled = true
            readySemaphore?.signal()
            doneSemaphore?.signal()
        }
        stateLock.unlock()

        if let source {
            source.cancel()
        }

        if notifyDisconnect && hadConnection {
            onConnectionChanged?(nil)
        }
    }

    private func closeDescriptorSafely(_ fdToClose: Int32) {
        stateLock.lock()
        if fileDescriptor == fdToClose {
            fileDescriptor = -1
        }
        Darwin.close(fdToClose)
        stateLock.unlock()
    }

    private func writeAll(data: Data, expectedFD: Int32, timeoutMs: Int32) throws {
        var totalWritten = 0
        let totalCount = data.count

        try data.withUnsafeBytes { rawBuffer in
            guard let basePtr = rawBuffer.baseAddress else { return }

            while totalWritten < totalCount {
                stateLock.lock()
                let activeFD = fileDescriptor
                guard activeFD == expectedFD && activeFD >= 0 else {
                    stateLock.unlock()
                    throw SerialPortError.notConnected
                }

                let remaining = totalCount - totalWritten
                let written = Darwin.write(activeFD, basePtr.advanced(by: totalWritten), remaining)
                let err = errno
                stateLock.unlock()

                if written > 0 {
                    totalWritten += written
                    continue
                }

                if written == -1 && err == EINTR {
                    continue
                }

                if written == -1 && (err == EAGAIN || err == EWOULDBLOCK) {
                    var pfd = pollfd(fd: expectedFD, events: Int16(POLLOUT), revents: 0)
                    let pollResult = Darwin.poll(&pfd, 1, timeoutMs)
                    if pollResult == 0 {
                        throw SerialPortError.writeTimeout
                    }
                    if pollResult < 0 {
                        if errno == EINTR { continue }
                        throw SerialPortError.writeFailed(code: errno)
                    }
                    continue
                }

                throw SerialPortError.writeFailed(code: err)
            }
        }
    }
}
