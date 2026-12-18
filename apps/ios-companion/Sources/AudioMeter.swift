import Foundation

/// Which mic is JOAT hearing, and how well? Every 2 s of incoming
/// audio becomes one log line: the source tag, Even's speaker tags (the
/// wearer/other call exists only for the glasses mic, so "wearer" is the
/// tell), how much audio arrived against real time, and its loudness.
/// Quiet windows are logged every 30 s only.
final class AudioMeter {
    private var started = Date()
    private var lastQuietLog = Date.distantPast
    private var samples = 0
    private var squares: Double = 0
    private var peak: Int32 = 0
    private var frames = 0
    private var sources: [String: Int] = [:]
    private var speakers: [String: Int] = [:]

    func add(source: String, speaker: String?, pcm: [Int16]) {
        frames += 1
        sources[source, default: 0] += 1
        speakers[speaker ?? "none", default: 0] += 1
        samples += pcm.count
        for v in pcm {
            let x = Int32(v)
            squares += Double(x * x)
            peak = max(peak, abs(x))
        }
        let now = Date()
        let span = now.timeIntervalSince(started)
        guard span >= 2 else { return }
        let rms = samples > 0 ? (squares / Double(samples)).squareRoot() : 0
        let level = Self.dbfs(rms), top = Self.dbfs(Double(peak))
        // -45 dBFS peak: about where speech starts on a head-worn mic.
        if top > -45 || now.timeIntervalSince(lastQuietLog) >= 30 {
            if top <= -45 { lastQuietLog = now }
            let tags = { (d: [String: Int]) in d.sorted { $0.key < $1.key }.map { "\($0.key)=\($0.value)" }.joined(separator: ",") }
            Log.add(String(format: "mic %.1fs: source[%@] speaker[%@] audio=%.2fx realtime level=%.0f dBFS peak=%.0f dBFS",
                           span, tags(sources), tags(speakers), Double(samples) / 16_000 / span, level, top))
        }
        started = now
        samples = 0; squares = 0; peak = 0; frames = 0
        sources = [:]; speakers = [:]
    }

    static func dbfs(_ v: Double) -> Double { v <= 0 ? -120 : 20 * log10(v / 32768) }
}
