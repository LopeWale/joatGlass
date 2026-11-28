import Foundation
import EventKit

/// Reminders on the phone: create (timed, undated, or targeted to a list),
/// complete (including recurring), snooze, reschedule, rename, delete, live
/// EventKit due-card sync, the `+ New reminder` / paged `REMINDERS` glasses
/// surface, and the rail's Planner tab.
final class Reminders: ObservableObject, BrainFeature, VoiceCommand, PanelProvider {
    let name = "reminders"
    let uplinkKinds: Set<String> = ["reminder_due.ack", "reminder_due.complete"]
    let tab = "planner"
    let statusRows = 0

    let store = RemindersStore()
    weak var menu: CapabilityMenu?
    weak var prompts: Prompts?
    private let link: PluginLink
    private let hud: Hud
    private let confirm: ConfirmGate
    /// Speak through the phone's audio route (AirPods).
    var say: ((String) -> Void)?
    /// Push the Planner tab.
    var publishPanel: (() -> Void)?
    /// Ask a question; the next sentence (no wake word needed) is the answer.
    var askFollowUp: ((_ question: String, _ answer: @escaping (String) -> Void) -> Void)?
    /// Publishes an answered spoken list query onto JOAT's conversation card.
    var onListAnswered: ((_ userRequest: String, _ answer: String) -> Void)?

    @Published private(set) var openRecordsSnapshot: [ReminderRecord] = []
    var armedDueCount: Int { dues.filter { !$0.alerted }.count }

    private var pollTimer: DispatchSourceTimer?
    private var eventStoreObserver: NSObjectProtocol?
    private var storeChangeWork: DispatchWorkItem?
    private var lastDueReminderId: String?

    init(link: PluginLink, hud: Hud, confirm: ConfirmGate) {
        self.link = link
        self.hud = hud
        self.confirm = confirm
        dues = Self.loadDues()
    }

    deinit {
        pollTimer?.cancel()
        if let eventStoreObserver {
            NotificationCenter.default.removeObserver(eventStoreObserver)
        }
    }

    func start() {
        eventStoreObserver = NotificationCenter.default.addObserver(
            forName: .EKEventStoreChanged,
            object: store.store,
            queue: .main
        ) { [weak self] _ in
            self?.scheduleExternalStoreRefresh()
        }
        Task { @MainActor in
            await store.requestAccess()
            await reloadPanel()
            armDues()
            let t = DispatchSource.makeTimerSource(queue: .main)
            t.schedule(deadline: .now() + 60, repeating: 60)
            t.setEventHandler { [weak self] in Task { @MainActor in await self?.reloadPanel() } }
            t.resume()
            pollTimer = t
        }
    }

    private func scheduleExternalStoreRefresh() {
        storeChangeWork?.cancel()
        let work = DispatchWorkItem { [weak self] in
            Task { @MainActor in
                guard let self else { return }
                await self.reloadPanel()
                await self.refreshOpenListIfShowing()
            }
        }
        storeChangeWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.35, execute: work)
    }

    // MARK: - Planner tab (planner_panel.py)

    static let panelRows = 8
    static let lookbackDays = 7
    static let aheadDays = 6
    private var rows: [String] = []
    private var empty: String? = "Reading your reminders…"
    private var shownRows: [String]? = nil
    private var shownEmpty: String?? = nil

    func snapshot() -> PanelSnapshot {
        shownRows = rows
        shownEmpty = .some(empty)
        return PanelSnapshot(rows: rows, empty: empty)
    }
    func refresh(completion: @escaping () -> Void) {
        Task { @MainActor in await reloadPanel(); completion() }
    }
    /// The tab has no rows of its own to open (the plugin opens Planning).
    func open(index: Int, completion: @escaping (Bool) -> Void) { completion(false) }

    @MainActor
    func syncExternalDuesNow() async {
        await reloadPanel()
    }

    @MainActor
    func reloadPanel() async {
        guard store.authorized else {
            openRecordsSnapshot = []
            rows = []
            empty = "Allow Reminders for JOAT Brain in Settings."
            pushIfChanged()
            return
        }
        let allOpen = await store.incompleteRecords()
        openRecordsSnapshot = allOpen
        syncDuesFromStore(open: allOpen)

        let cal = Calendar.current
        let today = cal.startOfDay(for: Date())
        let from = cal.date(byAdding: .day, value: -Self.lookbackDays, to: today)!
        let until = cal.date(byAdding: .day, value: Self.aheadDays + 1, to: today)!
        let open = allOpen.filter {
            guard let d = $0.dueDate else { return false }
            return d >= from && d < until
        }
        let shown = open.count <= Self.panelRows ? open : Array(open.prefix(Self.panelRows - 1))
        rows = shown.map { Self.row($0, today: today) }
        if open.count > shown.count { rows.append("+\(open.count - shown.count) more") }
        empty = rows.isEmpty ? "Nothing due this week." : nil
        pushIfChanged()
    }

    private func pushIfChanged() {
        if shownRows == rows, shownEmpty == .some(empty) { return }
        publishPanel?()
    }

    static func row(_ r: ReminderRecord, today: Date, twelveHour: Bool = false) -> String {
        let cal = Calendar.current
        let title = r.title.isEmpty ? "Reminder" : r.title
        guard let due = r.dueDate else { return "[No date] \(title)" }
        let timed = r.hasTime
        let hhmm: String = {
            guard twelveHour else { return Self.hhmm(due) }
            let f = DateFormatter(); f.locale = Locale(identifier: "en_US_POSIX"); f.dateFormat = "h:mm a"
            return f.string(from: due)
        }()
        let delta = cal.dateComponents([.day], from: today, to: cal.startOfDay(for: due)).day ?? 0
        if delta < 0 || (delta == 0 && timed && due < Date()) {
            return "[Late] \(title)"
        }
        if delta == 0 { return timed ? "[\(hhmm)] \(title)" : "[Today] \(title)" }
        let label: String
        if delta == 1 { label = "Tmrw" } else {
            let f = DateFormatter(); f.locale = Locale(identifier: "en_US_POSIX"); f.dateFormat = "EEE"
            label = f.string(from: due)
        }
        return "[\(label)] " + (timed ? "\(hhmm) \(title)" : title)
    }

    // MARK: - Voice

    static let create = Grammar.regex(
        #"^(?:please )?(?:remind me|set (?:me )?a reminder|add a reminder|create a reminder|make a reminder),?(?: (?<rest>.+))?$"#)
    static let complete = Grammar.regex(
        #"^(?:complete|finish|check off|tick off) (?:the )?reminder(?: (?<title>.+))?$|^mark (?:the )?reminder (?<titletwo>.+?) (?:as )?(?:done|complete|completed)$"#)
    static let snoozeRe = Grammar.regex(
        #"^(?:please )?snooze(?: (?:the )?reminder)?(?: (?<rest>.+))?$"#)
    static let rescheduleRe = Grammar.regex(
        #"^(?:please )?(?:reschedule|move|postpone) (?:the )?reminder (?<title>.+?) (?:to|until|for) (?<when>.+)$"#)
    static let deleteRe = Grammar.regex(
        #"^(?:please )?(?:delete|remove) (?:the )?reminder (?<title>.+)$"#)
    static let list = Grammar.regex(
        #"^(?:what are|what's|what is|do i have(?: any)?|check|read|tell me|show|list)(?: me)? (?:my |the |any )?(?:open )?reminders(?: right now| today| this week| for today)?$"#)

    func handle(_ request: String) -> CommandReply? {
        let t = Grammar.normalize(request)
        if let g = Grammar.match(Self.create, t, groups: ["rest"]) {
            let original = request.trimmingCharacters(in: .whitespacesAndNewlines)
            let rest = g["rest"].map { restOf(original, lowerRest: $0) } ?? ""
            guard !rest.isEmpty else {
                askFollowUp?("What should I remind you about, and when?") { [weak self] answer in
                    self?.beginCreate(answer)
                }
                return CommandReply(text: "", activated: false)
            }
            beginCreate(rest)
            return CommandReply(text: "", activated: false)
        }
        if let g = Grammar.match(Self.complete, t, groups: ["title", "titletwo"]) {
            let spoken = g["title"] ?? g["titletwo"] ?? ""
            if spoken.isEmpty, let dueId = lastDueReminderId {
                complete(identifier: dueId)
                return CommandReply(text: "", activated: false)
            }
            guard !spoken.isEmpty else { return nil }
            beginComplete(spokenTitle: spoken)
            return CommandReply(text: "", activated: false)
        }
        if let g = Grammar.match(Self.snoozeRe, t, groups: ["rest"]) {
            beginVoiceSnooze(rest: g["rest"] ?? "")
            return CommandReply(text: "", activated: false)
        }
        if let g = Grammar.match(Self.rescheduleRe, t, groups: ["title", "when"]),
           let title = g["title"], let when = g["when"] {
            beginVoiceReschedule(spokenTitle: title, rawWhen: when)
            return CommandReply(text: "", activated: false)
        }
        if let g = Grammar.match(Self.deleteRe, t, groups: ["title"]), let title = g["title"] {
            beginVoiceDelete(spokenTitle: title)
            return CommandReply(text: "", activated: false)
        }
        if Grammar.match(Self.list, t) != nil {
            let spokenRequest = request.trimmingCharacters(in: .whitespacesAndNewlines)
            Task { @MainActor in
                let open = await store.incompleteRecords()
                let text = Self.formatSpokenSummary(open: open, authorized: store.authorized, now: Date())
                if let onListAnswered = self.onListAnswered {
                    onListAnswered(spokenRequest, text)
                } else {
                    self.hud.receipt(text)
                    self.say?(text)
                }
            }
            return CommandReply(text: "", activated: false)
        }
        return nil
    }

    static func formatSpokenSummary(open: [ReminderRecord], authorized: Bool, now: Date = Date()) -> String {
        guard authorized else { return "Allow Reminders for JOAT Brain in Settings first." }
        guard !open.isEmpty else { return "You have no open reminders." }
        let cal = Calendar.current
        let today = cal.startOfDay(for: now)
        let tomorrow = cal.date(byAdding: .day, value: 1, to: today)!

        var overdue: [ReminderRecord] = []
        var dueToday: [ReminderRecord] = []
        var upcoming: [ReminderRecord] = []
        var undated: [ReminderRecord] = []

        for r in open {
            guard let due = r.dueDate else {
                undated.append(r)
                continue
            }
            let isLate = r.hasTime ? (due < now) : (due < today)
            if isLate {
                overdue.append(r)
            } else if due < tomorrow {
                dueToday.append(r)
            } else {
                upcoming.append(r)
            }
        }

        var parts: [String] = []
        if !overdue.isEmpty { parts.append("\(overdue.count) overdue") }
        if !dueToday.isEmpty { parts.append("\(dueToday.count) due today") }
        if !upcoming.isEmpty { parts.append("\(upcoming.count) upcoming") }
        if !undated.isEmpty { parts.append("\(undated.count) undated") }

        let breakdown = parts.isEmpty ? "" : " (\(parts.joined(separator: ", ")))"
        let prioritized = overdue + dueToday + upcoming + undated
        let highlights = prioritized.prefix(4).map { r -> String in
            if overdue.contains(where: { $0.id == r.id }) {
                return "\(r.title) (overdue)"
            }
            if dueToday.contains(where: { $0.id == r.id }), r.hasTime, let d = r.dueDate {
                return "\(r.title) at \(Self.hhmm(d))"
            }
            return r.title
        }.joined(separator: "; ")
        let tail = open.count > 4 ? "; and \(open.count - 4) more." : "."
        return "You have \(open.count) open reminder\(open.count == 1 ? "" : "s")\(breakdown): \(highlights)\(tail)"
    }

    /// The span of the original text that `lowerRest` (lowercased) came from.
    private func restOf(_ original: String, lowerRest: String) -> String {
        var o = original
        while let last = o.last, ".,!?".contains(last) { o.removeLast() }
        if let r = o.range(of: lowerRest, options: [.caseInsensitive, .backwards]) { return String(o[r]) }
        return lowerRest
    }

    // MARK: - Create (timed, undated, and list-targeted)

    private func beginCreate(_ rawRest: String) {
        let extracted = ReminderTime.extractListHint(rawRest, availableLists: store.availableListTitles())
        let rest = extracted.cleaned
        let listHint = extracted.listName

        if let undatedTitle = ReminderTime.parseNoDateTitle(rest) {
            confirmCreate(title: undatedTitle, due: nil, listHint: listHint)
            return
        }
        if let parsed = ReminderTime.parse(rest), !parsed.title.isEmpty {
            confirmCreate(title: parsed.title, due: parsed.due, listHint: listHint)
            return
        }
        let title = ReminderTime.cleanTitle(rest)
        guard !title.isEmpty else { return }
        askFollowUp?("When should I remind you to \(title.prefix(1).lowercased() + title.dropFirst())? Or say no due date.") { [weak self] answer in
            guard let self else { return }
            if ReminderTime.isExplicitNoDate(answer) {
                self.confirmCreate(title: title, due: nil, listHint: listHint)
            } else if let parsed = ReminderTime.parse(answer) {
                self.confirmCreate(title: title, due: parsed.due, listHint: listHint)
            } else {
                let text = "I didn't catch a time. Say: remind me to \(title.lowercased()) tomorrow at 9, or with no due date."
                self.hud.receipt(text)
                self.say?(text)
            }
        }
    }

    private func confirmCreate(title rawTitle: String, due rawDue: Date?, listHint: String? = nil) {
        if store.isDeniedOrRestricted {
            tell("Allow Reminders for JOAT Brain in Settings, then ask again.")
            return
        }
        let title = String(rawTitle.prefix(200))
        let resolvedList = listHint ?? store.defaultListTitle()

        let due: Date? = rawDue.map { Date(timeIntervalSince1970: ($0.timeIntervalSince1970 / 60).rounded(.down) * 60) }
        let dueMs = due.map { Int($0.timeIntervalSince1970 * 1000) }
        var prompt: String
        if let due {
            let zone = TimeZone.current.identifier
            prompt = "Create reminder + JOAT alert “\(title)”? \(resolvedList) · \(Self.display(due)) · \(zone)"
            if prompt.utf16.count > ConfirmGate.promptMaxUnits {
                let tail = "”? \(Self.displayShort(due))"
                let head = "Remind + alert “"
                let room = ConfirmGate.promptMaxUnits - (head + tail).utf16.count
                prompt = head + Self.fit(title, units: room) + tail
            }
        } else {
            prompt = "Create reminder “\(Self.fit(title, units: 72))” (no due date)? \(resolvedList)"
        }

        let payload = "reminders.create|\(resolvedList)|\(title)|\(dueMs.map(String.init) ?? "undated")"
        confirm.ask(prompt: prompt, payload: payload) { [weak self] outcome in
            guard let self else { return }
            switch outcome {
            case .declined:
                self.view("cancelled", title: title, kind: "create", anchor: dueMs)
                self.finish("Reminder cancelled.")
            case .unverified:
                self.view("not_saved", title: title, kind: "create", anchor: dueMs)
                self.finish("Reminder was not saved because confirmation could not be verified.")
            case .accepted:
                if self.store.authorized {
                    self.write(title: title, due: due, dueMs: dueMs, listTitle: listHint)
                } else {
                    Task { @MainActor in
                        _ = await self.store.requestAccess()
                        self.write(title: title, due: due, dueMs: dueMs, listTitle: listHint)
                    }
                }
            }
        }
    }

    @MainActor
    func prepareCreateFromTool(title rawTitle: String, due: Date?, undated: Bool = false, listName: String? = nil) -> PhoneToolOutcome {
        let extracted = ReminderTime.extractListHint(rawTitle, availableLists: store.availableListTitles())
        let resolvedList = listName ?? extracted.listName
        let cleaned = ReminderTime.cleanTitle(extracted.cleaned)
        let title = cleaned.isEmpty ? extracted.cleaned.trimmingCharacters(in: .whitespacesAndNewlines) : cleaned
        guard !title.isEmpty else {
            return PhoneToolOutcome("error: title is required to create a reminder.", claimsLens: false)
        }
        if undated || ReminderTime.parseNoDateTitle(extracted.cleaned) != nil {
            let finalTitle = ReminderTime.parseNoDateTitle(extracted.cleaned) ?? title
            confirmCreate(title: finalTitle, due: nil, listHint: resolvedList)
            if confirm.hasPending {
                return PhoneToolOutcome(
                    "Undated reminder “\(finalTitle)” is awaiting touchpad confirmation on the glasses.",
                    claimsLens: true
                )
            }
            return PhoneToolOutcome("Allow Reminders for JOAT Brain in Settings, then ask again.", claimsLens: true)
        }
        if let due {
            confirmCreate(title: title, due: due, listHint: resolvedList)
            if confirm.hasPending {
                return PhoneToolOutcome(
                    "Reminder “\(title)” for \(Self.display(due)) is awaiting touchpad confirmation on the glasses.",
                    claimsLens: true
                )
            }
            return PhoneToolOutcome(
                "Allow Reminders for JOAT Brain in Settings, then ask again.",
                claimsLens: true
            )
        }
        let loweredLead = title.prefix(1).lowercased() + title.dropFirst()
        let question = "When should I remind you to \(loweredLead)? Or say no due date."
        askFollowUp?(question) { [weak self] answer in
            guard let self else { return }
            if ReminderTime.isExplicitNoDate(answer) {
                self.confirmCreate(title: title, due: nil, listHint: resolvedList)
            } else if let parsed = ReminderTime.parse(answer) {
                self.confirmCreate(title: title, due: parsed.due, listHint: resolvedList)
            } else {
                let text = "I didn't catch a time. Say: remind me to \(title.lowercased()) tomorrow at 9, or no due date."
                self.hud.receipt(text)
                self.say?(text)
            }
        }
        return PhoneToolOutcome("Asked the wearer on the glasses: \(question)", claimsLens: true)
    }

    private func write(title: String, due: Date?, dueMs: Int?, listTitle: String?) {
        let comps = due.map {
            Calendar.current.dateComponents([.calendar, .timeZone, .year, .month, .day, .hour, .minute], from: $0)
        }
        do {
            let saved = try store.createRecord(title: title, due: comps, listTitle: listTitle, notes: nil)
            let back = store.record(withIdentifier: saved.id)
            let dueMatched: Bool
            if let due {
                dueMatched = back?.dueDate.map { Int($0.timeIntervalSince1970 / 60) } == Int(due.timeIntervalSince1970 / 60)
            } else {
                dueMatched = (back?.dueDate == nil)
            }
            guard let back, back.title == title, dueMatched else {
                view("check", title: title, kind: "create", anchor: dueMs)
                finish("The reminder may have been created. Check Reminders before retrying.")
                return
            }
            if let dueMs {
                arm(DueItem(id: UUID().uuidString.lowercased(), reminderId: back.id,
                            title: title, dueMs: dueMs, alerted: false))
            }
            if menu?.isRemindersOnGlass == true {
                transientListNotice = "Added"
                glassPage = .list
                finish("Created Reminder: \(title).")
                Task { @MainActor in
                    await self.reloadPanel()
                    await self.refreshOpenListIfShowing()
                }
            } else {
                view("saved", title: title, kind: "create", anchor: dueMs, monitoringArmed: dueMs != nil)
                finish("Created Reminder: \(title).")
                Task { @MainActor in await self.reloadPanel() }
            }
        } catch {
            Log.add("reminder create failed: \(error)")
            view("failed", title: title, kind: "create", anchor: dueMs)
            finish("Reminders did not create the reminder.")
        }
    }

    // MARK: - Lookup, Complete, Snooze, Reschedule, Rename & Delete

    private enum LookupOutcome {
        case found(ReminderRecord)
        case problem(String)
    }

    @MainActor
    private func matchSingleOpenReminder(spokenTitle: String) async -> LookupOutcome {
        let trimmed = spokenTitle.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            return .problem("Specify which reminder by name.")
        }
        if RemindersStore.status == .notDetermined, !store.authorized, Bundle.main.bundleIdentifier != nil {
            _ = await store.requestAccess()
        }
        guard store.authorized else {
            return .problem("Allow Reminders for JOAT Brain in Settings, then ask again.")
        }
        let open = await store.incompleteRecords()
        let wanted = trimmed.trimmingCharacters(in: CharacterSet(charactersIn: " .,!?")).lowercased()
        var matches = open.filter { $0.title.lowercased() == wanted }
        if matches.isEmpty {
            matches = open.filter {
                let t = $0.title.lowercased()
                return !t.isEmpty && (t.contains(wanted) || wanted.contains(t))
            }
        }
        guard matches.count == 1, let target = matches.first else {
            return .problem(matches.isEmpty
                ? "No open reminder is named \(trimmed)."
                : "More than one open reminder matches \(trimmed). Say its full name.")
        }
        return .found(target)
    }

    @MainActor
    func completeFromTool(spokenTitle: String) async -> PhoneToolOutcome {
        let trimmed = spokenTitle.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            return PhoneToolOutcome("error: title is required to complete a reminder.", claimsLens: false)
        }
        switch await matchSingleOpenReminder(spokenTitle: trimmed) {
        case .problem(let msg):
            tell(msg)
            return PhoneToolOutcome(msg, claimsLens: true)
        case .found(let target):
            confirmComplete(target)
            return PhoneToolOutcome(
                confirm.hasPending
                    ? "Completion of reminder “\(target.title)” is awaiting touchpad confirmation on the glasses."
                    : "Reminder completion could not be started.",
                claimsLens: true
            )
        }
    }

    private func beginComplete(spokenTitle: String) {
        Task { @MainActor in
            switch await matchSingleOpenReminder(spokenTitle: spokenTitle) {
            case .problem(let msg): tell(msg)
            case .found(let target): confirmComplete(target)
            }
        }
    }

    func complete(identifier: String) {
        guard let r = store.record(withIdentifier: identifier), !r.isCompleted else {
            tell("That reminder is already done or no longer exists.")
            return
        }
        confirmComplete(r)
    }

    private func confirmComplete(_ target: ReminderRecord) {
        let title = target.title.isEmpty ? "Reminder" : target.title
        let list = target.listTitle
        let anchor = target.dueDate.map { Int($0.timeIntervalSince1970 * 1000) }
        let promptPrefix = target.isRecurring ? "Complete next occurrence of “" : "Complete reminder “"
        let room = max(16, ConfirmGate.promptMaxUnits - (promptPrefix + "”? \(list)").utf16.count)
        confirm.ask(prompt: "\(promptPrefix)\(Self.fit(title, units: room))”? \(list)",
                    payload: "reminders.complete|\(target.id)") { [weak self] outcome in
            guard let self else { return }
            switch outcome {
            case .declined:
                self.view("cancelled", title: title, kind: "complete", anchor: anchor)
                self.finish("Reminder completion cancelled.")
            case .unverified:
                self.view("not_saved", title: title, kind: "complete", anchor: anchor)
                self.finish("Reminder completion was not saved because confirmation could not be verified.")
            case .accepted:
                let previousDue = target.dueDate
                do {
                    let back = try self.store.completeRecord(id: target.id)
                    let verified = (back?.isCompleted == true)
                        || (target.isRecurring && back?.dueDate != previousDue)
                    guard verified else {
                        self.view("check", title: title, kind: "complete", anchor: anchor)
                        self.finish("The reminder may have been completed. Check Reminders before retrying.")
                        return
                    }
                    self.dues.removeAll { $0.reminderId == target.id }
                    self.saveDues()
                    if self.lastDueReminderId == target.id { self.lastDueReminderId = nil }
                    if self.menu?.isRemindersOnGlass == true {
                        self.transientListNotice = "Completed"
                        self.glassPage = .list
                        self.finish("Completed Reminder: \(title).")
                        Task { @MainActor in
                            await self.reloadPanel()
                            await self.refreshOpenListIfShowing()
                        }
                    } else {
                        self.view("completed", title: title, kind: "complete", anchor: anchor)
                        self.finish("Completed Reminder: \(title).")
                        Task { @MainActor in await self.reloadPanel() }
                    }
                } catch {
                    Log.add("reminder complete failed: \(error)")
                    self.view("failed", title: title, kind: "complete", anchor: anchor)
                    self.finish("Reminders did not complete the reminder.")
                }
            }
        }
    }

    // MARK: Snooze, Reschedule, Rename & Delete

    private func beginVoiceSnooze(rest rawRest: String) {
        Task { @MainActor in
            let rest = rawRest.trimmingCharacters(in: .whitespacesAndNewlines)
            var minutes = 15
            var titleQuery = rest

            if rest.isEmpty || rest.hasPrefix("for ") || rest.hasPrefix("until ") {
                titleQuery = ""
                if rest.hasPrefix("until "), let parsed = ReminderTime.parse(String(rest.dropFirst(6))) {
                    if let target = await resolveDefaultSnoozeTarget() {
                        confirmRescheduleRecord(target, due: parsed.due, verb: "Snooze")
                        return
                    }
                } else if rest.hasPrefix("for ") {
                    let durText = String(rest.dropFirst(4))
                    if let m = Grammar.durationMinutes(durText), m > 0 { minutes = m }
                }
            } else if let rRange = rest.range(of: " for ", options: [.caseInsensitive, .backwards]) {
                let durText = String(rest[rRange.upperBound...])
                if let m = Grammar.durationMinutes(durText), m > 0 {
                    minutes = m
                    titleQuery = String(rest[..<rRange.lowerBound])
                }
            }

            let target: ReminderRecord?
            if titleQuery.isEmpty {
                target = await resolveDefaultSnoozeTarget()
                if target == nil {
                    tell("Say which reminder to snooze, for example: snooze reminder Take vitamins for 15 minutes.")
                    return
                }
            } else {
                switch await matchSingleOpenReminder(spokenTitle: titleQuery) {
                case .problem(let msg):
                    tell(msg)
                    return
                case .found(let found):
                    target = found
                }
            }
            if let target {
                confirmSnoozeRecord(target, minutes: minutes)
            }
        }
    }

    @MainActor
    private func resolveDefaultSnoozeTarget() async -> ReminderRecord? {
        if let dueId = lastDueReminderId, let r = store.record(withIdentifier: dueId), !r.isCompleted {
            return r
        }
        let open = await store.incompleteRecords()
        let now = Date()
        let overdue = open.filter { r in
            guard let d = r.dueDate else { return false }
            return d <= now
        }
        if overdue.count == 1 { return overdue[0] }
        return nil
    }

    private func beginVoiceReschedule(spokenTitle: String, rawWhen: String) {
        Task { @MainActor in
            switch await matchSingleOpenReminder(spokenTitle: spokenTitle) {
            case .problem(let msg):
                tell(msg)
            case .found(let target):
                if ReminderTime.isExplicitNoDate(rawWhen) {
                    confirmRescheduleRecord(target, due: nil, verb: "Clear due date on")
                } else if let parsed = ReminderTime.parse(rawWhen) {
                    confirmRescheduleRecord(target, due: parsed.due, verb: "Reschedule")
                } else {
                    tell("I didn't catch that time. Try saying tomorrow at 9 AM or in 30 minutes.")
                }
            }
        }
    }

    private func beginVoiceDelete(spokenTitle: String) {
        Task { @MainActor in
            switch await matchSingleOpenReminder(spokenTitle: spokenTitle) {
            case .problem(let msg): tell(msg)
            case .found(let target): confirmDeleteRecord(target)
            }
        }
    }

    private func confirmSnoozeRecord(_ target: ReminderRecord, minutes: Int) {
        let clamped = max(1, min(minutes, 7 * 24 * 60))
        let base = max(Date(), target.dueDate ?? Date())
        let next = base.addingTimeInterval(Double(clamped) * 60)
        confirmRescheduleRecord(target, due: next, verb: "Snooze")
    }

    private func confirmRescheduleTomorrowMorning(_ target: ReminderRecord) {
        let cal = Calendar.current
        let tomorrow = cal.date(byAdding: .day, value: 1, to: cal.startOfDay(for: Date()))!
        let nineAM = cal.date(bySettingHour: ReminderTime.defaultHour, minute: 0, second: 0, of: tomorrow)!
        confirmRescheduleRecord(target, due: nineAM, verb: "Move")
    }

    private func confirmRescheduleRecord(_ target: ReminderRecord, due rawDue: Date?, verb: String = "Reschedule") {
        let title = target.title.isEmpty ? "Reminder" : target.title
        let due = rawDue.map { Date(timeIntervalSince1970: ($0.timeIntervalSince1970 / 60).rounded(.down) * 60) }
        let dueMs = due.map { Int($0.timeIntervalSince1970 * 1000) }
        let whenLabel = due.map(Self.displayShort) ?? "no due date"
        let prompt = "\(verb) “\(Self.fit(title, units: 52))” to \(whenLabel)?"
        confirm.ask(prompt: prompt, payload: "reminders.reschedule|\(target.id)|\(dueMs.map(String.init) ?? "none")") { [weak self] outcome in
            guard let self else { return }
            switch outcome {
            case .declined:
                self.view("cancelled", title: title, kind: "create", anchor: dueMs)
                self.finish("Reminder change cancelled.")
            case .unverified:
                self.view("not_saved", title: title, kind: "create", anchor: dueMs)
                self.finish("Reminder was not changed because confirmation could not be verified.")
            case .accepted:
                let comps = due.map {
                    Calendar.current.dateComponents([.calendar, .timeZone, .year, .month, .day, .hour, .minute], from: $0)
                }
                do {
                    let back = try self.store.updateRecord(id: target.id, title: nil, due: .some(comps))
                    let verified: Bool
                    if let due {
                        verified = back?.dueDate.map { Int($0.timeIntervalSince1970 / 60) } == Int(due.timeIntervalSince1970 / 60)
                    } else {
                        verified = (back?.dueDate == nil)
                    }
                    guard verified else {
                        self.view("check", title: title, kind: "create", anchor: dueMs)
                        self.finish("The reminder may have been updated. Check Reminders before retrying.")
                        return
                    }
                    self.dues.removeAll { $0.reminderId == target.id }
                    if let dueMs {
                        self.arm(DueItem(id: UUID().uuidString.lowercased(), reminderId: target.id,
                                         title: title, dueMs: dueMs, alerted: false))
                    } else {
                        self.saveDues()
                    }
                    if self.lastDueReminderId == target.id { self.lastDueReminderId = nil }
                    let spokenVerb = verb == "Snooze" ? "Snoozed" : "Updated"
                    if self.menu?.isRemindersOnGlass == true {
                        self.transientListNotice = spokenVerb
                        self.glassPage = .list
                        self.finish("\(spokenVerb) Reminder: \(title).")
                        Task { @MainActor in
                            await self.reloadPanel()
                            await self.refreshOpenListIfShowing()
                        }
                    } else {
                        self.view("saved", title: title, kind: "create", anchor: dueMs, monitoringArmed: dueMs != nil)
                        self.finish("\(spokenVerb) Reminder: \(title).")
                        Task { @MainActor in await self.reloadPanel() }
                    }
                } catch {
                    Log.add("reminder reschedule failed: \(error)")
                    self.view("failed", title: title, kind: "create", anchor: dueMs)
                    self.finish("Reminders did not update the reminder.")
                }
            }
        }
    }

    private func confirmRenameRecord(_ target: ReminderRecord, newTitle rawNewTitle: String) {
        let oldTitle = target.title.isEmpty ? "Reminder" : target.title
        let newTitle = String(rawNewTitle.trimmingCharacters(in: .whitespacesAndNewlines).prefix(200))
        guard !newTitle.isEmpty else { return }
        let prompt = "Rename reminder “\(Self.fit(oldTitle, units: 36))” to “\(Self.fit(newTitle, units: 36))”?"
        confirm.ask(prompt: prompt, payload: "reminders.rename|\(target.id)|\(newTitle)") { [weak self] outcome in
            guard let self else { return }
            switch outcome {
            case .declined:
                self.view("cancelled", title: oldTitle, kind: "create")
                self.finish("Reminder rename cancelled.")
            case .unverified:
                self.view("not_saved", title: oldTitle, kind: "create")
                self.finish("Reminder was not renamed because confirmation could not be verified.")
            case .accepted:
                do {
                    let back = try self.store.updateRecord(id: target.id, title: newTitle, due: nil)
                    guard back?.title == newTitle else {
                        self.view("check", title: newTitle, kind: "create")
                        self.finish("The reminder may have been renamed. Check Reminders before retrying.")
                        return
                    }
                    for idx in self.dues.indices where self.dues[idx].reminderId == target.id {
                        let d = self.dues[idx]
                        self.dues[idx] = DueItem(id: d.id, reminderId: d.reminderId, title: newTitle,
                                                 dueMs: d.dueMs, alerted: d.alerted, attemptId: d.attemptId, generation: d.generation)
                    }
                    self.saveDues()
                    if self.menu?.isRemindersOnGlass == true {
                        self.transientListNotice = "Renamed"
                        self.glassPage = .list
                        self.finish("Renamed Reminder to: \(newTitle).")
                        Task { @MainActor in
                            await self.reloadPanel()
                            await self.refreshOpenListIfShowing()
                        }
                    } else {
                        self.view("saved", title: newTitle, kind: "create")
                        self.finish("Renamed Reminder to: \(newTitle).")
                        Task { @MainActor in await self.reloadPanel() }
                    }
                } catch {
                    Log.add("reminder rename failed: \(error)")
                    self.view("failed", title: newTitle, kind: "create")
                    self.finish("Reminders did not rename the reminder.")
                }
            }
        }
    }

    private func confirmDeleteRecord(_ target: ReminderRecord) {
        let title = target.title.isEmpty ? "Reminder" : target.title
        let prompt = "Delete reminder “\(Self.fit(title, units: 76))”? \(target.listTitle)"
        confirm.ask(prompt: prompt, payload: "reminders.delete|\(target.id)") { [weak self] outcome in
            guard let self else { return }
            switch outcome {
            case .declined:
                self.view("cancelled", title: title, kind: "complete")
                self.finish("Reminder deletion cancelled.")
            case .unverified:
                self.view("not_saved", title: title, kind: "complete")
                self.finish("Reminder was not deleted because confirmation could not be verified.")
            case .accepted:
                do {
                    try self.store.deleteRecord(id: target.id)
                    guard self.store.record(withIdentifier: target.id) == nil else {
                        self.view("check", title: title, kind: "complete")
                        self.finish("The reminder may still exist. Check Reminders before retrying.")
                        return
                    }
                    self.dues.removeAll { $0.reminderId == target.id }
                    self.saveDues()
                    if self.lastDueReminderId == target.id { self.lastDueReminderId = nil }
                    if self.menu?.isRemindersOnGlass == true {
                        self.transientListNotice = "Deleted"
                        self.glassPage = .list
                        self.finish("Deleted Reminder: \(title).")
                        Task { @MainActor in
                            await self.reloadPanel()
                            await self.refreshOpenListIfShowing()
                        }
                    } else {
                        self.view("completed", title: title, kind: "complete")
                        self.finish("Deleted Reminder: \(title).")
                        Task { @MainActor in await self.reloadPanel() }
                    }
                } catch {
                    Log.add("reminder delete failed: \(error)")
                    self.view("failed", title: title, kind: "complete")
                    self.finish("Reminders did not delete the reminder.")
                }
            }
        }
    }

    @MainActor
    func updateFromTool(
        action rawAction: String,
        spokenTitle: String?,
        rawDue: String?,
        minutes: Int?,
        newTitle: String?
    ) async -> PhoneToolOutcome {
        let action = rawAction.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let titleQuery = (spokenTitle ?? "").trimmingCharacters(in: .whitespacesAndNewlines)

        let target: ReminderRecord
        if titleQuery.isEmpty, action == "snooze", let fallback = await resolveDefaultSnoozeTarget() {
            target = fallback
        } else {
            switch await matchSingleOpenReminder(spokenTitle: titleQuery) {
            case .problem(let msg):
                tell(msg)
                return PhoneToolOutcome(msg, claimsLens: true)
            case .found(let found):
                target = found
            }
        }

        switch action {
        case "snooze":
            if let dueStr = rawDue?.trimmingCharacters(in: .whitespacesAndNewlines), !dueStr.isEmpty {
                let parsed = PhoneToolBelt.parseReminderDue(title: target.title, rawDue: dueStr)
                if let due = parsed.due {
                    confirmRescheduleRecord(target, due: due, verb: "Snooze")
                    return PhoneToolOutcome(
                        "Snoozing reminder “\(target.title)” to \(Self.display(due)) is awaiting touchpad confirmation on the glasses.",
                        claimsLens: true
                    )
                }
            }
            let mins = max(1, min(minutes ?? 15, 7 * 24 * 60))
            confirmSnoozeRecord(target, minutes: mins)
            return PhoneToolOutcome(
                "Snoozing reminder “\(target.title)” by \(mins) minute\(mins == 1 ? "" : "s") is awaiting touchpad confirmation on the glasses.",
                claimsLens: true
            )

        case "reschedule":
            guard let dueStr = rawDue?.trimmingCharacters(in: .whitespacesAndNewlines), !dueStr.isEmpty else {
                return PhoneToolOutcome("error: due is required to reschedule a reminder (or pass 'none' to remove the due date).", claimsLens: false)
            }
            if ReminderTime.isExplicitNoDate(dueStr) {
                confirmRescheduleRecord(target, due: nil, verb: "Clear due date on")
                return PhoneToolOutcome(
                    "Clearing the due date on “\(target.title)” is awaiting touchpad confirmation on the glasses.",
                    claimsLens: true
                )
            }
            let parsed = PhoneToolBelt.parseReminderDue(title: target.title, rawDue: dueStr)
            guard let due = parsed.due else {
                return PhoneToolOutcome("error: could not parse due time '\(dueStr)'. Try 'tomorrow at 9am' or 'YYYY-MM-DD HH:mm'.", claimsLens: false)
            }
            confirmRescheduleRecord(target, due: due, verb: "Reschedule")
            return PhoneToolOutcome(
                "Rescheduling reminder “\(target.title)” to \(Self.display(due)) is awaiting touchpad confirmation on the glasses.",
                claimsLens: true
            )

        case "rename":
            let cleanedNew = (newTitle ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            guard !cleanedNew.isEmpty else {
                return PhoneToolOutcome("error: new_title is required when action is 'rename'.", claimsLens: false)
            }
            confirmRenameRecord(target, newTitle: cleanedNew)
            return PhoneToolOutcome(
                "Renaming reminder “\(target.title)” to “\(cleanedNew)” is awaiting touchpad confirmation on the glasses.",
                claimsLens: true
            )

        case "delete":
            confirmDeleteRecord(target)
            return PhoneToolOutcome(
                "Deleting reminder “\(target.title)” is awaiting touchpad confirmation on the glasses.",
                claimsLens: true
            )

        default:
            return PhoneToolOutcome("error: action must be one of snooze, reschedule, rename, or delete.", claimsLens: false)
        }
    }

    // MARK: - Due monitor (task_monitor.py, reminder_due.* wire + EventKit reconciliation)

    struct DueItem: Codable {
        let id: String
        let reminderId: String
        let title: String
        let dueMs: Int
        var alerted: Bool
        var attemptId: String? = nil
        var generation: Int? = nil
    }
    private static let duesKey = "joat.reminders.dues.v1"
    private var dues: [DueItem]
    private var dueTimers: [String: DispatchSourceTimer] = [:]
    private var generation = 0

    private static func loadDues() -> [DueItem] {
        guard let d = UserDefaults.standard.data(forKey: duesKey),
              let items = try? JSONDecoder().decode([DueItem].self, from: d) else { return [] }
        return items
    }
    private func saveDues() {
        if let d = try? JSONEncoder().encode(dues) { UserDefaults.standard.set(d, forKey: Self.duesKey) }
    }

    private func arm(_ item: DueItem) {
        if let old = dues.first(where: { $0.reminderId == item.reminderId }) {
            dueTimers.removeValue(forKey: old.id)?.cancel()
        }
        dues.removeAll { $0.reminderId == item.reminderId }
        dues.append(item)
        saveDues()
        schedule(item)
    }

    private func armDues() { dues.filter { !$0.alerted }.forEach(schedule) }

    /// Reconciles `dues` with all open timed reminders in EventKit (`[now - 15 min, now + 48 hours]`)
    /// so reminders added in Apple Reminders, Siri, iCloud, or note batches fire JOAT due alerts too.
    private func syncDuesFromStore(open: [ReminderRecord], now: Date = Date()) {
        let openById = Dictionary(uniqueKeysWithValues: open.map { ($0.id, $0) })
        let windowStartMs = Int((now.timeIntervalSince1970 - 15 * 60) * 1000)
        let windowEndMs = Int((now.timeIntervalSince1970 + 48 * 3600) * 1000)
        var changed = false

        // 1. Prune completed, deleted, or rescheduled items
        for i in dues.indices.reversed() {
            let item = dues[i]
            guard let rec = openById[item.reminderId], !rec.isCompleted, rec.hasTime,
                  let due = rec.dueDate else {
                dueTimers.removeValue(forKey: item.id)?.cancel()
                dues.remove(at: i)
                changed = true
                continue
            }
            let recDueMs = Int((due.timeIntervalSince1970 / 60).rounded(.down) * 60 * 1000)
            if abs(recDueMs - item.dueMs) >= 1_000 {
                dueTimers.removeValue(forKey: item.id)?.cancel()
                dues.remove(at: i)
                changed = true
            } else if dues[i].title != rec.title {
                dues[i] = DueItem(id: item.id, reminderId: item.reminderId, title: rec.title,
                                  dueMs: item.dueMs, alerted: item.alerted,
                                  attemptId: item.attemptId, generation: item.generation)
                changed = true
            }
        }

        // 2. Arm any timed reminder inside [now - 15m, now + 48h] not yet tracked
        for rec in open where !rec.isCompleted && rec.hasTime {
            guard let due = rec.dueDate else { continue }
            let dueMs = Int((due.timeIntervalSince1970 / 60).rounded(.down) * 60 * 1000)
            guard dueMs >= windowStartMs && dueMs <= windowEndMs else { continue }
            if !dues.contains(where: { $0.reminderId == rec.id }) {
                let item = DueItem(
                    id: UUID().uuidString.lowercased(),
                    reminderId: rec.id,
                    title: rec.title.isEmpty ? "Reminder" : rec.title,
                    dueMs: dueMs,
                    alerted: false
                )
                dues.append(item)
                schedule(item)
                changed = true
            }
        }

        if changed {
            saveDues()
            objectWillChange.send()
        }
    }

    private func schedule(_ item: DueItem) {
        dueTimers[item.id]?.cancel()
        let delay = max(0, Double(item.dueMs) / 1000 - Date().timeIntervalSince1970)
        let t = DispatchSource.makeTimerSource(queue: .main)
        t.schedule(deadline: .now() + delay, repeating: 30)
        t.setEventHandler { [weak self] in self?.fireDue(item.id) }
        t.resume()
        dueTimers[item.id] = t
    }

    func fireDueForTesting(reminderId: String) {
        if let item = dues.first(where: { $0.reminderId == reminderId && !$0.alerted }) {
            fireDue(item.id)
        }
    }

    private func fireDue(_ id: String) {
        guard let i = dues.firstIndex(where: { $0.id == id }), !dues[i].alerted else {
            dueTimers.removeValue(forKey: id)?.cancel(); return
        }
        let item = dues[i]
        guard let r = store.record(withIdentifier: item.reminderId), !r.isCompleted, r.hasTime,
              let due = r.dueDate,
              abs(Int((due.timeIntervalSince1970 / 60).rounded(.down) * 60 * 1000) - item.dueMs) < 1_000 else {
            dues.remove(at: i); saveDues(); dueTimers.removeValue(forKey: id)?.cancel(); return
        }
        guard generation > 0 else { return }
        let attempt = UUID().uuidString.lowercased()
        dues[i].attemptId = attempt
        dues[i].generation = generation
        lastDueReminderId = item.reminderId
        saveDues()
        link.send(["kind": "productivity.view", "productivity": [
            "domain": "reminders", "phase": "due",
            "title": String(item.title.prefix(72)),
            "primary": "Due now", "secondary": "Tap for complete or snooze options.",
            "hint": "Tap: options · Say snooze or complete · left x2: back",
            "planningAnchorUnixMs": item.dueMs,
            "reminderDueId": item.id, "reminderDueAttemptId": attempt, "reminderDueGeneration": generation,
        ] as [String: Any]])
        Log.add("tx reminder due \(item.title)")
    }

    // MARK: - BrainFeature

    func pluginConnected() {
        generation += 1
        for item in dues where !item.alerted && item.dueMs <= Int(Date().timeIntervalSince1970 * 1000) {
            fireDue(item.id)
        }
        Task { @MainActor in await reloadPanel() }
    }

    func handle(kind: String, message: [String: Any]) {
        guard let id = message.string("reminderDueId"),
              let i = dues.firstIndex(where: { $0.id == id }),
              message.string("reminderDueAttemptId") == dues[i].attemptId,
              message.int("generation") == dues[i].generation else { return }
        switch kind {
        case "reminder_due.ack":
            if message.string("outcome") == "accepted" {
                dues[i].alerted = true
                saveDues()
                dueTimers.removeValue(forKey: id)?.cancel()
                Log.add("reminder due accepted on the glasses: \(dues[i].title)")
            }
        case "reminder_due.complete":
            let item = dues[i]
            if let r = store.record(withIdentifier: item.reminderId), !r.isCompleted {
                presentDueActionMenu(for: r)
            }
        default:
            break
        }
    }

    // MARK: - Lens and voice

    private func view(_ phase: String, title: String, kind: String, anchor: Int? = nil, monitoringArmed: Bool = false) {
        let back = "Back to Reminders: left x2 · auto in 5s"
        let copy: (String, String, String)
        switch phase {
        case "verifying":
            copy = kind == "complete"
                ? ("Completing reminder", "Checking native completion read-back", "Please wait")
                : ("Saving reminder", "Checking native read-back", "Please wait")
        case "saved":
            copy = monitoringArmed
                ? ("Saved and verified", "Native alarm set · JOAT monitoring armed.", "Back to Reminders: left x2 · monitoring next")
                : ("Saved and verified", "Reminders read-back matched", back)
        case "completed": copy = ("Completed and verified", "Reminders read-back matched", back)
        case "check": copy = ("Check Reminders", "It may have changed. Do not retry.", back)
        case "cancelled": copy = ("Cancelled", "No reminders item was changed.", back)
        case "not_saved": copy = ("Not saved", "No reminders item was changed.", back)
        default:
            copy = kind == "complete"
                ? ("Completion failed", "Reminder was not completed.", back)
                : ("Save failed", "No reminders item was changed.", back)
        }
        var p: [String: Any] = [
            "domain": "reminders", "phase": phase == "failed" ? "failed" : phase,
            "title": String(title.prefix(72)),
            "primary": copy.0, "secondary": copy.1, "hint": copy.2,
        ]
        if let anchor { p["planningAnchorUnixMs"] = anchor }
        if monitoringArmed { p["monitoringArmed"] = true }
        link.send(["kind": "productivity.view", "productivity": p])
        Log.add("tx productivity.view \(phase) \(title)")
    }

    private func finish(_ text: String) {
        Log.add("reminders: \(text)")
        say?(text)
    }

    private func tell(_ text: String) {
        Log.add("reminders: \(text)")
        hud.receipt(text)
        say?(text)
    }

    static func display(_ d: Date) -> String {
        let f = DateFormatter(); f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "MMM d, yyyy 'at' HH:mm"
        return f.string(from: d)
    }
    static func displayShort(_ d: Date) -> String {
        let f = DateFormatter(); f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "MMM d 'at' HH:mm"
        return f.string(from: d)
    }
    static func hhmm(_ d: Date) -> String {
        let f = DateFormatter(); f.locale = Locale(identifier: "en_US_POSIX"); f.dateFormat = "HH:mm"
        return f.string(from: d)
    }
    static func fit(_ text: String, units: Int) -> String {
        if text.utf16.count <= units { return text }
        return text.utf16Prefix(max(1, units - 1)) + "…"
    }

    // MARK: - Interactive Glasses Surface (`REMINDERS`, `REMINDERS · ACTIONS`, `REMINDERS · DETAIL`, `REMINDERS · DELETE?`, `REMINDERS · DUE`)

    private enum GlassPage: Equatable {
        case list
        case itemActions(String)
        case itemDetail(String)
        case confirmDelete(String)
        case dueActions(String)
    }

    static let listPageSize = 14
    private var glassPage: GlassPage = .list
    private var listPageIndex = 0
    private var pageRowActions: [String] = []
    private var transientListNotice: String?

    func leaveUI() {
        glassPage = .list
        listPageIndex = 0
        pageRowActions = []
        transientListNotice = nil
    }

    private static func twelveHour(_ d: Date) -> String {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "h:mm a"
        return f.string(from: d)
    }

    static func glassListRow(_ r: ReminderRecord, today: Date, now: Date, defaultList: String) -> String {
        let cal = Calendar.current
        let title = r.title.isEmpty ? "Reminder" : r.title
        var suffix = ""
        if !r.listTitle.isEmpty,
           r.listTitle.caseInsensitiveCompare(defaultList) != .orderedSame,
           r.listTitle.caseInsensitiveCompare("Reminders") != .orderedSame {
            suffix += " · \(r.listTitle)"
        }
        if r.isRecurring {
            suffix += " ↻"
        }
        guard let due = r.dueDate else {
            return "[No date] \(title)\(suffix)"
        }
        let delta = cal.dateComponents([.day], from: today, to: cal.startOfDay(for: due)).day ?? 0
        let isLate = r.hasTime ? (due < now) : (due < today)
        if isLate {
            if delta == 0, r.hasTime {
                return "[Late \(twelveHour(due))] \(title)\(suffix)"
            }
            return "[Late] \(title)\(suffix)"
        }
        if delta == 0 {
            return (r.hasTime ? "[\(twelveHour(due))] " : "[Today] ") + title + suffix
        }
        if delta == 1 {
            return (r.hasTime ? "[Tmrw \(twelveHour(due))] " : "[Tmrw] ") + title + suffix
        }
        let dayFmt = DateFormatter()
        dayFmt.locale = Locale(identifier: "en_US_POSIX")
        dayFmt.dateFormat = delta < 7 ? "EEE" : "MMM d"
        let dayLabel = dayFmt.string(from: due)
        return (r.hasTime ? "[\(dayLabel) \(twelveHour(due))] " : "[\(dayLabel)] ") + title + suffix
    }

    static func configDueSummary(_ r: ReminderRecord) -> String {
        guard let due = r.dueDate else { return "No date" }
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = r.hasTime ? "EEE MMM d, h:mm a" : "EEE MMM d"
        return f.string(from: due) + (r.hasTime ? "" : " (all day)")
    }

    @MainActor
    private func refreshOpenListIfShowing(requestId: String? = nil) async {
        guard let menu, menu.isRemindersOnGlass, glassPage == .list else { return }
        let page = await listPage(resetPage: false)
        if let requestId {
            menu.sendList(page.list, requestId: requestId)
        } else {
            menu.sendCurrent(page.list)
        }
    }

    @MainActor
    func listPage(resetPage: Bool = false) async -> (list: [String: Any], ids: [String?]) {
        if resetPage {
            glassPage = .list
            listPageIndex = 0
            transientListNotice = nil
        }
        let notice = transientListNotice
        transientListNotice = nil

        guard store.authorized else {
            pageRowActions = []
            return (["title": "REMINDERS · SETUP", "items": ["Allow Reminders for JOAT Brain in Settings."],
                     "hint": CapabilityMenu.backHint], [])
        }
        let open = await store.incompleteRecords()
        openRecordsSnapshot = open
        syncDuesFromStore(open: open)

        if open.isEmpty {
            glassPage = .list
            pageRowActions = ["new"]
            let hintPrefix = notice.map { "\($0) · " } ?? ""
            return ([
                "title": "REMINDERS · EMPTY",
                "items": ["+ New reminder"],
                "hint": "\(hintPrefix)tap: new reminder · " + CapabilityMenu.backHint,
                "selectable": true,
            ], [nil])
        }

        let now = Date()
        let cal = Calendar.current
        let today = cal.startOfDay(for: now)
        let dated = open.filter { $0.dueDate != nil }.sorted { $0.dueDate! < $1.dueDate! }
        let undated = open.filter { $0.dueDate == nil }
        func late(_ r: ReminderRecord) -> Bool {
            guard let due = r.dueDate else { return false }
            return r.hasTime ? due < now : due < today
        }
        let lateCount = dated.filter(late).count
        let defaultList = store.defaultListTitle()

        let ordered = dated + undated
        let totalPages = max(1, (ordered.count + Self.listPageSize - 1) / Self.listPageSize)
        listPageIndex = max(0, min(listPageIndex, totalPages - 1))
        let start = listPageIndex * Self.listPageSize
        let sliceEnd = min(start + Self.listPageSize, ordered.count)
        let shown = Array(ordered[start..<sliceEnd])

        var itemRows: [String] = ["+ New reminder"]
        var actions: [String] = ["new"]
        var ids: [String?] = [nil]

        for r in shown {
            let formatted = Self.glassListRow(r, today: today, now: now, defaultList: defaultList)
            itemRows.append(formatted.utf16Prefix(64))
            actions.append("item:\(r.id)")
            ids.append(r.id)
        }
        if listPageIndex > 0 {
            itemRows.append("▲ Previous reminders")
            actions.append("prev_page")
            ids.append(nil)
        }
        if sliceEnd < ordered.count {
            itemRows.append("▼ More reminders")
            actions.append("next_page")
            ids.append(nil)
        }

        glassPage = .list
        pageRowActions = actions

        let lateTag = lateCount > 0 ? " · \(lateCount) LATE" : ""
        let pageTag = totalPages > 1 ? " · \(listPageIndex + 1)/\(totalPages)" : ""
        let hintPrefix = notice.map { "\($0) · " } ?? ""
        return ([
            "title": "REMINDERS · \(open.count) OPEN\(lateTag)\(pageTag)",
            "items": itemRows,
            "hint": "\(hintPrefix)tap: inspect/act · " + CapabilityMenu.backHint,
            "selectable": true,
        ], ids)
    }

    func selectPageRow(index: Int, requestId: String?) {
        guard pageRowActions.indices.contains(index) else { return }
        let act = pageRowActions[index]
        switch act {
        case "new":
            promptNewReminderFromGlasses()
        case "prev_page":
            listPageIndex = max(0, listPageIndex - 1)
            Task { @MainActor in
                let page = await self.listPage(resetPage: false)
                self.menu?.sendList(page.list, requestId: requestId)
            }
        case "next_page":
            listPageIndex += 1
            Task { @MainActor in
                let page = await self.listPage(resetPage: false)
                self.menu?.sendList(page.list, requestId: requestId)
            }
        case let s where s.hasPrefix("item:"):
            let id = String(s.dropFirst("item:".count))
            showItemActions(id: id, requestId: requestId)
        case let s where s.hasPrefix("detail:"):
            let id = String(s.dropFirst("detail:".count))
            showItemDetail(id: id, requestId: requestId)
        case let s where s.hasPrefix("fast_complete:"):
            let id = String(s.dropFirst("fast_complete:".count))
            performFastComplete(id: id, requestId: requestId)
        case let s where s.hasPrefix("fast_snooze15:"):
            let id = String(s.dropFirst("fast_snooze15:".count))
            performFastSnooze(id: id, minutes: 15, requestId: requestId)
        case let s where s.hasPrefix("fast_snooze60:"):
            let id = String(s.dropFirst("fast_snooze60:".count))
            performFastSnooze(id: id, minutes: 60, requestId: requestId)
        case let s where s.hasPrefix("fast_tomorrow9:"):
            let id = String(s.dropFirst("fast_tomorrow9:".count))
            let cal = Calendar.current
            let tomorrow = cal.date(byAdding: .day, value: 1, to: cal.startOfDay(for: Date()))!
            let nineAM = cal.date(bySettingHour: ReminderTime.defaultHour, minute: 0, second: 0, of: tomorrow)!
            performFastReschedule(id: id, due: nineAM, notice: "Moved to 9 AM", requestId: requestId)
        case let s where s.hasPrefix("ask_delete:"):
            let id = String(s.dropFirst("ask_delete:".count))
            showDeleteConfirm(id: id, requestId: requestId)
        case let s where s.hasPrefix("cancel_delete:"):
            let id = String(s.dropFirst("cancel_delete:".count))
            showItemActions(id: id, requestId: requestId)
        case let s where s.hasPrefix("exec_delete:"):
            let id = String(s.dropFirst("exec_delete:".count))
            performFastDelete(id: id, requestId: requestId)
        case let s where s.hasPrefix("complete:"):
            let id = String(s.dropFirst("complete:".count))
            complete(identifier: id)
        case let s where s.hasPrefix("snooze15:"):
            let id = String(s.dropFirst("snooze15:".count))
            if let r = store.record(withIdentifier: id) { confirmSnoozeRecord(r, minutes: 15) }
        case let s where s.hasPrefix("snooze60:"):
            let id = String(s.dropFirst("snooze60:".count))
            if let r = store.record(withIdentifier: id) { confirmSnoozeRecord(r, minutes: 60) }
        case let s where s.hasPrefix("tomorrow9:"):
            let id = String(s.dropFirst("tomorrow9:".count))
            if let r = store.record(withIdentifier: id) { confirmRescheduleTomorrowMorning(r) }
        case let s where s.hasPrefix("voice_resched:"):
            let id = String(s.dropFirst("voice_resched:".count))
            promptRescheduleFromGlasses(id: id)
        case let s where s.hasPrefix("delete:"):
            let id = String(s.dropFirst("delete:".count))
            if let r = store.record(withIdentifier: id) { confirmDeleteRecord(r) }
        default:
            break
        }
    }

    func handleBack(requestId: String?) {
        switch glassPage {
        case .itemDetail(let id), .confirmDelete(let id):
            showItemActions(id: id, requestId: requestId)
        default:
            glassPage = .list
            Task { @MainActor in
                let page = await self.listPage(resetPage: false)
                self.menu?.sendList(page.list, requestId: requestId)
            }
        }
    }

    private func showItemActions(id: String, requestId: String?) {
        guard let r = store.record(withIdentifier: id), !r.isCompleted else {
            transientListNotice = "Already done"
            glassPage = .list
            Task { @MainActor in
                let page = await self.listPage(resetPage: false)
                self.menu?.sendList(page.list, requestId: requestId)
            }
            return
        }
        glassPage = .itemActions(id)
        let titleText = r.title.isEmpty ? "Reminder" : r.title
        let dueSummary = "Due: \(Self.configDueSummary(r)) · \(r.listTitle)" + (r.isRecurring ? " · Repeats" : "")
        var rows: [(String, String)] = [
            ("● \(titleText)", "detail:\(id)"),
            (dueSummary, "detail:\(id)"),
        ]
        if let rawNotes = r.notes?.split(whereSeparator: { $0.isWhitespace }).joined(separator: " "), !rawNotes.isEmpty {
            rows.append(("Note: \(rawNotes)", "detail:\(id)"))
        }
        rows += [
            ("✓ Mark complete", "fast_complete:\(id)"),
            ("Snooze · +15 min", "fast_snooze15:\(id)"),
            ("Delete reminder", "ask_delete:\(id)"),
            ("Snooze · +1 hour", "fast_snooze60:\(id)"),
            ("Tomorrow · 9:00 AM", "fast_tomorrow9:\(id)"),
            ("Reschedule by voice", "voice_resched:\(id)"),
        ]
        pageRowActions = rows.map(\.1)
        menu?.sendList([
            "title": "REMINDERS · ACTIONS",
            "items": rows.map(\.0),
            "hint": "tap: choose · left x2: back",
            "selectable": true,
            "planningNavigation": ["canGoBack": true, "selectedIndex": 0],
        ], requestId: requestId)
    }

    private func showItemDetail(id: String, requestId: String?) {
        guard let r = store.record(withIdentifier: id), !r.isCompleted else {
            handleBack(requestId: requestId)
            return
        }
        glassPage = .itemDetail(id)
        pageRowActions = []
        let titleText = r.title.isEmpty ? "Reminder" : r.title
        var lines: [String] = [
            titleText,
            "Due: \(Self.configDueSummary(r))",
            "List: \(r.listTitle)" + (r.isRecurring ? " · Repeats" : ""),
        ]
        if let notes = r.notes?.trimmingCharacters(in: .whitespacesAndNewlines), !notes.isEmpty {
            lines += ["", notes]
        }
        let body = lines.joined(separator: "\n")
        menu?.sendList([
            "title": "REMINDERS · DETAIL",
            "items": ReaderText.rows(body),
            "body": body,
            "hint": CapabilityMenu.backHint,
            "selectable": false,
            "planningNavigation": ["canGoBack": true, "selectedIndex": 0],
        ], requestId: requestId)
    }

    private func showDeleteConfirm(id: String, requestId: String?) {
        guard let r = store.record(withIdentifier: id), !r.isCompleted else {
            glassPage = .list
            Task { @MainActor in
                let page = await self.listPage(resetPage: false)
                self.menu?.sendList(page.list, requestId: requestId)
            }
            return
        }
        glassPage = .confirmDelete(id)
        let shortTitle = Self.fit(r.title.isEmpty ? "Reminder" : r.title, units: 42)
        let rows: [(String, String)] = [
            ("Delete “\(shortTitle)”", "exec_delete:\(id)"),
            ("Cancel", "cancel_delete:\(id)"),
        ]
        pageRowActions = rows.map(\.1)
        menu?.sendList([
            "title": "REMINDERS · DELETE?",
            "items": rows.map(\.0),
            "hint": "tap: confirm · " + CapabilityMenu.backHint,
            "selectable": true,
            "planningNavigation": ["canGoBack": true, "selectedIndex": 0],
        ], requestId: requestId)
    }

    private func performFastComplete(id: String, requestId: String?) {
        guard let target = store.record(withIdentifier: id), !target.isCompleted else {
            glassPage = .list
            Task { @MainActor in await self.refreshOpenListIfShowing(requestId: requestId) }
            return
        }
        let title = target.title.isEmpty ? "Reminder" : target.title
        do {
            _ = try store.completeRecord(id: id)
            dues.removeAll { $0.reminderId == id }
            saveDues()
            if lastDueReminderId == id { lastDueReminderId = nil }
            transientListNotice = "Completed"
            glassPage = .list
            finish("Completed Reminder: \(title).")
            Task { @MainActor in
                let page = await self.listPage(resetPage: false)
                self.menu?.sendList(page.list, requestId: requestId)
                await self.reloadPanel()
            }
        } catch {
            Log.add("fast reminder complete failed: \(error)")
            tell("Reminders did not complete the reminder.")
        }
    }

    private func performFastSnooze(id: String, minutes: Int, requestId: String?) {
        guard let target = store.record(withIdentifier: id), !target.isCompleted else {
            glassPage = .list
            Task { @MainActor in await self.refreshOpenListIfShowing(requestId: requestId) }
            return
        }
        let clamped = max(1, min(minutes, 7 * 24 * 60))
        let base = max(Date(), target.dueDate ?? Date())
        let next = base.addingTimeInterval(Double(clamped) * 60)
        performFastReschedule(id: id, due: next, notice: "Snoozed +\(clamped)m", requestId: requestId)
    }

    private func performFastReschedule(id: String, due rawDue: Date?, notice: String, requestId: String?) {
        guard let target = store.record(withIdentifier: id), !target.isCompleted else {
            glassPage = .list
            Task { @MainActor in await self.refreshOpenListIfShowing(requestId: requestId) }
            return
        }
        let title = target.title.isEmpty ? "Reminder" : target.title
        let due = rawDue.map { Date(timeIntervalSince1970: ($0.timeIntervalSince1970 / 60).rounded(.down) * 60) }
        let dueMs = due.map { Int($0.timeIntervalSince1970 * 1000) }
        let comps = due.map {
            Calendar.current.dateComponents([.calendar, .timeZone, .year, .month, .day, .hour, .minute], from: $0)
        }
        do {
            _ = try store.updateRecord(id: id, title: nil, due: .some(comps))
            dues.removeAll { $0.reminderId == id }
            if let dueMs {
                arm(DueItem(id: UUID().uuidString.lowercased(), reminderId: id,
                            title: title, dueMs: dueMs, alerted: false))
            } else {
                saveDues()
            }
            if lastDueReminderId == id { lastDueReminderId = nil }
            transientListNotice = notice
            glassPage = .list
            finish("\(notice): \(title).")
            Task { @MainActor in
                let page = await self.listPage(resetPage: false)
                self.menu?.sendList(page.list, requestId: requestId)
                await self.reloadPanel()
            }
        } catch {
            Log.add("fast reminder reschedule failed: \(error)")
            tell("Reminders did not update the reminder.")
        }
    }

    private func performFastDelete(id: String, requestId: String?) {
        let title = store.record(withIdentifier: id)?.title ?? "Reminder"
        do {
            try store.deleteRecord(id: id)
            dues.removeAll { $0.reminderId == id }
            saveDues()
            if lastDueReminderId == id { lastDueReminderId = nil }
            transientListNotice = "Deleted"
            glassPage = .list
            finish("Deleted Reminder: \(title).")
            Task { @MainActor in
                let page = await self.listPage(resetPage: false)
                self.menu?.sendList(page.list, requestId: requestId)
                await self.reloadPanel()
            }
        } catch {
            Log.add("fast reminder delete failed: \(error)")
            tell("Reminders did not delete the reminder.")
        }
    }

    private func presentDueActionMenu(for r: ReminderRecord) {
        menu?.claim("TASKS")
        glassPage = .dueActions(r.id)
        let rows: [(String, String)] = [
            ("✓ Mark complete", "complete:\(r.id)"),
            ("Snooze · 15 minutes", "snooze15:\(r.id)"),
            ("Snooze · 1 hour", "snooze60:\(r.id)"),
            ("Tomorrow · 9:00 AM", "tomorrow9:\(r.id)"),
        ]
        pageRowActions = rows.map(\.1)
        let shortTitle = String(r.title.prefix(20))
        menu?.sendCurrent([
            "title": "REMINDERS · DUE",
            "items": rows.map(\.0),
            "hint": "\(shortTitle) · tap: choose · left x2: back",
            "selectable": true,
            "planningNavigation": ["canGoBack": true, "selectedIndex": 0],
        ])
    }

    private func promptNewReminderFromGlasses() {
        guard let prompts else { return }
        prompts.ask(
            "What should I remind you about, and when?",
            ownerKind: "capability",
            ownerId: "rem-new-" + ConfirmGate.hex(6),
            field: "body",
            seconds: 40
        ) { [weak self] answer in
            guard let self else { return }
            let cleaned = (answer ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            guard !cleaned.isEmpty else { return }
            self.beginCreate(cleaned)
        }
    }

    private func promptRescheduleFromGlasses(id: String) {
        guard let prompts, let r = store.record(withIdentifier: id) else { return }
        let shortTitle = String(r.title.prefix(36))
        prompts.ask(
            "When should I move “\(shortTitle)” to?",
            ownerKind: "capability",
            ownerId: "rem-move-" + ConfirmGate.hex(6),
            field: "when",
            seconds: 30
        ) { [weak self] answer in
            guard let self, let current = self.store.record(withIdentifier: id) else { return }
            let cleaned = (answer ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            guard !cleaned.isEmpty else { return }
            if ReminderTime.isExplicitNoDate(cleaned) {
                self.confirmRescheduleRecord(current, due: nil, verb: "Clear due date on")
            } else if let parsed = ReminderTime.parse(cleaned) {
                self.confirmRescheduleRecord(current, due: parsed.due, verb: "Reschedule")
            } else {
                self.tell("I didn't catch that time. Try saying tomorrow at 9 AM or in 30 minutes.")
            }
        }
    }

    // MARK: - iPhone Inspector Actions (direct user tap in JOAT Brain)

    @MainActor
    func createFromPhone(title rawTitle: String, due: Date?, listTitle: String? = nil) async -> String {
        let title = String(rawTitle.trimmingCharacters(in: .whitespacesAndNewlines).prefix(200))
        guard !title.isEmpty else { return "Enter a reminder title." }
        if !store.authorized {
            let granted = await store.requestAccess()
            if !granted { return "Allow Reminders for JOAT Brain in Settings first." }
        }
        let rounded = due.map { Date(timeIntervalSince1970: ($0.timeIntervalSince1970 / 60).rounded(.down) * 60) }
        let comps = rounded.map {
            Calendar.current.dateComponents([.calendar, .timeZone, .year, .month, .day, .hour, .minute], from: $0)
        }
        do {
            let saved = try store.createRecord(title: title, due: comps, listTitle: listTitle, notes: nil)
            if let rounded {
                let dueMs = Int(rounded.timeIntervalSince1970 * 1000)
                arm(DueItem(id: UUID().uuidString.lowercased(), reminderId: saved.id,
                            title: title, dueMs: dueMs, alerted: false))
            }
            await reloadPanel()
            return "Added “\(title)”."
        } catch {
            return "Could not save reminder: \(error.localizedDescription)"
        }
    }

    @MainActor
    func completeFromPhone(id: String) async {
        _ = try? store.completeRecord(id: id)
        dues.removeAll { $0.reminderId == id }
        saveDues()
        await reloadPanel()
    }

    @MainActor
    func snoozeFromPhone(id: String, minutes: Int) async {
        guard let r = store.record(withIdentifier: id) else { return }
        let base = max(Date(), r.dueDate ?? Date())
        let next = Date(timeIntervalSince1970: ((base.addingTimeInterval(Double(minutes) * 60)).timeIntervalSince1970 / 60).rounded(.down) * 60)
        let comps = Calendar.current.dateComponents([.calendar, .timeZone, .year, .month, .day, .hour, .minute], from: next)
        _ = try? store.updateRecord(id: id, title: nil, due: .some(comps))
        await reloadPanel()
    }

    @MainActor
    func deleteFromPhone(id: String) async {
        try? store.deleteRecord(id: id)
        dues.removeAll { $0.reminderId == id }
        saveDues()
        await reloadPanel()
    }
}

// MARK: - A batch from a note (productivity_actions.create_reminder_batch)

extension Reminders {
    struct BatchItem {
        var title: String
        var due: Date
        let origin: String
        var allDay: Bool = false
        var notes: String? = nil
    }

    struct BatchResult {
        var created = 0
        var already = 0
        var problems: [String] = []
        var declined = false
        var refused: String?
    }

    private static let originsKey = "joat.reminders.origins.v1"

    private var origins: [String: String] {
        get { UserDefaults.standard.dictionary(forKey: Self.originsKey) as? [String: String] ?? [:] }
        set { UserDefaults.standard.set(newValue, forKey: Self.originsKey) }
    }

    func isCreated(origin: String) -> Bool {
        guard let id = origins[origin] else { return false }
        return store.record(withIdentifier: id) != nil
    }

    func createBatch(_ items: [BatchItem], label: String, confirmed: Bool = false,
                     completion: @escaping (BatchResult) -> Void) {
        guard store.authorized else {
            completion(BatchResult(refused: "Allow Reminders for JOAT Brain in Settings, then ask again."))
            return
        }
        var result = BatchResult()
        let members = items.filter { item in
            if isCreated(origin: item.origin) { result.already += 1; return false }
            return true
        }
        guard !members.isEmpty else { completion(result); return }
        let count = members.count
        let head = "Add \(count) reminder\(count == 1 ? "" : "s") from “"
        let source = label.split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
        let prompt = head + Self.fit(source.isEmpty ? "Untitled" : source,
                                     units: ConfirmGate.promptMaxUnits - (head + "”?").utf16.count) + "”?"
        let children = members.map { m in
            ConfirmGate.sha256("\(m.title)|\(Int(m.due.timeIntervalSince1970 / 60))|\(m.allDay)|\(m.origin)")
        }
        let payload = "reminders.create_batch|" + children.joined(separator: ",") + "|" + ConfirmGate.hex(16)
        let decide: (@escaping (ConfirmGate.Outcome) -> Void) -> Void = { [confirm] answer in
            if confirmed { answer(.accepted) } else { confirm.ask(prompt: prompt, payload: payload, completion: answer) }
        }
        decide { [weak self] outcome in
            guard let self else { return }
            switch outcome {
            case .declined:
                result.declined = true
                completion(result)
            case .unverified:
                result.declined = true
                result.refused = "Reminders were not added because confirmation could not be verified."
                completion(result)
            case .accepted:
                var map = self.origins
                for m in members {
                    let due = Date(timeIntervalSince1970: (m.due.timeIntervalSince1970 / 60).rounded(.down) * 60)
                    let comps = m.allDay
                        ? Calendar.current.dateComponents([.calendar, .year, .month, .day], from: due)
                        : Calendar.current.dateComponents([.calendar, .timeZone, .year, .month, .day, .hour, .minute], from: due)
                    do {
                        let cleanedNotes = m.notes?.trimmingCharacters(in: .whitespacesAndNewlines)
                        let saved = try self.store.createRecord(
                            title: m.title,
                            due: comps,
                            listTitle: nil,
                            notes: (cleanedNotes?.isEmpty == false) ? cleanedNotes : nil
                        )
                        let back = self.store.record(withIdentifier: saved.id)
                        let landed = m.allDay
                            ? back?.dueComponents.map { $0.year == comps.year && $0.month == comps.month && $0.day == comps.day && !back!.hasTime } ?? false
                            : back?.dueDate.map({ Int($0.timeIntervalSince1970 / 60) }) == Int(due.timeIntervalSince1970 / 60)
                        guard let back, back.title == m.title, landed else {
                            result.problems.append("“\(m.title)” may have been created. Check Reminders before retrying.")
                            continue
                        }
                        if !m.allDay {
                            let dueMs = Int(due.timeIntervalSince1970 * 1000)
                            self.arm(DueItem(id: UUID().uuidString.lowercased(), reminderId: back.id,
                                             title: m.title, dueMs: dueMs, alerted: false))
                        }
                        map[m.origin] = back.id
                        result.created += 1
                    } catch {
                        Log.add("batch reminder failed: \(error)")
                        result.problems.append("Reminders did not create “\(m.title)”.")
                    }
                }
                self.origins = map
                Task { @MainActor in await self.reloadPanel() }
                completion(result)
            }
        }
    }
}
