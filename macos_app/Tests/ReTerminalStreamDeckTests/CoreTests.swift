import CoreGraphics
import Darwin
import Foundation
import XCTest
@testable import StreamDeckCore

final class CoreTests: XCTestCase {
    // MARK: - Config & Model Tests

    func testMacOSDefaultsHave15OrderedButtons() {
        let cfg = AppConfig.macOSDefaults()
        XCTAssertEqual(cfg.buttons.count, 15)
        XCTAssertEqual(cfg.buttons.map(\.id), Array(1...15))
        XCTAssertEqual(cfg.buttons[0].name, "Discord")
        XCTAssertEqual(cfg.buttons[11].actionType, .mediaControl)
        XCTAssertEqual(cfg.buttons[11].target, MediaAction.playPause.rawValue)
        XCTAssertFalse(cfg.useCustomImage)
        XCTAssertFalse(cfg.startInMenuBar)
        XCTAssertTrue(cfg.minimizeToTray)
    }

    func testStartInMenuBarConfigRoundTripAndDefaultFallback() throws {
        var cfg = AppConfig.macOSDefaults()
        cfg.startInMenuBar = true
        let encoded = try JSONEncoder().encode(cfg)
        let decoded = try JSONDecoder().decode(AppConfig.self, from: encoded)
        XCTAssertTrue(decoded.startInMenuBar)

        let minimalJSON = Data("{\"minimizeToTray\":true}".utf8)
        let legacyDecoded = try JSONDecoder().decode(AppConfig.self, from: minimalJSON)
        XCTAssertFalse(legacyDecoded.startInMenuBar)
        XCTAssertTrue(legacyDecoded.minimizeToTray)
    }

    func testWindowsConfigImportMapsComPortToAuto() throws {
        let windowsJSON = """
        {
          "autoConnectSerial": true,
          "lastComPort": "COM14",
          "minimizeToTray": true,
          "showNotifications": false,
          "customImagePath": "D:\\\\custom_ui_800x480.png",
          "buttons": [
            {"id": 1, "name": "Discord", "actionType": "LaunchApp", "target": "Discord.exe", "arguments": "", "workingDir": ""},
            {"id": 2, "name": "WhatsApp", "actionType": "OpenUrl", "target": "https://web.whatsapp.com", "arguments": "", "workingDir": ""}
          ]
        }
        """

        let decoded = try JSONDecoder().decode(AppConfig.self, from: Data(windowsJSON.utf8))
        XCTAssertEqual(decoded.lastSerialPort, "AUTO")
        XCTAssertEqual(decoded.buttons.count, 15)
        XCTAssertEqual(decoded.buttons[0].name, "Discord")
        XCTAssertEqual(decoded.buttons[1].actionType, .openUrl)
        XCTAssertEqual(decoded.buttons[14].id, 15)
    }

    func testSparseButtonIDsDoNotDuplicateActions() throws {
        let sparseJSON = """
        {
          "buttons": [
            {"id": 2, "name": "Only Two", "actionType": "OpenUrl", "target": "https://example.com"},
            {"id": 2, "name": "Duplicate Two", "actionType": "RunCommand", "target": "echo dup"},
            {"id": 99, "name": "Out of Range", "actionType": "RunCommand", "target": "echo bad"}
          ]
        }
        """

        let decoded = try JSONDecoder().decode(AppConfig.self, from: Data(sparseJSON.utf8))
        XCTAssertEqual(decoded.buttons.count, 15)
        XCTAssertEqual(decoded.buttons[0].id, 1)
        XCTAssertEqual(decoded.buttons[0].name, "Button #1")
        XCTAssertEqual(decoded.buttons[0].target, "")
        XCTAssertEqual(decoded.buttons[1].id, 2)
        XCTAssertEqual(decoded.buttons[1].name, "Only Two")
        XCTAssertEqual(decoded.buttons[1].target, "https://example.com")
        XCTAssertEqual(decoded.buttons[2].id, 3)
        XCTAssertEqual(decoded.buttons[2].target, "")
    }

    func testMalformedConfigIsPreservedAndBackedUpOnLaterSave() throws {
        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let store = ConfigStore(baseDirectoryURL: tempDir)
        try store.ensureSupportDirectory()
        let brokenContent = "{ this is not valid json !!"
        try brokenContent.write(to: store.configFileURL, atomically: true, encoding: .utf8)

        let loadResult = store.loadConfigWithStatus()
        XCTAssertNotNil(loadResult.warning)
        XCTAssertTrue(loadResult.hasCorruptedConfigOnDisk)
        XCTAssertEqual(loadResult.config.buttons.count, 15)

        // Original corrupted file must remain intact on disk after loading.
        let diskAfterLoad = try String(contentsOf: store.configFileURL, encoding: .utf8)
        XCTAssertEqual(diskAfterLoad, brokenContent)

        // Saving a valid config backs up the corrupted file first.
        try store.saveConfig(loadResult.config)
        let entries = try FileManager.default.contentsOfDirectory(atPath: tempDir.path)
        XCTAssertTrue(entries.contains(where: { $0.hasPrefix("streamdeck_config.corrupted-") }))
    }

    func testPersistentFactoryResetIgnoresStaleCustomPNG() throws {
        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let store = ConfigStore(baseDirectoryURL: tempDir)
        try store.ensureSupportDirectory()
        try Data([0x89, 0x50, 0x4E, 0x47]).write(to: store.customImageFileURL)

        var cfg = AppConfig.macOSDefaults()
        cfg.useCustomImage = false
        cfg.customImagePath = ""
        try store.saveConfig(cfg)

        let reloaded = store.loadConfig()
        XCTAssertFalse(reloaded.useCustomImage)
        XCTAssertNil(store.findCustomImageURL(configuredPath: reloaded.customImagePath, useCustomImage: reloaded.useCustomImage))

        cfg.useCustomImage = true
        XCTAssertEqual(
            store.findCustomImageURL(configuredPath: cfg.customImagePath, useCustomImage: cfg.useCustomImage),
            store.customImageFileURL
        )
    }

    // MARK: - Protocol & Tokenizer Tests

    func testSerialProtocolRequiresStrictButtonFormatAndIdentifiesFirmware() {
        XCTAssertEqual(
            SerialProtocol.parseLine("[StreamDeck] Button 1 (Discord) pressed"),
            .buttonPressed(buttonNumber: 1, label: "Discord")
        )
        XCTAssertEqual(
            SerialProtocol.parseLine("[StreamDeck] Button 15 (Volume Up) pressed\r"),
            .buttonPressed(buttonNumber: 15, label: "Volume Up")
        )
        // Missing `pressed` suffix or missing label must not trigger button actions.
        XCTAssertEqual(
            SerialProtocol.parseLine("[StreamDeck] Button 1 debug info"),
            .hardwareLog("[StreamDeck] Button 1 debug info")
        )
        XCTAssertEqual(
            SerialProtocol.parseLine("[StreamDeck] Button 99 (Invalid) pressed"),
            .hardwareLog("[StreamDeck] Button 99 (Invalid) pressed")
        )
        XCTAssertEqual(
            SerialProtocol.parseLine("--- Stream Deck Serial Commands ---"),
            .firmwareHelpBanner("--- Stream Deck Serial Commands ---")
        )
        // Boot banners alone must not satisfy HELP verification.
        XCTAssertEqual(
            SerialProtocol.parseLine("Seeed Studio reTerminal Sticky - Stream Deck"),
            .hardwareLog("Seeed Studio reTerminal Sticky - Stream Deck")
        )
        XCTAssertEqual(
            SerialProtocol.parseLine("[CMD] READY_FOR_BITMAP"),
            .readyForBitmap
        )
        XCTAssertEqual(
            SerialProtocol.parseLine("[CMD] BITMAP_UPLOAD_SUCCESS"),
            .bitmapUploadSuccess
        )
        XCTAssertEqual(
            SerialProtocol.parseLine("[CMD] ERROR: Timeout reading bitmap"),
            .commandError("Timeout reading bitmap")
        )
    }

    func testSerialLineBufferHandlesFragmentedChunks() {
        var buffer = SerialLineBuffer()
        XCTAssertEqual(buffer.append(Data("[StreamDeck] But".utf8)), [])
        XCTAssertEqual(
            buffer.append(Data("ton 7 (VS Code) pressed\r\n[CMD] READY_FOR_BITMAP\npartial".utf8)),
            ["[StreamDeck] Button 7 (VS Code) pressed", "[CMD] READY_FOR_BITMAP"]
        )
        XCTAssertEqual(buffer.append(Data(" tail\n".utf8)), ["partial tail"])
    }

    func testArgumentTokenizerRespectsQuotesAndEscapes() {
        let tokens = ArgumentTokenizer.split("--folder \"/Users/demo/My Project\" 'single arg' escaped\\ space")
        XCTAssertEqual(tokens, ["--folder", "/Users/demo/My Project", "single arg", "escaped space"])
    }

    // MARK: - ActionExecutor Tests (URL Schemes, Working Dir Validation, Large Stderr)

    func testNormalizeURLSupportsOpaqueAndStandardSchemes() {
        XCTAssertEqual(ActionExecutor.normalizeURL("mailto:user@example.com")?.absoluteString, "mailto:user@example.com")
        XCTAssertEqual(ActionExecutor.normalizeURL("mailto:123@example.com")?.absoluteString, "mailto:123@example.com")
        XCTAssertEqual(ActionExecutor.normalizeURL("tel:+49123456")?.absoluteString, "tel:+49123456")
        XCTAssertEqual(ActionExecutor.normalizeURL("tel:12345")?.absoluteString, "tel:12345")
        XCTAssertEqual(ActionExecutor.normalizeURL("custom:9999")?.absoluteString, "custom:9999")
        XCTAssertEqual(ActionExecutor.normalizeURL("obsidian://open?vault=Notes")?.absoluteString, "obsidian://open?vault=Notes")
        XCTAssertEqual(ActionExecutor.normalizeURL("https://github.com")?.absoluteString, "https://github.com")
        XCTAssertEqual(ActionExecutor.normalizeURL("github.com/seeed")?.absoluteString, "https://github.com/seeed")
        XCTAssertEqual(ActionExecutor.normalizeURL("localhost:3000/test")?.absoluteString, "https://localhost:3000/test")
        XCTAssertEqual(ActionExecutor.normalizeURL("example.com:8080/api")?.absoluteString, "https://example.com:8080/api")
    }

    func testShellCommandLargeStderrDoesNotDeadlock() {
        let executor = ActionExecutor()
        let exp = expectation(description: "Verbose stderr command exits without pipe deadlock")

        // Emit ~160 KB to stderr (well above macOS 64 KB pipe capacity) and fail with exit code 1.
        let button = ButtonConfig(
            id: 1,
            name: "Verbose Stderr",
            actionType: .runCommand,
            target: "python3 -c 'import sys; sys.stderr.write(\"E\" * 163840); sys.exit(1)'"
        )

        executor.execute(button) { result in
            switch result {
            case .success:
                XCTFail("Expected non-zero exit status to fail")
            case .failure(let error):
                XCTAssertTrue(error.localizedDescription.contains("[stderr truncated]"))
            }
            exp.fulfill()
        }

        wait(for: [exp], timeout: 5.0)
    }

    func testShellCommandRejectsInvalidWorkingDirectory() {
        let executor = ActionExecutor()
        let exp = expectation(description: "Invalid working directory fails explicitly")

        let button = ButtonConfig(
            id: 2,
            name: "Invalid Dir",
            actionType: .runCommand,
            target: "echo hi",
            workingDir: "/nonexistent/path/\(UUID().uuidString)"
        )

        executor.execute(button) { result in
            switch result {
            case .success:
                XCTFail("Expected invalid working directory to fail")
            case .failure(let error):
                XCTAssertTrue(error.localizedDescription.contains("Working directory"))
            }
            exp.fulfill()
        }

        wait(for: [exp], timeout: 5.0)
    }

    // MARK: - Asymmetric Bitmap Packing, Cropping, Dithering & Strict Header Parsing

    func testAsymmetricImagePackingCornerOrientationAndCrops() throws {
        // Construct an asymmetric 800x480 RGBA image:
        // - Top-left pixel (0,0): BLACK
        // - Top-right pixel (799,0): WHITE
        // - Bottom-left pixel (0,479): WHITE
        // - Bottom-right pixel (799,479): BLACK
        // - Inside Button #1 (rect 12,14,147,141): top-left pixel (12,14) BLACK, rest WHITE
        // - Inside Button #15 (rect 638,325,147,141): bottom-right pixel (784,465) BLACK, rest WHITE
        let width = EpdBitmapEngine.width
        let height = EpdBitmapEngine.height
        var rgba = [UInt8](repeating: 255, count: width * height * 4)

        func setBlack(x: Int, y: Int) {
            let px = (y * width + x) * 4
            rgba[px] = 0
            rgba[px + 1] = 0
            rgba[px + 2] = 0
            rgba[px + 3] = 255
        }

        setBlack(x: 0, y: 0)
        setBlack(x: width - 1, y: height - 1)
        setBlack(x: 12, y: 14)
        setBlack(x: 638 + 146, y: 325 + 140)

        let source = try XCTUnwrap(makeTestCGImage(rgba: rgba, width: width, height: height))
        let packed = try XCTUnwrap(EpdBitmapEngine.convertToEpd1BitBytes(from: source))
        XCTAssertEqual(packed.count, EpdBitmapEngine.byteCount)

        // MSB-first, 1 = White, 0 = Black:
        // (0,0) black => bit 7 of byte 0 is 0 => 0x7F
        XCTAssertEqual(packed[0], 0x7F)
        // (799,0) white => bit 0 of byte 99 is 1 => 0xFF
        XCTAssertEqual(packed[99], 0xFF)
        // (0,479) white => bit 7 of byte (479 * 100) is 1 => 0xFF
        XCTAssertEqual(packed[479 * 100], 0xFF)
        // (799,479) black => bit 0 of last byte is 0 => 0xFE
        XCTAssertEqual(packed[479 * 100 + 99], 0xFE)

        // Verify crop coordinates match top-left origin without vertical flip
        let btn1Crop = try XCTUnwrap(EpdBitmapEngine.croppedButtonImage(from: source, buttonIndex: 0))
        XCTAssertEqual(btn1Crop.width, 147)
        XCTAssertEqual(btn1Crop.height, 141)
        XCTAssertEqual(pixelLuminance(in: btn1Crop, x: 0, y: 0), 0)
        XCTAssertEqual(pixelLuminance(in: btn1Crop, x: 146, y: 140), 255)

        let btn15Crop = try XCTUnwrap(EpdBitmapEngine.croppedButtonImage(from: source, buttonIndex: 14))
        XCTAssertEqual(btn15Crop.width, 147)
        XCTAssertEqual(btn15Crop.height, 141)
        XCTAssertEqual(pixelLuminance(in: btn15Crop, x: 0, y: 0), 255)
        XCTAssertEqual(pixelLuminance(in: btn15Crop, x: 146, y: 140), 0)
    }

    func testDitherConvertsMidGrayToMixedBlackAndWhiteMonochrome() throws {
        let width = 80
        let height = 48
        var rgba = [UInt8](repeating: 255, count: width * height * 4)
        for i in 0..<(width * height) {
            let px = i * 4
            rgba[px] = 128
            rgba[px + 1] = 128
            rgba[px + 2] = 128
            rgba[px + 3] = 255
        }

        let grayImage = try XCTUnwrap(makeTestCGImage(rgba: rgba, width: width, height: height))
        let dithered = try XCTUnwrap(EpdBitmapEngine.ditherTo800x480Monochrome(source: grayImage))
        XCTAssertEqual(dithered.width, 800)
        XCTAssertEqual(dithered.height, 480)

        let packed = try XCTUnwrap(EpdBitmapEngine.convertToEpd1BitBytes(from: dithered))
        let whiteBitCount = packed.reduce(0) { $0 + $1.nonzeroBitCount }
        let totalPixels = 800 * 480
        // 50% gray should dither to roughly half white / half black pixels.
        XCTAssertGreaterThan(whiteBitCount, totalPixels / 3)
        XCTAssertLessThan(whiteBitCount, (totalPixels * 2) / 3)
    }

    func testStrictHeaderParsingRejectsExtraBytesAndWrongSymbols() throws {
        let validBytes = Data(repeating: 0xA5, count: EpdBitmapEngine.byteCount)
        let validHeader = try EpdBitmapEngine.formatBitmapHeader(validBytes)
        XCTAssertEqual(EpdBitmapEngine.parseHeaderBytes(from: validHeader), validBytes)

        // Extra byte must be rejected
        let extraByteHeader = validHeader.replacingOccurrences(of: "};", with: ", 0x00};")
        XCTAssertNil(EpdBitmapEngine.parseHeaderBytes(from: extraByteHeader))

        // Unrelated or longer symbol names must be rejected
        let wrongSymbolHeader = validHeader.replacingOccurrences(of: "image_g1650_bits", with: "my_image_g1650_bits")
        XCTAssertNil(EpdBitmapEngine.parseHeaderBytes(from: wrongSymbolHeader))

        // Interior empty tokens must be rejected
        let emptyTokenHeader = validHeader.replacingOccurrences(of: "0xa5, 0xa5", with: "0xa5, , 0xa5", options: [], range: validHeader.range(of: "0xa5, 0xa5"))
        XCTAssertNil(EpdBitmapEngine.parseHeaderBytes(from: emptyTokenHeader))

        // Hex bytes inside CRLF line comments and block comments must be ignored
        let commentedHeader = validHeader
            .replacingOccurrences(of: "\n", with: "\r\n")
            .replacingOccurrences(
                of: "static const unsigned char PROGMEM image_g1650_bits[48000] = {",
                with: "// fake image_g1650_bits[48000] = { 0x00 }\r\nstatic const unsigned char PROGMEM image_g1650_bits[48000] = { // 0xde 0xad\r\n/* 0xbe, 0xef */"
            )
        XCTAssertEqual(EpdBitmapEngine.parseHeaderBytes(from: commentedHeader), validBytes)
    }

    // MARK: - Darwin Pseudo-Terminal SerialPortManager Regression Tests

    func testPTYFragmentedReadsIdleStabilityAndExclusiveReconnect() throws {
        let pty = try openPseudoTerminal()
        var masterFD: Int32 = pty.masterFD
        defer {
            if masterFD >= 0 { Darwin.close(masterFD) }
        }

        let manager = SerialPortManager()

        let buttonExp = expectation(description: "Fragmented button line parsed without dropping connection")
        let disconnectExp = expectation(description: "Master close triggers disconnect")

        manager.onEventReceived = { event in
            if case .buttonPressed(3, "Autodesk / CAD") = event {
                buttonExp.fulfill()
            }
        }
        manager.onConnectionChanged = { path in
            if path == nil {
                disconnectExp.fulfill()
            }
        }

        // Connect without HELP probe to test transport stability & VMIN=1 idle reads directly.
        let connectExp = expectation(description: "Connected to PTY")
        manager.connect(to: pty.slavePath, verifyFirmware: false) { result in
            if case .failure(let error) = result {
                XCTFail("Connect failed: \(error)")
            }
            connectExp.fulfill()
        }
        wait(for: [connectExp], timeout: 2.0)

        // Write fragmented chunks separated by idle intervals (regression test for C2 VMIN=0 EOF bug).
        writeToFD(masterFD, Data("[StreamDeck] But".utf8))
        usleep(50_000)
        XCTAssertTrue(manager.isConnected, "Idle read must not disconnect serial port")
        writeToFD(masterFD, Data("ton 3 (Autodesk / CAD) pressed\r\n".utf8))

        wait(for: [buttonExp], timeout: 2.0)
        usleep(80_000)
        XCTAssertTrue(manager.isConnected, "Connection must remain open after draining read buffer")

        // Verify disconnect + immediate exclusive reopen on same PTY slave succeeds (regression test for H2).
        manager.disconnect()
        wait(for: [disconnectExp], timeout: 2.0)

        // Clear callback before reconnect/teardown so disconnectExp is not over-fulfilled.
        manager.onConnectionChanged = nil

        let reconnectExp = expectation(description: "Reconnected cleanly after TIOCEXCL release")
        manager.connect(to: pty.slavePath, verifyFirmware: false) { result in
            if case .failure(let error) = result {
                XCTFail("Reconnect failed: \(error)")
            }
            reconnectExp.fulfill()
        }
        wait(for: [reconnectExp], timeout: 2.0)
        XCTAssertTrue(manager.isConnected)
        manager.disconnect()
    }

    func testPTYFirmwareVerificationRejectsRogueButtonWithoutHelpAndAcceptsStickyHelp() throws {
        // 1. Rogue/unrelated device emitting a button line WITHOUT answering HELP must fail
        //    verification and NEVER forward button events (regression test for H1).
        let roguePTY = try openPseudoTerminal()
        defer { Darwin.close(roguePTY.masterFD) }

        let manager = SerialPortManager()
        manager.onEventReceived = { event in
            if case .buttonPressed = event {
                XCTFail("Unverified device must never forward buttonPressed events")
            }
        }

        DispatchQueue.global().async {
            if self.readLineFromFD(roguePTY.masterFD, timeoutSeconds: 1.0) != nil {
                self.writeToFD(roguePTY.masterFD, Data("[StreamDeck] Button 1 (Discord) pressed\n".utf8))
            }
        }

        let failExp = expectation(description: "Rogue device fails firmware verification")
        manager.connect(to: roguePTY.slavePath, verifyFirmware: true, verificationTimeout: 0.45) { result in
            switch result {
            case .success:
                XCTFail("Device that does not answer HELP must not pass verification")
            case .failure(let error):
                XCTAssertEqual(error as? SerialPortError, .firmwareVerificationFailed(path: roguePTY.slavePath))
            }
            failExp.fulfill()
        }
        wait(for: [failExp], timeout: 2.0)
        XCTAssertFalse(manager.isConnected)
        manager.onEventReceived = nil

        // 2. Simulated Sticky firmware responds to HELP and passes verification without deadlock.
        let stickyPTY = try openPseudoTerminal()
        defer { Darwin.close(stickyPTY.masterFD) }

        DispatchQueue.global().async {
            if let line = self.readLineFromFD(stickyPTY.masterFD, timeoutSeconds: 2.0), line == "HELP" {
                self.writeToFD(stickyPTY.masterFD, Data("--- Stream Deck Serial Commands ---\n".utf8))
            }
        }

        let passExp = expectation(description: "Verified Sticky firmware connects")
        manager.connect(to: stickyPTY.slavePath, verifyFirmware: true, verificationTimeout: 1.5) { result in
            if case .failure(let error) = result {
                XCTFail("Verified firmware should connect: \(error)")
            }
            passExp.fulfill()
        }
        wait(for: [passExp], timeout: 3.0)
        XCTAssertTrue(manager.isConnected)
        manager.disconnect()
    }

    func testPTYUploadProtocolsMissingReadyMissingAckDeviceErrorAndConcurrentCommandRejection() throws {
        let payload = Data((0..<EpdBitmapEngine.byteCount).map { UInt8($0 & 0xFF) })

        // Case 1: Missing READY_FOR_BITMAP returns .deviceNotReady
        do {
            let pty = try openPseudoTerminal()
            defer { Darwin.close(pty.masterFD) }
            let manager = SerialPortManager()

            let connExp = expectation(description: "connect case 1")
            manager.connect(to: pty.slavePath, verifyFirmware: false) { _ in connExp.fulfill() }
            wait(for: [connExp], timeout: 2.0)

            let uploadExp = expectation(description: "missing READY fails")
            manager.uploadBitmap(payload, chunkDelayMicroseconds: 0, readyTimeout: 0.3, ackTimeout: 0.3, onProgress: { _ in }) { result in
                if case .failure(let error) = result {
                    XCTAssertEqual(error as? SerialPortError, .deviceNotReady)
                } else {
                    XCTFail("Expected deviceNotReady failure")
                }
                uploadExp.fulfill()
            }
            wait(for: [uploadExp], timeout: 2.0)

            // H4 regression: verified reconnect must be blocked by per-port cooldown before sending HELP,
            // and unverified reconnect must still block subsequent commands during cooldown.
            manager.disconnect()

            let verifiedReconnExp = expectation(description: "verified reconnect blocked during recovery cooldown")
            manager.connect(to: pty.slavePath, verifyFirmware: true, verificationTimeout: 0.5) { result in
                if case .failure(let error) = result,
                   case .deviceSyncCooldown = error as? SerialPortError {
                    // Expected: did not open port or send HELP during cooldown
                } else {
                    XCTFail("Expected deviceSyncCooldown on verified reconnect, got \(result)")
                }
                verifiedReconnExp.fulfill()
            }
            wait(for: [verifiedReconnExp], timeout: 2.0)

            let reconnExp = expectation(description: "unverified reconnect case 1")
            manager.connect(to: pty.slavePath, verifyFirmware: false) { _ in reconnExp.fulfill() }
            wait(for: [reconnExp], timeout: 2.0)

            let cooldownExp = expectation(description: "command blocked during per-port recovery cooldown")
            manager.sendCommand(.beep) { result in
                if case .failure(let error) = result,
                   case .deviceSyncCooldown = error as? SerialPortError {
                    // Expected cooldown protection
                } else {
                    XCTFail("Expected deviceSyncCooldown after interrupted upload, got \(result)")
                }
                cooldownExp.fulfill()
            }
            wait(for: [cooldownExp], timeout: 2.0)
            manager.disconnect()
        }

        // Case 2: Missing BITMAP_UPLOAD_SUCCESS returns .uploadAckTimeout (regression test for H4)
        do {
            let pty = try openPseudoTerminal()
            defer { Darwin.close(pty.masterFD) }
            let manager = SerialPortManager()

            let connExp = expectation(description: "connect case 2")
            manager.connect(to: pty.slavePath, verifyFirmware: false) { _ in connExp.fulfill() }
            wait(for: [connExp], timeout: 2.0)

            DispatchQueue.global().async {
                _ = self.readLineFromFD(pty.masterFD, timeoutSeconds: 2.0)
                self.writeToFD(pty.masterFD, Data("[CMD] READY_FOR_BITMAP\n".utf8))
                _ = self.readExactFromFD(pty.masterFD, count: EpdBitmapEngine.byteCount, timeoutSeconds: 3.0)
                // Deliberately omit BITMAP_UPLOAD_SUCCESS
            }

            let uploadExp = expectation(description: "missing ack fails with uploadAckTimeout")
            manager.uploadBitmap(payload, chunkSize: 1024, chunkDelayMicroseconds: 0, readyTimeout: 1.0, ackTimeout: 0.4, onProgress: { _ in }) { result in
                if case .failure(let error) = result {
                    XCTAssertEqual(error as? SerialPortError, .uploadAckTimeout)
                } else {
                    XCTFail("Expected uploadAckTimeout failure")
                }
                uploadExp.fulfill()
            }
            wait(for: [uploadExp], timeout: 5.0)
            manager.disconnect()
        }

        // Case 3: Full success + concurrent command rejection during active upload (regression test for H3)
        do {
            let pty = try openPseudoTerminal()
            defer { Darwin.close(pty.masterFD) }
            let manager = SerialPortManager()

            let connExp = expectation(description: "connect case 3")
            manager.connect(to: pty.slavePath, verifyFirmware: false) { _ in connExp.fulfill() }
            wait(for: [connExp], timeout: 2.0)

            let simExp = expectation(description: "simulated firmware receives exact 48KB")

            DispatchQueue.global().async {
                if let header = self.readLineFromFD(pty.masterFD, timeoutSeconds: 2.0) {
                    XCTAssertTrue(header.hasPrefix("UPLOAD_BITMAP"))
                    self.writeToFD(pty.masterFD, Data("[CMD] READY_FOR_BITMAP\n".utf8))
                    let received = self.readExactFromFD(pty.masterFD, count: EpdBitmapEngine.byteCount, timeoutSeconds: 5.0)
                    XCTAssertEqual(received, payload)
                    self.writeToFD(pty.masterFD, Data("[CMD] BITMAP_UPLOAD_SUCCESS\n".utf8))
                } else {
                    XCTFail("Did not receive UPLOAD_BITMAP header")
                }
                simExp.fulfill()
            }

            let uploadExp = expectation(description: "upload succeeds")
            let concurrentCmdExp = expectation(description: "concurrent command rejected while uploading")
            let concurrentCheckOnce = OnceFlag()

            manager.uploadBitmap(payload, chunkSize: 512, chunkDelayMicroseconds: 500, readyTimeout: 2.0, ackTimeout: 2.0, onProgress: { _ in
                if concurrentCheckOnce.tryAcquire() {
                    manager.sendCommand(.beep) { cmdResult in
                        if case .failure(let error) = cmdResult {
                            XCTAssertEqual(error as? SerialPortError, .alreadyUploading)
                        } else {
                            XCTFail("Concurrent command must be rejected during active bitmap upload")
                        }
                        concurrentCmdExp.fulfill()
                    }
                }
            }) { result in
                if case .failure(let error) = result {
                    XCTFail("Upload failed unexpectedly: \(error)")
                }
                uploadExp.fulfill()
            }

            wait(for: [simExp, concurrentCmdExp, uploadExp], timeout: 8.0)
            manager.disconnect()
        }

        // Case 4: Explicit [CMD] ERROR: during upload returns .deviceReportedError
        do {
            let pty = try openPseudoTerminal()
            defer { Darwin.close(pty.masterFD) }
            let manager = SerialPortManager()

            let connExp = expectation(description: "connect case 4")
            manager.connect(to: pty.slavePath, verifyFirmware: false) { _ in connExp.fulfill() }
            wait(for: [connExp], timeout: 2.0)

            DispatchQueue.global().async {
                _ = self.readLineFromFD(pty.masterFD, timeoutSeconds: 2.0)
                self.writeToFD(pty.masterFD, Data("[CMD] ERROR: Framebuffer unavailable\n".utf8))
            }

            let errExp = expectation(description: "explicit device error returned")
            manager.uploadBitmap(payload, chunkDelayMicroseconds: 0, readyTimeout: 1.0, ackTimeout: 1.0, onProgress: { _ in }) { result in
                if case .failure(let error) = result {
                    XCTAssertEqual(error as? SerialPortError, .deviceReportedError("Framebuffer unavailable"))
                } else {
                    XCTFail("Expected deviceReportedError")
                }
                errExp.fulfill()
            }
            wait(for: [errExp], timeout: 3.0)
            manager.disconnect()
        }

        // Case 5: Disconnect during active upload returns .uploadCancelled
        do {
            let pty = try openPseudoTerminal()
            defer { Darwin.close(pty.masterFD) }
            let manager = SerialPortManager()

            let connExp = expectation(description: "connect case 5")
            manager.connect(to: pty.slavePath, verifyFirmware: false) { _ in connExp.fulfill() }
            wait(for: [connExp], timeout: 2.0)

            DispatchQueue.global().async {
                _ = self.readLineFromFD(pty.masterFD, timeoutSeconds: 2.0)
                self.writeToFD(pty.masterFD, Data("[CMD] READY_FOR_BITMAP\n".utf8))
            }

            let cancelExp = expectation(description: "disconnect cancels upload cleanly")
            let disconnectOnce = OnceFlag()
            manager.uploadBitmap(payload, chunkSize: 512, chunkDelayMicroseconds: 2_000, readyTimeout: 1.0, ackTimeout: 1.0, onProgress: { _ in
                if disconnectOnce.tryAcquire() {
                    manager.disconnect()
                }
            }) { result in
                if case .failure(let error) = result {
                    XCTAssertEqual(error as? SerialPortError, .uploadCancelled)
                } else {
                    XCTFail("Expected uploadCancelled on mid-upload disconnect")
                }
                cancelExp.fulfill()
            }
            wait(for: [cancelExp], timeout: 4.0)
        }
    }

    // MARK: - Test Helpers

    private final class OnceFlag: @unchecked Sendable {
        private let lock = NSLock()
        private var fired = false

        func tryAcquire() -> Bool {
            lock.lock()
            defer { lock.unlock() }
            if fired { return false }
            fired = true
            return true
        }
    }

    private func makeTestCGImage(rgba: [UInt8], width: Int, height: Int) -> CGImage? {
        let data = Data(rgba)
        guard let provider = CGDataProvider(data: data as CFData) else { return nil }
        let bitmapInfo = CGBitmapInfo.byteOrder32Big.rawValue | CGImageAlphaInfo.premultipliedLast.rawValue
        return CGImage(
            width: width,
            height: height,
            bitsPerComponent: 8,
            bitsPerPixel: 32,
            bytesPerRow: width * 4,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGBitmapInfo(rawValue: bitmapInfo),
            provider: provider,
            decode: nil,
            shouldInterpolate: false,
            intent: .defaultIntent
        )
    }

    private func pixelLuminance(in image: CGImage, x: Int, y: Int) -> UInt8 {
        var rgba = [UInt8](repeating: 0, count: image.width * image.height * 4)
        let bitmapInfo = CGBitmapInfo.byteOrder32Big.rawValue | CGImageAlphaInfo.premultipliedLast.rawValue
        rgba.withUnsafeMutableBytes { ptr in
            if let base = ptr.baseAddress,
               let ctx = CGContext(
                data: base,
                width: image.width,
                height: image.height,
                bitsPerComponent: 8,
                bytesPerRow: image.width * 4,
                space: CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: bitmapInfo
               ) {
                ctx.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
            }
        }
        return rgba[(y * image.width + x) * 4]
    }

    private func openPseudoTerminal() throws -> (masterFD: Int32, slavePath: String) {
        let masterFD = Darwin.posix_openpt(O_RDWR | O_NOCTTY)
        guard masterFD >= 0 else {
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
        }

        guard Darwin.grantpt(masterFD) == 0,
              Darwin.unlockpt(masterFD) == 0,
              let cPath = Darwin.ptsname(masterFD) else {
            let err = errno
            Darwin.close(masterFD)
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(err))
        }

        var tty = termios()
        if Darwin.tcgetattr(masterFD, &tty) == 0 {
            Darwin.cfmakeraw(&tty)
            _ = Darwin.tcsetattr(masterFD, TCSANOW, &tty)
        }

        let flags = Darwin.fcntl(masterFD, F_GETFL)
        if flags != -1 {
            _ = Darwin.fcntl(masterFD, F_SETFL, flags | O_NONBLOCK)
        }

        return (masterFD, String(cString: cPath))
    }

    private func writeToFD(_ fd: Int32, _ data: Data) {
        data.withUnsafeBytes { raw in
            guard let ptr = raw.baseAddress else { return }
            var offset = 0
            while offset < data.count {
                let n = Darwin.write(fd, ptr.advanced(by: offset), data.count - offset)
                if n > 0 {
                    offset += n
                } else if errno == EAGAIN || errno == EWOULDBLOCK || errno == EINTR {
                    usleep(1_000)
                } else {
                    break
                }
            }
        }
    }

    private func readLineFromFD(_ fd: Int32, timeoutSeconds: TimeInterval) -> String? {
        var collected = Data()
        let deadline = Date().addingTimeInterval(timeoutSeconds)
        var byte: UInt8 = 0

        while Date() < deadline {
            var pfd = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
            let ready = Darwin.poll(&pfd, 1, 50)
            if ready > 0 {
                let n = Darwin.read(fd, &byte, 1)
                if n == 1 {
                    if byte == 0x0A {
                        return String(decoding: collected, as: UTF8.self).trimmingCharacters(in: CharacterSet(charactersIn: "\r"))
                    }
                    collected.append(byte)
                }
            }
        }
        return nil
    }

    private func readExactFromFD(_ fd: Int32, count: Int, timeoutSeconds: TimeInterval) -> Data {
        var collected = Data()
        collected.reserveCapacity(count)
        let deadline = Date().addingTimeInterval(timeoutSeconds)
        var buf = [UInt8](repeating: 0, count: 2048)

        while collected.count < count && Date() < deadline {
            var pfd = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
            let ready = Darwin.poll(&pfd, 1, 50)
            if ready > 0 {
                let want = min(buf.count, count - collected.count)
                let n = Darwin.read(fd, &buf, want)
                if n > 0 {
                    collected.append(contentsOf: buf[0..<n])
                }
            }
        }
        return collected
    }
}
