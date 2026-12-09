import Foundation
import AVFoundation
import Speech

/// On-device speech-to-text for the glasses mic stream (16 kHz mono s16le,
/// as the plugin's `audio` frames carry it).
///
/// Uses Apple's SpeechAnalyzer (iOS 26). SpeechTranscriber is the long-form
/// model; Apple publishes no device list for it and says to check
/// `isAvailable` at runtime, so DictationTranscriber (the system dictation
/// model, "compatible with older devices") is the fallback.
final class Transcriber: ObservableObject {
    /// Continuous G2 mic capture must NEVER pass `.shortForm` (which instructs Apple's
    /// recognizer to close `results` after a single short phrase).
    static let dictationOmitsShortForm = true

    /// Live reporting options: `.volatileResults` streams raw words live onto Stage 1 / QuickNotes,
    /// while `.frequentFinalization` ensures Apple's `DictationTranscriber` emits `isFinal = true`
    /// ~1.5–2 s after an utterance on a continuous open mic stream (without `.frequentFinalization`,
    /// `progressiveLongDictation` holds open-mic speech in `.volatile` indefinitely and never fires wake!).
    static let liveReportingOptions: Set<DictationTranscriber.ReportingOption> = [
        .volatileResults,
        .frequentFinalization,
    ]

    /// Live transcription options: intentionally empty (`[]`) so Apple's recognizer outputs pure raw
    /// speech-to-text while the wearer is speaking instead of running live `.punctuation` retroactive
    /// multi-sentence rewriting/cleaning mid-speech. Formatting runs only AFTER tap-to-stop / release.
    static let liveTranscriptionOptions: Set<DictationTranscriber.TranscriptionOption> = []

    static func baseDictationPreset() -> DictationTranscriber.Preset {
        DictationTranscriber.Preset.progressiveLongDictation
    }

    static func configuredContentHints(
        for preset: DictationTranscriber.Preset,
        customModel: SFSpeechLanguageModel.Configuration? = nil
    ) -> Set<DictationTranscriber.ContentHint> {
        var hints = preset.contentHints
        hints.remove(.shortForm)
        // G2's 4 microphones sit on the glasses temples off-axis from the wearer's lips;
        // `.farField` switches Apple's acoustic front-end from handset close-talk to far-field.
        hints.insert(.farField)
        if let customModel {
            hints.insert(.customizedLanguage(modelConfiguration: customModel))
        }
        return hints
    }
    /// 3.0 seconds of 16 kHz mono PCM kept while `builder == nil` (boot / 50 ms session rollover)
    /// so zero spoken words from the G2 4-mic array are dropped across transitions.
    static let maxPrebufferSamples = 48_000

    static func restartDelaySeconds(isNormalRollover: Bool, retries: Int) -> Double {
        if isNormalRollover { return 0.05 }
        return min(5.0, max(1.0, pow(2.0, Double(min(max(0, retries), 3)))))
    }

    /// Which Apple engine. `dictation` is the one Apple documents custom words
    /// for (AnalysisContext.contextualStrings, DictationTranscriber docs);
    /// `speech` is the newer long-form model, which documents no such option.
    enum Kind { case dictation(words: [String]), speech }

    enum Event {
        case volatile(String)
        /// Final text, and how long after its last audio arrived it was finalised.
        case final(String, latencyMs: Int?)
    }

    @Published private(set) var engine = "not started"
    @Published private(set) var lastFinal = ""
    @Published private(set) var lastVolatile = ""
    @Published private(set) var lastLatencyMs: Int?

    var onEvent: ((Event) -> Void)?

    private let inputFormat = AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: 16_000,
                                            channels: 1, interleaved: true)!
    private var analyzer: SpeechAnalyzer?
    private var builder: AsyncStream<AnalyzerInput>.Continuation?
    private var analyzerFormat: AVAudioFormat?
    private var converter: AVAudioConverter?
    private var resultsTask: Task<Void, Never>?
    /// (samples fed so far, wall time they arrived) — maps a result's audio
    /// end back to when that audio reached the phone.
    private var arrivals: [(samples: Int64, at: Date)] = []
    private var samplesFed: Int64 = 0
    private var lastSpeechAudioAt: Date?
    private var lastResultAt: Date = Date()
    private var startedAt: Date = Date()
    private var lastVolatileLogged = ""
    private var mediaResetObserver: NSObjectProtocol?
    private var retryWorkItem: DispatchWorkItem?
    private var pendingSamples: [Int16] = []
    private let lock = NSLock()
    private(set) var running = false
    /// Restarts since the last sentence came through (the backoff), and the
    /// engine's generation, so a cancelled engine's ending is not news.
    private var retries = 0
    private var generation = 0
    private let kind: Kind
    /// Shown in the log so two engines on the same audio can be told apart.
    let label: String

    init(kind: Kind, label: String) {
        self.kind = kind
        self.label = label
        mediaResetObserver = NotificationCenter.default.addObserver(
            forName: AVAudioSession.mediaServicesWereResetNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            guard let self, self.running else { return }
            self.restart("media services reset", generation: self.generation)
        }
    }

    deinit {
        if let mediaResetObserver {
            NotificationCenter.default.removeObserver(mediaResetObserver)
        }
    }

    /// Ensures speech recognition is running when `JOAT Brain` comes forward,
    /// when a voice prompt opens, or when fresh G2 audio arrives during retry backoff.
    func check() {
        ensureRunningNow()
    }

    func ensureRunningNow() {
        if Thread.isMainThread {
            retryWorkItem?.cancel()
            retryWorkItem = nil
            if !running {
                start()
            }
        } else {
            DispatchQueue.main.async { [weak self] in
                self?.ensureRunningNow()
            }
        }
    }

    func start() {
        #if DEBUG
        if ProcessInfo.processInfo.environment["JOAT_SKIP_SIM_PROMPTS"] == "1" {
            engine = "dictation · simulator"
            return
        }
        #endif
        retryWorkItem?.cancel()
        retryWorkItem = nil
        guard !running else { return }
        running = true
        generation += 1
        let g = generation
        Task { await self.boot(generation: g) }
    }

    /// Speech recognition stopped:
    /// - When Apple's dictation stream ends cleanly (`isNormalRollover == true`),
    ///   roll over in `50 ms` without resetting UI status to `Mic Standby` and
    ///   without incrementing error backoff (`retries = 0`), flushing buffered PCM
    ///   into the new stream so no words are lost.
    /// - On actual startup/runtime errors (`isNormalRollover == false`), retry in
    ///   `1s -> 2s -> 4s -> 5s` (capped at `5s`, never `60s`).
    private func restart(_ why: String, generation g: Int, isNormalRollover: Bool = false) {
        DispatchQueue.main.async { [self] in
            guard g == generation else { return }
            generation += 1
            retryWorkItem?.cancel()
            retryWorkItem = nil
            let delay = Self.restartDelaySeconds(isNormalRollover: isNormalRollover, retries: retries)
            if isNormalRollover {
                retries = 0
                Log.add("[\(label)] speech session rolling over (\(why)); seamlessly re-arming")
            } else {
                retries += 1
                Log.add("[\(label)] speech recognition stopped (\(why)); restarting in \(String(format: "%.1f", delay)) s")
            }
            lock.lock(); builder?.finish(); builder = nil; lock.unlock()
            let old = analyzer
            analyzer = nil
            resultsTask?.cancel()
            resultsTask = nil
            Task { await old?.cancelAndFinishNow() }
            running = false
            if !isNormalRollover {
                engine = "restarting in \(max(1, Int(delay.rounded()))) s"
            }
            let work = DispatchWorkItem { [weak self] in
                self?.retryWorkItem = nil
                self?.start()
            }
            retryWorkItem = work
            DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
        }
    }

    private func boot(generation g: Int) async {
        let auth = await withCheckedContinuation { c in
            SFSpeechRecognizer.requestAuthorization { c.resume(returning: $0) }
        }
        if retries > 0 {
            Log.add("speech authorization: \(auth.rawValue) (3 = authorized)")
        }

        let locale = Locale(identifier: "en-US")
        let module: any SpeechModule
        var name: String
        var context: AnalysisContext?
        switch kind {
        case .dictation(let words):
            let preset = Self.baseDictationPreset()
            let model = await NameModel.prepare()
            let hints = Self.configuredContentHints(for: preset, customModel: model)
            let t = DictationTranscriber(locale: locale, contentHints: hints,
                                         transcriptionOptions: Self.liveTranscriptionOptions,
                                         reportingOptions: Self.liveReportingOptions,
                                         attributeOptions: preset.attributeOptions.union([.audioTimeRange]))
            module = t; name = "DictationTranscriber (long, far-field)"
            if !words.isEmpty {
                let ctx = AnalysisContext()
                ctx.contextualStrings[.general] = words
                context = ctx
                name += " + custom words \(words)"
            }
            if hints.contains(where: { "\($0)".contains("customizedLanguage") }) {
                name += " + pronunciation model"
            }
            resultsTask = Task { [weak self] in
                do {
                    for try await r in t.results {
                        self?.handle(text: String(r.text.characters), isFinal: r.isFinal, range: r.range)
                    }
                    self?.restart("results ended", generation: g, isNormalRollover: true)
                } catch {
                    Log.add("[\(self?.label ?? "?")] dictation results ended: \(error)")
                    self?.restart("results failed", generation: g, isNormalRollover: false)
                }
            }
        case .speech:
            guard SpeechTranscriber.isAvailable,
                  let supported = await SpeechTranscriber.supportedLocale(equivalentTo: locale) else {
                Log.add("[\(label)] SpeechTranscriber unavailable on this device")
                await MainActor.run { self.engine = "SpeechTranscriber unavailable" }
                running = false
                return
            }
            let t = SpeechTranscriber(locale: supported, transcriptionOptions: [],
                                      reportingOptions: [.volatileResults, .fastResults],
                                      attributeOptions: [.audioTimeRange])
            module = t; name = "SpeechTranscriber"
            resultsTask = Task { [weak self] in
                do {
                    for try await r in t.results {
                        self?.handle(text: String(r.text.characters), isFinal: r.isFinal, range: r.range)
                    }
                    self?.restart("results ended", generation: g, isNormalRollover: true)
                } catch {
                    Log.add("[\(self?.label ?? "?")] transcriber results ended: \(error)")
                    self?.restart("results failed", generation: g, isNormalRollover: false)
                }
            }
        }
        await MainActor.run {
            if !self.engine.hasSuffix("listening") {
                self.engine = name
            }
        }

        do {
            if let request = try await AssetInventory.assetInstallationRequest(supporting: [module]) {
                Log.add("downloading speech model for en-US…")
                try await request.downloadAndInstall()
                Log.add("speech model installed")
            }
            let format = await SpeechAnalyzer.bestAvailableAudioFormat(compatibleWith: [module])
            analyzerFormat = format
            if let format, format != inputFormat {
                converter = AVAudioConverter(from: inputFormat, to: format)
            } else {
                converter = nil
            }
            let (stream, builder) = AsyncStream<AnalyzerInput>.makeStream()
            let analyzer = SpeechAnalyzer(modules: [module])
            self.analyzer = analyzer
            if let context {
                try await analyzer.setContext(context)
            }
            try await analyzer.start(inputSequence: stream)

            var queued: [Int16] = []
            lock.lock()
            self.builder = builder
            samplesFed = 0
            arrivals.removeAll()
            startedAt = Date()
            lastResultAt = Date()
            lastSpeechAudioAt = nil
            queued = pendingSamples
            pendingSamples.removeAll(keepingCapacity: true)
            lock.unlock()

            if !queued.isEmpty {
                var idx = 0
                let chunkSize = 3_200 // 200 ms @ 16 kHz
                while idx < queued.count {
                    let end = min(idx + chunkSize, queued.count)
                    yieldSamples(Array(queued[idx..<end]), to: builder, arrivalTime: Date())
                    idx = end
                }
            }

            await MainActor.run {
                self.retries = 0
                self.engine = name + " — listening"
            }
            Log.add("[\(label)] analyzer listening (\(queued.isEmpty ? "live" : "flushed \(queued.count) buffered samples"))")
        } catch {
            Log.add("[\(label)] STT start failed: \(error)")
            restart("start failed: \(error.localizedDescription)", generation: g, isNormalRollover: false)
        }
    }

    // MARK: - Rolling Pre-Buffer & Audio Feed

    private func appendToPrebufferLocked(_ samples: [Int16]) {
        guard !samples.isEmpty else { return }
        if samples.count >= Self.maxPrebufferSamples {
            pendingSamples = Array(samples.suffix(Self.maxPrebufferSamples))
            return
        }
        pendingSamples.append(contentsOf: samples)
        if pendingSamples.count > Self.maxPrebufferSamples {
            pendingSamples.removeFirst(pendingSamples.count - Self.maxPrebufferSamples)
        }
    }

    func bufferSamplesForTesting(_ samples: [Int16]) {
        lock.lock()
        appendToPrebufferLocked(samples)
        lock.unlock()
    }

    var bufferedSampleCountForTesting: Int {
        lock.lock()
        defer { lock.unlock() }
        return pendingSamples.count
    }

    func drainBufferedSamplesForTesting() -> [Int16] {
        lock.lock()
        defer { lock.unlock() }
        let out = pendingSamples
        pendingSamples.removeAll()
        return out
    }

    /// One plugin `audio` frame: signed 16-bit samples.
    func feed(_ samples: [Int16]) {
        guard !samples.isEmpty else { return }
        lock.lock()
        let builder = self.builder
        if builder == nil {
            appendToPrebufferLocked(samples)
            let needsWake = !running && retryWorkItem != nil
            lock.unlock()
            if needsWake {
                ensureRunningNow()
            }
            return
        }
        lock.unlock()
        if let builder {
            yieldSamples(samples, to: builder, arrivalTime: Date())
        }
    }

    private func yieldSamples(_ samples: [Int16], to builder: AsyncStream<AnalyzerInput>.Continuation, arrivalTime now: Date) {
        let count = AVAudioFrameCount(samples.count)
        guard let buf = AVAudioPCMBuffer(pcmFormat: inputFormat, frameCapacity: count) else { return }
        buf.frameLength = count
        samples.withUnsafeBufferPointer { src in
            buf.int16ChannelData![0].update(from: src.baseAddress!, count: samples.count)
        }
        var out: AVAudioPCMBuffer = buf
        if let converter, let target = analyzerFormat {
            let ratio = target.sampleRate / inputFormat.sampleRate
            let cap = AVAudioFrameCount(Double(count) * ratio) + 32
            guard let converted = AVAudioPCMBuffer(pcmFormat: target, frameCapacity: cap) else { return }
            var given = false
            var err: NSError?
            converter.convert(to: converted, error: &err) { _, status in
                if given { status.pointee = .noDataNow; return nil }
                given = true; status.pointee = .haveData; return buf
            }
            if let err { Log.add("convert error: \(err)"); return }
            out = converted
        }
        guard out.frameLength > 0 else { return }
        var peak: Int32 = 0
        for s in samples.lazy.prefix(640) {
            let mag = abs(Int32(s))
            if mag > peak { peak = mag }
        }
        var shouldRestartStalled = false
        var stalledGen = 0
        lock.lock()
        samplesFed += Int64(samples.count)
        arrivals.append((samplesFed, now))
        if arrivals.count > 3_000 { arrivals.removeFirst(arrivals.count - 3_000) }
        if peak >= 1_400 {
            if lastSpeechAudioAt == nil { lastSpeechAudioAt = now }
            if let speechStart = lastSpeechAudioAt,
               now.timeIntervalSince(speechStart) > 15,
               now.timeIntervalSince(lastResultAt) > 15,
               now.timeIntervalSince(startedAt) > 15 {
                lastSpeechAudioAt = nil
                shouldRestartStalled = true
                stalledGen = generation
            }
        } else if let speechStart = lastSpeechAudioAt, now.timeIntervalSince(speechStart) > 4,
                  now.timeIntervalSince(lastResultAt) <= 4 {
            lastSpeechAudioAt = nil
        }
        lock.unlock()
        builder.yield(AnalyzerInput(buffer: out))
        if shouldRestartStalled {
            restart("analyzer produced no results across 15s of speech audio", generation: stalledGen, isNormalRollover: false)
        }
    }

    private func handle(text: String, isFinal: Bool, range: CMTimeRange) {
        lock.lock()
        lastResultAt = Date()
        lastSpeechAudioAt = nil
        lock.unlock()
        // Progressive dictation finalises a sentence's closing "?" or "." as
        // its own result, or at the head of the next one ("? Let's grab...").
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: "^[\\s.,?!;:]+", with: "", options: .regularExpression)
        guard !trimmed.isEmpty else { return }
        if isFinal {
            var latency: Int?
            let endSample = Int64((range.end.seconds.isFinite ? range.end.seconds : 0) * 16_000)
            lock.lock()
            if endSample > 0, let hit = arrivals.first(where: { $0.samples >= endSample }) {
                let rawLatency = Int(Date().timeIntervalSince(hit.at) * 1000)
                if rawLatency >= 0 && rawLatency <= 5_000 {
                    latency = rawLatency
                }
            }
            lock.unlock()
            if retries > 0 { DispatchQueue.main.async { self.retries = 0 } }
            Log.add("[\(label)] STT final (\(latency.map { "\($0) ms after its audio" } ?? "latency n/a")): \(trimmed)")
            DispatchQueue.main.async { self.lastFinal = trimmed; self.lastLatencyMs = latency; self.lastVolatile = "" }
            onEvent?(.final(trimmed, latencyMs: latency))
        } else {
            if trimmed != lastVolatileLogged, trimmed.count % 12 == 0 || trimmed.hasSuffix("?") || trimmed.hasSuffix(".") {
                lastVolatileLogged = trimmed
                Log.add("[\(label)] hearing: \(trimmed.suffix(80))")
            }
            DispatchQueue.main.async { self.lastVolatile = trimmed }
            onEvent?(.volatile(trimmed))
        }
    }
}
