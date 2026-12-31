// Live-Seam Verification Harness for EnterpriseGlassesLink -> EvenHub Wire Stream.
//
// Compiles the REAL apps/ios-companion/Sources/*.swift modules and drives the real
// EnterpriseG2SessionManager + EnterpriseGlassesLink + GlassWorkspacePresenter +
// G2CommandScheduler through a cross-feature interactive user journey via
// a seam G2NativeSDKProtocol, dumping EVERY emitted wire command, BMP4 tile,
// uplink event, and G2FirmwareText pretext parity probe to JSON.
//
// Usage:
//   DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer xcrun swift \
//     tests/ios/run_enterprise_live_seam.swift <output-trace.json>

import Foundation

#if !JOAT_COMPILED_WITH_SOURCES
private func resolveSimulatorUDID(env: [String: String]) -> String {
    if let selected = env["JOAT_SIMULATOR_UDID"], !selected.isEmpty { return selected }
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
                if state == "Booted", name.contains("iPhone"), !udid.isEmpty { return udid }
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
    // Match the app's bundled assets. A simulator process reading the checkout
    // under Documents directly can block in loadAtlas during the first render.
    for asset in ["even-font.json", "even-font.png"] {
        let source = repoRoot.appendingPathComponent("apps/ios-companion/Fonts/\(asset)")
        do {
            try FileManager.default.copyItem(at: source, to: tempDir.appendingPathComponent(asset))
        } catch {
            fputs("Failed to stage \(asset): \(error)\n", stderr)
            exit(1)
        }
    }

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
    if let paired = env["JOAT_EVEN_PAIR_DIR"] { sim.arguments?.append(paired) }
    sim.environment = env
    try? sim.run()
    sim.waitUntilExit()
    exit(sim.terminationStatus)
}

runEntry()

#else
import Network

/// Tiny real loopback HTTP server for `MacMessages` inside the live-seam harness so
/// confirmed Send New & Reply requests complete real `POST /v1/send` round-trips and
/// trigger `Messages.finishSent` (`hud.receipt` + `onThreadChange` + `onChange`).
private final class LoopbackMacMessagesStub: @unchecked Sendable {
    private var listener: NWListener?
    private let queue = DispatchQueue(label: "joat.seam.macstub")
    private(set) var port: UInt16 = 0
    private var sentCount = 0
    var sendCount: Int { queue.sync { sentCount } }

    func start() -> String? {
        let ready = DispatchSemaphore(value: 0)
        guard let params = try? NWParameters.tcp.copy() as? NWParameters else { return nil }
        params.requiredLocalEndpoint = NWEndpoint.hostPort(host: .ipv4(.loopback), port: .any)
        guard let listener = try? NWListener(using: params) else { return nil }
        self.listener = listener
        listener.stateUpdateHandler = { [weak self] state in
            if case .ready = state {
                self?.port = listener.port?.rawValue ?? 0
                ready.signal()
            } else if case .failed = state {
                ready.signal()
            }
        }
        listener.newConnectionHandler = { [weak self] conn in
            self?.handle(conn)
        }
        listener.start(queue: queue)
        _ = ready.wait(timeout: .now() + 2.0)
        guard port > 0 else { return nil }
        return "http://127.0.0.1:\(port)"
    }

    func stop() {
        listener?.cancel()
        listener = nil
    }

    private func handle(_ conn: NWConnection) {
        conn.start(queue: queue)
        conn.receive(minimumIncompleteLength: 1, maximumLength: 65536) { [weak self] data, _, _, _ in
            let reqStr = data.flatMap { String(data: $0, encoding: .utf8) } ?? ""
            let firstLine = reqStr.components(separatedBy: "\r\n").first ?? ""
            let bodyJSON: String
            if firstLine.contains("POST /v1/send") {
                self?.sentCount += 1
                bodyJSON = "{\"ok\":true}"
            } else if firstLine.contains("/v1/threads") {
                bodyJSON = "{\"threads\":[]}"
            } else if firstLine.contains("/v1/history") {
                bodyJSON = "{\"messages\":[]}"
            } else {
                bodyJSON = "{\"ok\":true}"
            }
            let bodyData = Data(bodyJSON.utf8)
            let header = "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: \(bodyData.count)\r\nConnection: close\r\n\r\n"
            var resp = Data(header.utf8)
            resp.append(bodyData)
            conn.send(content: resp, completion: .contentProcessed { _ in
                conn.cancel()
            })
        }
    }
}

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
    let inputEndpoint = UUID()
    private(set) var pageSessionID: UInt32 = 0
    var onEvent: ((EnterpriseConnectionEvent) -> Void)?
    var onBusinessEvent: ((EnterpriseBusinessFrameEvent) -> Void)?
    var onEvenHubEvent: ((EnterpriseHubEvent) -> Void)?
    var onOtaEvent: ((EnterpriseOtaProgressEvent) -> Void)?

    /// Exact BLE wire-fragmentation & airtime model derived directly from
    /// `EvenDevicesSDK 0.1.0-beta.17` sources:
    /// - `G2BusinessWire.swift:37-65`: `frameLimit = min(acknowledged, singleATT)`,
    ///   `capacity = min(255, frameLimit - 8)`, `lastCapacity = capacity - 2`
    /// - `G2EvenHubCommands.swift:217`: 4,096 B image fragments (`updateImage`)
    /// - `EvenDevicesG2SDK.swift:268, 401-402, 1070-1074`: serial `.withResponse` per ATT packet,
    ///   3,000 ms timeout per logical command / 4 KB image chunk
    /// - `G2EvenHubSession.swift:185, 316, 338-371`: single-flight lock (`page.pendingID`),
    ///   5,000 ms native SDK heartbeat renewal between chunks / while active
    struct BleProfile {
        let label: String
        let singleATTMax: Int       // iOS peripheral.maximumWriteValueLength(for: .withoutResponse)
        let attRttIdleMs: Double    // 1 BLE connection interval (.withResponse -> didWriteValueFor)
        let attRttAudioMs: Double   // contended RTT while 4-mic LC3 6402 STREAM notifications run
        let fwTextAckMs: Double     // firmware LVGL text update + 8402 ACK
        let fwPageAckMs: Double     // firmware createPage/rebuildPage layout + 8402 ACK
        let fwImageChunkAckMs: Double // firmware 4 KB image fragment decode/store + 8402 ACK

        /// Exact `G2BusinessFrame.requests` packet count (`G2BusinessWire.swift:44-65`).
        func attPacketCount(logicalPayloadBytes: Int) -> Int {
            let frameLimit = singleATTMax // writeLimit = min(acknowledged, singleATT)
            guard logicalPayloadBytes > 0, frameLimit >= 11 else { return 1 }
            let capacity = min(255, frameLimit - 8)
            let lastCapacity = capacity - 2
            var offset = 0
            var slices = 0
            while offset < logicalPayloadBytes {
                let remaining = logicalPayloadBytes - offset
                let size = remaining <= lastCapacity ? remaining : min(capacity, remaining - 1)
                offset += size
                slices += 1
            }
            return max(1, slices)
        }
    }

    // Standard iOS BLE MTU 185 (singleATT=182, cap=174) and high-MTU 247 (singleATT=244, cap=236).
    static let profileMtu185 = BleProfile(
        label: "ios_mtu185", singleATTMax: 182,
        attRttIdleMs: 30.0, attRttAudioMs: 55.0,
        fwTextAckMs: 35.0, fwPageAckMs: 65.0, fwImageChunkAckMs: 180.0
    )
    static let profileMtu247 = BleProfile(
        label: "ios_mtu247", singleATTMax: 244,
        attRttIdleMs: 22.5, attRttAudioMs: 45.0,
        fwTextAckMs: 35.0, fwPageAckMs: 65.0, fwImageChunkAckMs: 180.0
    )
    static let profileMtu150Min = BleProfile(
        label: "sdk_min_mtu150", singleATTMax: 147,
        attRttIdleMs: 30.0, attRttAudioMs: 55.0,
        fwTextAckMs: 35.0, fwPageAckMs: 65.0, fwImageChunkAckMs: 180.0
    )

    struct CommandWireEstimate {
        let logicalBytes: Int
        let imageBytes: Int
        let imageChunks: Int
        let attPackets185: Int
        let attPackets247: Int
        let attPackets150: Int
        let idleMs185: Double
        let audioMs185: Double
        let idleMs247: Double
        let audioMs247: Double
        let maxChunkAudioMs185: Double
        let maxChunkIdleMs185: Double
        let maxChunkAudioMs150: Double
    }

    static func estimateLogicalProtobufBytes(name: String, parameters: [String: Any]) -> Int {
        switch name {
        case "updateText":
            let content = (parameters["content"] as? String) ?? ""
            let cname = (parameters["containerName"] as? String) ?? ""
            return 28 + cname.utf8.count + content.utf8.count
        case "updateImage":
            let data = (parameters["data"] as? Data) ?? Data()
            let cname = (parameters["containerName"] as? String) ?? ""
            let chunks = max(1, (data.count + 4095) / 4096)
            return data.count + chunks * (40 + cname.utf8.count)
        case "createPage", "rebuildPage":
            var bytes = 24
            for t in (parameters["textObjects"] as? [[String: Any]] ?? []) {
                let c = (t["content"] as? String) ?? ""
                let n = (t["containerName"] as? String) ?? ""
                bytes += 42 + n.utf8.count + c.utf8.count
            }
            for l in (parameters["listObjects"] as? [[String: Any]] ?? []) {
                let n = (l["containerName"] as? String) ?? ""
                let ic = l["itemContainer"] as? [String: Any]
                let names = ic?["itemNames"] as? [String] ?? []
                bytes += 46 + n.utf8.count + names.reduce(0) { $0 + 3 + $1.utf8.count }
            }
            for im in (parameters["imageObjects"] as? [[String: Any]] ?? []) {
                let n = (im["containerName"] as? String) ?? ""
                bytes += 26 + n.utf8.count
            }
            if let menu = parameters["menu"] as? [String: Any],
               let items = menu["items"] as? [[String: Any]] {
                bytes += 8
                for m in items {
                    let n = (m["itemName"] as? String) ?? ""
                    bytes += 14 + n.utf8.count
                    for sub in (m["subItems"] as? [[String: Any]] ?? []) {
                        let sn = (sub["itemName"] as? String) ?? ""
                        bytes += 8 + sn.utf8.count
                    }
                }
            }
            return bytes
        default:
            return 24
        }
    }

    static func estimateCommandWire(name: String, parameters: [String: Any]) -> CommandWireEstimate {
        if name == "updateImage", let data = parameters["data"] as? Data {
            let cname = (parameters["containerName"] as? String) ?? ""
            let chunks = max(1, (data.count + 4095) / 4096)
            var rem = data.count
            var att185 = 0, att247 = 0, att150 = 0
            var idle185 = 0.0, audio185 = 0.0, idle247 = 0.0, audio247 = 0.0
            var maxChunkAudio185 = 0.0, maxChunkIdle185 = 0.0, maxChunkAudio150 = 0.0
            for _ in 0..<chunks {
                let chunkDataBytes = min(4096, rem)
                rem -= chunkDataBytes
                let pbBytes = chunkDataBytes + 40 + cname.utf8.count
                let p185 = profileMtu185.attPacketCount(logicalPayloadBytes: pbBytes)
                let p247 = profileMtu247.attPacketCount(logicalPayloadBytes: pbBytes)
                let p150 = profileMtu150Min.attPacketCount(logicalPayloadBytes: pbBytes)
                att185 += p185; att247 += p247; att150 += p150
                let cIdle185 = Double(p185) * profileMtu185.attRttIdleMs + profileMtu185.fwImageChunkAckMs
                let cAudio185 = Double(p185) * profileMtu185.attRttAudioMs + profileMtu185.fwImageChunkAckMs
                let cIdle247 = Double(p247) * profileMtu247.attRttIdleMs + profileMtu247.fwImageChunkAckMs
                let cAudio247 = Double(p247) * profileMtu247.attRttAudioMs + profileMtu247.fwImageChunkAckMs
                let cAudio150 = Double(p150) * profileMtu150Min.attRttAudioMs + profileMtu150Min.fwImageChunkAckMs
                idle185 += cIdle185; audio185 += cAudio185
                idle247 += cIdle247; audio247 += cAudio247
                maxChunkIdle185 = max(maxChunkIdle185, cIdle185)
                maxChunkAudio185 = max(maxChunkAudio185, cAudio185)
                maxChunkAudio150 = max(maxChunkAudio150, cAudio150)
            }
            return CommandWireEstimate(
                logicalBytes: estimateLogicalProtobufBytes(name: name, parameters: parameters),
                imageBytes: data.count,
                imageChunks: chunks,
                attPackets185: att185,
                attPackets247: att247,
                attPackets150: att150,
                idleMs185: idle185,
                audioMs185: audio185,
                idleMs247: idle247,
                audioMs247: audio247,
                maxChunkAudioMs185: maxChunkAudio185,
                maxChunkIdleMs185: maxChunkIdle185,
                maxChunkAudioMs150: maxChunkAudio150
            )
        }
        let pbBytes = estimateLogicalProtobufBytes(name: name, parameters: parameters)
        let p185 = profileMtu185.attPacketCount(logicalPayloadBytes: pbBytes)
        let p247 = profileMtu247.attPacketCount(logicalPayloadBytes: pbBytes)
        let p150 = profileMtu150Min.attPacketCount(logicalPayloadBytes: pbBytes)
        let isPage = (name == "createPage" || name == "rebuildPage")
        let fw185 = isPage ? profileMtu185.fwPageAckMs : profileMtu185.fwTextAckMs
        let fw247 = isPage ? profileMtu247.fwPageAckMs : profileMtu247.fwTextAckMs
        let idle185 = Double(p185) * profileMtu185.attRttIdleMs + fw185
        let audio185 = Double(p185) * profileMtu185.attRttAudioMs + fw185
        let idle247 = Double(p247) * profileMtu247.attRttIdleMs + fw247
        let audio247 = Double(p247) * profileMtu247.attRttAudioMs + fw247
        let audio150 = Double(p150) * profileMtu150Min.attRttAudioMs + fw185
        return CommandWireEstimate(
            logicalBytes: pbBytes,
            imageBytes: 0,
            imageChunks: 0,
            attPackets185: p185,
            attPackets247: p247,
            attPackets150: p150,
            idleMs185: idle185,
            audioMs185: audio185,
            idleMs247: idle247,
            audioMs247: audio247,
            maxChunkAudioMs185: audio185,
            maxChunkIdleMs185: idle185,
            maxChunkAudioMs150: audio150
        )
    }

    struct RecordedCommand {
        let index: Int
        let checkpoint: String
        let name: String
        let parameters: [String: Any]
        let wire: CommandWireEstimate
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
        let wire = Self.estimateCommandWire(name: name, parameters: parameters)
        commands.append(RecordedCommand(index: idx, checkpoint: currentCheckpoint, name: name, parameters: parameters, wire: wire))

        // Match beta.17's page ownership. Rebuilding keeps the existing session.
        if name == "createPage" {
            pageSessionID += 1
            onEvenHubEvent?(EnterpriseHubEvent(
                namespace: EnterpriseG2SessionManager.namespace, serialNumber: "G2SN0012345678",
                endpointID: inputEndpoint, side: "left", sessionGeneration: 1, attemptGeneration: 1,
                operation: UInt64(pageSessionID), phase: "opening", event: nil, failure: nil,
                heartbeatCount: 0, details: ["pageSessionId": pageSessionID]))
        }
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
                let compressMode = (parameters["compressMode"] as? Int) ?? 0
                guard compressMode == 0 else {
                    fatalError("LiveSeamG2SDK: unexpected non-zero compressMode=\(compressMode) for cid=\(cid) — default wire mode MUST be stripe-free compressMode=0 BMP4!")
                }
                let rawBMP4 = data
                activeImageBMP4Base64[cid] = rawBMP4.base64EncodedString()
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
    let fixedSeamDate = Date(timeIntervalSince1970: floor(Date().timeIntervalSince1970 / 60.0) * 60.0 + 15.0)
    let fixedNowMs = fixedSeamDate.timeIntervalSince1970 * 1000.0
    link.clockNowProviderForTesting = { fixedSeamDate }
    defer { session.disconnect() }

    var uplinks: [[String: Any]] = []
    link.onUplink = { kind, obj, _ in
        uplinks.append(["kind": kind, "payload": jsonSafe(obj)])
    }

    // Bring dual temples ready
    let leftID = sdk.inputEndpoint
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
    await waitAsync(0.38)
    var bootDrain = 0
    while session.scheduler.hasPendingWork && bootDrain < 10 {
        bootDrain += 1
        await waitAsync(0.05)
    }

    // Test-only rendezvous with Even's simulator. Each run owns a private
    // directory. A missing, late or wrong callback must fail the run.
    let pairDirectory = CommandLine.arguments.dropFirst(2).first.map { URL(fileURLWithPath: $0) }
    var sequence = 0
    func exchange(_ payload: [String: Any]) async -> String {
        guard let directory = pairDirectory else { return "" }
        sequence += 1
        let request = directory.appendingPathComponent("\(sequence).request")
        let reply = directory.appendingPathComponent("\(sequence).reply")
        do {
            try JSONSerialization.data(withJSONObject: payload).write(to: request, options: .atomic)
            let deadline = ContinuousClock.now + .seconds(45)
            while ContinuousClock.now < deadline {
                if let response = try? String(contentsOf: reply, encoding: .utf8) {
                    if response.hasPrefix("error:") { throw NSError(domain: response, code: 1) }
                    return response
                }
                try await Task.sleep(for: .milliseconds(10))
            }
        } catch {
            fputs("Even simulator exchange \(sequence) failed: \(error)\n", stderr)
            exit(1)
        }
        fputs("Even simulator timed out on exchange \(sequence)\n", stderr)
        exit(1)
    }

    var hb: UInt32 = 1
    var mainThreadCpuAccumMs = 0.0
    func sendHubGesture(_ requested: String, details: [String: Any] = [:]) async {
        var event = requested
        var actual = details
        if pairDirectory != nil {
            let owner = sdk.pageSessionID
            let key = requested == "menuItemClick" ? "itemId" : "selectedItemIndex"
            var request: [String: Any] = ["gesture": requested, "page": sdk.snapshotActivePageJSON()]
            request["target"] = details[key]
            let reply = await exchange(request)
            let parts = reply.components(separatedBy: ":")
            event = parts[0]
            guard owner == sdk.pageSessionID, event == requested else {
                fputs("Unexpected or retired Even gesture: \(reply), expected \(requested)\n", stderr)
                exit(1)
            }
            actual = [:]
            if parts.count == 2, let selected = UInt64(parts[1]) {
                actual[key] = selected
            }
            if let target = details[key], actual[key] == nil || parts[1] != String(describing: target) {
                fputs("Unexpected Even selection: \(reply)\n", stderr)
                exit(1)
            }
        }
        let t0 = CFAbsoluteTimeGetCurrent()
        hb += 1
        // The simulator reports logical actions only. The mock transport uses
        // the fixture's endpoint and leaves the physical input source unspecified.
        sdk.onEvenHubEvent?(EnterpriseHubEvent(
            namespace: EnterpriseG2SessionManager.namespace,
            serialNumber: "G2SN0012345678",
            endpointID: leftID, side: "left",
            sessionGeneration: 1, attemptGeneration: 1,
            operation: UInt64(sdk.pageSessionID), phase: "input", event: event,
            failure: nil, heartbeatCount: hb,
            details: actual.merging(["pageSessionId": sdk.pageSessionID]) { supplied, _ in supplied }
        ))
        mainThreadCpuAccumMs += (CFAbsoluteTimeGetCurrent() - t0) * 1000.0
    }

    func sendDownlink(_ kind: String, _ payload: [String: Any] = [:]) {
        let t0 = CFAbsoluteTimeGetCurrent()
        var frame = payload
        frame["kind"] = kind
        link.send(frame)
        mainThreadCpuAccumMs += (CFAbsoluteTimeGetCurrent() - t0) * 1000.0
    }

    var checkpoints: [[String: Any]] = []
    var lastCmdMark = 0

    func beginCheckpoint(_ name: String) async {
        var drain = 0
        while session.scheduler.hasPendingWork && drain < 12 {
            drain += 1
            await waitAsync(0.05)
        }
        mainThreadCpuAccumMs = 0.0
        sdk.currentCheckpoint = name
    }

    func captureCheckpoint(_ name: String) async {
        let tWait0 = CFAbsoluteTimeGetCurrent()
        await waitAsync(0.22)
        var drainBudget = 0
        while session.scheduler.hasPendingWork && drainBudget < 10 {
            drainBudget += 1
            await waitAsync(0.05)
        }
        let settleWallMs = (CFAbsoluteTimeGetCurrent() - tWait0) * 1000.0
        let cpuMs = mainThreadCpuAccumMs
        mainThreadCpuAccumMs = 0.0

        let slice = sdk.commands.filter { $0.checkpoint == name }
        let deltaRebuild = slice.filter { $0.name == "rebuildPage" || $0.name == "createPage" }.count
        let deltaText = slice.filter { $0.name == "updateText" }.count
        let deltaImage = slice.filter { $0.name == "updateImage" }.count
        lastCmdMark = sdk.commands.count
        sdk.currentCheckpoint = "_cleanup"

        // Aggregate exact SDK-derived BLE airtime & fragmentation metrics for this transition
        let logicalBytes = slice.reduce(0) { $0 + $1.wire.logicalBytes }
        let imageBytes = slice.reduce(0) { $0 + $1.wire.imageBytes }
        let imageChunks = slice.reduce(0) { $0 + $1.wire.imageChunks }
        let att185 = slice.reduce(0) { $0 + $1.wire.attPackets185 }
        let att247 = slice.reduce(0) { $0 + $1.wire.attPackets247 }
        let att150 = slice.reduce(0) { $0 + $1.wire.attPackets150 }

        var timeToTextIdle185 = 0.0
        var timeToTextAudio185 = 0.0
        var timeToTextIdle247 = 0.0
        var timeToFirstImageIdle185 = 0.0
        var timeToFirstImageAudio185 = 0.0
        var sawFirstImage = false
        var totalIdle185 = 0.0
        var totalAudio185 = 0.0
        var totalIdle247 = 0.0
        var totalAudio247 = 0.0
        var maxChunkIdle185 = 0.0
        var maxChunkAudio185 = 0.0
        var maxChunkAudio150 = 0.0

        for cmd in slice {
            totalIdle185 += cmd.wire.idleMs185
            totalAudio185 += cmd.wire.audioMs185
            totalIdle247 += cmd.wire.idleMs247
            totalAudio247 += cmd.wire.audioMs247
            if cmd.name == "createPage" || cmd.name == "rebuildPage" || cmd.name == "updateText" {
                timeToTextIdle185 = totalIdle185
                timeToTextAudio185 = totalAudio185
                timeToTextIdle247 = totalIdle247
            }
            if cmd.name == "updateImage", !sawFirstImage {
                sawFirstImage = true
                timeToFirstImageIdle185 = totalIdle185
                timeToFirstImageAudio185 = totalAudio185
            }
            if cmd.name == "updateImage" {
                maxChunkIdle185 = max(maxChunkIdle185, cmd.wire.maxChunkIdleMs185)
                maxChunkAudio185 = max(maxChunkAudio185, cmd.wire.maxChunkAudioMs185)
                maxChunkAudio150 = max(maxChunkAudio150, cmd.wire.maxChunkAudioMs150)
            }
        }
        // Native SDK inserts a heartbeat round-trip (~65 ms idle / ~90 ms audio) every 5,000 ms
        // (`G2EvenHubSession.swift:316, 338-371`) between ACKed chunks!
        let hbInsertionsIdle185 = Int(totalIdle185 / 5000.0)
        let hbInsertionsAudio185 = Int(totalAudio185 / 5000.0)
        totalIdle185 += Double(hbInsertionsIdle185) * 65.0
        totalAudio185 += Double(hbInsertionsAudio185) * 90.0

        let timingInfo: [String: Any] = [
            "mainThreadCpuMs": (cpuMs * 100).rounded() / 100,
            "settleWallMs": (settleWallMs * 10).rounded() / 10,
            "wireLogicalBytes": logicalBytes,
            "wireImageBytes": imageBytes,
            "imageChunks4KB": imageChunks,
            "attPacketsMtu185": att185,
            "attPacketsMtu247": att247,
            "attPacketsMtu150": att150,
            "bleTimeToTextIdle185Ms": timeToTextIdle185.rounded(),
            "bleTimeToTextAudio185Ms": timeToTextAudio185.rounded(),
            "bleTimeToTextIdle247Ms": timeToTextIdle247.rounded(),
            "bleTimeToFirstImageIdle185Ms": timeToFirstImageIdle185.rounded(),
            "bleTimeToFirstImageAudio185Ms": timeToFirstImageAudio185.rounded(),
            "bleTotalIdle185Ms": totalIdle185.rounded(),
            "bleTotalAudio185Ms": totalAudio185.rounded(),
            "bleTotalIdle247Ms": totalIdle247.rounded(),
            "bleTotalAudio247Ms": totalAudio247.rounded(),
            "maxImageChunkIdle185Ms": maxChunkIdle185.rounded(),
            "maxImageChunkAudio185Ms": maxChunkAudio185.rounded(),
            "maxImageChunkAudio150Ms": maxChunkAudio150.rounded(),
            "heartbeatInsertionsIdle185": hbInsertionsIdle185,
            "heartbeatInsertionsAudio185": hbInsertionsAudio185,
            "risks3sChunkTimeoutAtMtu185Audio": maxChunkAudio185 >= 3000.0,
            "risks3sChunkTimeoutAtMtu150Audio": maxChunkAudio150 >= 3000.0,
        ]

        let names = Set(sdk.activeTexts.values.compactMap { $0["containerName"] as? String })
        let cardText = sdk.activeTexts.values.first { $0["containerName"] as? String == "conversation" }?["content"] as? String
        let genText = (cardText?.components(separatedBy: "\n").last ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let hintText = (sdk.activeTexts[4]?["content"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let mainBox = sdk.activeTexts[1]
        let isAssistantOverlay = (mainBox?["xPosition"] as? Int) == 0 && (mainBox?["width"] as? Int) == 576 && hintText.contains("tap: dismiss")
        let stateInfo: [String: Any] = [
            "modalActive": link.presenter.modalActive,
            "hasActiveNotificationPopup": names.contains("note-body"),
            "activeConversationOverlay": names.contains("conversation") && !link.presenter.modalActive && genText != "tap: review · 2x tap: cancel",
            "hasActivePrompt": names.contains("conversation") && genText == "tap: review · 2x tap: cancel",
            "hasActiveConfirm": link.presenter.modalActive,
            "hasActiveAssistantOverlay": isAssistantOverlay,
        ]
        checkpoints.append([
            "name": name,
            "commandIndexEnd": sdk.commands.count - 1,
            "deltaRebuildCommands": deltaRebuild,
            "deltaTextCommands": deltaText,
            "deltaImageCommands": deltaImage,
            "timing": timingInfo,
            "state": stateInfo,
            "page": sdk.snapshotActivePageJSON(),
        ])
        if pairDirectory != nil, let frame = checkpoints.last {
            let result = await exchange(["checkpoint": name, "page": frame["page"]!])
            guard result == "painted" else { exit(1) }
        }
    }

    // -------------------------------------------------------------------------
    // Populate realistic + adversarial wide-glyph Home data
    // -------------------------------------------------------------------------
    let nowMs = fixedNowMs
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

    await beginCheckpoint("01_home_notifications")
    sendDownlink("hud.ambient", ["temperature": "72°", "condition": "Clear", "unread": 3])
    sendDownlink("hud.notifications", ["cards": notifCards])
    sendDownlink("hud.panel", ["tab": "planner", "rows": plannerRows])
    sendDownlink("hud.panel", ["tab": "news", "rows": newsRows])
    sendDownlink("hud.panel", ["tab": "pomodoro", "pomodoro": pomoDict, "rows": ["Pause focus", "Reset", "Switch to Timer", "Switch to Watch"]])
    sendDownlink("hud.panel", ["tab": "quicknotes", "rows": qnRows])
    await captureCheckpoint("01_home_notifications")

    // Home swipes move the notification cursor. Visit all three rows and return to Messages.
    await beginCheckpoint("02_home_mail")
    await sendHubGesture("scrollDown")
    await captureCheckpoint("02_home_mail")

    await beginCheckpoint("03_home_slack")
    await sendHubGesture("scrollDown")
    await captureCheckpoint("03_home_slack")

    await beginCheckpoint("04_home_mail_back")
    await sendHubGesture("scrollUp")
    await captureCheckpoint("04_home_mail_back")

    await beginCheckpoint("05_home_messages_back")
    await sendHubGesture("scrollUp")
    await captureCheckpoint("05_home_messages_back")

    // Idempotency check: duplicate downlinks must emit ZERO redundant BLE writes!
    await beginCheckpoint("06_home_idempotency")
    sendDownlink("hud.ambient", ["temperature": "72°", "condition": "Clear", "unread": 3])
    sendDownlink("hud.notifications", ["cards": notifCards])
    sendDownlink("hud.panel", ["tab": "planner", "rows": plannerRows])
    sendDownlink("hud.panel", ["tab": "news", "rows": newsRows])
    sendDownlink("hud.panel", ["tab": "quicknotes", "rows": qnRows])
    await captureCheckpoint("06_home_idempotency")

    if pairDirectory != nil {
        let mode = JOATSettings.shared.mic.mode
        JOATSettings.shared.mic.mode = .onDemand
        await sendHubGesture("longPress")
        await sendHubGesture("longPressRelease")
        JOATSettings.shared.mic.mode = mode
        sendDownlink("audio.control", ["open": false])
        await waitAsync(0.2)
    }

    // Open the selected card, then browse the next one without acknowledging either.
    await beginCheckpoint("07_notif_browse_1_of_3")
    await sendHubGesture("click")
    await captureCheckpoint("07_notif_browse_1_of_3")

    await beginCheckpoint("07b_notif_edit")
    var revisedCards = notifCards
    revisedCards[0]["body"] = "Boarding now at C22."
    sendDownlink("hud.notifications", ["cards": revisedCards])
    await captureCheckpoint("07b_notif_edit")

    await beginCheckpoint("08_notif_browse_2_of_3")
    await sendHubGesture("scrollDown")
    await captureCheckpoint("08_notif_browse_2_of_3")

    // Close the overlay and restore Home.
    await sendHubGesture("doubleClick")
    await waitAsync(0.04)

    // Reminders list WITHOUT reminderCard (`Reminders.swift` `REMINDERS · 3 OPEN` -> full-width list, NO empty card!)
    await beginCheckpoint("09a_reminders_list_no_card")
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
    await beginCheckpoint("09b_reminders_detail")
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
    await beginCheckpoint("09c_reminders_productivity_due")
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
    await beginCheckpoint("09_reminders_split")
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
    await beginCheckpoint("09d_reminders_productivity_saved")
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
    await sendHubGesture("click") // dismiss receipt -> restores Reminders split
    await waitAsync(0.04)

    // Spontaneous NotificationCard over active Reminders split card!
    await beginCheckpoint("10_notif_over_reminders")
    sendDownlink("hud.text", [
        "containerId": 2,
        "contentKind": "notification",
        "traceId": "spont-rem-1",
        "text": "Maya Lin · Messages\nWe got a table near the window whenever you get here.",
    ])
    await captureCheckpoint("10_notif_over_reminders")
    await sendHubGesture("doubleClick")
    await waitAsync(0.04)

    // -------------------------------------------------------------------------
    // Navigation: FULL flow with REAL Navigation.swift & NavigationMaps.swift payloads!
    // -------------------------------------------------------------------------
    await beginCheckpoint("11a_nav_saved_places")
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

    await beginCheckpoint("11b_nav_destination")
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

    await beginCheckpoint("11c_nav_repair")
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
    await beginCheckpoint("11c2_nav_repair_cursor_moved")
    await sendHubGesture("scrollDown")
    await captureCheckpoint("11c2_nav_repair_cursor_moved")

    await beginCheckpoint("11d_nav_mode")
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

    await beginCheckpoint("11e_nav_preview")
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
    await beginCheckpoint("11_navigation_active")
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
    await beginCheckpoint("12_notif_over_navigation")
    sendDownlink("hud.text", [
        "containerId": 2,
        "contentKind": "notification",
        "traceId": "spont-nav-1",
        "text": "Calendar · Reminder\nDesign review starts in 10 minutes on Floor 4.",
    ])
    await captureCheckpoint("12_notif_over_navigation")
    await sendHubGesture("doubleClick")
    await waitAsync(0.04)

    // Navigation off-route warning & arrived screens
    await beginCheckpoint("11g_nav_off_route")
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

    await beginCheckpoint("11h_nav_arrived")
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
    await sendHubGesture("click") // must emit navigation.action "finish"!
    await waitAsync(0.04)

    sendDownlink("navigation.stop")
    await waitAsync(0.04)

    // Switch Home to News tab (7 rows) so underlay cutting above JOAT box is thoroughly exercised!
    await sendHubGesture("scrollDown") // 1 Reminders
    await sendHubGesture("scrollDown") // 2 News
    await waitAsync(0.04)

    // JOAT Assistant Conversation: thinking state over cut Home
    await beginCheckpoint("13_joat_thinking_over_home")
    let previousReceiver = link.onUplink
    let phone = Brain(stt: Transcriber(), shadow: nil, voice: Voice(), linkOverride: link)
    phone.macMessages.stop()
    link.onUplink = previousReceiver
    phone.beginStreamingConversationForTesting(user: "What did Alex say about the gate change?", now: fixedSeamDate)
    await captureCheckpoint("13_joat_thinking_over_home")
    // Observe a native timer-driven change without sending a second prompt.
    for step in ["13b_joat_thinking_tick", "13c_joat_thinking_return"] {
        await beginCheckpoint(step)
        func thinkingText(_ page: [String: Any]?) -> String? {
            let body = page?["textObjects"] as? [[String: Any]]
            return body?.first { $0["containerName"] as? String == "conversation" }?["content"] as? String
        }
        let prior = thinkingText(checkpoints.last?["page"] as? [String: Any])
        for _ in 0..<60 {
            if thinkingText(sdk.snapshotActivePageJSON()) != prior { break }
            await waitAsync(0.025)
        }
        await captureCheckpoint(step)
    }

    // JOAT Assistant Conversation: ready multi-line reply over cut Home
    await beginCheckpoint("14_joat_reply_over_home")
    phone.finishStreamingTurn("Alex texted that your gate moved from B14 to C22 and boarding starts in 12 minutes.")
    await captureCheckpoint("14_joat_reply_over_home")

    // A new question after the model deadline gets a new card. Swipe back
    // to the old answer and return using the simulator's actual callbacks.
    await beginCheckpoint("14b_new_question")
    phone.beginStreamingConversationForTesting(user: "Which seat?", now: fixedSeamDate.addingTimeInterval(45))
    phone.finishStreamingTurn("Seat 12A.")
    await captureCheckpoint("14b_new_question")
    await beginCheckpoint("14c_previous_answer")
    await sendHubGesture("scrollUp")
    await captureCheckpoint("14c_previous_answer")
    await beginCheckpoint("14d_latest_answer")
    await sendHubGesture("scrollDown")
    await captureCheckpoint("14d_latest_answer")

    await beginCheckpoint("15_joat_long_scroll_up")
    phone.beginStreamingConversationForTesting(
        user: "Summarize all three things on my agenda and give me exact times and rooms.",
        now: fixedSeamDate.addingTimeInterval(50))
    phone.finishStreamingTurn("First, your Quarterly Architecture Review is at 10:00 AM in Boardroom 4B with the hardware and firmware teams to review BLE throughput numbers. Second, you have lunch with Maya at 1:00 PM at West Loop Market, about a twelve-minute walk from the office. Third, your dentist appointment is at 4:00 PM on North Michigan Avenue, followed by picking up your prescription at Walgreens on the way back home.")
    await waitAsync(0.04)
    for _ in 0..<6 {
        await sendHubGesture("scrollUp")
    }
    await captureCheckpoint("15_joat_long_scroll_up")

    await beginCheckpoint("16_joat_long_scroll_down_1")
    await sendHubGesture("scrollDown")
    await captureCheckpoint("16_joat_long_scroll_down_1")

    await beginCheckpoint("17_home_restored_after_joat")
    await sendHubGesture("doubleClick")
    await captureCheckpoint("17_home_restored_after_joat")

    // Assistant Overlay answer page (full-width inset:false, tap dismisses back to Home)
    await beginCheckpoint("17b_assistant_overlay_answer")
    sendDownlink("assistant.overlay", [
        "operation": "replace",
        "presentation": "answer",
        "text": "Weather in Chicago is 72° and clear with light winds from the lake.",
    ])
    await captureCheckpoint("17b_assistant_overlay_answer")
    await sendHubGesture("click")
    await waitAsync(0.04)

    // Real E2E Messages flow driven by real CapabilityMenu + Messages + Prompts + ConfirmGate
    // (ZERO hand-faked prompt.present / confirm.request!):
    // Home menu -> MESSAGES -> tap Row 0 (Send New) -> live recipient -> tap commit -> body prompt
    // -> cancel -> tap Row 1 (Alex Rivera) -> MESSAGES · CONVERSATION -> tap Reply -> live partial
    // -> tap commit -> Stage 2 Review -> tap Confirm -> restored conversation!
    do {
        let resetMessagesStore = {
            UserDefaults.standard.removeObject(forKey: Messages.storeKey)
            UserDefaults.standard.removeObject(forKey: "joat.messages.macthreads.v1")
            UserDefaults.standard.removeObject(forKey: "joat.messages.readthrough.v1")
            UserDefaults.standard.removeObject(forKey: "joat.messages.readthrough.thread.v1")
        }
        resetMessagesStore()
        defer { resetMessagesStore() }

        let macStub = LoopbackMacMessagesStub()
        let macURL = macStub.start() ?? "http://127.0.0.1:9"
        defer { macStub.stop() }

        let msgHud = Hud(link: link)
        let msgConfirm = ConfirmGate(link: link)
        let msgCards = Cards(link: link)
        let msgPrompts = Prompts(link: link)
        var seamUtteranceEpoch = 1
        msgPrompts.onResetUtterance = { _ in
            seamUtteranceEpoch += 1
            return seamUtteranceEpoch
        }
        let msgReminders = Reminders(link: link, hud: msgHud, confirm: msgConfirm)
        let msgNotes = QuickNotes(link: link, hud: msgHud)
        let msgPanels = PanelPublisher(link: link)
        let msgCapMenu = CapabilityMenu(link: link, panels: msgPanels, reminders: msgReminders, cards: msgCards, quickNotes: msgNotes)
        let msgFeature = Messages(hud: msgHud, confirm: msgConfirm, cards: msgCards)
        msgFeature.mac = MacMessages(config: MacMessages.Config(url: macURL, token: "seam-test"))
        msgFeature.link = link
        msgFeature.prompts = msgPrompts
        msgFeature.onChange = { msgCapMenu.refreshMessages() }
        msgFeature.onThreadChange = { msgCapMenu.refreshThread() }
        msgCapMenu.messages = msgFeature
        msgFeature.arrivedFromMac(
            MacMessages.Incoming(
                id: 7001,
                thread: "seam-thread-alex",
                label: "Alex Rivera",
                person: "Alex",
                group: false,
                replyable: true,
                text: "Gate changed from B14 to C22. Boarding group 2 starts in 12 minutes.",
                at: Date().addingTimeInterval(-120),
                attachment: false
            ),
            quiet: true
        ) {}
        msgFeature.arrivedFromMac(
            MacMessages.Incoming(
                id: 7002,
                thread: "seam-thread-sarah",
                label: "Sarah Chen",
                person: "Sarah",
                group: false,
                replyable: true,
                text: "Quarterly design review moved to Conference Room B",
                at: Date().addingTimeInterval(-840),
                attachment: false
            ),
            quiet: true
        ) {}
        await waitAsync(0.10)

        let savedOnUplink = link.onUplink
        link.onUplink = { kind, obj, _ in
            if msgCapMenu.uplinkKinds.contains(kind) { msgCapMenu.handle(kind: kind, message: obj) }
            if msgPrompts.uplinkKinds.contains(kind) { msgPrompts.handle(kind: kind, message: obj) }
            if msgConfirm.uplinkKinds.contains(kind) { msgConfirm.handle(kind: kind, message: obj) }
        }
        defer { link.onUplink = savedOnUplink }

        // Open Messages via Home contextual menu (MenuID.homeMessages = 101)
        await beginCheckpoint("18a_messages_list")
        await sendHubGesture("menuItemClick", details: ["itemId": 101, "pageSessionId": 1])
        await captureCheckpoint("18a_messages_list")

        // Real Send New: tap Row 0 ("New message · voice recipient + text")
        await beginCheckpoint("18a2_messages_send_new_stage1")
        await sendHubGesture("click", details: ["selectedItemIndex": UInt64(0), "pageSessionId": 1])
        await captureCheckpoint("18a2_messages_send_new_stage1")

        // Live speech on Send New recipient prompt
        await beginCheckpoint("18a3_messages_send_new_partial")
        msgPrompts.hearing("+15550104242")
        await captureCheckpoint("18a3_messages_send_new_partial")

        // Tap prompt-commit -> resolves recipient -> Stage 1 "What should I say to +15550104242?"
        await beginCheckpoint("18a4_messages_send_new_body_stage1")
        await sendHubGesture("click")
        await captureCheckpoint("18a4_messages_send_new_body_stage1")

        // Complete Send New: speak body -> tap commit -> Stage 2 -> tap Confirm -> real HTTP POST /v1/send
        // -> `"Sent to +15550104242."` receipt MUST survive immediate `onChange?()` same-list refresh!
        msgPrompts.hearing("Be there in 5 minutes")
        await waitAsync(0.05)
        await sendHubGesture("click") // Stage 1 -> Stage 2 Review
        await waitAsync(0.08)
        await beginCheckpoint("18a5_messages_send_new_sent_receipt")
        await sendHubGesture("click") // Stage 2 Confirm -> real MacMessages HTTP 200 OK -> receipt overlay
        // Wait for the loopback response to reach the page before measuring the receipt.
        for _ in 0..<100 {
            let fields = sdk.snapshotActivePageJSON()["textObjects"] as? [[String: Any]] ?? []
            if fields.contains(where: { ($0["content"] as? String)?.contains("Sent to +15550104242") == true }) { break }
            await waitAsync(0.025)
        }
        await captureCheckpoint("18a5_messages_send_new_sent_receipt")

        // Tap dismiss on receipt overlay -> restores refreshed MESSAGES list cleanly
        await sendHubGesture("click")
        await waitAsync(0.10)

        // Real Conversation open: tap Alex Rivera's row dynamically
        await beginCheckpoint("18b_messages_reader")
        let alexRowIdx = (link.presenter.activeSpec?.listContainers.first?.items.firstIndex(where: { $0.contains("Alex Rivera") }) ?? 1)
        await sendHubGesture("click", details: ["selectedItemIndex": UInt64(alexRowIdx), "pageSessionId": 1])
        await captureCheckpoint("18b_messages_reader")

        // Real Reply: tap MESSAGES · CONVERSATION -> capmessage -> Messages.beginReply -> Prompts.ask!
        await beginCheckpoint("19_messages_stage1_prompt")
        await sendHubGesture("click")
        await captureCheckpoint("19_messages_stage1_prompt")

        // Live speech partial on Reply Stage 1
        let firstReplyEpoch = seamUtteranceEpoch
        await beginCheckpoint("19b_messages_stage1_partial")
        msgPrompts.hearing("Running 5 minutes late, see you soon.", utteranceEpoch: firstReplyEpoch)
        await captureCheckpoint("19b_messages_stage1_partial")

        // Wearer cancels (`2x tap`) and IMMEDIATELY re-clicks (`click`) <2s later to reopen Stage 1 Reply,
        // while unfinalized STT from `firstReplyEpoch` tries to continue the cancelled draft!
        await sendHubGesture("doubleClick") // closes Stage 1 back to MESSAGES · CONVERSATION
        await waitAsync(0.04)
        await beginCheckpoint("19c_messages_stage1_reopened_after_cancel")
        await sendHubGesture("click") // reopens Stage 1 Reply (`seamUtteranceEpoch > firstReplyEpoch`)
        await waitAsync(0.03)
        msgPrompts.hearing("Running 5 minutes late, see you soon. actually never mind", utteranceEpoch: firstReplyEpoch)
        _ = msgPrompts.heard("Running 5 minutes late, see you soon.", spokeUntil: Date(), utteranceEpoch: firstReplyEpoch)
        await captureCheckpoint("19c_messages_stage1_reopened_after_cancel")

        // Now speak the intended fresh reply in the new epoch and tap prompt-commit -> Stage 2 Review!
        msgPrompts.hearing("Running 5 minutes late, see you soon.", utteranceEpoch: seamUtteranceEpoch)
        await waitAsync(0.03)
        await beginCheckpoint("20_messages_stage2_review")
        await sendHubGesture("click")
        await captureCheckpoint("20_messages_stage2_review")

        // Tap Confirm -> real MacMessages HTTP 200 OK -> Messages.finishSent -> onThreadChange()
        // -> restores MESSAGES · CONVERSATION with `"You: Running 5 minutes late, see you soon. ▶"` at top!
        await beginCheckpoint("21_messages_restored_after_confirm")
        await sendHubGesture("click")
        await waitAsync(0.25)
        await captureCheckpoint("21_messages_restored_after_confirm")
        guard macStub.sendCount == 2 else {
            fputs("Expected exactly two confirmed loopback sends\n", stderr)
            exit(1)
        }
    }

    // Mail Setup (with items non-empty -> MUST render as 16px-inset text page!) + Mail Conversation ScrollBox
    await beginCheckpoint("18c_mail_setup")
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
    await beginCheckpoint("21b_news_article")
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
    await beginCheckpoint("21c_quicknotes_list")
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

    await beginCheckpoint("21d_quicknotes_prep_picker")
    sendDownlink("hud.list", [
        "title": "QUICKNOTES · PREP NOTE",
        "requestId": "qn-list-1",
        "selectable": true,
        "items": ["● Q4 Board Prep", "Skip & start"],
        "hint": "tap: start with it · left x2: back",
    ])
    await captureCheckpoint("21d_quicknotes_prep_picker")

    await beginCheckpoint("21e_quicknotes_saved_note")
    sendDownlink("hud.list", [
        "title": "QUICKNOTES · NOTE",
        "requestId": "qn-list-1",
        "selectable": false,
        "noteCanCreateReminders": true,
        "body": "Architecture sync\nRecording · 2 transcript sections\n\nOVERVIEW\nAligned on Direct Enterprise BLE and zero-position menu wire parity.\n\nTRANSCRIPT\nWe moved BLE audio off main and verified every QuickNote screen.",
        "hint": "left x2: back",
    ])
    await captureCheckpoint("21e_quicknotes_saved_note")

    await beginCheckpoint("22a_quicknotes_live")
    sendDownlink("hud.list", [
        "title": "QUICKNOTES · NEW NOTE",
        "requestId": "qn-live-1",
        "cuesEnabled": true,
        "body": "We should ship the Enterprise SDK verification harness before Friday and make sure every surface matches its agreed glasses layout.",
        "hint": "tap: record · hold: talk · menu: options",
    ])
    await captureCheckpoint("22a_quicknotes_live")

    await beginCheckpoint("22_quicknotes_ai_cue_popup")
    sendDownlink("hud.text", [
        "containerId": 2,
        "contentKind": "quickNoteCue",
        "traceId": "qn-cue-1",
        "text": "AI Cue · QuickNotes\nAsk Sarah about the Q4 hardware budget sign-off before Friday.",
    ])
    await captureCheckpoint("22_quicknotes_ai_cue_popup")
    await beginCheckpoint("22a_cue_during_transcript")
    sendDownlink("hud.list", [
        "title": "QUICKNOTES · NEW NOTE",
        "requestId": "qn-live-1",
        "cuesEnabled": true,
        "body": "Updated transcript after the reminder.",
        "hint": "tap: record · hold: talk · menu: options",
    ])
    await captureCheckpoint("22a_cue_during_transcript")

    await beginCheckpoint("22b_quicknotes_restored")
    await sendHubGesture("doubleClick")
    await captureCheckpoint("22b_quicknotes_restored")

    await beginCheckpoint("22c_quicknotes_finish")
    sendDownlink("hud.list", [
        "title": "QUICKNOTES · FINISH",
        "requestId": "qn-live-1",
        "selectable": true,
        "items": ["Save", "AI cues: ON", "Mic: Glasses 4-Mic", "See AI cues & prep", "Discard", "Cancel"],
        "hint": "Note 18:00 · tap: choose · left x2: cancel",
    ])
    await captureCheckpoint("22c_quicknotes_finish")

    // Timekeeping Split Card: ALL THREE MODES (Pomodoro, Timer, Stopwatch!)
    let tkNowMs = fixedNowMs
    await beginCheckpoint("23_timekeeping_pomodoro")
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

    await beginCheckpoint("24_timekeeping_timer")
    sendDownlink("hud.panel", [
        "tab": "pomodoro",
        "pomodoro": [
            "mode": "timer", "phase": "idle", "running": false,
            "lengthMs": 25 * 60_000, "remainingMs": 25 * 60_000,
            "completed": 0, "blocksPerSet": 4,
            "timer": [
                "active": true, "running": true,
                "lengthMs": 5 * 60_000, "remainingMs": 3 * 60_000 + 20_000,
                "endsAtUnixMs": fixedNowMs + 200_000,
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

    await beginCheckpoint("25_timekeeping_stopwatch")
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
    await beginCheckpoint("26_confirmation_generic")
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
    await beginCheckpoint("26b_confirmation_terminal_input")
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
    await beginCheckpoint("27a_terminal_fleet_picker")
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

    await beginCheckpoint("27b_terminal_session_picker")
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
    await beginCheckpoint("27c_terminal_compact_ready")
    sendDownlink("agent_terminal.view", [
        "terminal": [
            "openingRequestId": "term-req-0",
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
                ["id": "m1", "role": "user", "text": "Audit EnterpriseGlassesLink page layouts"],
                ["id": "m2", "role": "assistant", "text": "⏺ Read(NavigationHud.ts)\nFound the latitude/longitude schema mismatch and restored full parity."],
            ],
        ],
    ])
    await captureCheckpoint("27c_terminal_compact_ready")

    // Level 3 Working (`podH=58`, 4 body lines)
    await beginCheckpoint("27_terminal_working")
    sendDownlink("agent_terminal.view", [
        "terminal": [
            "openingRequestId": "term-req-1",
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
                ["id": "m1", "role": "user", "text": "Audit EnterpriseGlassesLink layout against the glasses page contracts"],
                ["id": "m2", "role": "assistant", "text": "⏺ Bash(tests/ios/verify_enterprise_page.py)\nInspecting GlassHMI.swift, EnterpriseGlassesLink.swift, and G2HudRasterizer.swift for LVGL wrap limits."],
            ],
        ],
    ])
    await captureCheckpoint("27_terminal_working")

    // Level 3 Approval (`approvals: 1` as Int! -> `expanded` tier `podH=87`, `bw=2`, `bc=15`, 3 body lines!)
    await beginCheckpoint("28_terminal_approval")
    sendDownlink("agent_terminal.view", [
        "terminal": [
            "openingRequestId": "term-req-2",
            "openingSelectionId": "test-selection",
            "approvalId": "test-approval",
            "laneKey": "claude",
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
    // Only the in-memory uplink recorder is attached. No terminal process runs.
    await sendHubGesture("click")
    await waitAsync(0.1)

    // Level 3 Inline Terminal Voice Prompt (`ownerKind: "terminal"` -> `expanded` tier `podH=85` inside Agent Terminal!)
    await beginCheckpoint("28b_terminal_inline_prompt")
    sendDownlink("agent_terminal.view", [
        "terminal": [
            "openingRequestId": "term-req-3",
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
    await sendHubGesture("doubleClick") // Live Session -> Session Picker (`terminal-sessions`)
    await waitAsync(0.06)
    await sendHubGesture("doubleClick") // Session Picker -> Fleet Picker (`terminal-agents`)
    await waitAsync(0.06)
    await beginCheckpoint("29_clean_final_home")
    await sendHubGesture("doubleClick") // Fleet Picker -> Home (`terminal-home`)
    await captureCheckpoint("29_clean_final_home")

    // Serialize trace JSON
    let serializedCmds: [[String: Any]] = sdk.commands.map { cmd in
        [
            "index": cmd.index,
            "checkpoint": cmd.checkpoint,
            "name": cmd.name,
            "parameters": jsonSafe(cmd.parameters),
            "wire": [
                "logicalBytes": cmd.wire.logicalBytes,
                "imageBytes": cmd.wire.imageBytes,
                "imageChunks": cmd.wire.imageChunks,
                "attPacketsMtu185": cmd.wire.attPackets185,
                "attPacketsMtu247": cmd.wire.attPackets247,
                "attPacketsMtu150": cmd.wire.attPackets150,
                "idleMs185": cmd.wire.idleMs185.rounded(),
                "audioMs185": cmd.wire.audioMs185.rounded(),
                "idleMs247": cmd.wire.idleMs247.rounded(),
                "audioMs247": cmd.wire.audioMs247.rounded(),
                "maxChunkAudioMs185": cmd.wire.maxChunkAudioMs185.rounded(),
            ],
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
