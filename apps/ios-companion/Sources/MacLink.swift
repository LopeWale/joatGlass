import Foundation
import Security

/// Same device-only Keychain record as JOAT's later paired builds. An existing
/// phone selection wins. Only a locally installed, signed app may seed it.
struct SavedMacConnection: Codable {
    let version: Int
    let host: String
    let messages: String
    let terminal: String
    let agent: String

    private static var query: [String: Any] {
        [kSecClass as String: kSecClassGenericPassword,
         kSecAttrService as String: "com.joat.brain.mac-pair",
         kSecAttrAccount as String: "home"]
    }

    var valid: Bool {
        let labels = host.components(separatedBy: ".")
        return version == 1 && host.utf8.count <= 253 && host.hasSuffix(".ts.net")
            && labels.count >= 4 && labels.allSatisfy { label in
                (1...63).contains(label.utf8.count) && !label.hasPrefix("-") && !label.hasSuffix("-")
                    && label.utf8.allSatisfy { (97...122).contains($0) || (48...57).contains($0) || $0 == 45 }
            } && [messages, terminal, agent].allSatisfy { token in
                (16...256).contains(token.utf8.count) && token.utf8.allSatisfy { (33...126).contains($0) }
            }
    }

    static func load() -> SavedMacConnection? {
        var q = query
        q[kSecReturnData as String] = true
        var result: CFTypeRef?
        guard SecItemCopyMatching(q as CFDictionary, &result) == errSecSuccess,
              let data = result as? Data, data.count <= 2048,
              let saved = try? JSONDecoder().decode(Self.self, from: data), saved.valid else { return nil }
        return saved
    }

    // Validate all three independently provisioned URLs before combining their
    // credentials. Never substitute a different hostname for a service.
    static func connection(from resource: (String) -> Data?) -> Self? {
        func route(_ name: String) -> MacLink.Config? {
            guard let data = resource(name), data.count < 2048 else { return nil }
            return try? JSONDecoder().decode(MacLink.Config.self, from: data)
        }
        guard let terminal = route("mac-terminal"), let messages = route("mac-messages"),
              let agent = route("mac-link"), let host = URL(string: terminal.url)?.host,
              terminal.url == "https://\(host)/terminal",
              messages.url == "https://\(host)/messages",
              agent.url == "https://\(host)/agent/v1/chat/completions" else { return nil }
        let saved = Self(version: 1, host: host, messages: messages.token, terminal: terminal.token, agent: agent.token)
        return saved.valid ? saved : nil
    }

    #if DEBUG && !targetEnvironment(simulator)
    static func seedLocalInstall() {
        guard let record = connection(from: { name in
            Bundle.main.url(forResource: name, withExtension: "json").flatMap { try? Data(contentsOf: $0) }
        }), let data = try? JSONEncoder().encode(record) else { return }
        var q = query
        q[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        q[kSecValueData as String] = data
        let status = SecItemAdd(q as CFDictionary, nil)
        if status != errSecSuccess && status != errSecDuplicateItem {
            Log.add("Mac connection could not be saved for future updates (\(status))")
        }
    }
    #endif
}


/// The phone asking the Mac when it can reach it (the wearer's choice,
/// 2026-10-22): the Mac's agent endpoint (services/agent_endpoint.py), the
/// same OpenAI-shaped door Even AI uses, served over the tailnet by
/// Tailscale Serve at https://<mac>.<tailnet>.ts.net/agent. The Mac answers
/// with Claude Code on the wearer's plan; no API key lives on the phone.
///
/// Pair Mac stores the address and bearer token in the device Keychain.
/// Documents and development builds remain supported for older installations.
final class MacLink {
    struct Config: Decodable {
        let url: String
        let token: String
    }

    enum Failure: Error {
        case notConfigured, unreachable, refused, tooSlow, failed(Int), empty
        /// On-phone AI's own failure message, already phrased for the wearer.
        case claude(String)
    }

    static let deltaThrottleSeconds: TimeInterval = 0.12

    private let configLock = NSLock()
    private var storedConfig: Config?
    var config: Config? { configLock.withLock { storedConfig } }
    func usePairing(_ pair: MacPairing) { configLock.withLock { storedConfig = pair.agentConfig } }
    private let customSession: URLSession?

    init(config explicitConfig: Config? = nil, session customSession: URLSession? = nil) {
        self.customSession = customSession
        if let explicitConfig {
            self.storedConfig = explicitConfig
        } else {
            let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
                .appendingPathComponent("mac-link.json")
            let candidates = [docs, Bundle.main.url(forResource: "mac-link", withExtension: "json")].compactMap { $0 }
            self.storedConfig = MacPairing.load()?.agentConfig ?? candidates.lazy.compactMap { try? JSONDecoder().decode(Config.self, from: Data(contentsOf: $0)) }.first
        }
        Log.add(config == nil ? "mac link: not configured" : "mac link: \(URL(string: config!.url)?.host ?? "?")")
    }

    var macConfigured: Bool { config != nil }
    var hostLabel: String? { config.flatMap { URL(string: $0.url)?.host } }
    var configured: Bool { OnPhoneAI.shared.anyConfigured || config != nil }

    private lazy var session: URLSession = {
        if let customSession { return customSession }
        let c = URLSessionConfiguration.default
        // agent_endpoint REQUEST_TIMEOUT_S is 90 s; a dead route fails fast anyway.
        c.timeoutIntervalForRequest = 95
        c.waitsForConnectivity = false
        return URLSession(configuration: c)
    }()

    /// Streams SSE chunks (`"stream": true`, `choices[0].delta.content`) from the Mac's
    /// `/agent/v1/chat/completions` endpoint, throttling `onDelta` callbacks at ~120 ms.
    func stream(
        _ turns: [[String: String]],
        onDelta: @escaping @MainActor (String) -> Void,
        completion: @escaping @MainActor (Result<String, Failure>) -> Void
    ) {
        guard let config, let url = URL(string: config.url) else {
            Task { @MainActor in completion(.failure(.notConfigured)) }
            return
        }
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("text/event-stream", forHTTPHeaderField: "Accept")
        request.setValue("Bearer \(config.token)", forHTTPHeaderField: "Authorization")
        let messages = turns.map { ["role": $0["role"] ?? "user", "content": $0["text"] ?? $0["content"] ?? ""] }
        let body: [String: Any] = [
            "model": "joat",
            "stream": true,
            "messages": messages,
        ]
        request.httpBody = try? JSONSerialization.data(withJSONObject: body)

        let client = session
        let started = Date()
        Task { @MainActor in
            do {
                let (bytes, response) = try await client.bytes(for: request)
                if let http = response as? HTTPURLResponse, http.statusCode != 200 {
                    let code = http.statusCode
                    let failure: Failure = code == 401 ? .refused : (code == 504 ? .tooSlow : .failed(code))
                    Log.add("mac link stream failed in \(Int(Date().timeIntervalSince(started) * 1000)) ms: HTTP \(code)")
                    completion(.failure(failure))
                    return
                }

                var accumulated = ""
                var lastEmitted = ""
                var lastEmitAt = Date.distantPast

                for try await rawLine in bytes.lines {
                    let line = rawLine.trimmingCharacters(in: CharacterSet(charactersIn: "\r "))
                    guard line.hasPrefix("data:") else { continue }
                    let payload = line.dropFirst(5).trimmingCharacters(in: .whitespaces)
                    if payload.isEmpty { continue }
                    if payload == "[DONE]" { break }
                    guard let data = payload.data(using: .utf8),
                          let doc = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                          let choices = doc["choices"] as? [[String: Any]],
                          let first = choices.first else { continue }

                    let piece = ((first["delta"] as? [String: Any])?["content"] as? String)
                        ?? ((first["message"] as? [String: Any])?["content"] as? String)
                        ?? ""
                    guard !piece.isEmpty else { continue }
                    accumulated += piece

                    let clean = ClaudeLink.lensText(accumulated)
                    guard !clean.isEmpty, clean != lastEmitted else { continue }
                    let now = Date()
                    if lastEmitAt == .distantPast || now.timeIntervalSince(lastEmitAt) >= Self.deltaThrottleSeconds {
                        lastEmitted = clean
                        lastEmitAt = now
                        onDelta(clean)
                    }
                }

                let final = ClaudeLink.lensText(accumulated)
                let ms = Int(Date().timeIntervalSince(started) * 1000)
                Log.add("mac link streamed in \(ms) ms (\(final.count) chars)")
                if final.isEmpty {
                    completion(.failure(.empty))
                } else {
                    if final != lastEmitted { onDelta(final) }
                    completion(.success(final))
                }
            } catch {
                Log.add("mac link stream unreachable: \((error as NSError).code)")
                completion(.failure(.unreachable))
            }
        }
    }

    /// Ask the Mac's assistant (or on-phone AI when configured and `!raw`).
    func ask(_ turns: [[String: String]], raw: Bool = false,
             completion: @escaping (Result<String, Failure>) -> Void) {
        if !raw && JOATSettings.currentEngineChoice() != .mac && OnPhoneAI.shared.anyConfigured {
            OnPhoneAI.shared.streamChat(
                turns: turns,
                area: nil,
                macLink: self,
                search: nil,
                onDelta: { _ in },
                completion: { result in completion(result) }
            )
            return
        }
        askMacDirect(turns, raw: raw, completion: completion)
    }

    /// Direct non-streaming call to the Mac's `/agent` endpoint.
    func askMacDirect(_ turns: [[String: String]], raw: Bool = false,
                      completion: @escaping (Result<String, Failure>) -> Void) {
        guard let config, let url = URL(string: config.url) else {
            DispatchQueue.main.async { completion(.failure(.notConfigured)) }
            return
        }
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("Bearer \(config.token)", forHTTPHeaderField: "Authorization")
        var body: [String: Any] = ["model": "joat", "messages": turns.map { ["role": $0["role"] ?? "user", "content": $0["text"] ?? $0["content"] ?? ""] }]
        if raw { body["joat_raw"] = true }
        request.httpBody = try? JSONSerialization.data(withJSONObject: body)
        let started = Date()
        session.dataTask(with: request) { data, response, error in
            let result: Result<String, Failure>
            if let error {
                Log.add("mac link unreachable: \((error as NSError).code)")
                result = .failure(.unreachable)
            } else if let http = response as? HTTPURLResponse, http.statusCode != 200 {
                result = .failure(http.statusCode == 401 ? .refused : http.statusCode == 504 ? .tooSlow : .failed(http.statusCode))
            } else if let data,
                      let doc = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                      let choices = doc["choices"] as? [[String: Any]],
                      let message = choices.first?["message"] as? [String: Any],
                      let content = message["content"] as? String, !content.isEmpty {
                result = .success(content)
            } else {
                result = .failure(.empty)
            }
            Log.add("mac link answered in \(Int(Date().timeIntervalSince(started) * 1000)) ms: \(result.isSuccess ? "ok" : "\(result)")")
            DispatchQueue.main.async { completion(result) }
        }.resume()
    }

    /// A one-shot task: instructions, then the material (a transcript or note).
    /// Routes through `OnPhoneAI.shared` so summaries, questions, and commitments
    /// work with Gemini, Claude, or the Mac.
    func complete(instructions: String, text: String, completion: @escaping (Result<String, Failure>) -> Void) {
        OnPhoneAI.shared.complete(instructions: instructions, text: text, macLink: self, completion: completion)
    }

    /// What to tell the wearer when the assistant did not answer.
    static func explain(_ failure: Failure) -> String {
        switch failure {
        case .notConfigured: return "Add a Gemini or Claude API key in JOAT Brain › Home, or connect your Mac over Tailscale."
        case .unreachable: return "I can't reach the Mac right now. Is it awake, with JOAT running and Tailscale on?"
        case .refused: return "The Mac refused this phone's key. Open Agents → Pair Mac in JOAT Brain."
        case .tooSlow: return "The Mac took too long to answer."
        case .failed(let code): return "The Mac could not answer (error \(code))."
        case .empty: return "The answer came back empty."
        case .claude(let said): return said
        }
    }
}

private extension Result {
    var isSuccess: Bool { if case .success = self { return true } else { return false } }
}
