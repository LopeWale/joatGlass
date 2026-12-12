// Comprehensive test suite for Enterprise G2 Direct BLE, License validation,
// G2CommandScheduler, GlassWorkspacePresenter / GlassTemplates,
// EnterpriseGlassesLink, GlassesLinkMultiplexer, and PhoneToolBelt containers.
//
// Run directly via:
//   DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer xcrun swift \
//     tests/ios/test_enterprise_g2_hmi.swift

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
        .appendingPathComponent("joat_test_enterprise_\(ProcessInfo.processInfo.processIdentifier)")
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
    let outBinary = tempDir.appendingPathComponent("enterprise_g2_runner")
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
        fputs("Failed to invoke swiftc: \(error)\n", stderr)
        exit(1)
    }
    if compile.terminationStatus != 0 {
        exit(compile.terminationStatus)
    }

    let sim = Process()
    sim.executableURL = URL(fileURLWithPath: "/usr/bin/xcrun")
    sim.arguments = ["simctl", "spawn", resolveSimulatorUDID(env: env), outBinary.path]
    sim.environment = env
    do {
        try sim.run()
        sim.waitUntilExit()
    } catch {
        fputs("Failed to run simctl spawn: \(error)\n", stderr)
        exit(1)
    }
    exit(sim.terminationStatus)
}

#else

private var failures = 0
private var assertions = 0

private func expect(_ condition: @autoclosure () -> Bool, _ message: String) {
    assertions += 1
    if !condition() {
        failures += 1
        fputs("FAIL: \(message)\n", stderr)
    }
}

private func expectEqual<T: Equatable>(_ lhs: T, _ rhs: T, _ message: String) {
    assertions += 1
    if lhs != rhs {
        failures += 1
        fputs("FAIL: \(message) — got \(lhs), expected \(rhs)\n", stderr)
    }
}

@MainActor
private final class MockG2NativeSDK: G2NativeSDKProtocol {
    var onEvent: ((EnterpriseConnectionEvent) -> Void)?
    var onBusinessEvent: ((EnterpriseBusinessFrameEvent) -> Void)?
    var onEvenHubEvent: ((EnterpriseHubEvent) -> Void)?
    var onOtaEvent: ((EnterpriseOtaProgressEvent) -> Void)?

    var scanCalls = 0
    var stopScanCalls = 0
    var connectCalls: [(String, UUID?, UUID?)] = []
    var disconnectCalls = 0
    var syncTimeCalls = 0
    var autoCompleteSyncTime = true
    var autoCompleteHubCommands = true
    var failNextHubCommandWithBusyOnce = false
    var sentHubCommands: [(name: String, parameters: [String: Any])] = []
    var pendingHubCompletions: [(Result<[String: Any], EnterpriseCommandError>) -> Void] = []

    func updateLicensesData(_ jsonData: Data) throws {}

    func scan() { scanCalls += 1 }
    func stopScan() { stopScanCalls += 1 }

    func connectG2(serialNumber: String, leftEndpoint: UUID?, rightEndpoint: UUID?) {
        connectCalls.append((serialNumber, leftEndpoint, rightEndpoint))
    }

    func disconnect() {
        disconnectCalls += 1
    }

    func syncTime(completion: @escaping (Result<Void, Error>) -> Void) {
        syncTimeCalls += 1
        if autoCompleteSyncTime {
            completion(.success(()))
        }
    }

    func executeEvenHubCommand(
        name: String,
        parameters: [String: Any],
        completion: @escaping (Result<[String: Any], EnterpriseCommandError>) -> Void
    ) {
        sentHubCommands.append((name, parameters))
        if failNextHubCommandWithBusyOnce {
            failNextHubCommandWithBusyOnce = false
            completion(.failure(.busy))
            return
        }
        if autoCompleteHubCommands {
            completion(.success(["ok": true]))
        } else {
            pendingHubCompletions.append(completion)
        }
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

private func waitAsync(_ seconds: TimeInterval) async {
    try? await Task.sleep(nanoseconds: UInt64(max(0.005, seconds) * 1_000_000_000))
}

@MainActor
private func testLicenseStoreValidation() {
    let sig64 = Data(repeating: 0xAB, count: 64).base64EncodedString()
    let validV1 = """
    {
      "format": "enterprise-sdk-license-v1",
      "app_id": "com.joat.brain",
      "licenses": [
        { "sn": "G2SN0012345678", "signature": "\(sig64)" }
      ]
    }
    """.data(using: .utf8)!

    let summary = try? EnterpriseLicenseStore.validate(jsonData: validV1, expectedBundleID: "com.joat.brain")
    expect(summary != nil, "Validates v1 license JSON")
    expectEqual(summary?.appID, "com.joat.brain", "Extracts app_id")
    expectEqual(summary?.serialNumbers, ["G2SN0012345678"], "Extracts SN")
    expectEqual(summary?.matchesExpectedBundleID, true, "Matches com.joat.brain")
    expectEqual(EnterpriseLicenseStore.maskSerial("G2SN0012345678"), "G2S…5678", "Masks serial number")

    let otherAppV0 = """
    {
      "schema_version": 1,
      "app_id": "com.other.app",
      "proofs": [
        { "sn": "G2SN0099990000", "signature": "\(sig64)" }
      ]
    }
    """.data(using: .utf8)!
    let v0Summary = try? EnterpriseLicenseStore.validate(jsonData: otherAppV0, expectedBundleID: "com.joat.brain")
    expectEqual(v0Summary?.matchesExpectedBundleID, false, "Flags mismatched bundle ID")

    // Reject duplicate keys
    let dupKeys = """
    {"format":"enterprise-sdk-license-v1","format":"enterprise-sdk-license-v1","app_id":"com.joat.brain","licenses":[]}
    """.data(using: .utf8)!
    expect((try? EnterpriseLicenseStore.validate(jsonData: dupKeys)) == nil, "Rejects duplicate JSON keys")

    // Reject invalid signature length (!= 64 bytes)
    let badSig = Data(repeating: 0x01, count: 32).base64EncodedString()
    let invalidSigJSON = """
    {"format":"enterprise-sdk-license-v1","app_id":"com.joat.brain","licenses":[{"sn":"G2SN12345678","signature":"\(badSig)"}]}
    """.data(using: .utf8)!
    expect((try? EnterpriseLicenseStore.validate(jsonData: invalidSigJSON)) == nil, "Rejects 32-byte signature")

    // Reject duplicate SN
    let dupSN = """
    {"format":"enterprise-sdk-license-v1","app_id":"com.joat.brain","licenses":[{"sn":"G2SN1","signature":"\(sig64)"},{"sn":"G2SN1","signature":"\(sig64)"}]}
    """.data(using: .utf8)!
    expect((try? EnterpriseLicenseStore.validate(jsonData: dupSN)) == nil, "Rejects duplicate serial numbers")

    // Reject empty data
    expect((try? EnterpriseLicenseStore.validate(jsonData: Data())) == nil, "Rejects empty data")
}

@MainActor
private func testCommandSchedulerCoalescingDedupeAndBusyRetry() async {
    let scheduler = G2CommandScheduler()
    var executed: [(name: String, params: [String: Any])] = []
    var inFlightCompletion: ((Result<[String: Any], EnterpriseCommandError>) -> Void)?
    var manualHold = true
    var failNextWithBusy = false

    scheduler.executor = { name, params, completion in
        executed.append((name, params))
        if failNextWithBusy {
            failNextWithBusy = false
            completion(.failure(.busy))
            return
        }
        if manualHold {
            inFlightCompletion = completion
        } else {
            completion(.success(["ok": true]))
        }
    }

    scheduler.setReady(true)
    scheduler.enqueuePage(name: "createPage", parameters: ["widgetId": G2DisplayLimits.widgetId])
    expectEqual(executed.count, 1, "Starts createPage immediately")
    expect(scheduler.inFlight, "Tracks single-flight inFlight == true")

    // Burst text updates while createPage is in flight -> should coalesce to newest text only
    scheduler.enqueueTextUpdate(containerId: 3, containerName: "main", content: "first", textColor: 4)
    scheduler.enqueueTextUpdate(containerId: 3, containerName: "main", content: "second", textColor: 4)
    scheduler.enqueueTextUpdate(containerId: 3, containerName: "main", content: "third", textColor: 4)
    expectEqual(executed.count, 1, "Does not fire updateText while createPage is in flight")

    manualHold = false
    inFlightCompletion?(.success(["ok": true]))
    await waitAsync(0.05)

    expectEqual(executed.count, 2, "Sends exactly 1 coalesced updateText after createPage")
    expectEqual(executed[1].name, "updateText", "Second command is updateText")
    expectEqual(executed[1].params["content"] as? String, "third", "Coalesced to newest content")

    // Test .busy retry
    failNextWithBusy = true
    scheduler.enqueueTextUpdate(containerId: 3, containerName: "main", content: "retry-ok", textColor: 4)
    await waitAsync(0.20)
    let retryContents = executed.filter { $0.name == "updateText" }.compactMap { $0.params["content"] as? String }
    expect(retryContents.filter { $0 == "retry-ok" }.count == 2, "Retries .busy once and succeeds")

    // Test image hash dedupe and >= 110ms pacing
    let bmpA = G2BMP4Encoder.encode4BitLevels([UInt8](repeating: 3, count: 200 * 100), width: 200, height: 100)!
    let bmpB = G2BMP4Encoder.encode4BitLevels([UInt8](repeating: 9, count: 200 * 100), width: 200, height: 100)!
    let countBeforeImg = executed.count
    scheduler.enqueueImageUpdate(containerId: 20, containerName: "navmap", bmp4Data: bmpA)
    scheduler.enqueueImageUpdate(containerId: 20, containerName: "navmap", bmp4Data: bmpA) // identical hash -> deduped
    await waitAsync(0.01)
    expectEqual(executed.count - countBeforeImg, 1, "Deduplicates identical BMP4 image hash")

    let tStart = Date()
    scheduler.enqueueImageUpdate(containerId: 20, containerName: "navmap", bmp4Data: bmpB)
    await waitAsync(0.01)
    expectEqual(executed.count - countBeforeImg, 1, "Holds second distinct image inside 110ms window")
    await waitAsync(0.13)
    expectEqual(executed.count - countBeforeImg, 2, "Sends distinct image after 110ms gap")
    _ = tStart

    scheduler.enqueueAudioControl(enabled: true)
    await waitAsync(0.03)
    expect(scheduler.audioEnabled, "audioControl(true) updates audioEnabled")
}

@MainActor
private func testGlassWorkspacePresenterAndTemplates() async {
    let scheduler = G2CommandScheduler()
    var sent: [(name: String, params: [String: Any])] = []
    scheduler.executor = { name, params, completion in
        sent.append((name, params))
        completion(.success(["ok": true]))
    }
    scheduler.setReady(true)

    let presenter = GlassWorkspacePresenter(scheduler: scheduler)
    let longText = String(repeating: "A", count: 1_250)
    let page1 = GlassTemplates.liveVoiceAndNotes(
        status: "JOAT · Ready",
        cueOrToolBand: "Tool running",
        mainText: longText,
        hint: "tap: menu"
    )
    presenter.present(page1)
    await waitAsync(0.05)

    expectEqual(sent.first?.name, "createPage", "First present emits createPage")
    let textObjs = sent.first?.params["textObjects"] as? [[String: Any]] ?? []
    let streamInit = textObjs.first(where: { ($0["containerId"] as? Int) == 3 })?["content"] as? String ?? ""
    expect(streamInit.utf8.count <= G2DisplayLimits.maxCreateTextBytes, "createPage caps text <= 999B")
    let followUpUpdate = sent.dropFirst().first { $0.name == "updateText" && ($0.params["containerId"] as? Int) == 3 }
    expect((followUpUpdate?.params["content"] as? String)?.utf8.count == 1_250, "Follow-up updateText delivers full >999B text")

    // Same layout diff -> updateText, NOT rebuildPage
    let beforeUpdateCount = sent.count
    let page1Updated = GlassTemplates.liveVoiceAndNotes(
        status: "JOAT · Ready",
        cueOrToolBand: "Tool running",
        mainText: "Updated short reply",
        hint: "tap: menu"
    )
    presenter.present(page1Updated)
    await waitAsync(0.03)
    expectEqual(sent.last?.name, "updateText", "Same layout uses updateText instead of rebuildPage")
    expect(sent.count > beforeUpdateCount, "Emitted diff updateText")

    // Push modal -> stage background present without clobbering modal -> popModal restores staged workspace
    let modal = GlassTemplates.approvalModal(
        title: "Confirm Send",
        body: "Send message to Mom?",
        hint: "tap: confirm · double: cancel"
    )
    presenter.pushModal(modal)
    await waitAsync(0.03)
    expect(presenter.modalActive, "modalActive == true after pushModal")
    expectEqual(sent.last?.name, "rebuildPage", "pushModal rebuilds screen for modal")

    let backgroundUpdate = GlassTemplates.detailCard(
        title: "Background Card",
        subtitle: "Staged",
        body: "Should appear after modal pops",
        hint: "tap: ok"
    )
    let sentDuringModal = sent.count
    presenter.present(backgroundUpdate)
    await waitAsync(0.03)
    expectEqual(sent.count, sentDuringModal, "Background present does not clobber active modal")

    presenter.popModal()
    await waitAsync(0.03)
    expect(!presenter.modalActive, "modalActive == false after popModal")
    expectEqual(presenter.activeSpec?.textContainers.first?.content, "Background Card", "popModal restores staged workspace")

    // Exercise remaining templates & bounds enforcement
    let oversetMenu = (1...14).map { G2MenuItemSpec(itemId: $0, itemName: String(repeating: "M", count: 45)) }
    let home = GlassTemplates.homeDashboard(
        status: "JOAT", tabs: ["Planner", "News"], activeTabLabel: "Planner", body: "No events", hint: "tap", menuItems: oversetMenu
    ).validated()
    expect(home.menuItems.count <= G2DisplayLimits.maxMenuItems, "Menu capped <= 10 items")
    expect((home.menuItems.first?.itemName.utf8.count ?? 99) <= G2DisplayLimits.maxMenuLabelBytes, "Menu label capped <= 31B")

    let listPage = GlassTemplates.listOrSplitInspector(
        title: "Inbox", previewCard: "From: Alice", items: (1...25).map { "Row \($0) " + String(repeating: "x", count: 80) }, hint: "scroll"
    ).validated()
    expectEqual(listPage.listContainers.first?.items.count, G2DisplayLimits.maxListItems, "List capped <= 20 items")
    expect((listPage.listContainers.first?.items.first?.utf8.count ?? 99) <= G2DisplayLimits.maxListItemBytes, "List item capped <= 63B")

    let bmp = G2BMP4Encoder.encode4BitLevels([UInt8](repeating: 4, count: 200 * 100), width: 200, height: 100)
    let navPage = GlassTemplates.navigationGuidance(
        status: "Walking", primary: "Turn right", secondary: "120 m", etaFooter: "4 min", mapBMP4: bmp
    ).validated()
    expectEqual(navPage.imageContainers.count, 1, "navigationGuidance attaches BMP4 image container")

    let termPage = GlassTemplates.agentTerminalDeck(
        header: "Claude", rosterBar: "[Claude] Codex", podText: "Running tests", streamDim: "old", streamBright: "new", footer: "tap", menuItems: []
    ).validated()
    expectEqual(termPage.textContainers.count, 6, "agentTerminalDeck builds 6 text containers")
}

@MainActor
private func testSessionManagerLinkMultiplexerAndToolBelt() async {
    let sig64 = Data(repeating: 0xCD, count: 64).base64EncodedString()
    let licenseJSON = """
    {"format":"enterprise-sdk-license-v1","app_id":"com.joat.brain","licenses":[{"sn":"G2SN0012345678","signature":"\(sig64)"}]}
    """.data(using: .utf8)!

    let tmpDir = FileManager.default.temporaryDirectory
        .appendingPathComponent("joat_ent_lic_\(ProcessInfo.processInfo.processIdentifier)")
    try? FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: tmpDir) }

    let store = EnterpriseLicenseStore(documentsDirectory: tmpDir, bundle: .main)
    _ = try? store.saveImportedLicense(jsonData: licenseJSON)

    let mockSDK = MockG2NativeSDK()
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
    expect(session.licenseSummary != nil, "Session loaded imported license")

    // Drive dual-temple ready -> auto pre-page syncTime -> isReady
    let leftID = UUID()
    let rightID = UUID()
    mockSDK.onEvent?(EnterpriseConnectionEvent(
        namespace: EnterpriseG2SessionManager.namespace,
        serialNumber: "G2SN0012345678",
        side: .left,
        endpointID: leftID,
        sessionGeneration: 1,
        attemptGeneration: 1,
        phase: .ready,
        failure: nil
    ))
    expect(!session.isReady, "Single side ready does not mark dual-temple session ready")

    mockSDK.onEvent?(EnterpriseConnectionEvent(
        namespace: EnterpriseG2SessionManager.namespace,
        serialNumber: "G2SN0012345678",
        side: .right,
        endpointID: rightID,
        sessionGeneration: 1,
        attemptGeneration: 1,
        phase: .ready,
        failure: nil
    ))
    await waitAsync(0.05)
    expectEqual(mockSDK.syncTimeCalls, 1, "Auto syncTime runs before page creation on dual-temple ready")
    expect(session.isReady, "Session becomes ready after syncTime completes")

    // Wire EnterpriseGlassesLink + LoopbackServer via GlassesLinkMultiplexer into Brain
    let enterpriseLink = EnterpriseGlassesLink(session: session)
    let loopbackServer = LoopbackServer()
    let multiplexer = GlassesLinkMultiplexer(
        enterprise: enterpriseLink,
        loopback: loopbackServer,
        settings: .shared
    )

    let originalTransport = JOATSettings.shared.enterprise.transportChoice
    defer { JOATSettings.shared.enterprise.transportChoice = originalTransport }
    JOATSettings.shared.enterprise.transportChoice = .enterprise

    var connectedCallbackCount = 0
    multiplexer.onPluginConnected = { connectedCallbackCount += 1 }
    var receivedAudioFrames: [[Int16]] = []
    multiplexer.onAudio = { receivedAudioFrames.append($0) }
    var receivedUplinks: [(String, [String: Any], String)] = []
    multiplexer.onUplink = { receivedUplinks.append(($0, $1, $2)) }

    func sendFrame(_ kind: String, _ payload: [String: Any] = [:]) {
        var frame = payload
        frame["kind"] = kind
        multiplexer.send(frame)
    }

    // Home dashboard should route to EnterpriseGlassesLink -> mockSDK createPage
    sendFrame("hud.rebuild")
    sendFrame("hud.panel", [
        "tab": "planner",
        "rows": ["Standup at 10am"],
        "activate": true,
    ])
    await waitAsync(0.05)
    expect(mockSDK.sentHubCommands.contains { $0.name == "createPage" }, "Multiplexer routes home.state to Enterprise createPage")
    expect(multiplexer.usingEnterpriseTransport, "usingEnterpriseTransport == true in .enterprise mode")

    // Switch to evenHub -> routes away from EnterpriseGlassesLink
    JOATSettings.shared.enterprise.transportChoice = .evenHub
    let countBeforeLoopback = mockSDK.sentHubCommands.count
    sendFrame("hud.status", ["text": "Loopback test"])
    await waitAsync(0.02)
    expect(!multiplexer.usingEnterpriseTransport, "usingEnterpriseTransport == false in .evenHub mode")
    expectEqual(mockSDK.sentHubCommands.count, countBeforeLoopback, "evenHub mode does not send to Enterprise SDK")
    JOATSettings.shared.enterprise.transportChoice = .enterprise

    // Zero-hop PCM audio frame: warm all-zero frame skipped, real non-zero frame forwarded
    let zeroPCM = Data(count: 320)
    mockSDK.onEvenHubEvent?(EnterpriseHubEvent(
        namespace: EnterpriseG2SessionManager.namespace,
        serialNumber: "G2SN0012345678",
        endpointID: leftID,
        side: "left",
        sessionGeneration: 1,
        attemptGeneration: 1,
        operation: 1,
        phase: "completed",
        event: "audioEvent",
        failure: nil,
        heartbeatCount: 1,
        details: ["audioPcm": zeroPCM, "speakerRole": "wearer"]
    ))
    await waitAsync(0.02)
    expectEqual(receivedAudioFrames.count, 0, "Skips initial all-zero warm frame")

    var nonZeroSamples = [Int16](repeating: 420, count: 160)
    let realPCM = nonZeroSamples.withUnsafeBytes { Data($0) }
    mockSDK.onEvenHubEvent?(EnterpriseHubEvent(
        namespace: EnterpriseG2SessionManager.namespace,
        serialNumber: "G2SN0012345678",
        endpointID: leftID,
        side: "left",
        sessionGeneration: 1,
        attemptGeneration: 1,
        operation: 2,
        phase: "completed",
        event: "audioEvent",
        failure: nil,
        heartbeatCount: 2,
        details: ["audioPcm": realPCM, "speakerRole": "wearer"]
    ))
    await waitAsync(0.02)
    expectEqual(receivedAudioFrames.count, 1, "Forwards non-zero 16kHz PCM frame to Brain/Transcriber")
    expectEqual(receivedAudioFrames.first?.count, 160, "Delivers exact 160 Int16 samples")
    expectEqual(session.lastSpeakerRole, "wearer", "Records speakerRole")

    // Ring source & 0x04/0x80 business frames
    let bizBefore = BleDiagnostics.shared.enterpriseBusinessFrames
    mockSDK.onBusinessEvent?(EnterpriseBusinessFrameEvent(
        serialNumber: "G2SN0012345678",
        side: .right,
        endpointID: rightID,
        sessionGeneration: 1,
        attemptGeneration: 1,
        serviceRaw: 0x04,
        payload: Data([0x01, 0x02])
    ))
    mockSDK.onBusinessEvent?(EnterpriseBusinessFrameEvent(
        serialNumber: "G2SN0012345678",
        side: .right,
        endpointID: rightID,
        sessionGeneration: 1,
        attemptGeneration: 1,
        serviceRaw: 0x80,
        payload: Data([0x03])
    ))
    mockSDK.onEvenHubEvent?(EnterpriseHubEvent(
        namespace: EnterpriseG2SessionManager.namespace,
        serialNumber: "G2SN0012345678",
        endpointID: rightID,
        side: "right",
        sessionGeneration: 1,
        attemptGeneration: 1,
        operation: 3,
        phase: "completed",
        event: "clickEvent",
        failure: nil,
        heartbeatCount: 3,
        details: ["source": "ring"]
    ))
    await waitAsync(0.02)
    expect(BleDiagnostics.shared.enterpriseBusinessFrames - bizBefore >= 2, "Records 0x04 and 0x80 business frames")
    expectEqual(session.ringGestureCount, 1, "Records source == 'ring' gesture")

    // 2-stage prompt -> confirm modal stack
    sendFrame("prompt.present", [
        "id": "p1",
        "question": "What should I send?",
        "ownerKind": "messages",
        "ownerId": "m1",
        "binding": "b1",
        "gen": "1",
    ])
    sendFrame("confirm.request", [
        "actionId": "a1",
        "challengeId": "c1",
        "payloadDigest": "Send 'On my way' to Mom",
        "previewDigest": "iMessage -> Mom",
    ])
    await waitAsync(0.03)
    expect(enterpriseLink.presenter.modalActive, "confirm.request pushes modal onto GlassWorkspacePresenter")

    sendFrame("confirm.cancel", ["actionId": "a1"])
    await waitAsync(0.03)
    expect(!enterpriseLink.presenter.modalActive, "confirm.cancel pops modal stack")

    // Navigation route + BMP4 + navigation.state uplink
    let routePts: [[String: Any]] = [
        ["lat": 41.8826, "lon": -87.6226],
        ["lat": 41.8840, "lon": -87.6210],
    ]
    sendFrame("navigation.view", [
        "sessionId": "nav-1",
        "navigation": [
            "primary": "Coffee Shop",
            "secondary": "Walking · 2 min",
            "hint": "menu: mode",
            "mode": "walking",
        ],
    ])
    sendFrame("navigation.route", [
        "sessionId": "nav-1",
        "routeId": "r-1",
        "revision": 1,
        "etaMinutes": 3.0,
        "plan": [
            "mode": "walking",
            "totalDistanceM": 220.0,
            "geometry": routePts,
            "steps": [["alongM": 0.0, "instruction": "Head north", "maneuver": "straight"]],
        ],
    ])
    sendFrame("navigation.fix", [
        "sessionId": "nav-1",
        "latitude": 41.8826,
        "longitude": -87.6226,
        "speed": 1.4,
    ])
    await waitAsync(0.06)
    expect(receivedUplinks.contains { $0.0 == "navigation.state" }, "EnterpriseGlassesLink emits navigation.state uplink")

    // PhoneToolBelt tool #33 present_glass_container + onToolLifecycle
    let brain = Brain(
        server: loopbackServer,
        stt: Transcriber(),
        shadow: nil,
        voice: Voice(),
        multiplexer: multiplexer
    )
    guard let belt = brain.toolBelt else {
        expect(false, "brain.toolBelt should be initialized")
        return
    }
    expect(belt.tools.contains { $0.name == "present_glass_container" }, "PhoneToolBelt exposes present_glass_container")
    var lifecycleEvents: [ToolLifecycleEvent] = []
    let prevHook = belt.onToolLifecycle
    belt.onToolLifecycle = { ev in
        lifecycleEvents.append(ev)
        prevHook?(ev)
    }

    let outcome = await belt.execute(
        name: "present_glass_container",
        arguments: [
            "title": "Build Status",
            "subtitle": "CI Pipeline",
            "body": "All 11 suites green",
            "hint": "tap: dismiss",
        ]
    )
    let hasBuildStatusCard: Bool = {
        if case .detailCard(let title, _, _, _) = outcome.glassContainer?.kind {
            return title == "Build Status"
        }
        return false
    }()
    expect(hasBuildStatusCard, "present_glass_container returns PhoneToolOutcome.glassContainer")
    expect(lifecycleEvents.contains {
        if case .started(name: "present_glass_container", _) = $0 { return true }
        return false
    }, "onToolLifecycle fires for tool execution")

    func makeHubEvent(phase: String, heartbeatCount: UInt32, event: String?, details: [String: Any] = [:]) -> EnterpriseHubEvent {
        EnterpriseHubEvent(
            namespace: EnterpriseG2SessionManager.namespace,
            serialNumber: "G2SN0012345678",
            endpointID: UUID(),
            side: "left",
            sessionGeneration: 1,
            attemptGeneration: 1,
            operation: UInt64(heartbeatCount),
            phase: phase,
            event: event,
            failure: nil,
            heartbeatCount: heartbeatCount,
            details: details
        )
    }

    // E2E Home overview + 5-tab "> Reminders" swipe + Title-Case capmenu + Wake recovery
    let createCountAtBoot = mockSDK.sentHubCommands.filter { $0.name == "createPage" }.count
    expectEqual(createCountAtBoot, 1, "E2E boot emits exactly 1 createPage")
    mockSDK.onEvenHubEvent?(makeHubEvent(phase: "active", heartbeatCount: 2, event: "scrollDown"))
    await waitAsync(0.03)
    let tabUpdates = mockSDK.sentHubCommands.filter {
        $0.name == "updateText" && ($0.parameters["containerName"] as? String) == "tabs"
    }
    let lastTabs = (tabUpdates.last?.parameters["content"] as? String) ?? ""
    expect(lastTabs.contains("> Reminders"), "5-tab swipe highlights '> Reminders' (got: \(lastTabs))")

    let origBrainUplink = multiplexer.onUplink
    multiplexer.onUplink = { kind, obj, raw in
        receivedUplinks.append((kind, obj, raw))
        origBrainUplink?(kind, obj, raw)
    }

    mockSDK.onEvenHubEvent?(makeHubEvent(phase: "active", heartbeatCount: 3, event: "menuItemClick", details: ["itemId": UInt64(103)]))
    await waitAsync(0.02)
    expect(receivedUplinks.contains { kind, obj, _ in
        guard kind == "input",
              let ev = obj["event"] as? [String: Any],
              (ev["containerName"] as? String) == "capmenu",
              (ev["selectedName"] as? String) == "Reminders",
              let req = ev["requestId"] as? String, !req.isEmpty else { return false }
        return true
    }, "menuItemClick 103 emits Title-Case 'Reminders' with requestId")

    let createsBeforeSleep = mockSDK.sentHubCommands.filter { $0.name == "createPage" }.count
    mockSDK.onEvenHubEvent?(makeHubEvent(phase: "closed", heartbeatCount: 4, event: "timeoutPageExit"))
    await waitAsync(0.02)
    mockSDK.onEvenHubEvent?(makeHubEvent(phase: "active", heartbeatCount: 5, event: "menuStartup"))
    await waitAsync(0.03)
    let createsAfterWake = mockSDK.sentHubCommands.filter { $0.name == "createPage" }.count
    expect(createsAfterWake > createsBeforeSleep, "menuStartup after timeoutPageExit re-creates JOAT Home page")

    _ = connectedCallbackCount
}

func runEntry() {
    let sema = DispatchSemaphore(value: 0)
    Task { @MainActor in
        testLicenseStoreValidation()
        await testCommandSchedulerCoalescingDedupeAndBusyRetry()
        await testGlassWorkspacePresenterAndTemplates()
        await testSessionManagerLinkMultiplexerAndToolBelt()
        sema.signal()
    }
    while sema.wait(timeout: .now()) == .timedOut {
        RunLoop.main.run(until: Date().addingTimeInterval(0.01))
    }

    if failures > 0 {
        fputs("FAILED: \(failures) of \(assertions) enterprise G2 HMI assertions failed.\n", stderr)
        exit(1)
    }
    print("PASS: all \(assertions) iOS enterprise G2 HMI, BMP4, scheduler, multiplexer, and container assertions succeeded.")
}
#endif

runEntry()
