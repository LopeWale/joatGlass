import Foundation
import Compression

/// Wire compression mode for `EvenDevicesSDK` `updateImage` (`compressMode: 0...2`).
///
/// `EvenDevicesSDK` `0.1.0-beta.17` explicitly documents (`enterprise-ios-sdk.md:373-374`)
/// that `updateImage.data` must already be encoded for the chosen `compressMode` and
/// does not encode LZ4 for the caller. Meanwhile, the Even Consumer App (`even_hub_sdk`
/// `0.0.12+`) uses LZ4 (`compressMode: 2`) to shrink 19-21 KB monochrome BMP4 tiles into
/// a single 4 KB BLE fragment (~5-15x fewer serial `.withResponse` packets).
///
/// Default remains `.uncompressed` until verified on hardware via the built-in
/// Enterprise G2 Settings image-compression probe; any firmware `.deviceRejected` on
/// `compressMode == 2` automatically falls back to `.uncompressed` (`compressMode: 0`).
enum EnterpriseImageCompressionMode: String, CaseIterable, Identifiable, Codable {
    case uncompressed = "uncompressed"
    case lz4Frame = "lz4_frame"
    case lz4SizePrefixed = "lz4_size_prefixed"
    case lz4RawBlock = "lz4_raw_block"
    case lz4Lvgl = "lz4_lvgl"

    static let userSelectableCases: [EnterpriseImageCompressionMode] = [.uncompressed, .lz4RawBlock]

    var id: String { rawValue }

    var wireCompressMode: Int {
        switch self {
        case .uncompressed: return 0
        case .lz4Frame, .lz4SizePrefixed, .lz4RawBlock, .lz4Lvgl: return 2
        }
    }

    var title: String {
        switch self {
        case .uncompressed: return "BMP4 Uncompressed (Default · Mode 0)"
        case .lz4Frame: return "LZ4 Frame (Experimental · Mode 2)"
        case .lz4SizePrefixed: return "LZ4 Size + Raw Block (Experimental · Mode 2)"
        case .lz4RawBlock: return "LZ4 Raw Block (Experimental · Mode 2)"
        case .lz4Lvgl: return "LZ4 LVGL Header (Experimental · Mode 2)"
        }
    }

    var shortLabel: String {
        switch self {
        case .uncompressed: return "BMP4 (0)"
        case .lz4Frame: return "LZ4-Frame (2)"
        case .lz4SizePrefixed: return "LZ4-SizeRaw (2)"
        case .lz4RawBlock: return "LZ4-Raw (2)"
        case .lz4Lvgl: return "LZ4-LVGL (2)"
        }
    }
}

struct G2EncodedImagePayload: Equatable {
    let data: Data
    let compressMode: Int
    let mode: EnterpriseImageCompressionMode
    let rawByteCount: Int

    var wireByteCount: Int { data.count }
    var chunkCount: Int { max(1, (data.count + 4095) / 4096) }
    var compressionRatio: Double {
        guard wireByteCount > 0 else { return 1.0 }
        return Double(rawByteCount) / Double(wireByteCount)
    }
}

struct G2ImageTransferMetric: Equatable {
    let containerName: String
    let mode: EnterpriseImageCompressionMode
    let compressMode: Int
    let rawBytes: Int
    let wireBytes: Int
    let chunks: Int
    let durationMs: Int
    let succeeded: Bool
    let errorSummary: String?
    let at: Date
}

/// Pure-Foundation + Apple `Compression` (`COMPRESSION_LZ4_RAW`) image wire codec for
/// Even G2 `updateImage`. Works on both iOS and macOS CLI test runners with zero
/// external dependencies.
enum G2ImageCodec {
    static let lz4FrameMagic: [UInt8] = [0x04, 0x22, 0x4D, 0x18]
    static let lvglCompressMethodLZ4: UInt32 = 2

    /// Standard XXH32 (used for the LZ4 Frame Format header checksum byte).
    static func xxHash32(_ bytes: [UInt8], seed: UInt32 = 0) -> UInt32 {
        let p1: UInt32 = 2_654_435_761
        let p2: UInt32 = 2_246_822_519
        let p3: UInt32 = 3_266_489_917
        let p4: UInt32 = 668_265_263
        let p5: UInt32 = 374_761_393

        func rotl(_ x: UInt32, _ r: UInt32) -> UInt32 { (x << r) | (x >> (32 - r)) }
        func read32(_ idx: Int) -> UInt32 {
            UInt32(bytes[idx])
                | (UInt32(bytes[idx + 1]) << 8)
                | (UInt32(bytes[idx + 2]) << 16)
                | (UInt32(bytes[idx + 3]) << 24)
        }

        let len = bytes.count
        var i = 0
        var h32: UInt32

        if len >= 16 {
            var v1 = seed &+ p1 &+ p2
            var v2 = seed &+ p2
            var v3 = seed
            var v4 = seed &- p1
            let limit = len - 16
            while i <= limit {
                v1 = rotl(v1 &+ (read32(i) &* p2), 13) &* p1; i += 4
                v2 = rotl(v2 &+ (read32(i) &* p2), 13) &* p1; i += 4
                v3 = rotl(v3 &+ (read32(i) &* p2), 13) &* p1; i += 4
                v4 = rotl(v4 &+ (read32(i) &* p2), 13) &* p1; i += 4
            }
            h32 = rotl(v1, 1) &+ rotl(v2, 7) &+ rotl(v3, 12) &+ rotl(v4, 18)
        } else {
            h32 = seed &+ p5
        }

        h32 = h32 &+ UInt32(truncatingIfNeeded: len)
        while i + 4 <= len {
            h32 = rotl(h32 &+ (read32(i) &* p3), 17) &* p4
            i += 4
        }
        while i < len {
            h32 = rotl(h32 &+ (UInt32(bytes[i]) &* p5), 11) &* p1
            i += 1
        }
        h32 ^= h32 >> 15
        h32 = h32 &* p2
        h32 ^= h32 >> 13
        h32 = h32 &* p3
        h32 ^= h32 >> 16
        return h32
    }

    /// Compress raw bytes using standard LZ4 block format (`LZ4_compress_default` wire-compatible).
    static func compressRawLZ4Block(_ raw: Data) -> Data? {
        guard !raw.isEmpty else { return nil }
        // LZ4 worst-case expansion bound: n + (n / 255) + 16
        let dstCap = raw.count + (raw.count / 255) + 64
        var dst = [UInt8](repeating: 0, count: dstCap)
        let written: Int = raw.withUnsafeBytes { srcPtr in
            guard let srcBase = srcPtr.bindMemory(to: UInt8.self).baseAddress else { return 0 }
            return dst.withUnsafeMutableBufferPointer { dstPtr in
                guard let dstBase = dstPtr.baseAddress else { return 0 }
                return compression_encode_buffer(
                    dstBase, dstCap,
                    srcBase, raw.count,
                    nil,
                    COMPRESSION_LZ4_RAW
                )
            }
        }
        guard written > 0 else { return nil }
        return Data(dst.prefix(written))
    }

    /// Decompress a raw LZ4 block (`LZ4_decompress_safe` wire-compatible) into `expectedUncompressedSize` bytes.
    static func decompressRawLZ4Block(_ compressed: Data, expectedUncompressedSize: Int) -> Data? {
        guard !compressed.isEmpty, expectedUncompressedSize > 0, expectedUncompressedSize <= 2 * 1024 * 1024 else {
            return nil
        }
        var dst = [UInt8](repeating: 0, count: expectedUncompressedSize + 16)
        let decoded: Int = compressed.withUnsafeBytes { srcPtr in
            guard let srcBase = srcPtr.bindMemory(to: UInt8.self).baseAddress else { return 0 }
            return dst.withUnsafeMutableBufferPointer { dstPtr in
                guard let dstBase = dstPtr.baseAddress else { return 0 }
                return compression_decode_buffer(
                    dstBase, expectedUncompressedSize + 16,
                    srcBase, compressed.count,
                    nil,
                    COMPRESSION_LZ4_RAW
                )
            }
        }
        guard decoded == expectedUncompressedSize else { return nil }
        return Data(dst.prefix(decoded))
    }

    /// Encode a raw 4-bit `BMP4` tile according to `mode`.
    /// Falls back safely to `.uncompressed` (`compressMode: 0`) if compression fails.
    static func encode(_ bmp4Data: Data, mode: EnterpriseImageCompressionMode) -> G2EncodedImagePayload {
        guard !bmp4Data.isEmpty else {
            return G2EncodedImagePayload(data: bmp4Data, compressMode: 0, mode: .uncompressed, rawByteCount: 0)
        }
        switch mode {
        case .uncompressed:
            return G2EncodedImagePayload(data: bmp4Data, compressMode: 0, mode: .uncompressed, rawByteCount: bmp4Data.count)

        case .lz4Frame:
            guard let block = compressRawLZ4Block(bmp4Data) else {
                return G2EncodedImagePayload(data: bmp4Data, compressMode: 0, mode: .uncompressed, rawByteCount: bmp4Data.count)
            }
            // Standard LZ4 Frame Format v1.6.4:
            // Magic(4) + FLG(1) + BD(1) + ContentSize(8 LE) + HC(1) + BlockSize(4 LE) + Block + EndMark(4)
            let flg: UInt8 = 0x68 // Version=01, B.Indep=1, B.Checksum=0, C.Size=1, C.Checksum=0
            let bd: UInt8 = 0x40  // Block MaxSize = 64 KB
            var descriptor: [UInt8] = [flg, bd]
            var contentSizeLE = UInt64(bmp4Data.count).littleEndian
            withUnsafeBytes(of: &contentSizeLE) { descriptor.append(contentsOf: $0) }
            let hc = UInt8((xxHash32(descriptor, seed: 0) >> 8) & 0xFF)

            let useCompressed = block.count < bmp4Data.count
            let blockPayload = useCompressed ? block : bmp4Data
            let blockHeaderVal: UInt32 = useCompressed
                ? UInt32(blockPayload.count)
                : (UInt32(blockPayload.count) | 0x8000_0000)

            var out = Data(capacity: 4 + descriptor.count + 1 + 4 + blockPayload.count + 4)
            out.append(contentsOf: lz4FrameMagic)
            out.append(contentsOf: descriptor)
            out.append(hc)
            appendUInt32LE(blockHeaderVal, to: &out)
            out.append(blockPayload)
            appendUInt32LE(0, to: &out) // EndMark
            return G2EncodedImagePayload(data: out, compressMode: 2, mode: .lz4Frame, rawByteCount: bmp4Data.count)

        case .lz4SizePrefixed:
            guard let block = compressRawLZ4Block(bmp4Data) else {
                return G2EncodedImagePayload(data: bmp4Data, compressMode: 0, mode: .uncompressed, rawByteCount: bmp4Data.count)
            }
            var out = Data(capacity: 4 + block.count)
            appendUInt32LE(UInt32(bmp4Data.count), to: &out)
            out.append(block)
            return G2EncodedImagePayload(data: out, compressMode: 2, mode: .lz4SizePrefixed, rawByteCount: bmp4Data.count)

        case .lz4RawBlock:
            guard let block = compressRawLZ4Block(bmp4Data) else {
                return G2EncodedImagePayload(data: bmp4Data, compressMode: 0, mode: .uncompressed, rawByteCount: bmp4Data.count)
            }
            return G2EncodedImagePayload(data: block, compressMode: 2, mode: .lz4RawBlock, rawByteCount: bmp4Data.count)

        case .lz4Lvgl:
            guard let block = compressRawLZ4Block(bmp4Data) else {
                return G2EncodedImagePayload(data: bmp4Data, compressMode: 0, mode: .uncompressed, rawByteCount: bmp4Data.count)
            }
            // LVGL v9 `lv_image_compressed_t`: method(4 bits)+reserved(28 bits), compressed_size, decompressed_size, data
            var out = Data(capacity: 12 + block.count)
            appendUInt32LE(lvglCompressMethodLZ4, to: &out)
            appendUInt32LE(UInt32(block.count), to: &out)
            appendUInt32LE(UInt32(bmp4Data.count), to: &out)
            out.append(block)
            return G2EncodedImagePayload(data: out, compressMode: 2, mode: .lz4Lvgl, rawByteCount: bmp4Data.count)
        }
    }

    /// Strict round-trip decoder used by verification suites (and self-check diagnostics).
    /// Rejects corrupted headers, bad xxHash32 checksums, truncated blocks, or size mismatches.
    static func decode(_ payload: Data, mode: EnterpriseImageCompressionMode, expectedUncompressedSize: Int? = nil) -> Data? {
        switch mode {
        case .uncompressed:
            if let exp = expectedUncompressedSize, payload.count != exp { return nil }
            return payload

        case .lz4Frame:
            let b = [UInt8](payload)
            guard b.count >= 19,
                  Array(b[0..<4]) == lz4FrameMagic else { return nil }
            let flg = b[4]
            let bd = b[5]
            guard (flg & 0xC0) == 0x40 else { return nil } // version 01
            let hasContentSize = (flg & 0x08) != 0
            let hasBlockChecksum = (flg & 0x10) != 0
            let hasContentChecksum = (flg & 0x04) != 0
            let hasDictId = (flg & 0x01) != 0
            var off = 6
            var declaredSize: Int?
            if hasContentSize {
                guard b.count >= off + 8 else { return nil }
                var sz: UInt64 = 0
                for k in 0..<8 { sz |= UInt64(b[off + k]) << (k * 8) }
                declaredSize = Int(sz)
                off += 8
            }
            if hasDictId {
                guard b.count >= off + 4 else { return nil }
                off += 4
            }
            guard b.count >= off + 1 else { return nil }
            let descriptor = Array(b[4..<off])
            let expectedHC = UInt8((xxHash32(descriptor, seed: 0) >> 8) & 0xFF)
            guard b[off] == expectedHC, (bd & 0x8F) == 0 else { return nil }
            off += 1

            var out = Data()
            while true {
                guard b.count >= off + 4 else { return nil }
                let blockWord = readUInt32LE(b, at: off)
                off += 4
                if blockWord == 0 { break } // EndMark
                let isUncompressed = (blockWord & 0x8000_0000) != 0
                let blockLen = Int(blockWord & 0x7FFF_FFFF)
                guard blockLen > 0, b.count >= off + blockLen else { return nil }
                let slice = Data(b[off..<(off + blockLen)])
                off += blockLen
                if hasBlockChecksum {
                    guard b.count >= off + 4 else { return nil }
                    off += 4
                }
                if isUncompressed {
                    out.append(slice)
                } else {
                    let target = declaredSize.map { max(0, $0 - out.count) } ?? expectedUncompressedSize ?? (blockLen * 32)
                    guard target > 0, let decoded = decompressRawLZ4Block(slice, expectedUncompressedSize: target) else {
                        return nil
                    }
                    out.append(decoded)
                }
            }
            if hasContentChecksum {
                guard b.count == off + 4 else { return nil }
            } else {
                guard b.count == off else { return nil }
            }
            if let declaredSize, out.count != declaredSize { return nil }
            if let exp = expectedUncompressedSize, out.count != exp { return nil }
            return out

        case .lz4SizePrefixed:
            let b = [UInt8](payload)
            guard b.count > 4 else { return nil }
            let origSize = Int(readUInt32LE(b, at: 0))
            if let exp = expectedUncompressedSize, origSize != exp { return nil }
            return decompressRawLZ4Block(Data(b.dropFirst(4)), expectedUncompressedSize: origSize)

        case .lz4RawBlock:
            guard let exp = expectedUncompressedSize else { return nil }
            return decompressRawLZ4Block(payload, expectedUncompressedSize: exp)

        case .lz4Lvgl:
            let b = [UInt8](payload)
            guard b.count > 12 else { return nil }
            let method = readUInt32LE(b, at: 0) & 0x0F
            let compSize = Int(readUInt32LE(b, at: 4))
            let origSize = Int(readUInt32LE(b, at: 8))
            guard method == lvglCompressMethodLZ4, b.count == 12 + compSize else { return nil }
            if let exp = expectedUncompressedSize, origSize != exp { return nil }
            return decompressRawLZ4Block(Data(b.dropFirst(12)), expectedUncompressedSize: origSize)
        }
    }

    private static func appendUInt32LE(_ v: UInt32, to data: inout Data) {
        var le = v.littleEndian
        withUnsafeBytes(of: &le) { data.append(contentsOf: $0) }
    }

    private static func readUInt32LE(_ bytes: [UInt8], at idx: Int) -> UInt32 {
        UInt32(bytes[idx])
            | (UInt32(bytes[idx + 1]) << 8)
            | (UInt32(bytes[idx + 2]) << 16)
            | (UInt32(bytes[idx + 3]) << 24)
    }
}
