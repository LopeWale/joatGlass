import Foundation

/// How one picture transfer went. JOAT sends every picture as BMP4 with `compressMode: 0`.
/// Even's Enterprise guide does not describe the data behind the other modes, so JOAT does not use them.
struct G2ImageTransferMetric: Equatable {
    static let blockBytes = 4096

    let containerName: String
    let bytes: Int
    let durationMs: Int
    let succeeded: Bool
    let errorSummary: String?
    let at: Date

    /// Even sends a picture in blocks of 4,096 bytes and waits for each to be acknowledged.
    var blocks: Int { max(1, (bytes + Self.blockBytes - 1) / Self.blockBytes) }
}
