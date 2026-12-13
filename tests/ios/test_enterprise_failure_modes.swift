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
    "-j", "8",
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
        let simulatedMs: Double
        let simulatedAttPackets: Int
        let simulatedChunks: Int
    }

    var onEvent: ((EnterpriseConnectionEvent) -> Void)?
    var onBusinessEvent: ((EnterpriseBusinessFrameEvent) -> Void)?
    var onEvenHubEvent: ((EnterpriseHubEvent) -> Void)?
    var onOtaEvent: ((EnterpriseOtaProgressEvent) -> Void)?

    var commands: [RecordedCommand] = []
    var protocolViolations: [String] = []
    var activeContainers: [Int: (name: String, kind: String)] = [:]
    var hasActivePage = false
    var simulatedAudioStreaming = false
    var bluetoothPoweredOn = true
    var connectAttempts: [(serial: String, left: UUID?, right: UUID?)] = []
    var syncTimeCalls: [(at: Date, hadActivePage: Bool, succeeded: Bool)] = []

    // BLE-physics model matching `EvenDevicesG2SDK.swift:246-272, 401-402` & `g2-kit-unofficial`
    // real hardware measurements (~236 B payload/ATT `.withResponse`, 4,096 B chunks, 3,000 ms/chunk cap).
    var attPayloadBytes = 236
    var idleAttMs: Double = 30.0
    var audioContendedAttMs: Double = 55.0
    var firmwareChunkAckMs: Double = 420.0
    var chunkTimeoutMs: Double = 3000.0
    var enforceChunkTimeout = false
    var asyncCommandDelayMs: Double = 0
    var onBeforeCommandComplete: ((_ name: String, _ params: [String: Any]) -> Void)?
    var simulatedClockMs: Double = 0

    // Fault injection knobs
    var failNextCommandName: String?
    var failNextImageContainerId: Int?
    var failNextError: EnterpriseCommandError = .deviceRejected
    var rejectCompressMode2 = false
    var holdNextImageContainerId: Int?
    var heldImageCompletion: (() -> Void)?
    var holdNextTextContainerId: Int?
    var heldTextCompletion: (() -> Void)?
    var failNextImageTimes = 0

    func estimateBleTransfer(name: String, parameters: [String: Any]) -> (ms: Double, attPackets: Int, chunks: Int, maxChunkMs: Double) {
        let attMs = simulatedAudioStreaming ? audioContendedAttMs : idleAttMs
        if name == "updateImage", let data = parameters["data"] as? Data {
            let chunks = max(1, (data.count + 4095) / 4096)
            var totalMs = 0.0
            var totalAtt = 0
            var maxChunkMs = 0.0
            var remaining = data.count
            for _ in 0..<chunks {
                let chunkBytes = min(4096, remaining)
                remaining -= chunkBytes
                let pbBytes = chunkBytes + 48
                let att = max(1, (pbBytes + attPayloadBytes - 1) / attPayloadBytes)
                let cMs = Double(att) * attMs + firmwareChunkAckMs
                totalMs += cMs
                totalAtt += att
                maxChunkMs = max(maxChunkMs, cMs)
            }
            return (totalMs, totalAtt, chunks, maxChunkMs)
        }
        let approxBytes: Int = {
            if let s = parameters["content"] as? String { return s.utf8.count + 32 }
            return 180
        }()
        let att = max(1, (approxBytes + attPayloadBytes - 1) / attPayloadBytes)
        let ms = Double(att) * attMs + 35.0
        return (ms, att, 1, ms)
    }

    func updateLicensesData(_ jsonData: Data) throws {}
    func scan() {}
    func stopScan() {}
    func connectG2(serialNumber: String, leftEndpoint: UUID?, rightEndpoint: UUID?) {
        connectAttempts.append((serialNumber, leftEndpoint, rightEndpoint))
        guard bluetoothPoweredOn else {
            onEvent?(EnterpriseConnectionEvent(
                namespace: EnterpriseG2SessionManager.namespace,
                serialNumber: serialNumber,
                side: nil,
                endpointID: nil,
                sessionGeneration: 0,
                attemptGeneration: nil,
                phase: .failed,
                failure: "bluetoothUnavailable"
            ))
            return
        }
    }
    func disconnect() {
        hasActivePage = false
        activeContainers.removeAll()
    }
    func syncTime(completion: @escaping (Result<Void, Error>) -> Void) {
        if hasActivePage {
            syncTimeCalls.append((Date(), true, false))
            protocolViolations.append("syncTime called while EvenHub page owns connection (real SDK returns .busy!)")
            completion(.failure(EnterpriseCommandError.busy))
            return
        }
        syncTimeCalls.append((Date(), false, true))
        completion(.success(()))
    }

    func executeEvenHubCommand(
        name: String,
        parameters: [String: Any],
        completion: @escaping (Result<[String: Any], EnterpriseCommandError>) -> Void
    ) {
        let now = Date()
        let ble = estimateBleTransfer(name: name, parameters: parameters)
        simulatedClockMs += ble.ms

        func deliver(_ result: Result<[String: Any], EnterpriseCommandError>) {
            if asyncCommandDelayMs > 0 {
                let delay = asyncCommandDelayMs / 1000.0
                DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
                    self?.onBeforeCommandComplete?(name, parameters)
                    completion(result)
                }
            } else {
                onBeforeCommandComplete?(name, parameters)
                completion(result)
            }
        }

        // Scripted fault injection
        if let target = failNextCommandName, target == name {
            failNextCommandName = nil
            let err = failNextError
            commands.append(RecordedCommand(name: name, parameters: parameters, at: now, result: .failure(err), simulatedMs: ble.ms, simulatedAttPackets: ble.attPackets, simulatedChunks: ble.chunks))
            deliver(.failure(err))
            return
        }
        if name == "updateImage",
           let targetCid = failNextImageContainerId,
           (parameters["containerId"] as? Int) == targetCid {
            if failNextImageTimes <= 1 {
                failNextImageContainerId = nil
                failNextImageTimes = 0
            } else {
                failNextImageTimes -= 1
            }
            let err = failNextError
            commands.append(RecordedCommand(name: name, parameters: parameters, at: now, result: .failure(err), simulatedMs: ble.ms, simulatedAttPackets: ble.attPackets, simulatedChunks: ble.chunks))
            deliver(.failure(err))
            return
        }
        if name == "updateImage", rejectCompressMode2, (parameters["compressMode"] as? Int) == 2 {
            commands.append(RecordedCommand(name: name, parameters: parameters, at: now, result: .failure(.deviceRejected), simulatedMs: ble.ms, simulatedAttPackets: ble.attPackets, simulatedChunks: ble.chunks))
            deliver(.failure(.deviceRejected))
            return
        }
        if name == "updateImage", enforceChunkTimeout, ble.maxChunkMs > chunkTimeoutMs {
            commands.append(RecordedCommand(name: name, parameters: parameters, at: now, result: .failure(.transportFailed), simulatedMs: ble.ms, simulatedAttPackets: ble.attPackets, simulatedChunks: ble.chunks))
            deliver(.failure(.transportFailed))
            return
        }

        // Strict G2EvenHubSession + G2EvenHubCommands validation
        switch name {
        case "createPage":
            if hasActivePage {
                let msg = "createPage called while page already active (real SDK throws .busy!)"
                protocolViolations.append(msg)
                commands.append(RecordedCommand(name: name, parameters: parameters, at: now, result: .failure(.busy), simulatedMs: ble.ms, simulatedAttPackets: ble.attPackets, simulatedChunks: ble.chunks))
                deliver(.failure(.busy))
                return
            }
            hasActivePage = true
            activeContainers = Self.extractContainers(from: parameters)
            commands.append(RecordedCommand(name: name, parameters: parameters, at: now, result: .success(["command": name]), simulatedMs: ble.ms, simulatedAttPackets: ble.attPackets, simulatedChunks: ble.chunks))
            deliver(.success(["command": name]))

        case "rebuildPage":
            guard hasActivePage else {
                let msg = "rebuildPage called without active page"
                protocolViolations.append(msg)
                commands.append(RecordedCommand(name: name, parameters: parameters, at: now, result: .failure(.notReady), simulatedMs: ble.ms, simulatedAttPackets: ble.attPackets, simulatedChunks: ble.chunks))
                deliver(.failure(.notReady))
                return
            }
            activeContainers = Self.extractContainers(from: parameters)
            commands.append(RecordedCommand(name: name, parameters: parameters, at: now, result: .success(["command": name]), simulatedMs: ble.ms, simulatedAttPackets: ble.attPackets, simulatedChunks: ble.chunks))
            deliver(.success(["command": name]))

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
                commands.append(RecordedCommand(name: name, parameters: parameters, at: now, result: .failure(.invalidArguments), simulatedMs: ble.ms, simulatedAttPackets: ble.attPackets, simulatedChunks: ble.chunks))
                deliver(.failure(.invalidArguments))
                return
            }
            if name == "updateImage", let holdId = holdNextImageContainerId, holdId == cid {
                holdNextImageContainerId = nil
                commands.append(RecordedCommand(name: name, parameters: parameters, at: now, result: .success(["command": name, "held": true]), simulatedMs: ble.ms, simulatedAttPackets: ble.attPackets, simulatedChunks: ble.chunks))
                heldImageCompletion = { completion(.success(["command": name])) }
                return
            }
            if name == "updateText", let holdId = holdNextTextContainerId, holdId == cid {
                holdNextTextContainerId = nil
                commands.append(RecordedCommand(name: name, parameters: parameters, at: now, result: .success(["command": name, "held": true]), simulatedMs: ble.ms, simulatedAttPackets: ble.attPackets, simulatedChunks: ble.chunks))
                heldTextCompletion = { completion(.success(["command": name])) }
                return
            }
            commands.append(RecordedCommand(name: name, parameters: parameters, at: now, result: .success(["command": name]), simulatedMs: ble.ms, simulatedAttPackets: ble.attPackets, simulatedChunks: ble.chunks))
            deliver(.success(["command": name]))

        case "audioControl":
            if let enabled = parameters["enabled"] as? Bool {
                simulatedAudioStreaming = enabled
            }
            commands.append(RecordedCommand(name: name, parameters: parameters, at: now, result: .success(["command": name]), simulatedMs: ble.ms, simulatedAttPackets: ble.attPackets, simulatedChunks: ble.chunks))
            deliver(.success(["command": name]))

        case "shutdownPage":
            hasActivePage = false
            simulatedAudioStreaming = false
            activeContainers.removeAll()
            commands.append(RecordedCommand(name: name, parameters: parameters, at: now, result: .success(["command": name]), simulatedMs: ble.ms, simulatedAttPackets: ble.attPackets, simulatedChunks: ble.chunks))
            deliver(.success(["command": name]))

        default:
            commands.append(RecordedCommand(name: name, parameters: parameters, at: now, result: .success(["command": name]), simulatedMs: ble.ms, simulatedAttPackets: ble.attPackets, simulatedChunks: ble.chunks))
            deliver(.success(["command": name]))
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
private func makeHarness(micMode: String = "glasses", asyncDelayMs: Double = 0) async -> (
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
    sdk.asyncCommandDelayMs = asyncDelayMs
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

    print("\n=== TEST 9: Navigation nav-map live GPS quantization, non-flooding, & origin phoneFixes ===")
    do {
        let h = await makeHarness()
        defer { h.cleanup() }

        // 9a: Negative control on BLE physics model — verify our hostile mock ACTUALLY flags a 19 KB
        // uncompressed tile under heavy audio contention as exceeding the 3,000ms chunk budget!
        let probeSdk = HostileEvenHubMockSDK()
        probeSdk.simulatedAudioStreaming = true
        probeSdk.audioContendedAttMs = 155.0 // heavy 50pkt/s LC3 + poor RSSI contention
        probeSdk.enforceChunkTimeout = true
        probeSdk.hasActivePage = true
        probeSdk.activeContainers = [20: ("nav-map", "image")]
        var negativeTimedOut = false
        probeSdk.executeEvenHubCommand(
            name: "updateImage",
            parameters: ["containerId": 20, "containerName": "nav-map", "data": Data(repeating: 0xAA, count: 19_126), "compressMode": 0]
        ) { res in
            if case .failure(.transportFailed) = res { negativeTimedOut = true }
        }
        check(negativeTimedOut,
              "Negative control: BLEPhysicsHostileMockSDK MUST time out a 19 KB uncompressed nav-map under heavy BLE contention (proving mock catches slowness)")

        // 9b: Enterprise `navigation.origin.request` MUST advertise `phoneFixes: true` so
        // `Navigation.handleOrigin` keeps `usingPhoneFixes = true` and starts live GPS streaming!
        let navSource = (try? String(contentsOfFile: "\(repoRoot)/apps/ios-companion/Sources/Navigation.swift", encoding: .utf8)) ?? ""
        let linkSource = (try? String(contentsOfFile: "\(repoRoot)/apps/ios-companion/Sources/EnterpriseGlassesLink.swift", encoding: .utf8)) ?? ""
        check(linkSource.contains("\"phoneFixes\": true"),
              "EnterpriseGlassesLink navigation.origin uplink MUST include phoneFixes: true so Navigation starts GPS updates")
        check(navSource.contains("phoneFixes") && navSource.contains("usingPhoneFixes = phoneFixes"),
              "Navigation.handleOrigin MUST honor phoneFixes flag instead of hardcoding usingPhoneFixes = false (which froze nav-map!)")

        // 9c: Install a real 300m L-shaped walking route and stream 1 Hz GPS fixes!
        // Route goes north 180m from (37.77490, -122.41940) then east 120m.
        let baseLat = 37.77490
        let baseLon = -122.41940
        let degPerMeterLat = 1.0 / 111_111.0
        let degPerMeterLon = 1.0 / (111_111.0 * cos(baseLat * .pi / 180.0))
        let routeGeom: [[String: Any]] = [
            ["latitude": baseLat, "longitude": baseLon],
            ["latitude": baseLat + 180.0 * degPerMeterLat, "longitude": baseLon],
            ["latitude": baseLat + 180.0 * degPerMeterLat, "longitude": baseLon + 120.0 * degPerMeterLon],
        ]
        let routeSteps: [[String: Any]] = [
            ["id": "s1", "distanceAlongRouteM": 180.0, "instruction": "Turn right onto Market St", "maneuver": "turn_right"],
            ["id": "s2", "distanceAlongRouteM": 300.0, "instruction": "Arrive at Cafe", "maneuver": "arrive"],
        ]
        let startIdx = h.sdk.commands.count
        h.link.send([
            "kind": "navigation.route",
            "sessionId": "nav-s1",
            "requestId": "nav-req1",
            "generation": 1,
            "routeId": "r-1",
            "revision": 1,
            "destinationLabel": "Cafe",
            "etaMinutes": 4.0,
            "plan": [
                "mode": "walking",
                "totalDistanceM": 300.0,
                "geometry": routeGeom,
                "steps": routeSteps,
            ],
        ])
        await waitAsync(0.15)
        let initialNavImages = h.sdk.commands[startIdx...].filter {
            $0.name == "updateImage" && ($0.parameters["containerName"] as? String) == "nav-map"
        }
        let initialNavTurnIdx = h.sdk.commands[startIdx...].firstIndex {
            $0.name == "updateImage" && ($0.parameters["containerName"] as? String) == "nav-turn"
        } ?? 9999
        let initialHdrLeftIdx = h.sdk.commands[startIdx...].firstIndex {
            $0.name == "updateImage" && ($0.parameters["containerName"] as? String) == "hdr-left"
        } ?? -1
        check(initialNavImages.count == 1,
              "Installing navigation route MUST render initial nav-map exactly once (got \(initialNavImages.count))")
        check(initialNavTurnIdx < initialHdrLeftIdx,
              "56x56 nav-turn arrow (id 25) MUST upload BEFORE hdr-left/hdr-right spine (turnIdx=\(initialNavTurnIdx), hdrIdx=\(initialHdrLeftIdx))")

        // 9d-neg: Negative control proving WITHOUT quantization (`quantize: false`), 2 m GPS jitter DOES
        // mutate raw nav-map pixels (confirming our sub-quantum 0-upload check is genuinely non-vacuous!).
        let geomPairs = [
            (lat: baseLat, lon: baseLon),
            (lat: baseLat + 180.0 * degPerMeterLat, lon: baseLon),
            (lat: baseLat + 180.0 * degPerMeterLat, lon: baseLon + 120.0 * degPerMeterLon),
        ]
        let (_, unqA) = G2HudRasterizer.shared.renderNavigationTiles(
            maneuver: "turn_right", mode: "walking", geometry: geomPairs,
            position: (lat: baseLat + 1.0 * degPerMeterLat, lon: baseLon),
            heading: 1.0, speedMps: 1.2, progressM: 1.0, maneuverAlongM: 180.0, maneuverLabel: "Market St", quantize: false
        )
        let (_, unqB) = G2HudRasterizer.shared.renderNavigationTiles(
            maneuver: "turn_right", mode: "walking", geometry: geomPairs,
            position: (lat: baseLat + 4.0 * degPerMeterLat, lon: baseLon),
            heading: 3.0, speedMps: 1.2, progressM: 4.0, maneuverAlongM: 180.0, maneuverLabel: "Market St", quantize: false
        )
        check(unqA != unqB,
              "Negative control: Unquantized renderNavigationTiles(quantize: false) MUST change pixels on 3m/2° GPS jitter")

        // 9d: Stream 5 consecutive 1 Hz GPS fixes moving 1.0 m/s north (1m..5m < 6m half-quantum of 12m walking step)
        // with heading jitter 1°..4° (< 5° half-quantum of 10°).
        // MUST emit ZERO nav-map BLE image uploads while firmware text (nav-val / main) updates!
        let beforeSubQuantumIdx = h.sdk.commands.count
        for step in 1...5 {
            h.link.send([
                "kind": "navigation.fix",
                "sessionId": "nav-s1",
                "latitude": baseLat + Double(step) * 1.0 * degPerMeterLat,
                "longitude": baseLon,
                "accuracy": 6.0,
                "heading": Double(step % 4), // 1°, 2°, 3°, 0°, 1° — all quantize to 0°!
                "speed": 1.2,
                "timestamp": 1_700_000_000_000 + step * 1000,
            ])
            await waitAsync(0.03)
        }
        let subQuantumSlice = Array(h.sdk.commands[beforeSubQuantumIdx...])
        let subQuantumMapUploads = subQuantumSlice.filter {
            $0.name == "updateImage" && ($0.parameters["containerName"] as? String) == "nav-map"
        }
        let subQuantumTextUpdates = subQuantumSlice.filter { $0.name == "updateText" }
        check(subQuantumMapUploads.isEmpty,
              "Sub-quantum 1 Hz GPS fixes (1..5m, <5° jitter) MUST emit 0 nav-map BLE uploads (got \(subQuantumMapUploads.count) — unquantized flood!)")
        check(!subQuantumTextUpdates.isEmpty,
              "Sub-quantum 1 Hz GPS fixes MUST still update live firmware text containers (got \(subQuantumTextUpdates.count))")

        // 9e: Cross the 12m walking quantum (18m along route) -> MUST re-render nav-map ONCE with different pixels!
        let beforeQuantumCrossIdx = h.sdk.commands.count
        h.link.send([
            "kind": "navigation.fix",
            "sessionId": "nav-s1",
            "latitude": baseLat + 18.0 * degPerMeterLat,
            "longitude": baseLon,
            "accuracy": 6.0,
            "heading": 2.0,
            "speed": 1.3,
            "timestamp": 1_700_000_018_000,
        ])
        await waitAsync(0.08)
        let crossMapUploads = h.sdk.commands[beforeQuantumCrossIdx...].filter {
            $0.name == "updateImage" && ($0.parameters["containerName"] as? String) == "nav-map"
        }
        let initialBytes = initialNavImages.first?.parameters["data"] as? Data
        let movedBytes = crossMapUploads.first?.parameters["data"] as? Data
        check(crossMapUploads.count == 1,
              "Crossing 12m walking quantum MUST re-render nav-map exactly once (got \(crossMapUploads.count))")
        check(initialBytes != nil && movedBytes != nil && initialBytes != movedBytes,
              "Re-rendered nav-map after 18m movement MUST contain updated route schematic pixels")
    }

    print("\n=== TEST 10: Anti-starvation (text cannot starve nav-map), quiet-radio boot, & failed updateImage MUST retry ===")
    do {
        // 10a: Real ASYNC BLE timing: while each updateText is in flight, fresh 1 Hz GPS text ticks keep arriving.
        // Without anti-starvation, pendingText ALWAYS beats pendingImages so nav-map starves behind ALL 6 text bursts!
        let sdk = HostileEvenHubMockSDK()
        sdk.asyncCommandDelayMs = 10
        let scheduler = G2CommandScheduler()
        scheduler.executor = { name, params, done in
            sdk.executeEvenHubCommand(name: name, parameters: params, completion: done)
        }
        scheduler.setReady(true)
        let navPage: [String: Any] = [
            "widgetId": 1,
            "textObjects": [
                ["containerId": 1, "containerName": "main", "x": 80, "y": 35, "width": 204, "height": 89, "content": "180m · Turn right"],
                ["containerId": 28, "containerName": "nav-val", "x": 84, "y": 138, "width": 188, "height": 108, "content": "3 mph"],
            ],
            "imageObjects": [
                ["containerId": 25, "containerName": "nav-turn", "x": 16, "y": 38, "width": 56, "height": 56],
                ["containerId": 20, "containerName": "nav-map", "x": 296, "y": 56, "width": 264, "height": 144],
            ],
        ]
        var injectedTicks = 0
        sdk.onBeforeCommandComplete = { name, _ in
            // Every time createPage or updateText is about to finish over async BLE, a new 1 Hz GPS text tick arrives!
            if (name == "createPage" || name == "updateText"), injectedTicks < 6 {
                injectedTicks += 1
                scheduler.enqueueTextUpdate(containerId: 1, containerName: "main", content: "\(180 - injectedTicks)m · Turn right")
                scheduler.enqueueTextUpdate(containerId: 28, containerName: "nav-val", content: "3 mph · \(180 - injectedTicks)m")
            }
        }
        scheduler.enqueuePage(name: "createPage", parameters: navPage)
        scheduler.enqueueImageUpdate(containerId: 25, containerName: "nav-turn", bmp4Data: Data(repeating: 0x11, count: 512))
        scheduler.enqueueImageUpdate(containerId: 20, containerName: "nav-map", bmp4Data: Data(repeating: 0x22, count: 1024))
        await waitAsync(0.35)
        let navMapIdx = sdk.commands.firstIndex { $0.name == "updateImage" && ($0.parameters["containerName"] as? String) == "nav-map" }
        let navTurnIdx = sdk.commands.firstIndex { $0.name == "updateImage" && ($0.parameters["containerName"] as? String) == "nav-turn" }
        let textBeforeMap = navMapIdx.map { idx in sdk.commands[..<idx].filter { $0.name == "updateText" }.count } ?? 999
        check(navTurnIdx != nil && navMapIdx != nil && navTurnIdx! < navMapIdx! && textBeforeMap <= 2,
              "Async BLE: Unmounted nav-turn (id 25) & nav-map (id 20) MUST NOT be starved behind continuous 1 Hz updateText bursts (turnIdx=\(String(describing: navTurnIdx)), mapIdx=\(String(describing: navMapIdx)), textsBeforeMap=\(textBeforeMap))")

        // 10b: Real ASYNC BLE boot (`asyncDelayMs: 15`) — createPage is async just like real CoreBluetooth!
        // audioControl(enabled: true) MUST wait until initial Overview tiles upload so 98 BLE packets don't fight 50 pkt/s LC3 audio!
        let h = await makeHarness(micMode: "glasses", asyncDelayMs: 15)
        defer { h.cleanup() }
        await waitAsync(0.25)
        let audioOnIdx = h.sdk.commands.firstIndex {
            $0.name == "audioControl" && ($0.parameters["enabled"] as? Bool) == true
        } ?? -1
        let lastBootImgIdx = h.sdk.commands.lastIndex { $0.name == "updateImage" } ?? 9999
        check(audioOnIdx > lastBootImgIdx,
              "Async BLE: Initial Overview image tiles MUST upload on quiet BLE radio BEFORE audioControl(enabled: true) starts 50 pkt/s LC3 stream (audioOnIdx=\(audioOnIdx), lastBootImgIdx=\(lastBootImgIdx))")

        // 10c: Failed updateImage MUST invalidate GlassWorkspacePresenter's lastImageById cache so next render RETRIES!
        let sdk2 = HostileEvenHubMockSDK()
        let sched2 = G2CommandScheduler()
        sched2.executor = { name, params, done in
            sdk2.executeEvenHubCommand(name: name, parameters: params, completion: done)
        }
        sched2.setReady(true)
        let presenter = GlassWorkspacePresenter(scheduler: sched2)
        let dummyBMP = G2BMP4Encoder.encode4BitLevels([UInt8](repeating: 3, count: 20 * 20), width: 20, height: 20)!
        let spec = G2PageSpec(
            textContainers: [G2TextContainerSpec(id: 1, name: "main", x: 0, y: 0, width: 100, height: 40, content: "Nav", isEventCapture: true)],
            imageContainers: [G2ImageContainerSpec(id: 20, name: "nav-map", x: 200, y: 40, width: 20, height: 20, bmp4Data: dummyBMP)]
        )
        // First upload of nav-map FAILS with .transportFailed (e.g. 3s BLE timeout)!
        sdk2.failNextImageContainerId = 20
        sdk2.failNextError = .transportFailed
        presenter.present(spec)
        await waitAsync(0.08)
        let firstAttempts = sdk2.commands.filter { $0.name == "updateImage" && ($0.parameters["containerId"] as? Int) == 20 }
        // Next tick presents identical nav-map bytes (e.g. quantized schematic stayed the same while text updated)
        var spec2 = spec
        spec2.textContainers[0].content = "Nav 175m"
        presenter.present(spec2)
        await waitAsync(0.08)
        let allAttempts = sdk2.commands.filter { $0.name == "updateImage" && ($0.parameters["containerId"] as? Int) == 20 }
        let succeeded = allAttempts.filter { if case .success = $0.result { return true }; return false }
        check(firstAttempts.count == 1 && allAttempts.count == 2 && succeeded.count == 1,
              "After failed updateImage (.transportFailed), GlassWorkspacePresenter MUST NOT keep optimistic lastImageById — next render MUST retry nav-map (attempts=\(allAttempts.count), succeeded=\(succeeded.count))")
    }

    print("\n=== TEST 11: G2ImageCodec LZ4 ratios, exact round-trip, corruption negative-control, BLE speedup, & .deviceRejected auto-fallback ===")
    do {
        // 11a: Canonical XXH32 spec vectors (`XXH32("", 0) == 0x02CC5D05`, `XXH32("abc", 0) == 0x32D153FF`)
        check(G2ImageCodec.xxHash32([], seed: 0) == 0x02CC_5D05,
              "XXH32 empty vector matches canonical spec 0x02CC5D05")
        check(G2ImageCodec.xxHash32(Array("abc".utf8), seed: 0) == 0x32D1_53FF,
              "XXH32('abc', 0) matches canonical spec 0x32D153FF")

        // 11b: Build REAL rasterized G2 HUD tiles (Overview 4 tiles, Reminders 288x144, Navigation 264x144)
        let (hdrL, hdrR) = G2HudRasterizer.shared.renderHeaderSpine(clock: "4:20", label: "JOAT", activities: [], micOpen: true, battery: nil, charging: false)
        let (homeTop, homeBot) = G2HudRasterizer.shared.renderHomeStaticTiles(
            date: "Sat, Dec 12", weather: "72°F Clear", unread: 2,
            tabs: [("notifications", "Notifications"), ("planner", "Planner"), ("news", "News"), ("pomodoro", "Pomodoro"), ("quicknotes", "QuickNotes")]
        )
        let remCard = G2HudRasterizer.shared.renderReminderCard(from: [
            "title": "Submit enterprise build", "dueUnixMs": Date().timeIntervalSince1970 * 1000 + 900_000,
            "late": 1, "today": 2, "tomorrow": 0, "later": 1, "undated": 0,
        ])
        let (navTurn, navMap) = G2HudRasterizer.shared.renderNavigationTiles(
            maneuver: "turn_right", mode: "walking",
            geometry: [(37.7749, -122.4194), (37.7765, -122.4194), (37.7765, -122.4180)],
            position: (37.7749, -122.4194), heading: 0, speedMps: 1.2, progressM: 0,
            maneuverAlongM: 180, maneuverLabel: "Market St"
        )
        let realTiles: [(String, Data)] = [
            ("hdr-left", hdrL), ("hdr-right", hdrR), ("home-top", homeTop), ("home-bot", homeBot),
            ("rem-card", remCard), ("nav-turn", navTurn), ("nav-map", navMap),
        ]

        // Every LZ4 mode MUST round-trip byte-for-byte identically AND shrink every single G2 tile to 1 BLE chunk (<= 4,096 B)!
        var allModesExact = true
        var allModesSingleChunk = true
        var frameSummary: [String] = []
        for mode in [EnterpriseImageCompressionMode.lz4Frame, .lz4SizePrefixed, .lz4RawBlock, .lz4Lvgl] {
            for (name, raw) in realTiles {
                let enc = G2ImageCodec.encode(raw, mode: mode)
                let dec = G2ImageCodec.decode(enc.data, mode: mode, expectedUncompressedSize: raw.count)
                if dec != raw || enc.compressMode != 2 {
                    allModesExact = false
                }
                if enc.chunkCount != 1 || enc.wireByteCount > 4096 {
                    allModesSingleChunk = false
                }
                if mode == .lz4Frame {
                    frameSummary.append("\(name):\(raw.count)->\(enc.wireByteCount)B")
                }
            }
        }
        check(allModesExact, "All 4 LZ4 modes MUST round-trip all 7 real G2 BMP4 tiles byte-for-byte identically")
        check(allModesSingleChunk, "Every real G2 tile (including 20.8KB rem-card & 19.1KB nav-map) MUST compress to <= 4,096 B (1 single BLE chunk!)")
        print("  [INFO] LZ4 Frame sizes: \(frameSummary.joined(separator: ", "))")

        // 11c: Negative control — flipping 1 bit in LZ4 Frame header/payload MUST fail decode (no silent pass!)
        let navEncoded = G2ImageCodec.encode(navMap, mode: .lz4Frame)
        var corruptedHeader = navEncoded.data
        corruptedHeader[14] ^= 0xFF // corrupt xxHash32 header checksum byte
        var corruptedPayload = navEncoded.data
        corruptedPayload[corruptedPayload.count - 6] ^= 0xFF
        check(G2ImageCodec.decode(corruptedHeader, mode: .lz4Frame, expectedUncompressedSize: navMap.count) == nil,
              "Negative control: Corrupting LZ4 Frame header checksum byte MUST fail decode")
        check(G2ImageCodec.decode(corruptedPayload, mode: .lz4Frame, expectedUncompressedSize: navMap.count) != navMap,
              "Negative control: Corrupting LZ4 Frame payload byte MUST NOT decode identically to original BMP4")

        // 11d: BLE physics comparison — measure Overview 4 tiles + nav-map uncompressed (mode 0) vs LZ4 Frame (mode 2)!
        let phys = HostileEvenHubMockSDK()
        let overviewRawMs: Double = [hdrL, hdrR, homeTop, homeBot].map {
            phys.estimateBleTransfer(name: "updateImage", parameters: ["data": $0, "compressMode": 0]).ms
        }.reduce(0.0, +)
        let overviewLz4Ms: Double = [hdrL, hdrR, homeTop, homeBot].map {
            let enc = G2ImageCodec.encode($0, mode: .lz4Frame)
            return phys.estimateBleTransfer(name: "updateImage", parameters: ["data": enc.data, "compressMode": 2]).ms
        }.reduce(0.0, +)
        let navRawMs = phys.estimateBleTransfer(name: "updateImage", parameters: ["data": navMap, "compressMode": 0]).ms
        let navLz4Ms = phys.estimateBleTransfer(name: "updateImage", parameters: ["data": navEncoded.data, "compressMode": 2]).ms
        check(overviewLz4Ms < overviewRawMs * 0.45 && navLz4Ms < navRawMs * 0.25,
              "BLE physics: LZ4 Frame MUST slash Overview (>2.2x faster) & nav-map (>4x faster) BLE time (overview: \(Int(overviewRawMs))ms->\(Int(overviewLz4Ms))ms, nav-map: \(Int(navRawMs))ms->\(Int(navLz4Ms))ms)")

        // 11e: .deviceRejected on compressMode: 2 MUST auto-fallback to compressMode: 0 with ZERO crash loop & valid BMP4!
        // Also test .busy retry on compressMode: 2 MUST NOT double-compress!
        let fbSdk = HostileEvenHubMockSDK()
        let fbSched = G2CommandScheduler()
        fbSched.imageCompressionModeProvider = { .lz4Frame }
        var fallbackModes: [EnterpriseImageCompressionMode] = []
        fbSched.onImageCompressionFallback = { fallbackModes.append($0) }
        fbSched.executor = { name, params, done in
            fbSdk.executeEvenHubCommand(name: name, parameters: params, completion: done)
        }
        fbSched.setReady(true)
        fbSched.enqueuePage(name: "createPage", parameters: [
            "widgetId": 1,
            "textObjects": [["containerId": 1, "containerName": "main", "x": 0, "y": 0, "width": 100, "height": 40, "content": "OK"]],
            "imageObjects": [["containerId": 20, "containerName": "nav-map", "x": 296, "y": 56, "width": 264, "height": 144]],
        ])
        // First trigger a .busy on compressMode: 2, then succeed -> verify retried payload is NOT double-compressed!
        fbSdk.failNextImageContainerId = 20
        fbSdk.failNextError = .busy
        fbSched.enqueueImageUpdate(containerId: 20, containerName: "nav-map", bmp4Data: navMap)
        await waitAsync(0.20)
        let busyRetries = fbSdk.commands.filter { $0.name == "updateImage" && ($0.parameters["containerId"] as? Int) == 20 }
        let busyRetryWire = busyRetries.last?.parameters["data"] as? Data
        let busyRetryDecoded = busyRetryWire.flatMap { G2ImageCodec.decode($0, mode: .lz4Frame, expectedUncompressedSize: navMap.count) }
        check(busyRetries.count == 2 && busyRetryDecoded == navMap,
              ".busy retry on compressMode: 2 MUST NOT double-compress the LZ4 payload (attempts=\(busyRetries.count), exactRoundTrip=\(busyRetryDecoded == navMap))")

        // Now reject compressMode: 2 with .deviceRejected -> MUST auto-fallback to raw BMP4 (compressMode: 0)!
        fbSdk.rejectCompressMode2 = true
        let beforeFb = fbSdk.commands.count
        var fbResult: Result<[String: Any], EnterpriseCommandError>?
        fbSched.enqueueImageUpdate(containerId: 20, containerName: "nav-map", bmp4Data: remCard) { fbResult = $0 }
        await waitAsync(0.15)
        let fbUploads = fbSdk.commands[beforeFb...].filter { $0.name == "updateImage" }
        let fbFirstMode = fbUploads.first?.parameters["compressMode"] as? Int
        let fbLastMode = fbUploads.last?.parameters["compressMode"] as? Int
        let fbLastData = fbUploads.last?.parameters["data"] as? Data
        let fbSucceeded: Bool = { if case .success = fbResult { return true }; return false }()
        check(fbUploads.count == 2 && fbFirstMode == 2 && fbLastMode == 0 && fbLastData == remCard && fbSucceeded && fbSched.lz4AutoFallbackActive && fallbackModes == [.lz4Frame],
              "Firmware .deviceRejected on compressMode: 2 MUST automatically fall back to compressMode: 0 raw BMP4 without breaking delivery (uploads=\(fbUploads.count), modes=\(String(describing: fbFirstMode))->\(String(describing: fbLastMode)), fallback=\(fbSched.lz4AutoFallbackActive))")
    }

    print("\n=== TEST 12: Cold-launch bluetoothUnavailable race & default Enterprise transport ===")
    do {
        // 12a: Fresh settings MUST default to Direct Enterprise BLE, and legacy persisted "even_hub" MUST migrate once to .enterprise
        let freshSuite = "test.enterprise.defaults.\(UUID().uuidString)"
        let freshDefaults = UserDefaults(suiteName: freshSuite)!
        defer { freshDefaults.removePersistentDomain(forName: freshSuite) }
        let freshSettings = JOATSettings(defaults: freshDefaults)
        check(freshSettings.enterprise.transportChoice == .enterprise,
              "Fresh JOATSettings MUST default transportChoice to .enterprise (got \(freshSettings.enterprise.transportChoice.rawValue))")

        let legacySuite = "test.enterprise.legacy.\(UUID().uuidString)"
        let legacyDefaults = UserDefaults(suiteName: legacySuite)!
        defer { legacyDefaults.removePersistentDomain(forName: legacySuite) }
        legacyDefaults.set("even_hub", forKey: JOATSettings.EnterpriseGlassesSettings.transportKey)
        let migratedSettings = JOATSettings(defaults: legacyDefaults)
        check(migratedSettings.enterprise.transportChoice == .enterprise,
              "Legacy persisted even_hub transport MUST auto-migrate to .enterprise on upgrade (got \(migratedSettings.enterprise.transportChoice.rawValue))")

        // 12b: Cold launch with saved pair while CoreBluetooth is still .unknown MUST NOT call connectG2 immediately
        // and produce `G2 pair: bluetoothUnavailable` + `overallPhase == .failed`!
        let tmpDir = FileManager.default.temporaryDirectory.appendingPathComponent("cold-boot-\(UUID().uuidString)")
        try? FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmpDir) }
        let store = EnterpriseLicenseStore(documentsDirectory: tmpDir, bundle: .main)
        let sig = Data(repeating: 0xAB, count: 64).base64EncodedString()
        let licJSON = """
        {"format":"enterprise-sdk-license-v1","app_id":"com.joat.brain","licenses":[{"sn":"S200G2TEST0279","signature":"\(sig)"}]}
        """.data(using: .utf8)!
        _ = try? store.saveImportedLicense(jsonData: licJSON)
        freshSettings.enterprise.upsertSavedPair(SavedG2EndpointRecord(
            serialNumber: "S200G2TEST0279",
            leftUUID: UUID().uuidString,
            rightUUID: UUID().uuidString,
            lastConnectedAt: Date()
        ))

        let coldSdk = HostileEvenHubMockSDK()
        coldSdk.bluetoothPoweredOn = false
        let coldSession = EnterpriseG2SessionManager(
            licenseStore: store,
            settings: freshSettings,
            sdkFactory: { _, _, _, onEv, _, onHub, _ in
                coldSdk.onEvent = onEv
                coldSdk.onEvenHubEvent = onHub
                return coldSdk
            }
        )
        coldSession.bootIfPossible()
        await waitAsync(0.05)
        check(coldSession.overallPhase != .failed && coldSession.lastError != "G2 pair: bluetoothUnavailable" && coldSdk.connectAttempts.isEmpty,
              "Cold launch before CoreBluetooth .poweredOn MUST NOT call connectG2 or emit failed/bluetoothUnavailable (phase=\(coldSession.overallPhase.rawValue), err=\(coldSession.lastError ?? "nil"), connects=\(coldSdk.connectAttempts.count))")
        // Now Bluetooth powers on -> deferred auto-connect MUST fire automatically once!
        coldSdk.bluetoothPoweredOn = true
        coldSession.notifyBluetoothState(.poweredOn)
        await waitAsync(0.05)
        check(coldSdk.connectAttempts.count == 1 && coldSdk.connectAttempts.first?.serial == "S200G2TEST0279",
              "Deferred saved-pair auto-connect MUST fire cleanly once Bluetooth transitions to .poweredOn (connects=\(coldSdk.connectAttempts.count))")

        // 12c: .evenota package inspector — valid EVENOTA header extracts exact version, non-OTA file fails loudly!
        var validOta = Data(repeating: 0, count: 64 + 16 + 16 + 128)
        validOta.replaceSubrange(0..<8, with: "EVENOTA\0".utf8)
        validOta[8] = 1 // 1 component
        validOta.replaceSubrange(48..<(48 + "s200_2.5.1".utf8.count), with: "s200_2.5.1".utf8)
        validOta.replaceSubrange(80..<88, with: "evenota\0".utf8)
        let inspected = try? G2OtaPackageInspector.inspect(validOta)
        let bogusRejected = (try? G2OtaPackageInspector.inspect(Data("not an ota file".utf8))) == nil
        check(inspected?.targetVersion == "2.5.1" && inspected?.componentCount == 1 && bogusRejected,
              "G2OtaPackageInspector MUST extract s200_ version from valid .evenota and reject arbitrary files (ver=\(inspected?.targetVersion ?? "nil"), bogusRejected=\(bogusRejected))")
    }

    print("\n=== TEST 13: Time-sync conflict safety (close active page -> syncTime -> restore active surface, NOT Home reset) ===")
    do {
        let h = await makeHarness(micMode: "on_demand")
        defer { h.cleanup() }
        // Mount a non-Home surface (Agent Terminal)
        h.link.send([
            "kind": "terminal.view",
            "laneKey": "claude",
            "state": "ready",
            "focus": "Agent Terminal",
            "roster": "● CLAUDE · ready",
            "pod": "Ready",
            "stream": "Standing by",
            "footer": "tap: speak · menu: agent · 2x: sessions",
        ])
        await waitAsync(0.05)
        check(h.sdk.hasActivePage, "Precondition: Agent Terminal page is active before manual clock sync")

        // Negative control: calling mock SDK syncTime directly while page is active MUST fail .busy!
        var directErr: Error?
        h.sdk.syncTime { if case .failure(let e) = $0 { directErr = e } }
        check((directErr as? EnterpriseCommandError) == .busy,
              "Negative control: Direct SDK syncTime while page is active MUST fail .busy")

        // Now call session.syncClockNow(): MUST close page first, succeed syncTime with !hasActivePage,
        // and restore Agent Terminal via onRestoreWorkspace (NOT reset to Home via onPairReady!).
        var pairReadyCalledAgain = false
        let origPairReady = h.session.onPairReady
        h.session.onPairReady = { sn in
            pairReadyCalledAgain = true
            origPairReady?(sn)
        }
        var restoreCalled = false
        let origRestore = h.session.onRestoreWorkspace
        h.session.onRestoreWorkspace = {
            restoreCalled = true
            origRestore?()
        }
        var syncSucceeded = false
        h.session.syncClockNow { result in
            if case .success = result { syncSucceeded = true }
        }
        await waitAsync(0.15)
        let lastSync = h.sdk.syncTimeCalls.last
        check(syncSucceeded && lastSync?.hadActivePage == false && restoreCalled && !pairReadyCalledAgain && h.session.lastClockSyncAt != nil && !h.session.clockDriftDetected,
              "syncClockNow MUST close page before syncTime, record sync timestamp, and restore active surface via onRestoreWorkspace instead of resetting via onPairReady (ok=\(syncSucceeded), hadPage=\(String(describing: lastSync?.hadActivePage)), restore=\(restoreCalled), resetHome=\(pairReadyCalledAgain), syncedAt=\(String(describing: h.session.lastClockSyncAt)))")
    }

    print("\n=== TEST 14: High-frequency audio zero-UI-churn + connect panel burst coalescing ===")
    do {
        let h = await makeHarness(micMode: "glasses")
        defer { h.cleanup() }
        await waitAsync(0.10)

        // 14a: Feed 50 rapid glasses audio events with fluctuating direction and same speakerRole ->
        // MUST NOT fire EnterpriseG2SessionManager.objectWillChange 100 times (SwiftUI 50Hz main-thread churn)!
        var publishCount = 0
        let cancellable = h.session.objectWillChange.sink { _ in
            publishCount += 1
        }
        defer { cancellable.cancel() }
        let pcm = Data(repeating: 0x05, count: 3200)
        for i in 0..<50 {
            h.sdk.onEvenHubEvent?(EnterpriseHubEvent(
                namespace: EnterpriseG2SessionManager.namespace,
                serialNumber: "S200G2TEST0279",
                endpointID: UUID(),
                side: "right",
                sessionGeneration: 1,
                attemptGeneration: 1,
                operation: UInt64(100 + i),
                phase: "input",
                event: "audioEvent",
                failure: nil,
                heartbeatCount: 1,
                details: ["audioPcm": pcm, "speakerRole": "self", "direction": (i % 7) - 3]
            ))
        }
        check(publishCount <= 2,
              "50 audioEvent frames with steady speakerRole MUST NOT trigger 50-100 SwiftUI objectWillChange storms (publishCount=\(publishCount))")

        // 14b: Burst of 6 simultaneous Home downlinks (ambient + notifications + 4 panel tabs) MUST coalesce
        // into <= 2 updateText calls (and NOT trigger renders for inactive tabs)!
        let beforePanels = h.sdk.commands.count
        h.link.send(["kind": "hud.ambient", "temperature": "71°", "condition": "Sunny", "unread": 2])
        h.link.send(["kind": "hud.notifications", "cards": [["app": "Mail", "sender": "Sam", "body": "Ready to ship"]]])
        for (idx, tabName) in ["planner", "news", "pomodoro", "quicknotes"].enumerated() {
            h.link.send([
                "kind": "hud.panel",
                "tab": tabName,
                "rev": idx + 1,
                "headline": "Headline \(idx)",
                "rows": ["Row A \(idx)", "Row B \(idx)"],
            ])
        }
        await waitAsync(0.15)
        let textUpdatesInBurst = h.sdk.commands[beforePanels...].filter { $0.name == "updateText" }.count
        check(textUpdatesInBurst >= 1 && textUpdatesInBurst <= 3,
              "Simultaneous 6-downlink Home burst MUST coalesce into a single Home refresh (textUpdates=\(textUpdatesInBurst))")
    }

    print("\n=== TEST 15: Contextual Menu Wire Contract (Messages + QuickNotes lead actions NEVER dropped by position=0) ===")
    do {
        let h = await makeHarness(micMode: "on_demand")
        defer { h.cleanup() }
        var hb: UInt32 = 500

        func latestMenuItems() -> [[String: Any]] {
            for cmd in h.sdk.commands.reversed() where cmd.name == "createPage" || cmd.name == "rebuildPage" {
                if let menu = cmd.parameters["menu"] as? [String: Any],
                   let items = menu["items"] as? [[String: Any]] {
                    return items
                }
            }
            return []
        }

        // 15a: Home contextual menu MUST lead with "Messages", have <=10 items, and OMIT `position` on ALL items
        // (mixing position:0 on item 0 with position:1..N drops item 0 = "Messages" on real G2 firmware!).
        let homeMenu = latestMenuItems()
        let homeNames = homeMenu.compactMap { $0["itemName"] as? String }
        let homeHasAnyPosition = homeMenu.contains { $0["position"] != nil }
        check(homeNames.first == "Messages" && !homeHasAnyPosition && homeMenu.count <= 10,
              "Home menu MUST put Messages at index 0 with ZERO `position` fields so firmware never drops Messages (names=\(homeNames), hasPos=\(homeHasAnyPosition))")

        // Clicking Messages from Home contextual menu MUST emit capmenu -> Messages
        if let msgId = homeMenu.first?["itemId"] as? Int {
            let beforeCmds = h.sdk.commands.count
            sendHub(h.sdk, leftID: h.leftID, event: "menuItemClick", details: ["itemId": msgId], hb: &hb)
            await waitAsync(0.10)
            let openedMessages = h.sdk.commands[beforeCmds...].contains { cmd in
                guard cmd.name == "rebuildPage" || cmd.name == "createPage" else { return false }
                let lists = cmd.parameters["listObjects"] as? [[String: Any]] ?? []
                let texts = cmd.parameters["textObjects"] as? [[String: Any]] ?? []
                return !lists.isEmpty || texts.contains { ($0["content"] as? String ?? "").contains("Messages") || ($0["content"] as? String ?? "").contains("New message") }
            }
            check(openedMessages, "Clicking Messages in Home contextual menu MUST open Messages surface")
        } else {
            check(false, "Home menu missing Messages itemId")
        }

        // 15b: Saved QuickNote reader (`QUICKNOTES · NOTE`) MUST lead with "Add to note", include "Messages",
        // omit `position` on all items, and NOT duplicate "QuickNotes".
        h.link.send([
            "kind": "hud.list",
            "title": "QUICKNOTES · NOTE",
            "requestId": "qn-menu-test-1",
            "items": [String](),
            "body": "Architecture Review\n\nTRANSCRIPT\nWe aligned on Enterprise SDK direct BLE.",
            "hint": "left x2: back",
            "selectable": false,
            "noteCanCreateReminders": true,
        ])
        await waitAsync(0.08)
        let savedMenu = latestMenuItems()
        let savedNames = savedMenu.compactMap { $0["itemName"] as? String }
        let savedHasPos = savedMenu.contains { $0["position"] != nil }
        check(savedNames.prefix(2) == ["Add to note", "Create reminders"]
              && savedNames.contains("Messages")
              && !savedNames.contains("QuickNotes")
              && !savedHasPos
              && savedMenu.count <= 10,
              "Saved QuickNote menu MUST lead with Add to note + Create reminders, include Messages, omit QuickNotes self-entry, and omit position (names=\(savedNames), hasPos=\(savedHasPos))")

        // 15c: Live QuickNote (`QUICKNOTES · NEW NOTE`) MUST lead with Undo last input, AI cues (when cuesEnabled=true),
        // Prep notes, include Messages, omit QuickNotes self-entry, and omit position.
        h.link.send([
            "kind": "hud.list",
            "title": "QUICKNOTES · NEW NOTE",
            "requestId": "qn-menu-test-2",
            "items": [String](),
            "body": "Tap to record, or hold to talk.",
            "hint": "00:00 · tap: record · hold: talk",
            "selectable": true,
            "cuesEnabled": true,
        ])
        await waitAsync(0.08)
        let liveMenu = latestMenuItems()
        let liveNames = liveMenu.compactMap { $0["itemName"] as? String }
        let liveHasPos = liveMenu.contains { $0["position"] != nil }
        check(liveNames.prefix(3) == ["Undo last input", "AI cues", "Prep notes"]
              && liveNames.contains("Messages")
              && !liveNames.contains("QuickNotes")
              && !liveHasPos
              && liveMenu.count <= 10,
              "Live QuickNote menu MUST lead with Undo last input + AI cues + Prep notes, include Messages, omit QuickNotes self-entry, and omit position (names=\(liveNames), hasPos=\(liveHasPos))")

        // 15d: Timekeeping menu MUST NOT duplicate "Pomodoro" and MUST omit position.
        h.link.send([
            "kind": "hud.panel",
            "tab": "pomodoro",
            "pomodoro": ["mode": "pomodoro", "phase": "focus", "running": true, "lengthMs": 1_500_000, "remainingMs": 900_000, "completed": 0, "blocksPerSet": 4],
            "rows": ["Pause focus", "Reset block"],
        ])
        h.link.send([
            "kind": "hud.list",
            "title": "POMODORO",
            "requestId": "tk-menu-1",
            "items": ["Pause focus", "Reset block"],
            "hint": "tap: choose · 2x tap: home",
            "selectable": true,
        ])
        await waitAsync(0.08)
        let tkMenu = latestMenuItems()
        let tkNames = tkMenu.compactMap { $0["itemName"] as? String }
        let pomoCount = tkNames.filter { $0 == "Pomodoro" }.count
        check(tkNames.prefix(3) == ["Pomodoro", "Timer", "Stopwatch"]
              && pomoCount == 1
              && tkNames.contains("Messages")
              && !tkMenu.contains { $0["position"] != nil },
              "Timekeeping menu MUST lead with Pomodoro/Timer/Stopwatch once (no duplicate Pomodoro), include Messages, and omit position (names=\(tkNames))")
    }

    print("\n=== TEST 16: Real QuickNotes + Prep + CapabilityMenu E2E (Start New Note, Prep Picker, Saved Note Menu, Back, Archive Paging) ===")
    do {
        let tmpDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("joat-qn-e2e-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmpDir) }

        let sig64 = Data(repeating: 0xAB, count: 64).base64EncodedString()
        let lic = "{\"format\":\"enterprise-sdk-license-v1\",\"app_id\":\"com.joat.brain\",\"licenses\":[{\"sn\":\"G2SN0012345678\",\"signature\":\"\(sig64)\"}]}".data(using: .utf8)!
        let store = EnterpriseLicenseStore(documentsDirectory: tmpDir, bundle: .main)
        _ = try? store.saveImportedLicense(jsonData: lic)

        let prevChoice = JOATSettings.shared.enterprise.transportChoice
        let prevMic = JOATSettings.shared.mic.mode
        JOATSettings.shared.enterprise.transportChoice = .enterprise
        JOATSettings.shared.mic.mode = .onDemand
        defer {
            JOATSettings.shared.enterprise.transportChoice = prevChoice
            JOATSettings.shared.mic.mode = prevMic
        }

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
            },
            initialBluetoothState: .poweredOn
        )
        session.bootIfPossible()
        let link = EnterpriseGlassesLink(session: session)
        let hud = Hud(link: link)
        let panels = PanelPublisher(link: link)
        let confirm = ConfirmGate(link: link)
        let reminders = Reminders(link: link, hud: hud, confirm: confirm)
        let cards = Cards(link: link, defaults: UserDefaults(suiteName: "qn.e2e.\(UUID().uuidString)")!)
        let qn = QuickNotes(link: link, hud: hud, directory: tmpDir)
        let prep = Prep(directory: tmpDir, aiEnabled: false)
        _ = prep.create(title: "Q4 Board Prep")
        qn.prep = prep
        let capMenu = CapabilityMenu(link: link, panels: panels, reminders: reminders, cards: cards, quickNotes: qn)
        qn.menu = capMenu
        link.onUplink = { kind, obj, _ in
            capMenu.handle(kind: kind, message: obj)
        }

        // Seed 1 saved Voice Note + 1 saved Text Note in temp directory
        _ = qn.savePage(id: nil, typed: "Existing board notes from yesterday.", inkChanged: false, quiet: true)
        _ = qn.saveTextFromTool("Exact reminder checklist for Friday.")

        let leftID = UUID(), rightID = UUID()
        for (side, ep): (EnterpriseTempleSide?, UUID?) in [(.left, leftID), (.right, rightID), (nil, nil)] {
            sdk.onEvent?(EnterpriseConnectionEvent(
                namespace: EnterpriseG2SessionManager.namespace, serialNumber: "G2SN0012345678",
                side: side, endpointID: ep, sessionGeneration: 1, attemptGeneration: 1, phase: .ready, failure: nil
            ))
        }
        await waitAsync(0.20)
        var hb: UInt32 = 700

        func latestPage() -> [String: Any]? {
            sdk.commands.reversed().first { $0.name == "createPage" || $0.name == "rebuildPage" }?.parameters
        }
        func latestListItems() -> [String] {
            guard let lists = latestPage()?["listObjects"] as? [[String: Any]],
                  let itemContainer = lists.first?["itemContainer"] as? [String: Any],
                  let names = itemContainer["itemNames"] as? [String] else { return [] }
            return names
        }
        func latestMenu() -> [[String: Any]] {
            (latestPage()?["menu"] as? [String: Any])?["items"] as? [[String: Any]] ?? []
        }

        // 16a: Open QuickNotes from Home via contextual menu -> list shows "+ Create new note" + 2 existing notes
        let homeMenu = latestMenu()
        let qnMenuId = homeMenu.first { ($0["itemName"] as? String) == "QuickNotes" }?["itemId"] as? Int ?? 106
        sendHub(sdk, leftID: leftID, event: "menuItemClick", details: ["itemId": qnMenuId], hb: &hb)
        await waitAsync(0.10)
        let qnRows = latestListItems()
        check(qnRows.first == "+ Create new note" && qnRows.count == 3,
              "Opening QuickNotes MUST show [+ Create new note, ...2 saved notes] (got \(qnRows))")

        // 16b: Tap "+ Create new note" (row 0) -> opens QUICKNOTES · PREP NOTE with ["● Q4 Board Prep", "Skip & start"]
        sendHub(sdk, leftID: leftID, event: "click", details: ["selectedItemIndex": 0, "containerName": "list"], hb: &hb)
        await waitAsync(0.10)
        let prepRows = latestListItems()
        check(prepRows.count == 2 && prepRows[0].contains("Q4 Board Prep") && prepRows[1] == "Skip & start",
              "Tapping + Create new note with Prep Notes saved MUST open QUICKNOTES · PREP NOTE (got \(prepRows))")

        // 16c: Tap "Skip & start" (row 1) -> MUST start a NEW QuickNote (qn.active == true, QUICKNOTES · NEW NOTE)!
        // Previously BROKEN because EnterpriseGlassesLink hardcoded quickNotesPageIndex=0, triggering QuickNotes.swift:1616!
        sendHub(sdk, leftID: leftID, event: "click", details: ["selectedItemIndex": 1, "containerName": "list"], hb: &hb)
        await waitAsync(0.10)
        let liveTextsAfterSkip = (latestPage()?["textObjects"] as? [[String: Any]] ?? []).compactMap { $0["content"] as? String }.joined(separator: "\n")
        check(qn.active && liveTextsAfterSkip.contains("Tap to record"),
              "Tapping 'Skip & start' on QUICKNOTES · PREP NOTE MUST start a new QuickNote (active=\(qn.active), text=\(liveTextsAfterSkip.prefix(60)))")

        // 16d: Tap live note to start recording, then simulate contextual menu gesture (click + longPress + foregroundEnter + longPressRelease):
        // opening the menu MUST send quicknotes-hold-cancel so recording state does NOT accidentally flip!
        sendHub(sdk, leftID: leftID, event: "click", details: ["containerName": "main"], hb: &hb)
        await waitAsync(0.06)
        let wasRecording = qn.isCapturingNoteAudio
        sendHub(sdk, leftID: leftID, event: "click", details: ["containerName": "main"], hb: &hb)
        sendHub(sdk, leftID: leftID, event: "longPress", details: ["containerName": "main"], hb: &hb)
        sendHub(sdk, leftID: leftID, event: "foregroundEnter", details: ["kind": "system"], hb: &hb)
        sendHub(sdk, leftID: leftID, event: "longPressRelease", details: ["containerName": "main"], hb: &hb)
        sendHub(sdk, leftID: leftID, event: "foregroundExit", details: ["kind": "system"], hb: &hb)
        await waitAsync(0.08)
        check(wasRecording && qn.isCapturingNoteAudio,
              "Opening G2 contextual menu (tap + longPress -> foregroundEnter) on live QuickNote MUST undo menu tap and preserve recording state (before=\(wasRecording), after=\(qn.isCapturingNoteAudio))")

        // 16e: Double-tap on live note -> QUICKNOTES · FINISH -> tap Discard -> returns to QUICKNOTES list!
        sendHub(sdk, leftID: leftID, event: "doubleClick", details: ["containerName": "main"], hb: &hb)
        await waitAsync(0.08)
        let finishRows = latestListItems()
        let discardIdx = finishRows.firstIndex(of: "Discard") ?? -1
        check(discardIdx >= 0, "Double-tap on live QuickNote MUST open QUICKNOTES · FINISH with Discard (got \(finishRows))")
        if discardIdx >= 0 {
            sendHub(sdk, leftID: leftID, event: "click", details: ["selectedItemIndex": discardIdx, "containerName": "list"], hb: &hb)
            await waitAsync(0.08)
        }
        check(!qn.active && latestListItems().first == "+ Create new note",
              "Discarding live QuickNote from QUICKNOTES · FINISH MUST return cleanly to QUICKNOTES list (active=\(qn.active), rows=\(latestListItems()))")

        // 16f: Start a NEW QuickNote by picking row 0 ("● Q4 Board Prep") on QUICKNOTES · PREP NOTE!
        sendHub(sdk, leftID: leftID, event: "click", details: ["selectedItemIndex": 0, "containerName": "list"], hb: &hb)
        await waitAsync(0.08)
        sendHub(sdk, leftID: leftID, event: "click", details: ["selectedItemIndex": 0, "containerName": "list"], hb: &hb)
        await waitAsync(0.08)
        check(qn.active, "Tapping a Prep Note (row 0) on QUICKNOTES · PREP NOTE MUST start a new QuickNote instead of looping back to Prep Picker (active=\(qn.active))")
        // Cleanly discard it before testing saved notes
        sendHub(sdk, leftID: leftID, event: "doubleClick", details: ["containerName": "main"], hb: &hb)
        await waitAsync(0.06)
        if let dIdx = latestListItems().firstIndex(of: "Discard") {
            sendHub(sdk, leftID: leftID, event: "click", details: ["selectedItemIndex": dIdx, "containerName": "list"], hb: &hb)
            await waitAsync(0.08)
        }

        // 16g: Tap existing saved Voice Note -> opens QUICKNOTES · NOTE with "Add to note" in menu -> click "Add to note" resumes note!
        let listBeforeVoice = latestListItems()
        let voiceIdx = listBeforeVoice.firstIndex { $0.contains("●") } ?? 1
        sendHub(sdk, leftID: leftID, event: "click", details: ["selectedItemIndex": voiceIdx, "containerName": "list"], hb: &hb)
        await waitAsync(0.10)
        let savedVoiceMenu = latestMenu()
        let savedVoiceNames = savedVoiceMenu.compactMap { $0["itemName"] as? String }
        check(savedVoiceNames.first == "Add to note" && savedVoiceNames.contains("Messages") && !savedVoiceMenu.contains { $0["position"] != nil },
              "Existing saved Voice Note menu MUST lead with 'Add to note', contain 'Messages', and omit position (names=\(savedVoiceNames))")

        // Test 2x tap Back from QUICKNOTES · NOTE -> MUST return to QUICKNOTES list (NOT stay trapped!)
        sendHub(sdk, leftID: leftID, event: "doubleClick", details: ["containerName": "main"], hb: &hb)
        await waitAsync(0.10)
        check(latestListItems().first == "+ Create new note",
              "Double-tap Back from saved Voice Note (QUICKNOTES · NOTE) MUST return to QUICKNOTES list (got \(latestListItems()))")

        // Reopen saved Voice Note and trigger "Add to note" from menu -> MUST resume existing note into live editor!
        sendHub(sdk, leftID: leftID, event: "click", details: ["selectedItemIndex": voiceIdx, "containerName": "list"], hb: &hb)
        await waitAsync(0.08)
        let addMenuId = latestMenu().first { ($0["itemName"] as? String) == "Add to note" }?["itemId"] as? Int ?? 208
        sendHub(sdk, leftID: leftID, event: "menuItemClick", details: ["itemId": addMenuId], hb: &hb)
        await waitAsync(0.10)
        check(qn.active, "Clicking 'Add to note' from saved Voice Note menu MUST resume existing note into live editor (active=\(qn.active))")
        // Discard resumed edit back to list
        sendHub(sdk, leftID: leftID, event: "doubleClick", details: ["containerName": "main"], hb: &hb)
        await waitAsync(0.06)
        if let dIdx = latestListItems().firstIndex(of: "Discard") {
            sendHub(sdk, leftID: leftID, event: "click", details: ["selectedItemIndex": dIdx, "containerName": "list"], hb: &hb)
            await waitAsync(0.08)
        }

        // 16h: Seed 16 more notes so page 2 exists -> tap "▼ Older notes" -> tap a note on page 2 -> MUST open that note!
        for n in 1...16 {
            _ = qn.saveTextFromTool("Archive note number \(n) for page two test.")
        }
        sendHub(sdk, leftID: leftID, event: "menuItemClick", details: ["itemId": qnMenuId], hb: &hb)
        await waitAsync(0.08)
        let p1Items = latestListItems()
        let olderIdx = p1Items.firstIndex { $0.contains("Older notes") } ?? -1
        check(olderIdx > 0, "With >15 notes, QUICKNOTES list page 1 MUST include '▼ Older notes' (items=\(p1Items.count))")
        if olderIdx > 0 {
            sendHub(sdk, leftID: leftID, event: "click", details: ["selectedItemIndex": olderIdx, "containerName": "list"], hb: &hb)
            await waitAsync(0.10)
            let p2Items = latestListItems()
            check(p2Items.contains { $0.contains("Newer notes") },
                  "Tapping '▼ Older notes' MUST advance to QUICKNOTES page 2 with '▲ Newer notes' (got \(p2Items))")
            // Tap row 1 on page 2 -> MUST open that saved note (NOT dropped by hardcoded quickNotesPageIndex=0!)
            sendHub(sdk, leftID: leftID, event: "click", details: ["selectedItemIndex": 1, "containerName": "list"], hb: &hb)
            await waitAsync(0.10)
            let p2ReaderTexts = (latestPage()?["textObjects"] as? [[String: Any]] ?? []).compactMap { $0["content"] as? String }.joined(separator: "\n")
            check(p2ReaderTexts.contains("Exact text") || p2ReaderTexts.contains("TRANSCRIPT"),
                  "Tapping a note on QUICKNOTES page 2 MUST open that note instead of dropping tap (text=\(p2ReaderTexts.prefix(60)))")
        }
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
