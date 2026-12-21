// Comprehensive test suite for Enterprise G2 Direct BLE, License validation,
// G2CommandScheduler, GlassWorkspacePresenter / GlassTemplates,
// EnterpriseGlassesLink, and PhoneToolBelt containers.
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
        "-j", "8",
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
    var failNextAudioWithNotReadyCount = 0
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
        if name == "audioControl",
           (parameters["enabled"] as? Bool) == true,
           failNextAudioWithNotReadyCount > 0 {
            failNextAudioWithNotReadyCount -= 1
            completion(.failure(.notReady))
            return
        }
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

    // Test image hash dedupe and official 100ms image-path pacing floor (`https://hub.evenrealities.com/docs/build/display`:
    // "Each updateImageRawData holds the image path for 100ms... Treat 100ms as a floor").
    let bmpA = G2BMP4Encoder.encode4BitLevels([UInt8](repeating: 3, count: 200 * 100), width: 200, height: 100)!
    let bmpB = G2BMP4Encoder.encode4BitLevels([UInt8](repeating: 9, count: 200 * 100), width: 200, height: 100)!
    let countBeforeImg = executed.count
    scheduler.enqueueImageUpdate(containerId: 20, containerName: "navmap", bmp4Data: bmpA)
    scheduler.enqueueImageUpdate(containerId: 20, containerName: "navmap", bmp4Data: bmpA) // identical hash -> deduped
    await waitAsync(0.01)
    expectEqual(executed.count - countBeforeImg, 1, "Deduplicates identical BMP4 image hash")

    expect(G2CommandScheduler.imageGapSeconds >= 0.100, "Retains JOAT image pacing policy")
    scheduler.enqueueImageUpdate(containerId: 20, containerName: "navmap", bmp4Data: bmpB)
    await waitAsync(0.02)
    expectEqual(executed.count - countBeforeImg, 1, "Holds burst second image inside 100ms pacing window")
    await waitAsync(0.14)
    expectEqual(executed.count - countBeforeImg, 2, "Flushes second distinct image cleanly once 110ms pacing floor elapses")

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
    await waitAsync(0.02)
    expect(!session.isReady, "Temple-only ready does not mark session ready before whole-pair ready")
    mockSDK.onEvent?(EnterpriseConnectionEvent(
        namespace: EnterpriseG2SessionManager.namespace,
        serialNumber: "G2SN0012345678",
        side: nil,
        endpointID: nil,
        sessionGeneration: 1,
        attemptGeneration: 1,
        phase: .ready,
        failure: nil
    ))
    await waitAsync(0.05)
    expectEqual(mockSDK.syncTimeCalls, 1, "Auto syncTime runs before page creation on dual-temple ready")
    expect(session.isReady, "Session becomes ready after syncTime completes")

    // Wire EnterpriseGlassesLink into Brain
    let enterpriseLink = EnterpriseGlassesLink(session: session)


    var connectedCallbackCount = 0
    enterpriseLink.onPluginConnected = { connectedCallbackCount += 1 }
    var receivedAudioFrames: [[Int16]] = []
    enterpriseLink.onAudio = { receivedAudioFrames.append($0) }
    var receivedUplinks: [(String, [String: Any], String)] = []
    enterpriseLink.onUplink = { receivedUplinks.append(($0, $1, $2)) }

    func sendFrame(_ kind: String, _ payload: [String: Any] = [:]) {
        var frame = payload
        frame["kind"] = kind
        enterpriseLink.send(frame)
    }

    // Home dashboard should route to EnterpriseGlassesLink -> mockSDK createPage
    sendFrame("hud.rebuild")
    sendFrame("hud.panel", [
        "tab": "planner",
        "rows": ["Standup at 10am"],
        "activate": true,
    ])
    for _ in 0..<200 where !session.scheduler.isPageActive { await waitAsync(0.01) }
    expect(mockSDK.sentHubCommands.contains { $0.name == "createPage" },
           "EnterpriseGlassesLink routes home.state to createPage (cmds=\(mockSDK.sentHubCommands.map(\.name)) ready=\(session.isReady) lease=\(session.scheduler.hasPageLease))")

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
        phase: "input",
        event: "click",
        failure: nil,
        heartbeatCount: 3,
        details: ["source": "ring", "kind": "system", "pageSessionId": 1]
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
        stt: Transcriber(),
        shadow: nil,
        voice: Voice(),
        enterprise: enterpriseLink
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

    // E2E Home overview + 5-tab "> Reminders" firmware text swipe (0 image uploads!) + Title-Case capmenu + Wake recovery
    let createCountAtBoot = mockSDK.sentHubCommands.filter { $0.name == "createPage" }.count
    expectEqual(createCountAtBoot, 1, "E2E boot emits exactly 1 createPage")
    mockSDK.onEvenHubEvent?(makeHubEvent(phase: "active", heartbeatCount: 1, event: "doubleClick"))
    await waitAsync(0.35)
    // Let artwork already queued by Home drain before counting new uploads.
    // The held-image XCTest covers swiping while that writer is occupied.
    for _ in 0..<150 where session.scheduler.hasPendingWork { await waitAsync(0.01) }
    expect(!session.scheduler.hasPendingWork, "Home artwork drained before measuring cursor updates")
    let imagesBeforeSwipe = mockSDK.sentHubCommands.filter { $0.name == "updateImage" }.count
    mockSDK.onEvenHubEvent?(makeHubEvent(phase: "active", heartbeatCount: 2, event: "scrollDown"))
    await waitAsync(0.15)
    let imagesAfterSwipe = mockSDK.sentHubCommands.filter { $0.name == "updateImage" }.count
    expectEqual(imagesAfterSwipe, imagesBeforeSwipe, "5-tab swipe emits ZERO updateImage commands")
    let tabUpdates = mockSDK.sentHubCommands.filter {
        $0.name == "updateText" && ($0.parameters["containerName"] as? String) == "tab-cursor"
    }
    let lastCursor = (tabUpdates.last?.parameters["content"] as? String) ?? ""
    expectEqual(lastCursor, " \n \n>\n \n ", "5-tab swipe from Reminders moves 'tab-cursor' '>' to row 2 (News)")

    let origBrainUplink = enterpriseLink.onUplink
    enterpriseLink.onUplink = { kind, obj, raw in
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
    for _ in 0..<100 where !(mockSDK.sentHubCommands.filter { $0.name == "createPage" }.count > createsBeforeSleep) { await waitAsync(0.01) }
    let createsAfterWake = mockSDK.sentHubCommands.filter { $0.name == "createPage" }.count
    expect(createsAfterWake > createsBeforeSleep, "menuStartup after synthetic closed phase re-creates JOAT Home page")

    _ = connectedCallbackCount
}

@MainActor
private func testFullSDKAndBrainFeatureContractsEndToEnd() async {
    // The audio retry assertion requires a glasses mic request on pair ready.
    let previousMic = JOATSettings.shared.mic.mode
    JOATSettings.shared.mic.mode = .glasses
    defer { JOATSettings.shared.mic.mode = previousMic }
    let tmpDir = FileManager.default.temporaryDirectory
        .appendingPathComponent("joat-contracts-\(UUID().uuidString)", isDirectory: true)
    try? FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: tmpDir) }

    let sig64 = Data(repeating: 0xAB, count: 64).base64EncodedString()
    let licenseJSON = """
    {"format":"enterprise-sdk-license-v1","app_id":"com.joat.brain","licenses":[{"sn":"G2SN0012345678","signature":"\(sig64)"}]}
    """.data(using: .utf8)!
    let store = EnterpriseLicenseStore(documentsDirectory: tmpDir, bundle: .main)
    _ = try? store.saveImportedLicense(jsonData: licenseJSON)

    let mockSDK = MockG2NativeSDK()
    let session = EnterpriseG2SessionManager(
        licenseStore: store,
        settings: .shared,
        sdkFactory: { _, _, _, onEvent, onBusiness, onHub, onOta in
            mockSDK.onEvent = onEvent
            mockSDK.onBusinessEvent = onBusiness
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

    // 1. Whole-pair ready + audioControl(enabled: true) .notReady retry + device/location uplinks
    mockSDK.failNextAudioWithNotReadyCount = 2
    let leftID = UUID()
    let rightID = UUID()
    mockSDK.onEvent?(EnterpriseConnectionEvent(
        namespace: EnterpriseG2SessionManager.namespace, serialNumber: "G2SN0012345678",
        side: .left, endpointID: leftID, sessionGeneration: 10, attemptGeneration: 1, phase: .ready, failure: nil
    ))
    mockSDK.onEvent?(EnterpriseConnectionEvent(
        namespace: EnterpriseG2SessionManager.namespace, serialNumber: "G2SN0012345678",
        side: .right, endpointID: rightID, sessionGeneration: 10, attemptGeneration: 1, phase: .ready, failure: nil
    ))
    await waitAsync(0.02)
    expect(!session.isReady, "Whole-pair ready required before session.isReady")
    mockSDK.onEvent?(EnterpriseConnectionEvent(
        namespace: EnterpriseG2SessionManager.namespace, serialNumber: "G2SN0012345678",
        side: nil, endpointID: nil, sessionGeneration: 10, attemptGeneration: 1, phase: .ready, failure: nil
    ))
    await waitAsync(0.45)
    expect(session.isReady, "Session becomes ready on side == nil whole-pair event")
    let audioOnAttempts = mockSDK.sentHubCommands.filter {
        $0.name == "audioControl" && ($0.parameters["enabled"] as? Bool) == true
    }.count
    expect(audioOnAttempts >= 3, "audioControl(enabled: true) retries .notReady until 6402 streamTX is notifying (attempts: \(audioOnAttempts))")
    expect(uplinks.contains { $0.0 == "device" }, "onPairReady emits device uplink")

    // 2. Adversarial composite events. The synthetic closed phase below retires the lease.
    // Native timeoutPageExit alone is nonterminal, as covered by EnterpriseG2HMITests.
    func makeHubEvent(phase: String, heartbeatCount: UInt32, event: String?, details: [String: Any] = [:]) -> EnterpriseHubEvent {
        EnterpriseHubEvent(
            namespace: EnterpriseG2SessionManager.namespace,
            serialNumber: "G2SN0012345678",
            endpointID: leftID,
            side: "left",
            sessionGeneration: 10,
            attemptGeneration: 1,
            operation: UInt64(heartbeatCount),
            phase: phase,
            event: event,
            failure: nil,
            heartbeatCount: heartbeatCount,
            details: details
        )
    }
    mockSDK.onEvenHubEvent?(makeHubEvent(phase: "active", heartbeatCount: 2, event: "timeoutPageEnter", details: ["pageSessionId": "sess-1"]))
    await waitAsync(0.02)
    expect(session.scheduler.hasPageLease, "timeoutPageEnter with pageSessionId preserves page lease")
    mockSDK.onEvenHubEvent?(makeHubEvent(phase: "closed", heartbeatCount: 3, event: "timeoutPageExit"))
    await waitAsync(0.02)
    expect(!session.scheduler.hasPageLease, "explicit closed phase supersedes the synthetic timeout event")
    mockSDK.onEvenHubEvent?(makeHubEvent(phase: "active", heartbeatCount: 4, event: "menuStartup"))
    for _ in 0..<100 where !(session.scheduler.hasPageLease) { await waitAsync(0.01) }
    expect(session.scheduler.hasPageLease, "menuStartup restores page lease")

    let createsBeforeFailed = mockSDK.sentHubCommands.filter { $0.name == "createPage" }.count
    mockSDK.onEvenHubEvent?(makeHubEvent(phase: "failed", heartbeatCount: 5, event: nil))
    for _ in 0..<150 where !(mockSDK.sentHubCommands.filter { $0.name == "createPage" }.count > createsBeforeFailed) { await waitAsync(0.01) }
    let createsAfterFailed = mockSDK.sentHubCommands.filter { $0.name == "createPage" }.count
    expect(createsAfterFailed > createsBeforeFailed, "phase == 'failed' auto-recreates active surface")

    // 3. 1-based checkedIndex & menuSubitemResponse serialized with .busy retry
    mockSDK.failNextHubCommandWithBusyOnce = true
    mockSDK.onEvenHubEvent?(makeHubEvent(phase: "active", heartbeatCount: 6, event: "menuSubitemSwitch", details: [
        "parentItemId": UInt64(401),
        "subItemId": UInt64(4012),
    ]))
    await waitAsync(0.15)
    let subResponses = mockSDK.sentHubCommands.filter { $0.name == "menuSubitemResponse" }
    expectEqual(subResponses.count, 2, "menuSubitemResponse retries once on .busy through scheduler")

    // 4. Native PCM "other" 0xFF warmup frame skip + bitwise complement (~raw) polarity + AudioMeter
    let audioLock = NSLock()
    var capturedSamples: [[Int16]] = []
    enterpriseLink.onAudio = { samples in
        audioLock.lock()
        capturedSamples.append(samples)
        audioLock.unlock()
    }
    session.onAudioPCM?(Data([0xFF, 0xFF, 0xFF, 0xFF]), "other", nil)
    await waitAsync(0.03)
    audioLock.lock()
    let countAfterWarmup = capturedSamples.count
    audioLock.unlock()
    expectEqual(countAfterWarmup, 0, "0xFF warmup frame for 'other' is skipped")
    session.onAudioPCM?(Data([0xFE, 0xFF]), "other", nil)
    // Audio is delivered from a background queue, which can take longer on a busy Mac.
    for _ in 0..<200 {
        audioLock.lock()
        let arrived = !capturedSamples.isEmpty
        audioLock.unlock()
        if arrived { break }
        await waitAsync(0.01)
    }
    audioLock.lock()
    let capturedSnapshot = capturedSamples
    audioLock.unlock()
    expectEqual(capturedSnapshot.count, 1, "Non-warmup 'other' PCM frame is delivered")
    expectEqual(capturedSnapshot.first ?? [], [Int16(1)], "'other' PCM applies bitwise complement polarity restoration")
    expectEqual(enterpriseLink.lastGlassesSpeakerRole, "other", "speakerRole updates to 'other'")

    // 5. Real Prompts Stage 1 (prompt-commit + prompt.ack)
    let prompts = Prompts(link: enterpriseLink)
    enterpriseLink.onUplink = { kind, obj, raw in
        uplinks.append((kind, obj))
        if kind == "input",
           let ev = obj["event"] as? [String: Any],
           (ev["containerName"] as? String) == "prompt-commit" {
            prompts.handle(kind: kind, message: obj)
        }
    }
    var promptAnswer: String?
    prompts.ask("Send to whom?", ownerKind: "mail", ownerId: "draft-1", field: "to") { ans in
        promptAnswer = ans
    }
    prompts.heard("Alice")
    await waitAsync(0.02)
    mockSDK.onEvenHubEvent?(makeHubEvent(phase: "active", heartbeatCount: 7, event: "click"))
    await waitAsync(0.03)
    expectEqual(promptAnswer, "Alice", "Real Prompts resolves answer on Stage 1 prompt-commit")
    expect(uplinks.contains { $0.0 == "prompt.ack" && ($0.1["success"] as? Bool) == true }, "prompt-commit emits prompt.ack success=true")

    // 6. Real ConfirmGate Stage 2 (accepted, declined + message-cancel, message-retry)
    let confirm = ConfirmGate(link: enterpriseLink)
    enterpriseLink.onUplink = { kind, obj, raw in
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
    confirm.ask(prompt: "Send email?", payload: "To: Alice", messageUIActionId: "msg-ui-1") { out in
        confirmOutcome = out
    }
    await waitAsync(0.02)
    mockSDK.onEvenHubEvent?(makeHubEvent(phase: "active", heartbeatCount: 8, event: "click"))
    await waitAsync(0.03)
    if case .accepted? = confirmOutcome {
        expect(true, "Real ConfirmGate accepts on Stage 2 confirm")
    } else {
        expect(false, "Expected ConfirmGate.Outcome.accepted, got \(String(describing: confirmOutcome))")
    }

    var cancelOutcome: ConfirmGate.Outcome?
    confirm.ask(prompt: "Cancel send?", payload: "Body", messageUIActionId: "msg-ui-2") { out in
        cancelOutcome = out
    }
    await waitAsync(0.02)
    mockSDK.onEvenHubEvent?(makeHubEvent(phase: "active", heartbeatCount: 9, event: "menuItemClick", details: ["itemId": UInt64(503)]))
    await waitAsync(0.03)
    if case .declined? = cancelOutcome {
        expect(true, "Real ConfirmGate declines on Stage 2 cancel")
    } else {
        expect(false, "Expected ConfirmGate.Outcome.declined")
    }
    expect(uplinks.contains { kind, obj in
        guard kind == "input", let ev = obj["event"] as? [String: Any] else { return false }
        return (ev["containerName"] as? String) == "message-cancel" && (ev["selectedName"] as? String) == "msg-ui-2"
    }, "Stage 2 cancel emits message-cancel uplink for msg-ui-2")

    var retryCalled = false
    var retryOutcome: ConfirmGate.Outcome?
    confirm.ask(prompt: "Retry send?", payload: "Body", diagnosticKind: "messages", messageUIActionId: nil, onRetry: { retryCalled = true }) { out in
        retryOutcome = out
    }
    await waitAsync(0.02)
    mockSDK.onEvenHubEvent?(makeHubEvent(phase: "active", heartbeatCount: 10, event: "menuItemClick", details: ["itemId": UInt64(502)]))
    await waitAsync(0.03)
    expect(retryCalled, "Stage 2 message-retry invokes ConfirmGate onRetry")
    expect(retryOutcome == nil, "Stage 2 retry cancels confirmation without firing .declined")

    // 7. assistant.conversation dismiss & assistant.overlay settle
    enterpriseLink.send(["kind": "assistant.conversation", "operation": "turn", "user": "Hi", "assistant": "Hello"])
    await waitAsync(0.02)
    enterpriseLink.send(["kind": "assistant.conversation", "operation": "dismiss"])
    await waitAsync(0.02)
    enterpriseLink.send(["kind": "assistant.overlay", "operation": "settle", "title": "Done", "body": "Saved", "dismissAfterMs": 40])
    await waitAsync(0.08)

    // 8. Real Reminders productivity.view (due + ack + complete)
    let hud = Hud(link: enterpriseLink)
    let reminders = Reminders(link: enterpriseLink, hud: hud, confirm: confirm)
    _ = reminders
    enterpriseLink.send([
        "kind": "productivity.view",
        "productivity": [
            "domain": "reminders",
            "phase": "due",
            "title": "Take meds",
            "primary": "Now",
            "secondary": "Vitamin D",
            "reminderDueId": "rem-123",
            "reminderDueAttemptId": "att-1",
            "reminderDueGeneration": 1,
        ]
    ])
    await waitAsync(0.02)
    expect(uplinks.contains { $0.0 == "reminder_due.ack" && ($0.1["reminderDueId"] as? String) == "rem-123" }, "Reminder due ack emits reminder_due.ack")
    mockSDK.onEvenHubEvent?(makeHubEvent(phase: "active", heartbeatCount: 11, event: "click"))
    await waitAsync(0.02)
    expect(uplinks.contains { $0.0 == "reminder_due.complete" && ($0.1["reminderDueId"] as? String) == "rem-123" }, "Reminder due complete emits reminder_due.complete")

    // 9. Real Cards 1:1 floating NotificationCard + ZERO bleed into News + static home-bot (0 updateImage on swipe)
    //    + 1:1 JOAT overlay (no gesture footer, cut Home underlay, working glyph on JOAT row) + reply draft
    enterpriseLink.send([
        "kind": "hud.panel",
        "tab": "news",
        "revision": 1,
        "rows": ["[5m] Reuters: Tech stocks rally", "[12m] BBC: Space launch set"],
    ])
    enterpriseLink.send(["kind": "hud.rebuild"])
    await waitAsync(0.20)
    let cards = Cards(link: enterpriseLink, defaults: .standard)
    cards.post(source: "Slack", channel: "dm", summary: "Alice", body: "Ping", originId: "card-\(UUID().uuidString)")
    await waitAsync(0.08)
    let notifCmd = mockSDK.sentHubCommands.last { cmd in
        guard cmd.name == "rebuildPage" || cmd.name == "createPage",
              let texts = cmd.parameters["textObjects"] as? [[String: Any]] else { return false }
        return texts.contains { ($0["containerName"] as? String) == "note-frame" }
    }
    expect(notifCmd != nil, "Cards.post pops 1:1 floating NotificationCard (note-frame)")
    let notifTexts = (notifCmd?.parameters["textObjects"] as? [[String: Any]]) ?? []
    expect(notifTexts.contains { ($0["containerName"] as? String) == "note-head" }, "NotificationCard includes note-head")
    expect(notifTexts.contains { ($0["containerName"] as? String) == "note-meta" }, "NotificationCard includes right-aligned note-meta")
    expect(notifTexts.contains { ($0["containerName"] as? String) == "note-body" && ($0["isEventCapture"] as? Bool) == true }, "NotificationCard note-body owns input capture")
    let noteFrameH = (notifTexts.first { ($0["containerName"] as? String) == "note-frame" }?["height"] as? Int) ?? 999
    expect(noteFrameH < 120, "1-line NotificationCard hugs content height (~70px), got \(noteFrameH)")
    // Close notification popup and swipe to News -> must show ONLY News, zero notification bleed & zero image uploads!
    mockSDK.onEvenHubEvent?(makeHubEvent(phase: "active", heartbeatCount: 11, event: "doubleClick"))
    await waitAsync(0.35)
    let imgsBeforeNews = mockSDK.sentHubCommands.filter { $0.name == "updateImage" }.count
    mockSDK.onEvenHubEvent?(makeHubEvent(phase: "active", heartbeatCount: 11, event: "scrollDown"))
    mockSDK.onEvenHubEvent?(makeHubEvent(phase: "active", heartbeatCount: 11, event: "scrollDown"))
    await waitAsync(0.12)
    let imgsAfterNews = mockSDK.sentHubCommands.filter { $0.name == "updateImage" }.count
    expectEqual(imgsAfterNews, imgsBeforeNews, "Swiping Notifications -> Reminders -> News sends ZERO image uploads")
    let lastPaneOnNews = (mockSDK.sentHubCommands.last {
        $0.name == "updateText" && ($0.parameters["containerName"] as? String) == "pane"
    }?.parameters["content"] as? String) ?? ""
    let lastLabelsOnNews = (mockSDK.sentHubCommands.last {
        $0.name == "updateText" && ($0.parameters["containerName"] as? String) == "pane-l"
    }?.parameters["content"] as? String) ?? ""
    expect(lastPaneOnNews.contains("Reuters"), "News tab shows News headlines (got: \(lastPaneOnNews))")
    expect(!lastPaneOnNews.contains("Slack"), "Notification NEVER bleeds into News pane (got: \(lastPaneOnNews))")
    expect(!lastLabelsOnNews.contains("NOTICE"), "NOTICE NEVER bleeds into News pane labels (got: \(lastLabelsOnNews))")

    // Verify 1:1 JOAT Assistant Conversation Overlay: floats over cut Home, ZERO gesture footer, working glyph on JOAT row
    enterpriseLink.send([
        "kind": "assistant.conversation",
        "operation": "replace",
        "state": "thinking",
        "turns": [["role": "user", "text": "What is my next meeting?"]],
    ])
    await waitAsync(0.08)
    let convCmd = mockSDK.sentHubCommands.last { cmd in
        guard cmd.name == "rebuildPage" || cmd.name == "createPage",
              let texts = cmd.parameters["textObjects"] as? [[String: Any]] else { return false }
        return texts.contains { ($0["containerName"] as? String) == "conversation" }
    }
    expect(convCmd != nil, "assistant.conversation renders floating conversation card")
    let convTexts = (convCmd?.parameters["textObjects"] as? [[String: Any]]) ?? []
    let convJoat = (convTexts.first { ($0["containerName"] as? String) == "joat-turns" }?["content"] as? String) ?? ""
    let convGen = (convTexts.first { ($0["containerName"] as? String) == "generation" }?["content"] as? String) ?? ""
    expect(convJoat.contains("■ □"), "Working glyph ■ □ renders on JOAT turn row, not footer")
    expectEqual(convGen.trimmingCharacters(in: .whitespaces), "", "Normal JOAT conversation card has ZERO gesture footer")
    expect(convTexts.contains { ($0["containerName"] as? String) == "pane" }, "JOAT conversation preserves cut Home underlay above card")
    mockSDK.onEvenHubEvent?(makeHubEvent(phase: "active", heartbeatCount: 11, event: "doubleClick"))
    await waitAsync(0.35)

    // Verify parseMessageDraft matches Stage 2 Messages/Mail reply draft contract
    let parsedDraft = EnterpriseGlassesLink.parseMessageDraft("Send to Alex Rivera? “On my way”")
    expectEqual(parsedDraft?.question, "What do you want to say to Alex Rivera?", "parseMessageDraft extracts recipient question")
    expectEqual(parsedDraft?.body, "On my way", "parseMessageDraft extracts reply body")

    let imgUpdatesBeforeAmbient = mockSDK.sentHubCommands.filter { $0.name == "updateImage" }.count
    let infoUpdatesBeforeAmbient = mockSDK.sentHubCommands.filter {
        $0.name == "updateText" && ($0.parameters["containerName"] as? String) == "info"
    }.count
    enterpriseLink.send(["kind": "hud.ambient", "temperature": "72°F", "condition": "Clear"])
    await waitAsync(0.12)
    let imgUpdatesAfterAmbient = mockSDK.sentHubCommands.filter { $0.name == "updateImage" }.count
    let infoUpdatesAfterAmbient = mockSDK.sentHubCommands.filter {
        $0.name == "updateText" && ($0.parameters["containerName"] as? String) == "info"
    }.count
    expect(infoUpdatesAfterAmbient > infoUpdatesBeforeAmbient && imgUpdatesAfterAmbient == imgUpdatesBeforeAmbient,
           "hud.ambient updates firmware-font 'info' in-place via updateText with ZERO updateImage BLE writes")

    // Verify Enterprise IMU control scheduling & QuickNotes speakerRole tagging
    enterpriseLink.send(["kind": "imu.control", "open": true, "paceMs": 100])
    await waitAsync(0.05)
    expect(mockSDK.sentHubCommands.contains {
        $0.name == "imuControl" && ($0.parameters["enabled"] as? Bool) == true
    }, "imu.control schedules native imuControl command")

    // Verify G2HudRasterizer honest spine (battery: nil) & trimmed home-top BMP4
    let (hdrL, hdrR) = G2HudRasterizer.shared.renderHeaderSpine(clock: "9:41", label: "JOAT", activities: ["Focus 12m"], micOpen: true, battery: nil, charging: false)
    expect(hdrL.count > G2BMP4Encoder.headerByteCount && hdrL[0] == 0x42 && hdrL[1] == 0x4D, "Header left BMP4 valid")
    expect(hdrR.count > G2BMP4Encoder.headerByteCount && hdrR[0] == 0x42 && hdrR[1] == 0x4D, "Header right BMP4 valid")
    let topTrimmed = G2HudRasterizer.shared.renderHomeTop(date: "Sat, Dec 12", weather: "72°F Clear", unread: 2)
    expectEqual(
        topTrimmed.count,
        G2BMP4Encoder.headerByteCount + G2BMP4Encoder.rowStrideBytes(width: G2HudRasterizer.homeTopWidth) * G2HudRasterizer.homeTopHeight,
        "home-top \(G2HudRasterizer.homeTopWidth)x\(G2HudRasterizer.homeTopHeight) BMP4 exact byte size (5878 B)"
    )
    let remBMP = G2HudRasterizer.shared.renderReminderCard(from: ["title": "Call Mom", "dueUnixMs": Date().timeIntervalSince1970 * 1000 + 600_000, "late": 1, "today": 2, "tomorrow": 0, "later": 0, "undated": 0])
    expect(remBMP.count > G2BMP4Encoder.headerByteCount && remBMP.dropFirst(G2BMP4Encoder.headerByteCount).contains(where: { $0 != 0 }), "Reminder card BMP4 has lit pixels")

    // 10. Navigation route + reroute.request + cancel
    enterpriseLink.send([
        "kind": "navigation.route",
        "sessionId": "nav-sess-1",
        "routeId": "route-1",
        "revision": 1,
        "etaMinutes": 4.0,
        "plan": [
            "mode": "walking",
            "totalDistanceM": 250.0,
            "geometry": [["lat": 37.7749, "lon": -122.4194], ["lat": 37.7755, "lon": -122.4180]],
            "steps": [["alongM": 0.0, "instruction": "Head north", "maneuver": "straight"]],
        ]
    ])
    await waitAsync(0.03)
    expect(uplinks.contains { $0.0 == "navigation.route.ack" && ($0.1["routeId"] as? String) == "route-1" }, "navigation.route emits navigation.route.ack")
    mockSDK.onEvenHubEvent?(makeHubEvent(phase: "active", heartbeatCount: 12, event: "menuItemClick", details: ["itemId": UInt64(302)]))
    await waitAsync(0.02)
    expect(uplinks.contains { $0.0 == "navigation.reroute.request" }, "Navigation reroute action emits navigation.reroute.request")
    mockSDK.onEvenHubEvent?(makeHubEvent(phase: "active", heartbeatCount: 13, event: "menuItemClick", details: ["itemId": UInt64(303)]))
    await waitAsync(0.02)
    expect(uplinks.contains { $0.0 == "navigation.action" && ($0.1["action"] as? String) == "cancel" }, "Navigation end emits navigation.action cancel")
}

private struct PropertyRNG {
    private var state: UInt64
    init(seed: UInt64) { self.state = seed == 0 ? 0x9E3779B97F4A7C15 : seed }
    mutating func next() -> UInt64 {
        state &+= 0x9E3779B97F4A7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58476D1CE4E5B9
        z = (z ^ (z >> 27)) &* 0x94D049BB133111EB
        return z ^ (z >> 31)
    }
    mutating func int(_ range: ClosedRange<Int>) -> Int {
        let span = UInt64(range.upperBound - range.lowerBound + 1)
        return range.lowerBound + Int(next() % span)
    }
    mutating func pick<T>(_ items: [T]) -> T {
        items[int(0...(items.count - 1))]
    }
    mutating func widePhrase(words minW: Int = 2, maxW: Int = 14) -> String {
        let vocab = [
            "WWWWWW", "MMMMMM", "Quarterly", "Architecture", "Boardroom", "4B",
            "€1,250", "£980", "—", "·", "Gate", "C22", "(Urgent)", "08:30",
            "QuickNotes", "Enterprise", "Boulevard", "Confirmation", "Approval",
            "SuperLongUnbrokenIdentifierTokenWithoutSpaces987654321",
        ]
        let n = int(minW...maxW)
        return (0..<n).map { _ in pick(vocab) }.joined(separator: " ")
    }
}

private func checkWirePageInvariants(_ cmdName: String, _ params: [String: Any], context: String, invariantChecks: inout Int) {
    let violations = G2WireContractValidator.verify(command: cmdName, parameters: params)
    invariantChecks += 1
    if !violations.isEmpty {
        expect(false, "[\(context)] wire violations: \(violations)")
    }
    guard cmdName == "createPage" || cmdName == "rebuildPage" else { return }
    let texts = params["textObjects"] as? [[String: Any]] ?? []
    let lists = params["listObjects"] as? [[String: Any]] ?? []
    let images = params["imageObjects"] as? [[String: Any]] ?? []
    invariantChecks += 1
    if texts.count + lists.count > 8 {
        expect(false, "[\(context)] text+list count \(texts.count + lists.count) > 8")
    }
    // All-or-nothing unique zOrderIndex
    let allObjs: [[String: Any]] = texts + lists + images
    var zVals: [Int] = []
    for o in allObjs {
        if let z = o["zOrderIndex"] as? Int { zVals.append(z) }
    }
    invariantChecks += 1
    if !(zVals.isEmpty || (zVals.count == allObjs.count && Set(zVals).count == zVals.count)) {
        expect(false, "[\(context)] invalid zOrderIndex set \(zVals) across \(allObjs.count) containers")
    }
    // Check LVGL non-scrolling text container line capacity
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
        let innerW = w - 2 * (pad + bw)
        let cap = G2FirmwareText.containerLineCapacity(height: h, padding: pad, border: bw)
        let lines = G2FirmwareText.wrapParagraphs(content, maxWidth: max(1, innerW))
        invariantChecks += 1
        if cap < 1 || lines.count > cap {
            expect(false, "[\(context)] LVGL wrap overflow in '\(cname)' (\(w)x\(h) pad=\(pad) bw=\(bw) cap=\(cap)L): wrapped to \(lines.count)L content=\(content.prefix(60))")
        }
    }
}

@MainActor
private func testSeededPropertyBasedAndStateMachineInvariants() async {
    var rng = PropertyRNG(seed: 0x2026_1212_CAFE)
    var invariantChecks = 0

    let tmpDir = FileManager.default.temporaryDirectory
        .appendingPathComponent("joat-prop-\(UUID().uuidString)", isDirectory: true)
    try? FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: tmpDir) }

    let sig64 = Data(repeating: 0x5A, count: 64).base64EncodedString()
    let licenseJSON = """
    {"format":"enterprise-sdk-license-v1","app_id":"com.joat.brain","licenses":[{"sn":"G2SN0012345678","signature":"\(sig64)"}]}
    """.data(using: .utf8)!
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
    let link = EnterpriseGlassesLink(session: session)

    let leftID = UUID()
    let rightID = UUID()
    for (side, ep): (EnterpriseTempleSide?, UUID?) in [(.left, leftID), (.right, rightID), (nil, nil)] {
        mockSDK.onEvent?(EnterpriseConnectionEvent(
            namespace: EnterpriseG2SessionManager.namespace, serialNumber: "G2SN0012345678",
            side: side, endpointID: ep, sessionGeneration: 1, attemptGeneration: 1, phase: .ready, failure: nil
        ))
    }
    await waitAsync(0.06)

    var hb: UInt32 = 100
    func hubEv(_ ev: String) {
        hb += 1
        mockSDK.onEvenHubEvent?(EnterpriseHubEvent(
            namespace: EnterpriseG2SessionManager.namespace, serialNumber: "G2SN0012345678",
            endpointID: leftID, side: "left", sessionGeneration: 1, attemptGeneration: 1,
            operation: UInt64(hb), phase: "active", event: ev, failure: nil, heartbeatCount: hb, details: [:]
        ))
    }

    // Property 1: 150 seeded randomized production `joat*` template fuzz cases
    let (hdrL, hdrR) = G2HudRasterizer.shared.renderHeaderSpine(clock: "9:41", label: "JOAT", micOpen: true)
    let homeTabs: [(key: String, label: String)] = [
        ("notifications", "Notifications"), ("planner", "Reminders"),
        ("news", "News"), ("pomodoro", "Pomodoro"), ("quicknotes", "QuickNotes"),
    ]
    let hBot = G2HudRasterizer.shared.renderHomeTabsTile(tabs: homeTabs)
    let baseHome = GlassTemplates.joatHomeOverview(
        spineLeft: hdrL, spineRight: hdrR,
        infoLines: ["Sat, Dec 12", "72° Clear", "2 unread"],
        homeBot: hBot,
        activeTabIndex: 2, paneLabels: ["5m", "12m", "20m", "1h", "2h", "3h", "4h"],
        paneValues: (1...7).map { "Row \($0) headline summary" },
        hint: "tap: open · swipe: tabs", menuItems: []
    )

    for iter in 0..<150 {
        let spec: G2PageSpec
        switch iter % 5 {
        case 0:
            spec = GlassTemplates.joatNotificationCard(
                spineLeft: hdrL, spineRight: hdrR,
                app: rng.widePhrase(words: 1, maxW: 4),
                meta: "\(rng.int(1...59))m ago · \(rng.int(1...5))/\(rng.int(5...9))",
                senderAndBody: "\(rng.widePhrase(words: 1, maxW: 2)): \(rng.widePhrase(words: 3, maxW: 28))",
                underlay: baseHome
            )
        case 1:
            let turnCount = rng.int(1...4)
            let turns = (0..<turnCount).map { idx in
                (idx.isMultiple(of: 2) ? "user" : "assistant", rng.widePhrase(words: 2, maxW: 24))
            }
            spec = GlassTemplates.joatAssistantConversation(
                spineLeft: hdrL, spineRight: hdrR,
                turns: turns,
                state: rng.pick(["ready", "thinking"]),
                scrollFromTail: rng.int(0...15),
                footerText: rng.pick([nil, "Continue?", "tap: review · 2x tap: cancel", "tap: confirm · 2x tap: retry"]),
                underlay: baseHome
            )
        case 2:
            spec = GlassTemplates.joatConfirmationPage(
                spineLeft: hdrL, spineRight: hdrR,
                title: "CONFIRM ACTION",
                question: rng.widePhrase(words: 4, maxW: 30),
                choices: "TAP · confirm   2X TAP · cancel",
                hint: "8 seconds · timeout cancels"
            )
        case 3:
            spec = GlassTemplates.joatListPage(
                spineLeft: hdrL, spineRight: hdrR,
                items: (0..<rng.int(1...24)).map { _ in rng.widePhrase(words: 2, maxW: 12) },
                hint: "tap: open · 2x tap: home"
            )
        default:
            spec = GlassTemplates.joatAgentTerminalDeck(
                spineLeft: hdrL, spineRight: hdrR,
                rosterBar: "[Claude]  Codex  Antigravity",
                podDim: rng.pick(["", "■ ■ □", "[APPROVAL REQUIRED]"]),
                podBright: rng.widePhrase(words: 2, maxW: 16),
                podTall: rng.int(0...1) == 1,
                podApproval: rng.int(0...1) == 1,
                streamDim: "> \(rng.widePhrase(words: 2, maxW: 10))",
                streamBright: "\n\(rng.widePhrase(words: 2, maxW: 12))",
                footer: "tap: action · menu: switch agent",
                menuItems: []
            )
        }
        let validated = spec.validated()
        let cmd = iter.isMultiple(of: 2) ? "createPage" : "rebuildPage"
        checkWirePageInvariants(cmd, validated.toWireParameters(includeWidgetId: cmd == "createPage"), context: "prop1-iter-\(iter)", invariantChecks: &invariantChecks)
    }

    // Property 2: 60-step randomized Home swipe walk — ZERO updateImage, ZERO rebuildPage, ZERO notification bleed!
    let secretMarker = "UNIQUE_NOTIF_SECRET_XYZ"
    link.send([
        "kind": "hud.notifications",
        "cards": [["id": "n-prop-1", "app": "Messages", "sender": "Boss", "body": secretMarker, "at": Date().timeIntervalSince1970 * 1000]],
    ])
    for tab in ["planner", "news", "quicknotes"] {
        link.send([
            "kind": "hud.panel",
            "tab": tab,
            "rows": (0..<7).map { "[\(rng.widePhrase(words: 1, maxW: 2))] \(rng.widePhrase(words: 3, maxW: 10)) #\($0)" },
        ])
    }
    link.send(["kind": "hud.rebuild"])
    await waitAsync(0.35)

    var expectedTab = 0
    for step in 0..<60 {
        let dir = rng.pick(["scrollDown", "scrollUp"])
        let imgsBefore = mockSDK.sentHubCommands.filter { $0.name == "updateImage" }.count
        let rebuildsBefore = mockSDK.sentHubCommands.filter { $0.name == "rebuildPage" || $0.name == "createPage" }.count
        hubEv(dir)
        await waitAsync(0.015)
        expectedTab = dir == "scrollDown" ? (expectedTab + 1) % 5 : (expectedTab + 4) % 5
        let imgsAfter = mockSDK.sentHubCommands.filter { $0.name == "updateImage" }.count
        let rebuildsAfter = mockSDK.sentHubCommands.filter { $0.name == "rebuildPage" || $0.name == "createPage" }.count
        invariantChecks += 2
        if imgsAfter != imgsBefore {
            expect(false, "[prop2-step-\(step)] Home swipe emitted \(imgsAfter - imgsBefore) updateImage commands")
        }
        if rebuildsAfter != rebuildsBefore {
            expect(false, "[prop2-step-\(step)] Home swipe emitted \(rebuildsAfter - rebuildsBefore) rebuildPage commands")
        }
        if expectedTab != 0 {
            let lastPane = (mockSDK.sentHubCommands.last {
                $0.name == "updateText" && ($0.parameters["containerName"] as? String) == "pane"
            }?.parameters["content"] as? String) ?? ""
            invariantChecks += 1
            if lastPane.contains(secretMarker) {
                expect(false, "[prop2-step-\(step)] Notification leaked into Home tab \(expectedTab)")
            }
        }
        // Check pane-l and pane never overflow their 92px / 318px widths!
        for tName in [("pane-l", 92), ("pane", 318)] {
            if let lastTxt = mockSDK.sentHubCommands.last(where: {
                $0.name == "updateText" && ($0.parameters["containerName"] as? String) == tName.0
            })?.parameters["content"] as? String {
                let wrapped = G2FirmwareText.wrapParagraphs(lastTxt, maxWidth: tName.1)
                invariantChecks += 1
                if wrapped.count > 8 {
                    expect(false, "[prop2-step-\(step)] '\(tName.0)' overflowed 8 lines -> \(wrapped.count)L: \(lastTxt.prefix(60))")
                }
            }
        }
    }

    // Property 3: 80-step randomized overlay/modal/surface interleaving + clean teardown restoration!
    var checkedCmdIdx = mockSDK.sentHubCommands.count
    for step in 0..<80 {
        switch rng.int(0...11) {
        case 0:
            link.send(["kind": "hud.text", "containerId": 2, "contentKind": "notification", "traceId": "t-\(step)", "text": "Alex · Messages\n\(rng.widePhrase(words: 3, maxW: 15))"])
        case 1:
            link.send(["kind": "assistant.conversation", "operation": "replace", "state": rng.pick(["thinking", "ready"]), "turns": [["role": "user", "text": rng.widePhrase(words: 3, maxW: 10)], ["role": "assistant", "text": rng.widePhrase(words: 4, maxW: 20)]]])
        case 2:
            link.send(["kind": "assistant.conversation", "operation": "dismiss"])
        case 3:
            link.send(["kind": "prompt.present", "promptId": "p-\(step)", "question": "Say reply to Alex?", "presentationBinding": "b", "connectionGeneration": 1, "ownerKind": "messages", "ownerId": "m1"])
        case 4:
            link.send(["kind": "prompt.partial", "text": rng.widePhrase(words: 2, maxW: 12)])
        case 5:
            link.send(["kind": "prompt.cancel"])
        case 6:
            link.send(["kind": "confirm.request", "actionId": "a-\(step)", "challengeId": "c", "sessionId": "s", "payloadDigest": "p", "previewDigest": "p", "prompt": "Send to Alex? “\(rng.widePhrase(words: 2, maxW: 10))”", "diagnosticKind": "messages", "allowRetry": true])
        case 7:
            link.send(["kind": "confirm.cancel"])
        case 8:
            link.send(["kind": "hud.list", "title": rng.pick(["MESSAGES", "REMINDERS", "POMODORO", "QUICKNOTES · NEW NOTE"]), "items": ["Row A", "Row B"], "body": "Body text", "hint": "2x tap: home"])
        case 9:
            link.send(["kind": "agent_terminal.view", "terminal": ["laneKey": "claude", "state": rng.pick(["Ready", "Running tests"]), "messages": ["> run tests", "ok"]]])
        case 10:
            hubEv(rng.pick(["click", "doubleClick", "scrollUp", "scrollDown"]))
        default:
            link.send(["kind": "hud.panel", "tab": "news", "rows": ["[5m] \(rng.widePhrase(words: 3, maxW: 10))"]])
        }
        await waitAsync(0.012)
        while checkedCmdIdx < mockSDK.sentHubCommands.count {
            let cmd = mockSDK.sentHubCommands[checkedCmdIdx]
            checkedCmdIdx += 1
            if cmd.name == "createPage" || cmd.name == "rebuildPage" {
                checkWirePageInvariants(cmd.name, cmd.parameters, context: "prop3-step-\(step)-cmd-\(checkedCmdIdx)", invariantChecks: &invariantChecks)
            }
        }
        invariantChecks += 1
        let schedErrs = session.scheduler.checkInvariants()
        if !schedErrs.isEmpty {
            expect(false, "[prop3-step-\(step)] scheduler invariants violated: \(schedErrs)")
        }
    }
    // Clean teardown must restore clean Home with zero leaked modal/overlay state
    link.send(["kind": "confirm.cancel"])
    link.send(["kind": "prompt.cancel"])
    link.send(["kind": "assistant.conversation", "operation": "dismiss"])
    hubEv("doubleClick")
    link.send(["kind": "hud.rebuild"])
    await waitAsync(0.05)
    invariantChecks += 2
    expect(!link.presenter.modalActive, "[prop3-teardown] modalActive must be false after cleanup")
    let finalNames = Set((link.presenter.activeSpec?.textContainers ?? []).map(\.name))
    expect(!finalNames.contains("note-frame") && !finalNames.contains("conversation") && finalNames.contains("tab-cursor"),
           "[prop3-teardown] Home restored cleanly without leaked overlays (active=\(finalNames))")

    print("Property-based & state-machine invariant checks executed: \(invariantChecks)")
}

@MainActor
private func testAllSurfacesHubPluginParityAndRealWireSchemas() async {
    let tmpDir = FileManager.default.temporaryDirectory
        .appendingPathComponent("joat-parity-\(UUID().uuidString)", isDirectory: true)
    try? FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: tmpDir) }

    let sig64 = Data(repeating: 0x33, count: 64).base64EncodedString()
    let lic = "{\"format\":\"enterprise-sdk-license-v1\",\"app_id\":\"com.joat.brain\",\"licenses\":[{\"sn\":\"G2SN0012345678\",\"signature\":\"\(sig64)\"}]}".data(using: .utf8)!
    let store = EnterpriseLicenseStore(documentsDirectory: tmpDir, bundle: .main)
    _ = try? store.saveImportedLicense(jsonData: lic)
    let mockSDK = MockG2NativeSDK()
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
            side: side, endpointID: ep, sessionGeneration: 20, attemptGeneration: 1, phase: .ready, failure: nil
        ))
    }
    await waitAsync(0.05)

    var hb: UInt32 = 1
    func hubEv(_ ev: String, details: [String: Any] = [:]) {
        hb += 1
        mockSDK.onEvenHubEvent?(EnterpriseHubEvent(
            namespace: EnterpriseG2SessionManager.namespace, serialNumber: "G2SN0012345678",
            endpointID: leftID, side: "left", sessionGeneration: 20, attemptGeneration: 1,
            operation: UInt64(hb), phase: "active", event: ev, failure: nil, heartbeatCount: hb, details: details
        ))
    }

    // 1. Real NavigationMaps.swift route (`latitude`/`longitude`, `steps[].id`/`distanceAlongRouteM`, NO `totalDistanceM`)
    link.send([
        "kind": "navigation.route",
        "sessionId": "nav-p1", "requestId": "req-r1", "generation": 1,
        "routeId": "rt-1", "revision": 1, "destinationLabel": "Corner Bakery", "etaMinutes": 13.0,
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
        "kind": "navigation.fix", "sessionId": "nav-p1",
        "latitude": 41.92490, "longitude": -87.64620, "accuracy": 8.0, "heading": 0.0, "speed": 1.34,
    ])
    await waitAsync(0.05)
    let navSpec = link.presenter.activeSpec
    let navVal = navSpec?.textContainers.first(where: { $0.name == "nav-val" })?.content ?? ""
    let navHint = navSpec?.textContainers.first(where: { $0.name == "hint" })
    expect(navVal.contains("3 mph · Walking"), "Navigation guidance pod must show speed + mode ('3 mph · Walking'), got: \(navVal)")
    expect(navVal.contains("9 min"), "Navigation guidance ETA must dynamically scale down from 13 min -> 9 min, got: \(navVal)")
    expectEqual(navHint?.x, 12, "Navigation guidance hint must match inset x=12")
    expectEqual(navHint?.width, 552, "Navigation guidance hint must match inset width=552")
    expect(uplinks.contains { $0.0 == "navigation.state" && ($0.1["state"] as? String) == "guidance" && ($0.1["stepId"] as? String) == "step-1" },
           "navigation.fix must emit real Navigation.swift navigation.state 'guidance' with stepId")

    // off_route without speedMps must NOT leak stale '3 mph'
    link.send([
        "kind": "navigation.view", "sessionId": "nav-p1", "requestId": "req-off", "generation": 2,
        "navigation": [
            "view": "off_route", "primary": "Off route", "secondary": "Stop when safe",
            "hint": "Checking a new route…", "interaction": "none", "mode": "cycling",
            "remainingDistanceM": 1180.0, "etaMinutes": 9.0,
        ],
    ])
    await waitAsync(0.04)
    let offBody = link.presenter.activeSpec?.textContainers.first(where: { $0.name == "main" })?.content ?? ""
    expect(!offBody.contains("3 mph"), "navigation.view without speedMps must reset navHasSpeed (no stale 3 mph): \(offBody)")
    expect(uplinks.contains { $0.0 == "navigation.view.ack" && ($0.1["outcome"] as? String) == "bridge_acknowledged" },
           "navigation.view must emit navigation.view.ack with outcome 'bridge_acknowledged'")

    // repair view: 2-space indent on unselected rows, '▶ ' on selected, scrollDown moves cursor, click emits choose
    link.send([
        "kind": "navigation.view", "sessionId": "nav-p1", "requestId": "req-rep", "generation": 3,
        "navigation": [
            "view": "repair", "primary": "Which Corner Bakery?", "secondary": "We heard Corner Bakery",
            "hint": "swipe: choose · tap: confirm", "interaction": "stationary",
            "options": ["2301 N Lincoln Ave", "W Chicago Ave"], "choiceIds": ["c1", "c2"], "selectedIndex": 0,
        ],
    ])
    await waitAsync(0.04)
    let repBody0 = link.presenter.activeSpec?.textContainers.first(where: { $0.name == "main" })?.content ?? ""
    expect(repBody0.contains("▶ 2301 N Lincoln Ave") && repBody0.contains("\n  W Chicago Ave"),
           "Navigation repair must prefix selected with '▶ ' and unselected with 2 spaces: \(repBody0.debugDescription)")
    hubEv("scrollDown")
    await waitAsync(0.03)
    let repBody1 = link.presenter.activeSpec?.textContainers.first(where: { $0.name == "main" })?.content ?? ""
    expect(repBody1.contains("\n  2301 N Lincoln Ave") && repBody1.contains("▶ W Chicago Ave"),
           "scrollDown on navigation repair must move '▶ ' to option 1")
    hubEv("click")
    await waitAsync(0.03)
    expect(uplinks.contains { $0.0 == "navigation.action" && ($0.1["action"] as? String) == "select_destination" && ($0.1["choiceId"] as? String) == "c2" },
           "click on navigation repair must emit navigation.action 'select_destination' with choiceId='c2'")

    // arrived -> click emits 'finish'
    link.send([
        "kind": "navigation.view", "sessionId": "nav-p1", "requestId": "req-arr", "generation": 4,
        "navigation": ["view": "arrived", "primary": "You have arrived", "secondary": "Corner Bakery", "hint": "tap: finish", "interaction": "stationary"],
    ])
    await waitAsync(0.03)
    hubEv("click")
    await waitAsync(0.03)
    expect(uplinks.contains { $0.0 == "navigation.action" && ($0.1["action"] as? String) == "finish" },
           "click on arrived view must emit navigation.action 'finish'")

    // 2. Agent Terminal: Fleet Picker -> Session Picker -> 3 Pod Tiers (`approvals: Int`) -> 3-step Back
    link.send([
        "kind": "hud.list", "title": "AGENT TERMINAL", "requestId": "tf-1",
        "items": ["● Claude · Ready", "○ Codex · Ready"], "hint": "tap: sessions · left x2: home",
        "terminalCard": ["mode": "fleet", "bright": "MAC FLEET · 2 LIVE\n \n \n \n \n ", "dim": " \n● 0 Working · ○ 2 Ready\n \n \n \n "],
    ])
    // A cold header is rasterized off the main queue. Observe the actual
    // picker before advancing to the session list, even on a busy simulator.
    for _ in 0..<100 {
        if link.presenter.activeSpec?.textContainers.contains(where: { $0.name == "tp-frame" }) == true { break }
        await waitAsync(0.01)
    }
    expect(link.presenter.activeSpec?.textContainers.contains(where: { $0.name == "tp-frame" }) == true,
           "AGENT TERMINAL fleet picker must render TerminalPickerCard (tp-frame)")
    link.send([
        "kind": "hud.list", "title": "AGENT TERMINAL · CLAUDE", "requestId": "ts-1",
        "items": ["+ New session", "Active · audit"], "hint": "tap: open · left x2: agents",
        "terminalCard": ["mode": "agent", "bright": "CLAUDE\n \n● LIVE SESSION\n \n \n ", "dim": " \n1 saved session\n \n \n \n "],
    ])
    await waitAsync(0.03)
    link.send([
        "kind": "agent_terminal.view",
        "terminal": [
            "conversationId": "c1", "focus": "Claude", "workspace": "/tmp/joatGlass",
            "state": "ready", "activity": "[approval] Bash: git push", "approvals": 1, "toolCount": 2,
            "lanesDetail": [["key": "claude", "label": "Claude", "state": "approval", "approvals": 1]],
            "messages": [["id": "m1", "role": "user", "text": "Push changes"]],
        ],
    ])
    await waitAsync(0.04)
    let apprPod = link.presenter.activeSpec?.textContainers.first(where: { $0.name == "terminal-pod-dm" })
    expectEqual(apprPod?.height, 87, "Approval (approvals: 1 Int) must expand pod to height 87 (bw=2, bc=15)")
    expectEqual(apprPod?.borderColor, 15, "Approval pod borderColor must be 15")
    hubEv("doubleClick") // Live -> Session Picker (`terminal-sessions`)
    await waitAsync(0.03)
    hubEv("doubleClick") // Session Picker -> Fleet Picker (`terminal-agents`)
    await waitAsync(0.03)
    hubEv("doubleClick") // Fleet Picker -> Home (`terminal-home`)
    await waitAsync(0.03)
    let termBackNames = uplinks.compactMap { ($0.1["event"] as? [String: Any])?["selectedName"] as? String }
    expect(termBackNames.contains("terminal-sessions") && termBackNames.contains("terminal-agents") && termBackNames.contains("terminal-home"),
           "3x doubleClick from Agent Terminal must emit terminal-sessions -> terminal-agents -> terminal-home: \(termBackNames)")

    // 3. Reminders without card (NO empty rem-card!), REMINDERS DETAIL, MESSAGES ScrollBox, MAIL SETUP, GesturePolicy
    link.send([
        "kind": "hud.list", "title": "REMINDERS · 2 OPEN", "requestId": "rem-plain",
        "items": ["Task A", "Task B"], "hint": "tap: actions · left x2: home",
    ])
    await waitAsync(0.03)
    expect(link.presenter.activeSpec?.imageContainers.contains(where: { $0.name == "rem-card" }) == false,
           "REMINDERS list without reminderCard must NOT render bogus empty rem-card")
    link.send([
        "kind": "hud.list", "title": "REMINDERS · DETAIL", "requestId": "rem-det",
        "items": ["Task A", "Due: 10 AM"], "hint": "left x2: back",
    ])
    await waitAsync(0.03)
    expect(link.presenter.activeSpec?.textContainers.first(where: { $0.name == "main" })?.x == 12,
           "REMINDERS · DETAIL must render 16px-inset text page")
    link.send([
        "kind": "hud.list", "title": "MESSAGES · CONVERSATION", "requestId": "msg-sb",
        "items": [String](), "body": "Alex: Hello\nYou: Hi", "contextLabel": "MESSAGES · Alex", "hint": "swipe: scroll · tap: reply · left x2: back",
    ])
    await waitAsync(0.03)
    let msgMain = link.presenter.activeSpec?.textContainers.first(where: { $0.name == "main" })
    expectEqual(msgMain?.height, 197, "MESSAGES · CONVERSATION must use 7-line ScrollBox height 197")
    expect(!(msgMain?.content.contains("MESSAGES · Alex") ?? true), "MESSAGES · CONVERSATION must not duplicate contextLabel into body")
    expectEqual(G2FirmwareText.formatHint("swipe: scroll · tap: reply · left x2: back"), "tap: reply · swipe: scroll · 2x tap: back",
                "GesturePolicy.formatHint must canonicalize names & order")
}

func runEntry() {
    let sema = DispatchSemaphore(value: 0)
    Task { @MainActor in
        testLicenseStoreValidation()
        await testCommandSchedulerCoalescingDedupeAndBusyRetry()
        await testGlassWorkspacePresenterAndTemplates()
        await testSessionManagerLinkMultiplexerAndToolBelt()
        await testFullSDKAndBrainFeatureContractsEndToEnd()
        await testSeededPropertyBasedAndStateMachineInvariants()
        await testAllSurfacesHubPluginParityAndRealWireSchemas()
        sema.signal()
    }
    while sema.wait(timeout: .now()) == .timedOut {
        RunLoop.main.run(until: Date().addingTimeInterval(0.01))
    }

    if failures > 0 {
        fputs("FAILED: \(failures) of \(assertions) enterprise G2 HMI assertions failed.\n", stderr)
        exit(1)
    }
    print("PASS: all \(assertions) iOS enterprise G2 HMI, BMP4, scheduler, and container assertions succeeded.")
}
#endif

runEntry()
