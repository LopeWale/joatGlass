import Foundation
import AVFoundation
import Combine

/// Spoken replies are the wearer's choice and OFF unless they turn them on
/// (2026-10-23: "I could read it on the glass ... let me choose it"): every
/// answer is on the lens either way. "JOAT, speak your answers" / "JOAT,
/// stop talking", or the switch in JOAT Brain. When on, they are spoken
/// only into AirPods or other headphones, never out of the phone's speaker.
final class Voice: NSObject, ObservableObject, AVSpeechSynthesizerDelegate {
    static let spokenRepliesKey = "joat.voice.spokenReplies"
    private var isSyncingSettings = false
    private var settingsCancellable: AnyCancellable?

    @Published var spokenReplies: Bool = (JOATSettings.resolveDefaultStore().object(forKey: Voice.spokenRepliesKey) as? NSNumber)?.boolValue ?? false {
        didSet {
            guard !isSyncingSettings else { return }
            JOATSettings.resolveDefaultStore().set(spokenReplies, forKey: Self.spokenRepliesKey)
            let value = spokenReplies
            if Thread.isMainThread {
                MainActor.assumeIsolated {
                    if JOATSettings.shared.ai.spokenReplies != value {
                        JOATSettings.shared.ai.spokenReplies = value
                    }
                }
            } else {
                DispatchQueue.main.async {
                    if JOATSettings.shared.ai.spokenReplies != value {
                        JOATSettings.shared.ai.spokenReplies = value
                    }
                }
            }
            Log.add("spoken replies \(spokenReplies ? "on" : "off")")
        }
    }
    static let earPorts: Set<AVAudioSession.Port> = [
        .bluetoothA2DP, .bluetoothHFP, .bluetoothLE, .headphones, .carAudio, .usbAudio,
    ]
    /// Outputs that radiate into open air where the G2 temple mics can hear TTS echo
    /// (personal AirPods/headphones stay inside the ear canal and must NEVER drop wearer speech).
    static let openAirPorts: Set<AVAudioSession.Port> = [
        .carAudio, .builtInSpeaker,
    ]

    static func routeCausesAcousticEcho(_ portTypes: [AVAudioSession.Port]) -> Bool {
        portTypes.contains { openAirPorts.contains($0) }
    }

    /// Route query seam (defaults to active `AVAudioSession` output ports).
    var currentOutputPorts: () -> [AVAudioSession.Port] = {
        AVAudioSession.sharedInstance().currentRoute.outputs.map(\.portType)
    }
    /// Synthesizer active seam for unit tests simulating CarPlay/call TTS start contention.
    var isSynthSpeaking: (() -> Bool)?

    @Published private(set) var speaking = false
    /// Invoked on the main queue when an utterance finishes so `Brain` can give
    /// the wearer their full follow-up window after spoken replies conclude.
    var onFinishSpeaking: (() -> Void)?
    private var startedAt = Date.distantPast
    private var finishedAt = Date.distantPast
    private var speakingOutLoud = false
    private var synth = AVSpeechSynthesizer()

    override init() {
        super.init()
        synth.delegate = self
        synth.usesApplicationAudioSession = true
        let bindSpokenReplies = { [weak self] in
            MainActor.assumeIsolated {
                guard let self else { return }
                if self.spokenReplies != JOATSettings.shared.ai.spokenReplies {
                    self.isSyncingSettings = true
                    self.spokenReplies = JOATSettings.shared.ai.spokenReplies
                    self.isSyncingSettings = false
                }
                self.settingsCancellable = JOATSettings.shared.ai.$spokenReplies
                    .dropFirst()
                    .sink { [weak self] next in
                        guard let self, self.spokenReplies != next else { return }
                        self.isSyncingSettings = true
                        self.spokenReplies = next
                        self.isSyncingSettings = false
                        Log.add("spoken replies \(next ? "on" : "off")")
                    }
            }
        }
        if Thread.isMainThread {
            bindSpokenReplies()
        } else {
            DispatchQueue.main.async(execute: bindSpokenReplies)
        }
        // After a media-services reset the old synthesizer is dead: replies
        // went silent until a relaunch (review, 2026-10-30).
        NotificationCenter.default.addObserver(forName: AVAudioSession.mediaServicesWereResetNotification,
                                               object: nil, queue: .main) { [weak self] _ in
            guard let self else { return }
            Log.add("media services reset; new speech synthesizer")
            self.synth = AVSpeechSynthesizer()
            self.synth.delegate = self
            self.synth.usesApplicationAudioSession = true
            self.speaking = false
            self.speakingOutLoud = false
        }
    }

    func say(_ text: String) {
        guard spokenReplies else {
            Log.add("not spoken (spoken replies off): \(text.prefix(120))")
            return
        }
        speakToHeadphones(text, stopCurrent: false, tag: "speak")
    }

    /// Turn-by-turn navigation cues use their own preference (`Navigation.spokenDirections`),
    /// independent of general `spokenReplies`, while preserving the headphones-only
    /// rule and mic echo suppression (`speaking`/`startedAt`/`finishedAt`).
    func sayNavigation(_ text: String) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        speakToHeadphones(trimmed, stopCurrent: true, tag: "speak nav")
    }

    func stopSpeaking() {
        if synth.isSpeaking {
            synth.stopSpeaking(at: .immediate)
        }
        speaking = false
        speakingOutLoud = false
    }

    private func speakToHeadphones(_ text: String, stopCurrent: Bool, tag: String) {
        let portTypes = currentOutputPorts()
        let route = portTypes.map(\.rawValue).joined(separator: ",")
        guard portTypes.contains(where: { Self.earPorts.contains($0) }) else {
            Log.add("not spoken, no headphones (\(route)): \(text.prefix(120))")
            return
        }
        if stopCurrent, synth.isSpeaking {
            synth.stopSpeaking(at: .word)
        }
        Log.add("\(tag) (\(route)): \(text.prefix(120))")
        speaking = true
        startedAt = Date()
        speakingOutLoud = Self.routeCausesAcousticEcho(portTypes)
        let u = AVSpeechUtterance(string: text)
        u.voice = AVSpeechSynthesisVoice(language: "en-US")
        synth.speak(u)
    }

    func speechSynthesizer(_ s: AVSpeechSynthesizer, didStart u: AVSpeechUtterance) {
        DispatchQueue.main.async { self.speaking = true; self.startedAt = Date() }
    }
    func speechSynthesizer(_ s: AVSpeechSynthesizer, didFinish u: AVSpeechUtterance) {
        DispatchQueue.main.async {
            let nowSpeaking = s.isSpeaking
            self.speaking = nowSpeaking
            self.finishedAt = Date()
            if !nowSpeaking { self.onFinishSpeaking?() }
        }
    }
    /// A reply cut off (a call, another app's audio) ends too: otherwise
    /// `speaking` stayed true and every note sentence and follow-up after it
    /// was dropped as JOAT's own voice (review, 2026-10-30).
    func speechSynthesizer(_ s: AVSpeechSynthesizer, didCancel u: AVSpeechUtterance) {
        DispatchQueue.main.async {
            let nowSpeaking = s.isSpeaking
            self.speaking = nowSpeaking
            self.finishedAt = Date()
            if !nowSpeaking { self.onFinishSpeaking?() }
        }
    }

    /// Was an open-air speaker (e.g. `.carAudio`) talking when a sentence that
    /// ended at `moment` was heard? Personal headphones (AirPods / BT) never
    /// leak into the G2 temple mics and must never discard the wearer's speech.
    func wasSpeaking(at moment: Date) -> Bool {
        // Recover quickly if AVSpeechSynthesizer never started speaking (e.g. CarPlay / call contention).
        let synthActive = isSynthSpeaking?() ?? synth.isSpeaking
        if speaking, Date().timeIntervalSince(startedAt) > 1.5, !synthActive { speaking = false }
        guard speakingOutLoud else { return false }
        if speaking { return true }
        return moment >= startedAt && moment <= finishedAt.addingTimeInterval(0.3)
    }
}
