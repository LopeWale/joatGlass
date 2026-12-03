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

func runEntry() {
    let sema = DispatchSemaphore(value: 0)
    Task { @MainActor in
        do {
            try testStoreKeychainAndValidation()
            try await testStreamableHTTPMCPAndREST()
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
