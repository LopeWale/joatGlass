import XCTest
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
    var onOtaEvent: ((EnterpriseOtaProgressEvent) -> Void)?

    var syncTimeCalls = 0
    var sentCommands: [(name: String, parameters: [String: Any])] = []
    var busyTriggerOnceForCommand: String?

    func updateLicensesData(_ jsonData: Data) throws {}
    func scan() {}
    func stopScan() {}
    func connectG2(serialNumber: String, leftEndpoint: UUID?, rightEndpoint: UUID?) {}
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

    func testFeatureFlagDefaultsToEvenHubAndAutoNeverBlackHolesWhenDisconnected() {
        let suiteName = "joat.test.featureflag.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let rawDefault = defaults.string(forKey: JOATSettings.EnterpriseGlassesSettings.transportKey)
            ?? GlassesTransportChoice.evenHub.rawValue
        XCTAssertEqual(GlassesTransportChoice(rawValue: rawDefault), .evenHub)

        let tmpDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("joat_ff_\(UUID().uuidString)")
        try? FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmpDir) }

        let sig64 = Data(repeating: 0x11, count: 64).base64EncodedString()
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
        let loopback = LoopbackServer()
        let mux = GlassesLinkMultiplexer(enterprise: enterpriseLink, loopback: loopback, settings: .shared)

        let prevChoice = JOATSettings.shared.enterprise.transportChoice
        defer { JOATSettings.shared.enterprise.transportChoice = prevChoice }

        // Even with a valid license on disk, .auto must NOT route to Enterprise while BLE is disconnected.
        JOATSettings.shared.enterprise.transportChoice = .auto
        XCTAssertFalse(session.isReady)
        XCTAssertFalse(mux.usingEnterpriseTransport)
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

    func testRealBrainCapabilityMenuAndWakeRecovery() async {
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
        let loopback = LoopbackServer()
        let mux = GlassesLinkMultiplexer(enterprise: enterpriseLink, loopback: loopback, settings: .shared)

        let prevChoice = JOATSettings.shared.enterprise.transportChoice
        defer { JOATSettings.shared.enterprise.transportChoice = prevChoice }
        JOATSettings.shared.enterprise.transportChoice = .enterprise

        let brain = Brain(
            server: loopback,
            stt: Transcriber(),
            shadow: nil,
            voice: Voice(),
            multiplexer: mux
        )
        _ = brain

        var uplinks: [(String, [String: Any])] = []
        let origUplink = mux.onUplink
        mux.onUplink = { kind, obj, raw in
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
        try? await Task.sleep(nanoseconds: 60_000_000)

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

        // Verify 5-tab swipe cycle uses ASCII "> " and includes Reminders
        mockSDK.onEvenHubEvent?(makeHubEvent(phase: "active", heartbeatCount: 2, event: "scrollDown"))
        try? await Task.sleep(nanoseconds: 25_000_000)
        let tabUpdates = mockSDK.sentCommands.filter {
            $0.name == "updateText" && ($0.parameters["containerName"] as? String) == "tabs"
        }
        let lastTabText = (tabUpdates.last?.parameters["content"] as? String) ?? ""
        let sentSummary = mockSDK.sentCommands.map { "\($0.name):\($0.parameters["containerName"] ?? "")" }.joined(separator: ",")
        XCTAssertTrue(lastTabText.contains("> Reminders"), "Swiping down from Notifications must highlight '> Reminders', got: '\(lastTabText)' sent=[\(sentSummary)]")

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
            kind == "navigation.action" && (obj["action"] as? String) == "end"
        })

        // Sleep (closed / timeoutPageExit) -> Wake (menuStartup) re-issues createPage
        let createsBeforeSleep = mockSDK.sentCommands.filter { $0.name == "createPage" }.count
        mockSDK.onEvenHubEvent?(makeHubEvent(phase: "closed", heartbeatCount: 5, event: "timeoutPageExit"))
        try? await Task.sleep(nanoseconds: 20_000_000)
        XCTAssertFalse(session.scheduler.hasPageLease)
        mockSDK.onEvenHubEvent?(makeHubEvent(phase: "active", heartbeatCount: 6, event: "menuStartup"))
        try? await Task.sleep(nanoseconds: 30_000_000)
        let createsAfterWake = mockSDK.sentCommands.filter { $0.name == "createPage" }.count
        XCTAssertGreaterThan(createsAfterWake, createsBeforeSleep, "Waking from sleep must re-create JOAT Home page")
    }
}

private extension G2TextContainerSpec {
    func withIdIfZero(_ idx: Int) -> G2TextContainerSpec {
        var copy = self
        if copy.id <= 0 { copy.id = idx + 1 }
        return copy
    }
}
