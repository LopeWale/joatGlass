import Foundation
import Combine

/// Three independent timekeeping clocks on one unified G2 & phone engine:
/// 1. **Pomodoro** (`focus` / `break` / `long_break`, configurable block lengths & sessions per set)
/// 2. **Countdown Timer** (5 seconds to 24 hours, quick presets, `+1 min` / `+5 min` extensions)
/// 3. **Stopwatch** (count-up from `startedAtUnixMs` + split `Lap` history)
///
/// All three clocks can run simultaneously without resetting one to start another.
/// The Hub plugin counts down/up locally from `endsAtUnixMs` / `startedAtUnixMs`;
/// this side schedules phase-end notifications and publishes state transitions.
final class Pomodoro: PanelProvider {
    let tab = "pomodoro"
    let statusRows = 0

    static let defaultFocusMs = 25 * 60_000
    static let defaultShortBreakMs = 5 * 60_000
    static let defaultLongBreakMs = 15 * 60_000
    static let defaultBlocksPerSet = 4
    static let maxBlocksPerSet = 12
    static let maxLengthMin = 24 * 60
    static let minTimerSec = 5
    static let maxTimerSec = 24 * 3600

    static let lengthPresets: [String: [Int]] = [
        "focus": [15, 20, 25, 30, 45, 50, 60],
        "short_break": [3, 5, 10, 15],
        "long_break": [10, 15, 20, 30],
    ]
    static let sessionPresets = [2, 3, 4, 5, 6, 8]
    static let timerPresetsSec = [30, 60, 180, 300, 600, 900, 1800] // 30s, 1m, 3m, 5m, 10m, 15m, 30m
    static let quickTimerMin = 10
    static let maxStopwatchLaps = 10

    static let rowLabels = ["focus": "Focus", "short_break": "Short break", "long_break": "Long break"]
    static let receiptNouns = ["focus": "Focus blocks", "short_break": "Short breaks", "long_break": "Long breaks"]

    struct CountdownTimerState: Codable, Equatable {
        var active = false
        var running = false
        var remainingMs = 5 * 60_000
        var lengthMs = 5 * 60_000
        var presetSeconds = 5 * 60
        var endsAtUnixMs: Int? = nil
    }

    struct StopwatchState: Codable, Equatable {
        var active = false
        var running = false
        var elapsedMs = 0
        var startedAtUnixMs: Int? = nil
        var lastLapCumulativeMs = 0
        /// Split durations in ms, newest first (capped at `maxStopwatchLaps`).
        var lapsMs: [Int] = []
        var lapCount = 0
    }

    struct Checkpoint: Codable {
        var phase = "idle"          // idle | focus | break | long_break (legacy: timer)
        var running = false
        var remainingMs = Pomodoro.defaultFocusMs
        var lengthMs = Pomodoro.defaultFocusMs
        var completed = 0
        var endsAtUnixMs: Int? = nil
        var savedAtMs = 0
        var focusMs = Pomodoro.defaultFocusMs
        var shortBreakMs = Pomodoro.defaultShortBreakMs
        var longBreakMs = Pomodoro.defaultLongBreakMs
        var blocksPerSet = Pomodoro.defaultBlocksPerSet
        var mode: String? = "pomodoro" // pomodoro | timer | stopwatch
        var countdown: CountdownTimerState? = nil
        var stopwatch: StopwatchState? = nil

        func length(of kind: String) -> Int {
            switch kind {
            case "focus": return focusMs
            case "short_break": return shortBreakMs
            default: return longBreakMs
            }
        }
        func length(forPhase phase: String) -> Int {
            switch phase {
            case "long_break": return longBreakMs
            case "break": return shortBreakMs
            default: return focusMs
            }
        }
    }

    private static let storeKey = "joat.pomodoro.checkpoint.v1"
    private var c: Checkpoint
    private var timer: DispatchSourceTimer?
    private var recoveryNotice: String?
    private var recoveryCardPending = false
    private var settingsCancellable: AnyCancellable?
    private var isApplyingSettingsEdit = false

    /// Push the tab (`PanelPublisher.publish("pomodoro")`) after every change.
    var onChange: (() -> Void)?
    /// A phase-end card on the lens (`Cards.post`).
    var onCard: ((_ source: String, _ summary: String) -> Void)?

    init() {
        let store = JOATSettings.resolveDefaultStore()
        if let data = store.data(forKey: Self.storeKey),
           let saved = try? JSONDecoder().decode(Checkpoint.self, from: data) {
            c = saved
        } else {
            c = Checkpoint()
        }
        migrateLegacyTimerIfNeeded()
        restoreAfterAbsence()
        arm()
        let bindPomodoroSettings = { [weak self] in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.settingsCancellable = JOATSettings.shared.pomodoro.didEditDurationsFromSettings
                    .sink { [weak self] next in
                        guard let self else { return }
                        guard self.c.focusMs != next.focusMs
                            || self.c.shortBreakMs != next.shortBreakMs
                            || self.c.longBreakMs != next.longBreakMs
                            || self.c.blocksPerSet != next.blocksPerSet else { return }
                        var lengths = self.c
                        lengths.focusMs = next.focusMs
                        lengths.shortBreakMs = next.shortBreakMs
                        lengths.longBreakMs = next.longBreakMs
                        lengths.blocksPerSet = next.blocksPerSet
                        self.isApplyingSettingsEdit = true
                        self.applyLengths(lengths)
                        self.isApplyingSettingsEdit = false
                    }
            }
        }
        if Thread.isMainThread {
            bindPomodoroSettings()
        } else {
            DispatchQueue.main.async(execute: bindPomodoroSettings)
        }
    }

    private func migrateLegacyTimerIfNeeded() {
        guard c.phase == "timer" else { return }
        c.countdown = CountdownTimerState(
            active: true,
            running: c.running,
            remainingMs: c.remainingMs,
            lengthMs: c.lengthMs,
            presetSeconds: max(5, c.lengthMs / 1000),
            endsAtUnixMs: c.endsAtUnixMs
        )
        c.mode = "timer"
        c.phase = "idle"
        c.running = false
        c.remainingMs = c.focusMs
        c.lengthMs = c.focusMs
        c.endsAtUnixMs = nil
    }

    private static func nowMs() -> Int { Int((Date().timeIntervalSince1970 * 1000).rounded()) }
    private static func minutes(_ ms: Int) -> Int { ms / 60_000 }

    static func durationPhrase(ms: Int) -> String {
        let totalSec = max(0, (ms + 500) / 1000)
        if totalSec < 60 {
            return "\(totalSec) second\(totalSec == 1 ? "" : "s")"
        }
        let mins = totalSec / 60
        let secs = totalSec % 60
        if secs == 0 {
            return "\(mins) minute\(mins == 1 ? "" : "s")"
        }
        return "\(mins) minute\(mins == 1 ? "" : "s") \(secs) second\(secs == 1 ? "" : "s")"
    }

    static func shortPresetLabel(seconds: Int) -> String {
        if seconds < 60 { return "\(seconds) sec" }
        if seconds % 60 == 0 { return "\(seconds / 60) min" }
        return "\(seconds / 60)m \(seconds % 60)s"
    }

    static func clockString(ms: Int) -> String {
        let totalSec = max(0, (ms + 500) / 1000)
        let h = totalSec / 3600
        let m = (totalSec % 3600) / 60
        let s = totalSec % 60
        if h > 0 { return String(format: "%d:%02d:%02d", h, m, s) }
        return String(format: "%d:%02d", m, s)
    }

    // MARK: - Observation

    var activeMode: String {
        let m = c.mode ?? "pomodoro"
        return ["pomodoro", "timer", "stopwatch"].contains(m) ? m : "pomodoro"
    }

    private var timerState: CountdownTimerState { c.countdown ?? CountdownTimerState() }
    private var stopwatchState: StopwatchState { c.stopwatch ?? StopwatchState() }

    func remainingMs() -> Int {
        if c.running, let end = c.endsAtUnixMs {
            return min(c.lengthMs, max(0, end - Self.nowMs()))
        }
        return c.remainingMs
    }

    func timerRemainingMs(now: Int = Pomodoro.nowMs()) -> Int {
        let t = timerState
        if t.running, let end = t.endsAtUnixMs {
            return min(t.lengthMs, max(0, end - now))
        }
        return max(0, t.remainingMs)
    }

    func stopwatchElapsedMs(now: Int = Pomodoro.nowMs()) -> Int {
        let sw = stopwatchState
        if sw.running, let started = sw.startedAtUnixMs {
            return max(0, sw.elapsedMs + max(0, now - started))
        }
        return max(0, sw.elapsedMs)
    }

    var phase: String { c.phase }

    var hasAnyActiveClock: Bool {
        c.phase != "idle" || timerState.active || stopwatchState.active
    }

    func activitySummaryRow() -> String {
        let t = timerState
        if t.active {
            let rem = timerRemainingMs()
            let label = rem < 60_000
                ? "\(max(1, (rem + 999) / 1000))s left"
                : "\(max(1, (rem + 59_999) / 60_000))m left"
            return "Pomodoro · Timer \(t.running ? "running" : "paused") (\(label))"
        }
        if c.phase != "idle" {
            let mins = max(1, (remainingMs() + 59_999) / 60_000)
            let phaseLabel: String
            switch c.phase {
            case "focus": phaseLabel = "Focus"
            case "break": phaseLabel = "Break"
            case "long_break": phaseLabel = "Long break"
            default: phaseLabel = c.phase.capitalized
            }
            return "Pomodoro · \(phaseLabel) \(c.running ? "running" : "paused") (\(mins)m left)"
        }
        let sw = stopwatchState
        if sw.active {
            let elapsed = Self.clockString(ms: stopwatchElapsedMs())
            return "Pomodoro · Stopwatch \(sw.running ? "running" : "paused") (\(elapsed))"
        }
        return "Pomodoro · idle"
    }

    func wireState() -> [String: Any] {
        let now = Self.nowMs()
        let t = timerState
        var timerWire: [String: Any] = [
            "active": t.active,
            "running": t.running,
            "remainingMs": t.active ? min(timerRemainingMs(now: now), t.lengthMs) : t.presetSeconds * 1000,
            "lengthMs": t.active ? t.lengthMs : t.presetSeconds * 1000,
            "presetSeconds": t.presetSeconds,
        ]
        if t.running, let end = t.endsAtUnixMs { timerWire["endsAtUnixMs"] = end }

        let sw = stopwatchState
        var swWire: [String: Any] = [
            "active": sw.active,
            "running": sw.running,
            "elapsedMs": sw.elapsedMs,
            "lapsMs": sw.lapsMs,
            "lapCount": sw.lapCount,
        ]
        if sw.running, let started = sw.startedAtUnixMs { swWire["startedAtUnixMs"] = started }

        var w: [String: Any] = [
            "phase": c.phase,
            "running": c.running,
            "remainingMs": min(remainingMs(), c.lengthMs),
            "lengthMs": c.lengthMs,
            "completed": c.completed,
            "blocksPerSet": c.blocksPerSet,
            "mode": activeMode,
            "timer": timerWire,
            "stopwatch": swWire,
        ]
        if c.running, let end = c.endsAtUnixMs { w["endsAtUnixMs"] = end }
        return w
    }

    private func controls() -> [(String, () -> String)] {
        switch activeMode {
        case "timer":
            let t = timerState
            if t.active {
                if t.running {
                    return [
                        ("Pause", { self.pauseTimer() }),
                        ("+1 min", { self.addTimer(seconds: 60) }),
                        ("+5 min", { self.addTimer(seconds: 300) }),
                        ("Cancel timer", { self.resetTimer() }),
                        ("Mode: Stopwatch ▸", { self.setMode("stopwatch") }),
                    ]
                }
                return [
                    ("▶ Resume", { self.resumeTimer() }),
                    ("+1 min", { self.addTimer(seconds: 60) }),
                    ("Reset", { self.resetTimer() }),
                    ("Mode: Stopwatch ▸", { self.setMode("stopwatch") }),
                ]
            }
            let presetLabel = Self.shortPresetLabel(seconds: t.presetSeconds)
            return [
                ("▶ Start \(presetLabel)", { self.startTimer(seconds: t.presetSeconds) }),
                ("Preset: \(presetLabel)", { self.cycleTimerPreset() }),
                ("▶ 30 sec timer", { self.startTimer(seconds: 30) }),
                ("▶ 1 min timer", { self.startTimer(seconds: 60) }),
                ("▶ 10 min timer", { self.startTimer(seconds: 600) }),
                ("Mode: Stopwatch ▸", { self.setMode("stopwatch") }),
            ]

        case "stopwatch":
            let sw = stopwatchState
            if sw.running {
                return [
                    ("Lap", { self.lapStopwatch() }),
                    ("Pause", { self.pauseStopwatch() }),
                    ("Reset", { self.resetStopwatch() }),
                    ("Mode: Pomodoro ▸", { self.setMode("pomodoro") }),
                ]
            }
            if sw.active && sw.elapsedMs > 0 {
                return [
                    ("▶ Resume", { self.resumeStopwatch() }),
                    ("Reset", { self.resetStopwatch() }),
                    ("Mode: Pomodoro ▸", { self.setMode("pomodoro") }),
                ]
            }
            return [
                ("▶ Start stopwatch", { self.startStopwatch() }),
                ("Mode: Pomodoro ▸", { self.setMode("pomodoro") }),
            ]

        default:
            if c.phase == "idle" {
                var rows: [(String, () -> String)] = [
                    ("▶ Start focus (\(Self.minutes(c.focusMs))m)", { self.start() }),
                ]
                for kind in ["focus", "short_break", "long_break"] {
                    rows.append(("\(Self.rowLabels[kind]!): \(Self.minutes(c.length(of: kind))) min", { self.cycleLength(kind) }))
                }
                rows.append(("Sessions: \(c.blocksPerSet)", { self.cycleSessions() }))
                rows.append(("Mode: Timer ▸", { self.setMode("timer") }))
                return rows
            }
            if !c.running {
                return [
                    ("▶ Resume", { self.resumePomodoro() }),
                    ("Reset", { self.resetPomodoro() }),
                    ("Mode: Timer ▸", { self.setMode("timer") }),
                ]
            }
            let skip = c.phase == "focus" ? "Skip to break" : "Skip break"
            return [
                ("Pause", { self.pausePomodoro() }),
                (skip, { self.skip() }),
                ("Reset", { self.resetPomodoro() }),
                ("Mode: Timer ▸", { self.setMode("timer") }),
            ]
        }
    }

    func statusText() -> String {
        let prefix = recoveryNotice.map { "\($0) " } ?? ""
        var parts: [String] = []
        let blocks = c.blocksPerSet

        if c.phase != "idle" {
            let rem = remainingMs()
            let leftPhrase = rem < 60_000 && rem > 0
                ? "\(max(1, (rem + 999) / 1000)) seconds"
                : Self.durationPhrase(ms: max(60_000, Int((Double(rem) / 60_000).rounded(.up)) * 60_000))
            let what: String
            switch c.phase {
            case "focus": what = "focus block \(min(blocks, c.completed + 1)) of \(blocks)"
            case "break": what = "short break"
            case "long_break": what = "long break"
            default: what = c.phase
            }
            let state = c.running ? "" : "Paused. "
            parts.append("\(state)\(leftPhrase) left in your \(what).")
        }

        let t = timerState
        if t.active {
            let rem = timerRemainingMs()
            let leftPhrase = rem < 60_000
                ? "\(max(0, (rem + 999) / 1000)) second\(max(0, (rem + 999) / 1000) == 1 ? "" : "s")"
                : "\(max(1, Int((Double(rem) / 60_000).rounded(.up)))) minutes"
            let state = t.running ? "" : "Timer paused. "
            parts.append("\(state)\(leftPhrase) left in your timer.")
        }

        let sw = stopwatchState
        if sw.active {
            let elapsed = Self.clockString(ms: stopwatchElapsedMs())
            let lapsNote = sw.lapCount > 0 ? " (\(sw.lapCount) lap\(sw.lapCount == 1 ? "" : "s"))" : ""
            parts.append("Stopwatch \(sw.running ? "running" : "paused") at \(elapsed)\(lapsNote).")
        }

        if parts.isEmpty {
            return "\(prefix)No pomodoro running. A focus block is \(Self.durationPhrase(ms: c.focusMs)), \(blocks) to a set."
        }
        return prefix + parts.joined(separator: " ")
    }

    // MARK: - Mode Switching

    @discardableResult func setMode(_ mode: String) -> String {
        let target = ["pomodoro", "timer", "stopwatch"].contains(mode) ? mode : "pomodoro"
        var n = c
        n.mode = target
        commit(n)
        return "Switched to \(target.capitalized)."
    }

    // MARK: - Pomodoro Mutations

    @discardableResult func start() -> String {
        if c.phase == "idle" {
            var next = phaseCheckpoint("focus", completed: c.completed, running: true)
            next.mode = "pomodoro"
            commit(next)
            return "Focus block \(c.completed + 1) of \(c.blocksPerSet). \(Self.durationPhrase(ms: c.focusMs))."
        }
        if !c.running { return resumePomodoro() }
        var n = c
        n.mode = "pomodoro"
        commit(n)
        return "The timer is already running. " + statusText()
    }

    @discardableResult func pausePomodoro() -> String {
        guard c.phase != "idle", c.running else { return "No pomodoro is running." }
        var n = c
        n.running = false
        n.remainingMs = remainingMs()
        n.endsAtUnixMs = nil
        commit(n)
        return statusText()
    }

    @discardableResult func resumePomodoro() -> String {
        if c.phase == "idle" { return start() }
        if c.running { return "Pomodoro is already running." }
        var n = c
        n.running = true
        n.endsAtUnixMs = Self.nowMs() + c.remainingMs
        n.mode = "pomodoro"
        commit(n)
        return "Resumed. " + statusText()
    }

    @discardableResult func resetPomodoro() -> String {
        var next = phaseCheckpoint("idle", completed: 0, running: false)
        next.mode = "pomodoro"
        commit(next)
        return "Pomodoro reset."
    }

    // MARK: - Countdown Timer Mutations (Simultaneous & Sub-Minute Capable)

    @discardableResult func startTimer(minutes: Int) -> String {
        guard (1...Self.maxLengthMin).contains(minutes) else {
            return "A timer is 1 to \(Self.maxLengthMin) minutes."
        }
        return startTimer(seconds: minutes * 60)
    }

    @discardableResult func startTimer(seconds: Int) -> String {
        guard (Self.minTimerSec...Self.maxTimerSec).contains(seconds) else {
            return "A timer is \(Self.minTimerSec) seconds to 24 hours."
        }
        let now = Self.nowMs()
        let lengthMs = seconds * 1000
        var n = c
        n.mode = "timer"
        n.countdown = CountdownTimerState(
            active: true,
            running: true,
            remainingMs: lengthMs,
            lengthMs: lengthMs,
            presetSeconds: seconds,
            endsAtUnixMs: now + lengthMs
        )
        commit(n)
        return "Timer set for \(Self.durationPhrase(ms: lengthMs))."
    }

    @discardableResult func addTimer(seconds: Int) -> String {
        guard seconds > 0, seconds <= Self.maxTimerSec else {
            return "Add between 1 second and 24 hours."
        }
        let addMs = seconds * 1000
        let now = Self.nowMs()
        var t = timerState
        if !t.active {
            return startTimer(seconds: seconds)
        }
        let currentRem = timerRemainingMs(now: now)
        let nextRem = min(Self.maxTimerSec * 1000, currentRem + addMs)
        t.remainingMs = nextRem
        t.lengthMs = max(t.lengthMs + addMs, nextRem)
        if t.running {
            t.endsAtUnixMs = now + nextRem
        }
        var n = c
        n.mode = "timer"
        n.countdown = t
        commit(n)
        return "Added \(Self.durationPhrase(ms: addMs)). \(Self.durationPhrase(ms: nextRem)) left on your timer."
    }

    @discardableResult func cycleTimerPreset() -> String {
        var t = timerState
        let nextSec = Self.timerPresetsSec.first { $0 > t.presetSeconds } ?? Self.timerPresetsSec[0]
        t.presetSeconds = nextSec
        if !t.active {
            t.remainingMs = nextSec * 1000
            t.lengthMs = nextSec * 1000
        }
        var n = c
        n.mode = "timer"
        n.countdown = t
        commit(n)
        return "Timer preset: \(Self.durationPhrase(ms: nextSec * 1000))."
    }

    @discardableResult func pauseTimer() -> String {
        var t = timerState
        guard t.active, t.running else { return "No countdown timer is running." }
        t.running = false
        t.remainingMs = timerRemainingMs()
        t.endsAtUnixMs = nil
        var n = c
        n.countdown = t
        commit(n)
        return "Timer paused with \(Self.durationPhrase(ms: t.remainingMs)) left."
    }

    @discardableResult func resumeTimer() -> String {
        var t = timerState
        guard t.active else { return startTimer(seconds: t.presetSeconds) }
        guard !t.running else { return "Your timer is already running." }
        let now = Self.nowMs()
        t.running = true
        t.endsAtUnixMs = now + t.remainingMs
        var n = c
        n.mode = "timer"
        n.countdown = t
        commit(n)
        return "Timer resumed. \(Self.durationPhrase(ms: t.remainingMs)) left."
    }

    @discardableResult func resetTimer() -> String {
        var t = timerState
        let presetMs = t.presetSeconds * 1000
        t.active = false
        t.running = false
        t.remainingMs = presetMs
        t.lengthMs = presetMs
        t.endsAtUnixMs = nil
        var n = c
        n.countdown = t
        commit(n)
        return "Timer reset."
    }

    // MARK: - Stopwatch Mutations

    @discardableResult func startStopwatch() -> String {
        let sw = stopwatchState
        if sw.running {
            var n = c
            n.mode = "stopwatch"
            commit(n)
            return "Stopwatch is already running at \(Self.clockString(ms: stopwatchElapsedMs()))."
        }
        var nextSw = sw
        nextSw.active = true
        nextSw.running = true
        nextSw.startedAtUnixMs = Self.nowMs()
        var n = c
        n.mode = "stopwatch"
        n.stopwatch = nextSw
        commit(n)
        return nextSw.elapsedMs > 0
            ? "Stopwatch resumed at \(Self.clockString(ms: nextSw.elapsedMs))."
            : "Stopwatch started."
    }

    @discardableResult func pauseStopwatch() -> String {
        var sw = stopwatchState
        guard sw.active, sw.running else { return "Stopwatch is not running." }
        let now = Self.nowMs()
        sw.elapsedMs = stopwatchElapsedMs(now: now)
        sw.running = false
        sw.startedAtUnixMs = nil
        var n = c
        n.stopwatch = sw
        commit(n)
        return "Stopwatch paused at \(Self.clockString(ms: sw.elapsedMs))."
    }

    @discardableResult func resumeStopwatch() -> String {
        startStopwatch()
    }

    @discardableResult func lapStopwatch() -> String {
        var sw = stopwatchState
        guard sw.active else {
            _ = startStopwatch()
            return "Stopwatch started."
        }
        let total = stopwatchElapsedMs()
        let split = max(0, total - sw.lastLapCumulativeMs)
        sw.lastLapCumulativeMs = total
        sw.lapCount += 1
        sw.lapsMs.insert(split, at: 0)
        if sw.lapsMs.count > Self.maxStopwatchLaps {
            sw.lapsMs = Array(sw.lapsMs.prefix(Self.maxStopwatchLaps))
        }
        var n = c
        n.mode = "stopwatch"
        n.stopwatch = sw
        commit(n)
        return "Lap \(sw.lapCount): \(Self.clockString(ms: split)) (total \(Self.clockString(ms: total)))."
    }

    @discardableResult func resetStopwatch() -> String {
        var n = c
        n.stopwatch = StopwatchState()
        commit(n)
        return "Stopwatch reset."
    }

    // MARK: - Context-Aware Generic Controls (Voice / Tool Compatibility)

    @discardableResult func pause() -> String {
        switch activeMode {
        case "timer" where timerState.running: return pauseTimer()
        case "stopwatch" where stopwatchState.running: return pauseStopwatch()
        case "pomodoro" where c.phase != "idle" && c.running: return pausePomodoro()
        default:
            if timerState.running { return pauseTimer() }
            if c.phase != "idle" && c.running { return pausePomodoro() }
            if stopwatchState.running { return pauseStopwatch() }
            return "Nothing is running."
        }
    }

    @discardableResult func resume() -> String {
        switch activeMode {
        case "timer" where timerState.active && !timerState.running: return resumeTimer()
        case "stopwatch" where stopwatchState.active && !stopwatchState.running: return resumeStopwatch()
        case "pomodoro" where c.phase != "idle" && !c.running: return resumePomodoro()
        default:
            if timerState.active && !timerState.running { return resumeTimer() }
            if c.phase != "idle" && !c.running { return resumePomodoro() }
            if stopwatchState.active && !stopwatchState.running { return resumeStopwatch() }
            if timerState.running || (c.phase != "idle" && c.running) || stopwatchState.running {
                return "It is already running."
            }
            return start()
        }
    }

    @discardableResult func skip() -> String {
        if c.phase == "idle" { return start() }
        advancePomodoro(skipped: true)
        return statusText()
    }

    @discardableResult func reset() -> String {
        switch activeMode {
        case "timer" where timerState.active: return resetTimer()
        case "stopwatch" where stopwatchState.active: return resetStopwatch()
        case "pomodoro" where c.phase != "idle": return resetPomodoro()
        default:
            if timerState.active { return resetTimer() }
            if c.phase != "idle" { return resetPomodoro() }
            if stopwatchState.active { return resetStopwatch() }
            return "Pomodoro reset."
        }
    }

    @discardableResult func resetAll() -> String {
        var next = phaseCheckpoint("idle", completed: 0, running: false)
        let preset = timerState.presetSeconds
        next.countdown = CountdownTimerState(
            active: false,
            running: false,
            remainingMs: preset * 1000,
            lengthMs: preset * 1000,
            presetSeconds: preset,
            endsAtUnixMs: nil
        )
        next.stopwatch = StopwatchState()
        next.mode = "pomodoro"
        commit(next)
        return "All timers reset."
    }

    @discardableResult func cycleLength(_ kind: String) -> String {
        let presets = Self.lengthPresets[kind] ?? []
        let current = c.length(of: kind)
        let minutes = presets.first { $0 * 60_000 > current } ?? presets.first ?? 25
        return applyLength(kind, minutes: minutes)
    }

    @discardableResult func setLength(_ kind: String, minutes: Int) -> String {
        guard (1...Self.maxLengthMin).contains(minutes) else { return "A length is 1 to \(Self.maxLengthMin) minutes." }
        return applyLength(kind, minutes: minutes)
    }

    private func applyLength(_ kind: String, minutes: Int) -> String {
        var n = c
        switch kind {
        case "focus": n.focusMs = minutes * 60_000
        case "short_break": n.shortBreakMs = minutes * 60_000
        default: n.longBreakMs = minutes * 60_000
        }
        applyLengths(n)
        return "\(Self.receiptNouns[kind]!): \(Self.durationPhrase(ms: n.length(of: kind)))."
    }

    @discardableResult func setSessions(_ count: Int) -> String {
        guard (1...Self.maxBlocksPerSet).contains(count) else { return "A set is 1 to \(Self.maxBlocksPerSet) sessions." }
        guard sessionsFit(count) else {
            return "You are \(c.completed) blocks into this set. Say reset, then set \(count) sessions."
        }
        var n = c
        n.blocksPerSet = count
        applyLengths(n)
        return "\(count) session\(count != 1 ? "s" : "") to a set."
    }

    @discardableResult func cycleSessions() -> String {
        setSessions(Self.sessionPresets.first { $0 > c.blocksPerSet } ?? Self.sessionPresets[0])
    }

    private func applyLengths(_ lengths: Checkpoint) {
        if c.phase == "idle" {
            var n = phaseCheckpoint("idle", completed: 0, running: false, lengths: lengths)
            n.blocksPerSet = lengths.blocksPerSet
            commit(n)
        } else {
            var n = c
            n.focusMs = lengths.focusMs
            n.shortBreakMs = lengths.shortBreakMs
            n.longBreakMs = lengths.longBreakMs
            n.blocksPerSet = lengths.blocksPerSet
            n.remainingMs = remainingMs()
            commit(n)
        }
    }

    private func sessionsFit(_ count: Int) -> Bool {
        switch c.phase {
        case "idle": return true
        case "focus": return c.completed < count
        case "break": return 1 <= c.completed && c.completed < count
        default: return c.completed == count
        }
    }

    // MARK: - PanelProvider

    func snapshot() -> PanelSnapshot {
        PanelSnapshot(rows: controls().map { $0.0 }, pomodoro: wireState())
    }
    func refresh(completion: @escaping () -> Void) { completion() }
    func open(index: Int, completion: @escaping (Bool) -> Void) {
        let rows = controls()
        if rows.indices.contains(index) { _ = rows[index].1() }
        completion(false)
    }
    func handleLifecycle(_ action: String) {
        if action.hasPrefix("timekeeping-mode-") {
            let mode = String(action.dropFirst("timekeeping-mode-".count))
            _ = setMode(mode)
        }
    }

    // MARK: - Internals & Multi-Clock Deadlines

    private func phaseCheckpoint(_ phase: String, completed: Int, running: Bool,
                                 lengths: Checkpoint? = nil, lengthMs: Int? = nil) -> Checkpoint {
        var n = lengths ?? c
        let length = lengthMs ?? n.length(forPhase: phase)
        let now = Self.nowMs()
        n.phase = phase
        n.running = running
        n.remainingMs = length
        n.lengthMs = length
        n.completed = completed
        n.endsAtUnixMs = running ? now + length : nil
        n.savedAtMs = now
        return n
    }

    private func commit(_ n: Checkpoint) {
        c = n
        c.savedAtMs = Self.nowMs()
        recoveryNotice = nil
        if let data = try? JSONEncoder().encode(c) {
            JOATSettings.resolveDefaultStore().set(data, forKey: Self.storeKey)
        }
        if !isApplyingSettingsEdit {
            let f = c.focusMs, s = c.shortBreakMs, l = c.longBreakMs, b = c.blocksPerSet
            if Thread.isMainThread {
                MainActor.assumeIsolated {
                    JOATSettings.shared.pomodoro.syncFromDurations(
                        focusMs: f, shortBreakMs: s, longBreakMs: l, blocksPerSet: b
                    )
                }
            } else {
                Task { @MainActor in
                    JOATSettings.shared.pomodoro.syncFromDurations(
                        focusMs: f, shortBreakMs: s, longBreakMs: l, blocksPerSet: b
                    )
                }
            }
        }
        arm()
        onChange?()
    }

    private func nextPhase() -> (String, Int) {
        if c.phase == "focus" {
            let done = c.completed + 1
            return (done >= c.blocksPerSet ? "long_break" : "break", done)
        }
        return ("focus", c.phase == "long_break" ? 0 : c.completed)
    }

    private func advancePomodoro(skipped: Bool = false) {
        let (next, completed) = nextPhase()
        commit(phaseCheckpoint(next, completed: completed, running: next != "idle"))
        announce(next: next, skipped: skipped)
    }

    private func finishCountdownTimer() {
        let finishedMs = timerState.lengthMs
        var t = timerState
        let presetMs = t.presetSeconds * 1000
        t.active = false
        t.running = false
        t.remainingMs = presetMs
        t.lengthMs = presetMs
        t.endsAtUnixMs = nil
        var n = c
        n.countdown = t
        commit(n)
        onCard?("Timer done", "\(Self.durationPhrase(ms: finishedMs)) timer finished")
    }

    private func announce(next: String, skipped: Bool) {
        let minutes = c.lengthMs / 60_000
        let headline: String
        let summary: String
        if next == "focus" {
            summary = "Focus block \(c.completed + 1) of \(c.blocksPerSet) — \(minutes) min"
            headline = skipped ? "Break skipped" : "Break over"
        } else if next == "long_break" {
            let b = c.blocksPerSet
            summary = "\(b) block\(b != 1 ? "s" : "") done — long break, \(minutes) min"
            headline = "Focus done"
        } else {
            summary = "Break for \(minutes) min"
            headline = skipped ? "Focus skipped" : "Focus done"
        }
        onCard?(headline, summary)
    }

    private func arm() {
        timer?.cancel()
        timer = nil
        var deadlines: [Int] = []
        if c.running, let pEnd = c.endsAtUnixMs { deadlines.append(pEnd) }
        if let t = c.countdown, t.active, t.running, let tEnd = t.endsAtUnixMs { deadlines.append(tEnd) }
        guard let earliest = deadlines.min() else { return }
        let delay = max(0, Double(earliest - Self.nowMs()) / 1000)
        let source = DispatchSource.makeTimerSource(queue: .main)
        source.schedule(deadline: .now() + delay)
        source.setEventHandler { [weak self] in
            self?.handleDeadlineTick()
        }
        source.resume()
        timer = source
    }

    private func handleDeadlineTick() {
        let now = Self.nowMs()
        if let t = c.countdown, t.active, t.running, let tEnd = t.endsAtUnixMs, now >= tEnd {
            finishCountdownTimer()
        }
        if c.running, let pEnd = c.endsAtUnixMs, Self.nowMs() >= pEnd {
            advancePomodoro()
        }
        arm()
    }

    private func restoreAfterAbsence() {
        let now = Self.nowMs()
        var notices: [String] = []
        var mutated = false

        if var t = c.countdown, t.active, t.running, let tEnd = t.endsAtUnixMs, tEnd <= now {
            let presetMs = t.presetSeconds * 1000
            t.active = false
            t.running = false
            t.remainingMs = presetMs
            t.lengthMs = presetMs
            t.endsAtUnixMs = nil
            c.countdown = t
            notices.append("Your timer finished while JOAT was away.")
            mutated = true
        }
        if c.running, let end = c.endsAtUnixMs, end <= now {
            let label = ["focus": "Focus", "break": "Break", "long_break": "Long break"][c.phase] ?? "Focus"
            let (next, completed) = nextPhase()
            c = phaseCheckpointFrom(c, phase: next, completed: completed, running: false)
            let nextLabel = ["focus": "Focus", "break": "Short break", "long_break": "Long break"][next] ?? next
            notices.append("\(label) deadline passed while JOAT was away. \(nextLabel) is paused.")
            mutated = true
        }
        if mutated {
            recoveryNotice = notices.joined(separator: " ")
            if let data = try? JSONEncoder().encode(c) {
                JOATSettings.resolveDefaultStore().set(data, forKey: Self.storeKey)
            }
            recoveryCardPending = true
        }
    }

    func flushRecoveryCard() {
        guard recoveryCardPending, let notice = recoveryNotice else { return }
        recoveryCardPending = false
        onCard?("Timer recovered", notice)
    }

    private func phaseCheckpointFrom(_ base: Checkpoint, phase: String, completed: Int, running: Bool) -> Checkpoint {
        var n = base
        let length = n.length(forPhase: phase)
        n.phase = phase; n.running = running; n.remainingMs = length; n.lengthMs = length
        n.completed = completed; n.endsAtUnixMs = nil; n.savedAtMs = Self.nowMs()
        return n
    }
}
