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
    case buttonPressed(buttonNumber: Int, label: String?)
    case readyForBitmap
    case bitmapUploadSuccess
    case commandError(String)
    case hardwareLog(String)
}

public enum SerialProtocol {
    public static func parseLine(_ rawLine: String) -> SerialIncomingEvent? {
        let line = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !line.isEmpty else { return nil }

        if line.contains("[CMD] READY_FOR_BITMAP") {
            return .readyForBitmap
        }
        if line.contains("[CMD] BITMAP_UPLOAD_SUCCESS") {
            return .bitmapUploadSuccess
        }
        if let errorRange = line.range(of: "[CMD] ERROR:") {
            let message = line[errorRange.upperBound...].trimmingCharacters(in: .whitespaces)
            return .commandError(message.isEmpty ? line : message)
        }

        if let markerRange = line.range(of: "[StreamDeck] Button ") {
            let suffix = line[markerRange.upperBound...]
            let digits = suffix.prefix { $0.isNumber }
            if let buttonNumber = Int(digits), (1...AppConfig.buttonCount).contains(buttonNumber) {
                var label: String?
                if let openParen = suffix.firstIndex(of: "("),
                   let closeParen = suffix[openParen...].firstIndex(of: ")"),
                   openParen < closeParen {
                    let inside = suffix[suffix.index(after: openParen)..<closeParen]
                    label = String(inside)
                }
                return .buttonPressed(buttonNumber: buttonNumber, label: label)
            }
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
