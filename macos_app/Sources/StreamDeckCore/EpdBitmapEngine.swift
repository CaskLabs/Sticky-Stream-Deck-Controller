import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers

public enum EpdBitmapError: LocalizedError {
    case invalidImage
    case invalidHeaderFormat
    case invalidBufferSize(expected: Int, actual: Int)
    case exportFailed(String)

    public var errorDescription: String? {
        switch self {
        case .invalidImage:
            return "Could not decode or render the selected image."
        case .invalidHeaderFormat:
            return "StreamDeck_Bitmap.h must define image_g1650_bits with exactly 48,000 hex byte entries."
        case .invalidBufferSize(let expected, let actual):
            return "Invalid EPD buffer size: expected \(expected) bytes, got \(actual)."
        case .exportFailed(let reason):
            return "Failed to export image: \(reason)"
        }
    }
}

/// 800x480 1-bit monochrome bitmap engine for the reTerminal Sticky SSD1677 E-Paper display.
/// Pixel format: 1 = White, 0 = Black, MSB first (0x80 >> (x % 8)), 100 bytes per row, 480 rows = 48,000 bytes.
public enum EpdBitmapEngine {
    public static let width = 800
    public static let height = 480
    public static let bytesPerRow = 100
    public static let byteCount = 48_000

    /// Hardware touch hitboxes on the 800x480 screen (top-left origin).
    public static let buttonRects: [CGRect] = [
        // Row 1
        CGRect(x: 12,  y: 14,  width: 147, height: 141),
        CGRect(x: 167, y: 11,  width: 147, height: 141),
        CGRect(x: 326, y: 12,  width: 147, height: 141),
        CGRect(x: 480, y: 12,  width: 147, height: 141),
        CGRect(x: 637, y: 13,  width: 147, height: 141),
        // Row 2
        CGRect(x: 12,  y: 170, width: 147, height: 141),
        CGRect(x: 167, y: 167, width: 147, height: 141),
        CGRect(x: 326, y: 168, width: 147, height: 141),
        CGRect(x: 480, y: 168, width: 147, height: 141),
        CGRect(x: 637, y: 168, width: 147, height: 141),
        // Row 3
        CGRect(x: 13,  y: 326, width: 147, height: 141),
        CGRect(x: 168, y: 323, width: 147, height: 141),
        CGRect(x: 327, y: 324, width: 147, height: 141),
        CGRect(x: 481, y: 324, width: 147, height: 141),
        CGRect(x: 638, y: 325, width: 147, height: 141)
    ]

    /// Strictly parses the `image_g1650_bits` array initializer from a StreamDeck_Bitmap.h file.
    /// Normalizes line endings, strips all C/C++ comments before matching the exact declaration,
    /// rejects interior empty tokens, and requires exactly 48,000 valid 8-bit hex literals.
    public static func parseHeaderBytes(from headerText: String) -> Data? {
        let stripped = stripAllComments(normalizeLineEndings(headerText))

        guard let initializerBody = extractBitmapInitializerBody(from: stripped) else {
            return nil
        }

        let trimmedBody = initializerBody.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedBody.isEmpty else { return nil }

        // Allow at most one optional trailing comma before `}`, but reject interior empty items (`,,`).
        let bodyWithoutTrailingComma: Substring
        if trimmedBody.hasSuffix(",") {
            bodyWithoutTrailingComma = trimmedBody.dropLast()
        } else {
            bodyWithoutTrailingComma = trimmedBody[...]
        }

        let rawTokens = bodyWithoutTrailingComma.split(separator: ",", omittingEmptySubsequences: false)
        guard rawTokens.count == byteCount else {
            return nil
        }

        var bytes = [UInt8]()
        bytes.reserveCapacity(byteCount)

        for rawToken in rawTokens {
            let token = rawToken.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !token.isEmpty else {
                return nil
            }

            let lower = token.lowercased()
            guard lower.hasPrefix("0x") else {
                return nil
            }
            let hexPart = lower.dropFirst(2)
            guard (1...2).contains(hexPart.count),
                  let value = UInt8(hexPart, radix: 16) else {
                return nil
            }

            bytes.append(value)
        }

        return Data(bytes)
    }

    public static func loadBitmapFromHeader(at url: URL) throws -> CGImage {
        let text = try String(contentsOf: url, encoding: .utf8)
        guard let rawBytes = parseHeaderBytes(from: text) else {
            throw EpdBitmapError.invalidHeaderFormat
        }
        guard let image = makeCGImage(fromEpd1BitBytes: rawBytes) else {
            throw EpdBitmapError.invalidImage
        }
        return image
    }

    public static func makeCGImage(fromEpd1BitBytes epdBytes: Data) -> CGImage? {
        guard epdBytes.count == byteCount else { return nil }

        var rgba = [UInt8](repeating: 255, count: width * height * 4)
        epdBytes.withUnsafeBytes { rawBuffer in
            guard let src = rawBuffer.bindMemory(to: UInt8.self).baseAddress else { return }
            for y in 0..<height {
                let rowOffset = y * bytesPerRow
                let dstRowOffset = y * width * 4
                for x in 0..<width {
                    let byteVal = src[rowOffset + (x >> 3)]
                    let isWhite = ((byteVal >> (7 - (x & 7))) & 1) == 1
                    let shade: UInt8 = isWhite ? 255 : 0
                    let px = dstRowOffset + (x * 4)
                    rgba[px]     = shade
                    rgba[px + 1] = shade
                    rgba[px + 2] = shade
                    rgba[px + 3] = 255
                }
            }
        }

        return makeRGBACGImage(from: rgba, width: width, height: height)
    }

    /// Loads any standard image file (PNG, JPEG, BMP, TIFF, HEIC, etc.), applies EXIF orientation,
    /// scales to 800x480, and applies Floyd-Steinberg error-diffusion dithering.
    public static func loadAndDitherImage(from url: URL) throws -> CGImage {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil) else {
            throw EpdBitmapError.invalidImage
        }

        let props = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any]
        let pixelWidth = (props?[kCGImagePropertyPixelWidth] as? Int) ?? width
        let pixelHeight = (props?[kCGImagePropertyPixelHeight] as? Int) ?? height
        let maxDimension = max(pixelWidth, pixelHeight, width)

        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: maxDimension
        ]

        let orientedImage = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary)
            ?? CGImageSourceCreateImageAtIndex(source, 0, nil)

        guard let cgImage = orientedImage,
              let dithered = ditherTo800x480Monochrome(source: cgImage) else {
            throw EpdBitmapError.invalidImage
        }

        return dithered
    }

    /// Scales a CGImage to 800x480 onto a white canvas and applies Floyd-Steinberg 1-bit dithering.
    public static func ditherTo800x480Monochrome(source: CGImage) -> CGImage? {
        guard let scaledRGBA = renderTo800x480RGBA(source) else { return nil }

        var gray = [Float](repeating: 255, count: width * height)
        for i in 0..<(width * height) {
            let px = i * 4
            let r = Float(scaledRGBA[px])
            let g = Float(scaledRGBA[px + 1])
            let b = Float(scaledRGBA[px + 2])
            gray[i] = 0.299 * r + 0.587 * g + 0.114 * b
        }

        var outputRGBA = [UInt8](repeating: 255, count: width * height * 4)

        for y in 0..<height {
            let rowStart = y * width
            for x in 0..<width {
                let idx = rowStart + x
                let oldVal = gray[idx]
                let newVal: Float = oldVal > 128.0 ? 255.0 : 0.0
                let err = oldVal - newVal

                let shade: UInt8 = newVal > 128.0 ? 255 : 0
                let px = idx * 4
                outputRGBA[px]     = shade
                outputRGBA[px + 1] = shade
                outputRGBA[px + 2] = shade
                outputRGBA[px + 3] = 255

                if x + 1 < width {
                    gray[idx + 1] += err * (7.0 / 16.0)
                }
                if y + 1 < height {
                    let nextRow = idx + width
                    if x > 0 {
                        gray[nextRow - 1] += err * (3.0 / 16.0)
                    }
                    gray[nextRow] += err * (5.0 / 16.0)
                    if x + 1 < width {
                        gray[nextRow + 1] += err * (1.0 / 16.0)
                    }
                }
            }
        }

        return makeRGBACGImage(from: outputRGBA, width: width, height: height)
    }

    /// Packs an 800x480 image into 48,000 raw 1-bit EPD bytes (1 = White, 0 = Black, MSB first).
    public static func convertToEpd1BitBytes(from image: CGImage) -> Data? {
        guard let rgba = renderTo800x480RGBA(image) else { return nil }

        var buffer = [UInt8](repeating: 0, count: byteCount)
        for y in 0..<height {
            let rowByteOffset = y * bytesPerRow
            let pixelRowOffset = y * width * 4
            for x in 0..<width {
                let px = pixelRowOffset + (x * 4)
                let lum = 0.299 * Double(rgba[px]) + 0.587 * Double(rgba[px + 1]) + 0.114 * Double(rgba[px + 2])
                if lum > 128.0 {
                    buffer[rowByteOffset + (x >> 3)] |= UInt8(0x80 >> (x & 7))
                }
            }
        }

        return Data(buffer)
    }

    /// Generates an Arduino-compatible StreamDeck_Bitmap.h source string.
    public static func formatBitmapHeader(_ epdBytes: Data) throws -> String {
        guard epdBytes.count == byteCount else {
            throw EpdBitmapError.invalidBufferSize(expected: byteCount, actual: epdBytes.count)
        }

        var lines: [String] = []
        lines.reserveCapacity((byteCount / 16) + 10)
        lines.append("#pragma once")
        lines.append("#include <Arduino.h>")
        lines.append("")
        lines.append("// 800x480 Monochrome 1-bit Stream Deck UI Bitmap")
        lines.append("// 1 = White, 0 = Black, MSB first, 100 bytes per row, 480 rows = 48000 bytes")
        lines.append("static const unsigned char PROGMEM image_g1650_bits[48000] = {")

        let hexLookup: [Character] = Array("0123456789abcdef")
        let bytes = Array(epdBytes)

        for rowStart in stride(from: 0, to: byteCount, by: 16) {
            var line = "    "
            let rowEnd = min(rowStart + 16, byteCount)
            for i in rowStart..<rowEnd {
                let b = Int(bytes[i])
                line.append("0x")
                line.append(hexLookup[(b >> 4) & 0x0F])
                line.append(hexLookup[b & 0x0F])
                if i < byteCount - 1 {
                    line.append(", ")
                }
            }
            lines.append(line)
        }

        lines.append("};")
        return lines.joined(separator: "\n") + "\n"
    }

    public static func writeBitmapHeader(_ epdBytes: Data, to url: URL) throws {
        let content = try formatBitmapHeader(epdBytes)
        try content.write(to: url, atomically: true, encoding: .utf8)
    }

    public static func exportPNG(_ image: CGImage, to url: URL) throws {
        guard let destination = CGImageDestinationCreateWithURL(
            url as CFURL,
            UTType.png.identifier as CFString,
            1,
            nil
        ) else {
            throw EpdBitmapError.exportFailed("Could not create PNG destination at \(url.path).")
        }
        CGImageDestinationAddImage(destination, image, nil)
        guard CGImageDestinationFinalize(destination) else {
            throw EpdBitmapError.exportFailed("Could not write PNG data to \(url.path).")
        }
    }

    public static func croppedButtonImage(from master: CGImage, buttonIndex: Int) -> CGImage? {
        guard buttonIndex >= 0, buttonIndex < buttonRects.count else { return nil }
        return master.cropping(to: buttonRects[buttonIndex])
    }

    // MARK: - Private Helpers

    private static func normalizeLineEndings(_ text: String) -> String {
        text.replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
    }

    private static func stripAllComments(_ text: String) -> String {
        let scalars = Array(text.unicodeScalars)
        var out = String.UnicodeScalarView()
        out.reserveCapacity(scalars.count)

        var i = 0
        let count = scalars.count
        var inLineComment = false
        var inBlockComment = false

        while i < count {
            let s = scalars[i]
            if inLineComment {
                if s == "\n" {
                    inLineComment = false
                    out.append(s)
                }
                i += 1
                continue
            }
            if inBlockComment {
                if s == "*" && i + 1 < count && scalars[i + 1] == "/" {
                    inBlockComment = false
                    out.append(" ")
                    i += 2
                } else {
                    i += 1
                }
                continue
            }

            if s == "/" && i + 1 < count {
                if scalars[i + 1] == "/" {
                    inLineComment = true
                    i += 2
                    continue
                } else if scalars[i + 1] == "*" {
                    inBlockComment = true
                    i += 2
                    continue
                }
            }

            out.append(s)
            i += 1
        }

        return String(out)
    }

    /// Finds an exact `image_g1650_bits[48000] = { ... }` (or `image_g1650_bits[] = { ... }`) declaration
    /// and returns the text inside `{ ... }`.
    private static func extractBitmapInitializerBody(from commentFreeText: String) -> Substring? {
        let pattern = #"\bimage_g1650_bits\s*\[\s*(?:48000)?\s*\]\s*=\s*\{"#
        guard let regex = try? NSRegularExpression(pattern: pattern),
              let match = regex.firstMatch(
                in: commentFreeText,
                range: NSRange(commentFreeText.startIndex..<commentFreeText.endIndex, in: commentFreeText)
              ),
              let matchRange = Range(match.range, in: commentFreeText) else {
            return nil
        }

        let bodyStart = matchRange.upperBound
        guard let closeBrace = commentFreeText[bodyStart...].firstIndex(of: "}") else {
            return nil
        }
        return commentFreeText[bodyStart..<closeBrace]
    }

    private static func renderTo800x480RGBA(_ source: CGImage) -> [UInt8]? {
        var rgba = [UInt8](repeating: 255, count: width * height * 4)
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        let bitmapInfo = CGBitmapInfo.byteOrder32Big.rawValue | CGImageAlphaInfo.premultipliedLast.rawValue

        let rendered: Bool = rgba.withUnsafeMutableBytes { ptr in
            guard let baseAddress = ptr.baseAddress,
                  let context = CGContext(
                    data: baseAddress,
                    width: width,
                    height: height,
                    bitsPerComponent: 8,
                    bytesPerRow: width * 4,
                    space: colorSpace,
                    bitmapInfo: bitmapInfo
                  ) else {
                return false
            }

            context.interpolationQuality = .high
            context.setFillColor(red: 1, green: 1, blue: 1, alpha: 1)
            context.fill(CGRect(x: 0, y: 0, width: width, height: height))
            context.draw(source, in: CGRect(x: 0, y: 0, width: width, height: height))
            return true
        }

        return rendered ? rgba : nil
    }

    private static func makeRGBACGImage(from rgba: [UInt8], width: Int, height: Int) -> CGImage? {
        let data = Data(rgba)
        guard let provider = CGDataProvider(data: data as CFData) else { return nil }
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        let bitmapInfo = CGBitmapInfo.byteOrder32Big.rawValue | CGImageAlphaInfo.premultipliedLast.rawValue

        return CGImage(
            width: width,
            height: height,
            bitsPerComponent: 8,
            bitsPerPixel: 32,
            bytesPerRow: width * 4,
            space: colorSpace,
            bitmapInfo: CGBitmapInfo(rawValue: bitmapInfo),
            provider: provider,
            decode: nil,
            shouldInterpolate: false,
            intent: .defaultIntent
        )
    }
}
