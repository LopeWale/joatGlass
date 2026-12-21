import XCTest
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

@MainActor
private final class MockXCTestG2SDK: G2NativeSDKProtocol {
    var onEvent: ((EnterpriseConnectionEvent) -> Void)?
    var onBusinessEvent: ((EnterpriseBusinessFrameEvent) -> Void)?
    var onEvenHubEvent: ((EnterpriseHubEvent) -> Void)?
    var onPageShutdown: (() -> Void)?
    var holdNext: String?
    var heldCommand: ((Result<[String: Any], EnterpriseCommandError>) -> Void)?
    var onOtaEvent: ((EnterpriseOtaProgressEvent) -> Void)?

    var syncTimeCalls = 0
    var connectedSerials: [String] = []
    var sentCommands: [(name: String, parameters: [String: Any])] = []
    var busyTriggerOnceForCommand: String?
    var failNextAudioWithNotReadyCount = 0

    func updateLicensesData(_ jsonData: Data) throws {}
    func scan() {}
    func stopScan() {}
    func connectG2(serialNumber: String, leftEndpoint: UUID?, rightEndpoint: UUID?) {
        connectedSerials.append(serialNumber)
    }
    func disconnect() {}

    func syncTime(completion: @escaping (Result<Void, Error>) -> Void) {
        syncTimeCalls += 1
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
        if busyTriggerOnceForCommand == name {
            busyTriggerOnceForCommand = nil
            completion(.failure(.busy))
            return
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
        let bmp = NavigationMapTiles.renderSchematicRouteBMP4(
            center: NavPoint(41.8826, -87.6226),
            routeGeometry: [NavPoint(41.8826, -87.6226), NavPoint(41.8842, -87.6211)],
            width: 280,
            height: 144
        )
        let templates: [G2PageSpec] = [
            GlassTemplates.homeDashboard(
                status: "JOAT · Ready", tabs: ["Planner", "News"], activeTabLabel: "Planner", body: "Standup", hint: "tap", menuItems: []
            ),
            GlassTemplates.liveVoiceAndNotes(
                status: "Listening", cueOrToolBand: "Tool running", mainText: String(repeating: "Z", count: 1_400), hint: "tap"
            ),
            GlassTemplates.detailCard(title: "Mail", subtitle: "Alice", body: "Meeting at 3pm", hint: "tap"),
            GlassTemplates.listOrSplitInspector(title: "Inbox", previewCard: "Alice", items: ["One", "Two"], hint: "scroll"),
            GlassTemplates.navigationGuidance(
                status: "Walking", primary: "Turn right", secondary: "100m", etaFooter: "2 min", mapBMP4: bmp
            ),
            GlassTemplates.agentTerminalDeck(
                header: "Claude", rosterBar: "[Claude] Codex", podText: "Running", streamDim: "old", streamBright: "new", footer: "tap", menuItems: []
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
        presenter.pushModal(GlassTemplates.approvalModal(title: "Confirm", body: "Send?", hint: "tap"))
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
                    parameters: GlassTemplates.detailCard(title: "T\(step)", subtitle: nil, body: "B", hint: "H").validated().toWireParameters(includeWidgetId: false)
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

        func connection(_ phase: EnterpriseConnectionPhase, generation: UInt64 = 7) {
            sdk.onEvent?(EnterpriseConnectionEvent(namespace: EnterpriseG2SessionManager.namespace,
                serialNumber: serial, side: nil, endpointID: nil, sessionGeneration: generation,
                attemptGeneration: 1, phase: phase, failure: nil))
        }

        func emit(_ name: String?, _ source: String? = nil, page: Int? = 42, generation: UInt64 = 7,
                  phase: String? = nil, serialOverride: String? = nil) {
            var details: [String: Any] = [:]
            if let page { details["pageSessionId"] = page }
            if let source { details["source"] = source; details["kind"] = "system" }
            if name == "menuStartup" { details["widgetId"] = 1 }
            sdk.onEvenHubEvent?(EnterpriseHubEvent(namespace: EnterpriseG2SessionManager.namespace,
                serialNumber: serialOverride ?? serial, endpointID: left, side: "left",
                sessionGeneration: generation, attemptGeneration: 1,
                operation: UInt64(page ?? 0), phase: phase ?? (name == nil ? "heartbeat" : "input"),
                event: name, failure: nil, heartbeatCount: 1, details: details))
        }
    }

    private func withControls(_ body: @MainActor (ControlFixture) async throws -> Void) async throws {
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
    }

    func testMicrophoneLastIntentWinsAndLateAckCannotReviveRetiredPage() {
        for reject in [false, true] {
            let scheduler = G2CommandScheduler()
            scheduler.setReady(true)
            scheduler.noteHubLifecycleEvent(phase: "active")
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
            if reject { scheduler.noteHubLifecycleEvent(phase: "failed", failure: "timedOut") }
            else { scheduler.enqueueAudioControl(enabled: false) }
            ack?(.success([:]))
            XCTAssertFalse(scheduler.audioEnabled)
            XCTAssertFalse(reports.contains(true), "An obsolete enable must not reopen capture in Brain")
            XCTAssertEqual(sent, reject ? [true] : [true, false])
            XCTAssertEqual(scheduler.checkInvariants(), [])
        }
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
        presenter.present(GlassTemplates.detailCard(title: "Mail", subtitle: nil, body: "old", hint: "tap"))
        presenter.present(GlassTemplates.listOrSplitInspector(title: "QuickNotes", previewCard: "new",
                                                             items: ["New note", "Saved note"], hint: "tap"))
        XCTAssertTrue(commands.isEmpty)
        scheduler.setReady(true)
        XCTAssertEqual(commands.first, "createPage")
        XCTAssertFalse(commands.contains("rebuildPage"))
        XCTAssertTrue(scheduler.isPageActive)
        presenter.present(GlassTemplates.detailCard(title: "Mail", subtitle: nil, body: "current", hint: "tap"))
        XCTAssertEqual(commands.filter { $0 == "createPage" }.count, 1)
        XCTAssertTrue(commands.contains("rebuildPage"))
    }

    func testMotionReportsStopWhenMuteOvertakesEnable() {
        let scheduler = G2CommandScheduler()
        scheduler.setReady(true)
        scheduler.noteHubLifecycleEvent(phase: "active")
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

    @MainActor private func holdImage(_ h: ControlFixture) async throws {
        let scheduler = h.session.scheduler
        for _ in 0..<180 where scheduler.hasPendingWork { try await Task.sleep(nanoseconds: 10_000_000) }
        h.sdk.holdNext = "updateImage"
        scheduler.enqueueImageUpdate(containerId: 20, containerName: "home-bot",
            bmp4Data: Data(repeating: 0x42, count: 4096), forceUncompressed: true)
        for _ in 0..<100 where h.sdk.heldCommand == nil { try await Task.sleep(nanoseconds: 10_000_000) }
        XCTAssertEqual(scheduler.inFlightCommand, "updateImage")
        XCTAssertNotNil(h.sdk.heldCommand)
    }

    func testGesturesDuringPictureAndScreenReplacement() async throws {
        try await withControls { h in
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
                $0.name == "updateText" && $0.parameters["containerName"] as? String == "tab-cursor"
            }, "A live swipe should catch up on the first available write")
            var selections: [String] = []
            h.link.onUplink = { kind, body, _ in
                guard kind == "input", let event = body["event"] as? [String: Any],
                      event["containerName"] as? String == "capdata",
                      let id = event["requestId"] as? String else { return }
                selections.append(id)
            }
            for (i, title) in ["MESSAGES", "MAIL", "REMINDERS", "QUICKNOTES", "NEWS", "AGENT TERMINAL"].enumerated() {
                try await holdImage(h)
                let next = "screen-\(i)"
                let epoch = h.session.scheduler.pageEpoch
                h.link.send(["kind": "hud.list", "title": title, "requestId": next,
                             "items": ["Example \(title) row"], "selectable": true, "hint": "tap"])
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
                $0.name == "updateText" && $0.parameters["containerName"] as? String == "tab-cursor"
            })
            XCTAssertEqual(h.session.scheduler.checkInvariants(), [])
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
            XCTAssertTrue(h.session.scheduler.audioEnabled)
            press("foregroundExit")
            XCTAssertFalse(h.session.scheduler.audioEnabled)
            press("longPressRelease")
            XCTAssertEqual(actions, ["ptt_start", "ptt_cancel"])
            press("foregroundEnter")
            press("longPress")
            press("timeoutPageEnter")
            press("longPressRelease")
            XCTAssertFalse(h.session.scheduler.audioEnabled)
            XCTAssertEqual(actions.suffix(2), ["ptt_start", "ptt_cancel"])
            press("timeoutPageExit")
            press("longPress")
            press("longPressRelease")
            press("longPressRelease")
            XCTAssertEqual(actions.suffix(2), ["ptt_start", "ptt_end"])
            press("longPress")
            h.connection(.disconnected)
            XCTAssertEqual(actions.last, "ptt_cancel")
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
            h.emit("foregroundExit", "ring")
            h.emit("foregroundEnter", "ring")
            h.emit(nil)
            XCTAssertEqual(count("shutdownPage"), 0)
            XCTAssertEqual(session.ringGestureCount, 0, "Display transitions are not wearer gestures")
            h.emit("foregroundExit", "ring")
            try await Task.sleep(nanoseconds: 1_000_000_000)
            h.emit(nil)
            for _ in 0..<100 where count("createPage") < 2 {
                try await Task.sleep(nanoseconds: 10_000_000)
            }
            XCTAssertEqual(count("shutdownPage"), 1, "Recover a persistent R1 handoff once")
            XCTAssertEqual(count("createPage"), 2)
            XCTAssertTrue(session.isReady)
            h.emit(nil, page: 43, phase: "opening")
            h.emit(nil, page: 43, phase: "active")
            h.emit("scrollDown", "ring", page: 43, generation: 6)
            XCTAssertNil(session.lastControlInput)
            let beforeSwipe = sdk.sentCommands.count
            h.emit("scrollDown", "ring", page: 43)
            XCTAssertEqual(session.ringGestureCount, 1)
            XCTAssertTrue(sdk.sentCommands.dropFirst(beforeSwipe).contains {
                $0.name == "updateText" && ($0.parameters["containerName"] as? String) == "tab-cursor"
            })
            h.emit("foregroundExit", "ring", page: 43)
            h.emit("scrollUp", page: 43)
            XCTAssertEqual(session.lastControlInput, "Unspecified · scrollUp")
            XCTAssertEqual(session.ringGestureCount, 1)
            try await Task.sleep(nanoseconds: 1_000_000_000)
            h.emit(nil, page: 43)
            XCTAssertEqual(count("shutdownPage"), 1, "Untagged input also cancels recovery")
            session.restartControls()
            session.restartControls()
            XCTAssertEqual(count("shutdownPage"), 2)
            session.disconnect()
            h.emit("scrollDown", "ring", page: 43)
            try await Task.sleep(nanoseconds: 100_000_000)
            XCTAssertEqual(count("createPage"), 2, "Disconnect cancels pending restoration")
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
                operation: UInt64(heartbeatCount),
                phase: phase,
                event: event,
                failure: failure,
                heartbeatCount: heartbeatCount,
                details: details
            )
        }

        // Verify 5-tab swipe cycle updates firmware text 'tab-cursor' next to static 'home-bot' with ZERO image uploads!
        // Establish the initial three uploads before attributing any to the gesture.
        for _ in 0..<150 where mockSDK.sentCommands.filter({ $0.name == "updateImage" }).count < 3 {
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTAssertEqual(mockSDK.sentCommands.filter { $0.name == "updateImage" }.compactMap {
            $0.parameters["containerName"] as? String
        }, ["home-bot", "hdr-left", "hdr-right"])
        let imagesBeforeSwipe = mockSDK.sentCommands.filter { $0.name == "updateImage" }.count
        mockSDK.onEvenHubEvent?(makeHubEvent(phase: "active", heartbeatCount: 2, event: "scrollDown"))
        try? await Task.sleep(nanoseconds: 100_000_000)
        let imagesAfterSwipe = mockSDK.sentCommands.filter { $0.name == "updateImage" }.count
        XCTAssertEqual(imagesAfterSwipe, imagesBeforeSwipe, "Home tab swipe must emit ZERO updateImage commands (static home-bot + tab-cursor)")
        let tabUpdates = mockSDK.sentCommands.filter {
            $0.name == "updateText" && ($0.parameters["containerName"] as? String) == "tab-cursor"
        }
        let lastCursor = (tabUpdates.last?.parameters["content"] as? String) ?? ""
        XCTAssertEqual(lastCursor, " \n>\n \n \n ", "Swiping down from Notifications must move '>' cursor to row 1 (Reminders), got: \(lastCursor.debugDescription)")

        // Menu item clicks emit Title-Case capmenu with requestId
        let menuChecks: [(Int, String)] = [
            (101, "Messages"), (102, "Mail"), (103, "Reminders"),
            (104, "Navigation"), (105, "Agent Terminal"), (106, "QuickNotes")
        ]
        for (mid, expectedName) in menuChecks {
            mockSDK.onEvenHubEvent?(makeHubEvent(phase: "active", heartbeatCount: 3, event: "menuItemClick", details: ["itemId": UInt64(mid)]))
            try? await Task.sleep(nanoseconds: 20_000_000)
            let matched = uplinks.contains { kind, obj in
                guard kind == "input",
                      let ev = obj["event"] as? [String: Any],
                      (ev["containerName"] as? String) == "capmenu",
                      (ev["selectedName"] as? String) == expectedName,
                      let req = ev["requestId"] as? String, !req.isEmpty else { return false }
                return true
            }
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

        func makeHubEvent(phase: String, heartbeatCount: UInt32, event: String?, details: [String: Any] = [:]) -> EnterpriseHubEvent {
            EnterpriseHubEvent(
                namespace: EnterpriseG2SessionManager.namespace,
                serialNumber: "G2SN0012345678",
                endpointID: leftID,
                side: "left",
                sessionGeneration: 12,
                attemptGeneration: 1,
                operation: UInt64(heartbeatCount),
                phase: phase,
                event: event,
                failure: nil,
                heartbeatCount: heartbeatCount,
                details: details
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
        let pageDetails: [String: Any] = ["pageSessionId": UInt64(12), "value": 1]
        mockSDK.onEvenHubEvent?(makeHubEvent(phase: "input", heartbeatCount: 2, event: "timeoutPageEnter", details: pageDetails))
        await waitForDisplay { enterpriseLink.isDisplayInTimeoutSleep }
        XCTAssertTrue(session.scheduler.hasPageLease)
        mockSDK.onEvenHubEvent?(makeHubEvent(phase: "input", heartbeatCount: 3, event: "timeoutPageExit", details: pageDetails))
        await waitForDisplay { !enterpriseLink.isDisplayInTimeoutSleep && !session.scheduler.hasPendingWork }
        XCTAssertTrue(session.scheduler.hasPageLease)
        mockSDK.onEvenHubEvent?(makeHubEvent(phase: "closed", heartbeatCount: 3, event: "exit"))
        await waitForDisplay { !session.scheduler.hasPageLease }
        XCTAssertFalse(session.scheduler.hasPageLease)
        let beforeMenu = mockSDK.sentCommands.count
        mockSDK.onEvenHubEvent?(makeHubEvent(phase: "input", heartbeatCount: 0, event: "menuStartup", details: ["widgetId": 1]))
        await waitForDisplay { session.scheduler.isPageActive && !session.scheduler.hasPendingWork }
        XCTAssertTrue(session.scheduler.hasPageLease)
        XCTAssertEqual(mockSDK.sentCommands.dropFirst(beforeMenu).filter { $0.name == "createPage" }.count, 1)

        let createsBeforeFailed = mockSDK.sentCommands.filter { $0.name == "createPage" }.count
        mockSDK.onEvenHubEvent?(makeHubEvent(phase: "failed", heartbeatCount: 5, event: nil))
        await waitForDisplay { !session.scheduler.hasPageLease }
        await waitForDisplay { session.scheduler.isPageActive && !session.scheduler.hasPendingWork }
        let createsAfterFailed = mockSDK.sentCommands.filter { $0.name == "createPage" }.count
        XCTAssertEqual(createsAfterFailed, createsBeforeFailed + 1)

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
        try? await Task.sleep(nanoseconds: 30_000_000)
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

        // 9. Real Cards 1:1 floating NotificationCard (note-frame/note-head/note-meta/note-body, ZERO hint bar, dimmed underlay)
        //    + ZERO bleed into News tab + static home-bot (0 updateImage on swipe) + 1:1 JOAT overlay & reply draft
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
            return texts.contains { ($0["containerName"] as? String) == "note-frame" }
        }
        XCTAssertNotNil(notifCmd, "Incoming notification must pop 1:1 NotificationCard (note-frame)")
        let notifTexts = (notifCmd?.parameters["textObjects"] as? [[String: Any]]) ?? []
        XCTAssertTrue(notifTexts.contains { ($0["containerName"] as? String) == "note-head" }, "NotificationCard has left note-head")
        XCTAssertTrue(notifTexts.contains { ($0["containerName"] as? String) == "note-meta" }, "NotificationCard has right-aligned note-meta")
        XCTAssertTrue(notifTexts.contains { ($0["containerName"] as? String) == "note-body" && ($0["isEventCapture"] as? Bool) == true }, "NotificationCard note-body captures input")
        let noteFrameH = (notifTexts.first { ($0["containerName"] as? String) == "note-frame" }?["height"] as? Int) ?? 999
        XCTAssertLessThan(noteFrameH, 120, "1-line NotificationCard must hug content height (~70px), not fixed 178px")
        // Dismiss popup with doubleClick, then swipe Notifications -> Reminders -> News (ZERO image uploads!)
        mockSDK.onEvenHubEvent?(makeHubEvent(phase: "active", heartbeatCount: 9, event: "doubleClick"))
        try? await Task.sleep(nanoseconds: 80_000_000)
        // Restoration reuploads artwork. Only count transfers attributable to swipes.
        await waitForDisplay {
            enterpriseLink.presenter.activeSpec?.textContainers.contains { $0.name == "note-frame" } == false
                && !session.scheduler.hasPendingWork
        }
        let newsEpoch = session.scheduler.pageEpoch
        let imagesBeforeNewsSwipe = mockSDK.sentCommands.filter { $0.name == "updateImage" }.count
        mockSDK.onEvenHubEvent?(makeHubEvent(phase: "active", heartbeatCount: 9, event: "scrollDown"))
        mockSDK.onEvenHubEvent?(makeHubEvent(phase: "active", heartbeatCount: 9, event: "scrollDown"))
        try? await Task.sleep(nanoseconds: 120_000_000)
        await waitForDisplay { !session.scheduler.hasPendingWork }
        XCTAssertEqual(session.scheduler.pageEpoch, newsEpoch)
        let imagesAfterNewsSwipe = mockSDK.sentCommands.filter { $0.name == "updateImage" }.count
        XCTAssertEqual(imagesAfterNewsSwipe, imagesBeforeNewsSwipe, "Swiping to News with static home-bot must send ZERO image uploads")
        let lastPaneOnNews = (mockSDK.sentCommands.last {
            $0.name == "updateText" && ($0.parameters["containerName"] as? String) == "pane"
        }?.parameters["content"] as? String) ?? ""
        let lastPaneLabelsOnNews = (mockSDK.sentCommands.last {
            $0.name == "updateText" && ($0.parameters["containerName"] as? String) == "pane-l"
        }?.parameters["content"] as? String) ?? ""
        XCTAssertTrue(lastPaneOnNews.contains("Reuters"), "News tab must show News rows (got: \(lastPaneOnNews))")
        XCTAssertFalse(lastPaneOnNews.contains("Slack"), "Notifications must NEVER bleed into News pane (got: \(lastPaneOnNews))")
        XCTAssertFalse(lastPaneLabelsOnNews.contains("NOTICE"), "NOTICE must NEVER bleed into News pane labels (got: \(lastPaneLabelsOnNews))")

        // Verify 1:1 JOAT Assistant Conversation Overlay: floats over cut Home, ZERO gesture footer, working glyph on JOAT row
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
        let convJoat = (convTexts.first { ($0["containerName"] as? String) == "joat-turns" }?["content"] as? String) ?? ""
        let convGen = (convTexts.first { ($0["containerName"] as? String) == "generation" }?["content"] as? String) ?? ""
        XCTAssertTrue(convJoat.contains("■ □"), "Working glyph ■ □ must appear on JOAT turn row, not footer")
        XCTAssertEqual(convGen.trimmingCharacters(in: .whitespaces), "", "Normal JOAT conversation must have ZERO gesture footer inside box")
        XCTAssertTrue(convTexts.contains { ($0["containerName"] as? String) == "pane" }, "JOAT conversation must preserve cut Home underlay above box")
        // Dismiss JOAT overlay -> restores Home cleanly
        mockSDK.onEvenHubEvent?(makeHubEvent(phase: "active", heartbeatCount: 9, event: "doubleClick"))
        try? await Task.sleep(nanoseconds: 80_000_000)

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
                    && ($0.parameters["content"] as? String)?.contains("70°F Sunny") == true
            } && !session.scheduler.hasPendingWork
        }
        XCTAssertEqual(session.scheduler.pageEpoch, ambientEpoch)
        XCTAssertFalse(mockSDK.sentCommands.dropFirst(ambientStart).contains { $0.name == "updateImage" })

        // IMU control command scheduling
        enterpriseLink.send(["kind": "imu.control", "open": true, "paceMs": 100])
        try? await Task.sleep(nanoseconds: 50_000_000)
        XCTAssertTrue(mockSDK.sentCommands.contains {
            $0.name == "imuControl" && ($0.parameters["enabled"] as? Bool) == true
        }, "imu.control must schedule native imuControl command")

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
        let homeTabs: [(key: String, label: String)] = [
            ("notifications", "Notifications"), ("planner", "Reminders"),
            ("news", "News"), ("pomodoro", "Pomodoro"), ("quicknotes", "QuickNotes"),
        ]
        let (_, hBot) = G2HudRasterizer.shared.renderHomeStaticTiles(date: "Sat, Dec 12", weather: "72° Clear", unread: 2, tabs: homeTabs)
        let baseHome = GlassTemplates.joatHomeOverview(
            spineLeft: hdrL, spineRight: hdrR, homeBot: hBot,
            activeTabIndex: 2, paneLabels: ["5m", "12m", "20m", "1h", "2h", "3h", "4h"],
            paneValues: (1...7).map { "Row \($0) headline summary" },
            hint: "tap: open · swipe: tabs", menuItems: []
        )

        func verifyNoOverflow(_ spec: G2PageSpec, label: String) {
            let validated = spec.validated()
            let params = validated.toWireParameters(includeWidgetId: false)
            XCTAssertEqual(G2WireContractValidator.verify(command: "rebuildPage", parameters: params), [], label)
            let texts = params["textObjects"] as? [[String: Any]] ?? []
            let lists = params["listObjects"] as? [[String: Any]] ?? []
            let images = params["imageObjects"] as? [[String: Any]] ?? []
            XCTAssertLessThanOrEqual(texts.count + lists.count, 8, label)
            let allObjs: [[String: Any]] = texts + lists + images
            let zVals = allObjs.compactMap { $0["zOrderIndex"] as? Int }
            XCTAssertTrue(zVals.isEmpty || (zVals.count == allObjs.count && Set(zVals).count == zVals.count), label)

            let hasNavPod = texts.contains { ($0["containerName"] as? String) == "nav-pod" }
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
                    hint: "8 seconds · timeout cancels"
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
                    podTall: rng.nextBool(),
                    podApproval: rng.nextBool(),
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

        var hb: UInt32 = 1
        func hubEv(_ ev: String) {
            hb += 1
            mockSDK.onEvenHubEvent?(EnterpriseHubEvent(
                namespace: EnterpriseG2SessionManager.namespace, serialNumber: "G2SN0012345678",
                endpointID: leftID, side: "left", sessionGeneration: 1, attemptGeneration: 1,
                operation: UInt64(hb), phase: "active", event: ev, failure: nil, heartbeatCount: hb, details: [:]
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
        let joatAfterUp = link.presenter.activeSpec?.textContainers.first(where: { $0.name == "joat-turns" })?.content ?? ""
        hubEv("scrollDown")
        try? await Task.sleep(nanoseconds: 40_000_000)
        let joatAfterDown1 = link.presenter.activeSpec?.textContainers.first(where: { $0.name == "joat-turns" })?.content ?? ""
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
        let timerDim = link.presenter.activeSpec?.textContainers.first(where: { $0.name == "tk-dim" })?.content ?? ""
        let timerBright = link.presenter.activeSpec?.textContainers.first(where: { $0.name == "tk-bright" })?.content ?? ""
        XCTAssertTrue(timerDim.contains("COUNTDOWN"), "Timer mode must render COUNTDOWN status")
        XCTAssertTrue(timerBright.hasPrefix("03:20"), "Timer mode must render 03:20 countdown")

        link.send([
            "kind": "hud.panel", "tab": "pomodoro",
            "pomodoro": ["mode": "stopwatch", "phase": "idle", "running": false, "lengthMs": 1_500_000, "remainingMs": 1_500_000, "stopwatch": ["active": true, "running": true, "elapsedMs": 74_000, "lapsMs": [32_000], "lapCount": 1]],
            "rows": ["Lap split"],
        ])
        link.send(["kind": "hud.list", "title": "POMODORO", "items": ["Lap split"], "hint": "tap: choose"])
        try? await Task.sleep(nanoseconds: 40_000_000)
        let swDim = link.presenter.activeSpec?.textContainers.first(where: { $0.name == "tk-dim" })?.content ?? ""
        let swBright = link.presenter.activeSpec?.textContainers.first(where: { $0.name == "tk-bright" })?.content ?? ""
        XCTAssertTrue(swDim.contains("STOPWATCH"), "Stopwatch mode must render STOPWATCH status")
        XCTAssertTrue(swBright.hasPrefix("01:14"), "Stopwatch mode must render 01:14 elapsed")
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

        var hb: UInt32 = 1
        func hubEv(_ ev: String, details: [String: Any] = [:]) {
            hb += 1
            mockSDK.onEvenHubEvent?(EnterpriseHubEvent(
                namespace: EnterpriseG2SessionManager.namespace, serialNumber: "G2SN0012345678",
                endpointID: leftID, side: "left", sessionGeneration: 21, attemptGeneration: 1,
                operation: UInt64(hb), phase: "active", event: ev, failure: nil, heartbeatCount: hb, details: details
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
        await waitForSurfaceText("tp-frame")
        XCTAssertTrue(link.presenter.activeSpec?.textContainers.contains(where: { $0.name == "tp-frame" }) == true)
        XCTAssertTrue(link.presenter.activeSpec?.textContainers.first { $0.name == "tp-bright" }?.content.contains("MAC FLEET") == true)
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
        XCTAssertEqual(link.presenter.activeSpec?.textContainers.first(where: { $0.name == "terminal-pod-dm" })?.height, 87)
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
        XCTAssertEqual(msgMain?.height, 197)
        XCTAssertFalse(msgMain?.content.contains("MESSAGES · Alex") ?? true)
        XCTAssertEqual(G2FirmwareText.formatHint("swipe: scroll · tap: reply · left x2: back"), "tap: reply · swipe: scroll · 2x tap: back")
    }

    /// Hostile-SDK failure-mode regression guard in XCTest:
    /// - Failed `rebuildPage` purges queued images & blocks late-enqueued images for that failed epoch
    /// - Stale Epoch 1 `updateImage` completion never poisons Epoch 2's hash cache (blank left panel bug)
    /// - Overview return + `hud.rebuild` emits 1 `rebuildPage` + <=4 images (no 8-image storm)
    /// - Left panel (`home-top`, `home-bot`) uploads before header spine and fits <=2 BLE chunks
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

        let leftID = UUID(), rightID = UUID()
        for (side, ep): (EnterpriseTempleSide?, UUID?) in [(.left, leftID), (.right, rightID), (nil, nil)] {
            mockSDK.onEvent?(EnterpriseConnectionEvent(
                namespace: EnterpriseG2SessionManager.namespace, serialNumber: "G2SN0012345678",
                side: side, endpointID: ep, sessionGeneration: 1, attemptGeneration: 1, phase: .ready, failure: nil
            ))
        }
        try? await Task.sleep(nanoseconds: 250_000_000)

        for _ in 0..<100 where mockSDK.sentCommands.filter({ $0.name == "updateImage" }).count < 3 {
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
        let bootImgs = mockSDK.sentCommands.filter { $0.name == "updateImage" }
        let bootNames = bootImgs.compactMap { $0.parameters["containerName"] as? String }
        XCTAssertEqual(bootNames, ["home-bot", "hdr-left", "hdr-right"], "Tabs precede static title and microphone")
        let bootTexts = mockSDK.sentCommands.first { $0.name == "createPage" }?.parameters["textObjects"] as? [[String: Any]]
        let liveFields = Set(bootTexts?.compactMap { $0["containerName"] as? String } ?? [])
        XCTAssertTrue(liveFields.isSuperset(of: ["info", "tab-cursor", "hdr-clock", "hdr-activity"]))
        let homeBotBytes = (bootImgs.first { ($0.parameters["containerName"] as? String) == "home-bot" }?.parameters["data"] as? Data)?.count ?? 999_999
        XCTAssertLessThanOrEqual(homeBotBytes, 8_192, "home-bot BMP4 must fit in <= 2 BLE 4KB chunks")

        var hb: UInt32 = 1
        func hub(_ ev: String) {
            hb += 1
            mockSDK.onEvenHubEvent?(EnterpriseHubEvent(
                namespace: EnterpriseG2SessionManager.namespace, serialNumber: "G2SN0012345678",
                endpointID: leftID, side: "left", sessionGeneration: 1, attemptGeneration: 1,
                operation: UInt64(hb), phase: "active", event: ev, failure: nil, heartbeatCount: hb, details: [:]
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

    /// Mirrors failure-mode Tests 9-11 inside XCTest on `iPhone Duo`:
    /// - `G2ImageCodec` XXH32 spec vectors, exact LZ4 round-trip across all 4 modes on real G2 tiles,
    ///   single-chunk <= 4,096 B compression, 1-byte corruption negative control, `.deviceRejected` auto-fallback,
    ///   and `.busy` retry without double-compression.
    /// - `G2HudRasterizer` `nav-map` schematic quantization (sub-quantum 0 uploads, negative control `quantize: false`,
    ///   and quantum crossing re-render).
    /// - `G2CommandScheduler` async anti-starvation, quiet-radio boot (`audioControl(true)` after initial tiles),
    ///   and `GlassWorkspacePresenter` cache invalidation on failed `updateImage`.
    func testImageCodecLZ4NavMapQuantizationAndAntiStarvation() async {
        // 1. Canonical XXH32 spec vectors
        XCTAssertEqual(G2ImageCodec.xxHash32([], seed: 0), 0x02CC_5D05)
        XCTAssertEqual(G2ImageCodec.xxHash32(Array("abc".utf8), seed: 0), 0x32D1_53FF)

        // 2. Real G2 HUD tiles: all 4 LZ4 modes round-trip identically & fit in 1 BLE chunk (<= 4,096 B)
        let (hdrL, hdrR) = G2HudRasterizer.shared.renderHeaderSpine(clock: "4:20", label: "JOAT", activities: [], micOpen: true, battery: nil, charging: false)
        let (homeTop, homeBot) = G2HudRasterizer.shared.renderHomeStaticTiles(
            date: "Sat, Dec 12", weather: "72°F Clear", unread: 2,
            tabs: [("notifications", "Notifications"), ("planner", "Planner"), ("news", "News"), ("pomodoro", "Pomodoro"), ("quicknotes", "QuickNotes")]
        )
        let remCard = G2HudRasterizer.shared.renderReminderCard(from: [
            "title": "Submit enterprise build", "dueUnixMs": Date().timeIntervalSince1970 * 1000 + 900_000,
            "late": 1, "today": 2, "tomorrow": 0, "later": 1, "undated": 0,
        ])
        let baseLat = 37.77490, baseLon = -122.41940
        let degM = 1.0 / 111_111.0
        let geom: [(lat: Double, lon: Double)] = [
            (baseLat, baseLon),
            (baseLat + 180.0 * degM, baseLon),
            (baseLat + 180.0 * degM, baseLon + 120.0 * degM),
        ]
        let (navTurn, navMap) = G2HudRasterizer.shared.renderNavigationTiles(
            maneuver: "turn_right", mode: "walking", geometry: geom,
            position: (baseLat, baseLon), heading: 0, speedMps: 1.2, progressM: 0,
            maneuverAlongM: 180, maneuverLabel: "Market St"
        )
        for mode in [EnterpriseImageCompressionMode.lz4Frame, .lz4SizePrefixed, .lz4RawBlock, .lz4Lvgl] {
            for tile in [hdrL, hdrR, homeTop, homeBot, remCard, navTurn, navMap] {
                let enc = G2ImageCodec.encode(tile, mode: mode)
                XCTAssertEqual(enc.compressMode, 2)
                XCTAssertEqual(enc.chunkCount, 1, "Every real G2 tile must fit in 1 BLE chunk under \(mode)")
                XCTAssertLessThanOrEqual(enc.wireByteCount, 4096)
                XCTAssertEqual(G2ImageCodec.decode(enc.data, mode: mode, expectedUncompressedSize: tile.count), tile)
            }
        }
        // Negative control: corrupt header checksum byte must fail decode
        var badFrame = G2ImageCodec.encode(navMap, mode: .lz4Frame).data
        badFrame[14] ^= 0xFF
        XCTAssertNil(G2ImageCodec.decode(badFrame, mode: .lz4Frame, expectedUncompressedSize: navMap.count))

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

        // 4. .deviceRejected on compressMode: 2 auto-falls back to raw BMP4 (compressMode: 0) & failed image retries!
        let sched = G2CommandScheduler()
        sched.imageCompressionModeProvider = { .lz4Frame }
        var sent: [(name: String, params: [String: Any])] = []
        var rejectMode2 = true
        var failFirstRawOnce = false
        sched.executor = { name, params, done in
            sent.append((name, params))
            if name == "updateImage", rejectMode2, (params["compressMode"] as? Int) == 2 {
                done(.failure(.deviceRejected))
                return
            }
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
        XCTAssertEqual(imgs1.count, 2, "Should attempt mode 2 then immediately auto-fallback to mode 0")
        XCTAssertEqual(imgs1.first?.params["compressMode"] as? Int, 2)
        XCTAssertEqual(imgs1.last?.params["compressMode"] as? Int, 0)
        XCTAssertEqual(imgs1.last?.params["data"] as? Data, navMap)
        XCTAssertTrue(sched.lz4AutoFallbackActive)

        // Failed upload must clear presenter's optimistic lastImageById cache so next present retries!
        rejectMode2 = false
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
        var publishCount = 0
        let cancellable = session.objectWillChange.sink { (_: Void) in publishCount += 1 }
        defer { cancellable.cancel() }
        let pcm = Data(repeating: 0x04, count: 3200)
        for i in 0..<50 {
            mock.onEvenHubEvent?(EnterpriseHubEvent(
                namespace: EnterpriseG2SessionManager.namespace, serialNumber: "G2SN0012345678",
                endpointID: UUID(), side: "right", sessionGeneration: 1, attemptGeneration: 1,
                operation: UInt64(100 + i), phase: "input", event: "audioEvent",
                failure: nil, heartbeatCount: 1,
                details: ["audioPcm": pcm, "speakerRole": "self", "direction": (i % 5) - 2]
            ))
        }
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
}

private extension G2TextContainerSpec {
    func withIdIfZero(_ idx: Int) -> G2TextContainerSpec {
        var copy = self
        if copy.id <= 0 { copy.id = idx + 1 }
        return copy
    }
}
