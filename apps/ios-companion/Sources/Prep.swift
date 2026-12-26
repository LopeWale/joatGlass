import Foundation

/// Prep notes, modelled on Even's Conversate prep workflow: a prep
/// note is a folder. It holds typed notes, files (shared to JOAT Brain or
/// picked in it), links and notebook pages, as many as the conversation
/// needs. Claude turns all of it into talking points for the glasses, and the
/// AI cues answer from all of it while a QuickNote records.
///
/// Even: create a Prep Note by typing preparation details, uploading
/// supporting files, or both ("Add notes or upload documents to automatically
/// generate Prep Notes"); then select the Prep Note to start Conversate with
/// it, or start without one. One prep note is in use at a time: picked in
/// JOAT Brain's Prep tab, or on the glasses when a QuickNote starts. Kept in
/// Documents/prep.json.
final class Prep: ObservableObject {
    static let trashRetentionSeconds: TimeInterval = 30 * 86_400

    /// One thing in a prep note: a file, a link, typed notes, a notebook page.
    struct Item: Codable, Identifiable, Equatable {
        let id: String
        var title: String
        /// Where it came from: "PDF · budget.pdf", "Link · example.com", "Typed".
        var source: String
        var text: String
        var added: Date
    }

    struct Note: Codable, Identifiable, Equatable {
        let id: String
        var title: String
        /// The wearer named it: Claude's title doesn't replace it.
        var named: Bool
        var items: [Item]
        /// From everything in it, made again when an item comes or goes.
        var points: [String]
        var added: Date
        var updated: Date
        var deletedAt: Date? = nil

        /// Everything in it for Claude, each item under its own heading. Each
        /// gets an even share of the cap; a short one leaves its share to the rest.
        var material: String {
            var budget = PrepExtract.maxChars
            var share: [String: Int] = [:]
            var left = items.sorted { $0.text.count < $1.text.count }
            while !left.isEmpty {
                let each = budget / left.count
                let item = left.removeFirst()
                let take = min(item.text.count, each)
                share[item.id] = take
                budget -= take
            }
            return items.map { "## \($0.title) (\($0.source))\n\(String($0.text.prefix(share[$0.id] ?? 0)))" }
                .joined(separator: "\n\n")
        }

        /// "3 items · 6 talking points"
        var summary: String {
            let things = items.count == 1 ? "1 item" : "\(items.count) items"
            return points.isEmpty ? "\(things) · no talking points yet" : "\(things) · \(points.count) talking points"
        }
    }

    /// The prep notes from before they were folders: one file, link or
    /// typed note each.
    private struct OldDoc: Codable {
        let id: String
        var title: String
        var source: String
        var text: String
        var points: [String]
        var added: Date
    }

    private struct Stored: Codable {
        var notes: [Note]?
        var docs: [OldDoc]?
        var activeId: String?
    }

    private var allNotes: [Note] = []
    @Published private(set) var notes: [Note] = []
    @Published private(set) var trashedNotes: [Note] = []
    @Published private(set) var activeId: String?
    /// What JOAT Brain is doing ("Reading budget.pdf…", "Making talking points…").
    @Published private(set) var status = ""

    /// The prep note in use: the one picked, else the newest.
    var active: Note? { notes.first { $0.id == activeId } ?? notes.first }

    private let file: URL
    private let aiEnabled: Bool
    /// Talking points being made, by prep note (made again if it changed meanwhile).
    private var making: [String: Int] = [:]
    private var changes: [String: Int] = [:]

    convenience init(claude: ClaudeLink, directory: URL? = nil) {
        self.init(
            directory: directory,
            aiEnabled: (claude === OnPhoneAI.shared.claude) ? true : claude.configured
        )
    }

    init(directory: URL? = nil, aiEnabled: Bool = true) {
        self.aiEnabled = aiEnabled
        file = (directory ?? FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0])
            .appendingPathComponent("prep.json")
        guard let data = try? Data(contentsOf: file) else { return }
        let d = JSONDecoder()
        d.dateDecodingStrategy = .iso8601
        do {
            let s = try d.decode(Stored.self, from: data)
            activeId = s.activeId
            if let saved = s.notes {
                allNotes = saved
                syncPublishedNotes()
            } else if let docs = s.docs {
                // Each earlier prep becomes a prep note holding it (the
                // wearer's choice), with the same id, so the one in use stays.
                allNotes = docs.map { doc in
                    Note(id: doc.id, title: doc.title, named: false,
                         items: [Item(id: UUID().uuidString.lowercased(), title: doc.title, source: doc.source,
                                      text: doc.text, added: doc.added)],
                         points: doc.points, added: doc.added, updated: doc.added)
                }
                syncPublishedNotes()
                persist()
                Log.add("prep: \(docs.count) earlier prep\(docs.count == 1 ? "" : "s") became prep notes")
            }
            purgeExpiredTrash()
        } catch { SafeStore.quarantine(file, error) }
    }

    private func syncPublishedNotes() {
        notes = allNotes.filter { $0.deletedAt == nil }
        trashedNotes = allNotes
            .filter { $0.deletedAt != nil }
            .sorted { ($0.deletedAt ?? .distantPast) > ($1.deletedAt ?? .distantPast) }
        if let aid = activeId, !notes.contains(where: { $0.id == aid }) {
            activeId = notes.first?.id
        }
    }

    @discardableResult
    private func persist() -> Bool {
        let e = JSONEncoder()
        e.dateEncodingStrategy = .iso8601
        do {
            try e.encode(Stored(notes: allNotes, docs: nil, activeId: activeId))
                .write(to: file, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
        } catch {
            status = "Couldn’t save Prep to this device. Check available storage."
            Log.add("prep save failed: \(error)")
            return false
        }
        return true
    }

    // MARK: - Prep notes

    /// A new, empty prep note, now in use. Returns its id.
    @discardableResult
    func create(title: String? = nil) -> String {
        let name = title?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let now = Date()
        let note = Note(id: UUID().uuidString.lowercased(), title: name.isEmpty ? Self.untitled(now) : String(name.prefix(60)),
                        named: !name.isEmpty, items: [], points: [], added: now, updated: now)
        allNotes.insert(note, at: 0)
        activeId = note.id
        syncPublishedNotes()
        persist()
        Log.add("prep: new prep note “\(note.title)”")
        return note.id
    }

    static func untitled(_ date: Date) -> String {
        "Prep " + date.formatted(date: .abbreviated, time: .shortened)
    }

    func rename(_ id: String, to title: String) {
        let name = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty, let i = allNotes.firstIndex(where: { $0.id == id && $0.deletedAt == nil }) else { return }
        allNotes[i].title = String(name.prefix(60))
        allNotes[i].named = true
        syncPublishedNotes()
        persist()
    }

    func select(_ id: String) {
        guard notes.contains(where: { $0.id == id }) else { return }
        activeId = id
        persist()
    }

    func softDelete(_ id: String) {
        guard let i = allNotes.firstIndex(where: { $0.id == id && $0.deletedAt == nil }) else { return }
        allNotes[i].deletedAt = Date()
        syncPublishedNotes()
        persist()
    }

    func remove(_ id: String) {
        softDelete(id)
    }

    func restore(_ id: String) {
        guard let i = allNotes.firstIndex(where: { $0.id == id && $0.deletedAt != nil }) else { return }
        allNotes[i].deletedAt = nil
        allNotes[i].updated = Date()
        if activeId == nil { activeId = id }
        syncPublishedNotes()
        persist()
    }

    func permanentDelete(_ id: String) {
        let before = allNotes.count
        allNotes.removeAll { $0.id == id }
        guard allNotes.count != before else { return }
        syncPublishedNotes()
        persist()
    }

    func emptyTrash() {
        let before = allNotes.count
        allNotes.removeAll { $0.deletedAt != nil }
        guard allNotes.count != before else { return }
        syncPublishedNotes()
        persist()
    }

    func purgeExpiredTrash(now: Date = Date()) {
        let before = allNotes.count
        allNotes.removeAll { note in
            guard let deletedAt = note.deletedAt else { return false }
            return now.timeIntervalSince(deletedAt) > Self.trashRetentionSeconds
        }
        syncPublishedNotes()
        if allNotes.count != before {
            persist()
        }
    }

    func removeItem(_ itemId: String, from noteId: String) {
        guard let i = allNotes.firstIndex(where: { $0.id == noteId && $0.deletedAt == nil }) else { return }
        guard allNotes[i].items.contains(where: { $0.id == itemId }) else { return }
        let previous = allNotes[i]
        allNotes[i].items.removeAll { $0.id == itemId }
        allNotes[i].points = []
        allNotes[i].updated = Date()
        guard persist() else {
            allNotes[i] = previous
            return
        }
        syncPublishedNotes()
        makePoints(noteId)
    }

    // MARK: - Adding (nil: a new prep note for it)

    /// A file shared to JOAT Brain (Share › JOAT Brain) or picked in it.
    func addFile(_ url: URL, to noteId: String?) {
        let name = url.lastPathComponent
        status = "Reading \(name)…"
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        do {
            let text = try PrepExtract.text(fromFile: url)
            let kind = url.pathExtension.isEmpty ? "File" : url.pathExtension.uppercased()
            add(Item(id: Self.newId(), title: String(url.deletingPathExtension().lastPathComponent.prefix(60)),
                     source: "\(kind) · \(name)", text: text, added: Date()), to: noteId)
        } catch {
            status = "\(name): \(error)"
            Log.add("prep: \(name) unreadable: \(error)")
        }
        Self.dropInboxCopy(url)
    }

    /// A shared file's copy in Documents/Inbox isn't kept twice (or at all,
    /// when sharing it was cancelled).
    static func dropInboxCopy(_ url: URL) {
        if url.path.contains("/Documents/Inbox/") { try? FileManager.default.removeItem(at: url) }
    }

    /// A link: the page is fetched now and its text kept.
    func addLink(_ url: URL, to noteId: String?) {
        status = "Reading \(url.host ?? "the link")…"
        Task { @MainActor in
            do {
                let page = try await PrepExtract.text(fromLink: url)
                self.add(Item(id: Self.newId(), title: String(page.title.prefix(60)), source: "Link · \(url.host ?? url.absoluteString)",
                              text: page.text, added: Date()), to: noteId)
            } catch {
                self.status = "\(url.host ?? "Link"): \(error)"
                Log.add("prep: link unreadable: \(error)")
            }
        }
    }

    /// Typed or pasted notes, or a notebook page (title and source given).
    @discardableResult
    func addText(_ text: String, title: String = "Notes", source: String = "Typed", to noteId: String?) -> Bool {
        do {
            return add(Item(id: Self.newId(), title: String(title.prefix(60)), source: source, text: try PrepExtract.tidy(text),
                     added: Date()), to: noteId)
        } catch {
            status = "\(error)"
            return false
        }
    }

    /// Whatever is on the clipboard: a link, or text.
    func paste(_ string: String?, url: URL?, to noteId: String?) {
        if let url, url.scheme?.hasPrefix("http") == true { addLink(url, to: noteId); return }
        let s = (string ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        if let u = URL(string: s), u.scheme?.hasPrefix("http") == true, !s.contains(" ") { addLink(u, to: noteId); return }
        guard !s.isEmpty else { status = "The clipboard is empty."; return }
        addText(s, title: "Pasted notes", source: "Pasted", to: noteId)
    }

    private static func newId() -> String { UUID().uuidString.lowercased() }

    @discardableResult
    private func add(_ item: Item, to noteId: String?) -> Bool {
        let before = allNotes
        let previousActive = activeId
        let id: String
        if let noteId {
            guard allNotes.contains(where: { $0.id == noteId && $0.deletedAt == nil }) else {
                status = "Import cancelled because the prep note was deleted."
                return false
            }
            id = noteId
        } else {
            // Save the new folder with its first item in a single write.
            id = Self.newId()
            let now = Date()
            allNotes.insert(Note(id: id, title: item.title, named: false, items: [], points: [],
                                 added: now, updated: now), at: 0)
            activeId = id
        }
        guard let i = allNotes.firstIndex(where: { $0.id == id && $0.deletedAt == nil }) else { return false }
        allNotes[i].items.append(item)
        allNotes[i].points = []
        allNotes[i].updated = Date()
        guard persist() else {
            allNotes = before
            activeId = previousActive
            return false
        }
        syncPublishedNotes()
        Log.add("prep: added \(item.source) (\(item.text.count) chars) to “\(allNotes[i].title)”")
        makePoints(id)
        return true
    }

    // MARK: - Talking points

    /// From everything in the prep note. If it changes while they're being
    /// made, they're made again.
    private func makePoints(_ id: String) {
        changes[id, default: 0] += 1
        guard let note = allNotes.first(where: { $0.id == id && $0.deletedAt == nil }) else { return }
        guard !note.items.isEmpty else {
            if let i = allNotes.firstIndex(where: { $0.id == id }) {
                allNotes[i].points = []
                syncPublishedNotes()
            }
            persist()
            return
        }
        guard aiEnabled && OnPhoneAI.shared.anyConfigured else {
            status = "Added. Talking points need Apple Intelligence, Gemini, or Claude on this phone."
            return
        }
        guard making[id] == nil else { return }
        let asked = changes[id] ?? 0
        making[id] = asked
        status = "Making talking points…"
        OnPhoneAI.shared.complete(instructions: Self.pointsInstructions, text: note.material) { [weak self] result in
            guard let self else { return }
            self.making[id] = nil
            guard let i = self.allNotes.firstIndex(where: { $0.id == id && $0.deletedAt == nil }) else { return }
            guard self.changes[id] == asked else {
                self.makePoints(id)
                return
            }
            switch result {
            case .success(let reply):
                let parsed = Self.parsePoints(reply)
                if let t = parsed.title, !self.allNotes[i].named { self.allNotes[i].title = t }
                self.allNotes[i].points = parsed.points
                self.status = "Ready: \(self.allNotes[i].title), \(parsed.points.count) talking points."
                Log.add("prep points: \(parsed.points.count) for “\(self.allNotes[i].title)” from \(self.allNotes[i].items.count) items")
            case .failure(let error):
                self.status = "Added without talking points: \(error)"
            }
            self.syncPublishedNotes()
            self.persist()
        }
    }

    static let pointsInstructions = """
    The wearer will have a conversation and has given you their prep material: one or more items, \
    each under its own heading. Write the briefing they will read on smart glasses during it, \
    drawing on all of the items.
    First line: TITLE: a name for this material, at most 30 characters.
    Then up to 8 lines, each starting with "- ": one talking point each, at most 80 characters: \
    the facts, numbers, names, goals and questions that matter most, most important first.
    Use only the material. Plain text: no markdown besides the dashes, no other lines.
    """

    static func parsePoints(_ reply: String) -> (title: String?, points: [String]) {
        var title: String?
        var points: [String] = []
        for raw in reply.split(whereSeparator: { $0.isNewline }) {
            let line = raw.trimmingCharacters(in: .whitespaces).replacingOccurrences(of: "**", with: "")
            if line.uppercased().hasPrefix("TITLE:") {
                let t = line.dropFirst(6).trimmingCharacters(in: .whitespaces)
                if !t.isEmpty { title = String(t.prefix(40)) }
            } else if line.hasPrefix("- ") || line.hasPrefix("• ") || line.hasPrefix("* ") {
                let p = line.dropFirst(2).trimmingCharacters(in: .whitespaces)
                if !p.isEmpty, points.count < 8 { points.append(Hud.shorten(p, limit: 90)) }
            }
        }
        return (title, points)
    }
}
