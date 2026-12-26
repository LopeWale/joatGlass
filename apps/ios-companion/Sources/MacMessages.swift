import Foundation
import Combine

/// The phone reading and sending texts through the wearer's home Mac (the
/// wearer's choice, 2026-11-18: the glasses stay on the iPhone alone; the
/// phone's brain talks to the Mac in the background and passes texts both
/// ways). The Mac side is services/messages_endpoint.py, served over the
/// tailnet by Tailscale Serve at https://<mac>.<tailnet>.ts.net/messages.
///
/// Pair Mac supplies the credentials through the device Keychain. Older
/// installations can continue using Documents or a local development build.
///
/// The Mac never shows the phone a chat GUID or a number it did not already
/// have: a conversation is an opaque thread id, sent back to reply.
final class MacMessages: ObservableObject {
    struct Config: Decodable {
        /// https://<mac>.<tailnet>.ts.net/messages
        let url: String
        let token: String
    }

    struct Incoming {
        let id: Int
        let thread: String
        /// The group's name, else the contact (or the number).
        let label: String
        /// Who wrote it, in a group.
        let person: String
        let group: Bool
        let replyable: Bool
        let text: String
        let at: Date
        let attachment: Bool
    }

    enum Route {
        case thread(String)
        case to(String)
    }

    struct Failure: Error {
        let text: String
        /// The Mac may already have handed the text to Messages.
        let possiblySent: Bool
        /// The Mac does not know this conversation, so nothing was sent.
        var unknownThread = false
    }

    private let configLock = NSLock()
    private var storedConfig: Config?
    var config: Config? { configLock.withLock { storedConfig } }
    private var delivery: (@MainActor (Incoming, @escaping () -> Void) -> Void)?

    @MainActor func usePairing(_ pair: MacPairing) {
        let previous = hostLabel
        poller?.cancel()
        poller = nil
        configLock.withLock { storedConfig = pair.messagesConfig }
        if previous != nil && previous != pair.host { UserDefaults.standard.removeObject(forKey: Self.afterKey) }
        reachable = false
        if let delivery { start(deliver: delivery) }
    }
    var configured: Bool { config != nil }
    var hostLabel: String? { config.flatMap { URL(string: $0.url)?.host } }
    @Published private(set) var reachable = false

    /// A text older than this when the phone catches up (it was asleep, or off
    /// the tailnet) still gets its own card on the glasses; it is only not
    /// read aloud (Messages.present).
    static let staleSeconds: TimeInterval = 600
    private static let afterKey = "joat.macmessages.after.v1"
    private static let longPollSeconds = 20

    private static func makeDefaultSession() -> URLSession {
        let c = URLSessionConfiguration.default
        // The Mac holds an events call open for up to 25 s.
        c.timeoutIntervalForRequest = 40
        c.waitsForConnectivity = false
        return URLSession(configuration: c)
    }

    private let session: URLSession
    private var poller: Task<Void, Never>?

    convenience init() {
        let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("mac-messages.json")
        let candidates = [docs, Bundle.main.url(forResource: "mac-messages", withExtension: "json")].compactMap { $0 }
        let loaded = candidates.lazy.compactMap { try? JSONDecoder().decode(Config.self, from: Data(contentsOf: $0)) }.first
        self.init(config: MacPairing.load()?.messagesConfig ?? loaded, session: nil)
    }

    init(config: Config?, session: URLSession? = nil) {
        self.storedConfig = config
        self.session = session ?? Self.makeDefaultSession()
        Log.add(config == nil ? "mac messages: not configured" : "mac messages: \(URL(string: config!.url)?.host ?? "?")")
    }

    // MARK: - In: long poll

    /// Start listening. `deliver` gets each new text and calls `done` once
    /// the text is on the glasses (or kept off them): the next text, and the
    /// saved position, wait for it. Safe to call again: one poller runs.
    func start(deliver: @escaping @MainActor (Incoming, @escaping () -> Void) -> Void) {
        delivery = deliver
        guard config != nil, poller == nil else { return }
        poller = Task { [weak self] in
            var pause: UInt64 = 5
            while !Task.isCancelled {
                guard let self else { return }
                do {
                    try await self.pollOnce(deliver: deliver)
                    try Task.checkCancellation()
                    await MainActor.run { if !self.reachable { self.reachable = true } }
                    pause = 5
                } catch is CancellationError {
                    return
                } catch {
                    guard !Task.isCancelled else { return }
                    await MainActor.run { if self.reachable { self.reachable = false } }
                    Log.add("mac messages: \((error as NSError).code), retrying in \(pause) s")
                    try? await Task.sleep(nanoseconds: pause * 1_000_000_000)
                    pause = min(pause * 2, 60)
                }
            }
        }
    }

    func stop() {
        delivery = nil
        poller?.cancel()
        poller = nil
        DispatchQueue.main.async { self.reachable = false }
    }

    private func pollOnce(deliver: @escaping @MainActor (Incoming, @escaping () -> Void) -> Void) async throws {
        guard let after = UserDefaults.standard.object(forKey: Self.afterKey) as? Int else {
            // First contact: begin from now, never replay the Mac's history.
            let doc = try await get("/v1/events")
            let baseline = try Self.events(doc, after: nil)
            try Task.checkCancellation()
            UserDefaults.standard.set(baseline.mark, forKey: Self.afterKey)
            Log.add("mac messages: listening from \(baseline.mark)")
            return
        }
        let doc = try await get("/v1/events?after=\(after)&wait=\(Self.longPollSeconds)")
        let batch = try Self.events(doc, after: after)
        // Validate the entire page before delivery. A malformed row must not
        // advance the cursor past an unseen text.
        for text in batch.texts {
            try Task.checkCancellation()
            await withCheckedContinuation { (finished: CheckedContinuation<Void, Never>) in
                Task { @MainActor in deliver(text) { finished.resume() } }
            }
        }
        try Task.checkCancellation()
        UserDefaults.standard.set(batch.mark, forKey: Self.afterKey)
    }

    static func events(_ doc: [String: Any], after: Int?) throws -> (mark: Int, texts: [Incoming]) {
        guard let mark = doc["after"] as? Int, mark >= (after ?? 0),
              let rows = doc["texts"] as? [[String: Any]], after != nil || rows.isEmpty else {
            throw URLError(.cannotParseResponse)
        }
        var texts: [Incoming] = []
        for row in rows {
            guard let text = incoming(row), !text.thread.isEmpty, text.id > (after ?? 0), text.id <= mark else {
                throw URLError(.cannotParseResponse)
            }
            texts.append(text)
        }
        return (mark, texts)
    }

    private static func incoming(_ d: [String: Any]) -> Incoming? {
        guard let id = d["id"] as? Int, let thread = d["thread"] as? String,
              let text = d["text"] as? String else { return nil }
        let label = (d["label"] as? String) ?? ""
        return Incoming(id: id, thread: thread, label: label,
                        person: (d["person"] as? String) ?? label,
                        group: d["group"] as? Bool ?? false,
                        replyable: d["replyable"] as? Bool ?? true,
                        text: text,
                        at: Date(timeIntervalSince1970: d["at"] as? Double ?? Date().timeIntervalSince1970),
                        attachment: d["attachment"] as? Bool ?? false)
    }

    // MARK: - History (the Mac's Messages page: recent conversations, each with its history)

    struct ThreadRow {
        let id: String
        let label: String
        let group: Bool
        let preview: String
        let at: Date
        let unread: Bool
    }

    struct HistoryEntry {
        let person: String
        let fromMe: Bool
        let text: String
        let at: Date
    }

    /// The Mac's recent conversations, newest first (chat.db, all of them,
    /// not only what this phone saw arrive), optionally filtered by `?q=`.
    func threads(limit: Int = 30, query: String? = nil) async throws -> [ThreadRow] {
        let clamped = max(1, min(limit, 50))
        var path = "/v1/threads?limit=\(clamped)"
        if let trimmed = query?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty {
            let clipped = String(trimmed.prefix(120))
            var allowed = CharacterSet.urlQueryAllowed
            allowed.remove(charactersIn: "&=+#")
            if let encoded = clipped.addingPercentEncoding(withAllowedCharacters: allowed) {
                path += "&q=\(encoded)"
            }
        }
        let doc = try await get(path)
        return (doc["threads"] as? [[String: Any]] ?? []).compactMap { d in
            guard let id = d["id"] as? String, let label = d["label"] as? String else { return nil }
            return ThreadRow(id: id, label: label, group: d["group"] as? Bool ?? false,
                             preview: d["preview"] as? String ?? "",
                             at: Date(timeIntervalSince1970: d["at"] as? Double ?? 0),
                             unread: d["unread"] as? Bool ?? false)
        }
    }

    /// One conversation's latest messages, oldest first.
    func history(_ threadId: String, limit: Int = 30) async throws -> [HistoryEntry] {
        let clamped = max(1, min(limit, 50))
        let doc = try await knowingThread { try await self.get("/v1/threads/\(threadId)/messages?limit=\(clamped)") }
        return (doc["messages"] as? [[String: Any]] ?? []).compactMap { d in
            guard let text = d["text"] as? String else { return nil }
            return HistoryEntry(person: d["person"] as? String ?? "", fromMe: d["from_me"] as? Bool ?? false,
                                text: text, at: Date(timeIntervalSince1970: d["at"] as? Double ?? 0))
        }.sorted { $0.at < $1.at }
    }

    // MARK: - Out

    /// Mark an opaque conversation read on the Mac Mini (`/v1/read`), re-listing
    /// recent threads once if the Mac restarted since issuing `threadId`.
    func markRead(_ threadId: String, completion: ((Bool) -> Void)? = nil) {
        Task {
            let ok = await markReadAsync(threadId)
            if let completion {
                await MainActor.run { completion(ok) }
            }
        }
    }

    @discardableResult
    func markReadAsync(_ threadId: String) async -> Bool {
        let response = try? await knowingThread { try await self.post("/v1/read", ["thread": threadId]) }
        return response?["ok"] as? Bool == true
    }

    /// The Mac forgets its conversation ids when JOAT restarts there. Opening,
    /// marking read and sending all ask for its recent conversations again and
    /// then try once more. That refusal comes before anything is sent.
    /// A conversation older than those 50 is found by its name instead.
    private func knowingThread(name: String? = nil, _ call: () async throws -> [String: Any]) async throws -> [String: Any] {
        do {
            return try await call()
        } catch let error as HTTPError where error.isUnknownThread {
            _ = try? await get("/v1/threads?limit=50")
        }
        guard let name, !name.isEmpty else { return try await call() }
        do {
            return try await call()
        } catch let error as HTTPError where error.isUnknownThread {
            _ = try? await threads(limit: 50, query: name)
            return try await call()
        }
    }

    /// Text a conversation (by its thread id) or a number or email. A thread
    /// the Mac no longer holds (it restarted) is re-announced by asking for
    /// its recent threads, then by `name`, then tried once more. If the Mac
    /// still does not know it, the text goes to `number`, the one confirmed.
    func send(_ route: Route, text: String, clientId: String, name: String? = nil, number: String? = nil,
              completion: @escaping (Result<Void, Failure>) -> Void) {
        Task {
            var result = await attemptSend(route, text: text, clientId: clientId, name: name)
            if case .thread = route, case .failure(let failure) = result, failure.unknownThread, let number {
                result = await attemptSend(.to(number), text: text, clientId: clientId)
            }
            await MainActor.run { completion(result) }
        }
    }

    private func attemptSend(_ route: Route, text: String, clientId: String, name: String? = nil) async -> Result<Void, Failure> {
        var body: [String: Any] = ["text": text, "client_id": clientId]
        switch route {
        case .thread(let id): body["thread"] = id
        case .to(let handle): body["to"] = handle
        }
        do {
            let response = try await knowingThread(name: name) { try await self.post("/v1/send", body) }
            guard response["ok"] as? Bool == true else { throw URLError(.cannotParseResponse) }
            return .success(())
        } catch let error as HTTPError {
            return .failure(Self.failure(error))
        } catch {
            let code = (error as NSError).code
            // Once the request left the phone, a lost answer is not a refusal.
            let maybe = [NSURLErrorTimedOut, NSURLErrorNetworkConnectionLost, NSURLErrorCannotParseResponse].contains(code)
            Log.add("mac messages send failed: \(code)")
            return .failure(Failure(
                text: maybe ? "The Mac did not answer. The text may have been sent: check Messages."
                            : "I can't reach the Mac. Is it awake, with JOAT running and Tailscale on?",
                possiblySent: maybe))
        }
    }

    /// What stopped the Mac before the text reached Messages, and what to do.
    private static func notSent(_ code: String) -> String {
        switch code {
        case "automation-reopen": return "Not sent. Quit and reopen JOAT on your Mac, then try again."
        case "automation-denied":
            return "Not sent. Quit and reopen JOAT on your Mac. If it still fails, allow JOAT to control Messages in the Mac's Privacy & Security › Automation settings."
        case "automation-pending": return "Not sent. Your Mac may be asking to let JOAT control Messages. Answer it, then try again."
        case "automation-unavailable": return "Not sent. Messages on your Mac did not answer. Open it there, then try again."
        default: return "Messages on the Mac did not accept the text."
        }
    }

    private static func failure(_ e: HTTPError) -> Failure {
        switch (e.status, e.type) {
        case (401, _): return Failure(text: "The Mac refused this phone's key. Open Agents → Pair Mac in JOAT Brain.", possiblySent: false)
        case (404, "unknown_thread"): return Failure(text: "I lost that conversation. Open it again from Messages.", possiblySent: false, unknownThread: true)
        case (400, "not_replyable"): return Failure(text: "That conversation can't be replied to from here.", possiblySent: false)
        case (502, "send_failed"):
            return Failure(text: e.possiblySent ? "Messages may have sent it: check Messages on the Mac." : notSent(e.code),
                           possiblySent: e.possiblySent)
        case (502, _): return Failure(text: "Messages is not readable on the Mac. Check its Full Disk Access.", possiblySent: false)
        default: return Failure(text: "The Mac could not send it (error \(e.status)).", possiblySent: false)
        }
    }

    // MARK: - HTTP

    private struct HTTPError: Error {
        let status: Int
        let type: String
        /// Why the Mac could not send, such as "automation-denied"; empty when it did not say.
        let code: String
        let possiblySent: Bool
        var isUnknownThread: Bool { status == 404 && type == "unknown_thread" }
    }

    private func request(_ path: String, method: String, body: Data? = nil) throws -> URLRequest {
        guard let config, let url = URL(string: config.url + path) else { throw URLError(.badURL) }
        var request = URLRequest(url: url)
        request.httpMethod = method
        request.setValue("Bearer \(config.token)", forHTTPHeaderField: "Authorization")
        if let body {
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.httpBody = body
        }
        return request
    }

    private func run(_ request: URLRequest) async throws -> [String: Any] {
        do {
            let (data, response) = try await session.data(for: request)
            try Task.checkCancellation()
            let doc = (try? JSONSerialization.jsonObject(with: data) as? [String: Any]) ?? [:]
            let status = (response as? HTTPURLResponse)?.statusCode ?? 0
            guard status == 200 else {
                if status == 401 || status >= 500 {
                    try Task.checkCancellation()
                    await MainActor.run { if self.reachable { self.reachable = false } }
                }
                let err = doc["error"] as? [String: Any]
                throw HTTPError(status: status, type: err?["type"] as? String ?? "",
                                code: err?["code"] as? String ?? "",
                                possiblySent: err?["possibly_sent"] as? Bool ?? false)
            }
            // A proxy or an old server can reply 200 without a usable result.
            // In particular, never report delivery for an ambiguous send.
            let valid: Bool
            switch request.url?.lastPathComponent {
            case "events": valid = doc["texts"] is [[String: Any]] && (doc["after"] as? Int ?? -1) >= 0
            case "threads": valid = doc["threads"] is [[String: Any]]
            case "messages": valid = doc["messages"] is [[String: Any]]
            case "read", "send": valid = doc["ok"] as? Bool == true
            default: valid = false
            }
            guard valid else { throw URLError(.cannotParseResponse) }
            if request.url?.lastPathComponent == "send" { Log.recordMetric("mac messages: send accepted") }
            await MainActor.run { if !self.reachable { self.reachable = true } }
            return doc
        } catch {
            Self.logFailure(error, step: request.url?.lastPathComponent)
            if !(error is HTTPError), !(error is CancellationError) {
                await MainActor.run { if self.reachable { self.reachable = false } }
            }
            throw error
        }
    }

    /// Why a request failed: the step and an error code, never a name, an id
    /// or a text. The long poll is left out: it fails all day while the Mac is off.
    private static func logFailure(_ error: Error, step: String?) {
        guard let step, ["threads", "messages", "send", "read"].contains(step), !(error is CancellationError) else { return }
        let known: Set<String> = ["unknown_thread", "bad_request", "not_replyable", "send_failed", "unauthorized",
                                  "automation-reopen", "automation-denied", "automation-pending", "automation-unavailable"]
        let reason: String
        if let e = error as? HTTPError {
            reason = ([String(e.status)] + [e.type, e.code].filter { !$0.isEmpty }.map { known.contains($0) ? $0 : "other" })
                .joined(separator: " ")
        } else {
            reason = "network \((error as NSError).code)"
        }
        Log.recordMetric("mac messages: \(step) failed (\(reason))")
    }

    private func get(_ path: String) async throws -> [String: Any] {
        try await run(try request(path, method: "GET"))
    }

    private func post(_ path: String, _ body: [String: Any]) async throws -> [String: Any] {
        try await run(try request(path, method: "POST", body: try JSONSerialization.data(withJSONObject: body)))
    }
}
