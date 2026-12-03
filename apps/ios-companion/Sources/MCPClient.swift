import Foundation
import CryptoKit
import AuthenticationServices

enum MCPClientError: LocalizedError {
    case invalidEndpoint(String)
    case unauthorized(String)
    case httpStatus(Int, String)
    case invalidResponse(String)
    case rpcError(Int, String)
    case oauthRedirectRejected(String)
    case oauthFailed(String)

    var errorDescription: String? {
        switch self {
        case .invalidEndpoint(let msg):
            return msg
        case .unauthorized(let title):
            return "Authentication failed (401) for \(title) — check your Bearer token or sign in again in JOAT Brain › Connectors."
        case .httpStatus(let code, let detail):
            return detail.isEmpty ? "HTTP \(code) from connector." : "HTTP \(code): \(detail)"
        case .invalidResponse(let detail):
            return "Invalid connector response: \(detail)"
        case .rpcError(_, let message):
            return message
        case .oauthRedirectRejected(let title):
            return "\(title) restricts OAuth redirect URIs (custom app callbacks like joatbrain://oauth/callback are disallowed). Switch Auth Mode to Bearer Token instead."
        case .oauthFailed(let msg):
            return "OAuth sign-in failed: \(msg)"
        }
    }
}

/// Native Streamable HTTP MCP 2025-03-26 JSON-RPC client (`application/json` + `text/event-stream` SSE)
/// and Custom REST API executor for `JOAT Brain` on iPhone.
final class MCPClient: @unchecked Sendable {
    static let shared = MCPClient()
    static let protocolVersion = "2025-03-26"
    static let maxDiscoveredTools = 64
    static let maxToolOutputChars = 4_000

    private let session: URLSession
    private let lock = NSLock()
    private var sessionIds: [String: String] = [:]
    private var nextId: Int = 1

    init(session: URLSession? = nil) {
        if let session {
            self.session = session
        } else {
            let cfg = URLSessionConfiguration.default
            cfg.timeoutIntervalForRequest = 15
            cfg.timeoutIntervalForResource = 20
            cfg.waitsForConnectivity = false
            self.session = URLSession(configuration: cfg)
        }
    }

    private func allocateRequestId() -> Int {
        lock.lock()
        defer { lock.unlock() }
        let current = nextId
        nextId += 1
        return current
    }

    func cachedSessionId(for connectorId: String) -> String? {
        lock.lock()
        defer { lock.unlock() }
        return sessionIds[connectorId]
    }

    func setCachedSessionId(_ sessionId: String?, for connectorId: String) {
        lock.lock()
        if let sessionId, !sessionId.isEmpty {
            sessionIds[connectorId] = sessionId
        } else {
            sessionIds.removeValue(forKey: connectorId)
        }
        lock.unlock()
    }

    // MARK: - Discovery & Tool Execution

    func discoverTools(
        for connector: ConnectorConfig,
        secretOverride: ConnectorSecretPayload? = nil
    ) async throws -> [ConnectorToolSpec] {
        let endpoint = try ConnectorsStore.validateEndpointURL(connector.url)
        setCachedSessionId(nil, for: connector.id)
        try await initializeSession(endpoint: endpoint, connector: connector, secretOverride: secretOverride)

        var collected: [ConnectorToolSpec] = []
        var cursor: String? = nil
        var pages = 0
        let existingByName = Dictionary(uniqueKeysWithValues: connector.discoveredTools.map { ($0.name, $0) })

        while pages < 8 && collected.count < Self.maxDiscoveredTools {
            pages += 1
            var params: [String: Any] = [:]
            if let cursor, !cursor.isEmpty {
                params["cursor"] = cursor
            }
            let (resp, _) = try await sendJSONRPC(
                endpoint: endpoint,
                connector: connector,
                method: "tools/list",
                params: params,
                secretOverride: secretOverride,
                allowSessionRetry: true
            )
            let result = resp["result"] as? [String: Any] ?? [:]
            let rawTools = result["tools"] as? [[String: Any]] ?? []
            for raw in rawTools where collected.count < Self.maxDiscoveredTools {
                guard let name = (raw["name"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
                      !name.isEmpty else { continue }
                let title = (raw["title"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
                    ?? ((raw["annotations"] as? [String: Any])?["title"] as? String)
                    ?? name
                let desc = (raw["description"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                let schemaObj = (raw["inputSchema"] as? [String: Any]) ?? ["type": "object", "properties": [:] as [String: Any]]
                let schemaData = (try? JSONSerialization.data(withJSONObject: schemaObj)) ?? Data("{\"type\":\"object\"}".utf8)
                let schemaJSON = String(data: schemaData, encoding: .utf8) ?? "{\"type\":\"object\"}"

                let annotations = raw["annotations"] as? [String: Any]
                let readOnly = (annotations?["readOnlyHint"] as? Bool) ?? (raw["readOnlyHint"] as? Bool)
                let destructive = (annotations?["destructiveHint"] as? Bool) ?? (raw["destructiveHint"] as? Bool)
                let prev = existingByName[name]

                collected.append(
                    ConnectorToolSpec(
                        name: name,
                        title: title.isEmpty ? name : title,
                        description: desc,
                        inputSchemaJSON: schemaJSON,
                        readOnlyHint: readOnly,
                        destructiveHint: destructive,
                        enabled: prev?.enabled ?? true,
                        approvalOverride: prev?.approvalOverride
                    )
                )
            }
            if let next = result["nextCursor"] as? String, !next.isEmpty {
                cursor = next
            } else {
                break
            }
        }
        return collected
    }

    func callTool(
        connector: ConnectorConfig,
        toolName: String,
        arguments: [String: Any]
    ) async throws -> String {
        let endpoint = try ConnectorsStore.validateEndpointURL(connector.url)
        if cachedSessionId(for: connector.id) == nil {
            try await initializeSession(endpoint: endpoint, connector: connector, secretOverride: nil)
        }

        let params: [String: Any] = [
            "name": toolName,
            "arguments": arguments,
        ]
        let (resp, _) = try await sendJSONRPC(
            endpoint: endpoint,
            connector: connector,
            method: "tools/call",
            params: params,
            secretOverride: nil,
            allowSessionRetry: true
        )

        let result = resp["result"] as? [String: Any] ?? [:]
        let isError = (result["isError"] as? Bool) ?? false
        var chunks: [String] = []

        if let contentList = result["content"] as? [[String: Any]] {
            for item in contentList {
                if let text = item["text"] as? String, !text.isEmpty {
                    chunks.append(text)
                } else if let data = try? JSONSerialization.data(withJSONObject: item),
                          let str = String(data: data, encoding: .utf8) {
                    chunks.append(str)
                }
            }
        }
        if chunks.isEmpty, let structured = result["structuredContent"] {
            if let data = try? JSONSerialization.data(withJSONObject: structured),
               let str = String(data: data, encoding: .utf8) {
                chunks.append(str)
            }
        }
        if chunks.isEmpty {
            if let data = try? JSONSerialization.data(withJSONObject: result),
               let str = String(data: data, encoding: .utf8) {
                chunks.append(str)
            }
        }

        let combined = chunks.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
        let clipped = combined.count > Self.maxToolOutputChars
            ? String(combined.prefix(Self.maxToolOutputChars)) + "…"
            : combined
        if isError {
            return "error: \(clipped.isEmpty ? "MCP tool reported an error." : clipped)"
        }
        return clipped.isEmpty ? "ok" : clipped
    }

    // MARK: - Custom REST Connector Execution

    func executeREST(
        connector: ConnectorConfig,
        arguments: [String: Any],
        allowOAuthRefreshRetry: Bool = true
    ) async throws -> String {
        let _ = try ConnectorsStore.validateEndpointURL(connector.url)
        let spec = connector.restSpec ?? RESTActionSpec(
            httpMethod: "GET",
            description: connector.displayTitle,
            parameters: [],
            bodyEncoding: "query"
        )
        let method = spec.httpMethod.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()

        var urlTemplate = connector.url.trimmingCharacters(in: .whitespacesAndNewlines)
        var remaining: [String: Any] = [:]
        for (key, value) in arguments {
            let token = "{\(key)}"
            if urlTemplate.contains(token) {
                let rawString = Self.stringifyArg(value)
                let encoded = rawString.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? rawString
                urlTemplate = urlTemplate.replacingOccurrences(of: token, with: encoded)
            } else {
                remaining[key] = value
            }
        }

        let validatedURL = try ConnectorsStore.validateEndpointURL(urlTemplate)
        var finalURL = validatedURL
        var bodyData: Data? = nil

        let usesQuery = method == "GET" || method == "HEAD" || spec.bodyEncoding.lowercased() == "query"
        if usesQuery, !remaining.isEmpty,
           var comps = URLComponents(url: validatedURL, resolvingAgainstBaseURL: false) {
            var items = comps.queryItems ?? []
            for key in remaining.keys.sorted() {
                if let val = remaining[key] {
                    items.append(URLQueryItem(name: key, value: Self.stringifyArg(val)))
                }
            }
            comps.queryItems = items
            if let built = comps.url {
                finalURL = built
            }
        } else if !usesQuery {
            bodyData = try JSONSerialization.data(withJSONObject: remaining)
        }

        var req = URLRequest(url: finalURL, timeoutInterval: 15)
        req.httpMethod = method
        req.setValue("application/json, text/plain;q=0.9, */*;q=0.8", forHTTPHeaderField: "Accept")
        if bodyData != nil {
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
            req.httpBody = bodyData
        }
        let authHeaders = try await resolvedAuthHeadersWithRefresh(for: connector, secretOverride: nil)
        for (k, v) in authHeaders {
            req.setValue(v, forHTTPHeaderField: k)
        }

        let (data, response) = try await session.data(for: req)
        guard let http = response as? HTTPURLResponse else {
            throw MCPClientError.invalidResponse("Non-HTTP response")
        }
        if http.statusCode == 401 {
            if allowOAuthRefreshRetry, await tryRefreshOAuthOnce(for: connector) {
                return try await executeREST(
                    connector: connector,
                    arguments: arguments,
                    allowOAuthRefreshRetry: false
                )
            }
            throw MCPClientError.unauthorized(connector.displayTitle)
        }
        let text = String(data: data, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard (200..<300).contains(http.statusCode) else {
            let clippedErr = String(text.prefix(240))
            throw MCPClientError.httpStatus(http.statusCode, clippedErr)
        }
        if text.isEmpty {
            return "HTTP \(http.statusCode) OK"
        }
        return text.count > Self.maxToolOutputChars
            ? String(text.prefix(Self.maxToolOutputChars)) + "…"
            : text
    }

    private static func stringifyArg(_ value: Any) -> String {
        if let s = value as? String { return s }
        if let b = value as? Bool { return b ? "true" : "false" }
        if let n = value as? NSNumber { return n.stringValue }
        if let data = try? JSONSerialization.data(withJSONObject: value),
           let str = String(data: data, encoding: .utf8) {
            return str
        }
        return "\(value)"
    }

    // MARK: - Streamable HTTP JSON-RPC Transport & SSE Parser

    private func initializeSession(
        endpoint: URL,
        connector: ConnectorConfig,
        secretOverride: ConnectorSecretPayload?
    ) async throws {
        let initParams: [String: Any] = [
            "protocolVersion": Self.protocolVersion,
            "capabilities": [:] as [String: Any],
            "clientInfo": [
                "name": "joat-brain-ios",
                "version": "0.1.171",
            ],
        ]
        let (_, http) = try await sendJSONRPC(
            endpoint: endpoint,
            connector: connector,
            method: "initialize",
            params: initParams,
            secretOverride: secretOverride,
            allowSessionRetry: false
        )
        if let sid = Self.headerValue("Mcp-Session-Id", in: http) {
            setCachedSessionId(sid, for: connector.id)
        }
        try await sendNotification(
            endpoint: endpoint,
            connector: connector,
            method: "notifications/initialized",
            secretOverride: secretOverride
        )
    }

    private func sendNotification(
        endpoint: URL,
        connector: ConnectorConfig,
        method: String,
        secretOverride: ConnectorSecretPayload?
    ) async throws {
        let payload: [String: Any] = [
            "jsonrpc": "2.0",
            "method": method,
        ]
        var req = URLRequest(url: endpoint, timeoutInterval: 15)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.setValue("application/json, text/event-stream", forHTTPHeaderField: "Accept")
        req.setValue(Self.protocolVersion, forHTTPHeaderField: "MCP-Protocol-Version")
        if let sid = cachedSessionId(for: connector.id) {
            req.setValue(sid, forHTTPHeaderField: "Mcp-Session-Id")
        }
        let authHeaders = try await resolvedAuthHeadersWithRefresh(for: connector, secretOverride: secretOverride)
        for (k, v) in authHeaders {
            req.setValue(v, forHTTPHeaderField: k)
        }
        req.httpBody = try JSONSerialization.data(withJSONObject: payload)
        let (_, response) = try await session.data(for: req)
        if let http = response as? HTTPURLResponse, http.statusCode == 401 {
            throw MCPClientError.unauthorized(connector.displayTitle)
        }
    }

    private func sendJSONRPC(
        endpoint: URL,
        connector: ConnectorConfig,
        method: String,
        params: [String: Any],
        secretOverride: ConnectorSecretPayload?,
        allowSessionRetry: Bool,
        allowOAuthRefreshRetry: Bool = true
    ) async throws -> ([String: Any], HTTPURLResponse) {
        let reqId = allocateRequestId()
        let payload: [String: Any] = [
            "jsonrpc": "2.0",
            "id": reqId,
            "method": method,
            "params": params,
        ]
        var req = URLRequest(url: endpoint, timeoutInterval: 15)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.setValue("application/json, text/event-stream", forHTTPHeaderField: "Accept")
        req.setValue(Self.protocolVersion, forHTTPHeaderField: "MCP-Protocol-Version")
        let sentSessionId = cachedSessionId(for: connector.id)
        if let sentSessionId {
            req.setValue(sentSessionId, forHTTPHeaderField: "Mcp-Session-Id")
        }
        let authHeaders = try await resolvedAuthHeadersWithRefresh(for: connector, secretOverride: secretOverride)
        for (k, v) in authHeaders {
            req.setValue(v, forHTTPHeaderField: k)
        }
        req.httpBody = try JSONSerialization.data(withJSONObject: payload)

        let (data, response) = try await session.data(for: req)
        guard let http = response as? HTTPURLResponse else {
            throw MCPClientError.invalidResponse("Non-HTTP response")
        }

        if http.statusCode == 404, sentSessionId != nil, allowSessionRetry {
            setCachedSessionId(nil, for: connector.id)
            try await initializeSession(endpoint: endpoint, connector: connector, secretOverride: secretOverride)
            return try await sendJSONRPC(
                endpoint: endpoint,
                connector: connector,
                method: method,
                params: params,
                secretOverride: secretOverride,
                allowSessionRetry: false,
                allowOAuthRefreshRetry: allowOAuthRefreshRetry
            )
        }

        if http.statusCode == 401 {
            if allowOAuthRefreshRetry, secretOverride == nil, await tryRefreshOAuthOnce(for: connector) {
                return try await sendJSONRPC(
                    endpoint: endpoint,
                    connector: connector,
                    method: method,
                    params: params,
                    secretOverride: nil,
                    allowSessionRetry: allowSessionRetry,
                    allowOAuthRefreshRetry: false
                )
            }
            throw MCPClientError.unauthorized(connector.displayTitle)
        }
        guard (200..<300).contains(http.statusCode) else {
            let bodyPreview = String(data: data.prefix(240), encoding: .utf8) ?? ""
            throw MCPClientError.httpStatus(http.statusCode, bodyPreview)
        }

        if let sid = Self.headerValue("Mcp-Session-Id", in: http) {
            setCachedSessionId(sid, for: connector.id)
        }

        let contentType = (Self.headerValue("Content-Type", in: http) ?? "").lowercased()
        let rpcObject: [String: Any]
        if contentType.contains("text/event-stream") {
            rpcObject = try Self.parseSSEJSONRPCResponse(data: data, matchingId: reqId)
        } else {
            rpcObject = try Self.parseJSONRPCBody(data: data, matchingId: reqId)
        }

        if let err = rpcObject["error"] as? [String: Any] {
            let code = (err["code"] as? Int) ?? -1
            let msg = (err["message"] as? String) ?? "MCP JSON-RPC error \(code)"
            throw MCPClientError.rpcError(code, msg)
        }
        return (rpcObject, http)
    }

    static func parseJSONRPCBody(data: Data, matchingId: Int) throws -> [String: Any] {
        guard !data.isEmpty else { return [:] }
        let parsed = try JSONSerialization.jsonObject(with: data)
        if let dict = parsed as? [String: Any] {
            return dict
        }
        if let batch = parsed as? [[String: Any]] {
            if let matched = batch.first(where: { Self.matchesId($0["id"], matchingId) }) {
                return matched
            }
            if let first = batch.first {
                return first
            }
        }
        throw MCPClientError.invalidResponse("Expected JSON-RPC object")
    }

    static func parseSSEJSONRPCResponse(data: Data, matchingId: Int) throws -> [String: Any] {
        guard let rawText = String(data: data, encoding: .utf8) else {
            throw MCPClientError.invalidResponse("Non-UTF8 SSE stream")
        }
        let normalized = rawText.replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
        let lines = normalized.components(separatedBy: "\n")

        var dataBuffer: [String] = []
        var fallbackDict: [String: Any]? = nil

        func flushEvent() -> [String: Any]? {
            guard !dataBuffer.isEmpty else { return nil }
            let joined = dataBuffer.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
            dataBuffer.removeAll(keepingCapacity: true)
            guard !joined.isEmpty, let eventData = joined.data(using: .utf8),
                  let parsed = try? JSONSerialization.jsonObject(with: eventData) else {
                return nil
            }
            if let dict = parsed as? [String: Any] {
                if Self.matchesId(dict["id"], matchingId) {
                    return dict
                }
                if dict["result"] != nil || dict["error"] != nil {
                    fallbackDict = dict
                }
            } else if let arr = parsed as? [[String: Any]] {
                if let hit = arr.first(where: { Self.matchesId($0["id"], matchingId) }) {
                    return hit
                }
            }
            return nil
        }

        for line in lines {
            if line.isEmpty {
                if let matched = flushEvent() {
                    return matched
                }
                continue
            }
            if line.hasPrefix(":") {
                continue
            }
            if line.hasPrefix("data:") {
                var value = String(line.dropFirst(5))
                if value.hasPrefix(" ") {
                    value.removeFirst()
                }
                dataBuffer.append(value)
            }
        }
        if let matched = flushEvent() {
            return matched
        }
        if let fallbackDict {
            return fallbackDict
        }
        throw MCPClientError.invalidResponse("No matching JSON-RPC frame in SSE stream")
    }

    private static func matchesId(_ rawId: Any?, _ expected: Int) -> Bool {
        if let i = rawId as? Int { return i == expected }
        if let n = rawId as? NSNumber { return n.intValue == expected }
        if let s = rawId as? String, let parsed = Int(s) { return parsed == expected }
        return false
    }

    private static func headerValue(_ name: String, in response: HTTPURLResponse) -> String? {
        for (k, v) in response.allHeaderFields {
            if String(describing: k).caseInsensitiveCompare(name) == .orderedSame {
                let s = String(describing: v).trimmingCharacters(in: .whitespacesAndNewlines)
                return s.isEmpty ? nil : s
            }
        }
        return nil
    }

    // MARK: - OAuth Token Auto-Refresh Hook

    private func tryRefreshOAuthOnce(for connector: ConnectorConfig) async -> Bool {
        guard connector.authMode == .oauthPKCE,
              var secret = ConnectorsKeychain.load(connectorId: connector.id),
              let oauth = secret.oauth,
              let refreshToken = oauth.refreshToken, !refreshToken.isEmpty,
              let tokenEndpoint = oauth.tokenEndpoint, let tokenURL = URL(string: tokenEndpoint),
              let refreshed = try? await MCPOAuthCoordinator.refreshAccessToken(
                  tokenURL: tokenURL,
                  refreshToken: refreshToken,
                  clientId: oauth.clientId,
                  clientSecret: oauth.clientSecret,
                  session: session
              ) else {
            return false
        }
        secret.oauth = refreshed
        _ = ConnectorsKeychain.save(secret, connectorId: connector.id)
        return true
    }

    private func resolvedAuthHeadersWithRefresh(
        for connector: ConnectorConfig,
        secretOverride: ConnectorSecretPayload?
    ) async throws -> [String: String] {
        if connector.authMode == .oauthPKCE, secretOverride == nil,
           var secret = ConnectorsKeychain.load(connectorId: connector.id),
           let oauth = secret.oauth,
           let expiresAt = oauth.expiresAt,
           expiresAt.timeIntervalSinceNow < 60,
           let refreshToken = oauth.refreshToken, !refreshToken.isEmpty,
           let tokenEndpoint = oauth.tokenEndpoint, let tokenURL = URL(string: tokenEndpoint) {
            if let refreshed = try? await MCPOAuthCoordinator.refreshAccessToken(
                tokenURL: tokenURL,
                refreshToken: refreshToken,
                clientId: oauth.clientId,
                clientSecret: oauth.clientSecret,
                session: session
            ) {
                secret.oauth = refreshed
                _ = ConnectorsKeychain.save(secret, connectorId: connector.id)
            }
        }
        return try ConnectorsKeychain.resolvedHeaders(for: connector, secretOverride: secretOverride)
    }
}

// MARK: - OAuth 2.1 + S256 PKCE Coordinator (`joatbrain://oauth/callback`)

@MainActor
final class MCPOAuthCoordinator: NSObject, ASWebAuthenticationPresentationContextProviding {
    static let shared = MCPOAuthCoordinator()
    static let callbackScheme = "joatbrain"
    static let redirectURI = "joatbrain://oauth/callback"

    private var activeSession: ASWebAuthenticationSession?
    private var pendingCallbackHandler: ((URL) -> Void)?

    func handleCallbackURL(_ url: URL) {
        pendingCallbackHandler?(url)
        pendingCallbackHandler = nil
    }

    func presentationAnchor(for session: ASWebAuthenticationSession) -> ASPresentationAnchor {
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        if let window = scenes.flatMap(\.windows).first(where: \.isKeyWindow) {
            return window
        }
        return scenes.first?.windows.first ?? ASPresentationAnchor()
    }

    static func pkcePair() -> (verifier: String, challenge: String) {
        var bytes = [UInt8](repeating: 0, count: 32)
        _ = SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes)
        let verifier = Data(bytes).base64URLEncodedString()
        let digest = SHA256.hash(data: Data(verifier.utf8))
        let challenge = Data(digest).base64URLEncodedString()
        return (verifier, challenge)
    }

    func signIn(
        connector: ConnectorConfig,
        manualClientId: String? = nil,
        urlSession: URLSession = .shared
    ) async throws -> OAuthTokenBundle {
        let mcpURL = try ConnectorsStore.validateEndpointURL(connector.url)
        let metadata = try await Self.discoverAuthMetadata(mcpURL: mcpURL, session: urlSession)

        var resolvedClientId = manualClientId?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        var resolvedClientSecret: String? = nil

        if resolvedClientId.isEmpty {
            guard let regEndpoint = metadata.registrationEndpoint,
                  let regURL = URL(string: regEndpoint) else {
                throw MCPClientError.oauthFailed("Server requires a Client ID and does not advertise dynamic client registration.")
            }
            var regReq = URLRequest(url: regURL, timeoutInterval: 15)
            regReq.httpMethod = "POST"
            regReq.setValue("application/json", forHTTPHeaderField: "Content-Type")
            let regPayload: [String: Any] = [
                "client_name": "JOAT Brain (iOS)",
                "redirect_uris": [Self.redirectURI],
                "grant_types": ["authorization_code", "refresh_token"],
                "response_types": ["code"],
                "token_endpoint_auth_method": "none",
            ]
            regReq.httpBody = try JSONSerialization.data(withJSONObject: regPayload)
            let (regData, regResp) = try await urlSession.data(for: regReq)
            let status = (regResp as? HTTPURLResponse)?.statusCode ?? 0
            guard (200..<300).contains(status),
                  let regObj = (try? JSONSerialization.jsonObject(with: regData)) as? [String: Any],
                  let cid = regObj["client_id"] as? String, !cid.isEmpty else {
                let rawErr = String(data: regData, encoding: .utf8)?.lowercased() ?? ""
                if rawErr.contains("redirect") || status == 400 {
                    throw MCPClientError.oauthRedirectRejected(connector.displayTitle)
                }
                throw MCPClientError.oauthFailed("Dynamic client registration returned HTTP \(status).")
            }
            resolvedClientId = cid
            resolvedClientSecret = regObj["client_secret"] as? String
        }

        let pkce = Self.pkcePair()
        let state = UUID().uuidString.lowercased()
        guard var authComps = URLComponents(string: metadata.authorizationEndpoint) else {
            throw MCPClientError.oauthFailed("Invalid authorization endpoint.")
        }
        var q = authComps.queryItems ?? []
        q.append(contentsOf: [
            URLQueryItem(name: "response_type", value: "code"),
            URLQueryItem(name: "client_id", value: resolvedClientId),
            URLQueryItem(name: "redirect_uri", value: Self.redirectURI),
            URLQueryItem(name: "code_challenge", value: pkce.challenge),
            URLQueryItem(name: "code_challenge_method", value: "S256"),
            URLQueryItem(name: "state", value: state),
        ])
        authComps.queryItems = q
        guard let authURL = authComps.url else {
            throw MCPClientError.oauthFailed("Could not construct authorization URL.")
        }

        let callbackURL: URL = try await withCheckedThrowingContinuation { cont in
            let webSession = ASWebAuthenticationSession(
                url: authURL,
                callbackURLScheme: Self.callbackScheme
            ) { [weak self] url, error in
                self?.activeSession = nil
                if let error {
                    cont.resume(throwing: MCPClientError.oauthFailed(error.localizedDescription))
                    return
                }
                guard let url else {
                    cont.resume(throwing: MCPClientError.oauthFailed("No callback URL returned."))
                    return
                }
                cont.resume(returning: url)
            }
            webSession.presentationContextProvider = self
            webSession.prefersEphemeralWebBrowserSession = false
            self.activeSession = webSession
            if !webSession.start() {
                self.activeSession = nil
                cont.resume(throwing: MCPClientError.oauthFailed("Could not start authentication session."))
            }
        }

        guard let cbComps = URLComponents(url: callbackURL, resolvingAgainstBaseURL: false) else {
            throw MCPClientError.oauthFailed("Invalid OAuth callback URL.")
        }
        let returnedState = cbComps.queryItems?.first(where: { $0.name == "state" })?.value
        guard returnedState == state else {
            throw MCPClientError.oauthFailed("OAuth state mismatch.")
        }
        if let oauthErr = cbComps.queryItems?.first(where: { $0.name == "error" })?.value {
            throw MCPClientError.oauthFailed(oauthErr)
        }
        guard let code = cbComps.queryItems?.first(where: { $0.name == "code" })?.value, !code.isEmpty else {
            throw MCPClientError.oauthFailed("Authorization code missing in callback.")
        }
        guard let tokenURL = URL(string: metadata.tokenEndpoint) else {
            throw MCPClientError.oauthFailed("Invalid token endpoint.")
        }

        return try await Self.exchangeAuthorizationCode(
            tokenURL: tokenURL,
            code: code,
            verifier: pkce.verifier,
            clientId: resolvedClientId,
            clientSecret: resolvedClientSecret,
            session: urlSession
        )
    }

    private struct AuthMetadata {
        let authorizationEndpoint: String
        let tokenEndpoint: String
        let registrationEndpoint: String?
    }

    private nonisolated static func discoverAuthMetadata(
        mcpURL: URL,
        session: URLSession
    ) async throws -> AuthMetadata {
        var baseComps = URLComponents(url: mcpURL, resolvingAgainstBaseURL: false)!
        baseComps.query = nil
        baseComps.fragment = nil

        var authServerOriginURL: URL? = nil
        var prmComps = baseComps
        prmComps.path = "/.well-known/oauth-protected-resource"
        if let prmURL = prmComps.url,
           let (data, resp) = try? await session.data(from: prmURL),
           ((resp as? HTTPURLResponse)?.statusCode ?? 0) == 200,
           let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
           let servers = obj["authorization_servers"] as? [String],
           let first = servers.first,
           let parsed = URL(string: first) {
            authServerOriginURL = parsed
        }

        let origin = authServerOriginURL ?? mcpURL
        var metaComps = URLComponents(url: origin, resolvingAgainstBaseURL: false)!
        metaComps.path = "/.well-known/oauth-authorization-server"
        metaComps.query = nil
        guard let metaURL = metaComps.url else {
            throw MCPClientError.oauthFailed("Could not resolve OAuth discovery URL.")
        }
        let (metaData, metaResp) = try await session.data(from: metaURL)
        guard ((metaResp as? HTTPURLResponse)?.statusCode ?? 0) == 200,
              let metaObj = (try? JSONSerialization.jsonObject(with: metaData)) as? [String: Any],
              let authEP = metaObj["authorization_endpoint"] as? String,
              let tokenEP = metaObj["token_endpoint"] as? String else {
            throw MCPClientError.oauthFailed("Server does not publish /.well-known/oauth-authorization-server.")
        }
        return AuthMetadata(
            authorizationEndpoint: authEP,
            tokenEndpoint: tokenEP,
            registrationEndpoint: metaObj["registration_endpoint"] as? String
        )
    }

    private nonisolated static func exchangeAuthorizationCode(
        tokenURL: URL,
        code: String,
        verifier: String,
        clientId: String,
        clientSecret: String?,
        session: URLSession
    ) async throws -> OAuthTokenBundle {
        var req = URLRequest(url: tokenURL, timeoutInterval: 15)
        req.httpMethod = "POST"
        req.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        var form = URLComponents()
        var items = [
            URLQueryItem(name: "grant_type", value: "authorization_code"),
            URLQueryItem(name: "code", value: code),
            URLQueryItem(name: "redirect_uri", value: redirectURI),
            URLQueryItem(name: "client_id", value: clientId),
            URLQueryItem(name: "code_verifier", value: verifier),
        ]
        if let clientSecret, !clientSecret.isEmpty {
            items.append(URLQueryItem(name: "client_secret", value: clientSecret))
        }
        form.queryItems = items
        req.httpBody = form.percentEncodedQuery?.data(using: .utf8)

        let (data, resp) = try await session.data(for: req)
        guard ((resp as? HTTPURLResponse)?.statusCode ?? 0) == 200,
              let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let access = obj["access_token"] as? String, !access.isEmpty else {
            throw MCPClientError.oauthFailed("Token exchange failed.")
        }
        let expiresIn = (obj["expires_in"] as? NSNumber)?.doubleValue
        return OAuthTokenBundle(
            accessToken: access,
            refreshToken: obj["refresh_token"] as? String,
            expiresAt: expiresIn.map { Date().addingTimeInterval($0) },
            tokenEndpoint: tokenURL.absoluteString,
            clientId: clientId,
            clientSecret: clientSecret
        )
    }

    nonisolated static func refreshAccessToken(
        tokenURL: URL,
        refreshToken: String,
        clientId: String?,
        clientSecret: String?,
        session: URLSession
    ) async throws -> OAuthTokenBundle {
        var req = URLRequest(url: tokenURL, timeoutInterval: 15)
        req.httpMethod = "POST"
        req.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        var form = URLComponents()
        var items = [
            URLQueryItem(name: "grant_type", value: "refresh_token"),
            URLQueryItem(name: "refresh_token", value: refreshToken),
        ]
        if let clientId, !clientId.isEmpty {
            items.append(URLQueryItem(name: "client_id", value: clientId))
        }
        if let clientSecret, !clientSecret.isEmpty {
            items.append(URLQueryItem(name: "client_secret", value: clientSecret))
        }
        form.queryItems = items
        req.httpBody = form.percentEncodedQuery?.data(using: .utf8)

        let (data, resp) = try await session.data(for: req)
        guard ((resp as? HTTPURLResponse)?.statusCode ?? 0) == 200,
              let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let access = obj["access_token"] as? String, !access.isEmpty else {
            throw MCPClientError.oauthFailed("Token refresh failed.")
        }
        let expiresIn = (obj["expires_in"] as? NSNumber)?.doubleValue
        return OAuthTokenBundle(
            accessToken: access,
            refreshToken: (obj["refresh_token"] as? String) ?? refreshToken,
            expiresAt: expiresIn.map { Date().addingTimeInterval($0) },
            tokenEndpoint: tokenURL.absoluteString,
            clientId: clientId,
            clientSecret: clientSecret
        )
    }
}

private extension Data {
    func base64URLEncodedString() -> String {
        base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }
}
