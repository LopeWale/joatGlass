import Foundation
import AVFoundation
#if canImport(UIKit)
import UIKit
#endif

/// What keeps JOAT Brain running behind the Even app and with the screen off:
/// the `audio` background mode, held by an active session playing inaudible
/// silence, mixed with other apps' audio.
///
/// Earlier builds held a record session on the phone's own mic. Switching
/// to the Even app or locking the screen changed the audio route, stopping
/// the engine (or restarting it with a tap in the old input format, throwing
/// an exception), which let iOS suspend the app so the glasses could not
/// reconnect. JOAT never used that mic (the glasses' audio arrives over the
/// socket), so the keep-alive no longer touches it: playback only, rebuilt
/// after any interruption, route or configuration change, verified immediately
/// on background entry, retried with sub-second backoff under a transient
/// background task when CallKit/Siri teardown briefly rejects activation, and
/// checked every 15 s on `RunLoop.Mode.common`.
final class KeepAlive: ObservableObject {
    static let fastRetryDelays: [TimeInterval] = [0.35, 1.0, 2.5]
    static let interruptionSelfHealGraceSeconds: TimeInterval = 3.0

    @Published private(set) var active = false
    @Published private(set) var route = "-"
    @Published private(set) var mode = "-"

    /// Test seam allowing deterministic simulation of transient `AVAudioSession.ErrorCode.cannotInterruptOthers`
    /// right after CallKit / Siri interruptions end while the phone screen is locked.
    var silenceStarterOverrideForTesting: (() -> Bool)?

    private var engine: AVAudioEngine?
    private var observers: [NSObjectProtocol] = []
    private var watchdog: Timer?
    /// Runs on the same 15 s timer, in the background too.
    var onWatchdogTick: (() -> Void)?
    private var fastRetryWork: DispatchWorkItem?
    private var fastRetryAttempt = 0
    #if canImport(UIKit)
    private var backgroundRecoveryTask: UIBackgroundTaskIdentifier = .invalid
    #endif
    /// Switched on by the wearer (Start) or at launch; Stop switches it off.
    private var wanted = false
    /// True while another iOS session (Safari Voice Dictation, Siri, CallKit, FaceTime) owns
    /// an active `AVAudioSession` interruption (`.began` until `.ended`). Prevents
    /// `routeChangeNotification` and the 15 s `watchdog` from calling `AVAudioEngine.connect`
    /// mid-interruption while hardware sampleRate/channelCount is transiently 0 or reconfiguring.
    private(set) var isInterrupted = false
    private var interruptionBeganAt: Date?
    private var interruptionProbeWork: DispatchWorkItem?
    /// When the user selects Phone Mic (`AVAudioSession.Category.playAndRecord`),
    /// KeepAlive yields control of `AVAudioSession` instead of overwriting the
    /// category back to `.playback` on route/config changes or the 15 s watchdog.
    private(set) var phoneMicActive = false

    func setPhoneMicActive(_ isPhoneMicActive: Bool) {
        guard phoneMicActive != isPhoneMicActive else { return }
        phoneMicActive = isPhoneMicActive
        cancelFastRetry()
        if isPhoneMicActive {
            engine?.stop()
            engine = nil
            endBackgroundRecoveryTask()
            active = true
            mode = "phone-mic"
            Log.add("keep-alive yielded to phone mic (.playAndRecord)")
        } else if wanted {
            Log.add("keep-alive resuming silence playback after phone mic")
            fastRetryAttempt = 0
            restart()
        }
    }

    func start() {
        wanted = true
        observe()
        if watchdog == nil {
            let timer = Timer(timeInterval: 15, repeats: true) { [weak self] _ in
                self?.check()
                self?.onWatchdogTick?()
            }
            RunLoop.main.add(timer, forMode: .common)
            watchdog = timer
        }
        guard !isSilenceHealthy else { return }
        fastRetryAttempt = 0
        restart()
        if active {
            describeRoute()
            Log.add("keep-alive on (silence)")
        }
    }

    func stop() {
        wanted = false
        isInterrupted = false
        interruptionBeganAt = nil
        cancelInterruptionProbe()
        cancelFastRetry()
        fastRetryAttempt = 0
        endBackgroundRecoveryTask()
        watchdog?.invalidate()
        watchdog = nil
        observers.forEach { NotificationCenter.default.removeObserver($0) }
        observers.removeAll()
        engine?.stop()
        engine = nil
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
        active = false
        mode = "-"
        Log.add("keep-alive off")
    }

    private var isSilenceHealthy: Bool {
        guard active else { return false }
        if silenceStarterOverrideForTesting != nil { return true }
        return engine?.isRunning == true
    }

    /// The engine stopped (an interruption, a route or configuration change,
    /// or entering background after Siri/alarm) while it should run: build it again.
    func check() {
        guard wanted, !phoneMicActive else { return }
        if isInterrupted {
            guard let began = interruptionBeganAt,
                  Date().timeIntervalSince(began) >= Self.interruptionSelfHealGraceSeconds else {
                return
            }
            // Background self-heal when iOS omitted `interruptionNotification (.ended)` while locked:
            // attempt silent `.playback` (`.mixWithOthers`) reactivation; if an exclusive session
            // (CallKit/Siri/Dictation) still holds audio, `startSilence()` fails cleanly inside
            // `do/catch` and keeps `isInterrupted = true` for the next gentle probe.
            cancelInterruptionProbe()
            engine?.stop()
            engine = nil
            if startSilence() {
                isInterrupted = false
                interruptionBeganAt = nil
                active = true
                mode = "silence"
                fastRetryAttempt = 0
                endBackgroundRecoveryTask()
                Log.add("keep-alive self-healed after unclosed background audio interruption")
            } else {
                scheduleInterruptionProbe(after: 5.0)
            }
            return
        }
        if isSilenceHealthy { return }
        Log.add("keep-alive engine not running; restarting")
        fastRetryAttempt = 0
        restart()
    }

    private func cancelInterruptionProbe() {
        interruptionProbeWork?.cancel()
        interruptionProbeWork = nil
    }

    private func scheduleInterruptionProbe(after delay: TimeInterval) {
        guard wanted, !phoneMicActive, isInterrupted else { return }
        cancelInterruptionProbe()
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.interruptionProbeWork = nil
            self.check()
        }
        interruptionProbeWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
    }

    private func cancelFastRetry() {
        fastRetryWork?.cancel()
        fastRetryWork = nil
    }

    private func beginBackgroundRecoveryTaskIfNeeded() {
        #if canImport(UIKit)
        guard Bundle.main.bundleIdentifier != nil, backgroundRecoveryTask == .invalid else { return }
        backgroundRecoveryTask = UIApplication.shared.beginBackgroundTask(withName: "com.joat.brain.keepalive-recover") { [weak self] in
            self?.endBackgroundRecoveryTask()
        }
        #endif
    }

    private func endBackgroundRecoveryTask() {
        #if canImport(UIKit)
        guard backgroundRecoveryTask != .invalid else { return }
        let task = backgroundRecoveryTask
        backgroundRecoveryTask = .invalid
        if Bundle.main.bundleIdentifier != nil {
            UIApplication.shared.endBackgroundTask(task)
        }
        #endif
    }

    private func scheduleFastRetryIfNeeded() {
        guard wanted, !phoneMicActive, !isInterrupted, !active else {
            endBackgroundRecoveryTask()
            return
        }
        guard fastRetryAttempt < Self.fastRetryDelays.count else {
            Log.add("keep-alive fast retries exhausted; next try on 15 s watchdog")
            endBackgroundRecoveryTask()
            return
        }
        beginBackgroundRecoveryTaskIfNeeded()
        let delay = Self.fastRetryDelays[fastRetryAttempt]
        fastRetryAttempt += 1
        cancelFastRetry()
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.fastRetryWork = nil
            guard self.wanted, !self.phoneMicActive, !self.isInterrupted, !self.isSilenceHealthy else {
                self.endBackgroundRecoveryTask()
                return
            }
            self.restart()
        }
        fastRetryWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
    }

    private func restart() {
        guard wanted, !phoneMicActive, !isInterrupted else { return }
        cancelFastRetry()
        engine?.stop()
        engine = nil
        active = startSilence()
        mode = active ? "silence" : "-"
        if active {
            fastRetryAttempt = 0
            endBackgroundRecoveryTask()
        } else {
            Log.add("keep-alive restart failed (attempt \(fastRetryAttempt + 1)); scheduling fast retry")
            scheduleFastRetryIfNeeded()
        }
    }

    private func startSilence() -> Bool {
        if let overrideStarter = silenceStarterOverrideForTesting {
            return overrideStarter()
        }
        let session = AVAudioSession.sharedInstance()
        do {
            try session.setCategory(.playback, mode: .default, options: [.mixWithOthers])
            try session.setActive(true)
            guard session.sampleRate > 0,
                  let silenceFormat = AVAudioFormat(standardFormatWithSampleRate: 44_100, channels: 1) else {
                Log.add("keep-alive deferred: invalid session sampleRate=\(session.sampleRate)")
                return false
            }
            let e = AVAudioEngine()
            let outFormat = e.outputNode.inputFormat(forBus: 0)
            guard outFormat.sampleRate > 0, outFormat.channelCount > 0 else {
                Log.add("keep-alive deferred: outputNode format unavailable (\(outFormat.sampleRate)Hz/\(outFormat.channelCount)ch)")
                return false
            }
            let silence = AVAudioSourceNode(format: silenceFormat) { _, _, _, buffers in
                for b in UnsafeMutableAudioBufferListPointer(buffers) {
                    if let data = b.mData { memset(data, 0, Int(b.mDataByteSize)) }
                }
                return noErr
            }
            e.attach(silence)
            e.connect(silence, to: e.mainMixerNode, format: silenceFormat)
            try e.start()
            engine = e
            return true
        } catch {
            Log.add("keep-alive failed: \(error)")
            return false
        }
    }

    private func observe() {
        guard observers.isEmpty else { return }
        let nc = NotificationCenter.default
        observers.append(nc.addObserver(forName: AVAudioSession.interruptionNotification, object: nil, queue: .main) { [weak self] note in
            guard let raw = note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt,
                  let type = AVAudioSession.InterruptionType(rawValue: raw) else { return }
            switch type {
            case .began:
                Log.recordMetric("g2 audio interruption=began")
                self?.isInterrupted = true
                self?.interruptionBeganAt = Date()
                self?.cancelFastRetry()
                // Hold a transient background task across the interruption rather than releasing it
                // immediately so iOS does not suspend `JOATBrain` and freeze `EvenDevicesG2SDK`'s
                // 5 s EvenHub heartbeat timer before `.ended` or the self-heal probe runs.
                self?.beginBackgroundRecoveryTaskIfNeeded()
                self?.engine?.stop()
                self?.engine = nil
                self?.active = false
                self?.mode = "interrupted"
                self?.scheduleInterruptionProbe(after: Self.interruptionSelfHealGraceSeconds + 0.25)
            case .ended:
                Log.recordMetric("g2 audio interruption=ended")
                self?.isInterrupted = false
                self?.interruptionBeganAt = nil
                self?.cancelInterruptionProbe()
                if self?.phoneMicActive == true {
                    Log.add("audio interruption ended while phone mic active; deferring silence rebuild")
                } else {
                    Log.add("audio interruption ended; rebuilding keep-alive")
                    self?.fastRetryAttempt = 0
                    self?.restart()
                }
            @unknown default:
                break
            }
        })
        observers.append(nc.addObserver(forName: AVAudioSession.routeChangeNotification, object: nil, queue: .main) { [weak self] note in
            let reasonCode = (note.userInfo?[AVAudioSessionRouteChangeReasonKey] as? UInt)
                .flatMap(AVAudioSession.RouteChangeReason.init(rawValue:))
            self?.describeRoute(reason: reasonCode)
            self?.check()
        })
        observers.append(nc.addObserver(forName: .AVAudioEngineConfigurationChange, object: nil, queue: .main) { [weak self] note in
            guard let self, let changed = note.object as? AVAudioEngine, changed === self.engine else { return }
            Log.add("audio configuration changed; rebuilding keep-alive")
            self.fastRetryAttempt = 0
            self.restart()
        })
        observers.append(nc.addObserver(forName: AVAudioSession.mediaServicesWereResetNotification, object: nil, queue: .main) { [weak self] _ in
            Log.add("media services reset; rebuilding keep-alive")
            self?.isInterrupted = false
            self?.interruptionBeganAt = nil
            self?.cancelInterruptionProbe()
            self?.fastRetryAttempt = 0
            self?.restart()
        })
        #if canImport(UIKit)
        // A scene transition cannot tell us who owns the audio session.
        // Let check() enforce the interruption grace period and retry if .ended is lost.
        for name in [UIApplication.didEnterBackgroundNotification, UIApplication.willEnterForegroundNotification] {
            observers.append(nc.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                self?.check()
            })
        }
        #endif
    }

    // Only these fixed categories may enter the shareable G2 export.
    static func audioProfile(inputs: [AVAudioSession.Port], outputs: [AVAudioSession.Port]) -> String {
        func label(_ port: AVAudioSession.Port) -> String {
            switch port {
            case .bluetoothHFP: return "hfp"
            case .bluetoothA2DP: return "a2dp"
            case .bluetoothLE: return "le"
            case .carAudio: return "car"
            case .builtInMic, .builtInReceiver, .builtInSpeaker: return "builtIn"
            case .headphones, .headsetMic, .usbAudio: return "wired"
            default: return "other"
            }
        }
        func list(_ ports: [AVAudioSession.Port]) -> String {
            ports.isEmpty ? "none" : ports.map(label).joined(separator: ",")
        }
        return "audioIn=\(list(inputs)) audioOut=\(list(outputs))"
    }

    static var currentAudioProfile: String {
        let r = AVAudioSession.sharedInstance().currentRoute
        return audioProfile(inputs: r.inputs.map(\.portType), outputs: r.outputs.map(\.portType))
    }

    private func describeRoute(reason: AVAudioSession.RouteChangeReason? = nil) {
        let r = AVAudioSession.sharedInstance().currentRoute
        let ins = r.inputs.map { "\($0.portType.rawValue)" }.joined(separator: ",")
        let outs = r.outputs.map { "\($0.portType.rawValue)" }.joined(separator: ",")
        let btPorts: Set<AVAudioSession.Port> = [.bluetoothA2DP, .bluetoothHFP, .bluetoothLE, .carAudio]
        let hasBT = r.outputs.contains { btPorts.contains($0.portType) }
        let reasonLabel: String? = reason.map {
            switch $0 {
            case .newDeviceAvailable: return "newDevice"
            case .oldDeviceUnavailable: return "deviceLeft"
            case .categoryChange: return "category"
            case .override: return "override"
            case .wakeFromSleep: return "wake"
            case .noSuitableRouteForCategory: return "noRoute"
            case .routeConfigurationChange: return "config"
            case .unknown: return "unknown"
            @unknown default: return "other"
            }
        }
        route = "in[\(ins)] out[\(outs)]"
        let profile = Self.audioProfile(inputs: r.inputs.map(\.portType), outputs: r.outputs.map(\.portType))
        Log.recordMetric("g2 audio reason=\(reasonLabel ?? "snapshot") \(profile)")
        Task { @MainActor in
            BleDiagnostics.shared.recordAudioRoute(route: self.route, reason: reasonLabel, bluetoothActive: hasBT)
        }
    }
}
