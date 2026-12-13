// Live-Seam Verification Harness for EnterpriseGlassesLink -> EvenHub Wire Stream.
//
// Compiles the REAL apps/ios-companion/Sources/*.swift modules and drives the real
// EnterpriseG2SessionManager + EnterpriseGlassesLink + GlassWorkspacePresenter +
// G2CommandScheduler through a complete 29-checkpoint interactive user journey via
// a seam G2NativeSDKProtocol, dumping EVERY emitted wire command, BMP4 tile,
// uplink event, and G2FirmwareText pretext parity probe to JSON.
//
// Usage:
//   DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer xcrun swift \
//     tests/ios/run_enterprise_live_seam.swift <output-trace.json>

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
                if state == "Booted", !udid.isEmpty { return udid }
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
    guard CommandLine.arguments.count >= 2 else {
        fputs("Usage: run_enterprise_live_seam.swift <output-trace.json>\n", stderr)
        exit(2)
    }
    let outPath = CommandLine.arguments[1]
    let harnessFile = URL(fileURLWithPath: #filePath)
    let repoRoot = harnessFile
        .deletingLastPathComponent()
        .deletingLastPathComponent()
        .deletingLastPathComponent()
    let sourcesDir = repoRoot.appendingPathComponent("apps/ios-companion/Sources")

    let tempDir = FileManager.default.temporaryDirectory
        .appendingPathComponent("joat_live_seam_\(ProcessInfo.processInfo.processIdentifier)")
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
        at: sourcesDir, includingPropertiesForKeys: nil
    ) else {
        fputs("Failed to list Sources at \(sourcesDir.path)\n", stderr)
        exit(1)
    }

    var swiftInputs: [String] = []
    for url in entries.sorted(by: { $0.lastPathComponent < $1.lastPathComponent })
    where url.pathExtension == "swift" {
        if url.lastPathComponent == "JOATBrainApp.swift" {
            let raw = (try? String(contentsOf: url, encoding: .utf8)) ?? ""
            let stripped = raw.replacingOccurrences(of: "\n@main\n", with: "\n// @main\n")
            let staged = tempDir.appendingPathComponent("JOATBrainApp_NoMain.swift")
            try? stripped.write(to: staged, atomically: true, encoding: .utf8)
            swiftInputs.append(staged.path)
        } else {
            swiftInputs.append(url.path)
        }
    }

    let mainSwift = tempDir.appendingPathComponent("main.swift")
    let outBinary = tempDir.appendingPathComponent("live_seam_runner")
    try? FileManager.default.copyItem(at: harnessFile, to: mainSwift)

    let compile = Process()
    compile.executableURL = URL(fileURLWithPath: "/usr/bin/xcrun")
    compile.arguments = [
        "--sdk", "iphonesimulator",
        "swiftc",
        "-j", "8",
        "-target", "arm64-apple-ios26.0-simulator",
        "-swift-version", "5",
        "-suppress-warnings",
        "-DDEBUG",
        "-DJOAT_COMPILED_WITH_SOURCES",
    ] + swiftInputs + [mainSwift.path, "-o", outBinary.path]
    compile.environment = env
    try? compile.run()
    compile.waitUntilExit()
    if compile.terminationStatus != 0 { exit(compile.terminationStatus) }

    let sim = Process()
    sim.executableURL = URL(fileURLWithPath: "/usr/bin/xcrun")
    sim.arguments = ["simctl", "spawn", resolveSimulatorUDID(env: env), outBinary.path, outPath]
    sim.environment = env
    try? sim.run()
    sim.waitUntilExit()
    exit(sim.terminationStatus)
}

runEntry()

#else

private func jsonSafe(_ value: Any) -> Any {
    if let d = value as? Data {
        return ["__bmp4_base64__": d.base64EncodedString(), "byteCount": d.count]
    }
    if let dict = value as? [String: Any] {
        var out: [String: Any] = [:]
        for (k, v) in dict { out[k] = jsonSafe(v) }
        return out
    }
    if let arr = value as? [Any] {
        return arr.map { jsonSafe($0) }
    }
    if value is String || value is Int || value is Double || value is Bool || value is NSNumber {
        return value
    }
    return String(describing: value)
}

@MainActor
private final class LiveSeamG2SDK: G2NativeSDKProtocol {
    var onEvent: ((EnterpriseConnectionEvent) -> Void)?
    var onBusinessEvent: ((EnterpriseBusinessFrameEvent) -> Void)?
    var onEvenHubEvent: ((EnterpriseHubEvent) -> Void)?
    var onOtaEvent: ((EnterpriseOtaProgressEvent) -> Void)?

    struct RecordedCommand {
        let index: Int
        let checkpoint: String
        let name: String
        let parameters: [String: Any]
    }

    var currentCheckpoint = "boot"
    var commands: [RecordedCommand] = []

    // Live virtual G2 display state tracking every emitted command faithfully
    var activeTexts: [Int: [String: Any]] = [:]
    var activeLists: [Int: [String: Any]] = [:]
    var activeImages: [Int: [String: Any]] = [:]
    var activeImageBMP4Base64: [Int: String] = [:]
    var activeMenu: [String: Any]?

    func updateLicensesData(_ jsonData: Data) throws {}
    func scan() {}
    func stopScan() {}
    func connectG2(serialNumber: String, leftEndpoint: UUID?, rightEndpoint: UUID?) {}
    func disconnect() {}
    func syncTime(completion: @escaping (Result<Void, Error>) -> Void) {
        completion(.success(()))
    }

    func executeEvenHubCommand(
        name: String,
        parameters: [String: Any],
        completion: @escaping (Result<[String: Any], EnterpriseCommandError>) -> Void
    ) {
        let idx = commands.count
        commands.append(RecordedCommand(index: idx, checkpoint: currentCheckpoint, name: name, parameters: parameters))

        if name == "createPage" || name == "rebuildPage" {
            activeTexts.removeAll()
            activeLists.removeAll()
            activeImages.removeAll()
            activeImageBMP4Base64.removeAll()
            activeMenu = parameters["menu"] as? [String: Any]
            for t in (parameters["textObjects"] as? [[String: Any]] ?? []) {
                if let cid = t["containerId"] as? Int { activeTexts[cid] = t }
            }
            for l in (parameters["listObjects"] as? [[String: Any]] ?? []) {
                if let cid = l["containerId"] as? Int { activeLists[cid] = l }
            }
            for im in (parameters["imageObjects"] as? [[String: Any]] ?? []) {
                if let cid = im["containerId"] as? Int { activeImages[cid] = im }
            }
        } else if name == "updateText", let cid = parameters["containerId"] as? Int {
            if var existing = activeTexts[cid] {
                if let c = parameters["content"] as? String { existing["content"] = c }
                if let tc = parameters["textColor"] as? Int { existing["textColor"] = tc }
                activeTexts[cid] = existing
            }
        } else if name == "updateImage", let cid = parameters["containerId"] as? Int {
            if let data = parameters["data"] as? Data {
                activeImageBMP4Base64[cid] = data.base64EncodedString()
            }
        }
        completion(.success(["ok": true]))
    }

    func sendBusinessCommand(
        side: EnterpriseTempleSide,
        serviceRaw: UInt8,
        payload: Data,
        completion: @escaping (Result<Data, Error>) -> Void
    ) {
        completion(.success(Data()))
    }

    func startOta(firmware: Data, targetVersion: String) throws -> Int64 { 1 }
    func cancelOta(operationId: Int64) {}

    func snapshotActivePageJSON() -> [String: Any] {
        let texts = activeTexts.keys.sorted().compactMap { activeTexts[$0] }.map { jsonSafe($0) }
        let lists = activeLists.keys.sorted().compactMap { activeLists[$0] }.map { jsonSafe($0) }
        let images = activeImages.keys.sorted().compactMap { cid -> [String: Any]? in
            guard var obj = activeImages[cid] else { return nil }
            if let b64 = activeImageBMP4Base64[cid] {
                obj["bmp4Base64"] = b64
            }
            return jsonSafe(obj) as? [String: Any]
        }
        var out: [String: Any] = [
            "textObjects": texts,
            "listObjects": lists,
            "imageObjects": images,
        ]
        if let m = activeMenu { out["menu"] = jsonSafe(m) }
        return out
    }
}

private func waitAsync(_ seconds: TimeInterval = 0.04) async {
    try? await Task.sleep(nanoseconds: UInt64(max(0.01, seconds) * 1_000_000_000))
}

private func buildPretextProbes() -> [[String: Any]] {
    let baseStrings: [String] = [
        // Alphabet & wide ASCII
        "ABCDEFGHIJKLMNOPQRSTUVWXYZ",
        "abcdefghijklmnopqrstuvwxyz",
        "0123456789",
        "WWWWWWWWWWWWWWWWWWWW",
        "MMMMMMMMMMMMMMMMMMMM",
        "iiiiiiiiiiiiiiiiiiii",
        "llllllllllllllllllll",
        // Positive kerning triggers (' (', ' 0', ' B', ' C', ' D', ' E', ' F', ' G', ' H', ' K')
        "A (1) B (2) C (3) D (4) E (5) F (6) G (7) H (8) K (9) 0",
        "B 0 C 3 D 5 E 6 F 8 G 9 H (K) B 0 C 3 D 5",
        "tap: open · swipe: tabs · “JOAT …”",
        "● Pomo ○ Timer ○ Watch",
        "○ Pomo ● Timer ○ Watch",
        "○ Pomo ○ Timer ● Watch",
        "━━━━━━━━━━━━",
        "────────────",
        "━━━━━━━━━━━━━━",
        "■ □",
        "■ ■ □",
        "[APPROVAL REQUIRED]",
        "READY · 25M FOCUS",
        "STOPWATCH · RUNNING",
        "COUNTDOWN · RUNNING",
        "FOCUS · 2 OF 4",
        "Alex Rivera: Gate changed from B14 to C22 — boarding starts in 12 minutes.",
        "Sarah Chen: Quarterly design review moved to 3:30 PM in Conference Room B.",
        "DevOps: Build #4821 succeeded on main (0 failures, 109 checks passed).",
        "FINANCIAL TIMES",
        "NOTIFICATION",
        "LAST QUERY",
        "QUICKNOTES · NEW NOTE",
        "What do you want to say to Alex Rivera?",
        "tap: review · 2x tap: cancel",
        "tap: confirm · 2x tap: retry",
        "Turn slight right onto West Michigan Avenue Boulevard",
        // Non-ASCII symbols, currency, accents, punctuation
        "Price: €1,250.00 / £980.50 — © 2026 JOAT™",
        "Café résumé naïve jalapeño über Ångström",
        "→ Left ← Right ↑ Up ↓ Down · 50% ± 2° ∞",
        "UnbreakableTokenSuperLongIdentifierWithoutAnySpacesAtAll1234567890XYZ",
        "https://publish.joatlabs.dev/mcp/v2/connectors/enterprise-glasses-telemetry",
        // Hanging-indent & multi-sentence paragraphs
        "JOAT: You have 3 meetings today: Standup at 10:00 AM, Design Review at 1:30 PM, and Dentist at 4:00 PM.",
        "You: Can you draft a quick reply to Alex saying I am walking over to Gate C22 right now?",
        "12:45 PM · 1.4 mi · 18 min",
        "SPD 3 mph LEFT 0.8 mi · 11 min ETA 2:14 PM",
        "[Claude]  Codex  Antigravity",
        "claude (main) · 2 running · 1 approval",
    ]
    var probes: [[String: Any]] = []
    let widths = [92, 188, 196, 236, 240, 318, 458, 464, 524, 540]
    for (idx, s) in baseStrings.enumerated() {
        let wrapW = widths[idx % widths.count]
        let fitW = widths[(idx + 3) % widths.count]
        probes.append([
            "text": s,
            "swiftWidth": G2FirmwareText.width(s),
            "wrapWidth": wrapW,
            "swiftWrappedLines": G2FirmwareText.wrapWords(s, maxWidth: wrapW).count,
            "fitWidth": fitW,
            "fittedOneLine": G2FirmwareText.fitOneLine(s, maxWidth: fitW),
        ])
    }
    // Add 75 deterministic random ASCII + symbol combinations
    var state: UInt64 = 0x5EED_CAFE_1234_ABCD
    func nextRand() -> UInt64 {
        state = state &* 6364136223846793005 &+ 1442695040888963407
        return state
    }
    let words = [
        "Meeting", "Gate", "B14", "C22", "(Urgent)", "08:30", "12:45", "Budget",
        "WWWW", "MMMM", "Cloudflare", "Enterprise", "QuickNotes", "Pomodoro",
        "€450", "£99", "—", "·", "→", "●", "○", "■", "□", "Schedule", "Review",
        "Conference", "Building", "Avenue", "Boulevard", "Approval", "Confirm",
    ]
    for i in 0..<75 {
        let count = Int(nextRand() % 8) + 2
        var parts: [String] = []
        for _ in 0..<count {
            parts.append(words[Int(nextRand() % UInt64(words.count))])
        }
        let s = parts.joined(separator: " ")
        let wrapW = widths[i % widths.count]
        let fitW = widths[(i + 5) % widths.count]
        probes.append([
            "text": s,
            "swiftWidth": G2FirmwareText.width(s),
            "wrapWidth": wrapW,
            "swiftWrappedLines": G2FirmwareText.wrapWords(s, maxWidth: wrapW).count,
            "fitWidth": fitW,
            "fittedOneLine": G2FirmwareText.fitOneLine(s, maxWidth: fitW),
        ])
    }
    return probes
}

@MainActor
private func runLiveSeamJourney(outPath: String) async {
    let sig64 = Data(repeating: 0xEF, count: 64).base64EncodedString()
    let licenseJSON = """
    {"format":"enterprise-sdk-license-v1","app_id":"com.joat.brain","licenses":[{"sn":"G2SN0012345678","signature":"\(sig64)"}]}
    """.data(using: .utf8)!

    let tmpDir = FileManager.default.temporaryDirectory
        .appendingPathComponent("joat_seam_lic_\(ProcessInfo.processInfo.processIdentifier)")
    try? FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: tmpDir) }

    let store = EnterpriseLicenseStore(documentsDirectory: tmpDir, bundle: .main)
    _ = try? store.saveImportedLicense(jsonData: licenseJSON)

    let sdk = LiveSeamG2SDK()
    let session = EnterpriseG2SessionManager(
        licenseStore: store,
        settings: .shared,
        sdkFactory: { _, _, _, onEv, onBiz, onHub, onOta in
            sdk.onEvent = onEv
            sdk.onBusinessEvent = onBiz
            sdk.onEvenHubEvent = onHub
            sdk.onOtaEvent = onOta
            return sdk
        }
    )
    session.bootIfPossible()
    let link = EnterpriseGlassesLink(session: session)

    var uplinks: [[String: Any]] = []
    link.onUplink = { kind, obj, _ in
        uplinks.append(["kind": kind, "payload": jsonSafe(obj)])
    }

    // Bring dual temples ready
    let leftID = UUID()
    let rightID = UUID()
    for (side, ep): (EnterpriseTempleSide?, UUID?) in [(.left, leftID), (.right, rightID), (nil, nil)] {
        sdk.onEvent?(EnterpriseConnectionEvent(
            namespace: EnterpriseG2SessionManager.namespace,
            serialNumber: "G2SN0012345678",
            side: side, endpointID: ep,
            sessionGeneration: 1, attemptGeneration: 1,
            phase: .ready, failure: nil
        ))
    }
    await waitAsync(0.22)

    var hb: UInt32 = 1
    func sendHubGesture(_ event: String, details: [String: Any] = [:]) {
        hb += 1
        sdk.onEvenHubEvent?(EnterpriseHubEvent(
            namespace: EnterpriseG2SessionManager.namespace,
            serialNumber: "G2SN0012345678",
            endpointID: leftID, side: "left",
            sessionGeneration: 1, attemptGeneration: 1,
            operation: UInt64(hb), phase: "active", event: event,
            failure: nil, heartbeatCount: hb, details: details
        ))
    }

    func sendDownlink(_ kind: String, _ payload: [String: Any] = [:]) {
        var frame = payload
        frame["kind"] = kind
        link.send(frame)
    }

    var checkpoints: [[String: Any]] = []
    var lastCmdMark = 0

    func captureCheckpoint(_ name: String) async {
        await waitAsync(0.22)
        let slice = sdk.commands[lastCmdMark..<sdk.commands.count]
        let deltaRebuild = slice.filter { $0.name == "rebuildPage" || $0.name == "createPage" }.count
        let deltaText = slice.filter { $0.name == "updateText" }.count
        let deltaImage = slice.filter { $0.name == "updateImage" }.count
        lastCmdMark = sdk.commands.count

        let names = Set(sdk.activeTexts.values.compactMap { $0["containerName"] as? String })
        let genText = (sdk.activeTexts[15]?["content"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let stateInfo: [String: Any] = [
            "modalActive": link.presenter.modalActive,
            "hasActiveNotificationPopup": names.contains("note-frame"),
            "activeConversationOverlay": names.contains("conversation") && !link.presenter.modalActive && genText != "tap: review · 2x tap: cancel",
            "hasActivePrompt": names.contains("conversation") && genText == "tap: review · 2x tap: cancel",
            "hasActiveConfirm": link.presenter.modalActive,
        ]
        checkpoints.append([
            "name": name,
            "commandIndexEnd": sdk.commands.count - 1,
            "deltaRebuildCommands": deltaRebuild,
            "deltaTextCommands": deltaText,
            "deltaImageCommands": deltaImage,
            "state": stateInfo,
            "page": sdk.snapshotActivePageJSON(),
        ])
    }

    // -------------------------------------------------------------------------
    // Populate realistic + adversarial wide-glyph Home data
    // -------------------------------------------------------------------------
    let nowMs = Date().timeIntervalSince1970 * 1000.0
    let notifCards: [[String: Any]] = [
        [
            "id": "notif-1", "app": "Messages", "sender": "Alex Rivera",
            "body": "Gate changed from B14 to C22.", "at": nowMs - 10_000,
        ],
        [
            "id": "notif-2", "app": "Mail", "sender": "Sarah Chen",
            "body": "Quarterly design review moved to 3:30 PM in Conference Room B. Please bring updated prototype notes.",
            "at": nowMs - 420_000,
        ],
        [
            "id": "notif-3", "app": "Slack", "sender": "DevOps",
            "body": "Build #4821 succeeded on main with zero warnings.", "at": nowMs - 3_700_000,
        ],
    ]
    let plannerRows = [
        "[10:00 AM] WWWWWW Quarterly Architecture Review — Boardroom 4B",
        "[11:30 AM] Sync with hardware team on Even G2 BLE throughput",
        "[1:00 PM] Lunch with Maya at West Loop Market",
        "[2:30 PM] Review iOS TestFlight crash logs and metrics",
        "[4:00 PM] Dentist appointment on North Michigan Avenue",
        "[5:30 PM] Pick up prescription at Walgreens pharmacy",
        "[7:00 PM] Call Mom about weekend dinner plans",
    ]
    let newsRows = [
        "[FINANCIAL TIMES] Central banks weigh steady rates amid broad manufacturing rebound",
        "[BLOOMBERG] Wearable optics makers race toward sub-50g waveguide frames",
        "[REUTERS] Global semiconductor demand surges on edge AI inference devices",
        "[VERGE] Swift 6 concurrency diagnostics tighten actor isolation defaults",
        "[BBC] High-speed rail upgrades approved across three northern corridors",
        "[AP] Researchers demonstrate room-temperature photonic interconnect chip",
        "[WSJ] Enterprise AR hardware adoption doubles across logistics teams",
    ]
    let pomoDict: [String: Any] = [
        "mode": "pomodoro",
        "phase": "focus",
        "running": true,
        "lengthMs": 25 * 60_000,
        "remainingMs": 18 * 60_000,
        "completed": 1,
        "blocksPerSet": 4,
    ]
    let qnRows = [
        "[10m] Architecture sync: move BLE scheduler retry to jittered backoff",
        "[2h] Product brainstorm: unified Conversa + QuickNotes capture pipeline",
        "[1d] Grocery list: avocados, oat milk, espresso beans, sourdough",
    ]

    sdk.currentCheckpoint = "01_home_notifications"
    sendDownlink("hud.ambient", ["temperature": "72°", "condition": "Clear", "unread": 3])
    sendDownlink("hud.notifications", ["cards": notifCards])
    sendDownlink("hud.panel", ["tab": "planner", "rows": plannerRows])
    sendDownlink("hud.panel", ["tab": "news", "rows": newsRows])
    sendDownlink("hud.panel", ["tab": "pomodoro", "pomodoro": pomoDict, "rows": ["Pause focus", "Reset", "Switch to Timer", "Switch to Watch"]])
    sendDownlink("hud.panel", ["tab": "quicknotes", "rows": qnRows])
    await captureCheckpoint("01_home_notifications")

    // Real live swipe through ALL 5 Home tabs (must emit 0 updateImage & 0 rebuildPage!)
    sdk.currentCheckpoint = "02_home_reminders"
    sendHubGesture("scrollDown")
    await captureCheckpoint("02_home_reminders")

    sdk.currentCheckpoint = "03_home_news"
    sendHubGesture("scrollDown")
    await captureCheckpoint("03_home_news")

    sdk.currentCheckpoint = "04_home_pomodoro"
    sendHubGesture("scrollDown")
    await captureCheckpoint("04_home_pomodoro")

    sdk.currentCheckpoint = "05_home_quicknotes"
    sendHubGesture("scrollDown")
    await captureCheckpoint("05_home_quicknotes")

    // Idempotency check: duplicate downlinks must emit ZERO redundant BLE writes!
    sdk.currentCheckpoint = "06_home_idempotency"
    sendDownlink("hud.ambient", ["temperature": "72°", "condition": "Clear", "unread": 3])
    sendDownlink("hud.notifications", ["cards": notifCards])
    sendDownlink("hud.panel", ["tab": "planner", "rows": plannerRows])
    sendDownlink("hud.panel", ["tab": "news", "rows": newsRows])
    sendDownlink("hud.panel", ["tab": "quicknotes", "rows": qnRows])
    await captureCheckpoint("06_home_idempotency")

    // Swipe back to Notifications tab (index 0) and tap to browse floating NotificationCard!
    sdk.currentCheckpoint = "07_notif_browse_1_of_3"
    sendHubGesture("scrollDown") // wraps 4 -> 0 (Notifications)
    await waitAsync(0.04)
    sendHubGesture("click") // browseNotifications()
    await captureCheckpoint("07_notif_browse_1_of_3")

    // Tap NotificationCard to step 1/3 -> next unread (1/2)
    sdk.currentCheckpoint = "08_notif_browse_2_of_2"
    sendHubGesture("click")
    await captureCheckpoint("08_notif_browse_2_of_2")

    // Double-tap NotificationCard -> dismiss all & restore Home
    sendHubGesture("doubleClick")
    await waitAsync(0.04)

    // Reminders list WITHOUT reminderCard (`Reminders.swift` `REMINDERS · 3 OPEN` -> full-width list, NO empty card!)
    sdk.currentCheckpoint = "09a_reminders_list_no_card"
    sendDownlink("hud.list", [
        "title": "REMINDERS · 3 OPEN",
        "requestId": "req-rem-open",
        "hint": "tap: actions · left x2: home",
        "selectable": true,
        "items": [
            "[10:00 AM] Architecture Review with Hardware Team",
            "[2:30 PM] Review iOS TestFlight crash logs",
            "[5:30 PM] Pick up prescription at Walgreens",
        ],
    ])
    await captureCheckpoint("09a_reminders_list_no_card")

    // Reminders detail (`REMINDERS · DETAIL` sends non-empty items -> MUST render 16px-inset text page!)
    sdk.currentCheckpoint = "09b_reminders_detail"
    sendDownlink("hud.list", [
        "title": "REMINDERS · DETAIL",
        "requestId": "req-rem-detail",
        "hint": "left x2: back",
        "selectable": false,
        "items": [
            "Architecture Review with Hardware Team",
            "Due: Today at 10:00 AM",
            "List: Engineering",
            "Notes: Review Even G2 Enterprise BLE packet timing and golden parity suite.",
        ],
    ])
    await captureCheckpoint("09b_reminders_detail")

    // Reminders productivity.view (due -> inset: false text page; saved -> 5s receipt overlay)
    sdk.currentCheckpoint = "09c_reminders_productivity_due"
    sendDownlink("productivity.view", [
        "productivity": [
            "domain": "reminders",
            "phase": "due",
            "title": "Architecture Review",
            "primary": "Due now in Boardroom 4B",
            "secondary": "Hardware & firmware teams",
            "reminderDueId": "due-1",
            "reminderDueAttemptId": "att-1",
            "reminderDueGeneration": 1,
        ],
    ])
    await captureCheckpoint("09c_reminders_productivity_due")

    // Reminders split card (with long reminder row titles testing 236px half-width list limit!)
    sdk.currentCheckpoint = "09_reminders_split"
    sendDownlink("hud.list", [
        "title": "REMINDERS",
        "requestId": "req-rem-1",
        "hint": "tap: done · 2x tap: home",
        "reminderCard": [
            "title": "Architecture Review with Hardware Team",
            "dueUnixMs": nowMs + 45 * 60_000,
            "allDay": false,
            "late": 1, "today": 3, "tomorrow": 2, "later": 4, "undated": 1,
        ],
        "items": [
            "Call Alex about Gate C22 boarding confirmation before departure",
            "Submit Enterprise SDK license validation metrics to engineering",
            "Pick up espresso beans and sourdough bread on West Madison Street",
            "Review Q4 budget spreadsheet with Sarah Chen",
            "Book return flight to Chicago",
        ],
    ])
    await captureCheckpoint("09_reminders_split")

    // Reminders productivity.view saved receipt over Reminders split card
    sdk.currentCheckpoint = "09d_reminders_productivity_saved"
    sendDownlink("productivity.view", [
        "productivity": [
            "domain": "reminders",
            "phase": "saved",
            "title": "Pick up espresso beans",
            "primary": "Saved for 5:30 PM",
            "secondary": "",
        ],
    ])
    await captureCheckpoint("09d_reminders_productivity_saved")
    sendHubGesture("click") // dismiss receipt -> restores Reminders split
    await waitAsync(0.04)

    // Spontaneous NotificationCard over active Reminders split card!
    sdk.currentCheckpoint = "10_notif_over_reminders"
    sendDownlink("hud.text", [
        "containerId": 2,
        "contentKind": "notification",
        "traceId": "spont-rem-1",
        "text": "Maya Lin · Messages\nWe got a table near the window whenever you get here.",
    ])
    await captureCheckpoint("10_notif_over_reminders")
    sendHubGesture("doubleClick")
    await waitAsync(0.04)

    // -------------------------------------------------------------------------
    // Navigation: FULL flow with REAL Navigation.swift & NavigationMaps.swift payloads!
    // -------------------------------------------------------------------------
    sdk.currentCheckpoint = "11a_nav_saved_places"
    sendDownlink("hud.list", [
        "title": "NAVIGATION",
        "requestId": "nav-list-1",
        "selectable": true,
        "hint": "tap: choose · left x2: back",
        "items": [
            "Home · 1234 W Madison St",
            "Corner Bakery · 2301 N Lincoln Ave",
            "Office · 200 E Randolph St",
        ],
    ])
    await captureCheckpoint("11a_nav_saved_places")

    sdk.currentCheckpoint = "11b_nav_destination"
    sendDownlink("navigation.view", [
        "sessionId": "nav-seam-1",
        "requestId": "nav-req-dest",
        "generation": 1,
        "navigation": [
            "view": "destination",
            "primary": "Corner Bakery",
            "secondary": "2301 N Lincoln Ave, Chicago",
            "hint": "tap / say confirm · swipe: retry",
            "interaction": "stationary",
            "options": [],
            "selectedIndex": 0,
        ],
    ])
    await captureCheckpoint("11b_nav_destination")

    sdk.currentCheckpoint = "11c_nav_repair"
    sendDownlink("navigation.view", [
        "sessionId": "nav-seam-1",
        "requestId": "nav-req-repair",
        "generation": 2,
        "navigation": [
            "view": "repair",
            "primary": "Which Corner Bakery?",
            "secondary": "We heard “Corner Bakery.”",
            "hint": "swipe: choose · tap: confirm · say first",
            "interaction": "stationary",
            "options": [
                "2301 N Lincoln Ave · 0.8 mi",
                "W Chicago Ave · 3.0 mi",
                "None of these · retry",
            ],
            "choiceIds": ["place-lincoln", "place-chicago", "retry"],
            "selectedIndex": 0,
        ],
    ])
    await captureCheckpoint("11c_nav_repair")

    // Verify swipeDown moves inline '▶ ' cursor on repair text page in place!
    sdk.currentCheckpoint = "11c2_nav_repair_cursor_moved"
    sendHubGesture("scrollDown")
    await captureCheckpoint("11c2_nav_repair_cursor_moved")

    sdk.currentCheckpoint = "11d_nav_mode"
    sendDownlink("navigation.view", [
        "sessionId": "nav-seam-1",
        "requestId": "nav-req-mode",
        "generation": 3,
        "navigation": [
            "view": "mode",
            "primary": "Choose travel mode",
            "secondary": "Corner Bakery · 0.8 mi",
            "hint": "swipe: choose · tap: continue",
            "interaction": "stationary",
            "options": ["Walk · 18 min", "Cycle · 7 min", "Drive · 4 min"],
            "choiceIds": ["walking", "cycling", "driving"],
            "selectedIndex": 0,
        ],
    ])
    await captureCheckpoint("11d_nav_mode")

    sdk.currentCheckpoint = "11e_nav_preview"
    sendDownlink("navigation.view", [
        "sessionId": "nav-seam-1",
        "requestId": "nav-req-preview",
        "generation": 4,
        "navigation": [
            "view": "preview",
            "primary": "Corner Bakery",
            "secondary": "0.8 mi · 18 min · via Lincoln Ave",
            "hint": "tap: start · up: mode · down: place",
            "interaction": "stationary",
            "options": [],
            "selectedIndex": 0,
            "mode": "walking",
            "maneuver": "depart",
            "remainingDistanceM": 1_240.0,
            "etaMinutes": 18.0,
            "progress": 0.0,
        ],
    ])
    await captureCheckpoint("11e_nav_preview")

    // REAL NavigationMaps.swift `navigation.route` wire schema:
    // `latitude`/`longitude`, `steps[].id`/`distanceAlongRouteM`, NO `totalDistanceM`!
    sdk.currentCheckpoint = "11_navigation_active"
    sendDownlink("navigation.route", [
        "sessionId": "nav-seam-1",
        "requestId": "nav-req-route",
        "generation": 5,
        "routeId": "route-1",
        "revision": 1,
        "destinationLabel": "Corner Bakery",
        "etaMinutes": 13.0,
        "phoneFixes": true,
        "plan": [
            "mode": "walking",
            "geometry": [
                ["latitude": 41.92350, "longitude": -87.64620],
                ["latitude": 41.92420, "longitude": -87.64620],
                ["latitude": 41.92490, "longitude": -87.64620],
                ["latitude": 41.92541, "longitude": -87.64620],
                ["latitude": 41.92541, "longitude": -87.64473],
                ["latitude": 41.92541, "longitude": -87.64331],
                ["latitude": 41.92610, "longitude": -87.64331],
            ],
            "steps": [
                ["id": "step-1", "maneuver": "turn_right", "instruction": "Turn right onto W Fullerton Ave", "distanceAlongRouteM": 212.0],
                ["id": "step-2", "maneuver": "turn_left", "instruction": "Turn left onto N Halsted St", "distanceAlongRouteM": 450.0],
                ["id": "step-3", "maneuver": "arrive", "instruction": "Arrive at Corner Bakery", "distanceAlongRouteM": 530.0],
            ],
            "policy": [
                "maxAccuracyM": 45.0,
                "staleAfterMs": 15_000.0,
                "corridorRadiusM": 25.0,
                "ambiguityMarginM": 8.0,
                "ambiguityProgressDeltaM": 40.0,
                "searchBackM": 80.0,
                "searchForwardM": 250.0,
                "minCourseDisplacementM": 4.0,
                "wrongWayAngleDeg": 120.0,
                "wrongWayMinBacktrackM": 25.0,
                "wrongWaySamples": 3,
                "offRouteSamples": 3,
                "arrivalRadiusM": 25.0,
                "arrivalSamples": 2,
                "uTurnSuppressionM": 30.0,
            ],
        ],
    ])
    sendDownlink("navigation.fix", [
        "sessionId": "nav-seam-1",
        "latitude": 41.92490, "longitude": -87.64620,
        "accuracy": 8.0, "heading": 0.0, "speed": 1.34,
    ])
    await captureCheckpoint("11_navigation_active")

    // Spontaneous NotificationCard over active Navigation HUD!
    sdk.currentCheckpoint = "12_notif_over_navigation"
    sendDownlink("hud.text", [
        "containerId": 2,
        "contentKind": "notification",
        "traceId": "spont-nav-1",
        "text": "Calendar · Reminder\nDesign review starts in 10 minutes on Floor 4.",
    ])
    await captureCheckpoint("12_notif_over_navigation")
    sendHubGesture("doubleClick")
    await waitAsync(0.04)

    // Navigation off-route warning & arrived screens
    sdk.currentCheckpoint = "11g_nav_off_route"
    sendDownlink("navigation.view", [
        "sessionId": "nav-seam-1",
        "requestId": "nav-req-off",
        "generation": 6,
        "navigation": [
            "view": "off_route",
            "primary": "Off route",
            "secondary": "Stop when safe",
            "hint": "Checking a new route…",
            "interaction": "none",
            "options": [],
            "selectedIndex": 0,
            "mode": "cycling",
            "remainingDistanceM": 1_180.0,
            "etaMinutes": 9.0,
            "progress": 0.22,
        ],
    ])
    await captureCheckpoint("11g_nav_off_route")

    sdk.currentCheckpoint = "11h_nav_arrived"
    sendDownlink("navigation.view", [
        "sessionId": "nav-seam-1",
        "requestId": "nav-req-arrived",
        "generation": 7,
        "navigation": [
            "view": "arrived",
            "primary": "You have arrived",
            "secondary": "Corner Bakery · on your right",
            "hint": "tap: finish",
            "interaction": "stationary",
            "options": [],
            "selectedIndex": 0,
            "mode": "walking",
            "maneuver": "arrive",
            "remainingDistanceM": 0.0,
            "etaMinutes": 0.0,
            "progress": 1.0,
        ],
    ])
    await captureCheckpoint("11h_nav_arrived")
    sendHubGesture("click") // must emit navigation.action "finish"!
    await waitAsync(0.04)

    sendDownlink("navigation.stop")
    await waitAsync(0.04)

    // Switch Home to News tab (7 rows) so underlay cutting above JOAT box is thoroughly exercised!
    sendHubGesture("scrollDown") // 1 Reminders
    sendHubGesture("scrollDown") // 2 News
    await waitAsync(0.04)

    // JOAT Assistant Conversation: thinking state over cut Home
    sdk.currentCheckpoint = "13_joat_thinking_over_home"
    sendDownlink("assistant.conversation", [
        "operation": "replace",
        "state": "thinking",
        "turns": [
            ["role": "user", "text": "What did Alex say about the gate change?"],
        ],
    ])
    await captureCheckpoint("13_joat_thinking_over_home")

    // JOAT Assistant Conversation: ready multi-line reply over cut Home
    sdk.currentCheckpoint = "14_joat_reply_over_home"
    sendDownlink("assistant.conversation", [
        "operation": "replace",
        "state": "ready",
        "turns": [
            ["role": "user", "text": "What did Alex say about the gate change?"],
            ["role": "assistant", "text": "Alex texted that your gate moved from B14 to C22 and boarding starts in 12 minutes."],
        ],
    ])
    await captureCheckpoint("14_joat_reply_over_home")

    // JOAT Assistant Conversation: long 12-line reply + over-scroll up (12x) -> single scrollDown test!
    sdk.currentCheckpoint = "15_joat_long_scroll_up"
    sendDownlink("assistant.conversation", [
        "operation": "replace",
        "state": "ready",
        "turns": [
            ["role": "user", "text": "Summarize all three things on my agenda and give me exact times and rooms."],
            ["role": "assistant", "text": "First, your Quarterly Architecture Review is at 10:00 AM in Boardroom 4B with the hardware and firmware teams to review BLE throughput numbers. Second, you have lunch with Maya at 1:00 PM at West Loop Market, about a twelve-minute walk from the office. Third, your dentist appointment is at 4:00 PM on North Michigan Avenue, followed by picking up your prescription at Walgreens on the way back home."],
        ],
    ])
    await waitAsync(0.04)
    for _ in 0..<12 {
        sendHubGesture("scrollUp")
    }
    await captureCheckpoint("15_joat_long_scroll_up")

    sdk.currentCheckpoint = "16_joat_long_scroll_down_1"
    sendHubGesture("scrollDown")
    await captureCheckpoint("16_joat_long_scroll_down_1")

    sdk.currentCheckpoint = "17_home_restored_after_joat"
    sendHubGesture("doubleClick")
    await captureCheckpoint("17_home_restored_after_joat")

    // Assistant Overlay answer page (full-width inset:false, tap dismisses back to Home)
    sdk.currentCheckpoint = "17b_assistant_overlay_answer"
    sendDownlink("assistant.overlay", [
        "operation": "replace",
        "presentation": "answer",
        "text": "Weather in Chicago is 72° and clear with light winds from the lake.",
    ])
    await captureCheckpoint("17b_assistant_overlay_answer")
    sendHubGesture("click")
    await waitAsync(0.04)

    // Messages thread list -> Messages conversation (ScrollBox + contextLabel MUST NOT duplicate!) -> Stage 1 -> Stage 2 -> restore!
    sdk.currentCheckpoint = "18a_messages_list"
    sendDownlink("hud.list", [
        "title": "MESSAGES",
        "requestId": "msg-list-1",
        "hint": "tap: open · left x2: home",
        "items": [
            "Alex Rivera · 2m · Gate changed from B14 to C22 boarding soon",
            "Sarah Chen · 14m · Quarterly design review moved to Conference Room B",
            "Maya Lin · 1h · Table by the window is ready whenever you arrive",
            "Mom · 3h · Are you still coming over for Sunday dinner this weekend?",
        ],
    ])
    await captureCheckpoint("18a_messages_list")

    sdk.currentCheckpoint = "18b_messages_reader"
    sendDownlink("hud.list", [
        "title": "MESSAGES · CONVERSATION",
        "requestId": "msg-read-1",
        "contextLabel": "Alex Rivera",
        "body": "Alex Rivera\nAlex: Gate changed from B14 to C22.\nYou: Thanks! Heading there right now.\nAlex: Boarding group 2 starts in 12 minutes.",
        "hint": "tap: reply · left x2: back",
    ])
    await captureCheckpoint("18b_messages_reader")

    sdk.currentCheckpoint = "19_messages_stage1_prompt"
    sendDownlink("prompt.present", [
        "promptId": "p-msg-1",
        "question": "What do you want to say to Alex Rivera?",
        "presentationBinding": "b-1",
        "connectionGeneration": 1,
        "ownerKind": "messages",
        "ownerId": "thread-alex",
    ])
    await captureCheckpoint("19_messages_stage1_prompt")

    sdk.currentCheckpoint = "19b_messages_stage1_partial"
    sendDownlink("prompt.partial", ["text": "Running 5 minutes late, see you soon."])
    await captureCheckpoint("19b_messages_stage1_partial")

    sdk.currentCheckpoint = "20_messages_stage2_review"
    sendDownlink("confirm.request", [
        "actionId": "act-msg-1",
        "challengeId": "ch-msg-1",
        "sessionId": "s-1",
        "payloadDigest": "pd-1",
        "previewDigest": "pr-1",
        "prompt": "Send to Alex Rivera? “Running 5 minutes late, see you soon.”",
        "diagnosticKind": "messages",
        "messageUIActionId": "mui-1",
        "allowRetry": true,
    ])
    await captureCheckpoint("20_messages_stage2_review")

    sdk.currentCheckpoint = "21_messages_restored_after_confirm"
    sendHubGesture("click") // confirms send -> pops modal & restores Messages reader
    await captureCheckpoint("21_messages_restored_after_confirm")

    // Mail Setup (with items non-empty -> MUST render as 16px-inset text page!) + Mail Conversation ScrollBox
    sdk.currentCheckpoint = "18c_mail_setup"
    sendDownlink("hud.list", [
        "title": "MAIL · SETUP",
        "requestId": "mail-setup-1",
        "selectable": false,
        "hint": "left x2: home",
        "items": [
            "Connect Gmail in the JOAT iPhone app to read and reply to mail on your glasses.",
        ],
    ])
    await captureCheckpoint("18c_mail_setup")

    // News article ScrollBox
    sdk.currentCheckpoint = "21b_news_article"
    sendDownlink("hud.list", [
        "title": "NEWS · ARTICLE",
        "requestId": "news-art-1",
        "selectable": false,
        "hint": "left x2: back",
        "body": "Wearable optics makers race toward sub-50g waveguide frames.\n\nEngineers across multiple hardware labs reported major efficiency gains in monochrome micro-LED projectors paired with ultra-thin diffractive waveguides.",
    ])
    await captureCheckpoint("21b_news_article")

    // QuickNotes live + AI cue popup (floating NotificationCard over dimmed QuickNotes!)
    // QuickNotes: List (`+ Create new note` + saved notes), Prep Picker, Saved Voice Note, Live Note + AI Cue Popup + Finish Controls!
    sdk.currentCheckpoint = "21c_quicknotes_list"
    sendDownlink("hud.list", [
        "title": "QUICKNOTES",
        "requestId": "qn-list-1",
        "selectable": true,
        "items": [
            "+ Create new note",
            "[10m] ● Architecture sync",
            "[2h] Exact reminder checklist",
        ],
        "hint": "tap: open · left x2: back",
        "quickNotesPage": ["index": 0, "count": 1],
    ])
    await captureCheckpoint("21c_quicknotes_list")

    sdk.currentCheckpoint = "21d_quicknotes_prep_picker"
    sendDownlink("hud.list", [
        "title": "QUICKNOTES · PREP NOTE",
        "requestId": "qn-list-1",
        "selectable": true,
        "items": ["● Q4 Board Prep", "Skip & start"],
        "hint": "tap: start with it · left x2: back",
    ])
    await captureCheckpoint("21d_quicknotes_prep_picker")

    sdk.currentCheckpoint = "21e_quicknotes_saved_note"
    sendDownlink("hud.list", [
        "title": "QUICKNOTES · NOTE",
        "requestId": "qn-list-1",
        "selectable": false,
        "noteCanCreateReminders": true,
        "body": "Architecture sync\nRecording · 2 transcript sections\n\nOVERVIEW\nAligned on Direct Enterprise BLE and zero-position menu wire parity.\n\nTRANSCRIPT\nWe moved BLE audio off main and verified every QuickNote screen.",
        "hint": "left x2: back",
    ])
    await captureCheckpoint("21e_quicknotes_saved_note")

    sdk.currentCheckpoint = "22a_quicknotes_live"
    sendDownlink("hud.list", [
        "title": "QUICKNOTES · NEW NOTE",
        "requestId": "qn-live-1",
        "cuesEnabled": true,
        "body": "We should ship the Enterprise SDK verification harness before Friday and make sure every surface matches the golden hub-plugin geometry.",
        "hint": "tap: record · hold: talk · menu: options",
    ])
    await captureCheckpoint("22a_quicknotes_live")

    sdk.currentCheckpoint = "22_quicknotes_ai_cue_popup"
    sendDownlink("hud.text", [
        "containerId": 2,
        "contentKind": "notification",
        "traceId": "qn-cue-1",
        "text": "AI Cue · QuickNotes\nAsk Sarah about the Q4 hardware budget sign-off before Friday.",
    ])
    await captureCheckpoint("22_quicknotes_ai_cue_popup")

    sdk.currentCheckpoint = "22b_quicknotes_restored"
    sendHubGesture("doubleClick")
    await captureCheckpoint("22b_quicknotes_restored")

    sdk.currentCheckpoint = "22c_quicknotes_finish"
    sendDownlink("hud.list", [
        "title": "QUICKNOTES · FINISH",
        "requestId": "qn-live-1",
        "selectable": true,
        "items": ["Save", "AI cues: ON", "Mic: Glasses 4-Mic", "See AI cues & prep", "Discard", "Cancel"],
        "hint": "Note 18:00 · tap: choose · left x2: cancel",
    ])
    await captureCheckpoint("22c_quicknotes_finish")

    // Timekeeping Split Card: ALL THREE MODES (Pomodoro, Timer, Stopwatch!)
    let tkNowMs = Date().timeIntervalSince1970 * 1000.0
    sdk.currentCheckpoint = "23_timekeeping_pomodoro"
    sendDownlink("hud.panel", [
        "tab": "pomodoro",
        "pomodoro": [
            "mode": "pomodoro", "phase": "focus", "running": true,
            "lengthMs": 25 * 60_000, "remainingMs": 18 * 60_000,
            "completed": 1, "blocksPerSet": 4,
            "endsAtUnixMs": tkNowMs + 18 * 60_000,
        ],
        "rows": ["Pause focus", "Skip break", "Reset block", "Switch to Timer", "Switch to Stopwatch"],
    ])
    sendDownlink("hud.list", [
        "title": "POMODORO",
        "requestId": "pomo-1",
        "items": ["Pause focus", "Skip break", "Reset block", "Switch to Timer", "Switch to Stopwatch"],
        "hint": "tap: choose · 2x tap: home",
    ])
    await captureCheckpoint("23_timekeeping_pomodoro")

    sdk.currentCheckpoint = "24_timekeeping_timer"
    sendDownlink("hud.panel", [
        "tab": "pomodoro",
        "pomodoro": [
            "mode": "timer", "phase": "idle", "running": false,
            "lengthMs": 25 * 60_000, "remainingMs": 25 * 60_000,
            "completed": 0, "blocksPerSet": 4,
            "timer": [
                "active": true, "running": true,
                "lengthMs": 5 * 60_000, "remainingMs": 3 * 60_000 + 20_000,
                "endsAtUnixMs": Date().timeIntervalSince1970 * 1000.0 + 200_000,
            ],
        ],
        "rows": ["Pause timer", "Reset 5 min", "Preset 10 min", "Switch to Pomodoro"],
    ])
    sendDownlink("hud.list", [
        "title": "POMODORO",
        "requestId": "pomo-2",
        "items": ["Pause timer", "Reset 5 min", "Preset 10 min", "Switch to Pomodoro"],
        "hint": "tap: choose · 2x tap: home",
    ])
    await captureCheckpoint("24_timekeeping_timer")

    sdk.currentCheckpoint = "25_timekeeping_stopwatch"
    sendDownlink("hud.panel", [
        "tab": "pomodoro",
        "pomodoro": [
            "mode": "stopwatch", "phase": "idle", "running": false,
            "lengthMs": 25 * 60_000, "remainingMs": 25 * 60_000,
            "completed": 0, "blocksPerSet": 4,
            "stopwatch": [
                "active": true, "running": true,
                "elapsedMs": 74_000, "lapsMs": [32_000], "lapCount": 1,
            ],
        ],
        "rows": ["Lap split", "Pause stopwatch", "Reset", "Switch to Pomodoro"],
    ])
    sendDownlink("hud.list", [
        "title": "POMODORO",
        "requestId": "pomo-3",
        "items": ["Lap split", "Pause stopwatch", "Reset", "Switch to Pomodoro"],
        "hint": "tap: choose · 2x tap: home",
    ])
    await captureCheckpoint("25_timekeeping_stopwatch")

    // Generic Confirmation Gate (long wide-character prompt testing 5-line cap + SWIPE cancel!)
    sdk.currentCheckpoint = "26_confirmation_generic"
    sendDownlink("confirm.request", [
        "actionId": "act-del-1",
        "challengeId": "ch-del-1",
        "sessionId": "s-del-1",
        "payloadDigest": "pd-del",
        "previewDigest": "pr-del",
        "prompt": "Delete all 14 archived quick notes from March 2026 permanently? This action cannot be undone from the glasses or the iPhone app, and all linked audio recordings will be removed.",
        "allowRetry": false,
    ])
    await captureCheckpoint("26_confirmation_generic")
    sendDownlink("confirm.cancel", ["actionId": "act-del-1"])
    await waitAsync(0.04)

    // Terminal Voice-Check Confirmation Gate (`purpose: "terminal_input"`)
    sdk.currentCheckpoint = "26b_confirmation_terminal_input"
    sendDownlink("confirm.request", [
        "actionId": "act-term-1",
        "challengeId": "ch-term-1",
        "sessionId": "s-term-1",
        "payloadDigest": "pd-term",
        "previewDigest": "pr-term",
        "prompt": "Run swift test on EnterpriseG2HMITests?",
        "purpose": "terminal_input",
        "allowRetry": false,
    ])
    await captureCheckpoint("26b_confirmation_terminal_input")
    sendDownlink("confirm.cancel", ["actionId": "act-term-1"])
    await waitAsync(0.04)

    // -------------------------------------------------------------------------
    // Agent Terminal: ALL 3 LEVELS with EXACT REAL GlassesTerminal.swift payloads!
    // -------------------------------------------------------------------------
    sdk.currentCheckpoint = "27a_terminal_fleet_picker"
    sendDownlink("hud.list", [
        "title": "AGENT TERMINAL",
        "requestId": "term-fleet-1",
        "selectable": true,
        "hint": "tap: sessions · left x2: home",
        "items": [
            "● Claude · Ready",
            "○ Codex · Ready",
            "○ Antigravity · Ready",
        ],
        "terminalCard": [
            "mode": "fleet",
            "bright": "MAC FLEET · 3 LIVE\n \n● All agents ready\n \n \n ",
            "dim": " \n● 0 Working · ○ 3 Ready\n \n◆ 0 Approvals\n \n» Tap right to open",
        ],
    ])
    await captureCheckpoint("27a_terminal_fleet_picker")

    sdk.currentCheckpoint = "27b_terminal_session_picker"
    sendDownlink("hud.list", [
        "title": "AGENT TERMINAL · CLAUDE",
        "requestId": "term-sess-1",
        "selectable": true,
        "hint": "tap: open · left x2: agents",
        "items": [
            "+ New session",
            "Active · joatGlass parity audit",
            "Yesterday · BLE scheduler fix",
        ],
        "terminalCard": [
            "mode": "agent",
            "bright": "CLAUDE\n \n● LIVE SESSION\n \n \n ",
            "dim": " \n1 saved session\n \njoatGlass parity audit\n \n» Tap session or + New",
        ],
    ])
    await captureCheckpoint("27b_terminal_session_picker")

    // Level 3 Compact Ready (`podH=31`, 5 body lines, REAL `approvals: Int` + `lanesDetail` + `workspace`!)
    sdk.currentCheckpoint = "27c_terminal_compact_ready"
    sendDownlink("agent_terminal.view", [
        "openingRequestId": "term-req-0",
        "terminal": [
            "conversationId": "conv-claude-1",
            "focus": "Claude",
            "workspace": "/Users/joatakinwale/Developer/joatGlass",
            "state": "ready",
            "activity": "Ready",
            "approvals": 0,
            "toolCount": 2,
            "supportsSessionMenu": true,
            "lanes": ["Claude: ready", "Codex: ready", "Antigravity: ready"],
            "lanesDetail": [
                ["key": "claude", "label": "Claude", "state": "ready", "approvals": 0],
                ["key": "codex", "label": "Codex", "state": "ready", "approvals": 0],
                ["key": "antigravity", "label": "Antigravity", "state": "ready", "approvals": 0],
            ],
            "messages": [
                ["id": "m1", "role": "user", "text": "Audit EnterpriseGlassesLink against hub-plugin"],
                ["id": "m2", "role": "assistant", "text": "⏺ Read(NavigationHud.ts)\nFound the latitude/longitude schema mismatch and restored full parity."],
            ],
        ],
    ])
    await captureCheckpoint("27c_terminal_compact_ready")

    // Level 3 Working (`podH=58`, 4 body lines)
    sdk.currentCheckpoint = "27_terminal_working"
    sendDownlink("agent_terminal.view", [
        "openingRequestId": "term-req-1",
        "terminal": [
            "conversationId": "conv-claude-1",
            "focus": "Claude",
            "workspace": "/Users/joatakinwale/Developer/joatGlass",
            "state": "running",
            "activity": "⏺ Bash(swift test --filter EnterpriseG2HMITests)",
            "approvals": 0,
            "toolCount": 3,
            "supportsSessionMenu": true,
            "lanes": ["Claude: running", "Codex: ready", "Antigravity: ready"],
            "lanesDetail": [
                ["key": "claude", "label": "Claude", "state": "running", "approvals": 0],
                ["key": "codex", "label": "Codex", "state": "ready", "approvals": 0],
                ["key": "antigravity", "label": "Antigravity", "state": "ready", "approvals": 0],
            ],
            "messages": [
                ["id": "m1", "role": "user", "text": "Audit EnterpriseGlassesLink layout against hub-plugin golden contracts"],
                ["id": "m2", "role": "assistant", "text": "⏺ Bash(node tests/ios/hub_plugin_golden.mjs)\nInspecting GlassHMI.swift, EnterpriseGlassesLink.swift, and G2HudRasterizer.swift for LVGL wrap limits."],
            ],
        ],
    ])
    await captureCheckpoint("27_terminal_working")

    // Level 3 Approval (`approvals: 1` as Int! -> `expanded` tier `podH=87`, `bw=2`, `bc=15`, 3 body lines!)
    sdk.currentCheckpoint = "28_terminal_approval"
    sendDownlink("agent_terminal.view", [
        "openingRequestId": "term-req-2",
        "terminal": [
            "conversationId": "conv-claude-1",
            "focus": "Claude",
            "workspace": "/Users/joatakinwale/Developer/joatGlass",
            "state": "ready",
            "activity": "[approval] Bash: git push origin main",
            "approvals": 1,
            "toolCount": 3,
            "supportsSessionMenu": true,
            "lanes": ["Claude: approval", "Codex: ready", "Antigravity: ready"],
            "lanesDetail": [
                ["key": "claude", "label": "Claude", "state": "approval", "approvals": 1],
                ["key": "codex", "label": "Codex", "state": "ready", "approvals": 0],
                ["key": "antigravity", "label": "Antigravity", "state": "ready", "approvals": 0],
            ],
            "messages": [
                ["id": "m1", "role": "user", "text": "Push verified fixes and build TestFlight release"],
                ["id": "m2", "role": "status", "text": "[approval] Bash: git push origin main — say terminal approve"],
                ["id": "m3", "role": "assistant", "text": "Waiting for temple tap to approve execution."],
            ],
        ],
    ])
    await captureCheckpoint("28_terminal_approval")

    // Level 3 Inline Terminal Voice Prompt (`ownerKind: "terminal"` -> `expanded` tier `podH=85` inside Agent Terminal!)
    sdk.currentCheckpoint = "28b_terminal_inline_prompt"
    sendDownlink("agent_terminal.view", [
        "openingRequestId": "term-req-3",
        "terminal": [
            "conversationId": "conv-claude-1",
            "focus": "Claude",
            "workspace": "/Users/joatakinwale/Developer/joatGlass",
            "state": "ready",
            "activity": "Ready",
            "approvals": 0,
            "toolCount": 3,
            "supportsSessionMenu": true,
            "lanesDetail": [
                ["key": "claude", "label": "Claude", "state": "ready", "approvals": 0],
                ["key": "codex", "label": "Codex", "state": "ready", "approvals": 0],
                ["key": "antigravity", "label": "Antigravity", "state": "ready", "approvals": 0],
            ],
            "messages": [
                ["id": "m1", "role": "user", "text": "Push verified fixes"],
                ["id": "m2", "role": "assistant", "text": "All checks passed."],
            ],
        ],
    ])
    sendDownlink("prompt.present", [
        "promptId": "p-term-1",
        "question": "What should Claude do?",
        "presentationBinding": "b-term-1",
        "connectionGeneration": 2,
        "ownerKind": "terminal",
        "ownerId": "term-claude",
    ])
    sendDownlink("prompt.partial", ["promptId": "p-term-1", "text": "Run the full TestFlight upload"])
    await captureCheckpoint("28b_terminal_inline_prompt")
    sendDownlink("prompt.cancel", ["promptId": "p-term-1"])
    await waitAsync(0.04)

    // Final clean return Home (3x doubleClick: Live Session -> Session Picker -> Fleet Picker -> Home!)
    sdk.currentCheckpoint = "29_clean_final_home"
    sendHubGesture("doubleClick") // Live Session -> Session Picker (`terminal-sessions`)
    await waitAsync(0.04)
    sendHubGesture("doubleClick") // Session Picker -> Fleet Picker (`terminal-agents`)
    await waitAsync(0.04)
    sendHubGesture("doubleClick") // Fleet Picker -> Home (`terminal-home`)
    await captureCheckpoint("29_clean_final_home")

    // Serialize trace JSON
    let serializedCmds: [[String: Any]] = sdk.commands.map { cmd in
        [
            "index": cmd.index,
            "checkpoint": cmd.checkpoint,
            "name": cmd.name,
            "parameters": jsonSafe(cmd.parameters),
        ]
    }
    let root: [String: Any] = [
        "generatedAt": ISO8601DateFormatter().string(from: Date()),
        "timekeepingNowMs": tkNowMs,
        "totalCommands": serializedCmds.count,
        "totalCheckpoints": checkpoints.count,
        "pretextProbes": buildPretextProbes(),
        "commands": serializedCmds,
        "checkpoints": checkpoints,
        "uplinks": uplinks,
    ]
    do {
        let data = try JSONSerialization.data(withJSONObject: root, options: [.sortedKeys])
        try data.write(to: URL(fileURLWithPath: outPath), options: [.atomic])
        print("Live-seam trace written: \(outPath) (\(serializedCmds.count) commands, \(checkpoints.count) checkpoints)")
    } catch {
        fputs("Failed writing trace JSON: \(error)\n", stderr)
        exit(1)
    }
}

let args = CommandLine.arguments
let outPath = args.count >= 2 ? args[1] : "/tmp/enterprise_live_seam_trace.json"
let sema = DispatchSemaphore(value: 0)
Task { @MainActor in
    await runLiveSeamJourney(outPath: outPath)
    sema.signal()
}
while sema.wait(timeout: .now() + 0.01) == .timedOut {
    RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.01))
}
exit(0)
#endif
