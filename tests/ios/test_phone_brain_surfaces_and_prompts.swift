// Comprehensive unit & integration test suite for Phone-First JOAT Brain:
// 1. `Cards` persistence (`joat.cards.store.v2`), `originId` deduplication,
//    200-ID FIFO dismissal tombstones across reconnects & process restarts,
//    `keep = 100` 1:1 unread count parity across `hud.notifications` / `hud.ambient` / `NOTIFICATIONS`,
//    exact elapsed `at` timestamps from `Messages` & `Mail`, and critical wire ordering
//    (`publish()` BEFORE `hud.text` notification popup!).
// 2. `Prompts` + `Brain` pre-prompt fence (`spokeUntil < listeningSince ?? askedAt`),
//    multi-clause dictation accumulation (`1.5s` `settleWorkItem` on `body` / `instruction`),
//    volatile speech sliding window, `0 ms` tap commit (`prompt-commit`), and `Messages`
//    `"Loading Messages from your Mac…"` sync state.
// 3. `CapabilityMenu` zero-handoff routing (`CapabilityMenu.macPages == []`, `Messages`,
//    `Agent Terminal`, `Activity` summary rows, and direct voice opens `"open Claude"`,
//    `"open Codex"`, `"open Antigravity"`).
// 4. `MacTerminal` (`SessionItem` + `resumeSession`) and 3-level `GlassesTerminal`
//    (`AGENT TERMINAL` -> `AGENT TERMINAL · <LANE>` -> 5-container `agent_terminal.view`),
//    live polling deduplication, `[!] Approval needed: ...` formatting, and all 5
//    `terminal.action` gestures (`begin_terminal_input`, `approve_terminal`, `deny_terminal`,
//    `cancel_terminal`, `retry_terminal`).
//
// Run directly via:
//   DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer xcrun swift \
//     tests/ios/test_phone_brain_surfaces_and_prompts.swift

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
        .appendingPathComponent("joat_test_phone_brain_\(ProcessInfo.processInfo.processIdentifier)")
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
    let outBinary = tempDir.appendingPathComponent("phone_brain_runner")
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
import UIKit
import PencilKit

// MARK: - Assertions & Mock Infrastructure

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
        fputs("FAIL [\(file):\(line)]: \(message)\n  actual:   \(actual)\n  expected: \(expected)\n", stderr)
        exit(1)
    }
    passedAssertions += 1
}

private final class RecordingLink: PluginLink {
    private let lock = NSLock()
    private var storage: [[String: Any]] = []

    var sent: [[String: Any]] {
        lock.lock()
        defer { lock.unlock() }
        return storage
    }

    func send(_ object: [String: Any]) {
        lock.lock()
        storage.append(object)
        lock.unlock()
    }

    func clear() {
        lock.lock()
        storage.removeAll()
        lock.unlock()
    }
}

private final class MockRelayURLProtocol: URLProtocol {
    struct RecordedRequest {
        let method: String
        let url: String
        let authorization: String?
        let body: [String: Any]?
    }

    struct CannedResponse {
        let statusCode: Int
        let body: Data
    }

    private static let lock = NSLock()
    private static var handler: ((URLRequest, [String: Any]?) -> CannedResponse)?
    private static var requests: [RecordedRequest] = []

    static func install(_ h: @escaping (URLRequest, [String: Any]?) -> CannedResponse) {
        lock.lock()
        handler = h
        requests = []
        lock.unlock()
    }

    static func recordedRequests() -> [RecordedRequest] {
        lock.lock()
        defer { lock.unlock() }
        return requests
    }

    static func clearRequests() {
        lock.lock()
        requests.removeAll()
        lock.unlock()
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        var data = request.httpBody
        if data == nil, let stream = request.httpBodyStream {
            stream.open()
            var buf = [UInt8](repeating: 0, count: 4096)
            var out = Data()
            while stream.hasBytesAvailable {
                let n = stream.read(&buf, maxLength: buf.count)
                if n > 0 { out.append(buf, count: n) } else { break }
            }
            stream.close()
            data = out
        }
        let parsedBody = data.flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }

        Self.lock.lock()
        Self.requests.append(
            RecordedRequest(
                method: request.httpMethod ?? "GET",
                url: request.url?.absoluteString ?? "",
                authorization: request.value(forHTTPHeaderField: "Authorization"),
                body: parsedBody
            )
        )
        let h = Self.handler
        Self.lock.unlock()

        let canned = h?(request, parsedBody) ?? CannedResponse(statusCode: 500, body: Data("{}".utf8))
        let http = HTTPURLResponse(
            url: request.url ?? URL(string: "https://mac-mini.example.ts.net")!,
            statusCode: canned.statusCode,
            httpVersion: "HTTP/1.1",
            headerFields: ["Content-Type": "application/json"]
        )!
        client?.urlProtocol(self, didReceive: http, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: canned.body)
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}

// MARK: - 1. Cards Persistence, Deduplication, Ages, Parity & Wire Ordering

@MainActor
private func testCardsPersistenceDedupTimestampsAndOrdering() async {
    let suiteName = "joat.test.cards.\(UUID().uuidString)"
    let defaults = UserDefaults(suiteName: suiteName)!
    defer { defaults.removePersistentDomain(forName: suiteName) }

    let link = RecordingLink()
    let cards = Cards(link: link, defaults: defaults)
    expectEqual(Cards.keep, 100, "Cards.keep holds a busy day of notifications")

    let now = Date()
    let fifteenMinAgo = now.addingTimeInterval(-15 * 60)
    let twoHoursAgo = now.addingTimeInterval(-2 * 3600)

    // 1a. Post 3 cards with past/current timestamps and verify CRITICAL wire ordering:
    // `hud.notifications` + `hud.ambient` MUST arrive BEFORE `hud.text` (containerId 2)!
    link.clear()
    cards.post(
        source: "Alex Rivera",
        channel: "Messages",
        summary: "Prototype PCB arrived",
        body: "Prototype PCB arrived — ready for bench bring-up.",
        at: twoHoursAgo,
        originId: "msg:mac-501"
    )

    let frames1 = link.sent
    let notifIdx = frames1.firstIndex { $0.string("kind") == "hud.notifications" }
    let ambientIdx = frames1.firstIndex { $0.string("kind") == "hud.ambient" }
    let popupIdx = frames1.firstIndex {
        $0.string("kind") == "hud.text"
            && $0.int("containerId") == 2
            && $0.string("contentKind") == "notification"
    }
    expect(notifIdx != nil && ambientIdx != nil && popupIdx != nil,
           "Cards.post emitted hud.notifications, hud.ambient, and hud.text popup")
    if let n = notifIdx, let a = ambientIdx, let p = popupIdx {
        expect(n < p && a < p,
               "CRITICAL: hud.notifications (\(n)) and hud.ambient (\(a)) emitted BEFORE hud.text popup (\(p))")
    }

    let wireCards1 = (frames1[notifIdx ?? 0]["cards"] as? [[String: Any]]) ?? []
    expectEqual(wireCards1.count, 1, "1 unread card in hud.notifications")
    expectEqual(
        wireCards1.first?["at"] as? Int,
        Int(twoHoursAgo.timeIntervalSince1970 * 1000),
        "hud.notifications carries true past timestamp (2h ago, never Date() at post time)"
    )
    expectEqual(Cards.age(twoHoursAgo, now: now), "2h", "Cards.age formats 2h ago")
    expectEqual(Cards.age(fifteenMinAgo, now: now), "15m", "Cards.age formats 15m ago")

    // 1b. Duplicate `originId` while active is ignored completely
    link.clear()
    cards.post(
        source: "Alex Rivera",
        channel: "Messages",
        summary: "Prototype PCB arrived",
        body: "Prototype PCB arrived — ready for bench bring-up.",
        at: twoHoursAgo,
        originId: "msg:mac-501"
    )
    expectEqual(link.sent.count, 0, "Duplicate active originId produces 0 frames")
    expectEqual(cards.active.count, 1, "Active count stays 1 after duplicate originId")

    // Post 2 more cards (`15m ago` and `now`)
    cards.post(
        source: "Sarah Chen",
        channel: "Mail",
        summary: "Q4 Launch — Sign-off ready",
        body: "Q4 Launch\nAll firmware checks are green.",
        at: fifteenMinAgo,
        originId: "mail:acct1:900"
    )
    cards.post(
        source: "Mom",
        channel: "Messages",
        summary: "Dinner at 7!",
        body: "Dinner at 7!",
        at: now,
        originId: "msg:mac-502"
    )
    expectEqual(cards.active.count, 3, "3 active unread cards")
    let latestAmbient = link.sent.last { $0.string("kind") == "hud.ambient" }
    let latestNotifs = link.sent.last { $0.string("kind") == "hud.notifications" }
    expectEqual(latestAmbient?.int("unread"), 3, "hud.ambient unread == 3")
    expectEqual((latestNotifs?["cards"] as? [[String: Any]])?.count, 3, "hud.notifications count == 3")

    // 1c. Dismiss via `notification-dismiss` uplink + `dismiss(_:)`, then reconnect & restart!
    let firstCardId = cards.active[0].id
    cards.handle(
        kind: "input",
        message: ["kind": "input", "event": ["containerName": "notification-dismiss", "traceId": firstCardId]]
    )
    expectEqual(cards.active.count, 2, "Unread count decremented to 2 after notification-dismiss")
    expect(cards.dismissedOriginIds.contains("msg:mac-501"), "Recorded msg:mac-501 in dismissedOriginIds")

    // Dismiss remaining 2 cards
    cards.dismiss(cards.active.map(\.id))
    expectEqual(cards.active.count, 0, "All cards dismissed -> 0 active")

    // Reconnect WebSocket (`pluginConnected()`) -> ZERO dismissed cards reappear!
    link.clear()
    cards.pluginConnected()
    let reconnectNotifs = link.sent.first { $0.string("kind") == "hud.notifications" }
    let reconnectAmbient = link.sent.first { $0.string("kind") == "hud.ambient" }
    expectEqual((reconnectNotifs?["cards"] as? [[String: Any]])?.count, 0,
                "ZERO dismissed cards reappear on pluginConnected()")
    expectEqual(reconnectAmbient?.int("unread"), 0, "hud.ambient unread == 0 on pluginConnected()")

    // Simulate full JOAT Brain process restart with a fresh `Cards` instance reading `defaults`
    let linkAfterRestart = RecordingLink()
    let restartedCards = Cards(link: linkAfterRestart, defaults: defaults)
    expectEqual(restartedCards.active.count, 0, "Restarted Cards restores acknowledged state (0 unread)")
    restartedCards.pluginConnected()
    let restartNotifs = linkAfterRestart.sent.first { $0.string("kind") == "hud.notifications" }
    expectEqual((restartNotifs?["cards"] as? [[String: Any]])?.count, 0,
                "ZERO dismissed cards reappear after process restart + pluginConnected()")

    // Attempting to re-post any dismissed origin (`msg:mac-501`, `mail:acct1:900`, `msg:mac-502`) is blocked!
    linkAfterRestart.clear()
    restartedCards.post(
        source: "Alex Rivera",
        channel: "Messages",
        summary: "Prototype PCB arrived",
        at: twoHoursAgo,
        originId: "msg:mac-501"
    )
    expectEqual(restartedCards.active.count, 0, "Dismissed origin tombstone survives restart and blocks replay")
    expectEqual(linkAfterRestart.sent.count, 0, "Zero frames emitted for replayed dismissed origin")

    // 1d. Verify the card cap and 200-item `dismissedOriginIds` cap
    for i in 1...120 {
        restartedCards.post(
            source: "Sender \(i)",
            channel: "Messages",
            summary: "Burst \(i)",
            originId: "msg:burst-\(i)"
        )
    }
    expectEqual(restartedCards.active.count, 100, "Active unread cards capped at Cards.keep")
    let capNotifs = linkAfterRestart.sent.last { $0.string("kind") == "hud.notifications" }
    let capAmbient = linkAfterRestart.sent.last { $0.string("kind") == "hud.ambient" }
    expectEqual((capNotifs?["cards"] as? [[String: Any]])?.count, 100, "hud.notifications sends every active card")
    expectEqual(capAmbient?.int("unread"), 100, "hud.ambient unread matches")

    for i in 1...230 {
        restartedCards.post(source: "S", channel: "Messages", summary: "T\(i)", originId: "origin-\(i)")
        if let lastId = restartedCards.active.last?.id {
            _ = restartedCards.acknowledge(lastId)
        }
    }
    expectEqual(restartedCards.dismissedOriginIds.count, 200, "dismissedOriginIds bounded to 200 items")
}

// MARK: - 2. Prompts Multi-Sentence Dictation, Pre-Prompt Fence, Tap Commit & Messages Mac Sync

@MainActor
private func testPromptsMultiClauseFenceAndMessagesSync() async {
    let link = RecordingLink()
    let prompts = Prompts(link: link)
    prompts.multiClauseSettleSeconds = 0.22 // fast deterministic test window (default verified separately)
    expectEqual(Prompts(link: link).multiClauseSettleSeconds, 2.4, "Default multiClauseSettleSeconds is 2.4s")

    // 2a. Pre-prompt fence (`spokeUntil < listeningSince ?? askedAt`)
    var committedAnswer: String? = "UNSET"
    prompts.ask("What should I say to Mom?", ownerKind: "messages", ownerId: "draft-1", field: "body") { said in
        committedAnswer = said
    }
    let promptFrame = link.sent.last { $0.string("kind") == "prompt.present" }
    let promptId = promptFrame?.string("promptId") ?? ""
    expect(!promptId.isEmpty, "prompt.present emitted promptId")

    // Utterance that ended 200ms BEFORE `ask()` (tail of "JOAT, text Mom") must be ignored!
    let preAskTime = Date().addingTimeInterval(-0.2)
    expectEqual(prompts.heard("text Mom", spokeUntil: preAskTime), true, "Prompts consumes pre-prompt speech without leaking")
    expectEqual(committedAnswer, "UNSET", "Pre-ask speech did NOT answer prompt")
    expectEqual(prompts.active, true, "Prompt remains active after pre-ask speech")

    // Simulate `prompt.ack` (`success: true`) arriving after a short delay, setting `listeningSince`
    let beforeAckTime = Date()
    try? await Task.sleep(nanoseconds: 25_000_000)
    prompts.handle(kind: "prompt.ack", message: ["kind": "prompt.ack", "promptId": promptId, "success": true])

    // Speech that ended before `listeningSince` (while mic was still opening) is also fenced!
    _ = prompts.heard("stale mic-open tail", spokeUntil: beforeAckTime)
    expectEqual(committedAnswer, "UNSET", "Pre-ack speech before listeningSince did NOT answer prompt")
    expectEqual(prompts.active, true, "Prompt remains active after pre-ack speech")

    // 2b. Tap-only Stage 1 (`field == "body"`): clauses and volatile partials accumulate on the
    // card (`prompt.partial`) across multi-second pauses and NEVER auto-commit before `prompt-commit`!
    link.clear()
    _ = prompts.heard("Hey, I'm running 5 minutes late.", spokeUntil: Date())
    expectEqual(committedAnswer, "UNSET", "First clause does NOT prematurely finish body prompt")
    expectEqual(prompts.active, true, "Prompt stays open waiting for wearer tap")
    let partial1 = link.sent.last { $0.string("kind") == "prompt.partial" }?.string("text")
    expectEqual(partial1, "Hey, I'm running 5 minutes late.", "Published Clause 1 via prompt.partial")

    // Wait 140ms, then emit volatile speech for Clause 2!
    try? await Task.sleep(nanoseconds: 140_000_000)
    prompts.hearing("Start without")
    for _ in 0..<15 where link.sent.last(where: { $0.string("kind") == "prompt.partial" })?.string("text") != "Hey, I'm running 5 minutes late. Start without" {
        try? await Task.sleep(nanoseconds: 20_000_000)
    }
    let partialVolatile = link.sent.last { $0.string("kind") == "prompt.partial" }?.string("text")
    expectEqual(
        partialVolatile,
        "Hey, I'm running 5 minutes late. Start without",
        "Volatile speech combines with finalized Clause 1 in prompt.partial"
    )

    // Finalize Clause 2 and pause longer than `multiClauseSettleSeconds` (320ms > 220ms):
    // Stage 1 MUST NOT auto-close without the wearer tapping `tap: review` (`prompt-commit`)!
    _ = prompts.heard("Start without me.", spokeUntil: Date())
    let partial2 = link.sent.last { $0.string("kind") == "prompt.partial" }?.string("text")
    expectEqual(
        partial2,
        "Hey, I'm running 5 minutes late. Start without me.",
        "Both finalized clauses combined in prompt.partial"
    )
    try? await Task.sleep(nanoseconds: 320_000_000)
    expectEqual(committedAnswer, "UNSET", "Stage 1 NEVER cuts off on a silence timer before wearer taps review")
    expectEqual(prompts.active, true, "Stage 1 stays active across thinking pauses until tap")

    // Tapping `prompt-commit` commits both clauses immediately in 0 ms!
    prompts.handle(
        kind: "input",
        message: [
            "kind": "input",
            "event": ["containerName": "prompt-commit", "selectedName": promptId],
        ]
    )
    expectEqual(
        committedAnswer,
        "Hey, I'm running 5 minutes late. Start without me.",
        "Multi-clause body commits cleanly when wearer taps review"
    )
    expectEqual(prompts.active, false, "Prompt closed after tap")

    // 2c. Immediate `0 ms` tap commit (`prompt-commit`) combining finalized segments + live partial!
    var tapCommitted: String? = "UNSET"
    prompts.multiClauseSettleSeconds = 5.0 // long settle window to prove tap commits immediately!
    prompts.ask("What should Claude Code do?", ownerKind: "terminal", ownerId: "term-1", field: "instruction") { said in
        tapCommitted = said
    }
    let tapPromptId = link.sent.last { $0.string("kind") == "prompt.present" }?.string("promptId") ?? ""
    _ = prompts.heard("Check the failing tests.", spokeUntil: Date())
    prompts.hearing("And fix the timeout")
    expectEqual(tapCommitted, "UNSET", "Still listening before tap")

    prompts.handle(
        kind: "input",
        message: [
            "kind": "input",
            "event": ["containerName": "prompt-commit", "selectedName": tapPromptId],
        ]
    )
    expectEqual(
        tapCommitted,
        "Check the failing tests. And fix the timeout",
        "prompt-commit immediately commits segments + partial in 0 ms"
    )
    expectEqual(prompts.active, false, "Prompt inactive immediately after tap commit")

    // 2d. `recipient` field ALSO stays open across micro-pauses until tap (`prompt-commit`),
    // while `spokeUntil == nil` (`DebugSeed`) still finishes immediately!
    var recipientCommitted: String? = "UNSET"
    prompts.ask("Who should I text?", ownerKind: "messages", ownerId: "draft-2", field: "recipient") { said in
        recipientCommitted = said
    }
    let recPromptId = link.sent.last { $0.string("kind") == "prompt.present" }?.string("promptId") ?? ""
    _ = prompts.heard("Priya", spokeUntil: Date())
    expectEqual(recipientCommitted, "UNSET", "Recipient Stage 1 does NOT cut off on first .final word")
    expectEqual(prompts.active, true, "Recipient prompt stays open for full name until wearer taps")
    _ = prompts.heard("Nair", spokeUntil: Date())
    prompts.handle(
        kind: "input",
        message: [
            "kind": "input",
            "event": ["containerName": "prompt-commit", "selectedName": recPromptId],
        ]
    )
    expectEqual(recipientCommitted, "Priya Nair", "Recipient prompt combines full name on tap commit")

    var seedCommitted: String?
    prompts.ask("What should I say?", ownerKind: "messages", ownerId: "draft-3", field: "body") { said in
        seedCommitted = said
    }
    _ = prompts.heard("DebugSeed instant reply") // spokeUntil == nil
    expectEqual(seedCommitted, "DebugSeed instant reply", "spokeUntil == nil finishes immediately for DebugSeed/tests")

    // 2e. `Messages.pageList()` shows `"Loading Messages from your Mac…"` (`selectable: false`)
    // when Mac is configured and `macRows` / `texts` are empty, then repaints with threads!
    let sessionCfg = URLSessionConfiguration.ephemeral
    sessionCfg.protocolClasses = [MockRelayURLProtocol.self]
    let mockSession = URLSession(configuration: sessionCfg)
    let nowEpoch = Date().timeIntervalSince1970

    MockRelayURLProtocol.install { req, _ in
        if req.url?.path.hasSuffix("/v1/threads") == true {
            let doc: [String: Any] = [
                "threads": [
                    [
                        "id": "thr_mom",
                        "label": "Mom",
                        "group": false,
                        "preview": "See you tonight!",
                        "at": nowEpoch - 180,
                        "unread": true,
                    ]
                ]
            ]
            return .init(statusCode: 200, body: try! JSONSerialization.data(withJSONObject: doc))
        }
        return .init(statusCode: 200, body: Data("{}".utf8))
    }

    let cardSuite = "joat.test.msgcards.\(UUID().uuidString)"
    let cardDefaults = UserDefaults(suiteName: cardSuite)!
    defer { cardDefaults.removePersistentDomain(forName: cardSuite) }
    UserDefaults.standard.removeObject(forKey: Messages.storeKey)

    let msgLink = RecordingLink()
    let hud = Hud(link: msgLink)
    let confirm = ConfirmGate(link: msgLink)
    let msgCards = Cards(link: msgLink, defaults: cardDefaults)
    let messages = Messages(hud: hud, confirm: confirm, cards: msgCards)
    messages.mac = MacMessages(
        config: MacMessages.Config(url: "https://mac-mini.example.ts.net/messages", token: "tok"),
        session: mockSession
    )

    let initialPage = messages.pageList()
    expectEqual(initialPage.list["title"] as? String, "MESSAGES", "Initial page title is MESSAGES")
    expectEqual(
        initialPage.list["items"] as? [String],
        ["Loading Messages from your Mac…"],
        "Shows Loading Messages from your Mac… instead of 'connect your Mac' when Mac IS configured"
    )
    expectEqual(initialPage.list["selectable"] as? Bool, false, "Loading placeholder is non-selectable")

    var didRepaint = false
    messages.onChange = { didRepaint = true }
    messages.refreshFromMac()
    for _ in 0..<30 where !didRepaint {
        try? await Task.sleep(nanoseconds: 20_000_000)
    }
    expect(didRepaint, "refreshFromMac triggered onChange repaint")
    let loadedPage = messages.pageList()
    expectEqual(loadedPage.list["selectable"] as? Bool, true, "Loaded Messages page is selectable")
    expectEqual(loadedPage.senders, ["Mom"], "Loaded Mom thread from Mac")

    // Also verify `arrivedFromMac` passes true past `at` and deterministic `originId` (`msg:mac-<id>`)!
    let tenMinAgo = Date().addingTimeInterval(-600)
    var delivered = false
    messages.arrivedFromMac(
        MacMessages.Incoming(
            id: 777,
            thread: "thr_mom",
            label: "Mom",
            person: "Mom",
            group: false,
            replyable: true,
            text: "Picking up groceries",
            at: tenMinAgo,
            attachment: false
        ),
        done: { delivered = true }
    )
    for _ in 0..<30 where !delivered {
        try? await Task.sleep(nanoseconds: 20_000_000)
    }
    expectEqual(msgCards.active.count, 1, "Mac incoming message created 1 card")
    expectEqual(msgCards.active.first?.originId, "msg:mac-777", "Mac message card carries deterministic msg:mac-777 originId")
    expect(abs((msgCards.active.first?.at.timeIntervalSince1970 ?? 0) - tenMinAgo.timeIntervalSince1970) < 1.0,
           "Mac message card preserves exact sender timestamp")

    // Replaying the exact same `MacMessages.Incoming(id: 777)` never creates a second card!
    var deliveredDup = false
    messages.arrivedFromMac(
        MacMessages.Incoming(
            id: 777,
            thread: "thr_mom",
            label: "Mom",
            person: "Mom",
            group: false,
            replyable: true,
            text: "Picking up groceries",
            at: tenMinAgo,
            attachment: false
        ),
        done: { deliveredDup = true }
    )
    for _ in 0..<20 where !deliveredDup {
        try? await Task.sleep(nanoseconds: 15_000_000)
    }
    expectEqual(msgCards.active.count, 1, "Replayed Mac message row ID 777 did not create a duplicate card")

    // Verify `confirmHandleSuffix` & Mac thread reply confirmation prompt omit `" (…)"`
    // when `recipient` is an opaque Mac thread contact name (`"Maya Lin"`, 0 digits, no `@`)!
    expectEqual(
        Messages.confirmHandleSuffix(label: "Maya Lin", recipient: "Maya Lin", isGroup: false),
        "",
        "Opaque Mac thread label omits '(…)' suffix"
    )
    expectEqual(
        Messages.confirmHandleSuffix(label: "Maya Lin", recipient: "+13125551234", isGroup: false),
        " (…1234)",
        "Phone number recipient renders last 4 digits"
    )
    expectEqual(
        Messages.confirmHandleSuffix(label: "Maya Lin", recipient: "maya@example.com", isGroup: false),
        " (maya@example.com)",
        "Distinct email recipient renders email suffix"
    )
    expectEqual(
        Messages.confirmHandleSuffix(label: "maya@example.com", recipient: "maya@example.com", isGroup: false),
        "",
        "Email identical to label omits redundant suffix"
    )

    let msgPrompts = Prompts(link: msgLink)
    messages.link = msgLink
    messages.prompts = msgPrompts
    _ = messages.thread("Mom", requestId: "req-msg-reply", traceId: "trace-mom-1")
    msgLink.clear()
    messages.beginReply()
    _ = msgPrompts.heard("Grab us a booth inside.") // spokeUntil == nil finishes immediately
    let confirmFrame = msgLink.sent.last { $0.string("kind") == "confirm.request" }
    let confirmPromptText = confirmFrame?.string("prompt") ?? ""
    expect(
        confirmPromptText.hasPrefix("Send to Mom?"),
        "Mac thread reply confirmation renders 'Send to Mom?' without '(…)' (got: \(confirmPromptText))"
    )
    expect(
        !confirmPromptText.contains("(…)"),
        "Mac thread reply confirmation never contains '(…)'"
    )
    confirm.declineActive(reason: "test")
}

// MARK: - 3 & 4. Full 3-Level GlassesTerminal + CapabilityMenu Activity + Gestures

@MainActor
private func testGlassesTerminalThreeLevelsGesturesAndActivity() async {
    let sessionCfg = URLSessionConfiguration.ephemeral
    sessionCfg.protocolClasses = [MockRelayURLProtocol.self]
    let mockSession = URLSession(configuration: sessionCfg)

    var relayOffline = false
    var claudeBusy = false
    var claudeMessages: [[String: String]] = [
        ["role": "user", "text": "Audit notification counts"],
        ["role": "assistant", "text": "All 25 unread slots now sync 1:1."],
    ]
    var codexApprovals = 1
    var codexApprovalItems: [[String: String]] = [
        ["id": "appr_1", "kind": "bash", "summary": "pytest -q"],
    ]

    func makeTerminalState() -> [String: Any] {
        [
            "assistantSeat": "claude",
            "agents": [
                [
                    "name": "claude",
                    "provider": "claude",
                    "title": "Claude", // Real Python TerminalEndpoint PROVIDER_TITLES["claude"] == "Claude"
                    "installed": true,
                    "loggedIn": true,
                    "statusDetail": claudeBusy ? "Running unit suite" : "Ready in workspace",
                    "cwd": "~/Developer/workspace",
                    "currentModel": "claude-sonnet-4-6",
                    "modelOptions": ["claude-sonnet-4-6"],
                    "busy": claudeBusy,
                    "activeSessionTitle": "Notification audit",
                    "pendingApprovals": 0,
                    "recentMessages": claudeMessages,
                    "pendingApprovalItems": [],
                    "sessions": [
                        ["key": "sess_alpha", "label": "Fix notification ages"],
                        ["key": "sess_beta", "label": "Terminal picker parity"],
                    ],
                ],
                [
                    "name": "codex",
                    "provider": "codex",
                    "title": "Codex",
                    "installed": true,
                    "loggedIn": true,
                    "statusDetail": codexApprovals > 0 ? "Awaiting approval" : "Ready",
                    "cwd": "~/Developer/workspace",
                    "currentModel": "gpt-5.4",
                    "modelOptions": ["gpt-5.4"],
                    "busy": codexApprovals == 0 && claudeBusy,
                    "activeSessionTitle": "Relay endpoint tests",
                    "pendingApprovals": codexApprovals,
                    "recentMessages": [
                        ["role": "assistant", "text": "Prepared terminal_endpoint tests."],
                    ],
                    "pendingApprovalItems": codexApprovalItems,
                    "sessions": [
                        ["key": "codex_s1", "label": "Earlier Codex session"],
                    ],
                ],
                [
                    "name": "antigravity",
                    "provider": "antigravity",
                    "title": "Antigravity",
                    "installed": true,
                    "loggedIn": false,
                    "statusDetail": "API key needed",
                    "cwd": "~/Developer/workspace",
                    "currentModel": "gemini-3.5-flash-lite",
                    "modelOptions": ["gemini-3.5-flash-lite"],
                    "busy": false,
                    "pendingApprovals": 0,
                    "recentMessages": [],
                    "pendingApprovalItems": [],
                    "sessions": [],
                ],
            ],
        ]
    }

    MockRelayURLProtocol.install { req, body in
        let path = req.url?.path ?? ""
        if path.hasSuffix("/v1/state") {
            if relayOffline { return .init(statusCode: 401, body: Data("{}".utf8)) }
            let state = makeTerminalState()
            return .init(statusCode: 200, body: try! JSONSerialization.data(withJSONObject: state))
        }
        if path.hasSuffix("/v1/config"), let action = body?["action"] as? String {
            switch action {
            case "resume_session":
                let key = body?["sessionKey"] as? String ?? ""
                claudeMessages = [
                    ["role": "user", "text": "Resumed \(key)"],
                    ["role": "assistant", "text": "Loaded session \(key) from Mac."],
                ]
            case "new_session":
                claudeMessages = []
            case "send_instruction":
                let instr = body?["instruction"] as? String ?? ""
                claudeBusy = true
                claudeMessages.append(["role": "user", "text": instr])
            case "decide_approval":
                codexApprovals = 0
                codexApprovalItems = []
            case "cancel_run":
                claudeBusy = false
            default:
                break
            }
            var resp = makeTerminalState()
            resp["notice"] = "ok:\(action)"
            return .init(statusCode: 200, body: try! JSONSerialization.data(withJSONObject: resp))
        }
        return .init(statusCode: 200, body: Data("{}".utf8))
    }

    let cardSuite = "joat.test.termcards.\(UUID().uuidString)"
    let cardDefaults = UserDefaults(suiteName: cardSuite)!
    defer { cardDefaults.removePersistentDomain(forName: cardSuite) }

    let link = RecordingLink()
    let stt = Transcriber(kind: .dictation(words: ["JOAT"]), label: "test")
    let voice = Voice()
    voice.spokenReplies = false
    let macTerminal = MacTerminal(
        config: MacTerminal.Config(url: "https://mac-mini.example.ts.net/terminal", token: "term-tok"),
        session: mockSession
    )
    let brain = Brain(
        stt: stt,
        shadow: nil,
        voice: voice,
        macTerminal: macTerminal,
        cardDefaults: cardDefaults,
        linkOverride: link
    )
    brain.glassesTerminal.busyPollSeconds = 0.08
    brain.glassesTerminal.idlePollSeconds = 0.12
    link.clear()

    // 4a. Level 1 (`AGENT TERMINAL`): shows `"Loading agents from your Mac…"` immediately on cold cache,
    // then fetches `/v1/state` (including `sessions`) and repaints selectable agent rows!
    brain.capabilities.open("Agent Terminal", requestId: "req-term-1", anchorMs: nil)
    let loadingFrame = link.sent.first { $0.string("kind") == "hud.list" }
    expectEqual(loadingFrame?.string("title"), "AGENT TERMINAL", "Cold open sends AGENT TERMINAL immediately")
    expectEqual(
        loadingFrame?["items"] as? [String],
        ["Loading agents from your Mac…"],
        "Cold open shows Loading agents from your Mac…"
    )
    expectEqual(loadingFrame?.bool("selectable"), false, "Loading frame is non-selectable")

    for _ in 0..<30 where link.sent.filter({ $0.string("kind") == "hud.list" }).count < 2 {
        try? await Task.sleep(nanoseconds: 20_000_000)
    }
    let agentPickerFrame = link.sent.last { $0.string("kind") == "hud.list" }
    expectEqual(agentPickerFrame?.string("title"), "AGENT TERMINAL", "Repainted AGENT TERMINAL after fetch")
    expectEqual(agentPickerFrame?.bool("selectable"), true, "Loaded AGENT TERMINAL is selectable")
    expectEqual(
        agentPickerFrame?["items"] as? [String],
        [
            "Claude Code · ready",
            "Codex · approval needed",
            "Antigravity · setup needed",
        ],
        "Level 1 formats ready, approval needed, and setup needed rows accurately"
    )
    expectEqual(macTerminal.state.agents.first?.sessions.count, 2, "MacTerminal decoded AgentItem.sessions")
    expect(!link.sent.contains { $0.string("kind") == "brain.handoff" }, "Zero brain.handoff frames")

    // 4b. Level 2 (`AGENT TERMINAL · CLAUDE`): tap row 0 (`Claude Code`)
    link.clear()
    brain.glassesTerminal.handle(
        kind: "input",
        message: [
            "kind": "input",
            "event": [
                "containerName": "capdata",
                "selectedName": "AGENT TERMINAL",
                "selectedIndex": 0,
                "requestId": "req-term-1",
                "traceId": "hud-agent-0",
            ],
        ]
    )
    for _ in 0..<20 where !link.sent.contains(where: { $0.string("title") == "AGENT TERMINAL · CLAUDE" }) {
        try? await Task.sleep(nanoseconds: 15_000_000)
    }
    let sessionPickerFrame = link.sent.first { $0.string("title") == "AGENT TERMINAL · CLAUDE" }
    expectEqual(sessionPickerFrame?.bool("selectable"), true, "Level 2 session picker is selectable")
    expectEqual(sessionPickerFrame?.string("hint"), "tap: open · 2x tap: agents", "Level 2 hint matches CapabilityMenu.ts")
    expectEqual(
        sessionPickerFrame?["items"] as? [String],
        [
            "Active · Notification audit",
            "+ New session",
            "Fix notification ages",
            "Terminal picker parity",
        ],
        "Level 2 lists Active, + New session, and saved sessions from /terminal"
    )

    // 4c. Level 3 (`agent_terminal.view`): tap row 2 (`Fix notification ages` -> `resume_session`)
    link.clear()
    MockRelayURLProtocol.clearRequests()
    brain.glassesTerminal.handle(
        kind: "input",
        message: [
            "kind": "input",
            "event": [
                "containerName": "capdata",
                "selectedName": "AGENT TERMINAL",
                "selectedIndex": 2,
                "requestId": "req-term-1",
                "traceId": "hud-sess-2",
            ],
        ]
    )
    for _ in 0..<30 where !link.sent.contains(where: { $0.string("kind") == "agent_terminal.view" }) {
        try? await Task.sleep(nanoseconds: 20_000_000)
    }
    // The page shows at once; the request is recorded on the network queue.
    for _ in 0..<150 where !MockRelayURLProtocol.recordedRequests().contains(where: { $0.url.hasSuffix("/v1/config") }) {
        try? await Task.sleep(nanoseconds: 20_000_000)
    }
    let resumeReq = MockRelayURLProtocol.recordedRequests().first { $0.url.hasSuffix("/v1/config") }
    expectEqual(resumeReq?.body?["action"] as? String, "resume_session", "Tapped saved session POSTed resume_session")
    expectEqual(resumeReq?.body?["provider"] as? String, "claude", "resume_session sent provider=claude")
    expectEqual(resumeReq?.body?["sessionKey"] as? String, "sess_alpha", "resume_session sent sessionKey=sess_alpha")

    // A "loading" page can come first; wait for the Mac's answer.
    for _ in 0..<150 where link.sent.last(where: { $0.string("kind") == "agent_terminal.view" })?.object("terminal")?.string("state") != "ready" {
        try? await Task.sleep(nanoseconds: 20_000_000)
    }
    let termFrame = link.sent.last { $0.string("kind") == "agent_terminal.view" }?.object("terminal")
    expectEqual(termFrame?.string("openingRequestId"), "req-term-1", "Bound openingRequestId")
    expectEqual(termFrame?.string("openingSelectionId"), "hud-sess-2", "Bound openingSelectionId to traceId")
    expectEqual(termFrame?.string("state"), "ready", "Resumed session state is ready")
    expectEqual(termFrame?.string("focus"), "claude · ready", "Focus is 'claude · ready'")
    expectEqual(termFrame?.string("conversationId"), "claude-sess_alpha", "Resumed session rotates conversationId to claude-sess_alpha")
    let renderedMsgs = termFrame?["messages"] as? [[String: String]] ?? []
    expectEqual(renderedMsgs.count, 2, "Rendered 2 resumed messages")
    expectEqual(renderedMsgs.last?["text"], "Loaded session sess_alpha from Mac.", "Resumed assistant text matches")

    // 4d. Live polling deduplication: unchanged `/v1/state` emits ZERO duplicate `agent_terminal.view` frames!
    link.clear()
    try? await Task.sleep(nanoseconds: 260_000_000) // ~2 idle poll cycles
    let redundantFrames = link.sent.filter { $0.string("kind") == "agent_terminal.view" }
    expectEqual(redundantFrames.count, 0, "Zero redundant agent_terminal.view frames while state is unchanged")

    // 4e. `begin_terminal_input` -> `Prompts` (`ownerKind: "terminal"`, `field: "instruction"`) -> `send_instruction` + streaming poll!
    link.clear()
    MockRelayURLProtocol.clearRequests()
    brain.glassesTerminal.handle(
        kind: "terminal.action",
        message: ["kind": "terminal.action", "action": "begin_terminal_input"]
    )
    for _ in 0..<20 where !link.sent.contains(where: { $0.string("kind") == "prompt.present" }) {
        try? await Task.sleep(nanoseconds: 15_000_000)
    }
    let termPrompt = link.sent.last { $0.string("kind") == "prompt.present" }
    expectEqual(termPrompt?.string("ownerKind"), "terminal", "Terminal voice prompt uses ownerKind='terminal'")
    expectEqual(termPrompt?.string("field"), "instruction", "Terminal voice prompt uses field='instruction'")
    expectEqual(termPrompt?.string("question"), "What should Claude Code do?", "Prompt asks What should Claude Code do?")
    let termPromptId = termPrompt?.string("promptId") ?? ""

    // Speak two clauses and tap to commit!
    _ = brain.prompts.heard("Run the simulator harness.", spokeUntil: Date())
    brain.prompts.hearing("Report any diffs")
    brain.prompts.handle(
        kind: "input",
        message: ["kind": "input", "event": ["containerName": "prompt-commit", "selectedName": termPromptId]]
    )

    for _ in 0..<30 where !MockRelayURLProtocol.recordedRequests().contains(where: {
        ($0.body?["action"] as? String) == "send_instruction"
    }) {
        try? await Task.sleep(nanoseconds: 20_000_000)
    }
    let instrReq = MockRelayURLProtocol.recordedRequests().first { ($0.body?["action"] as? String) == "send_instruction" }
    expectEqual(
        instrReq?.body?["instruction"] as? String,
        "Run the simulator harness. Report any diffs",
        "Sent combined multi-clause instruction to /terminal/v1/config"
    )
    let runningView = link.sent.last { $0.string("kind") == "agent_terminal.view" }?.object("terminal")
    expectEqual(runningView?.string("state"), "running", "Terminal transitioned to running state")

    // Simulate Mac finishing the turn with streamed assistant reply -> live poller picks it up automatically!
    link.clear()
    claudeBusy = false
    claudeMessages.append(["role": "assistant", "text": "Simulator harness passed with 0 diffs."])
    // An in-flight POST can deliver one final running snapshot. Wait for
    // the completion poll, not the first frame after the mock becomes idle.
    func waitForTerminalState(_ expected: String) async {
        for _ in 0..<100 {
            if link.sent.last(where: { $0.string("kind") == "agent_terminal.view" })?
                .object("terminal")?.string("state") == expected { return }
            try? await Task.sleep(nanoseconds: 20_000_000)
        }
    }
    await waitForTerminalState("ready")
    let settledView = link.sent.last { $0.string("kind") == "agent_terminal.view" }?.object("terminal")
    expectEqual(settledView?.string("state"), "ready", "Poller transitioned state back to ready on completion")
    let settledMsgs = settledView?["messages"] as? [[String: String]] ?? []
    expectEqual(settledMsgs.last?["text"], "Simulator harness passed with 0 diffs.",
                "Poller streamed completed assistant message onto 5-container terminal")

    // Losing access after a successful conversation must retire cached status
    // and approval badges. Keep the transcript available during recovery.
    link.clear()
    relayOffline = true
    await waitForTerminalState("unavailable")
    let offline = link.sent.last { $0.string("kind") == "agent_terminal.view" }?.object("terminal")
    expectEqual(offline?.string("state"), "unavailable", "A rejected poll must override cached ready state")
    let offlineLanes = offline?["lanesDetail"] as? [[String: Any]] ?? []
    expect(!offlineLanes.isEmpty && offlineLanes.allSatisfy {
        $0["state"] as? String == "offline" && $0["approvals"] == nil
    }, "No cached approvals or connected agents on a failed refresh")
    expectEqual((offline?["messages"] as? [[String: String]])?.last?["text"], settledMsgs.last?["text"],
                "A failed poll does not erase the local transcript")
    link.clear()
    relayOffline = false
    await waitForTerminalState("ready")
    let recovered = link.sent.last { $0.string("kind") == "agent_terminal.view" }?.object("terminal")
    expectEqual(recovered?.string("state"), "ready", "A valid poll restores the active Terminal")

    // 4f. Navigate `2x tap` (`terminal-sessions` -> `terminal-agents`) to `Codex` (approval needed!)
    // and test `[!] Approval needed: ...` + `approve_terminal` / `deny_terminal` / `cancel_terminal` / `retry_terminal`
    brain.glassesTerminal.handle(
        kind: "input",
        message: [
            "kind": "input",
            "event": ["containerName": "capability-lifecycle", "selectedName": "terminal-sessions", "requestId": "req-term-1"],
        ]
    )
    brain.glassesTerminal.handle(
        kind: "input",
        message: [
            "kind": "input",
            "event": ["containerName": "capability-lifecycle", "selectedName": "terminal-agents", "requestId": "req-term-1"],
        ]
    )
    try? await Task.sleep(nanoseconds: 30_000_000)
    link.clear()

    // Tap row 1 (`Codex`)
    brain.glassesTerminal.handle(
        kind: "input",
        message: [
            "kind": "input",
            "event": [
                "containerName": "capdata",
                "selectedName": "AGENT TERMINAL",
                "selectedIndex": 1,
                "requestId": "req-term-1",
                "traceId": "hud-agent-codex",
            ],
        ]
    )
    for _ in 0..<20 where !link.sent.contains(where: { $0.string("title") == "AGENT TERMINAL · CODEX" }) {
        try? await Task.sleep(nanoseconds: 15_000_000)
    }

    // Tap row 0 (`Active · Relay endpoint tests`)
    link.clear()
    brain.glassesTerminal.handle(
        kind: "input",
        message: [
            "kind": "input",
            "event": [
                "containerName": "capdata",
                "selectedName": "AGENT TERMINAL",
                "selectedIndex": 0,
                "requestId": "req-term-1",
                "traceId": "hud-codex-active",
            ],
        ]
    )
    for _ in 0..<20 where !link.sent.contains(where: { $0.string("kind") == "agent_terminal.view" }) {
        try? await Task.sleep(nanoseconds: 15_000_000)
    }
    let codexView = link.sent.last { $0.string("kind") == "agent_terminal.view" }?.object("terminal")
    expectEqual(codexView?.int("approvals"), 1, "Codex view reports approvals == 1")
    let codexActivity = codexView?.string("activity") ?? ""
    expect(
        codexActivity.hasSuffix("[!] Approval needed: bash: pytest -q"),
        "Activity ends with '[!] Approval needed: bash: pytest -q' (got: \(codexActivity))"
    )

    // A cached decision must not leave the phone if authorization was lost.
    relayOffline = true
    await waitForTerminalState("unavailable")
    MockRelayURLProtocol.clearRequests()
    for decision in ["approve_terminal", "deny_terminal"] {
        brain.glassesTerminal.handle(kind: "terminal.action", message: ["action": decision])
    }
    try? await Task.sleep(nanoseconds: 150_000_000)
    expect(!MockRelayURLProtocol.recordedRequests().contains { $0.url.hasSuffix("/v1/config") },
           "No approvals sent using stale Terminal state")
    relayOffline = false
    await waitForTerminalState("ready")

    // Gesture `approve_terminal`
    MockRelayURLProtocol.clearRequests()
    link.clear()
    brain.glassesTerminal.handle(
        kind: "terminal.action",
        message: ["kind": "terminal.action", "action": "approve_terminal"]
    )
    for _ in 0..<25 where !MockRelayURLProtocol.recordedRequests().contains(where: {
        ($0.body?["action"] as? String) == "decide_approval"
    }) {
        try? await Task.sleep(nanoseconds: 20_000_000)
    }
    let approveReq = MockRelayURLProtocol.recordedRequests().first { ($0.body?["action"] as? String) == "decide_approval" }
    expectEqual(approveReq?.body?["decision"] as? String, "approve", "approve_terminal sent decision=approve")
    expectEqual(approveReq?.body?["provider"] as? String, "codex", "approve_terminal sent provider=codex")
    let afterApproveView = link.sent.last { $0.string("kind") == "agent_terminal.view" }?.object("terminal")
    expectEqual(afterApproveView?.int("approvals"), 0, "Approvals cleared to 0 after approve_terminal")

    // Gesture `deny_terminal`, `cancel_terminal`, and `retry_terminal`
    codexApprovals = 1
    codexApprovalItems = [["id": "appr_2", "kind": "bash", "summary": "rm -rf build"]]
    MockRelayURLProtocol.clearRequests()
    brain.glassesTerminal.handle(
        kind: "terminal.action",
        message: ["kind": "terminal.action", "action": "deny_terminal"]
    )
    for _ in 0..<25 where !MockRelayURLProtocol.recordedRequests().contains(where: {
        ($0.body?["decision"] as? String) == "deny"
    }) {
        try? await Task.sleep(nanoseconds: 20_000_000)
    }
    expect(
        MockRelayURLProtocol.recordedRequests().contains { ($0.body?["decision"] as? String) == "deny" },
        "deny_terminal sent decision=deny"
    )

    MockRelayURLProtocol.clearRequests()
    brain.glassesTerminal.handle(
        kind: "terminal.action",
        message: ["kind": "terminal.action", "action": "cancel_terminal"]
    )
    for _ in 0..<25 where !MockRelayURLProtocol.recordedRequests().contains(where: {
        ($0.body?["action"] as? String) == "cancel_run"
    }) {
        try? await Task.sleep(nanoseconds: 20_000_000)
    }
    expect(
        MockRelayURLProtocol.recordedRequests().contains { ($0.body?["action"] as? String) == "cancel_run" },
        "cancel_terminal sent action=cancel_run"
    )

    MockRelayURLProtocol.clearRequests()
    brain.glassesTerminal.handle(
        kind: "terminal.action",
        message: ["kind": "terminal.action", "action": "retry_terminal"]
    )
    for _ in 0..<25 where MockRelayURLProtocol.recordedRequests().isEmpty {
        try? await Task.sleep(nanoseconds: 20_000_000)
    }
    expect(
        MockRelayURLProtocol.recordedRequests().contains { $0.url.hasSuffix("/v1/state") },
        "retry_terminal refreshed /v1/state"
    )

    // 4g. Retired `Activity` capability emits zero `ACTIVITY` frames; direct voice agent open (`"open Codex"`) works!
    link.clear()
    brain.capabilities.open("Activity", requestId: "req-activity-1", anchorMs: nil)
    expect(
        !link.sent.contains { $0.string("kind") == "hud.list" && $0.string("title") == "ACTIVITY" },
        "Retired Activity capability no longer emits ACTIVITY list"
    )
    expect(brain.routeCommand("open activity") == nil, "Voice 'open activity' is retired")
    expect(brain.routeCommand("search for weather in Chicago") == nil, "Voice 'search for ...' stays in JOAT conversation")

    // Direct voice open `"open Codex"` jumps straight to `AGENT TERMINAL · CODEX`!
    link.clear()
    let voiceCodex = brain.routeCommand("open Codex")
    expectEqual(voiceCodex?.text, "Opening Codex.", "Voice 'open Codex' spoken reply")
    expect(
        link.sent.contains { $0.string("kind") == "hud.list" && $0.string("title") == "AGENT TERMINAL · CODEX" },
        "Voice 'open Codex' jumps directly to AGENT TERMINAL · CODEX session picker"
    )
    expect(!link.sent.contains { $0.string("kind") == "brain.handoff" }, "Zero brain.handoff on voice open Codex")
    brain.capabilities.openHome()
}

// MARK: - 5. Post-Close-Only Note Summaries (All Note Types) & AI Cues Off Parity

@MainActor
private func testNotesCloseOnlySummaryAllNoteTypesAndCuesOff() async {
    let config = URLSessionConfiguration.ephemeral
    config.protocolClasses = [MockRelayURLProtocol.self]
    let mockSession = URLSession(configuration: config)

    let prevEngineChoice = OnPhoneAI.shared.engineChoice
    let prevCuesSetting = JOATSettings.shared.notes.aiCuesEnabled
    let prevAutoSumSetting = JOATSettings.shared.notes.autoSummarizeOnSave
    let prevMicSetting = JOATSettings.shared.mic.mode
    OnPhoneAI.shared.engineChoice = .mac
    JOATSettings.shared.notes.aiCuesEnabled = false
    JOATSettings.shared.notes.autoSummarizeOnSave = true
    JOATSettings.shared.mic.mode = .glasses
    defer {
        OnPhoneAI.shared.engineChoice = prevEngineChoice
        JOATSettings.shared.notes.aiCuesEnabled = prevCuesSetting
        JOATSettings.shared.notes.autoSummarizeOnSave = prevAutoSumSetting
        JOATSettings.shared.mic.mode = prevMicSetting
    }

    var summaryCallCount = 0
    var reminderExtractCallCount = 0
    var summaryVersion = 1
    MockRelayURLProtocol.install { req, body in
        let path = req.url?.path ?? ""
        if path.hasSuffix("/agent") {
            let messages = body?["messages"] as? [[String: Any]] ?? []
            let promptText = messages.compactMap { $0["content"] as? String }.joined(separator: "\n")
            if promptText.contains("TITLE:") && promptText.contains("OVERVIEW:") {
                summaryCallCount += 1
                let reply = """
                TITLE:
                Design Review v\(summaryVersion)
                OVERVIEW:
                Summary v\(summaryVersion) generated after closing the modified note.
                KEY POINTS:
                - Finalized launch checklist v\(summaryVersion)
                NEXT STEPS:
                - Send Liam the slide deck
                """
                let resp: [String: Any] = ["choices": [["message": ["content": reply]]]]
                return .init(statusCode: 200, body: try! JSONSerialization.data(withJSONObject: resp))
            }
            if promptText.contains("TASK:") && promptText.contains("QUOTE:") {
                reminderExtractCallCount += 1
                let resp: [String: Any] = ["choices": [["message": ["content": "NONE"]]]]
                return .init(statusCode: 200, body: try! JSONSerialization.data(withJSONObject: resp))
            }
            // Any cue call
            let resp: [String: Any] = ["choices": [["message": ["content": "CONCEPT | Latency | Round-trip budget under 120 ms."]]]]
            return .init(statusCode: 200, body: try! JSONSerialization.data(withJSONObject: resp))
        }
        return .init(statusCode: 200, body: Data("{}".utf8))
    }

    let tempNotesDir = FileManager.default.temporaryDirectory
        .appendingPathComponent("joat_test_qn_\(UUID().uuidString)")
    try? FileManager.default.createDirectory(at: tempNotesDir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: tempNotesDir) }

    let link = RecordingLink()
    let hud = Hud(link: link)
    let qn = QuickNotes(link: link, hud: hud, directory: tempNotesDir)
    let macLink = MacLink(
        config: MacLink.Config(url: "https://mac-mini.example.ts.net/agent", token: "agent-tok"),
        session: mockSession
    )
    qn.macLink = macLink
    let panels = PanelPublisher(link: link)
    let confirm = ConfirmGate(link: link)
    let reminders = Reminders(link: link, hud: hud, confirm: confirm)
    let cards = Cards(link: link, defaults: UserDefaults(suiteName: "joat.test.notecards.\(UUID().uuidString)")!)
    let menu = CapabilityMenu(link: link, panels: panels, reminders: reminders, cards: cards, quickNotes: qn)
    qn.menu = menu

    // 5a. Open a PageView, edit it, wait past the old 4.0 s idle window:
    // ZERO summary calls and ZERO store-reload spam while editing, even if retryPendingInsights() runs!
    var storeReloadsWhileEditing = 0
    qn.onStoreChange = { storeReloadsWhileEditing += 1 }

    let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
    let page = PageView(noteId: nil, typed: "", rich: nil, drawing: PKDrawing(), quickNotes: qn)
    page.frame = window.bounds
    window.addSubview(page)
    page.layoutIfNeeded()
    storeReloadsWhileEditing = 0

    expect(qn.isEditingPage(page.pageId), "QuickNotes tracks active open page while PageView is mounted")
    page.textView.text = "Review Q4 launch latency budget and QA sign-off owner."
    page.textViewDidChange(page.textView)

    // Wait 4.3 s (past both the 1.2 s/2.0 s auto-save debounce AND the old 4.0 s OCR/summary idle timer)
    try? await Task.sleep(nanoseconds: 4_300_000_000)
    qn.retryPendingInsights()
    try? await Task.sleep(nanoseconds: 150_000_000)

    expectEqual(summaryCallCount, 0, "Zero AI summary calls while the page is still open and being edited")
    expectEqual(storeReloadsWhileEditing, 0, "Quiet mid-edit auto-save does not trigger SwiftUI store reload spam")

    // Now close the modified page: summary runs ONCE on close!
    let refCountBeforeClose = qn.editingPageReferenceCount(page.pageId)
    _ = page.closeAndSettle(quickNotes: qn)
    page.removeFromSuperview()
    expect(
        qn.editingPageReferenceCount(page.pageId) < refCountBeforeClose,
        "closeAndSettle decrements QuickNotes editing lock reference count"
    )
    if refCountBeforeClose == 2, qn.editingPageReferenceCount(page.pageId) == 1 {
        // Pre-Wave-2B Notebook.swift calls beginEditingPage in both init and didMoveToWindow without balancing removeFromSuperview.
        qn.endEditingPage(page.pageId)
    }
    expect(!qn.isEditingPage(page.pageId), "Page is no longer marked editing after closeAndSettle")

    for _ in 0..<40 where (qn.savedNotes.first { $0.id == page.pageId }?.summary) == nil {
        try? await Task.sleep(nanoseconds: 25_000_000)
    }
    let settledPage = qn.savedNotes.first { $0.id == page.pageId }
    expectEqual(summaryCallCount, 1, "Closing a modified page triggers exactly one post-close AI summary")
    expectEqual(
        settledPage?.summary,
        "Summary v1 generated after closing the modified note.",
        "Closed modified page receives AI summary"
    )

    // 5b. Quick Text Note: post-save AI summary AND post-update AI summary!
    summaryVersion = 2
    _ = qn.handle("take a note confirm the battery calibration results before Friday afternoon")
    for _ in 0..<40 where qn.textNotes.first?.summary == nil {
        try? await Task.sleep(nanoseconds: 25_000_000)
    }
    expectEqual(
        qn.textNotes.first?.summary,
        "Summary v2 generated after closing the modified note.",
        "Quick Text Note receives AI summary after creation"
    )
    if let textId = qn.textNotes.first?.id {
        summaryVersion = 3
        qn.updateTextNote(textId, text: "Updated text note: ship the final hardware test report on Monday.")
        for _ in 0..<40 where qn.textNotes.first?.summary != "Summary v3 generated after closing the modified note." {
            try? await Task.sleep(nanoseconds: 25_000_000)
        }
        expectEqual(
            qn.textNotes.first?.summary,
            "Summary v3 generated after closing the modified note.",
            "Modified Quick Text Note updates its AI summary once saved"
        )
    }

    // 5c. Conversate Live `Cues` contract (Spec §5.1.4), Dynamic `QUICKNOTES · FINISH` menu (Spec §5.1.3),
    // 0.40s `paintLive` BLE throttle, and opt-in `autoSummarizeOnSave` / zero automatic `offerReminders`:
    JOATSettings.shared.notes.aiCuesEnabled = false
    JOATSettings.shared.notes.autoSummarizeOnSave = true
    JOATSettings.shared.mic.mode = .glasses

    expectEqual(Cues().enabled, false, "Cues.enabled reads JOATSettings.shared.notes.aiCuesEnabled (false)")
    expectEqual(Cues().available, OnPhoneAI.shared.anyConfigured, "Cues().available delegates exclusively to OnPhoneAI.shared.anyConfigured")

    final class TestCueProvider: CueCompletionProvider {
        var anyConfigured = true
        var callCount = 0
        var lastPromptText = ""
        var reply = "CONCEPT | OPC UA | Industrial M2M telemetry standard."
        func cue(
            system: [[String: Any]],
            text: String,
            completion: @escaping (Result<String, MacLink.Failure>) -> Void
        ) {
            callCount += 1
            lastPromptText = text
            let canned = reply
            DispatchQueue.main.async {
                completion(.success(canned))
            }
        }
    }

    let cueProvider = TestCueProvider()
    let cues = Cues(provider: cueProvider)
    qn.cues = cues
    MockRelayURLProtocol.clearRequests()
    link.clear()

    menu.open("QuickNotes", requestId: "req-qn-cues-live", anchorMs: nil)
    _ = qn.handle("start a voice note called Weekly Sync")
    qn.show()
    let liveOffFrame = link.sent.last { $0.string("kind") == "hud.list" && $0.string("title") == QuickNotes.liveTitle }
    expectEqual(liveOffFrame?.bool("cuesEnabled"), false, "Live QuickNote carries cuesEnabled=false when aiCuesEnabled is false")

    // Verify 1.8s of quiet active recording emits ZERO 1 Hz BLE clock-tick repaints and ZERO 1.5s mic reopens:
    try? await Task.sleep(nanoseconds: 300_000_000)
    link.clear()
    try? await Task.sleep(nanoseconds: 1_800_000_000)
    expectEqual(
        link.sent.filter { $0.string("title") == QuickNotes.liveTitle }.count,
        0,
        "Active QuickNote recording emits ZERO 1-second clock-tick hud.list BLE repaints while silent"
    )
    expectEqual(
        link.sent.filter { $0.string("kind") == "audio.control" }.count,
        0,
        "Active QuickNote recording does NOT spam audio.control reopen at 1.5s"
    )

    // 0.40s paintLive BLE throttle: 10 rapid hearing() updates within 150ms emit <= 2 frames (never 10),
    // and 1.2s of active partial emits 0 timer repaints!
    link.clear()
    for k in 1...10 {
        qn.audioFrame([800, -750, 620])
        qn.hearing("rapid volatile token \(k)")
        try? await Task.sleep(nanoseconds: 12_000_000)
    }
    try? await Task.sleep(nanoseconds: 450_000_000)
    let burstFrames = link.sent.filter { $0.string("title") == QuickNotes.liveTitle }
    expect(
        burstFrames.count >= 1 && burstFrames.count <= 2,
        "0.40s paintLive BLE throttle coalesces 10 rapid hearing() calls within 150ms into <= 2 BLE frames (got \(burstFrames.count))"
    )
    expect(
        (burstFrames.last?.string("body") ?? "").contains("rapid volatile token 10"),
        "Trailing coalesced paintLive frame delivers the latest volatile word"
    )
    link.clear()
    qn.audioFrame([800, -750, 620])
    try? await Task.sleep(nanoseconds: 1_150_000_000)
    expectEqual(
        link.sent.filter { $0.string("title") == QuickNotes.liveTitle }.count,
        0,
        "1 Hz tick() emits ZERO hud.list repaints while !partial.isEmpty"
    )

    // While aiCuesEnabled == false: 0 LLM cue requests during tap: record AND hold: talk:
    qn.heard("What is our target p95 latency for the March release and who owns sign-off across all services?", audioEnd: Date())
    try? await Task.sleep(nanoseconds: 60_000_000)
    expectEqual(cueProvider.callCount, 0, "Zero cue requests during tap: record while aiCuesEnabled == false")
    _ = qn.handle("pause recording")
    expect(qn.holdStart(), "holdStart succeeds while paused")
    qn.heard("Another sixteen spoken words during hold to talk while AI cues setting remains completely turned off today.", audioEnd: Date())
    _ = qn.holdEnd()
    try? await Task.sleep(nanoseconds: 80_000_000)
    expectEqual(cueProvider.callCount, 0, "Zero cue requests during hold: talk while aiCuesEnabled == false")
    expect(cues.given.isEmpty, "Zero cues generated while aiCuesEnabled == false")

    // Dynamic QUICKNOTES · FINISH menu rows & in-place toggles:
    _ = qn.handle("resume recording")
    qn.show()
    link.clear()
    qn.gesture("quicknotes-finish")
    let finishInitial = link.sent.last { $0.string("title") == "QUICKNOTES · FINISH" }
    expectEqual(
        finishInitial?["items"] as? [String] ?? [],
        ["Save", "AI cues: OFF", "Mic: Glasses 4-Mic", "Discard", "Cancel"],
        "QUICKNOTES · FINISH renders 5 dynamic rows when AI cues are OFF and no prep/cues exist"
    )

    // Select row 1 ("toggle_cues") -> flips JOATSettings.shared.notes.aiCuesEnabled to true & re-renders FINISH in-place:
    link.clear()
    qn.select(1, traceId: "finish-toggle-cues", pageIndex: nil)
    expectEqual(JOATSettings.shared.notes.aiCuesEnabled, true, "Selecting toggle_cues enables JOATSettings.shared.notes.aiCuesEnabled")
    let finishAfterCuesOn = link.sent.last { $0.string("title") == "QUICKNOTES · FINISH" }
    expectEqual(
        finishAfterCuesOn?["items"] as? [String] ?? [],
        ["Save", "AI cues: ON", "Mic: Glasses 4-Mic", "Discard", "Cancel"],
        "Toggling AI cues ON re-renders QUICKNOTES · FINISH in-place with 'AI cues: ON'"
    )

    // Select row 2 ("toggle_mic_source") -> flips to Phone Room & sends audio.control { open: true, source: "phone", reason: "quicknotes" }:
    link.clear()
    qn.select(2, traceId: "finish-toggle-mic", pageIndex: nil)
    let finishAfterMicToggle = link.sent.last { $0.string("title") == "QUICKNOTES · FINISH" }
    expectEqual(
        finishAfterMicToggle?["items"] as? [String] ?? [],
        ["Save", "AI cues: ON", "Mic: Phone Room", "Discard", "Cancel"],
        "Toggling mic source re-renders QUICKNOTES · FINISH in-place with 'Mic: Phone Room'"
    )
    expect(
        link.sent.contains {
            $0.string("kind") == "audio.control"
                && $0.bool("open") == true
                && $0.string("source") == "phone"
                && $0.string("reason") == "quicknotes"
        },
        "Toggling mic source while recording immediately sends audio.control open with source='phone'"
    )
    // Return to live recording ("Cancel" at row 4):
    qn.select(4, traceId: "finish-cancel", pageIndex: nil)

    // With aiCuesEnabled == true during tap: record (!holding): speaking >= 14 words fires 1 LIVE non-blocking cue request while recording stays open!
    cueProvider.callCount = 0
    qn.heard(
        "We also need to verify OPC UA throughput benchmarks across all eighteen edge gateways before Thursday's architecture review.",
        audioEnd: Date()
    )
    try? await Task.sleep(nanoseconds: 80_000_000)
    expectEqual(qn.laneOpen, true, "QuickNote tap: record lane remains open while live Conversate cue runs")
    expectEqual(cueProvider.callCount, 1, "tap: record with aiCuesEnabled == true fires 1 live non-blocking cue request after >= 14 words")
    expectEqual(cues.given.count, 1, "Live Conversate cue parsed and stored while recording")

    // Re-open QUICKNOTES · FINISH: now includes "See AI cues & prep" because cuesOn && !cues.given.isEmpty!
    link.clear()
    qn.gesture("quicknotes-finish")
    let finishWithCuesRow = link.sent.last { $0.string("title") == "QUICKNOTES · FINISH" }
    expectEqual(
        finishWithCuesRow?["items"] as? [String] ?? [],
        ["Save", "AI cues: ON", "Mic: Phone Room", "See AI cues & prep", "Discard", "Cancel"],
        "QUICKNOTES · FINISH adds 'See AI cues & prep' row once live cues exist"
    )
    qn.select(5, traceId: "finish-cancel-2", pageIndex: nil)

    // Stop this note: verify 0 automatic offerReminders calls and 1 summary call when autoSummarizeOnSave == true:
    reminderExtractCallCount = 0
    summaryVersion = 4
    let sumBeforeStop1 = summaryCallCount
    _ = qn.handle("stop voice note")
    for _ in 0..<180 where (qn.savedNotes.first { $0.page != true }?.summary) == nil {
        try? await Task.sleep(nanoseconds: 25_000_000)
    }
    let savedVoice = qn.savedNotes.first { $0.page != true }
    expectEqual(
        savedVoice?.summary,
        "Summary v4 generated after closing the modified note.",
        "Voice QuickNote receives post-save AI summary when autoSummarizeOnSave == true"
    )
    expectEqual(summaryCallCount, sumBeforeStop1 + 1, "Exactly 1 summary call on VoiceNote save")
    expectEqual(reminderExtractCallCount, 0, "QuickNotes.stop makes ZERO automatic offerReminders LLM calls")

    // Hold: talk suppression when aiCuesEnabled == true, AND autoSummarizeOnSave == false skips post-save summarize:
    JOATSettings.shared.notes.aiCuesEnabled = true
    JOATSettings.shared.notes.autoSummarizeOnSave = false
    cueProvider.callCount = 0
    cueProvider.reply = "SUGGESTION | Ask Owner | Confirm who signs off on edge gateway failover."
    _ = qn.handle("start a voice note called Hold Cue Gate")
    _ = qn.handle("pause recording")
    expect(qn.holdStart(), "holdStart begins held capture with setHoldSuppression(true)")
    qn.heard(
        "During hold to talk we speak more than fourteen words",
        audioEnd: Date()
    )
    try? await Task.sleep(nanoseconds: 80_000_000)
    expectEqual(cueProvider.callCount, 0, "Cues stays suppressed (0 LLM requests) while touchpad is held down during hold: talk")
    // Simulate a second clause finalizing during holdEnd()'s async finalize(through:) drain (after holding == false):
    qn.endConversationalSTT = { [weak qn] _ in
        qn?.heard("about edge gateway failover sign off responsibilities today.", audioEnd: Date())
    }
    _ = qn.holdEnd()
    try? await Task.sleep(nanoseconds: 100_000_000)
    qn.endConversationalSTT = nil
    expectEqual(cueProvider.callCount, 1, "Releasing holdEnd() lifts hold suppression and evaluates the entire held burst once")
    expect(
        cueProvider.lastPromptText.contains(
            "During hold to talk we speak more than fourteen words about edge gateway failover sign off responsibilities today."
        ),
        "Held clause + holdEnd()-drained clause reach Cues in chronological order without scrambling (\(cueProvider.lastPromptText))"
    )

    let sumBeforeStop2 = summaryCallCount
    _ = qn.handle("stop voice note")
    try? await Task.sleep(nanoseconds: 150_000_000)
    expectEqual(summaryCallCount, sumBeforeStop2, "QuickNotes.stop skips automatic summarize when autoSummarizeOnSave == false")
    expectEqual(reminderExtractCallCount, 0, "Zero automatic offerReminders calls when saving second VoiceNote")
    JOATSettings.shared.notes.aiCuesEnabled = false
    JOATSettings.shared.notes.autoSummarizeOnSave = true
}

@MainActor
private func testReplyListeningSettleEarlyTapRetryAndThinkingState() async {
    let link = RecordingLink()
    let prompts = Prompts(link: link)
    prompts.multiClauseSettleSeconds = 0.18

    // 1. Volatile-only dictation NEVER auto-settles on a timer; it stays on Stage 1 until the wearer
    // taps `tap: review` (`prompt-commit`), then commits the full volatile text in 0 ms!
    var volatileAnswered: String? = "UNSET"
    prompts.ask("What should I say to Edward?", ownerKind: "messages", ownerId: "draft-vol-1", field: "body") { said in
        volatileAnswered = said
    }
    let volPromptId = link.sent.last { $0.string("kind") == "prompt.present" }?.string("promptId") ?? ""
    prompts.hearing("I know you got this bro")
    prompts.hearing("I know you got this bro let me know how I can help")
    try? await Task.sleep(nanoseconds: 320_000_000)
    expectEqual(volatileAnswered, "UNSET", "Volatile-only speech NEVER auto-commits before wearer taps review")
    expectEqual(prompts.active, true, "Prompt stays open on Stage 1 until tap")
    prompts.handle(
        kind: "input",
        message: [
            "kind": "input",
            "event": ["containerName": "prompt-commit", "selectedName": volPromptId],
        ]
    )
    expectEqual(
        volatileAnswered,
        "I know you got this bro let me know how I can help",
        "Tapping review immediately commits volatile-only speech to Stage 2"
    )
    expectEqual(prompts.active, false, "Prompt inactive after tap commit")

    // 2. Early touchpad tap (`prompt-commit` before in-flight audio finishes transcribing)
    // latches commit so as soon as the words arrive, it transitions immediately to review!
    prompts.multiClauseSettleSeconds = 5.0
    var latchedTapAnswered: String? = "UNSET"
    link.clear()
    prompts.ask("What should I say to Edward?", ownerKind: "messages", ownerId: "draft-tap-latch", field: "body") { said in
        latchedTapAnswered = said
    }
    let latchPromptId = link.sent.last { $0.string("kind") == "prompt.present" }?.string("promptId") ?? ""
    // User taps `Tap: review` 150ms before STT delivers the final words:
    prompts.handle(
        kind: "input",
        message: [
            "kind": "input",
            "event": ["containerName": "prompt-commit", "selectedName": latchPromptId],
        ]
    )
    expectEqual(latchedTapAnswered, "UNSET", "Still waiting for in-flight STT right after early tap")
    expectEqual(prompts.active, true, "Early tap does not cancel prompt")
    _ = prompts.heard("Sounds good see you soon", spokeUntil: Date())
    expectEqual(
        latchedTapAnswered,
        "Sounds good see you soon",
        "Latched prompt-commit commits immediately in 0ms once in-flight STT arrives"
    )
    expectEqual(prompts.active, false, "Prompt closed immediately via latched tap")

    // 3. `Messages.retryUI` immediately cancels the pending `ConfirmGate` challenge
    // (`confirm.hasPending == false`, `tx confirm.cancel` emitted BEFORE new `prompt.present`)!
    let cardSuite = "joat.test.retry.\(UUID().uuidString)"
    let cardDefaults = UserDefaults(suiteName: cardSuite)!
    defer { cardDefaults.removePersistentDomain(forName: cardSuite) }
    let msgLink = RecordingLink()
    let hud = Hud(link: msgLink)
    let confirm = ConfirmGate(link: msgLink)
    let msgCards = Cards(link: msgLink, defaults: cardDefaults)
    let messages = Messages(hud: hud, confirm: confirm, cards: msgCards)
    let msgPrompts = Prompts(link: msgLink)
    messages.link = msgLink
    messages.prompts = msgPrompts
    messages.arrived(from: "+13125550199", body: "Hey man", quiet: true)
    _ = messages.thread("+13125550199", requestId: "req-retry-1", traceId: "trace-retry-1")
    msgLink.clear()
    messages.beginReply()
    let firstActionId = msgLink.sent.last { $0.string("kind") == "message.ui" }?.string("actionId") ?? ""
    _ = msgPrompts.heard("Cut off mid sentence and")
    expectEqual(confirm.hasPending, true, "ConfirmGate pending on review card")

    msgLink.clear()
    messages.retryUI(actionId: firstActionId)
    expectEqual(confirm.hasPending, false, "Messages.retryUI immediately clears pending ConfirmGate challenge")
    let cancelConfirmIdx = msgLink.sent.firstIndex { $0.string("kind") == "confirm.cancel" }
    let retryPresentIdx = msgLink.sent.firstIndex { $0.string("kind") == "prompt.present" }
    expect(cancelConfirmIdx != nil && retryPresentIdx != nil, "Emitted both confirm.cancel and new prompt.present on retry")
    if let cIdx = cancelConfirmIdx, let pIdx = retryPresentIdx {
        expect(cIdx < pIdx, "confirm.cancel emitted BEFORE new prompt.present so glasses dismiss confirmation first")
    }
    msgPrompts.cancel("cleanup reply retry")

    // Also verify `Messages.retryUI` works on `New message` (`activeThread == nil`), re-asking body for the same recipient!
    msgLink.clear()
    messages.beginNew(requestId: "req-new-retry", traceId: "trace-new-retry")
    _ = msgPrompts.heard("+13125550199") // synthetic instant recipient
    for _ in 0..<20 where !(msgLink.sent.last { $0.string("kind") == "prompt.present" }?.string("field") == "body") {
        try? await Task.sleep(nanoseconds: 15_000_000)
    }
    let newDraftActionId = msgLink.sent.last { $0.string("kind") == "message.ui" }?.string("actionId") ?? ""
    _ = msgPrompts.heard("First draft text")
    expectEqual(confirm.hasPending, true, "New message Stage 2 ConfirmGate pending")
    msgLink.clear()
    messages.retryUI(actionId: newDraftActionId)
    expectEqual(confirm.hasPending, false, "New message retryUI cancels pending ConfirmGate")
    expectEqual(
        msgLink.sent.last { $0.string("kind") == "prompt.present" }?.string("field"),
        "body",
        "New message retryUI re-opens Stage 1 body prompt for the already-resolved recipient"
    )
    msgPrompts.cancel("cleanup new retry")

    // 4. Post-restart bogus `latencyMs` (e.g. 300_000 ms after Bluetooth HFP restart) is clamped in `Brain`,
    // AND `Brain` emits `state == "thinking"` when starting a conversation turn before first token!
    let stt = Transcriber(kind: .dictation(words: ["JOAT"]), label: "test-clamp")
    let voice = Voice()
    voice.spokenReplies = false
    let brainLink = RecordingLink()
    let brain = Brain(stt: stt, shadow: nil, voice: voice, cardDefaults: cardDefaults, linkOverride: brainLink)
    // Verify a post-restart 300_000 ms latency on `.final` does NOT discard fresh prompt speech:
    var clampedPromptAnswer: String? = "UNSET"
    brain.prompts.ask("What should I say?", ownerKind: "messages", ownerId: "draft-clamp-1", field: "recipient") { said in
        clampedPromptAnswer = said
    }
    let clampPromptId = brainLink.sent.last { $0.string("kind") == "prompt.present" }?.string("promptId") ?? ""
    brain.handle(.volatile("Alex Rivera"))
    brain.handle(.final("Alex Rivera", latencyMs: 300_000))
    brain.prompts.handle(
        kind: "input",
        message: ["kind": "input", "event": ["containerName": "prompt-commit", "selectedName": clampPromptId]]
    )
    expectEqual(
        clampedPromptAnswer,
        "Alex Rivera",
        "Brain clamps bogus post-restart latencyMs so fresh prompt speech is never dropped as pre-prompt"
    )

    brainLink.clear()
    brain.beginStreamingConversationForTesting(user: "Long question for JOAT")
    let initialConv = brainLink.sent.last { $0.string("kind") == "assistant.conversation" }
    expectEqual(
        initialConv?.string("state"),
        "thinking",
        "Initial assistant.conversation before first token uses state=thinking for 450ms working indicator"
    )
}

@MainActor
private func testNotificationAndMessageReadSyncAcrossGlassesThreadsMailAndMac() async {
    let suite = "joat.test.readsync.\(UUID().uuidString)"
    let defaults = UserDefaults(suiteName: suite)!
    defer { defaults.removePersistentDomain(forName: suite) }

    let urlCfg = URLSessionConfiguration.ephemeral
    urlCfg.protocolClasses = [MockRelayURLProtocol.self]
    let mockSession = URLSession(configuration: urlCfg)
    let evanThreadId = "11223344556677889900"
    let momThreadId  = "aabbccddeeff00112233"

    MockRelayURLProtocol.install { req, _ in
        let path = req.url?.path ?? ""
        if path.hasSuffix("/v1/threads") {
            let doc: [String: Any] = [
                "threads": [
                    ["id": evanThreadId, "label": "Evan", "group": false, "preview": "Are you free?", "at": 1_764_000_100.0, "unread": true],
                    ["id": momThreadId, "label": "Mom", "group": false, "preview": "Call me", "at": 1_764_000_050.0, "unread": true],
                ]
            ]
            return .init(statusCode: 200, body: try! JSONSerialization.data(withJSONObject: doc))
        }
        if path.contains("/messages") && path.hasSuffix("/messages") && path.contains("/v1/threads/") {
            let doc: [String: Any] = [
                "messages": [
                    ["id": 701, "text": "Are you free?", "at": 1_764_000_100.0, "from_me": false, "person": "Evan", "unread": true]
                ],
                "older": false,
            ]
            return .init(statusCode: 200, body: try! JSONSerialization.data(withJSONObject: doc))
        }
        if path.hasSuffix("/v1/read") {
            return .init(statusCode: 200, body: Data("{\"ok\":true}".utf8))
        }
        return .init(statusCode: 200, body: Data("{\"texts\":[],\"after\":700,\"more\":false}".utf8))
    }

    let stt = Transcriber(kind: .dictation(words: ["JOAT"]), label: "test-readsync")
    let voice = Voice()
    voice.spokenReplies = false
    let link = RecordingLink()
    let brain = Brain(stt: stt, shadow: nil, voice: voice, cardDefaults: defaults, linkOverride: link)
    let testMac = MacMessages(
        config: .init(url: "https://mac-mini.example.ts.net/messages", token: "tok-test"),
        session: mockSession
    )
    brain.messages.mac = testMac

    // 1. Incoming Mac text from Evan arrives -> raises unread card in `brain.cards`
    await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
        brain.messages.arrivedFromMac(
            .init(
                id: 701, thread: evanThreadId, label: "Evan", person: "Evan",
                group: false, replyable: true, text: "Are you free?",
                at: Date(timeIntervalSince1970: 1_764_000_100), attachment: false
            ),
            done: { cont.resume() }
        )
    }
    expectEqual(brain.cards.active.count, 1, "Evan's incoming message raised 1 unread card")

    // Load Messages capability list -> row 1 is Evan (unread dot present before opening)
    brain.capabilities.handle(
        kind: "input",
        message: ["kind": "input", "event": ["containerName": "capmenu", "selectedName": "Messages", "requestId": "req-msg-open"]]
    )
    try? await Task.sleep(nanoseconds: 80_000_000)
    MockRelayURLProtocol.clearRequests()

    // 2. Wearer opens Evan's conversation (`MESSAGES · CONVERSATION`) on the glasses!
    brain.capabilities.handle(
        kind: "input",
        message: [
            "kind": "input",
            "event": [
                "containerName": "capdata",
                "selectedName": "MESSAGES",
                "selectedIndex": 1,
                "requestId": "req-msg-open",
                "traceId": "trace-evan-open",
            ],
        ]
    )
    try? await Task.sleep(nanoseconds: 80_000_000)

    expectEqual(brain.cards.active.count, 0, "Opening MESSAGES · CONVERSATION marks Evan's notification card(s) as read")
    let readReqs = MockRelayURLProtocol.recordedRequests().filter { $0.url.hasSuffix("/v1/read") }
    expect(!readReqs.isEmpty, "Opening MESSAGES · CONVERSATION sends POST /v1/read to Mac Mini relay")
    expectEqual(readReqs.first?.body?["thread"] as? String, evanThreadId, "POST /v1/read carries Evan's opaque thread id")

    // Reconnecting plugin (`pluginConnected()`) NEVER resurrects Evan's read notification!
    link.clear()
    brain.cards.pluginConnected()
    let reconnectNotifs = link.sent.first { $0.string("kind") == "hud.notifications" }
    expectEqual((reconnectNotifs?["cards"] as? [[String: Any]])?.count, 0, "Plugin reconnect keeps Evan's notification read (0 unread)")

    // 3. While Evan's `MESSAGES · CONVERSATION` is STILL open on the glasses, a second text arrives from Evan (`id: 702`)!
    MockRelayURLProtocol.clearRequests()
    await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
        brain.messages.arrivedFromMac(
            .init(
                id: 702, thread: evanThreadId, label: "Evan", person: "Evan",
                group: false, replyable: true, text: "How about tomorrow?",
                at: Date(timeIntervalSince1970: 1_764_000_120), attachment: false
            ),
            done: { cont.resume() }
        )
    }
    expectEqual(brain.cards.active.count, 0, "Text arriving while that conversation is open on the glasses is marked read immediately")
    expect(brain.cards.dismissedOriginIds.contains("msg:mac-702"), "Open-thread arrival recorded in dismissedOriginIds so reconnect never resurrects it")
    // The delivery callback can precede its asynchronous read receipt.
    for _ in 0..<100 where !MockRelayURLProtocol.recordedRequests().contains(where: {
        $0.url.hasSuffix("/v1/read") && $0.body?["thread"] as? String == evanThreadId
    }) { try? await Task.sleep(nanoseconds: 10_000_000) }

    // 4. Dismissing a Messages notification card on Home propagates read status to `Messages` + Mac `/v1/read`!
    brain.capabilities.openHome()
    MockRelayURLProtocol.clearRequests()
    await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
        brain.messages.arrivedFromMac(
            .init(
                id: 801, thread: momThreadId, label: "Mom", person: "Mom",
                group: false, replyable: true, text: "Call me",
                at: Date(timeIntervalSince1970: 1_764_000_050), attachment: false
            ),
            done: { cont.resume() }
        )
    }
    expectEqual(brain.cards.active.count, 1, "Mom's incoming text raised 1 unread card while on Home")
    let momCardId = brain.cards.active[0].id
    brain.cards.handle(
        kind: "input",
        message: ["kind": "input", "event": ["containerName": "notification-dismiss", "traceId": momCardId]]
    )
    for _ in 0..<100 where !MockRelayURLProtocol.recordedRequests().contains(where: {
        $0.url.hasSuffix("/v1/read")
    }) { try? await Task.sleep(nanoseconds: 10_000_000) }
    expectEqual(brain.cards.active.count, 0, "Mom's card dismissed")
    let momReadReqs = MockRelayURLProtocol.recordedRequests().filter { $0.url.hasSuffix("/v1/read") }
    expectEqual(momReadReqs.last?.body?["thread"] as? String, momThreadId, "Dismissing Mom's notification card propagates POST /v1/read to Mac Mini")
    expect(momReadReqs.allSatisfy { $0.body?["thread"] as? String == momThreadId },
           "Dismissing one card must not mark a different thread read")

    // 5. Opening a `Mail` thread (`MAIL · CONVERSATION`) clears its `mail:<id>` card AND triggers Gmail IMAP `\Seen`!
    var markedSeenAccountAndUIDs: [(String, [UInt32])] = []
    brain.mail.markSeenRemote = { account, _, uids in
        markedSeenAccountAndUIDs.append((account.email, uids))
    }
    let seedAccount = GmailAccount(
        id: "acct-read-test",
        label: "Work",
        email: "wearer@example.com",
        displayName: "Wearer",
        enabled: true,
        isDefault: true,
        addedAt: Date()
    )
    brain.mail.seedUnreadMessageForTesting(
        account: seedAccount,
        uid: 4242,
        fromName: "Sarah Chen",
        fromEmail: "sarah@example.com",
        subject: "Board Deck",
        body: "Slides look great."
    )
    expectEqual(brain.cards.active.count, 1, "Seeded unread Gmail message raised 1 unread Mail card")
    expectEqual(brain.mail.threads.first?.unread, true, "Mail thread starts unread")
    let mailThreadId = brain.mail.threads[0].id
    _ = brain.mail.thread(mailThreadId, requestId: "req-mail-1", traceId: "trace-mail-1")
    try? await Task.sleep(nanoseconds: 60_000_000)

    expectEqual(brain.mail.threads.first?.unread, false, "Mail thread marked read locally on open")
    expectEqual(brain.cards.active.count, 0, "Opening MAIL · CONVERSATION acknowledges matching mail:<id> notification card")
    expectEqual(markedSeenAccountAndUIDs.first?.0, "wearer@example.com", "Triggered Gmail IMAP \\Seen sync for account")
    expectEqual(markedSeenAccountAndUIDs.first?.1 ?? [], [4242], "Triggered Gmail IMAP \\Seen sync for UID 4242")
}

// ============================================================================
// 7. QuickNotes Glasses Append, Resume, Undo/Discard Safety, TextNote Dictation & AI Tool
// ============================================================================

@MainActor
private func testQuickNotesGlassesAppendResumeDiscardUndoAndTools() async {
    let stt = Transcriber(kind: .dictation(words: ["JOAT"]), label: "test-qn-append")
    let voice = Voice()
    voice.spokenReplies = false
    let link = RecordingLink()
    let brain = Brain(stt: stt, shadow: nil, voice: voice, linkOverride: link)

    // Clean isolated QuickNotes state for deterministic assertions
    for existing in brain.quickNotes.savedNotes {
        brain.quickNotes.deleteNote(existing.id)
    }
    for existing in brain.quickNotes.textNotes {
        brain.quickNotes.deleteNote(existing.id)
    }

    // 7a. Create & save an initial VoiceNote ("Sprint Retro")
    _ = brain.quickNotes.handle("start a voice note called Sprint Retro")
    expect(brain.quickNotes.active, "Started Sprint Retro voice note")
    brain.quickNotes.heard("Initial sprint velocity notes.", audioEnd: Date())
    _ = await brain.toolBelt!.execute(name: "control_voice_note", arguments: ["action": "stop"])
    expect(!brain.quickNotes.active, "Saved Sprint Retro voice note")
    guard let retroNote = brain.quickNotes.savedNotes.first(where: { $0.title == "Sprint Retro" }) else {
        expect(false, "Expected saved Sprint Retro note")
        return
    }
    expectEqual(retroNote.paragraphs, ["Initial sprint velocity notes."], "Saved initial paragraph")

    // 7b. Open QUICKNOTES on glasses -> tap row 1 ("Sprint Retro") -> QUICKNOTES · NOTE (tap is NOT hijacked; actions live in tap-and-hold menu!)
    link.clear()
    brain.capabilities.open("QuickNotes", requestId: "req-qn-append", anchorMs: nil)
    brain.capabilities.handle(
        kind: "input",
        message: [
            "kind": "input",
            "event": [
                "containerName": "capdata",
                "selectedName": "QUICKNOTES",
                "selectedIndex": 1,
                "requestId": "req-qn-append",
                "traceId": "trace-qn-retro",
            ],
        ]
    )
    let readerFrame = link.sent.last { $0.string("title") == "QUICKNOTES · NOTE" }
    expectEqual(readerFrame?.bool("selectable"), false, "Saved VoiceNote reader keeps selectable=false so single-tap is never hijacked")
    expect(!(readerFrame?.string("hint") ?? "").contains("tap: actions"), "Saved VoiceNote hint does not hijack single-tap")
    let qnLensCtx = brain.activeGlassesContextSummary() ?? ""
    expect(qnLensCtx.contains("Sprint Retro"), "activeGlassesContextSummary names viewed QuickNote (\(qnLensCtx))")

    // Single tap inside QUICKNOTES · NOTE does NOT jump to QUICKNOTES · ACTIONS
    link.clear()
    brain.capabilities.handle(
        kind: "input",
        message: [
            "kind": "input",
            "event": [
                "containerName": "capdata",
                "selectedName": "QUICKNOTES",
                "selectedIndex": 0,
                "requestId": "req-qn-append",
                "traceId": "trace-qn-tap-1",
            ],
        ]
    )
    expect(!link.sent.contains { $0.string("title") == "QUICKNOTES · ACTIONS" }, "Single-tap on saved note never opens QUICKNOTES · ACTIONS")

    // Tap-and-hold menu `quicknotes-add` reopens Sprint Retro directly in QUICKNOTES · NEW NOTE with full body & recording live!
    link.clear()
    brain.capabilities.handle(
        kind: "input",
        message: [
            "kind": "input",
            "event": [
                "containerName": "capability-lifecycle",
                "selectedName": "quicknotes-add",
                "requestId": "req-qn-append",
            ],
        ]
    )
    expect(brain.quickNotes.active, "Selecting 'Add to note' from tap-and-hold menu reopened Sprint Retro in live QuickNotes")
    expect(brain.quickNotes.laneOpen, "Reopened note via 'Add to note' starts actively recording")
    let liveFrame = link.sent.last { $0.string("title") == "QUICKNOTES · NEW NOTE" }
    let liveBody = liveFrame?.string("body") ?? (liveFrame?["items"] as? [String] ?? []).joined(separator: "\n")
    expect(liveBody.contains("Initial sprint velocity notes."), "Reopened live note displays pre-existing paragraphs in body")
    expect((liveFrame?.string("hint") ?? "").contains("REC"), "Reopened live note hint shows active ● REC state")

    // Pause first to test Undo & hold-to-talk
    _ = brain.quickNotes.handle("pause voice note")

    // 7c. Safety Review Focus #2: `undo()` on resumed note NEVER removes pre-existing paragraphs!
    expectEqual(brain.quickNotes.undo(), "Nothing to undo.", "Undo immediately after resume refuses to erase saved paragraphs")
    expect(brain.quickNotes.holdStart(), "Hold-to-talk starts on resumed note")
    brain.quickNotes.heard("Temporary paragraph to undo.", audioEnd: Date())
    expect(brain.quickNotes.holdEnd(), "Hold-to-talk ends")
    try? await Task.sleep(nanoseconds: 50_000_000)
    // Settle or undo: undo removes only the newly added paragraph!
    _ = brain.quickNotes.handle("resume voice note")
    brain.quickNotes.heard("Second temporary paragraph.", audioEnd: Date())
    _ = brain.quickNotes.handle("pause voice note")
    expectEqual(brain.quickNotes.undo(), "Removed the last paragraph.", "Undo removes newly recorded session paragraph")
    expectEqual(brain.quickNotes.undo(), "Removed the last paragraph.", "Second undo removes hold paragraph")
    expectEqual(brain.quickNotes.undo(), "Nothing to undo.", "Third undo stops at pre-existing paragraphs")
    expectEqual(brain.quickNotes.openVoiceNoteSnapshot?.paragraphs ?? [], ["Initial sprint velocity notes."], "Pre-existing paragraph untouched by undo")

    // 7d. Safety Review Focus #1: `Discard` on a resumed note restores `resumedSnapshot` instead of deleting the note!
    _ = brain.quickNotes.handle("resume voice note")
    brain.quickNotes.heard("Throwaway session words.", audioEnd: Date())
    _ = brain.quickNotes.handle("pause voice note")
    let adoptedReqId = link.sent.last { $0.string("kind") == "hud.list" }?.string("requestId") ?? "req-qn-append"
    brain.capabilities.handle(
        kind: "input",
        message: [
            "kind": "input",
            "event": ["containerName": "capability-lifecycle", "selectedName": "quicknotes-finish", "requestId": adoptedReqId],
        ]
    )
    // Dynamic FINISH menu: "Discard" is row 3 (["Save", "AI cues: OFF", "Mic: Glasses 4-Mic", "Discard", "Cancel"])
    let finishDiscardItems = link.sent.last { $0.string("title") == "QUICKNOTES · FINISH" }?["items"] as? [String] ?? []
    let discardRowIdx = finishDiscardItems.firstIndex(of: "Discard") ?? 3
    brain.capabilities.handle(
        kind: "input",
        message: [
            "kind": "input",
            "event": [
                "containerName": "capdata",
                "selectedName": "QUICKNOTES",
                "selectedIndex": discardRowIdx,
                "requestId": adoptedReqId,
                "traceId": "trace-qn-discard",
            ],
        ]
    )
    expect(!brain.quickNotes.active, "Discard closed active append session")
    let restoredRetro = brain.quickNotes.savedNotes.first { $0.id == retroNote.id }
    expect(restoredRetro != nil, "Discarding an append session NEVER deletes the existing saved note")
    expectEqual(restoredRetro?.paragraphs ?? [], ["Initial sprint velocity notes."], "Discarding restored exact pre-append paragraphs")

    // 7e. Reopen Sprint Retro, append new speech, and Save -> preserves id and combines old + new paragraphs!
    let resumeMsg = brain.quickNotes.resumeExistingVoiceNote(retroNote.id, hold: false)
    expect(resumeMsg.contains("Sprint Retro"), "resumeExistingVoiceNote confirms note title (\(resumeMsg))")
    brain.quickNotes.heard("Finalized Q4 release checklist.", audioEnd: Date())
    _ = await brain.toolBelt!.execute(name: "control_voice_note", arguments: ["action": "stop"])
    let updatedRetro = brain.quickNotes.savedNotes.first { $0.id == retroNote.id }
    expectEqual(
        updatedRetro?.paragraphs ?? [],
        ["Initial sprint velocity notes.", "Finalized Q4 release checklist."],
        "Saving resumed VoiceNote keeps original + newly appended paragraphs on same note ID"
    )

    // 7f. Appending to an Apple Pencil Notebook Page (`page == true`) updates `typed` AND `paragraphs` + marks `summaryStale`!
    let pageId = brain.quickNotes.savePage(id: nil, typed: "Buy Oat Milk", inkChanged: false)
    brain.quickNotes.debugSetInsights(pageId, summary: "Grocery items", keyPoints: ["Oat milk"], todos: [])
    let pageAppendOut = brain.quickNotes.appendFromTool(text: "Pick up espresso beans", target: pageId)
    expect(!pageAppendOut.output.hasPrefix("error:"), "appendFromTool succeeded on Notebook Page (\(pageAppendOut.output))")
    let savedPage = brain.quickNotes.savedNotes.first { $0.id == pageId }
    expect((savedPage?.typed ?? "").contains("Buy Oat Milk") && (savedPage?.typed ?? "").contains("Pick up espresso beans"),
           "Notebook Page typed text carries original + appended text")
    expectEqual(savedPage?.paragraphs ?? [], ["Buy Oat Milk", "Pick up espresso beans"],
                "Notebook Page paragraphs carry original + appended lines")
    expectEqual(savedPage?.summaryStale, true, "Appending to summarized Notebook Page marks summaryStale = true")

    // 7g. Saved Quick Text Note (`QUICKNOTES · DETAIL`) -> tap-and-hold menu `quicknotes-add` reopens directly in `QUICKNOTES · NEW NOTE` (NO Prompts popup!)
    _ = brain.quickNotes.handle("take a note gate code 4829")
    link.clear()
    brain.capabilities.open("QuickNotes", requestId: "req-qn-text", anchorMs: nil)
    // Newest item at row 1 is the just-created TextNote "gate code 4829"
    brain.capabilities.handle(
        kind: "input",
        message: [
            "kind": "input",
            "event": [
                "containerName": "capdata",
                "selectedName": "QUICKNOTES",
                "selectedIndex": 1,
                "requestId": "req-qn-text",
                "traceId": "trace-text-open",
            ],
        ]
    )
    let textDetail = link.sent.last { $0.string("title") == "QUICKNOTES · DETAIL" }
    expectEqual(textDetail?.bool("selectable"), false, "Saved TextNote detail page keeps selectable=false (actions live in tap-and-hold menu)")

    link.clear()
    brain.capabilities.handle(
        kind: "input",
        message: [
            "kind": "input",
            "event": [
                "containerName": "capability-lifecycle",
                "selectedName": "quicknotes-add",
                "requestId": "req-qn-text",
            ],
        ]
    )
    expect(!link.sent.contains { $0.string("kind") == "prompt.present" }, "TextNote 'Add to note' never opens a separate prompt.present dialog")
    expect(brain.quickNotes.active && brain.quickNotes.laneOpen, "TextNote 'Add to note' reopens directly in live QuickNotes recording")
    let textLiveFrame = link.sent.last { $0.string("title") == "QUICKNOTES · NEW NOTE" }
    let textLiveBody = textLiveFrame?.string("body") ?? ""
    expect(textLiveBody.contains("gate code 4829"), "Reopened TextNote displays existing text in QUICKNOTES · NEW NOTE body (\(textLiveBody))")
    expectEqual(brain.quickNotes.undo(), "Nothing to undo.", "Undo on reopened TextNote refuses to erase original text")
    brain.quickNotes.heard("back door code 9912", audioEnd: Date())
    _ = await brain.toolBelt!.execute(name: "control_voice_note", arguments: ["action": "stop"])
    expect(!brain.quickNotes.active, "Saving reopened TextNote closes live QuickNotes session")
    expectEqual(brain.quickNotes.textNotes.first?.text, "gate code 4829\nback door code 9912",
                "Saving reopened TextNote in QUICKNOTES · NEW NOTE updates original TextNote in place")

    // 7h. Deterministic voice command ("add to my last note ...") + AI tool `append_to_note`!
    let voiceAppend = brain.quickNotes.handle("add to my last note garage code 1122")
    expect(voiceAppend != nil, "Deterministic voice grammar matched 'add to my last note ...'")
    expectEqual(brain.quickNotes.textNotes.first?.text, "gate code 4829\nback door code 9912\ngarage code 1122",
                "Voice 'add to my last note ...' appended third line cleanly")

    let toolSchemas = brain.toolBelt!.geminiDeclarations
    expect(toolSchemas.contains { ($0["name"] as? String) == "append_to_note" }, "PhoneToolBelt exposes append_to_note tool")
    let toolAppend = await brain.toolBelt!.execute(
        name: "append_to_note",
        arguments: ["target": "Sprint Retro", "text": "Confirmed Tuesday 10am sync."]
    )
    expect(toolAppend.output.contains("Sprint Retro"), "append_to_note tool targeted Sprint Retro (\(toolAppend.output))")
    let finalRetro = brain.quickNotes.savedNotes.first { $0.id == retroNote.id }
    expectEqual(
        finalRetro?.paragraphs ?? [],
        ["Initial sprint velocity notes.", "Finalized Q4 release checklist.", "Confirmed Tuesday 10am sync."],
        "append_to_note appended third paragraph to Sprint Retro"
    )

    // 7i. Live QuickNotes tap-to-record & long-tap hold-to-talk transcription regressions:
    //  1) Opening a recording lane immediately requests `audio.control { open: true, reason: "quicknotes" }`
    //     (works in `on_demand` R1-safe mode AND re-arms stale streams without a 1.5 s deaf window).
    //  2) Opening a recording lane clears any residual JOAT wake/follow-up window so speech is NEVER stolen by JOAT Assistant.
    //  3) Long live sentences wrap continuously (no hard 62-col `\n` inserted mid-sentence).
    //  4) Pausing (tap) or releasing hold (long tap) before `DictationTranscriber` finalizes NEVER erases live `partial`
    //     words off the glasses and commits them safely instead of dropping the utterance!
    let prevMicMode = JOATSettings.shared.mic.mode
    JOATSettings.shared.mic.mode = .onDemand
    defer { JOATSettings.shared.mic.mode = prevMicMode }
    expectEqual(JOATSettings.currentMicModeRaw(), "on_demand", "QuickNotes uses on-demand microphone policy")

    // Arm a residual JOAT nameOnly window ("JOAT" -> "Yes?") right before creating a QuickNote!
    brain.handle(.final("JOAT", latencyMs: 10))
    link.clear()
    brain.capabilities.open("QuickNotes", requestId: "req-qn-live-reg", anchorMs: nil)
    // Row 0 is "+ Create new note" -> opens QUICKNOTES · NEW NOTE (paused)
    brain.capabilities.handle(
        kind: "input",
        message: [
            "kind": "input",
            "event": [
                "containerName": "capdata",
                "selectedName": "QUICKNOTES",
                "selectedIndex": 0,
                "requestId": "req-qn-live-reg",
                "traceId": "trace-qn-create-live",
            ],
        ]
    )
    expect(brain.quickNotes.active && !brain.quickNotes.laneOpen, "+ Create new note opens live page ready for tap or long tap")

    // (a) TAP to record (`toggle`): immediately sends audio.control open with reason="quicknotes"
    link.clear()
    brain.capabilities.handle(
        kind: "input",
        message: [
            "kind": "input",
            "event": [
                "containerName": "capdata",
                "selectedName": "QUICKNOTES",
                "selectedIndex": 0,
                "requestId": "req-qn-live-reg",
                "traceId": "trace-qn-tap-rec",
            ],
        ]
    )
    expect(
        link.sent.contains {
            $0.string("kind") == "audio.control"
                && $0.bool("open") == true
                && $0.string("reason") == "quicknotes"
        },
        "QuickNote tap-to-record immediately requests audio.control open (reason=quicknotes) even in on_demand mode"
    )
    // Feed audio frame & volatile long sentence (>62 chars): must go straight to QuickNotes, NOT stolen by residual JOAT window!
    brain.quickNotes.audioFrame([1200, -1100, 900])
    link.clear()
    let longTapSentence = "Remember to verify both tap and long tap live transcription across all sixty-two column boundaries on the glasses"
    brain.handle(.volatile(longTapSentence))
    try? await Task.sleep(nanoseconds: 320_000_000)
    let tapVolatileFrame = link.sent.last { $0.string("title") == "QUICKNOTES · NEW NOTE" }
    let tapVolatileBody = tapVolatileFrame?.string("body") ?? ""
    expect(tapVolatileBody.contains(longTapSentence),
           "QuickNote tap live transcript streams unclipped continuous text to glasses even after prior JOAT wake (\(tapVolatileBody))")
    expect(!link.sent.contains { $0.string("kind") == "assistant.conversation" },
           "Residual JOAT window never steals QuickNote dictation into assistant.conversation")

    // Tap again to pause BEFORE `.final` arrives: live unfinalized words must STAY visible on screen (never erased to blank)!
    link.clear()
    brain.capabilities.handle(
        kind: "input",
        message: [
            "kind": "input",
            "event": [
                "containerName": "capdata",
                "selectedName": "QUICKNOTES",
                "selectedIndex": 0,
                "requestId": "req-qn-live-reg",
                "traceId": "trace-qn-tap-pause",
            ],
        ]
    )
    let tapPausedBody = link.sent.last { $0.string("title") == "QUICKNOTES · NEW NOTE" }?.string("body") ?? ""
    expect(tapPausedBody.contains(longTapSentence),
           "Pausing QuickNote before finalization preserves unfinalized live words on the glasses (\(tapPausedBody))")

    // (b) LONG TAP (hold-to-talk): start hold -> immediately requests mic + commits previous unfinalized tap partial cleanly!
    expectEqual(JOATSettings.currentMicModeRaw(), "on_demand", "On-demand policy still active at hold start")
    link.clear()
    brain.capabilities.handle(
        kind: "input",
        message: [
            "kind": "input",
            "event": [
                "containerName": "capability-lifecycle",
                "selectedName": "quicknotes-hold-start",
                "requestId": "req-qn-live-reg",
            ],
        ]
    )
    expect(
        link.sent.contains {
            $0.string("kind") == "audio.control"
                && $0.bool("open") == true
                && $0.string("reason") == "quicknotes"
        },
        "QuickNote long-tap holdStart immediately requests audio.control open (reason=quicknotes)"
    )
    expectEqual(
        brain.quickNotes.openVoiceNoteSnapshot?.paragraphs.first,
        longTapSentence,
        "Starting a new hold commits prior unfinalized tap words cleanly instead of dropping them"
    )
    brain.quickNotes.audioFrame([1400, -1300, 1100])
    link.clear()
    brain.handle(.volatile("Second paragraph spoken while holding touchpad"))
    try? await Task.sleep(nanoseconds: 320_000_000)
    let holdVolatileBody = link.sent.last { $0.string("title") == "QUICKNOTES · NEW NOTE" }?.string("body") ?? ""
    expect(holdVolatileBody.contains("Second paragraph spoken while holding touchpad"),
           "QuickNote long-tap displays volatile live transcript while touchpad is held (\(holdVolatileBody))")

    // Release hold BEFORE `.final` arrives: volatile text MUST stay on glasses, accept late volatile refinement,
    // and commit cleanly on Save even if `.final` never arrives!
    link.clear()
    brain.capabilities.handle(
        kind: "input",
        message: [
            "kind": "input",
            "event": [
                "containerName": "capability-lifecycle",
                "selectedName": "quicknotes-hold-end",
                "requestId": "req-qn-live-reg",
            ],
        ]
    )
    let holdEndedBody = link.sent.last { $0.string("title") == "QUICKNOTES · NEW NOTE" }?.string("body") ?? ""
    expect(holdEndedBody.contains("Second paragraph spoken while holding touchpad"),
           "Releasing long-tap before finalization keeps live words visible on glasses (\(holdEndedBody))")

    // Late volatile refinement right after release (within grace window) still updates live screen!
    link.clear()
    brain.handle(.volatile("Second paragraph spoken while holding touchpad cleanly."))
    try? await Task.sleep(nanoseconds: 320_000_000)
    let refinedHoldBody = link.sent.last { $0.string("title") == "QUICKNOTES · NEW NOTE" }?.string("body") ?? ""
    expect(refinedHoldBody.contains("Second paragraph spoken while holding touchpad cleanly."),
           "Late volatile refinement right after long-tap release still updates live QuickNote (\(refinedHoldBody))")

    // Menu cancel (`quicknotes-hold-cancel`) on a fresh hold MUST still discard that aborted hold's partial!
    brain.capabilities.handle(
        kind: "input",
        message: [
            "kind": "input",
            "event": [
                "containerName": "capability-lifecycle",
                "selectedName": "quicknotes-hold-start",
                "requestId": "req-qn-live-reg",
            ],
        ]
    )
    brain.handle(.volatile("Aborted menu hold words"))
    brain.capabilities.handle(
        kind: "input",
        message: [
            "kind": "input",
            "event": [
                "containerName": "capability-lifecycle",
                "selectedName": "quicknotes-hold-cancel",
                "requestId": "req-qn-live-reg",
            ],
        ]
    )
    expect(!(brain.quickNotes.openVoiceNoteSnapshot?.paragraphs.joined(separator: "\n").contains("Aborted menu hold words") ?? false),
           "quicknotes-hold-cancel still discards aborted menu-press partial cleanly")

    // Save note via tool and verify BOTH tap paragraph and long-tap paragraph were saved intact!
    _ = await brain.toolBelt!.execute(name: "control_voice_note", arguments: ["action": "stop"])
    let savedLiveNote = brain.quickNotes.savedNotes.first
    expectEqual(
        savedLiveNote?.paragraphs ?? [],
        [longTapSentence, "Second paragraph spoken while holding touchpad cleanly."],
        "Saved QuickNote retains both tap-recorded and long-tap-recorded unfinalized paragraphs intact"
    )

    // 7h. Raw speech-to-text while speaking -> clean ONLY after tap-to-stop / hold-release / Stage 1 tap-to-review!
    expectEqual(
        QuickNotes.cleanStoppedText("  we need to ship friday   and i'll tell sam i am ready  "),
        "We need to ship friday and I'll tell sam I am ready",
        "cleanStoppedText normalizes whitespace, sentence start, and standalone 'I' contractions without adding unsolicited punctuation"
    )
    brain.capabilities.open("QuickNotes", requestId: "req-qn-raw-stt", anchorMs: nil)
    // Tap 1: "+ Create new note" -> opens QUICKNOTES · NEW NOTE (paused)
    brain.capabilities.handle(
        kind: "input",
        message: [
            "kind": "input",
            "event": [
                "containerName": "capdata",
                "selectedName": "QUICKNOTES",
                "selectedIndex": 0,
                "requestId": "req-qn-raw-stt",
                "traceId": "hud-qn-raw-new",
            ],
        ]
    )
    // Tap 2: toggle -> starts tap-to-record (`laneOpen == true`)
    brain.capabilities.handle(
        kind: "input",
        message: [
            "kind": "input",
            "event": [
                "containerName": "capdata",
                "selectedName": "QUICKNOTES",
                "selectedIndex": 0,
                "requestId": "req-qn-raw-stt",
                "traceId": "hud-qn-raw-rec",
            ],
        ]
    )
    brain.handle(.final("first raw clause while i'm still speaking", latencyMs: 12))
    expectEqual(
        brain.quickNotes.openVoiceNoteSnapshot?.paragraphs.first,
        "first raw clause while i'm still speaking",
        "While tap-recording is still active, QuickNotes stores pure raw STT words with ZERO live cleaning"
    )
    // Tap 3: toggle -> pauses tap-to-record; grace settles -> cleans the stopped paragraph once!
    brain.capabilities.handle(
        kind: "input",
        message: [
            "kind": "input",
            "event": [
                "containerName": "capdata",
                "selectedName": "QUICKNOTES",
                "selectedIndex": 0,
                "requestId": "req-qn-raw-stt",
                "traceId": "hud-qn-raw-pause",
            ],
        ]
    )
    for _ in 0..<400 where brain.quickNotes.openVoiceNoteSnapshot?.paragraphs.first != "First raw clause while I'm still speaking" {
        try? await Task.sleep(nanoseconds: 25_000_000)
    }
    expectEqual(
        brain.quickNotes.openVoiceNoteSnapshot?.paragraphs.first,
        "First raw clause while I'm still speaking",
        "Only AFTER tap-to-stop recording settles does QuickNotes clean the raw paragraph"
    )
    // Long-press hold-to-talk: raw while held, cleaned only after release!
    brain.capabilities.handle(
        kind: "input",
        message: [
            "kind": "input",
            "event": [
                "containerName": "capability-lifecycle",
                "selectedName": "quicknotes-hold-start",
                "requestId": "req-qn-raw-stt",
            ],
        ]
    )
    brain.handle(.final("second raw hold line and i agree", latencyMs: 10))
    expectEqual(
        brain.quickNotes.openVoiceNoteSnapshot?.paragraphs.last,
        "second raw hold line and i agree",
        "While touchpad is still held down, QuickNotes keeps raw STT words uncleaned"
    )
    brain.capabilities.handle(
        kind: "input",
        message: [
            "kind": "input",
            "event": [
                "containerName": "capability-lifecycle",
                "selectedName": "quicknotes-hold-end",
                "requestId": "req-qn-raw-stt",
            ],
        ]
    )
    try? await Task.sleep(nanoseconds: 3_300_000_000)
    expectEqual(
        brain.quickNotes.openVoiceNoteSnapshot?.paragraphs.last,
        "Second raw hold line and I agree",
        "After releasing hold-to-talk, QuickNotes cleans the newly finished hold paragraph"
    )
    _ = brain.quickNotes.handle("discard voice note")
    _ = brain.quickNotes.handle("confirm discard voice note")

    // Stage 1 Prompts: raw while speaking (`prompt.partial`), cleaned ONLY on `prompt-commit` tap for body/instruction,
    // and ConfirmGate uses a 60s window for `diagnosticKind == "messages"`:
    expectEqual(ConfirmGate.windowSeconds(for: "messages"), 60.0, "Stage 2 message review gives 60s confirmation window")
    expectEqual(ConfirmGate.windowSeconds(for: nil), 20.0, "Non-message confirmations keep 20s window")
    link.clear()
    var committedRawBody: String?
    brain.prompts.ask("What should I say?", ownerKind: "messages", ownerId: "msg-raw-clean", field: "body") { ans in
        committedRawBody = ans
    }
    let rawBodyPid = link.sent.last { $0.string("kind") == "prompt.present" }?.string("promptId") ?? ""
    _ = brain.prompts.heard("hey alex   i'll be there in five", spokeUntil: Date())
    let livePromptPartial = link.sent.last { $0.string("kind") == "prompt.partial" }?.string("text")
    expectEqual(
        livePromptPartial,
        "hey alex   i'll be there in five",
        "Stage 1 prompt.partial shows raw uncleaned speech while speaking"
    )
    brain.prompts.handle(
        kind: "input",
        message: ["kind": "input", "event": ["containerName": "prompt-commit", "selectedName": rawBodyPid]]
    )
    expectEqual(
        committedRawBody,
        "Hey alex I'll be there in five",
        "Stage 1 cleans raw body text only when wearer taps prompt-commit to move to Stage 2 review"
    )
}

// ============================================================================
// 8. Reminders Overhaul: ReminderTime, External Due Sync, + New Reminder,
//    Actions/Snooze/Reschedule/Delete, Paging, Recurring & Undated, AI Tool
// ============================================================================

private final class TestInMemoryReminderBackend: ReminderBackend {
    var authorized = true
    var isDeniedOrRestricted = false
    var lists: [String] = ["Reminders", "Groceries", "Work"]
    var items: [ReminderRecord] = []

    func requestAccess() async -> Bool { authorized }
    func defaultListTitle() -> String { lists.first ?? "Reminders" }
    func availableListTitles() -> [String] { lists }

    func incompleteRecords() async -> [ReminderRecord] {
        items.filter { !$0.isCompleted }.sorted { a, b in
            switch (a.dueDate, b.dueDate) {
            case let (x?, y?): return x < y
            case (_?, nil): return true
            case (nil, _?): return false
            default: return (a.creationDate ?? .distantPast) < (b.creationDate ?? .distantPast)
            }
        }
    }

    func record(withIdentifier id: String) -> ReminderRecord? {
        items.first { $0.id == id }
    }

    func createRecord(title: String, due: DateComponents?, listTitle: String?, notes: String?) throws -> ReminderRecord {
        let resolvedList = lists.first { $0.caseInsensitiveCompare(listTitle ?? "") == .orderedSame } ?? defaultListTitle()
        let dueDate = due.flatMap { Calendar.current.date(from: $0) }
        let rec = ReminderRecord(
            id: "rem-" + UUID().uuidString.lowercased(),
            title: title,
            listTitle: resolvedList,
            dueDate: dueDate,
            dueComponents: due,
            hasTime: due?.hour != nil,
            isCompleted: false,
            isRecurring: false,
            notes: notes,
            creationDate: Date()
        )
        items.append(rec)
        return rec
    }

    func completeRecord(id: String) throws -> ReminderRecord? {
        guard let i = items.firstIndex(where: { $0.id == id }) else { return nil }
        if items[i].isRecurring, let oldDue = items[i].dueDate {
            // Simulate iOS EventKit advancing a daily recurring reminder by +1 day!
            let nextDue = Calendar.current.date(byAdding: .day, value: 1, to: oldDue)!
            let comps = Calendar.current.dateComponents([.calendar, .timeZone, .year, .month, .day, .hour, .minute], from: nextDue)
            items[i].dueDate = nextDue
            items[i].dueComponents = comps
        } else {
            items[i].isCompleted = true
        }
        return items[i]
    }

    func updateRecord(id: String, title: String?, due: DateComponents??) throws -> ReminderRecord? {
        guard let i = items.firstIndex(where: { $0.id == id }) else { return nil }
        if let title { items[i].title = title }
        if let dueUpdate = due {
            items[i].dueComponents = dueUpdate
            items[i].dueDate = dueUpdate.flatMap { Calendar.current.date(from: $0) }
            items[i].hasTime = dueUpdate?.hour != nil
        }
        return items[i]
    }

    func deleteRecord(id: String) throws {
        items.removeAll { $0.id == id }
    }
}

@MainActor
private func acceptLatestConfirm(brain: Brain, link: RecordingLink) {
    guard let req = link.sent.last(where: { $0.string("kind") == "confirm.request" }) else {
        expect(false, "Expected pending confirm.request on wire")
        return
    }
    brain.confirm.handle(kind: "confirm", message: [
        "kind": "confirm",
        "actionId": req.string("actionId") ?? "",
        "challengeId": req.string("challengeId") ?? "",
        "sessionId": req.string("sessionId") ?? "",
        "payloadDigest": req.string("payloadDigest") ?? "",
        "previewDigest": req.string("previewDigest") ?? "",
        "accepted": true,
    ])
}

@MainActor
private func testRemindersOverhaulSyncSnoozePagingRecurringUndatedAndTools() async {
    // 8a. Richer `ReminderTime` parsing (multi-day/week relative, named times of day, explicit no-date)
    let cal = Calendar.current
    let refMorning = cal.date(from: DateComponents(year: 2026, month: 11, day: 28, hour: 10, minute: 0))!
    let inThreeDays = ReminderTime.parse("check fermentation in 3 days", now: refMorning, calendar: cal)
    expectEqual(inThreeDays?.title, "Check fermentation", "Parsed title for 'in 3 days'")
    expectEqual(cal.component(.day, from: inThreeDays?.due ?? .distantPast), 1, "Nov 28 + 3 days = Dec 1")
    expectEqual(cal.component(.hour, from: inThreeDays?.due ?? .distantPast), 9, "Default 9:00 AM for day-only relative")

    let inAWeek = ReminderTime.parse("renew passport in a week", now: refMorning, calendar: cal)
    expectEqual(inAWeek?.title, "Renew passport", "Parsed title for 'in a week'")
    expectEqual(cal.dateComponents([.day], from: cal.startOfDay(for: refMorning), to: cal.startOfDay(for: inAWeek?.due ?? .distantPast)).day, 7,
                "'in a week' lands 7 days ahead")

    let thisAfternoon = ReminderTime.parse("send invoice this afternoon", now: refMorning, calendar: cal)
    expectEqual(thisAfternoon?.title, "Send invoice", "Parsed title for 'this afternoon'")
    expectEqual(cal.component(.hour, from: thisAfternoon?.due ?? .distantPast), 15, "'this afternoon' resolves to 15:00")

    let endOfDay = ReminderTime.parse("submit report end of day", now: refMorning, calendar: cal)
    expectEqual(cal.component(.hour, from: endOfDay?.due ?? .distantPast), 17, "'end of day' resolves to 17:00")

    expect(ReminderTime.isExplicitNoDate("no due date"), "Recognizes 'no due date'")
    expect(ReminderTime.isExplicitNoDate("anytime"), "Recognizes 'anytime'")
    expectEqual(ReminderTime.parseNoDateTitle("buy AA batteries with no due date"), "Buy AA batteries",
                "Strips inline 'with no due date'")

    // 8b. Wire `Brain` with `TestInMemoryReminderBackend`
    let stt = Transcriber(kind: .dictation(words: ["JOAT"]), label: "test-reminders-overhaul")
    let voice = Voice()
    voice.spokenReplies = false
    let link = RecordingLink()
    let brain = Brain(stt: stt, shadow: nil, voice: voice, linkOverride: link)
    let backend = TestInMemoryReminderBackend()
    brain.reminders.store.backend = backend
    brain.reminders.pluginConnected()

    // 8c. External Apple Reminders item due now syncs into `Reminders.dues` and fires `phase: "due"`!
    let now = Date()
    let nowMinute = Date(timeIntervalSince1970: (now.timeIntervalSince1970 / 60).rounded(.down) * 60)
    let nowComps = cal.dateComponents([.calendar, .timeZone, .year, .month, .day, .hour, .minute], from: nowMinute)
    let extDueItem = try! backend.createRecord(title: "Take vitamins", due: nowComps, listTitle: "Reminders", notes: nil)
    await brain.reminders.syncExternalDuesNow()
    expect(brain.reminders.armedDueCount >= 1, "External timed EventKit reminder armed in JOAT due monitor")
    brain.reminders.fireDueForTesting(reminderId: extDueItem.id)
    let dueView = link.sent.last { $0.string("kind") == "productivity.view" }?.object("productivity")
    expectEqual(dueView?.string("phase"), "due", "External reminder fired phase='due' card on glasses")
    expectEqual(dueView?.string("title"), "Take vitamins", "Due card carries external reminder title")

    // Tapping the due card (`reminder_due.complete`) opens `REMINDERS · DUE` with Complete + Snooze choices!
    if let dueId = dueView?.string("reminderDueId"),
       let attemptId = dueView?.string("reminderDueAttemptId"),
       let gen = dueView?.int("reminderDueGeneration") {
        // First acknowledge acceptance
        brain.reminders.handle(kind: "reminder_due.ack", message: [
            "kind": "reminder_due.ack",
            "reminderDueId": dueId,
            "reminderDueAttemptId": attemptId,
            "generation": gen,
            "outcome": "accepted",
        ])
        link.clear()
        brain.reminders.handle(kind: "reminder_due.complete", message: [
            "kind": "reminder_due.complete",
            "reminderDueId": dueId,
            "reminderDueAttemptId": attemptId,
            "generation": gen,
        ])
        let dueMenu = link.sent.last { $0.string("title") == "REMINDERS · DUE" }
        let dueItems = dueMenu?["items"] as? [String] ?? []
        expect(dueItems.contains("✓ Mark complete") && dueItems.contains(where: { $0.contains("Snooze") }),
               "Tapping due card opens REMINDERS · DUE with Complete & Snooze options (got: \(dueItems))")

        // Tap row 1 ("Snooze · 15 minutes") -> confirms and pushes dueDate +15m!
        let dueReqId = dueMenu?.string("requestId") ?? ""
        brain.capabilities.handle(
            kind: "input",
            message: [
                "kind": "input",
                "event": [
                    "containerName": "capdata",
                    "selectedName": "REMINDERS",
                    "selectedIndex": 1,
                    "requestId": dueReqId,
                    "traceId": "trace-due-snooze",
                ],
            ]
        )
        expect(brain.confirm.hasPending, "Snooze from due menu arms ConfirmGate")
        acceptLatestConfirm(brain: brain, link: link)
        let snoozed = backend.record(withIdentifier: extDueItem.id)
        expect((snoozed?.dueDate?.timeIntervalSince(nowMinute) ?? 0) >= 14 * 60,
               "Snoozing due reminder advanced dueDate by ~15 minutes")
    }

    // 8d. Recurring reminder completion succeeds cleanly instead of refusing!
    var recurring = try! backend.createRecord(title: "Water plants", due: nowComps, listTitle: "Reminders", notes: nil)
    if let idx = backend.items.firstIndex(where: { $0.id == recurring.id }) {
        backend.items[idx].isRecurring = true
        recurring = backend.items[idx]
    }
    brain.reminders.complete(identifier: recurring.id)
    expect(brain.confirm.hasPending, "Recurring reminder completion arms ConfirmGate instead of refusing")
    acceptLatestConfirm(brain: brain, link: link)
    let advancedRecurring = backend.record(withIdentifier: recurring.id)
    expect((advancedRecurring?.dueDate ?? .distantPast) > nowMinute,
           "Completing recurring reminder verified occurrence advancement cleanly")

    // 8e. Undated reminder creation + named list ("Groceries")!
    _ = brain.reminders.handle("remind me to buy almond milk in my Groceries list with no due date")
    expect(brain.confirm.hasPending, "Undated reminder in Groceries list armed ConfirmGate")
    acceptLatestConfirm(brain: brain, link: link)
    let groceryItem = backend.items.first { $0.title.lowercased().contains("almond milk") }
    expectEqual(groceryItem?.listTitle, "Groceries", "Created reminder in targeted Groceries list")
    expect(groceryItem?.dueDate == nil, "Undated reminder saved with nil dueDate")

    // 8f. `+ New reminder` row, `REMINDERS · ACTIONS` (`planning-back`), and Paging (>14 items)!
    for n in 1...16 {
        let future = cal.date(byAdding: .hour, value: n + 2, to: nowMinute)!
        let comps = cal.dateComponents([.calendar, .timeZone, .year, .month, .day, .hour, .minute], from: future)
        _ = try! backend.createRecord(title: "Paged Task \(n)", due: comps, listTitle: "Work", notes: nil)
    }
    link.clear()
    brain.capabilities.open("Reminders", requestId: "req-rem-page", anchorMs: nil)
    for _ in 0..<20 where !link.sent.contains(where: { ($0.string("title") ?? "").hasPrefix("REMINDERS") }) {
        try? await Task.sleep(nanoseconds: 15_000_000)
    }
    let page1 = link.sent.last { ($0.string("title") ?? "").hasPrefix("REMINDERS") }
    let page1Items = page1?["items"] as? [String] ?? []
    expectEqual(page1Items.first, "+ New reminder", "REMINDERS list starts with '+ New reminder' at row 0")
    expect(page1Items.last == "▼ More reminders", "REMINDERS list with >14 items ends with '▼ More reminders' (got: \(page1Items.last ?? "nil"))")

    // Tap '▼ More reminders' -> advances to page 2 with '▲ Previous reminders'!
    link.clear()
    brain.capabilities.handle(
        kind: "input",
        message: [
            "kind": "input",
            "event": [
                "containerName": "capdata",
                "selectedName": "REMINDERS",
                "selectedIndex": page1Items.count - 1,
                "requestId": "req-rem-page",
                "traceId": "trace-rem-next",
            ],
        ]
    )
    for _ in 0..<20 where link.sent.isEmpty { try? await Task.sleep(nanoseconds: 15_000_000) }
    let page2Items = link.sent.last?["items"] as? [String] ?? []
    expect(page2Items.contains("▲ Previous reminders"), "Page 2 of REMINDERS offers '▲ Previous reminders' (\(page2Items))")

    // Tap row 1 on REMINDERS -> opens `REMINDERS · ACTIONS` with `planningNavigation` -> `planning-back` returns to list!
    link.clear()
    brain.capabilities.handle(
        kind: "input",
        message: [
            "kind": "input",
            "event": [
                "containerName": "capdata",
                "selectedName": "REMINDERS",
                "selectedIndex": 1,
                "requestId": "req-rem-page",
                "traceId": "trace-rem-item",
            ],
        ]
    )
    let remActions = link.sent.last { $0.string("title") == "REMINDERS · ACTIONS" }
    expect(remActions != nil, "Tapping a reminder row opens REMINDERS · ACTIONS")
    expectEqual((remActions?["planningNavigation"] as? [String: Any])?["canGoBack"] as? Bool, true,
                "REMINDERS · ACTIONS sets planningNavigation.canGoBack = true")

    link.clear()
    brain.capabilities.handle(
        kind: "input",
        message: [
            "kind": "input",
            "event": [
                "containerName": "capability-lifecycle",
                "selectedName": "planning-back",
                "requestId": "req-rem-page",
            ],
        ]
    )
    for _ in 0..<20 where link.sent.isEmpty { try? await Task.sleep(nanoseconds: 15_000_000) }
    expect((link.sent.last?.string("title") ?? "").hasPrefix("REMINDERS · "), "planning-back returns to REMINDERS list")

    // 8g. AI tool `update_reminder` (`rename` & `delete`) + `ConfirmGate` verification!
    let schemas = brain.toolBelt!.geminiDeclarations
    expect(schemas.contains { ($0["name"] as? String) == "update_reminder" }, "PhoneToolBelt exposes update_reminder tool")
    let renameOut = await brain.toolBelt!.execute(
        name: "update_reminder",
        arguments: ["action": "rename", "title": "Take vitamins", "new_title": "Take D3 + K2 vitamins"]
    )
    expect(renameOut.claimsLens && brain.confirm.hasPending, "update_reminder(rename) arms ConfirmGate (\(renameOut.output))")
    acceptLatestConfirm(brain: brain, link: link)
    expectEqual(backend.record(withIdentifier: extDueItem.id)?.title, "Take D3 + K2 vitamins",
                "Confirmed update_reminder(rename) updated reminder title")

    let deleteOut = await brain.toolBelt!.execute(
        name: "update_reminder",
        arguments: ["action": "delete", "title": "Take D3 + K2 vitamins"]
    )
    expect(deleteOut.claimsLens && brain.confirm.hasPending, "update_reminder(delete) arms ConfirmGate")
    acceptLatestConfirm(brain: brain, link: link)
    expect(backend.record(withIdentifier: extDueItem.id) == nil, "Confirmed update_reminder(delete) removed reminder")
}

// ============================================================================
// 9. Glasses Reminders Native Speed, Rich Config, Selective QuickNote Picker,
//    & Context-Aware Time/Details Extraction ("at 10:00" fix)
// ============================================================================

@MainActor
private func testGlassesRemindersNativeSpeedConfigSelectiveQuickNotePickerAndContextTime() async {
    let cal = Calendar.current

    // 9a. Direct unit checks for context-rich commitment extraction & accurate "at 10:00" due resolution!
    let recAfternoon = cal.date(bySettingHour: 16, minute: 30, second: 0, of: Date())! // Today at 4:30 PM
    let nextDay = cal.date(byAdding: .day, value: 1, to: recAfternoon)!
    let isoDayFmt = DateFormatter()
    isoDayFmt.locale = Locale(identifier: "en_US_POSIX")
    isoDayFmt.dateFormat = "yyyy-MM-dd"
    let todayISO = isoDayFmt.string(from: recAfternoon)
    let nextDayISO = isoDayFmt.string(from: nextDay)
    let expectedNextDay = cal.component(.day, from: nextDay)
    let multiSentenceTranscript = """
    Tomorrow morning is packed. Dr. Patel's office on Oak Street called about my bloodwork paperwork. I need to go there at 10:00 and bring my insurance card.
    """
    let rawBlocks = """
    TASK: Go to Dr. Patel's office on Oak Street
    DETAILS: Bring insurance card for bloodwork paperwork
    QUOTE: I need to go there at 10:00 and bring my insurance card.
    WHEN: \(nextDayISO) 10:00
    """
    let parsedBlocks = QuickNotes.parseBlocks(rawBlocks)
    let kept = QuickNotes.keepBacked(parsedBlocks, transcript: multiSentenceTranscript, page: false)
    expectEqual(kept.count, 1, "keepBacked accepts context-enriched TASK grounded across adjacent sentences")
    expectEqual(kept.first?.task, "Go to Dr. Patel's office on Oak Street", "Preserves specific place/person in TASK")
    expectEqual(kept.first?.details, "Bring insurance card for bloodwork paperwork", "Parses DETAILS field cleanly")
    expect((kept.first?.context ?? "").contains("Dr. Patel's office"), "Context window includes preceding sentence")

    // Verify all "at 10:00" variations resolve to 10:00 (NEVER 09:00 AM next day!):
    for whenVariant in [Optional("\(nextDayISO) 10:00"), Optional("\(nextDayISO) 10:00 AM"), Optional("\(todayISO) 10:00"), Optional("10:00"), Optional("NONE"), nil] {
        let c = QuickNotes.Commitment(
            task: "Go to Westside Clinic",
            quote: "I need to go to Westside Clinic at 10:00",
            day: nil,
            when: whenVariant,
            context: "I need to go to Westside Clinic at 10:00.",
            details: "Bring insurance card"
        )
        let resolved = QuickNotes.due(for: c, recorded: recAfternoon, now: recAfternoon)
        expectEqual(resolved.allDay, false, "'at 10:00' is timed (when=\(whenVariant ?? "nil"))")
        expectEqual(cal.component(.hour, from: resolved.date), 10, "'at 10:00' resolves to hour 10, never 9 (when=\(whenVariant ?? "nil"))")
        expectEqual(cal.component(.minute, from: resolved.date), 0, "'at 10:00' resolves to minute 0 (when=\(whenVariant ?? "nil"))")
        expectEqual(cal.component(.day, from: resolved.date), expectedNextDay, "'at 10:00' recorded at 16:30 rolls to next day at 10:00 (when=\(whenVariant ?? "nil"))")
    }

    // Spoken / preposition variants ("by 10", "at ten thirty") that previously failed timeWords and fell back to 09:00:
    let byTen = QuickNotes.Commitment(
        task: "Drop off lab sample",
        quote: "I need to drop off the lab sample by 10",
        day: nil,
        when: "\(nextDayISO) 10:00",
        context: "I need to drop off the lab sample by 10."
    )
    let byTenDue = QuickNotes.due(for: byTen, recorded: recAfternoon, now: recAfternoon)
    expectEqual(cal.component(.hour, from: byTenDue.date), 10, "'by 10' keeps 10:00 instead of falling back to 09:00")

    let spokenTenThirty = QuickNotes.Commitment(
        task: "Call clinic",
        quote: "I need to call the clinic at ten thirty",
        day: nil,
        when: "\(nextDayISO) 10:30",
        context: "I need to call the clinic at ten thirty."
    )
    let tenThirtyDue = QuickNotes.due(for: spokenTenThirty, recorded: recAfternoon, now: recAfternoon)
    expectEqual(cal.component(.hour, from: tenThirtyDue.date), 10, "'at ten thirty' resolves to hour 10")
    expectEqual(cal.component(.minute, from: tenThirtyDue.date), 30, "'at ten thirty' resolves to minute 30")

    // 9b. Pure native firmware REMINDERS list (no hybrid reminderCard PNG!), rich config rows, & instant delete/complete!
    let stt = Transcriber(kind: .dictation(words: ["JOAT"]), label: "test-rem-native-fast")
    let voice = Voice()
    voice.spokenReplies = false
    let link = RecordingLink()
    let brain = Brain(stt: stt, shadow: nil, voice: voice, linkOverride: link)
    let backend = TestInMemoryReminderBackend()
    brain.reminders.store.backend = backend
    brain.reminders.pluginConnected()

    let clinicDue = cal.date(byAdding: .hour, value: 3, to: Date())!
    let clinicComps = cal.dateComponents([.calendar, .timeZone, .year, .month, .day, .hour, .minute], from: clinicDue)
    let clinicRec = try! backend.createRecord(
        title: "Go to Westside Clinic",
        due: clinicComps,
        listTitle: "Work",
        notes: "Bring insurance card and ask Dr. Patel for bloodwork copy"
    )
    let supplierDue = cal.date(byAdding: .day, value: 1, to: clinicDue)!
    let supplierComps = cal.dateComponents([.calendar, .timeZone, .year, .month, .day, .hour, .minute], from: supplierDue)
    let supplierRec = try! backend.createRecord(
        title: "Call lab supplier",
        due: supplierComps,
        listTitle: "Reminders",
        notes: nil
    )

    link.clear()
    brain.capabilities.open("Reminders", requestId: "req-fast-rem", anchorMs: nil)
    for _ in 0..<20 where !link.sent.contains(where: { ($0.string("title") ?? "").hasPrefix("REMINDERS") }) {
        try? await Task.sleep(nanoseconds: 15_000_000)
    }
    let remListFrame = link.sent.last { ($0.string("title") ?? "").hasPrefix("REMINDERS") }
    expect(remListFrame?["reminderCard"] == nil, "REMINDERS list omits hybrid reminderCard PNG split so full-width uniform font renders instantly")
    let remRows = remListFrame?["items"] as? [String] ?? []
    expect(remRows.contains { $0.contains("Go to Westside Clinic") && $0.contains("Work") },
           "Full-width REMINDERS row includes reminder title and non-default list name (got: \(remRows))")

    // Tap row 1 (clinicRec) -> REMINDERS · ACTIONS shows configuration (title, due/list, note) + actions immediately!
    link.clear()
    brain.capabilities.handle(
        kind: "input",
        message: [
            "kind": "input",
            "event": [
                "containerName": "capdata",
                "selectedName": "REMINDERS",
                "selectedIndex": 1,
                "requestId": "req-fast-rem",
                "traceId": "trace-fast-cfg",
            ],
        ]
    )
    let cfgFrame = link.sent.last { $0.string("title") == "REMINDERS · ACTIONS" }
    let cfgItems = cfgFrame?["items"] as? [String] ?? []
    expect(cfgItems.contains { $0.contains("Go to Westside Clinic") }, "REMINDERS · ACTIONS displays reminder title at top (\(cfgItems))")
    expect(cfgItems.contains { $0.contains("Work") }, "REMINDERS · ACTIONS displays list configuration (\(cfgItems))")
    expect(cfgItems.contains { $0.contains("Note:") && $0.contains("Bring insurance card") },
           "REMINDERS · ACTIONS displays note preview (\(cfgItems))")

    // Tap config row 0 -> opens REMINDERS · DETAIL with full unwrapped notes; planning-back returns to REMINDERS · ACTIONS!
    link.clear()
    brain.capabilities.handle(
        kind: "input",
        message: [
            "kind": "input",
            "event": [
                "containerName": "capdata",
                "selectedName": "REMINDERS",
                "selectedIndex": 0,
                "requestId": "req-fast-rem",
                "traceId": "trace-fast-detail",
            ],
        ]
    )
    let detailFrame = link.sent.last { $0.string("title") == "REMINDERS · DETAIL" }
    expect(detailFrame != nil, "Tapping configuration row opens REMINDERS · DETAIL")
    expect((detailFrame?.string("body") ?? "").contains("Dr. Patel"), "REMINDERS · DETAIL shows full unwrapped note text")

    link.clear()
    brain.capabilities.handle(
        kind: "input",
        message: [
            "kind": "input",
            "event": ["containerName": "capability-lifecycle", "selectedName": "planning-back", "requestId": "req-fast-rem"],
        ]
    )
    expect(link.sent.contains { $0.string("title") == "REMINDERS · ACTIONS" },
           "planning-back from REMINDERS · DETAIL returns to REMINDERS · ACTIONS")

    // Fast Delete from REMINDERS · ACTIONS: tap 'Delete reminder' -> REMINDERS · DELETE? -> tap row 0 ->
    // deletes immediately in 1 list frame with ZERO verifying/completed productivity screens or 6s overlays!
    let updatedCfgItems = (link.sent.last { $0.string("title") == "REMINDERS · ACTIONS" }?["items"] as? [String]) ?? cfgItems
    guard let deleteIdx = updatedCfgItems.firstIndex(of: "Delete reminder") else {
        expect(false, "Expected 'Delete reminder' in REMINDERS · ACTIONS (\(updatedCfgItems))")
        return
    }
    link.clear()
    brain.capabilities.handle(
        kind: "input",
        message: [
            "kind": "input",
            "event": [
                "containerName": "capdata",
                "selectedName": "REMINDERS",
                "selectedIndex": deleteIdx,
                "requestId": "req-fast-rem",
                "traceId": "trace-fast-del-1",
            ],
        ]
    )
    let delAskFrame = link.sent.last { $0.string("title") == "REMINDERS · DELETE?" }
    expect(delAskFrame != nil, "Tapping Delete reminder opens lightweight REMINDERS · DELETE? firmware list")
    expect(!brain.confirm.hasPending, "Glasses menu delete uses fast inline list instead of multi-rebuild ConfirmGate")

    link.clear()
    brain.capabilities.handle(
        kind: "input",
        message: [
            "kind": "input",
            "event": [
                "containerName": "capdata",
                "selectedName": "REMINDERS",
                "selectedIndex": 0,
                "requestId": "req-fast-rem",
                "traceId": "trace-fast-del-2",
            ],
        ]
    )
    for _ in 0..<20 where !link.sent.contains(where: { ($0.string("title") ?? "").hasPrefix("REMINDERS · 1 OPEN") }) {
        try? await Task.sleep(nanoseconds: 15_000_000)
    }
    expect(backend.record(withIdentifier: clinicRec.id) == nil, "Clinic reminder deleted immediately")
    expect(!link.sent.contains { $0.string("kind") == "productivity.view" }, "Zero slow productivity.view rebuilds when deleting on glasses")
    expect(!link.sent.contains { $0.string("kind") == "assistant.overlay" }, "Zero 6-second assistant.overlay lockouts covering refreshed list")
    let postDeleteList = link.sent.last { ($0.string("title") ?? "").hasPrefix("REMINDERS") }
    expect((postDeleteList?.string("hint") ?? "").contains("Deleted"), "Refreshed REMINDERS list confirms deletion in footer hint")

    // Fast Complete from REMINDERS · ACTIONS: tap supplierRec -> tap '✓ Mark complete' -> completes in 1 frame!
    brain.capabilities.handle(
        kind: "input",
        message: [
            "kind": "input",
            "event": [
                "containerName": "capdata",
                "selectedName": "REMINDERS",
                "selectedIndex": 1,
                "requestId": "req-fast-rem",
                "traceId": "trace-fast-sup",
            ],
        ]
    )
    let supActions = (link.sent.last { $0.string("title") == "REMINDERS · ACTIONS" }?["items"] as? [String]) ?? []
    if let completeIdx = supActions.firstIndex(of: "✓ Mark complete") {
        link.clear()
        brain.capabilities.handle(
            kind: "input",
            message: [
                "kind": "input",
                "event": [
                    "containerName": "capdata",
                    "selectedName": "REMINDERS",
                    "selectedIndex": completeIdx,
                    "requestId": "req-fast-rem",
                    "traceId": "trace-fast-comp",
                ],
            ]
        )
        for _ in 0..<20 where !link.sent.contains(where: { ($0.string("title") ?? "").hasPrefix("REMINDERS · EMPTY") }) {
            try? await Task.sleep(nanoseconds: 15_000_000)
        }
        expectEqual(backend.record(withIdentifier: supplierRec.id)?.isCompleted, true, "1-tap Mark complete from REMINDERS · ACTIONS completed reminder")
        expect(!link.sent.contains { $0.string("kind") == "productivity.view" }, "Zero productivity.view rebuilds on glasses menu complete")
    }

    // 9c. Selective QuickNote -> Reminder picker on glasses (pick 2 out of 3 instead of auto-creating all 3) + notes saved!
    let urlCfg = URLSessionConfiguration.ephemeral
    urlCfg.protocolClasses = [MockRelayURLProtocol.self]
    let mockSession = URLSession(configuration: urlCfg)
    let prevEngine = OnPhoneAI.shared.engineChoice
    OnPhoneAI.shared.engineChoice = .mac
    defer { OnPhoneAI.shared.engineChoice = prevEngine }

    MockRelayURLProtocol.install { req, _ in
        if (req.url?.path ?? "").hasSuffix("/agent") {
            let reply = """
            TASK: Go to Westside Clinic
            DETAILS: Bring insurance card and fasting bloodwork order
            QUOTE: I need to go to Westside Clinic at 10:00.
            WHEN: 2027-05-12 10:00

            TASK: Call supplier about spare relays
            DETAILS: Ask for quote on part R-204
            QUOTE: I will call the supplier tomorrow at 2:30 PM.
            WHEN: 2027-05-12 14:30

            TASK: Send quarterly deck to Maya
            DETAILS: Include Q2 margin chart
            QUOTE: I have to send the quarterly deck on Friday.
            WHEN: 2027-05-14
            """
            let resp: [String: Any] = ["choices": [["message": ["content": reply]]]]
            return .init(statusCode: 200, body: try! JSONSerialization.data(withJSONObject: resp))
        }
        return .init(statusCode: 200, body: Data("{}".utf8))
    }

    brain.quickNotes.macLink = MacLink(
        config: .init(url: "https://mac-mini.example.ts.net/agent", token: "tok-qn-pick"),
        session: mockSession
    )
    // Assistant Engine = Mac: cues, prep and mail helpers ask the Mac, never another engine.
    OnPhoneAI.shared.setMacLink(brain.quickNotes.macLink)
    var macCue: Result<String, MacLink.Failure>?
    OnPhoneAI.shared.cue(system: [["type": "text", "text": "system"]], text: "hello") { macCue = $0 }
    var macHelper: Result<String, MacLink.Failure>?
    OnPhoneAI.shared.complete(instructions: "do", text: "this") { macHelper = $0 }
    for _ in 0..<100 where macCue == nil || macHelper == nil { try? await Task.sleep(nanoseconds: 15_000_000) }
    expect(((try? macCue?.get()) ?? "").contains("Westside Clinic"), "AI cues follow Assistant Engine = Mac")
    expect(((try? macHelper?.get()) ?? "").contains("Westside Clinic"), "Helpers with no Mac link of their own follow Assistant Engine = Mac")
    let pageId = brain.quickNotes.savePage(
        id: nil,
        typed: "Clinic prep: bring insurance card and fasting bloodwork order. I need to go to Westside Clinic at 10:00.\nI will call the supplier tomorrow at 2:30 PM about spare relays (part R-204).\nI have to send the quarterly deck on Friday to Maya with Q2 margin chart.",
        inkChanged: false
    )
    link.clear()
    brain.capabilities.open("QuickNotes", requestId: "req-qn-sel", anchorMs: nil)
    var createOutcome: String?
    brain.quickNotes.createReminders(pageId) { result in
        createOutcome = result
    }
    for _ in 0..<25 where !link.sent.contains(where: { $0.string("title") == "QUICKNOTES · REMINDERS" }) {
        try? await Task.sleep(nanoseconds: 15_000_000)
    }
    let pickFrame1 = link.sent.last { $0.string("title") == "QUICKNOTES · REMINDERS" }
    expect(pickFrame1 != nil, "Multi-item QuickNote opens interactive QUICKNOTES · REMINDERS checklist instead of auto-creating all")
    let pickItems1 = pickFrame1?["items"] as? [String] ?? []
    expectEqual(pickItems1.filter { $0.hasPrefix("[ ] ") }.count, 3, "All 3 candidate reminders start unchecked so wearer picks only wanted ones (\(pickItems1))")
    expect(pickItems1.contains("Add all (3)"), "Checklist also offers 'Add all (3)' shortcut")

    let activeQnReq = pickFrame1?.string("requestId") ?? "req-qn-sel"
    // Toggle item 0 ('Go to Westside Clinic') -> row 0 becomes '✓ Add 1 selected', row 1 is '[✓] ...', row 2 & 3 '[ ] ...'
    link.clear()
    brain.capabilities.handle(
        kind: "input",
        message: [
            "kind": "input",
            "event": ["containerName": "capdata", "selectedName": "QUICKNOTES", "selectedIndex": 0, "requestId": activeQnReq, "traceId": "t-sel-0"],
        ]
    )
    let pickItems2 = link.sent.last { $0.string("title") == "QUICKNOTES · REMINDERS" }?["items"] as? [String] ?? []
    expectEqual(pickItems2.first, "✓ Add 1 selected", "Selecting 1 item places '✓ Add 1 selected' at top row 0 (\(pickItems2))")

    // Toggle 3rd candidate (now at row 3 because row 0 is '✓ Add 1 selected') -> row 0 becomes '✓ Add 2 selected'!
    link.clear()
    brain.capabilities.handle(
        kind: "input",
        message: [
            "kind": "input",
            "event": ["containerName": "capdata", "selectedName": "QUICKNOTES", "selectedIndex": 3, "requestId": activeQnReq, "traceId": "t-sel-2"],
        ]
    )
    let pickItems3 = link.sent.last { $0.string("title") == "QUICKNOTES · REMINDERS" }?["items"] as? [String] ?? []
    expectEqual(pickItems3.first, "✓ Add 2 selected", "Selecting 2nd item updates top row to '✓ Add 2 selected' (\(pickItems3))")

    // Tap row 0 ('✓ Add 2 selected') -> creates ONLY those 2 reminders (NOT the unselected supplier reminder)!
    brain.capabilities.handle(
        kind: "input",
        message: [
            "kind": "input",
            "event": ["containerName": "capdata", "selectedName": "QUICKNOTES", "selectedIndex": 0, "requestId": activeQnReq, "traceId": "t-commit"],
        ]
    )
    for _ in 0..<25 where createOutcome == nil {
        try? await Task.sleep(nanoseconds: 15_000_000)
    }
    let openAfterPick = backend.items.filter { !$0.isCompleted }
    expectEqual(openAfterPick.count, 2, "Created ONLY the 2 selected reminders instead of all 3 (\(openAfterPick.map(\.title)))")
    let createdClinic = openAfterPick.first { $0.title.contains("Westside Clinic") }
    expect(createdClinic != nil, "Selected clinic reminder was created")
    expectEqual(createdClinic?.notes, "Bring insurance card and fasting bloodwork order", "Extracted DETAILS saved into ReminderRecord.notes")
    expectEqual(cal.component(.hour, from: createdClinic?.dueDate ?? .distantPast), 10, "Clinic reminder preserved exact 10:00 due hour")
    expect(!openAfterPick.contains { $0.title.lowercased().contains("supplier") }, "Unselected supplier task was NOT auto-created")
}

// ============================================================================
// 10. Messaging Fixes: (1) Group vs 1-1 Thread Isolation by threadId,
//     (2) Ambiguous First-Name Contact Picker (`MESSAGES · PICK CONTACT`)
// ============================================================================

@MainActor
private func testMessagesGroupVsDirectIsolationAndAmbiguousContactPicker() async {
    UserDefaults.standard.removeObject(forKey: Messages.storeKey)
    UserDefaults.standard.removeObject(forKey: "joat.messages.macthreads.v1")
    UserDefaults.standard.removeObject(forKey: "joat.messages.readthrough.v1")
    UserDefaults.standard.removeObject(forKey: "joat.messages.readthrough.thread.v1")
    UserDefaults.standard.removeObject(forKey: Cards.storeKey)
    UserDefaults.standard.removeObject(forKey: Recipients.relationshipsKey)

    let urlCfg = URLSessionConfiguration.ephemeral
    urlCfg.protocolClasses = [MockRelayURLProtocol.self]
    let mockSession = URLSession(configuration: urlCfg)

    let groupThreadId = "aaaaaaaaaaaaaaaaaaaa"
    let directThreadId = "bbbbbbbbbbbbbbbbbbbb"
    let now = Date().timeIntervalSince1970

    var sentPayloads: [[String: Any]] = []
    MockRelayURLProtocol.clearRequests()
    MockRelayURLProtocol.install { req, body in
        let path = req.url?.path ?? ""
        if path.hasSuffix("/v1/threads") {
            // Even when an older Mac relay emits the SAME bare label `"Alex"` for an unnamed group
            // AND for Alex's 1-1 chat, the iPhone brain MUST preserve BOTH threads distinctly by threadId!
            let payload: [String: Any] = [
                "threads": [
                    [
                        "id": groupThreadId,
                        "label": "Alex",
                        "group": true,
                        "replyable": true,
                        "preview": "See everyone at dinner!",
                        "at": now - 10,
                        "unread": true,
                    ],
                    [
                        "id": directThreadId,
                        "label": "Alex",
                        "group": false,
                        "replyable": true,
                        "preview": "Hey quick private 1-1 question",
                        "at": now - 25,
                        "unread": true,
                    ],
                ]
            ]
            return .init(statusCode: 200, body: try! JSONSerialization.data(withJSONObject: payload))
        }
        if path.hasSuffix("/v1/threads/\(groupThreadId)/messages") {
            let payload: [String: Any] = [
                "messages": [
                    ["id": 101, "text": "See everyone at dinner!", "at": now - 10, "from_me": false, "person": "Alex", "unread": true],
                ],
                "older": false,
            ]
            return .init(statusCode: 200, body: try! JSONSerialization.data(withJSONObject: payload))
        }
        if path.hasSuffix("/v1/threads/\(directThreadId)/messages") {
            let payload: [String: Any] = [
                "messages": [
                    ["id": 202, "text": "Hey quick private 1-1 question", "at": now - 25, "from_me": false, "person": "Alex", "unread": true],
                ],
                "older": false,
            ]
            return .init(statusCode: 200, body: try! JSONSerialization.data(withJSONObject: payload))
        }
        if path.hasSuffix("/v1/send") {
            if let obj = body {
                sentPayloads.append(obj)
            }
            return .init(statusCode: 200, body: Data("{\"ok\":true}".utf8))
        }
        if path.hasSuffix("/v1/read") {
            return .init(statusCode: 200, body: Data("{\"ok\":true}".utf8))
        }
        return .init(statusCode: 200, body: Data("{}".utf8))
    }

    let stt = Transcriber(kind: .dictation(words: ["JOAT"]), label: "test-msg-group-direct")
    let voice = Voice()
    voice.spokenReplies = false
    let link = RecordingLink()
    let macMessages = MacMessages(
        config: .init(url: "https://mac-mini.example.ts.net/messages", token: "tok-msg-bug1"),
        session: mockSession
    )
    let brain = Brain(stt: stt, shadow: nil, voice: voice, linkOverride: link)
    brain.messages.mac = macMessages

    // 10a. Bug #1: Opening Messages MUST list BOTH the group thread AND the 1-1 thread!
    link.clear()
    brain.capabilities.open("Messages", requestId: "req-msg-gd", anchorMs: nil)
    for _ in 0..<25 where !(link.sent.last { $0.string("title") == "MESSAGES" }?["items"] as? [String] ?? []).contains(where: { $0.contains("private 1-1") }) {
        try? await Task.sleep(nanoseconds: 15_000_000)
    }
    let msgListItems = link.sent.last { $0.string("title") == "MESSAGES" }?["items"] as? [String] ?? []
    expectEqual(msgListItems.count, 3, "MESSAGES list shows New message + BOTH group and 1-1 threads (\(msgListItems))")
    expect(msgListItems[1].contains("Alex (Group)") && msgListItems[1].contains("See everyone at dinner!"),
           "Group row is clearly distinguished as Alex (Group) (\(msgListItems[1]))")
    expect(msgListItems[2].contains("Alex") && !msgListItems[2].contains("(Group)") && msgListItems[2].contains("Hey quick private 1-1 question"),
           "1-1 row for Alex stays visible and distinct from the group (\(msgListItems[2]))")

    // Tapping row 1 (Group) opens ONLY group history and MUST NOT mark row 2 (1-1) as read!
    link.clear()
    brain.capabilities.handle(
        kind: "input",
        message: [
            "kind": "input",
            "event": ["containerName": "capdata", "selectedName": "MESSAGES", "selectedIndex": 1, "requestId": "req-msg-gd", "traceId": "t-open-grp"],
        ]
    )
    for _ in 0..<25 where !(link.sent.last { $0.string("title") == "MESSAGES · CONVERSATION" }?.string("body") ?? "").contains("See everyone at dinner!") {
        try? await Task.sleep(nanoseconds: 15_000_000)
    }
    let grpBody = link.sent.last { $0.string("title") == "MESSAGES · CONVERSATION" }?.string("body") ?? ""
    expect(grpBody.contains("See everyone at dinner!") && !grpBody.contains("private 1-1"),
           "Opening group row loads ONLY the group chat history (\(grpBody))")

    // Go back to MESSAGES list -> 1-1 row MUST STILL show unread bullet `•`, while group row is read!
    link.clear()
    brain.capabilities.handle(
        kind: "input",
        message: ["kind": "input", "event": ["containerName": "capability-lifecycle", "selectedName": "messages-list", "requestId": "req-msg-gd"]]
    )
    let pageAfterGrpRead = brain.messages.pageList().list["items"] as? [String] ?? []
    expect(pageAfterGrpRead.count >= 3 && !pageAfterGrpRead[1].contains("•") && pageAfterGrpRead[2].contains("•"),
           "Reading Alex's group chat marks ONLY the group read, keeping Alex's 1-1 unread (\(pageAfterGrpRead))")

    // Tapping row 2 (1-1 Alex) opens ONLY the 1-1 history (NOT the group!) and replying sends to directThreadId!
    link.clear()
    brain.capabilities.handle(
        kind: "input",
        message: [
            "kind": "input",
            "event": ["containerName": "capdata", "selectedName": "MESSAGES", "selectedIndex": 2, "requestId": "req-msg-gd", "traceId": "t-open-dm"],
        ]
    )
    for _ in 0..<25 where !(link.sent.last { $0.string("title") == "MESSAGES · CONVERSATION" }?.string("body") ?? "").contains("Hey quick private 1-1 question") {
        try? await Task.sleep(nanoseconds: 15_000_000)
    }
    let dmBody = link.sent.last { $0.string("title") == "MESSAGES · CONVERSATION" }?.string("body") ?? ""
    expect(dmBody.contains("Hey quick private 1-1 question") && !dmBody.contains("See everyone at dinner!"),
           "Opening 1-1 row loads Alex's 1-1 history instead of the group (\(dmBody))")

    // Reply inside 1-1 thread -> MUST send to `directThreadId`, NEVER `groupThreadId`!
    sentPayloads.removeAll()
    _ = brain.messages.handle("reply Yes got your private text!")
    expect(brain.confirm.hasPending, "Reply to 1-1 armed ConfirmGate")
    acceptLatestConfirm(brain: brain, link: link)
    for _ in 0..<25 where sentPayloads.isEmpty {
        try? await Task.sleep(nanoseconds: 15_000_000)
    }
    expectEqual(sentPayloads.last?["thread"] as? String, directThreadId,
                "Replying to Alex's 1-1 routes strictly to Alex's 1-1 threadId, NEVER the group threadId")

    // AI tools `get_recent_messages` and `read_message_thread` MUST expose BOTH and let `"Alex"` open the 1-1!
    let recentOut = await brain.toolBelt!.execute(name: "get_recent_messages", arguments: ["limit": 10])
    expect(recentOut.output.contains("See everyone at dinner!")
           && recentOut.output.contains("Yes got your private text!")
           && recentOut.output.contains("] Alex:")
           && recentOut.output.contains("] Alex (Group):"),
           "get_recent_messages lists BOTH the group and 1-1 without label-collision erasure (\(recentOut.output))")
    let readAlexOut = await brain.toolBelt!.execute(name: "read_message_thread", arguments: ["sender": "Alex"])
    expect(readAlexOut.output.contains("Hey quick private 1-1 question") && !readAlexOut.output.contains("See everyone at dinner!"),
           "read_message_thread('Alex') opens Alex's 1-1 conversation instead of only showing the group (\(readAlexOut.output))")

    // Live arrival via `arrivedFromMac` of a group message followed immediately by a 1-1 from Alex keeps BOTH distinct!
    let grpArrived = MacMessages.Incoming(
        id: 5001, thread: groupThreadId, label: "Alex", person: "Alex",
        group: true, replyable: true, text: "Group ping", at: Date(), attachment: false
    )
    let dmArrived = MacMessages.Incoming(
        id: 5002, thread: directThreadId, label: "Alex", person: "Alex",
        group: false, replyable: true, text: "Group ping", at: Date(), attachment: false
    )
    await withCheckedContinuation { cont in brain.messages.arrivedFromMac(grpArrived) { cont.resume() } }
    await withCheckedContinuation { cont in brain.messages.arrivedFromMac(dmArrived) { cont.resume() } }
    expect(brain.messages.texts.contains { $0.id == "mac-5001" && $0.speaker == "Alex" },
           "Unnamed group arrival retains group speaker instead of stripping group=nil")
    expect(brain.messages.texts.contains { $0.id == "mac-5002" && $0.speaker == nil },
           "1-1 arrival right after group arrival with identical text is NOT dropped by 10s dedupe")

    // 10b. Bug #2: Multiple contacts sharing a first name MUST NEVER auto-pick the first one!
    Recipients.testContactsOverride = [
        .init(label: "Alex Chen", givenName: "Alex", familyName: "Chen", nickname: "", organization: "", handle: "+13125550111"),
        .init(label: "Alex Kim", givenName: "Alex", familyName: "Kim", nickname: "", organization: "Acme", handle: "+13125550222"),
        .init(label: "Alex Rivera", givenName: "Alex", familyName: "Rivera", nickname: "", organization: "", handle: "+13125550333"),
        .init(label: "Sam Patel", givenName: "Sam", familyName: "Patel", nickname: "", organization: "", handle: "+13125550444"),
    ]
    defer { Recipients.testContactsOverride = nil }

    let uniqueSam: Recipients.LookupResult = await withCheckedContinuation { cont in
        Recipients.resolveAll("Sam") { cont.resume(returning: $0) }
    }
    if case .exact(let sam) = uniqueSam {
        expectEqual(sam.label, "Sam Patel", "Unique first name still resolves immediately without extra prompt")
    } else {
        expect(false, "Expected unique 'Sam' to resolve to Sam Patel, got \(uniqueSam)")
    }

    let multiAlex: Recipients.LookupResult = await withCheckedContinuation { cont in
        Recipients.resolveAll("Alex") { cont.resume(returning: $0) }
    }
    if case .ambiguous(let cands) = multiAlex {
        expectEqual(cands.map(\.label), ["Alex Chen", "Alex Kim", "Alex Rivera"],
                    "Shared first name 'Alex' returns all 3 candidates instead of auto-picking Alex Chen")
    } else {
        expect(false, "Expected shared first name 'Alex' to return .ambiguous, got \(multiAlex)")
    }

    // Flow A: Glasses `MESSAGES` -> Row 0 (`New message`) -> say `"Alex"` -> shows `MESSAGES · PICK CONTACT`!
    link.clear()
    brain.capabilities.open("Messages", requestId: "req-msg-pick", anchorMs: nil)
    try? await Task.sleep(nanoseconds: 60_000_000)
    link.clear()
    brain.capabilities.handle(
        kind: "input",
        message: [
            "kind": "input",
            "event": ["containerName": "capdata", "selectedName": "MESSAGES", "selectedIndex": 0, "requestId": "req-msg-pick", "traceId": "t-new-0"],
        ]
    )
    let whoPromptId = link.sent.last { $0.string("kind") == "prompt.present" }?.string("promptId") ?? ""
    expect(!whoPromptId.isEmpty, "New message asked 'Who should I text?'")
    link.clear()
    _ = brain.prompts.heard("Alex", spokeUntil: Date())
    brain.prompts.handle(
        kind: "input",
        message: ["kind": "input", "event": ["containerName": "prompt-commit", "selectedName": whoPromptId]]
    )
    for _ in 0..<30 where !link.sent.contains(where: { $0.string("title") == "MESSAGES · PICK CONTACT" }) {
        try? await Task.sleep(nanoseconds: 15_000_000)
    }
    let pickFrame = link.sent.last { $0.string("title") == "MESSAGES · PICK CONTACT" }
    expect(pickFrame != nil, "Ambiguous 'Alex' in New message mounts selectable MESSAGES · PICK CONTACT list instead of auto-picking #1")
    let pickItems = pickFrame?["items"] as? [String] ?? []
    expectEqual(pickItems.count, 3, "Picker lists all 3 matching Alex contacts (\(pickItems))")
    expect(pickItems[1].contains("Alex Kim") && pickItems[1].contains("Acme") && pickItems[1].contains("0222"),
           "Picker row distinguishes Alex Kim with org and phone tail (\(pickItems[1]))")
    expect(!link.sent.contains { $0.string("kind") == "prompt.present" && ($0.string("question") ?? "").contains("Alex Chen") },
           "NEVER auto-selected Alex Chen without asking")

    // Tap row 1 (`Alex Kim`) on `MESSAGES · PICK CONTACT` -> immediately asks `"What should I say to Alex Kim?"`!
    link.clear()
    brain.capabilities.handle(
        kind: "input",
        message: [
            "kind": "input",
            "event": ["containerName": "capdata", "selectedName": "MESSAGES", "selectedIndex": 1, "requestId": "req-msg-pick", "traceId": "t-pick-1"],
        ]
    )
    let bodyPrompt = link.sent.last { $0.string("kind") == "prompt.present" }
    expectEqual(bodyPrompt?.string("question"), "What should I say to Alex Kim?",
                "Tapping Alex Kim on MESSAGES · PICK CONTACT advances directly to asking body for Alex Kim")
    brain.prompts.cancel("test cleanup")

    // Flow B: Voice `"text Alex saying Running late"` -> does NOT auto-confirm Alex Chen; mounts picker & accepts voice `"the second one"`!
    brain.capabilities.openHome()
    link.clear()
    _ = brain.messages.handle("text Alex saying Running late")
    for _ in 0..<30 where !link.sent.contains(where: { $0.string("title") == "MESSAGES · PICK CONTACT" }) {
        try? await Task.sleep(nanoseconds: 15_000_000)
    }
    expect(!brain.confirm.hasPending, "Voice 'text Alex saying Running late' MUST NOT auto-arm ConfirmGate for Alex Chen")
    expect(link.sent.contains { $0.string("title") == "MESSAGES · PICK CONTACT" },
           "Voice 'text Alex saying ...' opens MESSAGES · PICK CONTACT on glasses")
    link.clear()
    brain.handle(.final("the second one", latencyMs: 10))
    expect(brain.confirm.hasPending, "Saying 'the second one' while picker is active picks Alex Kim and arms ConfirmGate")
    let pickedConfirmPrompt = link.sent.last { $0.string("kind") == "confirm.request" }?.string("prompt") ?? ""
    expect(pickedConfirmPrompt.contains("Alex Kim") && pickedConfirmPrompt.contains("0222") && pickedConfirmPrompt.contains("Running late"),
           "ConfirmGate targets Alex Kim (…0222) with preserved body 'Running late' (\(pickedConfirmPrompt))")
    brain.confirm.declineActive(reason: "test cleanup")

    // Flow C: AI tool `prepare_message(mode: "new", recipient: "Alex", body: "On my way")` -> MUST NOT auto-pick Alex Chen!
    brain.capabilities.openHome()
    link.clear()
    let prepAmb = await brain.toolBelt!.execute(
        name: "prepare_message",
        arguments: ["mode": "new", "recipient": "Alex", "body": "On my way"]
    )
    expect(!brain.confirm.hasPending, "prepare_message with ambiguous first name 'Alex' MUST NOT auto-arm ConfirmGate for Alex Chen")
    expectEqual(prepAmb.claimsLens, true, "prepare_message claims lens to show MESSAGES · PICK CONTACT")
    expect(prepAmb.output.contains("Alex Chen") && prepAmb.output.contains("Alex Kim") && prepAmb.output.contains("Alex Rivera"),
           "prepare_message tells assistant about all 3 matching contacts (\(prepAmb.output))")
    let toolPickReq = link.sent.last { $0.string("title") == "MESSAGES · PICK CONTACT" }?.string("requestId") ?? ""
    expect(!toolPickReq.isEmpty, "prepare_message mounted MESSAGES · PICK CONTACT on glasses")
    // Tapping row 2 (`Alex Rivera`) immediately arms ConfirmGate for Alex Rivera with preserved body `"On my way"`!
    link.clear()
    brain.capabilities.handle(
        kind: "input",
        message: [
            "kind": "input",
            "event": ["containerName": "capdata", "selectedName": "MESSAGES", "selectedIndex": 2, "requestId": toolPickReq, "traceId": "t-tool-pick-2"],
        ]
    )
    let toolConfirm = link.sent.last { $0.string("kind") == "confirm.request" }?.string("prompt") ?? ""
    expect(toolConfirm.contains("Alex Rivera") && toolConfirm.contains("0333") && toolConfirm.contains("On my way"),
           "Tapping Alex Rivera after tool picker arms ConfirmGate for Alex Rivera (…0333) with 'On my way' (\(toolConfirm))")
    expect(
        link.sent.contains {
            $0.string("kind") == "message.ui"
                && $0.string("requestId") == toolPickReq
                && $0.string("selectionId") == "t-tool-pick-2"
        },
        "Tapping a row on voice/tool MESSAGES · PICK CONTACT emits message.ui so CapabilityMenu clears its 12s responseTimeout"
    )
    brain.confirm.declineActive(reason: "test cleanup")

    // Flow D: Voice-initiated Stage 2 review card (`diagnosticKind == "messages"`, no `messageUIActionId`)
    // MUST support `2x tap: retry` (`message-retry` with `confirm` actionId) by re-opening Stage 1 without cancelling!
    brain.capabilities.openHome()
    link.clear()
    _ = brain.messages.handle("text Sam Patel saying First draft")
    for _ in 0..<25 where !link.sent.contains(where: { $0.string("kind") == "confirm.request" }) {
        try? await Task.sleep(nanoseconds: 15_000_000)
    }
    let voiceConfirmActionId = link.sent.last { $0.string("kind") == "confirm.request" }?.string("actionId") ?? ""
    expect(!voiceConfirmActionId.isEmpty, "Voice draft to Sam Patel presented Stage 2 confirm.request")
    link.clear()
    brain.capabilities.handle(
        kind: "input",
        message: [
            "kind": "input",
            "event": ["containerName": "message-retry", "selectedName": voiceConfirmActionId],
        ]
    )
    let retriedStage1 = link.sent.last { $0.string("kind") == "prompt.present" }
    expectEqual(retriedStage1?.string("question"), "What should I say to Sam Patel?",
                "2x tap retry on voice-initiated Stage 2 review card re-opens Stage 1 prompt.present for Sam Patel")
    expect(!brain.confirm.hasPending, "Retrying Stage 2 retires the old confirmation challenge")
    brain.prompts.cancel("test cleanup")
}

@MainActor
private func testGlassesTerminalHybridHudGraceWindowAndMenuSwitch() async {
    // 1. Workspace path basename sanitization (never leaks parent host paths)
    expectEqual(GlassesTerminal.workspaceBasename(from: "/Users/test/Developer/joatGlass/"), "joatGlass", "workspaceBasename strips trailing slash and parent dirs")
    expectEqual(GlassesTerminal.workspaceBasename(from: "~/Developer/my-very-long-microservice-repository-name"), "my-very-long-microservice-reposi", "workspaceBasename caps at 32 chars")
    expect(GlassesTerminal.workspaceBasename(from: "/") == nil, "workspaceBasename('/') is nil")
    expect(GlassesTerminal.workspaceBasename(from: "~") == nil, "workspaceBasename('~') is nil")
    expect(GlassesTerminal.workspaceBasename(from: "   ") == nil, "workspaceBasename('') is nil")

    let sessionCfg = URLSessionConfiguration.ephemeral
    sessionCfg.protocolClasses = [MockRelayURLProtocol.self]
    let mockSession = URLSession(configuration: sessionCfg)

    // Simulate real Mac `/terminal` timing: `POST /v1/config` (`send_instruction`) returns 200 OK
    // BEFORE `claudeBusy` flips to `true` on `/v1/state`!
    var claudeBusy = false
    var claudeMessages: [[String: String]] = [
        ["role": "user", "text": "Inspect HUD"],
        ["role": "assistant", "text": "⏺ Read(src/NativeTerminalSurface.ts)\nChecked layout."],
    ]
    var codexMessages: [[String: String]] = [
        ["role": "assistant", "text": "Codex ready for commands."],
    ]

    func makeState() -> [String: Any] {
        [
            "assistantSeat": "claude",
            "agents": [
                [
                    "name": "claude",
                    "provider": "claude",
                    "title": "Claude",
                    "installed": true,
                    "loggedIn": true,
                    "statusDetail": claudeBusy ? "⏺ Bash(pytest -q)" : "Ready",
                    "cwd": "/Users/tester/Developer/joatGlass/",
                    "currentModel": "claude-sonnet-4-6",
                    "modelOptions": ["claude-sonnet-4-6"],
                    "busy": claudeBusy,
                    "activeSessionTitle": "HUD overhaul",
                    "pendingApprovals": 0,
                    "recentMessages": claudeMessages,
                    "pendingApprovalItems": [],
                    "sessions": [["key": "s1", "label": "Earlier HUD audit"]],
                ],
                [
                    "name": "codex",
                    "provider": "codex",
                    "title": "Codex",
                    "installed": true,
                    "loggedIn": true,
                    "statusDetail": "Awaiting approval",
                    "cwd": "/Users/tester/Developer/joatGlass/",
                    "currentModel": "gpt-5.4",
                    "modelOptions": ["gpt-5.4"],
                    "busy": false,
                    "activeSessionTitle": "Verify connectors",
                    "pendingApprovals": 1,
                    "recentMessages": codexMessages,
                    "pendingApprovalItems": [["id": "a1", "kind": "bash", "summary": "npm test"]],
                    "sessions": [],
                ],
                [
                    "name": "antigravity",
                    "provider": "antigravity",
                    "title": "Antigravity",
                    "installed": true,
                    "loggedIn": true,
                    "statusDetail": "Ready",
                    "cwd": "/Users/tester/Developer/joatGlass/",
                    "currentModel": "gemini-3.5-pro",
                    "modelOptions": ["gemini-3.5-pro"],
                    "busy": false,
                    "pendingApprovals": 0,
                    "recentMessages": [],
                    "pendingApprovalItems": [],
                    "sessions": [],
                ],
            ],
        ]
    }

    MockRelayURLProtocol.install { req, body in
        let path = req.url?.path ?? ""
        if path.hasSuffix("/v1/state") {
            return .init(statusCode: 200, body: try! JSONSerialization.data(withJSONObject: makeState()))
        }
        if path.hasSuffix("/v1/config"), let action = body?["action"] as? String {
            if action == "new_session", (body?["provider"] as? String ?? body?["lane"] as? String) == "codex" {
                codexMessages = []
            }
            // Deliberately DO NOT set `claudeBusy = true` inside `send_instruction` 200 OK!
            var resp = makeState()
            resp["notice"] = "ok:\(action)"
            return .init(statusCode: 200, body: try! JSONSerialization.data(withJSONObject: resp))
        }
        return .init(statusCode: 200, body: Data("{}".utf8))
    }

    let cardSuite = "joat.test.termhybrid.\(UUID().uuidString)"
    let cardDefaults = UserDefaults(suiteName: cardSuite)!
    defer { cardDefaults.removePersistentDomain(forName: cardSuite) }

    let link = RecordingLink()
    let stt = Transcriber(kind: .dictation(words: ["JOAT"]), label: "test")
    let voice = Voice()
    voice.spokenReplies = false
    let macTerminal = MacTerminal(
        config: MacTerminal.Config(url: "https://mac-mini.example.ts.net/terminal", token: "term-tok"),
        session: mockSession
    )
    let brain = Brain(
        stt: stt,
        shadow: nil,
        voice: voice,
        macTerminal: macTerminal,
        cardDefaults: cardDefaults,
        linkOverride: link
    )
    brain.glassesTerminal.busyPollSeconds = 0.06
    brain.glassesTerminal.idlePollSeconds = 0.12
    link.clear()

    // 2. Level 1 & Level 2 `hud.list` frames carry `terminalCard` while keeping `items` intact
    brain.capabilities.open("Agent Terminal", requestId: "req-hybrid-1", anchorMs: nil)
    for _ in 0..<30 where link.sent.filter({ $0.string("kind") == "hud.list" }).count < 2 {
        try? await Task.sleep(nanoseconds: 20_000_000)
    }
    let fleetFrame = link.sent.last { $0.string("kind") == "hud.list" }
    let fleetCard = fleetFrame?.object("terminalCard")
    expectEqual(fleetCard?.string("mode"), "fleet", "Level 1 AGENT TERMINAL emits terminalCard.mode == 'fleet'")
    expect((fleetCard?.string("bright") ?? "").contains("MAC FLEET"), "Fleet terminalCard.bright names MAC FLEET")
    expectEqual(
        fleetFrame?["items"] as? [String],
        ["Claude Code · ready", "Codex · approval needed", "Antigravity · ready"],
        "Level 1 items remain unchanged alongside terminalCard"
    )

    link.clear()
    brain.glassesTerminal.handle(
        kind: "input",
        message: [
            "kind": "input",
            "event": [
                "containerName": "capdata",
                "selectedName": "AGENT TERMINAL",
                "selectedIndex": 0,
                "requestId": "req-hybrid-1",
                "traceId": "hud-hybrid-agent-0",
            ],
        ]
    )
    for _ in 0..<20 where !link.sent.contains(where: { $0.string("title") == "AGENT TERMINAL · CLAUDE" }) {
        try? await Task.sleep(nanoseconds: 15_000_000)
    }
    let sessFrame = link.sent.first { $0.string("title") == "AGENT TERMINAL · CLAUDE" }
    let sessCard = sessFrame?.object("terminalCard")
    expectEqual(sessCard?.string("mode"), "agent", "Level 2 AGENT TERMINAL · CLAUDE emits terminalCard.mode == 'agent'")
    expect((sessCard?.string("dim") ?? "").contains("joatGlass"), "Agent terminalCard.dim includes sanitized workspace basename")

    // 3. Open Level 3 (`Active · HUD overhaul`) and verify hybrid telemetry fields
    link.clear()
    brain.glassesTerminal.handle(
        kind: "input",
        message: [
            "kind": "input",
            "event": [
                "containerName": "capdata",
                "selectedName": "AGENT TERMINAL",
                "selectedIndex": 0,
                "requestId": "req-hybrid-1",
                "traceId": "hud-hybrid-live",
            ],
        ]
    )
    for _ in 0..<20 where !link.sent.contains(where: { $0.string("kind") == "agent_terminal.view" }) {
        try? await Task.sleep(nanoseconds: 15_000_000)
    }
    let liveView = link.sent.last { $0.string("kind") == "agent_terminal.view" }?.object("terminal")
    expectEqual(liveView?.string("workspace"), "joatGlass", "agent_terminal.view emits sanitized workspace == 'joatGlass'")
    expectEqual(liveView?.bool("supportsSessionMenu"), true, "agent_terminal.view emits supportsSessionMenu == true")
    expect((liveView?.int("toolCount") ?? 0) >= 1, "agent_terminal.view counts ⏺ tool call in retained messages")
    let lanesDetail = liveView?["lanesDetail"] as? [[String: Any]] ?? []
    expectEqual(lanesDetail.count, 3, "agent_terminal.view emits 3 lanesDetail items")

    // 4. Optimistic running grace window: `send_instruction` 200 OK arrives BEFORE `claudeBusy` turns true!
    link.clear()
    MockRelayURLProtocol.clearRequests()
    brain.glassesTerminal.handle(
        kind: "terminal.action",
        message: ["kind": "terminal.action", "action": "begin_terminal_input"]
    )
    for _ in 0..<20 where !link.sent.contains(where: { $0.string("kind") == "prompt.present" }) {
        try? await Task.sleep(nanoseconds: 15_000_000)
    }
    let pid = link.sent.last { $0.string("kind") == "prompt.present" }?.string("promptId") ?? ""
    _ = brain.prompts.heard("Run pytest suite", spokeUntil: Date())
    brain.prompts.handle(
        kind: "input",
        message: ["kind": "input", "event": ["containerName": "prompt-commit", "selectedName": pid]]
    )
    for _ in 0..<30 where !MockRelayURLProtocol.recordedRequests().contains(where: {
        ($0.body?["action"] as? String) == "send_instruction"
    }) {
        try? await Task.sleep(nanoseconds: 20_000_000)
    }
    // Wait past `send_instruction` 200 OK processing while `claudeBusy` is STILL false!
    try? await Task.sleep(nanoseconds: 100_000_000)
    let viewsAfterDispatch = link.sent.compactMap { $0.string("kind") == "agent_terminal.view" ? $0.object("terminal") : nil }
    expect(!viewsAfterDispatch.isEmpty, "Emitted agent_terminal.view on spoken instruction")
    expect(
        viewsAfterDispatch.allSatisfy { $0.string("state") == "running" },
        "All agent_terminal.view frames stay in state=='running' during grace window (never snapping prematurely to 'ready')"
    )

    // Now Mac flips `claudeBusy = true` -> then finishes with assistant reply (`claudeBusy = false`) -> settles to `ready`!
    claudeBusy = true
    claudeMessages.append(["role": "user", "text": "Run pytest suite"])
    try? await Task.sleep(nanoseconds: 120_000_000)
    link.clear()
    claudeBusy = false
    claudeMessages.append(["role": "assistant", "text": "All tests green."])
    for _ in 0..<30 where !link.sent.contains(where: { $0.string("kind") == "agent_terminal.view" }) {
        try? await Task.sleep(nanoseconds: 20_000_000)
    }
    let finishedView = link.sent.last { $0.string("kind") == "agent_terminal.view" }?.object("terminal")
    expectEqual(finishedView?.string("state"), "ready", "Settled cleanly to ready once Mac agent finished")
    expectEqual(finishedView?.int("toolCount"), 0, "Turn 2 with zero tools reports toolCount == 0 instead of summing turn 1 history")

    // 5. In-place tap-and-hold `terminal-switch-codex` + `terminal-new-session` preserving openingSelectionId!
    link.clear()
    MockRelayURLProtocol.clearRequests()
    brain.glassesTerminal.handle(
        kind: "input",
        message: [
            "kind": "input",
            "event": [
                "containerName": "capability-lifecycle",
                "selectedName": "terminal-switch-codex",
                "requestId": "req-hybrid-1",
            ],
        ]
    )
    for _ in 0..<20 where !link.sent.contains(where: { $0.string("kind") == "agent_terminal.view" }) {
        try? await Task.sleep(nanoseconds: 15_000_000)
    }
    let switchedView = link.sent.last { $0.string("kind") == "agent_terminal.view" }?.object("terminal")
    expectEqual(switchedView?.string("focus"), "codex · ready", "terminal-switch-codex switched focus in place to 'codex · ready'")
    expectEqual(switchedView?.string("openingSelectionId"), "hud-hybrid-live", "terminal-switch-codex preserved openingSelectionId so CapabilityMenu.ts accepts frame")

    link.clear()
    MockRelayURLProtocol.clearRequests()
    brain.glassesTerminal.handle(
        kind: "input",
        message: [
            "kind": "input",
            "event": [
                "containerName": "capability-lifecycle",
                "selectedName": "terminal-new-session",
                "requestId": "req-hybrid-1",
            ],
        ]
    )
    for _ in 0..<25 where !MockRelayURLProtocol.recordedRequests().contains(where: {
        ($0.body?["action"] as? String) == "new_session"
    }) {
        try? await Task.sleep(nanoseconds: 20_000_000)
    }
    expect(
        MockRelayURLProtocol.recordedRequests().contains { ($0.body?["action"] as? String) == "new_session" },
        "terminal-new-session POSTed action='new_session'"
    )
    for _ in 0..<20 where !link.sent.contains(where: { $0.string("kind") == "agent_terminal.view" }) {
        try? await Task.sleep(nanoseconds: 15_000_000)
    }
    let freshCodexView = link.sent.last { $0.string("kind") == "agent_terminal.view" }?.object("terminal")
    expectEqual((freshCodexView?["messages"] as? [[String: String]] ?? []).count, 0, "terminal-new-session cleared Codex session messages in place")
    expect(
        freshCodexView?.string("conversationId") != switchedView?.string("conversationId"),
        "terminal-new-session rotates conversationId (\(freshCodexView?.string("conversationId") ?? "") vs \(switchedView?.string("conversationId") ?? ""))"
    )
    brain.capabilities.openHome()
}

func runEntry() {
    let sema = DispatchSemaphore(value: 0)
    Task { @MainActor in
        await testCardsPersistenceDedupTimestampsAndOrdering()
        await testPromptsMultiClauseFenceAndMessagesSync()
        await testGlassesTerminalThreeLevelsGesturesAndActivity()
        await testGlassesTerminalHybridHudGraceWindowAndMenuSwitch()
        await testNotesCloseOnlySummaryAllNoteTypesAndCuesOff()
        await testReplyListeningSettleEarlyTapRetryAndThinkingState()
        await testNotificationAndMessageReadSyncAcrossGlassesThreadsMailAndMac()
        await testQuickNotesGlassesAppendResumeDiscardUndoAndTools()
        await testRemindersOverhaulSyncSnoozePagingRecurringUndatedAndTools()
        await testGlassesRemindersNativeSpeedConfigSelectiveQuickNotePickerAndContextTime()
        await testMessagesGroupVsDirectIsolationAndAmbiguousContactPicker()
        print("PASS: all \(passedAssertions) phone-brain surfaces, notifications, and multi-clause prompt assertions succeeded.")
        sema.signal()
    }
    while sema.wait(timeout: .now()) == .timedOut {
        RunLoop.main.run(until: Date().addingTimeInterval(0.01))
    }
}
#endif

runEntry()
