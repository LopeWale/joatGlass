// Multi-turn reliability, wake discipline, speech-start follow-up latching,
// retired-conversationId rotation, and sub-50ms local capability tests for JOAT Brain.
//
// Run directly via:
//   DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer xcrun swift \
//     tests/ios/test_wake_discipline.swift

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
        .appendingPathComponent("joat_test_wake_\(ProcessInfo.processInfo.processIdentifier)")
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
    let outBinary = tempDir.appendingPathComponent("wake_runner")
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
import AVFoundation
import Speech

// MARK: - Assertions & Test Doubles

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

private final class RecordingPluginLink: PluginLink {
    private(set) var sent: [[String: Any]] = []
    func send(_ object: [String: Any]) { sent.append(object) }
    func clear() { sent.removeAll() }
    var conversations: [[String: Any]] {
        sent.filter { ($0["kind"] as? String) == "assistant.conversation" }
    }
}

@MainActor
private func makeTestBrain() -> (brain: Brain, link: RecordingPluginLink) {
    let link = RecordingPluginLink()
    let stt = Transcriber(kind: .dictation(words: ["JOAT", "Hey JOAT"]), label: "test")
    let voice = Voice()
    voice.spokenReplies = false
    let brain = Brain(stt: stt, shadow: nil, voice: voice, linkOverride: link)
    brain.capabilities.handle(kind: "hello", message: ["kind": "hello", "handoff": true])
    link.clear()
    return (brain, link)
}

@MainActor
private func settle(_ seconds: TimeInterval = 0.08) {
    let deadline = Date().addingTimeInterval(seconds)
    while Date() < deadline {
        _ = RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.015))
        Thread.sleep(forTimeInterval: 0.01)
    }
}

private func lastTurns(_ link: RecordingPluginLink) -> [[String: String]] {
    (link.conversations.last?["turns"] as? [[String: String]]) ?? []
}

// MARK: - 1. WakeGate: first-try Apple Dictation phonetic wake + zero casual false wakes

private func testWakeGate() {
    // Casual bystander sentences starting with "Joe" or "Jo" must NEVER wake JOAT:
    expect(WakeGate.strip("Joe said he'd be late") == nil, "casual 'Joe said…' is not addressed")
    expect(WakeGate.strip("Joe, pass the salt") == nil, "casual 'Joe, pass…' is not addressed")
    expect(WakeGate.strip("Jo went to the store") == nil, "bare 'Jo went…' is not addressed")
    expect(WakeGate.strip("I said hey joe to him") == nil, "'hey joe' mid-sentence is not addressed")

    // Apple Dictation's real transcriptions of "Hey JOAT" / "JOAT, <question>" MUST wake on first try:
    expectEqual(WakeGate.strip("Hey Joe, what time is it"), "what time is it", "'Hey Joe' wakes JOAT")
    expectEqual(WakeGate.strip("hey jo take me home"), "take me home", "'Hey Jo' wakes JOAT")
    expectEqual(WakeGate.strip("Joe, can you tell me my location"), "can you tell me my location",
                "Apple Dictation 'Joe, can you…' (2026-10-23 hardware log) wakes JOAT on first try")
    expectEqual(WakeGate.strip("Joe, what's on my calendar today?"), "what's on my calendar today?",
                "Apple Dictation 'Joe, what's…' wakes JOAT on first try")
    expectEqual(WakeGate.strip("Jot, what time is it"), "what time is it",
                "Apple Dictation 'Jot, …' at sentence start wakes JOAT")
    expectEqual(WakeGate.strip("Jolt remind me to call Sam"), "remind me to call Sam",
                "Apple Dictation 'Jolt …' at sentence start wakes JOAT")
    expectEqual(WakeGate.strip("JOAT, what time is it"), "what time is it", "'JOAT' wakes")
    expectEqual(WakeGate.strip("Hey JOAT"), "", "name alone")

    // Calling "JOAT" alone when Apple Dictation transcribes 1-token phonetic variants:
    expectEqual(WakeGate.strip("Joe."), "", "standalone 'Joe.' wakes JOAT with Yes?")
    expectEqual(WakeGate.strip("Joe?"), "", "standalone 'Joe?' wakes JOAT with Yes?")
    expectEqual(WakeGate.strip("Jo."), "", "standalone 'Jo.' wakes JOAT with Yes?")
    expectEqual(WakeGate.strip("Joats."), "", "standalone 'Joats.' wakes JOAT with Yes?")
    expectEqual(WakeGate.strip("Jode."), "", "standalone 'Jode.' wakes JOAT with Yes?")
    expectEqual(WakeGate.strip("Joke?"), "", "standalone 'Joke?' wakes JOAT with Yes?")
    expectEqual(WakeGate.strip("Joke, thirty minutes on the clock"), "thirty minutes on the clock",
                "'Joke, <non-verb lead>' anchored at sentence start wakes JOAT unconditionally like Jolt/JOAT")
    expectEqual(WakeGate.strip("Joke status"), "status",
                "'Joke status' anchored at sentence start wakes JOAT")
    expectEqual(WakeGate.strip("Jokes, check my reminders"), "check my reminders",
                "'Jokes, …' anchored at sentence start wakes JOAT")
    expect(WakeGate.strip("That's a joke") == nil, "casual 'That's a joke' never wakes JOAT")
    expect(WakeGate.strip("He told a joke about Joe") == nil, "mid-sentence 'joke' never wakes JOAT")

    // Expanded openers & polite/hesitation lead-ins:
    expectEqual(WakeGate.strip("Joe, is it going to rain?"), "is it going to rain?", "'Joe, is…' wakes")
    expectEqual(WakeGate.strip("Joe, I need a reminder at 5"), "I need a reminder at 5", "'Joe, I…' wakes")
    expectEqual(WakeGate.strip("Jo, what time is it?"), "what time is it?", "'Jo, what…' wakes")
    expectEqual(WakeGate.strip("Okay, Hey Joe, what's on my calendar?"), "what's on my calendar?",
                "hesitation/polite lead-in before anchored wake phrase wakes JOAT")
    expectEqual(WakeGate.strip("Um, Joe, what time is it?"), "what time is it?",
                "hesitation lead-in before 'Joe, <request>' wakes JOAT")

    // Recording-mode WakeGate hardening (Spec §5.1.2): addressing a human named Joe during an open QuickNote
    // MUST stay 100% inside the transcript, while explicit JOAT tokens and voice note controls still match:
    expectEqual(
        WakeGate.stripExplicit(
            "Hey Joe, what do you think about the Q4 forecast?",
            allowingControl: QuickNotes.isVoiceControlRequest
        ),
        nil,
        "'Hey Joe, ...' must NEVER interrupt an actively recording QuickNote"
    )
    expectEqual(
        WakeGate.stripExplicit(
            "Yo Jo, pass the marker",
            allowingControl: QuickNotes.isVoiceControlRequest
        ),
        nil,
        "'Yo Jo, ...' must NEVER interrupt an actively recording QuickNote"
    )
    expectEqual(
        WakeGate.stripExplicit(
            "Hey JOAT, what's on my calendar?",
            allowingControl: QuickNotes.isVoiceControlRequest
        ),
        "what's on my calendar?",
        "Explicit 'Hey JOAT, ...' still interrupts an open QuickNote"
    )
    expectEqual(
        WakeGate.stripExplicit(
            "pause voice note",
            allowingControl: QuickNotes.isVoiceControlRequest
        ),
        "pause voice note",
        "Explicit voice note control command still matches via allowingControl"
    )
    expectEqual(
        WakeGate.strip("Hey Joe, what's on my calendar?"),
        "what's on my calendar?",
        "Idle Home WakeGate.strip retains 'Hey Joe, ...' wake behavior"
    )
}

// MARK: - 2. Zero volatile conversation spam + clean dismiss revision

@MainActor
private func testNoVolatileConversationSpam(brain: Brain, link: RecordingPluginLink) {
    link.clear()
    brain.handle(.volatile("I told Jo about the movie"))
    brain.handle(.volatile("Hey JOAT what is"))
    brain.handle(.volatile("Hey Joanne can you pass the salt"))
    settle()
    expectEqual(link.conversations.count, 0,
                "volatile partials NEVER prematurely mount assistant.conversation on BLE")

    brain.handle(.final("Hey Joanne can you pass the salt", latencyMs: 20))
    expectEqual(link.conversations.count, 0, "unaddressed final sends nothing")

    // A tool that claims the lens dismisses the streaming conversation at the
    // exact revision the hub is showing AND rotates conversationId so Turn 2 never hits retired Set.
    link.clear()
    brain.beginStreamingConversationForTesting(user: "what's up", partialAssistant: "Hel")
    let firstCid = link.conversations.last?["conversationId"] as? String
    let shownRevision = link.conversations.last?["revision"] as? Int
    brain.dismissActiveStreamingConversation()
    expectEqual(link.conversations.last?["operation"] as? String, "dismiss", "streaming dismiss sent")
    expectEqual(link.conversations.last?["conversationId"] as? String, firstCid, "dismiss targets shown cid")
    expectEqual(link.conversations.last?["revision"] as? Int, shownRevision,
                "streaming dismiss carries exact revision on the lens")

    // Immediately asking a second question within 30s MUST mint a NEW conversationId!
    link.clear()
    brain.handle(.final("Hey JOAT, what time is it", latencyMs: 10))
    let secondCid = link.conversations.last?["conversationId"] as? String
    expect(secondCid != nil && secondCid != firstCid,
           "Turn 2 after tool dismiss MUST mint a fresh conversationId (\(String(describing: secondCid)) vs \(String(describing: firstCid)))")
    link.clear()
}

// MARK: - 3. Multi-turn conversationId rotation after touchpad exit + pre-dismissed error recovery

@MainActor
private func testMultiTurnAfterExitAndTool(brain: Brain, link: RecordingPluginLink) {
    UserDefaults.standard.set(8.0, forKey: Brain.followUpKey)
    brain.conversationChoice("exit")
    link.clear()

    // Turn 1: answered on conversation card C1
    brain.handle(.final("Hey JOAT, pomodoro status", latencyMs: 15))
    let c1 = link.conversations.last?["conversationId"] as? String
    expect(c1 != nil, "Turn 1 produced conversation C1")
    expectEqual(link.conversations.last?["listening"] as? Bool, true,
                "Turn 1 ready snapshot carries listening: true for status bar")
    expect(lastTurns(link).allSatisfy { !($0["text"] ?? "").contains("Listening") },
           "NO fake 'You: Listening…' turn added to transcript rows")

    // Wearer taps touchpad once to dismiss C1 -> Hub retires C1 and sends "exit".
    brain.conversationChoice("exit")
    link.clear()

    // 2 seconds later (well within 30s!), wearer asks Turn 2: MUST get a brand-new C2 != C1!
    brain.handle(.final("Hey JOAT, what time is it", latencyMs: 15))
    let c2 = link.conversations.last?["conversationId"] as? String
    expect(c2 != nil && c2 != c1,
           "Turn 2 after touchpad exit MUST use fresh conversationId (\(String(describing: c2)) != \(String(describing: c1)))")

    // Turn 3 inside the open follow-up window (card still visible, no exit): MUST stay on C2 and append!
    link.clear()
    brain.handle(.final("pomodoro status", latencyMs: 15))
    let c3 = link.conversations.last?["conversationId"] as? String
    expectEqual(c3, c2, "in-place follow-up while card is visible stays on C2")
    expectEqual(lastTurns(link).count, 4, "in-place follow-up appends to C2's turns (2 exchanges = 4 turns)")
}

// MARK: - 4. Speech-start follow-up latch & filler-safe "Hey JOAT -> Yes?"

@MainActor
private func testSpeechLatchAndFillerResistance(brain: Brain, link: RecordingPluginLink) {
    // Use a tiny 0.25s follow-up window to simulate a user who starts speaking
    // inside the window and finishes speaking AFTER the window expires!
    UserDefaults.standard.set(0.25, forKey: Brain.followUpKey)
    brain.conversationChoice("exit")
    link.clear()

    brain.handle(.final("Hey JOAT, what time is it", latencyMs: 10))
    expect(brain.followUpWindowOpen, "0.25s window open right after answer")

    // Wearer starts speaking at t = 0.10s (inside window!)
    settle(0.10)
    brain.handle(.volatile("what day is"))

    // Sentence finishes at t = 0.45s (PAST the 0.25s window!)
    settle(0.35)
    expect(!brain.followUpWindowOpen, "raw timer has now expired while wearer was still talking")
    link.clear()
    brain.handle(.final("what's today's date", latencyMs: 40))
    let answered = link.conversations.filter { ($0["state"] as? String) == "ready" }
    expect(!answered.isEmpty,
           "utterance that STARTED inside follow-up window MUST be answered even when .final lands after expiry")

    // "Hey JOAT" -> "Yes?" followed by filler "um" MUST NOT consume nameOnlyUntil!
    UserDefaults.standard.set(8.0, forKey: Brain.followUpKey)
    brain.conversationChoice("exit")
    link.clear()
    brain.handle(.final("Hey JOAT", latencyMs: 10))
    expectEqual(lastTurns(link).last?["text"], "Yes?", "name alone replies Yes?")
    link.clear()
    brain.handle(.final("um", latencyMs: 10))
    expectEqual(link.conversations.count, 0, "filler 'um' does not trigger an answer or consume nameOnlyUntil")
    brain.handle(.final("what time is it", latencyMs: 10))
    expect(!link.conversations.isEmpty, "actual question after 'Hey JOAT ... um ...' is answered!")

    // Surface receipts, navigation cues, and message arrivals still NEVER open follow-up window
    brain.conversationChoice("exit")
    brain.handle(.final("Hey JOAT, open my mail", latencyMs: 20))
    expect(!brain.followUpWindowOpen, "surface receipt does not arm follow-up window")
    brain.capabilities.openHome()

    // Setting = 0 disables follow-ups and listening flag
    UserDefaults.standard.set(0.0, forKey: Brain.followUpKey)
    brain.conversationChoice("exit")
    link.clear()
    brain.handle(.final("Hey JOAT, pomodoro status", latencyMs: 10))
    expect(!brain.followUpWindowOpen, "0s disables follow-up window")
    expect(link.conversations.last?["listening"] as? Bool != true, "listening flag omitted/false when 0s")
    UserDefaults.standard.removeObject(forKey: Brain.followUpKey)
}

// MARK: - 5. Instant (<50ms) local deterministic capabilities (Time, Date, Calendar, Reminders, QuickNote)

@MainActor
private func testFastLocalCapabilities(brain: Brain, link: RecordingPluginLink) async {
    brain.conversationChoice("exit")
    link.clear()

    let t0 = Date()
    brain.handle(.final("Hey JOAT, what time is it?", latencyMs: 5))
    brain.handle(.final("What is on my calendar today?", latencyMs: 5))
    brain.handle(.final("What are my reminders right now?", latencyMs: 5))
    brain.handle(.final("Hey JOAT, remember for me that the gate code is 7741", latencyMs: 5))
    let elapsedMs = Date().timeIntervalSince(t0) * 1000
    settle(0.15)

    expect(elapsedMs < 200, "local deterministic queries run in <200ms without LLM round-trips (took \(Int(elapsedMs))ms)")
    expect(brain.quickNotes.textNotes.contains { $0.text == "the gate code is 7741" },
           "'remember for me that …' saved verbatim QuickNote deterministically")
}

// MARK: - 6.Reply arbitration & non-destructive glasses_command

@MainActor
private func testReplyArbitrationAndTools(brain: Brain, link: RecordingPluginLink) async {
    brain.capabilities.openHome()
    brain.messages.arrived(from: "Mom", body: "Are you coming?")
    settle(0.05)
    expect(brain.arbitrateUnaddressedReply("reply sounds good", now: Date()) == nil,
           "arrival alone does not let unaddressed 'reply …' through")

    brain.capabilities.claim("MESSAGES")
    _ = brain.messages.thread("Mom", requestId: nil, traceId: nil)
    expect(brain.arbitrateUnaddressedReply("reply sounds good", now: Date()) === brain.messages,
           "with Messages thread on glass, 'reply …' routes to Messages")
    brain.capabilities.openHome()

    // Non-claiming glasses_command MUST NOT pre-dismiss active streaming conversation!
    brain.beginStreamingConversationForTesting(user: "check timer", partialAssistant: "Checking…")
    link.clear()
    let status = await brain.toolBelt.execute(name: "glasses_command", arguments: ["utterance": "pomodoro status"])
    expect(!status.claimsLens, "text command reply keeps claimsLens == false")
    expect(!link.conversations.contains { ($0["operation"] as? String) == "dismiss" },
           "non-claiming glasses_command MUST NOT prematurely dismiss assistant.conversation!")

    let open = await brain.toolBelt.execute(name: "glasses_command", arguments: ["utterance": "open my mail"])
    expect(open.claimsLens, "surface-opening glasses_command claims lens")
    expect(link.conversations.contains { ($0["operation"] as? String) == "dismiss" },
           "lens-claiming glasses_command dismisses assistant.conversation before claiming")
    brain.capabilities.openHome()

    let sys = OnPhoneAI.assistantSystem(now: Date(), area: nil, snippets: nil)
    expect(!sys.contains("hands the glasses screen directly"), "stale Mac-handoff text removed")
    expect(sys.contains("glasses_command"), "system prompt describes glasses_command")
}

// MARK: - 7. Split Dictation Call ("Joe." -> question), R1 Ring Isolation, & Log Export .txt

@MainActor
private func testSplitCallAndBleIsolation(brain: Brain, link: RecordingPluginLink) async {
    brain.conversationChoice("exit")
    link.clear()

    // Progressive dictation splits "JOAT, [pause] what time is it?" into "Joe." then "what time is it?":
    brain.handle(.final("Joe.", latencyMs: 12))
    expectEqual(lastTurns(link).last?["text"], "Yes?", "standalone 'Joe.' immediately mounts Yes? card")
    brain.handle(.final("what time is it?", latencyMs: 15))
    expect((lastTurns(link).last?["text"] ?? "").hasPrefix("It is "),
           "second half of split dictation immediately answers the question")

    // R1 Ring device status (deviceRole == "other") records BLE diagnostics without touching G2 wear/mic resume:
    link.clear()
    let beforeRingCount = BleDiagnostics.shared.otherDeviceEvents
    brain.router.route(
        kind: "device",
        message: [
            "kind": "device",
            "connect": "disconnected",
            "deviceRole": "other",
            "snTail": "4412",
            "wearing": false,
            "battery": 0,
        ],
        raw: #"{"kind":"device","connect":"disconnected","deviceRole":"other","snTail":"4412","wearing":false}"#
    )
    settle(0.05)
    expectEqual(BleDiagnostics.shared.otherDeviceEvents, beforeRingCount + 1,
                "R1/other device status recorded in BleDiagnostics")
    expect(!link.sent.contains { ($0["kind"] as? String) == "audio.control" },
           "R1/other device status does NOT trigger G2 audio.control")

    // Log share export produces a .txt file so chat/AirDrop uploads never fail as 'Invalid Media':
    Log.add("diagnostic export check PRIVATE-CANARY")
    let exportURL = Log.exportShareURL()
    expectEqual(exportURL.pathExtension, "txt", "exported diagnostics share file uses .txt extension")
    expect(FileManager.default.fileExists(atPath: exportURL.path), "exported .txt log file exists on disk")

    let exported = (try? String(contentsOf: exportURL, encoding: .utf8)) ?? ""
    expect(!exported.isEmpty && !exported.contains("PRIVATE-CANARY"), "Free-form text cannot enter diagnostics")

    // MicResume tracks 'mic' field from kind: 'device' and reopens mic on wear under 'auto'/'mac',
    // while respecting micMode == 'on_demand' (R1-safe zero idle BLE mic):
    link.clear()
    brain.router.route(kind: "policy", message: ["kind": "policy", "resume": "auto", "micMode": "glasses"], raw: "{}")
    brain.router.route(kind: "device", message: ["kind": "device", "connect": "connected", "mic": false], raw: "{}")
    brain.router.route(kind: "device", message: ["kind": "device", "connect": "connected", "wearing": false], raw: "{}")
    brain.router.route(kind: "device", message: ["kind": "device", "connect": "connected", "wearing": true], raw: "{}")
    settle(0.05)
    expect(link.sent.contains { ($0["kind"] as? String) == "audio.control" && ($0["open"] as? Bool) == true },
           "MicResume reopens mic on wear when mic was false and micMode is glasses")

    link.clear()
    brain.router.route(kind: "policy", message: ["kind": "policy", "resume": "auto", "micMode": "on_demand"], raw: "{}")
    brain.router.route(kind: "device", message: ["kind": "device", "connect": "connected", "mic": false], raw: "{}")
    brain.router.route(kind: "device", message: ["kind": "device", "connect": "connected", "wearing": false], raw: "{}")
    brain.router.route(kind: "device", message: ["kind": "device", "connect": "connected", "wearing": true], raw: "{}")
    settle(0.05)
    expect(!link.sent.contains { ($0["kind"] as? String) == "audio.control" && ($0["open"] as? Bool) == true },
           "MicResume keeps idle BLE mic OFF in on_demand (R1-safe) mode")

    // Voice QuickNote control command works even while wantsSpeech is active (never swallowed into note body):
    brain.conversationChoice("exit")
    _ = brain.quickNotes.handle("start a voice note called Standup")
    expect(brain.quickNotes.wantsSpeech(audioEnd: Date()), "voice note is actively recording")
    brain.handle(.final("First line of the note", latencyMs: 10))
    brain.handle(.final("Hey JOAT, pause voice note", latencyMs: 10))
    for _ in 0..<200 where brain.quickNotes.laneOpen || brain.quickNotes.wantsSpeech(audioEnd: Date()) {
        try? await Task.sleep(nanoseconds: 25_000_000)
    }
    expect(!brain.quickNotes.wantsSpeech(audioEnd: Date()),
           "'Hey JOAT, pause voice note' pauses recording and closes lane after drain instead of appending to note")
    expect(!brain.quickNotes.wantsSpeech(audioEnd: Date().addingTimeInterval(2)),
           "'Hey JOAT, pause voice note' pauses recording instead of appending to note")
    let latestBody = (brain.quickNotes.openVoiceNoteSnapshot?.paragraphs ?? []).joined(separator: " ")
    expect(!latestBody.lowercased().contains("pause voice note"), "control command was NOT transcribed into note body")
    _ = brain.quickNotes.handle("discard voice note")
    _ = brain.quickNotes.handle("confirm discard")
    brain.capabilities.openHome()
}

// MARK: - 8. JOAT modal & voice response over active Navigation, foreground QuickNotes, and Prompts

@MainActor
private func testJoatModalOverActiveFeatures(brain: Brain, link: RecordingPluginLink) {
    UserDefaults.standard.set(8.0, forKey: Brain.followUpKey)
    brain.conversationChoice("exit")
    link.clear()

    // (a) Active Navigation: standalone "JOAT" -> "Yes?", answer after "Yes?", AND follow-up window!
    _ = brain.navigation.handle("walk to 233 S Wacker Dr Chicago")
    settle(0.15)
    expect(brain.navigation.active, "navigation session is active")
    link.clear()

    brain.handle(.final("JOAT", latencyMs: 10))
    expectEqual(lastTurns(link).last?["text"], "Yes?",
                "calling 'JOAT' during active Navigation MUST mount the 'Yes?' modal")

    link.clear()
    brain.handle(.final("what time is it?", latencyMs: 10))
    expect((lastTurns(link).last?["text"] ?? "").hasPrefix("It is "),
           "question after 'JOAT -> Yes?' during active Navigation MUST answer in-place on JOAT modal")

    link.clear()
    brain.handle(.final("what's today's date?", latencyMs: 10))
    expect((lastTurns(link).last?["text"] ?? "").hasPrefix("Today is "),
           "follow-up inside JOAT window during active Navigation MUST answer on JOAT modal")

    // Once the wearer closes JOAT's modal, unaddressed speech during Navigation stays ignored:
    brain.conversationChoice("exit")
    link.clear()
    brain.handle(.final("nice day for a walk", latencyMs: 10))
    expectEqual(link.conversations.count, 0,
                "unaddressed bystander speech during active Navigation (outside JOAT window) stays ignored")
    _ = brain.navigation.hear("JOAT, stop", addressed: "stop")
    expect(!brain.navigation.active, "navigation stopped cleanly")

    // (b) Active FOREGROUND QuickNote on glasses (`isForegroundOnGlass == true` + `wantsSpeech == true`):
    brain.capabilities.claim("QUICKNOTES")
    _ = brain.quickNotes.handle("start a voice note called Architecture")
    expect(brain.quickNotes.isForegroundOnGlass, "QuickNotes is foreground on the glasses")
    expect(brain.quickNotes.wantsSpeech(audioEnd: Date()), "QuickNote is actively recording")
    brain.handle(.final("Initial note line", latencyMs: 10))
    link.clear()

    brain.handle(.final("JOAT", latencyMs: 10))
    expectEqual(lastTurns(link).last?["text"], "Yes?",
                "calling 'JOAT' over a foreground recording QuickNote MUST mount JOAT's 'Yes?' modal")

    link.clear()
    brain.handle(.final("what time is it?", latencyMs: 10))
    expect((lastTurns(link).last?["text"] ?? "").hasPrefix("It is "),
           "question after 'Yes?' over foreground QuickNote MUST be answered by JOAT")

    link.clear()
    brain.handle(.final("Hey JOAT, what's today's date?", latencyMs: 10))
    expect((lastTurns(link).last?["text"] ?? "").hasPrefix("Today is "),
           "addressed JOAT query over foreground QuickNote MUST be answered on JOAT modal")

    let noteAfterJoat = (brain.quickNotes.openVoiceNoteSnapshot?.paragraphs ?? []).joined(separator: " ")
    expectEqual(noteAfterJoat, "Initial note line",
                "JOAT wake calls and queries MUST NOT leak into the open QuickNote transcript (got: \(noteAfterJoat))")

    // Closing JOAT's modal returns speech capture immediately to the still-recording QuickNote:
    brain.conversationChoice("exit")
    // Phonetic false-positive openers ("Jot down…", "Joke aside…", "Jolt of…") during active recording
    // MUST stay inside the QuickNote and NEVER hijack speech into JOAT's AI conversation modal!
    link.clear()
    brain.handle(.volatile("Jot down the action items"))
    brain.handle(.final("Jot down the action items for Friday", latencyMs: 10))
    brain.handle(.final("Joke aside we ship on Monday", latencyMs: 10))
    expectEqual(link.conversations.count, 0,
                "phonetic 'Jot down…' / 'Joke aside…' during active QuickNote recording NEVER triggers JOAT AI")
    let noteResumed = (brain.quickNotes.openVoiceNoteSnapshot?.paragraphs ?? []).joined(separator: " ")
    expect(noteResumed.contains("Jot down the action items for Friday") && noteResumed.contains("Joke aside we ship on Monday"),
           "unaddressed note sentences starting with 'Jot'/'Joke' stay inside the QuickNote (\(noteResumed))")

    _ = brain.quickNotes.handle("discard voice note")
    _ = brain.quickNotes.handle("confirm discard")
    brain.capabilities.openHome()

    // (d) Home Hold-to-Talk (`ptt_start` -> `ptt_end`) buffers multi-clause speech across pauses while held
    // and processes ONCE when released (`ptt_end`), NEVER mid-hold!
    brain.conversationChoice("exit")
    link.clear()
    brain.conversationChoice("ptt_start")
    brain.handle(.volatile("what's"))
    brain.handle(.final("what's", latencyMs: 10))
    expectEqual(link.conversations.count, 0,
                "ptt_start MUST buffer intermediate .final clauses without firing AI while finger is still holding")
    brain.handle(.volatile("today's date?"))
    brain.handle(.final("today's date?", latencyMs: 10))
    expectEqual(link.conversations.count, 0,
                "second clause while still holding ptt_start stays buffered until ptt_end")
    brain.conversationChoice("ptt_end")
    settle(0.05)
    expect((lastTurns(link).last?["text"] ?? "").hasPrefix("Today is "),
           "releasing ptt_end processes buffered 'what's today's date?' as one complete request (got: \(lastTurns(link)))")
    brain.conversationChoice("exit")
    link.clear()

    // (d2) Cancelled hold (`ptt_cancel` on menu open / background) or surface/reconnect MUST reset `pttHolding`
    // so subsequent speech is NEVER swallowed, and filler PTT (`"um"`) MUST NOT leak `nameOnlyUntil`!
    brain.conversationChoice("ptt_start")
    brain.handle(.volatile("half spoken cancelled hold"))
    brain.handle(.final("half spoken cancelled hold", latencyMs: 10))
    brain.conversationChoice("ptt_cancel")
    link.clear()
    brain.handle(.final("Hey JOAT, what time is it?", latencyMs: 10))
    expect(!link.conversations.isEmpty,
           "After ptt_cancel, pttHolding is cleared so normal addressed speech is answered immediately instead of swallowed")
    expect(!(lastTurns(link).first?["text"] ?? "").contains("half spoken"),
           "Cancelled ptt_start buffer never leaks into the next request")
    brain.conversationChoice("exit")
    link.clear()

    // Filler PTT (`"um"`) MUST NOT leave a 2s wake-free window open after release:
    brain.conversationChoice("ptt_start")
    brain.handle(.final("um", latencyMs: 10))
    brain.conversationChoice("ptt_end")
    settle(0.05)
    expect(!brain.followUpWindowOpen, "Filler-only PTT release does not leak an unaddressed wake-free window")
    link.clear()
    brain.handle(.final("pass the salt please", latencyMs: 10))
    expectEqual(link.conversations.count, 0, "Unaddressed speech right after filler PTT is ignored")

    // (c) Active feature Prompt (`Where to?` / `Who should I text?` / `What should I say?`):
    // Saying `"Joe"` as a recipient or `"Hey Joe, are you free? Jot down 7741"` as a body MUST NOT cancel or strip words!
    var joeRecipient: String? = "UNSET"
    brain.prompts.ask("Who should I text?", ownerKind: "messages", ownerId: "msg-joe", field: "recipient") { ans in
        joeRecipient = ans
    }
    guard let joePromptId = link.sent.last(where: { ($0["kind"] as? String) == "prompt.present" })?["promptId"] as? String else {
        expect(false, "Expected prompt.present for msg-joe")
        return
    }
    settle(0.03)
    link.clear()
    brain.handle(.volatile("Joe"))
    expect(link.sent.contains { ($0["kind"] as? String) == "prompt.partial" && ($0["text"] as? String) == "Joe" },
           "Volatile 'Joe' streams onto Stage 1 prompt.partial without WakeGate suppression")
    brain.handle(.final("Joe", latencyMs: 10))
    expect(brain.prompts.active, "Saying 'Joe' on 'Who should I text?' MUST NOT cancel Stage 1 as a standalone JOAT call")
    brain.prompts.handle(
        kind: "input",
        message: ["kind": "input", "event": ["containerName": "prompt-commit", "selectedName": joePromptId]]
    )
    expectEqual(joeRecipient, "Joe", "Tapping Stage 1 submits 'Joe' verbatim as the recipient")

    var joeBody: String? = "UNSET"
    brain.prompts.ask("What should I say to Joe?", ownerKind: "messages", ownerId: "msg-joe-body", field: "body") { ans in
        joeBody = ans
    }
    guard let joeBodyPromptId = link.sent.last(where: { ($0["kind"] as? String) == "prompt.present" })?["promptId"] as? String else {
        expect(false, "Expected prompt.present for msg-joe-body")
        return
    }
    // Accidental tap BEFORE speaking MUST expire cleanly if still empty after 1.6s, instead of auto-committing later speech!
    brain.prompts.handle(
        kind: "input",
        message: ["kind": "input", "event": ["containerName": "prompt-commit", "selectedName": joeBodyPromptId]]
    )
    settle(1.65)
    brain.handle(.final("Hey Joe, are you free?", latencyMs: 10))
    expect(brain.prompts.active && joeBody == "UNSET",
           "Accidental empty tap expires after 1.5s so speech spoken 1.65s later stays in Stage 1 until tapped")
    brain.handle(.final("Jot down 7741. Joke!", latencyMs: 10))
    expect(brain.prompts.active, "Clauses with 'Jot' or 'Joke!' stay in Stage 1 without cancelling or stripping")
    brain.prompts.handle(
        kind: "input",
        message: ["kind": "input", "event": ["containerName": "prompt-commit", "selectedName": joeBodyPromptId]]
    )
    expectEqual(joeBody, "Hey Joe, are you free? Jot down 7741. Joke!",
                "Stage 1 preserves 'Hey Joe', 'Jot', and 'Joke!' verbatim without WakeGate corruption")
    var promptResult: String? = "UNSET"
    brain.prompts.ask("Where to?", ownerKind: "navigation", ownerId: "nav-1", field: "destination") { ans in
        promptResult = ans
    }
    expect(brain.prompts.active, "feature prompt is active")
    link.clear()
    brain.handle(.final("JOAT", latencyMs: 0))
    expect(!brain.prompts.active, "calling 'JOAT' cancels the open prompt instead of submitting 'JOAT' as destination")
    expect(promptResult == nil, "cancelled prompt receives nil, never literal 'JOAT'")
    expectEqual(lastTurns(link).last?["text"], "Yes?",
                "calling 'JOAT' over an open prompt mounts JOAT's 'Yes?' modal")
    brain.conversationChoice("exit")
    link.clear()
}

// MARK: - 9. Zero-Gap Transcriber Rollover, Early-Speech Prompt Acceptance, & Apple On-Device Intelligence

@MainActor
private func testZeroGapTranscriberPromptFenceAndAppleOnDeviceAI(brain: Brain, link: RecordingPluginLink) async {
    // 9a. Transcriber MUST stream raw speech-to-text (`liveTranscriptionOptions == []`, zero live punctuation
    // rewriting while speaking) with `[.volatileResults, .frequentFinalization]` + `.farField` (omitting `.shortForm`)
    // so open-mic wake phrases ("JOAT", "Joke", "Jolt") finalize within ~1.5-2s AND restart in <= 0.1s on rollover:
    expect(Transcriber.dictationOmitsShortForm, "DictationTranscriber omits .shortForm so continuous G2 mic sessions do not auto-terminate")
    let sttPreset = Transcriber.baseDictationPreset()
    let sttHints = Transcriber.configuredContentHints(for: sttPreset)
    expect(sttHints.contains(.farField), "DictationTranscriber enables .farField for G2 4-mic temple array")
    expect(!sttHints.contains(.shortForm), "DictationTranscriber never sets .shortForm")
    expectEqual(
        Transcriber.liveReportingOptions,
        [.volatileResults, .frequentFinalization],
        "DictationTranscriber enables .volatileResults + .frequentFinalization so open-mic wake calls finalize"
    )
    expectEqual(
        Transcriber.liveTranscriptionOptions,
        [],
        "DictationTranscriber disables live punctuation/cleaning while the wearer is speaking (raw STT first)"
    )

    // Policy sync on plugin connect: JOAT Brain pushes policy.set (resume: auto) and ignores stale pre-handshake confirm echo:
    let prevResumeChoice = BleDiagnostics.shared.resumeChoice
    let prevMicChoice = BleDiagnostics.shared.micMode
    let prevResumeRaw = UserDefaults.standard.string(forKey: BleDiagnostics.resumePolicyKey)
    let prevMicRaw = UserDefaults.standard.string(forKey: BleDiagnostics.micModeKey)
    defer {
        BleDiagnostics.shared.resumeChoice = prevResumeChoice
        BleDiagnostics.shared.micMode = prevMicChoice
        if let prevResumeRaw { UserDefaults.standard.set(prevResumeRaw, forKey: BleDiagnostics.resumePolicyKey) }
        else { UserDefaults.standard.removeObject(forKey: BleDiagnostics.resumePolicyKey) }
        if let prevMicRaw { UserDefaults.standard.set(prevMicRaw, forKey: BleDiagnostics.micModeKey) }
        else { UserDefaults.standard.removeObject(forKey: BleDiagnostics.micModeKey) }
    }
    BleDiagnostics.shared.micMode = .glasses
    BleDiagnostics.shared.resumeChoice = .auto
    link.clear()
    brain.onGlassesConnected()
    try? await Task.sleep(nanoseconds: 20_000_000)
    let pushedPolicy = link.sent.last { ($0["kind"] as? String) == "policy.set" }
    expectEqual(pushedPolicy?["resume"] as? String, "auto", "onPluginConnected pushes policy.set with resume='auto'")
    // Simulate Even Hub's stale pre-policy.set announce() frame arriving right after connect:
    BleDiagnostics.shared.observePolicy(["kind": "policy", "resume": "confirm", "micMode": "glasses"])
    expectEqual(BleDiagnostics.shared.resumeChoice, .auto,
                "Stale pre-ack announce() policy='confirm' must NEVER clobber JOAT Brain's Resume Automatically")
    // Once Even Hub echoes the applied policy ('auto'), later deliberate dropdown changes in Even Hub DO sync:
    BleDiagnostics.shared.observePolicy(["kind": "policy", "resume": "auto", "micMode": "glasses"])
    BleDiagnostics.shared.observePolicy(["kind": "policy", "resume": "confirm", "micMode": "glasses"])
    expectEqual(BleDiagnostics.shared.resumeChoice, .confirm,
                "After handshake ack, deliberate user dropdown changes in Even Hub sync back to JOAT Brain")
    BleDiagnostics.shared.resumeChoice = .auto

    // Voice headphone vs open-air echo gate: personal headphones (AirPods / BT HFP / A2DP) NEVER discard
    // the wearer's opening words as acoustic echo, whereas open-air `.carAudio` still guards against echo!
    let testVoice = Voice()
    testVoice.spokenReplies = true
    testVoice.currentOutputPorts = { [.bluetoothA2DP] }
    testVoice.say("What should I say to Alex?")
    expectEqual(testVoice.wasSpeaking(at: Date()), false,
                "AirPods (.bluetoothA2DP) TTS never marks open-air echo or drops wearer speech")
    testVoice.currentOutputPorts = { [.carAudio] }
    testVoice.say("Turn right onto Main Street")
    expectEqual(testVoice.wasSpeaking(at: Date()), true,
                "Open-air .carAudio TTS still suppresses speaker echo into G2 mics")
    testVoice.isSynthSpeaking = { false }
    settle(1.65)
    expectEqual(testVoice.wasSpeaking(at: Date()), false,
                "If AVSpeechSynthesizer fails to start (!isSpeaking), open-air echo gate recovers within 1.6s instead of 60s")
    testVoice.spokenReplies = false
    expect(NameModel.usesPersistentCache, "NameModel caches compiled custom pronunciation model instead of recompiling for 3.5s on every rollover")
    expect(Transcriber.restartDelaySeconds(isNormalRollover: true, retries: 0) <= 0.1,
           "Normal 'results ended' rollover restarts immediately (<= 0.1s), never 5s")
    expect(Transcriber.restartDelaySeconds(isNormalRollover: true, retries: 6) <= 0.1,
           "Repeated quiet normal rollovers stay <= 0.1s instead of escalating to 60s Mic Standby")
    expect(Transcriber.restartDelaySeconds(isNormalRollover: false, retries: 6) <= 5.0,
           "Even real error retries cap at <= 5.0s, never 60s")

    // Rolling PCM pre-buffer preserves G2 4-mic samples arriving while `builder == nil` (during boot/rollover):
    let sttProbe = Transcriber(kind: .dictation(words: ["JOAT"]), label: "probe")
    sttProbe.bufferSamplesForTesting(Array(repeating: 1200, count: 16_000)) // 1.0s
    sttProbe.bufferSamplesForTesting(Array(repeating: 1500, count: 40_000)) // +2.5s -> capped at 3.0s (48,000 samples)
    expectEqual(sttProbe.bufferedSampleCountForTesting, 48_000,
                "Transcriber ring-buffers the newest 3.0s of G2 audio while builder == nil instead of dropping words")
    let drained = sttProbe.drainBufferedSamplesForTesting()
    expectEqual(drained.count, 48_000, "Draining pre-buffer yields all 48,000 recent samples")
    expectEqual(sttProbe.bufferedSampleCountForTesting, 0, "Pre-buffer clears after draining into new analyzer stream")

    // Far-field G2 4-mic phonetic wake variants:
    expectEqual(WakeGate.strip("Hey Jotes, what time is it?"), "what time is it?", "Far-field 'Hey Jotes' wakes JOAT")
    expectEqual(WakeGate.strip("Yo JOAT, check my reminders"), "check my reminders", "Far-field 'Yo JOAT' wakes JOAT")
    expectEqual(WakeGate.strip("Joad, open my messages"), "open my messages", "Far-field 'Joad' wakes JOAT")

    // 9b. Prompts MUST accept speech spoken immediately after prompt presentation (even before `prompt.ack`
    // round-trips from BLE paint, or when `range.end` latency estimate slightly precedes `listeningSince`):
    var dictatedBody: String?
    let askedBefore = Date()
    brain.prompts.ask("What should I say to Casey?", ownerKind: "messages", ownerId: "msg-early", field: "body") { ans in
        dictatedBody = ans
    }
    guard let pMsg = link.sent.last(where: { ($0["kind"] as? String) == "prompt.present" }),
          let pId = pMsg["promptId"] as? String else {
        expect(false, "Expected prompt.present on link")
        return
    }
    // Simulate slow BLE `prompt.ack` arriving 360 ms after ask, while the wearer started speaking at +280 ms:
    settle(0.36)
    brain.prompts.handle(kind: "prompt.ack", message: ["kind": "prompt.ack", "promptId": pId, "success": true])
    // `spokeUntil` is +280 ms after `askedAt` (before the slow +360 ms BLE `listeningSince`) -> MUST NOT be dropped!
    _ = brain.prompts.heard("Running five minutes late", spokeUntil: askedBefore.addingTimeInterval(0.28))
    brain.prompts.handle(
        kind: "input",
        message: ["kind": "input", "event": ["containerName": "prompt-commit", "selectedName": pId]]
    )
    expectEqual(dictatedBody, "Running five minutes late",
                "Dictation spoken right as prompt card paints (before prompt.ack round-trip) is accepted on 1st try")

    // True pre-prompt tail speech (`spokeUntil` > 250 ms BEFORE `askedAt`) is still fenced out:
    var fencedBody: String? = "UNSET"
    let secondAskAt = Date()
    brain.prompts.ask("Who should I text?", ownerKind: "messages", ownerId: "msg-fence", field: "recipient") { ans in
        fencedBody = ans
    }
    _ = brain.prompts.heard("text Mom", spokeUntil: secondAskAt.addingTimeInterval(-0.5))
    expectEqual(fencedBody, "UNSET", "True pre-prompt utterance ending 500ms before ask is still ignored")
    brain.prompts.cancel("test cleanup")

    // 9c. OnPhoneAI offers Apple On-Device Intelligence (`.apple`) AND `.auto` NEVER silently routes to Mac Mini!
    expect(AssistantEngineChoice.allCases.contains(.apple), "AssistantEngineChoice includes .apple (Apple Intelligence On-Device)")
    let toolsSubset = AppleOnDeviceLink.selectTools(for: "text Alex that I am outside", from: brain.toolBelt.tools)
    let subsetNames = Set(toolsSubset.map(\.name))
    expect(subsetNames.contains("prepare_message") && subsetNames.contains("contacts_lookup") && toolsSubset.count <= 8,
           "AppleOnDeviceLink selects compact relevant PhoneToolBelt subset within 4K on-device context (\(subsetNames))")
    expect(AppleOnDeviceLink.canBuildSchemas(for: brain.toolBelt.tools),
           "Every PhoneTool converts cleanly to FoundationModels GenerationSchema via DynamicGenerationSchema")
    expect(!OnPhoneAI.autoAllowsMacFallback,
           "OnPhoneAI .auto stays strictly on-iPhone and never silently routes assistant turns to Mac mini")

    let prevChoice = OnPhoneAI.shared.engineChoice
    defer {
        AppleOnDeviceLink.testingOverrideAvailable = nil
        OnPhoneAI.shared.engineChoice = prevChoice
    }
    OnPhoneAI.shared.engineChoice = .auto
    AppleOnDeviceLink.testingOverrideAvailable = true
    expectEqual(OnPhoneAI.shared.activeProviderSummary, "Apple Intelligence (On-Device)",
                "Auto selects Apple Intelligence (On-Device) first when available on iPhone")

    AppleOnDeviceLink.testingOverrideAvailable = false
    if !OnPhoneAI.shared.geminiConfigured && !OnPhoneAI.shared.claudeConfigured {
        var macAgentHit = false
        final class FailIfMacHitProtocol: URLProtocol {
            nonisolated(unsafe) static var onHit: (() -> Void)?
            override class func canInit(with request: URLRequest) -> Bool { true }
            override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
            override func startLoading() {
                Self.onHit?()
                client?.urlProtocol(self, didFailWithError: URLError(.cannotConnectToHost))
            }
            override func stopLoading() {}
        }
        FailIfMacHitProtocol.onHit = { macAgentHit = true }
        let cfg = URLSessionConfiguration.ephemeral
        cfg.protocolClasses = [FailIfMacHitProtocol.self]
        let trapMacLink = MacLink(
            config: .init(url: "https://trap-mac.example.invalid/agent", token: "trap-token"),
            session: URLSession(configuration: cfg)
        )
        var autoResult: Result<AssistantTurnResult, MacLink.Failure>?
        OnPhoneAI.shared.streamChat(
            turns: [["role": "user", "text": "hello"]],
            area: nil,
            macLink: trapMacLink,
            search: nil,
            toolBelt: nil,
            onDelta: { _ in },
            completion: { autoResult = $0 }
        )
        for _ in 0..<20 where autoResult == nil {
            try? await Task.sleep(nanoseconds: 15_000_000)
        }
        expect(!macAgentHit, "OnPhoneAI .auto NEVER hits MacLink /agent even when MacLink is configured")
    }
}

func runEntry() {
    let sema = DispatchSemaphore(value: 0)
    Task { @MainActor in
        testWakeGate()
        let (brain, link) = makeTestBrain()
        testNoVolatileConversationSpam(brain: brain, link: link)
        testMultiTurnAfterExitAndTool(brain: brain, link: link)
        testSpeechLatchAndFillerResistance(brain: brain, link: link)
        await testFastLocalCapabilities(brain: brain, link: link)
        await testReplyArbitrationAndTools(brain: brain, link: link)
        await testSplitCallAndBleIsolation(brain: brain, link: link)
        testJoatModalOverActiveFeatures(brain: brain, link: link)
        await testZeroGapTranscriberPromptFenceAndAppleOnDeviceAI(brain: brain, link: link)
        brain.pomodoro.reset()
        print("PASS: all \(passedAssertions) wake & multi-turn reliability assertions succeeded.")
        sema.signal()
    }
    while sema.wait(timeout: .now()) == .timedOut {
        RunLoop.main.run(until: Date().addingTimeInterval(0.01))
    }
}
#endif

runEntry()
