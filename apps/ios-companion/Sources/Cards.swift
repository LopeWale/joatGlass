import Foundation
import Combine

/// Preferences apply to the iPhone's own card stream. System Bluetooth
/// sharing goes directly from iOS to the accessory and bypasses this store.
enum GlassAlerts {
    static let enabled = "joat.alerts.enabled"
    static let popups = "joat.alerts.popups"
    static let filter = "joat.alerts.filter"
    static let reconnect = "joat.alerts.reconnect"
    static let shortcutNames = "joat.alerts.shortcutNames"
    private static let receivedNames = "joat.alerts.receivedApps"
    static let phonePrefix = "iPhone · "

    static func sourceKey(_ channel: String) -> String {
        "joat.alerts.source." + channel.lowercased()
    }

    static func isEnabled(in store: UserDefaults = .standard) -> Bool {
        store.object(forKey: enabled) as? Bool != false
    }

    static func defaultAllowed(_ channel: String) -> Bool {
        // Existing Messages cards came from Mac sync. Require explicit opt-in.
        channel.lowercased() != "messages"
    }

    static func allows(_ channel: String, in store: UserDefaults = .standard) -> Bool {
        guard isEnabled(in: store) else { return false }
        return store.object(forKey: sourceKey(channel)) as? Bool ?? defaultAllowed(channel)
    }

    static func showPopups(in store: UserDefaults = .standard) -> Bool {
        store.object(forKey: popups) as? Bool != false
    }

    static let phoneMessages = phonePrefix + "Messages"

    static func cleanName(_ raw: String) -> String {
        String(raw.split(whereSeparator: { $0.isWhitespace }).joined(separator: " ").prefix(32))
    }

    // Only iPhone alert channels identify apps. Card.source may be a contact,
    // group or subject, and the unprefixed Messages channel belongs to Mac sync.
    static func receivedApps(in store: UserDefaults = .standard, matching query: String = "") -> [String] {
        let search = query.trimmingCharacters(in: .whitespacesAndNewlines)
        return (store.stringArray(forKey: receivedNames) ?? [])
            .filter { search.isEmpty || $0.localizedStandardContains(search) }
            .sorted { $0.localizedStandardCompare($1) == .orderedAscending }
    }

    static func observePhoneChannels(_ channels: [String], in store: UserDefaults = .standard) {
        var names = store.stringArray(forKey: receivedNames) ?? []
        let count = names.count
        var known = Set(names.map { $0.lowercased() })
        for channel in channels where channel.hasPrefix(phonePrefix) {
            let name = String(channel.dropFirst(phonePrefix.count))
            guard !name.isEmpty, name == cleanName(name), known.insert(name.lowercased()).inserted else { continue }
            names.append(channel.lowercased() == phoneMessages.lowercased() ? "Messages" : name)
        }
        if names.count != count { store.set(names, forKey: receivedNames) }
    }

    static func register(_ raw: String, in store: UserDefaults = .standard) -> String? {
        let name = cleanName(raw)
        guard !name.isEmpty else { return nil }
        var names = store.stringArray(forKey: shortcutNames) ?? []
        if let existing = names.first(where: { $0.lowercased() == name.lowercased() }) { return existing }
        names.append(name)
        store.set(names, forKey: shortcutNames)
        return name
    }
}

/// JOAT's own notifications on the phone, and the resting dashboard's margin
/// facts. Ports, by file:
///   channels/cards.py     Card, CardLog (100 kept, read/unread by card id,
///                         persistent origin tombstones across reconnects)
///   services/session.py   the Main card, the Tray's two previous rows,
///                         notification_stack → hud.notifications
///   services/ambient.py   hud.ambient: temperature, sky word, unread count
///   capabilities.py       the Notifications page (list, detail, clear)
///
/// What the phone cannot do: read other apps' notifications. These cards are
/// the ones JOAT itself raises (Pomodoro, reminders), Gmail arrivals, and
/// texts relayed from the Mac or Shortcuts automations (Messages.swift).
final class Cards: BrainFeature, ObservableObject {
    let name = "cards"
    let uplinkKinds: Set<String> = ["input", "location"]

    struct Card: Codable, Equatable {
        let id: String
        let source: String
        let channel: String
        let summary: String
        let body: String
        let at: Date
        var originId: String? = nil

        /// cards.py Card.render: who, then what.
        var render: String {
            var header = source.isEmpty ? channel : source
            if !channel.isEmpty, channel.lowercased() != header.lowercased() { header += " · \(channel)" }
            return "\(Hud.shorten(header))\n\(Hud.shorten(summary))"
        }

        /// cards.py Card.home_row: "Source · age · headline".
        func homeRow(now: Date = Date()) -> String {
            let headline = String(summary.split(whereSeparator: { $0.isWhitespace }).joined(separator: " ").prefix(96))
            return "\(source.isEmpty ? channel : source) · \(Cards.age(at, now: now)) · \(headline)"
        }
    }

    private struct PersistedStore: Codable {
        var entries: [Card]
        var acknowledged: [String]
        var dismissedOriginIds: [String]
        var review: [Card]?
    }

    static let storeKey = "joat.cards.store.v2"
    /// Matched 1:1 across `hud.notifications`, `hud.ambient`, and `NOTIFICATIONS` list.
    static let keep = 100
    /// Room for a whole email. The glasses scroll it, so only an extreme text is cut.
    static let longestBody = 8_000
    static let dismissedOriginKeep = 200

    private let link: PluginLink
    private let defaults: UserDefaults
    private(set) var entries: [Card] = []
    // Kept separately so filtered items never evict the visible inbox.
    @Published private(set) var review: [Card] = []
    private var acknowledged: Set<String> = []
    /// Bounded FIFO tombstones of dismissed `originId`s so reconnecting the
    /// plugin or restarting JOAT Brain never resurrects dismissed notifications.
    private(set) var dismissedOriginIds: [String] = []
    /// The card Main is showing; the tray lists the ones before it.
    private var mainCardId: String?
    /// Invoked whenever active notification card(s) are acknowledged by the wearer
    /// so upstream channels (`Messages`, `Mail`) can sync their read state too.
    var onAcknowledgeCards: (([Card]) -> Void)?

    init(link: PluginLink, defaults: UserDefaults = .standard) {
        self.link = link
        self.defaults = defaults
        loadPersisted()
    }

    private func loadPersisted() {
        guard let data = defaults.data(forKey: Self.storeKey) else { return }
        do {
            let decoded = try JSONDecoder().decode(PersistedStore.self, from: data)
            entries = Array(decoded.entries.suffix(Self.keep))
            review = Array((decoded.review ?? []).suffix(Self.keep))
            GlassAlerts.observePhoneChannels((entries + review).map(\.channel), in: defaults)
            acknowledged = Set(decoded.acknowledged).intersection(entries.map(\.id))
            var seen = Set<String>()
            var dedupedOrigins: [String] = []
            for raw in decoded.dismissedOriginIds.reversed() {
                let clean = raw.trimmingCharacters(in: .whitespacesAndNewlines)
                if !clean.isEmpty, seen.insert(clean).inserted {
                    dedupedOrigins.append(clean)
                }
            }
            dismissedOriginIds = Array(dedupedOrigins.reversed().suffix(Self.dismissedOriginKeep))
        } catch {
            if defaults === UserDefaults.standard {
                SafeStore.quarantine(defaultsKey: Self.storeKey, data, error)
            } else {
                defaults.removeObject(forKey: Self.storeKey)
            }
        }
    }

    private static func fitBody(_ text: String) -> String {
        text.count > longestBody ? text.prefix(longestBody - 1) + "…" : text
    }

    private func recordDismissedOrigin(_ originId: String?) {
        guard let clean = originId?.trimmingCharacters(in: .whitespacesAndNewlines),
              !clean.isEmpty else { return }
        if let idx = dismissedOriginIds.firstIndex(of: clean) {
            dismissedOriginIds.remove(at: idx)
        }
        dismissedOriginIds.append(clean)
        if dismissedOriginIds.count > Self.dismissedOriginKeep {
            dismissedOriginIds.removeFirst(dismissedOriginIds.count - Self.dismissedOriginKeep)
        }
    }

    private func persist() {
        let payload = PersistedStore(
            entries: entries,
            acknowledged: Array(acknowledged).sorted(),
            dismissedOriginIds: dismissedOriginIds, review: review
        )
        if let data = try? JSONEncoder().encode(payload) {
            defaults.set(data, forKey: Self.storeKey)
        }
    }

    // MARK: - Raising a card

    var filtering: Bool { defaults.bool(forKey: GlassAlerts.filter) }

    @MainActor
    func receivePhoneText(from: String, message: String, group: String?, connected: () -> Bool) async {
        let channel = GlassAlerts.phoneMessages
        let body = message.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !body.isEmpty else { return }
        GlassAlerts.observePhoneChannels([channel], in: defaults)
        guard allows(channel) else { return }
        let sender = from.trimmingCharacters(in: .whitespacesAndNewlines)
        let thread = group?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let handle = Messages.looksLikeHandle(sender)
        let contact = handle ? Recipients.name(forHandle: sender) : nil
        let display = contact ?? (sender.isEmpty ? "Unknown" : sender)
        let summary = thread.isEmpty ? body : "\(display): \(body)"
        let screen = filtering && thread.isEmpty && handle && contact == nil
        guard let id = post(source: thread.isEmpty ? display : thread, channel: channel,
                            summary: summary, body: summary, presentNow: connected(), held: screen),
              screen else { return }
        let spam: Bool? = await withCheckedContinuation { cont in
            SpamCheck.check(from: display, saved: false, body: body) { cont.resume(returning: $0) }
        }
        if !filtering || spam != true { restore(id, presentNow: connected()) }
    }

    @discardableResult
    func post(
        source: String,
        channel: String,
        summary: String,
        body: String = "",
        at: Date = Date(),
        originId: String? = nil,
        presentNow: Bool = true,
        held: Bool = false
    ) -> String? {
        guard allows(channel) else { return nil }
        let cleanOrigin: String? = {
            guard let raw = originId?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !raw.isEmpty else { return nil }
            return raw
        }()
        if let cleanOrigin {
            if dismissedOriginIds.contains(cleanOrigin)
                || entries.contains(where: { $0.originId == cleanOrigin })
                || review.contains(where: { $0.originId == cleanOrigin }) { return nil }
        }
        let card = Card(
            id: UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased(),
            source: source,
            channel: channel,
            summary: Self.fitBody(summary),
            body: Self.fitBody(body),
            at: at,
            originId: cleanOrigin
        )
        if held {
            review = Array((review + [card]).suffix(Self.keep))
            persist()
        } else {
            deliver(card, presentNow: presentNow, popupAllowed: true)
        }
        return card.id
    }

    @discardableResult
    func restore(_ id: String, presentNow: Bool = false) -> Bool {
        guard let index = review.firstIndex(where: { $0.id == id }),
              allows(review[index].channel) else { return false }
        let card = review.remove(at: index)
        deliver(card, presentNow: true, popupAllowed: presentNow)
        return true
    }

    private func deliver(_ card: Card, presentNow: Bool, popupAllowed: Bool) {
        entries.append(card)
        if entries.count > Self.keep { entries.removeFirst(entries.count - Self.keep) }
        acknowledged.formIntersection(entries.map(\.id))
        persist()
        // Save before the poller advances its cursor, even while the G2 is
        // offline. pluginConnected publishes the saved stack without a replay storm.
        guard presentNow else { return }
        present(card, popupAllowed: popupAllowed)
    }

    func presentSaved(_ id: String, connected: Bool) -> Bool {
        if review.contains(where: { $0.id == id }) {
            return restore(id, presentNow: connected)
        }
        guard let card = active.first(where: { $0.id == id }) else { return false }
        if connected { present(card, popupAllowed: true) }
        return true
    }

    private func present(_ card: Card, popupAllowed: Bool) {
        let popup = popupAllowed && GlassAlerts.showPopups(in: defaults)
        if popup { mainCardId = card.id }
        // Publish `hud.notifications` + `hud.ambient` BEFORE `hud.text` so the
        // plugin's `notificationStack` already holds the card's true `at`
        // timestamp, full `body`, and 1:1 unread count when `popNotification` renders!
        publish()
        guard popup else { return }
        link.send(["kind": "hud.text", "containerId": 2, "text": card.render,
                   "textColor": 3, "contentKind": "notification", "traceId": card.id])
        Log.recordMetric("g2 alert popup requested")
    }

    func allows(_ channel: String) -> Bool { GlassAlerts.allows(channel, in: defaults) }

    var active: [Card] { entries.filter { !acknowledged.contains($0.id) && allows($0.channel) } }

    func preferencesChanged() {
        if let id = mainCardId, !GlassAlerts.showPopups(in: defaults) || !active.contains(where: { $0.id == id }) {
            retire(id)
        }
        publish()
    }

    @discardableResult
    func acknowledge(_ id: String) -> Bool {
        guard let card = entries.first(where: { $0.id == id }) else { return false }
        let inserted = acknowledged.insert(id).inserted
        recordDismissedOrigin(card.originId)
        if inserted || card.originId != nil {
            persist()
        }
        return inserted
    }

    /// Acknowledge, retire, and publish all active cards matching `predicate`.
    @discardableResult
    func acknowledgeMatching(notifyDelegate: Bool = true, where predicate: (Card) -> Bool) -> [Card] {
        var matchedActive: [Card] = []
        var mutated = false
        for card in review where predicate(card) {
            recordDismissedOrigin(card.originId)
            mutated = true
        }
        if mutated { review.removeAll(where: predicate) }
        for card in entries where predicate(card) {
            let wasInserted = acknowledged.insert(card.id).inserted
            recordDismissedOrigin(card.originId)
            if wasInserted {
                matchedActive.append(card)
                mutated = true
            } else if card.originId != nil {
                mutated = true
            }
        }
        if mutated {
            persist()
        }
        if !matchedActive.isEmpty {
            matchedActive.map(\.id).forEach(retire)
            publish()
            if notifyDelegate {
                onAcknowledgeCards?(matchedActive)
            }
        }
        return matchedActive
    }

    /// Clear what the page showed, never a card that arrived after it.
    func dismiss(_ ids: [String]) {
        let idSet = Set(ids)
        var newlyDismissed: [Card] = []
        for card in active where idSet.contains(card.id) {
            let wasInserted = acknowledged.insert(card.id).inserted
            recordDismissedOrigin(card.originId)
            if wasInserted {
                newlyDismissed.append(card)
            }
        }
        persist()
        newlyDismissed.map(\.id).forEach(retire)
        publish()
        // Explicit inbox clear is local. Never send thread read receipts.
    }

    /// Retire only this card's Main presentation (capabilities._retire_notification).
    func retire(_ id: String) {
        link.send(["kind": "hud.text", "containerId": 2, "text": "", "contentKind": "notification", "traceId": id])
        if mainCardId == id { mainCardId = nil }
    }

    /// hud.notifications, the tray and the unread count, after any change.
    func publish() {
        let unread = active
        link.send(["kind": "hud.notifications",
                   "cards": unread.reversed().prefix(Self.keep).map { c -> [String: Any] in
                       let body = Self.fitBody(c.body.isEmpty ? c.summary : c.body)
                           .split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
                       return ["id": c.id, "app": String(c.channel.prefix(48)), "sender": String(c.source.prefix(48)),
                               "body": body, "at": Int(c.at.timeIntervalSince1970 * 1000), "urgent": false]
                   }])
        let previous = unread.reversed().filter { $0.id != mainCardId }.prefix(2)
        link.send(["kind": "hud.text", "containerId": 6, "text": previous.map { $0.homeRow() }.joined(separator: "\n")])
        publishAmbient()
    }

    // MARK: - BrainFeature

    func pluginConnected() {
        // A new connection has no identified Main card (reset_home_notification_identity).
        mainCardId = nil
        publish()
    }

    func handle(kind: String, message: [String: Any]) {
        switch kind {
        case "input":
            guard let event = message.object("event"), event.string("containerName") == "notification-dismiss",
                  let id = event.string("traceId") else { return }
            if let card = active.first(where: { $0.id == id }), acknowledge(id) {
                retire(id)
                publish()
                onAcknowledgeCards?([card])
            }
        case "location":
            if let lat = (message["latitude"] as? NSNumber)?.doubleValue,
               let lon = (message["longitude"] as? NSNumber)?.doubleValue {
                acceptPosition(lat, lon)
            }
        default:
            break
        }
    }

    // MARK: - Weather (services/ambient.py)

    static let refreshSeconds: TimeInterval = 900
    static let positionMaxAge: TimeInterval = 3600
    private var position: (Double, Double)?
    private var positionAt: Date?
    private var temperature = ""
    private var condition = ""
    private var fetchedAt: Date?
    private var fetching = false

    private func acceptPosition(_ lat: Double, _ lon: Double) {
        position = (lat, lon)
        positionAt = Date()
        if !fetching, fetchedAt.map({ Date().timeIntervalSince($0) >= Self.refreshSeconds }) ?? true {
            refreshWeather()
        }
    }

    private func publishAmbient() {
        if let at = positionAt, Date().timeIntervalSince(at) > Self.positionMaxAge {
            temperature = ""
            condition = ""
        }
        link.send(["kind": "hud.ambient", "temperature": temperature, "condition": condition,
                   "unread": max(0, min(999, active.count))])
    }

    private func refreshWeather() {
        guard let (lat, lon) = position else { return }
        fetching = true
        var c = URLComponents(string: "https://api.open-meteo.com/v1/forecast")!
        c.queryItems = [
            URLQueryItem(name: "latitude", value: String(format: "%.4f", lat)),
            URLQueryItem(name: "longitude", value: String(format: "%.4f", lon)),
            URLQueryItem(name: "current", value: "temperature_2m,weather_code"),
            URLQueryItem(name: "temperature_unit", value: "fahrenheit"),
        ]
        var request = URLRequest(url: c.url!, timeoutInterval: 8)
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue("JOAT-G2/0.1", forHTTPHeaderField: "User-Agent")
        URLSession.shared.dataTask(with: request) { [weak self] data, _, error in
            DispatchQueue.main.async {
                guard let self else { return }
                self.fetching = false
                guard error == nil, let data,
                      let doc = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                      let current = doc["current"] as? [String: Any],
                      let raw = (current["temperature_2m"] as? NSNumber)?.doubleValue else {
                    Log.add("ambient weather unavailable: \(error.map { "\($0)" } ?? "no temperature")")
                    return
                }
                self.temperature = "\(Int(raw.rounded()))f"
                self.condition = Self.sky[(current["weather_code"] as? NSNumber)?.intValue ?? -1] ?? ""
                self.fetchedAt = Date()
                Log.add("ambient weather \(self.temperature) \(self.condition)")
                self.publishAmbient()
            }
        }.resume()
    }

    /// ambient.py _SKY: WMO codes reduced to one margin word.
    static let sky: [Int: String] = [
        0: "clear", 1: "clear", 2: "cloudy", 3: "overcast", 45: "fog", 48: "fog",
        51: "drizzle", 53: "drizzle", 55: "drizzle", 56: "freezing", 57: "freezing",
        61: "rain", 63: "rain", 65: "heavy rain", 66: "freezing", 67: "freezing",
        71: "snow", 73: "snow", 75: "heavy snow", 77: "snow",
        80: "showers", 81: "showers", 82: "storm", 85: "snow", 86: "snow",
        95: "storm", 96: "storm", 99: "storm",
    ]

    /// capabilities._age
    static func age(_ at: Date, now: Date = Date()) -> String {
        let mins = max(0, Int(now.timeIntervalSince(at) / 60))
        if mins < 1 { return "now" }
        if mins < 60 { return "\(mins)m" }
        let hours = mins / 60
        return hours < 24 ? "\(hours)h" : "\(hours / 24)d"
    }
}
