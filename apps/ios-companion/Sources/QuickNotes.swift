import Foundation

/// QuickNotes on the phone: voice notes (talk while holding the touchpad, or
/// record continuously) and exact text notes, one list. Ports, by file:
///   services/voice_note_capture.py  the open note, its lane, undo, receipts
///   services/capabilities.py        list / live / FINISH / DISCARD? / readers
///   services/quicknotes_panel.py    the rail tab (four newest)
///   services/note_commands.py       "take a note …", "find notes …", undo/restore
///   persistence/voice_notes.py, notes.py  what is kept
///
/// The phone hears through the streaming dictation engine instead of the
/// Mac's chunked Whisper: while the note's lane is open, finished sentences
/// go into the note and nothing reaches the wake gate (the Mac's exclusive
/// capture lane). Saving note audio is optional in Diagnostics.
/// Summaries, "ask the note" and reminders from a note need a language model:
/// they come with the Mac link (the wearer's choice, 2026-10-22).
final class QuickNotes: VoiceCommand, PanelProvider {
    static let trashRetentionSeconds: TimeInterval = 30 * 86_400

    // MARK: - Storage

    struct VoiceNote: Codable {
        var id: String
        var title: String
        /// "open" while being recorded, then "saved".
        var state: String
        var created: Date
        var updated: Date
        var paragraphs: [String]
        var summary: String?
        var keyPoints: [String] = []
        var todos: [String] = []
        /// The AI cues shown while it recorded ("Concept: OPC UA — …").
        var cues: [String]?
        /// A notebook page written in JOAT Brain (Notebook.swift), not a
        /// recording: its typed words, and its handwriting as Claude read it
        /// (nil until read). The ink is in Documents/pages/<id>.drawing.
        var page: Bool? = nil
        var typed: String? = nil
        var handwriting: String? = nil
        var paperTemplate: String? = nil
        /// The page changed after its summary was made: the summary stays on
        /// show (marked as such) until the new one arrives.
        var summaryStale: Bool? = nil
        /// Relative filenames inside `Documents/Note audio/` recorded for this note.
        var audioFiles: [String]? = nil
        /// Soft-delete timestamp (`Recently Deleted` 30-day retention).
        var deletedAt: Date? = nil
        /// True when ink strokes or floating canvas images changed and Vision OCR is pending.
        var needsOCR: Bool? = nil
        // The target and original boundary survive termination during dictated additions.
        var resumedTextID: String? = nil
        var resumedParagraphCount: Int? = nil
    }

    struct TextNote: Codable {
        var id: String
        var text: String
        var created: Date
        var updated: Date
        var deleted: Bool = false
        var summary: String? = nil
        var deletedAt: Date? = nil
    }

    private struct Stored: Codable {
        var voice: [VoiceNote] = []
        var text: [TextNote] = []

        init() {}
        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            voice = try c.decodeIfPresent([VoiceNote].self, forKey: .voice) ?? []
            text = try c.decodeIfPresent([TextNote].self, forKey: .text) ?? []
        }
    }

    private var stored = Stored()
    private let file: URL

    private func load() {
        guard let data = try? Data(contentsOf: file) else { return }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        do {
            stored = try decoder.decode(Stored.self, from: data)
            for i in stored.text.indices where stored.text[i].deleted && stored.text[i].deletedAt == nil {
                stored.text[i].deletedAt = stored.text[i].updated
            }
        } catch {
            SafeStore.quarantine(file, error)
        }
    }

    private(set) var saveFailed = false
    private(set) var artworkRevision: [String: Int] = [:]

    private func persist(notify: Bool = true) {
        saveFailed = false
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        do { try encoder.encode(stored).write(to: file, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication]) }
        catch { saveFailed = true; Log.add("quicknotes save failed: \(error)") }
        if notify { onStoreChange?() }
    }

    /// JOAT Brain's Notes tab: saved voice notes newest first, text notes.
    var savedNotes: [VoiceNote] { retained }
    var textNotes: [TextNote] { activeText }
    var trashedVoiceNotes: [VoiceNote] {
        stored.voice
            .filter { $0.state == "saved" && $0.deletedAt != nil }
            .sorted { ($0.deletedAt ?? .distantPast, $0.id) > ($1.deletedAt ?? .distantPast, $1.id) }
    }
    var trashedTextNotes: [TextNote] {
        stored.text
            .filter { $0.deletedAt != nil }
            .sorted { ($0.deletedAt ?? .distantPast, $0.id) > ($1.deletedAt ?? .distantPast, $1.id) }
    }
    var totalTrashedCount: Int { trashedVoiceNotes.count + trashedTextNotes.count }
    /// Something saved changed (the Notes tab repaints).
    var onStoreChange: (() -> Void)?

    /// voice_notes.retained(): saved notes, most recently updated first.
    private var retained: [VoiceNote] {
        stored.voice
            .filter { $0.state == "saved" && $0.deletedAt == nil }
            .sorted { ($0.updated, $0.id) > ($1.updated, $1.id) }
    }
    /// notes.active(): updated desc, then id asc.
    private var activeText: [TextNote] {
        stored.text
            .filter { !$0.deleted && $0.deletedAt == nil }
            .sorted { $0.updated != $1.updated ? $0.updated > $1.updated : $0.id < $1.id }
    }

    // MARK: - Wiring

    weak var menu: CapabilityMenu?
    private let link: PluginLink
    private let hud: Hud
    /// Push the rail tab.
    var publishPanel: (() -> Void)?
    /// Summaries, "ask the note" and the commitments pass run on the Mac's
    /// assistant (MacLink); reminders are written here through Reminders.
    var macLink: MacLink?
    /// Notes whose summary came back unusable: not retried on the timer
    /// ("summarize the last note" still asks again).
    var insightsGaveUp = Set<String>()
    weak var reminders: Reminders?
    weak var prompts: Prompts?
    /// AI cues while a note records, and the prep they answer from.
    var cues: Cues? {
        didSet {
            cues?.onCue = { [weak self] cue in self?.cueArrived(cue) }
            lastKnownCuesEnabled = Self.currentCuesEnabled(cues: cues)
        }
    }
    weak var prep: Prep?
    /// Reference-counted pages currently open in `PageView` — prevents split/compact
    /// layout overlap from releasing the editing lock prematurely.
    private var editingPageCounts: [String: Int] = [:]
    var editorAppend: [String: (String) -> Bool] = [:]

    private var autoSummaryEnabled: Bool {
        if Thread.isMainThread {
            return MainActor.assumeIsolated { JOATSettings.shared.notes.autoSummarizeOnSave }
        }
        let key = JOATSettings.NotesSettings.autoSummarizeOnSaveKey
        return (JOATSettings.resolveDefaultStore().object(forKey: key) as? NSNumber)?.boolValue ?? true
    }
    private var lastKnownCuesEnabled: Bool = (JOATSettings.resolveDefaultStore().object(forKey: Cues.enabledKey) as? NSNumber)?.boolValue ?? false
    private var defaultsObserver: NSObjectProtocol?

    func beginEditingPage(_ id: String) {
        editingPageCounts[id, default: 0] += 1
    }

    func endEditingPage(_ id: String) {
        guard let current = editingPageCounts[id] else { return }
        if current <= 1 {
            editingPageCounts.removeValue(forKey: id)
            editorAppend.removeValue(forKey: id)
        } else {
            editingPageCounts[id] = current - 1
        }
    }

    func isEditingPage(_ id: String) -> Bool {
        (editingPageCounts[id] ?? 0) > 0
    }

    func editingPageReferenceCount(_ id: String) -> Int {
        editingPageCounts[id] ?? 0
    }
    private var insightsAvailable: Bool { macLink?.configured == true }
    /// A model (Gemini, Claude or the Mac) can summarize notes on this phone.
    var insightsConfigured: Bool { insightsAvailable }
    /// A note's summary started or finished (the page card and list repaint).
    static let insightsChangedNotification = Notification.Name("joat.quicknotes.insightsChanged")
    func isSummarizing(_ id: String) -> Bool { summaryRuns.isRunning(id) }
    private func insightsChanged(_ id: String) {
        DispatchQueue.main.async { NotificationCenter.default.post(name: Self.insightsChangedNotification, object: id) }
    }

    init(link: PluginLink, hud: Hud, directory: URL? = nil) {
        self.link = link
        self.hud = hud
        self.audioCheck = AudioCheck(directory: directory?.appendingPathComponent("Note audio", isDirectory: true) ?? AudioCheck.folder)
        file = (directory ?? FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0])
            .appendingPathComponent("quicknotes.json")
        audioCheck.onFileOpened = { [weak self] noteId, fileName in
            self?.recordAudioFile(fileName, for: noteId)
        }
        load()
        recoverInterrupted()
        // A trashed text note can still identify a copied prefix during recovery.
        purgeExpiredTrash()
        let t = DispatchSource.makeTimerSource(queue: .main)
        t.schedule(deadline: .now() + 60, repeating: 60)
        t.setEventHandler { [weak self] in self?.pushPanelIfChanged() }
        t.resume()
        panelTimer = t
        defaultsObserver = NotificationCenter.default.addObserver(
            forName: UserDefaults.didChangeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            self?.handleCuesSettingChanged()
        }
    }
    private var panelTimer: DispatchSourceTimer?

    deinit {
        panelTimer?.cancel()
        liveTicker?.cancel()
        if let defaultsObserver {
            NotificationCenter.default.removeObserver(defaultsObserver)
        }
    }

    private static func currentCuesEnabled(cues: Cues?) -> Bool {
        if let cues { return cues.enabled }
        if Thread.isMainThread {
            return MainActor.assumeIsolated { JOATSettings.shared.notes.aiCuesEnabled }
        }
        return (JOATSettings.resolveDefaultStore().object(forKey: Cues.enabledKey) as? NSNumber)?.boolValue ?? false
    }

    static let transcriptKey = "joat.quicknotes.glassesTranscript"
    static func showsTranscript(in store: UserDefaults = JOATSettings.resolveDefaultStore()) -> Bool {
        store.object(forKey: transcriptKey) as? Bool ?? true
    }
    private var lastTranscriptSetting = QuickNotes.showsTranscript()

    private func handleCuesSettingChanged() {
        if !Self.cuePopupsEnabled() && !cueCards.isEmpty { retireCueCards() }
        let transcript = Self.showsTranscript()
        if transcript != lastTranscriptSetting {
            lastTranscriptSetting = transcript
            if active, current, page == .live { paintLive(force: true) }
        }
        let nowEnabled = Self.currentCuesEnabled(cues: cues)
        guard nowEnabled != lastKnownCuesEnabled else { return }
        if active { publishLiveChange() }
        lastKnownCuesEnabled = nowEnabled
        cues?.syncEnabledState()
        if !nowEnabled {
            retireCueCards()
            if active, current, page == .cues || (page == .reader && readingCue) {
                showLive()
                return
            }
        }
        if active, current, page == .live {
            paintLive(force: true)
        } else if active, current, page == .finish {
            showControls("FINISH", dynamicFinishControls(), page: .finish)
        }
    }

    private static func textParagraphs(_ text: String) -> [String] {
        text.components(separatedBy: .newlines)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
    }

    private static func captureLabel(_ note: VoiceNote) -> String? {
        switch (note.audioFiles?.isEmpty == false, note.cues?.isEmpty == false) {
        case (true, true): return "Audio and AI cues"
        case (true, false): return "Audio"
        case (false, true): return "AI cues"
        default: return nil
        }
    }

    // TextNote can hold the new words only. Preserve audio and cues under
    // their recording ID in the same atomic write, without a second transcript.
    private func finishTextCapture(at i: Int, target: Int?, added: [String]) -> VoiceNote? {
        let entry = stored.voice[i]
        let label = Self.captureLabel(entry)
        let title: String
        if let target {
            let original = stored.text[target].text
            if !added.isEmpty {
                stored.text[target].text = Self.appending(added.joined(separator: "\n"), to: original)
                stored.text[target].summary = nil
            }
            if !added.isEmpty || label != nil {
                stored.text[target].updated = max(stored.text[target].updated, entry.updated)
            }
            guard let label else { stored.voice.remove(at: i); return nil }
            let preview = original.split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
            title = "\(label) · \(preview.prefix(36))"
        } else {
            // Never copy a deleted note's title or original paragraphs.
            guard !added.isEmpty || label != nil else { stored.voice.remove(at: i); return nil }
            title = "Recovered QuickNote"
        }
        let saved = VoiceNote(id: entry.id, title: title, state: "saved",
                              created: entry.updated, updated: entry.updated,
                              paragraphs: target == nil ? added : [],
                              cues: entry.cues, audioFiles: entry.audioFiles)
        stored.voice[i] = saved
        return saved
    }

    /// A note still open when JOAT Brain stopped is saved as Save would
    /// have saved it (voice_note_capture recover at launch).
    private func recoverInterrupted() {
        var changed = false
        for i in stored.voice.indices.reversed() where stored.voice[i].state == "open" {
            var entry = stored.voice[i]
            entry.paragraphs.removeAll { $0.isEmpty }
            if let target = entry.resumedTextID {
                let source = stored.text.firstIndex(where: { $0.id == target })
                let boundary: Int
                if let count = entry.resumedParagraphCount, count > 0, count <= entry.paragraphs.count {
                    boundary = count
                } else if let source {
                    let text = stored.text[source].text
                    let copied = Self.textParagraphs(text)
                    // A shortened original can share the same first 36 characters.
                    // Keep the raw capture intact unless the full preview is verifiable.
                    let preview = text.split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
                    guard !copied.isEmpty, entry.paragraphs.starts(with: copied),
                          preview.count < 36, !preview.isEmpty, entry.title == preview else { continue }
                    boundary = copied.count
                } else {
                    // Both fields were introduced together. A partial record
                    // with no verifiable source must not publish or erase unknown words.
                    continue
                }
                let live: Int? = source.flatMap { stored.text[$0].deleted || stored.text[$0].deletedAt != nil ? nil : $0 }
                _ = finishTextCapture(at: i, target: live, added: Array(entry.paragraphs.dropFirst(boundary)))
            } else if entry.page == true || !entry.paragraphs.isEmpty || Self.captureLabel(entry) != nil {
                let original = Self.pageParagraphs(typed: entry.typed ?? "", handwriting: entry.handwriting)
                let boundary = entry.resumedParagraphCount ?? (entry.page == true && entry.paragraphs.starts(with: original) ? original.count : 0)
                let added = entry.paragraphs.dropFirst(max(0, boundary)).joined(separator: "\n")
                if entry.page == true {
                    if !added.isEmpty { entry.typed = Self.appending(added, to: entry.typed ?? "") }
                    entry.paragraphs = Self.pageParagraphs(typed: entry.typed ?? "", handwriting: entry.handwriting)
                }
                if !added.isEmpty && entry.summary != nil { entry.summaryStale = true }
                entry.state = "saved"
                entry.resumedTextID = nil
                entry.resumedParagraphCount = nil
                stored.voice[i] = entry
            } else {
                stored.voice.remove(at: i)
            }
            changed = true
        }
        if changed { persist() }
    }

    // MARK: - The open note (voice_note_capture.py)

    enum MicSourceOverride: String {
        case glasses
        case phone
    }

    private enum Rec { case paused, recording }
    private struct Input { let paragraph: Int; let offset: Int }

    private var openIndex: Int?
    private let audioCaptureLock = NSLock()
    private var captureID: UUID?
    /// Thread-safe gate checked on the high-frequency audio ingest queue so
    /// `Brain` only dispatches `audioFrame(_:)` to `.main` when a QuickNote
    /// is actively recording.
    nonisolated var isCapturingNoteAudio: Bool { activeCaptureID != nil }
    nonisolated var activeCaptureID: UUID? {
        audioCaptureLock.lock()
        defer { audioCaptureLock.unlock() }
        return captureID
    }
    var onRecordingChanged: (() -> Void)?
    private var rec = Rec.paused {
        didSet {
            audioCaptureLock.lock()
            captureID = rec == .recording ? UUID() : nil
            audioCaptureLock.unlock()
            if rec == .recording { ensureTicker() } else { stopTicker() }
            publishLiveChange()
            if rec != oldValue { onRecordingChanged?() }
        }
    }
    private var holding = false
    private var holdInput: Input?
    /// The last release of the lane (pause, hold end, stop).
    private var laneClosedAt: Date?
    private var inputs: [Input] = []
    /// The paragraph a continuous stretch is growing.
    private var growing: Int?
    private var partial = ""
    private var discardPending = false
    private var resumeAfterKeep = false
    private var finalizing = false
    private var isDrainingLane = false
    private var laneDrainGeneration = 0
    private var laneOpenedAt: Date?
    private var recordedBefore: TimeInterval = 0
    private var lastAudioAt: Date?
    private var lastFinalEnd: Date?
    private var speechStartedAt: Date?
    private var micReopened = false
    private var inputStalled = false
    private var liveSessionID = UUID().uuidString
    private var noteMicSourceOverride: MicSourceOverride?
    static let micPreferenceKey = "joat.quicknotes.microphone"
    private var restoreMicAfterCapture = false

    private func beginNoteSession() {
        liveSessionID = UUID().uuidString
        inputStalled = false
        let preference = JOATSettings.resolveDefaultStore().string(forKey: Self.micPreferenceKey)
        noteMicSourceOverride = preference.flatMap(MicSourceOverride.init(rawValue:))
        lastAudioAt = nil
        lastTap = nil
        lastFinalEnd = nil
        speechStartedAt = nil
    }

    var recordingMicSource: String? { rec == .recording ? effectiveNoteMicSource : nil }
    struct LiveSnapshot: Equatable {
        let id: String
        let title: String
        let transcript: String
        let cues: [String]
        let micSource: String
        let recording: Bool
        let saving: Bool
        let holding: Bool
        let discardPending: Bool
        let stalled: Bool
    }

    /// The iPhone follows the same capture even when the wearer hides text or leaves the G2 reader.
    var liveSnapshot: LiveSnapshot? {
        guard let note else { return nil }
        var lines = note.paragraphs.filter { !$0.isEmpty }
        if !partial.isEmpty { lines.append(partial) }
        return LiveSnapshot(id: liveSessionID, title: note.title,
                            transcript: lines.joined(separator: "\n"),
                            cues: Self.currentCuesEnabled(cues: cues) ? (note.cues ?? []) : [],
                            micSource: effectiveNoteMicSource, recording: rec == .recording,
                            saving: finalizing || isDrainingLane, holding: holding,
                            discardPending: discardPending, stalled: rec == .recording && inputStalled)
    }

    static let liveChangedNotification = Notification.Name("joat.quicknotes.liveChanged")
    private var liveChangePending = false
    private func publishLiveChange() {
        guard !liveChangePending else { return }
        liveChangePending = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.12) { [weak self] in
            guard let self else { return }
            self.liveChangePending = false
            NotificationCenter.default.post(name: Self.liveChangedNotification, object: self)
        }
    }

    @MainActor
    func controlFromPhone(_ action: String, sessionID: String?) async -> String {
        if action == "start" {
            guard !active, sessionID == nil else { return "A QuickNote is already open." }
            let result = start(title: Self.clockTitle(), hold: false)
            if active { menu?.openByVoice("QuickNotes") }
            return result
        }
        guard active, sessionID == liveSessionID else { return "That QuickNote is no longer open." }
        guard !finalizing, !isDrainingLane else { return "Finishing the current recording…" }
        guard !holding else { return "Release the touchpad first." }
        guard !discardPending else { return "Finish the discard confirmation first." }
        switch action {
        case "pause": return pause()
        case "resume": return resume()
        case "stop":
            return await withCheckedContinuation { continuation in
                stop { receipt in continuation.resume(returning: receipt ?? "QuickNote save cancelled.") }
            }
        default: return "Unknown QuickNote action."
        }
    }
    private var lastLivePaintAt: Date = .distantPast
    private var pendingLivePaintWork: DispatchWorkItem?
    static let livePaintThrottleSeconds: TimeInterval = 0.40

    private var effectiveNoteMicSource: String {
        if let override = noteMicSourceOverride {
            return override.rawValue
        }
        if Thread.isMainThread {
            return MainActor.assumeIsolated { JOATSettings.shared.mic.mode == .phone ? "phone" : "glasses" }
        }
        return JOATSettings.currentMicModeRaw() == "phone" ? "phone" : "glasses"
    }

    /// Dynamic STT mode hooks wired by `Brain`.
    var beginConversationalSTT: ((_ includePrerollSince: Date?) async -> [Int16])?
    var endConversationalSTT: ((_ discard: Bool) async -> Void)?
    var lastChunkUsedSpeechTranscriber: Bool = false

    /// Called whenever a recording lane opens (tap-record, long-tap hold, or voice start/resume)
    /// so `Brain` can retire any residual JOAT listening window before live dictation arrives.
    var onLaneOpened: (() -> Void)?
    // Capture the old generation before queueing the recognizer transition.
    // Finals for this note are still valid while Save drains the current lane.
    var speechGeneration: (() -> Int)?
    private var previousSpeechGeneration = 0
    func acceptsNoteSpeech(generation: Int) -> Bool {
        laneOpen && (generation == 0 || generation > previousSpeechGeneration)
    }
    private var pauseGraceWork: DispatchWorkItem?
    private var holdSettleWork: DispatchWorkItem?
    private var micCloseWork: DispatchWorkItem?
    private var autoCommittedPartial: (text: String, paragraph: Int, at: Date)?
    /// Words spoken during an active `hold: talk` press; evaluated once upon touchpad release.
    private var pendingCueWords: [String] = []
    private var pendingCueCountAtHoldStart = 0
    /// Pre-append snapshot when reopening an existing saved `VoiceNote` / Notebook Page
    /// or `TextNote`, so `Undo` cannot erase prior paragraphs and `Discard` restores the saved note intact.
    private var resumedSnapshot: VoiceNote?
    private var resumedTextSnapshot: TextNote?
    private var resumedInitialParagraphCount = 0

    var active: Bool { openIndex != nil }
    var hasOpenNote: Bool { openIndex != nil }
    var openVoiceNoteSnapshot: VoiceNote? { note }
    private var note: VoiceNote? {
        guard let i = openIndex, stored.voice.indices.contains(i) else { return nil }
        return stored.voice[i]
    }
    private var currentOpenVoiceId: String? { note?.id }
    private func rebindOpenIndex(preserving openId: String?) {
        guard let openId else { return }
        openIndex = stored.voice.firstIndex(where: { $0.id == openId })
    }

    /// Silence this long inside a continuous recording starts a new paragraph
    /// (the Mac: a wholly silent chunk).
    static let paragraphSilence: TimeInterval = 3
    /// Words still arriving after a release or a stop belong to it this long
    /// (dictation finalises a sentence a moment after its audio).
    static let grace: TimeInterval = 3
    /// A sentence still running this long past the release is the note's.
    static let releaseTolerance: TimeInterval = 1

    /// Is the lane open for a sentence that ended at `audioEnd`? While it is
    /// (recording or draining `SpeechAnalyzer.finalize(through:)`), the sentence belongs to the note.
    func wantsSpeech(audioEnd: Date) -> Bool {
        guard active else { return false }
        return rec == .recording || isDrainingLane || finalizing
    }

    /// Whether live volatile hypotheses belong to the open note right now.
    func wantsVolatile(at now: Date = Date()) -> Bool {
        guard active else { return false }
        return rec == .recording || isDrainingLane || finalizing
    }

    var laneOpen: Bool { active && (rec == .recording || isDrainingLane || finalizing) }

    /// The glasses' audio while a note records: its level in the log, and
    /// the audio itself when Diagnostics › Save note audio is on.
    let audioCheck: AudioCheck

    func audioFrame(_ samples: [Int16]) {
        lastAudioAt = Date()
        audioCheck.frame(samples, note: rec == .recording ? note?.id : nil)
        guard rec == .recording else { return }
        if inputStalled || micReopened {
            inputStalled = false
            micReopened = false
            changed()
        }
    }

    func hearing(_ text: String) {
        guard wantsVolatile(at: Date()) else { return }
        if !text.isEmpty, partial.isEmpty, speechStartedAt == nil { speechStartedAt = Date() }
        partial = text
        publishLiveChange()
        if current, page == .live {
            paintLive(force: false)
        } else {
            changed()
        }
    }

    private static func normalizedPartialComparison(_ text: String) -> String {
        text.lowercased()
            .split(whereSeparator: { $0.isWhitespace })
            .joined(separator: " ")
            .trimmingCharacters(in: CharacterSet(charactersIn: ".,!?;:"))
    }

    static func cleanStoppedText(_ raw: String) -> String {
        Prompts.cleanStoppedText(raw)
    }

    private func cleanOpenSessionParagraphs() {
        guard !lastChunkUsedSpeechTranscriber else { return }
        guard let i = openIndex, stored.voice.indices.contains(i), resumedTextSnapshot == nil else { return }
        var didChange = false
        let startIdx = max(0, min(resumedInitialParagraphCount, stored.voice[i].paragraphs.count))
        for idx in startIdx..<stored.voice[i].paragraphs.count where !stored.voice[i].paragraphs[idx].isEmpty {
            let cleaned = Self.cleanStoppedText(stored.voice[i].paragraphs[idx])
            if cleaned != stored.voice[i].paragraphs[idx] {
                stored.voice[i].paragraphs[idx] = cleaned
                didChange = true
            }
        }
        if didChange {
            stored.voice[i].updated = Date()
            persist()
        }
    }

    /// Commits any unfinalized volatile words into the note so tap-pause,
    /// long-tap release, or Save never silently loses spoken text if Apple
    /// Dictation never emits `.final` before the grace window closes.
    private func commitPendingPartialIfNeeded() {
        guard active else { return }
        let late = partial.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !late.isEmpty else { return }
        Log.add("quicknotes: committing \(late.count) unfinalised chars")
        let targetBefore = holdInput?.paragraph ?? growing
        heard(late, audioEnd: Date())
        let committedParagraph = targetBefore ?? growing ?? max(0, (note?.paragraphs.count ?? 1) - 1)
        autoCommittedPartial = (late, committedParagraph, Date())
    }

    func heard(_ text: String, audioEnd: Date, speakerRole: String? = nil) {
        _ = speakerRole
        guard let i = openIndex else { return }
        partial = ""
        let words = text.trimmingCharacters(in: .whitespacesAndNewlines)
        defer { lastFinalEnd = audioEnd; speechStartedAt = nil }
        guard !words.isEmpty else { changed(); return }
        if let auto = autoCommittedPartial {
            autoCommittedPartial = nil
            if Date().timeIntervalSince(auto.at) < 4.0,
               Self.normalizedPartialComparison(words) == Self.normalizedPartialComparison(auto.text) {
                changed()
                return
            }
        }
        // Keep QuickNotes transcripts as clean natural paragraphs separated only by real
        // silence pauses or explicit hold-to-talk turns — never inject synthetic "You:" /
        // "Other:" chat labels or split sentences on heuristic 4-mic speaker-role flips.
        let target: Int
        if let hold = holdInput {
            target = hold.paragraph
        } else {
            let silence = (speechStartedAt ?? audioEnd).timeIntervalSince(lastFinalEnd ?? .distantPast)
            if growing == nil || silence > Self.paragraphSilence {
                stored.voice[i].paragraphs.append("")
                growing = stored.voice[i].paragraphs.count - 1
                inputs.append(Input(paragraph: growing!, offset: 0))
            }
            target = growing!
        }
        let p = stored.voice[i].paragraphs[target]
        stored.voice[i].paragraphs[target] = p.isEmpty ? words : p + " " + words
        stored.voice[i].updated = Date()
        persist()
        changed()
        if holding || holdInput != nil {
            pendingCueWords.append(words)
        } else {
            cues?.heard(words)
        }
    }

    private func flushPendingHoldCues() {
        cues?.setHoldSuppression(false)
        guard !pendingCueWords.isEmpty else { return }
        let combined = pendingCueWords.joined(separator: " ")
        pendingCueWords.removeAll()
        cues?.heard(combined, evaluateAsPausedBurst: true)
    }

    private func openLane(isHold: Bool = false) {
        pauseGraceWork?.cancel()
        pauseGraceWork = nil
        holdSettleWork?.cancel()
        holdSettleWork = nil
        micCloseWork?.cancel()
        micCloseWork = nil
        pendingLivePaintWork?.cancel()
        pendingLivePaintWork = nil
        lastLivePaintAt = .distantPast
        isDrainingLane = false
        laneDrainGeneration += 1
        let now = Date()
        let prerollSince: Date? = max(
            laneClosedAt ?? .distantPast,
            now.addingTimeInterval(isHold ? -1.2 : -0.25)
        )
        cues?.setHoldSuppression(isHold)
        let micMode = JOATSettings.currentMicModeRaw()
        let audioIsFresh = lastAudioAt.map { now.timeIntervalSince($0) < 1.0 } ?? false
        rec = .recording
        laneOpenedAt = now
        lastAudioAt = nil
        micReopened = false
        inputStalled = false
        growing = nil
        if noteMicSourceOverride != nil { restoreMicAfterCapture = true }
        if noteMicSourceOverride != nil || micMode == "on_demand" || !audioIsFresh {
            link.send([
                "kind": "audio.control",
                "open": true,
                "source": effectiveNoteMicSource,
                "reason": "quicknotes",
            ])
        }
        previousSpeechGeneration = speechGeneration?() ?? 0
        let openNoteId = note?.id
        if let beginSTT = beginConversationalSTT {
            let generation = laneDrainGeneration
            Task { @MainActor [weak self] in
                guard let self, self.laneDrainGeneration == generation, self.rec == .recording else { return }
                let seeded = await beginSTT(prerollSince)
                guard self.laneDrainGeneration == generation, self.rec == .recording,
                      !seeded.isEmpty, let openNoteId, self.note?.id == openNoteId else { return }
                self.audioCheck.frame(seeded, note: openNoteId)
            }
        }
        onLaneOpened?()
    }

    private func closeLaneImmediateState(discardPartial: Bool = false) {
        if let at = laneOpenedAt { recordedBefore += Date().timeIntervalSince(at) }
        laneOpenedAt = nil
        rec = .paused
        laneClosedAt = Date()
        if discardPartial {
            partial = ""
        }
        audioCheck.laneClosed()
    }

    private func finishLaneCloseAfterDrain() {
        isDrainingLane = false
        publishLiveChange()
        guard active, rec == .paused, !holding else { return }
        commitPendingPartialIfNeeded()
        if holdInput != nil {
            settleHold()
        } else {
            cleanOpenSessionParagraphs()
            cues?.setHoldSuppression(false)
        }
        releaseNoteMic(after: 0.25)
        if current, page == .live, !discardPending {
            paintLive(force: true)
        } else {
            changed()
        }
    }

    /// Return a note-specific mic to the global mode. In hold-to-talk mode
    /// this closes the input. Always-on modes restore the selected source.
    private func releaseNoteMic(after delay: TimeInterval) {
        micCloseWork?.cancel()
        micCloseWork = nil
        guard restoreMicAfterCapture || JOATSettings.currentMicModeRaw() == "on_demand" else { return }
        let generation = laneDrainGeneration
        let work = DispatchWorkItem { [weak self] in
            guard let self, self.laneDrainGeneration == generation else { return }
            self.micCloseWork = nil
            guard !self.laneOpen, self.prompts?.active != true else { return }
            let mode = JOATSettings.currentMicModeRaw()
            if mode == "on_demand" {
                self.link.send(["kind": "audio.control", "open": false, "reason": "quicknotes"])
            } else if self.restoreMicAfterCapture {
                self.link.send(["kind": "audio.control", "open": true, "source": mode, "reason": "quicknotes"])
            }
            self.restoreMicAfterCapture = false
        }
        micCloseWork = work
        if delay == 0 { work.perform() }
        else { DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work) }
    }

    private var recordedSeconds: Int {
        Int(recordedBefore + (laneOpenedAt.map { Date().timeIntervalSince($0) } ?? 0))
    }

    private var silentFor: TimeInterval {
        guard rec == .recording, let began = laneOpenedAt else { return 0 }
        return Date().timeIntervalSince(lastAudioAt ?? began)
    }

    private func start(title: String?, hold: Bool) -> String {
        if let n = note { return "Voice Note is already \(rec == .recording ? "recording" : "paused"): \(n.title)." }
        guard let raw = title?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty else {
            return "Say a title after “start a voice note”."
        }
        guard raw.count <= 200 else { return "Voice Note title must be 1 to 200 visible characters." }
        let now = Date()
        resumedSnapshot = nil
        resumedTextSnapshot = nil
        resumedInitialParagraphCount = 0
        viewedNote = nil
        stored.voice.append(VoiceNote(id: UUID().uuidString.lowercased(), title: raw, state: "open",
                                      created: now, updated: now, paragraphs: [], audioFiles: []))
        openIndex = stored.voice.count - 1
        inputs = []; recordedBefore = 0; discardPending = false; resumeAfterKeep = false
        holding = false; holdInput = nil; laneClosedAt = nil; finalizing = false
        pendingCueWords = []
        closeCueViews()
        beginNoteSession()
        cues?.begin(usePrep: notePrepChoice)
        notePrepChoice = true
        persist()
        #if DEBUG
        DebugSeed.noteOpened(self, cues: cues)
        #endif
        if hold {
            rec = .paused
            changed()
            return "Opened QuickNote: \(raw). Tap to record, or hold the touchpad to talk."
        }
        openLane()
        changed()
        return "Recording Voice Note: \(raw). Use the Voice Note screen to pause, save, or discard."
    }

    /// Reopens a saved `VoiceNote` or Notebook Page so the wearer can append new
    /// dictated paragraphs from the glasses without losing existing content on Undo or Discard.
    func resumeExistingVoiceNote(_ id: String, hold: Bool = true) -> String {
        guard !finalizing else { return "Saving quicknote…" }
        if let n = note {
            if n.id == id {
                if !hold, rec == .paused { _ = resume() }
                if current { showLive() } else { changed() }
                return "Continuing Voice Note: \(n.title)."
            }
            return "Voice Note is already \(rec == .recording ? "recording" : "paused"): \(n.title)."
        }
        guard let idx = stored.voice.firstIndex(where: { $0.id == id && $0.state == "saved" && $0.deletedAt == nil }) else {
            return "That note no longer exists."
        }
        guard !isEditingPage(id), !PageStore.hasPendingDraft(id) else { return "Finish editing the page on your phone before recording onto it." }
        var snapshot = stored.voice[idx]
        snapshot.paragraphs = snapshot.paragraphs.filter { !$0.isEmpty }
        resumedSnapshot = snapshot
        resumedTextSnapshot = nil
        resumedInitialParagraphCount = snapshot.paragraphs.count
        stored.voice[idx].paragraphs = snapshot.paragraphs
        stored.voice[idx].state = "open"
        stored.voice[idx].resumedParagraphCount = resumedInitialParagraphCount
        openIndex = idx
        inputs = []; recordedBefore = 0; discardPending = false; resumeAfterKeep = false
        holding = false; holdInput = nil; laneClosedAt = nil; finalizing = false
        pendingCueWords = []
        finishShown = false; readerOpen = false; readerTap = nil; viewedNote = nil
        closeCueViews()
        beginNoteSession()
        cues?.begin(usePrep: notePrepChoice)
        notePrepChoice = true
        persist()
        let shown = snapshot.title.isEmpty ? "Untitled" : snapshot.title
        if hold {
            rec = .paused
            if current { showLive() } else { changed() }
            return "Reopened QuickNote: \(shown). Tap to record, or hold the touchpad to talk."
        }
        openLane()
        if current { showLive() } else { changed() }
        return "Continuing Voice Note: \(shown). Use the Voice Note screen to pause, save, or discard."
    }

    /// Reopens ANY saved note (`VoiceNote`, Notebook `Page`, or `TextNote`) directly inside
    /// `QUICKNOTES · NEW NOTE` with its existing transcript/text loaded and recording active.
    func resumeSavedNote(_ id: String, hold: Bool = false) -> String {
        guard !finalizing else { return "Saving quicknote…" }
        if let n = note {
            if n.id == id || resumedTextSnapshot?.id == id {
                if !hold, rec == .paused { _ = resume() }
                if current { showLive() } else { changed() }
                return "Continuing QuickNote: \(n.title)."
            }
            return "Voice Note is already \(rec == .recording ? "recording" : "paused"): \(n.title)."
        }
        if stored.voice.contains(where: { $0.id == id && $0.state == "saved" && $0.deletedAt == nil }) {
            return resumeExistingVoiceNote(id, hold: hold)
        }
        guard let tIdx = stored.text.firstIndex(where: { $0.id == id && !$0.deleted && $0.deletedAt == nil }) else {
            return "That note no longer exists."
        }
        let t = stored.text[tIdx]
        let initial = Self.textParagraphs(t.text)
        let collapsed = t.text.split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
        let rawTitle = collapsed.isEmpty ? "QuickNote" : String(collapsed.prefix(36))
        let now = Date()
        resumedSnapshot = nil
        resumedTextSnapshot = t
        resumedInitialParagraphCount = initial.count
        stored.voice.append(VoiceNote(
            id: UUID().uuidString.lowercased(),
            title: rawTitle,
            state: "open",
            created: t.created,
            updated: now,
            paragraphs: initial,
            audioFiles: [],
            resumedTextID: id,
            resumedParagraphCount: initial.count
        ))
        openIndex = stored.voice.count - 1
        inputs = []; recordedBefore = 0; discardPending = false; resumeAfterKeep = false
        holding = false; holdInput = nil; laneClosedAt = nil; finalizing = false
        pendingCueWords = []
        finishShown = false; readerOpen = false; readerTap = nil; viewedNote = nil
        closeCueViews()
        beginNoteSession()
        cues?.begin(usePrep: notePrepChoice)
        notePrepChoice = true
        persist()
        if hold {
            rec = .paused
            if current { showLive() } else { changed() }
            return "Reopened QuickNote: \(rawTitle). Tap to record, or hold the touchpad to talk."
        }
        openLane()
        if current { showLive() } else { changed() }
        return "Continuing QuickNote: \(rawTitle). Use the Voice Note screen to pause, save, or discard."
    }

    private func pause() -> String {
        guard let n = note else { return "No Voice Note is recording." }
        if rec == .paused { return "Voice Note is already paused: \(n.title)." }
        holding = false
        closeLaneImmediateState(discardPartial: false)
        pauseGraceWork?.cancel()
        pauseGraceWork = nil
        if let endSTT = endConversationalSTT {
            isDrainingLane = true
            laneDrainGeneration += 1
            let drainGen = laneDrainGeneration
            Task { @MainActor [weak self] in
                await endSTT(false)
                guard let self, self.laneDrainGeneration == drainGen else { return }
                self.finishLaneCloseAfterDrain()
            }
            changed()
        } else {
            finishLaneCloseAfterDrain()
        }
        return "Paused Voice Note: \(n.title)."
    }

    private func resume() -> String {
        guard !finalizing else { return "Saving quicknote…" }
        guard let n = note else { return "No Voice Note is paused." }
        if rec == .recording { return "Voice Note is already recording: \(n.title)." }
        if discardPending { return "Say confirm discard voice note or keep voice note first." }
        if pauseGraceWork != nil || isDrainingLane {
            pauseGraceWork?.cancel()
            pauseGraceWork = nil
            isDrainingLane = false
            laneDrainGeneration += 1
            commitPendingPartialIfNeeded()
            cleanOpenSessionParagraphs()
        }
        holdSettleWork?.cancel()
        holdSettleWork = nil
        settleHold()
        openLane(isHold: false)
        changed()
        return "Resumed Voice Note: \(n.title)."
    }

    /// Touchpad held on the live page: listen until it is released.
    func holdStart() -> Bool {
        guard let i = openIndex, !holding, rec == .paused, !discardPending, !finalizing else { return false }
        pauseGraceWork?.cancel()
        pauseGraceWork = nil
        holdSettleWork?.cancel()
        holdSettleWork = nil
        isDrainingLane = false
        laneDrainGeneration += 1
        commitPendingPartialIfNeeded()
        cleanOpenSessionParagraphs()
        settleHold()
        pendingCueCountAtHoldStart = pendingCueWords.count
        stored.voice[i].paragraphs.append("")
        holdInput = Input(paragraph: stored.voice[i].paragraphs.count - 1, offset: 0)
        holding = true
        openLane(isHold: true)
        changed()
        return true
    }

    /// The last tap on the open note: when, and whether it was recording.
    private var lastTap: (at: Date, wasRecording: Bool)?

    /// The glasses' menu opens with a tap, then a long press, and that tap
    /// reached the note first: put the recording back as it was.
    private func undoMenuTap() -> Bool {
        guard let tap = lastTap, Date().timeIntervalSince(tap.at) < 3, active, !discardPending else { return false }
        lastTap = nil
        if tap.wasRecording, rec == .paused { _ = resume() }
        else if !tap.wasRecording, rec == .recording { _ = pause() }
        else { return false }
        Log.add("quicknotes: that tap opened the glasses' menu; recording \(tap.wasRecording ? "carries on" : "stays paused")")
        return true
    }

    func holdEnd() -> Bool {
        guard active, holding else { return false }
        lastTap = nil
        holding = false
        closeLaneImmediateState(discardPartial: false)
        holdSettleWork?.cancel()
        holdSettleWork = nil
        if let endSTT = endConversationalSTT {
            isDrainingLane = true
            laneDrainGeneration += 1
            let drainGen = laneDrainGeneration
            Task { @MainActor [weak self] in
                await endSTT(false)
                guard let self, self.laneDrainGeneration == drainGen else { return }
                self.finishLaneCloseAfterDrain()
            }
            changed()
        } else {
            finishLaneCloseAfterDrain()
        }
        return true
    }

    /// The press opened the glasses' menu instead: keep none of it.
    func holdCancel() -> Bool {
        guard let i = openIndex, holding, let hold = holdInput else { return false }
        pauseGraceWork?.cancel()
        pauseGraceWork = nil
        holdSettleWork?.cancel()
        holdSettleWork = nil
        holding = false
        isDrainingLane = false
        laneDrainGeneration += 1
        closeLaneImmediateState(discardPartial: true)
        cues?.setHoldSuppression(false)
        if let endSTT = endConversationalSTT {
            Task { @MainActor in
                await endSTT(true)
            }
        }
        releaseNoteMic(after: 0.4)
        if stored.voice[i].paragraphs.indices.contains(hold.paragraph) {
            stored.voice[i].paragraphs[hold.paragraph] = ""
        }
        if pendingCueWords.count > pendingCueCountAtHoldStart {
            pendingCueWords.removeSubrange(pendingCueCountAtHoldStart..<pendingCueWords.count)
        }
        holdInput = nil
        dropEmptyParagraphs()
        persist()
        changed()
        return true
    }

    /// A released hold becomes one input if it caught words.
    private func settleHold() {
        guard let i = openIndex, let hold = holdInput, !holding else { return }
        commitPendingPartialIfNeeded()
        holdInput = nil
        if stored.voice[i].paragraphs.indices.contains(hold.paragraph), !stored.voice[i].paragraphs[hold.paragraph].isEmpty {
            if !lastChunkUsedSpeechTranscriber {
                stored.voice[i].paragraphs[hold.paragraph] = Self.cleanStoppedText(stored.voice[i].paragraphs[hold.paragraph])
            }
            inputs.append(hold)
        }
        dropEmptyParagraphs()
        persist()
        flushPendingHoldCues()
        changed()
    }

    private func dropEmptyParagraphs() {
        guard let i = openIndex else { return }
        var remap: [Int: Int] = [:]
        var kept: [String] = []
        for (k, p) in stored.voice[i].paragraphs.enumerated() {
            let keep = !p.isEmpty || k == holdInput?.paragraph || k == growing
            if keep { remap[k] = kept.count; kept.append(p) }
        }
        stored.voice[i].paragraphs = kept
        inputs = inputs.compactMap { remap[$0.paragraph].map { Input(paragraph: $0, offset: 0) } }
        holdInput = holdInput.flatMap { h in remap[h.paragraph].map { Input(paragraph: $0, offset: h.offset) } }
        growing = growing.flatMap { remap[$0] }
    }

    /// "Undo last input": the newest paragraph recorded in this session leaves the note.
    func undo() -> String {
        guard let i = openIndex else { return "No Voice Note is open." }
        if holding { return "Let go of the touchpad first." }
        pauseGraceWork?.cancel()
        pauseGraceWork = nil
        holdSettleWork?.cancel()
        holdSettleWork = nil
        commitPendingPartialIfNeeded()
        cleanOpenSessionParagraphs()
        settleHold()
        guard let last = inputs.last,
              last.paragraph >= resumedInitialParagraphCount,
              stored.voice[i].paragraphs.indices.contains(last.paragraph) else {
            return "Nothing to undo."
        }
        _ = inputs.popLast()
        stored.voice[i].paragraphs[last.paragraph] = ""
        pendingCueWords.removeAll()
        if growing == last.paragraph { growing = nil }
        dropEmptyParagraphs()
        stored.voice[i].updated = Date()
        persist()
        changed()
        return "Removed the last paragraph."
    }

    private func requestDiscard() -> String {
        guard let n = note else { return "No Voice Note is active." }
        if !discardPending {
            resumeAfterKeep = rec == .recording && !holding
            discardPending = true
            if rec == .recording {
                holding = false
                closeLaneImmediateState(discardPartial: false)
                pauseGraceWork?.cancel()
                pauseGraceWork = nil
                if let endSTT = endConversationalSTT {
                    isDrainingLane = true
                    laneDrainGeneration += 1
                    let drainGen = laneDrainGeneration
                    Task { @MainActor [weak self] in
                        await endSTT(false)
                        guard let self, self.laneDrainGeneration == drainGen else { return }
                        self.finishLaneCloseAfterDrain()
                    }
                } else {
                    finishLaneCloseAfterDrain()
                }
            }
            changed()
        }
        return "Discard Voice Note \(n.title)? Say confirm discard voice note or keep voice note."
    }

    private func confirmDiscard() -> String {
        guard active, discardPending else { return "No Voice Note discard is awaiting confirmation." }
        let wasResumed = resumedSnapshot != nil || resumedTextSnapshot != nil
        guard purgeOpen() else { return "Could not discard. Your QuickNote is still open." }
        return wasResumed
            ? "Discarded new additions and kept saved note."
            : "Discarded Voice Note."
    }

    private func keep() -> String {
        guard !finalizing else { return "Saving quicknote…" }
        guard let n = note, discardPending else { return "No Voice Note discard is awaiting confirmation." }
        discardPending = false
        if resumeAfterKeep {
            resumeAfterKeep = false
            if isDrainingLane {
                isDrainingLane = false
                laneDrainGeneration += 1
                commitPendingPartialIfNeeded()
                cleanOpenSessionParagraphs()
            }
            openLane()
            changed()
            return "Kept and resumed Voice Note: \(n.title)."
        }
        changed()
        return "Kept Voice Note: \(n.title)."
    }

    private func purgeOpen() -> Bool {
        guard let i = openIndex, let id = currentOpenVoiceId else { return false }
        let before = stored
        let needsAbortSTT = rec == .recording || holding || isDrainingLane
        if resumedTextSnapshot != nil {
            if stored.voice.indices.contains(i) { stored.voice.remove(at: i) }
        } else if let snapshot = resumedSnapshot, stored.voice.indices.contains(i), stored.voice[i].id == snapshot.id {
            stored.voice[i] = snapshot
        } else if stored.voice.indices.contains(i) {
            stored.voice.remove(at: i)
        }
        persist(notify: false)
        guard !saveFailed else {
            stored = before
            if rec == .recording { _ = pause() }
            return false
        }
        clearOpen(discardAudioFor: id)
        if needsAbortSTT, let endSTT = endConversationalSTT {
            Task { @MainActor in await endSTT(true) }
        }
        onStoreChange?()
        changed()
        return true
    }

    private func clearOpen(discardAudioFor id: String? = nil) {
        pauseGraceWork?.cancel()
        pauseGraceWork = nil
        holdSettleWork?.cancel()
        holdSettleWork = nil
        pendingLivePaintWork?.cancel()
        pendingLivePaintWork = nil
        lastLivePaintAt = .distantPast
        autoCommittedPartial = nil
        if let id {
            let retained = Set(stored.voice.flatMap { $0.audioFiles ?? [] }.map {
                $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            })
            audioCheck.noteEnded(discarding: id, preserving: retained)
        } else {
            audioCheck.noteEnded()
        }
        noteMicSourceOverride = nil
        lastChunkUsedSpeechTranscriber = false
        openIndex = nil
        resumedSnapshot = nil
        resumedTextSnapshot = nil
        resumedInitialParagraphCount = 0
        rec = .paused; holding = false; holdInput = nil; laneClosedAt = nil
        inputs = []; growing = nil; partial = ""; discardPending = false; resumeAfterKeep = false
        finalizing = false; isDrainingLane = false; laneDrainGeneration += 1
        laneOpenedAt = nil; recordedBefore = 0
        pendingCueWords = []
        closeCueViews()
        cues?.end()
        releaseNoteMic(after: restoreMicAfterCapture ? 0 : 0.25)
    }

    /// Save: drain `SpeechAnalyzer.finalize(through:)` if listening, then persist the transcript.
    /// A nil result releases the waiting caller without claiming the display after discard.
    private func stop(completion: @escaping (String?) -> Void) {
        guard note != nil else { completion("No Voice Note is active."); return }
        guard !finalizing, let savingID = currentOpenVoiceId else { completion("Saving quicknote…"); return }
        pauseGraceWork?.cancel()
        pauseGraceWork = nil
        holdSettleWork?.cancel()
        holdSettleWork = nil
        pendingLivePaintWork?.cancel()
        pendingLivePaintWork = nil
        let needsDrain = rec == .recording || holding || isDrainingLane
        holding = false
        if rec == .recording {
            closeLaneImmediateState(discardPartial: false)
        }
        isDrainingLane = false
        laneDrainGeneration += 1
        finalizing = true
        changed()

        let saveGeneration = laneDrainGeneration
        let completeSave: () -> Void = { [weak self] in
            guard let self, self.finalizing, self.laneDrainGeneration == saveGeneration,
                  self.currentOpenVoiceId == savingID, let i = self.openIndex else {
                completion(nil)
                return
            }
            self.commitPendingPartialIfNeeded()
            self.settleHold()
            self.cleanOpenSessionParagraphs()
            self.cues?.setHoldSuppression(false)
            let title = self.stored.voice[i].title
            var sections = self.stored.voice[i].paragraphs.filter { !$0.isEmpty }
            let pending = self.stored.voice[i]
            let snapshot = self.resumedSnapshot
            let textSnap = self.resumedTextSnapshot
            let priorCount = self.resumedInitialParagraphCount
            if let textSnap {
                let added = Array(sections.dropFirst(min(priorCount, sections.count)))
                let target = self.stored.text.firstIndex(where: { $0.id == textSnap.id && !$0.deleted && $0.deletedAt == nil })
                let before = self.stored
                let companion = self.finishTextCapture(at: i, target: target, added: added)
                let combined = target.map { self.stored.text[$0].text }
                self.persist(notify: false)
                guard !self.saveFailed else {
                    self.stored = before
                    self.finalizing = false
                    self.releaseNoteMic(after: 0.25)
                    self.changed()
                    completion("Could not save. Your words are still in the open note. Try again.")
                    return
                }
                self.clearOpen()
                self.onStoreChange?()
                self.publishPanel?()
                self.changed()
                if let combined, !added.isEmpty {
                    self.insightsGaveUp.remove(textSnap.id)
                    self.scheduleTextNoteSummaryIfWarranted(textSnap.id, text: combined)
                    let preview = combined.count <= 72 ? combined : String(combined.prefix(69)) + "…"
                    completion("Saved QuickNote: \(preview)")
                } else if let companion {
                    completion(target == nil ? "Original removed. Saved additions in Recovered QuickNote."
                        : "Saved QuickNote: \(companion.title)")
                } else {
                    completion("No new words recorded.")
                }
                return
            }
            // Match interruption recovery when speech recognition produced no text.
            // Existing attachments alone do not count as a new recording on resume.
            let newAudio = pending.audioFiles?.isEmpty == false && pending.audioFiles != snapshot?.audioFiles
            let newCues = pending.cues?.isEmpty == false && pending.cues != snapshot?.cues
            let attachmentsOnly = sections.count == priorCount && (newAudio || newCues)
            if sections.isEmpty && !attachmentsOnly {
                if let snapshot, self.stored.voice[i].id == snapshot.id {
                    self.stored.voice[i] = snapshot
                    self.clearOpen()
                    self.persist()
                    self.changed()
                    completion("No new words recorded; kept “\(title)” unchanged.")
                    return
                }
                self.stored.voice.remove(at: i)
                self.clearOpen()
                self.persist()
                self.changed()
                completion("Nothing was recorded, so the note was discarded.")
                return
            }
            if let snapshot, self.stored.voice[i].id == snapshot.id, !attachmentsOnly {
                let added = Array(sections.dropFirst(min(priorCount, sections.count)))
                if added.isEmpty {
                    self.stored.voice[i] = snapshot
                    self.clearOpen()
                    self.persist()
                    self.changed()
                    completion("No new words recorded; kept “\(title)” unchanged.")
                    return
                }
                if self.stored.voice[i].page == true {
                    let prevTyped = self.stored.voice[i].typed ?? ""
                    let addedText = added.joined(separator: "\n")
                    let nextTyped = Self.appending(addedText, to: prevTyped)
                    self.stored.voice[i].typed = nextTyped
                    sections = Self.pageParagraphs(typed: nextTyped, handwriting: self.stored.voice[i].handwriting)
                }
                self.insightsGaveUp.remove(snapshot.id)
                if self.stored.voice[i].summary != nil {
                    self.stored.voice[i].summaryStale = true
                }
            }
            self.stored.voice[i].resumedParagraphCount = nil
            self.stored.voice[i].paragraphs = sections
            if let given = self.cues?.given, !given.isEmpty {
                let formatted = given.map { "\($0.label): \($0.title) — \($0.body)" }
                let existingCues = snapshot?.cues ?? []
                self.stored.voice[i].cues = existingCues + formatted.filter { !existingCues.contains($0) }
            }
            self.stored.voice[i].state = "saved"
            self.stored.voice[i].updated = Date()
            let savedId = self.stored.voice[i].id
            self.persist(notify: false)
            guard !self.saveFailed else {
                self.stored.voice[i] = pending
                self.finalizing = false
                self.releaseNoteMic(after: 0.25)
                self.changed()
                completion("Could not save. Your words are still in the open note. Try again.")
                return
            }
            self.clearOpen()
            self.onStoreChange?()
            self.changed()
            self.publishPanel?()
            if attachmentsOnly {
                let label = newAudio ? (newCues ? "Audio and AI cues" : "Audio") : "AI cues"
                completion("Saved Voice Note: \(title). \(label) saved without a new transcript.")
                return
            }
            completion("Saved Voice Note: \(title). \(sections.count) transcript section\(sections.count == 1 ? "" : "s").")
            if self.autoSummaryEnabled, self.insightsAvailable {
                self.summarize(savedId) { receipt in Log.add("auto-summary: \(receipt)") }
            }
        }

        if needsDrain, let endSTT = endConversationalSTT {
            Task { @MainActor in
                await endSTT(false)
                completeSave()
            }
        } else {
            DispatchQueue.main.async {
                completeSave()
            }
        }
    }

    // MARK: - Pages (capabilities.py, QuickNotes half)

    /// cues: the AI cues & prep list; reader: one cue, or the prep notes;
    /// prepPick: the prep note for a new note, or Skip & start;
    /// noteActions: actions for a saved note (`Add to note`, `Create reminders`, `Back to note`);
    /// reminderPick: selective checklist to pick 1, 2, or all extracted reminders.
    private enum Page { case list, live, finish, discard, cues, reader, prepPick, noteActions, reminderPick }
    private enum Row { case control(String, String), voice(VoiceNote), text(TextNote), cue(Int), prep }

    private enum OfferRowAction {
        case commitSelected
        case toggle(Int)
        case addAll
        case cancel
    }
    private var activeOffer: ReminderOffer?
    private var selectedOfferIndices = Set<Int>()
    private var offerCompletion: ((String) -> Void)?
    private var offerRowActions: [OfferRowAction] = []

    private var viewedNote: (id: String, title: String, isTextNote: Bool, traceId: String)?
    var viewedNoteContext: (id: String, title: String, kind: String)? {
        guard current, !active, page == .noteActions || readerOpen, let v = viewedNote else { return nil }
        return (id: v.id, title: v.title, kind: v.isTextNote ? "QuickNote" : "Voice Note")
    }

    static let pageSize = 15
    /// The newest text of the open note sent to the glasses, which page it
    /// (a swipe reads back through it).
    static let liveCharacters = 24_800
    static let liveTitle = "QUICKNOTES · NEW NOTE"
    static let finishControls = [("Save", "stop"), ("Discard", "discard_now"), ("Cancel", "back_to_live")]
    static let discardControls = [("Discard", "confirm_discard"), ("Cancel", "keep")]

    private var page: Page?
    /// The next note starts with the prep note in use (false: Skip & start).
    private var notePrepChoice = true
    private var finishShown = false
    private var rows: [Row] = []
    private var listRows: [Row] = []
    private var listIndex = 0
    private var readerOpen = false
    /// What a tap does while a reader is open (note_reader.on_tap).
    private var readerTap: (() -> Void)?
    /// Notes being summarized right now; a request meanwhile reruns once after.
    private var summaryRuns = NotesInsights.RunQueue()
    /// Why the last summary of a note did not arrive (shown on the page).
    private(set) var insightProblems: [String: String] = [:]
    /// The reminders review page's answer, and its 90 s clock.
    private var reviewDecide: ((Bool?) -> Void)?
    /// Reminders found after a save while QuickNotes was not on the glasses.
    private var pendingOffer: ReminderOffer?
    private var reviewTimer: DispatchWorkItem?
    private var livePainted: [String]?
    private var liveKey = ""
    private var liveClock = -1
    private var liveTicker: DispatchSourceTimer?
    private var repaintPending = false

    private var current: Bool { menu?.activeCapability == "QUICKNOTES" }
    var isForegroundOnGlass: Bool { current }

    static func isVoiceControlRequest(_ request: String) -> Bool {
        let normalized = request.split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
            .trimmingCharacters(in: CharacterSet(charactersIn: ".,!?")).trimmingCharacters(in: .whitespaces)
            .lowercased()
        return stopSet.contains(normalized)
            || pauseSet.contains(normalized)
            || resumeSet.contains(normalized)
            || discardSet.contains(normalized)
            || confirmSet.contains(normalized)
            || keepSet.contains(normalized)
            || normalized == "pause"
            || normalized == "resume"
            || normalized == "continue"
    }

    /// Leaving the surface (Home, another page): the recording keeps going.
    func departed() {
        leaveReview()
        page = nil
        finishShown = false
        readerOpen = false
        readerTap = nil
        viewedNote = nil
        rows = []
    }

    #if DEBUG
    /// DebugSeed: words as if they had been heard.
    func debugAppend(_ paragraphs: [String]) {
        guard let i = openIndex else { return }
        stored.voice[i].paragraphs += paragraphs
        changed()
    }
    #endif

    /// capabilities._show_notes: the open note's page, else the list.
    func show() {
        readerOpen = false
        if active { showLive(); return }
        if let offer = pendingOffer {
            pendingOffer = nil
            presentOffer(offer) { r in Log.add("reminders offer: \(r)") }
            return
        }
        finishShown = false
        var all: [(Date, Int, String, Row)] = []
        for n in retained { all.append((n.updated, 1, n.id, .voice(n))) }
        for t in activeText { all.append((t.updated, 0, t.id, .text(t))) }
        all.sort { a, b in a.0 != b.0 ? a.0 > b.0 : (a.1 != b.1 ? a.1 < b.1 : a.2 < b.2) }
        listRows = all.map(\.3)
        listIndex = 0
        showListPage()
    }

    private func label(_ row: Row) -> String {
        switch row {
        case .control(let l, _): return l
        case .voice(let n): return "[\(Cards.age(n.updated))] ● \(n.title.isEmpty ? "Untitled" : n.title)"
        case .text(let t): return "[\(Cards.age(t.updated))] \(t.text)"
        case .cue(let i): return cues.flatMap { $0.given.indices.contains(i) ? $0.given[i] : nil }.map { "\($0.label) · \($0.title)" } ?? ""
        case .prep: return "Prep notes · \(notePrep?.title ?? "")"
        }
    }

    private func showListPage() {
        viewedNote = nil
        let count = max(1, (listRows.count + Self.pageSize - 1) / Self.pageSize)
        listIndex = min(listIndex, count - 1)
        let start = listIndex * Self.pageSize
        let notes = Array(listRows[min(start, listRows.count)..<min(start + Self.pageSize, listRows.count)])
        rows = [.control("+ Create new note", "start_hold")] + notes
        page = .list
        var hints = ["tap: open · " + CapabilityMenu.backHint]
        if listIndex > 0 { hints.insert("up newer", at: 0) }
        if listIndex + 1 < count { hints.insert("down older", at: 0) }
        var labels = rows.map(label)
        var controls: [String: Int] = [:]
        if listIndex > 0 { controls["newerIndex"] = labels.count; labels.append("▲ Newer notes") }
        if listIndex + 1 < count { controls["olderIndex"] = labels.count; labels.append("▼ Older notes") }
        menu?.sendCurrent([
            "title": notes.isEmpty ? "QUICKNOTES · EMPTY" : "QUICKNOTES",
            "items": labels,
            "hint": hints.joined(separator: " · "),
            "selectable": true,
            "quickNotesPage": ["index": listIndex, "count": count],
            "pageControls": controls,
        ])
    }

    /// cappage on "QUICKNOTES · LIST": a swipe past the edge or a paging row.
    func pageList(eventType: Int?, selectedIndex: Int?) {
        guard page == .list, !readerOpen, selectedIndex == listIndex else { return }
        let count = max(1, (listRows.count + Self.pageSize - 1) / Self.pageSize)
        let delta = eventType == 1 ? -1 : (eventType == 2 ? 1 : 0)
        let target = listIndex + delta
        guard delta != 0, (0..<count).contains(target) else { return }
        listIndex = target
        showListPage()
    }

    func dynamicFinishControls() -> [(String, String)] {
        let cuesOn = Self.currentCuesEnabled(cues: cues)
        let micLabel = effectiveNoteMicSource == "phone" ? "Mic: Phone Room" : "Mic: Glasses 4-Mic"
        var controls: [(String, String)] = [
            ("Save", "stop"),
            ("AI cues: \(cuesOn ? "ON" : "OFF")", "toggle_cues"),
            (micLabel, "toggle_mic_source"),
        ]
        if (cuesOn && !(cues?.given.isEmpty ?? true)) || notePrep != nil {
            controls.append(("See AI cues & prep", "show_cues"))
        }
        controls.append(("Discard", "discard_now"))
        controls.append(("Cancel", "back_to_live"))
        return controls
    }

    private func showLive() {
        if discardPending { showControls("DISCARD?", Self.discardControls, page: .discard); return }
        if finalizing { hud.receipt("Saving quicknote…"); rows = []; page = nil; return }
        if finishShown { showControls("FINISH", dynamicFinishControls(), page: .finish); return }
        paintLive(force: true)
    }

    private func showControls(_ name: String, _ controls: [(String, String)], page p: Page) {
        rows = controls.map { .control($0.0, $0.1) }
        page = p
        livePainted = nil
        let title = note?.title ?? "Untitled"
        menu?.sendCurrent([
            "title": "QUICKNOTES · \(name)",
            "items": controls.map(\.0),
            "hint": "\(String(title.prefix(24))) · tap: choose · left x2: cancel",
            "selectable": true,
        ])
    }

    // MARK: - AI cues and prep (Even's Conversate)

    private var cueCards: [String: Int] = [:]
    static let cuePopupKey = "joat.quicknotes.cuePopups"
    static let cueDurationKey = "joat.quicknotes.cueDuration"
    static let cueDurations = [3, 5, 10, 15]
    static func cueDuration(in store: UserDefaults = JOATSettings.resolveDefaultStore()) -> TimeInterval {
        let seconds = store.integer(forKey: cueDurationKey)
        return cueDurations.contains(seconds) ? TimeInterval(seconds) : 5
    }

    private func retireCueCards() {
        let ids = Array(cueCards.keys)
        cueCards.removeAll()
        for id in ids {
            link.send(["kind": "hud.text", "containerId": 2, "text": "", "contentKind": "quickNoteCue", "traceId": id])
        }
    }

    /// Where 2x tap on a reader goes: the list it was opened from, or the note.
    private var readerFrom: Page = .live
    private var readingCue = false

    static func cuePopupsEnabled(in store: UserDefaults = JOATSettings.resolveDefaultStore()) -> Bool {
        store.object(forKey: cuePopupKey) as? Bool ?? true
    }

    private func cueArrived(_ cue: Cues.Cue) {
        guard let i = openIndex, cues?.enabled == true, let index = cues?.given.lastIndex(of: cue) else { return }
        // A pop-up is optional. Keep the cue with its open transcript across relaunches.
        let formatted = "\(cue.label): \(cue.title) — \(cue.body)"
        if stored.voice[i].cues?.contains(formatted) != true {
            stored.voice[i].cues = (stored.voice[i].cues ?? []) + [formatted]
            persist(notify: false)
            publishLiveChange()
        }
        guard current, Self.cuePopupsEnabled(), page == .live || page == .cues || page == .reader else { return }
        let id = ConfirmGate.hex(16)
        cueCards = [id: index]
        let title = cue.title.replacingOccurrences(of: " · ", with: " - ")
        link.send(["kind": "hud.text", "containerId": 2, "text": "\(title) · AI cue: \(cue.label)\n\(cue.body)",
                   "textColor": 3, "contentKind": "quickNoteCue", "traceId": id])
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.cueDuration()) { [weak self] in
            guard let self, self.cueCards[id] != nil else { return }
            self.retireCueCards()
        }
    }

    /// A tap on a cue's card (notification-dismiss): read that cue.
    func cueTapped(_ id: String) {
        guard let index = cueCards.removeValue(forKey: id), active, current, Self.cuePopupsEnabled(),
              cues?.enabled == true, page == .live || page == .cues || page == .reader else { return }
        openCue(index, from: page == .cues ? .cues : .live)
    }

    private func closeCueViews() {
        retireCueCards()
        readerFrom = .live
    }

    /// "AI cues" in the open note's menu: the prep notes, then
    /// the cues, newest first. Tap one to read it; 2x tap goes back to the note.
    private func showCues() {
        guard active else { return }
        var list: [Row] = []
        if notePrep != nil { list.append(.prep) }
        let given = cues?.enabled == true ? (cues?.given ?? []) : []
        list += given.indices.reversed().map { .cue($0) }
        var labels = list.map(label)
        if given.isEmpty {
            if let cues, !cues.enabled { labels.append("AI cues are off. Turn them on in JOAT Brain.") }
            else if let cues, !cues.available { labels.append("AI cues need Gemini or Claude on this phone.") }
            else { labels.append("No AI cues yet.") }
            list.append(.control(labels.last!, "cues"))
        }
        rows = list
        page = .cues
        livePainted = nil
        menu?.sendCurrent(["title": "QUICKNOTES · AI CUES", "items": labels,
                           "hint": "tap: open · " + CapabilityMenu.backHint, "selectable": true])
    }

    private func openCue(_ index: Int, from: Page) {
        guard cues?.enabled == true, let given = cues?.given, given.indices.contains(index) else { showCues(); return }
        readingCue = true
        let cue = given[index]
        showReader("QUICKNOTES · CUE", "\(cue.label.uppercased()) · \(Cards.age(cue.at))\n\(cue.title)\n\n\(cue.body)", from: from)
    }

    /// The prep note this note uses: none when it started with Skip & start.
    private var notePrep: Prep.Note? { cues.map { $0.prepNote } ?? prep?.active }

    /// The prep note's talking points to read during the note (Even's
    /// expanded Prep Note: numbered points, scrolled by swipe), and what's in it.
    private func openPrep(from: Page) {
        readingCue = false
        var lines: [String]
        if let note = notePrep {
            lines = ["PREP NOTES", note.title, ""]
            if note.points.isEmpty {
                lines.append("Talking points aren't ready yet.")
                if let first = note.items.first { lines += ["", String(first.text.prefix(3000))] }
            } else {
                lines += note.points.enumerated().map { "\($0.offset + 1). \($0.element)" }
            }
            if note.items.count > 1 {
                lines += ["", "From: " + note.items.map(\.title).joined(separator: " · ")]
            }
        } else if cues?.usesPrep == false {
            lines = ["PREP NOTES", "This note started without a prep note (Skip & start)."]
        } else {
            lines = ["PREP NOTES", "No prep notes yet.", "",
                     "On your phone, share a file to JOAT Brain, or paste a link or notes in its Prep tab."]
        }
        showReader("QUICKNOTES · PREP", lines.joined(separator: "\n"), from: from)
    }

    private func showReader(_ title: String, _ body: String, from: Page) {
        rows = []
        page = .reader
        readerFrom = from
        livePainted = nil
        menu?.sendCurrent(["title": title, "items": [String](), "body": body,
                           "hint": CapabilityMenu.backHint, "selectable": false])
    }

    /// capabilities._live_view + _paint_live: the whole note, newest words
    /// last; the glasses open it on its last page and a swipe reads back.
    private func paintLive(force: Bool) {
        guard let n = note, current, !finishShown, !discardPending, !finalizing else { return }
        if force {
            pendingLivePaintWork?.cancel()
            pendingLivePaintWork = nil
        } else if rec == .recording || holding {
            let now = Date()
            let elapsed = now.timeIntervalSince(lastLivePaintAt)
            if elapsed < Self.livePaintThrottleSeconds {
                if pendingLivePaintWork == nil {
                    let remaining = max(0.01, Self.livePaintThrottleSeconds - elapsed)
                    let work = DispatchWorkItem { [weak self] in
                        guard let self else { return }
                        self.pendingLivePaintWork = nil
                        guard self.page == .live else { return }
                        self.paintLive(force: false)
                    }
                    pendingLivePaintWork = work
                    DispatchQueue.main.asyncAfter(deadline: .now() + remaining, execute: work)
                }
                return
            }
            lastLivePaintAt = now
        }
        var lines = n.paragraphs.filter { !$0.isEmpty }
        let capturing = rec == .recording
        if !partial.isEmpty { lines.append(partial) }
        var notice: String?
        if capturing, silentFor >= 5 {
            notice = effectiveNoteMicSource == "phone" ? "No audio from the iPhone mic." : "No audio from the glasses mic."
        }
        if lines.isEmpty, notice == nil {
            notice = capturing ? "Listening…" : "Tap to record, or hold to talk."
        } else if !lines.isEmpty, partial.isEmpty, notice == nil, resumedSnapshot != nil || resumedTextSnapshot != nil {
            notice = capturing ? "● Listening…" : "Tap to record, or hold to talk."
        }
        let body = (lines + (notice.map { [$0] } ?? [])).joined(separator: "\n")
        // The glasses reader breaks lines and pages itself, so this sends plain text.
        let trimmedBody = Self.showsTranscript() ? String(body.suffix(Self.liveCharacters))
            : (notice ?? (capturing ? "Listening… Transcript hidden" : "Paused · Transcript hidden"))
        let s = recordedSeconds
        let clock = String(format: "%02d:%02d", s / 60, s % 60)
        let hint = holding ? "● Listening \(clock) · let go: done"
            : capturing ? "● REC \(clock) · tap: pause · left x2: finish"
            : "\(clock) · tap: record · hold: talk"
        let cuesOn = Self.currentCuesEnabled(cues: cues)
        let key = "\(trimmedBody)|\(capturing)|\(holding)|\(cuesOn)"
        if !force, key == liveKey, page == .live { return }
        rows = [.control("live", "toggle")]
        page = .live
        liveKey = key
        liveClock = s
        menu?.sendCurrent([
            "title": Self.liveTitle,
            "items": [String](),
            "body": trimmedBody,
            "hint": hint,
            "selectable": true,
            "cuesEnabled": cuesOn,
        ])
    }

    private func ensureTicker() {
        guard liveTicker == nil else { return }
        let t = DispatchSource.makeTimerSource(queue: .main)
        t.schedule(deadline: .now() + 1, repeating: 1)
        t.setEventHandler { [weak self] in
            MainActor.assumeIsolated { self?.checkStalledInput() }
        }
        t.resume()
        liveTicker = t
    }

    private func stopTicker() {
        liveTicker?.cancel()
        liveTicker = nil
    }

    /// Capture owns this timer. A busy transport may defer the request, and
    /// only fresh PCM rearms a recovery accepted by the transport.
    @MainActor
    func checkStalledInput(now: Date = Date()) {
        guard active, rec == .recording, !micReopened, let began = laneOpenedAt,
              now.timeIntervalSince(lastAudioAt ?? began) >= 5 else { return }
        let firstNotice = !inputStalled
        inputStalled = true
        if link.recoverQuickNoteInput(source: effectiveNoteMicSource) {
            micReopened = true
            Log.add("quicknotes: no frames for 5 s, requested mic recovery")
        }
        if firstNotice {
            publishLiveChange()
            if current, page == .live { paintLive(force: true) }
        }
    }

    /// The recorder changed: repaint within 0.25 s, coalesced.
    private func changed() {
        publishLiveChange()
        guard !repaintPending else { return }
        repaintPending = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) { [weak self] in
            guard let self else { return }
            self.repaintPending = false
            guard self.current else { return }
            if !self.active, let shown = self.page, [Page.live, .finish, .discard, .cues, .reader].contains(shown) {
                self.show()   // saved or discarded by voice: back to the list
            } else if self.page == .live {
                self.paintLive(force: false)
            }
        }
    }

    // MARK: - Taps and gestures

    /// capdata on QUICKNOTES.
    func select(_ index: Int, traceId: String?, pageIndex: Int?) {
        if page == .reminderPick {
            handleReminderPickerSelect(index)
            return
        }
        // A tap inside an open reader is the reader's own action (open the
        // saved note's action menu or dictate onto a text note), never a list row.
        if readerOpen {
            readerTap?()
            return
        }
        // 2x tap on the prep note page: the plugin went back to the list by
        // itself, so this tap (it carries the list's page) is on the list.
        if page == .prepPick, pageIndex != nil { show() }
        if page == .list, (pageIndex ?? 0) != listIndex { return }
        guard rows.indices.contains(index) else { return }
        switch rows[index] {
        case .control(_, let action): apply(action)
        case .cue(let i): openCue(i, from: .cues)
        case .prep: openPrep(from: .cues)
        case .voice(let n): openVoiceReader(n, traceId: traceId ?? "hud")
        case .text(let t): openTextReader(t, traceId: traceId ?? "hud")
        }
    }

    private func openTextReader(_ t: TextNote, traceId: String) {
        let collapsed = t.text.split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
        let previewTitle = collapsed.isEmpty ? "QuickNote" : String(collapsed.prefix(40))
        viewedNote = (id: t.id, title: previewTitle, isTextNote: true, traceId: traceId)
        readerOpen = true
        readerTap = nil
        let canExtractReminders = insightsAvailable && reminders != nil && !collapsed.isEmpty
        menu?.sendCurrent([
            "title": "QUICKNOTES · DETAIL",
            "items": [String](),
            "body": "Exact text\n\n\(t.text)",
            "hint": CapabilityMenu.backHint,
            "selectable": false,
            "noteCanCreateReminders": canExtractReminders,
            "readerPage": ["id": traceId, "index": 0, "count": 1],
        ])
    }

    /// capabilities._apply_recording_control
    private func apply(_ action: String) {
        var receipt: String?
        switch action {
        case "start_hold":
            // Even's Conversate: choose a Prep Note, or Skip & Start.
            if let prep, !prep.notes.isEmpty {
                showPrepPicker()
                return
            }
            receipt = startHeld(usePrep: true)
        case "start_skip":
            receipt = startHeld(usePrep: false)
        case let pick where pick.hasPrefix("start_prep:"):
            prep?.select(String(pick.dropFirst("start_prep:".count)))
            receipt = startHeld(usePrep: true)
        case let act where act.hasPrefix("resume_note:"):
            let id = String(act.dropFirst("resume_note:".count))
            let receipt = resumeSavedNote(id, hold: false)
            if active { showLive() } else { hud.receipt(receipt) }
            return
        case let act where act.hasPrefix("note_reminders:"):
            let id = String(act.dropFirst("note_reminders:".count))
            createReminders(id) { [weak self] r in
                guard let self else { return }
                self.say?(r)
                if !self.current { self.hud.receipt(r) }
            }
            return
        case "toggle":
            // A tap on the open note records or pauses; a long press talks one
            // paragraph; AI cues and Prep notes are in the note's menu (the
            // wearer, 2026-10-29 and again 2026-11-12: tap had been changed
            // to open the AI cues, which left hold-to-talk the only way to
            // record from the glasses).
            if active, !holding, !discardPending {
                lastTap = (Date(), rec == .recording)
                let receipt = rec == .recording ? pause() : resume()
                Log.add("quicknotes: tap: \(receipt)")
            }
            showLive()
            return
        case "cues", "show_cues":
            finishShown = false
            showCues()
            return
        case "toggle_cues":
            let next: Bool
            if Thread.isMainThread {
                next = MainActor.assumeIsolated {
                    JOATSettings.shared.notes.aiCuesEnabled.toggle()
                    return JOATSettings.shared.notes.aiCuesEnabled
                }
            } else {
                let cur = (JOATSettings.resolveDefaultStore().object(forKey: Cues.enabledKey) as? NSNumber)?.boolValue ?? false
                next = !cur
                JOATSettings.resolveDefaultStore().set(next, forKey: Cues.enabledKey)
            }
            lastKnownCuesEnabled = next
            publishLiveChange()
            cues?.syncEnabledState()
            if !next {
                retireCueCards()
            }
            finishShown = true
            showControls("FINISH", dynamicFinishControls(), page: .finish)
            return
        case "toggle_mic_source":
            let nextOverride: MicSourceOverride = (effectiveNoteMicSource == "phone") ? .glasses : .phone
            noteMicSourceOverride = nextOverride
            publishLiveChange()
            if rec == .recording || holding {
                lastAudioAt = Date()
                micReopened = false
                inputStalled = false
                restoreMicAfterCapture = true
                link.send([
                    "kind": "audio.control",
                    "open": true,
                    "source": nextOverride.rawValue,
                    "reason": "quicknotes",
                ])
            }
            finishShown = true
            showControls("FINISH", dynamicFinishControls(), page: .finish)
            return
        case "back_to_live":
            finishShown = false
        case "stop":
            finishShown = false
            hud.receipt("Saving quicknote…")
            stop { [weak self] result in
                guard let self, let result else { return }
                if result.hasPrefix("Saved Voice Note") || result.hasPrefix("Saved QuickNote") {
                    // A save shows itself: the list with the note on top.
                    self.link.send(["kind": "assistant.overlay", "operation": "settle", "dismissAfterMs": 6_000])
                } else {
                    self.hud.receipt(result)
                }
                if self.current { self.show() }
            }
            return
        case "discard_now":
            finishShown = false
            if active, !purgeOpen() { receipt = "Could not discard. Your QuickNote is still open." }
        case "confirm_discard":
            receipt = confirmDiscard()
        case "keep":
            receipt = keep()
        default:
            break
        }
        if let receipt { hud.receipt(receipt) }
        show()
    }

    /// + Create new note, with the prep note picked (or none).
    private func startHeld(usePrep: Bool) -> String? {
        finishShown = false
        micReopened = false
        notePrepChoice = usePrep
        let started = start(title: Self.clockTitle(), hold: true)
        return active ? nil : started
    }

    /// The prep note for the new note: the one in use first, then the
    /// others, newest first, then Skip & start. 2x tap: back to the list.
    private func showPrepPicker() {
        guard let prep else { return }
        let inUse = prep.active?.id
        let ordered = prep.notes.filter { $0.id == inUse } + prep.notes.filter { $0.id != inUse }
        rows = ordered.map { .control($0.id == inUse ? "● \($0.title)" : $0.title, "start_prep:\($0.id)") }
            + [.control("Skip & start", "start_skip")]
        page = .prepPick
        // Not "QUICKNOTES · PREP": the plugin draws that title as a text page.
        menu?.sendCurrent(["title": "QUICKNOTES · PREP NOTE", "items": rows.map(label),
                           "hint": "tap: start with it · " + CapabilityMenu.backHint, "selectable": true])
    }

    static func clockTitle() -> String {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "'Note' HH:mm"
        return f.string(from: Date())
    }

    /// capability-lifecycle quicknotes-* from the live / FINISH / DISCARD? / saved reader pages.
    func gesture(_ name: String) {
        switch name {
        case "quicknotes-add":
            if !active, let v = viewedNote {
                let receipt = resumeSavedNote(v.id, hold: false)
                if active { showLive() } else { hud.receipt(receipt) }
            }
        case "quicknotes-reminders":
            if !active, let v = viewedNote {
                createReminders(v.id) { [weak self] r in
                    guard let self else { return }
                    self.say?(r)
                    if !self.current || self.page != .reminderPick {
                        self.hud.receipt(r)
                    }
                }
            }
        case "quicknotes-finish":
            if active, page == .live { finishShown = true; showLive() }
        case "quicknotes-back":
            if page == .prepPick, !active { show(); return }
            if page == .reminderPick, !active {
                cancelReminderPicker()
                return
            }
            if page == .noteActions, !active {
                if let v = viewedNote {
                    if v.isTextNote, let t = stored.text.first(where: { $0.id == v.id && !$0.deleted && $0.deletedAt == nil }) {
                        openTextReader(t, traceId: v.traceId)
                    } else if !v.isTextNote, let n = stored.voice.first(where: { $0.id == v.id && $0.deletedAt == nil }) {
                        openVoiceReader(n, traceId: v.traceId)
                    } else {
                        show()
                    }
                } else {
                    show()
                }
                return
            }
            guard active else { return }
            if discardPending { apply("keep") } else if finishShown { apply("back_to_live") }
            else if page == .reader, readerFrom == .cues { showCues() }
            else if page == .reader || page == .cues { showLive() }
        case "quicknotes-cues":
            // "AI cues" in the open note's menu.
            if active, page == .live { showCues() }
        case "quicknotes-prep":
            // "Prep notes" in the open note's menu.
            if active, page == .live { openPrep(from: .live) }
        case "quicknotes-hold-start":
            if page == .live, holdStart() { paintLive(force: true) }
        case "quicknotes-hold-end":
            // A release always ends a hold, even if the page moved on.
            if holdEnd(), page == .live { paintLive(force: true) }
        case "quicknotes-hold-cancel":
            // The glasses' menu opened (tap, then long press): nothing of the
            // press is kept, and the tap before it changes nothing either.
            let dropped = holdCancel()
            let undone = undoMenuTap()
            if dropped || undone, page == .live { paintLive(force: true) }
        case "quicknotes-undo":
            guard page == .live else { return }
            let r = undo()
            if r != "Removed the last paragraph." { hud.receipt(r) }
            paintLive(force: true)
        case "quicknotes-list":
            leaveReview()
            readerOpen = false
            readerTap = nil
            viewedNote = nil
        case "quicknotes-home":
            leaveReview()
            readerOpen = false
            readerTap = nil
            viewedNote = nil
            rows = []
            page = nil
        default:
            break
        }
    }

    /// capabilities._show_voice_note_detail: the reader template, sent whole.
    private func openVoiceReader(_ n: VoiceNote, traceId: String) {
        let sections = n.paragraphs.filter { !$0.isEmpty }
        var lines = [n.title.isEmpty ? "Untitled" : n.title,
                     "Recording · \(sections.count) transcript section\(sections.count == 1 ? "" : "s")", ""]
        let latest = retained.first?.id == n.id
        if let summary = n.summary {
            lines += ["OVERVIEW", summary]
            if !n.keyPoints.isEmpty { lines += ["", "KEY POINTS"] + n.keyPoints.map { "– \($0)" } }
            if !n.todos.isEmpty { lines += ["", "NEXT STEPS"] + n.todos.map { "□ \($0)" } }
        } else {
            lines.append("Summary is not ready yet.")
            if latest, insightsAvailable { lines.append("Say: summarize the last note.") }
        }
        if latest, insightsAvailable { lines += ["", "Say: ask the last note …"] }
        let cuesOn = Self.currentCuesEnabled(cues: cues)
        if cuesOn, let c = n.cues, !c.isEmpty { lines += ["", "AI CUES"] + c }
        lines += ["", "TRANSCRIPT"] + sections
        if sections.isEmpty { lines.append("No transcript is stored in this entry.") }
        let shownTitle = n.title.isEmpty ? "Untitled" : n.title
        viewedNote = (id: n.id, title: shownTitle, isTextNote: false, traceId: traceId)
        readerOpen = true
        readerTap = nil
        let canExtractReminders = insightsAvailable && reminders != nil && !sections.isEmpty
        menu?.sendCurrent(["title": "QUICKNOTES · NOTE", "items": [String](), "body": lines.joined(separator: "\n"),
                           "hint": CapabilityMenu.backHint, "selectable": false,
                           "noteCanCreateReminders": canExtractReminders,
                           "readerPage": ["id": traceId, "index": 0, "count": 1]])
    }

    // MARK: - Rail tab (quicknotes_panel.py)

    let tab = "quicknotes"
    let statusRows = 0
    private var shownPanel: [String]?

    private var panelRows: [String] {
        var rows: [(Date, String)] = retained.map { ($0.updated, "[\(Cards.age($0.updated))] \($0.title.isEmpty ? "Untitled" : $0.title)") }
        rows += activeText.map { ($0.updated, "[\(Cards.age($0.updated))] \($0.text.split(whereSeparator: { $0.isWhitespace }).joined(separator: " "))") }
        return rows.sorted { $0.0 > $1.0 }.prefix(4).map { String($0.1.prefix(120)) }
    }

    func snapshot() -> PanelSnapshot {
        shownPanel = panelRows
        return PanelSnapshot(rows: shownPanel ?? [], empty: "No notes yet. Tap to create one.")
    }
    func refresh(completion: @escaping () -> Void) { completion() }
    func open(index: Int, completion: @escaping (Bool) -> Void) { completion(false) }

    private func pushPanelIfChanged() {
        if panelRows != shownPanel { publishPanel?() }
    }

    // MARK: - Voice (voice_note_capture.py, note_commands.py)

    static let nouns = ["voice note", "quick note", "quicknote", "recording", "note"]
    static func phrases(_ templates: [String]) -> Set<String> {
        var out = Set<String>()
        for t in templates { for n in nouns { for a in ["", "the ", "this "] { out.insert(t.replacingOccurrences(of: "{noun}", with: a + n)) } } }
        return out
    }
    static let startRe = try! NSRegularExpression(
        pattern: #"^(?:start|begin)(?: recording)? (?:a )?(?:voice note|quick ?note)(?: (?:called|titled|about))?(?: (?<title>.+))?$"#,
        options: [.caseInsensitive])
    static let appendVoiceRe = try! NSRegularExpression(
        pattern: #"^(?:please\s+)?(?:add|append)\s+to\s+(?:my\s+|the\s+)?(?<target>last|latest|this|current|open)\s+(?:voice\s+note|quick\s?note|note)(?:\s+(?:that|saying))?[,:]?\s+(?<body>.+)$"#,
        options: [.caseInsensitive])
    static let reopenVoiceRe = try! NSRegularExpression(
        pattern: #"^(?:please\s+)?(?:continue(?: recording)?|reopen)\s+(?:my\s+|the\s+)?(?<target>last|latest|this|current)\s+(?:voice\s+note|quick\s?note|note)$"#,
        options: [.caseInsensitive])
    static let stopSet = phrases(["stop {noun}", "save {noun}", "finish {noun}"]).union(["save and finish"])
    static let pauseSet = phrases(["pause {noun}"])
    static let resumeSet = phrases(["resume {noun}", "continue {noun}"])
    static let discardSet = phrases(["discard {noun}", "cancel {noun}"])
    static let confirmSet = phrases(["confirm discard {noun}"]).union(["confirm discard"])
    static let keepSet = phrases(["keep {noun}", "cancel discard {noun}"])

    private var lastDeletedTextId: String?

    func handle(_ request: String) -> CommandReply? {
        let normalized = request.split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
            .trimmingCharacters(in: CharacterSet(charactersIn: ".,!?")).trimmingCharacters(in: .whitespaces)
        let lowered = normalized.lowercased()
        if let g = Grammar.match(Self.startRe, normalized, groups: ["title"]) {
            return reflect(start(title: g["title"], hold: false))
        }
        if let g = Grammar.match(Self.appendVoiceRe, strippedForAppend(request), groups: ["target", "body"]),
           let target = g["target"], let body = g["body"] {
            let res = appendTextToNote(targetQuery: target, text: body)
            return reflect(res.message)
        }
        if !active, let g = Grammar.match(Self.reopenVoiceRe, normalized, groups: ["target"]) {
            let targetWord = (g["target"] ?? "last").lowercased()
            let candidateId: String?
            if (targetWord == "this" || targetWord == "current"), let v = viewedNote {
                candidateId = v.id
            } else if let match = resolveAppendTarget(targetWord) {
                switch match {
                case .openVoice(let i), .savedVoice(let i): candidateId = stored.voice[i].id
                case .savedText(let i): candidateId = stored.text[i].id
                }
            } else {
                candidateId = retained.first?.id
            }
            guard let id = candidateId else {
                return CommandReply(text: "There is no saved Voice Note to continue.", activated: false)
            }
            return reflect(resumeSavedNote(id, hold: false))
        }
        if Self.pauseSet.contains(lowered) || (active && lowered == "pause") { return reflect(pause()) }
        if Self.resumeSet.contains(lowered) || (active && (lowered == "resume" || lowered == "continue")) { return reflect(resume()) }
        if Self.discardSet.contains(lowered) { return reflect(requestDiscard()) }
        if Self.confirmSet.contains(lowered) { return reflect(confirmDiscard()) }
        if Self.keepSet.contains(lowered) { return reflect(keep()) }
        if Self.stopSet.contains(lowered) {
            stop { [weak self] result in
                guard let self, let result else { return }
                self.menu?.openByVoice("QuickNotes")
                self.hud.receipt(result)
                self.say?(result)
            }
            return CommandReply(text: "", activated: true)
        }
        // Insight commands (note_insights.py), ahead of the "note …" prefix.
        if Grammar.match(Self.summarizeRe, normalized) != nil {
            summarizeLast { [weak self] r in self?.hud.receipt(r); self?.say?(r) }
            return CommandReply(text: "", activated: false)
        }
        if let g = Grammar.match(Self.askRe, normalized, groups: ["question"]), let q = g["question"] {
            askLast(q) { [weak self] r in self?.hud.receipt(r); self?.say?(r) }
            return CommandReply(text: "", activated: false)
        }
        if Grammar.match(Self.remindersRe, normalized) != nil {
            guard let latest = retained.first else {
                return CommandReply(text: "There is no retained note to create reminders from.", activated: false)
            }
            hud.receipt("Finding your reminders…")
            createReminders(latest.id) { [weak self] r in self?.hud.receipt(r); self?.say?(r) }
            return CommandReply(text: "", activated: false)
        }
        // Text notes (note_commands.py): "remember for me that …", "take a note …", "note …", "find notes …".
        let stripped = request.trimmingCharacters(in: .whitespacesAndNewlines)
        let isRelationshipFact = stripped.range(
            of: #"\bis\s+my\s+(?:wife|husband|mom|mother|dad|father|brother|sister|boss|partner|boyfriend|girlfriend|friend)\b"#,
            options: [.regularExpression, .caseInsensitive]
        ) != nil
        let notePrefixes = [
            "remember for me that",
            "remember for me",
            "remember that",
            "take a note that",
            "take a note",
            "note to self that",
            "note to self",
            "note that",
            "jot down that",
            "jot down",
            "note",
            "find notes",
        ]
        for prefix in notePrefixes {
            if prefix.hasPrefix("remember") && isRelationshipFact { continue }
            guard let body = Self.after(prefix, in: stripped) else { continue }
            if body.isEmpty { break }
            return reflect(prefix == "find notes" ? search(body) : saveText(body))
        }
        let command = lowered
        if command == "take a note" || command == "note" { return reflect("Say the text after “take a note”.") }
        if command == "find notes" { return reflect("Say what to search for after “find notes”.") }
        if command == "undo last note" { return reflect(deleteLatestText()) }
        if command == "restore last note" { return reflect(restoreText()) }
        return nil
    }

    /// Speak through the phone (set by the Brain).
    var say: ((String) -> Void)?

    /// commands.py: every note command repaints QuickNotes, then the receipt.
    private func reflect(_ text: String) -> CommandReply {
        menu?.openByVoice("QuickNotes")
        return CommandReply(text: text, activated: true)
    }

    /// note_commands._after_prefix: the prefix, then a space or a mark.
    static func after(_ prefix: String, in text: String) -> String? {
        guard text.lowercased().hasPrefix(prefix) else { return nil }
        let rest = text.dropFirst(prefix.count)
        guard let first = rest.first else { return "" }
        guard first == " " || ".,:;!?-—".contains(first) else { return nil }
        return rest.drop(while: { $0 == " " || ".,:;!?-—".contains($0) }).trimmingCharacters(in: .whitespaces)
    }

    /// Minimum word count before a Quick Text Note warrants an AI summary
    /// (short 4-5 word codes like "the gate code is 7741" stay self-explanatory
    /// and never make an LLM round-trip on the deterministic voice path).
    static let textNoteSummaryMinWords = 8

    private func scheduleTextNoteSummaryIfWarranted(_ id: String, text: String) {
        guard autoSummaryEnabled, Self.words(text).count >= Self.textNoteSummaryMinWords else { return }
        DispatchQueue.global(qos: .utility).async { [weak self] in
            // Touch OnPhoneAI / Keychain off the main actor first so deterministic
            // voice commands never block @MainActor on cold Keychain reads.
            _ = OnPhoneAI.shared.anyConfigured
            DispatchQueue.main.async { [weak self] in
                guard let self, self.autoSummaryEnabled, self.insightsAvailable else { return }
                self.summarizeTextNote(id)
            }
        }
    }

    private func saveText(_ text: String) -> String {
        let now = Date()
        let id = UUID().uuidString.lowercased()
        stored.text.append(TextNote(id: id, text: text, created: now, updated: now))
        persist(notify: false)
        guard !saveFailed else {
            stored.text.removeLast()
            return "error: could not save the QuickNote. Check available storage and try again."
        }
        onStoreChange?()
        publishPanel?()
        scheduleTextNoteSummaryIfWarranted(id, text: text)
        let preview = text.count <= 72 ? text : String(text.prefix(69)) + "…"
        return "Saved QuickNote: \(preview)"
    }

    /// A phone draft can outlive a dictation or glasses append. Only merge a clean suffix.
    func commitTextEdit(_ original: TextNote, draft: String) -> String? {
        guard let latest = textNotes.first(where: { $0.id == original.id }) else {
            return "This note is no longer available. Copy your draft before closing."
        }
        guard draft != original.text else { return nil }
        guard !draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return "Enter some text before saving."
        }
        guard latest.text.hasPrefix(original.text) else {
            return "This note changed while you were editing. Copy your draft and reopen the note."
        }
        var suffix = String(latest.text.dropFirst(original.text.count))
        if !original.text.hasSuffix("\n"), suffix.hasPrefix("\n") { suffix.removeFirst() }
        let merged = suffix.isEmpty ? draft : Self.appending(suffix, to: draft)
        guard updateTextNote(original.id, text: merged) else {
            return "Could not save. Your draft is still open."
        }
        return nil
    }

    /// Updates a Quick Text Note once the wearer finishes editing and closes its sheet,
    /// then refreshes its AI summary in the background.
    @discardableResult
    func updateTextNote(_ id: String, text rawText: String) -> Bool {
        let cleaned = rawText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleaned.isEmpty, let i = stored.text.firstIndex(where: { $0.id == id && !$0.deleted && $0.deletedAt == nil }) else { return false }
        let before = stored.text[i]
        guard before.text != rawText else { return true }
        stored.text[i].text = rawText
        stored.text[i].summary = nil
        stored.text[i].updated = Date()
        persist(notify: false)
        guard !saveFailed else {
            stored.text[i] = before
            return false
        }
        insightsGaveUp.remove(id)
        onStoreChange?()
        publishPanel?()
        scheduleTextNoteSummaryIfWarranted(id, text: cleaned)
        return true
    }

    private func strippedForAppend(_ raw: String) -> String {
        var s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        while let last = s.last, ".!?".contains(last) { s.removeLast() }
        return s.trimmingCharacters(in: .whitespaces)
    }

    private enum ResolvedAppendTarget {
        case openVoice(Int)
        case savedVoice(Int)
        case savedText(Int)
    }

    // A text capture and its audio/cue companion are saved together. For a
    // timestamp tie only, prefer the matching text over its empty companion.
    // Explicit title, ID and currently viewed note selections still win.
    private static func isCaptureCompanion(_ voice: VoiceNote, of text: TextNote) -> Bool {
        guard voice.updated == text.updated, voice.created == voice.updated,
              voice.page != true, voice.paragraphs.isEmpty, let label = captureLabel(voice) else { return false }
        let prefix = "\(label) · "
        guard voice.title.hasPrefix(prefix) else { return false }
        let preview = String(voice.title.dropFirst(prefix.count))
        let body = text.text.split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
        return !preview.isEmpty && (preview == String(body.prefix(36)) ||
            (preview.count < 36 && body.hasPrefix(preview + " ")))
    }

    private func resolveAppendTarget(_ rawQuery: String?) -> ResolvedAppendTarget? {
        let q = (rawQuery ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let lower = q.lowercased()
        let isDeictic = q.isEmpty || ["this", "this note", "open", "open note", "current", "current note"].contains(lower)
        let isLatest = ["last", "latest", "last note", "latest note", "my last note", "my latest note", "recent"].contains(lower)

        if isDeictic {
            if active, let i = openIndex { return .openVoice(i) }
            if let v = viewedNote {
                if v.isTextNote, let ti = stored.text.firstIndex(where: { $0.id == v.id && !$0.deleted && $0.deletedAt == nil }) {
                    return .savedText(ti)
                }
                if !v.isTextNote, let vi = stored.voice.firstIndex(where: { $0.id == v.id && $0.state == "saved" && $0.deletedAt == nil }) {
                    return .savedVoice(vi)
                }
            }
        }

        if isDeictic || isLatest {
            let newestVoice = retained.first
            let newestText = activeText.first
            switch (newestVoice, newestText) {
            case let (v?, t?):
                if v.updated >= t.updated, !Self.isCaptureCompanion(v, of: t),
                   let vi = stored.voice.firstIndex(where: { $0.id == v.id }) {
                    return .savedVoice(vi)
                }
                if let ti = stored.text.firstIndex(where: { $0.id == t.id }) {
                    return .savedText(ti)
                }
            case let (v?, nil):
                if let vi = stored.voice.firstIndex(where: { $0.id == v.id }) { return .savedVoice(vi) }
            case let (nil, t?):
                if let ti = stored.text.firstIndex(where: { $0.id == t.id }) { return .savedText(ti) }
            case (nil, nil):
                return nil
            }
        }

        // Exact ID match
        if let vi = stored.voice.firstIndex(where: { $0.id.lowercased() == lower && $0.state == "saved" && $0.deletedAt == nil }) {
            return .savedVoice(vi)
        }
        if let ti = stored.text.firstIndex(where: { $0.id.lowercased() == lower && !$0.deleted && $0.deletedAt == nil }) {
            return .savedText(ti)
        }

        // Exact title match on VoiceNote / Notebook Page
        if let match = retained.first(where: { $0.title.caseInsensitiveCompare(q) == .orderedSame }),
           let vi = stored.voice.firstIndex(where: { $0.id == match.id }) {
            return .savedVoice(vi)
        }

        // Substring match across titles & bodies, newest updated wins
        var bestDate: Date = .distantPast
        var best: ResolvedAppendTarget?
        for n in retained {
            let hay = ([n.title, n.typed ?? "", n.handwriting ?? ""] + n.paragraphs).joined(separator: "\n").lowercased()
            if hay.contains(lower), n.updated >= bestDate, let vi = stored.voice.firstIndex(where: { $0.id == n.id }) {
                bestDate = n.updated
                best = .savedVoice(vi)
            }
        }
        for t in activeText {
            guard t.updated >= bestDate, t.text.lowercased().contains(lower) else { continue }
            if t.updated == bestDate {
                guard case .savedVoice(let vi)? = best,
                      Self.isCaptureCompanion(stored.voice[vi], of: t) else { continue }
            }
            if let ti = stored.text.firstIndex(where: { $0.id == t.id }) {
                bestDate = t.updated
                best = .savedText(ti)
            }
        }
        return best
    }

    static func appending(_ addition: String, to existing: String) -> String {
        existing + (existing.isEmpty || existing.hasSuffix("\n") ? "" : "\n") + addition
    }

    func appendTextToNote(targetQuery: String?, text rawAddition: String) -> (ok: Bool, message: String, id: String?) {
        let addition = rawAddition.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !addition.isEmpty, !rawAddition.contains("\u{0}") else {
            return (false, "error: text must be non-empty UTF-8 text without null characters.", nil)
        }
        guard let target = resolveAppendTarget(targetQuery) else {
            let trimmedTarget = (targetQuery ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            let msg = trimmedTarget.isEmpty
                ? "There is no saved QuickNote to add to yet."
                : "No saved note matches “\(trimmedTarget)”."
            return (false, msg, nil)
        }

        switch target {
        case .openVoice(let i):
            heard(addition, audioEnd: Date())
            let title = stored.voice[i].title.isEmpty ? "Untitled" : stored.voice[i].title
            return (true, "Added to open QuickNote “\(title)”.", stored.voice[i].id)

        case .savedText(let ti):
            let noteId = stored.text[ti].id
            let existing = stored.text[ti].text
            let combined = Self.appending(addition, to: existing)
            guard updateTextNote(noteId, text: combined) else {
                return (false, "Could not save the addition.", noteId)
            }
            let preview = addition.count <= 60 ? addition : String(addition.prefix(57)) + "…"
            return (true, "Added to QuickNote: \(preview)", noteId)

        case .savedVoice(let vi):
            let previous = stored.voice[vi]
            let noteId = previous.id
            let title = stored.voice[vi].title.isEmpty ? "Untitled" : stored.voice[vi].title
            if stored.voice[vi].page == true {
                if isEditingPage(noteId) {
                    guard editingPageReferenceCount(noteId) == 1, editorAppend[noteId]?(addition) == true else {
                        return (false, "Page is being edited. Finish editing and try again.", noteId)
                    }
                    return (true, "Added to QuickNote “\(title)”.", noteId)
                }
                guard !PageStore.hasPendingDraft(noteId) else {
                    return (false, "Save the draft on your phone before adding to this page.", noteId)
                }
                let nextTyped = Self.appending(addition, to: stored.voice[vi].typed ?? "")
                stored.voice[vi].typed = nextTyped
                stored.voice[vi].paragraphs = Self.pageParagraphs(typed: nextTyped, handwriting: stored.voice[vi].handwriting)
            } else {
                stored.voice[vi].paragraphs.append(addition)
            }
            stored.voice[vi].updated = Date()
            insightsGaveUp.remove(noteId)
            if stored.voice[vi].summary != nil {
                stored.voice[vi].summaryStale = true
            }
            persist(notify: false)
            guard !saveFailed else {
                stored.voice[vi] = previous
                return (false, "Could not save the addition.", noteId)
            }
            onStoreChange?()
            publishPanel?()
            if autoSummaryEnabled, insightsAvailable, !isEditingPage(noteId) {
                summarize(noteId) { receipt in Log.add("append-summary: \(receipt)") }
            }
            return (true, "Added to QuickNote “\(title)”.", noteId)
        }
    }

    // MARK: - Assistant Tool Belt Hooks

    @MainActor
    func appendFromTool(text rawText: String, target rawTarget: String?) -> PhoneToolOutcome {
        let res = appendTextToNote(targetQuery: rawTarget, text: rawText)
        guard res.ok else {
            return PhoneToolOutcome(res.message.hasPrefix("error:") ? res.message : "error: \(res.message)", claimsLens: false)
        }
        if current {
            if let v = viewedNote, v.id == res.id {
                if v.isTextNote, let t = stored.text.first(where: { $0.id == v.id && !$0.deleted && $0.deletedAt == nil }) {
                    openTextReader(t, traceId: v.traceId)
                } else if !v.isTextNote, let n = stored.voice.first(where: { $0.id == v.id && $0.deletedAt == nil }) {
                    openVoiceReader(n, traceId: v.traceId)
                }
            } else if !active {
                show()
            }
        }
        hud.receipt(res.message)
        return PhoneToolOutcome(res.message, claimsLens: false, spokenReceipt: res.message)
    }

    @MainActor
    func saveTextFromTool(_ rawText: String) -> PhoneToolOutcome {
        let trimmed = rawText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !rawText.contains("\u{0}") else {
            return PhoneToolOutcome("error: text must be non-empty UTF-8 text without null characters.", claimsLens: false)
        }
        let receipt = saveText(trimmed)
        menu?.openByVoice("QuickNotes")
        hud.receipt(receipt)
        return PhoneToolOutcome(receipt, claimsLens: true, spokenReceipt: receipt)
    }

    @MainActor
    func controlVoiceNoteFromTool(
        action rawAction: String,
        title rawTitle: String?,
        dismissConversation: @MainActor () -> Void
    ) async -> PhoneToolOutcome {
        let action = rawAction.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        switch action {
        case "start":
            dismissConversation()
            let cleanTitle = rawTitle?.trimmingCharacters(in: .whitespacesAndNewlines)
            let resolvedTitle = (cleanTitle?.isEmpty == false) ? cleanTitle! : Self.clockTitle()
            let receipt = start(title: resolvedTitle, hold: false)
            menu?.openByVoice("QuickNotes")
            hud.receipt(receipt)
            return PhoneToolOutcome(receipt, claimsLens: true, spokenReceipt: receipt)

        case "continue", "reopen":
            let cleanQuery = rawTitle?.trimmingCharacters(in: .whitespacesAndNewlines)
            let resolvedId: String?
            if let q = cleanQuery, !q.isEmpty {
                guard let match = resolveAppendTarget(q) else {
                    return PhoneToolOutcome("error: no saved QuickNote matched to continue.", claimsLens: false)
                }
                switch match {
                case .openVoice(let i), .savedVoice(let i): resolvedId = stored.voice[i].id
                case .savedText(let i): resolvedId = stored.text[i].id
                }
            } else if let v = viewedNote {
                resolvedId = v.id
            } else if let match = resolveAppendTarget("last") {
                switch match {
                case .openVoice(let i), .savedVoice(let i): resolvedId = stored.voice[i].id
                case .savedText(let i): resolvedId = stored.text[i].id
                }
            } else {
                resolvedId = retained.first?.id
            }
            guard let id = resolvedId else {
                return PhoneToolOutcome("error: no saved QuickNote matched to continue.", claimsLens: false)
            }
            dismissConversation()
            let receipt = resumeSavedNote(id, hold: false)
            menu?.openByVoice("QuickNotes")
            hud.receipt(receipt)
            return PhoneToolOutcome(receipt, claimsLens: true, spokenReceipt: receipt)

        case "pause":
            let receipt = pause()
            return PhoneToolOutcome(receipt, claimsLens: false)

        case "resume":
            let receipt = resume()
            return PhoneToolOutcome(receipt, claimsLens: false)

        case "stop":
            dismissConversation()
            let receipt: String? = await withCheckedContinuation { cont in
                stop { result in
                    cont.resume(returning: result)
                }
            }
            guard let receipt else { return PhoneToolOutcome("QuickNote save cancelled.") }
            menu?.openByVoice("QuickNotes")
            hud.receipt(receipt)
            return PhoneToolOutcome(receipt, claimsLens: true, spokenReceipt: receipt)

        case "summarize_last":
            let receipt: String = await withCheckedContinuation { cont in
                summarizeLast { result in
                    cont.resume(returning: result)
                }
            }
            return PhoneToolOutcome(receipt, claimsLens: false)

        default:
            return PhoneToolOutcome(
                "error: action must be one of start, pause, resume, stop, or summarize_last.",
                claimsLens: false
            )
        }
    }

    private func search(_ query: String) -> String {
        let q = query.lowercased()
        let matches = activeText.filter { $0.text.lowercased().contains(q) }.prefix(5)
        guard !matches.isEmpty else { return "No matching QuickNotes." }
        let snippets = matches.map { String($0.text.replacingOccurrences(of: "\n", with: " ").prefix(72)) }
        return "\(snippets.count) \(snippets.count == 1 ? "note" : "notes"): " + snippets.joined(separator: " · ")
    }

    private func deleteLatestText() -> String {
        guard !active else { return "Finish the open QuickNote before removing a saved note." }
        let texts = activeText
        let newestRecordingOrPage = retained.first
        guard let latest = texts.first, let i = stored.text.firstIndex(where: { $0.id == latest.id }) else {
            return newestRecordingOrPage == nil ? "There is no active QuickNote to remove."
                : "Choose the recording or page to remove in Notes on your iPhone."
        }
        // Legacy ISO timestamps can tie after relaunch. Never break a tie by
        // ID for a destructive voice command or skip a newer recording/page.
        if let other = newestRecordingOrPage, other.updated >= latest.updated {
            return "The latest item may be a recording or page. Choose the note to remove on your iPhone."
        }
        if texts.dropFirst().first?.updated == latest.updated {
            return "Several notes share that time. Choose the note to remove on your iPhone."
        }
        let now = Date()
        stored.text[i].deleted = true
        stored.text[i].deletedAt = now
        stored.text[i].updated = now
        persist(notify: false)
        guard !saveFailed else {
            stored.text[i] = latest
            return "Could not remove the last QuickNote."
        }
        lastDeletedTextId = latest.id
        onStoreChange?()
        publishPanel?()
        return "Removed the last QuickNote. Say restore last note to undo."
    }

    private func restoreText() -> String {
        guard let id = lastDeletedTextId else { return "There is no QuickNote deletion to restore in this session." }
        guard let i = stored.text.firstIndex(where: { $0.id == id && ($0.deleted || $0.deletedAt != nil) }) else {
            return "The deleted QuickNote is no longer available to restore."
        }
        let before = stored.text[i]
        stored.text[i].deleted = false
        stored.text[i].deletedAt = nil
        stored.text[i].updated = Date()
        persist(notify: false)
        guard !saveFailed else {
            stored.text[i] = before
            return "Could not restore the last QuickNote."
        }
        lastDeletedTextId = nil
        onStoreChange?()
        publishPanel?()
        return "Restored the last QuickNote."
    }
}

// MARK: - Reading older saved notes

// Synthesized Decodable ignores default values: a note saved before
// keyPoints, todos or deleted existed would fail the whole file. Fields that
// came later are read as optional here.
extension QuickNotes.VoiceNote {
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        title = try c.decodeIfPresent(String.self, forKey: .title) ?? ""
        state = try c.decodeIfPresent(String.self, forKey: .state) ?? "saved"
        created = try c.decode(Date.self, forKey: .created)
        updated = try c.decodeIfPresent(Date.self, forKey: .updated) ?? created
        paragraphs = try c.decodeIfPresent([String].self, forKey: .paragraphs) ?? []
        summary = try c.decodeIfPresent(String.self, forKey: .summary)
        keyPoints = try c.decodeIfPresent([String].self, forKey: .keyPoints) ?? []
        todos = try c.decodeIfPresent([String].self, forKey: .todos) ?? []
        cues = try c.decodeIfPresent([String].self, forKey: .cues)
        page = try c.decodeIfPresent(Bool.self, forKey: .page)
        typed = try c.decodeIfPresent(String.self, forKey: .typed)
        handwriting = try c.decodeIfPresent(String.self, forKey: .handwriting)
        paperTemplate = try c.decodeIfPresent(String.self, forKey: .paperTemplate)
        summaryStale = try c.decodeIfPresent(Bool.self, forKey: .summaryStale)
        audioFiles = try c.decodeIfPresent([String].self, forKey: .audioFiles)
        deletedAt = try c.decodeIfPresent(Date.self, forKey: .deletedAt)
        needsOCR = try c.decodeIfPresent(Bool.self, forKey: .needsOCR)
        resumedTextID = try c.decodeIfPresent(String.self, forKey: .resumedTextID)
        resumedParagraphCount = try c.decodeIfPresent(Int.self, forKey: .resumedParagraphCount)
    }
}

extension QuickNotes.TextNote {
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        text = try c.decodeIfPresent(String.self, forKey: .text) ?? ""
        created = try c.decode(Date.self, forKey: .created)
        updated = try c.decodeIfPresent(Date.self, forKey: .updated) ?? created
        deleted = try c.decodeIfPresent(Bool.self, forKey: .deleted) ?? false
        summary = try c.decodeIfPresent(String.self, forKey: .summary)
        deletedAt = try c.decodeIfPresent(Date.self, forKey: .deletedAt)
    }
}

// MARK: - Insights on the Mac (note_insights.py, commitments.py)

extension QuickNotes {
    static let noteNoun = #"(?:voice note|quick ?note|note)"#
    static let summarizeRe = try! NSRegularExpression(pattern: #"^(?:re)?summari[sz]e the last "# + noteNoun + #"(?:,? with claude)?$|^resummari[sz]e with claude$"#, options: [.caseInsensitive])
    static let askRe = try! NSRegularExpression(pattern: #"^ask the (?:last )?"# + noteNoun + #"[,:]? (?<question>.+)$"#, options: [.caseInsensitive])
    static let remindersRe = try! NSRegularExpression(pattern: #"^create reminders from the last "# + noteNoun + #"$"#, options: [.caseInsensitive])
    static let clockTitleRe = try! NSRegularExpression(pattern: #"^(?:Note|Page) \d{2}:\d{2}$"#)

    static let insightsSystem = """
        You distill the transcript of a recorded conversation, meeting, speech or dictated note, or a page from the person's own notebook. Reply in EXACTLY this plain-text shape, with these four headers:
        TITLE:
        2 to 6 words naming what it is about
        OVERVIEW:
        2 to 5 sentences capturing what was said, discussed and decided.
        KEY POINTS:
        - one point per line, 1 to 8 lines
        NEXT STEPS:
        - one actionable task per line, at most 8 lines; write '- none' if the transcript contains no tasks
        No markdown emphasis, no extra sections, no commentary, no preamble.
        """
    static let askSystem = "You answer one question about a recorded note. Use ONLY the note content provided. If the answer is not in it, say the note does not cover that. Answer in under 60 words of plain text."
    static let commitmentSystem = """
        You read a recorded or written note and list the tasks the speaker/author said THEY will do, need to do, must do, or asked to be reminded of.
        Use surrounding sentences in the note to resolve pronouns ("there", "him", "that"), locations, people, preparation details, and dates/times.
        Reply with one block per task, in exactly this shape and nothing else:
        TASK: specific actionable title (3 to 15 words) naming what, where, or who from context
        DETAILS: 1 concise line of helpful context from surrounding sentences (address, items to bring, person, details), or NONE
        QUOTE: the exact sentence from the note where the task was stated
        WHEN: exact due date and time as YYYY-MM-DD HH:MM (24-hour clock); YYYY-MM-DD only when a day/date was stated with no clock time; NONE when neither date nor time was stated
        Never invent a task. Do not list opinions, facts, ideas, or things other people will do. If there are no tasks for the speaker, reply with the single word NONE.
        Work WHEN out from the note's words and surrounding sentences, counting from the recording moment below: if a clock time like "at 10:00" or "at 10" is given without a day, use that exact HH:MM on the recording day if still ahead of the recording time, otherwise the next day at that exact HH:MM (never substitute 09:00 for an explicit clock time); "tomorrow" is the day after the recording; a bare hour from 1 to 6 without AM means 13:00 to 18:00.
        """

    /// A notebook page is the person's own writing: imperative to-dos written
    /// on the page count as commitments even without an explicit "I will".
    static let pageCommitmentNote = """

        This is a page the person wrote in their own notebook, not a recording. A task written as a to-do or as an \
        instruction to themselves ("Send Liam the slide deck", "Book design review room") is a task they will do. \
        QUOTE is copied exactly from the page.
        """

    /// The commitment instructions with the note's recording moment, so a
    /// day said in the note counts from then, not from today.
    static func commitmentInstructions(recorded: Date) -> String {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "EEEE, yyyy-MM-dd HH:mm"
        return commitmentSystem + "\nThe note was recorded on \(f.string(from: recorded)), local time."
    }

    private func transcript(_ n: VoiceNote) -> String { n.paragraphs.filter { !$0.isEmpty }.joined(separator: "\n") }

    /// A note saved while no model answered (no internet, Mac asleep) gets
    /// its summary and title as soon as one does. Brain runs this every ten
    /// minutes and soon after launch.
    func retryPendingInsights() {
        guard autoSummaryEnabled, insightsAvailable else { return }
        let pending = retained.filter {
            !isEditingPage($0.id)
                && ($0.page != true || (!PageStore.hasPendingDraft($0.id) && $0.needsOCR != true))
                && ($0.summary == nil || $0.summaryStale == true)
                && !transcript($0).isEmpty
                && !summaryRuns.isRunning($0.id)
                && !insightsGaveUp.contains($0.id)
        }.prefix(3)
        for n in pending {
            summarize(n.id) { receipt in Log.add("pending summary: \(receipt)") }
        }
        let pendingTexts = activeText.filter {
            $0.summary == nil
                && Self.words($0.text).count >= Self.textNoteSummaryMinWords
                && !summaryRuns.isRunning($0.id)
                && !insightsGaveUp.contains($0.id)
        }.prefix(2)
        for t in pendingTexts {
            summarizeTextNote(t.id)
        }
    }

    func summarizeTextNote(_ id: String) {
        guard let link = macLink, link.configured else { return }
        guard let t = stored.text.first(where: { $0.id == id && !$0.deleted && $0.deletedAt == nil }) else { return }
        let body = t.text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !body.isEmpty, summaryRuns.begin(id) else { return }
        insightsChanged(id)
        link.complete(instructions: Self.insightsSystem, text: "QUICK TEXT NOTE:\n\(body)") { [weak self] result in
            guard let self else { return }
            let rerun = self.summaryRuns.finish(id)
            defer {
                self.insightsChanged(id)
                if rerun { self.summarizeTextNote(id) }
            }
            guard case .success(let raw) = result,
                  let parsed = Self.parseInsights(raw),
                  let i = self.stored.text.firstIndex(where: { $0.id == id && !$0.deleted && $0.deletedAt == nil }) else {
                if case .success = result { self.insightsGaveUp.insert(id) }
                return
            }
            guard self.stored.text[i].text.trimmingCharacters(in: .whitespacesAndNewlines) == body else { return }
            self.stored.text[i].summary = parsed.summary
            self.persist()
        }
    }

    func summarizeLast(_ completion: @escaping (String) -> Void) {
        guard let latest = retained.first else { completion("There is no retained note to summarize."); return }
        summarize(latest.id, completion)
    }

    /// note_insights.summarize, via OnPhoneAI (Gemini / Claude) or the Mac.
    func summarize(_ id: String, _ completion: @escaping (String) -> Void) {
        guard let link = macLink, link.configured else { completion("Summaries need Gemini, Claude, or the Mac, and none is set up on this phone."); return }
        guard let n = stored.voice.first(where: { $0.id == id && $0.deletedAt == nil }) else { completion("That note no longer exists."); return }
        let title = n.title.isEmpty ? "Untitled" : n.title
        let text = transcript(n)
        guard !text.isEmpty else { completion("“\(title)” has no transcript to summarize."); return }
        // One run per note; a request meanwhile (newer words) reruns once after it.
        guard summaryRuns.begin(id) else { completion("“\(title)” is already being summarized. One moment."); return }
        insightProblems[id] = nil
        insightsChanged(id)
        let material = n.page == true ? "NOTEBOOK PAGE (written by hand and typed, not a recording):\n\(text)" : "TRANSCRIPT:\n\(text)"
        link.complete(instructions: Self.insightsSystem, text: material) { [weak self] result in
            guard let self else { return }
            let rerun = self.summaryRuns.finish(id)
            defer {
                self.insightsChanged(id)
                if rerun && self.autoSummaryEnabled { self.summarize(id) { receipt in Log.add("summary rerun: \(receipt)") } }
            }
            let raw: String
            switch result {
            case .success(let r): raw = r
            case .failure(let f):
                self.insightProblems[id] = MacLink.explain(f)
                completion(MacLink.explain(f))
                return
            }
            guard let parsed = Self.parseInsights(raw), let i = self.stored.voice.firstIndex(where: { $0.id == id && $0.deletedAt == nil }) else {
                self.insightsGaveUp.insert(id)
                self.insightProblems[id] = "The summarizer returned an unusable answer. Tap Re-summarize to retry."
                completion("The summarizer returned an unusable answer. Say: summarize the last note, to retry.")
                return
            }
            guard self.transcript(self.stored.voice[i]) == text, self.stored.voice[i].state == n.state else {
                completion("The note changed while it was being summarized.")
                return
            }
            self.stored.voice[i].summary = parsed.summary
            self.stored.voice[i].keyPoints = parsed.keyPoints
            self.stored.voice[i].todos = parsed.todos
            // Newer words are on their way: still stale until that run lands.
            // Never overwrite `updated` when an async summary completes — otherwise a
            // slow summary on an older note jumps ahead of a newer note in `retained`.
            self.stored.voice[i].summaryStale = rerun ? true : nil
            var shown = self.stored.voice[i].title
            if !parsed.title.isEmpty, Grammar.match(Self.clockTitleRe, shown) != nil {
                // A tapped start is titled by the clock until there is something better.
                self.stored.voice[i].title = parsed.title
                shown = parsed.title
            }
            self.persist()
            self.publishPanel?()
            if self.current, self.page == .list, !self.readerOpen { self.show() }
            let p = parsed.keyPoints.count, t = parsed.todos.count
            completion("Summarized “\(shown)”: \(p) key point\(p == 1 ? "" : "s"), \(t) todo\(t == 1 ? "" : "s"). Open QuickNotes to read it.")
        }
    }

    /// note_insights.ask_last
    func askLast(_ question: String, _ completion: @escaping (String) -> Void) {
        guard let n = retained.first else { completion("There is no retained note to ask about."); return }
        guard let link = macLink, link.configured else { completion("Asking a note needs Gemini, Claude, or the Mac, and none is set up on this phone."); return }
        let cleaned = question.split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
        guard !cleaned.isEmpty else { completion("Say the question after: ask the last note."); return }
        let title = n.title.isEmpty ? "Untitled" : n.title
        let text = transcript(n)
        guard !text.isEmpty else { completion("“\(title)” has no transcript to ask about."); return }
        var parts = ["NOTE TITLE: \(title)"]
        if let s = n.summary { parts.append("SUMMARY: \(s)") }
        if !n.keyPoints.isEmpty { parts.append("KEY POINTS: " + n.keyPoints.joined(separator: " · ")) }
        parts.append(text.count > 18_000 ? "TRANSCRIPT (earlier content omitted):\n" + String(text.suffix(18_000)) : "TRANSCRIPT:\n\(text)")
        link.complete(instructions: Self.askSystem, text: parts.joined(separator: "\n\n") + "\n\nQUESTION: \(cleaned)") { result in
            switch result {
            case .success(let a): completion(a.split(whereSeparator: { $0.isWhitespace }).joined(separator: " "))
            case .failure(let f): completion(MacLink.explain(f))
            }
        }
    }

    struct Insights { let summary: String; let keyPoints: [String]; let todos: [String]; let title: String }

    /// note_insights.parse_insights: tolerant of decorated headers.
    static func parseInsights(_ raw: String) -> Insights? {
        let headers: [(String, String)] = [("title", "title"), ("summary", "summary"), ("overview", "summary"),
                                           ("key points", "key points"), ("todos", "todos"), ("next steps", "todos")]
        var sections: [String: [String]] = ["title": [], "summary": [], "key points": [], "todos": []]
        var current: String?
        for line in raw.components(separatedBy: .newlines) {
            let text = line.trimmingCharacters(in: .whitespaces)
            let undecorated = text.replacingOccurrences(of: #"^[*_#\s]+"#, with: "", options: .regularExpression)
            let lowered = undecorated.lowercased()
            var section: String?
            var remainder = ""
            for (candidate, target) in headers where lowered.hasPrefix(candidate) {
                let tail = String(undecorated.dropFirst(candidate.count))
                if tail.range(of: #"^[*_#:\s]*$"#, options: .regularExpression) != nil { section = target; break }
                if let r = tail.range(of: #"^[*_\s]*:[*_\s]*"#, options: .regularExpression) {
                    section = target
                    remainder = String(tail[r.upperBound...]).trimmingCharacters(in: .whitespaces)
                    break
                }
            }
            if let section {
                current = section
                if !remainder.isEmpty { sections[section, default: []].append(remainder) }
                continue
            }
            if let current, !text.isEmpty { sections[current, default: []].append(text) }
        }
        let summary = (sections["summary"] ?? []).joined(separator: " ").split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
        guard !summary.isEmpty else { return nil }
        func bullets(_ lines: [String]) -> [String] {
            Array(lines.map { $0.replacingOccurrences(of: #"^[-•*\d.)\s]+"#, with: "", options: .regularExpression).trimmingCharacters(in: .whitespaces) }
                .filter { !$0.isEmpty && !["none", "none."].contains($0.lowercased()) }
                .map { String($0.prefix(500)) }
                .prefix(12))
        }
        var title = (sections["title"] ?? []).joined(separator: " ").split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
        title = title.trimmingCharacters(in: CharacterSet(charactersIn: "\"'“”‘’*_#")).trimmingCharacters(in: .whitespaces)
        while let l = title.last, ".:;,!".contains(l) { title.removeLast() }
        if title.count > 80 {
            let head = String(title.prefix(80))
            title = head.contains(" ") ? String(head[..<head.lastIndex(of: " ")!]) : head
        }
        return Insights(summary: String(summary.prefix(4000)), keyPoints: bullets(sections["key points"] ?? []),
                        todos: bullets(sections["todos"] ?? []), title: title)
    }

    // MARK: Commitments → reminders (commitments.py, create_reminders_for)

    struct Commitment {
        let task: String
        let quote: String
        let day: String?
        var when: String? = nil
        /// Surrounding multi-sentence window around `quote` so dates, times,
        /// places, and people stated in adjacent sentences are preserved.
        var context: String = ""
        /// Optional concise context note saved into `EKReminder.notes`.
        var details: String? = nil
    }

    private static let abbreviationTailRe = try! NSRegularExpression(
        pattern: #"(?:^|\s)(?:dr|mr|mrs|ms|prof|sr|jr|st|ave|blvd|rd|no|vs|etc|e\.g|i\.e|a\.m|p\.m)\.$"#,
        options: [.caseInsensitive]
    )

    private static func splitSentences(_ transcript: String) -> [String] {
        var out: [String] = []
        for line in transcript.components(separatedBy: .newlines) {
            let trimmedLine = line.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmedLine.isEmpty else { continue }
            let rawParts = trimmedLine
                .replacingOccurrences(of: #"(?<=[.!?])\s+"#, with: "\u{1}", options: .regularExpression)
                .components(separatedBy: "\u{1}")
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty }
            var merged: [String] = []
            for part in rawParts {
                if let prev = merged.last,
                   abbreviationTailRe.firstMatch(in: prev, range: NSRange(prev.startIndex..., in: prev)) != nil {
                    merged[merged.count - 1] = prev + " " + part
                } else {
                    merged.append(part)
                }
            }
            out.append(contentsOf: merged)
        }
        return out
    }

    /// The transcript sentence holding these words, else the words.
    static func sentence(containing quoteWords: [String], in transcript: String) -> String {
        let needle = " " + quoteWords.joined(separator: " ") + " "
        let parts = splitSentences(transcript)
        return parts.first { (" " + words($0).joined(separator: " ") + " ").contains(needle) }
            ?? quoteWords.joined(separator: " ")
    }

    /// Multi-sentence context window (`[i - radius ... i + radius]`) around the quote
    /// so dates, times, and details spoken in adjacent sentences stay attached.
    static func contextWindow(containing quoteWords: [String], in transcript: String, radius: Int = 1) -> String {
        let needle = " " + quoteWords.joined(separator: " ") + " "
        let parts = splitSentences(transcript)
        guard let idx = parts.firstIndex(where: { (" " + words($0).joined(separator: " ") + " ").contains(needle) }) else {
            return quoteWords.joined(separator: " ")
        }
        let lo = max(0, idx - max(0, radius))
        let hi = min(parts.count - 1, idx + max(0, radius))
        return parts[lo...hi].joined(separator: " ")
    }

    static let cue = try! NSRegularExpression(pattern: #"\b(?:i need to|i will|i'll|i have to|i must|i'm going to|i am going to|i'm gonna|i've got to|i have got to|i gotta|i've gotta|remind me|don't forget|do not forget|we need to)\b"#)
    static let dayRe = try! NSRegularExpression(pattern: #"\b(today|tonight|tomorrow|monday|tuesday|wednesday|thursday|friday|saturday|sunday)\b"#)
    static let wordRe = try! NSRegularExpression(pattern: #"[a-z0-9]+(?:'[a-z]+)?"#)
    static let filler: Set<String> = ["a", "an", "the", "to", "of", "and", "for", "my", "on", "in", "at", "with",
                                       "up", "it", "i", "we", "me", "our", "that", "this", "so", "then", "also"]

    /// commitments._words: lowercase words, apostrophes kept.
    static func words(_ text: String) -> [String] {
        let t = text.lowercased().replacingOccurrences(of: "’", with: "'").replacingOccurrences(of: "‘", with: "'")
        return wordRe.matches(in: t, range: NSRange(t.startIndex..., in: t)).compactMap { Range($0.range, in: t).map { String(t[$0]) } }
    }

    static func content(_ text: String) -> Set<String> {
        Set(words(text).filter { !filler.contains($0) }.map { $0.count > 5 ? String($0.prefix(5)) : $0 })
    }

    struct ProposedCommitment {
        let task: String
        let quote: String
        let when: String?
        let details: String?
    }

    /// commitments.parse_blocks: TASK / DETAILS / QUOTE / WHEN blocks, tolerant of decoration.
    static func parseBlocks(_ raw: String) -> [ProposedCommitment] {
        let header = try! NSRegularExpression(
            pattern: #"^[\s>*_#\-•\d.)]*(task|details|quote|when)\s*[*_]*\s*:\s*[*_]*\s*(.*)$"#,
            options: [.caseInsensitive]
        )
        var out: [ProposedCommitment] = []
        var task: String?
        var details: String?
        var quote: String?
        var when: String?
        var current: String?
        func flush() {
            if let t = task, let q = quote, !t.isEmpty, !q.isEmpty {
                out.append(ProposedCommitment(task: t, quote: q, when: when, details: details))
            }
            task = nil; details = nil; quote = nil; when = nil; current = nil
        }
        for line in raw.components(separatedBy: .newlines) {
            if let m = header.firstMatch(in: line, range: NSRange(line.startIndex..., in: line)),
               let f = Range(m.range(at: 1), in: line), let v = Range(m.range(at: 2), in: line) {
                let value = String(line[v]).trimmingCharacters(in: .whitespaces)
                    .trimmingCharacters(in: CharacterSet(charactersIn: "\"“”")).trimmingCharacters(in: .whitespaces)
                switch line[f].lowercased() {
                case "task": flush(); task = value; current = "task"
                case "details": details = value; current = "details"
                case "quote": quote = value; current = "quote"
                default: when = value.trimmingCharacters(in: CharacterSet(charactersIn: "*_ ")); current = "when"
                }
                continue
            }
            let text = line.trimmingCharacters(in: .whitespaces)
            if text.isEmpty { continue }
            switch current {
            case "quote": if let q = quote { quote = q + " " + text }
            case "task": if let t = task { task = t + " " + text }
            case "details": if let d = details { details = d + " " + text }
            default: break
            }
        }
        flush()
        return out
    }

    /// commitments.keep_backed_commitments: only what the note actually says,
    /// while grounding titles and details against the surrounding multi-sentence window.
    static func keepBacked(_ proposed: [ProposedCommitment], transcript: String, page: Bool = false) -> [Commitment] {
        let haystack = " " + words(transcript).joined(separator: " ") + " "
        let transcriptStems = content(transcript)
        var kept: [Commitment] = []
        var seenQuotes = Set<String>()
        for block in proposed {
            let collapsed = block.quote.split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
            let sentences = Self.splitSentences(collapsed)
            guard let sentence = (page ? sentences.first : sentences.first(where: { s in
                let w = words(s).joined(separator: " ")
                return cue.firstMatch(in: w, range: NSRange(w.startIndex..., in: w)) != nil
            }))?.trimmingCharacters(in: .whitespaces) else { continue }
            let quoteWords = words(sentence)
            guard quoteWords.count >= 3, haystack.contains(" " + quoteWords.joined(separator: " ") + " ") else { continue }
            var task = block.task.split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
                .trimmingCharacters(in: CharacterSet(charactersIn: " \"“”'.,;:!-–—"))
            task = task.replacingOccurrences(of: #"^(?:to|please)\s+"#, with: "", options: [.regularExpression, .caseInsensitive])
            if task.count > 160 {
                let head = String(task.prefix(160))
                task = head.contains(" ") ? String(head[..<head.lastIndex(of: " ")!]) : head
            }
            task = task.prefix(1).uppercased() + task.dropFirst()
            let taskStems = content(task)
            guard !taskStems.isEmpty else { continue }

            let window = Self.contextWindow(containing: quoteWords, in: transcript, radius: 2)
            let groundingPool = content(sentence).union(content(window))
            guard Double(taskStems.intersection(groundingPool).count) / Double(taskStems.count) >= 0.55 else { continue }

            let normalized = quoteWords.joined(separator: " ")
            guard !seenQuotes.contains(normalized) else { continue }
            if kept.contains(where: { other in
                let o = content(other.task)
                return Double(taskStems.intersection(o).count) / Double(max(1, taskStems.union(o).count)) >= 0.65
            }) { continue }
            seenQuotes.insert(normalized)

            let context = Self.contextWindow(containing: quoteWords, in: transcript, radius: 2)
            let sentencePlusContext = (sentence + " " + context).lowercased()
            let day = dayRe.firstMatch(in: sentencePlusContext, range: NSRange(sentencePlusContext.startIndex..., in: sentencePlusContext))
                .flatMap { Range($0.range(at: 1), in: sentencePlusContext) }
                .map { sentencePlusContext[$0] == "tonight" ? "today" : String(sentencePlusContext[$0]) }

            var cleanDetails: String?
            if let rawDetails = block.details?.split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
                .trimmingCharacters(in: CharacterSet(charactersIn: " \"“”'.,;:!-–—")),
               !rawDetails.isEmpty,
               !["none", "n/a", "nil"].contains(rawDetails.lowercased()),
               rawDetails.caseInsensitiveCompare(task) != .orderedSame {
                let detailStems = content(rawDetails)
                if !detailStems.isEmpty, !detailStems.intersection(transcriptStems).isEmpty {
                    let firstUpper = rawDetails.prefix(1).uppercased() + rawDetails.dropFirst()
                    cleanDetails = String(firstUpper.prefix(280))
                }
            }

            kept.append(Commitment(task: task, quote: sentence, day: day, when: block.when, context: context, details: cleanDetails))
            if kept.count == 8 { break }
        }
        return kept
    }

    /// note_insights._due_date: 09:00 on the day said, else the note's day;
    /// a 09:00 already gone moves to the next 09:00 ahead.
    static func dueDate(_ day: String?, noteDay: Date, now: Date) -> Date {
        let cal = Calendar.current
        var base = cal.startOfDay(for: noteDay)
        let weekdays = ["monday": 2, "tuesday": 3, "wednesday": 4, "thursday": 5, "friday": 6, "saturday": 7, "sunday": 1]
        if day == "tomorrow" {
            base = cal.date(byAdding: .day, value: 1, to: base)!
        } else if let d = day, let target = weekdays[d] {
            let current = cal.component(.weekday, from: base)
            base = cal.date(byAdding: .day, value: (target - current + 6) % 7 + 1, to: base)!
        }
        let nine = cal.date(bySettingHour: 9, minute: 0, second: 0, of: base)!
        if nine > now { return nine }
        var ahead = cal.date(bySettingHour: 9, minute: 0, second: 0, of: now)!
        if ahead <= now { ahead = cal.date(byAdding: .day, value: 1, to: ahead)! }
        return ahead
    }

    private static func parseFlexibleWhen(
        _ rawWhen: String,
        recorded: Date,
        now: Date,
        saidDay: Bool,
        calendar cal: Calendar
    ) -> (date: Date, hasTime: Bool)? {
        let trimmed = rawWhen.trimmingCharacters(in: .whitespacesAndNewlines)
            .trimmingCharacters(in: CharacterSet(charactersIn: "."))
        guard !trimmed.isEmpty, trimmed.lowercased() != "none" else { return nil }

        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.timeZone = cal.timeZone

        let dateTimeFormats = [
            "yyyy-MM-dd HH:mm",
            "yyyy-MM-dd HH:mm:ss",
            "yyyy-MM-dd'T'HH:mm",
            "yyyy-MM-dd'T'HH:mm:ss",
            "yyyy-MM-dd h:mm a",
            "yyyy-MM-dd h:mma",
        ]
        for fmt in dateTimeFormats {
            f.dateFormat = fmt
            if var d = f.date(from: trimmed) {
                // If no explicit day/date was spoken (e.g. "I need to go there at 10:00"
                // recorded at 16:30) and the model wrote the recording's own calendar day
                // in the past, roll forward to the next day at that EXACT HH:MM (never 09:00!).
                if !saidDay {
                    let threshold = max(recorded, now)
                    while d <= threshold {
                        d = cal.date(byAdding: .day, value: 1, to: d) ?? d.addingTimeInterval(86_400)
                    }
                }
                return (d, true)
            }
        }

        // Bare clock formats from model ("10:00", "10:00 AM", "2:30 PM")
        let clockOnlyFormats = ["HH:mm", "H:mm", "h:mm a", "h:mma", "h a"]
        for fmt in clockOnlyFormats {
            f.dateFormat = fmt
            if let parsedClock = f.date(from: trimmed) {
                let hm = cal.dateComponents([.hour, .minute], from: parsedClock)
                guard let hour = hm.hour, let minute = hm.minute else { continue }
                let threshold = max(recorded, now)
                var candidate = cal.date(bySettingHour: hour, minute: minute, second: 0, of: recorded) ?? recorded
                while candidate <= threshold {
                    candidate = cal.date(byAdding: .day, value: 1, to: candidate) ?? candidate.addingTimeInterval(86_400)
                }
                return (candidate, true)
            }
        }

        // Date-only format ("yyyy-MM-dd") ONLY when there is no trailing clock suffix
        if trimmed.count == 10 {
            f.dateFormat = "yyyy-MM-dd"
            if let d = f.date(from: trimmed) {
                return (cal.startOfDay(for: d), false)
            }
        }
        return nil
    }

    /// Resolves the due date/time of an extracted QuickNote commitment using both
    /// the model's `WHEN` and `ReminderTime.parse` over the quote + surrounding
    /// sentence window so explicit clock times like `"at 10:00"` always land at
    /// `10:00` instead of falling back to `09:00` next day.
    static func due(for c: Commitment, recorded: Date, now: Date) -> (date: Date, allDay: Bool) {
        let combined = c.quote + ". " + c.context
        let lower = combined.lowercased()
        let range = NSRange(lower.startIndex..., in: lower)
        let saidTime = ReminderTime.timeWords.firstMatch(in: lower, range: range) != nil
        let saidDay = ReminderTime.dateWords.firstMatch(in: lower, range: range) != nil
            || lower.contains("week") || lower.contains("month")
        let cal = Calendar.current
        let earliest = cal.startOfDay(for: recorded)

        if let when = c.when,
           let parsedWhen = parseFlexibleWhen(when, recorded: recorded, now: now, saidDay: saidDay, calendar: cal) {
            if parsedWhen.hasTime {
                if saidTime, parsedWhen.date >= earliest {
                    return (parsedWhen.date, false)
                }
                if saidDay, !saidTime, parsedWhen.date >= earliest {
                    return (cal.startOfDay(for: parsedWhen.date), true)
                }
            } else if parsedWhen.date >= earliest {
                // Model gave YYYY-MM-DD: if the speaker ALSO said a clock time in the sentence,
                // merge that clock time onto the date instead of dropping it!
                if saidTime,
                   let rt = ReminderTime.parse(c.quote, now: recorded, calendar: cal)
                    ?? ReminderTime.parse(c.context, now: recorded, calendar: cal),
                   rt.explicitTime {
                    let hm = cal.dateComponents([.hour, .minute], from: rt.due)
                    if let merged = cal.date(bySettingHour: hm.hour ?? 9, minute: hm.minute ?? 0, second: 0, of: parsedWhen.date) {
                        return (merged, false)
                    }
                }
                if saidDay {
                    return (cal.startOfDay(for: parsedWhen.date), true)
                }
            }
        }

        // Direct natural-language fallback (`ReminderTime.parse`) on quote, then surrounding context window!
        let reference = max(recorded, now)
        if let rt = ReminderTime.parse(c.quote, now: reference, calendar: cal)
            ?? ReminderTime.parse(c.context, now: reference, calendar: cal) {
            if rt.explicitTime {
                var resolvedDue = rt.due
                let hr = cal.component(.hour, from: resolvedDue)
                let hasExplicitEvening = lower.range(
                    of: #"\b(?:pm|p\.m\.|tonight|evening|night)\b"#,
                    options: [.regularExpression]
                ) != nil
                let hasColonMorningHour = lower.range(
                    of: #"\b(?:0?[7-9]|1[01]):[0-5]\d\b"#,
                    options: [.regularExpression]
                ) != nil
                if (19...23).contains(hr), !saidDay, hasColonMorningHour, !hasExplicitEvening,
                   let nextDayMorning = cal.date(byAdding: .day, value: 1, to: resolvedDue)
                    .flatMap({ cal.date(bySettingHour: hr - 12, minute: cal.component(.minute, from: resolvedDue), second: 0, of: $0) }) {
                    resolvedDue = nextDayMorning
                }
                return (resolvedDue, false)
            }
            if saidDay {
                return (cal.startOfDay(for: rt.due), true)
            }
        }

        if c.day != nil {
            return (cal.startOfDay(for: dueDate(c.day, noteDay: recorded, now: now)), true)
        }
        return (dueDate(nil, noteDay: recorded, now: now), false)
    }

    static func dueLabel(_ due: (date: Date, allDay: Bool)) -> String {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = due.allDay ? "EEE MMM d" : "EEE MMM d, h:mm a"
        return f.string(from: due.date) + (due.allDay ? " (all day)" : "")
    }

    static func shortDueLabel(_ due: (date: Date, allDay: Bool)) -> String {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = due.allDay ? "EEE MMM d" : "EEE h:mm a"
        return f.string(from: due.date)
    }

    /// Reminders found in a note, not added yet.
    struct ReminderOffer {
        let noteId: String
        let title: String
        var items: [Reminders.BatchItem]
        /// Found again but already in Reminders.
        let already: Int
    }

    /// Extracts commitments from a Voice Note, Notebook Page, or Quick Text Note;
    /// items already created in Reminders are skipped.
    func proposeReminders(_ id: String, _ completion: @escaping (ReminderOffer?, String) -> Void) {
        guard let reminders else { completion(nil, "Reminders are unavailable on this phone."); return }
        guard let link = macLink, link.configured else {
            completion(nil, "Finding reminders in a note needs Gemini, Claude, or the Mac, and none is set up on this phone.")
            return
        }
        let title: String
        let text: String
        let createdAt: Date
        let isWrittenPage: Bool
        if let n = stored.voice.first(where: { $0.id == id && $0.deletedAt == nil }) {
            title = n.title.isEmpty ? "Untitled" : n.title
            text = transcript(n)
            createdAt = n.created
            isWrittenPage = (n.page == true)
        } else if let t = stored.text.first(where: { $0.id == id && !$0.deleted && $0.deletedAt == nil }) {
            let collapsed = t.text.split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
            title = collapsed.isEmpty ? "QuickNote" : String(collapsed.prefix(36))
            text = t.text.trimmingCharacters(in: .whitespacesAndNewlines)
            createdAt = t.created
            isWrittenPage = true
        } else {
            completion(nil, "That note no longer exists.")
            return
        }
        guard !text.isEmpty else { completion(nil, "“\(title)” has no transcript."); return }
        let instructions = Self.commitmentInstructions(recorded: createdAt) + (isWrittenPage ? Self.pageCommitmentNote : "")
        link.complete(instructions: instructions, text: text) { result in
            let raw: String
            switch result {
            case .success(let r): raw = r
            case .failure(let f): completion(nil, MacLink.explain(f)); return
            }
            let none = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased().trimmingCharacters(in: CharacterSet(charactersIn: ".")) == "none"
            let proposed = none ? [] : Self.parseBlocks(raw)
            let found = Self.keepBacked(proposed, transcript: text, page: isWrittenPage)
            Log.add("commitments: \(proposed.count) proposed, \(found.count) kept")
            guard !found.isEmpty else { completion(nil, "“\(title)” has no reminders: I add only what you said you will do."); return }
            var already = 0
            var items: [Reminders.BatchItem] = []
            for c in found {
                let key = String(ConfirmGate.sha256(Self.words(c.quote).joined(separator: " ")).prefix(20))
                let origin = "voice_note.commitment:\(id):\(key)"
                if reminders.isCreated(origin: origin) { already += 1; continue }
                let due = Self.due(for: c, recorded: createdAt, now: Date())
                Log.add("commitment due: when=\(c.when ?? "-") → \(Self.dueLabel(due))")
                items.append(Reminders.BatchItem(
                    title: c.task,
                    due: due.date,
                    origin: origin,
                    allDay: due.allDay,
                    notes: c.details
                ))
            }
            guard !items.isEmpty else {
                completion(nil, "The reminder\(already == 1 ? "" : "s") from “\(title)” \(already == 1 ? "is" : "are") already in Reminders.")
                return
            }
            completion(ReminderOffer(noteId: id, title: title, items: items, already: already), "")
        }
    }

    /// Add what the wearer accepted (selected items on the glasses' checklist, or
    /// Add in JOAT Brain's Notes tab): that selection is the confirmation.
    func addReminders(_ offer: ReminderOffer, _ completion: @escaping (String) -> Void) {
        addReviewedReminders(offer) { message, _ in completion(message) }
    }

    func addReviewedReminders(_ offer: ReminderOffer, _ completion: @escaping (String, Bool) -> Void) {
        guard let reminders else { completion("Reminders are unavailable on this phone.", false); return }
        let title = offer.title
        reminders.createBatch(offer.items, label: title, confirmed: true) { r in
            if let refused = r.refused { completion(refused, false); return }
            if r.declined { completion("Reminders cancelled.", false); return }
            let total = offer.items.count
            var summary = r.created == total
                ? "Added \(r.created) reminder\(total == 1 ? "" : "s") from “\(title)”."
                : "Added \(r.created) of \(total) reminder\(total == 1 ? "" : "s") from “\(title)”."
            if offer.already + r.already > 0 { summary += " \(offer.already + r.already) already in Reminders." }
            let complete = r.problems.isEmpty && r.created + r.already == total
            completion(([summary] + r.problems).joined(separator: " "), complete)
        }
    }

    /// Interactive selective checklist on the glasses (`QUICKNOTES · REMINDERS`):
    /// single-item offers start checked for 1-tap creation; multi-item offers
    /// start unchecked (`[ ]`) so the wearer can pick 1, 2, or `Add all (N)`.
    private func presentOffer(_ offer: ReminderOffer, _ completion: @escaping (String) -> Void) {
        leaveReview()
        if !current { menu?.claim("QUICKNOTES") }
        readerOpen = false
        readerTap = nil
        activeOffer = offer
        offerCompletion = completion
        selectedOfferIndices = offer.items.count == 1 ? [0] : []
        page = .reminderPick
        livePainted = nil
        armReminderPickerTimeout()
        sendReminderPickerPage()
    }

    private func armReminderPickerTimeout() {
        reviewTimer?.cancel()
        let timer = DispatchWorkItem { [weak self] in
            self?.finishReminderPicker(selected: nil, timedOut: true)
        }
        reviewTimer = timer
        DispatchQueue.main.asyncAfter(deadline: .now() + 90, execute: timer)
    }

    private func sendReminderPickerPage() {
        guard let offer = activeOffer else { return }
        var labels: [String] = []
        var actions: [OfferRowAction] = []

        let selectedCount = selectedOfferIndices.count
        if selectedCount > 0 {
            let commitLabel = (offer.items.count == 1 && selectedCount == 1)
                ? "✓ Add reminder"
                : "✓ Add \(selectedCount) selected"
            labels.append(commitLabel)
            actions.append(.commitSelected)
        }
        for (idx, item) in offer.items.enumerated() {
            let mark = selectedOfferIndices.contains(idx) ? "[✓]" : "[ ]"
            let whenShort = Self.shortDueLabel((item.due, item.allDay))
            labels.append("\(mark) \(whenShort) · \(item.title)")
            actions.append(.toggle(idx))
        }
        if offer.items.count > 1 && selectedCount < offer.items.count {
            labels.append("Add all (\(offer.items.count))")
            actions.append(.addAll)
        }
        labels.append("Cancel")
        actions.append(.cancel)

        offerRowActions = actions
        page = .reminderPick
        let hint = selectedCount == 0
            ? "tap: select · " + CapabilityMenu.backHint
            : "tap: choose · " + CapabilityMenu.backHint
        menu?.sendCurrent([
            "title": "QUICKNOTES · REMINDERS",
            "items": labels,
            "hint": hint,
            "selectable": true,
        ])
    }

    private func handleReminderPickerSelect(_ index: Int) {
        guard let offer = activeOffer, offerRowActions.indices.contains(index) else { return }
        armReminderPickerTimeout()
        switch offerRowActions[index] {
        case .toggle(let itemIdx):
            if selectedOfferIndices.contains(itemIdx) {
                selectedOfferIndices.remove(itemIdx)
            } else {
                selectedOfferIndices.insert(itemIdx)
            }
            sendReminderPickerPage()
        case .commitSelected:
            let chosen = offer.items.enumerated()
                .filter { selectedOfferIndices.contains($0.offset) }
                .map(\.element)
            finishReminderPicker(selected: chosen, timedOut: false)
        case .addAll:
            finishReminderPicker(selected: offer.items, timedOut: false)
        case .cancel:
            cancelReminderPicker()
        }
    }

    private func returnFromReminderPickerAfterSettle() {
        guard current, !active else { return }
        if let v = viewedNote {
            if v.isTextNote, let t = stored.text.first(where: { $0.id == v.id && !$0.deleted && $0.deletedAt == nil }) {
                openTextReader(t, traceId: v.traceId)
                return
            }
            if !v.isTextNote, let n = stored.voice.first(where: { $0.id == v.id && $0.deletedAt == nil }) {
                openVoiceReader(n, traceId: v.traceId)
                return
            }
        }
        show()
    }

    private func cancelReminderPicker() {
        finishReminderPicker(selected: [], timedOut: false)
    }

    private func finishReminderPicker(selected: [Reminders.BatchItem]?, timedOut: Bool) {
        guard let offer = activeOffer else {
            if let decide = reviewDecide {
                reviewDecide = nil
                reviewTimer?.cancel()
                reviewTimer = nil
                readerTap = nil
                decide(timedOut ? nil : false)
            }
            return
        }
        let completion = offerCompletion
        activeOffer = nil
        offerCompletion = nil
        selectedOfferIndices = []
        offerRowActions = []
        reviewTimer?.cancel()
        reviewTimer = nil
        if page == .reminderPick { page = nil }

        guard let selected else {
            completion?("Reminders were not added: the list was not answered in time.")
            returnFromReminderPickerAfterSettle()
            return
        }
        guard !selected.isEmpty else {
            completion?("Reminders not added.")
            returnFromReminderPickerAfterSettle()
            return
        }
        let subsetOffer = ReminderOffer(noteId: offer.noteId, title: offer.title, items: selected, already: offer.already)
        addReminders(subsetOffer) { [weak self] summary in
            completion?(summary)
            self?.returnFromReminderPickerAfterSettle()
        }
    }

    /// Found after a save: shown now if QuickNotes' list is on the glasses,
    /// else the next time QuickNotes opens.
    private func offerReminders(_ id: String) {
        proposeReminders(id) { [weak self] offer, why in
            guard let self else { return }
            guard let offer else { Log.add("reminders offer: \(why)"); return }
            if self.current, self.page == .list, !self.readerOpen, !self.active {
                self.presentOffer(offer) { [weak self] r in
                    guard let self else { return }
                    self.say?(r)
                    if !self.current { self.hud.receipt(r) }
                }
            } else {
                self.pendingOffer = offer
                Log.add("reminders offer kept for QuickNotes: \(offer.items.count)")
            }
        }
    }

    /// "Create reminders from the last note", or the saved note's action menu.
    func createReminders(_ id: String, _ completion: @escaping (String) -> Void) {
        proposeReminders(id) { [weak self] offer, why in
            guard let self else { return }
            guard let offer else { completion(why); return }
            self.presentOffer(offer, completion)
        }
    }

    /// The wearer left the review/picker page: cancel without creating reminders.
    func leaveReview() {
        if activeOffer != nil {
            let completion = offerCompletion
            activeOffer = nil
            offerCompletion = nil
            selectedOfferIndices = []
            offerRowActions = []
            reviewTimer?.cancel()
            reviewTimer = nil
            completion?("Reminders not added.")
        }
        if let decide = reviewDecide {
            reviewDecide = nil
            reviewTimer?.cancel()
            reviewTimer = nil
            readerTap = nil
            decide(false)
        }
    }
}

// MARK: - Notebook pages (Notebook.swift; the wearer, 2026-11-09)

extension QuickNotes {
    static func pageClockTitle(_ date: Date = Date()) -> String {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "'Page' HH:mm"
        return f.string(from: date)
    }

    @discardableResult
    func renameNote(_ id: String, to title: String) -> Bool {
        let cleaned = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleaned.isEmpty, let i = stored.voice.firstIndex(where: { $0.id == id && $0.deletedAt == nil }) else { return false }
        let capped = String(cleaned.prefix(120))
        guard stored.voice[i].title != capped else { return true }
        let previous = stored.voice[i]
        stored.voice[i].title = capped
        stored.voice[i].updated = Date()
        persist(notify: false)
        guard !saveFailed else { stored.voice[i] = previous; return false }
        onStoreChange?()
        publishPanel?()
        return true
    }

    func renameNote(_ id: String, title: String) {
        renameNote(id, to: title)
    }

    @discardableResult
    func createBlankPage(paperTemplate: String = "ruled") -> String {
        let now = Date()
        let id = UUID().uuidString.lowercased()
        stored.voice.append(VoiceNote(
            id: id,
            title: Self.pageClockTitle(now),
            state: "saved",
            created: now,
            updated: now,
            paragraphs: [],
            page: true,
            typed: "",
            handwriting: nil,
            paperTemplate: paperTemplate
        ))
        persist()
        publishPanel?()
        Log.add("notebook: created blank page \(id.prefix(6)) (\(paperTemplate))")
        return id
    }

    @discardableResult
    func ensureBlankPage(id: String, paperTemplate: String = "ruled") -> String {
        if stored.voice.contains(where: { $0.id == id }) { return id }
        let now = Date()
        stored.voice.append(VoiceNote(
            id: id,
            title: Self.pageClockTitle(now),
            state: "saved",
            created: now,
            updated: now,
            paragraphs: [],
            page: true,
            typed: "",
            handwriting: nil,
            paperTemplate: paperTemplate
        ))
        persist()
        publishPanel?()
        Log.add("notebook: ensured blank page \(id.prefix(6)) (\(paperTemplate))")
        return id
    }

    func recordAudioFile(_ fileName: String, for noteId: String) {
        let clean = fileName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !clean.isEmpty, let i = stored.voice.firstIndex(where: { $0.id == noteId }) else { return }
        var list = stored.voice[i].audioFiles ?? []
        guard !list.contains(clean) else { return }
        list.append(clean)
        stored.voice[i].audioFiles = list
        persist()
    }

    private func purgeAssociatedFiles(for voiceNote: VoiceNote) {
        if voiceNote.page == true {
            PageStore.deleteFiles(voiceNote.id)
        }
        if let explicit = voiceNote.audioFiles {
            for name in explicit {
                let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !trimmed.isEmpty else { continue }
                try? FileManager.default.removeItem(at: AudioCheck.folder.appendingPathComponent(trimmed))
            }
        }
    }

    func softDeleteNote(_ id: String) {
        let now = Date()
        var changed = false
        if let i = stored.voice.firstIndex(where: { $0.id == id && $0.state != "open" && $0.deletedAt == nil }) {
            stored.voice[i].deletedAt = now
            changed = true
        } else if let t = stored.text.firstIndex(where: { $0.id == id && !$0.deleted && $0.deletedAt == nil }) {
            stored.text[t].deleted = true
            stored.text[t].deletedAt = now
            stored.text[t].updated = now
            lastDeletedTextId = id
            changed = true
        }
        if changed {
            persist()
            publishPanel?()
            Log.add("quicknotes: soft-deleted note \(id.prefix(6))")
        }
    }

    func deleteNote(_ id: String) {
        softDeleteNote(id)
    }

    func restoreNote(_ id: String) {
        let now = Date()
        var changed = false
        if let i = stored.voice.firstIndex(where: { $0.id == id && $0.deletedAt != nil }) {
            stored.voice[i].deletedAt = nil
            stored.voice[i].updated = now
            changed = true
        } else if let t = stored.text.firstIndex(where: { $0.id == id && ($0.deleted || $0.deletedAt != nil) }) {
            stored.text[t].deleted = false
            stored.text[t].deletedAt = nil
            stored.text[t].updated = now
            if lastDeletedTextId == id { lastDeletedTextId = nil }
            changed = true
        }
        if changed {
            persist()
            publishPanel?()
            Log.add("quicknotes: restored note \(id.prefix(6))")
        }
    }

    func permanentDeleteNote(_ id: String) {
        var changed = false
        if let i = stored.voice.firstIndex(where: { $0.id == id && $0.state != "open" }) {
            let openId = currentOpenVoiceId
            let removed = stored.voice.remove(at: i)
            rebindOpenIndex(preserving: openId)
            purgeAssociatedFiles(for: removed)
            changed = true
        } else if let t = stored.text.firstIndex(where: { $0.id == id }) {
            stored.text.remove(at: t)
            if lastDeletedTextId == id { lastDeletedTextId = nil }
            changed = true
        }
        if changed {
            persist()
            publishPanel?()
            Log.add("quicknotes: permanently deleted note \(id.prefix(6))")
        }
    }

    func emptyTrash() {
        let toPurgeVoice = stored.voice.filter { $0.state != "open" && $0.deletedAt != nil }
        let hadText = stored.text.contains { $0.deletedAt != nil }
        guard !toPurgeVoice.isEmpty || hadText else { return }
        let openId = currentOpenVoiceId
        for v in toPurgeVoice {
            purgeAssociatedFiles(for: v)
        }
        stored.voice.removeAll { $0.state != "open" && $0.deletedAt != nil }
        rebindOpenIndex(preserving: openId)
        stored.text.removeAll { $0.deletedAt != nil }
        persist()
        publishPanel?()
        Log.add("quicknotes: emptied Recently Deleted trash")
    }

    func purgeExpiredTrash(now: Date = Date()) {
        let expiredVoice = stored.voice.filter { note in
            guard note.state != "open", let deletedAt = note.deletedAt else { return false }
            return now.timeIntervalSince(deletedAt) > Self.trashRetentionSeconds
        }
        let hasExpiredText = stored.text.contains { note in
            guard let deletedAt = note.deletedAt else { return false }
            return now.timeIntervalSince(deletedAt) > Self.trashRetentionSeconds
        }
        guard !expiredVoice.isEmpty || hasExpiredText else { return }
        let openId = currentOpenVoiceId
        for v in expiredVoice {
            purgeAssociatedFiles(for: v)
        }
        let expiredVoiceIds = Set(expiredVoice.map(\.id))
        stored.voice.removeAll { expiredVoiceIds.contains($0.id) }
        rebindOpenIndex(preserving: openId)
        stored.text.removeAll { note in
            guard let deletedAt = note.deletedAt else { return false }
            return now.timeIntervalSince(deletedAt) > Self.trashRetentionSeconds
        }
        persist()
        publishPanel?()
        Log.add("quicknotes: purged >30d expired trash items")
    }

    func deleteEmptyPageIfUntouched(_ id: String) {
        guard let n = stored.voice.first(where: { $0.id == id }),
              n.page == true,
              n.deletedAt == nil, !PageStore.hasPendingDraft(id),
              n.paragraphs.isEmpty,
              (n.typed ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              !PageStore.hasInk(id),
              PageStore.imageNames(id).isEmpty else { return }
        permanentDeleteNote(id)
    }

    /// A page from JOAT Brain's notebook joins the one list of notes (the
    /// wearer's choice): the glasses list and read it, OnPhoneAI summarizes it,
    /// and its next steps are offered as reminders, as after a voice note.
    /// Its text is the typed words, then the handwriting as read by vision OCR.
    /// `inkChanged`: the handwriting is read again (Notebook.read).
    @discardableResult
    func savePage(id: String?, typed: String, inkChanged: Bool, paperTemplate: String? = nil, quiet: Bool = false, artworkCleared: Bool = false) -> String {
        let now = Date()
        if let id, let i = stored.voice.firstIndex(where: { $0.id == id }) {
            guard stored.voice[i].deletedAt == nil, stored.voice[i].state == "saved" else {
                saveFailed = true
                return id
            }
            let previous = stored.voice[i]
            let previousTyped = previous.typed ?? ""
            let typedChanged = previousTyped != typed
            stored.voice[i].page = true
            stored.voice[i].typed = typed
            if let paperTemplate {
                stored.voice[i].paperTemplate = paperTemplate
            }
            if inkChanged {
                artworkRevision[id, default: 0] += 1
                stored.voice[i].needsOCR = !artworkCleared
                if artworkCleared { stored.voice[i].handwriting = "" }
            }
            // Changed ink keeps the last reading (and any prior summary stays
            // marked stale) until the page is closed and re-read.
            stored.voice[i].paragraphs = Self.pageParagraphs(typed: typed, handwriting: stored.voice[i].handwriting)
            if typedChanged || inkChanged {
                insightsGaveUp.remove(id)
                if stored.voice[i].summary != nil { stored.voice[i].summaryStale = true }
            }
            clearInsightsIfEmpty(at: i)
            if typedChanged || inkChanged { stored.voice[i].updated = now }
            persist(notify: false)
            guard !saveFailed else { stored.voice[i] = previous; return id }
            if !quiet { onStoreChange?(); publishPanel?() }
            Log.add("notebook: page \(id.prefix(6)) saved (\(typed.count) typed chars)")
            return id
        }
        let newId = id ?? UUID().uuidString.lowercased()
        stored.voice.append(VoiceNote(id: newId, title: Self.pageClockTitle(now), state: "saved",
                                      created: now, updated: now,
                                      paragraphs: Self.pageParagraphs(typed: typed, handwriting: nil),
                                      page: true, typed: typed,
                                      paperTemplate: paperTemplate ?? "ruled",
                                      needsOCR: inkChanged && !artworkCleared ? true : nil))
        persist(notify: false)
        guard !saveFailed else { stored.voice.removeLast(); return newId }
        if !quiet { onStoreChange?(); publishPanel?() }
        Log.add("notebook: page \(newId.prefix(6)) saved (\(typed.count) typed chars)")
        return newId
    }

    private func clearInsightsIfEmpty(at i: Int) {
        guard stored.voice[i].paragraphs.isEmpty else { return }
        stored.voice[i].summary = nil
        stored.voice[i].keyPoints = []
        stored.voice[i].todos = []
        stored.voice[i].summaryStale = nil
    }

    /// The handwriting as read by vision OCR ("NONE": no words on the page).
    func pageRead(_ id: String, handwriting raw: String, summarize: Bool = true, offerReminders: Bool = false) {
        guard let i = stored.voice.firstIndex(where: { $0.id == id && $0.deletedAt == nil && $0.page == true }) else { return }
        let text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        let previous = stored.voice[i]
        stored.voice[i].handwriting = text.uppercased() == "NONE" ? "" : text
        if previous.handwriting != stored.voice[i].handwriting, previous.summary != nil {
            stored.voice[i].summaryStale = true
        }
        stored.voice[i].needsOCR = false
        stored.voice[i].paragraphs = Self.pageParagraphs(typed: stored.voice[i].typed ?? "",
                                                         handwriting: stored.voice[i].handwriting)
        clearInsightsIfEmpty(at: i)
        insightsGaveUp.remove(id)
        persist(notify: false)
        guard !saveFailed else { stored.voice[i] = previous; return }
        onStoreChange?()
        publishPanel?()
        Log.add("notebook: page \(id.prefix(6)) read, \(text.count) chars")
        if summarize { pageReady(id, offerReminders: offerReminders) }
    }

    /// The summary, a title and the reminders offer, as after a voice note.
    /// `offerReminders` defaults to `false` (opt-in reminder extraction).
    func pageReady(_ id: String, offerReminders offer: Bool = false) {
        guard insightsAvailable, let n = stored.voice.first(where: { $0.id == id && $0.deletedAt == nil }) else { return }
        guard !transcript(n).isEmpty else {
            // Everything erased: no summary of words that are gone.
            if n.summary != nil, let i = stored.voice.firstIndex(where: { $0.id == id }) {
                stored.voice[i].summary = nil
                stored.voice[i].keyPoints = []
                stored.voice[i].todos = []
                stored.voice[i].summaryStale = nil
                persist()
                insightsChanged(id)
            }
            return
        }
        if n.summary == nil || n.summaryStale == true || summaryRuns.isRunning(id) {
            summarize(id) { receipt in Log.add("page summary: \(receipt)") }
        }
        if offer { offerReminders(id) }
    }

    #if DEBUG
    /// Simulator screenshots: a page's insights as a model would give them.
    func debugSetInsights(_ id: String, summary: String, keyPoints: [String], todos: [String]) {
        guard let i = stored.voice.firstIndex(where: { $0.id == id }) else { return }
        stored.voice[i].summary = summary
        stored.voice[i].keyPoints = keyPoints
        stored.voice[i].todos = todos
        stored.voice[i].summaryStale = nil
        persist()
        insightsChanged(id)
    }
    #endif

    /// One paragraph per line, typed first, then handwritten.
    nonisolated static func pageParagraphs(typed: String, handwriting: String?) -> [String] {
        (typed + "\n" + (handwriting ?? "")).components(separatedBy: .newlines)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
    }
}
