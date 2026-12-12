#!/usr/bin/env swift
// Adversarial Failure-Mode & Hostile-SDK Test Suite for Enterprise G2 Direct BLE.
//
// Designed explicitly to catch REAL hardware malfunctions (Overview return crash,
// orphaned updateImage on failed rebuildPage, stale image hash poisoning, slow
// left-panel BLE chunking, JOAT unprompted activation, JOAT tap-away resurrection
// loop, and missing iOS standalone permissions) — including negative-control
// assertions proving the mock SDK itself fails loudly when firmware rules break.

#if !JOAT_COMPILED_WITH_SOURCES
import Foundation

let scriptURL = URL(fileURLWithPath: CommandLine.arguments[0]).standardizedFileURL
let repoRoot = scriptURL.deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
let sourcesDir = repoRoot.appendingPathComponent("apps/ios-companion/Sources")

let fm = FileManager.default
guard let allFiles = try? fm.contentsOfDirectory(at: sourcesDir, includingPropertiesForKeys: nil) else {
    fputs("error: cannot list \(sourcesDir.path)\n", stderr)
    exit(1)
}

let tmpDir = fm.temporaryDirectory.appendingPathComponent("joat_failmode_\(ProcessInfo.processInfo.processIdentifier)")
try? fm.createDirectory(at: tmpDir, withIntermediateDirectories: true)
defer { try? fm.removeItem(at: tmpDir) }

var swiftSources: [String] = []
for url in allFiles where url.pathExtension == "swift" {
    if url.lastPathComponent == "JOATBrainApp.swift" {
        let src = (try? String(contentsOf: url, encoding: .utf8)) ?? ""
        let stripped = src.replacingOccurrences(of: "@main\n", with: "")
        let out = tmpDir.appendingPathComponent("JOATBrainApp_NoMain.swift")
        try! stripped.write(to: out, atomically: true, encoding: .utf8)
        swiftSources.append(out.path)
    } else {
        swiftSources.append(url.path)
    }
}
swiftSources.sort()

let mainSwift = tmpDir.appendingPathComponent("main.swift")
try! Data(contentsOf: scriptURL).write(to: mainSwift)
swiftSources.append(mainSwift.path)

let sdkOut = Process()
sdkOut.executableURL = URL(fileURLWithPath: "/usr/bin/xcrun")
sdkOut.arguments = ["--sdk", "iphonesimulator", "--show-sdk-path"]
let sdkPipe = Pipe()
sdkOut.standardOutput = sdkPipe
try! sdkOut.run()
let sdkData = sdkPipe.fileHandleForReading.readDataToEndOfFile()
sdkOut.waitUntilExit()
let iosSimSDK = String(data: sdkData, encoding: .utf8)!
    .trimmingCharacters(in: .whitespacesAndNewlines)

let binPath = tmpDir.appendingPathComponent("failure_modes_runner").path
let compile = Process()
compile.executableURL = URL(fileURLWithPath: "/usr/bin/xcrun")
compile.arguments = [
    "swiftc",
    "-sdk", iosSimSDK,
    "-target", "arm64-apple-ios26.0-simulator",
    "-swift-version", "5",
    "-suppress-warnings",
    "-DDEBUG",
    "-DJOAT_COMPILED_WITH_SOURCES",
    "-o", binPath,
] + swiftSources
try! compile.run()
compile.waitUntilExit()
guard compile.terminationStatus == 0 else { exit(compile.terminationStatus) }

let simList = Process()
simList.executableURL = URL(fileURLWithPath: "/usr/bin/xcrun")
simList.arguments = ["simctl", "list", "devices", "booted", "-j"]
let simPipe = Pipe()
simList.standardOutput = simPipe
try! simList.run()
let simData = simPipe.fileHandleForReading.readDataToEndOfFile()
simList.waitUntilExit()
var bootedUDID = "booted"
if let obj = try? JSONSerialization.jsonObject(with: simData) as? [String: Any],
   let devs = obj["devices"] as? [String: [[String: Any]]] {
    for (_, list) in devs {
        if let first = list.first(where: { ($0["state"] as? String) == "Booted" }),
           let udid = first["udid"] as? String {
            bootedUDID = udid
            break
        }
    }
}

let run = Process()
run.executableURL = URL(fileURLWithPath: "/usr/bin/xcrun")
run.arguments = ["simctl", "spawn", bootedUDID, binPath, repoRoot.path]
try! run.run()
run.waitUntilExit()
exit(run.terminationStatus)

#else
import Foundation

private var passed = 0
private var failed = 0
private var failureLog: [String] = []

private func check(_ cond: @autoclosure () -> Bool, _ msg: String) {
    if cond() {
        passed += 1
        print("  [PASS] \(msg)")
    } else {
        failed += 1
        failureLog.append(msg)
        print("  [FAIL] \(msg)")
    }
}

@MainActor
private func waitAsync(_ seconds: TimeInterval) async {
    try? await Task.sleep(nanoseconds: UInt64(max(0.005, seconds) * 1_000_000_000))
}

/// Hostile G2 SDK mock that mirrors REAL `EvenDevicesSDK` `G2EvenHubSession` &
/// `G2EvenHubCommands` strict firmware contracts:
/// - Tracks active `PageDefinition` container IDs/names/kinds (`G2EvenHubCommands.swift:206`).
/// - Rejects `updateImage` / `updateText` whose `containerId`/`containerName` does not exist
///   on the currently mounted page with `.invalidArguments` and logs a `protocolViolations` entry.
/// - Rejects `createPage` when a page is already active with `.busy`.
/// - Supports scripted failures (`failNextCommand`), delayed completions (`holdNextImage`),
///   and records exact timestamps and command order.
@MainActor
final class HostileEvenHubMockSDK: G2NativeSDKProtocol {
    struct RecordedCommand {
        let name: String
        let parameters: [String: Any]
        let at: Date
        let result: Result<[String: Any], EnterpriseCommandError>
    }

    var onEvent: ((EnterpriseConnectionEvent) -> Void)?
    var onBusinessEvent: ((EnterpriseBusinessFrameEvent) -> Void)?
    var onEvenHubEvent: ((EnterpriseHubEvent) -> Void)?
    var onOtaEvent: ((EnterpriseOtaProgressEvent) -> Void)?

    var commands: [RecordedCommand] = []
    var protocolViolations: [String] = []
    var activeContainers: [Int: (name: String, kind: String)] = [:]
    var hasActivePage = false

    // Fault injection knobs
    var failNextCommandName: String?
    var failNextError: EnterpriseCommandError = .deviceRejected
    var holdNextImageContainerId: Int?
    var heldImageCompletion: (() -> Void)?

    func updateLicensesData(_ jsonData: Data) throws {}
    func scan() {}
    func stopScan() {}
    func connectG2(serialNumber: String, leftEndpoint: UUID?, rightEndpoint: UUID?) {}
    func disconnect() {
        hasActivePage = false
        activeContainers.removeAll()
    }
    func syncTime(completion: @escaping (Result<Void, Error>) -> Void) {
        completion(.success(()))
    }

    func executeEvenHubCommand(
        name: String,
        parameters: [String: Any],
        completion: @escaping (Result<[String: Any], EnterpriseCommandError>) -> Void
    ) {
        let now = Date()

        // Scripted fault injection
        if let target = failNextCommandName, target == name {
            failNextCommandName = nil
            let err = failNextError
            commands.append(RecordedCommand(name: name, parameters: parameters, at: now, result: .failure(err)))
            completion(.failure(err))
            return
        }

        // Strict G2EvenHubSession + G2EvenHubCommands validation
        switch name {
        case "createPage":
            if hasActivePage {
                let msg = "createPage called while page already active (real SDK throws .busy!)"
                protocolViolations.append(msg)
                commands.append(RecordedCommand(name: name, parameters: parameters, at: now, result: .failure(.busy)))
                completion(.failure(.busy))
                return
            }
            hasActivePage = true
            activeContainers = Self.extractContainers(from: parameters)
            commands.append(RecordedCommand(name: name, parameters: parameters, at: now, result: .success(["command": name])))
            completion(.success(["command": name]))

        case "rebuildPage":
            guard hasActivePage else {
                let msg = "rebuildPage called without active page"
                protocolViolations.append(msg)
                commands.append(RecordedCommand(name: name, parameters: parameters, at: now, result: .failure(.notReady)))
                completion(.failure(.notReady))
                return
            }
            activeContainers = Self.extractContainers(from: parameters)
            commands.append(RecordedCommand(name: name, parameters: parameters, at: now, result: .success(["command": name])))
            completion(.success(["command": name]))

        case "updateImage", "updateText":
            let cid = (parameters["containerId"] as? Int) ?? -1
            let cname = (parameters["containerName"] as? String) ?? ""
            let expectedKind = name == "updateImage" ? "image" : "text"
            guard hasActivePage,
                  let existing = activeContainers[cid],
                  existing.name == cname,
                  existing.kind == expectedKind else {
                let msg = "ORPHANED \(name) for containerId=\(cid) name='\(cname)' not in active page \(activeContainers)"
                protocolViolations.append(msg)
                commands.append(RecordedCommand(name: name, parameters: parameters, at: now, result: .failure(.invalidArguments)))
                completion(.failure(.invalidArguments))
                return
            }
            if name == "updateImage", let holdId = holdNextImageContainerId, holdId == cid {
                holdNextImageContainerId = nil
                commands.append(RecordedCommand(name: name, parameters: parameters, at: now, result: .success(["command": name, "held": true])))
                heldImageCompletion = { completion(.success(["command": name])) }
                return
            }
            commands.append(RecordedCommand(name: name, parameters: parameters, at: now, result: .success(["command": name])))
            completion(.success(["command": name]))

        case "shutdownPage":
            hasActivePage = false
            activeContainers.removeAll()
            commands.append(RecordedCommand(name: name, parameters: parameters, at: now, result: .success(["command": name])))
            completion(.success(["command": name]))

        default:
            commands.append(RecordedCommand(name: name, parameters: parameters, at: now, result: .success(["command": name])))
            completion(.success(["command": name]))
        }
    }

    func sendBusinessCommand(
        side: EnterpriseTempleSide,
        serviceRaw: UInt8,
        payload: Data,
        completion: @escaping (Result<Data, Error>) -> Void
    ) { completion(.success(Data())) }
    func startOta(firmware: Data, targetVersion: String) throws -> Int64 { 1 }
    func cancelOta(operationId: Int64) {}

    private static func extractContainers(from params: [String: Any]) -> [Int: (name: String, kind: String)] {
        var map: [Int: (name: String, kind: String)] = [:]
        for (key, kind) in [("textObjects", "text"), ("listObjects", "list"), ("imageObjects", "image")] {
            for obj in (params[key] as? [[String: Any]]) ?? [] {
                if let id = obj["containerId"] as? Int, let name = obj["containerName"] as? String {
                    map[id] = (name, kind)
                }
            }
        }
        return map
    }
}

@MainActor
private func makeHarness(micMode: String = "glasses") async -> (
    sdk: HostileEvenHubMockSDK,
    session: EnterpriseG2SessionManager,
    link: EnterpriseGlassesLink,
    mux: GlassesLinkMultiplexer,
    brain: Brain,
    leftID: UUID,
    cleanup: () -> Void
) {
    let tmpDir = FileManager.default.temporaryDirectory
        .appendingPathComponent("joat-fm-\(UUID().uuidString)", isDirectory: true)
    try? FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
    let sig64 = Data(repeating: 0xAB, count: 64).base64EncodedString()
    let lic = "{\"format\":\"enterprise-sdk-license-v1\",\"app_id\":\"com.joat.brain\",\"licenses\":[{\"sn\":\"G2SN0012345678\",\"signature\":\"\(sig64)\"}]}".data(using: .utf8)!
    let store = EnterpriseLicenseStore(documentsDirectory: tmpDir, bundle: .main)
    _ = try? store.saveImportedLicense(jsonData: lic)

    let prevChoice = JOATSettings.shared.enterprise.transportChoice
    let prevMic = JOATSettings.shared.mic.mode
    JOATSettings.shared.enterprise.transportChoice = .enterprise
    JOATSettings.shared.mic.mode = (micMode == "on_demand") ? .onDemand : .glasses

    let sdk = HostileEvenHubMockSDK()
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
    let loopback = LoopbackServer(port: 0)
    let mux = GlassesLinkMultiplexer(enterprise: link, loopback: loopback, settings: .shared)
    let brain = Brain(server: loopback, stt: Transcriber(), shadow: nil, voice: Voice(), multiplexer: mux)

    let leftID = UUID(), rightID = UUID()
    for (side, ep): (EnterpriseTempleSide?, UUID?) in [(.left, leftID), (.right, rightID), (nil, nil)] {
        sdk.onEvent?(EnterpriseConnectionEvent(
            namespace: EnterpriseG2SessionManager.namespace, serialNumber: "G2SN0012345678",
            side: side, endpointID: ep, sessionGeneration: 1, attemptGeneration: 1, phase: .ready, failure: nil
        ))
    }
    await waitAsync(0.25)

    let cleanup = {
        JOATSettings.shared.enterprise.transportChoice = prevChoice
        JOATSettings.shared.mic.mode = prevMic
        try? FileManager.default.removeItem(at: tmpDir)
    }
    return (sdk, session, link, mux, brain, leftID, cleanup)
}

@MainActor
private func sendHub(_ sdk: HostileEvenHubMockSDK, leftID: UUID, phase: String = "active", event: String?, details: [String: Any] = [:], hb: inout UInt32) {
    hb += 1
    if phase == "failed" || phase == "closed" {
        sdk.hasActivePage = false
        sdk.activeContainers = [:]
    }
    sdk.onEvenHubEvent?(EnterpriseHubEvent(
        namespace: EnterpriseG2SessionManager.namespace, serialNumber: "G2SN0012345678",
        endpointID: leftID, side: "left", sessionGeneration: 1, attemptGeneration: 1,
        operation: UInt64(hb), phase: phase, event: event, failure: phase == "failed" ? "timedOut" : nil,
        heartbeatCount: hb, details: details
    ))
}

@MainActor
private func runAllFailureModeTests(repoRoot: String) async {
    print("=== TEST 0: Negative-Control Proof (Hostile SDK catches firmware violations) ===")
    do {
        let probe = HostileEvenHubMockSDK()
        var err1: EnterpriseCommandError?
        probe.executeEvenHubCommand(name: "createPage", parameters: ["widgetId": 1, "textObjects": [["containerId": 1, "containerName": "a"]]]) { _ in }
        probe.executeEvenHubCommand(name: "createPage", parameters: ["widgetId": 1, "textObjects": [["containerId": 1, "containerName": "a"]]]) {
            if case .failure(let e) = $0 { err1 = e }
        }
        var err2: EnterpriseCommandError?
        probe.executeEvenHubCommand(name: "updateImage", parameters: ["containerId": 19, "containerName": "home-top", "data": Data([1, 2, 3])]) {
            if case .failure(let e) = $0 { err2 = e }
        }
        check(err1 == .busy && err2 == .invalidArguments && probe.protocolViolations.count == 2,
              "Negative-control: HostileEvenHubMockSDK MUST fail loudly on duplicate createPage and orphaned updateImage (violations=\(probe.protocolViolations.count))")
    }

    print("\n=== TEST 1: Returning to Overview + Brain hud.rebuild MUST NOT double-rebuild or re-upload 8 images ===")
    do {
        let h = await makeHarness()
        defer { h.cleanup() }
        var hb: UInt32 = 1
        // Open Messages list (no home-top / home-bot containers)
        h.link.send([
            "kind": "hud.list", "title": "MESSAGES", "requestId": "m-1",
            "items": ["Alex: On my way", "Sam: Lunch?"], "hint": "tap: open · 2x tap: home",
        ])
        await waitAsync(0.25)
        let startIdx = h.sdk.commands.count
        h.sdk.protocolViolations.removeAll()

        // Wearer double-taps Back to Home AND Brain echoes hud.rebuild 20ms later (exact real-world sequence!)
        sendHub(h.sdk, leftID: h.leftID, event: "doubleClick", hb: &hb)
        await waitAsync(0.02)
        h.link.send(["kind": "hud.rebuild", "layout": "default"])
        await waitAsync(0.45)

        let slice = Array(h.sdk.commands[startIdx...])
        let creates = slice.filter { $0.name == "createPage" }.count
        let rebuilds = slice.filter { $0.name == "rebuildPage" }.count
        let images = slice.filter { $0.name == "updateImage" }.count
        check(creates == 0, "Returning to Overview must emit 0 createPage commands (got \(creates))")
        check(rebuilds == 1, "doubleClick Back + hud.rebuild must emit exactly 1 rebuildPage, not a double-rebuild storm (got \(rebuilds))")
        check(images <= 4, "doubleClick Back + hud.rebuild must emit <= 4 updateImage commands, not 8 (got \(images))")
        check(h.sdk.protocolViolations.isEmpty, "Zero SDK protocol violations returning to Overview (got \(h.sdk.protocolViolations))")
    }

    print("\n=== TEST 2: Failed rebuildPage to Overview MUST NOT send orphaned updateImage against old PageDefinition ===")
    do {
        let h = await makeHarness()
        defer { h.cleanup() }
        var hb: UInt32 = 1
        h.link.send([
            "kind": "hud.list", "title": "MESSAGES", "requestId": "m-2",
            "items": ["Alex: Gate changed"], "hint": "tap: open · 2x tap: home",
        ])
        await waitAsync(0.25)
        h.sdk.protocolViolations.removeAll()
        let startIdx = h.sdk.commands.count

        // Inject firmware rejection on the rebuildPage back to Home!
        h.sdk.failNextCommandName = "rebuildPage"
        h.sdk.failNextError = .deviceRejected
        sendHub(h.sdk, leftID: h.leftID, event: "doubleClick", hb: &hb)
        await waitAsync(0.35)

        let slice = Array(h.sdk.commands[startIdx...])
        let orphanedImages = slice.filter { $0.name == "updateImage" && (($0.parameters["containerName"] as? String) == "home-top" || ($0.parameters["containerName"] as? String) == "home-bot") }
        check(orphanedImages.isEmpty, "After failed rebuildPage, scheduler MUST purge pending Home images (got \(orphanedImages.count) orphaned uploads)")
        check(h.sdk.protocolViolations.isEmpty, "Failed rebuildPage must produce 0 invalidArguments image crashes (violations=\(h.sdk.protocolViolations))")
    }

    print("\n=== TEST 3: Stale in-flight updateImage from previous epoch MUST NOT poison new epoch's hash cache (blank left panel bug) ===")
    do {
        let sdk = HostileEvenHubMockSDK()
        let scheduler = G2CommandScheduler()
        scheduler.executor = { name, params, done in
            sdk.executeEvenHubCommand(name: name, parameters: params, completion: done)
        }
        scheduler.setReady(true)
        // Epoch 1: mount page with container 20 (home-bot) and hold its image upload mid-flight!
        let page1: [String: Any] = [
            "widgetId": 1,
            "textObjects": [["containerId": 1, "containerName": "body", "x": 0, "y": 0, "width": 100, "height": 50, "content": "A"]],
            "imageObjects": [["containerId": 20, "containerName": "home-bot", "x": 10, "y": 140, "width": 120, "height": 134]],
        ]
        let bmpData = Data(repeating: 0x5A, count: 512)
        sdk.holdNextImageContainerId = 20
        scheduler.enqueuePage(name: "createPage", parameters: page1)
        scheduler.enqueueImageUpdate(containerId: 20, containerName: "home-bot", bmp4Data: bmpData)
        await waitAsync(0.05)
        check(sdk.heldImageCompletion != nil, "Precondition: Epoch 1 home-bot (id 20) is held mid-flight")

        // Epoch 2: rebuildPage starts while Epoch 1's home-bot is STILL in-flight, and queues identical home-bot BMP4!
        let beforeEpoch2 = sdk.commands.count
        var page2 = page1
        page2.removeValue(forKey: "widgetId")
        scheduler.enqueuePage(name: "rebuildPage", parameters: page2)
        scheduler.enqueueImageUpdate(containerId: 20, containerName: "home-bot", bmp4Data: bmpData)
        // Now Epoch 1's stale home-bot completion arrives late!
        sdk.heldImageCompletion?()
        sdk.heldImageCompletion = nil
        await waitAsync(0.20)

        let epoch2Uploads = sdk.commands[beforeEpoch2...].filter {
            $0.name == "updateImage" && ($0.parameters["containerId"] as? Int) == 20
        }
        check(epoch2Uploads.count == 1,
              "Epoch 2 MUST still upload home-bot (id 20) even when Epoch 1's identical in-flight upload finishes late (got \(epoch2Uploads.count) uploads — 0 means BLANK LEFT PANEL!)")
    }

    print("\n=== TEST 4: Overview left-panel speed, upload priority, chunk budget, and BLE pacing ===")
    do {
        let h = await makeHarness()
        defer { h.cleanup() }
        let bootImages = h.sdk.commands.filter { $0.name == "updateImage" }
        let names = bootImages.compactMap { $0.parameters["containerName"] as? String }
        let homeBotIdx = names.firstIndex(of: "home-bot") ?? 99
        let homeTopIdx = names.firstIndex(of: "home-top") ?? 99
        let hdrLeftIdx = names.firstIndex(of: "hdr-left") ?? -1
        let homeBotBytes = (bootImages.first { ($0.parameters["containerName"] as? String) == "home-bot" }?.parameters["data"] as? Data)?.count ?? 999_999
        let homeTopBytes = (bootImages.first { ($0.parameters["containerName"] as? String) == "home-top" }?.parameters["data"] as? Data)?.count ?? 999_999
        let totalHomeImgBytes = bootImages.compactMap { ($0.parameters["data"] as? Data)?.count }.reduce(0, +)

        check(homeBotIdx < hdrLeftIdx && homeTopIdx < hdrLeftIdx,
              "Left panel (home-top/home-bot) must upload BEFORE header spine so left column appears first (order=\(names))")
        check(homeBotBytes <= 8_192,
              "home-bot BMP4 must fit in <= 2 BLE 4KB chunks (<= 8,192 B), got \(homeBotBytes) B")
        check(homeTopBytes <= 6_400,
              "home-top BMP4 must be trimmed of empty trailing rows (<= 6,400 B), got \(homeTopBytes) B")
        check(totalHomeImgBytes <= 22_000 && G2CommandScheduler.maxBusyRetries >= 6,
              "Total Home boot images must be <= 22,000 B (no duplicate hdr-right) with maxBusyRetries >= 6 (bytes=\(totalHomeImgBytes)B, retries=\(G2CommandScheduler.maxBusyRetries))")
        print("  [INFO] Home image bytes: home-top=\(homeTopBytes)B, home-bot=\(homeBotBytes)B, total4=\(totalHomeImgBytes)B, order=\(names)")
    }

    print("\n=== TEST 5: Repeated phase='failed' must back off exponentially (no 250ms crash loop) ===")
    do {
        let h = await makeHarness()
        defer { h.cleanup() }
        var hb: UInt32 = 1
        let startIdx = h.sdk.commands.count
        sendHub(h.sdk, leftID: h.leftID, phase: "failed", event: nil, hb: &hb)
        await waitAsync(0.55)
        let createsAfter1 = h.sdk.commands[startIdx...].filter { $0.name == "createPage" }.count
        sendHub(h.sdk, leftID: h.leftID, phase: "failed", event: nil, hb: &hb)
        await waitAsync(0.55)
        let createsAfter2At550ms = h.sdk.commands[startIdx...].filter { $0.name == "createPage" }.count
        check(createsAfter1 == 1, "First failure should recover once within 550ms (got \(createsAfter1))")
        check(createsAfter2At550ms == createsAfter1,
              "Second consecutive failure must back off > 550ms instead of crash-looping every 250ms (got \(createsAfter2At550ms - createsAfter1) immediate retries)")
    }

    print("\n=== TEST 6: Tapping JOAT away (click OR doubleClick) MUST permanently dismiss it & cancel Brain follow-up/timer ===")
    do {
        let defaults = JOATSettings.resolveDefaultStore()
        let prevFollowUp = defaults.object(forKey: Brain.followUpKey)
        defaults.set(1.0, forKey: Brain.followUpKey)
        defer {
            if let prevFollowUp { defaults.set(prevFollowUp, forKey: Brain.followUpKey) }
            else { defaults.removeObject(forKey: Brain.followUpKey) }
        }

        let h = await makeHarness()
        defer { h.cleanup() }
        var hb: UInt32 = 1

        // 6a: Trigger a real Brain answer ("JOAT, what time is it?") which mounts JOAT + arms the 1s follow-up cueExpiry timer!
        let nonZeroFrame = Data(repeating: 0x01, count: 640)
        for _ in 0..<4 { h.session.onAudioPCM?(nonZeroFrame, "self", 0) }
        h.brain.handle(.final("JOAT, what time is it?", latencyMs: 50))
        await waitAsync(0.12)
        let convId1 = h.brain.currentConversationId
        check(h.link.presenter.activeSpec?.textContainers.contains(where: { $0.name == "conversation" }) == true,
              "Precondition: JOAT conversation card is mounted on glass")

        // Wearer SINGLE-TAPS (`click`) to dismiss JOAT!
        sendHub(h.sdk, leftID: h.leftID, event: "click", hb: &hb)
        await waitAsync(0.15)
        let afterClickHasConv = h.link.presenter.activeSpec?.textContainers.contains(where: { $0.name == "conversation" }) == true
        check(!afterClickHasConv, "Single tap (click) on JOAT conversation card MUST dismiss it immediately")
        check(h.brain.currentConversationId != convId1,
              "Dismissing JOAT on glass MUST send 'exit' to Brain so Brain rotates conversationId (old=\(convId1), now=\(h.brain.currentConversationId))")

        // 6b: Late/stale packet for the RETIRED conversationId MUST be ignored by EnterpriseGlassesLink!
        h.link.send([
            "kind": "assistant.conversation",
            "operation": "replace",
            "conversationId": convId1,
            "revision": 99,
            "state": "ready",
            "turns": [["role": "user", "text": "What time is it?"], ["role": "assistant", "text": "Late stale answer"]],
        ])
        await waitAsync(0.10)
        let resurrectedByStaleId = h.link.presenter.activeSpec?.textContainers.contains(where: { $0.name == "conversation" }) == true
        check(!resurrectedByStaleId, "Late snapshot for retired conversationId '\(convId1)' MUST NOT resurrect JOAT card")

        // 6c: Unaddressed room speech AND the 1s cueExpiry timer firing MUST NOT pop JOAT back onto the lens!
        h.brain.handle(.final("Yeah I think we should order pizza tonight", latencyMs: 100))
        await waitAsync(1.25)
        let resurrectedByTimerOrFollowUp = h.link.presenter.activeSpec?.textContainers.contains(where: { $0.name == "conversation" }) == true
        check(!resurrectedByTimerOrFollowUp, "Neither cueExpiry timer nor ambient room speech after tapping JOAT away may pop JOAT right back")

        // 6d: Even when Brain has an active `ask(...)` follow-up closure, doubleClick dismiss MUST cancel it so ambient speech doesn't resurrect JOAT!
        var followUpCalled = false
        h.brain.reminders.askFollowUp?("When should I remind you?", { _ in followUpCalled = true })
        await waitAsync(0.10)
        sendHub(h.sdk, leftID: h.leftID, event: "doubleClick", hb: &hb)
        await waitAsync(0.12)
        h.brain.handle(.final("Pass the salt please", latencyMs: 80))
        await waitAsync(0.12)
        let resurrectedByAskFollowUp = h.link.presenter.activeSpec?.textContainers.contains(where: { $0.name == "conversation" }) == true
        check(!followUpCalled && !resurrectedByAskFollowUp,
              "Dismissing JOAT with doubleClick MUST cancel active Brain ask(...) follow-up so ambient speech does not fire it or pop JOAT back (called=\(followUpCalled), resurr=\(resurrectedByAskFollowUp))")
    }

    print("\n=== TEST 7: JOAT MUST NOT come on unprompted (longPress in Always On, stray hud.text, bystander 'other' speech) ===")
    do {
        let h = await makeHarness(micMode: "glasses")
        defer { h.cleanup() }
        var hb: UInt32 = 1

        // 7a: longPress + ambient speech + longPressRelease in Always On mode MUST NOT trigger PTT/JOAT!
        sendHub(h.sdk, leftID: h.leftID, event: "longPress", hb: &hb)
        await waitAsync(0.03)
        h.brain.handle(.final("Please pass the water bottle", latencyMs: 50))
        await waitAsync(0.03)
        sendHub(h.sdk, leftID: h.leftID, event: "longPressRelease", hb: &hb)
        await waitAsync(0.12)
        let poppedFromLongPress = h.link.presenter.activeSpec?.textContainers.contains(where: { $0.name == "conversation" }) == true
        check(!poppedFromLongPress, "longPress/release in Always On mic mode MUST NOT fire PTT and pop JOAT unprompted")

        // 7b: Stray hud.text (non-QuickNotes, non-notification) MUST NOT mount JOAT conversation card!
        h.link.send(["kind": "hud.text", "containerId": 1, "text": "tap touchpad to confirm"])
        await waitAsync(0.08)
        let poppedFromHudText = h.link.presenter.activeSpec?.textContainers.contains(where: { $0.name == "conversation" }) == true
        check(!poppedFromHudText, "Stray hud.text containerId=1 MUST NOT mount JOAT conversation card unprompted")

        // 7c: Bystander (hardware speakerRole='other', even 2-3 frames!) saying 'Joke.' or 'Joe, what is that?' MUST NOT wake JOAT!
        let nonZeroFrame = Data(repeating: 0x01, count: 640)
        for _ in 0..<3 {
            h.session.onAudioPCM?(nonZeroFrame, "other", 120)
        }
        h.brain.handle(.final("Joke.", latencyMs: 100))
        h.brain.handle(.final("Joe, is that true?", latencyMs: 100))
        await waitAsync(0.12)
        let poppedFromBystander = h.link.presenter.activeSpec?.textContainers.contains(where: { $0.name == "conversation" }) == true
        check(!poppedFromBystander, "Bystander (speakerRole='other') saying 'Joke.'/'Joe, is that true?' MUST NOT pop JOAT unprompted")

        // Control: Wearer themselves (speakerRole='self') saying 'JOAT, what time is it?' MUST STILL WORK!
        for _ in 0..<4 {
            h.session.onAudioPCM?(nonZeroFrame, "self", 0)
        }
        h.brain.handle(.final("JOAT, what time is it?", latencyMs: 80))
        await waitAsync(0.12)
        let wokeForWearer = h.link.presenter.activeSpec?.textContainers.contains(where: { $0.name == "conversation" }) == true
        check(wokeForWearer, "Control: Wearer (speakerRole='self') saying 'JOAT, what time is it?' MUST still open JOAT")
    }

    print("\n=== TEST 8: iOS Standalone Permissions Contract (matching Even Reality Settings) ===")
    do {
        let projectYml = (try? String(contentsOfFile: "\(repoRoot)/apps/ios-companion/project.yml", encoding: .utf8)) ?? ""
        let appSwift = (try? String(contentsOfFile: "\(repoRoot)/apps/ios-companion/Sources/JOATBrainApp.swift", encoding: .utf8)) ?? ""
        check(projectYml.contains("NSLocationAlwaysAndWhenInUseUsageDescription"),
              "project.yml must declare NSLocationAlwaysAndWhenInUseUsageDescription (for Location: Always like Even)")
        check(projectYml.contains("UIBackgroundModes:") && projectYml.contains("fetch") && projectYml.contains("processing"),
              "project.yml UIBackgroundModes must include fetch & processing (so iOS enables Background App Refresh like Even)")
        check(projectYml.contains("BGTaskSchedulerPermittedIdentifiers"),
              "project.yml must declare BGTaskSchedulerPermittedIdentifiers for Background App Refresh")
        check(appSwift.contains("requestFullAccessToEvents"),
              "JOATBrainApp.swift askPermissions() must request Calendars Full Access (matching Even Settings)")
        check(appSwift.contains("requestAuthorization(options:"),
              "JOATBrainApp.swift askPermissions() must request UserNotifications Immediate authorization (matching Even Settings)")
    }

    print("\n============================================================")
    print("FAILURE-MODE SUITE RESULT: \(passed) passed, \(failed) failed")
    if failed > 0 {
        for f in failureLog { print("  - FAIL: \(f)") }
        exit(1)
    }
}

let rootArg = CommandLine.arguments.count > 1 ? CommandLine.arguments[1] : FileManager.default.currentDirectoryPath
let sema = DispatchSemaphore(value: 0)
Task { @MainActor in
    await runAllFailureModeTests(repoRoot: rootArg)
    sema.signal()
}
while sema.wait(timeout: .now()) == .timedOut {
    RunLoop.main.run(until: Date().addingTimeInterval(0.01))
}
exit(0)
#endif
