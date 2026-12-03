// Unit & integration test suite for iPhone-native Streamable HTTP MCP & Custom REST Connectors:
// 1. `ConnectorPreset.joatlabsPublisher()`, slug/URL validation, `.oauthPKCE` / `.rest` Mac-sync gating,
//    `ConnectorsStore` persistence (zero secrets on disk), `ConnectorsKeychain` (`kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly`
//    with unsigned test fallback & CRLF/forbidden header rejection), and `ConnectorRunRecord` cap (`50`).
// 2. `MCPClient` Streamable HTTP JSON-RPC 2.0 (`application/json` + `text/event-stream` SSE with `: keep-alive`,
//    `\r\n`, multi-line `data:`, unaddressed server notifications, `Mcp-Session-Id`, `202 Accepted` on
//    `notifications/initialized`, cursor-paginated `tools/list`, automatic 1-shot re-initialize on `404`
//    session eviction, and `executeREST` `{param}` / query / JSON body execution).
//
// Run directly via:
//   DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer xcrun swift \
//     tests/ios/test_connectors_mcp_and_tools.swift

import Foundation

#if !JOAT_COMPILED_WITH_SOURCES
private func resolveSimulatorUDID(env: [String: String]) -> String {
    let listProc = Process()
    listProc.executableURL = URL(fileURLWithPath: "/usr/bin/xcrun")
    listProc.arguments = ["simctl", "list", "devices", "available", "-j"]
    listProc.environment = env
    let pipe = Pipe()
    listProc.standardOutput = pipe
    try? listProc.run()
    listProc.waitUntilExit()
    let data = pipe.fileHandleForReading.readDataToEndOfFile()
    if let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
       let devicesByRuntime = root["devices"] as? [String: [[String: Any]]] {
        var fallbackIphone: String?
        for (runtime, devices) in devicesByRuntime where runtime.contains("iOS") {
            for dev in devices where (dev["isAvailable"] as? Bool) == true {
                let state = dev["state"] as? String ?? ""
                let name = dev["name"] as? String ?? ""
                let udid = dev["udid"] as? String ?? ""
                if state == "Booted", !udid.isEmpty {
                    return udid
                }
                if fallbackIphone == nil, name.contains("iPhone"), !udid.isEmpty {
                    fallbackIphone = udid
                }
            }
        }
        if let udid = fallbackIphone {
            let boot = Process()
            boot.executableURL = URL(fileURLWithPath: "/usr/bin/xcrun")
            boot.arguments = ["simctl", "boot", udid]
            boot.environment = env
            try? boot.run()
            boot.waitUntilExit()
            return udid
        }
    }
    return "booted"
}

func runEntry() {
    let testFile = URL(fileURLWithPath: #filePath)
    let repoRoot = testFile
        .deletingLastPathComponent()
        .deletingLastPathComponent()
        .deletingLastPathComponent()
    let sourcesDir = repoRoot.appendingPathComponent("apps/ios-companion/Sources")

    let tempDir = FileManager.default.temporaryDirectory
        .appendingPathComponent("joat_test_connectors_\(ProcessInfo.processInfo.processIdentifier)")
    try? FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: tempDir) }

    var env = ProcessInfo.processInfo.environment
    if env["DEVELOPER_DIR"] == nil {
        let defaultXcode = "/Applications/Xcode.app/Contents/Developer"
        if FileManager.default.fileExists(atPath: defaultXcode) {
            env["DEVELOPER_DIR"] = defaultXcode
        }
    }

    guard let entries = try? FileManager.default.contentsOfDirectory(
        at: sourcesDir,
        includingPropertiesForKeys: nil
    ) else {
        fputs("Failed to list Sources directory at \(sourcesDir.path)\n", stderr)
        exit(1)
    }

    var swiftInputs: [String] = []
    for url in entries.sorted(by: { $0.lastPathComponent < $1.lastPathComponent })
    where url.pathExtension == "swift" {
        if url.lastPathComponent == "JOATBrainApp.swift" {
            guard let raw = try? String(contentsOf: url, encoding: .utf8) else {
                fputs("Failed to read JOATBrainApp.swift\n", stderr)
                exit(1)
            }
            let stripped = raw.replacingOccurrences(of: "\n@main\n", with: "\n// @main\n")
            let staged = tempDir.appendingPathComponent("JOATBrainApp_NoMain.swift")
            try? stripped.write(to: staged, atomically: true, encoding: .utf8)
            swiftInputs.append(staged.path)
        } else {
            swiftInputs.append(url.path)
        }
    }

    let mainSwift = tempDir.appendingPathComponent("main.swift")
    let outBinary = tempDir.appendingPathComponent("connectors_runner")
    do {
        try FileManager.default.copyItem(at: testFile, to: mainSwift)
    } catch {
        fputs("Failed to stage main.swift: \(error)\n", stderr)
        exit(1)
    }

    let compile = Process()
    compile.executableURL = URL(fileURLWithPath: "/usr/bin/xcrun")
    compile.arguments = [
        "--sdk", "iphonesimulator",
        "swiftc",
        "-target", "arm64-apple-ios26.0-simulator",
        "-swift-version", "5",
        "-suppress-warnings",
        "-DDEBUG",
        "-DJOAT_COMPILED_WITH_SOURCES",
    ] + swiftInputs + [mainSwift.path, "-o", outBinary.path]
    compile.environment = env
    do {
        try compile.run()
        compile.waitUntilExit()
    } catch {
        fputs("Failed to launch swiftc: \(error)\n", stderr)
        exit(1)
    }
    if compile.terminationStatus != 0 {
        exit(compile.terminationStatus)
    }

    let simUDID = resolveSimulatorUDID(env: env)
    let runProc = Process()
    runProc.executableURL = URL(fileURLWithPath: "/usr/bin/xcrun")
    runProc.arguments = ["simctl", "spawn", simUDID, outBinary.path]
    runProc.environment = env
    do {
        try runProc.run()
        runProc.waitUntilExit()
        exit(runProc.terminationStatus)
    } catch {
        fputs("Failed to spawn simulator test runner: \(error)\n", stderr)
        exit(1)
    }
}
#else

private var passedAssertions = 0

private func expect(
    _ condition: @autoclosure () -> Bool,
    _ message: String,
    file: StaticString = #file,
    line: UInt = #line
) {
    if !condition() {
        fputs("FAIL [\(file):\(line)]: \(message)\n", stderr)
        exit(1)
    }
    passedAssertions += 1
}

private func expectEqual<T: Equatable>(
    _ actual: T,
    _ expected: T,
    _ message: String,
    file: StaticString = #file,
    line: UInt = #line
) {
    if actual != expected {
        fputs("FAIL [\(file):\(line)]: \(message) — got \(actual), expected \(expected)\n", stderr)
        exit(1)
    }
    passedAssertions += 1
}

private final class MockConnectorHTTPProtocol: URLProtocol {
    struct CannedResponse {
        let statusCode: Int
        let headers: [String: String]
        let body: Data
    }

    struct CapturedRequest {
        let url: String
        let method: String
        let headers: [String: String]
        let rawBody: String
        let jsonBody: [String: Any]?
    }

    private static let lock = NSLock()
    private static var responder: ((CapturedRequest) -> CannedResponse)?
    private static var captured: [CapturedRequest] = []

    static func install(_ handler: @escaping (CapturedRequest) -> CannedResponse) {
        lock.lock()
        responder = handler
        captured = []
        lock.unlock()
    }

    static func requests() -> [CapturedRequest] {
        lock.lock()
        defer { lock.unlock() }
        return captured
    }

    static func clearRequests() {
        lock.lock()
        captured = []
        lock.unlock()
    }

    private static func readBodyData(_ req: URLRequest) -> Data {
        if let d = req.httpBody { return d }
        guard let s = req.httpBodyStream else { return Data() }
        s.open()
        defer { s.close() }
        var out = Data()
        let buf = UnsafeMutablePointer<UInt8>.allocate(capacity: 4096)
        defer { buf.deallocate() }
        while s.hasBytesAvailable {
            let n = s.read(buf, maxLength: 4096)
            if n <= 0 { break }
            out.append(buf, count: n)
        }
        return out
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        let data = Self.readBodyData(request)
        let raw = String(data: data, encoding: .utf8) ?? ""
        let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
        let snap = CapturedRequest(
            url: request.url?.absoluteString ?? "",
            method: request.httpMethod ?? "GET",
            headers: request.allHTTPHeaderFields ?? [:],
            rawBody: raw,
            jsonBody: json
        )
        Self.lock.lock()
        Self.captured.append(snap)
        let handler = Self.responder
        Self.lock.unlock()

        guard let handler else {
            client?.urlProtocol(self, didFailWithError: URLError(.badServerResponse))
            return
        }
        let resp = handler(snap)
        let http = HTTPURLResponse(
            url: request.url ?? URL(string: "https://publish.joatlabs.dev/mcp")!,
            statusCode: resp.statusCode,
            httpVersion: "HTTP/1.1",
            headerFields: resp.headers
        )!
        client?.urlProtocol(self, didReceive: http, cacheStoragePolicy: .notAllowed)
        if !resp.body.isEmpty {
            client?.urlProtocol(self, didLoad: resp.body)
        }
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}

// MARK: - 1. Store, Preset, Validation, & Keychain Hygiene

@MainActor
private func testStoreKeychainAndValidation() throws {
    let tempDir = FileManager.default.temporaryDirectory
        .appendingPathComponent("joat_connectors_store_\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: tempDir) }

    // Preset verification
    let preset = ConnectorPreset.joatlabsPublisher()
    expectEqual(preset.slug, "joatlabs", "Preset slug is 'joatlabs'")
    expectEqual(preset.displayTitle, "JOATLABS Publisher", "Preset title")
    expectEqual(preset.kind, .mcp, "Preset kind is .mcp")
    expectEqual(preset.url, "https://publish.joatlabs.dev/mcp", "Preset URL")
    expectEqual(preset.authMode, .bearer, "Preset authMode is .bearer")
    expectEqual(preset.approvalPolicy, .confirmWrites, "Preset approvalPolicy is .confirmWrites")
    expectEqual(preset.shareWithAgentTerminal, true, "Preset shares with Mac Agent Terminal by default")

    // Slug validation
    expect((try? ConnectorsStore.validateSlug("joat")) == nil, "Reserved slug 'joat' must be rejected")
    expect((try? ConnectorsStore.validateSlug("JOAT Labs!")) == nil, "Invalid characters in slug rejected")
    expectEqual(try ConnectorsStore.validateSlug("joatlabs"), "joatlabs", "Valid slug accepted")

    // URL validation
    expect((try? ConnectorsStore.validateEndpointURL("https://publish.joatlabs.dev/mcp")) != nil, "HTTPS accepted")
    expect((try? ConnectorsStore.validateEndpointURL("http://127.0.0.1:19876/mcp")) != nil, "Loopback 127.0.0.1 HTTP accepted")
    expect((try? ConnectorsStore.validateEndpointURL("http://localhost:8799/mcp")) != nil, "Loopback localhost HTTP accepted")
    expect((try? ConnectorsStore.validateEndpointURL("http://192.168.1.10/mcp")) == nil, "Private LAN plain HTTP rejected")
    expect((try? ConnectorsStore.validateEndpointURL("http://169.254.169.254/latest")) == nil, "Link-local metadata HTTP rejected")
    expect((try? ConnectorsStore.validateEndpointURL("ftp://publish.joatlabs.dev/mcp")) == nil, "Non-HTTP scheme rejected")

    // Keychain storage + zero secrets in connectors.json
    let store = ConnectorsStore(directory: tempDir)
    let secretToken = "joat_pub_super_secret_token_9911"
    let secretHeaderVal = "hdr_secret_value_7722"
    var cfg = preset
    cfg.authMode = .customHeaders
    let secretPayload = ConnectorSecretPayload(
        bearerToken: secretToken,
        customHeaders: ["X-Publish-Scope": secretHeaderVal],
        oauth: nil
    )
    try store.upsert(cfg, secret: secretPayload)
    defer { ConnectorsKeychain.delete(connectorId: cfg.id) }

    let diskJSON = try String(contentsOf: tempDir.appendingPathComponent("connectors.json"), encoding: .utf8)
    expect(!diskJSON.contains(secretToken), "connectors.json NEVER stores bearerToken")
    expect(!diskJSON.contains(secretHeaderVal), "connectors.json NEVER stores custom header secrets")

    let loadedSecret = ConnectorsKeychain.load(connectorId: cfg.id)
    expectEqual(loadedSecret?.bearerToken, secretToken, "Keychain round-trips bearerToken")
    expectEqual(loadedSecret?.customHeaders?["X-Publish-Scope"], secretHeaderVal, "Keychain round-trips custom header")

    let resolved = try ConnectorsKeychain.resolvedHeaders(for: cfg)
    expectEqual(resolved["X-Publish-Scope"], secretHeaderVal, "resolvedHeaders includes custom header")

    // Forbidden / CRLF header names rejected
    var badHeaderCfg = preset
    badHeaderCfg.id = "bad-hdr-test"
    badHeaderCfg.slug = "badhdr"
    badHeaderCfg.authMode = .customHeaders
    _ = ConnectorsKeychain.save(
        ConnectorSecretPayload(bearerToken: nil, customHeaders: ["Host": "evil.example.com"], oauth: nil),
        connectorId: badHeaderCfg.id
    )
    defer { ConnectorsKeychain.delete(connectorId: badHeaderCfg.id) }
    expect((try? ConnectorsKeychain.resolvedHeaders(for: badHeaderCfg)) == nil, "Forbidden 'Host' header rejected")

    // `.oauthPKCE` and `.rest` force `shareWithAgentTerminal == false`
    var pkceCfg = preset
    pkceCfg.id = "pkce-1"
    pkceCfg.slug = "pkce_mcp"
    pkceCfg.authMode = .oauthPKCE
    pkceCfg.shareWithAgentTerminal = true
    try store.upsert(pkceCfg, secret: nil)
    expectEqual(
        store.connectors.first(where: { $0.id == "pkce-1" })?.shareWithAgentTerminal,
        false,
        "oauthPKCE forces shareWithAgentTerminal = false"
    )

    // Write-classification check for all 11 JOATLABS Publisher tools
    let readNames = ["get_content_schema", "list_content", "get_content", "preview", "get_status"]
    let writeNames = ["create_draft", "update_draft", "import_pdf", "publish", "withdraw_content", "retry_job"]
    for name in readNames {
        let spec = ConnectorToolSpec(
            name: name, title: name, description: "", inputSchemaJSON: "{\"type\":\"object\"}",
            readOnlyHint: nil, destructiveHint: nil, enabled: true, approvalOverride: nil
        )
        expectEqual(
            ConnectorsStore.toolRequiresConfirmation(connector: preset, tool: spec),
            false,
            "Read-only tool '\(name)' auto-runs without ConfirmGate"
        )
    }
    for name in writeNames {
        let spec = ConnectorToolSpec(
            name: name, title: name, description: "", inputSchemaJSON: "{\"type\":\"object\"}",
            readOnlyHint: nil, destructiveHint: nil, enabled: true, approvalOverride: nil
        )
        expectEqual(
            ConnectorsStore.toolRequiresConfirmation(connector: preset, tool: spec),
            true,
            "Mutating/publishing tool '\(name)' requires ConfirmGate"
        )
    }

    // Run audit log capped at 50 entries
    for idx in 1...60 {
        store.recordRun(
            ConnectorRunRecord(
                connectorTitle: "JOATLABS Publisher",
                toolName: "list_content",
                status: .succeeded,
                durationMs: idx,
                summary: "Run \(idx)"
            )
        )
    }
    expectEqual(store.recentRuns.count, 50, "ConnectorRunRecord history capped at 50")
    expectEqual(store.recentRuns.first?.summary, "Run 60", "Newest run is first")
}

// MARK: - 2. Streamable HTTP MCP Client (JSON + SSE + Cursor Pagination + 404 Re-Init + REST)

@MainActor
private func testStreamableHTTPMCPAndREST() async throws {
    let ephem = URLSessionConfiguration.ephemeral
    ephem.protocolClasses = [MockConnectorHTTPProtocol.self]
    let mockSession = URLSession(configuration: ephem)
    let client = MCPClient(session: mockSession)

    var connector = ConnectorPreset.joatlabsPublisher()
    connector.id = "mcp-live-test"
    let bearer = "tok_streamable_mcp_123"
    _ = ConnectorsKeychain.save(
        ConnectorSecretPayload(bearerToken: bearer, customHeaders: nil, oauth: nil),
        connectorId: connector.id
    )
    defer { ConnectorsKeychain.delete(connectorId: connector.id) }

    var initCount = 0
    var evictedOnce = false

    MockConnectorHTTPProtocol.install { req in
        if req.url.contains("/api/items/") {
            // REST test branch
            let payload = #"{"ok":true,"url":"\#(req.url)","method":"\#(req.method)","body":\#(req.rawBody.isEmpty ? "null" : req.rawBody)}"#
            return .init(statusCode: 200, headers: ["Content-Type": "application/json"], body: Data(payload.utf8))
        }

        let auth = req.headers["Authorization"] ?? req.headers["authorization"] ?? ""
        if auth != "Bearer \(bearer)" {
            return .init(statusCode: 401, headers: ["Content-Type": "application/json"], body: Data(#"{"error":"unauthorized"}"#.utf8))
        }
        let method = req.jsonBody?["method"] as? String ?? ""
        let reqId = req.jsonBody?["id"] as? Int ?? 0
        let sentSession = req.headers["Mcp-Session-Id"] ?? req.headers["mcp-session-id"] ?? ""

        switch method {
        case "initialize":
            initCount += 1
            let sess = "sess-\(initCount)"
            let body = #"{"jsonrpc":"2.0","id":\#(reqId),"result":{"protocolVersion":"2025-03-26","capabilities":{"tools":{}},"serverInfo":{"name":"joatlabs-publisher","version":"1.0.0"}}}"#
            return .init(
                statusCode: 200,
                headers: ["Content-Type": "application/json", "Mcp-Session-Id": sess],
                body: Data(body.utf8)
            )

        case "notifications/initialized":
            return .init(statusCode: 202, headers: [:], body: Data())

        case "tools/list":
            let params = req.jsonBody?["params"] as? [String: Any]
            let cursor = params?["cursor"] as? String
            if cursor == nil {
                let sse = ": keep-alive\r\n\r\n"
                    + "event: message\r\n"
                    + "data: {\"jsonrpc\":\"2.0\",\"method\":\"notifications/message\",\"params\":{\"level\":\"info\"}}\r\n\r\n"
                    + "event: message\r\n"
                    + "data: {\"jsonrpc\":\"2.0\",\"id\":\(reqId),\r\n"
                    + "data: \"result\":{\"tools\":[{\"name\":\"list_content\",\"title\":\"List Content\",\"description\":\"List drafts and posts\",\"inputSchema\":{\"type\":\"object\"},\"annotations\":{\"readOnlyHint\":true}}],\"nextCursor\":\"page2\"}}\r\n\r\n"
                return .init(
                    statusCode: 200,
                    headers: ["Content-Type": "text/event-stream; charset=utf-8"],
                    body: Data(sse.utf8)
                )
            } else {
                let json = #"{"jsonrpc":"2.0","id":\#(reqId),"result":{"tools":[{"name":"publish","title":"Publish","description":"Publish a draft","inputSchema":{"type":"object","properties":{"id":{"type":"string"}},"required":["id"]},"annotations":{"destructiveHint":true}}]}}"#
                return .init(
                    statusCode: 200,
                    headers: ["Content-Type": "application/json"],
                    body: Data(json.utf8)
                )
            }

        case "tools/call":
            if sentSession == "sess-1" && !evictedOnce {
                evictedOnce = true
                return .init(statusCode: 404, headers: ["Content-Type": "text/plain"], body: Data("Session expired".utf8))
            }
            let params = req.jsonBody?["params"] as? [String: Any]
            let toolName = params?["name"] as? String ?? ""
            let sse = "data: {\"jsonrpc\":\"2.0\",\"id\":\(reqId),\"result\":{\"content\":[{\"type\":\"text\",\"text\":\"Called \(toolName) on \(sentSession)\"}]}}\n\n"
            return .init(
                statusCode: 200,
                headers: ["Content-Type": "text/event-stream"],
                body: Data(sse.utf8)
            )

        default:
            return .init(statusCode: 400, headers: [:], body: Data())
        }
    }

    let discovered = try await client.discoverTools(for: connector)
    expectEqual(discovered.count, 2, "Discovered both paginated tools across SSE + JSON pages")
    expectEqual(discovered[0].name, "list_content", "Page 1 SSE tool parsed")
    expectEqual(discovered[0].readOnlyHint, true, "Page 1 readOnlyHint parsed")
    expectEqual(discovered[1].name, "publish", "Page 2 JSON tool parsed")
    expectEqual(discovered[1].destructiveHint, true, "Page 2 destructiveHint parsed")
    expectEqual(initCount, 1, "Initial discovery initialized session once")

    // `callTool` hits 404 on `sess-1` first, automatically re-initializes (`sess-2`), and retries!
    let callOutput = try await client.callTool(
        connector: connector,
        toolName: "list_content",
        arguments: ["status": "draft"]
    )
    expectEqual(callOutput, "Called list_content on sess-2", "404 session eviction transparently re-initialized to sess-2")
    expectEqual(initCount, 2, "Re-initialized exactly once on 404")

    // Custom REST connector execution (`{slug}` path substitution + JSON body)
    let restConnector = ConnectorConfig(
        id: connector.id,
        slug: "webhook_demo",
        displayTitle: "Webhook Demo",
        kind: .rest,
        enabled: true,
        url: "https://api.joatlabs.dev/api/items/{item_id}",
        authMode: .bearer,
        approvalPolicy: .confirmWrites,
        shareWithAgentTerminal: false,
        discoveredTools: [],
        restSpec: RESTActionSpec(
            httpMethod: "POST",
            description: "Trigger item webhook",
            parameters: [
                RESTParamSpec(name: "item_id", type: "string", description: "Item ID", required: true),
                RESTParamSpec(name: "note", type: "string", description: "Note text", required: false),
            ],
            bodyEncoding: "json"
        ),
        lastVerifiedAt: nil,
        lastError: nil
    )
    let restOut = try await client.executeREST(
        connector: restConnector,
        arguments: ["item_id": "draft-42", "note": "Ship it"]
    )
    expect(restOut.contains("https://api.joatlabs.dev/api/items/draft-42"), "REST path parameter {item_id} substituted")
    expect(restOut.contains("Ship it"), "REST remaining arguments encoded as JSON body")
}

// MARK: - 3. Dynamic PhoneToolBelt Injection, Inline ConfirmGate (<= 120 UTF-16), & AppleOnDeviceLink Scoring

private final class RecordingTestLink: PluginLink {
    var sent: [[String: Any]] = []
    func send(_ object: [String: Any]) { sent.append(object) }
    func clear() { sent.removeAll() }
}

private func containsForbiddenGeminiKey(_ dict: [String: Any]) -> String? {
    let forbidden: Set<String> = [
        "$schema", "additionalProperties", "minLength", "maxLength",
        "pattern", "anyOf", "oneOf", "allOf", "default",
    ]
    for (k, v) in dict {
        if forbidden.contains(k) { return k }
        if let sub = v as? [String: Any], let bad = containsForbiddenGeminiKey(sub) { return bad }
        if let arr = v as? [[String: Any]] {
            for item in arr {
                if let bad = containsForbiddenGeminiKey(item) { return bad }
            }
        }
    }
    return nil
}

@MainActor
private func testDynamicPhoneToolBeltConfirmGateAndOnDeviceSelection() async throws {
    let tempDir = FileManager.default.temporaryDirectory
        .appendingPathComponent("joat_belt_connectors_\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: tempDir) }

    let store = ConnectorsStore(directory: tempDir)
    let ephem = URLSessionConfiguration.ephemeral
    ephem.protocolClasses = [MockConnectorHTTPProtocol.self]
    let client = MCPClient(session: URLSession(configuration: ephem))

    let link = RecordingTestLink()
    let server = LoopbackServer(port: 0)
    let stt = Transcriber(kind: .dictation(words: ["JOAT"]), label: "test")
    let voice = Voice()
    voice.spokenReplies = false
    let brain = Brain(server: server, stt: stt, shadow: nil, voice: voice, linkOverride: link)
    let belt = brain.toolBelt!
    belt.connectorsStore = store
    belt.mcpClient = client

    let joatlabsTools: [(name: String, readOnly: Bool?)] = [
        ("get_content_schema", true),
        ("list_content", true),
        ("get_content", true),
        ("preview", true),
        ("get_status", true),
        ("create_draft", false),
        ("update_draft", false),
        ("import_pdf", false),
        ("publish", false),
        ("withdraw_content", false),
        ("retry_job", false),
    ]

    let complexSchema = """
    {"$schema":"http://json-schema.org/draft-07/schema#","type":"object","additionalProperties":false,"properties":{"id":{"type":"string","description":"\(String(repeating: "Content ID ", count: 12))"},"expectedRevision":{"anyOf":[{"type":"integer"},{"type":"null"}],"description":"Expected revision"},"destinations":{"type":"array","items":{"type":"string","enum":["website","linkedin","x","substack_note"]}},"title":{"type":"string"}},"required":["id"]}
    """

    var cfg = ConnectorPreset.joatlabsPublisher()
    cfg.id = "belt-joatlabs"
    cfg.discoveredTools = joatlabsTools.map { item in
        ConnectorToolSpec(
            name: item.name,
            title: item.name,
            description: "JOATLABS publishing tool \(item.name) for blog, paper, LinkedIn, X, and Substack",
            inputSchemaJSON: complexSchema,
            readOnlyHint: item.readOnly,
            destructiveHint: item.name == "publish" || item.name == "withdraw_content",
            enabled: true,
            approvalOverride: nil
        )
    }
    // Also add 2 extra-long colliding tool names to verify deterministic <=64-char naming
    let longPrefix = String(repeating: "very_long_publishing_workflow_operation_name_", count: 2)
    cfg.discoveredTools.append(
        ConnectorToolSpec(
            name: longPrefix + "alpha",
            title: "Long Alpha",
            description: "Long tool A",
            inputSchemaJSON: "{\"type\":\"object\"}",
            readOnlyHint: true,
            destructiveHint: false,
            enabled: true,
            approvalOverride: nil
        )
    )
    cfg.discoveredTools.append(
        ConnectorToolSpec(
            name: longPrefix + "beta",
            title: "Long Beta",
            description: "Long tool B",
            inputSchemaJSON: "{\"type\":\"object\"}",
            readOnlyHint: true,
            destructiveHint: false,
            enabled: true,
            approvalOverride: nil
        )
    )

    try store.upsert(
        cfg,
        secret: ConnectorSecretPayload(bearerToken: "tok_belt_live_999", customHeaders: nil, oauth: nil)
    )
    defer { ConnectorsKeychain.delete(connectorId: cfg.id) }

    // 3a. Dynamic tool injection & schema sanitization
    let toolNames = Set(belt.tools.map(\.name))
    for item in joatlabsTools {
        expect(toolNames.contains("joatlabs__\(item.name)"), "Injected dynamic tool joatlabs__\(item.name)")
    }
    let joatlabsInjected = belt.tools.filter { $0.name.hasPrefix("joatlabs__") }
    expectEqual(joatlabsInjected.count, 13, "All 11 JOATLABS tools + 2 long-name tools injected without collision")
    for tool in joatlabsInjected {
        expect(tool.name.count <= 64, "Tool name '\(tool.name)' is <= 64 chars")
    }
    let publishTool = belt.tools.first(where: { $0.name == "joatlabs__publish" })
    let listTool = belt.tools.first(where: { $0.name == "joatlabs__list_content" })
    expectEqual(publishTool?.timeoutSeconds, 40.0, "Confirmable write tool uses 40s watchdog")
    expectEqual(listTool?.timeoutSeconds, 15.0, "Read-only tool keeps 15s watchdog")

    for decl in belt.geminiDeclarations where (decl["name"] as? String)?.hasPrefix("joatlabs__") == true {
        if let params = decl["parameters"] as? [String: Any] {
            expectEqual(containsForbiddenGeminiKey(params), nil, "Gemini declaration strips $schema/additionalProperties/anyOf")
            if let props = params["properties"] as? [String: Any],
               let revProp = props["expectedRevision"] as? [String: Any] {
                expectEqual(revProp["type"] as? String, "INTEGER", "anyOf nullable integer unwrapped to INTEGER for Gemini")
            }
        }
    }

    // Disabling the connector removes its tools immediately with zero Brain re-init
    store.setEnabled(id: cfg.id, enabled: false)
    expect(!belt.tools.contains(where: { $0.name.hasPrefix("joatlabs__") }), "Disabling connector immediately removes dynamic tools")
    store.setEnabled(id: cfg.id, enabled: true)
    expect(belt.tools.contains(where: { $0.name == "joatlabs__publish" }), "Re-enabling connector immediately restores dynamic tools")

    // 3b. AppleOnDeviceLink dynamic connector selection & FoundationModels GenerationSchema
    let selectedForPublish = AppleOnDeviceLink.selectTools(
        for: "publish my latest blog draft on JOATLABS to LinkedIn and X",
        lensContext: nil,
        from: belt.tools
    )
    expect(selectedForPublish.contains(where: { $0.name == "joatlabs__publish" }),
           "AppleOnDeviceLink.selectTools includes joatlabs__publish")
    expect(AppleOnDeviceLink.canBuildSchemas(for: selectedForPublish),
           "AppleOnDeviceLink builds valid FoundationModels GenerationSchema for selected MCP tools")

    // 3c. Read-only execution vs. Inline ConfirmGate (<= 120 UTF-16, Decline & Multi-Step Accept)
    var rpcCalls: [String] = []
    MockConnectorHTTPProtocol.install { req in
        let method = req.jsonBody?["method"] as? String ?? ""
        let reqId = req.jsonBody?["id"] as? Int ?? 0
        switch method {
        case "initialize":
            let body = #"{"jsonrpc":"2.0","id":\#(reqId),"result":{"protocolVersion":"2025-03-26","capabilities":{"tools":{}}}}"#
            return .init(statusCode: 200, headers: ["Content-Type": "application/json", "Mcp-Session-Id": "belt-s1"], body: Data(body.utf8))
        case "notifications/initialized":
            return .init(statusCode: 202, headers: [:], body: Data())
        case "tools/call":
            let params = req.jsonBody?["params"] as? [String: Any]
            let name = params?["name"] as? String ?? ""
            rpcCalls.append(name)
            let body = #"{"jsonrpc":"2.0","id":\#(reqId),"result":{"content":[{"type":"text","text":"ok:\#(name):rev=1"}]}}"#
            return .init(statusCode: 200, headers: ["Content-Type": "application/json"], body: Data(body.utf8))
        default:
            return .init(statusCode: 400, headers: [:], body: Data())
        }
    }

    // Read-only `list_content` auto-runs with zero `confirm.request`
    link.clear()
    let listOutcome = await belt.execute(name: "joatlabs__list_content", arguments: [:])
    expectEqual(listOutcome.output, "ok:list_content:rev=1", "Read-only MCP tool returned live output")
    expectEqual(listOutcome.claimsLens, false, "Read-only MCP tool keeps JOAT conversation open")
    expect(!link.sent.contains { ($0["kind"] as? String) == "confirm.request" }, "Read-only MCP tool never prompts ConfirmGate")
    expectEqual(store.recentRuns.first?.status, .succeeded, "Read-only run recorded as .succeeded")

    // Write tool `publish` with huge emoji title:
    // Case 1: Declined on G2 (`accepted: false`) -> ZERO `tools/call` HTTP requests!
    rpcCalls.removeAll()
    link.clear()
    let hugeEmojiTitle = "🚀🧪🔥 " + String(repeating: "Quantum Agentic Architecture ", count: 25)
    let declineTask = Task { @MainActor in
        await belt.execute(
            name: "joatlabs__publish",
            arguments: [
                "id": "draft-99",
                "title": hugeEmojiTitle,
                "expectedRevision": 2,
                "destinations": ["website", "linkedin", "x"],
            ]
        )
    }
    for _ in 0..<50 where !link.sent.contains(where: { ($0["kind"] as? String) == "confirm.request" }) {
        try? await Task.sleep(nanoseconds: 10_000_000)
    }
    guard let confirmReq = link.sent.last(where: { ($0["kind"] as? String) == "confirm.request" }) else {
        expect(false, "Expected confirm.request for joatlabs__publish")
        return
    }
    let promptText = confirmReq["prompt"] as? String ?? ""
    expect(promptText.utf16.count <= 120, "ConfirmGate prompt strictly <= 120 UTF-16 units (got \(promptText.utf16.count))")
    expectEqual(String(decoding: Array(promptText.utf16), as: UTF16.self), promptText, "Prompt has no split UTF-16 surrogate pairs")

    // Simulate wearer double-tap decline on G2
    brain.router.route(
        kind: "confirm",
        message: [
            "kind": "confirm",
            "actionId": confirmReq["actionId"] as Any,
            "accepted": false,
            "challengeId": confirmReq["challengeId"] as Any,
            "sessionId": confirmReq["sessionId"] as Any,
            "payloadDigest": confirmReq["payloadDigest"] as Any,
            "previewDigest": confirmReq["previewDigest"] as Any,
        ],
        raw: "{}"
    )
    let declinedOutcome = await declineTask.value
    expectEqual(rpcCalls, [], "Declined ConfirmGate sent ZERO MCP tools/call requests")
    expectEqual(declinedOutcome.claimsLens, false, "Declined connector call returns claimsLens=false")
    expect(declinedOutcome.output.contains("Cancelled on glasses"), "Declined outcome explains cancellation")
    expectEqual(store.recentRuns.first?.status, .declined, "Declined run recorded as .declined")

    // Case 2: Accepted on G2 (`accepted: true`) across a 2-step chain (`create_draft` -> `publish`)
    // verifying `claimsLens == false` and zero duplicate `assistant.overlay` receipts!
    for stepTool in ["joatlabs__create_draft", "joatlabs__publish"] {
        link.clear()
        let acceptTask = Task { @MainActor in
            await belt.execute(
                name: stepTool,
                arguments: ["id": "draft-99", "title": "Shipping MCP Connectors", "expectedRevision": 1]
            )
        }
        for _ in 0..<50 where !link.sent.contains(where: { ($0["kind"] as? String) == "confirm.request" }) {
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
        guard let req = link.sent.last(where: { ($0["kind"] as? String) == "confirm.request" }) else {
            expect(false, "Expected confirm.request for \(stepTool)")
            return
        }
        expect((req["prompt"] as? String ?? "").utf16.count <= 120, "\(stepTool) prompt <= 120 UTF-16 units")
        brain.router.route(
            kind: "confirm",
            message: [
                "kind": "confirm",
                "actionId": req["actionId"] as Any,
                "accepted": true,
                "challengeId": req["challengeId"] as Any,
                "sessionId": req["sessionId"] as Any,
                "payloadDigest": req["payloadDigest"] as Any,
                "previewDigest": req["previewDigest"] as Any,
            ],
            raw: "{}"
        )
        let acceptedOutcome = await acceptTask.value
        expect(acceptedOutcome.output.hasPrefix("ok:"), "\(stepTool) executed after touchpad accept")
        expectEqual(acceptedOutcome.claimsLens, false, "\(stepTool) keeps claimsLens=false so multi-step LLM loop continues")
        expect(!link.sent.contains { ($0["kind"] as? String) == "assistant.overlay" },
               "\(stepTool) emits zero duplicate assistant.overlay receipts inside tool runner")
    }
    expectEqual(rpcCalls, ["create_draft", "publish"], "Multi-step create_draft -> publish executed in order")
}

// MARK: - 4. MacTerminal `connectors.sync` & Sanitized `/v1/state` Decoding

@MainActor
private func testMacTerminalConnectorsSync() async throws {
    let ephem = URLSessionConfiguration.ephemeral
    ephem.protocolClasses = [MockConnectorHTTPProtocol.self]
    let terminal = MacTerminal(
        config: MacTerminal.Config(url: "https://mac-test.example.com/terminal", token: "term-tok-1"),
        session: URLSession(configuration: ephem)
    )

    var cfg = ConnectorPreset.joatlabsPublisher()
    cfg.id = "sync-joatlabs"
    cfg.discoveredTools = [
        ConnectorToolSpec(
            name: "list_content", title: "List", description: "", inputSchemaJSON: "{\"type\":\"object\"}",
            readOnlyHint: true, destructiveHint: false, enabled: true, approvalOverride: nil
        ),
        ConnectorToolSpec(
            name: "publish", title: "Publish", description: "", inputSchemaJSON: "{\"type\":\"object\"}",
            readOnlyHint: false, destructiveHint: true, enabled: true, approvalOverride: nil
        ),
        ConnectorToolSpec(
            name: "withdraw_content", title: "Withdraw", description: "", inputSchemaJSON: "{\"type\":\"object\"}",
            readOnlyHint: false, destructiveHint: true, enabled: false, approvalOverride: nil
        ),
    ]
    _ = ConnectorsKeychain.save(
        ConnectorSecretPayload(bearerToken: "mac_sync_bearer_9988", customHeaders: nil, oauth: nil),
        connectorId: cfg.id
    )
    defer { ConnectorsKeychain.delete(connectorId: cfg.id) }

    // Non-shared REST & PKCE connectors must NOT be sent in `connectors.sync`
    var restCfg = cfg
    restCfg.id = "rest-local-only"
    restCfg.slug = "rest_local"
    restCfg.kind = .rest
    restCfg.shareWithAgentTerminal = false

    MockConnectorHTTPProtocol.install { req in
        if req.url.hasSuffix("/v1/config") {
            let reply = """
            {"ok":true,"agents":[],"connectors":[{"slug":"joatlabs","title":"JOATLABS Publisher","url":"https://publish.joatlabs.dev/mcp","enabled":true,"hasAuth":true,"disabledToolsCount":1}],"notice":"Synced 1 MCP connector across Mac agents."}
            """
            return .init(statusCode: 200, headers: ["Content-Type": "application/json"], body: Data(reply.utf8))
        }
        return .init(statusCode: 404, headers: [:], body: Data())
    }

    let ok = await terminal.syncConnectors([cfg, restCfg])
    expectEqual(ok, true, "MacTerminal.syncConnectors succeeded")
    let posted = MockConnectorHTTPProtocol.requests().last(where: { $0.url.hasSuffix("/v1/config") })
    expectEqual(posted?.jsonBody?["action"] as? String, "connectors.sync", "Posted action == connectors.sync")
    let syncedArr = posted?.jsonBody?["connectors"] as? [[String: Any]] ?? []
    expectEqual(syncedArr.count, 1, "Only shared non-PKCE MCP connector sent to Mac")
    expectEqual(syncedArr.first?["slug"] as? String, "joatlabs", "Synced slug == joatlabs")
    expectEqual(syncedArr.first?["bearerToken"] as? String, "mac_sync_bearer_9988", "Synced Bearer token over authenticated TLS")
    expectEqual(syncedArr.first?["autoAllowTools"] as? [String], ["list_content"], "Read-only tools marked autoAllowTools")
    expectEqual(syncedArr.first?["confirmTools"] as? [String], ["publish"], "Write tools marked confirmTools")
    expectEqual(syncedArr.first?["disabledTools"] as? [String], ["withdraw_content"], "Disabled tools forwarded")

    expectEqual(terminal.state.connectors.count, 1, "Decoded state.connectors from Mac response")
    expectEqual(terminal.state.connectors.first?.slug, "joatlabs", "Decoded connector summary slug")
    expectEqual(terminal.state.connectors.first?.hasAuth, true, "Decoded connector summary hasAuth")
}

// MARK: - 5. JOAT Brain UI (`ConnectorsView`, `HomeConnectorsCard`) & OAuth Deep-Link Hook

@MainActor
private func testConnectorsUIAndRuntimeHooks() throws {
    let dir = FileManager.default.temporaryDirectory
        .appendingPathComponent("joat_connectors_ui_\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: dir) }
    let store = ConnectorsStore(directory: dir)

    expectEqual(
        store.homeSummaryLine(macSyncedCount: 0),
        "Connect MCP & REST APIs — JOATLABS Publisher ready",
        "Empty store renders preset callout on HomeView"
    )

    var joatlabs = ConnectorPreset.joatlabsPublisher()
    joatlabs.id = "ui-joatlabs"
    joatlabs.discoveredTools = (1...11).map { idx in
        ConnectorToolSpec(
            name: "tool_\(idx)",
            title: "Tool \(idx)",
            description: "Tool \(idx)",
            inputSchemaJSON: "{\"type\":\"object\"}",
            readOnlyHint: idx <= 5,
            destructiveHint: idx > 5,
            enabled: true,
            approvalOverride: nil
        )
    }
    try store.upsert(
        joatlabs,
        secret: ConnectorSecretPayload(bearerToken: "ui_tok_123", customHeaders: nil, oauth: nil)
    )
    defer { ConnectorsKeychain.delete(connectorId: joatlabs.id) }

    expectEqual(
        store.homeSummaryLine(macSyncedCount: 1),
        "1 MCP active · 11 tools · Synced to Mac",
        "Active JOATLABS connector with 11 tools + Mac sync renders concise Home summary"
    )

    // Verify SwiftUI views instantiate cleanly on MainActor
    let connectorsScreen = ConnectorsView(store: store)
    let homeCard = HomeConnectorsCard(
        store: store,
        macSyncedCount: 1,
        openConnectors: {}
    )
    expect(String(describing: type(of: connectorsScreen)).contains("ConnectorsView"), "ConnectorsView instantiates cleanly")
    expect(String(describing: type(of: homeCard)).contains("HomeConnectorsCard"), "HomeConnectorsCard instantiates cleanly")

    // Verify `JOATRuntime.handleIncomingURL` intercepts `joatbrain://oauth/callback` and leaves PDF/text shares untouched
    let oauthURL = URL(string: "joatbrain://oauth/callback?code=xyz&state=s1")!
    let pdfURL = URL(fileURLWithPath: "/tmp/research-draft.pdf")
    expectEqual(
        JOATRuntime.handleIncomingURL(oauthURL),
        true,
        "joatbrain://oauth/callback is intercepted by MCPOAuthCoordinator"
    )
    expectEqual(
        JOATRuntime.handleIncomingURL(pdfURL),
        false,
        "File share URLs pass through to PrepTargetPicker"
    )
}

// MARK: - 6. Review Fix-Pass Regression Tests (OAuth 401 Retry, Session Invalidation, Reconcile, Form Slug, Union Schemas)

@MainActor
private func testReviewFixPassRegressions() async throws {
    let dir = FileManager.default.temporaryDirectory
        .appendingPathComponent("joat_connectors_fixes_\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: dir) }

    let ephem = URLSessionConfiguration.ephemeral
    ephem.protocolClasses = [MockConnectorHTTPProtocol.self]
    let client = MCPClient(session: URLSession(configuration: ephem))
    let store = ConnectorsStore(directory: dir, mcpClient: client)

    // 6a. `upsert` and `remove` invalidate `MCPClient` cached `Mcp-Session-Id`
    var mcpCfg = ConnectorPreset.joatlabsPublisher()
    mcpCfg.id = "fix-session-cache"
    try store.upsert(mcpCfg, secret: ConnectorSecretPayload(bearerToken: "tok1", customHeaders: nil, oauth: nil))
    defer { ConnectorsKeychain.delete(connectorId: mcpCfg.id) }

    client.setCachedSessionId("stale-sid-1", for: mcpCfg.id)
    expectEqual(client.cachedSessionId(for: mcpCfg.id), "stale-sid-1", "Seeded cached session ID")
    mcpCfg.url = "https://publish.joatlabs.dev/mcp?v=2"
    try store.upsert(mcpCfg, secret: nil)
    expectEqual(client.cachedSessionId(for: mcpCfg.id), nil, "upsert clears cached Mcp-Session-Id")

    client.setCachedSessionId("stale-sid-2", for: mcpCfg.id)
    store.remove(id: mcpCfg.id)
    expectEqual(client.cachedSessionId(for: mcpCfg.id), nil, "remove clears cached Mcp-Session-Id")

    // 6b. 1-shot OAuth 401 refresh retry when `expiresAt == nil` across BOTH `callTool` and `executeREST`
    let oauthMCP = ConnectorConfig(
        id: "fix-oauth-401",
        slug: "oauth_srv",
        displayTitle: "OAuth MCP",
        kind: .mcp,
        enabled: true,
        url: "https://mcp.example.com/mcp",
        authMode: .oauthPKCE,
        approvalPolicy: .confirmWrites,
        shareWithAgentTerminal: false,
        discoveredTools: [],
        restSpec: nil,
        lastVerifiedAt: nil,
        lastError: nil
    )
    _ = ConnectorsKeychain.save(
        ConnectorSecretPayload(
            bearerToken: nil,
            customHeaders: nil,
            oauth: OAuthTokenBundle(
                accessToken: "expired_no_exp_token",
                refreshToken: "refresh_tok_1",
                expiresAt: nil,
                tokenEndpoint: "https://auth.example.com/oauth/token",
                clientId: "cid-1",
                clientSecret: nil
            )
        ),
        connectorId: oauthMCP.id
    )
    defer { ConnectorsKeychain.delete(connectorId: oauthMCP.id) }

    var refreshCount = 0
    MockConnectorHTTPProtocol.install { req in
        if req.url == "https://auth.example.com/oauth/token" {
            refreshCount += 1
            let tok = #"{"access_token":"refreshed_live_token","refresh_token":"refresh_tok_2","expires_in":3600}"#
            return .init(statusCode: 200, headers: ["Content-Type": "application/json"], body: Data(tok.utf8))
        }
        let auth = req.headers.first(where: { $0.key.caseInsensitiveCompare("Authorization") == .orderedSame })?.value ?? ""
        if auth != "Bearer refreshed_live_token" {
            return .init(statusCode: 401, headers: [:], body: Data("unauthorized".utf8))
        }
        if req.url.hasSuffix("/rest-check") {
            return .init(statusCode: 200, headers: ["Content-Type": "text/plain"], body: Data("rest-refreshed-ok".utf8))
        }
        let method = req.jsonBody?["method"] as? String ?? ""
        let reqId = req.jsonBody?["id"] as? Int ?? 0
        if method == "initialize" {
            let b = #"{"jsonrpc":"2.0","id":\#(reqId),"result":{"protocolVersion":"2025-03-26","capabilities":{}}}"#
            return .init(statusCode: 200, headers: ["Content-Type": "application/json", "Mcp-Session-Id": "oa-s1"], body: Data(b.utf8))
        }
        if method == "notifications/initialized" {
            return .init(statusCode: 202, headers: [:], body: Data())
        }
        let b = #"{"jsonrpc":"2.0","id":\#(reqId),"result":{"content":[{"type":"text","text":"mcp-refreshed-ok"}]}}"#
        return .init(statusCode: 200, headers: ["Content-Type": "application/json"], body: Data(b.utf8))
    }

    let oauthOut = try await client.callTool(connector: oauthMCP, toolName: "ping", arguments: [:])
    expectEqual(oauthOut, "mcp-refreshed-ok", "MCPClient.callTool refreshed OAuth token on 401 and succeeded")
    expectEqual(refreshCount, 1, "Performed exactly 1 OAuth token refresh")
    expectEqual(ConnectorsKeychain.load(connectorId: oauthMCP.id)?.oauth?.accessToken, "refreshed_live_token", "Saved refreshed access token to Keychain")

    // Expire token again to verify `executeREST` 401 refresh retry too
    _ = ConnectorsKeychain.save(
        ConnectorSecretPayload(
            bearerToken: nil,
            customHeaders: nil,
            oauth: OAuthTokenBundle(
                accessToken: "stale_rest_tok",
                refreshToken: "refresh_tok_2",
                expiresAt: nil,
                tokenEndpoint: "https://auth.example.com/oauth/token",
                clientId: "cid-1",
                clientSecret: nil
            )
        ),
        connectorId: oauthMCP.id
    )
    var oauthREST = oauthMCP
    oauthREST.kind = .rest
    oauthREST.url = "https://mcp.example.com/rest-check"
    let restRefreshedOut = try await client.executeREST(connector: oauthREST, arguments: [:])
    expectEqual(restRefreshedOut, "rest-refreshed-ok", "MCPClient.executeREST refreshed OAuth token on 401 and succeeded")
    expectEqual(refreshCount, 2, "executeREST triggered 1-shot OAuth refresh")

    // 6c. MacTerminal connect reconciliation clears deleted connectors & retries after transient failure
    let terminal = MacTerminal(
        config: MacTerminal.Config(url: "https://mac-reconcile.example.com/terminal", token: "t1"),
        session: URLSession(configuration: ephem)
    )
    terminal.autoSyncLocalConnectors = true
    terminal.connectorsStore = store // store currently has 0 connectors!

    var syncAttempt = 0
    MockConnectorHTTPProtocol.install { req in
        if req.url.hasSuffix("/v1/state") {
            let s = #"{"agents":[],"connectors":[{"slug":"joatlabs","title":"JOATLABS Publisher","url":"https://publish.joatlabs.dev/mcp","enabled":true,"hasAuth":true,"disabledToolsCount":0}]}"#
            return .init(statusCode: 200, headers: ["Content-Type": "application/json"], body: Data(s.utf8))
        }
        if req.url.hasSuffix("/v1/config") {
            syncAttempt += 1
            if syncAttempt == 1 {
                return .init(statusCode: 503, headers: ["Content-Type": "application/json"], body: Data(#"{"error":"busy"}"#.utf8))
            }
            return .init(statusCode: 200, headers: ["Content-Type": "application/json"], body: Data(#"{"ok":true,"agents":[],"connectors":[]}"#.utf8))
        }
        return .init(statusCode: 404, headers: [:], body: Data())
    }

    await terminal.fetchState(quiet: true) // Attempt 1 fails with 503 -> must NOT lock out retry!
    expectEqual(syncAttempt, 1, "First fetchState attempted connectors.sync to clear stale remote connector")
    await terminal.fetchState(quiet: true) // Attempt 2 succeeds -> clears remote connectors!
    expectEqual(syncAttempt, 2, "Second fetchState retried connectors.sync after transient 503")
    expectEqual(terminal.state.connectors.count, 0, "Cleared stale remote connector on Mac")

    // 6d. UI form slug auto-suggestion & custom header clearing
    var currentSlug = ""
    currentSlug = ConnectorFormLogic.updatedSlugOnTitleChange("L", currentSlug: currentSlug, slugManuallyEdited: false)
    currentSlug = ConnectorFormLogic.updatedSlugOnTitleChange("Li", currentSlug: currentSlug, slugManuallyEdited: false)
    currentSlug = ConnectorFormLogic.updatedSlugOnTitleChange("Linear MCP", currentSlug: currentSlug, slugManuallyEdited: false)
    expectEqual(currentSlug, "linear_mcp", "Slug updates across multi-char typing when not manually edited")
    let lockedSlug = ConnectorFormLogic.updatedSlugOnTitleChange("Other Name", currentSlug: "custom_slug", slugManuallyEdited: true)
    expectEqual(lockedSlug, "custom_slug", "Manually edited slug is preserved when title changes")

    var hdrCfg = ConnectorPreset.joatlabsPublisher()
    hdrCfg.id = "fix-clear-hdrs"
    hdrCfg.slug = "hdr_clear"
    hdrCfg.authMode = .customHeaders
    try store.upsert(hdrCfg, secret: ConnectorSecretPayload(bearerToken: nil, customHeaders: ["X-Secret": "old"], oauth: nil))
    defer { ConnectorsKeychain.delete(connectorId: hdrCfg.id) }
    expectEqual(ConnectorsKeychain.load(connectorId: hdrCfg.id)?.customHeaders?["X-Secret"], "old", "Seeded custom header")
    let clearOverride = try ConnectorFormLogic.buildSecretOverride(
        authMode: .customHeaders,
        rotatedBearerToken: "",
        customHeaders: [(name: "", value: "")]
    )
    try store.upsert(hdrCfg, secret: clearOverride)
    expectEqual(ConnectorsKeychain.load(connectorId: hdrCfg.id)?.customHeaders, nil, "Clearing custom header rows removes stale header secret from Keychain")

    // 6e. Untyped `anyOf` / `oneOf` enum & object branches unwrap cleanly across Gemini, Claude, and Apple On-Device
    let unionSchema: [String: Any] = [
        "type": "object",
        "properties": [
            "status": [
                "anyOf": [
                    ["enum": ["draft", "published"]],
                    ["type": "null"],
                ],
                "description": "Filter status",
            ],
            "filter": [
                "oneOf": [
                    ["properties": ["tag": ["type": "string"]]],
                    ["type": "null"],
                ],
            ],
        ],
    ]
    let gemSanitized = PhoneToolBelt.sanitizeGeminiSchema(unionSchema)
    let gemProps = gemSanitized["properties"] as? [String: Any]
    let gemStatus = gemProps?["status"] as? [String: Any]
    let gemFilter = gemProps?["filter"] as? [String: Any]
    expectEqual(gemStatus?["enum"] as? [String], ["draft", "published"], "Gemini preserves untyped anyOf enum choices")
    expectEqual(gemFilter?["type"] as? String, "OBJECT", "Gemini unwraps untyped oneOf object properties")

    let claudeSanitized = PhoneToolBelt.sanitizeClaudeSchema(unionSchema)
    let claudeProps = claudeSanitized["properties"] as? [String: Any]
    let claudeStatus = claudeProps?["status"] as? [String: Any]
    expectEqual(claudeStatus?["enum"] as? [String], ["draft", "published"], "Claude preserves untyped anyOf enum choices")
    expect((try? AppleOnDeviceLink.buildSchema(toolName: "joatlabs__list", raw: unionSchema)) != nil,
           "AppleOnDeviceLink builds GenerationSchema for untyped union enum & object branches")
}

func runEntry() {
    let sema = DispatchSemaphore(value: 0)
    Task { @MainActor in
        do {
            try testStoreKeychainAndValidation()
            try await testStreamableHTTPMCPAndREST()
            try await testDynamicPhoneToolBeltConfirmGateAndOnDeviceSelection()
            try await testMacTerminalConnectorsSync()
            try testConnectorsUIAndRuntimeHooks()
            try await testReviewFixPassRegressions()
            print("PASS: all \(passedAssertions) connector store & Streamable HTTP MCP assertions succeeded.")
        } catch {
            fputs("FAIL: unexpected error \(error)\n", stderr)
            exit(1)
        }
        sema.signal()
    }
    while sema.wait(timeout: .now()) == .timedOut {
        RunLoop.main.run(until: Date().addingTimeInterval(0.01))
    }
}
#endif

runEntry()
