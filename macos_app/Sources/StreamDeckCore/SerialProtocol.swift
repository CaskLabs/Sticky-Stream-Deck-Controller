import Foundation

public enum SerialCommand: Equatable, Sendable {
    case refresh
    case fastRefresh
    case beep
    case press(Int)
    case uploadBitmap(byteCount: Int)
    case help

    public var commandText: String {
        switch self {
        case .refresh:
            return "REFRESH"
        case .fastRefresh:
            return "FAST_REFRESH"
        case .beep:
            return "BEEP"
        case .press(let buttonNumber):
            return "PRESS \(buttonNumber)"
        case .uploadBitmap(let byteCount):
            return "UPLOAD_BITMAP \(byteCount)"
        case .help:
            return "HELP"
        }
    }

    public var wireData: Data {
        Data((commandText + "\n").utf8)
    }
}

public enum SerialIncomingEvent: Equatable, Sendable {
    case buttonPressed(buttonNumber: Int, label: String)
    case firmwareIdentified(String)
    case readyForBitmap
    case bitmapUploadSuccess
    case commandError(String)
    case hardwareLog(String)
}

public enum SerialProtocol {
    private static let buttonPrefix = "[StreamDeck] Button "
    private static let buttonSuffix = ") pressed"

    public static func parseLine(_ rawLine: String) -> SerialIncomingEvent? {
        let line = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !line.isEmpty else { return nil }

        if line == "[CMD] READY_FOR_BITMAP" {
            return .readyForBitmap
        }
        if line == "[CMD] BITMAP_UPLOAD_SUCCESS" {
            return .bitmapUploadSuccess
        }
        if line.hasPrefix("[CMD] ERROR:") {
            let message = line.dropFirst("[CMD] ERROR:".count).trimmingCharacters(in: .whitespaces)
            return .commandError(message.isEmpty ? line : message)
        }

        // Strict firmware button trigger format:
        // "[StreamDeck] Button <1..15> (<Name>) pressed"
        if line.hasPrefix(buttonPrefix) && line.hasSuffix(buttonSuffix) {
            let innerStart = line.index(line.startIndex, offsetBy: buttonPrefix.count)
            let innerEnd = line.index(line.endIndex, offsetBy: -buttonSuffix.count)
            if innerStart < innerEnd {
                let body = line[innerStart..<innerEnd]
                if let splitRange = body.range(of: " (") {
                    let numPart = body[..<splitRange.lowerBound]
                    let labelPart = body[splitRange.upperBound...]
                    if !numPart.isEmpty,
                       numPart.allSatisfy(\.isASCII),
                       numPart.allSatisfy(\.isNumber),
                       let buttonNumber = Int(numPart),
                       (1...AppConfig.buttonCount).contains(buttonNumber),
                       !labelPart.isEmpty {
                        return .buttonPressed(buttonNumber: buttonNumber, label: String(labelPart))
                    }
                }
            }
        }

        // Firmware identification banners from HELP output or boot header
        if line == "--- Stream Deck Serial Commands ---" ||
            line.contains("Seeed Studio reTerminal Sticky - Stream Deck") ||
            line == "[StreamDeck] System Ready. Touch any button to trigger action." ||
            (line.hasPrefix("UPLOAD_BITMAP") && line.contains("48KB")) {
            return .firmwareIdentified(line)
        }

        return .hardwareLog(line)
    }
}

/// Accumulates incoming serial bytes into newline-delimited lines.
public struct SerialLineBuffer: Sendable {
    private var buffer = Data()
    private let maxBufferSize: Int

    public init(maxBufferSize: Int = 65_536) {
        self.maxBufferSize = maxBufferSize
    }

    public mutating func append(_ chunk: Data) -> [String] {
        guard !chunk.isEmpty else { return [] }
        buffer.append(chunk)

        var lines: [String] = []
        let newline: UInt8 = 0x0A

        while let newlineIndex = buffer.firstIndex(of: newline) {
            let lineData = buffer.subdata(in: buffer.startIndex..<newlineIndex)
            buffer.removeSubrange(buffer.startIndex...newlineIndex)
            let line = String(decoding: lineData, as: UTF8.self)
                .trimmingCharacters(in: CharacterSet(charactersIn: "\r"))
            if !line.isEmpty {
                lines.append(line)
            }
        }

        if buffer.count > maxBufferSize {
            buffer.removeAll(keepingCapacity: false)
        }

        return lines
    }

    public mutating func reset() {
        buffer.removeAll(keepingCapacity: false)
    }
}
