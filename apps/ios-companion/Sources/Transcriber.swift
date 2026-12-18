import Foundation
import AVFoundation
import CoreMedia
import Speech

// MARK: - Timeline Segment Assembler

/// Reconciles Apple `SpeechAnalyzer` (`SpeechTranscriber` / `DictationTranscriber`)
/// progressive results across `CMTimeRange` spans, promoting earlier volatile clauses
/// implicitly finalized via `resultsFinalizationTime` and revoking empty-string volatile hypotheses.
struct SpeechSegmentAssembler {
    enum Output: Equatable {
        case volatile(String)
        case final(String)
    }

    struct TimedOutput: Equatable {
        let output: Output
        let endSeconds: Double?
    }

    private(set) var volatileSegments: [(range: CMTimeRange, text: String)] = []

    mutating func reset() {
        volatileSegments.removeAll()
    }

    static func rangesOverlap(_ a: CMTimeRange, _ b: CMTimeRange) -> Bool {
        guard a.start.isValid, a.end.isValid, b.start.isValid, b.end.isValid,
              !a.start.isIndefinite, !a.end.isIndefinite,
              !b.start.isIndefinite, !b.end.isIndefinite else {
            return false
        }
        let maxStart = CMTimeMaximum(a.start, b.start)
        let minEnd = CMTimeMinimum(a.end, b.end)
        if CMTimeCompare(maxStart, minEnd) < 0 {
            return true
        }
        if CMTimeCompare(b.start, b.end) == 0 {
            return CMTimeCompare(a.start, b.start) <= 0 && CMTimeCompare(b.start, a.end) < 0
        }
        if CMTimeCompare(a.start, a.end) == 0 {
            return CMTimeCompare(b.start, a.start) <= 0 && CMTimeCompare(a.start, b.end) < 0
        }
        return false
    }

    static func normalizeText(_ rawText: String) -> String {
        let hadLeadingWhitespace = rawText.first?.isWhitespace == true
        var trimmed = rawText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "" }
        if hadLeadingWhitespace {
            trimmed = trimmed.replacingOccurrences(of: "^[.,?!;:]+\\s*", with: "", options: .regularExpression)
        } else {
            trimmed = trimmed.replacingOccurrences(of: "^[.,?!;:]+(?:\\s+|$)", with: "", options: .regularExpression)
        }
        return trimmed.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    mutating func ingest(
        text rawText: String,
        isFinal: Bool,
        range: CMTimeRange,
        resultsFinalizationTime: CMTime
    ) -> [Output] {
        ingestTimed(
            text: rawText,
            isFinal: isFinal,
            range: range,
            resultsFinalizationTime: resultsFinalizationTime
        ).map(\.output)
    }

    mutating func ingestTimed(
        text rawText: String,
        isFinal: Bool,
        range: CMTimeRange,
        resultsFinalizationTime: CMTime
    ) -> [TimedOutput] {
        var outputs: [TimedOutput] = []
        let hasValidFinalization = resultsFinalizationTime.isValid
            && !resultsFinalizationTime.isIndefinite
            && CMTimeCompare(resultsFinalizationTime, .zero) > 0

        // 1. Implicit Finalization Promotion:
        // Promote any stored volatile segment whose range.end <= resultsFinalizationTime
        // (excluding segments overlapped by the incoming range, which this result replaces or revokes).
        if hasValidFinalization, !volatileSegments.isEmpty {
            var remaining: [(range: CMTimeRange, text: String)] = []
            remaining.reserveCapacity(volatileSegments.count)
            for seg in volatileSegments {
                let overlappedByIncoming = Self.rangesOverlap(seg.range, range)
                if !overlappedByIncoming,
                   seg.range.end.isValid, !seg.range.end.isIndefinite,
                   CMTimeCompare(seg.range.end, resultsFinalizationTime) <= 0 {
                    outputs.append(TimedOutput(output: .final(seg.text), endSeconds: seg.range.end.seconds))
                } else {
                    remaining.append(seg)
                }
            }
            volatileSegments = remaining
        }

        // 2. Empty-String Volatile Revocation:
        let trimmed = Self.normalizeText(rawText)
        if trimmed.isEmpty {
            let beforeCount = volatileSegments.count
            volatileSegments.removeAll { Self.rangesOverlap($0.range, range) }
            if !isFinal || volatileSegments.count != beforeCount {
                let joined = volatileSegments.map(\.text).joined(separator: " ")
                outputs.append(TimedOutput(output: .volatile(joined), endSeconds: nil))
            }
            return outputs
        }

        // 3. Final vs. Volatile Update:
        let effectivelyFinal = isFinal || (
            hasValidFinalization
            && range.end.isValid && !range.end.isIndefinite
            && range.end.seconds > 0
            && CMTimeCompare(resultsFinalizationTime, range.end) >= 0
        )
        volatileSegments.removeAll { Self.rangesOverlap($0.range, range) }

        if effectivelyFinal {
            let incomingEnd = (range.end.isValid && !range.end.isIndefinite) ? range.end.seconds : nil
            outputs.append(TimedOutput(output: .final(trimmed), endSeconds: incomingEnd))
            if !volatileSegments.isEmpty {
                let joined = volatileSegments.map(\.text).joined(separator: " ")
                outputs.append(TimedOutput(output: .volatile(joined), endSeconds: nil))
            }
        } else {
            let insertIdx = volatileSegments.firstIndex {
                CMTimeCompare($0.range.start, range.start) > 0
            } ?? volatileSegments.endIndex
            volatileSegments.insert((range: range, text: trimmed), at: insertIdx)
            let joined = volatileSegments.map(\.text).joined(separator: " ")
            outputs.append(TimedOutput(output: .volatile(joined), endSeconds: nil))
        }
        return outputs
    }

    /// Flushes any remaining volatile segments as a single final segment on natural stream rollover.
    mutating func drainRemainingAsFinal() -> String? {
        guard !volatileSegments.isEmpty else { return nil }
        let joined = volatileSegments.map(\.text).joined(separator: " ").trimmingCharacters(in: .whitespacesAndNewlines)
        volatileSegments.removeAll()
        return joined.isEmpty ? nil : joined
    }
}

// MARK: - Dynamic Single-Stream On-Device Transcriber

/// On-device speech-to-text for the glasses / phone mic stream (16 kHz mono s16le).
///
/// Runs a single active `SpeechAnalyzer` session at a time (`modelRetention: .processLifetime`),
/// switching dynamically between `.ambientWakeAndPrompts` (`DictationTranscriber` + `NameModel`
/// + `.frequentFinalization` for fast `"JOAT"` wake and Stage 1 prompts) and `.conversationalNote`
/// (`SpeechTranscriber` `.timeIndexedProgressiveTranscription` for multi-speaker 4-mic QuickNotes,
/// with clean `DictationTranscriber` `.timeIndexedLongDictation` fallback if unavailable).
final class Transcriber: ObservableObject {
    /// Continuous G2 mic capture must NEVER pass `.shortForm`.
    static let dictationOmitsShortForm = true

    /// Ambient wake & short prompt reporting options.
    static let liveReportingOptions: Set<DictationTranscriber.ReportingOption> = [
        .volatileResults,
        .frequentFinalization,
    ]

    /// Ambient wake & short prompt transcription options (`[]` for raw low-latency wake tokens).
    static let liveTranscriptionOptions: Set<DictationTranscriber.TranscriptionOption> = []

    /// Conversational fallback reporting options (`SpeechTranscriber` unavailable): never `.frequentFinalization`.
    static let conversationalFallbackReportingOptions: Set<DictationTranscriber.ReportingOption> = [
        .volatileResults,
    ]

    /// Warm model retention across mode transitions so switching into `.conversationalNote` has zero cold-load stall.
    static let analyzerOptions = SpeechAnalyzer.Options(
        priority: .userInitiated,
        modelRetention: .processLifetime
    )

    static func baseDictationPreset() -> DictationTranscriber.Preset {
        DictationTranscriber.Preset.progressiveLongDictation
    }

    static func configuredContentHints(
        for preset: DictationTranscriber.Preset,
        customModel: SFSpeechLanguageModel.Configuration? = nil
    ) -> Set<DictationTranscriber.ContentHint> {
        var hints = preset.contentHints
        hints.remove(.shortForm)
        hints.insert(.farField)
        if let customModel {
            hints.insert(.customizedLanguage(modelConfiguration: customModel))
        }
        return hints
    }

    static func conversationalSpeechPreset() -> SpeechTranscriber.Preset {
        let base = SpeechTranscriber.Preset.timeIndexedProgressiveTranscription
        return SpeechTranscriber.Preset(
            transcriptionOptions: [],
            reportingOptions: base.reportingOptions.subtracting([.fastResults]).union([.volatileResults]),
            attributeOptions: base.attributeOptions.union([.audioTimeRange])
        )
    }

    static func conversationalFallbackContentHints(
        for preset: DictationTranscriber.Preset = .timeIndexedLongDictation
    ) -> Set<DictationTranscriber.ContentHint> {
        preset.contentHints.subtracting([.shortForm, .farField])
    }

    /// 3.0 seconds of 16 kHz mono PCM kept while `activeSession == nil` (boot / rollover / mode switch).
    static let maxPrebufferSamples = 48_000

    /// 1.20 seconds of timestamped 16 kHz PCM retained continuously for `hold: talk` preroll.
    static let holdPrerollMaxSamples = 19_200

    /// Maximum drain wait when fencing and finalizing a closing `.conversationalNote` session.
    static let finalizeDrainTimeoutSeconds: TimeInterval = 0.80

    /// Inclusive timestamp of the final audio sample fed into a closing `SpeechAnalyzer` session.
    /// Passing `sessionFramesFed` (one frame past the last yielded sample) or calling
    /// `builder.finish()` before `SpeechAnalyzer.finalize(through:)` causes `SpeechAnalyzer`
    /// to wait indefinitely for an out-of-range sample.
    static func finalSampleFenceTime(sessionFramesFed: Int64, targetRate: Double) -> CMTime? {
        guard sessionFramesFed > 0, targetRate.isFinite, targetRate > 0 else { return nil }
        let scale = Int32(max(1, Int(targetRate.rounded())))
        return CMTime(value: sessionFramesFed - 1, timescale: scale)
    }

    static func restartDelaySeconds(isNormalRollover: Bool, retries: Int) -> Double {
        if isNormalRollover { return 0.05 }
        return min(5.0, max(1.0, pow(2.0, Double(min(max(0, retries), 3)))))
    }

    static func lookupArrivalDate(
        endSeconds: Double,
        targetRate: Double,
        arrivals: [(targetFrames: Int64, capturedAt: Date)]
    ) -> Date? {
        guard endSeconds.isFinite, endSeconds > 0, targetRate > 0 else { return nil }
        let endFrame = Int64((endSeconds * targetRate).rounded())
        guard endFrame > 0 else { return nil }
        return arrivals.first(where: { $0.targetFrames >= endFrame })?.capturedAt
    }

    struct TimestampedChunk: Equatable {
        let samples: [Int16]
        let capturedAt: Date
    }

    static func slicePrerollChunks(
        from ring: [TimestampedChunk],
        includePrerollSince: Date?,
        maxSamples: Int = holdPrerollMaxSamples
    ) -> [TimestampedChunk] {
        guard let since = includePrerollSince, maxSamples > 0 else { return [] }
        let eligible = ring.filter { $0.capturedAt.timeIntervalSince(since) >= -1e-6 && !$0.samples.isEmpty }
        guard !eligible.isEmpty else { return [] }
        var remainingBudget = maxSamples
        var reversedOut: [TimestampedChunk] = []
        for chunk in eligible.reversed() {
            guard remainingBudget > 0 else { break }
            if chunk.samples.count <= remainingBudget {
                reversedOut.append(chunk)
                remainingBudget -= chunk.samples.count
            } else {
                let tail = Array(chunk.samples.suffix(remainingBudget))
                reversedOut.append(TimestampedChunk(samples: tail, capturedAt: chunk.capturedAt))
                remainingBudget = 0
            }
        }
        return reversedOut.reversed()
    }

    enum Kind { case dictation(words: [String]), speech }

    enum Mode: Equatable {
        /// Home / Capabilities / Stage 1 Prompts: DictationTranscriber + NameModel + .frequentFinalization.
        case ambientWakeAndPrompts
        /// Open QuickNote recording or hold-to-talk lane: SpeechTranscriber (.timeIndexedProgressiveTranscription).
        case conversationalNote
    }

    enum Event {
        case volatile(String)
        /// Final text, and how long after its last audio arrived it was finalized.
        case final(String, latencyMs: Int?)
    }

    struct TaggedEvent {
        let event: Event
        let mode: Mode
        let sessionGeneration: Int
        let usedSpeechTranscriber: Bool
        let utteranceEpoch: Int

        init(
            event: Event,
            mode: Mode,
            sessionGeneration: Int,
            usedSpeechTranscriber: Bool,
            utteranceEpoch: Int = 0
        ) {
            self.event = event
            self.mode = mode
            self.sessionGeneration = sessionGeneration
            self.usedSpeechTranscriber = usedSpeechTranscriber
            self.utteranceEpoch = utteranceEpoch
        }
    }

    private final class SessionContext {
        let generation: Int
        var utteranceEpoch: Int
        let mode: Mode
        let usedSpeechTranscriber: Bool
        let builder: AsyncStream<AnalyzerInput>.Continuation
        let analyzerFormat: AVAudioFormat?
        let targetRate: Double
        let converter: AVAudioConverter?
        var sessionFramesFed: Int64 = 0
        var hasReceivedAudio = false
        var closed = false
        var intentionallyClosing = false
        var discarded = false
        var assembler = SpeechSegmentAssembler()

        init(
            generation: Int,
            utteranceEpoch: Int,
            mode: Mode,
            usedSpeechTranscriber: Bool,
            builder: AsyncStream<AnalyzerInput>.Continuation,
            analyzerFormat: AVAudioFormat?,
            targetRate: Double,
            converter: AVAudioConverter?
        ) {
            self.generation = generation
            self.utteranceEpoch = utteranceEpoch
            self.mode = mode
            self.usedSpeechTranscriber = usedSpeechTranscriber
            self.builder = builder
            self.analyzerFormat = analyzerFormat
            self.targetRate = targetRate
            self.converter = converter
        }
    }

    @Published private(set) var engine = "not started"
    @Published private(set) var lastFinal = ""
    @Published private(set) var lastVolatile = ""
    @Published private(set) var lastLatencyMs: Int?

    var onEvent: ((Event) -> Void)?
    var onTaggedEvent: ((TaggedEvent) -> Void)?

    private(set) var currentMode: Mode = .ambientWakeAndPrompts
    private var desiredMode: Mode = .ambientWakeAndPrompts
    private(set) var activeConversationalUsesSpeechTranscriber = false

    private let inputFormat = AVAudioFormat(
        commonFormat: .pcmFormatInt16,
        sampleRate: 16_000,
        channels: 1,
        interleaved: true
    )!
    private let conversionQueue = DispatchQueue(
        label: "com.joatlabs.joatbrain.stt.convert",
        qos: .userInteractive
    )
    private var analyzer: SpeechAnalyzer?
    private var activeSession: SessionContext?
    private var resultsTask: Task<Void, Never>?
    private var simulatedSessionStop: (() async -> Void)?
    private var transitionChain: Task<Void, Never>?

    /// Resample-accurate `(targetFrames, capturedAt)` mapping `range.end` back to chunk arrival time.
    private var arrivals: [(targetFrames: Int64, capturedAt: Date)] = []
    private var pendingChunks: [TimestampedChunk] = []
    private var holdPrerollBuffer: [TimestampedChunk] = []
    private var lastResultAt: Date = Date()
    private var lastVolatileLogged = ""
    private var mediaResetObserver: NSObjectProtocol?
    private var retryWorkItem: DispatchWorkItem?
    private var didPrepareConversationalAssets = false

    private let lock = NSLock()
    private(set) var running = false
    private var retries = 0
    private var generation = 0
    private var ambientUtteranceEpoch = 1
    private var ambientRotationQueued = false
    private var latestAmbientCutoff: Date = .distantPast
    private let kind: Kind
    let label: String

    // MARK: - Test Inspection Seams

    var simulatedSessionHookForTesting: ((_ mode: Mode, _ generation: Int) async -> (() async -> Void))?
    private var activeAnalyzerCountStorage = 0
    private var maxConcurrentAnalyzersStorage = 0

    var activeAnalyzerCountForTesting: Int {
        lock.lock()
        defer { lock.unlock() }
        return activeAnalyzerCountStorage
    }

    var maxConcurrentAnalyzersForTesting: Int {
        lock.lock()
        defer { lock.unlock() }
        return maxConcurrentAnalyzersStorage
    }

    var sessionGeneration: Int {
        lock.lock()
        defer { lock.unlock() }
        return generation
    }

    var currentUtteranceEpoch: Int {
        lock.lock()
        defer { lock.unlock() }
        return ambientUtteranceEpoch
    }

    /// Cuts the active `.ambientWakeAndPrompts` dictation utterance at a prompt/cancel/retry/exit
    /// boundary so unfinalized `DictationTranscriber` (`progressiveLongDictation`) hypotheses and
    /// `SpeechSegmentAssembler.volatileSegments` from an aborted or prior attempt NEVER continue
    /// onto a newly opened Stage 1 prompt, while keeping post-cutoff audio frames in FIFO order.
    @discardableResult
    func resetAmbientUtterance(reason: String) -> Int {
        let cutoff = Date()
        lock.lock()
        ambientUtteranceEpoch += 1
        let nextEpoch = ambientUtteranceEpoch
        if cutoff > latestAmbientCutoff {
            latestAmbientCutoff = cutoff
        }
        guard desiredMode == .ambientWakeAndPrompts, currentMode == .ambientWakeAndPrompts else {
            lock.unlock()
            return nextEpoch
        }
        pendingChunks.removeAll { $0.capturedAt < cutoff }
        holdPrerollBuffer.removeAll { $0.capturedAt < cutoff }

        var shouldScheduleRotate = false
        if let active = activeSession, !active.closed, !active.discarded {
            if active.hasReceivedAudio || !active.assembler.volatileSegments.isEmpty {
                active.discarded = true
                if running && !ambientRotationQueued {
                    ambientRotationQueued = true
                    shouldScheduleRotate = true
                }
            } else {
                active.utteranceEpoch = nextEpoch
            }
        } else if simulatedSessionStop != nil, running, !ambientRotationQueued {
            ambientRotationQueued = true
            shouldScheduleRotate = true
        }
        lock.unlock()

        if Thread.isMainThread {
            lastVolatile = ""
        } else {
            DispatchQueue.main.async { [weak self] in self?.lastVolatile = "" }
        }

        guard shouldScheduleRotate else { return nextEpoch }

        #if DEBUG
        if ProcessInfo.processInfo.environment["JOAT_SKIP_SIM_PROMPTS"] == "1",
           simulatedSessionHookForTesting == nil {
            lock.lock()
            ambientRotationQueued = false
            lock.unlock()
            return nextEpoch
        }
        #endif

        Log.add("[\(label)] cutting ambient dictation utterance (\(reason), epoch=\(nextEpoch))")
        scheduleTransition {
            self.lock.lock()
            let effectiveCutoff = self.latestAmbientCutoff
            self.lock.unlock()
            await self.tearDownActiveSessionInTransition(
                finalize: false,
                discard: true,
                discardBefore: effectiveCutoff,
                drainTimeout: 0
            )
            self.lock.lock()
            self.ambientRotationQueued = false
            let shouldBoot = self.running && self.desiredMode == .ambientWakeAndPrompts
            self.lock.unlock()
            if shouldBoot {
                await self.bootSessionInTransition(mode: .ambientWakeAndPrompts)
            }
        }
        return nextEpoch
    }

    private func recordAnalyzerActivated() {
        lock.lock()
        activeAnalyzerCountStorage += 1
        if activeAnalyzerCountStorage > maxConcurrentAnalyzersStorage {
            maxConcurrentAnalyzersStorage = activeAnalyzerCountStorage
        }
        lock.unlock()
    }

    private func recordAnalyzerDeactivated() {
        lock.lock()
        activeAnalyzerCountStorage = max(0, activeAnalyzerCountStorage - 1)
        lock.unlock()
    }

    init(kind: Kind = .dictation(words: WakeGate.sttContextualWords), label: String = "dictation") {
        self.kind = kind
        self.label = label
        if case .speech = kind {
            self.currentMode = .conversationalNote
            self.desiredMode = .conversationalNote
        }
        mediaResetObserver = NotificationCenter.default.addObserver(
            forName: AVAudioSession.mediaServicesWereResetNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            guard let self, self.running else { return }
            self.restart("media services reset", generation: self.sessionGeneration)
        }
    }

    deinit {
        if let mediaResetObserver {
            NotificationCenter.default.removeObserver(mediaResetObserver)
        }
        retryWorkItem?.cancel()
        resultsTask?.cancel()
        let oldAnalyzer = analyzer
        if oldAnalyzer != nil {
            Task { await oldAnalyzer?.cancelAndFinishNow() }
        }
    }

    // MARK: - Serialized Transition Queue

    @discardableResult
    private func scheduleTransition<T>(_ operation: @escaping () async -> T) -> Task<T, Never> {
        lock.lock()
        let prev = transitionChain
        let nextTask = Task.detached {
            if let prev {
                await prev.value
            }
            return await operation()
        }
        transitionChain = Task.detached {
            _ = await nextTask.value
        }
        lock.unlock()
        return nextTask
    }

    private static func awaitWithTimeout(
        seconds: TimeInterval,
        operation: @escaping () async -> Void
    ) async -> Bool {
        guard seconds > 0 else { return false }
        let nanos = UInt64(max(1.0, seconds * 1_000_000_000))
        let (stream, continuation) = AsyncStream<Bool>.makeStream()
        let workTask = Task.detached {
            await operation()
            continuation.yield(true)
            continuation.finish()
        }
        let timerTask = Task.detached {
            try? await Task.sleep(nanoseconds: nanos)
            continuation.yield(false)
            continuation.finish()
        }
        var finishedInTime = false
        for await first in stream {
            finishedInTime = first
            break
        }
        timerTask.cancel()
        if !finishedInTime {
            workTask.cancel()
        }
        return finishedInTime
    }

    // MARK: - Startup & Mode Transitions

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
        if ProcessInfo.processInfo.environment["JOAT_SKIP_SIM_PROMPTS"] == "1",
           simulatedSessionHookForTesting == nil {
            engine = "dictation · simulator"
            return
        }
        #endif
        retryWorkItem?.cancel()
        retryWorkItem = nil
        lock.lock()
        if running {
            lock.unlock()
            return
        }
        running = true
        let modeToBoot = desiredMode
        lock.unlock()

        scheduleTransition {
            self.lock.lock()
            let stillWanted = self.running && self.activeSession == nil && self.simulatedSessionStop == nil
            let mode = self.desiredMode
            self.lock.unlock()
            if stillWanted {
                await self.bootSessionInTransition(mode: mode)
            } else {
                _ = modeToBoot
            }
        }
    }

    /// Switches from `.ambientWakeAndPrompts` into `.conversationalNote` (`SpeechTranscriber`),
    /// optionally seeding up to `1.2 s` (`19,200` samples) of timestamped preroll captured since
    /// `includePrerollSince` (used for `hold: talk`), and returns the seeded PCM samples so
    /// `QuickNotes.audioCheck` can write a 1:1 matching WAV.
    @MainActor
    func enterConversationalNoteMode(includePrerollSince: Date?) async -> [Int16] {
        let transitionStartedAt = Date()
        let task = scheduleTransition {
            await MainActor.run {
                self.retryWorkItem?.cancel()
                self.retryWorkItem = nil
            }
            await self.tearDownActiveSessionInTransition(
                finalize: false,
                discard: true,
                discardBefore: includePrerollSince ?? transitionStartedAt,
                drainTimeout: 0
            )

            self.lock.lock()
            self.ambientRotationQueued = false
            self.running = true
            self.desiredMode = .conversationalNote
            self.currentMode = .conversationalNote
            let seeded: [TimestampedChunk]
            if let includePrerollSince {
                seeded = Self.slicePrerollChunks(
                    from: self.holdPrerollBuffer,
                    includePrerollSince: includePrerollSince,
                    maxSamples: Self.holdPrerollMaxSamples
                )
                self.pendingChunks = seeded
            } else {
                // Caller explicitly requested NO pre-call preroll: never replay audio from
                // before `transitionStartedAt` (e.g. a prior paused QuickNote segment), while
                // keeping any live chunks captured AT OR AFTER `transitionStartedAt` during
                // teardown so words spoken after tapping record are not dropped.
                seeded = []
                self.pendingChunks.removeAll { $0.capturedAt < transitionStartedAt }
            }
            self.lock.unlock()

            await self.bootSessionInTransition(mode: .conversationalNote)
            return seeded.flatMap(\.samples)
        }
        return await task.value
    }

    /// Fences the active `.conversationalNote` stream at `sessionFramesFed`, drains finalized
    /// results through `finalize(through:)` bounded by `0.80 s`, and immediately boots the next
    /// `.ambientWakeAndPrompts` session from any post-close frames buffered during the drain.
    @MainActor
    func exitConversationalNoteModeAndFinalize(discard: Bool) async {
        await exitConversationalNoteModeAndFinalize(
            discard: discard,
            drainTimeout: Self.finalizeDrainTimeoutSeconds
        )
    }

    @MainActor
    func exitConversationalNoteModeAndFinalize(
        discard: Bool,
        drainTimeout: TimeInterval
    ) async {
        let task = scheduleTransition {
            await MainActor.run {
                self.retryWorkItem?.cancel()
                self.retryWorkItem = nil
            }
            await self.tearDownActiveSessionInTransition(
                finalize: !discard,
                discard: discard,
                drainTimeout: drainTimeout
            )

            self.lock.lock()
            self.ambientRotationQueued = false
            self.desiredMode = .ambientWakeAndPrompts
            self.currentMode = .ambientWakeAndPrompts
            self.activeConversationalUsesSpeechTranscriber = false
            self.running = true
            self.lock.unlock()

            await self.bootSessionInTransition(mode: .ambientWakeAndPrompts)
        }
        await task.value
    }

    private func tearDownActiveSessionInTransition(
        finalize: Bool,
        discard: Bool,
        discardBefore: Date? = nil,
        drainTimeout: TimeInterval
    ) async {
        // 1. Drain serial conversionQueue so every pre-close chunk is converted & yielded,
        //    then atomically detach activeSession so post-close chunks buffer for the next session.
        let detached: (session: SessionContext?, fenceTime: CMTime?) = await withCheckedContinuation { cont in
            conversionQueue.async {
                self.lock.lock()
                let closing = self.activeSession
                self.activeSession = nil
                if let closing {
                    closing.closed = true
                    closing.intentionallyClosing = true
                    if discard {
                        closing.discarded = true
                    }
                }
                if discard {
                    if let cutoff = discardBefore {
                        self.pendingChunks.removeAll { $0.capturedAt < cutoff }
                    } else {
                        self.pendingChunks.removeAll(keepingCapacity: true)
                    }
                }
                self.lock.unlock()

                var fence: CMTime?
                if let closing {
                    fence = Self.finalSampleFenceTime(
                        sessionFramesFed: closing.sessionFramesFed,
                        targetRate: closing.targetRate
                    )
                    if !finalize || discard || fence == nil {
                        closing.builder.finish()
                    }
                }
                cont.resume(returning: (closing, fence))
            }
        }

        if let simStop = simulatedSessionStop {
            detached.session?.builder.finish()
            simulatedSessionStop = nil
            await simStop()
            recordAnalyzerDeactivated()
            return
        }

        let closingAnalyzer = analyzer
        let closingResultsTask = resultsTask
        analyzer = nil
        resultsTask = nil

        guard closingAnalyzer != nil || closingResultsTask != nil else {
            detached.session?.builder.finish()
            return
        }

        if finalize, !discard, let closingAnalyzer, let fence = detached.fenceTime {
            let closingSession = detached.session
            let completedInTime = await Self.awaitWithTimeout(seconds: drainTimeout) {
                try? await closingAnalyzer.finalize(through: fence)
                closingSession?.builder.finish()
                try? await closingAnalyzer.finalizeAndFinishThroughEndOfInput()
                await closingResultsTask?.value
            }
            if !completedInTime {
                closingSession?.builder.finish()
                closingResultsTask?.cancel()
                if let closingSession {
                    self.flushRemainingVolatileOnClose(session: closingSession)
                }
                Task.detached { await closingAnalyzer.cancelAndFinishNow() }
            } else if let closingSession {
                self.flushRemainingVolatileOnClose(session: closingSession)
            }
        } else {
            detached.session?.builder.finish()
            closingResultsTask?.cancel()
            if let closingAnalyzer {
                let cancelledInTime = await Self.awaitWithTimeout(seconds: 0.50) {
                    await closingAnalyzer.cancelAndFinishNow()
                }
                _ = cancelledInTime
            }
        }
        recordAnalyzerDeactivated()
    }

    private func flushRemainingVolatileOnClose(session: SessionContext) {
        lock.lock()
        guard !session.discarded, let leftover = session.assembler.drainRemainingAsFinal() else {
            lock.unlock()
            return
        }
        lock.unlock()
        emitOutput(.final(leftover), latency: nil, session: session)
    }

    private func restart(_ why: String, generation g: Int, isNormalRollover: Bool = false) {
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.lock.lock()
            guard g == self.generation else {
                self.lock.unlock()
                return
            }
            if let current = self.activeSession, current.intentionallyClosing {
                self.lock.unlock()
                return
            }
            self.lock.unlock()

            self.retryWorkItem?.cancel()
            self.retryWorkItem = nil
            let delay = Self.restartDelaySeconds(isNormalRollover: isNormalRollover, retries: self.retries)
            if isNormalRollover {
                self.retries = 0
                Log.add("[\(self.label)] speech session rolling over (\(why)); seamlessly re-arming")
            } else {
                self.retries += 1
                Log.add("[\(self.label)] speech recognition stopped (\(why)); restarting in \(String(format: "%.1f", delay)) s")
                self.engine = "restarting in \(max(1, Int(delay.rounded()))) s"
            }

            self.scheduleTransition {
                self.lock.lock()
                guard g == self.generation else {
                    self.lock.unlock()
                    return
                }
                self.lock.unlock()
                await self.tearDownActiveSessionInTransition(
                    finalize: false,
                    discard: false,
                    drainTimeout: 0
                )
                self.lock.lock()
                self.running = false
                self.lock.unlock()

                let work = DispatchWorkItem { [weak self] in
                    self?.retryWorkItem = nil
                    self?.start()
                }
                await MainActor.run {
                    self.retryWorkItem?.cancel()
                    self.retryWorkItem = work
                    DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
                }
            }
        }
    }

    private func bootSessionInTransition(mode: Mode) async {
        lock.lock()
        generation += 1
        let g = generation
        let initialEpoch = ambientUtteranceEpoch
        currentMode = mode
        lock.unlock()

        if let simHook = simulatedSessionHookForTesting {
            recordAnalyzerActivated()
            activeConversationalUsesSpeechTranscriber = (mode == .conversationalNote)
            let stopClosure = await simHook(mode, g)
            simulatedSessionStop = stopClosure
            await MainActor.run {
                self.retries = 0
                self.engine = (mode == .conversationalNote ? "SpeechTranscriber" : "DictationTranscriber") + " — simulated"
            }
            return
        }

        #if DEBUG
        if ProcessInfo.processInfo.environment["JOAT_SKIP_SIM_PROMPTS"] == "1" {
            await MainActor.run { self.engine = "dictation · simulator" }
            return
        }
        #endif

        if Bundle.main.object(forInfoDictionaryKey: "NSSpeechRecognitionUsageDescription") != nil {
            let auth = await withCheckedContinuation { c in
                SFSpeechRecognizer.requestAuthorization { c.resume(returning: $0) }
            }
            if retries > 0 {
                Log.add("speech authorization: \(auth.rawValue) (3 = authorized)")
            }
        }

        let locale = Locale(identifier: "en-US")
        let module: any SpeechModule
        var name: String
        var context: AnalysisContext?
        var usesSpeechTranscriber = false
        let (stream, builder) = AsyncStream<AnalyzerInput>.makeStream()

        // Determine target format & create SessionContext after configuring module.
        var attachResultsReader: ((SessionContext) -> Task<Void, Never>)?

        switch mode {
        case .ambientWakeAndPrompts:
            let words: [String]
            if case .dictation(let configuredWords) = kind {
                words = configuredWords
            } else {
                words = ["JOAT", "Hey JOAT"]
            }
            let preset = Self.baseDictationPreset()
            let model = await NameModel.prepare()
            let hints = Self.configuredContentHints(for: preset, customModel: model)
            let dtLocale = await DictationTranscriber.supportedLocale(equivalentTo: locale) ?? locale
            let t = DictationTranscriber(
                locale: dtLocale,
                contentHints: hints,
                transcriptionOptions: Self.liveTranscriptionOptions,
                reportingOptions: Self.liveReportingOptions,
                attributeOptions: preset.attributeOptions.union([.audioTimeRange])
            )
            module = t
            name = "DictationTranscriber (long, far-field)"
            let contactWords = Recipients.sttContextualContactNames()
            var mergedWords: [String] = []
            var seenLower = Set<String>()
            for w in (words + contactWords) {
                let trimmed = w.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !trimmed.isEmpty, seenLower.insert(trimmed.lowercased()).inserted else { continue }
                mergedWords.append(trimmed)
            }
            if !mergedWords.isEmpty {
                let ctx = AnalysisContext()
                ctx.contextualStrings[.general] = mergedWords
                context = ctx
                name += " + custom words \(words) (+\(contactWords.count) contacts)"
            }
            if hints.contains(where: { "\($0)".contains("customizedLanguage") }) {
                name += " + pronunciation model"
            }
            attachResultsReader = { [weak self] session in
                Task { [weak self] in
                    do {
                        for try await r in t.results {
                            self?.handleResult(
                                text: String(r.text.characters),
                                isFinal: r.isFinal,
                                range: r.range,
                                finalizationTime: r.resultsFinalizationTime,
                                session: session
                            )
                        }
                        guard let self, !session.intentionallyClosing else { return }
                        self.flushRemainingVolatileOnClose(session: session)
                        self.restart("results ended", generation: g, isNormalRollover: true)
                    } catch {
                        guard let self, !session.intentionallyClosing, !Task.isCancelled else { return }
                        Log.add("[\(self.label)] dictation results ended: \(error)")
                        self.restart("results failed", generation: g, isNormalRollover: false)
                    }
                }
            }

        case .conversationalNote:
            let noteWords: [String]
            if case .dictation(let configuredWords) = kind {
                noteWords = configuredWords
            } else {
                noteWords = ["JOAT"]
            }
            let noteContacts = Recipients.sttContextualContactNames()
            var noteMergedWords: [String] = []
            var noteSeenLower = Set<String>()
            for w in (noteWords + noteContacts) {
                let trimmed = w.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !trimmed.isEmpty, noteSeenLower.insert(trimmed.lowercased()).inserted else { continue }
                noteMergedWords.append(trimmed)
            }
            if !noteMergedWords.isEmpty {
                let ctx = AnalysisContext()
                ctx.contextualStrings[.general] = noteMergedWords
                context = ctx
            }
            if SpeechTranscriber.isAvailable,
               let supported = await SpeechTranscriber.supportedLocale(equivalentTo: locale) {
                let t = SpeechTranscriber(
                    locale: supported,
                    preset: Self.conversationalSpeechPreset()
                )
                module = t
                usesSpeechTranscriber = true
                name = "SpeechTranscriber (conversational)" + (noteContacts.isEmpty ? "" : " (+\(noteContacts.count) contacts)")
                attachResultsReader = { [weak self] session in
                    Task { [weak self] in
                        do {
                            for try await r in t.results {
                                self?.handleResult(
                                    text: String(r.text.characters),
                                    isFinal: r.isFinal,
                                    range: r.range,
                                    finalizationTime: r.resultsFinalizationTime,
                                    session: session
                                )
                            }
                            guard let self, !session.intentionallyClosing else { return }
                            self.flushRemainingVolatileOnClose(session: session)
                            self.restart("results ended", generation: g, isNormalRollover: true)
                        } catch {
                            guard let self, !session.intentionallyClosing, !Task.isCancelled else { return }
                            Log.add("[\(self.label)] SpeechTranscriber results ended: \(error)")
                            self.restart("results failed", generation: g, isNormalRollover: false)
                        }
                    }
                }
            } else {
                let preset = DictationTranscriber.Preset.timeIndexedLongDictation
                let hints = Self.conversationalFallbackContentHints(for: preset)
                let dtLocale = await DictationTranscriber.supportedLocale(equivalentTo: locale) ?? locale
                let t = DictationTranscriber(
                    locale: dtLocale,
                    contentHints: hints,
                    transcriptionOptions: preset.transcriptionOptions,
                    reportingOptions: Self.conversationalFallbackReportingOptions,
                    attributeOptions: preset.attributeOptions.union([.audioTimeRange])
                )
                module = t
                usesSpeechTranscriber = false
                name = "DictationTranscriber (conversational fallback)"
                attachResultsReader = { [weak self] session in
                    Task { [weak self] in
                        do {
                            for try await r in t.results {
                                self?.handleResult(
                                    text: String(r.text.characters),
                                    isFinal: r.isFinal,
                                    range: r.range,
                                    finalizationTime: r.resultsFinalizationTime,
                                    session: session
                                )
                            }
                            guard let self, !session.intentionallyClosing else { return }
                            self.flushRemainingVolatileOnClose(session: session)
                            self.restart("results ended", generation: g, isNormalRollover: true)
                        } catch {
                            guard let self, !session.intentionallyClosing, !Task.isCancelled else { return }
                            Log.add("[\(self.label)] conversational fallback results ended: \(error)")
                            self.restart("results failed", generation: g, isNormalRollover: false)
                        }
                    }
                }
            }
        }

        activeConversationalUsesSpeechTranscriber = (mode == .conversationalNote) && usesSpeechTranscriber
        let engineLabel = name
        await MainActor.run {
            if !self.engine.hasSuffix("listening") {
                self.engine = engineLabel
            }
        }

        var activatedAnalyzer = false
        do {
            // Prepare assets for active module and pre-warm SpeechTranscriber at initial boot when available.
            var modulesToPrepare: [any SpeechModule] = [module]
            if !didPrepareConversationalAssets {
                didPrepareConversationalAssets = true
                if mode == .ambientWakeAndPrompts,
                   SpeechTranscriber.isAvailable,
                   let stLocale = await SpeechTranscriber.supportedLocale(equivalentTo: locale) {
                    let warmST = SpeechTranscriber(locale: stLocale, preset: Self.conversationalSpeechPreset())
                    modulesToPrepare.append(warmST)
                }
            }
            if let request = try await AssetInventory.assetInstallationRequest(supporting: modulesToPrepare) {
                Log.add("downloading speech model for en-US…")
                try await request.downloadAndInstall()
                Log.add("speech model installed")
            } else if modulesToPrepare.count > 1,
                      let activeReq = try await AssetInventory.assetInstallationRequest(supporting: [module]) {
                try await activeReq.downloadAndInstall()
            }

            let format = await SpeechAnalyzer.bestAvailableAudioFormat(
                compatibleWith: [module],
                considering: inputFormat
            )
            let resolvedTargetFormat = (format != nil && format != inputFormat) ? format : nil
            let targetRate = resolvedTargetFormat?.sampleRate ?? inputFormat.sampleRate
            let persistentConverter: AVAudioConverter? = resolvedTargetFormat.flatMap {
                AVAudioConverter(from: inputFormat, to: $0)
            }

            let session = SessionContext(
                generation: g,
                utteranceEpoch: initialEpoch,
                mode: mode,
                usedSpeechTranscriber: usesSpeechTranscriber,
                builder: builder,
                analyzerFormat: resolvedTargetFormat,
                targetRate: targetRate,
                converter: persistentConverter
            )

            recordAnalyzerActivated()
            activatedAnalyzer = true

            let newAnalyzer = SpeechAnalyzer(modules: [module], options: Self.analyzerOptions)
            self.analyzer = newAnalyzer
            self.resultsTask = attachResultsReader?(session)
            if let context {
                try await newAnalyzer.setContext(context)
            }
            try await newAnalyzer.start(inputSequence: stream)

            // Atomically drain queued pendingChunks and open live ingress in strict FIFO order on conversionQueue.
            let flushedSampleCount: Int = await withCheckedContinuation { cont in
                conversionQueue.async {
                    self.lock.lock()
                    session.utteranceEpoch = self.ambientUtteranceEpoch
                    let queued = self.pendingChunks
                    if queued.contains(where: { !$0.samples.isEmpty }) {
                        session.hasReceivedAudio = true
                    }
                    self.pendingChunks.removeAll(keepingCapacity: true)
                    self.arrivals.removeAll()
                    self.lastResultAt = Date()
                    self.activeSession = session
                    self.lock.unlock()

                    var totalSamples = 0
                    let chunkSize = 3_200
                    for entry in queued where !entry.samples.isEmpty {
                        totalSamples += entry.samples.count
                        var idx = 0
                        while idx < entry.samples.count {
                            let end = min(idx + chunkSize, entry.samples.count)
                            self.convertAndYieldOnQueue(
                                samples: Array(entry.samples[idx..<end]),
                                capturedAt: entry.capturedAt,
                                session: session
                            )
                            idx = end
                        }
                    }
                    cont.resume(returning: totalSamples)
                }
            }

            await MainActor.run {
                self.retries = 0
                self.engine = engineLabel + " — listening"
            }
            Log.add("[\(label)] analyzer listening [\(mode)] (\(flushedSampleCount == 0 ? "live" : "flushed \(flushedSampleCount) buffered samples"))")
        } catch {
            builder.finish()
            resultsTask?.cancel()
            resultsTask = nil
            let failedAnalyzer = analyzer
            analyzer = nil
            if failedAnalyzer != nil {
                await failedAnalyzer?.cancelAndFinishNow()
            }
            if activatedAnalyzer {
                recordAnalyzerDeactivated()
            }
            Log.add("[\(label)] STT start failed: \(error)")
            restart("start failed: \(error.localizedDescription)", generation: g, isNormalRollover: false)
        }
    }

    // MARK: - Rolling Pre-Buffer, 1.2s Hold Preroll Ring Buffer, & Audio Feed

    private func appendToHoldPrerollLocked(_ samples: [Int16], capturedAt: Date) {
        guard !samples.isEmpty else { return }
        if samples.count >= Self.holdPrerollMaxSamples {
            holdPrerollBuffer = [
                TimestampedChunk(
                    samples: Array(samples.suffix(Self.holdPrerollMaxSamples)),
                    capturedAt: capturedAt
                ),
            ]
            return
        }
        holdPrerollBuffer.append(TimestampedChunk(samples: samples, capturedAt: capturedAt))
        var total = holdPrerollBuffer.reduce(0) { $0 + $1.samples.count }
        while total > Self.holdPrerollMaxSamples, !holdPrerollBuffer.isEmpty {
            let excess = total - Self.holdPrerollMaxSamples
            let first = holdPrerollBuffer[0]
            if first.samples.count <= excess {
                total -= first.samples.count
                holdPrerollBuffer.removeFirst()
            } else {
                let trimmed = Array(first.samples.dropFirst(excess))
                holdPrerollBuffer[0] = TimestampedChunk(samples: trimmed, capturedAt: first.capturedAt)
                total -= excess
            }
        }
    }

    private func appendToPrebufferLocked(_ samples: [Int16], capturedAt: Date) {
        guard !samples.isEmpty else { return }
        if samples.count >= Self.maxPrebufferSamples {
            pendingChunks = [
                TimestampedChunk(
                    samples: Array(samples.suffix(Self.maxPrebufferSamples)),
                    capturedAt: capturedAt
                ),
            ]
            return
        }
        pendingChunks.append(TimestampedChunk(samples: samples, capturedAt: capturedAt))
        var total = pendingChunks.reduce(0) { $0 + $1.samples.count }
        while total > Self.maxPrebufferSamples, !pendingChunks.isEmpty {
            let excess = total - Self.maxPrebufferSamples
            let first = pendingChunks[0]
            if first.samples.count <= excess {
                total -= first.samples.count
                pendingChunks.removeFirst()
            } else {
                let trimmed = Array(first.samples.dropFirst(excess))
                pendingChunks[0] = TimestampedChunk(samples: trimmed, capturedAt: first.capturedAt)
                total -= excess
            }
        }
    }

    func bufferSamplesForTesting(_ samples: [Int16]) {
        lock.lock()
        appendToPrebufferLocked(samples, capturedAt: Date())
        lock.unlock()
    }

    var bufferedSampleCountForTesting: Int {
        lock.lock()
        defer { lock.unlock() }
        return pendingChunks.reduce(0) { $0 + $1.samples.count }
    }

    func drainBufferedSamplesForTesting() -> [Int16] {
        lock.lock()
        defer { lock.unlock() }
        let out = pendingChunks.flatMap(\.samples)
        pendingChunks.removeAll()
        return out
    }

    func sliceHoldPrerollForTesting(includePrerollSince: Date?) -> [Int16] {
        lock.lock()
        let snapshot = holdPrerollBuffer
        lock.unlock()
        return Self.slicePrerollChunks(from: snapshot, includePrerollSince: includePrerollSince)
            .flatMap(\.samples)
    }

    /// Feeds one 16 kHz mono signed 16-bit PCM frame.
    func feed(_ samples: [Int16]) {
        feed(samples, capturedAt: Date())
    }

    func feed(_ samples: [Int16], capturedAt: Date) {
        guard !samples.isEmpty else { return }
        lock.lock()
        appendToHoldPrerollLocked(samples, capturedAt: capturedAt)
        guard let session = activeSession, !session.closed, !session.discarded else {
            appendToPrebufferLocked(samples, capturedAt: capturedAt)
            let needsWake = !running && retryWorkItem != nil
            lock.unlock()
            if needsWake {
                ensureRunningNow()
            }
            return
        }
        session.hasReceivedAudio = true
        lock.unlock()

        conversionQueue.async { [weak self] in
            self?.convertAndYieldOnQueue(samples: samples, capturedAt: capturedAt, session: session)
        }
    }

    private func convertAndYieldOnQueue(
        samples: [Int16],
        capturedAt: Date,
        session: SessionContext
    ) {
        guard !session.closed, !session.discarded, !samples.isEmpty else { return }
        let count = AVAudioFrameCount(samples.count)
        guard let buf = AVAudioPCMBuffer(pcmFormat: inputFormat, frameCapacity: count) else { return }
        buf.frameLength = count
        samples.withUnsafeBufferPointer { src in
            buf.int16ChannelData![0].update(from: src.baseAddress!, count: samples.count)
        }

        var out: AVAudioPCMBuffer = buf
        if let converter = session.converter, let target = session.analyzerFormat {
            let ratio = target.sampleRate / inputFormat.sampleRate
            let cap = max(AVAudioFrameCount(ceil(Double(count) * ratio)) + 128, 1024)
            guard let converted = AVAudioPCMBuffer(pcmFormat: target, frameCapacity: cap) else { return }
            var given = false
            var err: NSError?
            let convertStatus = converter.convert(to: converted, error: &err) { _, status in
                if given { status.pointee = .noDataNow; return nil }
                given = true
                status.pointee = .haveData
                return buf
            }
            if let err {
                Log.add("convert error: \(err)")
                return
            }
            if convertStatus == .error {
                Log.add("convert error: AVAudioConverter returned .error")
                return
            }
            out = converted
        }
        guard out.frameLength > 0, !session.closed, !session.discarded else { return }

        let timescale = Int32(max(1, Int(session.targetRate.rounded())))
        let startTime = CMTime(value: session.sessionFramesFed, timescale: timescale)
        session.sessionFramesFed += Int64(out.frameLength)
        let cumulativeTargetFrames = session.sessionFramesFed

        lock.lock()
        if session.generation == generation {
            arrivals.append((targetFrames: cumulativeTargetFrames, capturedAt: capturedAt))
            if arrivals.count > 3_000 {
                arrivals.removeFirst(arrivals.count - 3_000)
            }
        }
        lock.unlock()

        session.builder.yield(AnalyzerInput(buffer: out, bufferStartTime: startTime))
    }

    // MARK: - Result Handling via SpeechSegmentAssembler

    private func handleResult(
        text: String,
        isFinal: Bool,
        range: CMTimeRange,
        finalizationTime: CMTime,
        session: SessionContext
    ) {
        let resolvedOutputs: [(output: SpeechSegmentAssembler.Output, latency: Int?)]
        lock.lock()
        guard !session.discarded, session.generation == generation else {
            lock.unlock()
            return
        }
        lastResultAt = Date()
        let timedOutputs = session.assembler.ingestTimed(
            text: text,
            isFinal: isFinal,
            range: range,
            resultsFinalizationTime: finalizationTime
        )
        let now = Date()
        resolvedOutputs = timedOutputs.map { item in
            var segLatency: Int?
            if case .final = item.output {
                let endSec = item.endSeconds ?? range.end.seconds
                if let arrivedAt = Self.lookupArrivalDate(
                    endSeconds: endSec,
                    targetRate: session.targetRate,
                    arrivals: arrivals
                ) {
                    let rawLatency = Int(now.timeIntervalSince(arrivedAt) * 1000)
                    if rawLatency >= 0 && rawLatency <= 60_000 {
                        segLatency = rawLatency
                    }
                }
            }
            return (output: item.output, latency: segLatency)
        }
        lock.unlock()

        for entry in resolvedOutputs {
            emitOutput(entry.output, latency: entry.latency, session: session)
        }
    }

    private func emitOutput(
        _ output: SpeechSegmentAssembler.Output,
        latency: Int?,
        session: SessionContext
    ) {
        let event: Event
        switch output {
        case .final(let trimmed):
            if retries > 0 {
                DispatchQueue.main.async { self.retries = 0 }
            }
            Log.add("[\(label)] STT final [\(session.mode)] (\(latency.map { "\($0) ms after its audio" } ?? "latency n/a")): \(trimmed)")
            DispatchQueue.main.async {
                self.lastFinal = trimmed
                self.lastLatencyMs = latency
                self.lastVolatile = ""
            }
            event = .final(trimmed, latencyMs: latency)

        case .volatile(let trimmed):
            if !trimmed.isEmpty,
               trimmed != lastVolatileLogged,
               trimmed.count % 12 == 0 || trimmed.hasSuffix("?") || trimmed.hasSuffix(".") {
                lastVolatileLogged = trimmed
                Log.add("[\(label)] hearing [\(session.mode)]: \(trimmed.suffix(80))")
            }
            DispatchQueue.main.async {
                self.lastVolatile = trimmed
            }
            event = .volatile(trimmed)
        }

        lock.lock()
        let epochSnapshot = session.utteranceEpoch
        lock.unlock()
        let tagged = TaggedEvent(
            event: event,
            mode: session.mode,
            sessionGeneration: session.generation,
            usedSpeechTranscriber: session.usedSpeechTranscriber,
            utteranceEpoch: epochSnapshot
        )
        onTaggedEvent?(tagged)
        onEvent?(event)
    }
}
