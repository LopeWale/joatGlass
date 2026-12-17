import Foundation
import CoreGraphics

/// Encodes 4-bit (0...15) monochrome glass frames into uncompressed 4-bit
/// Windows BMP (`BMP4`, 118-byte header with 16-entry grayscale RGBQUAD
/// palette) expected by Even G2 firmware `updateImage` (`compressMode: 0`).
///
/// Must import ONLY `Foundation` and `CoreGraphics` so macOS CLI test
/// runners compile without UIKit/SwiftUI.
enum G2BMP4Encoder {
    static let headerByteCount = 118
    static let minWidth = 20
    static let maxWidth = 288
    static let minHeight = 20
    static let maxHeight = 144

    /// 4-byte-aligned row stride for 4bpp packed pixels (2 pixels per byte).
    static func rowStrideBytes(width: Int) -> Int {
        (((width + 1) / 2) + 3) & ~3
    }

    /// Reads `(width, height)` directly from a valid 4-bit `"BM"` BMP4 header (`biWidth`, `abs(biHeight)`).
    static func dimensions(of bmp4Data: Data) -> (width: Int, height: Int)? {
        guard bmp4Data.count >= headerByteCount,
              bmp4Data[bmp4Data.startIndex] == 0x42,
              bmp4Data[bmp4Data.startIndex + 1] == 0x4D else {
            return nil
        }
        let s = bmp4Data.startIndex
        let w = Int(Int32(bitPattern:
            UInt32(bmp4Data[s + 18])
            | (UInt32(bmp4Data[s + 19]) << 8)
            | (UInt32(bmp4Data[s + 20]) << 16)
            | (UInt32(bmp4Data[s + 21]) << 24)
        ))
        let rawH = Int(Int32(bitPattern:
            UInt32(bmp4Data[s + 22])
            | (UInt32(bmp4Data[s + 23]) << 8)
            | (UInt32(bmp4Data[s + 24]) << 16)
            | (UInt32(bmp4Data[s + 25]) << 24)
        ))
        let h = abs(rawH)
        guard (minWidth...maxWidth).contains(w), (minHeight...maxHeight).contains(h) else {
            return nil
        }
        return (w, h)
    }

    /// Slices a bottom-up 4-bit `"BM"` BMP4 tile to the visible vertical band overlapping
    /// `[clipTop ..< clipBottom]` in page coordinates (clamping slice height to `>= minHeight`
    /// inside `[pageY ..< pageY + height]` for EvenHub's `20..144` container rule).
    /// Eliminates transmitting 80-130 all-zero clipped scanlines over serial BLE (`compressMode: 0`)
    /// while rendering 100% identical pixels on the 576x288 G2 display.
    static func cropVerticalBand(
        bmp4Data: Data,
        pageY: Int,
        clipTop: Int?,
        clipBottom: Int?
    ) -> (y: Int, height: Int, bmp4Data: Data)? {
        guard let dim = dimensions(of: bmp4Data) else { return nil }
        let s = bmp4Data.startIndex
        let rawH = Int(Int32(bitPattern:
            UInt32(bmp4Data[s + 22])
            | (UInt32(bmp4Data[s + 23]) << 8)
            | (UInt32(bmp4Data[s + 24]) << 16)
            | (UInt32(bmp4Data[s + 25]) << 24)
        ))
        guard rawH > 0 else {
            return (pageY, dim.height, bmp4Data)
        }
        let visTop = max(pageY, clipTop ?? pageY)
        let visBottom = min(pageY + dim.height, clipBottom ?? (pageY + dim.height))
        guard visBottom > visTop else { return nil }

        let rawSliceH = visBottom - visTop
        let sliceH = min(dim.height, max(minHeight, rawSliceH))
        let sliceTop = max(pageY, min(visTop, pageY + dim.height - sliceH))
        if sliceTop == pageY && sliceH == dim.height {
            return (pageY, dim.height, bmp4Data)
        }

        let localTop = sliceTop - pageY
        let stride = rowStrideBytes(width: dim.width)
        let firstFileRow = dim.height - (localTop + sliceH)
        let byteStart = s + headerByteCount + firstFileRow * stride
        let pixelDataSize = sliceH * stride
        guard byteStart >= s + headerByteCount,
              byteStart + pixelDataSize <= bmp4Data.endIndex else {
            return (pageY, dim.height, bmp4Data)
        }

        let fileSize = headerByteCount + pixelDataSize
        var out = Data(capacity: fileSize)
        out.append(bmp4Data[s ..< (s + headerByteCount)])
        writeUInt32LE(UInt32(fileSize), into: &out, at: 2)
        writeInt32LE(Int32(sliceH), into: &out, at: 22)
        writeUInt32LE(UInt32(pixelDataSize), into: &out, at: 34)
        out.append(bmp4Data[byteStart ..< (byteStart + pixelDataSize)])
        return (sliceTop, sliceH, out)
    }

    private static func writeUInt32LE(_ value: UInt32, into data: inout Data, at offset: Int) {
        let le = value.littleEndian
        data[offset] = UInt8(truncatingIfNeeded: le)
        data[offset + 1] = UInt8(truncatingIfNeeded: le >> 8)
        data[offset + 2] = UInt8(truncatingIfNeeded: le >> 16)
        data[offset + 3] = UInt8(truncatingIfNeeded: le >> 24)
    }

    private static func writeInt32LE(_ value: Int32, into data: inout Data, at offset: Int) {
        writeUInt32LE(UInt32(bitPattern: value), into: &data, at: offset)
    }

    /// Encode row-major top-to-bottom 4-bit levels (`0...15`) into a `BMP4`
    /// (`compressMode: 0`) payload.
    static func encode4BitLevels(_ levels: [UInt8], width: Int, height: Int) -> Data? {
        guard (minWidth...maxWidth).contains(width),
              (minHeight...maxHeight).contains(height),
              levels.count == width * height else {
            return nil
        }

        let rowStride = rowStrideBytes(width: width)
        let pixelDataSize = rowStride * height
        let fileSize = headerByteCount + pixelDataSize

        var data = Data(capacity: fileSize)

        // BITMAPFILEHEADER (14 bytes)
        data.append(0x42) // 'B'
        data.append(0x4D) // 'M'
        appendUInt32LE(UInt32(fileSize), to: &data)
        appendUInt16LE(0, to: &data) // bfReserved1
        appendUInt16LE(0, to: &data) // bfReserved2
        appendUInt32LE(UInt32(headerByteCount), to: &data) // bfOffBits = 118

        // BITMAPINFOHEADER (40 bytes)
        appendUInt32LE(40, to: &data) // biSize
        appendInt32LE(Int32(width), to: &data) // biWidth
        appendInt32LE(Int32(height), to: &data) // biHeight (>0 => bottom-up rows)
        appendUInt16LE(1, to: &data) // biPlanes
        appendUInt16LE(4, to: &data) // biBitCount = 4 bpp
        appendUInt32LE(0, to: &data) // biCompression = BI_RGB (uncompressed)
        appendUInt32LE(UInt32(pixelDataSize), to: &data) // biSizeImage
        appendInt32LE(2835, to: &data) // biXPelsPerMeter (~72 DPI)
        appendInt32LE(2835, to: &data) // biYPelsPerMeter (~72 DPI)
        appendUInt32LE(16, to: &data) // biClrUsed = 16
        appendUInt32LE(16, to: &data) // biClrImportant = 16

        // 16-entry RGBQUAD grayscale palette (64 bytes)
        for index in 0..<16 {
            let level = UInt8(index * 17)
            data.append(level) // Blue
            data.append(level) // Green
            data.append(level) // Red
            data.append(0)     // Reserved
        }

        // Pixel array: bottom-up rows, high nibble = left pixel, low nibble = right pixel
        var rowBuffer = [UInt8](repeating: 0, count: rowStride)
        for y in stride(from: height - 1, through: 0, by: -1) {
            for i in 0..<rowStride { rowBuffer[i] = 0 }
            let rowOffset = y * width
            var x = 0
            var byteIndex = 0
            while x < width {
                let high = min(UInt8(15), levels[rowOffset + x])
                let low: UInt8 = (x + 1 < width) ? min(UInt8(15), levels[rowOffset + x + 1]) : 0
                rowBuffer[byteIndex] = (high << 4) | low
                x += 2
                byteIndex += 1
            }
            data.append(contentsOf: rowBuffer)
        }

        return data
    }

    /// Encode row-major 8-bit grayscale pixels (`0...255`) into `BMP4` (`0...15`).
    static func encodeGray8Pixels(_ gray8: [UInt8], width: Int, height: Int) -> Data? {
        guard gray8.count == width * height else { return nil }
        let levels = gray8.map { UInt8(min(15, (Int($0) + 8) / 17)) }
        return encode4BitLevels(levels, width: width, height: height)
    }

    /// Render a `CGImage` into a `width x height` 4-bit `BMP4` payload.
    static func encodeCGImage(_ cgImage: CGImage, width: Int, height: Int) -> Data? {
        guard (minWidth...maxWidth).contains(width),
              (minHeight...maxHeight).contains(height) else {
            return nil
        }
        var gray = [UInt8](repeating: 0, count: width * height)
        let ok = gray.withUnsafeMutableBytes { ptr -> Bool in
            guard let base = ptr.baseAddress,
                  let ctx = CGContext(
                    data: base,
                    width: width,
                    height: height,
                    bitsPerComponent: 8,
                    bytesPerRow: width,
                    space: CGColorSpaceCreateDeviceGray(),
                    bitmapInfo: CGImageAlphaInfo.none.rawValue
                  ) else {
                return false
            }
            ctx.interpolationQuality = .medium
            ctx.draw(cgImage, in: CGRect(x: 0, y: 0, width: width, height: height))
            return true
        }
        guard ok else { return nil }
        return encodeGray8Pixels(gray, width: width, height: height)
    }

    private static func appendUInt16LE(_ v: UInt16, to data: inout Data) {
        var le = v.littleEndian
        withUnsafeBytes(of: &le) { data.append(contentsOf: $0) }
    }

    private static func appendUInt32LE(_ v: UInt32, to data: inout Data) {
        var le = v.littleEndian
        withUnsafeBytes(of: &le) { data.append(contentsOf: $0) }
    }

    private static func appendInt32LE(_ v: Int32, to data: inout Data) {
        var le = v.littleEndian
        withUnsafeBytes(of: &le) { data.append(contentsOf: $0) }
    }
}
