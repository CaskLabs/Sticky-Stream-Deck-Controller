import CoreGraphics
import Foundation
import XCTest
@testable import StreamDeckCore

final class CoreTests: XCTestCase {
    func testMacOSDefaultsHave15OrderedButtons() {
        let cfg = AppConfig.macOSDefaults()
        XCTAssertEqual(cfg.buttons.count, 15)
        XCTAssertEqual(cfg.buttons.map(\.id), Array(1...15))
        XCTAssertEqual(cfg.buttons[0].name, "Discord")
        XCTAssertEqual(cfg.buttons[11].actionType, .mediaControl)
        XCTAssertEqual(cfg.buttons[11].target, MediaAction.playPause.rawValue)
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

    func testSerialProtocolParsesButtonPressesAndControlEvents() {
        XCTAssertEqual(
            SerialProtocol.parseLine("[StreamDeck] Button 1 (Discord) pressed"),
            .buttonPressed(buttonNumber: 1, label: "Discord")
        )
        XCTAssertEqual(
            SerialProtocol.parseLine("[StreamDeck] Button 15 (Volume Up) pressed\r"),
            .buttonPressed(buttonNumber: 15, label: "Volume Up")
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
        XCTAssertEqual(
            SerialProtocol.parseLine("[StreamDeck] Button 99 (Invalid) pressed"),
            .hardwareLog("[StreamDeck] Button 99 (Invalid) pressed")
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

    func testEpdBitmapRoundTripExactBytesAndHeader() throws {
        var pattern = [UInt8](repeating: 0xFF, count: EpdBitmapEngine.byteCount)
        for i in stride(from: 0, to: EpdBitmapEngine.byteCount, by: 7) {
            pattern[i] = 0xA5
        }
        let inputData = Data(pattern)

        let cgImage = try XCTUnwrap(EpdBitmapEngine.makeCGImage(fromEpd1BitBytes: inputData))
        XCTAssertEqual(cgImage.width, 800)
        XCTAssertEqual(cgImage.height, 480)

        let repacked = try XCTUnwrap(EpdBitmapEngine.convertToEpd1BitBytes(from: cgImage))
        XCTAssertEqual(repacked, inputData)

        let header = try EpdBitmapEngine.formatBitmapHeader(inputData)
        let parsed = try XCTUnwrap(EpdBitmapEngine.parseHeaderBytes(from: header))
        XCTAssertEqual(parsed, inputData)

        for index in 0..<15 {
            let crop = try XCTUnwrap(EpdBitmapEngine.croppedButtonImage(from: cgImage, buttonIndex: index))
            XCTAssertEqual(crop.width, 147)
            XCTAssertEqual(crop.height, 141)
        }
    }

    func testDitherProduces800x480Output() throws {
        let allGray = [UInt8](repeating: 0xAA, count: EpdBitmapEngine.byteCount)
        let source = try XCTUnwrap(EpdBitmapEngine.makeCGImage(fromEpd1BitBytes: Data(allGray)))
        let dithered = try XCTUnwrap(EpdBitmapEngine.ditherTo800x480Monochrome(source: source))
        XCTAssertEqual(dithered.width, 800)
        XCTAssertEqual(dithered.height, 480)
    }
}
