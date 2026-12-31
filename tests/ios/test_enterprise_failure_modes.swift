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
run.arguments = ["simctl", "spawn", ProcessInfo.processInfo.environment["JOAT_SIMULATOR_UDID"] ?? bootedUDID, binPath, repoRoot.path]
try! run.run()
run.waitUntilExit()
exit(run.terminationStatus)

#else
import Foundation
import Network
import AVFoundation
#if canImport(UIKit)
import UIKit
#endif

/// Loopback Mac Messages HTTP stub that intentionally returns STALE `chat.db` thread/history rows
/// (simulating real macOS `imagent` 1-3 s `chat.db` indexing lag after AppleScript `Messages.app` sends)
/// and supports delayed / failing `POST /v1/send` so tests verify live `▷` -> `▶` HUD updates.
private final class StaleChatDbMacStub: @unchecked Sendable {
    private var listener: NWListener?
    private let queue = DispatchQueue(label: "joat.test.stalemac")
    private let lock = NSLock()
    private(set) var port: UInt16 = 0
    var sendDelaySeconds: Double = 0.14
    var failNextSend = false
    var sentBodies: [String] = []
    /// JOAT restarted on the Mac: it knows no conversation until it is asked to list them.
    var forgotThreads = false
    /// A conversation older than the Mac's recent list: only asking for its name (or nothing, if nil) brings it back.
    var olderThread: (id: String, foundBy: String?)?
    private let seededAt: Double = Date().addingTimeInterval(-300).timeIntervalSince1970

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
        listener.newConnectionHandler = { [weak self] conn in self?.handle(conn) }
        listener.start(queue: queue)
        _ = ready.wait(timeout: .now() + 2.0)
        return port > 0 ? "http://127.0.0.1:\(port)" : nil
    }

    func stop() {
        listener?.cancel()
        listener = nil
    }

    private func handle(_ conn: NWConnection, _ sofar: Data = Data()) {
        if sofar.isEmpty { conn.start(queue: queue) }
        conn.receive(minimumIncompleteLength: 1, maximumLength: 65536) { [weak self] data, _, done, error in
            guard let self else { conn.cancel(); return }
            let all = sofar + (data ?? Data())
            let req = String(data: all, encoding: .utf8) ?? ""
            // The body can arrive after the headers: wait for all of it.
            let parts = req.components(separatedBy: "\r\n\r\n")
            let length = parts[0].components(separatedBy: "\r\n").first { $0.lowercased().hasPrefix("content-length:") }
                .flatMap { Int($0.dropFirst(15).trimmingCharacters(in: .whitespaces)) } ?? 0
            if !done, error == nil, !all.isEmpty,
               parts.count < 2 || parts.dropFirst().joined(separator: "\r\n\r\n").utf8.count < length {
                self.handle(conn, all)
                return
            }
            let firstLine = req.components(separatedBy: "\r\n").first ?? ""
            let named = firstLine.contains("GET /v1/threads/") || (firstLine.contains("POST /v1/") && req.contains("\"thread\""))
            if let older = self.olderThread, let by = older.foundBy, firstLine.contains("GET /v1/threads?"), firstLine.contains("q=\(by)") {
                self.olderThread = nil
                Self.reply(conn, status: "200 OK", json: "{\"threads\":[{\"id\":\"\(older.id)\",\"label\":\"\(by)\",\"group\":false,\"preview\":\"\",\"at\":1,\"unread\":false}]}")
            } else if named && (self.forgotThreads || self.olderThread.map { req.contains($0.id) } == true) {
                Self.reply(conn, status: "404 Not Found", json: "{\"error\":{\"type\":\"unknown_thread\",\"message\":\"list the threads again\"}}")
            } else if firstLine.contains("POST /v1/send") {
                self.lock.lock()
                let delay = self.sendDelaySeconds
                let shouldFail = self.failNextSend
                self.failNextSend = false
                self.sentBodies.append(req)
                self.lock.unlock()
                self.queue.asyncAfter(deadline: .now() + delay) {
                    if shouldFail {
                        Self.reply(conn, status: "502 Bad Gateway", json: "{\"error\":{\"type\":\"send_failed\",\"possibly_sent\":false}}")
                    } else {
                        Self.reply(conn, status: "200 OK", json: "{\"ok\":true}")
                    }
                }
            } else if firstLine.contains("GET /v1/threads/") && firstLine.contains("/messages") {
                // Intentionally STALE chat.db history (never includes the newly sent reply!)
                let json = "{\"messages\":[{\"person\":\"Tunde Bakare\",\"from_me\":false,\"text\":\"Are you free at 4?\",\"at\":\(self.seededAt)}]}"
                Self.reply(conn, status: "200 OK", json: json)
            } else if firstLine.contains("GET /v1/threads") {
                self.forgotThreads = false
                // Intentionally STALE chat.db threads list
                let json = "{\"threads\":[{\"id\":\"chat-tunde\",\"label\":\"Tunde Bakare\",\"group\":false,\"preview\":\"Are you free at 4?\",\"at\":\(self.seededAt),\"unread\":false}]}"
                Self.reply(conn, status: "200 OK", json: json)
            } else {
                Self.reply(conn, status: "200 OK", json: "{\"ok\":true,\"after\":1,\"texts\":[]}")
            }
        }
    }

    private static func reply(_ conn: NWConnection, status: String, json: String) {
        let body = Data(json.utf8)
        let hdr = "HTTP/1.1 \(status)\r\nContent-Type: application/json\r\nContent-Length: \(body.count)\r\nConnection: close\r\n\r\n"
        var pkt = Data(hdr.utf8)
        pkt.append(body)
        conn.send(content: pkt, completion: .contentProcessed { _ in conn.cancel() })
    }
}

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
    var pageSessionID: UInt32 = 0
    var pageEndpoint = UUID()
    var simulatedAudioStreaming = false
    var bluetoothPoweredOn = true
    var connectAttempts: [(serial: String, left: UUID?, right: UUID?)] = []
    var syncTimeCalls: [(at: Date, hadActivePage: Bool, succeeded: Bool)] = []

    // Exact BLE-physics model matching `EvenDevicesSDK 0.1.0-beta.17` sources:
    // - `G2BusinessWire.swift:37-65`: `frameLimit = min(acknowledged, singleATT)`,
    //   `capacity = min(255, frameLimit - 8)`, `lastCapacity = capacity - 2`
    // - `EvenDevicesG2SDK.swift:268, 401-402, 1070-1074`: serial `.withResponse` per ATT packet,
    //   3,000 ms timeout per logical command / 4,096 B image chunk
    // - `G2EvenHubSession.swift:185, 316, 338-371`: single-flight lock + 5,000 ms native heartbeat
    var singleATTMax = 182 // standard iOS BLE MTU 185 (`cap=174`); override to 244 (MTU 247) or 147 (SDK min MTU 150)
    var idleAttMs: Double = 30.0
    var audioContendedAttMs: Double = 55.0
    var firmwareChunkAckMs: Double = 420.0
    var chunkTimeoutMs: Double = 3000.0
    var enforceChunkTimeout = false
    var asyncCommandDelayMs: Double = 0
    /// When > 0, actually sleeps `ble.ms * realBleDelayScale` on async BLE commands (e.g., 0.1 = 10x accelerated real BLE).
    var realBleDelayScale: Double = 0
    var onBeforeCommandComplete: ((_ name: String, _ params: [String: Any]) -> Void)?
    var simulatedClockMs: Double = 0
    var nativeHeartbeatBusyCount = 0

    // Fault injection knobs
    var failNextCommandName: String?
    var failNextImageContainerId: Int?
    var failNextError: EnterpriseCommandError = .deviceRejected
    var holdNextImageContainerId: Int?
    var heldImageCompletion: (() -> Void)?
    var holdNextTextContainerId: Int?
    var heldTextCompletion: (() -> Void)?
    var failNextImageTimes = 0
    var failNextTextContainerId: Int?
    var failNextTextError: EnterpriseCommandError = .transportFailed
    var asyncSyncTimeDelayMs: Double = 0
    var hasLiveNativeSession = false
    var enforceBusyOnActiveSession = false
    var failNextAudioEnableNotReadyCount = 0
    /// Next N image sends retire the page exactly as `G2EvenHubSession.fail(page)` does.
    var imageFailuresThatRetirePage = 0
    var onNativeDisconnect: (() -> Void)?
    var disconnectCalls = 0
    var otaCounter: Int64 = 0
    var otaFailsInsideStart = false

    /// Exact `G2BusinessFrame.requests` slice count (`G2BusinessWire.swift:44-65`).
    func exactSdkAttPacketCount(logicalPayloadBytes: Int) -> Int {
        guard logicalPayloadBytes > 0, singleATTMax >= 11 else { return 1 }
        let capacity = min(255, singleATTMax - 8)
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

    func estimateBleTransfer(name: String, parameters: [String: Any]) -> (ms: Double, attPackets: Int, chunks: Int, maxChunkMs: Double) {
        let attMs = simulatedAudioStreaming ? audioContendedAttMs : idleAttMs
        if name == "updateImage", let data = parameters["data"] as? Data {
            let cname = (parameters["containerName"] as? String) ?? ""
            let chunks = max(1, (data.count + 4095) / 4096)
            var totalMs = 0.0
            var totalAtt = 0
            var maxChunkMs = 0.0
            var remaining = data.count
            for _ in 0..<chunks {
                let chunkBytes = min(4096, remaining)
                remaining -= chunkBytes
                let pbBytes = chunkBytes + 40 + cname.utf8.count
                let att = exactSdkAttPacketCount(logicalPayloadBytes: pbBytes)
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
        let att = exactSdkAttPacketCount(logicalPayloadBytes: approxBytes)
        let ms = Double(att) * attMs + (name == "createPage" || name == "rebuildPage" ? 65.0 : 35.0)
        return (ms, att, 1, ms)
    }

    var isScanningNow = false
    var connectOccurredWhileScanning = false
    func updateLicensesData(_ jsonData: Data) throws {}
    func scan() { isScanningNow = true }
    func stopScan() { isScanningNow = false }
    func connectG2(serialNumber: String, leftEndpoint: UUID?, rightEndpoint: UUID?) {
        if isScanningNow { connectOccurredWhileScanning = true }
        connectAttempts.append((serialNumber, leftEndpoint, rightEndpoint))
        if enforceBusyOnActiveSession && hasLiveNativeSession {
            // Exact `EvenDevicesG2SDK.swift:196-198`: competing `connectG2` while `session != nil`
            // emits `(side: nil, phase: .failed, failure: "busy")` without retiring the active session.
            onEvent?(EnterpriseConnectionEvent(
                namespace: EnterpriseG2SessionManager.namespace,
                serialNumber: serialNumber,
                side: nil,
                endpointID: nil,
                sessionGeneration: 1,
                attemptGeneration: nil,
                phase: .failed,
                failure: "busy"
            ))
            return
        }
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
        disconnectCalls += 1
        onNativeDisconnect?()
        hasLiveNativeSession = false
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
        if asyncSyncTimeDelayMs > 0 {
            DispatchQueue.main.asyncAfter(deadline: .now() + asyncSyncTimeDelayMs / 1000.0) {
                completion(.success(()))
            }
        } else {
            completion(.success(()))
        }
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
            let effectiveDelayMs = realBleDelayScale > 0 ? (ble.ms * realBleDelayScale) : asyncCommandDelayMs
            if effectiveDelayMs > 0 {
                let delay = effectiveDelayMs / 1000.0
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
        if name == "updateImage", imageFailuresThatRetirePage > 0 {
            imageFailuresThatRetirePage -= 1
            commands.append(RecordedCommand(name: name, parameters: parameters, at: now, result: .failure(.transportFailed), simulatedMs: ble.ms, simulatedAttPackets: ble.attPackets, simulatedChunks: ble.chunks))
            hasActivePage = false
            simulatedAudioStreaming = false
            activeContainers.removeAll()
            onEvenHubEvent?(EnterpriseHubEvent(
                namespace: EnterpriseG2SessionManager.namespace, serialNumber: "G2SN0012345678", endpointID: UUID(),
                side: "right", sessionGeneration: 1, attemptGeneration: 1, operation: UInt64(pageSessionID), phase: "failed", event: nil,
                failure: "timedOut", heartbeatCount: 1, details: ["pageSessionId": pageSessionID]
            ))
            deliver(.failure(.transportFailed))
            return
        }
        if name == "updateText",
           let targetCid = failNextTextContainerId,
           (parameters["containerId"] as? Int) == targetCid {
            failNextTextContainerId = nil
            let err = failNextTextError
            commands.append(RecordedCommand(name: name, parameters: parameters, at: now, result: .failure(err), simulatedMs: ble.ms, simulatedAttPackets: ble.attPackets, simulatedChunks: ble.chunks))
            deliver(.failure(err))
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
            // beta.17 associates page-scoped input with the operation
            // allocated during create. A rebuild keeps that operation.
            pageSessionID += 1
            onEvenHubEvent?(EnterpriseHubEvent(
                namespace: EnterpriseG2SessionManager.namespace, serialNumber: harnessSerial,
                endpointID: pageEndpoint, side: "left", sessionGeneration: 1, attemptGeneration: 1,
                operation: UInt64(pageSessionID), phase: "opening", event: nil, failure: nil,
                heartbeatCount: 0, details: ["pageSessionId": pageSessionID]))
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
            if (parameters["enabled"] as? Bool) == true && failNextAudioEnableNotReadyCount > 0 {
                failNextAudioEnableNotReadyCount -= 1
                commands.append(RecordedCommand(name: name, parameters: parameters, at: now, result: .failure(.notReady), simulatedMs: ble.ms, simulatedAttPackets: ble.attPackets, simulatedChunks: ble.chunks))
                deliver(.failure(.notReady))
                return
            }
            if let enabled = parameters["enabled"] as? Bool {
                simulatedAudioStreaming = enabled
            }
            commands.append(RecordedCommand(name: name, parameters: parameters, at: now, result: .success(["command": name]), simulatedMs: ble.ms, simulatedAttPackets: ble.attPackets, simulatedChunks: ble.chunks))
            deliver(.success(["command": name]))

        case "shutdownPage":
            let exitMode = (parameters["exitMode"] as? Int) ?? 0
            if exitMode == 1 {
                // Exact `G2EvenHubSession.swift:290-298`: exitMode=1 keeps lease active until scoped EXIT.
                let info: [String: Any] = ["command": name, "awaitingExit": true]
                commands.append(RecordedCommand(name: name, parameters: parameters, at: now, result: .success(info), simulatedMs: ble.ms, simulatedAttPackets: ble.attPackets, simulatedChunks: ble.chunks))
                deliver(.success(info))
            } else {
                hasActivePage = false
                simulatedAudioStreaming = false
                activeContainers.removeAll()
                let info: [String: Any] = ["command": name, "awaitingExit": false]
                commands.append(RecordedCommand(name: name, parameters: parameters, at: now, result: .success(info), simulatedMs: ble.ms, simulatedAttPackets: ble.attPackets, simulatedChunks: ble.chunks))
                deliver(.success(info))
            }

        case "menuStartupFailed":
            if hasActivePage {
                let msg = "menuStartupFailed called while a page is active (real SDK throws .busy!)"
                protocolViolations.append(msg)
                commands.append(RecordedCommand(name: name, parameters: parameters, at: now, result: .failure(.busy), simulatedMs: ble.ms, simulatedAttPackets: ble.attPackets, simulatedChunks: ble.chunks))
                deliver(.failure(.busy))
                return
            }
            let info: [String: Any] = ["command": name, "acknowledged": false, "submitted": true]
            commands.append(RecordedCommand(name: name, parameters: parameters, at: now, result: .success(info), simulatedMs: ble.ms, simulatedAttPackets: ble.attPackets, simulatedChunks: ble.chunks))
            deliver(.success(info))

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
    func sendOta(_ phase: String, operation: Int64, failure: String? = nil) {
        onOtaEvent?(EnterpriseOtaProgressEvent(
            sn: "G2SN0012345678", generation: 1, operation: operation, endpoint: nil, session: 1, attempt: nil,
            leftVersion: nil, rightVersion: nil, phase: phase, progress: 0, failure: failure
        ))
    }
    func startOta(firmware: Data, targetVersion: String) throws -> Int64 {
        otaCounter += 1
        sendOta("started", operation: otaCounter)
        if otaFailsInsideStart { sendOta("failed", operation: otaCounter, failure: "disconnected") }
        return otaCounter
    }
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

// All events emitted on behalf of makeHarness must match its authenticated pair.
private let harnessSerial = "G2SN0012345678"

@MainActor
private func makeHarness(micMode: String = "glasses", asyncDelayMs: Double = 0, foreground: (() -> Bool)? = nil) async -> (
    sdk: HostileEvenHubMockSDK,
    session: EnterpriseG2SessionManager,
    link: EnterpriseGlassesLink,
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

    let prevMic = JOATSettings.shared.mic.mode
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
        },
        foregroundActiveProvider: foreground
    )
    session.bootIfPossible()
    let link = EnterpriseGlassesLink(session: session)
    let brain = Brain(stt: Transcriber(), shadow: nil, voice: Voice(), enterprise: link)

    let leftID = sdk.pageEndpoint, rightID = UUID()
    for (side, ep): (EnterpriseTempleSide?, UUID?) in [(.left, leftID), (.right, rightID), (nil, nil)] {
        sdk.onEvent?(EnterpriseConnectionEvent(
            namespace: EnterpriseG2SessionManager.namespace, serialNumber: harnessSerial,
            side: side, endpointID: ep, sessionGeneration: 1, attemptGeneration: 1, phase: .ready, failure: nil
        ))
    }
    await waitAsync(0.25)
    var bootDrain = 0
    while session.scheduler.hasPendingWork && bootDrain < 10 {
        bootDrain += 1
        await waitAsync(0.05)
    }

    let cleanup = {
        session.disconnect()
        JOATSettings.shared.mic.mode = prevMic
        try? FileManager.default.removeItem(at: tmpDir)
    }
    return (sdk, session, link, brain, leftID, cleanup)
}

@MainActor
private func listNotifications(_ link: EnterpriseGlassesLink, _ count: Int) async {
    link.send(["kind": "hud.notifications", "cards": (0..<count).map { i -> [String: Any] in
        ["id": "fm-\(i)", "app": "Messages", "sender": "Sender \(i)", "body": "Text \(i)", "at": Date().timeIntervalSince1970 * 1000]
    }])
    await waitAsync(0.15)
}

@MainActor
private func sendHub(_ sdk: HostileEvenHubMockSDK, leftID: UUID, phase: String = "input", event: String?, details: [String: Any] = [:], hb: inout UInt32) {
    hb += 1
    if phase == "failed" || phase == "closed" {
        sdk.hasActivePage = false
        sdk.activeContainers = [:]
    }
    var tagged = details
    // Leave explicitly injected stale IDs intact. Startup is connection-scoped.
    if event != "menuStartup", event != "timeoutPageEnter", event != "timeoutPageExit", tagged["pageSessionId"] == nil {
        tagged["pageSessionId"] = sdk.pageSessionID
    }
    sdk.onEvenHubEvent?(EnterpriseHubEvent(
        namespace: EnterpriseG2SessionManager.namespace, serialNumber: "G2SN0012345678",
        endpointID: leftID, side: "left", sessionGeneration: 1, attemptGeneration: 1,
        operation: UInt64(sdk.pageSessionID), phase: phase, event: event, failure: phase == "failed" ? "timedOut" : nil,
        heartbeatCount: hb, details: tagged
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

    print("\n=== TEST 4: Overview picture budget and BLE pacing ===")
    do {
        let h = await makeHarness()
        defer { h.cleanup() }
        await waitAsync(0.35)
        let bootImages = h.sdk.commands.filter { $0.name == "updateImage" }
        let names = bootImages.compactMap { $0.parameters["containerName"] as? String }
        let bytes = bootImages.compactMap { ($0.parameters["data"] as? Data)?.count }.reduce(0, +)
        let fields = Set(h.link.presenter.activeSpec?.textContainers.map(\.name) ?? [])
        check(names == ["hdr-right"] && bytes == 406 && fields.isSuperset(of: ["time", "info", "pane", "hint"]),
              "Overview MUST send one 24x24 mic picture and keep the rest as text (pictures=\(names), bytes=\(bytes), texts=\(fields))")
        check(G2CommandScheduler.maxBusyRetries >= 6, "maxBusyRetries >= 6 (got \(G2CommandScheduler.maxBusyRetries))")
    }

    print("\n=== TEST 5: Repeated phase='failed' must back off exponentially (no 250ms crash loop) ===")
    do {
        let h = await makeHarness()
        defer { h.cleanup() }
        var hb: UInt32 = 1
        let startIdx = h.sdk.commands.count
        sendHub(h.sdk, leftID: h.leftID, phase: "failed", event: nil, hb: &hb)
        await waitAsync(0.95)
        let createsAfter1 = h.sdk.commands[startIdx...].filter { $0.name == "createPage" }.count
        sendHub(h.sdk, leftID: h.leftID, phase: "failed", event: nil, hb: &hb)
        // Negative control: background `hud.panel` / `ambient` arriving DURING failed-page backoff MUST NOT bypass backoff!
        h.link.send(["kind": "hud.panel", "tab": "notifications", "rev": 99, "rows": ["Background update during backoff"]])
        await waitAsync(0.55)
        let createsAfter2At550ms = h.sdk.commands[startIdx...].filter { $0.name == "createPage" }.count
        check(createsAfter1 == 1, "First failure should recover once after >=0.85s ATT drain grace (got \(createsAfter1))")
        check(createsAfter2At550ms == createsAfter1,
              "Second consecutive failure must back off > 550ms (0.90s backoff) instead of crash-looping even when background hud.panel arrives (got \(createsAfter2At550ms - createsAfter1) immediate retries)")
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
        // (The glasses must have recognised the wearer first: until then they call everyone "other".)
        let nonZeroFrame = Data(repeating: 0x01, count: 640)
        h.session.onAudioPCM?(Data(repeating: 0x11, count: 640), "self", 0)
        await waitAsync(1.9)
        for _ in 0..<3 {
            h.session.onAudioPCM?(nonZeroFrame, "other", 120)
        }
        h.brain.handle(.final("Joke.", latencyMs: 100))
        await waitAsync(0.12)
        let poppedFromBystander = h.link.presenter.activeSpec?.textContainers.contains(where: { $0.name == "conversation" }) == true
        check(!poppedFromBystander, "Bystander (speakerRole='other') saying 'Joke.' MUST NOT pop JOAT unprompted")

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
        await waitAsync(0.45)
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
        await waitAsync(0.16)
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
        let scheduler = G2CommandScheduler()
        var replies: [() -> Void] = []
        scheduler.executor = { _, _, done in replies.append { done(.success([:])) } }
        scheduler.setReady(true)
        scheduler.enqueuePage(name: "createPage", parameters: [:])
        scheduler.setReady(false)
        scheduler.setReady(true)
        scheduler.enqueuePage(name: "createPage", parameters: [:])
        check(replies.count == 2, "Both connections submit their own initial page")
        replies.first?()
        check(scheduler.inFlightCommand == "createPage" && !scheduler.isPageActive,
              "Old createPage ACK must not complete the next connection's createPage")
        replies.last?()
        check(!scheduler.inFlight && scheduler.isPageActive, "Current connection's ACK activates the new page")
    }
    do {
        let scheduler = G2CommandScheduler()
        var images: [Data] = []
        var order: [String] = []
        var finish: (() -> Void)?
        scheduler.executor = { _, params, done in
            order.append(params["containerName"] as? String ?? "")
            if let data = params["data"] as? Data { images.append(data) }
            finish = { done(.success([:])) }
        }
        scheduler.setReady(true)
        scheduler.noteHubLifecycleEvent(.active)
        let a = Data(repeating: 1, count: 120), b = Data(repeating: 2, count: 120)
        func picture(_ data: Data) {
            scheduler.enqueueImageUpdate(containerId: 20, containerName: "nav-map", bmp4Data: data)
        }
        picture(a)
        finish?()
        await waitAsync(0.15)
        picture(b)
        picture(a)
        finish?()
        await waitAsync(0.15)
        check(images == [a, b, a], "Restore A after B was already sent, even if A was the last acknowledged image")
        finish?()
        scheduler.enqueueTextUpdate(containerId: 1, containerName: "main", content: "1")
        picture(b)
        picture(a)
        finish?()
        await waitAsync(0.15)
        check(images == [a, b, a], "Returning to the mounted image cancels the unsent replacement without another upload")
        scheduler.enqueueTextUpdate(containerId: 1, containerName: "main", content: "2")
        scheduler.enqueueImageUpdate(containerId: 18, containerName: "hdr-right", bmp4Data: b)
        scheduler.enqueueTextUpdate(containerId: 1, containerName: "main", content: "3")
        scheduler.enqueueTextUpdate(containerId: 28, containerName: "nav-val", content: "4")
        finish?()
        check(order.last == "nav-val", "Live values get a turn before unsent artwork and repeated low-ID updates")
        finish?()
        finish?()
        check(order.last == "hdr-right", "A waiting initial image gets a turn after two text commands")
        finish?()
    }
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
        if let turn = navTurnIdx, let map = navMapIdx, turn < map {
            let early = sdk.commands[..<turn].filter { $0.name == "updateText" }
            check(early.count == 2 && Set(early.compactMap { $0.parameters["containerId"] as? Int }) == [1, 28],
                  "Both live fields get one turn before the first picture")
            check(sdk.commands[(turn+1)..<map].contains { $0.name == "updateText" },
                  "Use the image pacing gap for live values before nav-map")
        } else {
            check(false, "Both images must arrive within 350ms, turn before map")
        }

        // 10b: Real ASYNC BLE boot (`asyncDelayMs: 15`) — under `Always On (Glasses Mic)` (`"glasses"`),
        // the pictures go first and `audioControl(enabled: true)` follows them, as 26b(ii) also requires:
        // on Dec 22 hardware a picture that started with the microphone on timed out and ended the page.
        let h = await makeHarness(micMode: "glasses", asyncDelayMs: 15)
        defer { h.cleanup() }
        await waitAsync(0.45)
        let audioOnIdx = h.sdk.commands.firstIndex {
            $0.name == "audioControl" && ($0.parameters["enabled"] as? Bool) == true
        } ?? -1
        let firstBootImgIdx = h.sdk.commands.firstIndex { $0.name == "updateImage" } ?? 9999
        let lastBootImgIdx = h.sdk.commands.lastIndex { $0.name == "updateImage" } ?? -1
        check(firstBootImgIdx < 9999 && lastBootImgIdx < audioOnIdx,
              "Async BLE: Under Always-On, audioControl(enabled: true) MUST run once the first pictures are on the glasses (audioOnIdx=\(audioOnIdx), firstImgIdx=\(firstBootImgIdx), lastImgIdx=\(lastBootImgIdx))")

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

    print("\n=== TEST 11: Pictures go to the SDK as they are, in compressMode 0 ===")
    do {
        let (_, navMap) = G2HudRasterizer.shared.renderNavigationTiles(
            maneuver: "turn_right", mode: "walking",
            geometry: [(37.7749, -122.4194), (37.7765, -122.4194), (37.7765, -122.4180)],
            position: (37.7749, -122.4194), heading: 0, speedMps: 1.2, progressM: 0,
            maneuverAlongM: 180, maneuverLabel: "Market St"
        )
        let sdk = HostileEvenHubMockSDK()
        let sched = G2CommandScheduler()
        sched.executor = { name, params, done in
            sdk.executeEvenHubCommand(name: name, parameters: params, completion: done)
        }
        sched.setReady(true)
        sched.enqueuePage(name: "createPage", parameters: [
            "widgetId": 1,
            "textObjects": [["containerId": 1, "containerName": "main", "x": 0, "y": 0, "width": 100, "height": 40, "content": "OK"]],
            "imageObjects": [["containerId": 20, "containerName": "nav-map", "x": 296, "y": 38, "width": 264, "height": 144]],
        ])
        sdk.failNextImageContainerId = 20
        sdk.failNextError = .busy
        sched.enqueueImageUpdate(containerId: 20, containerName: "nav-map", bmp4Data: navMap)
        await waitAsync(0.20)
        let sends = sdk.commands.filter { $0.name == "updateImage" }
        check(sends.count == 2 && sends.allSatisfy {
            ($0.parameters["data"] as? Data) == navMap && ($0.parameters["compressMode"] as? Int) == 0
        }, "11: the picture and its retry after busy MUST carry the same bytes in compressMode 0 (sends=\(sends.count))")
    }

    print("\n=== TEST 12: Cold-launch bluetoothUnavailable race & default Enterprise transport ===")
    do {
        // 12a: The app only speaks Direct Enterprise BLE. A saved plugin choice is erased and no plugin path is compiled in.
        let freshSuite = "test.enterprise.defaults.\(UUID().uuidString)"
        let freshDefaults = UserDefaults(suiteName: freshSuite)!
        defer { freshDefaults.removePersistentDomain(forName: freshSuite) }
        let freshSettings = JOATSettings(defaults: freshDefaults)
        let sourceDir = "\(repoRoot)/apps/ios-companion/Sources"
        let sourceNames = ((try? FileManager.default.contentsOfDirectory(atPath: sourceDir)) ?? []).filter { $0.hasSuffix(".swift") }
        let pluginLeftovers = sourceNames.filter { name in
            let text = (try? String(contentsOfFile: "\(sourceDir)/\(name)", encoding: .utf8)) ?? ""
            return ["LoopbackServer", "GlassesLinkMultiplexer", "GlassesTransportChoice", "transportChoice"].contains { text.contains($0) }
        }
        check(sourceNames.count > 40 && pluginLeftovers.isEmpty,
              "The app MUST contain no plugin transport or switch (files=\(sourceNames.count), leftovers=\(pluginLeftovers))")

        let legacySuite = "test.enterprise.legacy.\(UUID().uuidString)"
        let legacyDefaults = UserDefaults(suiteName: legacySuite)!
        defer { legacyDefaults.removePersistentDomain(forName: legacySuite) }
        let retiredKeys = JOATSettings.EnterpriseGlassesSettings.retiredTransportKeys
        retiredKeys.forEach { legacyDefaults.set("even_hub", forKey: $0) }
        _ = JOATSettings(defaults: legacyDefaults)
        check(retiredKeys.count == 2 && retiredKeys.allSatisfy { legacyDefaults.object(forKey: $0) == nil },
              "A saved plugin choice MUST be erased on launch")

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

        // 12c: .evenota package inspector — valid EVENOTA + Castagnoli CRC32 + inner EVEN header
        // matches `G2OtaWire.parse` + `G2OtaVersions.isValidTarget` 1:1; malformed files fail loudly!
        let makeValidOtaFixture: (String) -> Data = { versionLabel in
            var file = Data(count: 233)
            file.replaceSubrange(0..<8, with: "EVENOTA\0".utf8)
            file[8] = 1
            let verBytes = Array(versionLabel.utf8)
            file.replaceSubrange(48..<(48 + verBytes.count), with: verBytes)
            file[64] = 1
            file[68] = 96  // component start offset = 64 + 16 + 16 = 96
            file[72] = 137 // component length = 128 + 9 = 137
            let crc = G2OtaPackageInspector.castagnoliCrc(Data("123456789".utf8))
            var crcLE = crc.littleEndian
            withUnsafeBytes(of: &crcLE) { file.replaceSubrange(76..<80, with: $0) }
            file.replaceSubrange(80..<88, with: "evenota\0".utf8)
            file[104] = 9  // body length inside inner header (start + 8 = 104)
            withUnsafeBytes(of: &crcLE) { file.replaceSubrange(108..<112, with: $0) }
            file.replaceSubrange(116..<120, with: "EVEN".utf8) // start + 20 = 116
            file.replaceSubrange(224..<233, with: "123456789".utf8)
            return file
        }
        let validOta = makeValidOtaFixture("s200_v2.5.1")
        let inspected = try? G2OtaPackageInspector.inspect(validOta)
        let bogusRejected = (try? G2OtaPackageInspector.inspect(Data("not an ota file".utf8))) == nil
        check(inspected?.targetVersion == "v2.5.1" && inspected?.componentCount == 1 && bogusRejected,
              "G2OtaPackageInspector MUST extract s200_ version from valid Castagnoli-verified .evenota and reject arbitrary files (ver=\(inspected?.targetVersion ?? "nil"), bogusRejected=\(bogusRejected))")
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
                serialNumber: harnessSerial,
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

        // 14b: Six simultaneous Home downlinks (ambient + notifications + 4 panel tabs) MUST become ONE
        // refresh: one new page when the empty overview gets its list, text alone once it has one.
        func burst(_ round: Int) async -> (creates: Int, rebuilds: Int, pictures: Int, texts: [String]) {
            let before = h.sdk.commands.count
            h.link.send(["kind": "hud.ambient", "temperature": "\(70 + round)°", "condition": "Sunny", "unread": 2])
            h.link.send(["kind": "hud.notifications", "cards": [["app": "Mail", "sender": "Sam", "body": "Ready to ship \(round)"]]])
            for (idx, tabName) in ["planner", "news", "pomodoro", "quicknotes"].enumerated() {
                h.link.send([
                    "kind": "hud.panel",
                    "tab": tabName,
                    "rev": round * 10 + idx,
                    "headline": "Headline \(round) \(idx)",
                    "rows": ["Row A \(round) \(idx)", "Row B \(round) \(idx)"],
                ])
            }
            await waitAsync(0.15)
            for _ in 0..<40 where h.session.scheduler.hasPendingWork { await waitAsync(0.05) }
            let sent = h.sdk.commands[before...]
            func count(_ name: String) -> Int { sent.filter { $0.name == name }.count }
            return (count("createPage"), count("rebuildPage"), count("updateImage"),
                    sent.filter { $0.name == "updateText" }.map { $0.parameters["containerName"] as? String ?? "?" })
        }
        await listNotifications(h.link, 0)
        let first = await burst(1)
        check(first.creates == 0 && first.rebuilds == 1 && first.pictures <= 1 && first.texts.isEmpty,
              "Simultaneous 6-downlink burst on the empty overview MUST coalesce into one rebuildPage with at most one picture (\(first))")
        let second = await burst(2)
        check(second.creates == 0 && second.rebuilds == 0 && second.pictures == 0
                && !second.texts.isEmpty && Set(second.texts).count == second.texts.count,
              "The same burst on a listed overview MUST only send text, each container once (\(second))")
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
            // Return cleanly from Messages to Home so Brain.capabilities retires MESSAGES before 15b's synthetic downlinks:
            sendHub(h.sdk, leftID: h.leftID, event: "doubleClick", hb: &hb)
            await waitAsync(0.08)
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

        let prevMic = JOATSettings.shared.mic.mode
        JOATSettings.shared.mic.mode = .onDemand
        defer {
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
        var listInputCount = 0
        link.onUplink = { kind, obj, _ in
            if kind == "input" { listInputCount += 1 }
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

        let beforeInvalid = listInputCount
        for invalid in [UInt64(qnRows.count), UInt64.max] {
            sendHub(sdk, leftID: leftID, event: "click", details: ["selectedItemIndex": invalid, "containerName": "list"], hb: &hb)
        }
        check(listInputCount == beforeInvalid, "Out-of-range list events must never select another note")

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

        // 16d: Tap live note to start recording, then simulate contextual menu gesture (click + longPress + foregroundExit + longPressRelease):
        // opening the menu MUST send quicknotes-hold-cancel so recording state does NOT accidentally flip!
        sendHub(sdk, leftID: leftID, event: "click", details: ["containerName": "main"], hb: &hb)
        await waitAsync(0.06)
        let wasRecording = qn.isCapturingNoteAudio
        sendHub(sdk, leftID: leftID, event: "click", details: ["containerName": "main"], hb: &hb)
        sendHub(sdk, leftID: leftID, event: "longPress", details: ["containerName": "main"], hb: &hb)
        sendHub(sdk, leftID: leftID, event: "foregroundExit", details: ["kind": "system"], hb: &hb)
        sendHub(sdk, leftID: leftID, event: "longPressRelease", details: ["containerName": "main"], hb: &hb)
        sendHub(sdk, leftID: leftID, event: "foregroundEnter", details: ["kind": "system"], hb: &hb)
        await waitAsync(0.08)
        check(wasRecording && qn.isCapturingNoteAudio,
              "Opening G2 contextual menu (tap + longPress -> foregroundExit) on live QuickNote MUST undo menu tap and preserve recording state (before=\(wasRecording), after=\(qn.isCapturingNoteAudio))")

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

    print("\n=== TEST 17: Real SDK BLE Timing, Heartbeat .busy Contention, 3s Chunk Timeout, & Main-Thread CPU Audit ===")
    do {
        // 17a: Verify exact `G2BusinessWire.swift:37-65` ATT packet fragmentation math at MTU 185 (singleATT=182 -> cap=174)
        // vs MTU 247 (singleATT=244 -> cap=236) vs SDK minimum MTU 150 (singleATT=147 -> cap=139).
        let probe = HostileEvenHubMockSDK()
        probe.singleATTMax = 182
        let pkt4kMtu185 = probe.exactSdkAttPacketCount(logicalPayloadBytes: 4096 + 47)
        probe.singleATTMax = 244
        let pkt4kMtu247 = probe.exactSdkAttPacketCount(logicalPayloadBytes: 4096 + 47)
        probe.singleATTMax = 147
        let pkt4kMtu150 = probe.exactSdkAttPacketCount(logicalPayloadBytes: 4096 + 47)
        check(pkt4kMtu185 == 24 && pkt4kMtu247 == 18 && pkt4kMtu150 == 30,
              "Exact G2BusinessWire.requests 4KB chunk ATT counts: MTU185=\(pkt4kMtu185) (exp 24), MTU247=\(pkt4kMtu247) (exp 18), MTU150min=\(pkt4kMtu150) (exp 30)")

        // 17b: Real-time wall-clock Home swipe latency + gesture-blocked-behind-image + 5s heartbeat `.busy` recovery!
        let h = await makeHarness(micMode: "on_demand")
        defer { h.cleanup() }
        h.sdk.singleATTMax = 182
        h.sdk.realBleDelayScale = 0.1 // 10x accelerated proportional real BLE timing (1000ms BLE = 100ms wall)
        var hb: UInt32 = 900

        // Measure Home swipe BLE time & zero-image invariant under MTU 185
        await listNotifications(h.link, 6)
        await waitAsync(0.25)
        let beforeSwipeIdx = h.sdk.commands.count
        let swipeWallStart = CFAbsoluteTimeGetCurrent()
        sendHub(h.sdk, leftID: h.leftID, event: "scrollDown", hb: &hb)
        await waitAsync(0.25)
        let swipeWallMs = (CFAbsoluteTimeGetCurrent() - swipeWallStart) * 1000.0
        let swipeCmds = Array(h.sdk.commands[beforeSwipeIdx...])
        let swipeBleMs = swipeCmds.reduce(0.0) { $0 + $1.simulatedMs }
        let swipeAttPkts = swipeCmds.reduce(0) { $0 + $1.simulatedAttPackets }
        let swipeImages = swipeCmds.filter { $0.name == "updateImage" }.count
        print("  [TIMING] Home swipe (MTU185 quiet): cmds=\(swipeCmds.count) attPkts=\(swipeAttPkts) bleEst=\(Int(swipeBleMs.rounded()))ms (10xWall=\(Int(swipeWallMs.rounded()))ms)")
        check(swipeImages == 0 && swipeBleMs > 0 && swipeBleMs <= 450,
              "Home swipe over real MTU185 BLE MUST emit 0 images and complete within 450ms (bleEst=\(Int(swipeBleMs.rounded()))ms, attPkts=\(swipeAttPkts))")

        // 17c: 5.0 s native SDK heartbeat `.busy` collision recovery with real backoff timing (`G2EvenHubSession.swift:185, 408-413`)
        h.sdk.realBleDelayScale = 0
        h.sdk.asyncCommandDelayMs = 15
        h.sdk.failNextCommandName = "updateText"
        h.sdk.failNextError = .busy
        let hbStartIdx = h.sdk.commands.count
        let hbT0 = CFAbsoluteTimeGetCurrent()
        sendHub(h.sdk, leftID: h.leftID, event: "scrollDown", hb: &hb)
        await waitAsync(0.35)
        let hbRecoveryMs = (CFAbsoluteTimeGetCurrent() - hbT0) * 1000.0
        let hbSlice = Array(h.sdk.commands[hbStartIdx...])
        let sawBusyFail = hbSlice.contains { if case .failure(.busy) = $0.result { return true } else { return false } }
        let succeededAfterBusy = hbSlice.filter { $0.name == "updateText" && (try? $0.result.get()) != nil }.count
        print("  [TIMING] 5s native heartbeat .busy collision: recoveryWall=\(Int(hbRecoveryMs.rounded()))ms, sawBusy=\(sawBusyFail), textOK=\(succeededAfterBusy)")
        check(sawBusyFail && succeededAfterBusy >= 1,
              "5.0s native SDK heartbeat .busy collision MUST retry and deliver updateText cleanly (sawBusy=\(sawBusyFail), ok=\(succeededAfterBusy))")

        // 17d: Measure COLD (cache-miss) `@MainActor` CPU time of `G2HudRasterizer` BMP4 generation (`enterprise-ios-sdk.md:482-483` main-queue warning)
        let tSpine0 = CFAbsoluteTimeGetCurrent()
        let (spL, spR) = G2HudRasterizer.shared.renderHeaderSpine(
            clock: "7:59", label: "PROBE", activities: ["NAV"], micOpen: true, battery: 77, charging: false
        )
        let spineRasterCpuMs = (CFAbsoluteTimeGetCurrent() - tSpine0) * 1000.0
        let tNav0 = CFAbsoluteTimeGetCurrent()
        let (navTurn, navMap) = G2HudRasterizer.shared.renderNavigationTiles(
            maneuver: "turn_right", mode: "walking",
            geometry: [(lat: 37.7811, lon: -122.4111), (lat: 37.7829, lon: -122.4111), (lat: 37.7829, lon: -122.4095)],
            position: (lat: 37.7814, lon: -122.4111), heading: 12, speedMps: 1.2, progressM: 25, maneuverAlongM: 185, maneuverLabel: "Howard St"
        )
        let navRasterCpuMs = (CFAbsoluteTimeGetCurrent() - tNav0) * 1000.0

        // Transfer estimates at MTU 185.
        let navRaw = navMap
        let homeAllRawBytes = spL.count + spR.count

        let bleProbe = HostileEvenHubMockSDK()
        bleProbe.singleATTMax = 182
        bleProbe.simulatedAudioStreaming = false
        let spLIdle = bleProbe.estimateBleTransfer(name: "updateImage", parameters: ["containerName": "hdr-left", "data": spL])
        let spRIdle = bleProbe.estimateBleTransfer(name: "updateImage", parameters: ["containerName": "hdr-right", "data": spR])
        let homeTotalIdleMs = spLIdle.ms + spRIdle.ms
        let navMapIdle = bleProbe.estimateBleTransfer(name: "updateImage", parameters: ["containerName": "nav-map", "data": navRaw])
        let navTurnIdle = bleProbe.estimateBleTransfer(name: "updateImage", parameters: ["containerName": "nav-turn", "data": navTurn])

        bleProbe.simulatedAudioStreaming = true
        let navMapAudio = bleProbe.estimateBleTransfer(name: "updateImage", parameters: ["containerName": "nav-map", "data": navRaw])
        bleProbe.singleATTMax = 147 // SDK admission minimum MTU 150 (`contract.json:31`)
        let navMapAudioMtu150 = bleProbe.estimateBleTransfer(name: "updateImage", parameters: ["containerName": "nav-map", "data": navRaw])

        print(String(format: "  [CPU @MainActor] SpineRaster=%.2fms, NavRaster=%.2fms", spineRasterCpuMs, navRasterCpuMs))
        print(String(format: "  [BLE MTU185 header pictures] raw=%dB (%.0fms idle, %d ATT pkts)",
                     homeAllRawBytes, homeTotalIdleMs, spLIdle.attPackets + spRIdle.attPackets))
        print(String(format: "  [BLE MTU185 nav-map 264x144] raw=%dB (%d chunks, %d ATT pkts): idle=%.0fms, audio=%.0fms (maxChunk=%.0fms @MTU185, %.0fms @MTU150 vs 3000ms SDK timeout!)",
                     navRaw.count, navMapIdle.chunks, navMapIdle.attPackets, navMapIdle.ms, navMapAudio.ms, navMapAudio.maxChunkMs, navMapAudioMtu150.maxChunkMs))
        print(String(format: "  [BLE MTU185 nav-turn] %dB %.0fms", navTurn.count, navTurnIdle.ms))
        check(spineRasterCpuMs < 40 && navRasterCpuMs < 80,
              "G2HudRasterizer synchronous CPU time must stay bounded (<80ms) while migrating heavy rasterization off MainActor per enterprise-ios-sdk.md:482 (nav=\(String(format: "%.1f", navRasterCpuMs))ms)")
    }

    // =========================================================================
    // TEST 18: Regression + Negative-Control Proof for BLE Lag, 4-Mic Wake, & Agent Terminal Fixes
    // =========================================================================
    print("\n=== TEST 18: BLE Lag Fixes (JOAT In-Place Reply, Nav Single-Upload, RTT Telemetry) + 4-Mic Silence Wake + Tolu + Terminal ===")
    do {
        let h = await makeHarness(micMode: "on_demand")
        defer { h.cleanup() }
        var hb: UInt32 = 1800

        // 18a: JOAT thinking -> reply over Home MUST emit 0 rebuildPage and 0 updateImage!
        h.link.send([
            "kind": "assistant.conversation",
            "operation": "replace",
            "state": "thinking",
            "turns": [["role": "user", "text": "What time is my flight?"]],
        ])
        await waitAsync(0.32)
        while h.session.scheduler.hasPendingWork {
            await waitAsync(0.04)
        }
        let afterThinkingIdx = h.sdk.commands.count
        h.link.send([
            "kind": "assistant.conversation",
            "operation": "replace",
            "state": "ready",
            "turns": [
                ["role": "user", "text": "What time is my flight?"],
                ["role": "assistant", "text": "Your flight leaves at 6:40 PM from Gate C22."],
            ],
        ])
        await waitAsync(0.20)
        let replyCmds = Array(h.sdk.commands[afterThinkingIdx...])
        let replyRebuilds = replyCmds.filter { $0.name == "rebuildPage" || $0.name == "createPage" }.count
        let replyImages = replyCmds.filter { $0.name == "updateImage" }.count
        let replyTexts = replyCmds.filter { $0.name == "updateText" }.count
        check(replyRebuilds == 0 && replyImages == 0 && replyTexts >= 1,
              "JOAT thinking->reply over Home MUST update via updateText ONLY (rebuilds=\(replyRebuilds), imgs=\(replyImages), texts=\(replyTexts))")

        // Dismiss JOAT back to Home
        sendHub(h.sdk, leftID: h.leftID, event: "doubleClick", hb: &hb)
        await waitAsync(0.20)

        // 18b: Navigation route + immediate initial GPS fix MUST upload nav-map ONCE (not twice!),
        // and a 1-second-later GPS fix on same maneuver MUST send 0 nav-map images!
        let navStartIdx = h.sdk.commands.count
        h.link.send([
            "kind": "navigation.route",
            "sessionId": "nav-t18",
            "routeId": "r-t18",
            "revision": 1,
            "destinationLabel": "Corner Bakery",
            "etaMinutes": 10.0,
            "phoneFixes": true,
            "plan": [
                "mode": "walking",
                "geometry": [
                    ["latitude": 41.92350, "longitude": -87.64620],
                    ["latitude": 41.92490, "longitude": -87.64620],
                    ["latitude": 41.92541, "longitude": -87.64473],
                ],
                "steps": [
                    ["id": "s1", "maneuver": "turn_right", "instruction": "Turn right onto Fullerton", "distanceAlongRouteM": 160.0],
                    ["id": "s2", "maneuver": "arrive", "instruction": "Arrive at Corner Bakery", "distanceAlongRouteM": 300.0],
                ],
            ],
        ])
        h.link.send([
            "kind": "navigation.fix",
            "sessionId": "nav-t18",
            "latitude": 41.92410, "longitude": -87.64620,
            "accuracy": 8.0, "heading": 0.0, "speed": 1.3,
        ])
        await waitAsync(0.25)
        let navInitCmds = Array(h.sdk.commands[navStartIdx...])
        let navMapUploadsInit = navInitCmds.filter { $0.name == "updateImage" && ($0.parameters["containerName"] as? String) == "nav-map" }.count
        check(navMapUploadsInit == 1,
              "navigation.route + immediate navigation.fix MUST upload nav-map exactly ONCE, not twice (got \(navMapUploadsInit))")

        let beforeSecondFixIdx = h.sdk.commands.count
        h.link.send([
            "kind": "navigation.fix",
            "sessionId": "nav-t18",
            "latitude": 41.92411, "longitude": -87.64620,
            "accuracy": 8.0, "heading": 20.0, "speed": 1.4,
        ])
        await waitAsync(0.20)
        let secondFixCmds = Array(h.sdk.commands[beforeSecondFixIdx...])
        let navMapUploadsSecond = secondFixCmds.filter { $0.name == "updateImage" && ($0.parameters["containerName"] as? String) == "nav-map" }.count
        check(navMapUploadsSecond == 0,
              "1 Hz sub-quantum walking stride + heading jitter within 4.5s raw-BLE window MUST send 0 nav-map images (got \(navMapUploadsSecond))")

        // 18c: On-device BLE RTT & Gesture-to-ACK telemetry must be recorded on EnterpriseG2SessionManager
        h.sdk.asyncCommandDelayMs = 20
        sendHub(h.sdk, leftID: h.leftID, event: "doubleClick", hb: &hb) // stops nav -> back to Home
        await waitAsync(0.30)
        h.sdk.asyncCommandDelayMs = 0
        check(h.session.totalBleCommands > 0 && h.session.lastPageRttMs != nil && h.session.lastGestureToAckMs != nil,
              "EnterpriseG2SessionManager MUST record live on-device BLE RTT & Gesture->ACK ms (cmds=\(h.session.totalBleCommands), pageRtt=\(String(describing: h.session.lastPageRttMs)), g2ack=\(String(describing: h.session.lastGestureToAckMs)))")

        // 18d: 4-mic speakerRole silence bug vs true bystander speech + "Tolu" wake word!
        // Build silent inverted-other PCM (~0 amplitude after ~inversion = all 0xFF bytes) vs voiced loud PCM (amplitude 4000)
        var silentOtherBytes = [UInt8]()
        var loudOtherBytes = [UInt8]()
        var loudSelfBytes = [UInt8]()
        for k in 0..<160 {
            // Silent frame: raw Int16 = 5 -> inverted for "other" = ~5
            let sLow = Int16(k % 2 == 0 ? 5 : -5)
            let invSilent = UInt16(bitPattern: Int16(bitPattern: ~UInt16(bitPattern: sLow))).littleEndian
            silentOtherBytes.append(UInt8(invSilent & 0xFF)); silentOtherBytes.append(UInt8(invSilent >> 8))
            // Loud bystander frame: amplitude 4000 -> inverted for "other"
            let sLoud = Int16(k % 2 == 0 ? 4000 : -4000)
            let invLoud = UInt16(bitPattern: Int16(bitPattern: ~UInt16(bitPattern: sLoud))).littleEndian
            loudOtherBytes.append(UInt8(invLoud & 0xFF)); loudOtherBytes.append(UInt8(invLoud >> 8))
            // Loud wearer frame: amplitude 4000 -> direct for "self"
            let selfVal = UInt16(bitPattern: sLoud).littleEndian
            loudSelfBytes.append(UInt8(selfVal & 0xFF)); loudSelfBytes.append(UInt8(selfVal >> 8))
        }
        let silentOtherPCM = Data(silentOtherBytes)
        let loudOtherPCM = Data(loudOtherBytes)
        let loudSelfPCM = Data(loudSelfBytes)

        // Feed 1 loud self frame + 15 silent "other" frames (exact pattern of wearer calling "Jolt" followed by silence!)
        h.session.onAudioPCM?(loudSelfPCM, "self", 0)
        for _ in 0..<15 {
            h.session.onAudioPCM?(silentOtherPCM, "other", 180)
        }
        let wearerPlusSilence = h.link.dominantSpeakerRole()
        check(wearerPlusSilence.role == "self" && wearerPlusSilence.selfFrames == 1 && wearerPlusSilence.otherFrames == 0,
              "Silent 'other' frames MUST NOT drown wearer 'self' frames (got role=\(wearerPlusSilence.role), self=\(wearerPlusSilence.selfFrames), other=\(wearerPlusSilence.otherFrames))")

        // Negative control: 5 loud voiced "other" frames with 0 self frames (after disconnect clears history) MUST classify as "other"
        let futureEnd = Date().addingTimeInterval(5.0)
        check(h.link.dominantSpeakerRole(endingAt: futureEnd).role == "unknown",
              "Empty future window MUST classify as 'unknown', not 'other'")
        let hBystander = await makeHarness(micMode: "on_demand")
        defer { hBystander.cleanup() }
        for _ in 0..<5 {
            hBystander.session.onAudioPCM?(loudOtherPCM, "other", 180)
        }
        let pureBystander = hBystander.link.dominantSpeakerRole()
        check(pureBystander.role == "other" && pureBystander.selfFrames == 0 && pureBystander.otherFrames >= 4,
              "Pure loud bystander speech with 0 self frames MUST still classify as 'other' (got role=\(pureBystander.role), self=\(pureBystander.selfFrames), other=\(pureBystander.otherFrames))")
        // Verify WakeGate accepts BOTH "Tolu" and "JOAT" / "Jolt" / "Joke" cleanly!
        check(WakeGate.strip("Tolu what time is it") == "what time is it"
              && WakeGate.strip("Hey Tolu") == ""
              && WakeGate.stripExplicit("Tolu stop recording") == "stop recording"
              && WakeGate.strip("Jolt what is the weather") == "what is the weather",
              "WakeGate MUST accept both 'Tolu' (explicit + standalone) and accented 'Jolt'")

        // 18e: Agent Terminal nested openingRequestId MUST bind activeListRequestId cleanly
        var capturedTerminalUplinks: [[String: Any]] = []
        let prevUplink = h.link.onUplink
        h.link.onUplink = { (kind: String, obj: [String: Any], raw: String) in
            capturedTerminalUplinks.append(["kind": kind, "obj": obj])
            prevUplink?(kind, obj, raw)
        }
        h.link.send([
            "kind": "agent_terminal.view",
            "terminal": [
                "openingRequestId": "nested-term-req-99",
                "openingSelectionId": "nested-sel-99",
                "conversationId": "claude-new-1",
                "focus": "Claude",
                "state": "ready",
                "activity": "Ready",
                "approvals": 0,
                "messages": [],
            ],
        ])
        await waitAsync(0.15)
        sendHub(h.sdk, leftID: h.leftID, event: "doubleClick", hb: &hb) // back to terminal-sessions
        await waitAsync(0.15)
        let termSessionEv = capturedTerminalUplinks.compactMap { u -> [String: Any]? in
            guard (u["kind"] as? String) == "input",
                  let obj = u["obj"] as? [String: Any],
                  let ev = obj["event"] as? [String: Any],
                  (ev["selectedName"] as? String) == "terminal-sessions" else { return nil }
            return ev
        }.last
        check((termSessionEv?["requestId"] as? String) == "nested-term-req-99",
              "Nested terminal.openingRequestId MUST propagate to terminal-sessions uplink (got \(String(describing: termSessionEv?["requestId"])))")
    }

    print("\n=== TEST 19: All 6 Full-SDK-Source Contract Fixes + Negative Controls ===")
    do {
        let h = await makeHarness(micMode: "on_demand")
        defer { h.cleanup() }

        // 19b (Issue #2): Terminal `closed` with `abnormalExit` vs clean `exit`
        h.sdk.onEvenHubEvent?(EnterpriseHubEvent(
            namespace: EnterpriseG2SessionManager.namespace,
            serialNumber: harnessSerial,
            endpointID: h.leftID,
            side: "right",
            sessionGeneration: 1,
            attemptGeneration: 1,
            operation: 1,
            phase: "heartbeat",
            event: nil,
            failure: nil,
            heartbeatCount: 1,
            details: ["pageSessionId": 1]
        ))
        var deviceUplinks: [[String: Any]] = []
        let prevUp = h.link.onUplink
        h.link.onUplink = { kind, obj, raw in
            if kind == "device" { deviceUplinks.append(obj) }
            prevUp?(kind, obj, raw)
        }
        h.link.send(["kind": "audio.control", "open": true, "source": "glasses"])
        await waitAsync(0.05)
        deviceUplinks.removeAll()
        h.sdk.commands.removeAll()
        h.sdk.hasActivePage = false
        h.sdk.onEvenHubEvent?(EnterpriseHubEvent(
            namespace: EnterpriseG2SessionManager.namespace,
            serialNumber: harnessSerial,
            endpointID: h.leftID,
            side: "right",
            sessionGeneration: 1,
            attemptGeneration: 1,
            operation: 1,
            phase: "closed",
            event: "abnormalExit",
            failure: nil,
            heartbeatCount: 1,
            details: ["pageSessionId": 1]
        ))
        check(deviceUplinks.contains(where: { ($0["micOpen"] as? Bool) == false }),
              "Terminal closed(abnormalExit) MUST immediately notify Brain micOpen=false")
        await waitAsync(0.35)
        check(h.sdk.commands.contains(where: { $0.name == "createPage" }),
              "abnormalExit MUST auto-recover by recreating the active page")

        // Negative control: intentional host `enqueueShutdown` -> `closed(exit)` MUST notify micOpen=false and MUST NOT auto-recreate page!
        h.link.send(["kind": "audio.control", "open": true, "source": "glasses"])
        await waitAsync(0.05)
        h.session.scheduler.enqueueShutdown(exitMode: 1)
        await waitAsync(0.05)
        deviceUplinks.removeAll()
        h.sdk.commands.removeAll()
        h.sdk.hasActivePage = false
        h.sdk.onEvenHubEvent?(EnterpriseHubEvent(
            namespace: EnterpriseG2SessionManager.namespace,
            serialNumber: harnessSerial,
            endpointID: h.leftID,
            side: "right",
            sessionGeneration: 1,
            attemptGeneration: 1,
            operation: 1,
            phase: "closed",
            event: "exit",
            failure: nil,
            heartbeatCount: 2,
            details: ["pageSessionId": 1]
        ))
        await waitAsync(0.35)
        check(!h.session.scheduler.audioEnabled && !h.sdk.commands.contains(where: { $0.name == "createPage" }),
              "Intentional host exit MUST disable audio and MUST NOT unprompted-recreate the page")

        // 19c (Issue #3): Deferred auto-connect MUST NOT collide with SDK in-flight auth/retrying/waitingForForeground,
        // AND side endpointIDs arriving on .connecting/.ready (without .discovered) MUST persist!
        let recDefaults = UserDefaults(suiteName: "joat.test.reconnect.\(UUID().uuidString)")!
        let recSettings = JOATSettings(defaults: recDefaults)
        recSettings.enterprise.autoConnectSavedPair = true
        let recDir = FileManager.default.temporaryDirectory.appendingPathComponent("rec_lic_\(UUID().uuidString)")
        try! FileManager.default.createDirectory(at: recDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: recDir) }
        let recStore = EnterpriseLicenseStore(documentsDirectory: recDir)
        let recSig = Data(repeating: 0x33, count: 64).base64EncodedString()
        _ = try! recStore.saveImportedLicense(jsonData: Data("{\"format\":\"enterprise-sdk-license-v1\",\"app_id\":\"com.joat.brain\",\"licenses\":[{\"sn\":\"S200G2TEST0279\",\"signature\":\"\(recSig)\"}]}".utf8))
        let recSdk = HostileEvenHubMockSDK()
        recSdk.bluetoothPoweredOn = false
        var recInitsAutoReconnect: [Bool] = []
        let recSession = EnterpriseG2SessionManager(
            licenseStore: recStore,
            settings: recSettings,
            sdkFactory: { _, _, autoRec, onEv, _, onHub, _ in
                recInitsAutoReconnect.append(autoRec)
                recSdk.onEvent = onEv
                recSdk.onEvenHubEvent = onHub
                return recSdk
            },
            initialBluetoothState: .unknown,
            foregroundActiveProvider: { true }
        )
        recSettings.enterprise.upsertSavedPair(SavedG2EndpointRecord(
            serialNumber: "S200G2TEST0279",
            leftUUID: UUID().uuidString,
            rightUUID: UUID().uuidString,
            lastConnectedAt: Date()
        ))
        recSession.bootIfPossible()
        for activePhase in [EnterpriseConnectionPhase.waitingForForeground, .enterpriseAuthorizing, .businessAuthenticating, .retrying] {
            recSdk.onEvent?(EnterpriseConnectionEvent(
                namespace: EnterpriseG2SessionManager.namespace,
                serialNumber: "S200G2TEST0279",
                side: nil,
                endpointID: nil,
                sessionGeneration: 1,
                attemptGeneration: nil,
                phase: activePhase,
                failure: nil
            ))
            recSdk.bluetoothPoweredOn = true
            recSession.notifyBluetoothState(.poweredOn)
            recSession.handleAppDidBecomeActive()
        }
        check(recSdk.connectAttempts.isEmpty,
              "Deferred connect MUST NOT collide while SDK is in waitingForForeground/auth/retrying (got \(recSdk.connectAttempts.count) connects)")

        // Non-.discovered side endpointID persistence test:
        recSettings.enterprise.removeSavedPair(for: "S200G2TEST0279")
        let freshL = UUID()
        let freshR = UUID()
        recSdk.onEvent?(EnterpriseConnectionEvent(namespace: EnterpriseG2SessionManager.namespace, serialNumber: "S200G2TEST0279", side: .left, endpointID: freshL, sessionGeneration: 2, attemptGeneration: 1, phase: .ready, failure: nil))
        recSdk.onEvent?(EnterpriseConnectionEvent(namespace: EnterpriseG2SessionManager.namespace, serialNumber: "S200G2TEST0279", side: .right, endpointID: freshR, sessionGeneration: 2, attemptGeneration: 2, phase: .ready, failure: nil))
        recSdk.onEvent?(EnterpriseConnectionEvent(namespace: EnterpriseG2SessionManager.namespace, serialNumber: "S200G2TEST0279", side: nil, endpointID: nil, sessionGeneration: 2, attemptGeneration: nil, phase: .ready, failure: nil))
        let persistedPair = recSettings.enterprise.savedPair(for: "S200G2TEST0279")
        check(persistedPair?.leftUUID == freshL.uuidString && persistedPair?.rightUUID == freshR.uuidString,
              "Side endpointIDs arriving on .ready (without prior .discovered) MUST persist into SavedG2EndpointRecord")

        // 19d (Issue #4): G2BusinessMagicHelper enforces firmware-safe single nonzero byte magic (1...255)
        let validMagicPb = Data([0x08, 0x04, 0x10, 0x2A]) // field 1 = 4, field 2 = 42
        let zeroMagicPb = Data([0x08, 0x04, 0x10, 0x00])
        let wideMagicPb = Data([0x08, 0x04, 0x10, 0x80, 0x02]) // field 2 = 256 (> 255!)
        let dupMagicPb = Data([0x08, 0x04, 0x10, 0x05, 0x10, 0x06])
        let missingMagicPb = Data([0x08, 0x04])
        check(G2BusinessMagicHelper.extractFirmwareSafeMagicRandom(from: validMagicPb) == 42,
              "Valid protobuf with field 2 = 42 MUST extract magicRandom == 42")
        check(G2BusinessMagicHelper.extractFirmwareSafeMagicRandom(from: zeroMagicPb) == nil
              && G2BusinessMagicHelper.extractFirmwareSafeMagicRandom(from: wideMagicPb) == nil
              && G2BusinessMagicHelper.extractFirmwareSafeMagicRandom(from: dupMagicPb) == nil
              && G2BusinessMagicHelper.extractFirmwareSafeMagicRandom(from: missingMagicPb) == nil,
              "Negative control: magic 0, >255 (64-bit/wide), duplicate, and missing field 2 MUST ALL be rejected")

        // 19e (Issue #5): shutdownPage(exitMode: 1) awaitingExit=true MUST keep page lease active until scoped exit
        let hShut = await makeHarness(micMode: "on_demand")
        defer { hShut.cleanup() }
        var closeWaiterFired = false
        hShut.session.scheduler.enqueueShutdown(exitMode: 1) {
            closeWaiterFired = true
        }
        await waitAsync(0.05)
        check(hShut.session.scheduler.hasPageLease && hShut.session.scheduler.isPageActive && !closeWaiterFired,
              "shutdownPage(exitMode: 1) returning awaitingExit=true MUST keep page lease & closeWaiter pending until scoped exit")
        hShut.sdk.hasActivePage = false
        hShut.sdk.onEvenHubEvent?(EnterpriseHubEvent(
            namespace: EnterpriseG2SessionManager.namespace,
            serialNumber: harnessSerial,
            endpointID: hShut.leftID,
            side: "right",
            sessionGeneration: 1,
            attemptGeneration: 1,
            operation: 1,
            phase: "closed",
            event: "exit",
            failure: nil,
            heartbeatCount: 3,
            details: ["pageSessionId": 1]
        ))
        check(!hShut.session.scheduler.hasPageLease && !hShut.session.scheduler.isPageActive && closeWaiterFired,
              "Scoped terminal closed(exit) MUST release page lease and drain closeWaiters")

        // 19f (Issue #6): Unpaged menuStartupFailed dispatched on invalid widgetId (0), blocked when paged!
        hShut.sdk.commands.removeAll()
        hShut.sdk.protocolViolations.removeAll()
        hShut.sdk.onEvenHubEvent?(EnterpriseHubEvent(
            namespace: EnterpriseG2SessionManager.namespace,
            serialNumber: harnessSerial,
            endpointID: hShut.leftID,
            side: "right",
            sessionGeneration: 1,
            attemptGeneration: 1,
            operation: 1,
            phase: "input",
            event: "menuStartup",
            failure: nil,
            heartbeatCount: 0,
            details: ["widgetId": 0]
        ))
        await waitAsync(0.05)
        let failedStartupCmd = hShut.sdk.commands.first(where: { $0.name == "menuStartupFailed" })
        check(failedStartupCmd != nil && hShut.sdk.protocolViolations.isEmpty,
              "Unpaged menuStartup with invalid widgetId MUST dispatch menuStartupFailed cleanly")
        if let cmd = failedStartupCmd {
            check(G2WireContractValidator.verify(command: cmd.name, parameters: cmd.parameters).isEmpty,
                  "Dispatched menuStartupFailed MUST pass G2WireContractValidator")
        }
        // Negative control: calling enqueueMenuStartupFailed while paged MUST fail .busy and never hit wire
        hShut.session.restoreWorkspaceOnGlasses()
        await waitAsync(0.1)
        var pagedStartupErr: EnterpriseCommandError?
        hShut.session.scheduler.enqueueMenuStartupFailed(errorCode: 1, errorString: "should fail") { res in
            if case .failure(let e) = res { pagedStartupErr = e }
        }
        check(pagedStartupErr == .busy,
              "Negative control: enqueueMenuStartupFailed while paged MUST fail .busy (got \(String(describing: pagedStartupErr)))")
    }

    print("\n=== TEST 20: All 11 Associated-Logic, Mic, State, UI, & Validator Fixes + Negative Controls ===")
    do {
        // 20a (Issue #7): Hold-to-Talk (on_demand) opens glasses mic on longPress, closes after flush,
        // AND cancels mic + PTT cleanly when the page leaves the front (foregroundExit)!
        let hPtt = await makeHarness(micMode: "on_demand")
        defer { hPtt.cleanup() }
        var pttUplinks: [[String: Any]] = []
        let prevPttUp = hPtt.link.onUplink
        hPtt.link.onUplink = { kind, obj, raw in
            pttUplinks.append(["kind": kind, "obj": obj])
            prevPttUp?(kind, obj, raw)
        }
        hPtt.sdk.commands.removeAll()
        var hb: UInt32 = 10
        sendHub(hPtt.sdk, leftID: hPtt.leftID, event: "longPress", hb: &hb)
        await waitAsync(0.05)
        let openedMicOnPtt = hPtt.sdk.commands.contains(where: { $0.name == "audioControl" && ($0.parameters["enabled"] as? Bool) == true })
        let sentPttStart = pttUplinks.contains(where: { (($0["obj"] as? [String: Any])?["event"] as? [String: Any])?["selectedName"] as? String == "ptt_start" })
        check(openedMicOnPtt && sentPttStart,
              "on_demand longPress MUST open glasses mic (audioControl true) AND emit ptt_start (mic=\(openedMicOnPtt), start=\(sentPttStart))")

        // The page leaves the front during a hold -> MUST emit ptt_cancel AND close mic!
        hPtt.sdk.commands.removeAll()
        pttUplinks.removeAll()
        sendHub(hPtt.sdk, leftID: hPtt.leftID, event: "foregroundExit", hb: &hb)
        await waitAsync(0.05)
        let closedMicOnMenu = hPtt.sdk.commands.contains(where: { $0.name == "audioControl" && ($0.parameters["enabled"] as? Bool) == false })
        let sentPttCancel = pttUplinks.contains(where: { (($0["obj"] as? [String: Any])?["event"] as? [String: Any])?["selectedName"] as? String == "ptt_cancel" })
        check(closedMicOnMenu && sentPttCancel,
              "foregroundExit after on_demand longPress MUST close glasses mic AND emit ptt_cancel (micOff=\(closedMicOnMenu), cancel=\(sentPttCancel))")
        // Negative control: subsequent longPressRelease belonging to OS menu MUST NOT emit ptt_end!
        pttUplinks.removeAll()
        sendHub(hPtt.sdk, leftID: hPtt.leftID, event: "longPressRelease", hb: &hb)
        await waitAsync(0.05)
        let bogusPttEnd = pttUplinks.contains(where: { (($0["obj"] as? [String: Any])?["event"] as? [String: Any])?["selectedName"] as? String == "ptt_end" })
        check(!bogusPttEnd, "Negative control: longPressRelease after foregroundExit MUST NOT emit ptt_end")

        // Normal PTT hold -> release -> empty flush closes mic via Brain!
        hPtt.sdk.commands.removeAll()
        sendHub(hPtt.sdk, leftID: hPtt.leftID, event: "foregroundEnter", hb: &hb)
        sendHub(hPtt.sdk, leftID: hPtt.leftID, event: "longPress", hb: &hb)
        await waitAsync(0.05)
        hPtt.sdk.commands.removeAll()
        sendHub(hPtt.sdk, leftID: hPtt.leftID, event: "longPressRelease", hb: &hb)
        await waitAsync(0.95)
        let closedAfterFlush = hPtt.sdk.commands.contains(where: { $0.name == "audioControl" && ($0.parameters["enabled"] as? Bool) == false })
        check(closedAfterFlush, "on_demand PTT release + flush MUST close glasses mic cleanly (closed=\(closedAfterFlush))")

        // 20b (Issue #8): Phone Mic mode + KeepAlive coordination
        let ka = KeepAlive()
        ka.setPhoneMicActive(true)
        check(ka.phoneMicActive && ka.mode == "phone-mic",
              "KeepAlive.setPhoneMicActive(true) MUST yield playback mode to phone-mic")
        ka.check()
        check(ka.mode == "phone-mic",
              "Negative control: KeepAlive.check() while phoneMicActive MUST NOT overwrite mode back to silence")
        ka.setPhoneMicActive(false)
        check(!ka.phoneMicActive, "KeepAlive.setPhoneMicActive(false) MUST clear phoneMicActive")

        var phoneMicEvents: [Bool] = []
        hPtt.link.onPhoneMicStateChanged = { phoneMicEvents.append($0) }
        hPtt.sdk.commands.removeAll()
        hPtt.link.send(["kind": "policy.set", "micMode": "phone"])
        await waitAsync(0.05)
        check(phoneMicEvents.contains(true),
              "policy.set(micMode: phone) MUST engage phone mic (and notify KeepAlive to yield)")
        hPtt.link.send(["kind": "policy.set", "micMode": "on_demand"])
        await waitAsync(0.05)

        // 20c (Issue #9): "Tolu" taught to Apple STT contextualStrings via Single Source of Truth
        check(WakeGate.sttContextualWords.contains("Tolu") && WakeGate.sttContextualWords.contains("Hey Tolu")
              && WakeGate.sttContextualWords.contains("JOAT"),
              "WakeGate.sttContextualWords MUST include Tolu, Hey Tolu and JOAT")

        // 20d (Issue #10): recreateCurrentSurface() restores active Confirmation modal instead of hiding it!
        hPtt.link.send([
            "kind": "confirm.request",
            "actionId": "act-99",
            "challengeId": "ch-99",
            "sessionId": "s-99",
            "payloadDigest": "pd",
            "previewDigest": "pvd",
            "prompt": "Send to Mom? \"On my way\"",
            "diagnosticKind": "messages",
            "allowRetry": true,
        ])
        await waitAsync(0.05)
        check(hPtt.link.presenter.modalActive, "Confirm modal MUST be active before recovery")
        hPtt.sdk.hasActivePage = false
        hPtt.sdk.onEvenHubEvent?(EnterpriseHubEvent(
            namespace: EnterpriseG2SessionManager.namespace,
            serialNumber: harnessSerial,
            endpointID: hPtt.leftID,
            side: "right",
            sessionGeneration: 1,
            attemptGeneration: 1,
            operation: 1,
            phase: "failed",
            event: nil,
            failure: "transportFailed",
            heartbeatCount: 4,
            details: [:]
        ))
        await waitAsync(0.95)
        let recreatedHasConfirmCard = hPtt.link.presenter.modalActive
            && (hPtt.link.presenter.activeSpec?.textContainers.contains(where: { $0.name == "conversation" && $0.content.contains("tap: confirm") }) ?? false)
        check(recreatedHasConfirmCard,
              "Page failure recovery during confirm.request MUST restore the visible Confirmation modal (modalActive=\(hPtt.link.presenter.modalActive))")
        hPtt.link.send(["kind": "confirm.cancel", "actionId": "act-99"])
        await waitAsync(0.05)

        // 20e: Even's guide: menu starts and timeout diagnostics "can arrive without a page" and
        // "Only exact widget/session-scoped terminal exits retire a page".
        hPtt.link.send(["kind": "audio.control", "open": true, "source": "glasses"])
        await waitAsync(0.05)
        check(hPtt.session.scheduler.audioEnabled, "Precondition: scheduler.audioEnabled must be true")
        sendHub(hPtt.sdk, leftID: hPtt.leftID, phase: "input", event: "menuStartup", details: ["widgetId": 1], hb: &hb)
        await waitAsync(0.05)
        check(hPtt.session.scheduler.audioEnabled && hPtt.session.scheduler.isPageActive,
              "20e: a menu start without a page id MUST NOT end the live page or its microphone")

        // 20f (Issue #12): GlassWorkspacePresenter rolls back lastTextById when updateText fails!
        let hTxt = await makeHarness(micMode: "on_demand")
        defer { hTxt.cleanup() }
        let baseSpec = G2PageSpec(textContainers: [
            G2TextContainerSpec(id: 1, name: "main", x: 0, y: 0, width: 576, height: 100, content: "Initial", isEventCapture: true)
        ])
        hTxt.link.presenter.present(baseSpec)
        await waitAsync(0.05)
        hTxt.sdk.commands.removeAll()
        hTxt.sdk.failNextTextContainerId = 1
        hTxt.sdk.failNextTextError = .transportFailed
        let updatedSpec = G2PageSpec(textContainers: [
            G2TextContainerSpec(id: 1, name: "main", x: 0, y: 0, width: 576, height: 100, content: "UpdatedText", isEventCapture: true)
        ])
        hTxt.link.presenter.present(updatedSpec)
        await waitAsync(0.05)
        let failedAttempts = hTxt.sdk.commands.filter { $0.name == "updateText" && ($0.parameters["content"] as? String) == "UpdatedText" }.count
        hTxt.link.presenter.present(updatedSpec)
        await waitAsync(0.05)
        let totalAttempts = hTxt.sdk.commands.filter { $0.name == "updateText" && ($0.parameters["content"] as? String) == "UpdatedText" }.count
        check(failedAttempts == 1 && totalAttempts == 2,
              "Failed updateText MUST roll back lastTextById so next render retries sending it (failed=\(failedAttempts), total=\(totalAttempts))")

        // 20g (Issue #13): Dual-temple audio stream gating prevents 2x interleaved STT packets
        var receivedAudioPackets = 0
        let prevAudio = hTxt.session.onAudioPCM
        hTxt.session.onAudioPCM = { pcm, role, dir in
            receivedAudioPackets += 1
            prevAudio?(pcm, role, dir)
        }
        let dummyPcm = Data(repeating: 0x10, count: 1600)
        let rightEp = UUID()
        let leftEp = UUID()
        for _ in 0..<5 {
            hTxt.sdk.onEvenHubEvent?(EnterpriseHubEvent(
                namespace: EnterpriseG2SessionManager.namespace, serialNumber: harnessSerial,
                endpointID: rightEp, side: "right", sessionGeneration: 1, attemptGeneration: 1,
                operation: 1, phase: "input", event: "audioEvent", failure: nil, heartbeatCount: 1,
                details: ["audioPcm": dummyPcm, "speakerRole": "self"]
            ))
            hTxt.sdk.onEvenHubEvent?(EnterpriseHubEvent(
                namespace: EnterpriseG2SessionManager.namespace, serialNumber: harnessSerial,
                endpointID: leftEp, side: "left", sessionGeneration: 1, attemptGeneration: 2,
                operation: 1, phase: "input", event: "audioEvent", failure: nil, heartbeatCount: 1,
                details: ["audioPcm": dummyPcm, "speakerRole": "self"]
            ))
        }
        check(receivedAudioPackets == 5,
              "Dual-temple audio gating MUST lock to one active endpoint and drop interleaved peer packets (got \(receivedAudioPackets), expected 5)")

        // 20h: the SDK recovers a dropped pair, so it is created once with that on, whatever the switch says.
        let arDefaults = UserDefaults(suiteName: "joat.test.autorec.\(UUID().uuidString)")!
        let arSettings = JOATSettings(defaults: arDefaults)
        arSettings.enterprise.autoConnectSavedPair = false
        let arDir = FileManager.default.temporaryDirectory.appendingPathComponent("ar_lic_\(UUID().uuidString)")
        try! FileManager.default.createDirectory(at: arDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: arDir) }
        let arStore = EnterpriseLicenseStore(documentsDirectory: arDir)
        let arSig = Data(repeating: 0x44, count: 64).base64EncodedString()
        _ = try! arStore.saveImportedLicense(jsonData: Data("{\"format\":\"enterprise-sdk-license-v1\",\"app_id\":\"com.joat.brain\",\"licenses\":[{\"sn\":\"S200G2TEST0279\",\"signature\":\"\(arSig)\"}]}".utf8))
        var seenAutoReconnectFlags: [Bool] = []
        let arSession = EnterpriseG2SessionManager(
            licenseStore: arStore,
            settings: arSettings,
            sdkFactory: { _, _, autoRec, _, _, _, _ in
                seenAutoReconnectFlags.append(autoRec)
                return HostileEvenHubMockSDK()
            },
            initialBluetoothState: .poweredOn
        )
        arSession.bootIfPossible()
        arSettings.enterprise.autoConnectSavedPair = true
        await waitAsync(0.05)
        check(seenAutoReconnectFlags == [true],
              "20h: the SDK MUST be created once, with autoReconnect true (got \(seenAutoReconnectFlags))")

        // 20i (Issues #15 & #16): UI error surfacing + dead legacy UI removed
        arSession.reportUIError("License import failed: duplicate keys")
        check(arSession.lastError == "License import failed: duplicate keys",
              "reportUIError MUST surface license file import failures into session.lastError")
        let viewSrc = (try? String(contentsOfFile: "\(repoRoot)/apps/ios-companion/Sources/EnterpriseGlassesView.swift")) ?? ""
        let screensSrc = (try? String(contentsOfFile: "\(repoRoot)/apps/ios-companion/Sources/AppScreens.swift")) ?? ""
        check(!viewSrc.contains("_ = try? session.importLicenseJSON") && !viewSrc.contains("transportChoice.title"),
              "EnterpriseGlassesView MUST surface import errors and not display leftover transportChoice.title")
        check(!screensSrc.isEmpty && !screensSrc.contains("After Glasses Off/On"),
              "AppScreens MUST hide dead legacy 'After Glasses Off/On' wearing picker in Direct BLE mode")

        // 20j (Issue #17): News longPress -> caprefresh, MenuID.termBack -> terminal-home,
        // strict OTA inspector negative controls, and complete G2WireContractValidator
        var miscUplinks: [[String: Any]] = []
        let prevMisc = hTxt.link.onUplink
        hTxt.link.onUplink = { kind, obj, raw in
            miscUplinks.append(["kind": kind, "obj": obj])
            prevMisc?(kind, obj, raw)
        }
        // Open News from the menu
        hTxt.link.send(["kind": "hud.rebuild"])
        await waitAsync(0.05)
        sendHub(hTxt.sdk, leftID: hTxt.leftID, event: "menuItemClick", details: ["itemId": UInt64(108)], hb: &hb)
        await waitAsync(0.1)
        miscUplinks.removeAll()
        sendHub(hTxt.sdk, leftID: hTxt.leftID, event: "longPress", hb: &hb)
        let sentCaprefresh = miscUplinks.contains(where: {
            let ev = ($0["obj"] as? [String: Any])?["event"] as? [String: Any]
            return (ev?["containerName"] as? String) == "caprefresh" && (ev?["selectedName"] as? String) == "NEWS"
        })
        check(sentCaprefresh, "Long-press on News MUST emit caprefresh(NEWS) to PanelPublisher")

        miscUplinks.removeAll()
        hTxt.sdk.onEvenHubEvent?(EnterpriseHubEvent(
            namespace: EnterpriseG2SessionManager.namespace, serialNumber: harnessSerial,
            endpointID: hTxt.leftID, side: "right", sessionGeneration: 1, attemptGeneration: 1,
            operation: 1, phase: "input", event: "menuItemClick", failure: nil, heartbeatCount: 5,
            details: ["itemId": 404, "pageSessionId": 1] // MenuID.termBack
        ))
        let sentTermHome = miscUplinks.contains(where: {
            let ev = ($0["obj"] as? [String: Any])?["event"] as? [String: Any]
            return (ev?["containerName"] as? String) == "capability-lifecycle" && (ev?["selectedName"] as? String) == "terminal-home"
        })
        check(sentTermHome, "MenuID.termBack MUST emit capability-lifecycle terminal-home so GlassesTerminal retires cleanly")

        // Negative controls for G2OtaPackageInspector (invalid version, flipped CRC, bad EVEN magic)
        let makeOta: (String, Bool, Bool) -> Data = { ver, corruptCrc, corruptEven in
            var file = Data(count: 233)
            file.replaceSubrange(0..<8, with: "EVENOTA\0".utf8)
            file[8] = 1
            let vb = Array(ver.utf8)
            file.replaceSubrange(48..<(48 + vb.count), with: vb)
            file[64] = 1
            file[68] = 96
            file[72] = 137
            let crc = G2OtaPackageInspector.castagnoliCrc(Data("123456789".utf8)) ^ (corruptCrc ? 1 : 0)
            var crcLE = crc.littleEndian
            withUnsafeBytes(of: &crcLE) { file.replaceSubrange(76..<80, with: $0) }
            file.replaceSubrange(80..<88, with: "evenota\0".utf8)
            file[104] = 9
            withUnsafeBytes(of: &crcLE) { file.replaceSubrange(108..<112, with: $0) }
            file.replaceSubrange(116..<120, with: (corruptEven ? "BAD!" : "EVEN").utf8)
            file.replaceSubrange(224..<233, with: "123456789".utf8)
            return file
        }
        check((try? G2OtaPackageInspector.inspect(makeOta("s200_2.4-beta", false, false))) == nil,
              "Negative control: G2OtaPackageInspector MUST reject non-numeric target version 's200_2.4-beta'")
        check((try? G2OtaPackageInspector.inspect(makeOta("s200_0.0.0", false, false))) == nil,
              "Negative control: G2OtaPackageInspector MUST reject zero target version 's200_0.0.0'")
        check((try? G2OtaPackageInspector.inspect(makeOta("s200_2.4.1", true, false))) == nil,
              "Negative control: G2OtaPackageInspector MUST reject Castagnoli CRC32 mismatch")
        check((try? G2OtaPackageInspector.inspect(makeOta("s200_2.4.1", false, true))) == nil,
              "Negative control: G2OtaPackageInspector MUST reject missing inner 'EVEN' magic")

        // Positive + Negative controls for G2WireContractValidator new commands
        check(G2WireContractValidator.verify(command: "imuControl", parameters: ["enabled": true, "reportFrequency": 100]).isEmpty
              && G2WireContractValidator.verify(command: "menuSubitemResponse", parameters: ["parentItemId": 1, "subItemId": 2, "status": 0]).isEmpty
              && G2WireContractValidator.verify(command: "menuStartupFailed", parameters: ["errorCode": 1, "errorString": "busy"]).isEmpty,
              "G2WireContractValidator MUST accept valid imuControl, menuSubitemResponse, and menuStartupFailed")
        check(!G2WireContractValidator.verify(command: "imuControl", parameters: ["enabled": true, "reportFrequency": 50]).isEmpty
              && !G2WireContractValidator.verify(command: "menuSubitemResponse", parameters: ["parentItemId": 0, "subItemId": 2]).isEmpty
              && !G2WireContractValidator.verify(command: "menuStartupFailed", parameters: ["errorCode": 1, "errorString": String(repeating: "x", count: 200)]).isEmpty
              && !G2WireContractValidator.verify(command: "shutdownPage", parameters: ["exitMode": 2]).isEmpty,
              "Negative control: G2WireContractValidator MUST reject invalid imuControl/menuSubitemResponse/menuStartupFailed/shutdownPage")
    }

    // =========================================================================
    // TEST 21: Real End-to-End Messages Send New & Reply (ZERO Faked Prompts/Confirms)
    // =========================================================================
    print("\n=== TEST 21: Real E2E Messages Send New & Reply (Brain + CapabilityMenu + Messages + Prompts + ConfirmGate + EnterpriseGlassesLink) ===")
    do {
        let hMsg = await makeHarness(micMode: "on_demand")
        defer { hMsg.cleanup() }
        var hb: UInt32 = 800
        var seenUplinks: [(String, [String: Any])] = []
        let prevUp = hMsg.link.onUplink
        hMsg.link.onUplink = { kind, obj, raw in
            seenUplinks.append((kind, obj))
            prevUp?(kind, obj, raw)
        }

        // Seed a real Mac thread ("Alex Rivera") on Brain's Messages controller
        var arrivedDone = false
        hMsg.brain.messages.arrivedFromMac(
            MacMessages.Incoming(
                id: 901,
                thread: "thread-alex-901",
                label: "Alex Rivera",
                person: "Alex",
                group: false,
                replyable: true,
                text: "Gate changed from B14 to C22.",
                at: Date().addingTimeInterval(-30),
                attachment: false
            ),
            quiet: true
        ) {
            arrivedDone = true
        }
        await waitAsync(0.15)
        check(arrivedDone, "Precondition: Alex Rivera Mac thread seeded cleanly")

        // 21a: Open Messages via real Home contextual menu -> tap Row 0 ("New message · voice recipient + text")
        seenUplinks.removeAll()
        hMsg.sdk.commands.removeAll()
        hMsg.sdk.onEvenHubEvent?(EnterpriseHubEvent(
            namespace: EnterpriseG2SessionManager.namespace, serialNumber: harnessSerial,
            endpointID: hMsg.leftID, side: "right", sessionGeneration: 1, attemptGeneration: 1,
            operation: 1, phase: "input", event: "menuItemClick", failure: nil, heartbeatCount: hb,
            details: ["itemId": 101, "pageSessionId": 1] // MenuID.homeMessages
        ))
        hb += 1
        await waitAsync(0.10)
        let msgListItems = hMsg.link.presenter.activeSpec?.listContainers.first?.items ?? []
        check(msgListItems.first == Messages.newMessageRow && msgListItems.contains(where: { $0.contains("Alex Rivera") }),
              "Messages list MUST show Row 0 'New message' and Alex Rivera thread (got \(msgListItems))")

        // Tap Row 0 (`New message`) — MUST include traceId and open Stage 1 "Who should I text?"
        seenUplinks.removeAll()
        hMsg.sdk.commands.removeAll()
        hMsg.sdk.onEvenHubEvent?(EnterpriseHubEvent(
            namespace: EnterpriseG2SessionManager.namespace, serialNumber: harnessSerial,
            endpointID: hMsg.leftID, side: "right", sessionGeneration: 1, attemptGeneration: 1,
            operation: 1, phase: "input", event: "click", failure: nil, heartbeatCount: hb,
            details: ["selectedItemIndex": UInt64(0), "pageSessionId": 1]
        ))
        hb += 1
        await waitAsync(0.10)
        let newCapdata = seenUplinks.first(where: {
            $0.0 == "input" && (($0.1["event"] as? [String: Any])?["containerName"] as? String) == "capdata"
        })?.1["event"] as? [String: Any]
        let newTraceId = (newCapdata?["traceId"] as? String) ?? ""
        check(!newTraceId.isEmpty, "capdata for Row 0 New message MUST include non-empty traceId (got '\(newTraceId)')")
        let promptAck = seenUplinks.first(where: { $0.0 == "prompt.ack" })?.1
        let ackGen = (promptAck?["connectionGeneration"] as? String) ?? ""
        check(ackGen.hasPrefix("phone-"),
              "prompt.ack MUST echo verbatim String connectionGeneration ('phone-...'), NOT Int 0 (got '\(ackGen)')")
        let stage1WhoText = hMsg.link.presenter.activeSpec?.textContainers.first(where: { $0.name == "conversation" })?.content ?? ""
        let stage1WhoFooter = hMsg.link.presenter.activeSpec?.textContainers.first(where: { $0.name == "conversation" })?.content ?? ""
        let stage1MicOpened = hMsg.sdk.commands.contains(where: { $0.name == "audioControl" && ($0.parameters["enabled"] as? Bool) == true })
        check(hMsg.brain.prompts.active && stage1WhoText.contains("Who should I text?") && stage1WhoFooter.contains("tap: review") && stage1MicOpened,
              "Tapping Row 0 'New message' MUST open Stage 1 'Who should I text?' + glasses mic (active=\(hMsg.brain.prompts.active), text=\(stage1WhoText), mic=\(stage1MicOpened))")

        // Negative control: swiping while Stage 1 is active MUST be consumed (never scroll list / close prompt)
        hMsg.sdk.commands.removeAll()
        sendHub(hMsg.sdk, leftID: hMsg.leftID, event: "scrollDown", hb: &hb)
        await waitAsync(0.05)
        check(hMsg.brain.prompts.active && (hMsg.link.presenter.activeSpec?.textContainers.first(where: { $0.name == "conversation" })?.content.contains("Who should I text?") ?? false),
              "Negative control: swipe during Stage 1 MUST NOT dismiss prompt or mutate underlying list")

        // Speak recipient number -> live partial MUST update via updateText (0 rebuildPage)
        hMsg.sdk.commands.removeAll()
        hMsg.brain.prompts.hearing("+15550101234")
        await waitAsync(0.05)
        let partialRebuilds = hMsg.sdk.commands.filter { $0.name == "rebuildPage" }.count
        let partialWearer = hMsg.link.presenter.activeSpec?.textContainers.first(where: { $0.name == "conversation" })?.content ?? ""
        check(partialRebuilds == 0 && partialWearer.contains("+15550101234"),
              "Stage 1 live prompt.partial MUST update in place via updateText with 0 rebuildPage (rebuilds=\(partialRebuilds), wearer=\(partialWearer))")

        // Tap prompt-commit on held recipient prompt -> resolves -> transitions directly to "What should I say to +15550101234?"
        hMsg.sdk.commands.removeAll()
        sendHub(hMsg.sdk, leftID: hMsg.leftID, event: "click", hb: &hb)
        await waitAsync(0.15)
        let stage1BodyQ = hMsg.link.presenter.activeSpec?.textContainers.first(where: { $0.name == "conversation" })?.content ?? ""
        check(hMsg.brain.prompts.active && stage1BodyQ.contains("What should I say to +15550101234?"),
              "Committing recipient MUST keep held prompt alive through lookup and open Stage 1 body question (got '\(stage1BodyQ)')")

        // Speak message body -> tap prompt-commit -> MUST transition atomically to Stage 2 Review (0 list flash!)
        hMsg.brain.prompts.hearing("On my way in five minutes")
        await waitAsync(0.05)
        hMsg.sdk.commands.removeAll()
        sendHub(hMsg.sdk, leftID: hMsg.leftID, event: "click", hb: &hb)
        await waitAsync(0.08)
        let stage2Rebuilds = hMsg.sdk.commands.filter { $0.name == "rebuildPage" }
        let flashedBaseList = stage2Rebuilds.contains(where: { ($0.parameters["listObjects"] as? [[String: Any]])?.first?["isEventCapture"] as? Bool == true })
        let stage2Joat = hMsg.link.presenter.activeSpec?.textContainers.first(where: { $0.name == "conversation" })?.content ?? ""
        let stage2Wearer = hMsg.link.presenter.activeSpec?.textContainers.first(where: { $0.name == "conversation" })?.content ?? ""
        let stage2Footer = hMsg.link.presenter.activeSpec?.textContainers.first(where: { $0.name == "conversation" })?.content ?? ""
        check(hMsg.link.presenter.modalActive && hMsg.brain.confirm.hasPending
              && stage2Joat.contains("+15550101234") && stage2Wearer.contains("On my way in five minutes")
              && stage2Footer.contains("tap: confirm") && stage2Footer.contains("2x tap: retry") && !flashedBaseList,
              "Stage 1 -> Stage 2 Review MUST mount atomically with 0 flash back to list (modal=\(hMsg.link.presenter.modalActive), flash=\(flashedBaseList), joat=\(stage2Joat), wearer=\(stage2Wearer))")

        // 2x tap: retry on Stage 2 -> MUST transition atomically back to Stage 1 body prompt (0 list flash!)
        hMsg.sdk.commands.removeAll()
        sendHub(hMsg.sdk, leftID: hMsg.leftID, event: "doubleClick", hb: &hb)
        await waitAsync(0.08)
        let retryRebuilds = hMsg.sdk.commands.filter { $0.name == "rebuildPage" }
        let retryFlashedList = retryRebuilds.contains(where: { ($0.parameters["listObjects"] as? [[String: Any]])?.first?["isEventCapture"] as? Bool == true })
        let retryQ = hMsg.link.presenter.activeSpec?.textContainers.first(where: { $0.name == "conversation" })?.content ?? ""
        check(!hMsg.link.presenter.modalActive && hMsg.brain.prompts.active && retryQ.contains("What should I say to +15550101234?") && !retryFlashedList,
              "2x tap Retry on Stage 2 MUST reopen Stage 1 atomically with 0 list flash (prompts=\(hMsg.brain.prompts.active), flash=\(retryFlashedList), q=\(retryQ))")

        // Speak revised text -> tap -> Stage 2 -> tap Confirm -> pops modal cleanly with ZERO stale Stage 1 flash!
        hMsg.brain.prompts.hearing("Make it ten minutes")
        await waitAsync(0.05)
        sendHub(hMsg.sdk, leftID: hMsg.leftID, event: "click", hb: &hb)
        await waitAsync(0.08)
        check(hMsg.link.presenter.modalActive && (hMsg.link.presenter.activeSpec?.textContainers.first(where: { $0.name == "conversation" })?.content.contains("Make it ten minutes") ?? false),
              "Revised body MUST appear on Stage 2 Review")
        seenUplinks.removeAll()
        hMsg.sdk.commands.removeAll()
        sendHub(hMsg.sdk, leftID: hMsg.leftID, event: "click", hb: &hb)
        await waitAsync(0.08)
        let sentConfirmAccept = seenUplinks.contains(where: { $0.0 == "confirm" && ($0.1["accepted"] as? Bool) == true })
        let flashedStalePrompt = hMsg.sdk.commands.contains(where: {
            $0.name == "rebuildPage" && (($0.parameters["textObjects"] as? [[String: Any]])?.contains(where: { ($0["containerName"] as? String) == "conversation" && (($0["content"] as? String)?.contains("tap: review") ?? false) }) ?? false)
        })
        check(sentConfirmAccept && !hMsg.link.presenter.modalActive && !hMsg.brain.confirm.hasPending && !flashedStalePrompt,
              "Confirming Stage 2 MUST emit confirm(accepted: true), clear modal, and NEVER flash stale Stage 1 (accept=\(sentConfirmAccept), staleFlash=\(flashedStalePrompt))")

        // The unreachable local MacMessages stub fires a receipt overlay ("I can't reach the Mac..."):
        // wait briefly and dismiss any receipt overlay back to MESSAGES list before testing Conversation Reply!
        await waitAsync(0.15)
        if hMsg.link.presenter.activeSpec?.listContainers.isEmpty == true {
            sendHub(hMsg.sdk, leftID: hMsg.leftID, event: "click", hb: &hb) // dismiss receipt overlay
            await waitAsync(0.08)
        }

        // 21b: Conversation Reply — tap "Alex Rivera" -> opens MESSAGES · CONVERSATION -> tap to Reply!
        // The text just sent has its own conversation at the top of the list, so find the row by name.
        let rowsAfterSend = hMsg.link.presenter.activeSpec?.listContainers.first?.items ?? []
        let alexRow = rowsAfterSend.firstIndex { $0.contains("Alex Rivera") } ?? 0
        check(alexRow > 0, "The MESSAGES list MUST be back after sending, with Alex Rivera on it (got \(rowsAfterSend))")
        seenUplinks.removeAll()
        hMsg.sdk.commands.removeAll()
        hMsg.sdk.onEvenHubEvent?(EnterpriseHubEvent(
            namespace: EnterpriseG2SessionManager.namespace, serialNumber: harnessSerial,
            endpointID: hMsg.leftID, side: "right", sessionGeneration: 1, attemptGeneration: 1,
            operation: 1, phase: "input", event: "click", failure: nil, heartbeatCount: hb,
            details: ["selectedItemIndex": UInt64(alexRow), "pageSessionId": 1]
        ))
        hb += 1
        await waitAsync(0.10)
        let convBody = hMsg.link.presenter.activeSpec?.textContainers.first(where: { $0.name == "main" })?.content ?? ""
        check(convBody.contains("Alex Rivera") && convBody.contains("Gate changed from B14 to C22."),
              "Tapping the Alex Rivera row MUST open the conversation reader (got '\(convBody.prefix(80))')")

        // Tap conversation to Reply -> MUST emit capmessage WITH traceId and open Stage 1 "What should I say to Alex Rivera?"
        seenUplinks.removeAll()
        hMsg.sdk.commands.removeAll()
        sendHub(hMsg.sdk, leftID: hMsg.leftID, event: "click", hb: &hb)
        await waitAsync(0.10)
        let capMsgEv = seenUplinks.first(where: {
            $0.0 == "input" && (($0.1["event"] as? [String: Any])?["containerName"] as? String) == "capmessage"
        })?.1["event"] as? [String: Any]
        let replyQ = hMsg.link.presenter.activeSpec?.textContainers.first(where: { $0.name == "conversation" })?.content ?? ""
        check(!((capMsgEv?["traceId"] as? String) ?? "").isEmpty && hMsg.brain.prompts.active && replyQ.contains("What should I say to Alex Rivera?"),
              "Tapping MESSAGES · CONVERSATION MUST emit capmessage with traceId and open Stage 1 reply prompt (q='\(replyQ)', active=\(hMsg.brain.prompts.active))")

        // Negative control (empty-tap early commit latch): tap BEFORE speech finishes -> mic & Stage 1 MUST stay open!
        hMsg.sdk.commands.removeAll()
        sendHub(hMsg.sdk, leftID: hMsg.leftID, event: "click", hb: &hb)
        await waitAsync(0.05)
        let micKilledEarly = hMsg.sdk.commands.contains(where: { $0.name == "audioControl" && ($0.parameters["enabled"] as? Bool) == false })
        check(hMsg.brain.prompts.active && !micKilledEarly,
              "Negative control: early tap with empty transcript MUST keep Stage 1 active AND mic open for in-flight STT latch (active=\(hMsg.brain.prompts.active), micKilled=\(micKilledEarly))")
        // In-flight speech lands 50ms later -> latched tap MUST resolve straight to Stage 2 Review!
        hMsg.brain.prompts.heard("Yes see you at three", spokeUntil: Date())
        await waitAsync(0.08)
        let replyStage2Wearer = hMsg.link.presenter.activeSpec?.textContainers.first(where: { $0.name == "conversation" })?.content ?? ""
        check(hMsg.link.presenter.modalActive && replyStage2Wearer.contains("Yes see you at three"),
              "In-flight STT after early latched tap MUST advance cleanly to Stage 2 Review (modal=\(hMsg.link.presenter.modalActive), wearer='\(replyStage2Wearer)')")

        // Retry -> doubleClick Cancel on Stage 1 MUST cancel draft and restore conversation cleanly (and preserve phone mic mode!)
        sendHub(hMsg.sdk, leftID: hMsg.leftID, event: "doubleClick", hb: &hb) // Stage 2 retry -> Stage 1
        await waitAsync(0.08)
        check(hMsg.brain.prompts.active, "Precondition: back on Stage 1 after Retry")
        var phoneMicRestored = false
        hMsg.link.onPhoneMicStateChanged = { active in if active { phoneMicRestored = true } }
        let origMic = JOATSettings.currentMicModeRaw()
        JOATSettings.resolveDefaultStore().set("phone", forKey: JOATSettings.MicSettings.modeKey)
        defer { JOATSettings.resolveDefaultStore().set(origMic, forKey: JOATSettings.MicSettings.modeKey) }
        sendHub(hMsg.sdk, leftID: hMsg.leftID, event: "doubleClick", hb: &hb) // Stage 1 cancel
        await waitAsync(0.08)
        let backToConv = hMsg.link.presenter.activeSpec?.textContainers.first(where: { $0.name == "main" })?.content ?? ""
        check(!hMsg.brain.prompts.active && backToConv.contains("Gate changed from B14 to C22.") && phoneMicRestored,
              "doubleClick Cancel on Stage 1 MUST cancel draft, restore conversation, and respect Phone Mic mode (active=\(hMsg.brain.prompts.active), phoneMic=\(phoneMicRestored))")
        JOATSettings.resolveDefaultStore().set("on_demand", forKey: JOATSettings.MicSettings.modeKey)

        // 21c: Negative control — non-selectable MESSAGES loading list MUST ignore clicks (never fire beginNew!)
        hMsg.link.send([
            "kind": "hud.list",
            "title": "MESSAGES",
            "requestId": "req-loading-1",
            "items": ["Loading Messages from your Mac…"],
            "hint": "left x2: back",
            "selectable": false,
        ])
        await waitAsync(0.05)
        seenUplinks.removeAll()
        hMsg.sdk.onEvenHubEvent?(EnterpriseHubEvent(
            namespace: EnterpriseG2SessionManager.namespace, serialNumber: harnessSerial,
            endpointID: hMsg.leftID, side: "right", sessionGeneration: 1, attemptGeneration: 1,
            operation: 1, phase: "input", event: "click", failure: nil, heartbeatCount: hb,
            details: ["selectedItemIndex": UInt64(0), "pageSessionId": 1]
        ))
        hb += 1
        await waitAsync(0.05)
        let firedCapdataOnUnselectable = seenUplinks.contains(where: {
            $0.0 == "input" && (($0.1["event"] as? [String: Any])?["containerName"] as? String) == "capdata"
        })
        check(!firedCapdataOnUnselectable && !hMsg.brain.prompts.active,
              "Negative control: tapping non-selectable 'Loading Messages…' row MUST NOT emit capdata or open beginNew")

        // 21d: MESSAGES · PICK CONTACT doubleClick Back MUST emit messages-list (NOT surface-home!)
        hMsg.link.send([
            "kind": "hud.list",
            "title": "MESSAGES",
            "requestId": "req-pick-1",
            "items": [Messages.newMessageRow, "[1m] Alex Rivera · Hi"],
            "hint": "tap: select · left x2: back",
            "selectable": true,
        ])
        await waitAsync(0.05)
        hMsg.link.send([
            "kind": "hud.list",
            "title": "MESSAGES · PICK CONTACT",
            "requestId": "req-pick-1",
            "items": ["Sam Chen · …1111", "Sam Rivera · …2222"],
            "hint": "2 match Sam · tap: pick · left x2: back",
            "selectable": true,
        ])
        await waitAsync(0.05)
        seenUplinks.removeAll()
        sendHub(hMsg.sdk, leftID: hMsg.leftID, event: "doubleClick", hb: &hb)
        await waitAsync(0.08)
        let sentMessagesList = seenUplinks.contains(where: {
            let ev = $0.1["event"] as? [String: Any]
            return $0.0 == "input" && (ev?["containerName"] as? String) == "capability-lifecycle" && (ev?["selectedName"] as? String) == "messages-list"
        })
        let restoredListHasNew = hMsg.link.presenter.activeSpec?.listContainers.first?.items.first == Messages.newMessageRow
        check(sentMessagesList && restoredListHasNew,
              "doubleClick Back from MESSAGES · PICK CONTACT MUST emit messages-list and restore MESSAGES list, NOT Home (sent=\(sentMessagesList), restored=\(restoredListHasNew))")

        // 21e: Visual & receipt negative controls caught by optical simulator inspection:
        // (i) cutListAbove MUST slice items to whole 40px rows so Row 3 is NEVER vertically sliced above a floating card;
        // (ii) cutTextAbove MUST preserve leading hanging-indent spaces on continuation lines;
        // (iii) same-list `hud.list` refresh (e.g. `Messages.finishSent` -> `onChange?()`) MUST NOT wipe an active `"receipt"` overlay,
        //       while navigating to a DIFFERENT surface (`MAIL`) MUST clear it.
        let fullListSpec = G2ListContainerSpec(
            id: 5, name: "list", x: 0, y: 35, width: 576, height: 218,
            items: ["Row 0", "Row 1", "Row 2", "Row 3"], itemWidth: 560, paddingLength: 8
        )
        let cutList = G2FirmwareText.cutListAbove(fullListSpec, limit: 142) // room=107, usable=91 -> 2 whole rows (h=96)
        check(cutList != nil && cutList?.items.count == 2 && cutList?.height == 96,
              "cutListAbove(limit=142) MUST keep only 2 whole rows and snap height to 96 (got count=\(cutList?.items.count ?? -1), h=\(cutList?.height ?? -1))")
        let hangingSpec = G2TextContainerSpec(
            id: 1, name: "main", x: 12, y: 35, width: 552, height: 197,
            content: "Alex Rivera\n\nAlex Rivera: Gate changed\n              starts in 12 minutes.",
            paddingLength: 4
        )
        let cutHanging = G2FirmwareText.cutTextAbove(hangingSpec, limit: 170)
        check(cutHanging?.content.contains("\n              starts in 12 minutes.") == true,
              "cutTextAbove MUST preserve hanging indentation on fitted continuation rows (got '\(cutHanging?.content ?? "")')")

        hMsg.link.send([
            "kind": "assistant.overlay", "operation": "replace",
            "presentation": "receipt", "text": "Sent to +15550104242.", "answersWearer": true,
        ])
        await waitAsync(0.08)
        hMsg.link.send([
            "kind": "hud.list", "title": "MESSAGES", "requestId": "req-pick-1",
            "items": [Messages.newMessageRow, "[0m] +15550104242 · Be there in 5 minutes"],
            "hint": "tap: select · left x2: back", "selectable": true,
        ])
        await waitAsync(0.08)
        let receiptStillVisible = hMsg.link.presenter.activeSpec?.textContainers.first(where: { $0.name == "main" })?.content.contains("Sent to +15550104242.") == true
        check(receiptStillVisible,
              "Same-list + same-requestId MESSAGES refresh right after hud.receipt MUST NOT wipe the visible send receipt")
        hMsg.link.send([
            "kind": "hud.list", "title": "MAIL", "requestId": "req-other-surface",
            "items": ["Inbox item"], "hint": "tap: select · left x2: back", "selectable": true,
        ])
        await waitAsync(0.18)
        let mailReplacedReceipt = hMsg.link.presenter.activeSpec?.listContainers.first?.items.first == "Inbox item"
        check(mailReplacedReceipt,
              "Negative control: navigating to a DIFFERENT surface (MAIL) MUST clear an active receipt overlay")
    }

    print("\n=== TEST 22: Live Outgoing Message HUD Updates (▷ -> ▶), & Recipient Precision ===")
    do {
        // 22a (Issue #1): When macHistory & macRows are populated (and chat.db is still stale right after AppleScript send),
        // confirming a Reply MUST immediately show `You: <reply> ▷` while sending, flip to `You: <reply> ▶` on send ACK,
        // update the `MESSAGES` list row preview, show `"Sending to …"` -> `"Sent to …"` on Send New,
        // AND remove unsent `▷` rows if `POST /v1/send` fails (`possiblySent == false`)!
        let stub = StaleChatDbMacStub()
        let stubURL = stub.start() ?? "http://127.0.0.1:9"
        defer { stub.stop() }

        UserDefaults.standard.removeObject(forKey: Messages.storeKey)
        defer { UserDefaults.standard.removeObject(forKey: Messages.storeKey) }

        let hLive = await makeHarness(micMode: "on_demand")
        defer { hLive.cleanup() }
        hLive.brain.messages.mac = MacMessages(config: MacMessages.Config(url: stubURL, token: "test-tok"))
        hLive.brain.messages.refreshFromMac()
        await waitAsync(0.18)

        var hb: UInt32 = 80
        // Each step waits for the screen it needs, so a slow moment on the Mac cannot lose a tap.
        func until(_ limit: TimeInterval = 4, _ ready: () -> Bool) async {
            let end = Date().addingTimeInterval(limit)
            while !ready() && Date() < end { await waitAsync(0.01) }
        }
        func mainText() -> String { hLive.link.presenter.activeSpec?.textContainers.first { $0.name == "main" }?.content ?? "" }
        func shows(_ words: String) -> Bool { hLive.link.presenter.activeSpec?.textContainers.contains { $0.content.contains(words) } == true }
        let prompts = hLive.brain.prompts, confirm = hLive.brain.confirm
        // Open Messages -> tap Row 1 ("Tunde Bakare") -> wait for macHistory[chat-tunde] to populate!
        sendHub(hLive.sdk, leftID: hLive.leftID, event: "menuItemClick", details: ["itemId": 101, "pageSessionId": 1], hb: &hb)
        await until { hLive.link.presenter.activeSpec?.listContainers.first?.items.contains { $0.contains("Tunde Bakare") } == true }
        hLive.sdk.onEvenHubEvent?(EnterpriseHubEvent(
            namespace: EnterpriseG2SessionManager.namespace, serialNumber: harnessSerial,
            endpointID: hLive.leftID, side: "right", sessionGeneration: 1, attemptGeneration: 1,
            operation: 1, phase: "input", event: "click", failure: nil, heartbeatCount: hb,
            details: ["selectedItemIndex": UInt64(1), "pageSessionId": 1]
        ))
        hb += 1
        await until { mainText().contains("Are you free at 4?") } // macHistory["chat-tunde"] is now NON-EMPTY!
        await waitAsync(0.10)

        // Reply -> speak -> tap commit -> tap Confirm (while POST /v1/send is delayed 220 ms!)
        sendHub(hLive.sdk, leftID: hLive.leftID, event: "click", hb: &hb)
        await until { prompts.active }
        prompts.hearing("Yes see you at 4")
        await until { shows("Yes see you at 4") }
        sendHub(hLive.sdk, leftID: hLive.leftID, event: "click", hb: &hb) // Stage 1 -> Stage 2
        await until { confirm.hasPending }
        await waitAsync(0.05)
        sendHub(hLive.sdk, leftID: hLive.leftID, event: "click", hb: &hb) // Stage 2 Confirm -> send in-flight!
        await until(0.20) { mainText().contains("▷") } // Mid-flight BEFORE 220 ms HTTP response!
        let inFlightConvBody = hLive.link.presenter.activeSpec?.textContainers.first(where: { $0.name == "main" })?.content ?? ""
        check(inFlightConvBody.contains("You: Yes see you at 4 ▷"),
              "While MacMessages.send is in flight, MESSAGES · CONVERSATION MUST immediately display 'You: Yes see you at 4 ▷' even with non-empty macHistory (got '\(inFlightConvBody.prefix(120))')")

        await until { mainText().contains("▶") } // After HTTP 200 OK (while chat.db /v1/threads/.../messages is STILL stale!)
        let sentConvBody = hLive.link.presenter.activeSpec?.textContainers.first(where: { $0.name == "main" })?.content ?? ""
        check(sentConvBody.contains("You: Yes see you at 4 ▶") && !sentConvBody.contains("▷"),
              "When MacMessages.send succeeds ahead of chat.db indexing, MESSAGES · CONVERSATION MUST show 'You: Yes see you at 4 ▶' (got '\(sentConvBody.prefix(120))')")

        // Negative control on failed unsent reply: `failNextSend = true` MUST remove provisional `▷` row and show failure receipt!
        stub.failNextSend = true
        sendHub(hLive.sdk, leftID: hLive.leftID, event: "click", hb: &hb)
        await until { prompts.active }
        prompts.hearing("This reply will fail")
        await until { shows("This reply will fail") }
        sendHub(hLive.sdk, leftID: hLive.leftID, event: "click", hb: &hb) // Stage 1 -> Stage 2
        await until { confirm.hasPending }
        await waitAsync(0.05)
        sendHub(hLive.sdk, leftID: hLive.leftID, event: "click", hb: &hb) // Stage 2 Confirm -> fails 502!
        await until { mainText().contains("did not accept") }
        let failOverlayText = hLive.link.presenter.activeSpec?.textContainers.first(where: { $0.name == "main" })?.content ?? ""
        check(failOverlayText.contains("did not accept"),
              "Failed Mac send MUST display failure receipt on glasses (got '\(failOverlayText.prefix(80))')")
        sendHub(hLive.sdk, leftID: hLive.leftID, event: "click", hb: &hb) // dismiss failure receipt
        await waitAsync(0.08)
        let afterFailConvBody = hLive.link.presenter.activeSpec?.textContainers.first(where: { $0.name == "main" })?.content ?? ""
        check(!afterFailConvBody.contains("This reply will fail"),
              "Negative control: failed unsent reply MUST NOT remain in conversation thread as if sent (got '\(afterFailConvBody.prefix(120))')")

        // Back to MESSAGES list -> Row 1 MUST reflect 'You: Yes see you at 4' even though `/v1/threads` is still stale!
        sendHub(hLive.sdk, leftID: hLive.leftID, event: "doubleClick", hb: &hb)
        await waitAsync(0.10)
        let listRowsAfterSend = hLive.brain.messages.pageListWithTargets().list["items"] as? [String] ?? []
        check(listRowsAfterSend.contains(where: { $0.contains("Tunde Bakare") && $0.contains("You: Yes see you at 4") }),
              "MESSAGES list MUST overlay recent sent text onto stale macRows (got \(listRowsAfterSend))")

        // Send New immediate 'Sending to …' -> 'Sent to …' receipt!
        hLive.sdk.onEvenHubEvent?(EnterpriseHubEvent(
            namespace: EnterpriseG2SessionManager.namespace, serialNumber: harnessSerial,
            endpointID: hLive.leftID, side: "right", sessionGeneration: 1, attemptGeneration: 1,
            operation: 1, phase: "input", event: "click", failure: nil, heartbeatCount: hb,
            details: ["selectedItemIndex": UInt64(0), "pageSessionId": 1]
        ))
        hb += 1
        await until { prompts.active }
        prompts.hearing("+15550199999")
        await until { shows("+15550199999") }
        sendHub(hLive.sdk, leftID: hLive.leftID, event: "click", hb: &hb) // recipient -> body
        await until { prompts.active && shows("What should I say") }
        prompts.hearing("On my way")
        await until { shows("On my way") }
        sendHub(hLive.sdk, leftID: hLive.leftID, event: "click", hb: &hb) // Stage 1 -> Stage 2
        await until { confirm.hasPending }
        await waitAsync(0.05)
        sendHub(hLive.sdk, leftID: hLive.leftID, event: "click", hb: &hb) // Stage 2 Confirm!
        await until(0.20) { mainText().contains("Sending to") } // Mid-flight!
        let midSendNewText = hLive.link.presenter.activeSpec?.textContainers.first(where: { $0.name == "main" })?.content ?? ""
        check(midSendNewText.contains("Sending to +15550199999"),
              "Send New MUST immediately display 'Sending to +15550199999…' receipt while the send is in flight (got '\(midSendNewText.prefix(80))')")
        await until { mainText().contains("Sent to") }
        let doneSendNewText = hLive.link.presenter.activeSpec?.textContainers.first(where: { $0.name == "main" })?.content ?? ""
        check(doneSendNewText.contains("Sent to +15550199999"),
              "Send New MUST transition receipt to 'Sent to +15550199999.' when the Mac accepts it (got '\(doneSendNewText.prefix(80))')")
        sendHub(hLive.sdk, leftID: hLive.leftID, event: "click", hb: &hb) // dismiss receipt
        await waitAsync(0.08)

        // Every text goes through the Mac: a reply in its exact conversation, a new one to the number.
        func body(_ i: Int) -> [String: Any] {
            guard stub.sentBodies.indices.contains(i), let json = stub.sentBodies[i].components(separatedBy: "\r\n\r\n").last else { return [:] }
            return (try? JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String: Any]) ?? [:]
        }
        check(stub.sentBodies.count == 3, "Two replies and one new text MUST each reach the Mac exactly once (got \(stub.sentBodies.count))")
        check(body(0)["thread"] as? String == "chat-tunde" && body(0)["to"] == nil && body(0)["text"] as? String == "Yes see you at 4",
              "A reply to one person MUST go to that exact conversation on the Mac (got \(body(0)))")
        check(body(2)["to"] as? String == "+15550199999" && body(2)["thread"] == nil && body(2)["text"] as? String == "On my way",
              "A new text MUST go to the confirmed number through the Mac (got \(body(2)))")

        // JOAT restarted on the Mac and forgot its conversations: each step asks for the list again and still works.
        if let mac = hLive.brain.messages.mac {
            stub.forgotThreads = true
            let reopened = try? await mac.history("chat-tunde")
            check(reopened?.first?.text == "Are you free at 4?", "Opening a conversation MUST survive a restart of JOAT on the Mac")
            stub.forgotThreads = true
            let marked = await mac.markReadAsync("chat-tunde")
            check(marked, "Marking read MUST survive a restart of JOAT on the Mac")
            stub.forgotThreads = true
            let before = stub.sentBodies.count
            let sent: Bool = await withCheckedContinuation { (c: CheckedContinuation<Bool, Never>) in
                mac.send(.thread("chat-tunde"), text: "after a restart", clientId: "restart-1") { r in
                    if case .success = r { c.resume(returning: true) } else { c.resume(returning: false) }
                }
            }
            check(sent && stub.sentBodies.count == before + 1, "A reply MUST survive a restart of JOAT on the Mac and go out once")

            // A new message to someone last texted long ago: the phone remembers their conversation, but it is
            // older than the Mac's recent list (Etastic, 2026-12-25: "I lost that conversation").
            func sendOlder(foundBy: String?, number: String?) async -> (ok: Bool, bodies: [[String: Any]]) {
                stub.olderThread = (id: "chat-older", foundBy: foundBy)
                let before = stub.sentBodies.count
                let ok: Bool = await withCheckedContinuation { (done: CheckedContinuation<Bool, Never>) in
                    mac.send(.thread("chat-older"), text: "Merry Christmas", clientId: UUID().uuidString, name: "Bisi", number: number) {
                        if case .success = $0 { done.resume(returning: true) } else { done.resume(returning: false) }
                    }
                }
                stub.olderThread = nil
                return (ok, (before..<stub.sentBodies.count).map(body))
            }
            let byName = await sendOlder(foundBy: "Bisi", number: "+15550100077")
            check(byName.ok && byName.bodies.count == 1 && byName.bodies[0]["thread"] as? String == "chat-older",
                  "A text to an older conversation MUST find it by name and go to that exact chat once (got \(byName))")
            let byNumber = await sendOlder(foundBy: nil, number: "+15550100077")
            check(byNumber.ok && byNumber.bodies.count == 1 && byNumber.bodies[0]["to"] as? String == "+15550100077"
                    && byNumber.bodies[0]["thread"] == nil,
                  "A text to a conversation the Mac no longer has MUST go once to the confirmed number (got \(byNumber))")
            let neither = await sendOlder(foundBy: nil, number: nil)
            check(!neither.ok && neither.bodies.isEmpty,
                  "Without a confirmed number (a group) nothing MUST be sent (got \(neither))")
        }

        // 22c (Issue #3): Recipient precision + negative controls:
        // (i) 2/3-char prefix ("Jo") MUST NOT silently auto-pick "Jonathan Miller";
        // (ii) multi-number prose LLM reply ("None of the 300 contacts match, 0") MUST parse as nil (NEVER #300!);
        // (iii) phonetic STT typo ("Oluwatoby") MUST resolve "Oluwatobi Adeyemi" deterministically while unrelated "Zebediah" returns .notFound;
        // (iv) `Messages.beginNew` MUST resolve active 1-1 Mac thread "Tunde Bakare" instead of picking wrong Contact "Tanya Baker"!
        Recipients.testContactsOverride = [
            Recipients.TestContact(label: "Jonathan Miller", givenName: "Jonathan", familyName: "Miller", nickname: "", organization: "", handle: "+13125550101"),
            Recipients.TestContact(label: "Oluwatobi Adeyemi", givenName: "Oluwatobi", familyName: "Adeyemi", nickname: "", organization: "", handle: "+13125550102"),
            Recipients.TestContact(label: "Tanya Baker", givenName: "Tanya", familyName: "Baker", nickname: "", organization: "", handle: "+13125550103"),
            Recipients.TestContact(label: "Chloe Oak", givenName: "Chloe", familyName: "Oak", nickname: "", organization: "", handle: "+13125550104"),
        ]
        defer { Recipients.testContactsOverride = nil }

        check(Recipients.parsePickedIndex("None of the 300 contacts match 'Tunde', so 0", candidateCount: 300) == nil
              && Recipients.parsePickedIndex("None of the 25 contacts match.", candidateCount: 25) == nil
              && Recipients.parsePickedIndex("Between 1 and 2, neither fits: 0", candidateCount: 300) == nil
              && Recipients.parsePickedIndex("2", candidateCount: 3) == 1
              && Recipients.parsePickedIndex("2. Oluwatobi Adeyemi", candidateCount: 3) == 1,
              "Recipients.parsePickedIndex MUST reject multi-number and single-number prose / 0 and accept standalone 1..N")

        var joResult: Recipients.LookupResult?
        Recipients.resolveAll("Jo", seconds: 2) { joResult = $0 }
        await waitAsync(0.25)
        check(joResult == .notFound,
              "Negative control: short 2-char token 'Jo' MUST NOT silently auto-pick 'Jonathan Miller' (got \(String(describing: joResult)))")

        var phoneticResult: Recipients.LookupResult?
        Recipients.resolveAll("Oluwatoby", seconds: 2) { phoneticResult = $0 }
        await waitAsync(0.25)
        check(phoneticResult == .exact(Recipients.Match(label: "Oluwatobi Adeyemi", handle: "+13125550102", detail: "…0102")),
              "Phonetic STT spelling 'Oluwatoby' MUST resolve deterministically to 'Oluwatobi Adeyemi' (got \(String(describing: phoneticResult)))")

        var strangerResult: Recipients.LookupResult?
        Recipients.resolveAll("Zebediah", seconds: 2) { strangerResult = $0 }
        await waitAsync(0.25)
        check(strangerResult == .notFound,
              "Negative control: unmatched name 'Zebediah' MUST return .notFound, NEVER a random contact (got \(String(describing: strangerResult)))")

        var partialMultiWordResult: Recipients.LookupResult?
        Recipients.resolveAll("Chinedu Okafor", seconds: 2) { partialMultiWordResult = $0 }
        await waitAsync(0.25)
        check(partialMultiWordResult == .notFound,
              "Negative control: unmatched two-word name 'Chinedu Okafor' MUST NOT match 'Chloe Oak' on partial prefix (got \(String(describing: partialMultiWordResult)))")

        let sttContacts = Recipients.sttContextualContactNames()
        check(sttContacts.contains("Oluwatobi") && sttContacts.contains("Oluwatobi Adeyemi"),
              "Recipients.sttContextualContactNames MUST feed saved contact names to Apple STT contextualStrings (got \(sttContacts))")

        // `Messages.beginNew` with "Tunde Bakare" (in `macRows`, NOT in iPhone Contacts) MUST pick "Tunde Bakare", NEVER "Tanya Baker"!
        hLive.sdk.onEvenHubEvent?(EnterpriseHubEvent(
            namespace: EnterpriseG2SessionManager.namespace, serialNumber: harnessSerial,
            endpointID: hLive.leftID, side: "right", sessionGeneration: 1, attemptGeneration: 1,
            operation: 1, phase: "input", event: "click", failure: nil, heartbeatCount: hb,
            details: ["selectedItemIndex": UInt64(0), "pageSessionId": 1]
        ))
        hb += 1
        await waitAsync(0.08)
        hLive.brain.prompts.hearing("Tunde Bakare")
        await waitAsync(0.05)
        sendHub(hLive.sdk, leftID: hLive.leftID, event: "click", hb: &hb)
        await waitAsync(0.25)
        let tundeBodyQ = hLive.link.presenter.activeSpec?.textContainers.first(where: { $0.name == "conversation" })?.content ?? ""
        check(tundeBodyQ.contains("What should I say to Tunde Bakare?"),
              "Send New MUST resolve active Mac 1-1 correspondent 'Tunde Bakare' instead of wrong Contact 'Tanya Baker' (got '\(tundeBodyQ)')")

        // 22d: Negative controls for audit defects:
        // (i) Confirming Send New MUST emit only 1 rebuildPage (no double-rebuild flash of stale underlay before receipt);
        // (ii) A Reminders picture beside a notification card is whole or left out, never cut;
        // (iii) `G2FirmwareText.fitLinesUnwrapped` MUST leave fitting paragraphs unwrapped for LVGL (`diffPx == 0`).
        hLive.brain.prompts.hearing("Quick ping")
        await waitAsync(0.05)
        sendHub(hLive.sdk, leftID: hLive.leftID, event: "click", hb: &hb) // Stage 1 -> Stage 2
        await waitAsync(0.08)
        let beforeConfirmCmdIdx = hLive.sdk.commands.count
        sendHub(hLive.sdk, leftID: hLive.leftID, event: "click", hb: &hb) // Stage 2 Confirm -> Sending receipt!
        await waitAsync(0.06)
        let confirmRebuilds = hLive.sdk.commands[beforeConfirmCmdIdx...].filter { $0.name == "rebuildPage" || $0.name == "createPage" }.count
        check(confirmRebuilds == 1,
              "Negative control: confirming a message MUST emit exactly 1 rebuildPage (no stale underlay flash), got \(confirmRebuilds)")
        await waitAsync(0.30)

        hLive.link.send([
            "kind": "hud.list", "title": "REMINDERS", "items": ["Review"], "selectable": true, "requestId": "rem-22d",
            "reminderCard": ["late": 1, "today": 3, "tomorrow": 2, "later": 5, "title": "Review",
                             "dueUnixMs": Date().addingTimeInterval(1800).timeIntervalSince1970 * 1000],
        ])
        await waitAsync(0.10)
        let wholeCard = hLive.link.presenter.activeSpec?.imageContainers.first { $0.name == "rem-card" }?.bmp4Data
        check(wholeCard != nil, "22d precondition: the Reminders page shows its picture")
        Cards(link: hLive.link, defaults: UserDefaults(suiteName: "joat.22d.\(UUID().uuidString)")!)
            .post(source: "Slack", channel: "dm", summary: "Alex", body: "Running late", originId: "card-22d")
        await waitAsync(0.10)
        check(hLive.link.presenter.activeSpec?.textContainers.contains { $0.name == "note-body" } == true, "22d precondition: the card is up")
        let besideCard = hLive.link.presenter.activeSpec?.imageContainers.first { $0.name == "rem-card" }?.bmp4Data
        check(besideCard != nil && besideCard != wholeCard, "22d(ii): the card MUST show the rest of the picture dimmed")
        let cardPage = hLive.link.presenter.activeSpec
        let cardBox = cardPage?.textContainers.first { $0.name == "note-body" }
        let covered = (cardPage?.imageContainers ?? []).filter { p in
            guard let c = cardBox else { return true }
            return p.x < c.x + c.width && c.x < p.x + p.width && p.y < c.y + c.height && c.y < p.y + p.height
        }
        check(covered.isEmpty, "22d(iii): no picture MUST lie under the card (\(covered.map(\.name)))")

        let unwrappedConf = G2FirmwareText.fitLinesUnwrapped(
            "Delete all 14 archived quick notes from March 2026 permanently? This action cannot be undone from the glasses or the iPhone app, and all linked audio recordings will be removed.",
            maxWidth: 568,
            maxLines: 3
        )
        check(!unwrappedConf.contains("\n") && !unwrappedConf.hasSuffix("…"),
              "fitLinesUnwrapped MUST keep fitting 3-line confirmation prompt unwrapped for native LVGL layout")
    }

    // =========================================================================
    // TEST 23: Adversarial / Negative Hardware Regression Tests for R1 Ring Taps,
    //          8-px BMP4 Scanline Alignment,
    //          and Firmware-Font Overview Top-Left + Single-Rebuild Return
    // =========================================================================
    print("\n=== TEST 23: R1 Ring Tap Survival Across Held Prompts, 8-px BMP4 Alignment & Single-Rebuild Return ===")
    do {
        let h = await makeHarness(micMode: "on_demand")
        defer { h.cleanup() }
        var hb: UInt32 = 2300
        var observedUplinks: [(kind: String, payload: [String: Any])] = []
        let origOnUplink = h.link.onUplink
        h.link.onUplink = { kind, payload, raw in
            observedUplinks.append((kind: kind, payload: payload))
            origOnUplink?(kind, payload, raw)
        }

        func sendRing(_ evName: String, kind: String = "system", extra: [String: Any] = [:]) {
            var details: [String: Any] = ["kind": kind, "source": "ring", "exitReasonCode": UInt64(0)]
            for (k, v) in extra { details[k] = v }
            sendHub(h.sdk, leftID: h.leftID, event: evName, details: details, hb: &hb)
        }

        // 23a (Negative Test — R1 Ring tap on Overview + R1 Ring tap after leaked `hold: true` prompt transitions to `hud.list`!):
        // First verify R1 Ring `scrollDown` + R1 Ring `click` (`kind: "system", source: "ring"`, NO `selectedItemIndex`) on Overview:
        await listNotifications(h.link, 3)
        sendRing("scrollDown") // the ">" moves to the second notification
        await waitAsync(0.04)
        sendRing("click")      // and the tap opens the card there
        await waitAsync(0.05)
        let ringCard = h.link.presenter.activeSpec?.textContainers.first { $0.name == "note-body" }?.content ?? ""
        check(ringCard.contains("Sender 1: Text 1") && h.session.ringGestureCount >= 2,
              "R1 Ring scrollDown + click (sysEvent source='ring') on Overview MUST open the second notification (card=\(ringCard), ringCount=\(h.session.ringGestureCount))")
        sendRing("doubleClick")
        await waitAsync(0.1)

        // Now simulate the EXACT tap-swallowing trap from build 202612140644:
        // 1. Stage 1 `prompt.present` opens (`hold: true` recipient lookup).
        // 2. Wearer taps R1 Ring (`click`) -> emits `prompt-commit`.
        // 3. Brain transitions directly to `MESSAGES · PICK CONTACT` (`hud.list`) WITHOUT sending `prompt.cancel`!
        // 4. Wearer swipes down once and taps R1 Ring (`kind: "system", source: "ring"`, NO `selectedItemIndex`).
        //    Negative assertion: MUST NOT emit another `prompt-commit` (swallowed tap); MUST emit `capdata` for `MESSAGES · PICK CONTACT` index 1!
        h.link.send([
            "kind": "prompt.present",
            "promptId": "held-leak-1",
            "question": "Who should I text?",
            "connectionGeneration": "gen-ring",
            "ownerKind": "messages",
            "ownerId": "draft-ring-1",
            "field": "recipient",
        ])
        await waitAsync(0.05)
        sendRing("click") // commits Stage 1
        await waitAsync(0.04)
        // Brain pushes disambiguation list WITHOUT `prompt.cancel`:
        h.link.send([
            "kind": "hud.list",
            "title": "MESSAGES · PICK CONTACT",
            "items": ["Tunde Bakare · Mobile", "Tunde Okafor · Work"],
            "selectable": true,
            "requestId": "req-pick-ring",
            "hint": "tap: pick · 2x tap: back",
        ])
        await waitAsync(0.06)
        let beforeDisambigTap = observedUplinks.count
        sendRing("scrollDown") // moves activeListSelection 0 -> 1
        sendRing("click")      // R1 Ring sysEvent click (no selectedItemIndex!)
        await waitAsync(0.05)
        let postTapUplinks = Array(observedUplinks[beforeDisambigTap...])
        let swallowedByPrompt = postTapUplinks.contains {
            (($0.payload["event"] as? [String: Any])?["containerName"] as? String) == "prompt-commit"
        }
        let pickedContactRow1 = postTapUplinks.contains {
            guard let ev = $0.payload["event"] as? [String: Any] else { return false }
            return (ev["containerName"] as? String) == "capdata"
                && (ev["selectedIndex"] as? Int) == 1
        }
        check(!swallowedByPrompt && pickedContactRow1,
              "Negative control: R1 Ring tap on disambiguation list after `hold: true` prompt MUST select row 1 (`capdata`) and NEVER be swallowed by leaked `activePrompt` (swallowed=\(swallowedByPrompt), pickedRow1=\(pickedContactRow1))")

        // 23b (Negative Test — Shrunk list out-of-bounds clamp + stuck contextualMenuOverlayOpen recovery on R1 Ring tap):
        // Refresh the SAME list (`req-pick-ring`) down to 1 item while `activeListSelection` was 1, and verify R1 Ring `click` clamps to index 0!
        h.link.send([
            "kind": "hud.list",
            "title": "MESSAGES · PICK CONTACT",
            "items": ["Tunde Bakare · Mobile"],
            "selectable": true,
            "requestId": "req-pick-ring",
            "hint": "tap: pick · 2x tap: back",
        ])
        await waitAsync(0.05)
        // Also simulate firmware opening contextual menu (`longPress` -> `foregroundExit`) and dropping `foregroundEnter`:
        sendRing("longPress")
        sendHub(h.sdk, leftID: h.leftID, event: "foregroundExit", hb: &hb)
        let beforeClampedTap = observedUplinks.count
        sendRing("click")
        await waitAsync(0.05)
        let pickedClampedRow0 = observedUplinks[beforeClampedTap...].contains {
            guard let ev = $0.payload["event"] as? [String: Any] else { return false }
            return (ev["containerName"] as? String) == "capdata" && (ev["selectedIndex"] as? Int) == 0
        }
        check(pickedClampedRow0,
              "Negative control: R1 Ring sysEvent tap after list shrinks (2->1) and dropped foregroundEnter MUST clamp selection to 0 and fire `capdata`")

        // 23c (Negative Test — Returning to Overview via `2x tap` on R1 Ring MUST emit at most 1 `rebuildPage` and 0 `compressMode == 2` images):
        let beforeReturnCmd = h.sdk.commands.count
        sendRing("doubleClick") // MESSAGES · PICK CONTACT -> MESSAGES (or Home if uncached)
        await waitAsync(0.06)
        sendRing("doubleClick") // -> Home Overview!
        await waitAsync(0.10)
        let returnCmds = Array(h.sdk.commands[beforeReturnCmd...])
        let returnImages = returnCmds.filter { $0.name == "updateImage" }
        let anyMode2OnReturn = returnImages.contains { ($0.parameters["compressMode"] as? Int ?? 0) != 0 }
        let anyHomeTopOnReturn = returnImages.contains { ($0.parameters["containerName"] as? String) == "home-top" }
        check(!anyMode2OnReturn && !anyHomeTopOnReturn,
              "Negative control: returning to Overview via R1 Ring 2x tap MUST send 0 `compressMode != 0` images and 0 `home-top` images (anyMode2=\(anyMode2OnReturn), anyHomeTop=\(anyHomeTopOnReturn))")

        // 23e (Negative Test — Every rasterized BMP4 tile width MUST be an exact multiple of 8 pixels -> 0 scanline padding bytes -> 0 diagonal stride stripes!):
        let labels = ["JOAT", "MESSAGES", "MAIL", "REMINDERS", "NAVIGATION", "QUICKNOTES", "AGENT TERMINAL", "POMODORO", "NEWS"]
        var misalignedTiles: [String] = []
        for lbl in labels {
            for chips in [[], ["Focus 18m"], ["Focus 18m", "→ 0.4 mi"]] {
                for bat in [nil, 85, 12] {
                    let (l, r) = G2HudRasterizer.shared.renderHeaderSpine(clock: "12:59", label: lbl, activities: chips, micOpen: true, battery: bat, charging: false)
                    for (side, d) in [("L", l), ("R", r)] {
                        if let dim = G2BMP4Encoder.dimensions(of: d) {
                            if !dim.width.isMultiple(of: 8) || G2BMP4Encoder.rowStrideBytes(width: dim.width) * 2 != dim.width {
                                misalignedTiles.append("\(lbl)-\(side):\(dim.width)x\(dim.height)")
                            }
                        } else {
                            misalignedTiles.append("\(lbl)-\(side):invalid")
                        }
                    }
                }
            }
        }
        check(misalignedTiles.isEmpty,
              "Negative control: EVERY BMP4 tile width MUST be 8-px aligned (0 scanline padding bytes, 0 stride stripes), misaligned=\(misalignedTiles)")

        // 23f (Negative Test — Time-based async race: Navigation claiming the lens while MESSAGES is open MUST retire MESSAGES so delayed refreshMessages() emits 0 overwrites!):
        h.brain.capabilities.open("Messages", requestId: "req-msg-race", anchorMs: nil)
        await waitAsync(0.04)
        h.brain.navigation.onClaimedGlass?()
        let beforeDelayedRefresh = h.sdk.commands.count
        h.brain.capabilities.refreshMessages()
        await waitAsync(0.04)
        let overwroteNav = h.sdk.commands[beforeDelayedRefresh...].contains { $0.name == "rebuildPage" || $0.name == "createPage" }
        check(!overwroteNav,
              "Negative control: delayed refreshMessages() after Navigation claimed lens MUST emit 0 page overwrites (overwrote=\(overwroteNav))")
    }

    // =========================================================================
    // TEST 24: Negative & Adversarial Regression Suite for Cancelled / Retried
    //          Stage 1 Message Reply Continuation Bug (< 2s & > 6s Latency Cliff)
    // =========================================================================
    print("\n=== TEST 24: Cancelled / Retried Message Reply Utterance Isolation (<2s Reopen, Stage 2 Retry, Stage 1 'No' Tail, & >6s Latency Cliff) ===")
    do {
        UserDefaults.standard.removeObject(forKey: Messages.storeKey)
        defer { UserDefaults.standard.removeObject(forKey: Messages.storeKey) }

        let h = await makeHarness(micMode: "glasses")
        defer { h.cleanup() }
        var hb: UInt32 = 2400

        // Seed a 1-1 thread with Alex Rivera and open MESSAGES -> Row 1 ("Alex Rivera" conversation reader)
        h.brain.messages.arrivedFromMac(
            MacMessages.Incoming(
                id: 24001,
                thread: "chat-alex-24",
                label: "Alex Rivera",
                person: "Alex Rivera",
                group: false,
                replyable: true,
                text: "Let me know when you head out.",
                at: Date(),
                attachment: false
            ),
            quiet: true,
            done: {}
        )
        await waitAsync(0.06)
        sendHub(h.sdk, leftID: h.leftID, event: "menuItemClick", details: ["itemId": 101, "pageSessionId": 1], hb: &hb)
        await waitAsync(0.08)
        h.sdk.onEvenHubEvent?(EnterpriseHubEvent(
            namespace: EnterpriseG2SessionManager.namespace, serialNumber: harnessSerial,
            endpointID: h.leftID, side: "right", sessionGeneration: 1, attemptGeneration: 1,
            operation: 1, phase: "input", event: "click", failure: nil, heartbeatCount: hb,
            details: ["selectedItemIndex": UInt64(1), "pageSessionId": 1]
        ))
        hb += 1
        await waitAsync(0.08)

        func activeWearerText() -> String {
            h.link.presenter.activeSpec?.textContainers.first(where: { $0.name == "conversation" })?.content ?? ""
        }

        // 24a: Tap conversation -> Stage 1 opens (epoch1). Speak partial + clause 1, then cancel (`2x tap`) and
        //      IMMEDIATELY (< 2s, WITHOUT leaving Messages!) re-tap conversation to open Stage 1 again (epoch2).
        sendHub(h.sdk, leftID: h.leftID, event: "click", hb: &hb)
        await waitAsync(0.06)
        let epoch1 = h.brain.stt.currentUtteranceEpoch
        check(h.brain.prompts.active && epoch1 >= 2,
              "Precondition: Stage 1 Reply #1 active with monotonic utteranceEpoch >= 2 (got \(epoch1))")

        h.brain.handleTagged(Transcriber.TaggedEvent(
            event: .final("Hey I am", latencyMs: 40),
            mode: .ambientWakeAndPrompts,
            sessionGeneration: 1,
            usedSpeechTranscriber: false,
            utteranceEpoch: epoch1
        ))
        h.brain.handleTagged(Transcriber.TaggedEvent(
            event: .volatile("running five minutes"),
            mode: .ambientWakeAndPrompts,
            sessionGeneration: 1,
            usedSpeechTranscriber: false,
            utteranceEpoch: epoch1
        ))
        await waitAsync(0.18)
        check(activeWearerText().contains("Hey I am running five minutes"),
              "Precondition: Stage 1 Reply #1 displays spoken draft before cancel (got '\(activeWearerText())')")

        // Wearer stops / cancels (`2x tap: cancel`) -> closes JOAT reply box back to MESSAGES · CONVERSATION
        sendHub(h.sdk, leftID: h.leftID, event: "doubleClick", hb: &hb)
        await waitAsync(0.05)
        check(!h.brain.prompts.active, "2x tap MUST close Stage 1 Reply #1")

        // Immediately (50 ms later — NOT waiting >6 seconds and NOT leaving Messages!) re-click to reply again!
        sendHub(h.sdk, leftID: h.leftID, event: "click", hb: &hb)
        await waitAsync(0.05)
        let epoch2 = h.brain.stt.currentUtteranceEpoch
        check(h.brain.prompts.active && epoch2 > epoch1 && activeWearerText().contains("■ □") && !activeWearerText().contains("running five"),
              "Re-opening Stage 1 Reply <2s after cancel MUST advance utteranceEpoch (\(epoch1)->\(epoch2)) and start completely clean (wearer='\(activeWearerText())')")

        // Negative control: unfinalized DictationTranscriber continuation / delayed final from cancelled `epoch1`
        // MUST BE DROPPED DEAD AT THE DOOR and NEVER appear as a continuation on Reply #2!
        h.brain.handleTagged(Transcriber.TaggedEvent(
            event: .volatile("Hey I am running five minutes actually let's meet at four"),
            mode: .ambientWakeAndPrompts,
            sessionGeneration: 1,
            usedSpeechTranscriber: false,
            utteranceEpoch: epoch1
        ))
        h.brain.handleTagged(Transcriber.TaggedEvent(
            event: .final("Hey I am running five minutes", latencyMs: 30),
            mode: .ambientWakeAndPrompts,
            sessionGeneration: 1,
            usedSpeechTranscriber: false,
            utteranceEpoch: epoch1
        ))
        await waitAsync(0.05)
        check(!activeWearerText().contains("Hey I am") && !activeWearerText().contains("running five") && activeWearerText().contains("■ □"),
              "Negative control: stale pre-cancel speech from epoch1 MUST NEVER continue onto reopened Stage 1 Reply #2 (got '\(activeWearerText())')")

        // Fresh speech in `epoch2` MUST display ONLY the new sentence!
        h.brain.handleTagged(Transcriber.TaggedEvent(
            event: .volatile("Let's meet at four instead"),
            mode: .ambientWakeAndPrompts,
            sessionGeneration: 2,
            usedSpeechTranscriber: false,
            utteranceEpoch: epoch2
        ))
        await waitAsync(0.05)
        check(activeWearerText().contains("You: Let's meet at four instead") && !activeWearerText().contains("running five"),
              "Fresh post-reopen speech MUST show ONLY new words with zero continuation from cancelled draft (got '\(activeWearerText())')")

        // 24b: Tap to commit Stage 1 -> Stage 2 Review; late `epoch2` tail `.final("No")` MUST NOT auto-cancel Stage 2 ConfirmGate,
        //      and `2x tap: retry` on Stage 2 MUST advance to `epoch3` and wipe `"Let's meet at four instead"`!
        sendHub(h.sdk, leftID: h.leftID, event: "click", hb: &hb) // Stage 1 -> Stage 2 Review
        await waitAsync(0.06)
        check(h.link.presenter.modalActive && h.brain.confirm.hasPending, "Precondition: Stage 2 Review modal active")

        // Late finalization of Stage 1 utterance containing "No" from retired `epoch2`:
        h.brain.handleTagged(Transcriber.TaggedEvent(
            event: .final("No", latencyMs: 60),
            mode: .ambientWakeAndPrompts,
            sessionGeneration: 2,
            usedSpeechTranscriber: false,
            utteranceEpoch: epoch2
        ))
        await waitAsync(0.05)
        check(h.link.presenter.modalActive && h.brain.confirm.hasPending,
              "Negative control: retired Stage 1 STT tail 'No' (epoch2) MUST NOT auto-cancel Stage 2 ConfirmGate")

        // Now `2x tap: retry` on Stage 2 Review -> reopens Stage 1 (`epoch3`) cleanly!
        sendHub(h.sdk, leftID: h.leftID, event: "doubleClick", hb: &hb)
        await waitAsync(0.06)
        let epoch3 = h.brain.stt.currentUtteranceEpoch
        h.brain.handleTagged(Transcriber.TaggedEvent(
            event: .volatile("Let's meet at four instead see you then"),
            mode: .ambientWakeAndPrompts,
            sessionGeneration: 2,
            usedSpeechTranscriber: false,
            utteranceEpoch: epoch2
        ))
        await waitAsync(0.05)
        check(h.brain.prompts.active && epoch3 > epoch2 && !activeWearerText().contains("meet at four") && activeWearerText().contains("■ □"),
              "Negative control: Stage 2 `2x tap: retry` MUST advance utteranceEpoch (\(epoch2)->\(epoch3)) and reject previous attempt's continuation (got '\(activeWearerText())')")

        // 24c: > 5,000 ms (`7,200 ms`) stale speech latency cliff negative test!
        // Previously `Brain.swift:585` clamped `latencyMs > 5_000` to `0` (`spokeUntil = now`), defeating `Prompts.heard` pre-prompt fence for speech 6-9s old!
        h.brain.handleTagged(Transcriber.TaggedEvent(
            event: .final("Stale sentence spoken seven seconds before tapping reply", latencyMs: 7_200),
            mode: .ambientWakeAndPrompts,
            sessionGeneration: 3,
            usedSpeechTranscriber: false,
            utteranceEpoch: epoch3
        ))
        await waitAsync(0.05)
        check(!activeWearerText().contains("seven seconds") && activeWearerText().contains("■ □"),
              "Negative control: 7.2s-old finalized speech (`latencyMs: 7200 > 5000`) MUST preserve `spokeUntil = now - 7.2s < askedAt` and be rejected (got '\(activeWearerText())')")

        sendHub(h.sdk, leftID: h.leftID, event: "doubleClick", hb: &hb) // clean cancel
        await waitAsync(0.04)
    }

    // =========================================================================
    // TEST 25: BLE Dropout Root-Cause Regressions & Negative Controls
    //   25a. Stale per-temple phase deadlock on whole-pair .disconnected + SDK single-shot
    //        autoReconnect death (.failed("connectionFailed" / "businessAuthTimedOut"))
    //        + negative controls (auth signature rejection, explicit disconnect, toggle OFF)
    //   25b. Locked-iPhone / pocket background .waitingForForeground rescue via cached
    //        advertisements (left=nil, right=nil) + Bluetooth-reset negative control
    //   25c. "EvenHub failed: busy" ATT writeLedger drain grace window (>= 0.80s) & 7x .busy retry resilience
    //   25d. KeepAlive background-entry recovery after unclosed audio interruption (Siri / alarm / lock)
    // =========================================================================
    print("\n=== TEST 25: BLE Dropout Root-Cause Regressions & Negative Controls ===")
    do {
        let sn = "S200G2TEST0279"
        let sig = Data(repeating: 0x42, count: 64).base64EncodedString()
        let licJSON = Data("{\"format\":\"enterprise-sdk-license-v1\",\"app_id\":\"com.joat.brain\",\"licenses\":[{\"sn\":\"\(sn)\",\"signature\":\"\(sig)\"}]}".utf8)

        func makeDropoutSession(
            autoConnect: Bool = true,
            isForeground: @escaping () -> Bool
        ) -> (session: EnterpriseG2SessionManager, sdk: HostileEvenHubMockSDK, settings: JOATSettings, cleanup: () -> Void) {
            let suite = "joat.test.bledrop.\(UUID().uuidString)"
            let defs = UserDefaults(suiteName: suite)!
            let cfg = JOATSettings(defaults: defs)
            cfg.enterprise.autoConnectSavedPair = autoConnect
            cfg.enterprise.autoSyncTimeOnConnect = true
            let dir = FileManager.default.temporaryDirectory.appendingPathComponent("bledrop_\(UUID().uuidString)")
            try! FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            let store = EnterpriseLicenseStore(documentsDirectory: dir)
            _ = try! store.saveImportedLicense(jsonData: licJSON)
            let mock = HostileEvenHubMockSDK()
            let mgr = EnterpriseG2SessionManager(
                licenseStore: store,
                settings: cfg,
                sdkFactory: { _, _, _, onEv, onBiz, onHub, onOta in
                    mock.onEvent = onEv
                    mock.onBusinessEvent = onBiz
                    mock.onEvenHubEvent = onHub
                    mock.onOtaEvent = onOta
                    return mock
                },
                initialBluetoothState: .poweredOn,
                foregroundActiveProvider: isForeground
            )
            return (mgr, mock, cfg, {
                mgr.disconnect()
                defs.removePersistentDomain(forName: suite)
                try? FileManager.default.removeItem(at: dir)
            })
        }

        // --- 25a: Stale per-temple phase deadlock + host auto-reconnect after SDK single-shot .failed ---
        var fg25a = true
        let d25a = makeDropoutSession(autoConnect: true, isForeground: { fg25a })
        defer { d25a.cleanup() }
        let leftUUID = UUID()
        let rightUUID = UUID()
        d25a.settings.enterprise.upsertSavedPair(SavedG2EndpointRecord(
            serialNumber: sn,
            leftUUID: leftUUID.uuidString,
            rightUUID: rightUUID.uuidString,
            lastConnectedAt: Date()
        ))
        d25a.session.bootIfPossible()
        check(d25a.sdk.connectAttempts.count == 1, "25a precondition: initial connect fired (\(d25a.sdk.connectAttempts.count))")
        d25a.sdk.onEvent?(EnterpriseConnectionEvent(namespace: EnterpriseG2SessionManager.namespace, serialNumber: sn, side: .left, endpointID: leftUUID, sessionGeneration: 1, attemptGeneration: 1, phase: .ready, failure: nil))
        d25a.sdk.onEvent?(EnterpriseConnectionEvent(namespace: EnterpriseG2SessionManager.namespace, serialNumber: sn, side: .right, endpointID: rightUUID, sessionGeneration: 1, attemptGeneration: 2, phase: .ready, failure: nil))
        d25a.sdk.onEvent?(EnterpriseConnectionEvent(namespace: EnterpriseG2SessionManager.namespace, serialNumber: sn, side: nil, endpointID: nil, sessionGeneration: 1, attemptGeneration: nil, phase: .ready, failure: nil))
        check(d25a.session.isReady, "25a precondition: session reached whole-pair .ready")

        // Simulate SDK internal reconnect attempt (gen 2) where left is .ready, right is .enterpriseAuthorizing,
        // and then left drops -> EvenDevicesG2SDK.retireSession ONLY emits whole-pair (side: nil, phase: .disconnected)!
        d25a.sdk.onEvent?(EnterpriseConnectionEvent(namespace: EnterpriseG2SessionManager.namespace, serialNumber: sn, side: .left, endpointID: leftUUID, sessionGeneration: 2, attemptGeneration: 3, phase: .connecting, failure: nil))
        d25a.sdk.onEvent?(EnterpriseConnectionEvent(namespace: EnterpriseG2SessionManager.namespace, serialNumber: sn, side: .left, endpointID: leftUUID, sessionGeneration: 2, attemptGeneration: 3, phase: .ready, failure: nil))
        d25a.sdk.onEvent?(EnterpriseConnectionEvent(namespace: EnterpriseG2SessionManager.namespace, serialNumber: sn, side: .right, endpointID: rightUUID, sessionGeneration: 2, attemptGeneration: 4, phase: .enterpriseAuthorizing, failure: nil))
        d25a.sdk.onEvent?(EnterpriseConnectionEvent(namespace: EnterpriseG2SessionManager.namespace, serialNumber: sn, side: nil, endpointID: nil, sessionGeneration: 2, attemptGeneration: nil, phase: .disconnected, failure: nil))
        check(d25a.sdk.connectAttempts.count == 1 && d25a.session.isConnectInProgressOrRetrying && d25a.session.leftPhase == .disconnected && d25a.session.rightPhase == .disconnected,
              "25a: a dropped pair MUST reset both temples (L=\(d25a.session.leftPhase.rawValue), R=\(d25a.session.rightPhase.rawValue)) and be left to the SDK's own recovery (retrying=\(d25a.session.isConnectInProgressOrRetrying), attempts=\(d25a.sdk.connectAttempts.count))")

        // Now simulate EvenDevicesG2SDK's single-shot reconnect failing with .connectionFailed -> retireSession(reconnect: false)
        // (`EvenDevicesG2SDK.swift:581-595`: SDK permanently stops reconnecting after one failed attempt!).
        d25a.sdk.connectAttempts.removeAll()
        d25a.sdk.onEvent?(EnterpriseConnectionEvent(namespace: EnterpriseG2SessionManager.namespace, serialNumber: sn, side: .left, endpointID: leftUUID, sessionGeneration: 3, attemptGeneration: 5, phase: .connecting, failure: nil))
        d25a.sdk.onEvent?(EnterpriseConnectionEvent(namespace: EnterpriseG2SessionManager.namespace, serialNumber: sn, side: .left, endpointID: leftUUID, sessionGeneration: 3, attemptGeneration: 5, phase: .failed, failure: "connectionFailed"))
        d25a.sdk.onEvent?(EnterpriseConnectionEvent(namespace: EnterpriseG2SessionManager.namespace, serialNumber: sn, side: nil, endpointID: nil, sessionGeneration: 3, attemptGeneration: nil, phase: .disconnected, failure: nil))
        await waitAsync(2.1)
        check(d25a.sdk.connectAttempts.count >= 1,
              "25a: Host Auto-Reconnect Supervisor MUST automatically retry after SDK's single-shot autoReconnect fails with transient connectionFailed (attempts=\(d25a.sdk.connectAttempts.count))")

        // Complete the supervisor's recovery attempt -> verify session returns to .ready
        d25a.sdk.onEvent?(EnterpriseConnectionEvent(namespace: EnterpriseG2SessionManager.namespace, serialNumber: sn, side: .left, endpointID: leftUUID, sessionGeneration: 4, attemptGeneration: 6, phase: .ready, failure: nil))
        d25a.sdk.onEvent?(EnterpriseConnectionEvent(namespace: EnterpriseG2SessionManager.namespace, serialNumber: sn, side: .right, endpointID: rightUUID, sessionGeneration: 4, attemptGeneration: 7, phase: .ready, failure: nil))
        d25a.sdk.onEvent?(EnterpriseConnectionEvent(namespace: EnterpriseG2SessionManager.namespace, serialNumber: sn, side: nil, endpointID: nil, sessionGeneration: 4, attemptGeneration: nil, phase: .ready, failure: nil))
        check(d25a.session.isReady, "25a: Session MUST recover cleanly to .ready after transient BLE failure")

        // Negative control 25a-neg1: Permanent license signature rejection MUST NEVER auto-reconnect loop!
        d25a.sdk.connectAttempts.removeAll()
        d25a.sdk.onEvent?(EnterpriseConnectionEvent(namespace: EnterpriseG2SessionManager.namespace, serialNumber: sn, side: .left, endpointID: leftUUID, sessionGeneration: 5, attemptGeneration: 8, phase: .connecting, failure: nil))
        d25a.sdk.onEvent?(EnterpriseConnectionEvent(namespace: EnterpriseG2SessionManager.namespace, serialNumber: sn, side: .left, endpointID: leftUUID, sessionGeneration: 5, attemptGeneration: 8, phase: .failed, failure: "authorizationSignatureRejected"))
        d25a.sdk.onEvent?(EnterpriseConnectionEvent(namespace: EnterpriseG2SessionManager.namespace, serialNumber: sn, side: nil, endpointID: nil, sessionGeneration: 5, attemptGeneration: nil, phase: .disconnected, failure: nil))
        await waitAsync(2.0)
        check(d25a.sdk.connectAttempts.isEmpty,
              "Negative control 25a-neg1: Permanent authorizationSignatureRejected MUST NOT auto-reconnect loop (got \(d25a.sdk.connectAttempts.count))")

        // Negative control 25a-neg2: Explicit user disconnect() MUST NEVER auto-reconnect!
        d25a.session.connect(serialNumber: sn)
        d25a.sdk.onEvent?(EnterpriseConnectionEvent(namespace: EnterpriseG2SessionManager.namespace, serialNumber: sn, side: .left, endpointID: leftUUID, sessionGeneration: 6, attemptGeneration: 9, phase: .ready, failure: nil))
        d25a.sdk.onEvent?(EnterpriseConnectionEvent(namespace: EnterpriseG2SessionManager.namespace, serialNumber: sn, side: .right, endpointID: rightUUID, sessionGeneration: 6, attemptGeneration: 10, phase: .ready, failure: nil))
        d25a.sdk.onEvent?(EnterpriseConnectionEvent(namespace: EnterpriseG2SessionManager.namespace, serialNumber: sn, side: nil, endpointID: nil, sessionGeneration: 6, attemptGeneration: nil, phase: .ready, failure: nil))
        d25a.sdk.connectAttempts.removeAll()
        // Native retireSession emits a pair event before disconnect() returns.
        var disconnectNotifications = 0
        d25a.session.onPairDisconnected = { disconnectNotifications += 1 }
        d25a.sdk.onNativeDisconnect = { [weak sdk = d25a.sdk] in
            sdk?.onEvenHubEvent?(EnterpriseHubEvent(namespace: EnterpriseG2SessionManager.namespace,
                serialNumber: sn, endpointID: rightUUID, side: "right", sessionGeneration: 6,
                attemptGeneration: 10, operation: 11, phase: "failed", event: nil,
                failure: "disconnected", heartbeatCount: 2, details: ["pageSessionId": 11]))
            sdk?.onEvent?(EnterpriseConnectionEvent(namespace: EnterpriseG2SessionManager.namespace,
                serialNumber: sn, side: nil, endpointID: nil, sessionGeneration: 6,
                attemptGeneration: nil, phase: .disconnected, failure: nil))
        }
        d25a.session.disconnect()
        d25a.sdk.onNativeDisconnect = nil
        check(d25a.session.lastError == nil && d25a.session.heartbeatCount == 0,
              "25a: expected page retirement during Disconnect must not surface as an error")
        check(disconnectNotifications == 1 && d25a.session.checkLink(reason: "manual") == .idle,
              "25a: synchronous disconnect must notify once and leave no watchdog")
        d25a.session.notifyBluetoothState(.poweredOff)
        d25a.session.notifyBluetoothState(.poweredOn)
        d25a.session.handleAppDidBecomeActive()
        await waitAsync(2.0)
        check(d25a.sdk.connectAttempts.isEmpty,
              "Negative control 25a-neg2: Explicit user disconnect() MUST NOT auto-reconnect (got \(d25a.sdk.connectAttempts.count))")

        d25a.session.connect(serialNumber: sn)
        check(d25a.sdk.connectAttempts.count == 1, "25a: Connect restores intent after Disconnect")

        // --- 25b: Locked-iPhone / pocket background .waitingForForeground rescue ---
        var fg25b = true
        let d25b = makeDropoutSession(autoConnect: true, isForeground: { fg25b })
        defer { d25b.cleanup() }
        let l25b = UUID()
        let r25b = UUID()
        // SDK discovers both temples while foregrounded (populates EvenDevicesG2SDK.candidates[sn])
        d25b.session.startScan()
        d25b.sdk.onEvent?(EnterpriseConnectionEvent(namespace: EnterpriseG2SessionManager.namespace, serialNumber: sn, side: .left, endpointID: l25b, sessionGeneration: 0, attemptGeneration: nil, phase: .discovered, failure: nil))
        d25b.sdk.onEvent?(EnterpriseConnectionEvent(namespace: EnterpriseG2SessionManager.namespace, serialNumber: sn, side: .right, endpointID: r25b, sessionGeneration: 0, attemptGeneration: nil, phase: .discovered, failure: nil))
        d25b.session.connect(serialNumber: sn)
        d25b.sdk.onEvent?(EnterpriseConnectionEvent(namespace: EnterpriseG2SessionManager.namespace, serialNumber: sn, side: .left, endpointID: l25b, sessionGeneration: 1, attemptGeneration: 1, phase: .ready, failure: nil))
        d25b.sdk.onEvent?(EnterpriseConnectionEvent(namespace: EnterpriseG2SessionManager.namespace, serialNumber: sn, side: .right, endpointID: r25b, sessionGeneration: 1, attemptGeneration: 2, phase: .ready, failure: nil))
        d25b.sdk.onEvent?(EnterpriseConnectionEvent(namespace: EnterpriseG2SessionManager.namespace, serialNumber: sn, side: nil, endpointID: nil, sessionGeneration: 1, attemptGeneration: nil, phase: .ready, failure: nil))
        check(d25b.session.isReady && d25b.sdk.syncTimeCalls.count == 1, "25b precondition: initial foreground connect ready + synced clock once")

        // The phone is locked in a pocket and Bluetooth drops for a moment.
        fg25b = false
        d25b.sdk.connectAttempts.removeAll()
        d25b.sdk.onEvent?(EnterpriseConnectionEvent(namespace: EnterpriseG2SessionManager.namespace, serialNumber: sn, side: nil, endpointID: nil, sessionGeneration: 1, attemptGeneration: nil, phase: .disconnected, failure: nil))
        await waitAsync(0.05)
        check(d25b.sdk.connectAttempts.isEmpty, "25b: JOAT MUST NOT start its own connect while the SDK recovers the pair")
        // A second later the SDK tries by saved identifiers, which needs the app in front.
        d25b.sdk.onEvent?(EnterpriseConnectionEvent(namespace: EnterpriseG2SessionManager.namespace, serialNumber: sn, side: nil, endpointID: nil, sessionGeneration: 1, attemptGeneration: nil, phase: .waitingForForeground, failure: nil))
        await waitAsync(0.4)
        let bgAttempt = d25b.sdk.connectAttempts.first
        check(d25b.sdk.connectAttempts.count == 1 && bgAttempt?.left == nil && bgAttempt?.right == nil,
              "25b: with both temples discovered, a locked phone MUST reconnect through connectG2(serialNumber:) (attempts=\(d25b.sdk.connectAttempts))")

        // Complete background reconnect while phone is STILL locked (`fg25b == false`) -> skips redundant <30m syncTime!
        d25b.sdk.onEvent?(EnterpriseConnectionEvent(namespace: EnterpriseG2SessionManager.namespace, serialNumber: sn, side: .left, endpointID: l25b, sessionGeneration: 2, attemptGeneration: 3, phase: .ready, failure: nil))
        d25b.sdk.onEvent?(EnterpriseConnectionEvent(namespace: EnterpriseG2SessionManager.namespace, serialNumber: sn, side: .right, endpointID: r25b, sessionGeneration: 2, attemptGeneration: 4, phase: .ready, failure: nil))
        d25b.sdk.onEvent?(EnterpriseConnectionEvent(namespace: EnterpriseG2SessionManager.namespace, serialNumber: sn, side: nil, endpointID: nil, sessionGeneration: 2, attemptGeneration: nil, phase: .ready, failure: nil))
        check(d25b.session.isReady && d25b.sdk.syncTimeCalls.count == 1,
              "25b: Background reconnect MUST reach isReady while phone stays locked and skip redundant <30m syncTime BLE round-trip (ready=\(d25b.session.isReady), syncs=\(d25b.sdk.syncTimeCalls.count))")

        // Negative control 25b-neg: Bluetooth power reset while locked wipes EvenDevicesG2SDK.candidates ->
        // MUST NOT call connectG2(nil, nil) in background (would fail .deviceNotSeen); MUST reconnect on foreground!
        d25b.session.notifyBluetoothState(.poweredOff)
        d25b.sdk.onEvent?(EnterpriseConnectionEvent(namespace: EnterpriseG2SessionManager.namespace, serialNumber: sn, side: nil, endpointID: nil, sessionGeneration: 2, attemptGeneration: nil, phase: .disconnected, failure: nil))
        d25b.session.notifyBluetoothState(.poweredOn)
        d25b.sdk.onEvent?(EnterpriseConnectionEvent(namespace: EnterpriseG2SessionManager.namespace, serialNumber: sn, side: nil, endpointID: nil, sessionGeneration: 2, attemptGeneration: nil, phase: .waitingForForeground, failure: nil))
        d25b.sdk.connectAttempts.removeAll()
        await waitAsync(1.5)
        check(d25b.sdk.connectAttempts.isEmpty,
              "Negative control 25b-neg: After Bluetooth reset clears SDK candidates, background .waitingForForeground MUST NOT spam connectG2(nil, nil) (got \(d25b.sdk.connectAttempts.count))")
        fg25b = true
        d25b.session.handleAppDidBecomeActive()
        check(d25b.sdk.connectAttempts.isEmpty && d25b.session.isConnectInProgressOrRetrying,
              "25b-neg recovery: back in front, the SDK continues the call it holds and JOAT MUST NOT send another (got \(d25b.sdk.connectAttempts.count))")

        // --- 25b2: automatic connecting switched off: "Explicit disconnect cancels recovery intent." ---
        let d25off = makeDropoutSession(autoConnect: false, isForeground: { true })
        defer { d25off.cleanup() }
        d25off.session.bootIfPossible()
        d25off.sdk.onEvent?(EnterpriseConnectionEvent(namespace: EnterpriseG2SessionManager.namespace, serialNumber: sn, side: nil, endpointID: nil, sessionGeneration: 1, attemptGeneration: nil, phase: .ready, failure: nil))
        let disconnectsBefore = d25off.sdk.disconnectCalls
        d25off.sdk.onEvent?(EnterpriseConnectionEvent(namespace: EnterpriseG2SessionManager.namespace, serialNumber: sn, side: nil, endpointID: nil, sessionGeneration: 1, attemptGeneration: nil, phase: .disconnected, failure: nil))
        await waitAsync(1.4)
        check(d25off.sdk.disconnectCalls == disconnectsBefore + 1 && d25off.sdk.connectAttempts.isEmpty && !d25off.session.isConnectInProgressOrRetrying,
              "25b2: with automatic connecting off a drop MUST cancel the SDK's recovery and stay disconnected (cancels=\(d25off.sdk.disconnectCalls - disconnectsBefore), attempts=\(d25off.sdk.connectAttempts.count))")

        // --- 25b3: pairing instructions are for glasses that have never connected, not for ones put back on ---
        let dNew = makeDropoutSession(autoConnect: true, isForeground: { true })
        defer { dNew.cleanup() }
        // Another pair is already saved: what matters is this pair.
        dNew.settings.enterprise.upsertSavedPair(SavedG2EndpointRecord(serialNumber: "S200G2OTHER999", leftUUID: UUID().uuidString, rightUUID: UUID().uuidString, lastConnectedAt: Date()))
        dNew.session.connect(serialNumber: sn)
        check(dNew.session.isFirstPairing, "25b3: glasses that have never connected MUST get the pairing instructions")
        for side in [EnterpriseTempleSide.left, .right] {
            dNew.sdk.onEvent?(EnterpriseConnectionEvent(namespace: EnterpriseG2SessionManager.namespace, serialNumber: sn, side: side, endpointID: UUID(), sessionGeneration: 1, attemptGeneration: 1, phase: .ready, failure: nil))
        }
        dNew.sdk.onEvent?(EnterpriseConnectionEvent(namespace: EnterpriseG2SessionManager.namespace, serialNumber: sn, side: nil, endpointID: nil, sessionGeneration: 1, attemptGeneration: nil, phase: .ready, failure: nil))
        check(!dNew.session.isFirstPairing, "25b3: connected glasses need no pairing instructions")
        dNew.sdk.onEvent?(EnterpriseConnectionEvent(namespace: EnterpriseG2SessionManager.namespace, serialNumber: sn, side: nil, endpointID: nil, sessionGeneration: 1, attemptGeneration: nil, phase: .disconnected, failure: nil))
        check(dNew.session.isConnectInProgressOrRetrying && !dNew.session.isFirstPairing,
              "25b3: paired glasses that drop or are put back on MUST reconnect without pairing instructions")

        // --- 25c: "EvenHub failed: busy" ATT writeLedger drain grace window (>= 0.80s) & 7x .busy resilience ---
        let hBusy = await makeHarness(micMode: "glasses")
        defer { hBusy.cleanup() }
        hBusy.sdk.commands.removeAll()
        hBusy.sdk.hasActivePage = false
        hBusy.sdk.activeContainers.removeAll()
        hBusy.sdk.onEvenHubEvent?(EnterpriseHubEvent(
            namespace: EnterpriseG2SessionManager.namespace,
            serialNumber: harnessSerial,
            endpointID: hBusy.leftID,
            side: "right",
            sessionGeneration: 1,
            attemptGeneration: 1,
            operation: 1,
            phase: "failed",
            event: nil,
            failure: "busy",
            heartbeatCount: 3,
            details: ["pageSessionId": 1]
        ))
        // At 0.35s, ATT writeLedger is still draining -> recovery MUST NOT have fired createPage yet!
        await waitAsync(0.35)
        let prematureCreates = hBusy.sdk.commands.filter { $0.name == "createPage" }.count
        check(prematureCreates == 0,
              "25c: 'EvenHub failed: busy' MUST wait for ATT writeLedger drain (>= 0.80s), NOT hammer createPage at 0.25s (prematureCreates=\(prematureCreates))")
        await waitAsync(0.75)
        let recoveredCreates = hBusy.sdk.commands.filter { $0.name == "createPage" }.count
        check(recoveredCreates == 1,
              "25c: 'EvenHub failed: busy' MUST cleanly remount createPage after ATT drain window (recoveredCreates=\(recoveredCreates))")

        // --- 25d: KeepAlive background-entry recovery after unclosed audio interruption ---
        let ka = KeepAlive()
        ka.start()
        defer { ka.stop() }
        check(ka.active, "25d precondition: KeepAlive active on start")
        NotificationCenter.default.post(
            name: AVAudioSession.interruptionNotification,
            object: AVAudioSession.sharedInstance(),
            userInfo: [AVAudioSessionInterruptionTypeKey: AVAudioSession.InterruptionType.began.rawValue]
        )
        await waitAsync(0.05)
        check(!ka.active && ka.mode == "interrupted", "25d precondition: interruption .began marked KeepAlive inactive")
        // iOS locks / backgrounds without posting .ended -> KeepAlive MUST self-heal on didEnterBackground (NOT wait 15s!)
        NotificationCenter.default.post(name: UIApplication.didEnterBackgroundNotification, object: nil)
        await waitAsync(0.15)
        check(ka.active && ka.mode == "silence",
              "25d: KeepAlive MUST immediately rebuild silence playback on UIApplication.didEnterBackgroundNotification instead of letting iOS suspend the app during a 15s watchdog gap (active=\(ka.active), mode=\(ka.mode))")

        // --- 25e: Cold-launch preConnectDiscoveryTimeout warm-up (stopScan BEFORE connectG2) + silent-temple fallback ---
        do {
            let suiteE = "joat.test.preconnect.\(UUID().uuidString)"
            let defsE = UserDefaults(suiteName: suiteE)!
            let cfgE = JOATSettings(defaults: defsE)
            cfgE.enterprise.autoConnectSavedPair = true
            let dirE = FileManager.default.temporaryDirectory.appendingPathComponent("preconn_\(UUID().uuidString)")
            try! FileManager.default.createDirectory(at: dirE, withIntermediateDirectories: true)
            let storeE = EnterpriseLicenseStore(documentsDirectory: dirE)
            _ = try! storeE.saveImportedLicense(jsonData: licJSON)
            let sdkE = HostileEvenHubMockSDK()
            var fgE = true
            let mgrE = EnterpriseG2SessionManager(
                licenseStore: storeE,
                settings: cfgE,
                sdkFactory: { _, _, _, onEv, onBiz, onHub, onOta in
                    sdkE.onEvent = onEv; sdkE.onBusinessEvent = onBiz; sdkE.onEvenHubEvent = onHub; sdkE.onOtaEvent = onOta
                    return sdkE
                },
                initialBluetoothState: .poweredOn,
                foregroundActiveProvider: { fgE },
                preConnectDiscoveryTimeout: 0.25
            )
            defer {
                mgrE.disconnect()
                defsE.removePersistentDomain(forName: suiteE)
                try? FileManager.default.removeItem(at: dirE)
            }
            let savedL = UUID()
            let savedR = UUID()
            cfgE.enterprise.upsertSavedPair(SavedG2EndpointRecord(
                serialNumber: sn, leftUUID: savedL.uuidString, rightUUID: savedR.uuidString, lastConnectedAt: Date()
            ))
            mgrE.bootIfPossible()
            check(sdkE.isScanningNow && sdkE.connectAttempts.isEmpty,
                  "25e: Cold launch with preConnectDiscoveryTimeout>0 MUST start brief discovery scan before connectG2")
            // There is no native session yet, so no disconnected callback on reset.
            mgrE.notifyBluetoothState(.resetting)
            check(!mgrE.isConnectInProgressOrRetrying, "25e: reset cancels the provisional connecting state")
            mgrE.notifyBluetoothState(.poweredOn)
            check(mgrE.isConnectInProgressOrRetrying && sdkE.connectAttempts.isEmpty,
                  "25e: power restoration must start fresh discovery")
            // Both temples advertise within 60ms -> MUST stopScan() BEFORE connectG2(sn, nil, nil) and cache for pocket rescue!
            await waitAsync(0.05)
            sdkE.onEvent?(EnterpriseConnectionEvent(namespace: EnterpriseG2SessionManager.namespace, serialNumber: sn, side: .left, endpointID: savedL, sessionGeneration: 0, attemptGeneration: nil, phase: .discovered, failure: nil))
            sdkE.onEvent?(EnterpriseConnectionEvent(namespace: EnterpriseG2SessionManager.namespace, serialNumber: sn, side: .right, endpointID: savedR, sessionGeneration: 0, attemptGeneration: nil, phase: .discovered, failure: nil))
            check(!sdkE.isScanningNow && !sdkE.connectOccurredWhileScanning && sdkE.connectAttempts.count == 1 && sdkE.connectAttempts.first?.left == nil && sdkE.connectAttempts.first?.right == nil && mgrE.sdkHasCachedPeripherals(for: sn),
                  "25e: Discovering both temples MUST stopScan() BEFORE connectG2(nil, nil) and cache peripherals for background pocket rescue (scanning=\(sdkE.isScanningNow), overlapped=\(sdkE.connectOccurredWhileScanning), attempts=\(sdkE.connectAttempts))")

            mgrE.connect(serialNumber: sn)
            await waitAsync(0.3)
            check(sdkE.connectAttempts.count == 1 && sdkE.disconnectCalls == 0,
                  "25e: neither a duplicate connect nor an old scan deadline may disturb the handshake")
            // Fallback test: when one temple is silent (does not advertise), timeout falls back cleanly to saved UUIDs!
            let sdkSilent = HostileEvenHubMockSDK()
            let mgrSilent = EnterpriseG2SessionManager(
                licenseStore: storeE,
                settings: cfgE,
                sdkFactory: { _, _, _, onEv, onBiz, onHub, onOta in
                    sdkSilent.onEvent = onEv; sdkSilent.onBusinessEvent = onBiz; sdkSilent.onEvenHubEvent = onHub; sdkSilent.onOtaEvent = onOta
                    return sdkSilent
                },
                initialBluetoothState: .poweredOn,
                foregroundActiveProvider: { true },
                preConnectDiscoveryTimeout: 0.14
            )
            defer { mgrSilent.disconnect() }
            mgrSilent.connectSavedPair(SavedG2EndpointRecord(
                serialNumber: sn, leftUUID: savedL.uuidString, rightUUID: savedR.uuidString, lastConnectedAt: Date()
            ))
            await waitAsync(0.24)
            check(!sdkSilent.isScanningNow && !sdkSilent.connectOccurredWhileScanning && sdkSilent.connectAttempts.count == 1 && sdkSilent.connectAttempts.first?.left == savedL && sdkSilent.connectAttempts.first?.right == savedR,
                  "25e fallback: Silent temple past preConnectDiscoveryTimeout MUST stopScan() and fall back to saved UUIDs (attempts=\(sdkSilent.connectAttempts))")
        }

        // --- 25f: the header clock changes in place; timeoutPageEnter/Exit are diagnostics and send nothing ---
        do {
            let hSleep = await makeHarness(micMode: "glasses")
            defer { hSleep.cleanup() }
            var fakeNow = Date(timeIntervalSince1970: 1_765_800_000) // exact minute T0
            hSleep.link.clockNowProviderForTesting = { fakeNow }
            hSleep.link.send(["kind": "hud.rebuild"])
            await waitAsync(0.15)
            for event in [nil, "timeoutPageEnter", "timeoutPageExit"] as [String?] {
                if let event {
                    let quiet = hSleep.sdk.commands.count
                    hSleep.sdk.onEvenHubEvent?(EnterpriseHubEvent(
                        namespace: EnterpriseG2SessionManager.namespace, serialNumber: harnessSerial, endpointID: hSleep.leftID,
                        side: "right", sessionGeneration: 1, attemptGeneration: 1, operation: 2,
                        phase: "input", event: event, failure: nil, heartbeatCount: 4,
                        details: ["value": 1, "pageSessionId": 1]
                    ))
                    await waitAsync(0.30)
                    check(hSleep.sdk.commands.count == quiet, "25f: \(event) on a live page MUST send nothing")
                }
                let start = hSleep.sdk.commands.count
                fakeNow = fakeNow.addingTimeInterval(60)
                hSleep.link.runSpineClockMinuteTick()
                await waitAsync(0.25)
                let minute = hSleep.sdk.commands.dropFirst(start)
                check(minute.contains { ($0.parameters["containerName"] as? String) == "time" }
                      && minute.allSatisfy { $0.name == "updateText" },
                      "25f: a minute tick MUST change the time in place (after \(event ?? "start"), sent=\(minute.map(\.name)))")
            }
        }

        // --- 25g: KeepAlive transient CallKit/Siri interruption-end failure fast retry (< 1.0s, NOT 15s!) ---
        do {
            let kaRetry = KeepAlive()
            var startCalls = 0
            var failNextStarts = 0
            kaRetry.silenceStarterOverrideForTesting = {
                startCalls += 1
                if failNextStarts > 0 {
                    failNextStarts -= 1
                    return false
                }
                return true
            }
            kaRetry.start()
            defer { kaRetry.stop() }
            check(kaRetry.active && startCalls == 1, "25g precondition: KeepAlive started")
            // Simulate phone call interruption where synchronous `.ended` (0ms) fails once due to CallKit teardown (`cannotInterruptOthers`)
            NotificationCenter.default.post(
                name: AVAudioSession.interruptionNotification,
                object: AVAudioSession.sharedInstance(),
                userInfo: [AVAudioSessionInterruptionTypeKey: AVAudioSession.InterruptionType.began.rawValue]
            )
            failNextStarts = 1
            NotificationCenter.default.post(
                name: AVAudioSession.interruptionNotification,
                object: AVAudioSession.sharedInstance(),
                userInfo: [AVAudioSessionInterruptionTypeKey: AVAudioSession.InterruptionType.ended.rawValue]
            )
            check(!kaRetry.active, "25g precondition: synchronous 0ms .ended failed first activation while CallKit tearing down")
            await waitAsync(0.55)
            check(kaRetry.active && kaRetry.mode == "silence" && startCalls == 3,
                  "25g: KeepAlive MUST recover via 0.35s staged fast retry after transient post-call setActive failure instead of waiting 15s and letting iOS suspend BLE heartbeats (active=\(kaRetry.active), calls=\(startCalls))")
        }

        // --- 25h: Non-blocking off-main phoneMic lifecycle + KeepAlive rollback on failed phone-mic start ---
        do {
            let hPm = await makeHarness(micMode: "on_demand")
            defer { hPm.cleanup() }
            var events: [Bool] = []
            hPm.link.onPhoneMicStateChanged = { events.append($0) }
            let t0 = CFAbsoluteTimeGetCurrent()
            hPm.link.send(["kind": "policy.set", "micMode": "phone"])
            hPm.link.send(["kind": "policy.set", "micMode": "on_demand"])
            let mainMs = (CFAbsoluteTimeGetCurrent() - t0) * 1000.0
            check(events == [true, false] && mainMs < 50.0,
                  "25h: Phone-mic start/stop MUST never block @MainActor BLE heartbeats and MUST emit balanced [true, false] KeepAlive transitions (events=\(events), mainMs=\(Int(mainMs.rounded()))ms)")

            // Negative/failure control: when phone-mic bring-up fails (e.g. output-only CarPlay/HFP refusal),
            // EnterpriseGlassesLink MUST roll back and emit false so KeepAlive resumes background silence!
            events.removeAll()
            var micReports: [Bool] = []
            hPm.link.onUplink = { kind, payload, _ in
                if kind == "device", let open = payload["micOpen"] as? Bool { micReports.append(open) }
            }
            hPm.link.phoneMicStarterOverrideForTesting = { false }
            hPm.link.send(["kind": "policy.set", "micMode": "phone"])
            check(events == [true, false],
                  "25h negative control: failed phone-mic start MUST immediately emit onPhoneMicStateChanged(false) so KeepAlive resumes background BLE silence (events=\(events))")
            check(micReports == [false] && !hPm.link.micIsCurrentlyOpen,
                  "25h: failed start must never advertise a working phone mic")
            hPm.link.phoneMicStarterOverrideForTesting = { true }
            hPm.link.send(["kind": "policy.set", "micMode": "phone"])
            check(micReports.last == true && hPm.link.micIsCurrentlyOpen,
                  "25h: a successful phone mic retry reports the running engine")
            hPm.link.phoneMicStarterOverrideForTesting = nil
            hPm.link.send(["kind": "policy.set", "micMode": "on_demand"])
        }
    }

    print("\n=== TEST 26: Dec 15 Physical-Hardware Regression Reproductions (Bugs 1-4) ===")
    do {
        // --- 26a (Bug 4): `Connection State: failed` in green + `G2 pair: busy` during `readySyncInFlight` / duplicate connect ---
        do {
            let tmpDir = FileManager.default.temporaryDirectory.appendingPathComponent("joat-26a-\(UUID().uuidString)", isDirectory: true)
            try? FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: tmpDir) }
            let sig64 = Data(repeating: 0xAB, count: 64).base64EncodedString()
            let lic = "{\"format\":\"enterprise-sdk-license-v1\",\"app_id\":\"com.joat.brain\",\"licenses\":[{\"sn\":\"G2SN0012345678\",\"signature\":\"\(sig64)\"}]}".data(using: .utf8)!
            let store = EnterpriseLicenseStore(documentsDirectory: tmpDir, bundle: .main)
            _ = try? store.saveImportedLicense(jsonData: lic)

            let suiteName = "com.joat.test.26a.\(UUID().uuidString)"
            let defs = UserDefaults(suiteName: suiteName)!
            defer { defs.removePersistentDomain(forName: suiteName) }
            let localSettings = JOATSettings(defaults: defs)
            localSettings.enterprise.autoConnectSavedPair = true
            localSettings.enterprise.autoSyncTimeOnConnect = true
            let leftID = UUID(), rightID = UUID()
            localSettings.enterprise.upsertSavedPair(SavedG2EndpointRecord(
                serialNumber: "G2SN0012345678",
                leftUUID: leftID.uuidString,
                rightUUID: rightID.uuidString,
                lastConnectedAt: Date()
            ))

            let sdk = HostileEvenHubMockSDK()
            sdk.asyncSyncTimeDelayMs = 150
            sdk.enforceBusyOnActiveSession = true
            let session = EnterpriseG2SessionManager(
                licenseStore: store,
                settings: localSettings,
                sdkFactory: { _, _, _, onEv, onBiz, onHub, onOta in
                    sdk.onEvent = onEv
                    sdk.onBusinessEvent = onBiz
                    sdk.onEvenHubEvent = onHub
                    sdk.onOtaEvent = onOta
                    return sdk
                },
                initialBluetoothState: .poweredOn,
                foregroundActiveProvider: { true },
                preConnectDiscoveryTimeout: 0
            )
            defer { session.disconnect() }
            session.bootIfPossible()
            let connectsAtBoot = sdk.connectAttempts.count

            // Native SDK authenticates both temples and emits whole-pair .ready; syncTime now runs for 150ms (`readySyncInFlight == true`)
            sdk.hasLiveNativeSession = true
            for (side, ep): (EnterpriseTempleSide?, UUID?) in [(.left, leftID), (.right, rightID), (nil, nil)] {
                sdk.onEvent?(EnterpriseConnectionEvent(
                    namespace: EnterpriseG2SessionManager.namespace,
                    serialNumber: "G2SN0012345678",
                    side: side,
                    endpointID: ep,
                    sessionGeneration: 1,
                    attemptGeneration: 1,
                    phase: .ready,
                    failure: nil
                ))
            }
            // While `readySyncInFlight == true` (`!session.isReady`), app returns to foreground AND user taps Reconnect on Remembered G2 Pairs:
            session.handleAppDidBecomeActive()
            session.connectSavedPair(localSettings.enterprise.allSavedPairs[0])
            // Also simulate a stray native `.busy` rejection arriving directly from EvenDevicesG2SDK (`main.dart:220-228` / `enterprise-ios-sdk.md:160-165`):
            sdk.onEvent?(EnterpriseConnectionEvent(
                namespace: EnterpriseG2SessionManager.namespace,
                serialNumber: "G2SN0012345678",
                side: nil,
                endpointID: nil,
                sessionGeneration: 1,
                attemptGeneration: nil,
                phase: .failed,
                failure: "busy"
            ))
            await waitAsync(0.22)

            check(sdk.connectAttempts.count == connectsAtBoot,
                  "26a: handleAppDidBecomeActive / connectSavedPair MUST NOT call connectG2 when pair is already authenticated or syncing clock (connects=\(sdk.connectAttempts.count), expected=\(connectsAtBoot))")
            check(session.isReady && session.overallPhase == .ready && session.lastError == nil,
                  "26a: Active pair MUST NEVER show `Connection State: failed` or `G2 pair: busy` after a competing connect / .busy rejection (isReady=\(session.isReady), phase=\(session.overallPhase.rawValue), err=\(String(describing: session.lastError)))")
        }

        // --- 26b (Bug 3): First power-on microphones muted even though settings say `Always on` (`glasses`) ---
        do {
            let tmpDir = FileManager.default.temporaryDirectory.appendingPathComponent("joat-26b-\(UUID().uuidString)", isDirectory: true)
            try? FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: tmpDir) }
            let sig64 = Data(repeating: 0xAB, count: 64).base64EncodedString()
            let lic = "{\"format\":\"enterprise-sdk-license-v1\",\"app_id\":\"com.joat.brain\",\"licenses\":[{\"sn\":\"G2SN0012345678\",\"signature\":\"\(sig64)\"}]}".data(using: .utf8)!
            let store = EnterpriseLicenseStore(documentsDirectory: tmpDir, bundle: .main)
            _ = try? store.saveImportedLicense(jsonData: lic)

            let prevMic = JOATSettings.shared.mic.mode
            JOATSettings.shared.mic.mode = .glasses // "Always On (Glasses Mic)"
            defer { JOATSettings.shared.mic.mode = prevMic }

            let sdk = HostileEvenHubMockSDK()
            // Simulate cold-power-on:
            // (i) the mic picture (`containerId: 18`) takes several seconds / is held while uploading over BLE;
            // (ii) `6450/6402` `streamTX.isNotifying` takes 10 `.notReady` retries (~2.2s, exceeding old 8-retry cap!) before succeeding.
            sdk.holdNextImageContainerId = 18
            sdk.failNextAudioEnableNotReadyCount = 10
            sdk.asyncCommandDelayMs = 5 // The real SDK never completes a command inside the call.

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
            let link = EnterpriseGlassesLink(session: session)
            defer { session.disconnect() }
            session.bootIfPossible()

            let leftID = UUID(), rightID = UUID()
            for (side, ep): (EnterpriseTempleSide?, UUID?) in [(.left, leftID), (.right, rightID), (nil, nil)] {
                sdk.onEvent?(EnterpriseConnectionEvent(
                    namespace: EnterpriseG2SessionManager.namespace,
                    serialNumber: "G2SN0012345678",
                    side: side,
                    endpointID: ep,
                    sessionGeneration: 1,
                    attemptGeneration: 1,
                    phase: .ready,
                    failure: nil
                ))
            }
            // Immediately after createPage before 6402 CCCD finishes (`failNextAudioEnableNotReadyCount == 10`),
            // `link.micIsCurrentlyOpen` MUST NOT falsely report `true` while `scheduler.audioEnabled == false`!
            await waitAsync(0.08)
            let liedBeforeAck = link.micIsCurrentlyOpen && !session.scheduler.audioEnabled
            check(!liedBeforeAck,
                  "26b(i): EnterpriseGlassesLink MUST NOT claim micIsCurrentlyOpen=true before firmware ACKs audioControl(enabled: true) (micOpen=\(link.micIsCurrentlyOpen), audioEnabled=\(session.scheduler.audioEnabled))")

            // Release held image after 0.1s and allow 10 `.notReady` cold-boot retries to complete:
            let audioAttemptedWhileImagePending = sdk.commands.contains { $0.name == "audioControl" && ($0.parameters["enabled"] as? Bool) == true }
            check(!audioAttemptedWhileImagePending,
                  "26b(ii): audioControl(enabled: true) MUST wait until the initial Home picture is on the glasses; on Dec 22 hardware every picture started under the 4-mic stream timed out and retired the page (cmds=\(sdk.commands.map(\.name)))")

            sdk.heldImageCompletion?()
            sdk.heldImageCompletion = nil
            await waitAsync(2.8)
            check(session.scheduler.audioEnabled && sdk.simulatedAudioStreaming && link.micIsCurrentlyOpen,
                  "26b(iii): First power-on under Always-On MUST survive >10 cold-boot 6450/6402 `.notReady` retries and unmute all 4 glasses mics (audioEnabled=\(session.scheduler.audioEnabled), streaming=\(sdk.simulatedAudioStreaming), linkMic=\(link.micIsCurrentlyOpen))")
        }

        // --- 26c (Bug 2): Background crash during Safari Voice Dictation (`routeChangeNotification` during active `.began` interruption + off-main speaker query) ---
        do {
            let ka = KeepAlive()
            var startCalls = 0
            ka.silenceStarterOverrideForTesting = {
                startCalls += 1
                return true
            }
            ka.start()
            defer { ka.stop() }
            check(ka.active && startCalls == 1, "26c precondition: KeepAlive running before Safari dictation")

            // Safari Voice Dictation begins while JOAT Brain is in background:
            NotificationCenter.default.post(
                name: AVAudioSession.interruptionNotification,
                object: AVAudioSession.sharedInstance(),
                userInfo: [AVAudioSessionInterruptionTypeKey: AVAudioSession.InterruptionType.began.rawValue]
            )
            // Immediately during dictation bring-up, iOS fires `routeChangeNotification` AND the 15s watchdog calls `check()`:
            NotificationCenter.default.post(
                name: AVAudioSession.routeChangeNotification,
                object: AVAudioSession.sharedInstance(),
                userInfo: [AVAudioSessionRouteChangeReasonKey: AVAudioSession.RouteChangeReason.categoryChange.rawValue]
            )
            ka.check()

            check(startCalls == 1 && !ka.active && ka.mode == "interrupted",
                  "26c(i): KeepAlive MUST NEVER rebuild AVAudioEngine during an active Safari Dictation / Siri interruption when routeChangeNotification or 15s watchdog fires (startCalls=\(startCalls), active=\(ka.active), mode=\(ka.mode))")

            // Once Safari Dictation ends, KeepAlive cleanly resumes silence playback:
            NotificationCenter.default.post(
                name: AVAudioSession.interruptionNotification,
                object: AVAudioSession.sharedInstance(),
                userInfo: [AVAudioSessionInterruptionTypeKey: AVAudioSession.InterruptionType.ended.rawValue]
            )
            check(startCalls == 2 && ka.active && ka.mode == "silence",
                  "26c(ii): KeepAlive MUST resume silence playback cleanly once Safari Dictation interruption ends (startCalls=\(startCalls), active=\(ka.active), mode=\(ka.mode))")
        }

        // --- 26d: picture sizes ---
        do {

            let hImg = await makeHarness(micMode: "on_demand")
            defer { hImg.cleanup() }
            let homeImgs = hImg.link.presenter.activeSpec?.imageContainers ?? []
            let mic = homeImgs.first
            let dim = mic.flatMap { G2BMP4Encoder.dimensions(of: $0.bmp4Data) }
            check(homeImgs.count == 1 && mic?.name == "hdr-right" && mic?.x == 544 && mic?.width == 24 && mic?.height == 24
                      && dim?.width == 24 && dim?.height == 24,
                  "26d(ii): the overview's one picture MUST match its 24x24 container (got \(homeImgs.map { "\($0.name) \($0.x),\($0.y) \($0.width)x\($0.height)" }))")
        }
    }

        // =========================================================================
        // TEST 27: Dec 15 Idle Ring-Wake-to-EvenOS & BLE Dropout Reproductions
        // =========================================================================
        print("\n=== TEST 27: Idle Ring-Wake-to-EvenOS & BLE Dropout Reproductions ===")

        // --- 27a: timeoutPageEnter/timeoutPageExit "never change page ownership" (Even's Enterprise
        //          evenhub_commands.json), so a live page is neither rebuilt nor sent again ---
        do {
            let hWake = await makeHarness(micMode: "glasses")
            defer { hWake.cleanup() }
            let fixedTime = Date(timeIntervalSince1970: 1_765_835_010) // same minute before & after sleep
            hWake.link.clockNowProviderForTesting = { fixedTime }
            hWake.sdk.onEvenHubEvent?(EnterpriseHubEvent(
                namespace: EnterpriseG2SessionManager.namespace,
                serialNumber: harnessSerial,
                endpointID: hWake.leftID,
                side: "right",
                sessionGeneration: 1,
                attemptGeneration: 1,
                operation: 2,
                phase: "input",
                event: "timeoutPageEnter",
                failure: nil,
                heartbeatCount: 4,
                details: ["value": 0, "pageSessionId": 1]
            ))
            hWake.sdk.commands.removeAll()

            hWake.sdk.onEvenHubEvent?(EnterpriseHubEvent(
                namespace: EnterpriseG2SessionManager.namespace,
                serialNumber: harnessSerial,
                endpointID: hWake.leftID,
                side: "right",
                sessionGeneration: 1,
                attemptGeneration: 1,
                operation: 3,
                phase: "input",
                event: "timeoutPageExit",
                failure: nil,
                heartbeatCount: 5,
                details: ["value": 1, "pageSessionId": 1]
            ))
            await waitAsync(0.35)
            check(hWake.sdk.commands.isEmpty,
                  "27a: timeoutPageEnter/Exit on a live page MUST send nothing (cmds=\(hWake.sdk.commands.map(\.name)))")
        }

        // --- 27b: A `closed`/`exit` the wearer chose on the glasses is final (TEST 40 covers the rest), and an
        //          intentional `enqueueShutdown` still closes cleanly without an unprompted reopen. ---
        do {

            let hExit = await makeHarness(micMode: "glasses")
            defer { hExit.cleanup() }
            hExit.sdk.commands.removeAll()
            hExit.sdk.hasActivePage = false
            // Unsolicited firmware `exit` (type 7) during idle standby (JOAT never called `enqueueShutdown`):
            hExit.sdk.onEvenHubEvent?(EnterpriseHubEvent(
                namespace: EnterpriseG2SessionManager.namespace,
                serialNumber: harnessSerial,
                endpointID: hExit.leftID,
                side: "right",
                sessionGeneration: 1,
                attemptGeneration: 1,
                operation: 4,
                phase: "closed",
                event: "exit",
                failure: nil,
                heartbeatCount: 6,
                details: ["kind": "system", "source": "unspecified", "exitReasonCode": 0, "pageSessionId": 1]
            ))
            await waitAsync(0.40)
            let reopenedAfterWearerExit = hExit.sdk.commands.contains { $0.name == "createPage" }
            check(!reopenedAfterWearerExit,
                  "27b(i): an exit the wearer chose on the glasses MUST NOT be followed by a new page (cmds=\(hExit.sdk.commands.map(\.name)))")

            // Negative control: intentional host `enqueueShutdown(exitMode: 0)` MUST NOT auto-recreate behind caller's back!
            await waitAsync(0.25)
            var intentionalDone = false
            hExit.session.scheduler.enqueueShutdown(exitMode: 0) {
                intentionalDone = true
            }
            await waitAsync(0.10)
            hExit.sdk.commands.removeAll()
            hExit.sdk.hasActivePage = false
            hExit.sdk.onEvenHubEvent?(EnterpriseHubEvent(
                namespace: EnterpriseG2SessionManager.namespace,
                serialNumber: harnessSerial,
                endpointID: hExit.leftID,
                side: "right",
                sessionGeneration: 1,
                attemptGeneration: 1,
                operation: 5,
                phase: "closed",
                event: "exit",
                failure: nil,
                heartbeatCount: 7,
                details: ["pageSessionId": 2]
            ))
            await waitAsync(0.40)
            check(intentionalDone && !hExit.sdk.commands.contains(where: { $0.name == "createPage" }),
                  "27b(ii) negative control: Intentional host enqueueShutdown MUST NOT unprompted-recreate page (done=\(intentionalDone), cmds=\(hExit.sdk.commands.map(\.name)))")
        }

        // --- 27c: Unpaged `menuStartup` with cached non-11417 launcher `widgetId` while `session.isReady`
        //          MUST mount JOAT (`createPage`) instead of rejecting with `menuStartupFailed`! ---
        do {
            let hMenu = await makeHarness(micMode: "on_demand")
            defer { hMenu.cleanup() }
            hMenu.session.scheduler.enqueueShutdown(exitMode: 0)
            await waitAsync(0.10)
            hMenu.sdk.hasActivePage = false
            hMenu.sdk.commands.removeAll()

            hMenu.sdk.onEvenHubEvent?(EnterpriseHubEvent(
                namespace: EnterpriseG2SessionManager.namespace,
                serialNumber: harnessSerial,
                endpointID: hMenu.leftID,
                side: "right",
                sessionGeneration: 1,
                attemptGeneration: 1,
                operation: 8,
                phase: "input",
                event: "menuStartup",
                failure: nil,
                heartbeatCount: 0,
                details: ["widgetId": 48291]
            ))
            await waitAsync(0.20)
            let createdFromMenu = hMenu.sdk.commands.contains { $0.name == "createPage" }
            let rejectedFromMenu = hMenu.sdk.commands.contains { $0.name == "menuStartupFailed" }
            check(createdFromMenu && !rejectedFromMenu,
                  "27c: Unpaged menuStartup while session.isReady MUST open JOAT (`createPage`) even if G2 launcher sends a non-11417 widgetId (created=\(createdFromMenu), rejected=\(rejectedFromMenu))")
        }

        // --- 27d: BLE reconnect `failed("busy")` while peer temple's CoreBluetooth `cancelPeripheralConnection`
        //          barrier (`!canceling.isEmpty`, `EvenDevicesG2SDK.swift:196, 565`) is still draining MUST NOT
        //          kill Auto-Reconnect Supervisor permanently or strand `overallPhase == .failed`! ---
        do {
            let suite = "com.joat.test.busyrec.\(UUID().uuidString)"
            let defs = UserDefaults(suiteName: suite)!
            defer { defs.removePersistentDomain(forName: suite) }
            let settings = JOATSettings(defaults: defs)
            settings.enterprise.autoConnectSavedPair = true
            settings.enterprise.autoSyncTimeOnConnect = false
            let dir = FileManager.default.temporaryDirectory.appendingPathComponent("lic27d_\(UUID().uuidString)")
            try! FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: dir) }
            let store = EnterpriseLicenseStore(documentsDirectory: dir)
            let sn = "S200G2TEST0279"
            let sig = Data(repeating: 0x5A, count: 64).base64EncodedString()
            _ = try! store.saveImportedLicense(jsonData: Data("{\"format\":\"enterprise-sdk-license-v1\",\"app_id\":\"com.joat.brain\",\"licenses\":[{\"sn\":\"\(sn)\",\"signature\":\"\(sig)\"}]}".utf8))
            let leftUUID = UUID(), rightUUID = UUID()
            settings.enterprise.upsertSavedPair(SavedG2EndpointRecord(
                serialNumber: sn, leftUUID: leftUUID.uuidString, rightUUID: rightUUID.uuidString, lastConnectedAt: Date()
            ))
            let sdk = HostileEvenHubMockSDK()
            let mgr = EnterpriseG2SessionManager(
                licenseStore: store,
                settings: settings,
                sdkFactory: { _, _, _, onEv, onBiz, onHub, onOta in
                    sdk.onEvent = onEv; sdk.onBusinessEvent = onBiz; sdk.onEvenHubEvent = onHub; sdk.onOtaEvent = onOta
                    return sdk
                },
                initialBluetoothState: .poweredOn,
                foregroundActiveProvider: { true },
                preConnectDiscoveryTimeout: 0
            )
            defer { mgr.disconnect() }
            mgr.bootIfPossible()
            sdk.onEvent?(EnterpriseConnectionEvent(namespace: EnterpriseG2SessionManager.namespace, serialNumber: sn, side: nil, endpointID: nil, sessionGeneration: 1, attemptGeneration: nil, phase: .ready, failure: nil))
            check(mgr.isReady, "27d precondition: pair must start ready")

            // Simulate link drop (`failed(connectionFailed)` + `disconnected`), then when host reconnect fires,
            // `EvenDevicesG2SDK` emits `(side: nil, phase: .failed, failure: "busy")` because `!canceling.isEmpty`!
            var emittedBusyOnFirstReconnect = false
            let baseConnectCount = sdk.connectAttempts.count
            sdk.onEvent?(EnterpriseConnectionEvent(namespace: EnterpriseG2SessionManager.namespace, serialNumber: sn, side: .left, endpointID: leftUUID, sessionGeneration: 1, attemptGeneration: 1, phase: .failed, failure: "connectionFailed"))
            sdk.onEvent?(EnterpriseConnectionEvent(namespace: EnterpriseG2SessionManager.namespace, serialNumber: sn, side: nil, endpointID: nil, sessionGeneration: 1, attemptGeneration: nil, phase: .disconnected, failure: nil))

            // Wait for 1st host reconnect (~1.2s), then immediately emit SDK `.busy` rejection:
            let deadline1 = Date().addingTimeInterval(1.6)
            while Date() < deadline1 && sdk.connectAttempts.count == baseConnectCount {
                await waitAsync(0.05)
            }
            if sdk.connectAttempts.count > baseConnectCount {
                emittedBusyOnFirstReconnect = true
                sdk.onEvent?(EnterpriseConnectionEvent(namespace: EnterpriseG2SessionManager.namespace, serialNumber: sn, side: nil, endpointID: nil, sessionGeneration: 1, attemptGeneration: nil, phase: .failed, failure: "busy"))
            }
            let countAfterBusy = sdk.connectAttempts.count
            // Wait up to 2.2s for follow-up retry after `canceling` drains:
            let deadline2 = Date().addingTimeInterval(2.2)
            while Date() < deadline2 && sdk.connectAttempts.count == countAfterBusy {
                await waitAsync(0.05)
            }
            check(emittedBusyOnFirstReconnect && sdk.connectAttempts.count > countAfterBusy && mgr.lastError != "G2 pair: busy",
                  "27d: Reconnect hitting transient SDK `.busy` (`!canceling.isEmpty`) MUST retry after drain instead of dying permanently in failed/busy (emittedBusy=\(emittedBusyOnFirstReconnect), attemptsAfterBusy=\(sdk.connectAttempts.count - countAfterBusy), phase=\(mgr.overallPhase.rawValue), lastError=\(mgr.lastError ?? "nil"))")
        }

        // --- 27e: preConnectDiscoveryTimeout covers two of Apple's 1.285 s advertising intervals, and a call the
        //          SDK is holding for the foreground is left to the SDK ---
        do {
            let hwSourcePath = (repoRoot as NSString).appendingPathComponent("apps/ios-companion/Sources/EnterpriseG2Hardware.swift")
            let hwSource = (try? String(contentsOfFile: hwSourcePath, encoding: .utf8)) ?? ""
            var configuredRealDevicePreConnectSeconds: Double = -1
            if let regex = try? NSRegularExpression(pattern: #"sdkFactory == nil \? ([0-9]+\.[0-9]+)"#),
               let m = regex.firstMatch(in: hwSource, range: NSRange(hwSource.startIndex..., in: hwSource)),
               let r = Range(m.range(at: 1), in: hwSource) {
                configuredRealDevicePreConnectSeconds = Double(hwSource[r]) ?? -1
            }
            check(configuredRealDevicePreConnectSeconds >= 2.5,
                  "27e(i): Real-device preConnectDiscoveryTimeout MUST be >= 2.5s (>= 2x 1.285s Apple low-power BLE advertising interval) so sleeping G2 temples populate candidates[sn] for background reconnect (got \(configuredRealDevicePreConnectSeconds)s)")

            // 27e(ii): the SDK continues a held call itself, so JOAT never sends a second one.
            let suite = "com.joat.test.wffstall.\(UUID().uuidString)"
            let defs = UserDefaults(suiteName: suite)!
            defer { defs.removePersistentDomain(forName: suite) }
            let settings = JOATSettings(defaults: defs)
            settings.enterprise.autoConnectSavedPair = true
            let dir = FileManager.default.temporaryDirectory.appendingPathComponent("lic27e_\(UUID().uuidString)")
            try! FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: dir) }
            let store = EnterpriseLicenseStore(documentsDirectory: dir)
            let sn = "S200G2TEST0279"
            let sig = Data(repeating: 0x5B, count: 64).base64EncodedString()
            _ = try! store.saveImportedLicense(jsonData: Data("{\"format\":\"enterprise-sdk-license-v1\",\"app_id\":\"com.joat.brain\",\"licenses\":[{\"sn\":\"\(sn)\",\"signature\":\"\(sig)\"}]}".utf8))
            settings.enterprise.upsertSavedPair(SavedG2EndpointRecord(
                serialNumber: sn, leftUUID: UUID().uuidString, rightUUID: UUID().uuidString, lastConnectedAt: Date()
            ))
            let sdk = HostileEvenHubMockSDK()
            let mgr = EnterpriseG2SessionManager(
                licenseStore: store,
                settings: settings,
                sdkFactory: { _, _, _, onEv, _, onHub, _ in
                    sdk.onEvent = onEv; sdk.onEvenHubEvent = onHub
                    return sdk
                },
                initialBluetoothState: .poweredOn,
                foregroundActiveProvider: { true },
                preConnectDiscoveryTimeout: 0
            )
            defer { mgr.disconnect() }
            mgr.bootIfPossible()
            let beforeStallAttempts = sdk.connectAttempts.count
            sdk.onEvent?(EnterpriseConnectionEvent(namespace: EnterpriseG2SessionManager.namespace, serialNumber: sn, side: nil, endpointID: nil, sessionGeneration: 1, attemptGeneration: nil, phase: .waitingForForeground, failure: nil))
            mgr.handleAppDidBecomeActive()
            _ = mgr.checkLink(reason: "test")
            await waitAsync(1.35)
            check(sdk.connectAttempts.count == beforeStallAttempts,
                  "27e(ii): JOAT MUST NOT compete with a call the SDK is holding (before=\(beforeStallAttempts), after=\(sdk.connectAttempts.count))")
            // The SDK continues it, and that attempt fails: now it is JOAT's turn again.
            sdk.onEvent?(EnterpriseConnectionEvent(namespace: EnterpriseG2SessionManager.namespace, serialNumber: sn, side: .left, endpointID: UUID(), sessionGeneration: 2, attemptGeneration: 1, phase: .connecting, failure: nil))
            sdk.onEvent?(EnterpriseConnectionEvent(namespace: EnterpriseG2SessionManager.namespace, serialNumber: sn, side: .left, endpointID: UUID(), sessionGeneration: 2, attemptGeneration: 1, phase: .failed, failure: "connectionFailed"))
            sdk.onEvent?(EnterpriseConnectionEvent(namespace: EnterpriseG2SessionManager.namespace, serialNumber: sn, side: nil, endpointID: nil, sessionGeneration: 2, attemptGeneration: nil, phase: .disconnected, failure: nil))
            await waitAsync(1.5)
            check(sdk.connectAttempts.count == beforeStallAttempts + 1,
                  "27e(iii): after the SDK's attempt fails JOAT MUST ask once more (after=\(sdk.connectAttempts.count))")
        }

        // --- 27f: (i) KeepAlive background interruption without `.ended` MUST self-heal on BLE/timer wake so
        //              5s EvenHub heartbeats never freeze in background;
        //          (ii) EvenHub page failure `"timedOut"` MUST wait >= 0.85s for ATT write-ledger drain! ---
        do {
            let kaBg = KeepAlive()
            var startCalls = 0
            kaBg.silenceStarterOverrideForTesting = {
                startCalls += 1
                return true
            }
            kaBg.start()
            defer { kaBg.stop() }
            check(kaBg.active && startCalls == 1, "27f(i) precondition: KeepAlive running in background")

            // App is ALREADY in background -> Siri / call / Safari dictation sends `.began`, and iOS NEVER delivers `.ended`!
            NotificationCenter.default.post(
                name: AVAudioSession.interruptionNotification,
                object: AVAudioSession.sharedInstance(),
                userInfo: [AVAudioSessionInterruptionTypeKey: AVAudioSession.InterruptionType.began.rawValue]
            )
            check(!kaBg.active && kaBg.isInterrupted, "27f(i) precondition: KeepAlive paused during active interruption")

            // 3.3s later, interrupting session is gone (no `.ended` delivered, no `didEnterBackground` because app stayed in background),
            // and a CoreBluetooth wakeup / probe triggers `check()`:
            await waitAsync(3.35)
            kaBg.check()
            check(kaBg.active && !kaBg.isInterrupted && startCalls >= 2,
                  "27f(i): KeepAlive MUST recover from unclosed background audio interruption on probe/BLE wake so iOS never suspends the 5s EvenHub heartbeat (active=\(kaBg.active), isInterrupted=\(kaBg.isInterrupted), starts=\(startCalls))")

            // 27f(ii): `"timedOut"` EvenHub page failure MUST wait >= 0.85s for `G2BusinessWriteLedger` drain!
            let hTo = await makeHarness(micMode: "on_demand")
            defer { hTo.cleanup() }
            hTo.sdk.commands.removeAll()
            hTo.sdk.hasActivePage = false
            hTo.sdk.onEvenHubEvent?(EnterpriseHubEvent(
                namespace: EnterpriseG2SessionManager.namespace,
                serialNumber: harnessSerial,
                endpointID: hTo.leftID,
                side: "right",
                sessionGeneration: 1,
                attemptGeneration: 1,
                operation: 9,
                phase: "failed",
                event: nil,
                failure: "timedOut",
                heartbeatCount: 4,
                details: ["pageSessionId": 1]
            ))
            // At 0.40s (before 0.85s ATT write-ledger drain), `createPage` MUST NOT have fired yet!
            await waitAsync(0.40)
            let prematureCreate = hTo.sdk.commands.contains { $0.name == "createPage" }
            await waitAsync(0.65)
            let drainedCreate = hTo.sdk.commands.contains { $0.name == "createPage" }
            check(!prematureCreate && drainedCreate,
                  "27f(ii): EvenHub page failure `timedOut` MUST wait >= 0.85s for CoreBluetooth ATT writeLedger drain before recovery createPage (prematureAt400ms=\(prematureCreate), createdAfterDrain=\(drainedCreate))")
        }

    print("\n=== TEST 28: Hybrid page recovery, protected updates, missing Enterprise service ===")
    do {
        var recovery = EnterpriseG2SessionManager.AdmissionRecovery()
        for _ in 0..<8 { _ = recovery.retryDelay() }
        check(!recovery.claimReplacement(for: "A"), "28: busy alone cannot retire a session")
        recovery.noteFailure("A")
        for _ in 0..<5 { _ = recovery.retryDelay() }
        check(!recovery.claimReplacement(for: "A"), "28: failed leg alone cannot retire a session")
        recovery.progressed()
        recovery.noteFailure("A")
        recovery.noteRetirement("A")
        let delays = (0..<5).map { _ in recovery.retryDelay() }
        check(delays == [1.35, 2.5, 5, 10, 20], "28: space repeated admission failures")
        check(!recovery.claimReplacement(for: "B") && recovery.claimReplacement(for: "A"),
              "28: only the retired pair can get a fresh owner")
        recovery.noteFailure("A")
        recovery.noteRetirement("A")
        for _ in 0..<8 { _ = recovery.retryDelay() }
        check(!recovery.claimReplacement(for: "A"), "28: never repeat owner renewal during one outage")
        check(EnterpriseGlassesLink.recoveryDelay(after: 27, reason: "timedOut") == 45,
              "28: prolonged page failures must back off")
    }
    do {
        // Recorded sequence: create #1 outstanding, replacement #2 queued, then
        // SDK failed(timedOut) BEFORE completing create with transportFailed.
        let scheduler = G2CommandScheduler()
        scheduler.setReady(true)
        var sent: [String] = []
        var finish: ((Result<[String: Any], EnterpriseCommandError>) -> Void)?
        scheduler.executor = { name, _, complete in
            sent.append(name)
            finish = complete
        }
        let page: [String: Any] = [
            "widgetId": 11417,
            "textObjects": [["containerId": 3, "content": "private", "isEventCapture": true]],
            "imageObjects": [["containerId": 20, "xPosition": 18, "yPosition": 116, "width": 120, "height": 134]],
        ]
        let metadata = G2CommandScheduler.pageDiagnostic(page)
        check(metadata.contains("boxes=20,18,116,120,134") && !metadata.contains("private"),
              "28: log actual image geometry without wearer content")
        scheduler.enqueuePage(name: "createPage", parameters: page)
        var cancelled = false
        scheduler.enqueuePage(name: "createPage", parameters: page) { result in
            if case .failure(.cancelled) = result { cancelled = true }
        }
        scheduler.noteHubLifecycleEvent(.failed, failure: "timedOut")
        finish?(.failure(.transportFailed))
        check(cancelled && sent == ["createPage"] && scheduler.needsPageCreation,
              "28: no rebuild may reach the SDK after a failed create")
        scheduler.enqueuePage(name: "createPage", parameters: page)
        check(sent == ["createPage", "createPage"], "28: recovery must create a fresh page")
    }
    do {
        // The mic, the overview's only picture, survives two failed uploads.
        let h = await makeHarness(micMode: "glasses", asyncDelayMs: 2)
        defer { h.cleanup() }
        h.sdk.commands.removeAll()
        h.sdk.protocolViolations.removeAll()
        h.sdk.imageFailuresThatRetirePage = 2
        h.session.restoreWorkspaceOnGlasses()
        for _ in 0..<100 {
            if h.sdk.imageFailuresThatRetirePage == 0 && h.sdk.hasActivePage &&
                h.sdk.simulatedAudioStreaming && h.sdk.commands.filter({ $0.name == "updateImage" }).count >= 3 { break }
            await waitAsync(0.1)
        }
        let imageSends = h.sdk.commands.filter { $0.name == "updateImage" }.count
        let records = Log.shared.lines
        check(records.contains { $0.contains("g2 display phase=failed") && $0.contains("pending=updateImage") && $0.contains("failure=timedOut") },
              "28a: display failure must record the native cause alongside the pending image")
        check(records.contains { $0.contains("g2 ble failed seq=") && $0.contains("command=updateImage error=transportFailed") },
              "28a: command completion must record the SDK's separate generic error")
        let page = h.sdk.commands.last { $0.name == "createPage" || $0.name == "rebuildPage" }?.parameters ?? [:]
        let images = page["imageObjects"] as? [[String: Any]] ?? []
        let ids = Set(images.compactMap { $0["containerId"] as? Int })
        check(h.sdk.hasActivePage && ids == [18] && imageSends >= 3,
              "28a: the mic, the overview's only picture, must survive repeated image failures (ids=\(ids), sends=\(imageSends))")
        check(h.sdk.simulatedAudioStreaming, "28a: restore the glasses microphone on the hybrid page")
        check(h.sdk.protocolViolations.isEmpty, "28a: recovery must respect SDK ordering \(h.sdk.protocolViolations)")
        h.session.restoreWorkspaceOnGlasses()
        for _ in 0..<30 where h.sdk.commands.filter({ $0.name == "updateImage" }).count == imageSends { await waitAsync(0.05) }
        check(h.sdk.commands.filter { $0.name == "updateImage" }.count > imageSends, "28b: Refresh sends images again")
    }
    do {
        // Negative control 28a-neg: one failure must not give up on images.
        let h = await makeHarness(micMode: "on_demand", asyncDelayMs: 2)
        defer { h.cleanup() }
        h.sdk.commands.removeAll()
        h.sdk.imageFailuresThatRetirePage = 1
        h.session.restoreWorkspaceOnGlasses()
        for _ in 0..<40 where !(h.sdk.hasActivePage && h.sdk.commands.filter({ $0.name == "updateImage" }).count >= 2) { await waitAsync(0.1) }
        check(h.sdk.commands.filter { $0.name == "updateImage" }.count >= 2, "Negative control 28a-neg: a single image failure MUST keep images on")
    }
    do {
        // 28c: nothing except Cancel OTA may interrupt an update.
        let h = await makeHarness(micMode: "on_demand")
        defer { h.cleanup() }
        let sn = "G2SN0012345678"
        h.session.startFirmwareOTA(firmwareData: Data([1]), targetVersion: "2.5.0")
        // The page is closed first: "wait for closed" before an update.
        for _ in 0..<40 where !h.session.hasActiveOtaOperation { await waitAsync(0.05) }
        check(h.session.hasActiveOtaOperation, "28c precondition: update is running")
        let calls = h.sdk.disconnectCalls, connects = h.sdk.connectAttempts.count
        h.session.disconnect()
        h.session.connect(serialNumber: sn)
        h.session.handleAppDidBecomeActive()
        await waitAsync(0.6)
        check(h.sdk.disconnectCalls == calls && h.sdk.connectAttempts.count == connects, "28c: disconnect, reconnect and foregrounding MUST NOT reach the SDK during an update")
        h.sdk.commands.removeAll()
        h.sdk.sendOta("failed", operation: h.sdk.otaCounter, failure: "otaResponseTimeout")
        await waitAsync(0.4)
        check(!h.session.hasActiveOtaOperation && h.sdk.hasActivePage, "28c: the display MUST come back after a failed update")
        h.session.disconnect()
        check(h.sdk.disconnectCalls == calls + 1, "28c: disconnect MUST work again once the update has ended")
    }
    do {
        // 28d: a failure reported before `startOta` returns must not leave the lock on.
        let h = await makeHarness(micMode: "on_demand")
        defer { h.cleanup() }
        h.sdk.otaFailsInsideStart = true
        h.session.startFirmwareOTA(firmwareData: Data([1]), targetVersion: "2.5.0")
        check(!h.session.hasActiveOtaOperation, "28d: an update that fails inside startOta MUST release the lock")
    }
    do {
        // 28e: missing Enterprise service stops retrying and says what to do.
        let suite = "joat.test.svcmissing.\(UUID().uuidString)"
        let defs = UserDefaults(suiteName: suite)!
        defer { defs.removePersistentDomain(forName: suite) }
        let sn = "S200G2TEST0279"
        func makeSession(saved: Bool) -> (EnterpriseG2SessionManager, HostileEvenHubMockSDK) {
            let cfg = JOATSettings(defaults: defs)
            cfg.enterprise.autoConnectSavedPair = true
            cfg.enterprise.removeSavedPair(for: sn)
            if saved {
                cfg.enterprise.upsertSavedPair(SavedG2EndpointRecord(serialNumber: sn, leftUUID: UUID().uuidString, rightUUID: UUID().uuidString, lastConnectedAt: Date()))
            }
            let dir = fmTemp()
            let store = EnterpriseLicenseStore(documentsDirectory: dir)
            let sig = Data(repeating: 0x42, count: 64).base64EncodedString()
            _ = try! store.saveImportedLicense(jsonData: Data("{\"format\":\"enterprise-sdk-license-v1\",\"app_id\":\"com.joat.brain\",\"licenses\":[{\"sn\":\"\(sn)\",\"signature\":\"\(sig)\"}]}".utf8))
            let mock = HostileEvenHubMockSDK()
            let mgr = EnterpriseG2SessionManager(licenseStore: store, settings: cfg, sdkFactory: { _, _, _, onEv, onBiz, onHub, onOta in
                mock.onEvent = onEv; mock.onBusinessEvent = onBiz; mock.onEvenHubEvent = onHub; mock.onOtaEvent = onOta
                return mock
            }, initialBluetoothState: .poweredOn, foregroundActiveProvider: { true })
            return (mgr, mock)
        }
        func fmTemp() -> URL {
            let d = FileManager.default.temporaryDirectory.appendingPathComponent("svc_\(UUID().uuidString)")
            try! FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
            return d
        }
        func fail(_ mock: HostileEvenHubMockSDK, _ gen: UInt64) {
            mock.onEvent?(EnterpriseConnectionEvent(namespace: EnterpriseG2SessionManager.namespace, serialNumber: sn, side: .left, endpointID: UUID(), sessionGeneration: gen, attemptGeneration: gen, phase: .failed, failure: "enterpriseServiceMissing"))
            mock.onEvent?(EnterpriseConnectionEvent(namespace: EnterpriseG2SessionManager.namespace, serialNumber: sn, side: nil, endpointID: nil, sessionGeneration: gen, attemptGeneration: nil, phase: .disconnected, failure: nil))
        }
        let (fresh, freshSDK) = makeSession(saved: false)
        fresh.connect(serialNumber: sn)
        // Never paired, so there is nothing saved: both sides have to be found first.
        check(freshSDK.connectAttempts.isEmpty, "28e: a first connection MUST wait until both sides are found")
        for side in [EnterpriseTempleSide.left, .right] {
            freshSDK.onEvent?(EnterpriseConnectionEvent(namespace: EnterpriseG2SessionManager.namespace, serialNumber: sn, side: side, endpointID: UUID(), sessionGeneration: 0, attemptGeneration: nil, phase: .discovered, failure: nil))
        }
        let first = freshSDK.connectAttempts.count
        fail(freshSDK, 1)
        await waitAsync(2.0)
        check(first == 1 && freshSDK.connectAttempts.count == first, "28e: glasses that never connected MUST NOT be retried (\(freshSDK.connectAttempts.count))")
        check(fresh.lastError?.contains("2.5.0") == true, "28e: the message MUST name firmware 2.5.0 (\(fresh.lastError ?? "nil"))")
        fresh.disconnect()

        let (known, knownSDK) = makeSession(saved: true)
        known.connect(serialNumber: sn)
        let base = knownSDK.connectAttempts.count
        fail(knownSDK, 1)
        for _ in 0..<40 where knownSDK.connectAttempts.count == base { await waitAsync(0.1) }
        check(knownSDK.connectAttempts.count == base + 1, "28e: a pair that worked before MUST get another try (\(base) -> \(knownSDK.connectAttempts.count))")
        fail(knownSDK, 2)
        fail(knownSDK, 3)
        let stopped = knownSDK.connectAttempts.count
        await waitAsync(6.0)
        check(knownSDK.connectAttempts.count == stopped, "28e: retries MUST stop after 3 missing-service failures (\(stopped) -> \(knownSDK.connectAttempts.count))")
        known.disconnect()
    }

    print("\n=== TEST 29: Trimmed pictures look identical and never move the page ===")
    do {
        func canvas(_ images: [G2ImageContainerSpec]) -> [UInt8] {
            var page = [UInt8](repeating: 0, count: 576 * 288)
            for img in images {
                let bytes = [UInt8](img.bmp4Data), stride = G2BMP4Encoder.rowStrideBytes(width: img.width)
                for y in 0..<img.height {
                    for x in 0..<img.width {
                        let b = bytes[118 + (img.height - 1 - y) * stride + x / 2]
                        page[(img.y + y) * 576 + img.x + x] = x % 2 == 0 ? b >> 4 : b & 15
                    }
                }
            }
            return page
        }
        func untrimmed(_ img: G2ImageContainerSpec) -> G2ImageContainerSpec {
            let d = G2BMP4Encoder.dimensions(of: img.source!)!
            return G2ImageContainerSpec(id: img.id, name: img.name, x: img.sourceX, y: img.sourceY, width: d.width, height: d.height, bmp4Data: img.source!)
        }
        let labels = ["JOAT", "MESSAGES", "MAIL", "REMINDERS", "NAVIGATION", "QUICKNOTES", "AGENT TERMINAL", "POMODORO", "NEWS", "", String(repeating: "WIDE LABEL ", count: 6)]
        var cases = 0, different: [String] = [], badBoxes: [String] = [], clockMoved: [String] = []
        for label in labels {
            for chips in [[], ["Focus 18m"], ["Focus 18m", "→ 0.4 mi"], ["Timer 1h 59m", "→ 12.4 mi", "Conversate"]] {
                for mic in [true, false] {
                    for battery in [nil, 12, 95] as [Int?] {
                        var boxes: Set<String> = []
                        for clock in ["1:11", "9:41", "12:59"] {
                            let (l, r) = G2HudRasterizer.shared.renderHeaderSpine(clock: clock, label: label, activities: chips, micOpen: mic, battery: battery)
                            let cut = GlassTemplates.spineImages(left: l, right: r)
                            cases += 1
                            if canvas(cut) != canvas(cut.map(untrimmed)) { different.append("\(label)/\(chips.count)/\(clock)") }
                            if !cut.allSatisfy({ $0.width.isMultiple(of: 8) && $0.width >= 20 && $0.x + $0.width <= 576 }) { badBoxes.append(label) }
                            boxes.insert(cut.map(\.layoutSignature).joined())
                        }
                        if !label.isEmpty && boxes.count != 1 { clockMoved.append("\(label)/\(chips.count)") }
                    }
                }
            }
        }
        check(cases == 792 && different.isEmpty, "29a: every trimmed header MUST be pixel-identical to the full one (\(cases) cases, different=\(different.prefix(4)))")
        check(badBoxes.isEmpty, "29b: every header box MUST be 8-px aligned and on the page (\(badBoxes.prefix(4)))")
        check(clockMoved.isEmpty, "29c: the clock MUST never change a header box (\(clockMoved.prefix(4)))")

        // Blank-edge negative control: a box one step too narrow MUST be caught by the same comparison.
        let wide = G2HudRasterizer.shared.renderHeaderSpine(clock: "9:41", label: "REMINDERS", activities: [], micOpen: true)
        let l = GlassTemplates.spineImages(left: wide.left, right: wide.right)[0]
        let tooNarrow = l.cut(x: l.x, y: l.y, width: l.width - 32, height: l.height)!
        check(canvas([tooNarrow]) != canvas([untrimmed(l)]), "Negative control 29d-neg: cutting into the artwork MUST be detected")

        // 29e: ticks and chips on a mounted page.
        let sdk = HostileEvenHubMockSDK()
        let sched = G2CommandScheduler()
        sched.executor = { n, p, done in sdk.executeEvenHubCommand(name: n, parameters: p, completion: done) }
        sched.setReady(true)
        let presenter = GlassWorkspacePresenter(scheduler: sched)
        func pages() -> Int { sdk.commands.filter { $0.name == "createPage" || $0.name == "rebuildPage" }.count }
        func reader(_ clock: String, _ chips: [String], mic: Bool = true) -> G2PageSpec {
            let (l, r) = G2HudRasterizer.shared.renderHeaderSpine(clock: clock, label: "NEWS", activities: chips, micOpen: mic)
            let page = G2PageSpec(
                textContainers: [G2TextContainerSpec(id: 1, name: "main", x: 0, y: 31, width: 576, height: 220, content: "Article", isEventCapture: true)],
                imageContainers: GlassTemplates.spineImages(left: l, right: r)
            )
            return GlassTemplates.withLiveHeader(page, clock: clock, activities: chips)
        }
        presenter.present(reader("9:59", []))
        await waitAsync(0.5)
        let beforeTick = sdk.commands.count
        presenter.present(reader("10:00", []))
        await waitAsync(0.3)
        let tick = sdk.commands.dropFirst(beforeTick)
        check(pages() == 1 && tick.count == 1 && tick.first?.name == "updateText"
              && (tick.first?.parameters["containerName"] as? String) == "hdr-clock",
              "29e: a minute tick updates only the firmware clock")
        let beforeMic = sdk.commands.count
        presenter.present(reader("10:00", ["Focus 18m"], mic: false))
        await waitAsync(0.3)
        let changes = sdk.commands.dropFirst(beforeMic)
        check(pages() == 1 && changes.map(\.name) == ["updateText", "updateImage"]
              && (changes.first?.parameters["content"] as? String) == "Focus 18m"
              && (changes.last?.parameters["containerName"] as? String) == "hdr-right"
              && (changes.last?.parameters["data"] as? Data)?.count == 406,
              "29e: show the activity immediately and only upload the 24x24 mic icon")
        let beforeFocus = sdk.commands.count
        for chips in [["Focus 17m"], ["Focus 16m"], []] {
            presenter.present(reader("10:00", chips, mic: false))
            await waitAsync(0.15)
        }
        let updates = sdk.commands.dropFirst(beforeFocus)
        check(updates.count == 3 && updates.allSatisfy {
            $0.name == "updateText" && ($0.parameters["containerName"] as? String) == "hdr-activity"
        } && updates.compactMap { $0.parameters["content"] as? String } == ["Focus 17m", "Focus 16m", " "],
              "29e: updating and clearing Focus must not rebuild the page or reupload a picture")
        var crowded = G2PageSpec(imageContainers: GlassTemplates.spineImages(left: wide.left, right: wide.right))
        crowded.textContainers = (1...7).map {
            G2TextContainerSpec(id: $0, name: "row\($0)", x: 0, y: 4 + 27 * $0, width: 56, height: 27, content: "1")
        }
        check(GlassTemplates.withLiveHeader(crowded, clock: "10:00", activities: []) == crowded,
              "29e: preserve the complete page when adding both fields would exceed the Enterprise text limit")
        check(sdk.protocolViolations.isEmpty, "29e: no SDK rule broken (\(sdk.protocolViolations))")
    }

    print("\n=== TEST 30: Navigation text fits, values stay live, link recovers with the phone locked ===")
    do {
        var foreground = true
        let h = await makeHarness(foreground: { foreground })
        defer { h.cleanup() }
        let lat0 = 41.92000, lon0 = -87.64620
        let mLat = 1.0 / 111_194.93
        func texts() -> [String: G2TextContainerSpec] {
            Dictionary((h.link.presenter.activeSpec?.textContainers ?? []).map { ($0.name, $0) }, uniquingKeysWith: { a, _ in a })
        }
        func text(_ name: String) -> String { texts()[name]?.content ?? "" }
        func waitFor(_ limit: TimeInterval = 3, _ done: () -> Bool) async {
            let end = Date().addingTimeInterval(limit)
            while !done() && Date() < end { await waitAsync(0.02) }
        }
        /// 1,000 m straight north: first turn at 400 m, second at 800 m, arrival at 1,000 m.
        func route(_ id: String, first: String, second: String) {
            h.link.send([
                "kind": "navigation.route", "sessionId": "t30", "routeId": id, "revision": 1, "phoneFixes": true,
                "destinationLabel": "Cafe", "etaMinutes": 10.0,
                "plan": [
                    "mode": "walking", "totalDistanceM": 1000.0,
                    "geometry": [["latitude": lat0, "longitude": lon0], ["latitude": lat0 + 1000 * mLat, "longitude": lon0]],
                    "steps": [
                        ["id": "a", "maneuver": "turn_right", "instruction": first, "distanceAlongRouteM": 400.0],
                        ["id": "b", "maneuver": "turn_left", "instruction": second, "distanceAlongRouteM": 800.0],
                        ["id": "c", "maneuver": "arrive", "instruction": "Arrive at Cafe", "distanceAlongRouteM": 1000.0],
                    ],
                ],
            ])
        }
        func fix(_ along: Double, speed: Double) {
            h.link.send(["kind": "navigation.fix", "sessionId": "t30", "latitude": lat0 + along * mLat, "longitude": lon0,
                         "accuracy": 6.0, "heading": 0.0, "speed": speed])
        }

        // 30a: real street names, none cut off.
        let streets = [
            "N Halsted St", "W Fullerton Ave", "Martin Luther King Jr Drive", "South Michigan Avenue",
            "Massachusetts Avenue Northwest", "North Lake Shore Drive", "Dr Martin Luther King Jr Memorial Parkway",
            "West Diversey Parkway toward Interstate 90 West", "Avenue of the Americas", "N Milwaukee Ave toward Kennedy Expressway",
            "Old Orchard Shopping Center Access Road", "Frederick Douglass Boulevard",
        ]
        for (i, street) in streets.enumerated() {
            let next = streets[(i + 6) % streets.count]
            route("fit-\(i)", first: "Turn right onto \(street)", second: "Turn left onto \(next)")
            fix(10, speed: 1.3)
            let lead = String(street.split(separator: " ")[0].prefix(1))
            await waitFor { text("main").contains("Turn right\n\(lead)") && text("nav-next").hasPrefix("Then ←") }
            let main = text("main").components(separatedBy: "\n"), then = text("nav-next").components(separatedBy: "\n")
            check(!text("main").contains("…") && !text("nav-next").contains("…"),
                  "30a: '\(street)' then '\(next)' MUST NOT be cut off (main=\(main), next=\(then))")
            check(main.count <= 3 && main.allSatisfy { G2FirmwareText.width($0) <= 196 }
                    && then.count <= 2 && then.allSatisfy { G2FirmwareText.width($0) <= 264 },
                  "30a: '\(street)' MUST fit its rows (main=\(main), next=\(then))")
        }
        let maneuvers = ["Turn left", "Turn right", "Keep left", "Keep right", "Make a U-turn", "Arrive", "Start route", "Continue"]
        let leadRows = maneuvers.flatMap { turn in
            ["now", "950 ft", "0.5 mi", "8.8 mi", "188 mi"].map { EnterpriseGlassesLink.navigationLeadRow(distance: $0, title: turn) }
        }
        check(leadRows.allSatisfy { !$0.contains("…") && !$0.contains("\n") && G2FirmwareText.width($0) <= 196 },
              "30a: every distance and turn MUST fit on the first row (\(leadRows.filter { $0.contains("…") || G2FirmwareText.width($0) > 196 }))")
        check(G2FirmwareText.fitOneLine("Martin Luther King Jr Drive toward Interstate 90", maxWidth: 196).contains("…"),
              "Negative control 30a-neg: the old one-row rule DOES cut this name")

        // 30b: phone locked. Every position changes what the glasses are told, without rebuilding the page.
        route("live", first: "Turn right onto W Fullerton Ave", second: "Turn left onto N Halsted St")
        fix(0, speed: 1.3)
        await waitFor { text("main").hasPrefix("0.2 mi") && text("nav-val").hasPrefix("3 mph") }
        await waitAsync(0.4)
        foreground = false
        var mark = h.sdk.commands.count
        func sent(_ name: String) -> [String] {
            h.sdk.commands[mark...].filter { $0.name == "updateText" && ($0.parameters["containerName"] as? String) == name }
                .compactMap { $0.parameters["content"] as? String }
        }
        func rebuilds() -> Int { h.sdk.commands[mark...].filter { $0.name == "createPage" || $0.name == "rebuildPage" }.count }
        var podRows: [[String]] = [], leads: [String] = []
        for (along, speed) in [(80.0, 0.5), (160.0, 1.0), (240.0, 1.5), (320.0, 2.0), (390.0, 2.5)] {
            let before = sent("nav-val").count
            fix(along, speed: speed)
            await waitFor { sent("nav-val").count > before }
            podRows.append((sent("nav-val").last ?? "").components(separatedBy: "\n"))
            leads.append(text("main").components(separatedBy: "\n")[0])
        }
        func column(_ i: Int) -> [String] { podRows.map { $0.count > i ? $0[i] : "missing" } }
        check(column(0) == ["1 mph · Walking", "2 mph · Walking", "3 mph · Walking", "4 mph · Walking", "6 mph · Walking"],
              "30b: speed MUST follow each position (\(column(0)))")
        check(column(1) == ["0.6 mi · 9 min", "0.5 mi · 8 min", "0.5 mi · 8 min", "0.4 mi · 7 min", "0.4 mi · 6 min"],
              "30b: distance and minutes left MUST count down (\(column(1)))")
        check(Set(column(2)).count >= 3 && Set(column(3)).count >= 3, "30b: arrival time and progress bar MUST move (\(column(2)), \(column(3)))")
        check(leads == ["0.2 mi · Turn right", "800 ft · Turn right", "500 ft · Turn right", "250 ft · Turn right", "30 ft · Turn right"],
              "30b: distance to the turn MUST count down (\(leads))")
        check(sent("main").last == text("main") && rebuilds() == 0,
              "30b: the glasses MUST hold the newest direction with no page rebuild (rebuilds=\(rebuilds()))")
        await waitAsync(0.3)
        let turnBefore = h.link.presenter.activeSpec?.imageContainers.first { $0.name == "nav-turn" }?.bmp4Data
        fix(420, speed: 1.3)
        await waitFor { text("main").contains("N Halsted St") && h.link.presenter.activeSpec?.imageContainers.first { $0.name == "nav-turn" }?.bmp4Data != turnBefore }
        check(text("main").contains("Turn left\nN Halsted St") && text("nav-next").contains("Cafe")
                && h.link.presenter.activeSpec?.imageContainers.first { $0.name == "nav-turn" }?.bmp4Data != turnBefore && rebuilds() == 0,
              "30b: passing a turn MUST change the direction, the next step and the arrow (main=\(text("main")), next=\(text("nav-next")))")
        check(h.sdk.commands[mark...].contains { $0.name == "updateImage" && ($0.parameters["containerName"] as? String) == "nav-map" },
              "30b: the map MUST be redrawn while the phone is locked")

        // 30c: sections line up.
        let t = texts()
        let images = Dictionary((h.link.presenter.activeSpec?.imageContainers ?? []).map { ($0.name, $0) }, uniquingKeysWith: { a, _ in a })
        if let main = t["main"], let lbl = t["nav-lbl"], let val = t["nav-val"], let next = t["nav-next"],
           let turn = images["nav-turn"], let map = images["nav-map"] {
            let line = 27
            check(turn.y == map.y && next.x == map.x && next.width == map.width, "30c: arrow and map share a top edge; the next direction sits under the map")
            check(main.x + main.paddingLength == val.x + val.paddingLength && lbl.y == val.y, "30c: direction text and pod values share a left edge")
            check(next.y == val.y + 2 * line, "30c: the next direction MUST sit on the ETA and progress rows (\(next.y) vs \(val.y + 2 * line))")
            check(val.x + val.width <= map.x && lbl.x + lbl.width <= val.x && main.x + main.width <= map.x && map.y + map.height <= next.y,
                  "30c: no section covers another")
        } else { check(false, "30c: page is missing a section (\(t.keys.sorted()), \(images.keys.sorted()))") }

        // 30d: positions stop, then come back.
        h.link.navFixStaleAfter = 0.4
        mark = h.sdk.commands.count
        for _ in 0..<5 { fix(430, speed: 1.3); await waitAsync(0.12) }
        check(text("nav-val").hasPrefix("3 mph"), "Negative control 30d-neg: steady positions MUST NOT be called lost (\(text("nav-val")))")
        await waitFor { text("nav-val").hasPrefix("No GPS signal") }
        check(sent("nav-val").last?.hasPrefix("No GPS signal") == true && text("main").contains("N Halsted St") && rebuilds() == 0,
              "30d: lost GPS MUST replace the old speed and keep the direction (\(text("nav-val")))")
        fix(440, speed: 1.3)
        await waitFor { text("nav-val").hasPrefix("3 mph") }
        check(text("nav-val").hasPrefix("3 mph"), "30d: the speed MUST come back with the next position")
        h.link.navFixStaleAfter = 15

        // 30e: another page stays open while positions arrive, and Navigation returns up to date.
        h.link.presentCustomGlassContainer(GlassContainerSpec(kind: .detailCard(title: "Messages", subtitle: nil, body: "Dinner at 7?", actions: [])))
        await waitFor { texts()["nav-val"] == nil }
        for along in [500.0, 560.0, 620.0] { fix(along, speed: 1.3); await waitAsync(0.1) }
        check(texts()["nav-val"] == nil && text("main").contains("Dinner at 7?"), "30e: a position MUST NOT replace the page being read (\(texts().keys.sorted()))")
        h.link.send(["kind": "navigation.resume", "sessionId": "t30"])
        await waitFor { text("main").contains("Turn left") }
        check(text("main").hasPrefix("600 ft · Turn left"), "30e: returning to Navigation MUST show the newest distance (\(text("main")))")
        check(h.sdk.protocolViolations.isEmpty, "30: no SDK rule broken (\(h.sdk.protocolViolations))")

        // 30f: the link, phone locked.
        let sn = "G2SN0012345678", right = UUID()
        let prevAuto = JOATSettings.shared.enterprise.autoConnectSavedPair
        JOATSettings.shared.enterprise.autoConnectSavedPair = true
        defer { JOATSettings.shared.enterprise.autoConnectSavedPair = prevAuto }
        var generation: UInt64 = 1
        func conn(_ side: EnterpriseTempleSide?, _ phase: EnterpriseConnectionPhase) {
            h.sdk.onEvent?(EnterpriseConnectionEvent(namespace: EnterpriseG2SessionManager.namespace, serialNumber: sn, side: side,
                endpointID: side.map { $0 == .left ? h.leftID : right }, sessionGeneration: generation, attemptGeneration: nil, phase: phase, failure: nil))
        }
        func ready() { generation += 1; conn(.left, .ready); conn(.right, .ready); conn(nil, .ready) }
        var notices: [Bool] = []
        h.session.onNeedsForeground = { notices.append($0) }
        h.session.notifyBluetoothState(.poweredOn)
        ready()
        check(h.session.checkLink(reason: "test") == .connected, "30f precondition: connected")
        h.sdk.connectAttempts.removeAll()
        h.session.notifyBluetoothState(.poweredOff)
        conn(nil, .disconnected)
        check(h.session.checkLink(reason: "test") == .idle, "30f: Bluetooth off MUST NOT start a reconnect")
        h.session.notifyBluetoothState(.poweredOn)
        conn(nil, .waitingForForeground) // The SDK's own recovery needs the app in front.
        await waitAsync(1.4)
        let first = h.session.checkLink(reason: "test"), again = h.session.checkLink(reason: "test")
        await waitAsync(0.2)
        check(first == .needsForeground && again == .needsForeground && notices == [true] && h.sdk.connectAttempts.isEmpty,
              "30f: when iOS blocks a locked reconnect the wearer MUST be told once (\(first), \(again), \(notices))")
        conn(.left, .discovered); conn(.right, .discovered)
        check(h.session.checkLink(reason: "test") == .reconnecting, "30f: glasses seen again MUST reconnect")
        await waitFor { !h.sdk.connectAttempts.isEmpty }
        let attempt = h.sdk.connectAttempts.first
        check(h.sdk.connectAttempts.count == 1 && attempt?.left == nil && attempt?.right == nil,
              "30f: the reconnect MUST work with the phone locked (\(h.sdk.connectAttempts))")
        _ = h.session.checkLink(reason: "test")
        await waitAsync(0.2)
        check(h.sdk.connectAttempts.count == 1, "30f: a check during a reconnect MUST NOT start a second one (\(h.sdk.connectAttempts.count))")
        ready()
        check(notices == [true, false] && h.session.checkLink(reason: "test") == .connected, "30f: the notice MUST clear once connected (\(notices))")
        h.sdk.connectAttempts.removeAll()
        h.session.disconnect()
        check(h.session.checkLink(reason: "test") == .idle && h.sdk.connectAttempts.isEmpty, "Negative control 30f-neg: Disconnect MUST stay disconnected")
        check(h.session.onNeedsForeground != nil && notices.count == 2, "30f: Disconnect MUST NOT send a notice")

        // 30g: position stream and app wiring.
        let t0 = Date()
        check(!PhoneLocation.streamIsQuiet(lastActivity: t0, now: t0.addingTimeInterval(9)) && PhoneLocation.streamIsQuiet(lastActivity: t0, now: t0.addingTimeInterval(10)),
              "30g: a position stream quiet for 10 s MUST be restarted, not sooner")
        let app = (try? String(contentsOfFile: "\(repoRoot)/apps/ios-companion/Sources/JOATBrainApp.swift", encoding: .utf8)) ?? ""
        check(app.contains("checkLink(reason: \"background refresh\")") && app.contains("keepAlive.onWatchdogTick") && app.contains("refreshTask.expirationHandler"),
              "30g: the background refresh and the 15 s timer MUST check the glasses link")
    }

    print("\n=== TEST 31: Calling JOAT — every spelling answers, ordinary speech does not ===")
    do {
        // 31a: calls, in the spellings dictation writes for an accented "JOAT".
        let alone = ["JOAT", "Joat?", "Jot.", "jolt", "Joke?", "Joe.", "Joot", "Jort.", "Jowt?", "Jought", "Hey Jot", "hey jock", "Hey job",
                     "Um, Jot.", "JOAT. JOAT. JOAT.", "Jot. Jot.", "Hey Joe, hey Joe", "Jolt, joat, joke"]
        for said in alone { check(WakeGate.strip(said) == "", "31a: '\(said)' MUST be a call with nothing after it (got \(String(describing: WakeGate.strip(said))))") }
        for name in ["JOAT", "Hey JOAT", "Jot", "Jolt", "Joke", "Joe", "Joot", "Jort", "Hey jowt", "Jot, Jot", "JOAT, hey JOAT"] {
            check(WakeGate.strip("\(name), what time is it?") == "what time is it?",
                  "31a: '\(name), what time is it?' MUST ask the question (got \(String(describing: WakeGate.strip("\(name), what time is it?"))))")
        }
        // 31b: ordinary speech. Any answer here means JOAT interrupts people.
        let notCalls = ["John, what time is it?", "Hey John", "Josh can you help", "Joy is here", "Job is done", "Job.", "Good job", "I got a new job",
                        "Joe said he'd be late", "That's a joke", "Jokes aside, we ship Monday", "Joke's on you", "Jot down the list", "Jot that down please",
                        "A jolt of coffee", "Jolt of energy", "Jacket is there", "Just do it", "Join us", "Jet lag", "The goat is here", "Hey Jordan", "Hey Josh",
                        "Journal entry", "Jogging is fun", "Yo", "Hey", "Okay", "", "   ", "What time is it?", "Joke about it", "She told the joke"]
        for said in notCalls { check(WakeGate.strip(said) == nil, "31b: '\(said)' MUST NOT wake JOAT (got \(String(describing: WakeGate.strip(said))))") }
        for keep in [("JOAT, text Joe I'm late", "text Joe I'm late"), ("JOAT, tell me a joke", "tell me a joke"), ("JOAT, jot down milk", "jot down milk"), ("Hey JOAT, Joe is calling", "Joe is calling")] {
            check(WakeGate.strip(keep.0) == keep.1, "31b: '\(keep.0)' MUST keep every word of the request (got \(String(describing: WakeGate.strip(keep.0))))")
        }
        check(!WakeGate.sttContextualWords.contains { ["jolt", "joke"].contains($0.lowercased()) }, "31b: dictation MUST NOT be taught 'Jolt' or 'Joke'")

        func pcm(_ role: String) -> Data {
            var d = Data()
            for k in 0..<160 {
                let s = Int16(k % 2 == 0 ? 4000 : -4000), b = UInt16(bitPattern: role == "other" ? ~s : s)
                d.append(UInt8(b & 0xFF)); d.append(UInt8(b >> 8))
            }
            return d
        }
        func fresh() async -> (h: (sdk: HostileEvenHubMockSDK, session: EnterpriseG2SessionManager, link: EnterpriseGlassesLink, brain: Brain, leftID: UUID, cleanup: () -> Void), voice: (String, Int) async -> Void, open: () async -> Bool) {
            let h = await makeHarness()
            return (h, { role, n in
                for _ in 0..<n { h.session.onAudioPCM?(pcm(role), role, 0) }
                _ = h.link.dominantSpeakerRole()
            }, {
                let end = Date().addingTimeInterval(0.5)
                while Date() < end {
                    if h.link.presenter.activeSpec?.textContainers.contains(where: { $0.name == "conversation" }) == true { return true }
                    await waitAsync(0.02)
                }
                return false
            })
        }
        // 31c: the reported fault. The glasses label the first voice "other" until they recognise the wearer.
        for said in ["Jot.", "Joke.", "Joe, what time is it?", "Jolt"] {
            let a = await fresh()
            await a.voice("other", 6)
            a.h.brain.handle(.final(said, latencyMs: 50))
            let opened = await a.open()
            check(opened, "31c: the FIRST '\(said)' after the microphone opens MUST be answered")
            a.h.cleanup()
        }
        // 31d: once the wearer is known, a bystander is ignored once, and a repeat is answered.
        let b = await fresh()
        await b.voice("self", 3)
        await waitAsync(1.9)
        await b.voice("other", 6)
        b.h.brain.handle(.final("Joe, is that true?", latencyMs: 50))
        let bystander = await b.open()
        check(!bystander, "31d: someone else saying 'Joe, is that true?' MUST NOT open JOAT")
        b.h.brain.handle(.final("Joe, is that true?", latencyMs: 50))
        let second = await b.open()
        check(second, "31d: calling again MUST be answered even if the label is wrong")
        b.h.cleanup()
        let c = await fresh()
        await c.voice("self", 3)
        await waitAsync(1.9)
        await c.voice("other", 6)
        c.h.brain.handle(.final("Hey Jot, what time is it?", latencyMs: 50))
        let hey = await c.open()
        check(hey, "31d: 'Hey Jot' MUST be answered whatever the label says")
        c.h.cleanup()

        // 31e: a clear name is answered before dictation finishes, once, and never too early.
        let d = await fresh()
        var yes = 0
        let count = { d.h.link.presenter.activeSpec?.textContainers.contains { $0.content.contains("Yes?") } == true }
        d.h.brain.handle(.volatile("Joe"))
        await waitAsync(0.9)
        check(!count(), "Negative control 31e: a paused 'Joe…' MUST NOT be answered early")
        d.h.brain.handle(.volatile("Hey JOAT"))
        await waitAsync(0.3)
        check(!count(), "Negative control 31e: JOAT MUST wait while words may still follow")
        d.h.brain.handle(.volatile("Hey JOAT what"))
        await waitAsync(0.8)
        check(!count(), "Negative control 31e: a question in progress MUST NOT get 'Yes?'")
        d.h.brain.handle(.volatile("Hey JOAT"))
        for _ in 0..<60 where !count() { await waitAsync(0.02) }
        check(count(), "31e: a clear 'Hey JOAT' MUST be answered without waiting for the final text")
        let before = d.h.sdk.commands.count
        d.h.brain.handle(.final("Hey JOAT.", latencyMs: 50))
        await waitAsync(0.3)
        yes = d.h.sdk.commands[before...].filter { "\($0.parameters)".contains("Yes?") }.count
        check(yes == 0, "31e: the late final text MUST NOT answer the same call twice (\(yes))")
        d.h.cleanup()
    }

    print("\n=== TEST 32: Agent Terminal says each thing once ===")
    do {
        let h = await makeHarness()
        defer { h.cleanup() }
        func show(_ extra: [String: Any]) async -> [String: String] {
            var t: [String: Any] = ["conversationId": "c32", "focus": "Claude", "workspace": "/tmp/joatGlass", "state": "ready", "activity": "Ready", "approvals": 0,
                "supportsSessionMenu": true,
                "lanesDetail": [["key": "claude", "label": "Claude", "state": "ready", "approvals": 0], ["key": "codex", "label": "Codex", "state": "ready", "approvals": 0]],
                "messages": [["id": "m1", "role": "user", "text": "Run the checks"], ["id": "m2", "role": "assistant", "text": "Starting now.\n⏺ Bash(swift test)"]]]
            extra.forEach { t[$0] = $1 }
            h.link.send(["kind": "agent_terminal.view", "terminal": t])
            await waitAsync(0.2)
            // Each line of the status card and transcript is its own container ("terminal-pod-1", …).
            var page: [String: String] = [:]
            for box in h.link.presenter.activeSpec?.textContainers ?? [] {
                let part = box.name.last?.isNumber == true ? String(box.name.dropLast(2)) : box.name
                page[part] = page[part].map { $0 + "\n" + box.content } ?? box.content
            }
            return page
        }
        func audit(_ name: String, _ page: [String: String], status: String, words: [String]) {
            let roster = page["terminal-roster"] ?? "", foot = page["terminal-foot"] ?? ""
            let pod = page["terminal-pod"] ?? "", all = [roster, pod, foot].joined(separator: "\n").lowercased()
            check(pod.contains(status), "32 \(name): the status card MUST show '\(status)' (\(pod))")
            for w in words {
                let n = all.components(separatedBy: w).count - 1
                check(n == 1, "32 \(name): '\(w)' MUST appear exactly once (got \(n): \(all))")
            }
            check(all.components(separatedBy: "claude").count - 1 == 1, "32 \(name): the agent's name MUST appear once (\(all))")
            check(foot.contains("2x:"), "32 \(name): the bottom row MUST still say how to leave (\(foot))")
        }
        audit("ready", await show([:]), status: "READY", words: ["ready", "tap: speak"])
        let working = await show(["state": "running", "activity": "⏺ Bash(swift test)", "toolCount": 1,
            "lanesDetail": [["key": "claude", "label": "Claude", "state": "running", "approvals": 0], ["key": "codex", "label": "Codex", "state": "running", "approvals": 0]]])
        check((working["terminal-pod"] ?? "").contains("WORKING") && !(working["terminal-foot"] ?? "").lowercased().contains("working"),
              "32 working: only the status card MUST say it is working (\(working))")
        check((working["terminal-roster"] ?? "").contains("Codex · work") && !(working["terminal-roster"] ?? "").contains("CLAUDE ·"),
              "32 working: another agent's state MUST still show, the open agent's MUST NOT repeat (\(working["terminal-roster"] ?? ""))")
        check((working["terminal-pod"] ?? "").contains("Bash") && !(working["terminal-txt"] ?? "").contains("Bash"),
              "32 working: the running step MUST NOT also be the last transcript row (\(working["terminal-txt"] ?? ""))")
        audit("approval", await show(["approvals": 1, "activity": "[approval] Bash: git push",
            "lanesDetail": [["key": "claude", "label": "Claude", "state": "approval", "approvals": 1]]]), status: "APPROVE TOOL", words: ["approve", "tap: allow", "swipe: deny"])
        audit("failed", await show(["state": "failed", "activity": "", "terminalReason": "Out of usage credits"]), status: "Out of usage credits", words: ["failed", "credits", "tap: speak"])
        audit("blocked", await show(["state": "unavailable", "activity": "", "terminalReason": "The Mac is asleep"]), status: "The Mac is asleep", words: ["connection needed", "asleep", "tap: retry"])
        check(h.sdk.protocolViolations.isEmpty, "32: no SDK rule broken (\(h.sdk.protocolViolations))")
    }

    print("\n=== TEST 33: Nonterminal foreground changes preserve a live page ===")
    do {
        func pages(_ h: HostileEvenHubMockSDK) -> Int {
            h.commands.filter { ["createPage", "rebuildPage"].contains($0.name) }.count
        }
        func closes(_ h: HostileEvenHubMockSDK) -> Int { h.commands.filter { $0.name == "shutdownPage" }.count }
        let delay = 0.8 // exceed the old automatic shutdown delay
        let h = await makeHarness(micMode: "glasses")
        defer { h.cleanup() }
        var hb: UInt32 = 1
        let p1 = pages(h.sdk), c1 = closes(h.sdk), d1 = h.sdk.disconnectCalls
        h.session.connect(serialNumber: "G2SN0012345678")
        check(h.sdk.disconnectCalls == d1 && h.session.isReady, "33: duplicate Connect must preserve a healthy pair")
        for pause in [delay + 0.5, delay / 3] {
            sendHub(h.sdk, leftID: h.leftID, phase: "input", event: "foregroundExit", details: ["kind": "system", "source": "ring", "pageSessionId": 1], hb: &hb)
            await waitAsync(pause)
            sendHub(h.sdk, leftID: h.leftID, phase: "input", event: "foregroundEnter", details: ["kind": "system", "pageSessionId": 1], hb: &hb)
            await waitAsync(0.3)
            check(closes(h.sdk) == c1 && pages(h.sdk) == p1 && h.session.scheduler.hasPageLease && h.sdk.simulatedAudioStreaming,
                  "33a/b: a foreground round trip must preserve the page and mic")
        }
        // 33c: JOAT's own long-press menu is not Even's screen.
        sendHub(h.sdk, leftID: h.leftID, phase: "input", event: "longPress", details: ["pageSessionId": 1], hb: &hb)
        sendHub(h.sdk, leftID: h.leftID, phase: "input", event: "foregroundEnter", details: ["kind": "system", "pageSessionId": 1], hb: &hb)
        sendHub(h.sdk, leftID: h.leftID, phase: "input", event: "foregroundExit", details: ["kind": "system", "pageSessionId": 1], hb: &hb)
        await waitAsync(delay + 0.5)
        check(closes(h.sdk) == c1, "Negative control 33c: closing JOAT's own menu MUST NOT close the page")
        // 33d: the timeout diagnostics never touch the page.
        for event in ["timeoutPageEnter", "foregroundExit", "timeoutPageExit", "foregroundEnter"] {
            sendHub(h.sdk, leftID: h.leftID, phase: "input", event: event, details: ["value": 0, "pageSessionId": 1], hb: &hb)
        }
        await waitAsync(delay + 0.5)
        check(closes(h.sdk) == c1 && pages(h.sdk) == p1, "33d: timeout and foreground events MUST NOT close or rebuild a page")
        check(h.sdk.protocolViolations.isEmpty, "33: no SDK rule broken (\(h.sdk.protocolViolations))")
        // 33f: the link drops after foreground exit.
        let g = await makeHarness()
        defer { g.cleanup() }
        sendHub(g.sdk, leftID: g.leftID, phase: "input", event: "foregroundExit", details: ["kind": "system", "pageSessionId": 1], hb: &hb)
        g.sdk.onEvent?(EnterpriseConnectionEvent(namespace: EnterpriseG2SessionManager.namespace, serialNumber: "G2SN0012345678", side: nil, endpointID: nil, sessionGeneration: 1, attemptGeneration: nil, phase: .disconnected, failure: nil))
        let sent = g.sdk.commands.count
        await waitAsync(delay + 0.5)
        check(g.sdk.commands.count == sent, "Negative control 33f: nothing MUST be sent to disconnected glasses (\(g.sdk.commands.count - sent))")
    }

    print("\n=== TEST 34: Random Bluetooth trouble always ends with a working page ===")
    do {
        let sn = "G2SN0012345678"
        let prevAuto = JOATSettings.shared.enterprise.autoConnectSavedPair
        JOATSettings.shared.enterprise.autoConnectSavedPair = true
        defer { JOATSettings.shared.enterprise.autoConnectSavedPair = prevAuto }
        for seed in 1...12 {
            var rng = UInt64(seed) &* 0x9E37_79B9_7F4A_7C15
            func roll(_ n: Int) -> Int { rng ^= rng << 13; rng ^= rng >> 7; rng ^= rng << 17; return Int(rng % UInt64(n)) }
            var front = true
            let h = await makeHarness(foreground: { front })
            let right = UUID()
            var gen: UInt64 = 1, hb: UInt32 = 1, steps: [String] = [], connectedWhileReady = 0, settled = h.sdk.connectAttempts.count
            var held = false // the SDK keeps a call until the app is in front
            var recovering = false, sideFailed = false // the SDK reconnects a pair it lost without a `failed`
            func conn(_ side: EnterpriseTempleSide?, _ phase: EnterpriseConnectionPhase, _ failure: String? = nil) {
                if phase != .ready && phase != .discovered { h.sdk.hasActivePage = false; h.sdk.activeContainers = [:] }
                // An event for the whole pair ends whatever connect attempt was in progress.
                if side == nil {
                    settled = h.sdk.connectAttempts.count; held = false
                    recovering = phase == .disconnected && !sideFailed; sideFailed = false
                } else if phase == .failed { sideFailed = true }
                h.sdk.onEvent?(EnterpriseConnectionEvent(namespace: EnterpriseG2SessionManager.namespace, serialNumber: sn, side: side,
                    endpointID: side.map { $0 == .left ? h.leftID : right }, sessionGeneration: gen, attemptGeneration: nil, phase: phase, failure: failure))
            }
            // EvenDevicesG2SDK.swift L507-530: every new session starts with `connecting`.
            func up() { gen += 1; conn(.left, .connecting); conn(.left, .ready); conn(.right, .ready); conn(nil, .ready) }
            h.session.notifyBluetoothState(.poweredOn)
            for _ in 0..<30 {
                let tries = h.sdk.connectAttempts.count, wasReady = h.session.isReady
                switch roll(12) {
                case 0: steps.append("drop"); conn(nil, .disconnected)
                case 1: steps.append("left only"); gen += 1; conn(.left, .connecting); conn(.left, .ready); conn(.right, .failed, "connectionFailed"); conn(nil, .disconnected)
                case 2: steps.append("connect fails"); gen += 1; conn(.left, .connecting); conn(.left, .failed, "connectionFailed"); conn(nil, .disconnected)
                case 3: steps.append("bt off"); h.session.notifyBluetoothState(.poweredOff); conn(nil, .disconnected)
                case 4: steps.append("bt on"); h.session.notifyBluetoothState(.poweredOn)
                case 5: steps.append("lock/unlock"); front.toggle(); if front { h.session.handleAppDidBecomeActive() } else { h.session.checkLink(reason: "test") }
                case 6: steps.append("needs phone"); conn(nil, .waitingForForeground); held = true
                case 7: steps.append("seen"); conn(.left, .discovered); conn(.right, .discovered)
                case 8 where h.session.isReady: steps.append("page fails"); sendHub(h.sdk, leftID: h.leftID, phase: "failed", event: nil, hb: &hb)
                case 9 where h.session.isReady: steps.append("closed by glasses"); sendHub(h.sdk, leftID: h.leftID, phase: "closed", event: "abnormalExit", hb: &hb)
                case 10 where h.session.isReady: steps.append("even screen"); sendHub(h.sdk, leftID: h.leftID, phase: "input", event: "foregroundExit", details: ["pageSessionId": 1], hb: &hb)
                default: steps.append("check"); h.session.checkLink(reason: "test")
                }
                if wasReady && h.session.isReady && h.sdk.connectAttempts.count > tries { connectedWhileReady += 1 }
                await waitAsync(Double(roll(5)) * 0.02)
            }
            // The trouble ends: Bluetooth on, phone opened, glasses answer every connect.
            front = true
            h.session.notifyBluetoothState(.poweredOn)
            h.session.handleAppDidBecomeActive()
            // The SDK continues a call it was holding or a recovery it started, and the glasses answer it.
            if held || recovering, h.sdk.connectAttempts.count == settled { up() }
            let end = Date().addingTimeInterval(9)
            while Date() < end, !(h.session.isReady && h.session.scheduler.hasPageLease && h.link.presenter.activeSpec != nil) {
                // Only a real attempt is answered: "connecting" with no attempt behind it stays stuck and fails here.
                if h.sdk.connectAttempts.count > settled { await waitAsync(0.05); up() }
                await waitAsync(0.05)
            }
            let ok = h.session.isReady && h.session.scheduler.hasPageLease && h.link.presenter.activeSpec != nil
            check(ok, "34 seed \(seed): the glasses MUST come back with a page (ready=\(h.session.isReady), page=\(h.session.scheduler.hasPageLease), phase=\(h.session.overallPhase), tries=\(h.sdk.connectAttempts.count), last steps=\(steps.suffix(8)))")
            check(connectedWhileReady == 0, "34 seed \(seed): a working link MUST NOT be reconnected (\(connectedWhileReady))")
            check(h.sdk.protocolViolations.isEmpty, "34 seed \(seed): no SDK rule broken (\(h.sdk.protocolViolations.prefix(3)))")
            h.cleanup()
            let after = h.sdk.connectAttempts.count
            conn(nil, .disconnected)
            h.session.checkLink(reason: "test")
            await waitAsync(0.1)
            check(h.sdk.connectAttempts.count == after, "34 seed \(seed): after Disconnect nothing MUST reconnect")
        }
    }

    print("\n=== TEST 35: A conversation refreshing itself MUST NOT end a reply being spoken ===")
    do {
        let h = await makeHarness(micMode: "on_demand")
        defer { h.cleanup() }
        func conversation(_ body: String, request: String = "conv-35") {
            h.link.send(["kind": "hud.list", "title": "MESSAGES · CONVERSATION", "requestId": request,
                         "items": [String](), "body": body, "selectable": true, "hint": "tap: reply"])
        }
        func card() -> String { h.link.presenter.activeSpec?.textContainers.first { $0.name == "conversation" }?.content ?? "" }
        func hear(_ words: String) { h.link.send(["kind": "prompt.partial", "promptId": "p35", "text": words]) }
        func micClosed(since start: Int) -> Bool {
            h.sdk.commands[start...].contains { $0.name == "audioControl" && ($0.parameters["enabled"] as? Bool) == false }
        }
        conversation("Loading messages")
        await waitAsync(0.10)
        h.link.send(["kind": "prompt.present", "promptId": "p35", "question": "What should I say to Alex?", "connectionGeneration": "1",
                     "source": "glasses", "ownerKind": "messages", "ownerId": "m35", "field": "body"])
        let opened = Date().addingTimeInterval(9)
        while !h.session.scheduler.audioEnabled && Date() < opened { await waitAsync(0.02) }
        check(h.session.scheduler.audioEnabled && card().contains("What should I say to Alex?"), "35 precondition: the reply card and mic are open")
        var start = h.sdk.commands.count
        conversation("Alex: Are you close?") // the history loads after the tap
        await waitAsync(0.10)
        check(h.session.scheduler.audioEnabled && !micClosed(since: start) && card().contains("What should I say to Alex?"),
              "35a: history loading after the tap MUST keep the reply card and the mic (card='\(card().prefix(60))')")
        hear("Five minutes")
        await waitAsync(0.10)
        start = h.sdk.commands.count
        conversation("Alex: Are you close?\nYou: Leaving now ▶") // the last text was delivered
        await waitAsync(0.05)
        conversation("Alex: Are you close?\nYou: Leaving now ▶\nAlex: ok") // and the same person texts again
        await waitAsync(0.10)
        check(h.session.scheduler.audioEnabled && !micClosed(since: start) && card().contains("Five minutes"),
              "35b: a delivered text or a new one MUST keep the card, the mic and the spoken words (card='\(card().prefix(60))')")
        hear("Five minutes away")
        await waitAsync(0.10)
        check(card().contains("Five minutes away"), "35c: words spoken after the refresh MUST still arrive")
        conversation("Sam: Hello", request: "conv-other") // the wearer opened another conversation
        await waitAsync(0.10)
        check(!card().contains("Five minutes away"), "35 negative control: opening another conversation ends the reply")
    }

    print("\n=== TEST 36: Display events leave a live page alone; menuStartup opens a missing one ===")
    do {
        let h = await makeHarness()
        defer { h.cleanup() }
        var hb: UInt32 = 1
        func pages() -> Int { h.sdk.commands.filter { ["createPage", "rebuildPage", "shutdownPage"].contains($0.name) }.count }
        let before = pages()
        for name in ["foregroundEnter", "foregroundExit", "timeoutPageEnter", "timeoutPageExit", "menuStartup"] {
            sendHub(h.sdk, leftID: h.leftID, phase: "input", event: name, details: ["pageSessionId": 1, "source": "ring"], hb: &hb)
            await waitAsync(0.05)
        }
        await waitAsync(0.5)
        check(pages() == before, "36a: no display event MUST rebuild or close a live page (\(pages() - before) page commands)")
    }

    print("\n=== TEST 37: A retry's search for the glasses ends with the retry ===")
    do {
        // Even's guide: "Stop scanning when no longer needed."
        let sn = "S200G2TEST0279"
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("lic37_\(UUID().uuidString)")
        try! FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = EnterpriseLicenseStore(documentsDirectory: dir)
        let sig = Data(repeating: 0x5C, count: 64).base64EncodedString()
        _ = try! store.saveImportedLicense(jsonData: Data("{\"format\":\"enterprise-sdk-license-v1\",\"app_id\":\"com.joat.brain\",\"licenses\":[{\"sn\":\"\(sn)\",\"signature\":\"\(sig)\"}]}".utf8))
        /// A saved pair whose first attempt just failed, so JOAT's own retry is waiting and searching.
        func retrying(_ body: (EnterpriseG2SessionManager, JOATSettings, HostileEvenHubMockSDK, (EnterpriseTempleSide?, EnterpriseConnectionPhase, String?) -> Void) async -> Void) async {
            let suite = "com.joat.test.retryscan.\(UUID().uuidString)"
            let defs = UserDefaults(suiteName: suite)!
            defer { defs.removePersistentDomain(forName: suite) }
            let settings = JOATSettings(defaults: defs)
            settings.enterprise.autoConnectSavedPair = true
            settings.enterprise.autoSyncTimeOnConnect = false
            let left = UUID(), right = UUID()
            settings.enterprise.upsertSavedPair(SavedG2EndpointRecord(
                serialNumber: sn, leftUUID: left.uuidString, rightUUID: right.uuidString, lastConnectedAt: Date()))
            let sdk = HostileEvenHubMockSDK()
            let mgr = EnterpriseG2SessionManager(
                licenseStore: store, settings: settings,
                sdkFactory: { _, _, _, onEv, _, onHub, _ in sdk.onEvent = onEv; sdk.onEvenHubEvent = onHub; return sdk },
                initialBluetoothState: .poweredOn, foregroundActiveProvider: { true }, preConnectDiscoveryTimeout: 0)
            defer { mgr.disconnect() }
            mgr.bootIfPossible()
            func event(_ side: EnterpriseTempleSide?, _ phase: EnterpriseConnectionPhase, _ failure: String?) {
                sdk.onEvent?(EnterpriseConnectionEvent(namespace: EnterpriseG2SessionManager.namespace, serialNumber: sn, side: side,
                    endpointID: side.map { $0 == .left ? left : right }, sessionGeneration: 1, attemptGeneration: nil, phase: phase, failure: failure))
            }
            event(.left, .connecting, nil)
            event(.left, .failed, "connectionFailed")
            event(nil, .disconnected, nil)
            check(sdk.isScanningNow, "37 precondition: a waiting retry searches for the glasses")
            await body(mgr, settings, sdk, event)
        }
        await retrying { _, _, sdk, event in
            event(.left, .connecting, nil)
            check(!sdk.isScanningNow, "37a: the search MUST end when the SDK starts its own attempt")
        }
        await retrying { _, _, sdk, event in
            event(.left, .failed, "authorizationSignatureRejected")
            check(!sdk.isScanningNow, "37b: the search MUST end when JOAT stops retrying")
        }
        await retrying { _, settings, sdk, _ in
            settings.enterprise.autoConnectSavedPair = false
            check(!sdk.isScanningNow, "37c: the search MUST end when automatic connecting is switched off")
        }
        await retrying { _, _, sdk, event in
            event(nil, .waitingForForeground, nil)
            let tries = sdk.connectAttempts.count
            await waitAsync(1.8)
            check(!sdk.isScanningNow && sdk.connectAttempts.count == tries,
                  "37d: a retry that finds the SDK already connecting MUST end its search and not connect (tries=\(sdk.connectAttempts.count - tries))")
        }
        await retrying { mgr, _, sdk, event in
            mgr.startScan()
            event(.left, .connecting, nil)
            check(sdk.isScanningNow && mgr.scanning, "37e: a search the wearer started MUST stay on")
        }
        await retrying { _, _, sdk, _ in
            let tries = sdk.connectAttempts.count
            await waitAsync(1.8)
            check(sdk.connectAttempts.count == tries + 1 && !sdk.isScanningNow && !sdk.connectOccurredWhileScanning,
                  "37f: an undisturbed retry MUST still connect once, with the search stopped first")
        }
    }

    print("\n=== TEST 38: Disconnect closes the page first, then lets go of both temples ===")
    do {
        // https://hub.evenrealities.com/docs/enterprise/native ends a session with `closeEvenHub()`, then `disconnect()`.
        func closes(_ sdk: HostileEvenHubMockSDK) -> Int { sdk.commands.filter { $0.name == "shutdownPage" }.count }
        func lost(_ sdk: HostileEvenHubMockSDK) {
            sdk.onEvent?(EnterpriseConnectionEvent(namespace: EnterpriseG2SessionManager.namespace, serialNumber: harnessSerial, side: nil,
                endpointID: nil, sessionGeneration: 1, attemptGeneration: nil, phase: .disconnected, failure: nil))
        }
        do {
            let h = await makeHarness()
            defer { h.cleanup() }
            var pageOpenAtDisconnect: [Bool] = []
            h.sdk.onNativeDisconnect = { pageOpenAtDisconnect.append(h.sdk.hasActivePage) }
            let before = closes(h.sdk), calls = h.sdk.disconnectCalls
            h.sdk.asyncCommandDelayMs = 80
            h.session.disconnect()
            h.session.disconnect()
            check(!h.session.isReady, "38a: nothing new may be drawn once Disconnect is tapped")
            await waitAsync(0.6)
            check(closes(h.sdk) == before + 1 && pageOpenAtDisconnect == [false] && h.sdk.disconnectCalls == calls + 1,
                  "38a: Disconnect tapped twice MUST close the page once, then disconnect once (closes=\(closes(h.sdk) - before), pageOpen=\(pageOpenAtDisconnect))")
            check(!h.session.hasAuthenticatedPair && h.session.leftPhase == .disconnected && h.session.rightPhase == .disconnected
                    && h.session.overallPhase == .disconnected, "38a: both temples MUST end disconnected")
            let sent = h.sdk.commands.count
            h.session.disconnect()
            await waitAsync(0.2)
            check(h.sdk.commands.count == sent, "38a: with nothing connected Disconnect MUST send nothing to the glasses")
        }
        do { // The glasses never answer the close.
            let h = await makeHarness()
            defer { h.cleanup() }
            let calls = h.sdk.disconnectCalls
            h.sdk.asyncCommandDelayMs = 60_000
            h.session.disconnect()
            await waitAsync(6.9) // JOAT waits 6.5 s: the SDK gives the command being sent and the close 3 s each
            check(h.sdk.disconnectCalls == calls + 1 && !h.session.hasAuthenticatedPair,
                  "38b: glasses that never answer MUST still be let go (calls=\(h.sdk.disconnectCalls - calls))")
        }
        do { // One temple drops while the page is closing. The SDK then ends the whole pair.
            let h = await makeHarness()
            defer { h.cleanup() }
            let calls = h.sdk.disconnectCalls, tries = h.sdk.connectAttempts.count
            h.sdk.asyncCommandDelayMs = 300
            h.session.disconnect()
            lost(h.sdk)
            await waitAsync(0.8)
            check(h.sdk.disconnectCalls == calls + 1 && !h.session.hasAuthenticatedPair && h.sdk.connectAttempts.count == tries,
                  "38c: a temple lost during Disconnect MUST NOT bring the pair back (calls=\(h.sdk.disconnectCalls - calls), tries=\(h.sdk.connectAttempts.count - tries))")
        }
        do { // The wearer changes their mind.
            let h = await makeHarness()
            defer { h.cleanup() }
            JOATSettings.shared.enterprise.upsertSavedPair(SavedG2EndpointRecord(serialNumber: harnessSerial,
                leftUUID: h.leftID.uuidString, rightUUID: UUID().uuidString, lastConnectedAt: Date()))
            defer { JOATSettings.shared.enterprise.removeSavedPair(for: harnessSerial) }
            h.session.notifyBluetoothState(.poweredOn)
            let calls = h.sdk.disconnectCalls, tries = h.sdk.connectAttempts.count
            h.sdk.asyncCommandDelayMs = 200
            h.session.disconnect()
            h.session.connect(serialNumber: harnessSerial)
            await waitAsync(0.7)
            check(h.sdk.disconnectCalls == calls + 1 && h.sdk.connectAttempts.count == tries + 1,
                  "38d: Connect during Disconnect MUST win: one disconnect, then one connect (disconnects=\(h.sdk.disconnectCalls - calls), connects=\(h.sdk.connectAttempts.count - tries))")
        }
        do { // Nothing was ever connected.
            let h = await makeHarness()
            h.cleanup()
            await waitAsync(0.2)
            let sent = h.sdk.commands.count
            h.session.disconnect()
            h.session.disconnect()
            await waitAsync(0.1)
            check(h.sdk.commands.count == sent && h.session.overallPhase == .disconnected, "38e: Disconnect without a session MUST be harmless")
        }
        // Rule for any order of events: after Disconnect the glasses are let go, with no page left open and nothing reconnecting.
        for seed in 1...20 {
            var rng = UInt64(seed) &* 0x9E37_79B9_7F4A_7C15
            func roll(_ n: Int) -> Int { rng ^= rng << 13; rng ^= rng >> 7; rng ^= rng << 17; return Int(rng % UInt64(n)) }
            let h = await makeHarness()
            var pageOpenAtDisconnect: [Bool] = [], dropped = false, steps: [String] = []
            h.sdk.onNativeDisconnect = { pageOpenAtDisconnect.append(h.sdk.hasActivePage) }
            h.sdk.asyncCommandDelayMs = Double(roll(4)) * 40
            for _ in 0..<roll(4) {
                h.link.send(["kind": "hud.list", "title": "MESSAGES", "requestId": "s\(roll(99))", "items": ["a", "b"], "selectable": true, "hint": "x"])
                await waitAsync(Double(roll(4)) * 0.02)
            }
            h.session.disconnect()
            let tries = h.sdk.connectAttempts.count
            for _ in 0..<5 {
                switch roll(5) {
                case 0: steps.append("again"); h.session.disconnect()
                case 1: steps.append("lost"); dropped = true; h.sdk.hasActivePage = false; lost(h.sdk)
                case 2: steps.append("front"); h.session.handleAppDidBecomeActive()
                case 3: steps.append("check"); h.session.checkLink(reason: "test")
                default: steps.append("draw"); h.link.send(["kind": "hud.list", "title": "MAIL", "requestId": "m", "items": ["c"], "selectable": true, "hint": "x"])
                }
                await waitAsync(Double(roll(3)) * 0.02)
            }
            await waitAsync(1.0)
            check(!h.session.hasAuthenticatedPair && !h.sdk.hasActivePage && h.sdk.connectAttempts.count == tries
                    && pageOpenAtDisconnect.first == false && !pageOpenAtDisconnect.contains(true),
                  "38f seed \(seed): both sides let go, page closed, no reconnect (dropped=\(dropped), pageOpen=\(pageOpenAtDisconnect), tries=\(h.sdk.connectAttempts.count - tries), steps=\(steps))")
            check(h.sdk.protocolViolations.isEmpty, "38f seed \(seed): no SDK rule broken (\(h.sdk.protocolViolations.prefix(3)))")
            h.cleanup()
        }
    }

    print("\n=== TEST 39: One side missing says which side, and never connects half a pair ===")
    do {
        let sn = "S200G2TEST0279"
        for found in [EnterpriseTempleSide.left, .right] {
            let suite = "joat.test.39.\(UUID().uuidString)"
            let defs = UserDefaults(suiteName: suite)!
            let dir = FileManager.default.temporaryDirectory.appendingPathComponent(suite)
            try! FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            defer { defs.removePersistentDomain(forName: suite); try? FileManager.default.removeItem(at: dir) }
            let store = EnterpriseLicenseStore(documentsDirectory: dir)
            let sig = Data(repeating: 0x33, count: 64).base64EncodedString()
            _ = try! store.saveImportedLicense(jsonData: Data("{\"format\":\"enterprise-sdk-license-v1\",\"app_id\":\"com.joat.brain\",\"licenses\":[{\"sn\":\"\(sn)\",\"signature\":\"\(sig)\"}]}".utf8))
            let sdk = HostileEvenHubMockSDK()
            let mgr = EnterpriseG2SessionManager(licenseStore: store, settings: JOATSettings(defaults: defs),
                sdkFactory: { _, _, _, onEv, _, onHub, _ in sdk.onEvent = onEv; sdk.onEvenHubEvent = onHub; return sdk },
                initialBluetoothState: .poweredOn, foregroundActiveProvider: { true }, preConnectDiscoveryTimeout: 0.1)
            mgr.bootIfPossible()
            mgr.connect(serialNumber: sn)
            sdk.onEvent?(EnterpriseConnectionEvent(namespace: EnterpriseG2SessionManager.namespace, serialNumber: sn, side: found,
                endpointID: UUID(), sessionGeneration: 0, attemptGeneration: nil, phase: .discovered, failure: nil))
            await waitAsync(0.4)
            let missing = found == .left ? "right" : "left"
            check(sdk.connectAttempts.isEmpty && sdk.isScanningNow, "39 \(found.rawValue) only: half a pair MUST NOT be connected, and the search MUST go on")
            check(mgr.lastError?.contains(missing) == true && mgr.lastError?.contains("no other phone or app") == true,
                  "39 \(found.rawValue) only: the message MUST name the missing \(missing) side (\(mgr.lastError ?? "none"))")
            mgr.disconnect()
            check(!sdk.isScanningNow && mgr.overallPhase == .disconnected, "39 \(found.rawValue) only: Disconnect MUST end the search")
        }
    }

    print("\n=== TEST 40: Close JOAT is final; only a firmware start or the phone opens JOAT again ===")
    do {
        // https://hub.evenrealities.com/docs/enterprise/evenhub: "`exit`, `abnormalExit`: The page exits." Nothing there
        // asks the host to open another page. JOAT used to reopen after every exit it had not asked for, so Close on
        // Close JOAT never stuck. Now only an abnormal exit or a failed page is recovered.
        func pageOpens(_ sdk: HostileEvenHubMockSDK) -> Int { sdk.commands.filter { $0.name == "createPage" || $0.name == "rebuildPage" }.count }
        for source in ["rightGlasses", "leftGlasses", "ring", "unspecified"] {
            let h = await makeHarness(micMode: "glasses")
            defer { h.cleanup() }
            var hb: UInt32 = 10
            let disconnects = h.sdk.disconnectCalls
            h.sdk.commands.removeAll()
            sendHub(h.sdk, leftID: h.leftID, phase: "closed", event: "exit",
                    details: ["kind": "system", "source": source, "exitReasonCode": 0, "widgetId": 11417, "pageSessionId": 1], hb: &hb)
            await waitAsync(1.3) // past the first two recovery delays (0.25 s, 0.9 s)
            check(pageOpens(h.sdk) == 0 && !h.session.scheduler.hasPageLease,
                  "40a \(source): Close chosen on the glasses MUST NOT be followed by any page (cmds=\(h.sdk.commands.map(\.name)))")
            check(h.session.isReady && h.sdk.disconnectCalls == disconnects && h.session.hasAuthenticatedPair,
                  "40a \(source): the Bluetooth link MUST stay up after Close (ready=\(h.session.isReady), disconnects=\(h.sdk.disconnectCalls - disconnects))")
            // The firmware's start signal opens JOAT again: one page, no more.
            sendHub(h.sdk, leftID: h.leftID, phase: "input", event: "menuStartup", details: ["widgetId": 11417], hb: &hb)
            for _ in 0..<100 where !h.session.scheduler.isPageActive { await waitAsync(0.01) }
            await waitAsync(0.3)
            check(pageOpens(h.sdk) == 1 && h.session.scheduler.isPageActive,
                  "40b \(source): the firmware's start signal MUST create exactly one page (opens=\(pageOpens(h.sdk)))")
            check(h.sdk.protocolViolations.isEmpty, "40b \(source): no SDK rule broken (\(h.sdk.protocolViolations.prefix(3)))")
        }
        do { // Every screen goes through one presenter that creates a page when none is open. After a Close
             // from the glasses, nothing the app pushes on its own may do that.
            let h = await makeHarness(micMode: "on_demand")
            defer { h.cleanup() }
            var hb: UInt32 = 15
            h.sdk.commands.removeAll()
            sendHub(h.sdk, leftID: h.leftID, phase: "closed", event: "exit",
                    details: ["kind": "system", "source": "rightGlasses", "exitReasonCode": 0, "widgetId": 11417, "pageSessionId": 1], hb: &hb)
            await waitAsync(0.3)
            h.link.send(["kind": "hud.notifications", "cards": [["app": "Messages", "title": "Dana", "body": "On my way"]]])
            h.link.homeStatusChanged()
            h.link.send(["kind": "hud.text", "containerId": 1, "text": "Reminder due"])
            h.link.send(["kind": "assistant.overlay", "operation": "replace", "text": "It is 9 PM.", "answersWearer": true])
            h.link.send(["kind": "hud.rebuild"])
            h.link.send(["kind": "audio.control", "open": true, "source": "glasses"])
            await waitAsync(1.3)
            check(pageOpens(h.sdk) == 0 && !h.session.scheduler.hasPageLease,
                  "40e: notifications, status changes, text, assistant replies and a rebuild MUST NOT reopen JOAT after Close (cmds=\(h.sdk.commands.map(\.name)))")
            check(!h.sdk.commands.contains(where: { $0.name == "audioControl" }), "40e: the glasses mic MUST stay off with no page (cmds=\(h.sdk.commands.map(\.name)))")
            sendHub(h.sdk, leftID: h.leftID, phase: "input", event: "menuStartup", details: ["widgetId": 11417], hb: &hb)
            for _ in 0..<100 where !h.session.scheduler.isPageActive { await waitAsync(0.01) }
            await waitAsync(0.3)
            check(pageOpens(h.sdk) == 1 && h.session.scheduler.isPageActive, "40e: the firmware's start signal MUST still open JOAT afterwards (opens=\(pageOpens(h.sdk)))")
            check(h.sdk.protocolViolations.isEmpty, "40e: no SDK rule broken (\(h.sdk.protocolViolations.prefix(3)))")
        }
        do { // Opening from the phone still works after Close.
            let h = await makeHarness(micMode: "on_demand")
            defer { h.cleanup() }
            var hb: UInt32 = 20
            h.sdk.commands.removeAll()
            sendHub(h.sdk, leftID: h.leftID, phase: "closed", event: "exit",
                    details: ["kind": "system", "source": "rightGlasses", "exitReasonCode": 0, "widgetId": 11417, "pageSessionId": 1], hb: &hb)
            await waitAsync(0.5)
            check(pageOpens(h.sdk) == 0, "40c: still nothing after Close (cmds=\(h.sdk.commands.map(\.name)))")
            h.session.restoreWorkspaceOnGlasses() // the phone's "Refresh Glasses Display" button
            for _ in 0..<100 where !h.session.scheduler.isPageActive { await waitAsync(0.01) }
            check(pageOpens(h.sdk) == 1 && h.session.scheduler.isPageActive, "40c: the phone MUST still be able to open JOAT (opens=\(pageOpens(h.sdk)))")
        }
        do { // A timeout only changes visibility. Explicit Close persists until an explicit restart.
            let h = await makeHarness(micMode: "on_demand")
            defer { h.cleanup() }
            var hb: UInt32 = 40
            h.sdk.commands.removeAll()
            sendHub(h.sdk, leftID: h.leftID, phase: "closed", event: "exit",
                    details: ["kind": "system", "source": "rightGlasses", "exitReasonCode": 0, "widgetId": 11417, "pageSessionId": 1], hb: &hb)
            await waitAsync(0.4)
            sendHub(h.sdk, leftID: h.leftID, phase: "input", event: "timeoutPageEnter", details: ["value": 0], hb: &hb)
            await waitAsync(0.4)
            check(pageOpens(h.sdk) == 0, "40f: the glasses going to sleep after Close MUST NOT draw anything (cmds=\(h.sdk.commands.map(\.name)))")
            sendHub(h.sdk, leftID: h.leftID, phase: "input", event: "timeoutPageExit", details: ["value": 1], hb: &hb)
            await waitAsync(0.4)
            check(pageOpens(h.sdk) == 0 && h.session.scheduler.closedByWearer,
                  "40f: a timeout exit alone cannot undo the wearer's explicit Close")
            sendHub(h.sdk, leftID: h.leftID, phase: "input", event: "menuStartup", details: ["widgetId": 11417], hb: &hb)
            for _ in 0..<100 where !h.session.scheduler.isPageActive { await waitAsync(0.01) }
            await waitAsync(0.3)
            check(pageOpens(h.sdk) == 1 && h.session.scheduler.isPageActive && !h.session.scheduler.closedByWearer,
                  "40f: an explicit start after a timeout must open exactly one page")
            check(h.sdk.protocolViolations.isEmpty, "40f: no SDK rule broken (\(h.sdk.protocolViolations.prefix(3)))")
            // Waking again with JOAT's page already up sends nothing (Even: the notices never change page ownership).
            let before = h.sdk.commands.count
            sendHub(h.sdk, leftID: h.leftID, phase: "input", event: "timeoutPageEnter", details: ["value": 0, "pageSessionId": h.sdk.pageSessionID], hb: &hb)
            sendHub(h.sdk, leftID: h.leftID, phase: "input", event: "timeoutPageExit", details: ["value": 1, "pageSessionId": h.sdk.pageSessionID], hb: &hb)
            await waitAsync(0.5)
            check(h.sdk.commands.count == before, "40f: wake with a live page MUST send nothing (cmds=\(h.sdk.commands.dropFirst(before).map(\.name)))")
        }
        do { // Negative controls: a page the glasses ended abnormally, or that failed, is still brought back.
            for (phase, event) in [("closed", "abnormalExit"), ("failed", nil as String?)] {
                let h = await makeHarness(micMode: "on_demand")
                defer { h.cleanup() }
                var hb: UInt32 = 30
                h.sdk.commands.removeAll()
                sendHub(h.sdk, leftID: h.leftID, phase: phase, event: event,
                        details: ["kind": "system", "source": "unspecified", "exitReasonCode": 3, "widgetId": 11417, "pageSessionId": 1], hb: &hb)
                for _ in 0..<150 where pageOpens(h.sdk) == 0 { await waitAsync(0.01) }
                check(pageOpens(h.sdk) >= 1, "40d \(phase)/\(event ?? "nil"): a page JOAT did not close on purpose and the wearer did not exit MUST come back (cmds=\(h.sdk.commands.map(\.name)))")
            }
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
