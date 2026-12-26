import Foundation

/// One question the glasses ask for a feature, answered when the wearer taps
/// `tap: review` / `tap: done` (`prompt-commit`): the Mac's prompt wire
/// (`prompted_input.py`, the plugin's `PromptedInputController`).
/// The plugin draws Stage 1 (the listening card), opens the glasses mic for it
/// and acknowledges; the words so far show under the question (`prompt.partial`);
/// Stage 1 NEVER auto-cuts off on pauses or single clauses — tapping the card
/// (`prompt-commit`) commits what was heard to Stage 2, and `2x tap` cancels.
final class Prompts: BrainFeature {
    let name = "prompts"
    let uplinkKinds: Set<String> = ["prompt.ack", "prompt.cancel", "input", "device", "policy"]

    private static let partialCoalesceSeconds: TimeInterval = 0.14
    private static let emptyTapLatchExpirySeconds: TimeInterval = 1.50

    /// Why a question ended with no answer.
    enum Unanswered { case nothingHeard, notSent, micRefused, cancelled }

    private struct Open {
        let id: String
        let field: String
        let askedAt: Date
        let minUtteranceEpoch: Int
        let timeoutSeconds: Int
        var listeningSince: Date?
        let answer: (String?) -> Void
        var segments: [String] = []
        var partial = ""
        var lastSentPartial = ""
        var lastPartialSentAt: Date = .distantPast
        var partialWorkItem: DispatchWorkItem?
        var heardAfterAck = false
        var commitRequested = false
        var commitRequestedAt: Date?
        var timeout: DispatchWorkItem
        var settleWorkItem: DispatchWorkItem?
        /// Answered, the card stays until the next question replaces it.
        let hold: Bool
    }

    private let link: PluginLink
    /// Retained for API compatibility; Stage 1 never auto-commits before `prompt-commit`.
    var multiClauseSettleSeconds: TimeInterval = 2.4
    /// The plugin echoes it: one value per plugin connection.
    private var generation = "phone-" + ConfirmGate.hex(8)
    private var open: Open?
    /// An answered question still on the glasses (`hold`): its card shows
    /// what was heard while the owner works out the next question. A new
    /// question replaces it there; `cancel` takes it down.
    private var held: String?
    /// The mic the plugin streams now (`device.micSource`): a question must
    /// name it, or the plugin refuses it (AudioStreamer.openPromptMicrophone,
    /// the Mac's hub_gateway prompt_audio_source).
    private var micSource = "glasses"

    /// Optional hook fired whenever a prompt opens so `Transcriber` cancels any
    /// retry sleep and listens immediately with zero startup delay.
    var onPromptOpened: (() -> Void)?

    /// Cuts `Transcriber`'s active `.ambientWakeAndPrompts` utterance whenever a prompt
    /// opens or closes (commit, cancel, retry, timeout) and returns the new monotonic
    /// `utteranceEpoch` so stale speech from a cancelled/earlier attempt can NEVER
    /// continue onto a newly opened Stage 1 prompt.
    var onResetUtterance: ((_ reason: String) -> Int)?

    var active: Bool { open != nil }

    /// Set just before `answer(nil)`, for owners that tell the wearer why.
    private(set) var unanswered: Unanswered = .cancelled

    init(link: PluginLink) { self.link = link }

    func pluginConnected() {
        generation = "phone-" + ConfirmGate.hex(8)
        micSource = "glasses"
        held = nil
        finish(nil, notify: false, why: "plugin reconnected")
    }

    /// Show `question` and hand the wearer's tapped answer (or nil: cancelled,
    /// timed out, the mic refused) to `answer`, once, on the main queue. `hold`:
    /// the answered card stays up until the owner asks again or cancels.
    func ask(_ question: String, ownerKind: String, ownerId: String, field: String,
             seconds: Int = 45, hold: Bool = false, answer: @escaping (String?) -> Void) {
        finish(nil, notify: true, why: "replaced")
        // The glasses replace a held card with this question themselves.
        held = nil
        let boundedSeconds = min(max(1, seconds), 45)
        let id = ConfirmGate.hex(16)
        let now = Date()
        let minEpoch = onResetUtterance?("prompt opened (\(field))") ?? 0
        let timeout = DispatchWorkItem { [weak self] in
            guard let self, let current = self.open, current.id == id else { return }
            self.timedOut(current, after: boundedSeconds)
        }
        open = Open(
            id: id,
            field: field,
            askedAt: now,
            minUtteranceEpoch: minEpoch,
            timeoutSeconds: boundedSeconds,
            listeningSince: nil,
            answer: answer,
            timeout: timeout,
            settleWorkItem: nil,
            hold: hold
        )
        onPromptOpened?()
        DispatchQueue.main.asyncAfter(deadline: .now() + .seconds(boundedSeconds), execute: timeout)
        link.send([
            "kind": "prompt.present", "promptId": id, "question": String(question.prefix(1000)),
            "presentationBinding": ConfirmGate.sha256("\(id)|\(question)|\(generation)"),
            "connectionGeneration": generation, "source": micSource,
            "expiresInMs": boundedSeconds * 1000, "ownerKind": ownerKind, "ownerId": ownerId, "field": field,
        ])
        Log.add("tx prompt.present \(field) for \(ownerId): \(question)")
        #if DEBUG
        DebugSeed.asked(self)
        #endif
    }

    /// The question is no longer wanted (the wearer left, a newer one),
    /// nor a held card.
    func cancel(_ why: String) {
        finish(nil, notify: true, why: why)
        guard let id = held else { return }
        held = nil
        link.send(["kind": "prompt.cancel", "promptId": id, "connectionGeneration": generation])
        Log.add("prompt \(id.prefix(6)) taken down: \(why)")
    }

    /// Words under the held card ("Liam · looking up…").
    func note(_ text: String) {
        guard let id = held else { return }
        link.send(["kind": "prompt.partial", "promptId": id, "connectionGeneration": generation,
                   "text": String(text.suffix(600))])
    }

    /// A finished sentence (or clause from `DictationTranscriber`):
    /// - If `spokeUntil` ended before `listeningSince ?? askedAt`, ignores the
    ///   stale pre-prompt utterance so the tail of `"JOAT, text Mom"` never
    ///   bleeds into the answer.
    /// - For live STT (`spokeUntil != nil`), accumulates clauses onto Stage 1
    ///   across natural pauses without auto-committing until the wearer taps
    ///   `prompt-commit`.
    @discardableResult
    func heard(_ text: String, spokeUntil: Date? = nil, utteranceEpoch: Int = 0) -> Bool {
        guard var o = open else { return false }
        if utteranceEpoch > 0, o.minUtteranceEpoch > 0, utteranceEpoch < o.minUtteranceEpoch {
            Log.add("prompt dropped stale pre-open final speech (epoch \(utteranceEpoch) < \(o.minUtteranceEpoch)): \(text.prefix(60))")
            return true
        }
        // Cap the pre-prompt speech fence at `askedAt + 0.25s` so a slow BLE paint
        // (`prompt.ack` arriving 400–1,500ms after the wearer already saw/heard the
        // question and started speaking) never discards their dictated answer, and
        // never discard when live partials (`heardAfterAck`) already arrived on this prompt.
        let maxFence = o.askedAt.addingTimeInterval(0.25)
        let fence = min(o.listeningSince ?? o.askedAt, maxFence)
        if let spokeUntil, spokeUntil < fence, !o.heardAfterAck, o.segments.isEmpty {
            o.partial = ""
            open = o
            Log.add("prompt ignored stale pre-prompt speech: \(text.prefix(80))")
            return true
        }

        let stripped = WakeGate.stripPromptControl(text)
        if let stripped {
            if stripped.isEmpty {
                Log.add("prompt yielded to standalone JOAT wake call")
                cancel("addressed JOAT")
                return false
            }
            if Navigation.isCancel(stripped) {
                Log.add("prompt cancelled by addressed voice command")
                cancel("voice cancel")
                return true
            }
        }

        let rawWords = stripped.flatMap { $0.isEmpty ? nil : $0 } ?? text
        let words = rawWords.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !words.isEmpty else { return true }

        if o.commitRequested,
           let latchedAt = o.commitRequestedAt,
           o.segments.isEmpty,
           Date().timeIntervalSince(latchedAt) >= Self.emptyTapLatchExpirySeconds {
            o.commitRequested = false
            o.commitRequestedAt = nil
        }

        if o.commitRequested {
            let full = Self.combine(segments: o.segments + [words], partial: "")
            Log.add("prompt answered via latched tap (\(full.count) chars)")
            finish(full, notify: true, why: "tapped")
            return true
        }

        // Live STT (`spokeUntil != nil`) accumulates all clauses onto Stage 1 without
        // ever auto-closing on pauses or single clauses; the wearer's tap (`prompt-commit`)
        // is what transitions to Stage 2. Synthetic/DebugSeed calls (`spokeUntil == nil`)
        // still resolve immediately.
        if spokeUntil != nil {
            o.partialWorkItem?.cancel()
            o.partialWorkItem = nil
            o.segments.append(words)
            o.partial = ""
            refreshTimeout(&o)
            let combined = Self.combine(segments: o.segments, partial: "")
            o.lastSentPartial = combined
            o.lastPartialSentAt = Date()
            open = o
            sendPartial(promptId: o.id, text: combined)
            Log.add("prompt clause \(o.segments.count) (\(combined.count) chars)")
            return true
        }

        let full = Self.combine(segments: o.segments + [words], partial: "")
        Log.add("prompt answered (\(full.count) chars)")
        finish(full, notify: true, why: "answered")
        return true
    }

    /// Words so far, shown live under the question on Stage 1 (`You: …`).
    /// Never starts a silence cutoff timer while waiting for the wearer's tap;
    /// coalesces rapid volatile callbacks so BLE mic audio stays uncontended.
    func hearing(_ text: String, utteranceEpoch: Int = 0) {
        guard var o = open else { return }
        if utteranceEpoch > 0, o.minUtteranceEpoch > 0, utteranceEpoch < o.minUtteranceEpoch {
            return
        }
        o.partial = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if !o.partial.isEmpty {
            if o.listeningSince != nil {
                o.heardAfterAck = true
            }
            refreshTimeout(&o)
        }
        let combined = Self.combine(segments: o.segments, partial: o.partial)
        if o.commitRequested,
           let latchedAt = o.commitRequestedAt,
           o.segments.isEmpty,
           Date().timeIntervalSince(latchedAt) >= Self.emptyTapLatchExpirySeconds {
            o.commitRequested = false
            o.commitRequestedAt = nil
        }
        if o.commitRequested, !combined.isEmpty {
            armLatchedTapSettle(&o)
        }
        guard !combined.isEmpty, combined != o.lastSentPartial else {
            open = o
            return
        }
        let now = Date()
        let elapsed = now.timeIntervalSince(o.lastPartialSentAt)
        if elapsed >= Self.partialCoalesceSeconds {
            o.partialWorkItem?.cancel()
            o.partialWorkItem = nil
            o.lastSentPartial = combined
            o.lastPartialSentAt = now
            open = o
            sendPartial(promptId: o.id, text: combined)
        } else {
            let promptId = o.id
            o.partialWorkItem?.cancel()
            let wait = max(0.02, Self.partialCoalesceSeconds - elapsed)
            let work = DispatchWorkItem { [weak self] in
                guard let self, var current = self.open, current.id == promptId else { return }
                current.partialWorkItem = nil
                let latest = Self.combine(segments: current.segments, partial: current.partial)
                guard !latest.isEmpty, latest != current.lastSentPartial else {
                    self.open = current
                    return
                }
                current.lastSentPartial = latest
                current.lastPartialSentAt = Date()
                self.open = current
                self.sendPartial(promptId: promptId, text: latest)
            }
            o.partialWorkItem = work
            open = o
            DispatchQueue.main.asyncAfter(deadline: .now() + wait, execute: work)
        }
    }

    func handle(kind: String, message: [String: Any]) {
        if kind == "device" {
            if let source = message.string("micSource"), source == "glasses" || source == "phone" { micSource = source }
            return
        }
        if kind == "policy" {
            if message.string("micMode") == "phone" {
                micSource = "phone"
            } else if let mode = message.string("micMode"), mode == "always" || mode == "on_demand" {
                if micSource != "glasses" && micSource != "phone" { micSource = "glasses" }
            }
            return
        }
        if kind == "prompt.cancel", let id = held, message.string("promptId") == id {
            held = nil
            Log.add("prompt \(id.prefix(6)) closed on the glasses while held")
            return
        }
        guard var o = open else { return }
        switch kind {
        case "prompt.ack":
            guard message.string("promptId") == o.id else { return }
            #if DEBUG
            // The Even Hub simulator streams "glasses" audio under a phone-mic
            // stream, so the plugin drops every question at once; the seed's
            // answer still arrives (DebugSeed).
            if DebugSeed.answersQuestions, message.bool("success") == false { return }
            #endif
            if message.bool("success") == false {
                finish(nil, notify: false, why: "the glasses could not open the mic", unanswered: .micRefused)
            } else {
                o.listeningSince = Date()
                open = o
                Log.add("prompt \(o.id.prefix(6)) on the glasses, listening")
            }
        case "prompt.cancel":
            guard message.string("promptId") == o.id else { return }
            #if DEBUG
            if DebugSeed.answersQuestions { Log.add("debug: the simulator closed the question; the seed answers it"); return }
            #endif
            finish(nil, notify: false, why: "cancelled on the glasses")
        case "input":
            // A tap on the listening card: cancel any settle timer and commit immediately (0 ms),
            // or latch commit if the final audio batch is still finishing STT.
            guard let event = message.object("event"), event.string("containerName") == "prompt-commit",
                  event.string("selectedName") == o.id else { return }
            let said = Self.combine(segments: o.segments, partial: o.partial)
            if said.isEmpty {
                o.commitRequested = true
                o.commitRequestedAt = Date()
                armEmptyTapLatchExpiry(&o)
                open = o
                Log.add("prompt commit latched awaiting in-flight speech")
                return
            }
            finish(said, notify: true, why: "tapped")
        default:
            break
        }
    }

    private func armEmptyTapLatchExpiry(_ o: inout Open) {
        o.settleWorkItem?.cancel()
        let promptId = o.id
        let work = DispatchWorkItem { [weak self] in
            guard let self, var current = self.open, current.id == promptId, current.commitRequested else { return }
            let full = Self.combine(segments: current.segments, partial: current.partial)
            guard full.isEmpty else { return }
            current.commitRequested = false
            current.commitRequestedAt = nil
            current.settleWorkItem = nil
            self.open = current
            self.sendPartial(promptId: promptId, text: "")
            Log.add("prompt empty-tap latch expired after \(Self.emptyTapLatchExpirySeconds)s; staying on Stage 1")
        }
        o.settleWorkItem = work
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.emptyTapLatchExpirySeconds, execute: work)
    }

    /// Used ONLY when the wearer has ALREADY tapped `prompt-commit` before in-flight
    /// audio finished transcribing and STT emits volatile text without `.final`.
    private func armLatchedTapSettle(_ o: inout Open) {
        o.settleWorkItem?.cancel()
        let promptId = o.id
        let work = DispatchWorkItem { [weak self] in
            guard let self, let current = self.open, current.id == promptId, current.commitRequested else { return }
            let full = Self.combine(segments: current.segments, partial: current.partial)
            guard !full.isEmpty else { return }
            Log.add("prompt answered via latched tap volatile tail (\(full.count) chars)")
            self.finish(full, notify: true, why: "tapped")
        }
        o.settleWorkItem = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.30, execute: work)
    }

    private func sendPartial(promptId: String, text: String) {
        link.send([
            "kind": "prompt.partial",
            "promptId": promptId,
            "connectionGeneration": generation,
            "text": String(text.suffix(600)),
        ])
    }

    private static func combine(segments: [String], partial: String) -> String {
        let cleanPartial = partial.trimmingCharacters(in: .whitespacesAndNewlines)
        return (segments + [cleanPartial])
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
            .joined(separator: " ")
    }

    private func refreshTimeout(_ o: inout Open) {
        o.timeout.cancel()
        let promptId = o.id
        let seconds = o.timeoutSeconds
        let nextTimeout = DispatchWorkItem { [weak self] in
            guard let self, let current = self.open, current.id == promptId else { return }
            self.timedOut(current, after: seconds)
        }
        o.timeout = nextTimeout
        DispatchQueue.main.asyncAfter(deadline: .now() + .seconds(seconds), execute: nextTimeout)
    }

    /// Deterministic post-stop formatting applied ONLY after the wearer finishes speaking
    /// (tap-to-pause, long-press release, Save, or Stage 1 `prompt-commit` tap) — never
    /// while the wearer's mouth is still moving.
    static func cleanStoppedText(_ raw: String) -> String {
        var s = raw.split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
        guard !s.isEmpty else { return "" }
        s = s.replacingOccurrences(of: "\\s+([,.;:!?])", with: "$1", options: .regularExpression)
        s = s.replacingOccurrences(
            of: "(?<![A-Za-z0-9./_-])i(?=(?:['’](?:m|ll|ve|d))?(?![A-Za-z0-9./_-]))",
            with: "I",
            options: .regularExpression
        )
        var chars = Array(s)
        var capitalizeNext = true
        for idx in chars.indices {
            let ch = chars[idx]
            if capitalizeNext {
                if ch >= "a" && ch <= "z" {
                    // Preserve leading email addresses, URLs, or slash commands (`alex@gmail.com`, `https://...`, `/review`):
                    var tokenEnd = idx
                    while tokenEnd < chars.count && !chars[tokenEnd].isWhitespace {
                        tokenEnd += 1
                    }
                    let token = String(chars[idx..<tokenEnd])
                    if !token.contains("@") && !token.contains("://") && !token.hasPrefix("/") {
                        chars[idx] = Character(String(ch).uppercased())
                    }
                    capitalizeNext = false
                } else if !ch.isWhitespace && ch != "\"" && ch != "“" && ch != "'" && ch != "‘" && ch != "(" {
                    capitalizeNext = false
                }
            } else if (ch == "." || ch == "!" || ch == "?") && idx + 1 < chars.count && chars[idx + 1].isWhitespace {
                capitalizeNext = true
            }
        }
        return String(chars)
    }

    private func timedOut(_ o: Open, after seconds: Int) {
        let silent = Self.combine(segments: o.segments, partial: o.partial).isEmpty
        finish(nil, notify: true, why: "no answer in \(seconds) s", unanswered: silent ? .nothingHeard : .notSent)
    }

    private func finish(_ said: String?, notify: Bool, why: String, unanswered: Unanswered = .cancelled) {
        guard let o = open else { return }
        open = nil
        o.timeout.cancel()
        o.settleWorkItem?.cancel()
        o.partialWorkItem?.cancel()
        _ = onResetUtterance?("prompt finished (\(why))")
        let finalSaid: String?
        if let said, why == "tapped", (o.field == "body" || o.field == "instruction") {
            finalSaid = Self.cleanStoppedText(said)
        } else {
            finalSaid = said
        }
        let hold = o.hold && finalSaid != nil
        if hold { held = o.id }
        if notify && !hold {
            link.send(["kind": "prompt.cancel", "promptId": o.id, "connectionGeneration": generation])
        }
        if finalSaid == nil { Log.add("prompt \(o.id.prefix(6)) closed: \(why)") }
        self.unanswered = unanswered
        o.answer(finalSaid)
    }
}
