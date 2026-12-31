import XCTest
import AVFoundation
import Combine
@testable import JOATBrain
#if canImport(EvenDevicesSDK)
import EvenDevicesSDK
#endif

private struct SeededRNG {
    private var state: UInt64

    init(seed: UInt64) {
        self.state = seed == 0 ? 0x9E3779B97F4A7C15 : seed
    }

    mutating func nextUInt64() -> UInt64 {
        state &+= 0x9E3779B97F4A7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58476D1CE4E5B9
        z = (z ^ (z >> 27)) &* 0x94D049BB133111EB
        return z ^ (z >> 31)
    }

    mutating func nextInt(_ range: ClosedRange<Int>) -> Int {
        let span = UInt64(range.upperBound - range.lowerBound + 1)
        return range.lowerBound + Int(nextUInt64() % span)
    }

    mutating func nextBool() -> Bool {
        (nextUInt64() & 1) == 1
    }

    mutating func randomUTF8String(length: Int) -> String {
        let pool: [String] = [
            "A", "z", "0", " ", "\n", "\u{0000}",
            "é", "ñ", "ü", "—", "…", "→",
            "中", "文", "日", "本",
            "🚀", "👨‍👩‍👧‍👦", "☕️", "🇺🇸"
        ]
        var out = ""
        for _ in 0..<length {
            out += pool[nextInt(0...(pool.count - 1))]
        }
        return out
    }
}

private final class SilentPluginLink: PluginLink {
    func send(_ object: [String: Any]) {}
}

/// Boxes that share space with the JOAT conversation or with the header.
private func boxesUnderConversation(_ page: [String: Any]) -> [String] {
    let boxes = ["textObjects", "listObjects", "imageObjects"].flatMap { page[$0] as? [[String: Any]] ?? [] }.map { box -> (name: String, frame: CGRect) in
        func n(_ key: String) -> Int { box[key] as? Int ?? 0 }
        return (box["containerName"] as? String ?? "", CGRect(x: n("xPosition"), y: n("yPosition"), width: n("width"), height: n("height")))
    }
    func isOnTop(_ name: String) -> Bool { name == "conversation" || name.hasPrefix("hdr-") }
    let onTop = boxes.filter { isOnTop($0.name) }
    return boxes.filter { box in !isOnTop(box.name) && onTop.contains { $0.frame.intersects(box.frame) } }.map(\.name)
}

@MainActor
private final class MockXCTestG2SDK: G2NativeSDKProtocol {
    var onEvent: ((EnterpriseConnectionEvent) -> Void)?
    var onBusinessEvent: ((EnterpriseBusinessFrameEvent) -> Void)?
    var onEvenHubEvent: ((EnterpriseHubEvent) -> Void)?
    var onPageShutdown: (() -> Void)?
    var holdNext: String?
    var heldCommand: ((Result<[String: Any], EnterpriseCommandError>) -> Void)?
    var onOtaEvent: ((EnterpriseOtaProgressEvent) -> Void)?

    var holdClockSync = false
    var heldSync: ((Result<Void, Error>) -> Void)?
    var syncTimeCalls = 0
    var connectedSerials: [String] = []
    var endpointRequests: [(UUID?, UUID?)] = []
    var sentCommands: [(name: String, parameters: [String: Any])] = []
    var busyTriggerOnceForCommand: String?
    /// The SDK turns these down before sending them, so the page that was open stays open and no page event follows.
    var refuse: (command: String, error: EnterpriseCommandError, times: Int)?
    var failNextAudioWithNotReadyCount = 0
    /// Hardware rule from the Dec 22 log: a picture sent while the 4-mic stream runs times out.
    var audioStreaming = false
    var imagesWhileStreaming = 0

    /// Real beta.17 emits opening before delivering any page input.
    func openPage(_ page: UInt32 = 1, generation: UInt64 = 1) {
        onEvenHubEvent?(EnterpriseHubEvent(namespace: EnterpriseG2SessionManager.namespace,
            serialNumber: "G2SN0012345678", endpointID: UUID(), side: "left",
            sessionGeneration: generation, attemptGeneration: 1,
            operation: UInt64(page), phase: "opening", event: nil, failure: nil,
            heartbeatCount: 0, details: ["pageSessionId": page]))
    }

    func updateLicensesData(_ jsonData: Data) throws {}
    private(set) var scanCalls = 0
    private(set) var isScanning = false
    func scan() { scanCalls += 1; isScanning = true }
    func stopScan() { isScanning = false }
    func connectG2(serialNumber: String, leftEndpoint: UUID?, rightEndpoint: UUID?) {
        connectedSerials.append(serialNumber)
        endpointRequests.append((leftEndpoint, rightEndpoint))
    }
    func disconnect() {}

    func syncTime(completion: @escaping (Result<Void, Error>) -> Void) {
        syncTimeCalls += 1
        if holdClockSync {
            heldSync = completion
            return
        }
        completion(.success(()))
    }

    func executeEvenHubCommand(
        name: String,
        parameters: [String: Any],
        completion: @escaping (Result<[String: Any], EnterpriseCommandError>) -> Void
    ) {
        sentCommands.append((name, parameters))
        if name == holdNext {
            holdNext = nil
            precondition(heldCommand == nil)
            heldCommand = completion
            return
        }
        if name == "shutdownPage" { onPageShutdown?() }
        if name == "audioControl",
           (parameters["enabled"] as? Bool) == true,
           failNextAudioWithNotReadyCount > 0 {
            failNextAudioWithNotReadyCount -= 1
            completion(.failure(.notReady))
            return
        }
        if let refusal = refuse, refusal.command == name, refusal.times > 0 {
            refuse?.times -= 1
            completion(.failure(refusal.error))
            return
        }
        if busyTriggerOnceForCommand == name {
            busyTriggerOnceForCommand = nil
            completion(.failure(.busy))
            return
        }
        if name == "createPage" { audioStreaming = false } // A new SDK page starts with audio off.
        if name == "audioControl" { audioStreaming = (parameters["enabled"] as? Bool) == true }
        if name == "updateImage", audioStreaming { imagesWhileStreaming += 1 }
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
}

private final class MacRelayStub: URLProtocol {
    static var responses: [(Int, String)] = []
    static var routes: [String] = []
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        guard let url = request.url, url.host == "mini.example.ts.net",
              request.httpMethod == "GET" || (request.httpMethod == "POST" && ["/messages/v1/send", "/terminal/v1/config"].contains(url.path)),
              !Self.responses.isEmpty else {
            client?.urlProtocol(self, didFailWithError: URLError(.cannotConnectToHost))
            return
        }
        Self.routes.append(url.path)
        let (code, body) = Self.responses.removeFirst()
        let response = HTTPURLResponse(url: url, statusCode: code, httpVersion: nil, headerFields: nil)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(body.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}
}

@MainActor
final class EnterpriseG2HMITests: XCTestCase {
    func testSystemSharingDoesNotInferPermissionFromConnectionOrOtherTemple() {
        var snap = EnterpriseSystemBluetoothSnapshot()
        XCTAssertEqual(snap.rightSharing, "Unavailable")
        snap.rightConnectedInIOS = true
        XCTAssertEqual(snap.rightSharing, "Unavailable")
        snap.rightNotificationAccess = true
        XCTAssertEqual(snap.rightSharing, "Authorized")
        XCTAssertEqual(snap.leftSharing, "Unavailable")
        snap.leftConnectedInIOS = true
        snap.leftNotificationAccess = false
        XCTAssertEqual(snap.leftSharing, "Not authorized")
        snap.rightConnectedInIOS = false
        XCTAssertEqual(snap.rightSharing, "Unavailable")
    }

    func testBluetoothContextRedactsUnknownPortsAndSeparatesAudioProfiles() {
        XCTAssertEqual(KeepAlive.audioProfile(inputs: [], outputs: [.bluetoothA2DP]),
                       "audioIn=none audioOut=a2dp")
        XCTAssertEqual(KeepAlive.audioProfile(inputs: [.bluetoothHFP], outputs: [.bluetoothHFP]),
                       "audioIn=hfp audioOut=hfp")
        XCTAssertEqual(KeepAlive.audioProfile(inputs: [.builtInMic], outputs: [.bluetoothLE, .init(rawValue: "Private Name")]),
                       "audioIn=builtIn audioOut=le,other")
    }

    func testExportKeepsPageStateBeforeSDKInvalidatesThenDisconnects() async throws {
        try await withControls { h in
            h.emit(nil, phase: "heartbeat")
            h.sdk.onEvenHubEvent?(EnterpriseHubEvent(namespace: EnterpriseG2SessionManager.namespace,
                serialNumber: h.serial, endpointID: h.left, side: "left", sessionGeneration: 7,
                attemptGeneration: 1, operation: 42, phase: "failed", event: nil,
                failure: "disconnected", heartbeatCount: 0, details: ["pageSessionId": 42]))
            XCTAssertTrue(h.session.hasAuthenticatedPair)
            XCTAssertEqual(h.session.heartbeatCount, 0)
            h.connection(.disconnected)
            XCTAssertFalse(h.session.hasAuthenticatedPair)
            let url = await Log.exportShareURLAsync(fallbackLines: [])
            let text = try String(contentsOf: url, encoding: .utf8)
            let loss = try XCTUnwrap(text.split(separator: "\n").last { $0.contains("edge=lost ") })
            XCTAssertTrue(loss.contains("beforePageInvalidation=["))
            XCTAssertTrue(loss.contains("heartbeat=1 "))
            XCTAssertTrue(loss.contains("heartbeat=0 "))
        }
    }

    func testFirstOutageSurvivesRetriesAndPartialReady() {
        var state = EnterpriseG2SessionManager.Outage()
        XCTAssertEqual(state.observe(.disconnected, pair: true, wasReady: true), "lost")
        XCTAssertEqual(state.observe(.failed, pair: false, wasReady: false), "firstFailure")
        for _ in 0..<150 {
            XCTAssertNil(state.observe(.disconnected, pair: true, wasReady: false))
            XCTAssertNil(state.observe(.ready, pair: false, wasReady: false))
            XCTAssertNil(state.observe(.failed, pair: false, wasReady: false))
        }
        XCTAssertEqual(state.observe(.ready, pair: true, wasReady: false), "recovered")
        XCTAssertNil(state.observe(.ready, pair: true, wasReady: true))
        XCTAssertEqual(state.observe(.disconnected, pair: true, wasReady: true), "lost")
    }

    func testNoteRecoveryUsesActiveSourceAndRespectsWearerClose() async throws {
        var starts = 0
        try await withControls(prepare: { link in
            link.recordingMicSource = { "phone" }
            link.phoneMicStarterOverrideForTesting = { starts += 1; return true }
        }) { h in
            let recovery: [String: Any] = ["kind": "audio.control", "open": true, "source": "phone",
                                           "reason": "quicknotes", "recoverStalledInput": true]
            XCTAssertEqual(starts, 1)
            h.link.send(["kind": "policy.set", "micMode": "glasses"])
            XCTAssertEqual(starts, 1)
            h.link.send(recovery)
            XCTAssertEqual(starts, 2)
            h.link.recordingMicSource = { nil }
            h.link.send(recovery)
            XCTAssertEqual(starts, 2)
            h.emit("exit", "temple", phase: "closed")
            h.link.send(["kind": "audio.control", "open": false])
            h.link.send(["kind": "policy.set", "micMode": "phone"])
            XCTAssertEqual(starts, 2)
        }
    }

    func testWearerExitDuringOrAfterRefusedRebuildStaysClosed() async throws {
        for exitFirst in [true, false] {
            try await withControls { h in
                for _ in 0..<200 where h.session.scheduler.hasPendingWork { try await Task.sleep(for: .milliseconds(10)) }
                h.sdk.holdNext = "rebuildPage"
                h.link.send(["kind": "hud.list", "title": "MAIL", "requestId": "mail-1",
                             "items": ["First", "Second"], "selectable": true, "hint": "tap"])
                for _ in 0..<150 where h.sdk.heldCommand == nil { try await Task.sleep(for: .milliseconds(10)) }
                let finish = try XCTUnwrap(h.sdk.heldCommand)
                h.sdk.heldCommand = nil
                if exitFirst {
                    // SDK sends scoped exit before it completes the interrupted command.
                    h.emit("exit", phase: "closed")
                    finish(.failure(.disconnected))
                } else {
                    // The existing page survives immediate rejection. Exit during its backoff.
                    finish(.failure(.invalidArguments))
                    h.emit("exit", phase: "closed")
                }
                let count = h.sdk.sentCommands.count
                try await Task.sleep(for: .milliseconds(550))
                XCTAssertTrue(h.session.scheduler.closedByWearer)
                XCTAssertFalse(h.session.scheduler.hasPageLease)
                XCTAssertEqual(h.sdk.sentCommands.count, count)
                h.emit("menuStartup", page: nil)
                for _ in 0..<150 where !h.session.scheduler.isPageActive { try await Task.sleep(for: .milliseconds(10)) }
                XCTAssertTrue(h.session.scheduler.isPageActive)
            }
        }
    }

    func testOldClockSyncCannotCompleteAReplacementSDKWithSameGeneration() async throws {
        let cases: [(Bool, EnterpriseTempleSide?)] = [
            (true, nil), (false, nil), (true, .left), (true, .right), (false, .left), (false, .right)
        ]
        for (automatic, lateSide) in cases {
            let name = UUID().uuidString
            let prefs = try XCTUnwrap(UserDefaults(suiteName: name))
            let dir = FileManager.default.temporaryDirectory.appendingPathComponent(name)
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            defer { prefs.removePersistentDomain(forName: name); try? FileManager.default.removeItem(at: dir) }
            let store = EnterpriseLicenseStore(documentsDirectory: dir, bundle: .main)
            let sn = "G2SN0012345678"
            _ = try store.saveImportedLicense(jsonData: JSONSerialization.data(withJSONObject: [
                "format": "enterprise-sdk-license-v1", "app_id": "com.joat.brain",
                "licenses": [["sn": sn, "signature": Data(repeating: 22, count: 64).base64EncodedString()]]
            ]))
            let settings = JOATSettings(defaults: prefs)
            settings.enterprise.autoConnectSavedPair = true
            settings.enterprise.autoSyncTimeOnConnect = automatic
            settings.enterprise.upsertSavedPair(SavedG2EndpointRecord(serialNumber: sn,
                leftUUID: UUID().uuidString, rightUUID: UUID().uuidString, lastConnectedAt: Date()))
            var owners: [MockXCTestG2SDK] = []
            var pending: [DispatchWorkItem] = []
            let session = EnterpriseG2SessionManager(licenseStore: store, settings: settings,
                sdkFactory: { _, _, _, connection, _, _, _ in
                    let sdk = MockXCTestG2SDK()
                    sdk.onEvent = connection
                    sdk.holdClockSync = true
                    owners.append(sdk)
                    return sdk
                }, initialBluetoothState: .poweredOn, foregroundActiveProvider: { true },
                preConnectDiscoveryTimeout: 0, scheduleConnectionWork: { _, item in pending.append(item) })
            var restores = 0
            session.onPairReady = { _ in restores += 1 }
            session.onRestoreWorkspace = { restores += 1 }
            session.bootIfPossible()
            defer { session.disconnect() }
            func event(_ phase: EnterpriseConnectionPhase, _ generation: UInt64, _ reason: String? = nil,
                       side: EnterpriseTempleSide? = nil) {
                owners.last?.onEvent?(EnterpriseConnectionEvent(namespace: EnterpriseG2SessionManager.namespace,
                    serialNumber: sn, side: side, endpointID: nil,
                    sessionGeneration: generation, attemptGeneration: 1, phase: phase, failure: reason))
            }
            func startSync() async throws -> (Result<Void, Error>) -> Void {
                event(.ready, 1)
                if !automatic { session.syncClockNow() }
                for _ in 0..<100 where owners.last?.heldSync == nil { try await Task.sleep(for: .milliseconds(10)) }
                return try XCTUnwrap(owners.last?.heldSync)
            }
            let old = try await startSync()
            XCTAssertTrue(session.hasAuthenticatedPair)
            event(.disconnected, 1)
            event(.connecting, 2, side: .left)
            event(.failed, 2, "connectionFailed", side: .left)
            if let lateSide { event(.disconnected, 2, side: lateSide) }
            event(.disconnected, 2)
            try XCTUnwrap(pending.popLast()).perform()
            for attempt in 1...5 {
                event(.failed, 2, "busy")
                try XCTUnwrap(pending.popLast()).perform()
                XCTAssertEqual(owners.count, attempt < 5 ? 1 : 2, "late side: \(String(describing: lateSide))")
            }
            let current = try await startSync()
            let before = restores
            old(.success(()))
            XCTAssertFalse(session.isReady)
            XCTAssertEqual(restores, before)
            current(.success(()))
            XCTAssertTrue(session.isReady)
            XCTAssertEqual(restores, before + 1)

            // Real handshake progress on another generation invalidates the
            // retired failure. Busy alone must never evict a healthy SDK.
            if automatic && lateSide == nil {
                event(.disconnected, 1)
                event(.connecting, 2, side: .left)
                event(.failed, 2, "connectionFailed", side: .left)
                event(.disconnected, 2)
                try XCTUnwrap(pending.popLast()).perform()
                for _ in 0..<4 {
                    event(.failed, 2, "busy")
                    try XCTUnwrap(pending.popLast()).perform()
                }
                event(.connecting, 3, side: .left)
                event(.enterpriseAuthorizing, 3, side: .left)
                event(.failed, 3, "authorizationNotificationFailed", side: .left)
                event(.disconnected, 3)
                try XCTUnwrap(pending.popLast()).perform()
                for _ in 0..<5 {
                    event(.failed, 3, "busy")
                    try XCTUnwrap(pending.popLast()).perform()
                }
                XCTAssertEqual(owners.count, 2)
            }
        }
    }

    func testClockSyncCannotReopenAClosedWorkspace() async throws {
        try await withControls { h in
            h.emit("exit", "temple", phase: "closed")
            let start = h.sdk.sentCommands.count
            let syncs = h.sdk.syncTimeCalls
            let synced: Result<Void, Error> = await withCheckedContinuation { continuation in
                h.session.syncClockNow { continuation.resume(returning: $0) }
            }
            try synced.get()
            XCTAssertEqual(h.sdk.syncTimeCalls, syncs + 1)
            XCTAssertTrue(h.session.scheduler.closedByWearer)
            XCTAssertFalse(h.session.scheduler.hasPageLease)
            XCTAssertEqual(h.sdk.sentCommands.count, start)
            h.emit("menuStartup", page: nil)
            for _ in 0..<150 where !h.session.scheduler.isPageActive { try await Task.sleep(for: .milliseconds(10)) }
            XCTAssertTrue(h.session.scheduler.isPageActive)
        }
    }

    func testIdlePageDoesNotRefreshClockOrRetireTheLivePage() async throws {
        try await withControls { h in
            let ref = Date()
            h.link.clockNowProviderForTesting = { ref.addingTimeInterval(120) }
            let before = h.sdk.sentCommands.count
            let streaming = h.session.scheduler.isAudioStreaming
            h.emit("timeoutPageEnter", page: nil)
            h.link.runSpineClockMinuteTick()
            h.emit("foregroundExit")
            h.emit("timeoutPageExit", page: nil)
            h.link.runSpineClockMinuteTick()
            XCTAssertEqual(h.sdk.sentCommands.count, before)
            XCTAssertEqual(h.session.scheduler.isAudioStreaming, streaming)
            XCTAssertTrue(h.session.scheduler.isPageActive)
            XCTAssertFalse(h.session.scheduler.closedByWearer)
            h.emit("foregroundEnter")
            h.link.runSpineClockMinuteTick()
            XCTAssertTrue(h.sdk.sentCommands.dropFirst(before).contains {
                $0.name == "updateText" && $0.parameters["containerName"] as? String == "time"
            })
        }
    }

    func testRetiredPageCannotReplayAQueuedMicEnableOrImageRetry() throws {
        let scheduler = G2CommandScheduler()
        let sdk = MockXCTestG2SDK()
        scheduler.executor = sdk.executeEvenHubCommand
        scheduler.setReady(true)
        scheduler.noteHubLifecycleEvent(.active)
        sdk.holdNext = "updateImage"
        scheduler.enqueueImageUpdate(containerId: 20, containerName: "nav-map", bmp4Data: Data([1]))
        let finish = try XCTUnwrap(sdk.heldCommand)
        sdk.heldCommand = nil
        var cancelled = false
        scheduler.enqueueImageUpdate(containerId: 18, containerName: "hdr-right", bmp4Data: Data([2])) {
            if case .failure(.cancelled) = $0 { cancelled = true }
        }
        scheduler.enqueueAudioControl(enabled: true)
        scheduler.noteHubLifecycleEvent(.failed, failure: "busy")
        finish(.failure(.busy))
        XCTAssertTrue(cancelled)
        XCTAssertFalse(scheduler.hasPendingWork)
        scheduler.enqueuePage(name: "createPage", parameters: [:])
        XCTAssertEqual(sdk.sentCommands.map(\.name), ["updateImage", "createPage"])
        XCTAssertFalse(scheduler.isAudioStreaming)
    }

    func testClosedPageSurvivesBluetoothRecoveryUntilExplicitStart() async throws {
        try await withControls { h in
            h.emit("exit", "temple", phase: "closed")
            XCTAssertTrue(h.session.scheduler.closedByWearer)
            let requests = { h.sdk.sentCommands.filter { $0.name == "createPage" }.count }
            let before = requests()
            h.connection(.disconnected)
            h.connection(.ready, generation: 8)
            h.emit("timeoutPageEnter", page: nil, generation: 8)
            h.emit("timeoutPageExit", page: nil, generation: 8)
            try await Task.sleep(for: .milliseconds(300))
            XCTAssertTrue(h.session.isReady)
            XCTAssertTrue(h.session.scheduler.closedByWearer)
            XCTAssertEqual(requests(), before)
            h.emit("menuStartup", page: nil, generation: 8)
            for _ in 0..<150 where requests() == before { try await Task.sleep(for: .milliseconds(10)) }
            XCTAssertFalse(h.session.scheduler.closedByWearer)
            XCTAssertEqual(requests(), before + 1)
        }
    }

    func testLockedRecoveryYieldsToSDKOnUnlockAndKeepsBothEndpointsUntilReady() async throws {
        let name = "joat-ble-" + UUID().uuidString
        let prefs = try XCTUnwrap(UserDefaults(suiteName: name))
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(name)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { prefs.removePersistentDomain(forName: name); try? FileManager.default.removeItem(at: dir) }
        let store = EnterpriseLicenseStore(documentsDirectory: dir, bundle: .main)
        let sn = "G2SN0012345678"
        _ = try store.saveImportedLicense(jsonData: JSONSerialization.data(withJSONObject: [
            "format": "enterprise-sdk-license-v1", "app_id": "com.joat.brain",
            "licenses": [["sn": sn, "signature": Data(repeating: 22, count: 64).base64EncodedString()]]
        ]))
        let settings = JOATSettings(defaults: prefs)
        settings.enterprise.autoConnectSavedPair = true
        let sdk = MockXCTestG2SDK()
        var foreground = false
        var timers: [(TimeInterval, DispatchWorkItem)] = []
        let session = EnterpriseG2SessionManager(licenseStore: store, settings: settings,
            sdkFactory: { _, _, _, connection, _, _, _ in sdk.onEvent = connection; return sdk },
            initialBluetoothState: .poweredOn, foregroundActiveProvider: { foreground },
            scheduleConnectionWork: { timers.append(($0, $1)) })
        session.bootIfPossible()
        defer { session.disconnect() }
        let left = UUID(), right = UUID()
        var notices: [Bool] = []
        session.onNeedsForeground = { notices.append($0) }
        func event(_ phase: EnterpriseConnectionPhase, _ side: EnterpriseTempleSide?, _ generation: UInt64, _ reason: String? = nil) {
            sdk.onEvent?(EnterpriseConnectionEvent(namespace: EnterpriseG2SessionManager.namespace,
                serialNumber: sn, side: side, endpointID: side == nil ? nil : (side == .left ? left : right),
                sessionGeneration: generation, attemptGeneration: 1, phase: phase, failure: reason))
        }
        event(.discovered, .left, 0)
        event(.discovered, .right, 0)
        session.connect(serialNumber: sn)
        event(.ready, nil, 1)
        XCTAssertTrue(session.isReady)
        let prior = sdk.endpointRequests.count
        event(.disconnected, nil, 1)
        event(.waitingForForeground, nil, 1)
        event(.disconnected, .right, 1)
        XCTAssertTrue(session.isConnectInProgressOrRetrying, "A retired side cannot release Even's foreground request")
        // iOS can notify the host before Even's foreground observer resumes the held pair.
        foreground = true
        session.handleAppDidBecomeActive()
        try XCTUnwrap(timers.popLast()).1.perform()
        XCTAssertEqual(sdk.endpointRequests.count, prior, "Unlock must leave the held request with Even")
        event(.connecting, .left, 2)
        XCTAssertEqual(session.leftPhase, .connecting)
        event(.failed, .left, 2, "connectionFailed")
        event(.disconnected, nil, 2)
        event(.connecting, .right, 2)
        event(.enterpriseAuthorizing, .left, 2)
        XCTAssertFalse(session.isConnectInProgressOrRetrying)
        XCTAssertEqual(session.leftPhase, .disconnected)
        XCTAssertEqual(session.rightPhase, .disconnected)
        session.connect(serialNumber: sn)
        event(.failed, .right, 3, "authorizationNotificationFailed")
        event(.disconnected, nil, 3)
        session.connect(serialNumber: sn)
        XCTAssertEqual(sdk.endpointRequests.last?.0, left)
        event(.connecting, .left, 4)
        event(.ready, .left, 4)
        event(.failed, .right, 4, "connectionFailed")
        event(.disconnected, nil, 4)
        session.connect(serialNumber: sn)
        XCTAssertEqual(sdk.endpointRequests.last?.0, left, "A failed lookup handshake cannot clear recovery")
        XCTAssertEqual(sdk.endpointRequests.last?.1, right)
        event(.ready, nil, 5)
        XCTAssertTrue(session.isReady)
        foreground = false
        let count = sdk.endpointRequests.count
        event(.disconnected, nil, 5)
        event(.waitingForForeground, nil, 5)
        event(.disconnected, .left, 5)
        let fallback = try XCTUnwrap(timers.popLast())
        XCTAssertEqual(fallback.0, 0.12)
        event(.failed, nil, 5, "busy")
        _ = session.checkLink(reason: "locked watchdog")
        XCTAssertFalse(fallback.1.isCancelled, "Unrelated busy must preserve the locked fallback")
        fallback.1.perform()
        XCTAssertEqual(sdk.endpointRequests.count, count + 1)
        XCTAssertNil(sdk.endpointRequests.last?.0, "Locked fallback must stay available")
        event(.connecting, .left, 6)
        event(.failed, .left, 6, "connectionFailed")
        event(.disconnected, nil, 6)
        foreground = true
        session.handleAppDidBecomeActive()
        XCTAssertNil(sdk.endpointRequests.last?.0, "Whole-pair ready cleared the streak")

        event(.ready, nil, 7)
        foreground = false
        event(.disconnected, nil, 7)
        event(.waitingForForeground, nil, 7)
        let lockedFallback = try XCTUnwrap(timers.popLast())
        foreground = true
        let beforeBusy = sdk.endpointRequests.count
        session.handleAppDidBecomeActive()
        event(.failed, nil, 7, "busy")
        lockedFallback.1.perform()
        XCTAssertEqual(sdk.endpointRequests.count, beforeBusy)
        let retry = try XCTUnwrap(timers.popLast())
        XCTAssertEqual(retry.0, 1.35)
        retry.1.perform()
        XCTAssertEqual(sdk.endpointRequests.count, beforeBusy + 1, "Even consumed the hold before rejecting the resume")
        event(.connecting, .left, 8)
        event(.ready, nil, 8)
        XCTAssertTrue(session.isReady)
    }

    func testIncompleteFirstDiscoveryReleasesConnect() async throws {
        let name = "joat-ble-" + UUID().uuidString
        let prefs = try XCTUnwrap(UserDefaults(suiteName: name))
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(name)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { prefs.removePersistentDomain(forName: name); try? FileManager.default.removeItem(at: dir) }
        let store = EnterpriseLicenseStore(documentsDirectory: dir, bundle: .main)
        let sn = "G2SN0012345678"
        _ = try store.saveImportedLicense(jsonData: JSONSerialization.data(withJSONObject: [
            "format": "enterprise-sdk-license-v1", "app_id": "com.joat.brain",
            "licenses": [["sn": sn, "signature": Data(repeating: 22, count: 64).base64EncodedString()]]
        ]))
        let settings = JOATSettings(defaults: prefs)
        settings.enterprise.autoConnectSavedPair = false
        let sdk = MockXCTestG2SDK()
        var foreground = true
        var pending: [(TimeInterval, DispatchWorkItem)] = []
        let session = EnterpriseG2SessionManager(licenseStore: store, settings: settings,
            sdkFactory: { _, _, _, connection, _, _, _ in sdk.onEvent = connection; return sdk },
            initialBluetoothState: .poweredOn, foregroundActiveProvider: { foreground }, preConnectDiscoveryTimeout: 0.1,
            scheduleConnectionWork: { pending.append(($0, $1)) })
        session.bootIfPossible()
        defer { session.disconnect() }
        session.connect(serialNumber: sn)
        XCTAssertTrue(sdk.isScanning)
        let duplicate = UUID()
        for side in [EnterpriseTempleSide.left, .right] {
            sdk.onEvent?(EnterpriseConnectionEvent(namespace: EnterpriseG2SessionManager.namespace,
                serialNumber: sn, side: side, endpointID: duplicate, sessionGeneration: 0,
                attemptGeneration: nil, phase: .discovered, failure: nil))
        }
        XCTAssertFalse(session.sdkHasCachedPeripherals(for: sn))
        XCTAssertFalse(try XCTUnwrap(session.candidates.first { $0.serialNumber == sn }).hasBothSides)
        try XCTUnwrap(pending.popLast()).1.perform()
        XCTAssertFalse(sdk.isScanning)
        XCTAssertFalse(session.isConnectInProgressOrRetrying)
        XCTAssertTrue(sdk.endpointRequests.isEmpty)
        foreground = false
        XCTAssertEqual(session.checkLink(reason: "locked"), .idle)
        foreground = true
        session.handleAppDidBecomeActive()
        XCTAssertFalse(sdk.isScanning)
        let scans = sdk.scanCalls
        session.connect(serialNumber: sn)
        XCTAssertEqual(sdk.scanCalls, scans + 1)
    }

    func testDeviceNotSeenRequiresFreshDiscoveryBeforeCachedRetry() async throws {
        let name = "joat-ble-" + UUID().uuidString
        let prefs = try XCTUnwrap(UserDefaults(suiteName: name))
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(name)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { prefs.removePersistentDomain(forName: name); try? FileManager.default.removeItem(at: dir) }
        let store = EnterpriseLicenseStore(documentsDirectory: dir, bundle: .main)
        let sn = "G2SN0012345678"
        _ = try store.saveImportedLicense(jsonData: JSONSerialization.data(withJSONObject: [
            "format": "enterprise-sdk-license-v1", "app_id": "com.joat.brain",
            "licenses": [["sn": sn, "signature": Data(repeating: 22, count: 64).base64EncodedString()]]
        ]))
        let settings = JOATSettings(defaults: prefs)
        settings.enterprise.autoConnectSavedPair = true
        let sdk = MockXCTestG2SDK()
        var foreground = false
        var pending: [(TimeInterval, DispatchWorkItem)] = []
        let session = EnterpriseG2SessionManager(licenseStore: store, settings: settings,
            sdkFactory: { _, _, _, connection, _, _, _ in sdk.onEvent = connection; return sdk },
            initialBluetoothState: .poweredOn, foregroundActiveProvider: { foreground }, preConnectDiscoveryTimeout: 1.6,
            scheduleConnectionWork: { pending.append(($0, $1)) })
        session.bootIfPossible()
        defer { session.disconnect() }
        let left = UUID(), right = UUID()
        var notices: [Bool] = []
        session.onNeedsForeground = { notices.append($0) }
        func event(_ phase: EnterpriseConnectionPhase, _ side: EnterpriseTempleSide?, _ generation: UInt64, _ reason: String? = nil) {
            sdk.onEvent?(EnterpriseConnectionEvent(namespace: EnterpriseG2SessionManager.namespace,
                serialNumber: sn, side: side, endpointID: side == nil ? nil : (side == .left ? left : right),
                sessionGeneration: generation, attemptGeneration: side == nil ? nil : 1, phase: phase, failure: reason))
        }
        event(.discovered, .left, 0)
        event(.discovered, .right, 0)
        session.connect(serialNumber: sn)
        event(.ready, nil, 1)
        event(.disconnected, nil, 1)
        event(.waitingForForeground, nil, 1)
        try XCTUnwrap(pending.popLast()).1.perform()
        XCTAssertEqual(sdk.endpointRequests.count, 2, "Even held the UUID request, so use the available cache once")
        // A late status from the previous attempt must not change lookup ownership.
        event(.disconnected, .right, 1)
        // The SDK reports admission failure without allocating a new session.
        event(.failed, nil, 1, "deviceNotSeen")
        let attempts = sdk.endpointRequests.count
        for side in [EnterpriseTempleSide.left, .right] {
            sdk.onEvent?(EnterpriseConnectionEvent(namespace: EnterpriseG2SessionManager.namespace,
                serialNumber: "G2SN0012345679", side: side, endpointID: UUID(), sessionGeneration: 1,
                attemptGeneration: nil, phase: .discovered, failure: nil))
        }
        event(.discovered, .left, 1)
        event(.discovered, .right, 1) // delayed, outside an active scan
        XCTAssertFalse(session.sdkHasCachedPeripherals(for: sn))
        try XCTUnwrap(pending.popLast()).1.perform()
        XCTAssertEqual(sdk.endpointRequests.count, attempts, "No locked retries using rejected candidates")
        XCTAssertEqual(session.checkLink(reason: "locked"), .needsForeground)
        XCTAssertEqual(notices, [true])
        foreground = true
        session.handleAppDidBecomeActive()
        XCTAssertEqual(sdk.endpointRequests.count, attempts)
        XCTAssertTrue(sdk.isScanning)
        event(.discovered, .right, 0)
        event(.discovered, .left, 1)
        XCTAssertFalse(try XCTUnwrap(session.candidates.first { $0.serialNumber == sn }).hasBothSides)
        XCTAssertFalse(session.sdkHasCachedPeripherals(for: sn), "A stale right side cannot complete discovery")
        XCTAssertEqual(sdk.endpointRequests.count, attempts)
        event(.discovered, .right, 1)
        XCTAssertEqual(sdk.endpointRequests.count, attempts + 1)
        XCTAssertNil(sdk.endpointRequests.last?.0)
        event(.ready, nil, 2)
        event(.failed, nil, 1, "deviceNotSeen")
        XCTAssertTrue(session.isReady && session.sdkHasCachedPeripherals(for: sn))
        XCTAssertEqual(notices, [true, false])

        // A foreground native retry can also fail admission. This path goes
        // through the backoff timer, not handleAppDidBecomeActive.
        event(.disconnected, nil, 2)
        event(.failed, nil, 2, "deviceNotSeen")
        XCTAssertFalse(sdk.isScanning)
        event(.discovered, .right, 2)
        let retry = try XCTUnwrap(pending.popLast())
        XCTAssertEqual(retry.0, 1.2)
        retry.1.perform()
        XCTAssertTrue(sdk.isScanning)
        let afterFailure = sdk.endpointRequests.count
        sdk.onEvent?(EnterpriseConnectionEvent(namespace: EnterpriseG2SessionManager.namespace,
            serialNumber: sn, side: .left, endpointID: UUID(), sessionGeneration: 2,
            attemptGeneration: nil, phase: .discovered, failure: nil))
        XCTAssertEqual(sdk.endpointRequests.count, afterFailure, "Ignore discoveries from the backoff period")
        let timeout = try XCTUnwrap(pending.popLast())
        XCTAssertEqual(timeout.0, 1.6)
        timeout.1.perform()
        XCTAssertEqual(sdk.endpointRequests.count, afterFailure + 1)
        XCTAssertEqual(sdk.endpointRequests.last?.0, left, "Restore the saved pair intact")
        XCTAssertEqual(sdk.endpointRequests.last?.1, right)
        XCTAssertFalse(sdk.isScanning)
        event(.failed, nil, 2, "deviceNotSeen")
        try XCTUnwrap(pending.popLast()).1.perform()
        XCTAssertTrue(sdk.isScanning, "A failed explicit retrieval must also allow fresh advertisements")
        XCTAssertEqual(settings.enterprise.savedPair(for: sn)?.rightUUID, right.uuidString)
        let late = try XCTUnwrap(pending.popLast())
        session.disconnect()
        event(.discovered, .right, 2)
        event(.failed, nil, 2, "deviceNotSeen")
        event(.ready, nil, 2)
        late.1.perform()
        XCTAssertTrue(pending.allSatisfy { $0.1.isCancelled })
        XCTAssertEqual(session.checkLink(reason: "after manual disconnect"), .idle)
        XCTAssertFalse(sdk.isScanning)
        XCTAssertFalse(session.isReady)
        XCTAssertEqual(sdk.endpointRequests.count, afterFailure + 1)
        XCTAssertEqual(settings.enterprise.savedPair(for: sn)?.leftUUID, left.uuidString)

        // Relaunch offline with the prior installation's settings. Never combine
        // one live endpoint with one from storage when discovery times out.
        let restored = JOATSettings(defaults: prefs)
        let fresh = MockXCTestG2SDK()
        var restartTimers: [DispatchWorkItem] = []
        let restarted = EnterpriseG2SessionManager(licenseStore: store, settings: restored,
            sdkFactory: { _, _, _, connection, _, _, _ in fresh.onEvent = connection; return fresh },
            initialBluetoothState: .poweredOff, foregroundActiveProvider: { foreground },
            preConnectDiscoveryTimeout: 1.6, scheduleConnectionWork: { _, item in restartTimers.append(item) })
        restarted.bootIfPossible()
        defer { restarted.disconnect() }
        XCTAssertEqual(restarted.checkLink(reason: "offline relaunch"), .idle)
        XCTAssertFalse(fresh.isScanning)
        XCTAssertTrue(fresh.endpointRequests.isEmpty)
        restarted.notifyBluetoothState(.poweredOn)
        XCTAssertTrue(fresh.isScanning)
        fresh.onEvent?(EnterpriseConnectionEvent(namespace: EnterpriseG2SessionManager.namespace,
            serialNumber: sn, side: .left, endpointID: UUID(), sessionGeneration: 0,
            attemptGeneration: nil, phase: .discovered, failure: nil))
        try XCTUnwrap(restartTimers.popLast()).perform()
        XCTAssertEqual(fresh.endpointRequests.count, 1)
        XCTAssertEqual(fresh.endpointRequests.first?.0, left)
        XCTAssertEqual(fresh.endpointRequests.first?.1, right)
        XCTAssertFalse(fresh.isScanning)
    }

    func testRecoveryAfterRepeatedLeftFailures() async throws {
        try checkLockedFallback(replacement: false)
        try checkLockedFallback(replacement: true)
    }

    private func checkLockedFallback(replacement: Bool) throws {
        let name = "joat-ble-" + UUID().uuidString
        let prefs = try XCTUnwrap(UserDefaults(suiteName: name))
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(name)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { prefs.removePersistentDomain(forName: name); try? FileManager.default.removeItem(at: dir) }
        let store = EnterpriseLicenseStore(documentsDirectory: dir, bundle: .main)
        let sn = "G2SN0012345678"
        _ = try store.saveImportedLicense(jsonData: JSONSerialization.data(withJSONObject: [
            "format": "enterprise-sdk-license-v1", "app_id": "com.joat.brain",
            "licenses": [["sn": sn, "signature": Data(repeating: 22, count: 64).base64EncodedString()]]
        ]))
        let settings = JOATSettings(defaults: prefs)
        settings.enterprise.autoConnectSavedPair = true
        let sdk = MockXCTestG2SDK()
        var foreground = false
        var pending: [DispatchWorkItem] = []
        let session = EnterpriseG2SessionManager(licenseStore: store, settings: settings,
            sdkFactory: { _, _, _, connection, _, _, _ in sdk.onEvent = connection; return sdk },
            initialBluetoothState: .poweredOn, foregroundActiveProvider: { foreground },
            scheduleConnectionWork: { _, work in pending.append(work) })
        session.bootIfPossible()
        defer { session.disconnect() }
        let left = UUID(), right = UUID()
        if replacement {
            // An earlier paired installation has a saved binding before these failures.
            settings.enterprise.upsertSavedPair(SavedG2EndpointRecord(
                serialNumber: sn, leftUUID: left.uuidString, rightUUID: right.uuidString, lastConnectedAt: Date()))
        }
        var notices: [Bool] = []
        session.onNeedsForeground = { notices.append($0) }
        func event(_ phase: EnterpriseConnectionPhase, _ side: EnterpriseTempleSide?, _ generation: UInt64, _ reason: String? = nil) {
            sdk.onEvent?(EnterpriseConnectionEvent(namespace: EnterpriseG2SessionManager.namespace,
                serialNumber: sn, side: side, endpointID: side == nil ? nil : (side == .left ? left : right),
                sessionGeneration: generation, attemptGeneration: 1, phase: phase, failure: reason))
        }
        event(.discovered, .left, 0)
        event(.discovered, .right, 0)
        session.connect(serialNumber: sn)
        event(.failed, .left, 1, "connectionFailed")
        event(.disconnected, nil, 1)
        session.connect(serialNumber: sn)
        event(.failed, .left, 2, "authorizationNotificationFailed")
        event(.disconnected, nil, 2)
        session.connect(serialNumber: sn)
        XCTAssertEqual(notices, [true])
        XCTAssertNil(sdk.endpointRequests.last?.0, "Do not give the SDK a foreground-only lookup while locked")
        event(.failed, .left, 3, "connectionFailed")
        event(.disconnected, nil, 3)
        foreground = true
        session.handleAppDidBecomeActive()
        XCTAssertEqual(sdk.endpointRequests.last?.0, left)
        XCTAssertEqual(sdk.endpointRequests.last?.1, right)
        event(.failed, nil, 3, "deviceNotSeen")
        XCTAssertFalse(sdk.isScanning)
        foreground = false
        let beforeFallback = sdk.endpointRequests.count
        if replacement {
            sdk.onEvent?(EnterpriseConnectionEvent(namespace: EnterpriseG2SessionManager.namespace,
                serialNumber: sn, side: .left, endpointID: UUID(), sessionGeneration: 3,
                attemptGeneration: nil, phase: .discovered, failure: nil))
            XCTAssertFalse(session.sdkHasCachedPeripherals(for: sn))
            try XCTUnwrap(pending.popLast()).perform()
            XCTAssertEqual(sdk.endpointRequests.count, beforeFallback)
            XCTAssertEqual(settings.enterprise.savedPair(for: sn)?.leftUUID, left.uuidString)
            return
        }
        try XCTUnwrap(pending.popLast()).perform()
        XCTAssertEqual(sdk.endpointRequests.count, beforeFallback + 1)
        XCTAssertNil(sdk.endpointRequests.last?.0, "UUID lookup failure leaves the locked cache usable")
        event(.ready, nil, 4)
        XCTAssertEqual(notices, [true, false])
        let beforeDrop = sdk.endpointRequests.count
        event(.disconnected, nil, 4)
        session.connect(serialNumber: sn)
        XCTAssertEqual(sdk.endpointRequests.count, beforeDrop, "The SDK owns the first retry after a ready pair drops")
        event(.connecting, .left, 5)
        event(.failed, .left, 5, "connectionFailed")
        event(.disconnected, nil, 5)
        try XCTUnwrap(pending.popLast()).perform()
        XCTAssertEqual(sdk.endpointRequests.count, beforeDrop + 1)
        XCTAssertNil(sdk.endpointRequests.last?.0, "A successful session reset the failure counter")
    }

    func testMapPauseRetriesPreserveMicIntent() async throws {
        for refusal in [EnterpriseCommandError.busy, .deviceRejected] {
            let sdk = MockXCTestG2SDK()
            let scheduler = G2CommandScheduler()
            scheduler.executor = sdk.executeEvenHubCommand
            scheduler.picturesBeforeMicProvider = { true }
            scheduler.streamSmallImagesProvider = { true }
            scheduler.setReady(true)
            scheduler.noteHubLifecycleEvent(.active)
            var micChanges = [Bool]()
            scheduler.onAudioStateChanged = { micChanges.append($0) }
            scheduler.enqueueAudioControl(enabled: true)
            sdk.refuse = ("audioControl", refusal, 1)
            scheduler.enqueueImageUpdate(containerId: 20, containerName: "nav-map", bmp4Data: Data(repeating: 1, count: 19126))
            for _ in 0..<250 where scheduler.hasPendingWork { try await Task.sleep(for: .milliseconds(10)) }
            XCTAssertFalse(scheduler.hasPendingWork)
            XCTAssertEqual(sdk.imagesWhileStreaming, 0, "\(refusal)")
            XCTAssertEqual(sdk.sentCommands.filter { $0.name == "updateImage" }.count, 1)
            XCTAssertTrue(sdk.audioStreaming && scheduler.isAudioStreaming, "\(refusal)")
            XCTAssertEqual(micChanges, [true], "A temporary pause cannot become a user mute")
        }
    }

    func testRejectedPauseCannotUploadOverLiveMicOrLoseTheNextMap() async throws {
        let sdk = MockXCTestG2SDK()
        let scheduler = G2CommandScheduler()
        scheduler.executor = sdk.executeEvenHubCommand
        scheduler.picturesBeforeMicProvider = { true }
        scheduler.setReady(true)
        scheduler.noteHubLifecycleEvent(.active)
        scheduler.enqueueAudioControl(enabled: true)
        sdk.refuse = ("audioControl", .deviceRejected, 100)
        let map = Data(repeating: 3, count: 19126)
        var failed = false
        scheduler.enqueueImageUpdate(containerId: 20, containerName: "nav-map", bmp4Data: map) {
            if case .failure(.deviceRejected) = $0 { failed = true }
        }
        scheduler.enqueueTextUpdate(containerId: 1, containerName: "main", content: "Main")
        for _ in 0..<300 where scheduler.hasPendingWork { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertTrue(failed)
        XCTAssertFalse(scheduler.hasPendingWork)
        XCTAssertTrue(sdk.sentCommands.contains { $0.name == "updateText" })
        XCTAssertFalse(sdk.sentCommands.contains { $0.name == "updateImage" })
        XCTAssertTrue(sdk.audioStreaming)
        sdk.refuse = nil
        scheduler.enqueueImageUpdate(containerId: 20, containerName: "nav-map", bmp4Data: map)
        XCTAssertTrue(sdk.audioStreaming)
        XCTAssertEqual(sdk.imagesWhileStreaming, 0)
        XCTAssertEqual(sdk.sentCommands.filter { $0.name == "updateImage" }.count, 1)
    }

    func testLossCannotBeUndoneByDelayedSameSessionReady() async throws {
        try await withControls { h in
            h.connection(.disconnected)
            let commands = h.sdk.sentCommands.count
            h.connection(.ready)
            XCTAssertFalse(h.session.isReady)
            XCTAssertEqual(h.sdk.sentCommands.count, commands)
            h.connection(.connecting, generation: 8)
            h.connection(.ready, generation: 8)
            XCTAssertTrue(h.session.isReady)
        }
    }

    func testPermanentFailureStaysStoppedUntilExplicitConnect() throws {
        let name = UUID().uuidString
        let prefs = try XCTUnwrap(UserDefaults(suiteName: name))
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(name)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { prefs.removePersistentDomain(forName: name); try? FileManager.default.removeItem(at: dir) }
        let store = EnterpriseLicenseStore(documentsDirectory: dir, bundle: .main)
        let sn = "G2SN0012345678"
        _ = try store.saveImportedLicense(jsonData: JSONSerialization.data(withJSONObject: [
            "format": "enterprise-sdk-license-v1", "app_id": "com.joat.brain",
            "licenses": [["sn": sn, "signature": Data(repeating: 22, count: 64).base64EncodedString()]]
        ]))
        let settings = JOATSettings(defaults: prefs)
        settings.enterprise.autoConnectSavedPair = true
        settings.enterprise.upsertSavedPair(SavedG2EndpointRecord(serialNumber: sn,
            leftUUID: UUID().uuidString, rightUUID: UUID().uuidString, lastConnectedAt: Date()))
        let sdk = MockXCTestG2SDK()
        let session = EnterpriseG2SessionManager(licenseStore: store, settings: settings,
            sdkFactory: { _, _, _, connection, _, _, _ in sdk.onEvent = connection; return sdk },
            initialBluetoothState: .poweredOn, foregroundActiveProvider: { true })
        session.bootIfPossible()
        defer { session.disconnect() }
        XCTAssertEqual(sdk.connectedSerials.count, 1)
        for phase in [EnterpriseConnectionPhase.failed, .disconnected] {
            sdk.onEvent?(EnterpriseConnectionEvent(namespace: EnterpriseG2SessionManager.namespace,
                serialNumber: sn, side: phase == .failed ? .left : nil, endpointID: nil,
                sessionGeneration: 1, attemptGeneration: 1, phase: phase,
                failure: phase == .failed ? "authorizationSignatureRejected" : nil))
        }
        session.handleAppDidBecomeActive()
        session.notifyBluetoothState(.poweredOff)
        session.notifyBluetoothState(.poweredOn)
        XCTAssertEqual(sdk.connectedSerials.count, 1)
        session.connect(serialNumber: sn)
        XCTAssertEqual(sdk.connectedSerials.count, 2)
    }

    func testWalkSurvivesRepeatedLossDuringMapWrites() async throws {
        try await withControls { h in
            let scheduler = h.session.scheduler
            let id = "walk-recovery"
            h.link.send(["kind": "navigation.route", "sessionId": id, "routeId": "walk", "revision": 1,
                         "plan": ["mode": "walking",
                                  "geometry": [["latitude": 41.923, "longitude": -87.646],
                                               ["latitude": 41.930, "longitude": -87.646]],
                                  "steps": [["id": "one", "maneuver": "turn_right", "instruction": "Right on Main", "distanceAlongRouteM": 750.0]]]])
            for generation in UInt64(7)...12 {
                for _ in 0..<200 {
                    if h.link.presenter.activeSpec?.imageContainers.contains(where: { $0.name == "nav-map" }) == true,
                       !scheduler.hasPendingWork { break }
                    try await Task.sleep(for: .milliseconds(10))
                }
                let map = try XCTUnwrap(h.link.presenter.activeSpec?.imageContainers.first { $0.name == "nav-map" })
                var changed = map.bmp4Data
                XCTAssertFalse(changed.isEmpty)
                changed[changed.count - 1] ^= 1
                h.sdk.holdNext = "updateImage"
                scheduler.enqueueImageUpdate(containerId: map.id, containerName: map.name, bmp4Data: changed)
                let previous = try XCTUnwrap(h.sdk.heldCommand)
                h.sdk.heldCommand = nil
                h.connection(.disconnected, generation: generation)
                let marker = h.sdk.sentCommands.count
                h.link.send(["kind": "navigation.fix", "sessionId": id, "accuracy": 6.0,
                             "latitude": 41.923 + Double(generation - 6) * 0.0002, "longitude": -87.646])
                h.connection(.ready, generation: generation)
                XCTAssertFalse(h.session.isReady)
                XCTAssertEqual(h.sdk.sentCommands.count, marker)
                h.connection(.connecting, generation: generation + 1)
                h.connection(.ready, generation: generation + 1)
                previous(.success([:]))
                for _ in 0..<200 {
                    if h.sdk.sentCommands.dropFirst(marker).contains(where: { $0.parameters["containerName"] as? String == "nav-map" }),
                       !scheduler.hasPendingWork { break }
                    try await Task.sleep(for: .milliseconds(10))
                }
                let images = h.sdk.sentCommands.dropFirst(marker).filter { $0.name == "updateImage" }
                    .compactMap { $0.parameters["containerName"] as? String }
                XCTAssertTrue(images.contains("nav-turn") && images.contains("nav-map"), "\(images)")
                XCTAssertTrue(h.link.presenter.activeSpec?.textContainers.contains { $0.name == "nav-val" } == true)
                XCTAssertTrue(scheduler.checkInvariants().isEmpty)
            }
            h.link.send(["kind": "navigation.stop", "sessionId": id])
        }
    }

    func testUserMuteOrDisconnectWinsWhileMapPauseRetries() async throws {
        for disconnect in [false, true] {
            let scheduler = G2CommandScheduler()
            let sdk = MockXCTestG2SDK()
            scheduler.executor = sdk.executeEvenHubCommand
            scheduler.picturesBeforeMicProvider = { true }
            scheduler.setReady(true)
            scheduler.noteHubLifecycleEvent(.active)
            scheduler.enqueueAudioControl(enabled: true)
            sdk.busyTriggerOnceForCommand = "audioControl"
            scheduler.enqueueImageUpdate(containerId: 20, containerName: "nav-map", bmp4Data: Data(repeating: 1, count: 19126))
            let count = sdk.sentCommands.count
            if disconnect { scheduler.setReady(false) } else { scheduler.enqueueAudioControl(enabled: false) }
            try await Task.sleep(for: .milliseconds(180))
            let after = sdk.sentCommands.dropFirst(count)
            if disconnect { XCTAssertTrue(after.isEmpty) }
            else { XCTAssertEqual(after.map(\.name), ["audioControl", "updateImage"]) }
            XCTAssertFalse(scheduler.isAudioStreaming)
            XCTAssertFalse(scheduler.hasPendingWork)
            XCTAssertEqual(sdk.imagesWhileStreaming, 0)
        }
    }

    func testLiveAudioChoiceKeepsMultiFragmentProtection() async throws {
        let scheduler = G2CommandScheduler()
        scheduler.picturesBeforeMicProvider = { true }
        scheduler.streamSmallImagesProvider = { true }
        var log = [String]()
        scheduler.executor = { name, params, done in
            if name == "audioControl" {
                log.append(params["enabled"] as? Bool == true ? "on" : "off")
            } else { log.append(name) }
            DispatchQueue.main.async { done(.success([:])) }
        }
        func flush() async throws {
            for _ in 0..<200 where scheduler.hasPendingWork { try await Task.sleep(nanoseconds: 10_000_000) }
            XCTAssertFalse(scheduler.hasPendingWork)
        }
        scheduler.setReady(true)
        scheduler.enqueuePage(name: "createPage", parameters: ["widgetId": 11417])
        scheduler.enqueueAudioControl(enabled: true)
        try await flush()
        XCTAssertTrue(scheduler.isAudioStreaming)
        log.removeAll()
        scheduler.enqueueImageUpdate(containerId: 17, containerName: "hdr-left", bmp4Data: Data(repeating: 1, count: 2422))
        try await flush()
        XCTAssertEqual(log, ["updateImage"])
        log.removeAll()
        scheduler.enqueueImageUpdate(containerId: 20, containerName: "nav-map", bmp4Data: Data(repeating: 2, count: 19126))
        try await flush()
        XCTAssertEqual(log, ["off", "updateImage", "on"])
        XCTAssertTrue(scheduler.isAudioStreaming)
    }

    func testInvalidInitialFixKeepsPendingMapRender() async throws {
        try await withControls { h in
            h.link.send(["kind": "navigation.route", "phoneFixes": true,
                         "sessionId": "initial", "routeId": "walk", "revision": 1,
                         "plan": ["mode": "walking",
                                  "geometry": [["latitude": 41.923, "longitude": -87.646],
                                               ["latitude": 41.925, "longitude": -87.646]],
                                  "steps": [["id": "one", "maneuver": "turn_right",
                                             "instruction": "Right on Main", "distanceAlongRouteM": 220.0]]]])
            h.link.send(["kind": "navigation.fix", "sessionId": "initial",
                         "latitude": 91.0, "longitude": -87.646, "accuracy": 8.0])
            for _ in 0..<200 {
                if h.sdk.sentCommands.contains(where: {
                    $0.name == "updateImage" && $0.parameters["containerName"] as? String == "nav-map"
                }) { break }
                try await Task.sleep(for: .milliseconds(10))
            }
            XCTAssertTrue(h.sdk.sentCommands.contains {
                $0.name == "updateImage" && $0.parameters["containerName"] as? String == "nav-map"
            })
        }
    }

    func testWalkRestoresMapAndTurnAfterPairLoss() async throws {
        try await withControls { h in
            let nav = Navigation(link: h.link)
            let candidate = NavCandidate(choiceId: "c", label: "Park", address: "", point: NavPoint(41.925, -87.646))
            XCTAssertNil(nav.start("Park", initialCandidate: candidate))
            let trip = try XCTUnwrap(nav.session)
            let id = trip.sessionId
            h.link.onPluginConnected = { nav.pluginConnected() }
            h.link.send(["kind": "navigation.route", "sessionId": id, "routeId": "walk", "revision": 1,
                         "plan": ["mode": "walking",
                                  "geometry": [["latitude": 41.923, "longitude": -87.646],
                                               ["latitude": 41.925, "longitude": -87.646]],
                                  "steps": [["id": "one", "maneuver": "turn_right", "instruction": "Right on Main", "distanceAlongRouteM": 220.0]]]])
            h.connection(.disconnected)
            let start = h.sdk.sentCommands.count
            h.link.send(["kind": "navigation.fix", "sessionId": id, "latitude": 41.924, "longitude": -87.646, "accuracy": 8.0])
            h.connection(.ready, generation: 8)
            try await Task.sleep(nanoseconds: 150_000_000)
            for _ in 0..<300 where h.session.scheduler.hasPendingWork { try await Task.sleep(nanoseconds: 10_000_000) }
            XCTAssertTrue(nav.session === trip)
            let images = h.sdk.sentCommands.dropFirst(start).filter { $0.name == "updateImage" }.compactMap { $0.parameters["containerName"] as? String }
            XCTAssertTrue(images.contains("nav-map"), "\(images)")
            XCTAssertTrue(images.contains("nav-turn"))
            XCTAssertTrue(h.link.presenter.activeSpec?.textContainers.contains { $0.name == "nav-val" } == true)
            nav.stopFromPhone()
            h.connection(.disconnected, generation: 8)
            let stopped = h.sdk.sentCommands.count
            h.connection(.ready, generation: 9)
            try await Task.sleep(nanoseconds: 200_000_000)
            XCTAssertFalse(nav.active)
            XCTAssertFalse(h.sdk.sentCommands.dropFirst(stopped).contains { $0.parameters["containerName"] as? String == "nav-map" })
        }
    }

    func testQuickNoteTranscriptDefaultsVisibleAndIsIndependentOfCues() throws {
        let name = "quick-" + UUID().uuidString
        let prefs = try XCTUnwrap(UserDefaults(suiteName: name))
        defer { prefs.removePersistentDomain(forName: name) }
        XCTAssertTrue(QuickNotes.showsTranscript(in: prefs))
        prefs.set(false, forKey: QuickNotes.transcriptKey)
        prefs.set(true, forKey: JOATSettings.NotesSettings.aiCuesEnabledKey)
        XCTAssertFalse(QuickNotes.showsTranscript(in: prefs))
        XCTAssertTrue(QuickNotes.cuePopupsEnabled(in: prefs))
        prefs.set(false, forKey: QuickNotes.cuePopupKey)
        XCTAssertFalse(QuickNotes.cuePopupsEnabled(in: prefs))
        XCTAssertTrue(prefs.bool(forKey: JOATSettings.NotesSettings.aiCuesEnabledKey))
        for seconds in [0, -1, 3, 10, 15, 3600] {
            prefs.set(seconds, forKey: QuickNotes.cueDurationKey)
            XCTAssertEqual(QuickNotes.cueDuration(in: prefs), [3, 10, 15].contains(seconds) ? Double(seconds) : 5)
        }
    }

    func testRepaintingAnOpenMailThreadDoesNotReadNewMail() throws {
        let name = "mail-repaint-" + UUID().uuidString
        let prefs = try XCTUnwrap(UserDefaults(suiteName: name))
        defer { prefs.removePersistentDomain(forName: name) }
        let link = SilentPluginLink()
        let cards = Cards(link: link, defaults: prefs)
        let mail = Mail(hud: Hud(link: link), confirm: ConfirmGate(link: link), cards: cards)
        let account = GmailAccount(id: name, label: "Test", email: "a@example.com",
                                   displayName: "A", enabled: true, isDefault: true, addedAt: Date())
        mail.markSeenRemote = { _, _, _ in XCTFail("Repaint must not generate a receipt") }
        mail.seedUnreadMessageForTesting(account: account, uid: 11, fromName: "B",
            fromEmail: "b@example.com", subject: "Arrival", body: "Test")
        let thread = try XCTUnwrap(mail.threads.first { $0.id.hasPrefix(name + "|") })
        _ = mail.thread(thread.id, requestId: nil, traceId: nil)
        XCTAssertTrue(mail.threads.first { $0.id == thread.id }?.unread == true)
        XCTAssertEqual(cards.active.map(\.originId), ["mail:\(name):11"])
        let restarted = Cards(link: link, defaults: prefs)
        XCTAssertEqual(restarted.active, cards.active)
        XCTAssertTrue(restarted.review.isEmpty)
    }

    func testScreeningSurvivesRestartAndOnlyRestoresChosenCardOnce() throws {
        let name = "screen-" + UUID().uuidString
        let prefs = try XCTUnwrap(UserDefaults(suiteName: name))
        defer { prefs.removePersistentDomain(forName: name) }
        prefs.set(true, forKey: GlassAlerts.filter)
        let first = Cards(link: SilentPluginLink(), defaults: prefs)
        let phone = GlassAlerts.phoneMessages
        let id = try XCTUnwrap(first.post(source: "A", channel: phone, summary: "One", held: true))
        first.post(source: "A", channel: "Mail", summary: "Two", originId: "mail:2", held: true)
        let after = Cards(link: SilentPluginLink(), defaults: prefs)
        after.pluginConnected()
        XCTAssertTrue(after.active.isEmpty)
        XCTAssertEqual(after.review.count, 2)
        XCTAssertNil(after.post(source: "A", channel: "Mail", summary: "Two", originId: "mail:2"))
        prefs.set(false, forKey: GlassAlerts.sourceKey(phone))
        XCTAssertFalse(after.restore(id))
        prefs.set(true, forKey: GlassAlerts.sourceKey(phone))
        XCTAssertTrue(after.restore(id))
        XCTAssertFalse(after.restore(id))
        let reopened = Cards(link: SilentPluginLink(), defaults: prefs)
        XCTAssertEqual(reopened.review.map(\.summary), ["Two"])
        XCTAssertEqual(reopened.active.map(\.summary), ["One"])
        reopened.acknowledgeMatching(notifyDelegate: false) { $0.originId == "mail:2" }
        XCTAssertTrue(reopened.review.isEmpty)
        XCTAssertNil(reopened.post(source: "A", channel: "Mail", summary: "Two", originId: "mail:2"))
    }

    func testExplicitInboxClearDoesNotMarkUpstreamConversationsRead() throws {
        let name = "cards-" + UUID().uuidString
        let prefs = try XCTUnwrap(UserDefaults(suiteName: name))
        defer { prefs.removePersistentDomain(forName: name) }
        let cards = Cards(link: SilentPluginLink(), defaults: prefs)
        var receipts = 0
        cards.onAcknowledgeCards = { receipts += $0.count }
        for id in 0...2 {
            cards.post(source: "Same sender", channel: "Mail", summary: "Item \(id)", originId: "mail:\(id)")
        }
        let snapshot = cards.active.map(\.id)
        cards.post(source: "Same sender", channel: "Mail", summary: "New", originId: "mail:3")
        cards.dismiss(snapshot)
        XCTAssertEqual(receipts, 0)
        let reopened = Cards(link: SilentPluginLink(), defaults: prefs)
        XCTAssertEqual(reopened.active.map(\.summary), ["New"])
    }

    func testMobileAppsUseReceivedPhoneChannelsAndPreserveMutes() async throws {
        let suite = "joat-mobile-apps-" + UUID().uuidString
        let prefs = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { prefs.removePersistentDomain(forName: suite) }
        let cards = Cards(link: SilentPluginLink(), defaults: prefs)
        let work = GlassAlerts.phonePrefix + "Work chat"
        let other = GlassAlerts.phonePrefix + "Calendar"
        _ = GlassAlerts.register("Only configured", in: prefs)
        prefs.set(true, forKey: GlassAlerts.sourceKey("Messages"))
        cards.post(source: "A contact", channel: "Messages", summary: "Mac preview")
        cards.post(source: "Someone", channel: "Mail", summary: "Mail")
        cards.post(source: "Timer", channel: "Pomodoro", summary: "Done")
        await cards.receivePhoneText(from: "Contact", message: " ", group: nil) { false }
        XCTAssertTrue(GlassAlerts.receivedApps(in: prefs).isEmpty)

        // Backfill both inbox and review using channel names, never sender names.
        cards.post(source: "Private subject", channel: work, summary: "A", presentNow: false)
        cards.post(source: "Private sender", channel: other, summary: "B", held: true)
        prefs.set(false, forKey: GlassAlerts.sourceKey(work))
        let restored = Cards(link: SilentPluginLink(), defaults: prefs)
        XCTAssertEqual(GlassAlerts.receivedApps(in: prefs), ["Calendar", "Work chat"])
        XCTAssertFalse(restored.active.contains { $0.channel == work })
        XCTAssertTrue(restored.active.contains { $0.channel == "Messages" })
        GlassAlerts.observePhoneChannels([GlassAlerts.phonePrefix + "work chat",
                                          "Messages", GlassAlerts.phonePrefix], in: prefs)
        XCTAssertEqual(GlassAlerts.receivedApps(in: prefs, matching: " CHAT "), ["Work chat"])
        XCTAssertNil(restored.post(source: "Work chat", channel: work, summary: "Muted"))
        await restored.receivePhoneText(from: "Contact", message: "Hello", group: "Private group") { false }
        XCTAssertEqual(GlassAlerts.receivedApps(in: prefs), ["Calendar", "Messages", "Work chat"])
        prefs.set(false, forKey: GlassAlerts.sourceKey(GlassAlerts.phoneMessages))
        restored.preferencesChanged()
        XCTAssertFalse(restored.active.contains { $0.channel == GlassAlerts.phoneMessages })
        XCTAssertTrue(restored.active.contains { $0.channel == "Messages" })
        prefs.set(true, forKey: GlassAlerts.sourceKey(work))
        restored.preferencesChanged()
        XCTAssertEqual(restored.active.filter { $0.channel == work }.map(\.summary), ["A"])
    }

    func testOfflinePhoneCardsRespectSourceAndTimeout() async throws {
        let name = "joat-alerts-" + UUID().uuidString
        let prefs = try XCTUnwrap(UserDefaults(suiteName: name))
        defer { prefs.removePersistentDomain(forName: name) }
        let channel = GlassAlerts.phonePrefix + "Messages"
        let offline = Cards(link: SilentPluginLink(), defaults: prefs)
        XCTAssertNil(GlassAlerts.register("  ", in: prefs))
        XCTAssertEqual(GlassAlerts.register("  Work   chat ", in: prefs), "Work chat")
        XCTAssertEqual(GlassAlerts.register("work chat", in: prefs), "Work chat")
        offline.post(source: "Ada", channel: "Messages", summary: "Mac")
        XCTAssertFalse(offline.filtering)
        await offline.receivePhoneText(from: "Ada", message: "Phone", group: nil) { false }
        XCTAssertEqual(offline.active.map(\.summary), ["Phone"])
        try await withControls { h in
            let cards = Cards(link: h.link, defaults: prefs)
            var reads = 0
            cards.onAcknowledgeCards = { reads += $0.count }
            h.link.onUplink = { kind, obj, _ in cards.handle(kind: kind, message: obj) }
            cards.pluginConnected()
            XCTAssertEqual(cards.active.map(\.summary), ["Phone"])
            prefs.set(false, forKey: GlassAlerts.sourceKey(channel))
            cards.preferencesChanged()
            XCTAssertTrue(cards.active.isEmpty)
            await cards.receivePhoneText(from: "Ada", message: "Muted", group: nil) { true }
            prefs.set(false, forKey: GlassAlerts.popups)
            cards.post(source: "timer", channel: "Pomodoro", summary: "Done")
            try await Task.sleep(nanoseconds: 150_000_000)
            XCTAssertFalse(h.link.presenter.activeSpec?.textContainers.contains { $0.name == "note-body" } == true)
            prefs.set(true, forKey: GlassAlerts.popups)
            cards.post(source: "Team", channel: "Mail", summary: "Meeting")
            try await Task.sleep(nanoseconds: 200_000_000)
            XCTAssertTrue(h.link.presenter.activeSpec?.textContainers.contains { $0.name == "note-body" } == true)
            try await Task.sleep(nanoseconds: 5_200_000_000)
            XCTAssertFalse(h.link.presenter.activeSpec?.textContainers.contains { $0.name == "note-body" } == true)
            XCTAssertEqual(reads, 0)
            XCTAssertEqual(cards.active.map(\.summary), ["Done", "Meeting"])
            prefs.set(false, forKey: GlassAlerts.enabled)
            cards.preferencesChanged()
            XCTAssertTrue(cards.active.isEmpty)
        }
    }

    func testEvenDevicesSDKIsLinkedInHostApp() throws {
        #if !canImport(EvenDevicesSDK)
        XCTFail("EvenDevicesSDK MUST be linked when running JOATBrainTests in Xcode Simulator")
        #else
        let sig64 = Data(repeating: 0xAB, count: 64).base64EncodedString()
        let json = """
        {
          "format": "enterprise-sdk-license-v1",
          "app_id": "com.joat.brain",
          "licenses": [
            { "sn": "G2SN0012345678", "signature": "\(sig64)" }
          ]
        }
        """.data(using: .utf8)!
        let bundle = try EnterpriseLicenseBundle(jsonData: json)
        XCTAssertEqual(bundle.appID, "com.joat.brain")
        let summary = try EnterpriseLicenseStore.validate(jsonData: json, expectedBundleID: "com.joat.brain")
        XCTAssertEqual(summary.serialNumbers, ["G2SN0012345678"])
        XCTAssertTrue(summary.matchesExpectedBundleID)
        #endif
    }

    func testPropertyFuzzUTF8Bounds1000Cases() {
        var rng = SeededRNG(seed: 0x202612110001)
        for _ in 0..<1_000 {
            let len = rng.nextInt(0...900)
            let s = rng.randomUTF8String(length: len)
            let budget = rng.nextInt(0...2_100)

            let fit = G2UTF8.fit(s, maxBytes: budget)
            XCTAssertLessThanOrEqual(fit.utf8.count, budget)
            XCTAssertFalse(fit.contains("\0"))

            let tail = G2UTF8.fitTail(s, maxBytes: budget)
            XCTAssertLessThanOrEqual(tail.utf8.count, budget)
            XCTAssertFalse(tail.contains("\0"))

            let cname = G2UTF8.sanitizeContainerName(s)
            XCTAssertLessThanOrEqual(cname.utf8.count, G2DisplayLimits.maxContainerNameBytes)
            XCTAssertFalse(cname.isEmpty)

            let mlabel = G2UTF8.sanitizeMenuLabel(s)
            XCTAssertLessThanOrEqual(mlabel.utf8.count, G2DisplayLimits.maxMenuLabelBytes)
            XCTAssertFalse(mlabel.isEmpty)

            let litem = G2UTF8.fitListItem(s)
            XCTAssertLessThanOrEqual(litem.utf8.count, G2DisplayLimits.maxListItemBytes)
        }
    }

    func testPropertyFuzzPageSpecAndWireContract250Cases() {
        var rng = SeededRNG(seed: 0x202612110002)
        let bmp = G2BMP4Encoder.encode4BitLevels([UInt8](repeating: 5, count: 200 * 100), width: 200, height: 100)!

        for iteration in 0..<250 {
            let tCount = rng.nextInt(0...12)
            let lCount = rng.nextInt(0...7)
            let iCount = rng.nextInt(0...6)
            let texts = (0..<tCount).map { idx in
                G2TextContainerSpec(
                    id: rng.nextInt(-5...8),
                    name: rng.randomUTF8String(length: rng.nextInt(0...30)),
                    x: rng.nextInt(-100...700),
                    y: rng.nextInt(-100...400),
                    width: rng.nextInt(-20...800),
                    height: rng.nextInt(-20...500),
                    content: rng.randomUTF8String(length: rng.nextInt(0...450)),
                    textColor: rng.nextBool() ? rng.nextInt(-2...10) : nil,
                    borderWidth: rng.nextInt(-3...12),
                    borderColor: rng.nextInt(-3...30),
                    borderRadius: rng.nextInt(-3...25),
                    paddingLength: rng.nextInt(-3...64),
                    isEventCapture: rng.nextBool()
                )
                .withIdIfZero(idx)
            }
            let lists = (0..<lCount).map { _ in
                G2ListContainerSpec(
                    id: rng.nextInt(-5...10),
                    name: rng.randomUTF8String(length: rng.nextInt(0...25)),
                    x: rng.nextInt(-50...650),
                    y: rng.nextInt(-50...350),
                    width: rng.nextInt(0...700),
                    height: rng.nextInt(0...400),
                    items: (0..<rng.nextInt(0...35)).map { _ in rng.randomUTF8String(length: rng.nextInt(0...60)) },
                    itemWidth: rng.nextInt(-10...700),
                    isItemSelectBorderEnabled: rng.nextBool(),
                    isEventCapture: rng.nextBool()
                )
            }
            let images = (0..<iCount).map { _ in
                G2ImageContainerSpec(
                    id: rng.nextInt(-5...10),
                    name: rng.randomUTF8String(length: rng.nextInt(0...25)),
                    x: rng.nextInt(-50...600),
                    y: rng.nextInt(-50...300),
                    width: rng.nextInt(0...400),
                    height: rng.nextInt(0...250),
                    bmp4Data: bmp
                )
            }
            let menu = (0..<rng.nextInt(0...16)).map { idx in
                G2MenuItemSpec(
                    itemId: idx,
                    itemName: rng.randomUTF8String(length: rng.nextInt(0...40)),
                    position: rng.nextInt(-2...20),
                    checkedIndex: rng.nextInt(-2...10),
                    subItems: (0..<rng.nextInt(0...9)).map { sidx in
                        G2MenuSubItemSpec(itemId: sidx, itemName: rng.randomUTF8String(length: rng.nextInt(0...40)))
                    }
                )
            }

            let validated = G2PageSpec(
                textContainers: texts,
                listContainers: lists,
                imageContainers: images,
                menuItems: menu
            ).validated()

            let cmd = iteration.isMultiple(of: 2) ? "createPage" : "rebuildPage"
            let params = validated.toWireParameters(includeWidgetId: cmd == "createPage")
            let violations = G2WireContractValidator.verify(command: cmd, parameters: params)
            XCTAssertEqual(violations, [], "Iteration \(iteration) violated contract: \(violations)")
        }
    }

    func testPropertyFuzzBMP4Encoder100Cases() {
        var rng = SeededRNG(seed: 0x202612110003)
        for _ in 0..<100 {
            let w = rng.nextInt(1...340)
            let h = rng.nextInt(1...180)
            var pixels = [UInt8](repeating: 0, count: w * h)
            for i in 0..<pixels.count {
                pixels[i] = UInt8(rng.nextInt(0...15))
            }
            let out = G2BMP4Encoder.encode4BitLevels(pixels, width: w, height: h)
            let inBounds = (G2BMP4Encoder.minWidth...G2BMP4Encoder.maxWidth).contains(w)
                && (G2BMP4Encoder.minHeight...G2BMP4Encoder.maxHeight).contains(h)
            if !inBounds {
                XCTAssertNil(out)
                continue
            }
            guard let bmp = out else {
                XCTFail("Expected valid BMP4 for \(w)x\(h)")
                continue
            }
            let stride = G2BMP4Encoder.rowStrideBytes(width: w)
            XCTAssertEqual(bmp.count, G2BMP4Encoder.headerByteCount + stride * h)
            XCTAssertEqual(stride % 4, 0)
            // Verify random pixel nibble round-trip in bottom-up BMP4
            for _ in 0..<5 {
                let x = rng.nextInt(0...(w - 1))
                let y = rng.nextInt(0...(h - 1))
                let fileRow = h - 1 - y
                let byte = bmp[G2BMP4Encoder.headerByteCount + fileRow * stride + (x / 2)]
                let nibble = (x % 2 == 0) ? ((byte >> 4) & 0x0F) : (byte & 0x0F)
                XCTAssertEqual(nibble, pixels[y * w + x])
            }
        }
    }

    func testGoldenContractAllTemplatesAndSchedulerEventStorm() async {
        let scheduler = G2CommandScheduler()
        var wireCommands: [(String, [String: Any])] = []
        scheduler.executor = { name, params, completion in
            wireCommands.append((name, params))
            let violations = G2WireContractValidator.verify(command: name, parameters: params)
            XCTAssertEqual(violations, [], "Wire violation for \(name): \(violations)")
            completion(.success(["ok": true]))
        }
        scheduler.setReady(true)

        let presenter = GlassWorkspacePresenter(scheduler: scheduler)
        let bmp = G2BMP4Encoder.encode4BitLevels([UInt8](repeating: 13, count: 264 * 144), width: 264, height: 144)
        let blank = Data()
        let templates: [G2PageSpec] = [
            GlassTemplates.joatReaderPage(spineLeft: blank, spineRight: blank, body: String(repeating: "Z", count: 1_400), hint: "tap", inset: true, menuItems: []),
            GlassTemplates.joatListPage(spineLeft: blank, spineRight: blank, items: ["One", "Two"], hint: "scroll"),
            GlassTemplates.joatNavigationActive(
                spineLeft: blank, spineRight: blank, turnBadgeBMP4: blank, schematicBMP4: bmp ?? blank,
                maneuverText: "Turn right", nextText: "Then left", podLabels: "SPD\nLEFT\nETA", podValues: "3 mph\n100 m\n2 min", hint: "tap"
            ),
            GlassTemplates.joatAgentTerminalDeck(
                spineLeft: blank, spineRight: blank, rosterBar: "[Claude] Codex", podDim: "", podBright: "Running", podTier: "working",
                streamDim: "old", streamBright: "new", footer: "tap", menuItems: []
            ),
        ]
        for spec in templates {
            presenter.present(spec)
            try? await Task.sleep(nanoseconds: 25_000_000)
            XCTAssertEqual(scheduler.checkInvariants(), [])
        }

        // Verify backoff + jitter & rebuildPage retry on .busy
        var rng = SeededRNG(seed: 0x998877)
        let d1 = G2CommandScheduler.backoffDelay(attempt: 1, jitterFactor: 1.0)
        let d2 = G2CommandScheduler.backoffDelay(attempt: 2, jitterFactor: 1.0)
        let d3 = G2CommandScheduler.backoffDelay(attempt: 3, jitterFactor: 1.0)
        XCTAssertLessThan(d1, d2)
        XCTAssertLessThan(d2, d3)

        var retryAttempts = 0
        scheduler.executor = { name, params, completion in
            let violations = G2WireContractValidator.verify(command: name, parameters: params)
            XCTAssertEqual(violations, [])
            if name == "rebuildPage", retryAttempts == 0 {
                retryAttempts += 1
                completion(.failure(.busy))
                return
            }
            completion(.success(["ok": true]))
        }
        presenter.pushModal(GlassTemplates.joatConfirmationPage(
            spineLeft: Data(), spineRight: Data(), title: "Confirm", question: "Send?", choices: "TAP · confirm", hint: "tap"
        ))
        try? await Task.sleep(nanoseconds: 140_000_000)
        XCTAssertEqual(retryAttempts, 1)
        XCTAssertTrue(scheduler.isPageActive)
        XCTAssertEqual(scheduler.checkInvariants(), [])

        // Verify enqueueShutdown waiter drains cleanly even if no separate "closed" event arrives
        let shutdownExp = expectation(description: "shutdown waiter resolves")
        scheduler.enqueueShutdown(exitMode: 0) {
            shutdownExp.fulfill()
        }
        await fulfillment(of: [shutdownExp], timeout: 1.0)
        XCTAssertEqual(scheduler.checkInvariants(), [])

        // Randomized 120-step scheduler storm
        scheduler.executor = { _, _, completion in
            if rng.nextInt(0...4) == 0 {
                completion(.failure(.busy))
            } else {
                completion(.success(["ok": true]))
            }
        }
        for step in 0..<120 {
            switch step % 5 {
            case 0:
                scheduler.enqueuePage(
                    name: "rebuildPage",
                    parameters: GlassTemplates.joatReaderPage(spineLeft: Data(), spineRight: Data(), body: "T\(step)", hint: "tap", inset: true, menuItems: []).validated().toWireParameters(includeWidgetId: false)
                )
            case 1:
                scheduler.enqueueTextUpdate(containerId: 3, containerName: "body", content: "Step \(step)")
            case 2:
                if let bmp {
                    scheduler.enqueueImageUpdate(containerId: 20, containerName: "navmap", bmp4Data: bmp)
                }
            case 3:
                scheduler.enqueueAudioControl(enabled: rng.nextBool())
            default:
                if rng.nextInt(0...9) == 0 {
                    scheduler.setReady(false)
                    scheduler.setReady(true)
                }
            }
            XCTAssertEqual(scheduler.checkInvariants(), [])
        }
    }

    func testIdempotentDualTempleReadyAndSyncTimeOnce() async {
        let tmpDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("joat_idem_\(UUID().uuidString)")
        try? FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmpDir) }

        let sig64 = Data(repeating: 0x22, count: 64).base64EncodedString()
        let licenseJSON = """
        {"format":"enterprise-sdk-license-v1","app_id":"com.joat.brain","licenses":[{"sn":"G2SN0012345678","signature":"\(sig64)"}]}
        """.data(using: .utf8)!
        let store = EnterpriseLicenseStore(documentsDirectory: tmpDir, bundle: .main)
        _ = try? store.saveImportedLicense(jsonData: licenseJSON)

        let mockSDK = MockXCTestG2SDK()
        let session = EnterpriseG2SessionManager(
            licenseStore: store,
            settings: .shared,
            sdkFactory: { _, _, _, onEv, onBiz, onHub, onOta in
                mockSDK.onEvent = onEv
                mockSDK.onBusinessEvent = onBiz
                mockSDK.onEvenHubEvent = onHub
                mockSDK.onOtaEvent = onOta
                return mockSDK
            }
        )
        session.bootIfPossible()

        let leftID = UUID()
        let rightID = UUID()
        for _ in 0..<2 {
            mockSDK.onEvent?(EnterpriseConnectionEvent(
                namespace: EnterpriseG2SessionManager.namespace,
                serialNumber: "G2SN0012345678",
                side: .left,
                endpointID: leftID,
                sessionGeneration: 7,
                attemptGeneration: 1,
                phase: .ready,
                failure: nil
            ))
            mockSDK.onEvent?(EnterpriseConnectionEvent(
                namespace: EnterpriseG2SessionManager.namespace,
                serialNumber: "G2SN0012345678",
                side: .right,
                endpointID: rightID,
                sessionGeneration: 7,
                attemptGeneration: 1,
                phase: .ready,
                failure: nil
            ))
            mockSDK.onEvent?(EnterpriseConnectionEvent(
                namespace: EnterpriseG2SessionManager.namespace,
                serialNumber: "G2SN0012345678",
                side: nil,
                endpointID: nil,
                sessionGeneration: 7,
                attemptGeneration: 1,
                phase: .ready,
                failure: nil
            ))
        }
        try? await Task.sleep(nanoseconds: 30_000_000)
        XCTAssertTrue(session.isReady)
        XCTAssertEqual(mockSDK.syncTimeCalls, 1)
    }

    @MainActor
    private struct ControlFixture {
        let sdk: MockXCTestG2SDK
        let session: EnterpriseG2SessionManager
        let link: EnterpriseGlassesLink
        let serial: String
        let left = UUID()
        let right = UUID()

        func connection(_ phase: EnterpriseConnectionPhase, generation: UInt64 = 7) {
            sdk.onEvent?(EnterpriseConnectionEvent(namespace: EnterpriseG2SessionManager.namespace,
                serialNumber: serial, side: nil, endpointID: nil, sessionGeneration: generation,
                attemptGeneration: 1, phase: phase, failure: nil))
        }

        func emit(_ name: String?, _ source: String? = nil, page: Int? = 42, generation: UInt64 = 7,
                  phase: String? = nil, serialOverride: String? = nil, menuID: Int? = nil) {
            var details: [String: Any] = [:]
            if let page { details["pageSessionId"] = page }
            if let source { details["source"] = source; details["kind"] = "system" }
            if let menuID { details["itemId"] = UInt64(menuID) }
            if name == "menuStartup" { details["widgetId"] = 1 }
            sdk.onEvenHubEvent?(EnterpriseHubEvent(namespace: EnterpriseG2SessionManager.namespace,
                serialNumber: serialOverride ?? serial,
                endpointID: source == "rightGlasses" ? right : left,
                side: source == "rightGlasses" ? "right" : "left",
                sessionGeneration: generation, attemptGeneration: 1,
                operation: UInt64(page ?? 0), phase: phase ?? (name == nil ? "heartbeat" : "input"),
                event: name, failure: nil, heartbeatCount: 1, details: details))
        }
    }

    private func withControls(
        prepare: @MainActor (EnterpriseGlassesLink) -> Void = { _ in },
        _ body: @MainActor (ControlFixture) async throws -> Void
    ) async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = EnterpriseLicenseStore(documentsDirectory: dir, bundle: .main)
        let serial = "G2SN0012345678"
        let signature = Data(repeating: 0x22, count: 64).base64EncodedString()
        _ = try store.saveImportedLicense(jsonData: JSONSerialization.data(withJSONObject: [
            "format": "enterprise-sdk-license-v1", "app_id": "com.joat.brain",
            "licenses": [["sn": serial, "signature": signature]]
        ]))
        let sdk = MockXCTestG2SDK()
        let session = EnterpriseG2SessionManager(licenseStore: store, settings: .shared,
            sdkFactory: { _, _, _, connection, _, hub, _ in
                sdk.onEvent = connection
                sdk.onEvenHubEvent = hub
                return sdk
            })
        session.bootIfPossible()
        let link = EnterpriseGlassesLink(session: session)
        prepare(link)

        let controls = ControlFixture(sdk: sdk, session: session, link: link, serial: serial)
        defer { session.disconnect() }
        controls.connection(.ready)
        for _ in 0..<150 where !session.scheduler.isPageActive {
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTAssertTrue(session.scheduler.isPageActive)
        controls.emit(nil, phase: "opening")
        controls.emit(nil, phase: "active")
        try await body(controls)
    }

    func testGlassesPCMRequiresAckAndStopsBeforeMuteAckOrPhoneSwitch() async throws {
        for switchToPhone in [false, true] {
            try await withControls(prepare: { link in
                link.recordingMicSource = { "on_demand" }
                link.phoneMicStarterOverrideForTesting = { true }
            }) { h in
                let pcm = Data(repeating: 0x11, count: 640)
                h.sdk.holdNext = "audioControl"
                h.link.send(["kind": "audio.control", "open": true, "source": "glasses"])
                for _ in 0..<150 where h.sdk.heldCommand == nil { try await Task.sleep(for: .milliseconds(10)) }
                let enable = try XCTUnwrap(h.sdk.heldCommand)
                h.sdk.heldCommand = nil
                h.session.onAudioPCM?(pcm, "self", 10)
                XCTAssertNil(h.link.lastGlassesDirection, "No input before acknowledgement")
                enable(.success([:]))
                for _ in 0..<150 where h.session.scheduler.hasPendingWork { try await Task.sleep(for: .milliseconds(10)) }
                h.session.onAudioPCM?(pcm, "self", 20)
                XCTAssertEqual(h.link.lastGlassesDirection, 20)
                XCTAssertEqual(h.link.dominantSpeakerRole().selfFrames, 1)

                h.sdk.holdNext = "audioControl"
                h.link.send(["kind": "audio.control", "open": switchToPhone,
                             "source": switchToPhone ? "phone" : "glasses"])
                for _ in 0..<150 where h.sdk.heldCommand == nil { try await Task.sleep(for: .milliseconds(10)) }
                let mute = try XCTUnwrap(h.sdk.heldCommand)
                h.sdk.heldCommand = nil
                XCTAssertTrue(h.session.scheduler.isAudioStreaming, "The old stream still has a firmware lease")
                XCTAssertEqual(h.link.micIsCurrentlyOpen, switchToPhone)
                h.session.onAudioPCM?(pcm, "self", 30)
                XCTAssertEqual(h.link.lastGlassesDirection, 20, "Late frames cannot enter speaker tracking or speech input")
                mute(.success([:]))
            }
        }
    }

    func testPairingAndTerminalRejectOfflineStaleAndMalformedResponses() async throws {
        let token = String(repeating: "t", count: 32)
        func parse(_ host: String, credential: String) throws -> MacPairing {
            try MacPairing.parse(JSONSerialization.data(withJSONObject: [
                "host": host, "version": 1, "terminal": credential, "messages": token, "agent": token]))
        }
        let host = "mini.example.ts.net"
        for bad in ["mini.example.ts.net/path", "mini.example.ts.net.invalid", "me@mini.example.ts.net",
                    "mini.example.ts.net:444", "https://mini.example.ts.net", "mini..ts.net", "127.0.0.1"] {
            XCTAssertThrowsError(try parse(bad, credential: token))
        }
        XCTAssertThrowsError(try parse(host, credential: token + "\n"))
        XCTAssertThrowsError(try parse(host, credential: ""))
        let pair = try parse(host, credential: token)
        XCTAssertEqual(pair.agentConfig.url, "https://mini.example.ts.net/agent/v1/chat/completions")
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [MacRelayStub.self]
        let session = URLSession(configuration: config)
        defer { session.invalidateAndCancel(); MacRelayStub.responses = []; MacRelayStub.routes = [] }
        let baseline = #"{"after":8,"texts":[]}"#
        let state = #"{"ok":true,"agents":[{"key":"codex","provider":"codex","installed":true,"loggedIn":true}]}"#
        MacRelayStub.routes = []
        MacRelayStub.responses = [(200, baseline), (200, state)]
        try await pair.verify(using: session)
        XCTAssertEqual(MacRelayStub.routes, ["/messages/v1/events", "/terminal/v1/state"])
        for invalid in [[(401, "{}")], [(200, baseline), (403, "{}")],
                        [(200, "{}")], [(200, baseline), (200, "{}")], [(200, baseline), (502, "")], []] {
            MacRelayStub.responses = invalid
            do { try await pair.verify(using: session); XCTFail("Partial or failed pairing was accepted") }
            catch { XCTAssertFalse(error.localizedDescription.contains(token)) }
        }
        let terminal = MacTerminal(config: pair.terminalConfig, session: session)
        MacRelayStub.responses = [(200, state), (401, "{}"), (200, "{}"), (200, state)]
        await terminal.fetchState()
        XCTAssertFalse(terminal.state.agents.isEmpty)
        await terminal.fetchState(quiet: true)
        XCTAssertTrue(terminal.connectionFailed, "Cached agents must not mask a refused refresh")
        await terminal.fetchState(quiet: true)
        XCTAssertTrue(terminal.connectionFailed, "An empty object cannot establish a connection")
        await terminal.fetchState()
        XCTAssertEqual(terminal.connectionState, .connected)
        MacRelayStub.routes = []
        for bad in ["{}", "offline", #"{"ok":false,"agents":[]}"#] {
            MacRelayStub.responses = [(200, bad)]
            let accepted = await terminal.sendInstruction(provider: "fixture", instruction: "stub only")
            XCTAssertFalse(accepted)
            XCTAssertNotNil(terminal.actionError)
        }
        MacRelayStub.responses = [(200, state)]
        let accepted = await terminal.sendInstruction(provider: "fixture", instruction: "stub only")
        XCTAssertTrue(accepted)
        XCTAssertEqual(MacRelayStub.routes, Array(repeating: "/terminal/v1/config", count: 4))
    }

    func testMessagesRejectsBogusInboxAndAmbiguousSendWithoutRetry() async throws {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [MacRelayStub.self]
        let session = URLSession(configuration: config)
        defer { session.invalidateAndCancel(); MacRelayStub.responses = []; MacRelayStub.routes = [] }
        let messages = MacMessages(config: .init(url: "https://mini.example.ts.net/messages", token: "fixture"),
                                   session: session)
        MacRelayStub.routes = []
        MacRelayStub.responses = [(200, "<html>Offline</html>"), (200, "{}"), (200, #"{"ok":false}"#),
                                  (200, #"{"threads":[]}"#)]
        do { _ = try await messages.threads(); XCTFail("Invalid inbox reported empty") } catch {}
        do { _ = try await messages.history("fixture"); XCTFail("Invalid history reported empty") } catch {}
        let result = await withCheckedContinuation { continuation in
            messages.send(.thread("fixture"), text: "test", clientId: "local-stub") { continuation.resume(returning: $0) }
        }
        if case .failure(let failure) = result { XCTAssertTrue(failure.possiblySent) }
        else { XCTFail("Unconfirmed send reported success") }
        XCTAssertEqual(MacRelayStub.routes.filter { $0.hasSuffix("/send") }.count, 1)
        XCTAssertFalse(messages.reachable)
        let recovered = try await messages.threads()
        XCTAssertTrue(recovered.isEmpty)
        XCTAssertTrue(messages.reachable)

        // A refused send says what to do on the Mac, and that nothing was sent.
        for (code, advice) in [("automation-reopen", "reopen JOAT"), ("automation-denied", "Automation"),
                               ("automation-pending", "Answer it"), ("automation-unavailable", "Open it there")] {
            MacRelayStub.responses = [(502, #"{"error":{"type":"send_failed","code":"\#(code)","possibly_sent":false}}"#)]
            let refused = await withCheckedContinuation { continuation in
                messages.send(.thread("fixture"), text: "test", clientId: code) { continuation.resume(returning: $0) }
            }
            guard case .failure(let failure) = refused else { XCTFail("A refused send reported success"); continue }
            XCTAssertFalse(failure.possiblySent)
            XCTAssertTrue(failure.text.contains("Not sent.") && failure.text.contains(advice), failure.text)
        }
    }

    func testMicrophoneLastIntentWinsAndLateAckCannotReviveRetiredPage() {
        for reject in [false, true] {
            let scheduler = G2CommandScheduler()
            scheduler.setReady(true)
            scheduler.noteHubLifecycleEvent(.active)
            var sent: [Bool] = []
            var reports: [Bool] = []
            scheduler.onAudioStateChanged = { reports.append($0) }
            var ack: ((Result<[String: Any], EnterpriseCommandError>) -> Void)?
            scheduler.executor = { name, params, callback in
                guard name == "audioControl", let enabled = params["enabled"] as? Bool else { return }
                sent.append(enabled)
                if sent.count == 1 { ack = callback } else { callback(.success([:])) }
            }
            scheduler.enqueueAudioControl(enabled: true)
            if reject { scheduler.noteHubLifecycleEvent(.failed, failure: "timedOut") }
            else { scheduler.enqueueAudioControl(enabled: false) }
            ack?(.success([:]))
            XCTAssertFalse(scheduler.audioEnabled)
            XCTAssertFalse(reports.contains(true), "An obsolete enable must not reopen capture in Brain")
            XCTAssertEqual(sent, reject ? [true] : [true, false])
            XCTAssertEqual(scheduler.checkInvariants(), [])
        }
    }

    func testManualDisconnectFencesDelayedReadyBeforeNextGeneration() async throws {
        try await withControls { h in
            h.session.disconnect()
            h.session.connect(serialNumber: h.serial)
            h.connection(.ready, generation: 7)
            XCTAssertFalse(h.session.isReady, "Retired READY must not reopen the old G2 session")
            h.connection(.ready, generation: 8)
            XCTAssertTrue(h.session.isReady)
        }
    }

    func testStaticTileRecoversAfterPauseRefusalsWithoutWakingClosedPage() async throws {
        for closed in [false, true] {
            let sdk = MockXCTestG2SDK()
            let scheduler = G2CommandScheduler()
            scheduler.executor = sdk.executeEvenHubCommand
            scheduler.picturesBeforeMicProvider = { true }
            scheduler.streamSmallImagesProvider = { false }
            scheduler.setReady(true)
            let presenter = GlassWorkspacePresenter(scheduler: scheduler)
            let tile = G2ImageContainerSpec(id: 20, name: "nav-map", x: 296, y: 56,
                                            width: 264, height: 144, bmp4Data: Data(repeating: 1, count: 19126))
            var spec = G2PageSpec(
                textContainers: [G2TextContainerSpec(id: 1, name: "main", x: 0, y: 0, width: 100,
                                                      height: 40, content: "Route", isEventCapture: true)],
                imageContainers: [tile])
            presenter.present(spec)
            scheduler.enqueueAudioControl(enabled: true)
            sdk.refuse = ("audioControl", .deviceRejected, 3)
            spec.imageContainers[0].bmp4Data = Data(repeating: 2, count: 19126)
            presenter.present(spec)
            for _ in 0..<250 where (sdk.refuse?.times ?? 0) > 0 { try await Task.sleep(for: .milliseconds(10)) }
            XCTAssertEqual(sdk.refuse?.times, 0)
            scheduler.closedByWearer = closed
            try await Task.sleep(for: .milliseconds(1200))
            let images = sdk.sentCommands.filter { $0.name == "updateImage" }
            XCTAssertEqual(images.count, closed ? 1 : 2)
            XCTAssertEqual(images.last?.parameters["data"] as? Data, closed ? tile.bmp4Data : spec.imageContainers[0].bmp4Data)
            XCTAssertEqual(sdk.imagesWhileStreaming, 0)
            XCTAssertEqual(sdk.sentCommands.filter { $0.name == "createPage" }.count, 1)
        }
    }

    func testImageResumeRejectionReachesCaptureOwner() async throws {
        let scheduler = G2CommandScheduler()
        scheduler.picturesBeforeMicProvider = { true }
        scheduler.streamSmallImagesProvider = { false }
        var openings = 0
        var refusals = 0
        scheduler.onAudioRefused = { refusals += 1 }
        scheduler.executor = { name, parameters, done in
            if name == "audioControl", parameters["enabled"] as? Bool == true {
                openings += 1
                if openings > 1 { done(.failure(.deviceRejected)); return }
            }
            done(.success([:]))
        }
        scheduler.setReady(true)
        scheduler.enqueuePage(name: "createPage", parameters: ["widgetId": 11417])
        scheduler.enqueueAudioControl(enabled: true)
        scheduler.enqueueImageUpdate(containerId: 20, containerName: "nav-map", bmp4Data: Data(repeating: 2, count: 19126))
        for _ in 0..<200 where scheduler.hasPendingWork { try await Task.sleep(nanoseconds: 10_000_000) }
        XCTAssertEqual(openings, 2)
        XCTAssertFalse(scheduler.isAudioStreaming)
        XCTAssertEqual(refusals, 1, "A rejected resume cannot silently strand the wearer")
    }

    func testRecoveryRejectsLateReadyWhileNewPairIsConnecting() async throws {
        try await withControls { h in
            h.connection(.disconnected)
            h.connection(.connecting, generation: 8)
            let epoch = h.session.scheduler.pageEpoch
            h.connection(.ready, generation: 7)
            XCTAssertFalse(h.session.isReady)
            XCTAssertEqual(h.session.overallPhase, .connecting)
            XCTAssertEqual(h.session.scheduler.pageEpoch, epoch, "Old session cannot claim the command writer")
            h.connection(.ready, generation: 8)
            XCTAssertTrue(h.session.isReady)
            for _ in 0..<100 where !h.session.scheduler.isPageActive { try await Task.sleep(nanoseconds: 10_000_000) }
            XCTAssertTrue(h.session.scheduler.isPageActive)
            XCTAssertGreaterThan(h.session.scheduler.pageEpoch, epoch)
        }
    }

    func testLatestLayoutBeforePairReadyStillCreatesFirstPage() {
        let scheduler = G2CommandScheduler()
        let presenter = GlassWorkspacePresenter(scheduler: scheduler)
        var commands: [String] = []
        scheduler.executor = { name, parameters, finish in
            commands.append(name)
            if name == "createPage" {
                XCTAssertEqual(parameters["widgetId"] as? Int, G2DisplayLimits.widgetId)
            }
            finish(.success([:]))
        }
        presenter.present(GlassTemplates.joatReaderPage(spineLeft: Data(), spineRight: Data(), body: "old", hint: "tap", inset: true, menuItems: []))
        presenter.present(GlassTemplates.joatListPage(spineLeft: Data(), spineRight: Data(), items: ["New note", "Saved note"], hint: "tap"))
        XCTAssertTrue(commands.isEmpty)
        scheduler.setReady(true)
        XCTAssertEqual(commands.first, "createPage")
        XCTAssertFalse(commands.contains("rebuildPage"))
        XCTAssertTrue(scheduler.isPageActive)
        presenter.present(GlassTemplates.joatReaderPage(spineLeft: Data(), spineRight: Data(), body: "current", hint: "tap", inset: true, menuItems: []))
        XCTAssertEqual(commands.filter { $0 == "createPage" }.count, 1)
        XCTAssertTrue(commands.contains("rebuildPage"))
    }

    func testMotionReportsStopWhenMuteOvertakesEnable() {
        let scheduler = G2CommandScheduler()
        scheduler.setReady(true)
        scheduler.noteHubLifecycleEvent(.active)
        var sent: [Bool] = []
        var ack: ((Result<[String: Any], EnterpriseCommandError>) -> Void)?
        scheduler.executor = { name, params, callback in
            guard name == "imuControl", let enabled = params["enabled"] as? Bool else { return }
            sent.append(enabled)
            if sent.count == 1 { ack = callback } else { callback(.success([:])) }
        }
        scheduler.enqueueImuControl(enabled: true)
        scheduler.enqueueImuControl(enabled: false)
        ack?(.success([:]))
        XCTAssertFalse(scheduler.imuEnabled)
        XCTAssertEqual(sent, [true, false])
    }

    @MainActor private func listNotifications(_ link: EnterpriseGlassesLink, _ bodies: [String]) async throws {
        link.send(["kind": "hud.notifications", "cards": bodies.enumerated().map { i, body -> [String: Any] in
            ["id": "n-\(i)", "app": i.isMultiple(of: 2) ? "Messages" : "Mail", "sender": "Sender \(i)", "body": body,
             "at": Date().timeIntervalSince1970 * 1000]
        }])
        try await Task.sleep(nanoseconds: 80_000_000)
        for _ in 0..<200 where link.session.scheduler.hasPendingWork { try await Task.sleep(nanoseconds: 10_000_000) }
    }

    @MainActor private func holdImage(_ h: ControlFixture) async throws {
        let scheduler = h.session.scheduler
        for _ in 0..<180 where scheduler.hasPendingWork { try await Task.sleep(nanoseconds: 10_000_000) }
        h.sdk.holdNext = "updateImage"
        // A picture that is already on the page is not sent again, so each one differs.
        scheduler.enqueueImageUpdate(containerId: 18, containerName: "hdr-right",
            bmp4Data: Data(repeating: UInt8(truncatingIfNeeded: h.sdk.sentCommands.count), count: 4096))
        for _ in 0..<100 where h.sdk.heldCommand == nil { try await Task.sleep(nanoseconds: 10_000_000) }
        XCTAssertEqual(scheduler.inFlightCommand, "updateImage")
        XCTAssertNotNil(h.sdk.heldCommand)
    }

    func testNewSessionMenuFollowsTheDisplayedAgent() async throws {
        try await withControls { h in
            var selections = [String]()
            var switched = [String]()
            h.link.onUplink = { _, message, _ in
                guard let event = message["event"] as? [String: Any] else { return }
                if event["selectedName"] as? String == "terminal-switch-antigravity" {
                    switched.append((event["laneKey"] as? String ?? "") + "/" + (event["openingSelectionId"] as? String ?? ""))
                }
                guard event["selectedName"] as? String == "terminal-new-session" else { return }
                selections.append(event["openingSelectionId"] as? String ?? "")
            }
            @MainActor func display(_ lane: String) async throws -> Int {
                h.link.send(["kind": "agent_terminal.view", "terminal": [
                    "laneKey": lane, "focus": lane, "state": "ready", "openingRequestId": "visit",
                    "openingSelectionId": lane, "supportsSessionMenu": true
                ]])
                try await Task.sleep(for: .milliseconds(150))
                return try XCTUnwrap(h.link.presenter.activeSpec?.menuItems.first { $0.itemName == "+ New session" }?.itemId)
            }
            let old = try await display("claude")
            let formerSwitch = try XCTUnwrap(h.link.presenter.activeSpec?.menuItems.first { $0.itemName == "Switch: Antigravity" }?.itemId)
            let current = try await display("codex")
            let currentSwitch = try XCTUnwrap(h.link.presenter.activeSpec?.menuItems.first { $0.itemName == "Switch: Antigravity" }?.itemId)
            h.emit("menuItemClick", menuID: formerSwitch)
            h.emit("menuItemClick", menuID: currentSwitch)
            XCTAssertEqual(switched, ["codex/codex"])
            XCTAssertNotEqual(old, current)
            h.emit("menuItemClick", menuID: old)
            h.emit("menuItemClick", menuID: current)
            XCTAssertEqual(selections, ["codex"])
        }
    }

    func testGesturesDuringPictureAndScreenReplacement() async throws {
        try await withControls { h in
            try await listNotifications(h.link, ["one", "two", "three"])
            try await holdImage(h)
            let marker = h.sdk.sentCommands.count
            h.emit("scrollDown", "ring")
            h.emit("scrollDown", "leftGlasses")
            XCTAssertEqual(h.session.lastControlInput, "Left temple · scrollDown")
            XCTAssertEqual(h.sdk.sentCommands.count, marker, "No concurrent writes during an image")
            let first = try XCTUnwrap(h.sdk.heldCommand)
            h.sdk.heldCommand = nil
            first(.success([:]))
            XCTAssertTrue(h.sdk.sentCommands.dropFirst(marker).contains {
                $0.name == "updateText" && $0.parameters["containerName"] as? String == "pane-l"
            }, "A live swipe should catch up on the first available write")
            var selections: [String] = []
            h.link.onUplink = { kind, body, _ in
                guard kind == "input", let event = body["event"] as? [String: Any],
                      event["containerName"] as? String == "capdata",
                      let id = event["requestId"] as? String else { return }
                if event["selectedName"] as? String == "AGENT TERMINAL" {
                    XCTAssertEqual(event["terminalPickerID"] as? String, "render-1")
                }
                selections.append(id)
            }
            for (i, title) in ["MESSAGES", "MAIL", "REMINDERS", "QUICKNOTES", "NEWS", "AGENT TERMINAL"].enumerated() {
                try await holdImage(h)
                let next = "screen-\(i)"
                let epoch = h.session.scheduler.pageEpoch
                h.link.send(["kind": "hud.list", "title": title, "requestId": next,
                             "terminalPickerID": "render-1", "items": ["Example \(title) row"], "selectable": true, "hint": "tap"])
                h.emit("click", "ring")
                XCTAssertFalse(selections.contains(next), "Tap on the old screen selected \(title) before mount")
                let finish = try XCTUnwrap(h.sdk.heldCommand)
                h.sdk.heldCommand = nil
                finish(.success([:]))
                for _ in 0..<100 {
                    if h.session.scheduler.pageEpoch > epoch && !h.session.scheduler.pageTransitionPending { break }
                    try await Task.sleep(nanoseconds: 10_000_000)
                }
                XCTAssertGreaterThan(h.session.scheduler.pageEpoch, epoch)
                XCTAssertFalse(h.session.scheduler.pageTransitionPending)
                XCTAssertEqual(h.session.scheduler.checkInvariants(), [])
                h.emit("click", "rightGlasses")
                XCTAssertEqual(selections.filter { $0 == next }.count, 1, "One action after \(title) mounted")
                h.emit("doubleClick", "ring")
            }
        }
    }

    /// Even: "A `failure` of `busy` means the SDK did not accept the request. The page that was already
    /// open stays open." No page event follows, so JOAT has to draw its screen again by itself. Until
    /// it does, the glasses show the old screen and every press is dropped.
    func testPressesComeBackAfterThePageChangeIsRefused() async throws {
        for command in ["rebuildPage", "createPage"] {
            try await withControls { h in
                var chosen: [String] = []
                h.link.onUplink = { kind, body, _ in
                    guard kind == "input", let event = body["event"] as? [String: Any],
                          event["containerName"] as? String == "capdata",
                          let id = event["requestId"] as? String else { return }
                    chosen.append(id)
                }
                for _ in 0..<200 where h.session.scheduler.hasPendingWork { try await Task.sleep(nanoseconds: 10_000_000) }
                h.sdk.refuse = (command, .invalidArguments, 1)
                let list: [String: Any] = ["kind": "hud.list", "title": "MAIL", "requestId": "mail-1",
                                           "items": ["First", "Second"], "selectable": true, "hint": "tap"]
                if command == "createPage" {
                    // Closed on the glasses, then opened again from the glasses menu: that is the one
                    // page JOAT creates after a Close, and here the glasses refuse it.
                    h.emit("exit", phase: "closed")
                    h.emit("menuStartup", page: nil)
                } else {
                    h.link.send(list)
                }
                for _ in 0..<300 where h.sdk.refuse?.times != 0 || h.session.scheduler.pageTransitionPending {
                    try await Task.sleep(nanoseconds: 10_000_000)
                }
                XCTAssertEqual(h.sdk.refuse?.times, 0, "\(command) was never refused")
                XCTAssertFalse(h.session.scheduler.pageTransitionPending, "\(command): the screen was not drawn again")
                if command == "createPage" {
                    h.emit(nil, page: 43, phase: "opening")
                    h.emit(nil, page: 43, phase: "active")
                    h.link.send(list)
                    for _ in 0..<300 where h.session.scheduler.hasPendingWork || h.session.scheduler.pageTransitionPending {
                        try await Task.sleep(nanoseconds: 10_000_000)
                    }
                }
                h.emit("click", "ring", page: command == "createPage" ? 43 : 42)
                XCTAssertEqual(chosen, ["mail-1"], "\(command): the ring tap was dropped")
                XCTAssertEqual(h.session.scheduler.checkInvariants(), [])
            }
        }
    }

    /// Even: `isEventCapture` is for "Text and list containers; at most one per page", and only system
    /// input names the ring. A page therefore needs exactly one such container, and a press has to do the
    /// same thing whether it arrives as system input from the ring or a temple, or as the container's own.
    func testR1EmptyHomeFeedbackIsTextOnlyAndCannotClearAnArrival() async throws {
        try await withControls { h in
            try await listNotifications(h.link, [])
            var inputs = 0
            h.link.onUplink = { kind, _, _ in if kind == "input" { inputs += 1 } }
            let start = h.sdk.sentCommands.count
            h.emit("click", "ring", page: 41)
            h.emit("click", "ring", generation: 6)
            XCTAssertEqual(h.sdk.sentCommands.count, start)
            h.emit("click", "ring")
            h.emit("click", "ring")
            try await Task.sleep(nanoseconds: 100_000_000)
            let feedback = h.sdk.sentCommands.dropFirst(start)
            XCTAssertEqual(feedback.map(\.name), ["updateText"])
            XCTAssertEqual(feedback.first?.parameters["containerName"] as? String, "pane")
            XCTAssertEqual(feedback.first?.parameters["content"] as? String, "R1 tap · Inbox empty")
            XCTAssertEqual(inputs, 0)
            try await listNotifications(h.link, ["Arrived"])
            let after = h.sdk.sentCommands.count
            try await Task.sleep(nanoseconds: 1_150_000_000)
            XCTAssertFalse(h.sdk.sentCommands.dropFirst(after).contains {
                $0.parameters["containerName"] as? String == "pane"
            })
            XCTAssertTrue(h.link.presenter.activeSpec?.textContainers.contains {
                $0.name == "pane" && $0.content.contains("Arrived")
            } == true)
            XCTAssertEqual(inputs, 0)
        }
    }

    func testR1FeedbackDefersRestorationWhileDisplayIsAsleep() async throws {
        try await withControls { h in
            try await listNotifications(h.link, [])
            h.emit("scrollDown", "ring")
            try await Task.sleep(nanoseconds: 80_000_000)
            XCTAssertEqual(h.sdk.sentCommands.last?.parameters["content"] as? String, "R1 swipe · Inbox empty")
            h.emit("timeoutPageEnter")
            let asleep = h.sdk.sentCommands.count
            h.emit("click", "ring")
            try await Task.sleep(nanoseconds: 1_150_000_000)
            XCTAssertEqual(h.sdk.sentCommands.count, asleep)
            h.emit("timeoutPageExit")
            XCTAssertEqual(h.sdk.sentCommands.last?.parameters["content"] as? String, "No new notifications")
            h.emit("doubleClick", "leftGlasses")
            try await Task.sleep(nanoseconds: 100_000_000)
            XCTAssertEqual(h.sdk.sentCommands.last?.parameters["content"] as? String, "Double tap · Inbox empty")
            try await Task.sleep(nanoseconds: 1_050_000_000)
            XCTAssertEqual(h.sdk.sentCommands.last?.parameters["content"] as? String, "No new notifications")
        }
    }

    func testRingPressesDoWhatTemplePressesDoOnEveryScreen() async throws {
        let screens: [(name: String, show: @MainActor (ControlFixture) async throws -> Void)] = [
            ("empty Home", { _ in }),
            ("Home", { h in try await self.listNotifications(h.link, ["one", "two", "three"]) }),
            ("notification", { h in
                try await self.listNotifications(h.link, ["one", "two", "three"])
                h.emit("click", "leftGlasses")
            }),
            ("list", { h in h.link.send(["kind": "hud.list", "title": "MAIL", "requestId": "r",
                "items": ["First", "Second"], "selectable": true, "hint": "tap"]) }),
            ("reader", { h in h.link.send(["kind": "hud.list", "title": "NEWS · ARTICLE", "requestId": "r",
                "items": [], "body": String(repeating: "A long article line. ", count: 90), "hint": "2x tap: back"]) }),
            ("destination", { h in h.link.send(["kind": "navigation.view", "sessionId": "s", "requestId": "r", "generation": 1,
                "navigation": ["view": "destination", "primary": "Library", "secondary": "1 Main St"]]) }),
            ("conversation", { h in h.link.send(["kind": "assistant.conversation", "operation": "replace",
                "conversationId": "c", "revision": 1, "state": "ready",
                "turns": [["role": "user", "text": "Hi"], ["role": "assistant", "text": "Hello"]]]) }),
            ("prompt", { h in h.link.send(["kind": "prompt.present", "promptId": "p", "question": "What next?"]) }),
        ]
        @MainActor func settle(_ h: ControlFixture) async throws {
            // A list can still be preparing before the scheduler has a command.
            try await Task.sleep(nanoseconds: 60_000_000)
            for _ in 0..<200 {
                if !h.link.awaitingListRender && !h.session.scheduler.hasPendingWork &&
                    !h.session.scheduler.pageTransitionPending { return }
                try await Task.sleep(nanoseconds: 10_000_000)
            }
            XCTFail("The target page never became ready for input")
        }
        for screen in screens {
            for press in ["click", "doubleClick", "scrollDown", "scrollUp"] {
                var outcomes: [String: [String]] = [:]
                // Hold the Home clock constant so a minute rollover cannot add
                // an unrelated time update to just one of the input paths.
                let displayTime = Date()
                for form in ["leftGlasses", "rightGlasses", "ring", "container"] {
                    try await withControls(prepare: { $0.clockNowProviderForTesting = { displayTime } }) { h in
                        try await screen.show(h)
                        try await settle(h)
                        let page = try XCTUnwrap(h.sdk.sentCommands.last { ["createPage", "rebuildPage"].contains($0.name) })
                        let texts = page.parameters["textObjects"] as? [[String: Any]] ?? []
                        let lists = page.parameters["listObjects"] as? [[String: Any]] ?? []
                        let capturing = (texts + lists).filter { $0["isEventCapture"] as? Bool == true }
                        XCTAssertEqual(capturing.count, 1, "\(screen.name) must have one container that takes input")
                        var did: [String] = []
                        h.link.onUplink = { kind, body, _ in
                            let event = body["event"] as? [String: Any]
                            did.append("\(kind) \(event?["containerName"] ?? body["action"] ?? "") \(event?["selectedName"] ?? "") \(event?["selectedIndex"] ?? "")")
                        }
                        let before = h.sdk.sentCommands.count
                        if form == "container", let box = capturing.first {
                            var details: [String: Any] = ["pageSessionId": 42, "containerId": box["containerId"] ?? 0,
                                "containerName": box["containerName"] ?? "", "kind": lists.isEmpty ? "text" : "list"]
                            if !lists.isEmpty { details["selectedItemIndex"] = press == "scrollDown" ? 1 : 0; details["selectedItemName"] = "First" }
                            h.sdk.onEvenHubEvent?(EnterpriseHubEvent(namespace: EnterpriseG2SessionManager.namespace,
                                serialNumber: h.serial, endpointID: h.left, side: "left", sessionGeneration: 7, attemptGeneration: 1,
                                operation: 42, phase: "input", event: press, failure: nil, heartbeatCount: 1, details: details))
                        } else {
                            h.emit(press, form)
                        }
                        try await settle(h)
                        did += h.sdk.sentCommands.dropFirst(before).filter { $0.name != "updateImage" && $0.name != "audioControl" }.map {
                            "\($0.name) \($0.parameters["containerName"] ?? "")"
                        }
                        outcomes[form] = did
                    }
                }
                XCTAssertEqual(outcomes["rightGlasses"], outcomes["leftGlasses"], "\(screen.name) \(press): temples differ")
                XCTAssertEqual(outcomes["ring"], outcomes["leftGlasses"], "\(screen.name) \(press): ring and temple differ")
                XCTAssertEqual(outcomes["container"], outcomes["leftGlasses"], "\(screen.name) \(press): container and temple differ")
                print("PRESS \(screen.name) \(press): \(outcomes["ring"] ?? [])")
            }
        }
    }

    func testUnseenConfirmationCannotConsumeInputDuringRebuild() async throws {
        try await withControls { h in
            let gate = ConfirmGate(link: h.link)
            var decisions: [ConfirmGate.Outcome] = []
            h.link.onUplink = { [weak gate] kind, body, _ in
                if kind == "confirm" { gate?.handle(kind: kind, message: body) }
            }
            try await holdImage(h)
            let image = try XCTUnwrap(h.sdk.heldCommand)
            h.sdk.heldCommand = nil
            h.sdk.holdNext = "rebuildPage"
            gate.ask(prompt: "Local only?", payload: "fixture") { decisions.append($0) }
            h.emit("click", "leftGlasses")
            XCTAssertTrue(gate.hasPending)
            image(.success([:]))
            for _ in 0..<100 where h.sdk.heldCommand == nil { try await Task.sleep(nanoseconds: 10_000_000) }
            let rebuild = try XCTUnwrap(h.sdk.heldCommand)
            h.sdk.heldCommand = nil
            h.emit("click", "ring")
            rebuild(.success([:]))
            try await Task.sleep(nanoseconds: 550_000_000)
            XCTAssertTrue(decisions.isEmpty, "A tap before the ACK must never become delayed approval")
            h.emit("doubleClick", "ring")
            XCTAssertEqual(decisions, [.declined])
        }
    }

    func testOldBluetoothCallbacksCannotReplaceReadyPairDuringUpload() async throws {
        try await withControls { h in
            try await holdImage(h)
            let finish = try XCTUnwrap(h.sdk.heldCommand)
            h.sdk.heldCommand = nil
            let count = h.sdk.sentCommands.count
            h.connection(.disconnected, generation: 6)
            XCTAssertEqual(h.session.overallPhase, .ready)
            XCTAssertEqual(h.session.leftPhase, .ready)
            XCTAssertEqual(h.session.rightPhase, .ready)
            h.connection(.connecting, generation: 6)
            XCTAssertTrue(h.session.isReady)
            h.connection(.ready, generation: 6)
            h.emit("scrollDown", "ring", generation: 7)
            XCTAssertEqual(h.session.lastControlInput, "R1 · scrollDown")
            XCTAssertEqual(h.sdk.sentCommands.count, count)
            XCTAssertEqual(h.session.scheduler.inFlightCommand, "updateImage")
            finish(.success([:]))
            XCTAssertTrue(h.session.scheduler.isPageActive)
        }
    }

    func testDisconnectDuringPictureDoesNotReleaseSuccessorOrReplayQueuedInput() async throws {
        try await withControls { h in
            try await listNotifications(h.link, ["one", "two", "three"])
            try await holdImage(h)
            let old = try XCTUnwrap(h.sdk.heldCommand)
            h.sdk.heldCommand = nil
            h.emit("scrollDown", "ring")
            h.connection(.disconnected)
            let marker = h.sdk.sentCommands.count
            h.sdk.holdNext = "createPage"
            h.connection(.ready, generation: 8)
            for _ in 0..<100 where h.sdk.heldCommand == nil { try await Task.sleep(nanoseconds: 10_000_000) }
            let next = try XCTUnwrap(h.sdk.heldCommand)
            h.sdk.heldCommand = nil
            old(.success([:]))
            h.emit("click", "ring", generation: 7)
            XCTAssertEqual(h.session.scheduler.inFlightCommand, "createPage")
            XCTAssertFalse(h.session.scheduler.isPageActive)
            XCTAssertNil(h.session.lastControlInput)
            next(.success([:]))
            XCTAssertTrue(h.session.scheduler.isPageActive)
            XCTAssertFalse(h.sdk.sentCommands.dropFirst(marker).contains {
                $0.name == "updateText" && $0.parameters["containerName"] as? String == "pane-l"
            })
            XCTAssertEqual(h.session.scheduler.checkInvariants(), [])
        }
    }

    func testAssistantRestoresThinkingAndScrolledHistoryAfterBluetoothLoss() async throws {
        var brain: Brain?
        try await withControls(prepare: { link in
            brain = Brain(stt: Transcriber(), shadow: nil, voice: Voice(), enterprise: link)
            brain?.macMessages.stop()
        }) { h in
            let phone = try XCTUnwrap(brain)
            @MainActor func content() -> String {
                h.link.presenter.activeSpec?.textContainers.first { $0.name == "conversation" }?.content ?? ""
            }
            @MainActor func waitForPage() async throws {
                for _ in 0..<200 where !h.session.scheduler.isPageActive || h.session.scheduler.hasPendingWork {
                    try await Task.sleep(for: .milliseconds(10))
                }
                XCTAssertTrue(h.session.scheduler.isPageActive)
            }
            phone.beginStreamingConversationForTesting(user: "What is happening?")
            try await waitForPage()
            let id = phone.currentConversationId
            let turns = phone.currentTurns
            h.connection(.disconnected)
            h.connection(.ready, generation: 8)
            try await waitForPage()
            XCTAssertEqual(phone.currentConversationId, id)
            XCTAssertEqual(phone.currentTurns, turns)
            let thinking = content()
            XCTAssertTrue(thinking.contains("● ○"))
            XCTAssertFalse(thinking.contains("Thinking"))
            for _ in 0..<150 where content() == thinking { try await Task.sleep(for: .milliseconds(10)) }
            XCTAssertTrue(content().contains("○ ●"))
            XCTAssertFalse(content().contains("Thinking"))
            XCTAssertNotEqual(content(), thinking)
            h.emit(nil, page: 43, generation: 8, phase: "opening")
            h.emit(nil, page: 43, generation: 8, phase: "active")
            let rows = (0..<12).map { ["role": "assistant", "text": "line-\($0)!"] }
            h.link.send(["kind": "assistant.conversation", "conversationId": id, "revision": 5,
                         "state": "answering", "turns": rows])
            try await waitForPage()
            h.emit("scrollUp", "ring", page: 43, generation: 8)
            XCTAssertTrue(content().contains("line-10!"))
            XCTAssertFalse(content().contains("line-11!"))
            h.connection(.disconnected, generation: 8)
            let before = h.sdk.sentCommands.count
            h.link.send(["kind": "assistant.conversation", "conversationId": id, "revision": 6,
                         "state": "ready", "turns": rows + [["role": "assistant", "text": "offline answer"]]])
            XCTAssertEqual(h.sdk.sentCommands.count, before)
            h.connection(.ready, generation: 9)
            try await waitForPage()
            XCTAssertTrue(content().contains("line-10!"))
            XCTAssertFalse(content().contains("line-11!"))
            h.emit(nil, page: 44, generation: 9, phase: "opening")
            h.emit(nil, page: 44, generation: 9, phase: "active")
            for _ in 0..<2 { h.emit("scrollDown", "ring", page: 44, generation: 9) }
            XCTAssertTrue(content().contains("offline answer"))
        }
    }

    func testRecoveryRejectsExplicitDisconnectClosedCardAndCompetingNotes() async throws {
        for stop in ["disconnect", "exit", "notes", "dismiss"] {
            try await withControls { h in
                h.link.send(["kind": "assistant.conversation", "conversationId": "private", "revision": 1,
                             "state": "ready", "turns": [["role": "assistant", "text": "private reply"]]])
                for _ in 0..<150 where h.session.scheduler.hasPendingWork { try await Task.sleep(for: .milliseconds(10)) }
                if stop == "exit" { h.emit("exit", "rightGlasses", phase: "closed") }
                h.connection(.disconnected)
                if stop == "disconnect" {
                    h.session.disconnect()
                    h.session.connect(serialNumber: h.serial)
                } else if stop == "notes" {
                    h.link.noteOwnsDisplay = { true }
                } else if stop == "dismiss" {
                    h.link.send(["kind": "assistant.conversation", "operation": "dismiss", "conversationId": "private"])
                }
                h.connection(.ready, generation: 8)
                for _ in 0..<150 where !h.session.isReady { try await Task.sleep(for: .milliseconds(10)) }
                XCTAssertTrue(h.session.isReady, stop)
                XCTAssertFalse(h.link.presenter.activeSpec?.textContainers.contains { $0.name == "conversation" } == true, stop)
                if stop == "exit" { XCTAssertFalse(h.session.scheduler.hasPageLease) }
            }
        }
    }

    func testTerminalRefreshKeepsAssistantButNewVisitSwitchesSurface() async throws {
        try await withControls { h in
            @MainActor func terminal(_ visit: String, _ selection: String, _ state: String) {
                h.link.send(["kind": "agent_terminal.view", "terminal": [
                    "conversationId": "c1", "focus": "Claude", "state": state, "visitId": visit,
                    "openingSelectionId": selection, "messages": [["id": "m", "role": "assistant", "text": selection]]
                ]])
            }
            @MainActor func reader() -> String? {
                h.link.presenter.activeSpec?.textContainers.first { $0.name == "conversation" }?.content
            }
            @MainActor func waitForPage() async throws {
                for _ in 0..<200 where h.session.scheduler.hasPendingWork || !h.session.scheduler.isPageActive {
                    try await Task.sleep(for: .milliseconds(10))
                }
            }
            terminal("visit-a", "run-a", "running")
            let rows = (0..<12).map { ["role": "assistant", "text": "line-\($0)!"] }
            h.link.send(["kind": "assistant.conversation", "conversationId": "reader", "revision": 1,
                         "state": "ready", "turns": rows])
            try await waitForPage()
            h.emit("scrollUp", "ring")
            let reading = try XCTUnwrap(reader())
            XCTAssertTrue(reading.contains("line-10!"))
            XCTAssertFalse(reading.contains("line-11!"))
            terminal("visit-a", "run-a", "running")
            terminal("visit-a", "run-b", "running")
            var stopped: [String] = []
            h.link.onUplink = { kind, payload, _ in
                if kind == "terminal.action", payload["action"] as? String == "cancel_terminal" {
                    stopped.append(payload["openingSelectionId"] as? String ?? "")
                }
            }
            try await waitForPage()
            for source in ["temple", "ring"] {
                h.emit("longPress", source)
                h.emit("longPressRelease", source)
            }
            XCTAssertEqual(stopped, [])
            XCTAssertEqual(reader(), reading)
            h.emit("doubleClick", "temple")
            try await waitForPage()
            XCTAssertNil(reader())
            h.emit("longPress", "ring")
            h.emit("longPressRelease", "ring")
            XCTAssertEqual(stopped, ["run-b"])
            h.link.send(["kind": "assistant.conversation", "conversationId": "again", "revision": 1,
                         "state": "ready", "turns": rows])
            try await waitForPage()
            h.emit("scrollUp", "ring")
            try await waitForPage()
            terminal("visit-a", "settled", "ready")
            XCTAssertEqual(reader(), reading)
            h.connection(.disconnected)
            h.connection(.ready, generation: 8)
            try await waitForPage()
            XCTAssertEqual(reader(), reading)
            h.emit(nil, page: 43, generation: 8, phase: "opening")
            h.emit(nil, page: 43, generation: 8, phase: "active")
            // The conversation wins recovery. Explicitly open a fresh terminal visit.
            terminal("visit-c", "run-c", "running")
            try await waitForPage()
            XCTAssertNil(reader())
            h.emit("longPress", "ring", page: 43, generation: 8)
            h.emit("longPressRelease", "ring", page: 43, generation: 8)
            XCTAssertEqual(stopped, ["run-b", "run-c"])
            h.link.send(["kind": "assistant.conversation", "conversationId": "second", "revision": 1,
                         "state": "ready", "turns": rows])
            try await waitForPage()
            XCTAssertNotNil(reader())
            terminal("visit-b", "run-d", "ready")
            XCTAssertNil(reader())
        }
    }

    func testTerminalReconnectKeepsReaderAboveNewOutput() async throws {
        try await withControls { h in
            @MainActor func show(_ visit: String, count: Int, resumed: Bool = false) {
                let messages = (0..<count).map { ["role": "assistant", "text": "turn-\($0)!"] }
                h.link.send(["kind": "agent_terminal.view", "terminal": [
                    "conversationId": "c1", "focus": "Claude", "state": "ready",
                    "visitId": visit, "openingSelectionId": visit, "messages": messages, "resumedVisit": resumed
                ]])
            }
            @MainActor func excerpt() -> [String] {
                h.link.presenter.activeSpec?.textContainers.filter { $0.name.hasPrefix("terminal-txt") }.map(\.content) ?? []
            }
            show("v1", count: 12)
            for _ in 0..<200 where h.session.scheduler.hasPendingWork { try await Task.sleep(for: .milliseconds(10)) }
            h.emit("scrollUp", "ring")
            let before = excerpt()
            XCTAssertTrue(before.contains { $0.contains("turn-10!") })
            XCTAssertFalse(before.contains { $0.contains("turn-11!") })
            h.connection(.disconnected)
            h.connection(.ready, generation: 8)
            show("v2", count: 14, resumed: true)
            XCTAssertEqual(excerpt(), before)
            show("v2", count: 16, resumed: true)
            XCTAssertEqual(excerpt(), before)
            show("v3", count: 16)
            XCTAssertTrue(excerpt().contains { $0.contains("turn-15!") })
        }
    }

    func testContinueOnlyOffersAtEndOfCompletedReplyAndRoutesOneTap() async throws {
        try await withControls { h in
            var choices: [String] = []
            h.link.onUplink = { kind, payload, _ in
                guard kind == "input", let event = payload["event"] as? [String: Any],
                      let action = event["selectedName"] as? String else { return }
                choices.append(action)
            }
            @MainActor func offered() -> Bool {
                h.link.presenter.activeSpec?.textContainers.contains {
                    $0.name == "conversation" && $0.content.contains("Continue?")
                } == true
            }
            @MainActor func snapshot(_ revision: Int, state: String = "ready", delay: Int = 80) {
                h.link.send(["kind": "assistant.conversation", "conversationId": "reader",
                    "revision": revision, "state": state, "continueAfterMs": delay,
                    "turns": (0..<11).map { ["role": "assistant", "text": "line-\($0)"] }])
            }
            snapshot(1, state: "answering")
            try await Task.sleep(for: .milliseconds(150))
            XCTAssertFalse(offered())
            snapshot(2, delay: 0)
            try await Task.sleep(for: .milliseconds(150))
            XCTAssertFalse(offered())
            for (i, source) in ["ring", "rightGlasses"].enumerated() {
                snapshot(3 + i)
                h.emit("scrollUp", source)
                try await Task.sleep(for: .milliseconds(150))
                XCTAssertFalse(offered())
                h.emit("scrollDown", source)
                for _ in 0..<150 where !offered() || h.session.scheduler.hasPendingWork {
                    try await Task.sleep(for: .milliseconds(10))
                }
                XCTAssertTrue(offered())
                h.emit("click", source)
                XCTAssertFalse(offered())
                XCTAssertEqual(choices, Array(repeating: "continue", count: i + 1))
            }
            snapshot(5)
            h.emit("doubleClick", "ring")
            try await Task.sleep(for: .milliseconds(150))
            XCTAssertFalse(offered())
            XCTAssertEqual(choices.last, "exit")
        }
    }

    func testAssistantThinkingMovesOnlyTextAndStopsOnAnswer() async throws {
        try await withControls { h in
            @MainActor func content() -> String {
                h.link.presenter.activeSpec?.textContainers.first { $0.name == "conversation" }?.content ?? ""
            }
            let question = ["role": "user", "text": "What is next?"]
            h.link.send(["kind": "assistant.conversation", "conversationId": "live", "revision": 1,
                         "state": "thinking", "turns": [question]])
            for _ in 0..<150 where h.session.scheduler.hasPendingWork { try await Task.sleep(nanoseconds: 10_000_000) }
            h.emit("scrollDown", "ring", page: 41)
            h.emit("scrollDown", "ring")
            let start = h.sdk.sentCommands.count
            let initial = content()
            XCTAssertTrue(initial.contains("● ○"))
            XCTAssertFalse(initial.contains("Thinking"))
            for _ in 0..<100 where content() == initial { try await Task.sleep(nanoseconds: 20_000_000) }
            XCTAssertNotEqual(content(), initial)
            XCTAssertTrue(content().contains("○ ●"))
            XCTAssertFalse(content().contains("Thinking"))
            let ticks = h.sdk.sentCommands.dropFirst(start)
            XCTAssertFalse(ticks.isEmpty)
            XCTAssertTrue(ticks.allSatisfy { $0.name == "updateText" })
            let alternate = content()
            h.emit("scrollDown", "ring")
            XCTAssertEqual(content(), alternate)
            XCTAssertNil(h.session.lastGestureToAckMs)
            h.emit("foregroundExit")
            let paused = content()
            try await Task.sleep(nanoseconds: 900_000_000)
            XCTAssertEqual(content(), paused)
            h.emit("foregroundEnter")
            for _ in 0..<100 where content() == paused { try await Task.sleep(nanoseconds: 20_000_000) }
            XCTAssertNotEqual(content(), paused)
            h.link.send(["kind": "assistant.conversation", "conversationId": "live", "revision": 2,
                         "state": "ready", "turns": [question, ["role": "assistant", "text": "Finished"]]])
            try await Task.sleep(nanoseconds: 950_000_000)
            XCTAssertTrue(content().contains("Finished"))
            XCTAssertFalse(content().contains("●"))
            XCTAssertFalse(content().contains("Thinking"))
        }
    }

    func testAssistantCompletedHistorySurvivesCardRotation() async throws {
        var brain: Brain?
        try await withControls(prepare: { link in
            brain = Brain(stt: Transcriber(), shadow: nil, voice: Voice(), enterprise: link)
            brain?.macMessages.stop()
        }) { h in
            let phone = try XCTUnwrap(brain)
            @MainActor func content() -> String {
                h.link.presenter.activeSpec?.textContainers.first { $0.name == "conversation" }?.content ?? ""
            }
            let now = Date()
            phone.beginStreamingConversationForTesting(user: "Which gate?", now: now)
            phone.finishStreamingTurn("C22")
            let id = phone.currentConversationId
            phone.beginStreamingConversationForTesting(user: "Which seat?", now: now.addingTimeInterval(45))
            XCTAssertNotEqual(phone.currentConversationId, id)
            phone.finishStreamingTurn("12A")
            for _ in 0..<150 where h.session.scheduler.hasPendingWork { try await Task.sleep(for: .milliseconds(10)) }
            XCTAssertTrue(content().contains("12A"))
            h.emit("scrollUp", "leftGlasses")
            XCTAssertTrue(content().contains("C22"))
            h.emit("scrollDown", "ring")
            XCTAssertTrue(content().contains("12A"))
            phone.beginStreamingConversationForTesting(user: "Interrupted", partialAssistant: "Unfinished")
            phone.dismissActiveStreamingConversation()
            XCTAssertTrue(phone.currentTurns.isEmpty)
            phone.beginStreamingConversationForTesting(user: "When?")
            XCTAssertEqual(phone.currentTurns.compactMap { $0["text"] }, ["Which gate?", "C22", "Which seat?", "12A", "When?"])
        }
    }

    func testAssistantStaleStreamAndOfflineFailuresDoNotReplaceAnswers() async throws {
        var brain: Brain?
        try await withControls(prepare: { link in
            brain = Brain(stt: Transcriber(), shadow: nil, voice: Voice(), enterprise: link)
            brain?.macMessages.stop()
        }) { h in
            let phone = try XCTUnwrap(brain)
            phone.beginStreamingConversationForTesting(user: "Which gate?")
            phone.finishStreamingTurn("C22")
            for _ in 0..<9 {
                phone.beginStreamingConversationForTesting(user: "Weather?")
                phone.finishStreamingTurn("Offline", saveAnswer: false)
            }
            let old = phone.beginStreamingConversationForTesting(user: "Still waiting")
            XCTAssertTrue(phone.acceptsStream(old))
            XCTAssertEqual(phone.currentTurns.compactMap { $0["text"] }, ["Which gate?", "C22", "Still waiting"])
            for _ in 0..<4 { h.session.onAudioPCM?(Data(repeating: 1, count: 640), "self", 0) }
            phone.handle(.final("JOAT, what time is it?", latencyMs: 50))
            for _ in 0..<100 where phone.acceptsStream(old) { try await Task.sleep(for: .milliseconds(10)) }
            XCTAssertFalse(phone.acceptsStream(old))
            XCTAssertTrue(phone.currentTurns.last?["text"]?.contains("It is") == true)
            XCTAssertFalse(phone.currentTurns.contains { $0["text"] == "Still waiting" })
        }
    }

    func testAssistantCanBrowseSeparateShortAnswers() async throws {
        try await withControls { h in
            @MainActor func content() -> String {
                h.link.presenter.activeSpec?.textContainers.first { $0.name == "conversation" }?.content ?? ""
            }
            let turns = [["role": "user", "text": "Which gate?"], ["role": "assistant", "text": "C22"],
                         ["role": "user", "text": "Which seat?"], ["role": "assistant", "text": "12A"]]
            h.link.send(["kind": "assistant.conversation", "conversationId": "questions", "revision": 1,
                         "state": "ready", "turns": turns])
            for _ in 0..<150 where h.session.scheduler.hasPendingWork { try await Task.sleep(for: .milliseconds(10)) }
            XCTAssertTrue(content().contains("12A"))
            XCTAssertFalse(content().contains("C22"))
            h.emit("scrollUp", "ring")
            XCTAssertTrue(content().contains("Which gate?"))
            XCTAssertTrue(content().contains("C22"))
            XCTAssertFalse(content().contains("12A"))
            h.emit("scrollDown", "leftGlasses")
            XCTAssertTrue(content().contains("12A"))
            XCTAssertFalse(content().contains("C22"))
        }
    }

    func testAssistantHistorySurvivesRepliesAndListeningUpdates() async throws {
        try await withControls { h in
            var turns = (0..<12).map { ["role": $0.isMultiple(of: 2) ? "user" : "assistant", "text": "row-\($0)!"] }
            @MainActor func snapshot(_ revision: Int, id: String = "current", dropped: Int = 0) {
                h.link.send(["kind": "assistant.conversation", "conversationId": id, "revision": revision,
                             "state": "ready", "turns": turns, "earlierTurnCount": dropped])
            }
            @MainActor func content() -> String {
                h.link.presenter.activeSpec?.textContainers.first { $0.name == "conversation" }?.content ?? ""
            }
            snapshot(1)
            for _ in 0..<150 where h.session.scheduler.hasPendingWork { try await Task.sleep(nanoseconds: 10_000_000) }
            XCTAssertTrue(content().contains("row-11!"))
            h.emit("scrollUp", "ring")
            XCTAssertFalse(content().contains("row-11!"))
            XCTAssertTrue(content().contains("row-9!"))
            let reading = content()
            snapshot(2)
            XCTAssertEqual(content(), reading)
            turns.append(["role": "user", "text": "more"])
            turns.append(["role": "assistant", "text": "new answer"])
            snapshot(3)
            XCTAssertFalse(content().contains("new answer"))
            XCTAssertTrue(content().contains("row-9!"))
            turns.removeFirst(2)
            snapshot(4, dropped: 2)
            XCTAssertTrue(content().contains("row-9!"))
            for _ in 0..<16 { h.emit("scrollUp", "leftGlasses") }
            XCTAssertTrue(content().contains("row-2!"))
            turns.removeFirst()
            snapshot(5, dropped: 3)
            XCTAssertTrue(content().contains("row-3!"))
            h.emit("scrollDown", "ring")
            XCTAssertFalse(content().contains("row-3!"))
            snapshot(1, id: "next")
            XCTAssertTrue(content().contains("new answer"))
            turns = [["role": "user", "text": "stale"]]
            snapshot(5)
            XCTAssertTrue(content().contains("new answer"))
            h.link.send(["kind": "assistant.conversation", "operation": "dismiss", "conversationId": "current"])
            XCTAssertTrue(content().contains("new answer"))
        }
    }

    func testAssistantCanResumeAfterListWithoutRetiringItself() async throws {
        try await withControls { h in
            let question = ["role": "user", "text": "First"]
            @MainActor func snapshot(_ revision: Int, _ state: String, _ answer: String? = nil) {
                var turns = [question]
                if let answer { turns.append(["role": "assistant", "text": answer]) }
                h.link.send(["kind": "assistant.conversation", "conversationId": "returning",
                             "revision": revision, "state": state, "turns": turns])
            }
            snapshot(1, "ready", "Previous")
            h.link.send(["kind": "hud.list", "title": "AGENDA", "items": ["Item"]])
            snapshot(2, "thinking")
            snapshot(3, "answering", "Partial")
            snapshot(4, "ready", "Complete")
            XCTAssertTrue(h.link.presenter.activeSpec?.textContainers.contains {
                $0.name == "conversation" && $0.content.contains("Complete")
            } == true)
        }
    }

    func testDisplayTimeoutDoesNotMeanPairLostOrRingUnpaired() async throws {
        try await withControls { h in
            h.sdk.onEvenHubEvent?(EnterpriseHubEvent(namespace: EnterpriseG2SessionManager.namespace,
                serialNumber: h.serial, endpointID: h.left, side: "left", sessionGeneration: 7,
                attemptGeneration: 1, operation: 42, phase: "failed", event: nil,
                failure: "timedOut", heartbeatCount: 0, details: ["pageSessionId": 42]))
            XCTAssertTrue(h.session.hasAuthenticatedPair)
            XCTAssertNotNil(h.session.lastPageTimeoutAt)
            XCTAssertNil(h.session.pageResumedAt)
            h.emit("scrollUp", "ring", page: 42)
            XCTAssertEqual(h.session.ringGestureCount, 0)
            for _ in 0..<250 where !h.session.scheduler.isPageActive {
                try await Task.sleep(nanoseconds: 10_000_000)
            }
            // The mock ACKed create without its opening. Nothing from the
            // obsolete page may claim the new reservation, even a late opening.
            h.emit(nil, page: 42, phase: "opening")
            h.emit(nil, page: 42, phase: "heartbeat")
            h.emit("click", "ring", page: 42)
            h.emit("exit", page: 42, phase: "closed")
            h.emit("exit", page: nil, phase: "closed")
            XCTAssertTrue(h.session.scheduler.isPageActive)
            XCTAssertEqual(h.session.ringGestureCount, 0)
            XCTAssertEqual(h.session.heartbeatCount, 0)
            XCTAssertNil(h.session.pageResumedAt)
            h.emit(nil, page: 43, phase: "opening")
            h.emit(nil, page: 43, phase: "active")
            h.emit(nil, page: 44, phase: "opening")
            h.emit("click", "ring", page: 44)
            XCTAssertEqual(h.session.ringGestureCount, 0)
            XCTAssertNil(h.session.pageResumedAt)
            for _ in 0..<150 where h.session.scheduler.hasPendingWork { try await Task.sleep(nanoseconds: 10_000_000) }
            h.emit(nil, page: 43, phase: "heartbeat")
            XCTAssertEqual(h.session.heartbeatCount, 1)
            XCTAssertNotNil(h.session.pageResumedAt)
            h.emit("scrollDown", "ring", page: 43)
            XCTAssertEqual(h.session.ringGestureCount, 1)
            h.connection(.disconnected)
            XCTAssertNil(h.session.lastPageTimeoutAt)
            XCTAssertNil(h.session.pageResumedAt)
        }
    }

    func testR1ReconnectRejectsRetiredOpeningBeforeNewPage() async throws {
        try await withControls { h in
            h.connection(.disconnected)
            h.connection(.ready, generation: 8)
            for _ in 0..<150 where !h.session.scheduler.isPageActive {
                try await Task.sleep(for: .milliseconds(10))
            }
            XCTAssertTrue(h.session.scheduler.isPageActive)
            h.emit(nil, page: 42, generation: 8, phase: "opening")
            h.emit(nil, page: 43, generation: 8, phase: "opening")
            h.emit(nil, page: 43, generation: 8, phase: "active")
            try await listNotifications(h.link, ["First", "Second"])
            h.emit("scrollDown", "ring", page: 42, generation: 8)
            XCTAssertEqual(h.session.ringGestureCount, 0)
            for (press, source) in [("scrollDown", "ring"), ("scrollUp", "leftGlasses")] {
                let count = h.sdk.sentCommands.count
                h.emit(press, source, page: 43, generation: 8)
                XCTAssertEqual(h.sdk.sentCommands.dropFirst(count).filter {
                    $0.name == "updateText" && $0.parameters["containerName"] as? String == "pane-l"
                }.count, 1)
            }
            XCTAssertEqual(h.session.ringGestureCount, 1)
        }
    }

    func testR1LateOpeningCannotStealInputFromActivePage() async throws {
        try await withControls { h in
            try await listNotifications(h.link, ["First", "Second"])
            let count = h.sdk.sentCommands.count
            h.emit(nil, page: 41, phase: "opening")
            h.emit("scrollDown", "ring", page: 41)
            XCTAssertEqual(h.session.ringGestureCount, 0)
            XCTAssertEqual(h.sdk.sentCommands.count, count)
            h.emit("scrollDown", "ring", page: 42)
            XCTAssertEqual(h.session.lastControlInput, "R1 · scrollDown")
            XCTAssertTrue(h.sdk.sentCommands.dropFirst(count).contains {
                $0.name == "updateText" && $0.parameters["containerName"] as? String == "pane-l"
            })
            XCTAssertEqual(h.session.ringGestureCount, 1)
        }
    }

    func testR1RejectsLateLifecycleAndWrongPageInput() async throws {
        try await withControls { h in
            let scheduler = h.session.scheduler
            h.emit("scrollUp", "ring", page: 41)
            h.emit("scrollDown", "leftGlasses", serialOverride: "OTHER")
            h.emit("click", "ring", page: nil)
            XCTAssertNil(h.session.lastControlInput, "Only the current page can receive gestures")
            XCTAssertTrue(scheduler.isPageActive, "Malformed input cannot revoke a live page")
            h.emit("exit", generation: 6, phase: "closed")
            h.emit(nil, phase: "failed", serialOverride: "OTHER")
            h.emit("exit", page: 41, phase: "closed")
            XCTAssertTrue(scheduler.isPageActive, "Late terminal callbacks cannot retire the current page")
            h.emit("scrollDown", "rightGlasses")
            XCTAssertEqual(h.session.lastControlInput, "Right temple · scrollDown")
            XCTAssertEqual(h.session.ringGestureCount, 0)
            h.emit("exit", phase: "closed")
            XCTAssertFalse(scheduler.isPageActive)
            h.emit(nil)
            h.emit("scrollDown", "ring")
            XCTAssertFalse(scheduler.isPageActive, "A dead page cannot be revived by a late heartbeat")
            XCTAssertEqual(h.session.ringGestureCount, 0)
            h.emit("menuStartup", page: nil)
            for _ in 0..<100 where !scheduler.isPageActive {
                try await Task.sleep(nanoseconds: 10_000_000)
            }
            XCTAssertTrue(scheduler.isPageActive, "A valid unpaged startup can still open a page")
        }
    }

    /// Names, sources and fields exactly as `G2EvenHubEvents.swift` in 0.1.0-beta.17 sends them.
    func testSignalReaderFollowsEvenSource() async throws {
        func read(_ name: String?, _ details: [String: Any] = [:], phase: String = "input") -> EnterpriseHubEvent {
            EnterpriseHubEvent(namespace: "t", serialNumber: "s", endpointID: UUID(), side: "left",
                               sessionGeneration: 1, attemptGeneration: 1, operation: 1, phase: phase,
                               event: name, failure: nil, heartbeatCount: 0, details: details)
        }
        for name in ["click", "scrollUp", "scrollDown", "doubleClick", "longPress", "longPressRelease"] {
            XCTAssertEqual(read(name).press?.rawValue, name)
        }
        let kinds: [(String, String)] = [
            ("foregroundEnter", "foreground"), ("foregroundExit", "foreground"), ("menuStartup", "menu"),
            ("timeoutPageEnter", "timeout"), ("timeoutPageExit", "timeout"), ("audioEvent", "microphone"),
            ("imuData", "motion"), ("privateEvent", "log"), ("exit", "log"), ("abnormalExit", "log"), ("somethingNew", "log"),
        ]
        for (name, kind) in kinds {
            XCTAssertNil(read(name).press, name)
            XCTAssertEqual(read(name).signal?.name, kind, name)
        }
        XCTAssertNil(read(nil, phase: "active").signal)
        XCTAssertNil(read("click").pageState, "Input never carries a page state")
        for phase in ["opening", "active", "heartbeat", "closing", "closed", "failed"] {
            XCTAssertEqual(read(nil, phase: phase).pageState?.isEnded, ["closed", "failed"].contains(phase), phase)
        }
        XCTAssertEqual(read("click", ["kind": "system", "source": "ring"]).source, .ring)
        XCTAssertNil(read("click", ["kind": "system", "source": "ring"]).selectedRow, "System input has no list row")
        let row = read("click", ["kind": "list", "containerId": UInt64(5), "selectedItemIndex": UInt64(3)])
        XCTAssertEqual(row.selectedRow, 3)
        XCTAssertEqual(row.containerID, 5)
        XCTAssertEqual(row.source, .unspecified, "List input names no source")
    }

    func testOnlyTheReadySessionsOwnLossDisconnects() async throws {
        try await withControls { h in
            @MainActor func event(_ phase: EnterpriseConnectionPhase, _ generation: UInt64, _ failure: String? = nil, serial: String? = nil) {
                h.sdk.onEvent?(EnterpriseConnectionEvent(namespace: EnterpriseG2SessionManager.namespace,
                    serialNumber: serial ?? h.serial, side: nil, endpointID: nil, sessionGeneration: generation,
                    attemptGeneration: nil, phase: phase, failure: failure))
            }
            event(.failed, 7, "busy")
            XCTAssertTrue(h.session.isReady, "busy answers a competing request")
            event(.disconnected, 6)
            event(.disconnected, 7, serial: "OTHER")
            XCTAssertTrue(h.session.isReady, "Another session's loss is not this one's")
            event(.disconnected, 7)
            XCTAssertFalse(h.session.isReady)
        }
    }

    func testForegroundEnterNeitherCancelsATapNorAHold() async throws {
        try await withControls { h in
            let gate = ConfirmGate(link: h.link)
            h.link.onUplink = { [weak gate] kind, obj, _ in
                if kind == "confirm" { gate?.handle(kind: kind, message: obj) }
            }
            var decisions: [ConfirmGate.Outcome] = []
            gate.ask(prompt: "Test only?", payload: "fixture") { decisions.append($0) }
            h.emit("click", "ring")
            h.emit("foregroundEnter", "ring")
            h.emit("timeoutPageEnter")
            try await Task.sleep(nanoseconds: 600_000_000)
            XCTAssertEqual(decisions, [.accepted])
        }
    }

    func testPromptInterruptsHoldBeforeTakingMicrophone() async throws {
        let previous = JOATSettings.shared.mic.mode
        JOATSettings.shared.mic.mode = .onDemand
        defer { JOATSettings.shared.mic.mode = previous }
        for source in ["ring", "leftGlasses", "rightGlasses"] {
            try await withControls { h in
                var actions: [String] = []
                h.link.onUplink = { kind, body, _ in
                    if let event = body["event"] as? [String: Any],
                       let action = event["selectedName"] as? String, action.hasPrefix("ptt_") {
                        actions.append(action)
                    } else if kind == "prompt.ack" { actions.append(kind) }
                }
                h.emit("longPress", source)
                h.link.send(["kind": "prompt.present", "promptId": "p", "question": "What next?"])
                h.emit("longPressRelease", source)
                XCTAssertEqual(actions, ["ptt_start", "ptt_cancel", "prompt.ack"], source)
            }
        }
    }

    func testVoicePromptFinishesHeldNoteWithoutUndoingPauseAsAMenuTap() async throws {
        try await withControls { h in
            h.link.send(["kind": "hud.list", "title": QuickNotes.liveTitle, "requestId": "note",
                         "items": [], "body": "Notes", "selectable": true, "hint": "hold: talk"])
            for _ in 0..<200 where h.session.scheduler.hasPendingWork || h.session.scheduler.pageTransitionPending {
                try await Task.sleep(for: .milliseconds(10))
            }
            var actions: [String] = []
            h.link.onUplink = { kind, body, _ in
                if let event = body["event"] as? [String: Any],
                   let action = event["selectedName"] as? String, action.hasPrefix("quicknotes-hold-") {
                    actions.append(action)
                } else if kind == "prompt.ack" { actions.append(kind) }
            }
            h.emit("longPress", "ring")
            h.link.send(["kind": "prompt.present", "promptId": "p", "question": "What next?"])
            h.emit("longPressRelease", "ring")
            XCTAssertEqual(actions, ["quicknotes-hold-start", "quicknotes-hold-end", "prompt.ack"])
        }
    }

    func testSpeechHoldEndsIfTerminalBecomesBusyAndDelayedBackgroundPressIsIgnored() async throws {
        let previous = JOATSettings.shared.mic.mode
        JOATSettings.shared.mic.mode = .onDemand
        defer { JOATSettings.shared.mic.mode = previous }
        try await withControls { h in
            var actions: [String] = []
            h.link.onUplink = { kind, body, _ in
                if let event = body["event"] as? [String: Any],
                   let action = event["selectedName"] as? String, action.hasPrefix("ptt_") {
                    actions.append(action)
                }
                if kind == "terminal.action" { actions.append("terminal") }
            }
            @MainActor func present(_ state: String) async throws {
                h.link.send(["kind": "agent_terminal.view", "terminal": [
                    "conversationId": "c", "focus": "Claude", "state": state, "visitId": "visit",
                    "openingSelectionId": "run", "messages": [["id": "m", "role": "assistant", "text": "Output"]]
                ]])
                try await Task.sleep(for: .milliseconds(60))
                for _ in 0..<200 where h.session.scheduler.hasPendingWork || !h.session.scheduler.isPageActive {
                    try await Task.sleep(for: .milliseconds(10))
                }
            }
            try await present("ready")
            h.emit("longPress", "ring")
            XCTAssertEqual(actions, ["ptt_start"])
            try await present("running")
            h.emit("longPressRelease", "ring")
            XCTAssertEqual(actions, ["ptt_start", "ptt_end"])
            try await present("ready")
            h.emit("longPress", "rightGlasses")
            h.emit("longPressRelease", "rightGlasses")
            XCTAssertEqual(actions, ["ptt_start", "ptt_end", "ptt_start", "ptt_end"])
            h.emit("foregroundExit")
            actions.removeAll()
            h.emit("longPress", "ring")
            h.emit("longPressRelease", "ring")
            XCTAssertTrue(actions.isEmpty, "A late press cannot reopen the microphone")
            h.emit("foregroundEnter")
            h.emit("longPress", "leftGlasses")
            h.emit("longPressRelease", "leftGlasses")
            XCTAssertEqual(actions, ["ptt_start", "ptt_end"])
        }
    }

    func testR1HoldRequiresOneStartAndCancelsOnInterruption() async throws {
        let previous = JOATSettings.shared.mic.mode
        JOATSettings.shared.mic.mode = .onDemand
        defer { JOATSettings.shared.mic.mode = previous }
        try await withControls { h in
            var actions: [String] = []
            h.link.onUplink = { kind, body, _ in
                if kind == "input", let event = body["event"] as? [String: Any],
                   let action = event["selectedName"] as? String, action.hasPrefix("ptt_") {
                    actions.append(action)
                }
            }
            @MainActor func press(_ event: String) { h.emit(event, "ring") }
            press("longPressRelease")
            XCTAssertTrue(actions.isEmpty)
            press("longPress")
            press("longPress")
            // The mic opens once the mic icon picture is on the glasses (never under the stream).
            for _ in 0..<300 where !h.session.scheduler.audioEnabled { try await Task.sleep(nanoseconds: 10_000_000) }
            XCTAssertTrue(h.session.scheduler.audioEnabled)
            XCTAssertEqual(h.sdk.imagesWhileStreaming, 0)
            press("foregroundExit")
            XCTAssertFalse(h.session.scheduler.audioEnabled)
            press("longPressRelease")
            XCTAssertEqual(actions, ["ptt_start", "ptt_cancel"])
            press("foregroundEnter")
            press("longPress")
            press("longPressRelease")
            press("longPressRelease")
            XCTAssertEqual(actions.suffix(2), ["ptt_start", "ptt_end"])
            press("longPress")
            h.connection(.disconnected)
            XCTAssertEqual(actions.last, "ptt_cancel")
        }
    }

    func testTerminalPromptShowsTheSendStepAndReportsARefusedMic() async throws {
        try await withControls { h in
            h.link.send(["kind": "agent_terminal.view", "terminal": [
                "conversationId": "c1", "focus": "claude · ready", "state": "ready", "approvals": 0, "toolCount": 0,
                "messages": [["id": "m1", "role": "assistant", "text": "Hello"]],
            ]])
            @MainActor func shown() -> String {
                (h.link.presenter.activeSpec?.textContainers.map(\.content) ?? []).joined(separator: "\n")
            }
            @MainActor func present(_ id: String, source: String = "glasses") {
                h.link.send(["kind": "prompt.present", "promptId": id, "question": "What should Claude do?",
                             "connectionGeneration": "1", "source": source, "ownerKind": "terminal",
                             "ownerId": "t1", "field": "instruction"])
            }
            present("p1")
            try await Task.sleep(nanoseconds: 50_000_000)
            XCTAssertTrue(shown().contains("Then tap to send."), shown())
            h.link.send(["kind": "prompt.partial", "promptId": "p1", "text": "Run the tests"])
            try await Task.sleep(nanoseconds: 50_000_000)
            XCTAssertTrue(shown().contains("TAP TO SEND"), shown())
            h.link.send(["kind": "prompt.cancel", "promptId": "p1"])

            var acks: [Bool] = []
            h.link.onUplink = { kind, body, _ in
                if kind == "prompt.ack", body["promptId"] as? String == "p2" { acks.append(body["success"] as? Bool == true) }
            }
            h.link.phoneMicStarterOverrideForTesting = { false }
            present("p2", source: "phone")
            XCTAssertEqual(acks.first, false, "A microphone that did not open is not reported as listening")
        }
    }

    func testR1DisconnectRetiresPendingConfirmation() async throws {
        try await withControls { h in
            let gate = ConfirmGate(link: h.link)
            h.link.onUplink = { [weak gate] kind, obj, _ in
                if kind == "confirm" { gate?.handle(kind: kind, message: obj) }
            }
            var accepted = false
            gate.ask(prompt: "Test only?", payload: "fixture") { accepted = $0 == .accepted }
            XCTAssertTrue(gate.hasPending)
            h.connection(.disconnected)
            XCTAssertFalse(gate.hasPending)
            h.connection(.ready, generation: 8)
            h.emit(nil, page: 43, generation: 8, phase: "opening")
            h.emit(nil, page: 43, generation: 8, phase: "active")
            h.emit("click", "rightGlasses", page: 43, generation: 8)
            XCTAssertFalse(accepted, "A tap on Home must never approve the prior session's request")
        }
    }

    func testR1DoubleClickDoesNotApproveBeforeCancel() async throws {
        try await withControls { h in
            let gate = ConfirmGate(link: h.link)
            h.link.onUplink = { [weak gate] kind, obj, _ in
                if kind == "confirm" { gate?.handle(kind: kind, message: obj) }
            }
            var decisions: [ConfirmGate.Outcome] = []
            gate.ask(prompt: "Test only?", payload: "fixture") { decisions.append($0) }
            h.emit("click", "ring")
            h.emit("doubleClick", "ring")
            try await Task.sleep(nanoseconds: 600_000_000)
            XCTAssertEqual(decisions, [.declined])
            gate.ask(prompt: "Single tap?", payload: "fixture-2") { decisions.append($0) }
            h.emit("click", "ring")
            try await Task.sleep(nanoseconds: 600_000_000)
            XCTAssertEqual(decisions, [.declined, .accepted])
            gate.ask(prompt: "Interrupted tap?", payload: "fixture-3") { decisions.append($0) }
            h.emit("click", "ring")
            h.emit("foregroundExit", "ring")
            try await Task.sleep(nanoseconds: 600_000_000)
            XCTAssertTrue(gate.hasPending)
            _ = gate.declineActive(reason: "fixture complete")
        }
    }

    func testFirstPageAlreadyListsSavedNotifications() async throws {
        let suite = "joat-xc-saved-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set(true, forKey: GlassAlerts.sourceKey("Messages"))
        Cards(link: SilentPluginLink(), defaults: defaults)
            .post(source: "Ada", channel: "Messages", summary: "Saved before the start")
        var brain: Brain?
        try await withControls(prepare: {
            brain = Brain(stt: Transcriber(), shadow: nil, voice: Voice(), cardDefaults: defaults, enterprise: $0)
            brain?.macMessages.stop() // A simulator paired with a Mac would show its real new texts.
        }) { h in
            try await Task.sleep(nanoseconds: 500_000_000)
            for _ in 0..<200 where h.session.scheduler.hasPendingWork { try await Task.sleep(nanoseconds: 10_000_000) }
            @MainActor func sent(_ name: String) -> [[String: Any]] { h.sdk.sentCommands.filter { $0.name == name }.map(\.parameters) }
            XCTAssertEqual(sent("createPage").count, 1)
            XCTAssertEqual(sent("rebuildPage").count, 0, "The first page is not replaced when the features connect")
            XCTAssertEqual(sent("updateImage").compactMap { $0["containerName"] as? String }, ["hdr-right"])
            let texts = sent("createPage").first?["textObjects"] as? [[String: Any]] ?? []
            XCTAssertEqual(texts.first { $0["containerName"] as? String == "pane" }?["content"] as? String, "Ada: Saved before the start")
            XCTAssertFalse(texts.contains { $0["containerName"] as? String == "note-body" }, "A saved card does not pop up at the start")
        }
        XCTAssertEqual(brain?.cards.active.count, 1)
    }

    func testFirstPageAlreadyShowsARunningFocusSession() async throws {
        let suite = "joat-xc-running-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set(true, forKey: GlassAlerts.sourceKey("Messages"))
        Cards(link: SilentPluginLink(), defaults: defaults)
            .post(source: "Ada", channel: "Messages", summary: "Saved before the start")
        // The app starts with a focus session that was already running.
        let store = JOATSettings.resolveDefaultStore()
        let key = "joat.pomodoro.checkpoint.v1"
        let savedSession = store.data(forKey: key)
        defer { store.set(savedSession, forKey: key) }
        var running = Pomodoro.Checkpoint()
        running.phase = "focus"
        running.running = true
        running.lengthMs = 25 * 60_000
        running.remainingMs = 25 * 60_000
        running.endsAtUnixMs = Int(Date().timeIntervalSince1970 * 1000) + 25 * 60_000 - 30_000
        store.set(try JSONEncoder().encode(running), forKey: key)

        var brain: Brain?
        try await withControls(prepare: {
            brain = Brain(stt: Transcriber(), shadow: nil, voice: Voice(), cardDefaults: defaults, enterprise: $0)
            brain?.macMessages.stop() // A simulator paired with a Mac would show its real new texts.
        }) { h in
            try await Task.sleep(nanoseconds: 500_000_000)
            for _ in 0..<200 where h.session.scheduler.hasPendingWork { try await Task.sleep(nanoseconds: 10_000_000) }
            @MainActor func sent(_ name: String) -> [[String: Any]] { h.sdk.sentCommands.filter { $0.name == name }.map(\.parameters) }
            XCTAssertEqual(sent("createPage").count, 1)
            XCTAssertEqual(sent("rebuildPage").count, 0, "The first page is not replaced when the features connect")
            XCTAssertEqual(sent("updateImage").compactMap { $0["containerName"] as? String }, ["hdr-right"])
            let texts = sent("createPage").first?["textObjects"] as? [[String: Any]] ?? []
            @MainActor func text(_ name: String) -> String {
                texts.first { $0["containerName"] as? String == name }?["content"] as? String ?? ""
            }
            XCTAssertTrue(text("run-1").hasPrefix("Focus\n25 min left"), "The running session is on the first page (\(text("run-1")))")
            XCTAssertEqual(text("pane"), "Ada: Saved before the start")
        }
        XCTAssertEqual(brain?.pomodoro.phase, "focus")
    }

    func testOpenNotificationRefreshesOnlyItsOwnBody() async throws {
        try await withControls { h in
            try await listNotifications(h.link, ["Gate B14", "Other"])
            h.emit("click")
            try await Task.sleep(for: .milliseconds(150))
            @MainActor func displayed() -> String? {
                h.link.presenter.activeSpec?.textContainers.first { $0.name == "note-body" }?.content
            }
            XCTAssertTrue(displayed()?.contains("Gate B14") == true)
            try await listNotifications(h.link, ["Gate C22", "Unrelated update"])
            XCTAssertTrue(displayed()?.contains("Gate C22") == true)
            XCTAssertFalse(displayed()?.contains("Gate B14") == true)
            XCTAssertFalse(displayed()?.contains("Unrelated update") == true)
            try await listNotifications(h.link, [])
            XCTAssertNil(displayed())
        }
    }

    /// Every gesture on the new overview and on the card it opens.
    func testIncomingPopupCannotRetargetBrowsingOrTurnCueIntoInboxTap() async throws {
        try await withControls { h in
            var dismissed: [String] = []
            h.link.onUplink = { kind, body, _ in
                if kind == "input", let event = body["event"] as? [String: Any],
                   event["containerName"] as? String == "notification-dismiss" {
                    dismissed.append(event["traceId"] as? String ?? "")
                }
            }
            try await listNotifications(h.link, ["Reading"])
            h.emit("click")
            try await Task.sleep(for: .milliseconds(150))
            h.link.send(["kind": "hud.notifications", "cards": [
                ["id": "n-1", "app": "Mail", "sender": "Peer", "body": "Incoming"],
                ["id": "n-0", "app": "Messages", "sender": "Sender 0", "body": "Reading"]
            ]])
            h.link.send(["kind": "hud.text", "containerId": 2, "contentKind": "notification",
                         "traceId": "n-1", "text": "Peer · Mail\nIncoming"])
            try await Task.sleep(for: .milliseconds(150))
            XCTAssertTrue(h.link.presenter.activeSpec?.textContainers.contains {
                $0.name == "note-body" && $0.content.contains("Reading")
            } == true)
            h.emit("doubleClick")
            try await Task.sleep(for: .milliseconds(180))
            XCTAssertTrue(h.link.presenter.activeSpec?.textContainers.contains {
                $0.name == "hint" && $0.content.hasPrefix("2 of 2")
            } == true, "The overview must stay on the original row after a prepend")
            XCTAssertTrue(dismissed.isEmpty)
            h.emit("click")
            try await Task.sleep(for: .milliseconds(180))
            h.emit("click")
            try await Task.sleep(for: .milliseconds(180))
            XCTAssertEqual(dismissed, ["n-0"])
            h.emit("doubleClick")
            try await Task.sleep(for: .milliseconds(180))
            try await listNotifications(h.link, ["Unread"])
            h.link.send(["kind": "hud.text", "containerId": 2, "contentKind": "quickNoteCue",
                         "traceId": "q-1", "text": "Topic · AI cue\nOne point"])
            try await Task.sleep(for: .milliseconds(180))
            h.emit("click")
            try await Task.sleep(for: .milliseconds(180))
            XCTAssertEqual(dismissed, ["n-0", "q-1"])
            XCTAssertFalse(h.link.presenter.activeSpec?.textContainers.contains { $0.name == "note-body" } == true,
                           "A cue tap cannot bring an unrelated message over the note")
        }
    }

    func testLiveTranscriptPreservesCardUntilDismissalOrNavigation() async throws {
        try await withControls { h in
            @MainActor func live(_ body: String, _ request: String) async throws {
                h.link.send(["kind": "hud.list", "title": "QUICKNOTES · NEW NOTE",
                             "requestId": request, "body": body, "cuesEnabled": true])
                try await Task.sleep(for: .milliseconds(150))
            }
            @MainActor func cardVisible() -> Bool {
                h.link.presenter.activeSpec?.textContainers.contains { $0.name == "note-body" } == true
            }
            try await live("Starting", "visit")
            for kind in ["notification", "quickNoteCue"] {
                h.link.send(["kind": "hud.text", "containerId": 2, "contentKind": kind,
                             "traceId": "test-" + kind, "text": "Reminder · Today\nCheck in"])
                try await Task.sleep(for: .milliseconds(150))
                XCTAssertTrue(cardVisible())
                try await live("Latest transcript " + kind, "visit")
                XCTAssertTrue(cardVisible(), "Live text replaced " + kind)
                if kind == "notification" {
                    h.emit("doubleClick")
                    try await Task.sleep(for: .milliseconds(180))
                    XCTAssertFalse(cardVisible())
                    XCTAssertTrue(h.link.presenter.activeSpec?.textContainers.contains {
                        $0.content.contains("Latest transcript")
                    } == true)
                }
            }
            try await live("Different note", "next")
            XCTAssertFalse(cardVisible())
        }
    }

    func testLiveCardRequiresAnIdentifiedVisit() async throws {
        try await withControls { h in
            @MainActor func show(_ payload: [String: Any]) async throws {
                h.link.send(payload)
                try await Task.sleep(for: .milliseconds(150))
            }
            @MainActor func visible() -> Bool {
                h.link.presenter.activeSpec?.textContainers.contains { $0.name == "note-body" } == true
            }
            let card: [String: Any] = ["kind": "hud.text", "containerId": 2,
                "contentKind": "quickNoteCue", "traceId": "cue", "text": "Note · Cue\nCall later"]
            var page: [String: Any] = ["kind": "hud.list", "title": "QUICKNOTES · NEW NOTE", "body": "Start"]
            try await show(page)
            try await show(card)
            XCTAssertTrue(visible())
            page["body"] = "Unidentified note"
            try await show(page)
            XCTAssertFalse(visible())
            page["requestId"] = "visit"
            try await show(page)
            try await show(card)
            page["title"] = "  QuickNotes · New Note  "
            try await show(page)
            XCTAssertTrue(visible())
            try await show(["kind": "hud.text", "containerId": 1, "contentKind": "quicknotes", "text": "Other note"])
            XCTAssertFalse(visible())
        }
    }

    func testOverviewListOpensAndScrollsTheExistingCard() async throws {
        try await withControls { h in
            @MainActor func text(_ name: String) -> String {
                h.link.presenter.activeSpec?.textContainers.first { $0.name == name }?.content ?? ""
            }
            @MainActor func settle() async throws {
                try await Task.sleep(nanoseconds: 60_000_000)
                for _ in 0..<200 where h.session.scheduler.hasPendingWork { try await Task.sleep(nanoseconds: 10_000_000) }
            }
            @MainActor func press(_ event: String) async throws {
                h.emit(event)
                try await settle()
            }
            @MainActor func pages() -> Int { h.sdk.sentCommands.filter { $0.name == "rebuildPage" || $0.name == "createPage" }.count }
            var noon = Calendar.current.date(bySettingHour: 16, minute: 38, second: 0, of: Date())!
            h.link.clockNowProviderForTesting = { noon }
            var dismissed: [String] = []
            h.link.onUplink = { kind, body, _ in
                if kind == "input", let event = body["event"] as? [String: Any],
                   event["containerName"] as? String == "notification-dismiss" {
                    dismissed.append(event["traceId"] as? String ?? "")
                }
            }

            // Nothing new: nothing to read, clear or move.
            try await listNotifications(h.link, [])
            XCTAssertEqual(text("pane"), "No new notifications")
            XCTAssertEqual(text("hint"), "“JOAT …”")
            for event in ["click", "doubleClick", "scrollDown", "scrollUp"] { try await press(event) }
            XCTAssertEqual(text("pane"), "No new notifications")
            XCTAssertTrue(dismissed.isEmpty)

            // Twelve, with one long text at the ninth.
            let words = (1...160).map { "word\($0)" }
            var bodies = (0..<12).map { "Text \($0)" }
            bodies[8] = words.joined(separator: " ")
            try await listNotifications(h.link, bodies)
            XCTAssertTrue(text("time").hasSuffix("4:38 PM"))
            XCTAssertEqual(text("hint"), "1 of 12 · swipe: move · tap: read · 2x tap: top")
            XCTAssertEqual(text("pane").components(separatedBy: "\n").count, 7)
            let mounted = pages()
            try await press("scrollUp")
            XCTAssertTrue(text("hint").hasPrefix("1 of 12"), "The newest one is the top")
            for _ in 0..<7 { try await press("scrollDown") }
            XCTAssertTrue(text("hint").hasPrefix("8 of 12"))
            XCTAssertTrue(text("pane").hasPrefix("Sender 7: Text 7"), "Passing the last row turns the list: \(text("pane"))")
            XCTAssertTrue(text("pane-l").hasPrefix("> Mail"))
            XCTAssertEqual(pages(), mounted, "Moving and turning only send text")

            // The existing card opens at the marker; a long text scrolls before the next card.
            try await press("scrollDown")
            try await press("click")
            XCTAssertTrue(text("note-body").contains("9/12") && text("note-body").contains("word1 "))
            XCTAssertTrue(h.link.presenter.activeSpec?.imageContainers.contains { $0.name == "hdr-left" } == true)
            let opened = pages()
            var seen = text("note-body"), views = 1
            while views < 40 {
                XCTAssertEqual(text("note-body").components(separatedBy: "\n").count, 7)
                try await press("scrollDown")
                guard text("note-body").contains("9/12") else { break }
                seen += "\n" + text("note-body")
                views += 1
            }
            XCTAssertGreaterThan(views, 2)
            let shown = Set(seen.split(whereSeparator: \.isWhitespace).map(String.init))
            XCTAssertEqual(words.filter { !shown.contains($0) }, [], "Every word can be read")
            XCTAssertTrue(text("note-body").contains("10/12") && text("note-body").contains("Text 9"))
            XCTAssertEqual(pages(), opened, "Scrolling and stepping only send text")
            try await press("scrollUp")
            XCTAssertTrue(text("note-body").contains("word1 "), "Going back opens the long one at its start")
            XCTAssertTrue(dismissed.isEmpty, "Looking does not mark as read")
            try await press("click")
            XCTAssertEqual(dismissed, ["n-8"])
            XCTAssertTrue(text("note-body").contains("1/11"), "A tap marks it read and goes to the first one left, as before")
            try await press("doubleClick")
            XCTAssertEqual(dismissed, ["n-8"])
            XCTAssertTrue(text("hint").hasPrefix("1 of 11"))
            try await press("scrollDown")
            try await press("doubleClick")
            XCTAssertTrue(text("hint").hasPrefix("1 of 11"))
            XCTAssertEqual(dismissed, ["n-8"])

            // A double tap on Home never marks a preview as read.
            dismissed = []
            try await listNotifications(h.link, ["one"])
            XCTAssertEqual(text("hint"), "tap: read")
            try await press("doubleClick")
            XCTAssertTrue(dismissed.isEmpty)
            XCTAssertEqual(text("hint"), "tap: read")
            try await press("click")
            try await press("click")
            XCTAssertEqual(dismissed, ["n-0"])
            XCTAssertEqual(text("hint"), "“JOAT …”")

            // Running things.
            let now = noon.timeIntervalSince1970 * 1000
            h.link.macOnline = { true }
            h.link.send(["kind": "hud.ambient", "temperature": "41f", "condition": "cloudy"])
            h.link.send(["kind": "hud.panel", "tab": "pomodoro", "pomodoro": [
                "phase": "focus", "running": true, "lengthMs": 1_500_000, "endsAtUnixMs": now + 1_080_000,
                "timer": ["active": true, "running": false, "lengthMs": 300_000, "remainingMs": 200_000],
            ] as [String: Any]])
            try await settle()
            XCTAssertTrue(text("info").hasSuffix("  ·  41° Cloudy  ·  Mac online"), text("info"))
            XCTAssertTrue(text("run-1").hasPrefix("Focus\n18 min left\n━"), text("run-1"))
            XCTAssertEqual(text("run-2"), "", "A paused timer is not running")
            h.link.otherRunningWork = {
                ["Claude", "Codex"].map { G2RunningWork(name: $0, value: "working") }
                    + [G2RunningWork(name: "QuickNotes", value: "listening")]
            }
            h.link.homeStatusChanged()
            try await settle()
            XCTAssertTrue(text("run-3").hasPrefix("2 more\nCodex,"), text("run-3"))
            let tiled = h.sdk.sentCommands.count
            noon = noon.addingTimeInterval(60)
            h.link.runSpineClockMinuteTick()
            try await settle()
            let minute = h.sdk.sentCommands.dropFirst(tiled)
            XCTAssertTrue(text("time") == "4:39 PM" && text("run-1").contains("17 min left"))
            XCTAssertTrue(minute.allSatisfy { $0.name == "updateText" }, "A minute only sends text: \(minute.map(\.name))")
        }
    }

    func testR1PageRecoveryAndGestureRouting() async throws {
        try await withControls { h in
            let sdk = h.sdk
            let session = h.session
            let ns = EnterpriseG2SessionManager.namespace
            let serial = h.serial
            let left = h.left
            @MainActor func count(_ command: String) -> Int { sdk.sentCommands.filter { $0.name == command }.count }
            sdk.onPageShutdown = { [weak sdk] in
                sdk?.onEvenHubEvent?(EnterpriseHubEvent(namespace: ns, serialNumber: serial,
                    endpointID: left, side: "left", sessionGeneration: 7, attemptGeneration: 1,
                    operation: 1, phase: "closed", event: nil, failure: nil, heartbeatCount: 0,
                    details: ["pageSessionId": 42]))
            }
            XCTAssertEqual(count("createPage"), 1)
            for event in ["foregroundExit", "foregroundEnter", "timeoutPageEnter", "timeoutPageExit", "foregroundExit"] { h.emit(event, "ring") }
            try await Task.sleep(nanoseconds: 1_000_000_000)
            h.emit(nil)
            XCTAssertEqual(count("shutdownPage"), 0, "No display event may close or replace a live page")
            XCTAssertEqual(count("createPage"), 1)
            XCTAssertEqual(session.ringGestureCount, 0, "Display transitions are not wearer gestures")
            XCTAssertTrue(session.isReady)
            h.emit("scrollDown", "ring", generation: 6)
            XCTAssertNil(session.lastControlInput)
            try await listNotifications(h.link, ["one", "two", "three"])
            let hidden = sdk.sentCommands.count
            h.emit("scrollDown", "ring")
            XCTAssertEqual(sdk.sentCommands.count, hidden, "A late swipe must not move a hidden page")
            XCTAssertEqual(session.ringGestureCount, 1, "The transport still received the ring event")
            h.emit("foregroundEnter", "ring")
            let beforeSwipe = sdk.sentCommands.count
            h.emit("scrollDown", "ring")
            XCTAssertEqual(session.ringGestureCount, 2)
            XCTAssertTrue(sdk.sentCommands.dropFirst(beforeSwipe).contains {
                $0.name == "updateText" && ($0.parameters["containerName"] as? String) == "pane-l"
            })
            h.emit("scrollUp")
            XCTAssertEqual(session.lastControlInput, "Unspecified · scrollUp")
            XCTAssertEqual(session.ringGestureCount, 2)
            session.restartControls()
            session.restartControls()
            XCTAssertEqual(count("shutdownPage"), 1)
            session.disconnect()
            h.emit("scrollDown", "ring")
            try await Task.sleep(nanoseconds: 100_000_000)
            XCTAssertEqual(count("createPage"), 1, "Disconnect cancels pending restoration")
            XCTAssertFalse(session.restartingControls)
            XCTAssertNil(session.lastControlInput)
            XCTAssertEqual(session.ringGestureCount, 0)
            XCTAssertNil(session.lastRingEventAt)
        }
    }

    func testRealBrainCapabilityMenuAndWakeRecovery() async throws {
        let tmpDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("joat-e2e-brain-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmpDir) }

        let sig64 = Data(repeating: 0xAB, count: 64).base64EncodedString()
        let licenseJSON = """
        {"format":"enterprise-sdk-license-v1","app_id":"com.joat.brain","licenses":[{"sn":"G2SN0012345678","signature":"\(sig64)"}]}
        """.data(using: .utf8)!
        let store = EnterpriseLicenseStore(documentsDirectory: tmpDir, bundle: .main)
        _ = try? store.saveImportedLicense(jsonData: licenseJSON)

        let mockSDK = MockXCTestG2SDK()
        let session = EnterpriseG2SessionManager(
            licenseStore: store,
            settings: .shared,
            sdkFactory: { _, _, _, onEv, onBiz, onHub, onOta in
                mockSDK.onEvent = onEv
                mockSDK.onBusinessEvent = onBiz
                mockSDK.onEvenHubEvent = onHub
                mockSDK.onOtaEvent = onOta
                return mockSDK
            }
        )
        session.bootIfPossible()
        let enterpriseLink = EnterpriseGlassesLink(session: session)


        let brain = Brain(
            stt: Transcriber(),
            shadow: nil,
            voice: Voice(),
            enterprise: enterpriseLink
        )
        _ = brain

        var uplinks: [(String, [String: Any])] = []
        let origUplink = enterpriseLink.onUplink
        enterpriseLink.onUplink = { kind, obj, raw in
            uplinks.append((kind, obj))
            origUplink?(kind, obj, raw)
        }

        let leftID = UUID()
        let rightID = UUID()
        mockSDK.onEvent?(EnterpriseConnectionEvent(
            namespace: EnterpriseG2SessionManager.namespace, serialNumber: "G2SN0012345678",
            side: .left, endpointID: leftID, sessionGeneration: 9, attemptGeneration: 1, phase: .ready, failure: nil
        ))
        mockSDK.onEvent?(EnterpriseConnectionEvent(
            namespace: EnterpriseG2SessionManager.namespace, serialNumber: "G2SN0012345678",
            side: .right, endpointID: rightID, sessionGeneration: 9, attemptGeneration: 1, phase: .ready, failure: nil
        ))
        mockSDK.onEvent?(EnterpriseConnectionEvent(
            namespace: EnterpriseG2SessionManager.namespace, serialNumber: "G2SN0012345678",
            side: nil, endpointID: nil, sessionGeneration: 9, attemptGeneration: 1, phase: .ready, failure: nil
        ))
        try? await Task.sleep(nanoseconds: 500_000_000)

        let createCountAtBoot = mockSDK.sentCommands.filter { $0.name == "createPage" }.count
        XCTAssertEqual(createCountAtBoot, 1, "Startup burst should emit exactly 1 createPage")
        XCTAssertNil(session.lastError)

        func makeHubEvent(
            phase: String,
            heartbeatCount: UInt32,
            event: String?,
            details: [String: Any] = [:],
            failure: String? = nil
        ) -> EnterpriseHubEvent {
            EnterpriseHubEvent(
                namespace: EnterpriseG2SessionManager.namespace,
                serialNumber: "G2SN0012345678",
                endpointID: leftID,
                side: "left",
                sessionGeneration: 9,
                attemptGeneration: 1,
                operation: 1,
                phase: phase == "active" && event != nil ? "input" : phase,
                event: event,
                failure: failure,
                heartbeatCount: heartbeatCount,
                details: event == "menuStartup" ? details : details.merging(["pageSessionId": UInt32(1)]) { value, _ in value }
            )
        }

        mockSDK.openPage(generation: 9)
        // A swipe on the overview moves the ">" with text alone.
        for _ in 0..<150 where !mockSDK.sentCommands.contains(where: { $0.name == "updateImage" }) {
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTAssertEqual(mockSDK.sentCommands.filter { $0.name == "updateImage" }.compactMap {
            $0.parameters["containerName"] as? String
        }, ["hdr-right"], "The mic is the only picture on the overview")
        try await listNotifications(enterpriseLink, ["one", "two", "three"])
        let beforeSwipe = mockSDK.sentCommands.count
        mockSDK.onEvenHubEvent?(makeHubEvent(phase: "active", heartbeatCount: 2, event: "scrollDown"))
        try? await Task.sleep(nanoseconds: 100_000_000)
        let swipe = mockSDK.sentCommands.dropFirst(beforeSwipe)
        XCTAssertTrue(!swipe.isEmpty && swipe.allSatisfy { $0.name == "updateText" }, "A swipe only sends text: \(swipe.map(\.name))")
        XCTAssertEqual(swipe.last { ($0.parameters["containerName"] as? String) == "pane-l" }?.parameters["content"] as? String,
                       "   Messages\n> Mail\n   Messages")
        try await listNotifications(enterpriseLink, [])
        XCTAssertEqual(mockSDK.imagesWhileStreaming, 0, "No picture may share the link with the 4-mic stream")

        // Menu item clicks emit Title-Case capmenu with requestId
        let menuChecks: [(Int, String)] = [
            (101, "Messages"), (102, "Mail"), (103, "Reminders"),
            (104, "Navigation"), (105, "Agent Terminal"), (106, "QuickNotes")
        ]
        for (mid, expectedName) in menuChecks {
            // Presses are ignored until a new list is drawn. Its heading is stored per clock minute, so that can take a moment.
            for _ in 0..<300 where enterpriseLink.awaitingListRender || session.scheduler.pageTransitionPending {
                try? await Task.sleep(nanoseconds: 10_000_000)
            }
            mockSDK.onEvenHubEvent?(makeHubEvent(phase: "active", heartbeatCount: 3, event: "menuItemClick", details: ["itemId": UInt64(mid)]))
            func isMatched() -> Bool { uplinks.contains { kind, obj in
                guard kind == "input",
                      let ev = obj["event"] as? [String: Any],
                      (ev["containerName"] as? String) == "capmenu",
                      (ev["selectedName"] as? String) == expectedName,
                      let req = ev["requestId"] as? String, !req.isEmpty else { return false }
                return true
            } }
            for _ in 0..<300 where !isMatched() { try? await Task.sleep(nanoseconds: 10_000_000) }
            let matched = isMatched()
            XCTAssertTrue(matched, "menuItemClick \(mid) should emit capmenu \(expectedName) with requestId")
        }

        // QuickNotes live view + reader body + doubleClick back
        enterpriseLink.send([
            "kind": "hud.list",
            "title": "QUICKNOTES · NEW NOTE",
            "items": [String](),
            "body": "Tap to record",
            "requestId": "qn-1",
        ])
        try? await Task.sleep(nanoseconds: 20_000_000)
        enterpriseLink.send([
            "kind": "hud.list",
            "title": "ARTICLE",
            "items": [String](),
            "body": "Full article body",
            "requestId": "art-1",
        ])
        try? await Task.sleep(nanoseconds: 20_000_000)
        let bodyUpdates = mockSDK.sentCommands.filter {
            ($0.name == "createPage" || $0.name == "rebuildPage")
        }
        XCTAssertFalse(bodyUpdates.isEmpty)

        // Navigation menuEnd emits navigation.action end
        mockSDK.onEvenHubEvent?(makeHubEvent(phase: "active", heartbeatCount: 4, event: "menuItemClick", details: ["itemId": UInt64(303)]))
        try? await Task.sleep(nanoseconds: 20_000_000)
        XCTAssertTrue(uplinks.contains { kind, obj in
            kind == "navigation.action" && (obj["action"] as? String) == "cancel"
        })

        // Native terminal exit retires the page. A subsequent unpaged menu
        // launch is input, never an "active" event announcing an existing page.
        let createsBeforeSleep = mockSDK.sentCommands.filter { $0.name == "createPage" }.count
        mockSDK.onEvenHubEvent?(makeHubEvent(phase: "closed", heartbeatCount: 5, event: "exit", details: ["pageSessionId": 1]))
        XCTAssertFalse(session.scheduler.hasPageLease)
        mockSDK.onEvenHubEvent?(makeHubEvent(phase: "input", heartbeatCount: 0, event: "menuStartup", details: ["widgetId": UInt64(11417)]))
        for _ in 0..<100 where !session.scheduler.isPageActive {
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTAssertTrue(session.scheduler.isPageActive)
        XCTAssertEqual(mockSDK.sentCommands.filter { $0.name == "createPage" }.count, createsBeforeSleep + 1,
                       "An unpaged launch after exit must create exactly one new page")
    }

    func testFullSDKAndBrainFeatureContractsEndToEnd() async {
        let tmpDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("joat-xc-contracts-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmpDir) }

        let sig64 = Data(repeating: 0xAB, count: 64).base64EncodedString()
        let licenseJSON = """
        {"format":"enterprise-sdk-license-v1","app_id":"com.joat.brain","licenses":[{"sn":"G2SN0012345678","signature":"\(sig64)"}]}
        """.data(using: .utf8)!
        let store = EnterpriseLicenseStore(documentsDirectory: tmpDir, bundle: .main)
        _ = try? store.saveImportedLicense(jsonData: licenseJSON)

        let mockSDK = MockXCTestG2SDK()
        let session = EnterpriseG2SessionManager(
            licenseStore: store,
            settings: .shared,
            sdkFactory: { _, _, _, onEv, onBiz, onHub, onOta in
                mockSDK.onEvent = onEv
                mockSDK.onBusinessEvent = onBiz
                mockSDK.onEvenHubEvent = onHub
                mockSDK.onOtaEvent = onOta
                return mockSDK
            }
        )
        session.bootIfPossible()
        let enterpriseLink = EnterpriseGlassesLink(session: session)


        var uplinks: [(String, [String: Any])] = []
        enterpriseLink.onUplink = { kind, obj, _ in
            uplinks.append((kind, obj))
        }

        // 1. Whole-pair ready + audioControl(enabled: true) .notReady retry
        mockSDK.failNextAudioWithNotReadyCount = 2
        let leftID = UUID()
        let rightID = UUID()
        mockSDK.onEvent?(EnterpriseConnectionEvent(
            namespace: EnterpriseG2SessionManager.namespace, serialNumber: "G2SN0012345678",
            side: .left, endpointID: leftID, sessionGeneration: 12, attemptGeneration: 1, phase: .ready, failure: nil
        ))
        mockSDK.onEvent?(EnterpriseConnectionEvent(
            namespace: EnterpriseG2SessionManager.namespace, serialNumber: "G2SN0012345678",
            side: .right, endpointID: rightID, sessionGeneration: 12, attemptGeneration: 1, phase: .ready, failure: nil
        ))
        try? await Task.sleep(nanoseconds: 20_000_000)
        XCTAssertFalse(session.isReady, "Temple-only ready must wait for side == nil whole-pair ready")

        mockSDK.onEvent?(EnterpriseConnectionEvent(
            namespace: EnterpriseG2SessionManager.namespace, serialNumber: "G2SN0012345678",
            side: nil, endpointID: nil, sessionGeneration: 12, attemptGeneration: 1, phase: .ready, failure: nil
        ))
        try? await Task.sleep(nanoseconds: 750_000_000)
        XCTAssertTrue(session.isReady)
        let audioOnCount = mockSDK.sentCommands.filter {
            $0.name == "audioControl" && ($0.parameters["enabled"] as? Bool) == true
        }.count
        XCTAssertGreaterThanOrEqual(audioOnCount, 3, "audioControl(enabled: true) must retry .notReady")
        XCTAssertTrue(uplinks.contains { $0.0 == "device" })

        var currentPage: UInt32 = 1
        func makeHubEvent(phase: String, heartbeatCount: UInt32, event: String?, details: [String: Any] = [:]) -> EnterpriseHubEvent {
            EnterpriseHubEvent(
                namespace: EnterpriseG2SessionManager.namespace,
                serialNumber: "G2SN0012345678",
                endpointID: leftID,
                side: "left",
                sessionGeneration: 12,
                attemptGeneration: 1,
                operation: UInt64(currentPage),
                phase: phase == "active" && event != nil ? "input" : phase,
                event: event,
                failure: nil,
                heartbeatCount: heartbeatCount,
                details: event == "menuStartup" ? details : details.merging(["pageSessionId": currentPage]) { value, _ in value }
            )
        }

        // beta.17 G2EvenHubEvents decodes both timeout notifications as nonterminal
        // input. Exercise a separate real close before the unpaged menu startup.
        func waitForDisplay(_ condition: () -> Bool) async {
            for _ in 0..<300 {
                if condition() { return }
                try? await Task.sleep(nanoseconds: 10_000_000)
            }
            XCTFail("Display did not reach expected state, in flight = \(session.scheduler.inFlightCommand ?? "none")")
        }
        mockSDK.openPage(currentPage, generation: 12)
        mockSDK.onEvenHubEvent?(makeHubEvent(phase: "closed", heartbeatCount: 3, event: "exit"))
        await waitForDisplay { !session.scheduler.hasPageLease }
        XCTAssertFalse(session.scheduler.hasPageLease)
        let beforeMenu = mockSDK.sentCommands.count
        mockSDK.onEvenHubEvent?(makeHubEvent(phase: "input", heartbeatCount: 0, event: "menuStartup", details: ["widgetId": 1]))
        await waitForDisplay { session.scheduler.isPageActive && !session.scheduler.hasPendingWork }
        XCTAssertTrue(session.scheduler.hasPageLease)
        XCTAssertEqual(mockSDK.sentCommands.dropFirst(beforeMenu).filter { $0.name == "createPage" }.count, 1)

        currentPage += 1
        mockSDK.openPage(currentPage, generation: 12)
        let createsBeforeFailed = mockSDK.sentCommands.filter { $0.name == "createPage" }.count
        mockSDK.onEvenHubEvent?(makeHubEvent(phase: "failed", heartbeatCount: 5, event: nil))
        await waitForDisplay { !session.scheduler.hasPageLease }
        await waitForDisplay { session.scheduler.isPageActive && !session.scheduler.hasPendingWork }
        let createsAfterFailed = mockSDK.sentCommands.filter { $0.name == "createPage" }.count
        XCTAssertEqual(createsAfterFailed, createsBeforeFailed + 1)

        currentPage += 1
        mockSDK.openPage(currentPage, generation: 12)
        // 3. menuSubitemResponse serialized with .busy retry
        mockSDK.busyTriggerOnceForCommand = "menuSubitemResponse"
        mockSDK.onEvenHubEvent?(makeHubEvent(phase: "active", heartbeatCount: 6, event: "menuSubitemSwitch", details: [
            "parentItemId": UInt64(401),
            "subItemId": UInt64(4012),
        ]))
        try? await Task.sleep(nanoseconds: 150_000_000)
        let subRespCount = mockSDK.sentCommands.filter { $0.name == "menuSubitemResponse" }.count
        XCTAssertEqual(subRespCount, 2)

        // 4. Native PCM "other" 0xFF skip + bitwise complement polarity (delivered off main queue)
        let audioLock = NSLock()
        var capturedSamples: [[Int16]] = []
        enterpriseLink.onAudio = { samples in
            audioLock.lock()
            capturedSamples.append(samples)
            audioLock.unlock()
        }
        session.onAudioPCM?(Data([0xFF, 0xFF, 0xFF, 0xFF]), "other", nil)
        try? await Task.sleep(nanoseconds: 30_000_000)
        audioLock.lock()
        let countAfterWarmup = capturedSamples.count
        audioLock.unlock()
        XCTAssertEqual(countAfterWarmup, 0)
        session.onAudioPCM?(Data([0xFE, 0xFF]), "other", nil)
        await waitForDisplay { audioLock.withLock { !capturedSamples.isEmpty } }
        audioLock.lock()
        let capturedSnapshot = capturedSamples
        audioLock.unlock()
        XCTAssertEqual(capturedSnapshot.count, 1)
        XCTAssertEqual(capturedSnapshot.first, [Int16(1)])
        XCTAssertEqual(enterpriseLink.lastGlassesSpeakerRole, "other")

        // 5. Real Prompts Stage 1
        let prompts = Prompts(link: enterpriseLink)
        enterpriseLink.onUplink = { kind, obj, _ in
            uplinks.append((kind, obj))
            if kind == "input",
               let ev = obj["event"] as? [String: Any],
               (ev["containerName"] as? String) == "prompt-commit" {
                prompts.handle(kind: kind, message: obj)
            }
        }
        var promptAnswer: String?
        prompts.ask("Send to whom?", ownerKind: "mail", ownerId: "draft-xc", field: "to") { ans in
            promptAnswer = ans
        }
        prompts.heard("Bob")
        try? await Task.sleep(nanoseconds: 20_000_000)
        mockSDK.onEvenHubEvent?(makeHubEvent(phase: "active", heartbeatCount: 7, event: "click"))
        try? await Task.sleep(nanoseconds: 30_000_000)
        XCTAssertEqual(promptAnswer, "Bob")
        XCTAssertTrue(uplinks.contains { $0.0 == "prompt.ack" && ($0.1["success"] as? Bool) == true })

        // 6. Real ConfirmGate Stage 2 (accepted, declined, retry)
        let confirm = ConfirmGate(link: enterpriseLink)
        enterpriseLink.onUplink = { kind, obj, _ in
            uplinks.append((kind, obj))
            if kind == "confirm" {
                confirm.handle(kind: kind, message: obj)
            } else if kind == "input",
                      let ev = obj["event"] as? [String: Any],
                      (ev["containerName"] as? String) == "message-retry",
                      let sel = ev["selectedName"] as? String {
                _ = confirm.retryPending(actionId: sel)
            }
        }
        var confirmOutcome: ConfirmGate.Outcome?
        confirm.ask(prompt: "Send email?", payload: "To: Bob", messageUIActionId: "msg-xc-1") { out in
            confirmOutcome = out
        }
        try? await Task.sleep(nanoseconds: 20_000_000)
        mockSDK.onEvenHubEvent?(makeHubEvent(phase: "active", heartbeatCount: 8, event: "click"))
        try? await Task.sleep(nanoseconds: 30_000_000)
        if case .accepted? = confirmOutcome {} else { XCTFail("Expected .accepted") }

        var retryCalled = false
        var retryOutcome: ConfirmGate.Outcome?
        confirm.ask(prompt: "Retry email?", payload: "Body", diagnosticKind: "messages", messageUIActionId: nil, onRetry: { retryCalled = true }) { out in
            retryOutcome = out
        }
        try? await Task.sleep(nanoseconds: 20_000_000)
        mockSDK.onEvenHubEvent?(makeHubEvent(phase: "active", heartbeatCount: 8, event: "menuItemClick", details: ["itemId": UInt64(502)]))
        try? await Task.sleep(nanoseconds: 30_000_000)
        XCTAssertTrue(retryCalled)
        XCTAssertNil(retryOutcome)

        // 7 & 8. Real Reminders due/ack/complete
        enterpriseLink.send([
            "kind": "productivity.view",
            "productivity": [
                "domain": "reminders",
                "phase": "due",
                "title": "Hydrate",
                "primary": "Now",
                "secondary": "Water",
                "reminderDueId": "rem-xc-1",
                "reminderDueAttemptId": "att-xc-1",
                "reminderDueGeneration": 1,
            ]
        ])
        try? await Task.sleep(nanoseconds: 20_000_000)
        XCTAssertTrue(uplinks.contains { $0.0 == "reminder_due.ack" && ($0.1["reminderDueId"] as? String) == "rem-xc-1" })
        mockSDK.onEvenHubEvent?(makeHubEvent(phase: "active", heartbeatCount: 9, event: "click"))
        try? await Task.sleep(nanoseconds: 20_000_000)
        XCTAssertTrue(uplinks.contains { $0.0 == "reminder_due.complete" && ($0.1["reminderDueId"] as? String) == "rem-xc-1" })

        // 9. Real Cards 1:1 floating NotificationCard (note-head/note-meta/note-body)
        //    + News from the menu + 1:1 JOAT overlay & reply draft
        enterpriseLink.send([
            "kind": "hud.panel",
            "tab": "news",
            "revision": 1,
            "rows": ["[5m] Reuters: Tech stocks rally", "[12m] BBC: Space launch set"],
        ])
        enterpriseLink.send(["kind": "hud.rebuild"])
        try? await Task.sleep(nanoseconds: 200_000_000)
        let cards = Cards(link: enterpriseLink, defaults: .standard)
        cards.post(source: "Slack", channel: "dm", summary: "Bob", body: "Ping", originId: "card-\(UUID().uuidString)")
        try? await Task.sleep(nanoseconds: 80_000_000)
        let notifCmd = mockSDK.sentCommands.last { cmd in
            guard cmd.name == "rebuildPage" || cmd.name == "createPage",
                  let texts = cmd.parameters["textObjects"] as? [[String: Any]] else { return false }
            return texts.contains { ($0["containerName"] as? String) == "note-body" }
        }
        XCTAssertNotNil(notifCmd, "Incoming notification must pop 1:1 NotificationCard (note-body)")
        let notifTexts = (notifCmd?.parameters["textObjects"] as? [[String: Any]]) ?? []
        let noteLines = ((notifTexts.first { ($0["containerName"] as? String) == "note-body" }?["content"] as? String) ?? "").components(separatedBy: "\n")
        XCTAssertTrue(noteLines.count == 2 && noteLines[0].hasPrefix("dm") && noteLines[1].contains("Slack: Ping"), "NotificationCard: app and age, then sender and text")
        XCTAssertTrue(notifTexts.contains { ($0["containerName"] as? String) == "note-body" && ($0["isEventCapture"] as? Bool) == true }, "NotificationCard note-body captures input")
        let noteFrameH = (notifTexts.first { ($0["containerName"] as? String) == "note-body" }?["height"] as? Int) ?? 999
        XCTAssertLessThan(noteFrameH, 120, "1-line NotificationCard must hug content height (~70px), not fixed 178px")
        // Hide the transient card. Its contents remain in the inbox.
        mockSDK.onEvenHubEvent?(makeHubEvent(phase: "active", heartbeatCount: 9, event: "doubleClick"))
        await waitForDisplay {
            enterpriseLink.presenter.activeSpec?.textContainers.first { $0.name == "pane" }?.content.contains("Ping") == true
                && !session.scheduler.hasPendingWork
        }
        mockSDK.onEvenHubEvent?(makeHubEvent(phase: "active", heartbeatCount: 9, event: "menuItemClick", details: ["itemId": UInt64(108)]))
        await waitForDisplay { enterpriseLink.presenter.activeSpec?.listContainers.isEmpty == false && !session.scheduler.hasPendingWork }
        let newsRows = enterpriseLink.presenter.activeSpec?.listContainers.first?.items ?? []
        XCTAssertTrue(newsRows.contains { $0.contains("Reuters") }, "News opens from the menu (got: \(newsRows))")
        mockSDK.onEvenHubEvent?(makeHubEvent(phase: "active", heartbeatCount: 9, event: "doubleClick"))
        await waitForDisplay {
            enterpriseLink.presenter.activeSpec?.textContainers.contains { $0.name == "time" } == true && !session.scheduler.hasPendingWork
        }

        // A full overview for the conversation to cover: a tile and three notifications, the second marked.
        let fixedNow = Date()
        enterpriseLink.clockNowProviderForTesting = { fixedNow }
        enterpriseLink.send(["kind": "hud.panel", "tab": "pomodoro", "pomodoro": [
            "phase": "focus", "running": true, "lengthMs": 1_500_000,
            "endsAtUnixMs": fixedNow.timeIntervalSince1970 * 1000 + 1_080_000,
        ] as [String: Any]])
        try? await listNotifications(enterpriseLink, ["one", "two", "three"])
        mockSDK.onEvenHubEvent?(makeHubEvent(phase: "active", heartbeatCount: 9, event: "scrollDown"))
        await waitForDisplay {
            enterpriseLink.presenter.activeSpec?.textContainers.first { $0.name == "hint" }?.content.hasPrefix("2 of 3") == true
                && !session.scheduler.hasPendingWork
        }
        let covered = enterpriseLink.presenter.activeSpec
        XCTAssertTrue(covered?.textContainers.contains { $0.name == "run-1" } == true)

        // Verify 1:1 JOAT Assistant Conversation Overlay: ZERO gesture footer, working glyph on JOAT row
        enterpriseLink.send([
            "kind": "assistant.conversation",
            "operation": "replace",
            "state": "thinking",
            "turns": [["role": "user", "text": "What is my next meeting?"]],
        ])
        try? await Task.sleep(nanoseconds: 80_000_000)
        let convCmd = mockSDK.sentCommands.last { cmd in
            guard cmd.name == "rebuildPage" || cmd.name == "createPage",
                  let texts = cmd.parameters["textObjects"] as? [[String: Any]] else { return false }
            return texts.contains { ($0["containerName"] as? String) == "conversation" }
        }
        XCTAssertNotNil(convCmd, "assistant.conversation must render floating conversation box")
        let convTexts = (convCmd?.parameters["textObjects"] as? [[String: Any]]) ?? []
        let convJoat = (convTexts.first { ($0["containerName"] as? String) == "conversation" }?["content"] as? String) ?? ""
        XCTAssertTrue(convJoat.contains("● ○"))
        XCTAssertFalse(convJoat.contains("tap:"), "Normal JOAT conversation must have ZERO gesture footer inside box")
        XCTAssertEqual(boxesUnderConversation(convCmd?.parameters ?? [:]), [], "Nothing of the overview may lie under the JOAT conversation or its header")
        XCTAssertEqual(
            Set((convCmd?.parameters["imageObjects"] as? [[String: Any]] ?? []).compactMap { $0["containerName"] as? String }),
            ["hdr-left", "hdr-right"], "The JOAT conversation keeps its header"
        )
        // Dismiss JOAT overlay -> the overview comes back complete
        mockSDK.onEvenHubEvent?(makeHubEvent(phase: "active", heartbeatCount: 9, event: "doubleClick"))
        await waitForDisplay {
            enterpriseLink.presenter.activeSpec?.textContainers.contains { $0.name == "time" } == true && !session.scheduler.hasPendingWork
        }
        XCTAssertEqual(enterpriseLink.presenter.activeSpec?.textContainers, covered?.textContainers, "Same rows, marker, tile and hint after the conversation")
        XCTAssertEqual(enterpriseLink.presenter.activeSpec?.imageContainers, covered?.imageContainers)
        enterpriseLink.send(["kind": "hud.panel", "tab": "pomodoro", "pomodoro": ["phase": "idle", "running": false] as [String: Any]])
        try? await listNotifications(enterpriseLink, [])
        enterpriseLink.clockNowProviderForTesting = nil

        // Verify parseMessageDraft matches Messages/Mail Stage 2 review draft contract
        let parsedSms = EnterpriseGlassesLink.parseMessageDraft("Send to Alex Rivera? “On my way”")
        XCTAssertEqual(parsedSms?.question, "What do you want to say to Alex Rivera?")
        XCTAssertEqual(parsedSms?.body, "On my way")

        // GlassTemplates.joatHomeOverview uses firmware text for weather.
        await waitForDisplay { !session.scheduler.hasPendingWork }
        let ambientStart = mockSDK.sentCommands.count
        let ambientEpoch = session.scheduler.pageEpoch
        enterpriseLink.send(["kind": "hud.ambient", "temperature": "70°F", "condition": "Sunny"])
        await waitForDisplay {
            mockSDK.sentCommands.dropFirst(ambientStart).contains {
                $0.name == "updateText" && ($0.parameters["containerName"] as? String) == "info"
                    && ($0.parameters["content"] as? String)?.contains("70° Sunny") == true
            } && !session.scheduler.hasPendingWork
        }
        XCTAssertEqual(session.scheduler.pageEpoch, ambientEpoch)
        XCTAssertFalse(mockSDK.sentCommands.dropFirst(ambientStart).contains { $0.name == "updateImage" })

        // 10. Navigation route/reroute/cancel

        enterpriseLink.send([
            "kind": "navigation.route",
            "sessionId": "nav-xc-1",
            "routeId": "route-xc-1",
            "revision": 1,
            "etaMinutes": 4.0,
            "plan": [
                "mode": "walking",
                "totalDistanceM": 250.0,
                "geometry": [["lat": 37.7749, "lon": -122.4194], ["lat": 37.7755, "lon": -122.4180]],
                "steps": [["alongM": 0.0, "instruction": "Head north", "maneuver": "straight"]],
            ]
        ])
        try? await Task.sleep(nanoseconds: 30_000_000)
        XCTAssertTrue(uplinks.contains { $0.0 == "navigation.route.ack" && ($0.1["routeId"] as? String) == "route-xc-1" })
        mockSDK.onEvenHubEvent?(makeHubEvent(phase: "active", heartbeatCount: 10, event: "menuItemClick", details: ["itemId": UInt64(302)]))
        try? await Task.sleep(nanoseconds: 20_000_000)
        XCTAssertTrue(uplinks.contains { $0.0 == "navigation.reroute.request" })
        mockSDK.onEvenHubEvent?(makeHubEvent(phase: "active", heartbeatCount: 11, event: "menuItemClick", details: ["itemId": UInt64(303)]))
        try? await Task.sleep(nanoseconds: 20_000_000)
        XCTAssertTrue(uplinks.contains { $0.0 == "navigation.action" && ($0.1["action"] as? String) == "cancel" })
    }

    func testSeededPropertyBasedProductionJoatTemplatesAndStateMachine() async {
        var rng = SeededRNG(seed: 0x2026_1212_BEEF)
        let vocab = [
            "WWWWWW", "MMMMMM", "Quarterly", "Architecture", "Boardroom", "4B",
            "€1,250", "£980", "—", "·", "Gate", "C22", "(Urgent)", "08:30",
            "QuickNotes", "Enterprise", "Boulevard", "Confirmation", "Approval",
            "SuperLongUnbrokenIdentifierTokenWithoutSpaces987654321",
        ]
        func widePhrase(_ minW: Int, _ maxW: Int) -> String {
            let n = rng.nextInt(minW...maxW)
            return (0..<n).map { _ in vocab[rng.nextInt(0...(vocab.count - 1))] }.joined(separator: " ")
        }

        let (hdrL, hdrR) = G2HudRasterizer.shared.renderHeaderSpine(clock: "9:41", label: "JOAT", micOpen: true)
        func home(running: Int, notifications: Int, marked: Int = 0) -> G2PageSpec {
            let work = [
                G2RunningWork(name: "Focus", value: "118 min left", fraction: 0.28),
                G2RunningWork(name: "Navigation", value: "almost there", fraction: 0.99),
                G2RunningWork(name: widePhrase(1, 3), value: "working"),
                G2RunningWork(name: "Antigravity", value: "working"),
                G2RunningWork(name: "QuickNotes", value: "listening"),
            ]
            return GlassTemplates.joatHomeOverview(
                time: "12:38 PM", day: "Wed, Sep 30  ·  \(widePhrase(1, 8))  ·  Mac offline", micPicture: hdrR,
                running: Array(work.prefix(running)),
                notifications: (0..<notifications).map { _ in
                    G2OverviewRow(app: widePhrase(1, 2), sender: widePhrase(0, 4), body: widePhrase(1, 30))
                },
                marked: marked
            )
        }
        func verifyNoOverflow(_ spec: G2PageSpec, label: String) {
            let validated = spec.validated()
            let params = validated.toWireParameters(includeWidgetId: false)
            XCTAssertEqual(G2WireContractValidator.verify(command: "rebuildPage", parameters: params), [], label)
            let texts = params["textObjects"] as? [[String: Any]] ?? []
            let lists = params["listObjects"] as? [[String: Any]] ?? []
            let images = params["imageObjects"] as? [[String: Any]] ?? []
            XCTAssertLessThanOrEqual(texts.count + lists.count, 8, label)
            let allObjs: [[String: Any]] = texts + lists + images
            XCTAssertTrue(allObjs.allSatisfy { $0["zOrderIndex"] == nil }, label)
            for (index, a) in allObjs.enumerated() {
                func box(_ o: [String: Any]) -> CGRect {
                    CGRect(x: o["xPosition"] as? Int ?? 0, y: o["yPosition"] as? Int ?? 0, width: o["width"] as? Int ?? 0, height: o["height"] as? Int ?? 0)
                }
                for b in allObjs.dropFirst(index + 1) {
                    let shared = box(a).intersection(box(b))
                    XCTAssertTrue(shared.isNull || shared.isEmpty, "\(label): \(a["containerName"] ?? "") covers \(b["containerName"] ?? "")")
                }
            }

            let hasNavPod = texts.contains { ($0["containerName"] as? String) == "nav-val" }
            let hasConfirmCtx = texts.contains { ($0["containerName"] as? String) == "context" }
            for t in texts {
                let cname = (t["containerName"] as? String) ?? ""
                let content = (t["content"] as? String) ?? ""
                if content.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { continue }
                if cname == "main" && !hasNavPod && !hasConfirmCtx { continue }
                let w = (t["width"] as? Int) ?? 0
                let h = (t["height"] as? Int) ?? 0
                let pad = (t["paddingLength"] as? Int) ?? 0
                let bw = (t["borderWidth"] as? Int) ?? 0
                let innerW = max(1, w - 2 * (pad + bw))
                let cap = G2FirmwareText.containerLineCapacity(height: h, padding: pad, border: bw)
                let lines = G2FirmwareText.wrapParagraphs(content, maxWidth: innerW)
                XCTAssertGreaterThanOrEqual(cap, 1, "\(label):\(cname) cap < 1")
                XCTAssertLessThanOrEqual(lines.count, cap, "\(label):\(cname) wrapped \(lines.count)L > \(cap)L")
            }
        }

        for running in 0...5 {
            for (count, marked) in [(0, 0), (1, 0), (2, 1), (12, 5), (12, 11), (100, 99)] {
                let page = home(running: running, notifications: count, marked: marked)
                let label = "overview \(running) running, \(count) new"
                verifyNoOverflow(page, label: label)
                verifyNoOverflow(GlassTemplates.joatNotificationCard(
                    spineLeft: hdrL, spineRight: hdrR, app: "Mail", meta: "2m ago", senderAndBody: "Sam: Short", underlay: page
                ), label: "pop-up over \(label)")
                for words in [2, 20, 60] {
                    verifyNoOverflow(GlassTemplates.joatAssistantConversation(
                        spineLeft: hdrL, spineRight: hdrR, turns: [("user", widePhrase(words, words))], underlay: page
                    ), label: "JOAT over \(label)")
                }
            }
        }
        let baseHome = home(running: 2, notifications: 7)

        // 150 seeded iterations across all production joat* templates
        for iter in 0..<150 {
            let spec: G2PageSpec
            switch iter % 5 {
            case 0:
                spec = GlassTemplates.joatNotificationCard(
                    spineLeft: hdrL, spineRight: hdrR,
                    app: widePhrase(1, 4),
                    meta: "\(rng.nextInt(1...59))m ago · 1/3",
                    senderAndBody: "\(widePhrase(1, 2)): \(widePhrase(3, 28))",
                    underlay: baseHome
                )
            case 1:
                let turns = (0..<rng.nextInt(1...4)).map { idx in
                    (idx.isMultiple(of: 2) ? "user" : "assistant", widePhrase(2, 24))
                }
                spec = GlassTemplates.joatAssistantConversation(
                    spineLeft: hdrL, spineRight: hdrR,
                    turns: turns,
                    state: rng.nextBool() ? "ready" : "thinking",
                    scrollFromTail: rng.nextInt(0...15),
                    footerText: rng.nextBool() ? nil : "tap: confirm · 2x tap: retry",
                    underlay: baseHome
                )
            case 2:
                spec = GlassTemplates.joatConfirmationPage(
                    spineLeft: hdrL, spineRight: hdrR,
                    title: "CONFIRM ACTION",
                    question: widePhrase(4, 30),
                    choices: "TAP · confirm   2X TAP · cancel",
                    hint: "20 seconds · timeout cancels"
                )
            case 3:
                spec = GlassTemplates.joatListPage(
                    spineLeft: hdrL, spineRight: hdrR,
                    items: (0..<rng.nextInt(1...24)).map { _ in widePhrase(2, 12) },
                    hint: "tap: open · 2x tap: home"
                )
            default:
                spec = GlassTemplates.joatAgentTerminalDeck(
                    spineLeft: hdrL, spineRight: hdrR,
                    rosterBar: "[Claude]  Codex  Antigravity",
                    podDim: rng.nextBool() ? "■ ■ □" : "[APPROVAL REQUIRED]",
                    podBright: widePhrase(2, 16),
                    podTier: rng.nextBool() ? "compact" : "expanded",
                    streamDim: "> \(widePhrase(2, 10))",
                    streamBright: "\n\(widePhrase(2, 12))",
                    footer: "tap: action · menu: switch agent",
                    menuItems: []
                )
            }
            verifyNoOverflow(spec, label: "joat-prop-\(iter)")
        }

        // Verify exact pretext parity on known kerning & glyph edge cases
        XCTAssertEqual(G2FirmwareText.width("iiiiiiiiiiiiiiiiiiii"), 99)
        XCTAssertEqual(G2FirmwareText.width("● Pomo ○ Timer ○ Watch"), 234)
        XCTAssertEqual(G2FirmwareText.width("B 0 C 3 D 5 E 6 F 8 G 9 H (K) B 0 C 3 D 5"), 363)

        // Verify live EnterpriseGlassesLink scroll-clamp + Timekeeping 3-mode + zero-bleed
        let tmpDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("joat_xc_prop_\(UUID().uuidString)")
        try? FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmpDir) }
        let sig64 = Data(repeating: 0x22, count: 64).base64EncodedString()
        let lic = "{\"format\":\"enterprise-sdk-license-v1\",\"app_id\":\"com.joat.brain\",\"licenses\":[{\"sn\":\"G2SN0012345678\",\"signature\":\"\(sig64)\"}]}".data(using: .utf8)!
        let store = EnterpriseLicenseStore(documentsDirectory: tmpDir, bundle: .main)
        _ = try? store.saveImportedLicense(jsonData: lic)
        let mockSDK = MockXCTestG2SDK()
        let session = EnterpriseG2SessionManager(
            licenseStore: store, settings: .shared,
            sdkFactory: { _, _, _, onEv, onBiz, onHub, onOta in
                mockSDK.onEvent = onEv
                mockSDK.onBusinessEvent = onBiz
                mockSDK.onEvenHubEvent = onHub
                mockSDK.onOtaEvent = onOta
                return mockSDK
            }
        )
        session.bootIfPossible()
        let link = EnterpriseGlassesLink(session: session)
        let leftID = UUID()
        let rightID = UUID()
        for (side, ep): (EnterpriseTempleSide?, UUID?) in [(.left, leftID), (.right, rightID), (nil, nil)] {
            mockSDK.onEvent?(EnterpriseConnectionEvent(
                namespace: EnterpriseG2SessionManager.namespace, serialNumber: "G2SN0012345678",
                side: side, endpointID: ep, sessionGeneration: 1, attemptGeneration: 1, phase: .ready, failure: nil
            ))
        }
        try? await Task.sleep(nanoseconds: 50_000_000)

        mockSDK.openPage()
        var hb: UInt32 = 1
        func hubEv(_ ev: String) {
            hb += 1
            mockSDK.onEvenHubEvent?(EnterpriseHubEvent(
                namespace: EnterpriseG2SessionManager.namespace, serialNumber: "G2SN0012345678",
                endpointID: leftID, side: "left", sessionGeneration: 1, attemptGeneration: 1,
                operation: 1, phase: "input", event: ev, failure: nil, heartbeatCount: hb, details: ["pageSessionId": 1]
            ))
        }

        // Scroll-clamp check on genuinely >7-line reply (assert maxScroll >= 3 first so test is never vacuous!)
        let longScrollTurns: [(role: String, text: String)] = [
            ("user", "Summarize my entire schedule today and give me exact times, room numbers, and reminders."),
            ("assistant", "First, Quarterly Architecture Review at 10:00 AM in Boardroom 4B with the hardware and firmware teams to review BLE throughput numbers and packet framing. Second, lunch with Maya at 1:00 PM at West Loop Market, about a twelve-minute walk from the office. Third, dentist appointment at 4:00 PM on North Michigan Avenue followed by picking up your prescription at Walgreens on the way home. Fourth, dinner with family at 7:30 PM downtown."),
        ]
        XCTAssertGreaterThanOrEqual(
            GlassTemplates.joatAssistantConversationMaxScroll(turns: longScrollTurns, state: "ready"),
            3,
            "Scroll-clamp fixture must exceed 7-line viewport so scrollUp/scrollDown is genuinely exercised"
        )
        link.send([
            "kind": "assistant.conversation",
            "operation": "replace",
            "state": "ready",
            "turns": longScrollTurns.map { ["role": $0.role, "text": $0.text] },
        ])
        try? await Task.sleep(nanoseconds: 40_000_000)
        for _ in 0..<12 { hubEv("scrollUp") }
        try? await Task.sleep(nanoseconds: 40_000_000)
        let joatAfterUp = link.presenter.activeSpec?.textContainers.first(where: { $0.name == "conversation" })?.content ?? ""
        hubEv("scrollDown")
        try? await Task.sleep(nanoseconds: 40_000_000)
        let joatAfterDown1 = link.presenter.activeSpec?.textContainers.first(where: { $0.name == "conversation" })?.content ?? ""
        XCTAssertNotEqual(joatAfterUp, joatAfterDown1, "1x scrollDown after over-scrolling up must move viewport immediately")
        hubEv("doubleClick")
        try? await Task.sleep(nanoseconds: 40_000_000)

        // Timekeeping timer & stopwatch mode verification
        link.send([
            "kind": "hud.panel", "tab": "pomodoro",
            "pomodoro": ["mode": "timer", "phase": "idle", "running": false, "lengthMs": 1_500_000, "remainingMs": 1_500_000, "timer": ["active": true, "running": true, "lengthMs": 300_000, "remainingMs": 200_000]],
            "rows": ["Pause timer"],
        ])
        link.send(["kind": "hud.list", "title": "POMODORO", "items": ["Pause timer"], "hint": "tap: choose"])
        try? await Task.sleep(nanoseconds: 40_000_000)
        let timerDim = link.presenter.activeSpec?.textContainers.first(where: { $0.name == "tk-top" })?.content ?? ""
        let timerClock = link.presenter.activeSpec?.textContainers.first(where: { $0.name == "tk-clock" })?.content ?? ""
        XCTAssertTrue(timerDim.contains("COUNTDOWN"), "Timer mode must render COUNTDOWN status")
        XCTAssertTrue(timerClock.hasPrefix("03:20"), "Timer mode must render 03:20 countdown")

        link.send([
            "kind": "hud.panel", "tab": "pomodoro",
            "pomodoro": ["mode": "stopwatch", "phase": "idle", "running": false, "lengthMs": 1_500_000, "remainingMs": 1_500_000, "stopwatch": ["active": true, "running": true, "elapsedMs": 74_000, "lapsMs": [32_000], "lapCount": 1]],
            "rows": ["Lap split"],
        ])
        link.send(["kind": "hud.list", "title": "POMODORO", "items": ["Lap split"], "hint": "tap: choose"])
        try? await Task.sleep(nanoseconds: 40_000_000)
        let swDim = link.presenter.activeSpec?.textContainers.first(where: { $0.name == "tk-top" })?.content ?? ""
        let swClock = link.presenter.activeSpec?.textContainers.first(where: { $0.name == "tk-clock" })?.content ?? ""
        XCTAssertTrue(swDim.contains("STOPWATCH"), "Stopwatch mode must render STOPWATCH status")
        XCTAssertTrue(swClock.hasPrefix("01:14"), "Stopwatch mode must render 01:14 elapsed")
    }

    func testAllSurfacesHubPluginParityAndRealWireSchemas() async {
        let tmpDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("joat-xc-parity-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmpDir) }

        let sig64 = Data(repeating: 0x44, count: 64).base64EncodedString()
        let lic = "{\"format\":\"enterprise-sdk-license-v1\",\"app_id\":\"com.joat.brain\",\"licenses\":[{\"sn\":\"G2SN0012345678\",\"signature\":\"\(sig64)\"}]}".data(using: .utf8)!
        let store = EnterpriseLicenseStore(documentsDirectory: tmpDir, bundle: .main)
        _ = try? store.saveImportedLicense(jsonData: lic)
        let mockSDK = MockXCTestG2SDK()
        let session = EnterpriseG2SessionManager(
            licenseStore: store, settings: .shared,
            sdkFactory: { _, _, _, onEv, onBiz, onHub, onOta in
                mockSDK.onEvent = onEv
                mockSDK.onBusinessEvent = onBiz
                mockSDK.onEvenHubEvent = onHub
                mockSDK.onOtaEvent = onOta
                return mockSDK
            }
        )
        session.bootIfPossible()
        let link = EnterpriseGlassesLink(session: session)
        var uplinks: [(String, [String: Any])] = []
        link.onUplink = { kind, obj, _ in uplinks.append((kind, obj)) }

        let leftID = UUID(), rightID = UUID()
        for (side, ep): (EnterpriseTempleSide?, UUID?) in [(.left, leftID), (.right, rightID), (nil, nil)] {
            mockSDK.onEvent?(EnterpriseConnectionEvent(
                namespace: EnterpriseG2SessionManager.namespace, serialNumber: "G2SN0012345678",
                side: side, endpointID: ep, sessionGeneration: 21, attemptGeneration: 1, phase: .ready, failure: nil
            ))
        }
        try? await Task.sleep(nanoseconds: 50_000_000)

        mockSDK.openPage(generation: 21)
        var hb: UInt32 = 1
        func hubEv(_ ev: String, details: [String: Any] = [:]) {
            hb += 1
            mockSDK.onEvenHubEvent?(EnterpriseHubEvent(
                namespace: EnterpriseG2SessionManager.namespace, serialNumber: "G2SN0012345678",
                endpointID: leftID, side: "left", sessionGeneration: 21, attemptGeneration: 1,
                operation: 1, phase: "input", event: ev, failure: nil, heartbeatCount: hb,
                details: details.merging(["pageSessionId": 1]) { value, _ in value }
            ))
        }

        // 1. Real NavigationMaps.swift route schema + dynamic ETA + inset hint + navigation.state 'guidance'
        link.send([
            "kind": "navigation.route",
            "sessionId": "nav-xc-p1", "requestId": "req-r1", "generation": 1,
            "routeId": "rt-xc-1", "revision": 1, "destinationLabel": "Corner Bakery", "etaMinutes": 13.0,
            "plan": [
                "mode": "walking",
                "geometry": [
                    ["latitude": 41.92350, "longitude": -87.64620],
                    ["latitude": 41.92490, "longitude": -87.64620],
                    ["latitude": 41.92541, "longitude": -87.64620],
                    ["latitude": 41.92541, "longitude": -87.64331],
                ],
                "steps": [
                    ["id": "step-1", "maneuver": "turn_right", "instruction": "Turn right onto W Fullerton Ave", "distanceAlongRouteM": 212.0],
                    ["id": "step-2", "maneuver": "arrive", "instruction": "Arrive at Corner Bakery", "distanceAlongRouteM": 530.0],
                ],
            ],
        ])
        link.send([
            "kind": "navigation.fix", "sessionId": "nav-xc-p1",
            "latitude": 41.92490, "longitude": -87.64620, "accuracy": 8.0, "heading": 0.0, "speed": 1.34,
        ])
        // Cold map rendering is asynchronous. Do not inspect the previous page.
        func waitForSurfaceText(_ name: String) async {
            for _ in 0..<300 {
                if link.presenter.activeSpec?.textContainers.contains(where: { $0.name == name }) == true { return }
                try? await Task.sleep(nanoseconds: 10_000_000)
            }
            XCTFail("Timed out waiting for \(name)")
        }
        await waitForSurfaceText("nav-val")
        let navVal = link.presenter.activeSpec?.textContainers.first(where: { $0.name == "nav-val" })?.content ?? ""
        let navHint = link.presenter.activeSpec?.textContainers.first(where: { $0.name == "hint" })
        XCTAssertTrue(navVal.contains("3 mph · Walking"))
        XCTAssertTrue(navVal.contains("9 min"))
        XCTAssertEqual(navHint?.x, 12)
        XCTAssertEqual(navHint?.width, 552)
        XCTAssertTrue(uplinks.contains { $0.0 == "navigation.state" && ($0.1["state"] as? String) == "guidance" && ($0.1["stepId"] as? String) == "step-1" })

        // off_route resets stale speedMps & emits navigation.view.ack 'bridge_acknowledged'
        link.send([
            "kind": "navigation.view", "sessionId": "nav-xc-p1", "requestId": "req-off", "generation": 2,
            "navigation": [
                "view": "off_route", "primary": "Off route", "secondary": "Stop when safe",
                "hint": "Checking a new route…", "interaction": "none", "mode": "cycling",
                "remainingDistanceM": 1180.0, "etaMinutes": 9.0,
            ],
        ])
        try? await Task.sleep(nanoseconds: 40_000_000)
        let offBody = link.presenter.activeSpec?.textContainers.first(where: { $0.name == "main" })?.content ?? ""
        XCTAssertFalse(offBody.contains("3 mph"))
        XCTAssertTrue(uplinks.contains { $0.0 == "navigation.view.ack" && ($0.1["outcome"] as? String) == "bridge_acknowledged" })

        // repair cursor + 2-space indent + choose + arrived finish
        link.send([
            "kind": "navigation.view", "sessionId": "nav-xc-p1", "requestId": "req-rep", "generation": 3,
            "navigation": [
                "view": "repair", "primary": "Which Corner Bakery?", "secondary": "We heard Corner Bakery",
                "hint": "swipe: choose · tap: confirm", "interaction": "stationary",
                "options": ["2301 N Lincoln Ave", "W Chicago Ave"], "choiceIds": ["c1", "c2"], "selectedIndex": 0,
            ],
        ])
        try? await Task.sleep(nanoseconds: 40_000_000)
        let rep0 = link.presenter.activeSpec?.textContainers.first(where: { $0.name == "main" })?.content ?? ""
        XCTAssertTrue(rep0.contains("▶ 2301 N Lincoln Ave") && rep0.contains("\n  W Chicago Ave"))
        hubEv("scrollDown")
        try? await Task.sleep(nanoseconds: 30_000_000)
        hubEv("click")
        try? await Task.sleep(nanoseconds: 30_000_000)
        XCTAssertTrue(uplinks.contains { $0.0 == "navigation.action" && ($0.1["action"] as? String) == "select_destination" && ($0.1["choiceId"] as? String) == "c2" })

        link.send([
            "kind": "navigation.view", "sessionId": "nav-xc-p1", "requestId": "req-arr", "generation": 4,
            "navigation": ["view": "arrived", "primary": "You have arrived", "secondary": "Corner Bakery", "hint": "tap: finish", "interaction": "stationary"],
        ])
        try? await Task.sleep(nanoseconds: 30_000_000)
        hubEv("click")
        try? await Task.sleep(nanoseconds: 30_000_000)
        XCTAssertTrue(uplinks.contains { $0.0 == "navigation.action" && ($0.1["action"] as? String) == "finish" })

        // 2. Agent Terminal Fleet Picker, Approval `approvals: 1` Int (`podH=87`), 3-step Back
        link.send([
            "kind": "hud.list", "title": "AGENT TERMINAL", "requestId": "tf-xc",
            "items": ["● Claude · Ready", "○ Codex · Ready"], "hint": "tap: sessions · left x2: home",
            "terminalCard": ["mode": "fleet", "bright": "MAC FLEET · 2 LIVE\n \n \n \n \n ", "dim": " \n● 0 Working · ○ 2 Ready\n \n \n \n "],
        ])
        await waitForSurfaceText("tp-1")
        XCTAssertTrue(link.presenter.activeSpec?.textContainers.contains(where: { $0.name == "tp-1" }) == true)
        XCTAssertTrue(link.presenter.activeSpec?.textContainers.first { $0.name == "tp-1" }?.content.contains("MAC FLEET") == true)
        link.send([
            "kind": "hud.list", "title": "AGENT TERMINAL · CLAUDE", "requestId": "ts-xc",
            "items": ["+ New session", "Active · audit"], "hint": "tap: open · left x2: agents",
            "terminalCard": ["mode": "agent", "bright": "CLAUDE\n \n● LIVE SESSION\n \n \n ", "dim": " \n1 saved session\n \n \n \n "],
        ])
        try? await Task.sleep(nanoseconds: 30_000_000)
        link.send([
            "kind": "agent_terminal.view",
            "terminal": [
                "conversationId": "c1", "focus": "Claude", "workspace": "/tmp/joatGlass",
                "state": "ready", "activity": "[approval] Bash: git push", "approvals": 1, "toolCount": 2,
                "lanesDetail": [["key": "claude", "label": "Claude", "state": "approval", "approvals": 1]],
                "messages": [["id": "m1", "role": "user", "text": "Push changes"]],
            ],
        ])
        try? await Task.sleep(nanoseconds: 40_000_000)
        XCTAssertTrue(link.presenter.activeSpec?.textContainers.contains { $0.name.hasPrefix("terminal-pod-") && $0.content.contains("APPROVE TOOL") } == true)
        hubEv("doubleClick")
        try? await Task.sleep(nanoseconds: 30_000_000)
        hubEv("doubleClick")
        try? await Task.sleep(nanoseconds: 30_000_000)
        hubEv("doubleClick")
        try? await Task.sleep(nanoseconds: 30_000_000)
        let backNames = uplinks.compactMap { ($0.1["event"] as? [String: Any])?["selectedName"] as? String }
        XCTAssertTrue(backNames.contains("terminal-sessions") && backNames.contains("terminal-agents") && backNames.contains("terminal-home"))

        // 3. Reminders without card (no rem-card), ScrollBox 197px, GesturePolicy.formatHint
        link.send([
            "kind": "hud.list", "title": "REMINDERS · 2 OPEN", "requestId": "rem-plain",
            "items": ["Task A", "Task B"], "hint": "tap: actions · left x2: home",
        ])
        try? await Task.sleep(nanoseconds: 30_000_000)
        XCTAssertFalse(link.presenter.activeSpec?.imageContainers.contains(where: { $0.name == "rem-card" }) == true)
        link.send([
            "kind": "hud.list", "title": "MESSAGES · CONVERSATION", "requestId": "msg-sb",
            "items": [String](), "body": "Alex: Hello\nYou: Hi", "contextLabel": "MESSAGES · Alex", "hint": "swipe: scroll · tap: reply · left x2: back",
        ])
        try? await Task.sleep(nanoseconds: 30_000_000)
        let msgMain = link.presenter.activeSpec?.textContainers.first(where: { $0.name == "main" })
        XCTAssertTrue(msgMain?.content.contains("Alex: Hello") == true)
        XCTAssertFalse(msgMain?.content.contains("MESSAGES · Alex") ?? true)
        XCTAssertEqual(G2FirmwareText.formatHint("swipe: scroll · tap: reply · left x2: back"), "tap: reply · swipe: scroll · 2x tap: back")
    }

    /// Hostile-SDK failure-mode regression guard in XCTest:
    /// - Failed `rebuildPage` purges queued images & blocks late-enqueued images for that failed epoch
    /// - Stale Epoch 1 `updateImage` completion never poisons Epoch 2's hash cache (blank left panel bug)
    /// - Overview return + `hud.rebuild` emits 1 `rebuildPage` + <=4 images (no 8-image storm)
    /// - The mic is the overview's only picture
    /// - Tapping JOAT away (`click` or `doubleClick`) notifies `Brain`, retires `conversationId`, cancels `ask(...)` follow-up
    /// - Unprompted `longPress` in Always On, stray `hud.text`, and bystander `speakerRole='other'` weak wakes never open JOAT
    func testEnterpriseFailureModesAndNegativeControls() async {
        // 1. Scheduler epoch-poisoning & failed-rebuild orphan-image guards
        var recorded: [(name: String, params: [String: Any])] = []
        var failNextRebuild = false
        var heldImageDone: (() -> Void)?
        let sched = G2CommandScheduler()
        sched.executor = { name, params, done in
            recorded.append((name, params))
            if name == "rebuildPage", failNextRebuild {
                failNextRebuild = false
                done(.failure(.deviceRejected))
                return
            }
            if name == "updateImage", (params["containerId"] as? Int) == 20, heldImageDone == nil {
                heldImageDone = { done(.success(["ok": true])) }
                return
            }
            done(.success(["ok": true]))
        }
        sched.setReady(true)

        let page1: [String: Any] = [
            "widgetId": 1,
            "textObjects": [["containerId": 1, "containerName": "body", "x": 0, "y": 0, "width": 100, "height": 50, "content": "A"]],
            "imageObjects": [["containerId": 20, "containerName": "home-bot", "x": 18, "y": 116, "width": 120, "height": 134]],
        ]
        let bmp = Data(repeating: 0x5A, count: 512)
        sched.enqueuePage(name: "createPage", parameters: page1)
        sched.enqueueImageUpdate(containerId: 20, containerName: "home-bot", bmp4Data: bmp)
        XCTAssertNotNil(heldImageDone, "Precondition: Epoch 1 home-bot must be held in-flight")

        let beforeEpoch2 = recorded.count
        var page2 = page1
        page2.removeValue(forKey: "widgetId")
        sched.enqueuePage(name: "rebuildPage", parameters: page2)
        sched.enqueueImageUpdate(containerId: 20, containerName: "home-bot", bmp4Data: bmp)
        heldImageDone?()
        heldImageDone = nil
        try? await Task.sleep(nanoseconds: 120_000_000)
        let epoch2Imgs = recorded[beforeEpoch2...].filter { $0.name == "updateImage" && ($0.params["containerId"] as? Int) == 20 }
        XCTAssertEqual(epoch2Imgs.count, 1, "Late Epoch 1 image completion must not prevent Epoch 2 home-bot upload")

        // Failed rebuildPage must block subsequent enqueued images on the same failed epoch
        failNextRebuild = true
        let beforeFail = recorded.count
        sched.enqueuePage(name: "rebuildPage", parameters: page2)
        sched.enqueueImageUpdate(containerId: 19, containerName: "home-top", bmp4Data: Data(repeating: 0x22, count: 256))
        try? await Task.sleep(nanoseconds: 100_000_000)
        let orphaned = recorded[beforeFail...].filter { $0.name == "updateImage" }
        XCTAssertTrue(orphaned.isEmpty, "Failed rebuildPage must purge & block orphaned updateImage uploads")

        // 2. Live EnterpriseGlassesLink + Brain end-to-end JOAT dismiss, unprompted guard, & left-panel priority
        let tmpDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("joat-xc-fm-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmpDir) }
        let sig64 = Data(repeating: 0x55, count: 64).base64EncodedString()
        let lic = "{\"format\":\"enterprise-sdk-license-v1\",\"app_id\":\"com.joat.brain\",\"licenses\":[{\"sn\":\"G2SN0012345678\",\"signature\":\"\(sig64)\"}]}".data(using: .utf8)!
        let store = EnterpriseLicenseStore(documentsDirectory: tmpDir, bundle: .main)
        _ = try? store.saveImportedLicense(jsonData: lic)
        let prevMic = JOATSettings.shared.mic.mode
        JOATSettings.shared.mic.mode = .glasses
        defer {
            JOATSettings.shared.mic.mode = prevMic
        }

        let mockSDK = MockXCTestG2SDK()
        let session = EnterpriseG2SessionManager(
            licenseStore: store, settings: .shared,
            sdkFactory: { _, _, _, onEv, onBiz, onHub, onOta in
                mockSDK.onEvent = onEv
                mockSDK.onBusinessEvent = onBiz
                mockSDK.onEvenHubEvent = onHub
                mockSDK.onOtaEvent = onOta
                return mockSDK
            }
        )
        session.bootIfPossible()
        let link = EnterpriseGlassesLink(session: session)
        let brain = Brain(stt: Transcriber(), shadow: nil, voice: Voice(), enterprise: link)
        brain.macMessages.stop() // A simulator paired with a Mac would show its real new texts.

        let leftID = UUID(), rightID = UUID()
        for (side, ep): (EnterpriseTempleSide?, UUID?) in [(.left, leftID), (.right, rightID), (nil, nil)] {
            mockSDK.onEvent?(EnterpriseConnectionEvent(
                namespace: EnterpriseG2SessionManager.namespace, serialNumber: "G2SN0012345678",
                side: side, endpointID: ep, sessionGeneration: 1, attemptGeneration: 1, phase: .ready, failure: nil
            ))
        }
        try? await Task.sleep(nanoseconds: 250_000_000)

        for _ in 0..<100 where mockSDK.sentCommands.filter({ $0.name == "updateImage" }).count < 1 {
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
        let bootImgs = mockSDK.sentCommands.filter { $0.name == "updateImage" }
        let bootNames = bootImgs.compactMap { $0.parameters["containerName"] as? String }
        XCTAssertEqual(bootNames, ["hdr-right"], "The mic is the only picture on the overview")
        let bootTexts = mockSDK.sentCommands.first { $0.name == "createPage" }?.parameters["textObjects"] as? [[String: Any]]
        let liveFields = Set(bootTexts?.compactMap { $0["containerName"] as? String } ?? [])
        XCTAssertTrue(liveFields.isSuperset(of: ["time", "info", "pane", "hint"]))
        XCTAssertEqual(mockSDK.imagesWhileStreaming, 0, "Always-On mic must not stream while Home pictures upload")

        mockSDK.openPage()
        var hb: UInt32 = 1
        func hub(_ ev: String) {
            hb += 1
            mockSDK.onEvenHubEvent?(EnterpriseHubEvent(
                namespace: EnterpriseG2SessionManager.namespace, serialNumber: "G2SN0012345678",
                endpointID: leftID, side: "left", sessionGeneration: 1, attemptGeneration: 1,
                operation: 1, phase: "input", event: ev, failure: nil, heartbeatCount: hb, details: ["pageSessionId": 1]
            ))
        }

        // Overview return + hud.rebuild = 1 rebuildPage, <=4 images
        link.send(["kind": "hud.list", "title": "MESSAGES", "requestId": "m-xc", "items": ["Alex: Hi"], "hint": "2x tap: home"])
        try? await Task.sleep(nanoseconds: 250_000_000)
        let backIdx = mockSDK.sentCommands.count
        hub("doubleClick")
        try? await Task.sleep(nanoseconds: 20_000_000)
        link.send(["kind": "hud.rebuild", "layout": "default"])
        try? await Task.sleep(nanoseconds: 350_000_000)
        let backSlice = Array(mockSDK.sentCommands[backIdx...])
        XCTAssertEqual(backSlice.filter { $0.name == "rebuildPage" }.count, 1, "Back + hud.rebuild must emit exactly 1 rebuildPage")
        XCTAssertLessThanOrEqual(backSlice.filter { $0.name == "updateImage" }.count, 4, "Back + hud.rebuild must emit <= 4 updateImage uploads")

        // Unprompted guards: longPress in Always On, stray hud.text, bystander 'other' weak wake
        hub("longPress")
        brain.handle(.final("Please pass the water bottle", latencyMs: 50))
        hub("longPressRelease")
        link.send(["kind": "hud.text", "containerId": 1, "text": "tap touchpad to confirm"])
        let pcm = Data(repeating: 0x01, count: 640)
        XCTAssertFalse(link.presenter.activeSpec?.textContainers.contains { $0.name == "conversation" } == true)
        // Until the first wearer sample the decoder can classify everyone as
        // other. Establish recognition, then let the 1.6s speech window expire.
        session.onAudioPCM?(Data(repeating: 0x11, count: 640), "self", 0)
        XCTAssertEqual(link.dominantSpeakerRole().role, "self", "Drain asynchronous audio ingest before inspecting recognition")
        XCTAssertTrue(link.hasRecognisedWearerSinceMicOpened)
        try? await Task.sleep(nanoseconds: 1_900_000_000)
        for _ in 0..<3 { session.onAudioPCM?(pcm, "other", 120) }
        XCTAssertEqual(link.dominantSpeakerRole().role, "other")
        brain.handle(.final("Joke.", latencyMs: 80))
        try? await Task.sleep(nanoseconds: 120_000_000)
        XCTAssertFalse(link.presenter.activeSpec?.textContainers.contains(where: { $0.name == "conversation" }) == true,
                       "longPress in Always On, stray hud.text, and bystander 'Joke.' must never pop JOAT unprompted")

        // Wearer wake -> single-tap dismiss notifies Brain & retires conversationId & clears ask(...) follow-up
        for _ in 0..<4 { session.onAudioPCM?(pcm, "self", 0) }
        brain.handle(.final("JOAT, what time is it?", latencyMs: 60))
        try? await Task.sleep(nanoseconds: 120_000_000)
        let cid1 = brain.currentConversationId
        XCTAssertTrue(link.presenter.activeSpec?.textContainers.contains(where: { $0.name == "conversation" }) == true)
        hub("click")
        try? await Task.sleep(nanoseconds: 120_000_000)
        XCTAssertFalse(link.presenter.activeSpec?.textContainers.contains(where: { $0.name == "conversation" }) == true)
        XCTAssertNotEqual(brain.currentConversationId, cid1, "Single tap dismiss must notify Brain to rotate conversationId")

        var leakedFollowUp = false
        brain.reminders.askFollowUp?("When?", { _ in leakedFollowUp = true })
        try? await Task.sleep(nanoseconds: 80_000_000)
        hub("doubleClick")
        try? await Task.sleep(nanoseconds: 80_000_000)
        brain.handle(.final("Pass the salt please", latencyMs: 60))
        try? await Task.sleep(nanoseconds: 80_000_000)
        XCTAssertFalse(leakedFollowUp, "Dismissing JOAT must cancel active Brain ask(...) follow-up")
    }

    /// Navigation picture steps, plain picture bytes in compressMode 0, and a retry after a failed upload.
    func testPictureBytesAndNavMapQuantization() async {
        let baseLat = 37.77490, baseLon = -122.41940
        let degM = 1.0 / 111_111.0
        let geom: [(lat: Double, lon: Double)] = [
            (baseLat, baseLon),
            (baseLat + 180.0 * degM, baseLon),
            (baseLat + 180.0 * degM, baseLon + 120.0 * degM),
        ]
        let (_, navMap) = G2HudRasterizer.shared.renderNavigationTiles(
            maneuver: "turn_right", mode: "walking", geometry: geom,
            position: (baseLat, baseLon), heading: 0, speedMps: 1.2, progressM: 0,
            maneuverAlongM: 180, maneuverLabel: "Market St"
        )

        // 3. Nav-map quantization: negative control (`quantize: false` differs) vs production (`quantize: true` identical sub-quantum, differs past 12m)
        let (_, unq1) = G2HudRasterizer.shared.renderNavigationTiles(
            maneuver: "turn_right", mode: "walking", geometry: geom,
            position: (baseLat + 1.0 * degM, baseLon), heading: 1.0, speedMps: 1.2, progressM: 1.0,
            maneuverAlongM: 180, maneuverLabel: "Market St", quantize: false
        )
        let (_, unq2) = G2HudRasterizer.shared.renderNavigationTiles(
            maneuver: "turn_right", mode: "walking", geometry: geom,
            position: (baseLat + 4.0 * degM, baseLon), heading: 3.0, speedMps: 1.2, progressM: 4.0,
            maneuverAlongM: 180, maneuverLabel: "Market St", quantize: false
        )
        XCTAssertNotEqual(unq1, unq2, "Negative control: unquantized nav-map changes on 3m jitter")

        let (_, q1) = G2HudRasterizer.shared.renderNavigationTiles(
            maneuver: "turn_right", mode: "walking", geometry: geom,
            position: (baseLat + 1.0 * degM, baseLon), heading: 1.0, speedMps: 1.2, progressM: 1.0,
            maneuverAlongM: 180, maneuverLabel: "Market St"
        )
        let (_, q2) = G2HudRasterizer.shared.renderNavigationTiles(
            maneuver: "turn_right", mode: "walking", geometry: geom,
            position: (baseLat + 4.0 * degM, baseLon), heading: 3.0, speedMps: 1.2, progressM: 4.0,
            maneuverAlongM: 180, maneuverLabel: "Market St"
        )
        let (_, qMoved) = G2HudRasterizer.shared.renderNavigationTiles(
            maneuver: "turn_right", mode: "walking", geometry: geom,
            position: (baseLat + 18.0 * degM, baseLon), heading: 2.0, speedMps: 1.2, progressM: 18.0,
            maneuverAlongM: 180, maneuverLabel: "Market St"
        )
        XCTAssertEqual(q1, q2, "Sub-quantum walking fixes (1m..4m, <5° jitter) must emit bit-identical nav-map BMP4")
        XCTAssertNotEqual(q1, qMoved, "Crossing 12m walking quantum must update nav-map schematic pixels")

        // Pictures go out as they are, and a failed one is sent again.
        let sched = G2CommandScheduler()
        var sent: [(name: String, params: [String: Any])] = []
        var failFirstRawOnce = false
        sched.executor = { name, params, done in
            sent.append((name, params))
            if name == "updateImage", failFirstRawOnce {
                failFirstRawOnce = false
                done(.failure(.transportFailed))
                return
            }
            done(.success(["command": name]))
        }
        sched.setReady(true)
        let presenter = GlassWorkspacePresenter(scheduler: sched)
        let page = G2PageSpec(
            textContainers: [G2TextContainerSpec(id: 1, name: "main", x: 0, y: 0, width: 100, height: 40, content: "Nav", isEventCapture: true)],
            imageContainers: [G2ImageContainerSpec(id: 20, name: "nav-map", x: 296, y: 56, width: 264, height: 144, bmp4Data: navMap)]
        )
        presenter.present(page)
        try? await Task.sleep(nanoseconds: 80_000_000)
        let imgs1 = sent.filter { $0.name == "updateImage" }
        XCTAssertEqual(imgs1.count, 1)
        XCTAssertEqual(imgs1.first?.params["compressMode"] as? Int, 0)
        XCTAssertEqual(imgs1.first?.params["data"] as? Data, navMap)

        // Failed upload must clear presenter's optimistic lastImageById cache so next present retries!
        failFirstRawOnce = true
        let beforeRetry = sent.count
        var page2 = page
        page2.imageContainers[0].bmp4Data = qMoved
        presenter.present(page2)
        try? await Task.sleep(nanoseconds: 50_000_000)
        page2.textContainers[0].content = "Nav 18m"
        presenter.present(page2)
        try? await Task.sleep(nanoseconds: 50_000_000)
        let retryImgs = sent[beforeRetry...].filter { $0.name == "updateImage" }
        XCTAssertEqual(retryImgs.count, 2, "Failed updateImage must NOT be cached optimistically; next render must retry")
    }

    @MainActor
    func testEnterpriseColdBootBluetoothClockSyncZeroAudioChurnAndOtaInspector() async throws {
        let suite = "joat.test.sdkcompliance.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let settings = JOATSettings(defaults: defaults)

        let tmpDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("joat_sdk_\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmpDir) }
        let store = EnterpriseLicenseStore(documentsDirectory: tmpDir, bundle: .main)
        let sig64 = Data(repeating: 0xAB, count: 64).base64EncodedString()
        let lic = """
        {"format":"enterprise-sdk-license-v1","app_id":"com.joat.brain","licenses":[{"sn":"G2SN0012345678","signature":"\(sig64)"}]}
        """.data(using: .utf8)!
        _ = try store.saveImportedLicense(jsonData: lic)
        settings.enterprise.upsertSavedPair(SavedG2EndpointRecord(
            serialNumber: "G2SN0012345678",
            leftUUID: UUID().uuidString,
            rightUUID: UUID().uuidString,
            lastConnectedAt: Date()
        ))

        // A saved plugin choice from older builds is erased on launch
        let legacySuite = "joat.test.legacy.migrate.\(UUID().uuidString)"
        let legacyDefaults = UserDefaults(suiteName: legacySuite)!
        defer { legacyDefaults.removePersistentDomain(forName: legacySuite) }
        let retiredKeys = JOATSettings.EnterpriseGlassesSettings.retiredTransportKeys
        retiredKeys.forEach { legacyDefaults.set("even_hub", forKey: $0) }
        _ = JOATSettings(defaults: legacyDefaults)
        XCTAssertTrue(retiredKeys.allSatisfy { legacyDefaults.object(forKey: $0) == nil }, "A saved plugin choice must be erased on launch")

        let mock = MockXCTestG2SDK()
        var connectCount = 0
        var syncWhileActive = false
        var isForeground = false
        let session = EnterpriseG2SessionManager(
            licenseStore: store,
            settings: settings,
            sdkFactory: { _, _, _, onEv, onBiz, onHub, onOta in
                mock.onEvent = onEv
                mock.onBusinessEvent = onBiz
                mock.onEvenHubEvent = onHub
                mock.onOtaEvent = onOta
                return mock
            },
            initialBluetoothState: .unknown,
            foregroundActiveProvider: { isForeground }
        )
        // Cold launch while bluetoothState == .unknown must NOT emit bluetoothUnavailable / .failed!
        session.bootIfPossible()
        XCTAssertNotEqual(session.overallPhase, EnterpriseConnectionPhase.failed)
        XCTAssertEqual(mock.connectedSerials.count, 0, "Must defer saved-pair connect until Bluetooth is .poweredOn")
        // Bluetooth powers on while app is still background/inactive -> MUST stay deferred (no waitingForForeground storm)
        session.notifyBluetoothState(.poweredOn)
        XCTAssertEqual(mock.connectedSerials.count, 0, "Must defer saved-pair connect while app is not foreground .active")
        // App becomes foreground .active -> deferred saved-pair auto-connect fires immediately!
        isForeground = true
        session.handleAppDidBecomeActive()
        connectCount = mock.connectedSerials.count
        XCTAssertEqual(connectCount, 1, "Must connect saved pair automatically once Bluetooth is .poweredOn and app is foreground .active")

        // Mark pair ready & verify 50 audioEvent frames cause <= 2 SwiftUI objectWillChange notifications (not 150!)
        for (side, ep): (EnterpriseTempleSide?, UUID?) in [(.left, UUID()), (.right, UUID()), (nil, nil)] {
            mock.onEvent?(EnterpriseConnectionEvent(
                namespace: EnterpriseG2SessionManager.namespace, serialNumber: "G2SN0012345678",
                side: side, endpointID: ep, sessionGeneration: 1, attemptGeneration: 1, phase: .ready, failure: nil
            ))
        }
        session.scheduler.enqueuePage(name: "createPage", parameters: [:])
        mock.openPage()
        var frames = 0
        session.onAudioPCM = { _, _, _ in frames += 1 }
        var publishCount = 0
        let cancellable = session.objectWillChange.sink { (_: Void) in publishCount += 1 }
        defer { cancellable.cancel() }
        let pcm = Data(repeating: 0x04, count: 3200)
        let audioEndpoint = UUID()
        for i in 0..<50 {
            mock.onEvenHubEvent?(EnterpriseHubEvent(
                namespace: EnterpriseG2SessionManager.namespace, serialNumber: "G2SN0012345678",
                endpointID: audioEndpoint, side: "right", sessionGeneration: 1, attemptGeneration: 1,
                operation: 1, phase: "input", event: "audioEvent",
                failure: nil, heartbeatCount: 1,
                details: ["pageSessionId": 1, "audioPcm": pcm, "speakerRole": "self", "direction": (i % 5) - 2]
            ))
        }
        XCTAssertEqual(frames, 50)
        XCTAssertLessThanOrEqual(publishCount, 2, "50 audio frames must not trigger 50-150 SwiftUI objectWillChange storms")

        // Verify syncClockNow restores workspace via onRestoreWorkspace instead of resetting via onPairReady
        var restored = false
        var resetToHome = false
        session.onRestoreWorkspace = { restored = true }
        session.onPairReady = { _ in resetToHome = true }
        let syncExp = expectation(description: "syncClockNow")
        session.syncClockNow { result in
            if case .failure = result { syncWhileActive = true }
            syncExp.fulfill()
        }
        await fulfillment(of: [syncExp], timeout: 2.0)
        XCTAssertFalse(syncWhileActive)
        XCTAssertTrue(restored)
        XCTAssertFalse(resetToHome)
        XCTAssertNotNil(session.lastClockSyncAt)

        // Verify .evenota package inspector extracts s200_ version and rejects non-OTA files
        var validOta = Data(repeating: 0, count: 64 + 16 + 16 + 128 + 9)
        validOta.replaceSubrange(0..<8, with: "EVENOTA\0".utf8)
        validOta[8] = 1
        validOta.replaceSubrange(48..<(48 + "s200_2.5.1".utf8.count), with: "s200_2.5.1".utf8)
        validOta.replaceSubrange(80..<88, with: "evenota\0".utf8)
        validOta[64] = 1
        validOta[68] = 96
        validOta[72] = 137
        validOta[104] = 9
        // Known CRC of the nine fixture bytes, MSB-first Castagnoli starting at zero.
        for offset in [76, 108] {
            validOta.replaceSubrange(offset..<(offset + 4), with: [UInt8(0xc8), 0xa8, 0x52, 0xc0])
        }
        validOta.replaceSubrange(116..<120, with: "EVEN".utf8)
        validOta.replaceSubrange(224..<233, with: "123456789".utf8)
        let meta = try G2OtaPackageInspector.inspect(validOta)
        XCTAssertEqual(meta.targetVersion, "2.5.1")
        XCTAssertEqual(meta.componentCount, 1)
        validOta[232] ^= 1
        XCTAssertThrowsError(try G2OtaPackageInspector.inspect(validOta))
        XCTAssertThrowsError(try G2OtaPackageInspector.inspect(Data("random".utf8)))
    }

    func testContextualMenuPositionOmissionAndQuickNotesCreateAndSavedActionsEndToEnd() async throws {
        let tmpDir = FileManager.default.temporaryDirectory.appendingPathComponent("joat_qn_menu_xt_\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmpDir) }

        let suiteName = "joat.test.qn.menu.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let settings = JOATSettings(defaults: defaults)
        let store = EnterpriseLicenseStore(documentsDirectory: tmpDir, bundle: .main)
        let sig64 = Data(repeating: 0xAB, count: 64).base64EncodedString()
        let lic = """
        {"format":"enterprise-sdk-license-v1","app_id":"com.joat.brain","licenses":[{"sn":"G2SN0012345678","signature":"\(sig64)"}]}
        """.data(using: .utf8)!
        _ = try store.saveImportedLicense(jsonData: lic)

        let mock = MockXCTestG2SDK()
        let session = EnterpriseG2SessionManager(
            licenseStore: store,
            settings: settings,
            sdkFactory: { _, _, _, onEv, onBiz, onHub, onOta in
                mock.onEvent = onEv
                mock.onBusinessEvent = onBiz
                mock.onEvenHubEvent = onHub
                mock.onOtaEvent = onOta
                return mock
            },
            initialBluetoothState: .poweredOn,
            foregroundActiveProvider: { true }
        )
        session.bootIfPossible()
        let link = EnterpriseGlassesLink(session: session)
        let hud = Hud(link: link)
        let panels = PanelPublisher(link: link)
        let confirm = ConfirmGate(link: link)
        let reminders = Reminders(link: link, hud: hud, confirm: confirm)
        let cards = Cards(link: link, defaults: defaults)
        let qn = QuickNotes(link: link, hud: hud, directory: tmpDir)
        let prep = Prep(directory: tmpDir, aiEnabled: false)
        _ = prep.create(title: "Design Review Prep")
        qn.prep = prep
        let capMenu = CapabilityMenu(link: link, panels: panels, reminders: reminders, cards: cards, quickNotes: qn)
        qn.menu = capMenu
        link.onUplink = { kind, obj, _ in
            capMenu.handle(kind: kind, message: obj)
        }
        _ = qn.savePage(id: nil, typed: "Existing board note transcript.", inkChanged: false, quiet: true)

        for (side, ep): (EnterpriseTempleSide?, UUID?) in [(.left, UUID()), (.right, UUID()), (nil, nil)] {
            mock.onEvent?(EnterpriseConnectionEvent(
                namespace: EnterpriseG2SessionManager.namespace, serialNumber: "G2SN0012345678",
                side: side, endpointID: ep, sessionGeneration: 1, attemptGeneration: 1, phase: .ready, failure: nil
            ))
        }
        try await Task.sleep(nanoseconds: 120_000_000)

        func latestPage() -> [String: Any]? {
            mock.sentCommands.reversed().first { $0.name == "createPage" || $0.name == "rebuildPage" }?.parameters
        }
        func latestMenuItems() -> [[String: Any]] {
            (latestPage()?["menu"] as? [String: Any])?["items"] as? [[String: Any]] ?? []
        }
        func latestListItems() -> [String] {
            let lists = latestPage()?["listObjects"] as? [[String: Any]] ?? []
            return (lists.first?["itemContainer"] as? [String: Any])?["itemNames"] as? [String] ?? []
        }
        func send(_ ev: String, _ details: [String: Any] = [:]) {
            mock.onEvenHubEvent?(EnterpriseHubEvent(
                namespace: EnterpriseG2SessionManager.namespace, serialNumber: "G2SN0012345678",
                endpointID: UUID(), side: "left", sessionGeneration: 1, attemptGeneration: 1,
                operation: 1, phase: "input", event: ev, failure: nil, heartbeatCount: 1,
                details: details.merging(["pageSessionId": UInt32(1)]) { existing, _ in existing }
            ))
        }

        mock.openPage()
        // 1. Home contextual menu MUST lead with "Messages" and omit `position` on ALL items.
        let homeMenu = latestMenuItems()
        XCTAssertEqual(homeMenu.first?["itemName"] as? String, "Messages")
        XCTAssertFalse(homeMenu.contains { $0["position"] != nil }, "Menu items must omit position so G2 firmware never drops item 0")

        // 2. Open QuickNotes -> tap "+ Create new note" -> tap "Skip & start" -> starts NEW QuickNote!
        let qnMenuId = try XCTUnwrap(homeMenu.first { ($0["itemName"] as? String) == "QuickNotes" }?["itemId"] as? Int)
        send("menuItemClick", ["itemId": qnMenuId])
        for _ in 0..<100 where latestListItems().isEmpty {
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTAssertEqual(latestListItems().first, "+ Create new note")
        XCTAssertEqual(latestListItems().count, 2)

        send("click", ["selectedItemIndex": 0, "containerName": "list"])
        try await Task.sleep(nanoseconds: 80_000_000)
        XCTAssertEqual(latestListItems().last, "Skip & start")

        send("click", ["selectedItemIndex": 1, "containerName": "list"])
        try await Task.sleep(nanoseconds: 80_000_000)
        XCTAssertTrue(qn.active, "Tapping Skip & start on QUICKNOTES · PREP NOTE must start a new QuickNote")
        let liveMenu = latestMenuItems()
        XCTAssertEqual(liveMenu.first?["itemName"] as? String, "Undo last input")
        XCTAssertFalse(liveMenu.contains { $0["position"] != nil })

        // Discard live note back to list
        send("doubleClick", ["containerName": "main"])
        try await Task.sleep(nanoseconds: 80_000_000)
        if let discardIdx = latestListItems().firstIndex(of: "Discard") {
            send("click", ["selectedItemIndex": discardIdx, "containerName": "list"])
            try await Task.sleep(nanoseconds: 80_000_000)
        }
        XCTAssertFalse(qn.active)

        // 3. Open existing saved Voice Note -> menu leads with "Add to note" + includes "Messages", and 2x tap Back returns to list!
        send("click", ["selectedItemIndex": 1, "containerName": "list"])
        try await Task.sleep(nanoseconds: 80_000_000)
        let savedMenu = latestMenuItems()
        XCTAssertEqual(savedMenu.first?["itemName"] as? String, "Add to note")
        XCTAssertTrue(savedMenu.contains { ($0["itemName"] as? String) == "Messages" })
        XCTAssertFalse(savedMenu.contains { $0["position"] != nil })

        send("doubleClick", ["containerName": "main"])
        try await Task.sleep(nanoseconds: 80_000_000)
        XCTAssertEqual(latestListItems().first, "+ Create new note", "2x tap Back from saved voice note must return to QuickNotes list")
    }

    func testOverview24NotificationTapsAndDualTempleVerification() async throws {
        let tmpDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("joat-xc-24notif-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmpDir) }

        let suiteName = "com.joat.test.24notif.\(UUID().uuidString)"
        let testDefaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { testDefaults.removePersistentDomain(forName: suiteName) }
        let isolatedSettings = JOATSettings(defaults: testDefaults)
        isolatedSettings.enterprise.autoSyncTimeOnConnect = false

        let sig64 = Data(repeating: 0xCD, count: 64).base64EncodedString()
        let sn = "G2SN0012345678"
        let lic = """
        {"format":"enterprise-sdk-license-v1","app_id":"com.joat.brain","licenses":[{"sn":"\(sn)","signature":"\(sig64)"}]}
        """.data(using: .utf8)!
        let store = EnterpriseLicenseStore(documentsDirectory: tmpDir, bundle: .main)
        _ = try store.saveImportedLicense(jsonData: lic)

        let savedLeft = UUID()
        let savedRight = UUID()
        isolatedSettings.enterprise.upsertSavedPair(SavedG2EndpointRecord(
            serialNumber: sn,
            leftUUID: savedLeft.uuidString,
            rightUUID: savedRight.uuidString,
            lastConnectedAt: Date()
        ))

        let mockSDK = MockXCTestG2SDK()
        let session = EnterpriseG2SessionManager(
            licenseStore: store,
            settings: isolatedSettings,
            sdkFactory: { _, _, _, onEv, onBiz, onHub, onOta in
                mockSDK.onEvent = onEv
                mockSDK.onBusinessEvent = onBiz
                mockSDK.onEvenHubEvent = onHub
                mockSDK.onOtaEvent = onOta
                return mockSDK
            },
            initialBluetoothState: .poweredOn
        )
        session.bootIfPossible()
        let link = EnterpriseGlassesLink(session: session)
        let fixedClock = Date(timeIntervalSince1970: 1_798_000_000)
        link.clockNowProviderForTesting = { fixedClock }
        let cards = Cards(link: link, defaults: testDefaults)
        link.onUplink = { kind, obj, _ in
            if cards.uplinkKinds.contains(kind) {
                cards.handle(kind: kind, message: obj)
            }
        }

        // Saved pair endpoints populate candidate Left & Right indicators even before any scan advertisement.
        let savedCandidate = try XCTUnwrap(session.candidates.first { $0.serialNumber == sn })
        XCTAssertEqual(savedCandidate.leftEndpoint, savedLeft)
        XCTAssertEqual(savedCandidate.rightEndpoint, savedRight)
        XCTAssertTrue(savedCandidate.hasBothSides)

        // 2. Even's guide: "A temple's READY is insufficient; nil side is whole-pair READY."
        mockSDK.onEvent?(EnterpriseConnectionEvent(
            namespace: EnterpriseG2SessionManager.namespace, serialNumber: sn,
            side: .left, endpointID: savedLeft, sessionGeneration: 1, attemptGeneration: 1, phase: .ready, failure: nil
        ))
        XCTAssertFalse(session.hasAuthenticatedPair, "Left temple alone must never signal pair authentication")
        XCTAssertFalse(session.isReady, "Left temple alone must never signal pair readiness")

        mockSDK.onEvent?(EnterpriseConnectionEvent(
            namespace: EnterpriseG2SessionManager.namespace, serialNumber: sn,
            side: .right, endpointID: savedRight, sessionGeneration: 1, attemptGeneration: 1, phase: .failed, failure: "connectionFailed"
        ))
        mockSDK.onEvent?(EnterpriseConnectionEvent(
            namespace: EnterpriseG2SessionManager.namespace, serialNumber: sn,
            side: nil, endpointID: nil, sessionGeneration: 1, attemptGeneration: 1, phase: .disconnected, failure: nil
        ))
        XCTAssertFalse(session.isReady, "A failed temple ends the attempt; the pair never became ready")

        // Now connect BOTH Left and Right temples equally on generation 2:
        for (side, ep): (EnterpriseTempleSide?, UUID?) in [(.left, savedLeft), (.right, savedRight), (nil, nil)] {
            mockSDK.onEvent?(EnterpriseConnectionEvent(
                namespace: EnterpriseG2SessionManager.namespace, serialNumber: sn,
                side: side, endpointID: ep, sessionGeneration: 2, attemptGeneration: 1, phase: .ready, failure: nil
            ))
        }
        try await Task.sleep(nanoseconds: 120_000_000)
        XCTAssertTrue(session.hasAuthenticatedPair)
        XCTAssertTrue(session.isReady)

        // The mic is the only picture on the overview.
        XCTAssertEqual(mockSDK.sentCommands.filter { $0.name == "createPage" }.count, 1)
        for _ in 0..<200 where session.scheduler.hasPendingWork { try await Task.sleep(nanoseconds: 10_000_000) }
        let activeHome = try XCTUnwrap(link.presenter.activeSpec)
        XCTAssertEqual(Set(activeHome.imageContainers.map(\.name)), ["hdr-right"])
        XCTAssertEqual(Set(mockSDK.sentCommands.filter { $0.name == "updateImage" }.compactMap { $0.parameters["containerName"] as? String }),
                       ["hdr-right"])

        mockSDK.openPage(generation: 2)
        // Verify display error copy uses "G2 display (...)" rather than misleading "EvenHub ..."
        mockSDK.onEvenHubEvent?(EnterpriseHubEvent(
            namespace: EnterpriseG2SessionManager.namespace, serialNumber: sn,
            endpointID: savedLeft, side: "left", sessionGeneration: 2, attemptGeneration: 1,
            operation: 1, phase: "failed", event: nil, failure: "transportRejected", heartbeatCount: 0, details: ["pageSessionId": 1]
        ))
        XCTAssertTrue(session.lastError?.hasPrefix("G2 display ") == true, "Expected 'G2 display ...' label, got: \(session.lastError ?? "nil")")
        XCTAssertFalse(session.lastError?.contains("EvenHub") == true)
        // Wait for recovery createPage so page is active again
        try await Task.sleep(nanoseconds: 1_050_000_000)
        mockSDK.openPage(2, generation: 2)
        mockSDK.onEvenHubEvent?(EnterpriseHubEvent(
            namespace: EnterpriseG2SessionManager.namespace, serialNumber: sn,
            endpointID: savedLeft, side: "left", sessionGeneration: 2, attemptGeneration: 1,
            operation: 2, phase: "active", event: nil, failure: nil, heartbeatCount: 1, details: ["pageSessionId": 2]
        ))
        XCTAssertNil(session.lastError)

        testDefaults.set(true, forKey: GlassAlerts.sourceKey("Messages"))
        // 3. Seed 24 unread notifications (varying 1-line to 6-line lengths!) and return to Overview
        for i in 1...24 {
            let variableBody = String(repeating: "Message payload word \(i) ", count: (i % 5) + 1)
            cards.post(
                source: "Sender\(i)",
                channel: "Messages",
                summary: variableBody,
                body: variableBody,
                originId: "origin-24-\(i)"
            )
        }
        // Hide the transient arrival popup (without acknowledging any of the 24 unread cards)
        // so Overview is visible with 24 unread notifications ready to browse:
        mockSDK.onEvenHubEvent?(EnterpriseHubEvent(
            namespace: EnterpriseG2SessionManager.namespace, serialNumber: sn,
            endpointID: savedLeft, side: "left", sessionGeneration: 2, attemptGeneration: 1,
            operation: 2, phase: "input", event: "scrollDown", failure: nil, heartbeatCount: 9, details: ["pageSessionId": 2]
        ))
        try await Task.sleep(nanoseconds: 80_000_000)
        XCTAssertEqual(cards.active.count, 24)

        var hb: UInt32 = 10
        func tapOnGlasses() {
            hb += 1
            mockSDK.onEvenHubEvent?(EnterpriseHubEvent(
                namespace: EnterpriseG2SessionManager.namespace, serialNumber: sn,
                endpointID: savedLeft, side: "left", sessionGeneration: 2, attemptGeneration: 1,
                operation: 2, phase: "input", event: "click", failure: nil, heartbeatCount: hb, details: ["pageSessionId": 2]
            ))
        }

        // Tap #0 on the overview opens browsing card 1/24 (1 rebuildPage to NotificationCard)
        for _ in 0..<200 where session.scheduler.hasPendingWork { try await Task.sleep(nanoseconds: 10_000_000) }
        let beforeOpenIdx = mockSDK.sentCommands.count
        tapOnGlasses()
        try await Task.sleep(nanoseconds: 60_000_000)
        let openSlice = Array(mockSDK.sentCommands[beforeOpenIdx...])
        XCTAssertEqual(openSlice.filter { $0.name == "rebuildPage" }.count, 1, "Opening notification browser mounts NotificationCard once")
        for _ in 0..<200 where session.scheduler.hasPendingWork { try await Task.sleep(nanoseconds: 10_000_000) }

        // Taps #1..#23 step through cards 2/24 -> 24/24: ZERO Overview rebuilds, ZERO rebuildPage churn, ZERO updateImage uploads!
        let beforeStepIdx = mockSDK.sentCommands.count
        for expectedRemaining in stride(from: 23, through: 1, by: -1) {
            tapOnGlasses()
            try await Task.sleep(nanoseconds: 15_000_000)
            XCTAssertEqual(cards.active.count, expectedRemaining)
        }
        try await Task.sleep(nanoseconds: 80_000_000)
        let stepSlice = Array(mockSDK.sentCommands[beforeStepIdx...])
        XCTAssertEqual(stepSlice.filter { $0.name == "rebuildPage" || $0.name == "createPage" }.count, 0,
                       "Stepping across 23 notifications must emit ZERO rebuildPage/createPage commands (got \(stepSlice.map(\.name)))")
        XCTAssertEqual(stepSlice.filter { $0.name == "updateImage" }.count, 0,
                       "Stepping across 23 notifications must emit ZERO updateImage commands")
        XCTAssertGreaterThanOrEqual(stepSlice.filter { $0.name == "updateText" }.count, 23,
                                    "Each notification tap must advance card text via fast updateText")

        // Final Tap #24 dismisses 24/24 and restores Overview ONCE with 0 images!
        let beforeFinalTapIdx = mockSDK.sentCommands.count
        tapOnGlasses()
        try await Task.sleep(nanoseconds: 80_000_000)
        XCTAssertEqual(cards.active.count, 0)
        let finalSlice = Array(mockSDK.sentCommands[beforeFinalTapIdx...])
        XCTAssertEqual(finalSlice.filter { $0.name == "rebuildPage" }.count, 1,
                       "Dismissing the 24th notification must restore Overview exactly once")
        XCTAssertEqual(mockSDK.imagesWhileStreaming, 0, "No picture may share the link with the 4-mic stream")

        // Dropping ONE temple (right temple retrying) immediately clears `isReady` equally
        mockSDK.onEvent?(EnterpriseConnectionEvent(
            namespace: EnterpriseG2SessionManager.namespace, serialNumber: sn,
            side: .right, endpointID: savedRight, sessionGeneration: 2, attemptGeneration: 2, phase: .retrying, failure: nil
        ))
        XCTAssertFalse(session.hasAuthenticatedPair)
        XCTAssertFalse(session.isReady, "Dropping right temple must immediately clear pair readiness")
    }

    func testRerouteWithSameEndpointsAndMidpointRedrawsTheSchematic() {
        let start = (37.775, -122.415)
        func render(_ bend: Double, cached: Bool) -> Data {
            let geometry = [start, (37.7753, start.1 + bend), (37.7756, start.1),
                            (37.7759, start.1), (37.7762, start.1)]
            return G2HudRasterizer.shared.renderNavigationTiles(
                maneuver: "straight", mode: "walking", geometry: geometry, position: start,
                heading: 0, speedMps: 1.5, progressM: 0, maneuverAlongM: 80,
                maneuverLabel: "Route", quantize: cached).schematic
        }
        let west = render(-0.0003, cached: true)
        let east = render(0.0003, cached: true)
        XCTAssertNotEqual(west, east)
        XCTAssertEqual(east, render(0.0003, cached: false))
        XCTAssertEqual(west, render(-0.0003, cached: true))
    }

    func testClosingDuringAdmissionNeverRetriesMicOnNextPage() throws {
        for error in [EnterpriseCommandError.busy, .notReady] {
            for retired in [false, true] {
                let scheduler = G2CommandScheduler()
                var sent = [String]()
                var complete: ((Result<[String: Any], EnterpriseCommandError>) -> Void)?
                scheduler.executor = { name, _, done in sent.append(name); complete = done }
                scheduler.setReady(true)
                scheduler.noteHubLifecycleEvent(.active)
                scheduler.enqueueAudioControl(enabled: true)
                scheduler.enqueueShutdown()
                if retired {
                    scheduler.noteHubLifecycleEvent(.closed)
                    XCTAssertTrue(scheduler.consumeIntentionalCloseFlag())
                }
                try XCTUnwrap(complete)(.failure(error))
                if !retired {
                    XCTAssertEqual(sent.last, "shutdownPage")
                    try XCTUnwrap(complete)(.success([:]))
                }
                scheduler.enqueuePage(name: "createPage", parameters: ["widgetId": 11417])
                try XCTUnwrap(complete)(.success([:]))
                XCTAssertEqual(sent.filter { $0 == "audioControl" }.count, 1)
                XCTAssertFalse(scheduler.hasPendingAudioEnable)
            }
        }
    }

    func testExplicitMuteRefusalCannotTriggerAutomaticResume() throws {
        let scheduler = G2CommandScheduler()
        var sent = [String]()
        var complete: ((Result<[String: Any], EnterpriseCommandError>) -> Void)?
        scheduler.executor = { name, args, done in
            sent.append((args["enabled"] as? Bool).map { $0 ? "on" : "off" } ?? name)
            complete = done
        }
        scheduler.setReady(true)
        scheduler.noteHubLifecycleEvent(.active)
        scheduler.enqueueAudioControl(enabled: true)
        try XCTUnwrap(complete)(.success([:]))
        scheduler.enqueueAudioControl(enabled: false)
        scheduler.enqueueImageUpdate(containerId: 20, containerName: "map", bmp4Data: Data([1]))
        try XCTUnwrap(complete)(.failure(.deviceRejected))
        XCTAssertEqual(sent, ["on", "off", "off"])
        try XCTUnwrap(complete)(.success([:]))
        try XCTUnwrap(complete)(.success([:]))
        XCTAssertEqual(sent, ["on", "off", "off", "updateImage"])
        XCTAssertFalse(scheduler.audioEnabled)
    }

    func testCancelledEnableRequiresConfirmedMuteBeforePictures() throws {
        for priority in [true, false] {
            let scheduler = G2CommandScheduler()
            scheduler.picturesBeforeMicProvider = { priority }
            var commands = [String]()
            var reports = [Bool]()
            var complete: ((Result<[String: Any], EnterpriseCommandError>) -> Void)?
            scheduler.onAudioStateChanged = { reports.append($0) }
            scheduler.executor = { name, args, done in
                commands.append((args["enabled"] as? Bool).map { $0 ? "on" : "off" } ?? name)
                complete = done
            }
            scheduler.setReady(true)
            scheduler.noteHubLifecycleEvent(.active)
            scheduler.enqueueAudioControl(enabled: true)
            scheduler.enqueueAudioControl(enabled: false)
            scheduler.enqueueImageUpdate(containerId: 20, containerName: "map", bmp4Data: Data([1]))
            try XCTUnwrap(complete)(.success([:]))
            XCTAssertEqual(commands, ["on", "off"])
            try XCTUnwrap(complete)(.failure(.deviceRejected))
            XCTAssertEqual(commands, ["on", "off", "off"])
            try XCTUnwrap(complete)(.success([:]))
            XCTAssertEqual(commands.last, "updateImage")
            try XCTUnwrap(complete)(.success([:]))
            XCTAssertFalse(reports.contains(true))
            XCTAssertFalse(scheduler.isAudioStreaming)
            XCTAssertEqual(commands, ["on", "off", "off", "updateImage"])
        }
    }

    func testMicDeferralBelongsToThePageThatRequestedIt() throws {
        for failure in [false, true] {
            let scheduler = G2CommandScheduler()
            var time = 100.0
            scheduler.audioDeferralClock = { time }
            scheduler.picturesBeforeMicProvider = { true }
            var sent = [String]()
            var complete: ((Result<[String: Any], EnterpriseCommandError>) -> Void)?
            scheduler.executor = { name, _, done in sent.append(name); complete = done }
            scheduler.setReady(true)
            for byte in [UInt8(1), UInt8(2)] {
                sent.removeAll()
                scheduler.enqueuePage(name: "createPage", parameters: ["widgetId": 11417])
                scheduler.enqueueImageUpdate(containerId: 20, containerName: "nav-map", bmp4Data: Data([byte]))
                scheduler.enqueueAudioControl(enabled: true)
                try XCTUnwrap(complete)(.success([:]))
                XCTAssertEqual(sent, ["createPage", "updateImage"])
                if byte == 1 {
                    if failure {
                        scheduler.noteHubLifecycleEvent(.failed, failure: "timedOut")
                        try XCTUnwrap(complete)(.failure(.transportFailed))
                    } else {
                        scheduler.enqueueShutdown()
                        try XCTUnwrap(complete)(.success([:]))
                        XCTAssertEqual(sent.last, "shutdownPage")
                        try XCTUnwrap(complete)(.success([:]))
                    }
                    time += G2CommandScheduler.maxAudioEnableDeferralSeconds + 1
                } else {
                    try XCTUnwrap(complete)(.success([:]))
                    XCTAssertEqual(sent, ["createPage", "updateImage", "audioControl"])
                    try XCTUnwrap(complete)(.success([:]))
                    XCTAssertTrue(scheduler.isAudioStreaming)
                }
            }
        }
    }

    func testRejectedFirmwareTextIsRetriedOnceAndThenCached() {
        for content in ["Replacement", String(repeating: "a", count: 1200)] {
            let scheduler = G2CommandScheduler()
            let presenter = GlassWorkspacePresenter(scheduler: scheduler)
            var updates = [String]()
            scheduler.executor = { name, params, done in
                if name == "updateText" {
                    updates.append(params["content"] as? String ?? "")
                    if updates.count == 1 { done(.failure(.deviceRejected)); return }
                }
                done(.success([:]))
            }
            scheduler.setReady(true)
            func makePage(_ value: String) -> G2PageSpec {
                G2PageSpec(textContainers: [
                    G2TextContainerSpec(id: 1, name: "main", x: 0, y: 0, width: 300,
                                        height: 100, content: value, isEventCapture: true)
                ], imageContainers: [])
            }
            if content.count < 1000 { presenter.present(makePage("Original")) }
            for _ in 0..<3 { presenter.present(makePage(content)) }
            XCTAssertEqual(updates, [content, content])
        }
    }

    func testHeaderSupersededWhileBusyResolvesBothRequestsWithoutRetransmittingKnownBytes() async throws {
        for (busy, replacement, expected) in [
            (true, 1, [1, 2]), (true, 3, [1, 2, 3]), (false, 1, [1, 2, 1])
        ] {
            let scheduler = G2CommandScheduler()
            var writes = [Int]()
            var callbacks = [String]()
            var complete: (() -> Void)?
            scheduler.executor = { name, parameters, done in
                if name == "updateImage", let bytes = parameters["data"] as? Data, let value = bytes.first {
                    writes.append(Int(value))
                    if writes.count == 2 {
                        complete = { done(busy ? .failure(.busy) : .success([:])) }
                        return
                    }
                }
                done(.success([:]))
            }
            scheduler.setReady(true)
            scheduler.enqueuePage(name: "createPage", parameters: ["widgetId": 11417])
            scheduler.enqueueImageUpdate(containerId: 20, containerName: "hdr-left", bmp4Data: Data([1]))
            for _ in 0..<100 where scheduler.hasPendingWork { try await Task.sleep(for: .milliseconds(10)) }
            scheduler.enqueueImageUpdate(containerId: 20, containerName: "hdr-left", bmp4Data: Data([2])) {
                switch $0 {
                case .failure(.cancelled): callbacks.append("superseded")
                case .success: callbacks.append("uploaded")
                default: XCTFail("Unexpected image result")
                }
            }
            for _ in 0..<100 where complete == nil { try await Task.sleep(for: .milliseconds(10)) }
            scheduler.enqueueImageUpdate(containerId: 20, containerName: "hdr-left", bmp4Data: Data([UInt8(replacement)])) {
                if case .success = $0 { callbacks.append("current") } else { XCTFail("Lost replacement image") }
            }
            try XCTUnwrap(complete)()
            for _ in 0..<100 where scheduler.hasPendingWork { try await Task.sleep(for: .milliseconds(10)) }
            XCTAssertEqual(writes, expected)
            XCTAssertEqual(callbacks, [busy ? "superseded" : "uploaded", "current"])
        }
    }

    func testUserMuteDuringMapTransferCancelsAutomaticResume() async throws {
        let scheduler = G2CommandScheduler()
        scheduler.picturesBeforeMicProvider = { true }
        var controls = [Bool]()
        var finishImage: (() -> Void)?
        scheduler.executor = { name, parameters, done in
            if name == "updateImage" {
                finishImage = { done(.success([:])) }
                return
            }
            if name == "audioControl", let enabled = parameters["enabled"] as? Bool {
                controls.append(enabled)
                if !enabled && controls.count > 2 {
                    done(.failure(.deviceRejected))
                    return
                }
            }
            done(.success([:]))
        }
        scheduler.setReady(true)
        scheduler.enqueuePage(name: "createPage", parameters: ["widgetId": 11417])
        scheduler.enqueueAudioControl(enabled: true)
        scheduler.enqueueImageUpdate(containerId: 20, containerName: "nav-map",
                                     bmp4Data: Data(repeating: 1, count: 5000))
        for _ in 0..<100 where finishImage == nil { try await Task.sleep(for: .milliseconds(10)) }
        let finish = try XCTUnwrap(finishImage)
        XCTAssertTrue(scheduler.audioEnabled)
        XCTAssertFalse(scheduler.isAudioStreaming)
        scheduler.enqueueAudioControl(enabled: false)
        finish()
        for _ in 0..<100 where scheduler.hasPendingWork { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertEqual(controls, [true, false])
        XCTAssertFalse(scheduler.isAudioStreaming)
        XCTAssertFalse(scheduler.audioEnabled)
    }

    /// Dec 22 hardware log: every picture that started with the 4-mic stream on timed out on its
    /// first chunk and retired the page and the mic. Pictures go first; a live stream pauses and resumes.
    func testPicturesNeverShareTheLinkWithFourMicAudio() async throws {
        let sched = G2CommandScheduler()
        var log: [String] = []
        var streaming = false
        var imagesWhileStreaming = 0
        var reports: [Bool] = []
        sched.onAudioStateChanged = { reports.append($0) }
        sched.executor = { name, params, done in
            if name == "audioControl" {
                streaming = (params["enabled"] as? Bool) == true
                log.append("audio:\(streaming)")
            } else if name == "updateImage" {
                if streaming { imagesWhileStreaming += 1 }
                log.append("image:\(params["containerName"] as? String ?? "")")
            } else {
                log.append(name)
            }
            DispatchQueue.main.async { done(.success(["ok": true])) }
        }
        sched.setReady(true)
        let page: [String: Any] = [
            "widgetId": 11417,
            "textObjects": [["containerId": 1, "containerName": "pane", "xPosition": 0, "yPosition": 31,
                             "width": 300, "height": 40, "content": "A", "isEventCapture": true]],
            "imageObjects": [["containerId": 20, "containerName": "home-bot", "xPosition": 18, "yPosition": 116,
                              "width": 104, "height": 120]],
        ]
        // Always-On asks for the mic as the page mounts, exactly as pair-ready does.
        sched.enqueueAudioControl(enabled: true)
        sched.enqueuePage(name: "createPage", parameters: page)
        sched.enqueueImageUpdate(containerId: 20, containerName: "home-bot", bmp4Data: Data(repeating: 0x11, count: 6358))
        for _ in 0..<300 where sched.hasPendingWork { try await Task.sleep(nanoseconds: 10_000_000) }
        XCTAssertEqual(log, ["createPage", "image:home-bot", "audio:true"], "The mic opens after the first picture lands")
        XCTAssertTrue(sched.audioEnabled)
        XCTAssertEqual(reports, [true])

        // A picture needed while the wearer's mic is live pauses the stream silently and resumes it.
        log.removeAll()
        sched.enqueueImageUpdate(containerId: 20, containerName: "home-bot", bmp4Data: Data(repeating: 0x22, count: 6358))
        for _ in 0..<300 where sched.hasPendingWork { try await Task.sleep(nanoseconds: 10_000_000) }
        XCTAssertEqual(log, ["audio:false", "image:home-bot", "audio:true"])
        XCTAssertEqual(imagesWhileStreaming, 0)
        XCTAssertTrue(sched.audioEnabled, "The wearer-facing mic state never changes during the pause")
        XCTAssertTrue(sched.isAudioStreaming)
        XCTAssertEqual(reports, [true], "Brain must not see the transfer pause as a mic change")

        // Turning the mic off during a pause wins and is not undone by the resume.
        log.removeAll()
        sched.enqueueImageUpdate(containerId: 20, containerName: "home-bot", bmp4Data: Data(repeating: 0x33, count: 6358))
        sched.enqueueAudioControl(enabled: false)
        for _ in 0..<300 where sched.hasPendingWork { try await Task.sleep(nanoseconds: 10_000_000) }
        XCTAssertFalse(sched.audioEnabled)
        XCTAssertFalse(streaming, "A mute requested by the wearer must stay muted")
        XCTAssertEqual(imagesWhileStreaming, 0)
        XCTAssertEqual(sched.checkInvariants(), [])
    }

    /// Remedies doc, step 1: the old order must stay reachable for a same-hardware comparison.
    /// Step 5: a retired page must not receive stale shutdowns, and waiters still finish.
    func testPicturesFirstSwitchAndStaleShutdownCollapse() async throws {
        let sched = G2CommandScheduler()
        sched.picturesBeforeMicProvider = { false }
        var log: [String] = []
        var streaming = false
        var imagesWhileStreaming = 0
        sched.executor = { name, params, done in
            if name == "audioControl" {
                streaming = (params["enabled"] as? Bool) == true
                log.append("audio:\(streaming)")
            } else if name == "updateImage" {
                if streaming { imagesWhileStreaming += 1 }
                log.append("image")
            } else {
                log.append(name)
            }
            DispatchQueue.main.async { done(.success(["ok": true])) }
        }
        sched.setReady(true)
        sched.enqueueAudioControl(enabled: true)
        sched.enqueuePage(name: "createPage", parameters: [
            "widgetId": 11417,
            "textObjects": [["containerId": 1, "containerName": "pane", "content": "A", "isEventCapture": true]],
            "imageObjects": [["containerId": 20, "containerName": "home-bot", "xPosition": 18, "yPosition": 116, "width": 104, "height": 120]],
        ])
        sched.enqueueImageUpdate(containerId: 20, containerName: "home-bot", bmp4Data: Data(repeating: 0x44, count: 6358))
        for _ in 0..<300 where sched.hasPendingWork { try await Task.sleep(nanoseconds: 10_000_000) }
        XCTAssertEqual(log, ["createPage", "audio:true", "image"], "Switch off reproduces the Dec 22 order")
        XCTAssertEqual(imagesWhileStreaming, 1)

        let retired = G2CommandScheduler()
        var sent: [String] = []
        var finishCreate: ((Result<[String: Any], EnterpriseCommandError>) -> Void)?
        retired.executor = { name, _, done in
            sent.append(name)
            if name == "createPage" { finishCreate = done } else { done(.success([:])) }
        }
        retired.setReady(true)
        retired.enqueuePage(name: "createPage", parameters: [
            "widgetId": 11417,
            "textObjects": [["containerId": 1, "containerName": "pane", "content": "A", "isEventCapture": true]],
        ])
        var closed = 0
        for _ in 0..<4 { retired.enqueueShutdown { closed += 1 } }
        retired.noteHubLifecycleEvent(.failed, failure: "timedOut")
        finishCreate?(.failure(.transportFailed))
        XCTAssertEqual(sent, ["createPage"], "No shutdown may reach the SDK for a page it already retired")
        XCTAssertEqual(closed, 4, "Every caller waiting on the close still continues")
        XCTAssertEqual(retired.checkInvariants(), [])
    }

    /// Wearer report: JOAT answered twice, then the third follow-up neither showed nor was heard.
    /// The card grew on the second answer, rebuilt the page and resent header pictures while the
    /// follow-up mic was streaming. Six turns must keep one layout, the page and the mic.
    func testJOATConversationKeepsPageAndMicAcrossFollowUps() async throws {
        let tmpDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("joat-xc-conv-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmpDir) }
        let suiteName = "com.joat.test.conv.\(UUID().uuidString)"
        let testDefaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { testDefaults.removePersistentDomain(forName: suiteName) }
        let isolatedSettings = JOATSettings(defaults: testDefaults)
        isolatedSettings.enterprise.autoSyncTimeOnConnect = false
        let prevMic = JOATSettings.shared.mic.mode
        JOATSettings.shared.mic.mode = .glasses
        defer { JOATSettings.shared.mic.mode = prevMic }

        let sig64 = Data(repeating: 0x5C, count: 64).base64EncodedString()
        let sn = "G2SN0012345678"
        let lic = "{\"format\":\"enterprise-sdk-license-v1\",\"app_id\":\"com.joat.brain\",\"licenses\":[{\"sn\":\"\(sn)\",\"signature\":\"\(sig64)\"}]}"
        let store = EnterpriseLicenseStore(documentsDirectory: tmpDir, bundle: .main)
        _ = try store.saveImportedLicense(jsonData: Data(lic.utf8))

        let mockSDK = MockXCTestG2SDK()
        let session = EnterpriseG2SessionManager(
            licenseStore: store, settings: isolatedSettings,
            sdkFactory: { _, _, _, onEv, onBiz, onHub, onOta in
                mockSDK.onEvent = onEv
                mockSDK.onBusinessEvent = onBiz
                mockSDK.onEvenHubEvent = onHub
                mockSDK.onOtaEvent = onOta
                return mockSDK
            },
            initialBluetoothState: .poweredOn
        )
        session.bootIfPossible()
        let link = EnterpriseGlassesLink(session: session)
        let fixedClock = Date(timeIntervalSince1970: 1_798_000_000)
        link.clockNowProviderForTesting = { fixedClock }
        for (side, ep): (EnterpriseTempleSide?, UUID?) in [(.left, UUID()), (.right, UUID()), (nil, nil)] {
            mockSDK.onEvent?(EnterpriseConnectionEvent(
                namespace: EnterpriseG2SessionManager.namespace, serialNumber: sn,
                side: side, endpointID: ep, sessionGeneration: 1, attemptGeneration: 1, phase: .ready, failure: nil
            ))
        }
        func drain() async throws {
            for _ in 0..<300 where session.scheduler.hasPendingWork { try await Task.sleep(nanoseconds: 10_000_000) }
        }
        try await drain()
        XCTAssertTrue(session.scheduler.audioEnabled, "Always-On mic must be on after Home pictures land")

        let answers = [
            "Your next meeting is the design review with Priya at two thirty in the Lakeview room, and the agenda covers the onboarding flow.",
            "After that you have a one on one with Marcus at four, then nothing until tomorrow morning when standup starts at nine fifteen.",
            "Yes, Marcus moved it once already this week, so I would confirm by message before you head over. FINALTOKEN",
        ]
        let questions = ["What is my next meeting?", "And after that?", "Should I confirm the one on one?"]
        var turns: [[String: String]] = []
        var rev = 0
        var afterOpenIdx: Int?
        for i in 0..<3 {
            turns.append(["role": "user", "text": questions[i]])
            rev += 1
            link.send(["kind": "assistant.conversation", "operation": "replace", "conversationId": "conv-1",
                       "revision": rev, "state": "thinking", "turns": turns])
            try await drain()
            if afterOpenIdx == nil { afterOpenIdx = mockSDK.sentCommands.count }
            turns.append(["role": "assistant", "text": answers[i]])
            rev += 1
            link.send(["kind": "assistant.conversation", "operation": "replace", "conversationId": "conv-1",
                       "revision": rev, "state": "ready", "turns": turns])
            try await drain()
            XCTAssertTrue(session.scheduler.isPageActive, "Turn \(i + 1): page must stay active")
            XCTAssertTrue(session.scheduler.audioEnabled, "Turn \(i + 1): follow-up mic must stay on")
        }
        let later = Array(mockSDK.sentCommands[(afterOpenIdx ?? 0)...])
        XCTAssertEqual(later.filter { $0.name == "rebuildPage" || $0.name == "createPage" }.count, 0,
                       "Follow-ups must update the open card in place (got \(later.map(\.name)))")
        XCTAssertEqual(later.filter { $0.name == "updateImage" }.count, 0)
        XCTAssertEqual(mockSDK.imagesWhileStreaming, 0)
        XCTAssertTrue(link.presenter.activeSpec?.textContainers.contains { $0.content.contains("FINALTOKEN") } == true,
                      "The third answer must reach the glasses")
    }
}

private extension G2TextContainerSpec {
    func withIdIfZero(_ idx: Int) -> G2TextContainerSpec {
        var copy = self
        if copy.id <= 0 { copy.id = idx + 1 }
        return copy
    }
}
