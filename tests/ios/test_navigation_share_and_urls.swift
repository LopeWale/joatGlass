// Wave 2C unit & integration test suite:
// - Task 10: Navigation preferredMode fallback, App Group + Darwin PendingNavCommand -> NavCommandAck
//   handoff (connected, disconnected unconsumed preservation, and >60s stale expiry),
//   JOATRuntime.handleIncomingURL OAuth narrowing + geo:/geo-navigation:/joatbrain:///.vcf routing,
//   and JOATShortcuts / NavigateOnGlassesIntent / SavePlaceIntent.
//
// Run directly via:
//   DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer xcrun swift \
//     tests/ios/test_navigation_share_and_urls.swift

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
    let shareExtDir = repoRoot.appendingPathComponent("apps/ios-companion/ShareExtension")

    let tempDir = FileManager.default.temporaryDirectory
        .appendingPathComponent("joat_test_nav_share_\(ProcessInfo.processInfo.processIdentifier)")
    try? FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: tempDir) }

    var env = ProcessInfo.processInfo.environment
    if env["DEVELOPER_DIR"] == nil {
        let defaultXcode = "/Applications/Xcode.app/Contents/Developer"
        if FileManager.default.fileExists(atPath: defaultXcode) {
            env["DEVELOPER_DIR"] = defaultXcode
        }
    }
    env["JOAT_LOOPBACK_PORT"] = "0"
    env["JOAT_SKIP_SIM_PROMPTS"] = "1"
    env["JOAT_REPO_ROOT"] = repoRoot.path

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

    // Verify ShareExtension/*.swift exists and compiles standalone under -application-extension
    // with ONLY Sources/NavigationShared.swift (zero Brain/UIApplication.shared dependencies).
    let expectedShareFiles = [
        "ShareLocationResolver.swift",
        "ShareNavigationView.swift",
        "ShareViewController.swift",
    ]
    var shareSwiftFiles: [String] = []
    if let shareEntries = try? FileManager.default.contentsOfDirectory(
        at: shareExtDir,
        includingPropertiesForKeys: nil
    ) {
        shareSwiftFiles = shareEntries
            .filter { $0.pathExtension == "swift" }
            .sorted { $0.lastPathComponent < $1.lastPathComponent }
            .map(\.path)
    }
    for requiredName in expectedShareFiles {
        let candidatePath = shareExtDir.appendingPathComponent(requiredName).path
        if !FileManager.default.fileExists(atPath: candidatePath) {
            fputs("FAIL: missing required ShareExtension file: \(candidatePath)\n", stderr)
            exit(1)
        }
    }

    let navSharedPath = sourcesDir.appendingPathComponent("NavigationShared.swift").path
    let extCheck = Process()
    extCheck.executableURL = URL(fileURLWithPath: "/usr/bin/xcrun")
    extCheck.arguments = [
        "--sdk", "iphonesimulator",
        "swiftc",
        "-application-extension",
        "-target", "arm64-apple-ios26.0-simulator",
        "-swift-version", "5",
        "-typecheck",
        navSharedPath,
    ] + shareSwiftFiles
    extCheck.environment = env
    do {
        try extCheck.run()
        extCheck.waitUntilExit()
    } catch {
        fputs("Failed to launch swiftc -application-extension check: \(error)\n", stderr)
        exit(1)
    }
    if extCheck.terminationStatus != 0 {
        fputs("FAIL: JOATShareExtension failed standalone -application-extension typecheck\n", stderr)
        exit(extCheck.terminationStatus)
    }

    swiftInputs.append(contentsOf: shareSwiftFiles)

    let mainSwift = tempDir.appendingPathComponent("main.swift")
    let outBinary = tempDir.appendingPathComponent("nav_share_runner")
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
    var simEnv = env
    for (k, v) in env where k.hasPrefix("JOAT_") || k == "DEVELOPER_DIR" {
        simEnv["SIMCTL_CHILD_\(k)"] = v
    }
    let runProc = Process()
    runProc.executableURL = URL(fileURLWithPath: "/usr/bin/xcrun")
    runProc.arguments = ["simctl", "spawn", simUDID, outBinary.path]
    runProc.environment = simEnv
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
import UIKit
import AppIntents
import MapKit
import UniformTypeIdentifiers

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

private final class TestPluginLink: PluginLink {
    private let lock = NSLock()
    private var frames: [[String: Any]] = []

    var sent: [[String: Any]] {
        lock.lock()
        defer { lock.unlock() }
        return frames
    }

    func send(_ object: [String: Any]) {
        lock.lock()
        frames.append(object)
        lock.unlock()
    }
}

@MainActor
private func testPreferredModeFallbackWithoutBreakingGrammar() {
    let suiteName = "com.joat.test.nav.prefmode.\(UUID().uuidString)"
    guard let defaults = UserDefaults(suiteName: suiteName) else {
        expect(false, "Created isolated UserDefaults suite for preferredMode test")
        return
    }
    defer { defaults.removePersistentDomain(forName: suiteName) }

    let link = TestPluginLink()
    let nav = Navigation(link: link, defaults: defaults)
    nav.isPluginConnected = { true }

    expectEqual(nav.effectivePreferredMode, "walking", "effectivePreferredMode defaults to walking")
    defaults.set("driving", forKey: SharedNavConfig.preferredModeKey)
    expectEqual(nav.effectivePreferredMode, "driving", "effectivePreferredMode reflects SharedNavConfig.preferredModeKey")

    // Grammar contract MUST remain nil when no walk/bike/drive verb was spoken.
    let parsed = Navigation.parsedQuery("navigate to Navy Pier")
    expectEqual(parsed?.destination, "Navy Pier", "parsedQuery extracts Navy Pier")
    expectEqual(parsed?.mode, nil, "parsedQuery keeps mode == nil for generic 'navigate to ...'")

    // 1. Voice handle("navigate to Navy Pier") falls back to effectivePreferredMode ("driving")
    let reply = nav.handle("navigate to Navy Pier")
    expectEqual(reply?.activated, true, "nav.handle activates navigation session")
    expectEqual(nav.session?.initialMode, "driving", "nav.handle uses effectivePreferredMode when verb omits mode")
    nav.stopFromPhone()

    // Explicit spoken mode still overrides effectivePreferredMode
    _ = nav.handle("walk to Navy Pier")
    expectEqual(nav.session?.initialMode, "walking", "Explicit spoken mode overrides effectivePreferredMode")
    nav.stopFromPhone()

    // 2. Saved place row selection on glasses menu falls back to effectivePreferredMode ("driving")
    _ = nav.upsertPlace(
        id: "place-work",
        name: "Work",
        address: "233 S Wacker Dr, Chicago, IL",
        point: NavPoint(41.8789, -87.6359)
    )
    let rows = nav.pageRows()
    guard let workRowIndex = rows.firstIndex(where: { $0.contains("Work") }) else {
        expect(false, "Found Work row in navigation menu")
        return
    }
    nav.selectPageRow(workRowIndex)
    expectEqual(nav.session?.initialMode, "driving", "selectPageRow(savedPlace) uses effectivePreferredMode")
    nav.stopFromPhone()

    // 3. startFromPhone with empty mode falls back to effectivePreferredMode ("driving")
    let startErr = nav.startFromPhone(destination: "Work", mode: "")
    expectEqual(startErr, nil, "startFromPhone with empty mode succeeds")
    expectEqual(nav.session?.initialMode, "driving", "startFromPhone(mode: \"\") uses effectivePreferredMode")
    nav.stopFromPhone()
}

@MainActor
private func testPendingNavCommandProcessingAndPlacesReload() async {
    let suiteName = "com.joat.test.nav.handoff.\(UUID().uuidString)"
    guard let defaults = UserDefaults(suiteName: suiteName) else {
        expect(false, "Created isolated UserDefaults suite for Darwin handoff test")
        return
    }
    defer { defaults.removePersistentDomain(forName: suiteName) }

    let link = TestPluginLink()
    let nav = Navigation(link: link, defaults: defaults)

    // 1. Connected: consumes pendingCommandKey, upserts alsoSavePlaceName, starts session, writes startedOnGlasses == true
    nav.isPluginConnected = { true }
    let cmd1 = PendingNavCommand(
        id: "cmd-1",
        createdAt: Date(),
        action: .startOnGlasses,
        label: "Ferry Building",
        address: "1 Ferry Building, San Francisco, CA",
        point: NavPoint(37.7955, -122.3937),
        rawQuery: "Ferry Building",
        mode: "walking",
        alsoSavePlaceName: "Ferry"
    )
    defaults.set(try! JSONEncoder().encode(cmd1), forKey: SharedNavConfig.pendingCommandKey)

    await nav.processPendingCommandFromDefaults()

    expect(nav.places.contains(where: { $0.name == "Ferry" && $0.point == NavPoint(37.7955, -122.3937) }),
           "alsoSavePlaceName upserts Ferry into nav.places")
    expect(nav.session != nil, "Connected PendingNavCommand starts active NavigationSession")
    expectEqual(nav.session?.initialMode, "walking", "Connected PendingNavCommand launches requested mode")
    expectEqual(defaults.data(forKey: SharedNavConfig.pendingCommandKey), nil,
                "Connected PendingNavCommand clears pendingCommandKey upon consumption")

    if let ackData1 = defaults.data(forKey: SharedNavConfig.commandAckKey),
       let ack1 = try? JSONDecoder().decode(NavCommandAck.self, from: ackData1) {
        expectEqual(ack1.commandId, "cmd-1", "Ack matches cmd-1")
        expectEqual(ack1.startedOnGlasses, true, "Ack marks startedOnGlasses == true when connected")
    } else {
        expect(false, "Expected NavCommandAck written under SharedNavConfig.commandAckKey for cmd-1")
    }
    nav.stopFromPhone()

    // 2. Disconnected: writes startedOnGlasses == false AND leaves pendingCommandKey unconsumed for inbox handoff!
    nav.isPluginConnected = { false }
    let cmd2 = PendingNavCommand(
        id: "cmd-2",
        createdAt: Date(),
        action: .startOnGlasses,
        label: "Millennium Park",
        address: "201 E Randolph St, Chicago, IL",
        point: NavPoint(41.8826, -87.6226),
        rawQuery: "Millennium Park",
        mode: "cycling",
        alsoSavePlaceName: nil
    )
    defaults.set(try! JSONEncoder().encode(cmd2), forKey: SharedNavConfig.pendingCommandKey)

    await nav.processPendingCommandFromDefaults()

    expect(nav.session == nil, "Disconnected PendingNavCommand does not start glasses session")
    expect(defaults.data(forKey: SharedNavConfig.pendingCommandKey) != nil,
           "Disconnected PendingNavCommand preserves pendingCommandKey unconsumed for foreground inbox")
    if let ackData2 = defaults.data(forKey: SharedNavConfig.commandAckKey),
       let ack2 = try? JSONDecoder().decode(NavCommandAck.self, from: ackData2) {
        expectEqual(ack2.commandId, "cmd-2", "Ack matches cmd-2")
        expectEqual(ack2.startedOnGlasses, false, "Ack marks startedOnGlasses == false when disconnected")
    } else {
        expect(false, "Expected NavCommandAck written for disconnected cmd-2")
    }

    // 3. Review Focus #5 — Stale (> 60 s) command is ignored and cleared even when connected
    nav.isPluginConnected = { true }
    defaults.removeObject(forKey: SharedNavConfig.commandAckKey)
    let staleCmd = PendingNavCommand(
        id: "cmd-stale",
        createdAt: Date().addingTimeInterval(-95),
        action: .startOnGlasses,
        label: "Navy Pier",
        address: "600 E Grand Ave",
        point: NavPoint(41.8917, -87.6086),
        rawQuery: "Navy Pier",
        mode: "walking",
        alsoSavePlaceName: nil
    )
    defaults.set(try! JSONEncoder().encode(staleCmd), forKey: SharedNavConfig.pendingCommandKey)

    await nav.processPendingCommandFromDefaults()

    expect(nav.session == nil, "Expired (>60s) PendingNavCommand must NOT start a session")
    expectEqual(defaults.data(forKey: SharedNavConfig.pendingCommandKey), nil,
                "Expired (>60s) PendingNavCommand is cleared from defaults")

    // 4. Cross-process reloadPlacesFromDefaults()
    var menuChangedCount = 0
    nav.onMenuChanged = { menuChangedCount += 1 }
    let externalPlaces = [
        SavedPlace(id: "ext-1", name: "Home", address: "333 W Wolf Point Plaza", latitude: 41.8885, longitude: -87.6354),
        SavedPlace(id: "ext-2", name: "Studio", address: "111 S Michigan Ave", latitude: 41.8796, longitude: -87.6237),
    ]
    defaults.set(try! JSONEncoder().encode(externalPlaces), forKey: SharedNavConfig.placesKey)
    nav.reloadPlacesFromDefaults()
    expectEqual(nav.places, externalPlaces, "reloadPlacesFromDefaults loads updated SavedPlace list from defaults")
    expectEqual(menuChangedCount, 1, "reloadPlacesFromDefaults fires onMenuChanged when places change")
}

@MainActor
private func testIncomingURLRoutingAndShortcuts() async throws {
    JOATRuntime.shared.start(reason: "test_navigation_share_and_urls")
    guard let nav = JOATRuntime.shared.brain?.navigation else {
        expect(false, "JOATRuntime.shared.brain?.navigation initialized")
        return
    }
    nav.stopFromPhone()
    let priorConnected = nav.isPluginConnected
    defer {
        nav.stopFromPhone()
        nav.isPluginConnected = priorConnected
    }

    // 1. joatbrain://oauth/callback routes ONLY to MCPOAuthCoordinator without starting navigation
    nav.isPluginConnected = { true }
    let handledOAuth = JOATRuntime.handleIncomingURL(
        URL(string: "joatbrain://oauth/callback?code=123&state=none")!
    )
    expectEqual(handledOAuth, true, "joatbrain://oauth/callback returns true")
    expect(nav.session == nil, "joatbrain://oauth/callback must NOT start a navigation session")

    // 2. joatbrain://place upserts into Navigation.places and NEVER falls through (false) to PrepTargetPicker
    let handledPlace = JOATRuntime.handleIncomingURL(
        URL(string: "joatbrain://place?name=Gym&address=50+E+Monroe&lat=41.8807&lon=-87.6258")!
    )
    expectEqual(handledPlace, true, "joatbrain://place returns true")
    let savedGym = nav.places.first(where: { $0.name == "Gym" })
    expect(savedGym != nil, "joatbrain://place upserted Gym into Navigation.places")
    expectEqual(savedGym?.address, "50 E Monroe", "joatbrain://place stored decoded address")
    expectEqual(savedGym?.point, NavPoint(41.8807, -87.6258), "joatbrain://place stored coordinates")
    nav.removePlace(id: savedGym?.id ?? "")

    // 3. geo: and geo-navigation: return true and start navigation when connected
    let handledGeo = JOATRuntime.handleIncomingURL(
        URL(string: "geo:41.8826,-87.6226?q=Millennium+Park")!
    )
    expectEqual(handledGeo, true, "geo: URL returns true")
    expect(nav.session != nil, "geo: URL starts navigation when glasses connected")
    nav.stopFromPhone()

    let handledGeoNav = JOATRuntime.handleIncomingURL(
        URL(string: "geo-navigation:///directions?destination=41.8826,-87.6226")!
    )
    expectEqual(handledGeoNav, true, "geo-navigation: URL returns true")
    expect(nav.session != nil, "geo-navigation: URL starts navigation when glasses connected")
    nav.stopFromPhone()

    // 4. joatbrain://navigation/inbox posts .joatNavigationOpenUI and .joatNavigationConsumeInbox
    var openUIFired = false
    var consumeInboxFired = false
    let obs1 = NotificationCenter.default.addObserver(forName: .joatNavigationOpenUI, object: nil, queue: nil) { _ in
        openUIFired = true
    }
    let obs2 = NotificationCenter.default.addObserver(forName: .joatNavigationConsumeInbox, object: nil, queue: nil) { _ in
        consumeInboxFired = true
    }
    defer {
        NotificationCenter.default.removeObserver(obs1)
        NotificationCenter.default.removeObserver(obs2)
    }
    let handledInbox = JOATRuntime.handleIncomingURL(URL(string: "joatbrain://navigation/inbox")!)
    expectEqual(handledInbox, true, "joatbrain://navigation/inbox returns true")
    expectEqual(openUIFired, true, "joatbrain://navigation/inbox posts .joatNavigationOpenUI")
    expectEqual(consumeInboxFired, true, "joatbrain://navigation/inbox posts .joatNavigationConsumeInbox")

    // 5. .vcf file URL returns true, whereas .pdf file URL returns false for PrepTargetPicker
    let tmpDir = FileManager.default.temporaryDirectory
        .appendingPathComponent("joat_vcf_test_\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: tmpDir) }

    let vcfURL = tmpDir.appendingPathComponent("contact.vcf")
    let vcfBody = """
    BEGIN:VCARD
    VERSION:3.0
    FN:Art Institute
    ADR;TYPE=WORK:;;111 S Michigan Ave;Chicago;IL;60603;USA
    GEO:41.8796;-87.6237
    END:VCARD
    """
    try vcfBody.write(to: vcfURL, atomically: true, encoding: .utf8)
    let handledVCF = JOATRuntime.handleIncomingURL(vcfURL)
    expectEqual(handledVCF, true, ".vcf contact card URL returns true before PrepTargetPicker")
    expect(nav.session != nil, ".vcf contact card with GEO starts navigation when connected")
    nav.stopFromPhone()

    let pdfURL = tmpDir.appendingPathComponent("briefing.pdf")
    try Data("PDF".utf8).write(to: pdfURL)
    let handledPDF = JOATRuntime.handleIncomingURL(pdfURL)
    expectEqual(handledPDF, false, ".pdf file URL still returns false so PrepTargetPicker handles it")

    // 6. JOATShortcuts & AppIntents (NavigationModeAppEnum, NavigateOnGlassesIntent, SavePlaceIntent)
    expectEqual(NavigationModeAppEnum.caseDisplayRepresentations.count, 4, "NavigationModeAppEnum exposes 4 mode choices")
    expect(JOATShortcuts.appShortcuts.count >= 2, "JOATShortcuts registers Navigate and Save Place shortcuts")

    var saveIntent = SavePlaceIntent()
    saveIntent.address = "geo:37.7955,-122.3937?q=Ferry+Building"
    saveIntent.label = "SF Ferry"
    _ = try await saveIntent.perform()
    let savedFerry = nav.places.first(where: { $0.name == "SF Ferry" })
    expect(savedFerry != nil, "SavePlaceIntent upserts SF Ferry")
    if let id = savedFerry?.id { nav.removePlace(id: id) }

    var navIntent = NavigateOnGlassesIntent()
    navIntent.destination = "geo:41.8917,-87.6086?q=Navy+Pier"
    navIntent.mode = .cycling
    _ = try await navIntent.perform()
    expectEqual(nav.session?.initialMode, "cycling", "NavigateOnGlassesIntent launches session with requested mode")
    nav.stopFromPhone()
}

@MainActor
private func testShareExtensionTargetIsolationAndResolver() async throws {
    guard let repoRootPath = ProcessInfo.processInfo.environment["JOAT_REPO_ROOT"],
          !repoRootPath.isEmpty else {
        expect(false, "JOAT_REPO_ROOT passed into simulator test process")
        return
    }
    let repoRoot = URL(fileURLWithPath: repoRootPath)
    let iosDir = repoRoot.appendingPathComponent("apps/ios-companion")
    let sourcesDir = iosDir.appendingPathComponent("Sources")
    let shareDir = iosDir.appendingPathComponent("ShareExtension")

    // 1. Sources/ MUST contain zero ShareExtension files (only NavigationShared.swift may contain "Share").
    let sourceEntries = try FileManager.default.contentsOfDirectory(atPath: sourcesDir.path)
    let leakedShareFiles = sourceEntries.filter {
        $0 != "NavigationShared.swift" && $0.localizedCaseInsensitiveContains("share")
    }
    expectEqual(leakedShareFiles, [], "apps/ios-companion/Sources/ must contain zero ShareExtension files")

    // 2. Parse apps/ios-companion/project.yml + entitlements + ShareExtension/Info.plist
    let projectYml = try String(contentsOf: iosDir.appendingPathComponent("project.yml"), encoding: .utf8)
    expect(projectYml.contains("com.apple.security.application-groups: [group.com.joat.brain]")
           || projectYml.contains("group.com.joat.brain"),
           "project.yml declares group.com.joat.brain App Group")
    expect(projectYml.contains("com.apple.developer.navigation-app: true"),
           "project.yml declares com.apple.developer.navigation-app: true for EU/Japan default navigation")
    expect(projectYml.contains("[joatbrain]"), "project.yml registers joatbrain URL scheme")
    expect(projectYml.contains("[geo]"), "project.yml registers geo URL scheme")
    expect(projectYml.contains("[geo-navigation]"), "project.yml registers geo-navigation URL scheme")
    expect(projectYml.contains("public.vcard"), "project.yml registers public.vcard document viewer")
    expect(projectYml.contains("target: JOATShareExtension") && projectYml.contains("embed: true"),
           "JOATBrain embeds JOATShareExtension target")

    expect(projectYml.contains("PRODUCT_BUNDLE_IDENTIFIER: com.joat.brain.share"),
           "JOATShareExtension uses com.joat.brain.share bundle ID")
    expect(projectYml.contains("APPLICATION_EXTENSION_API_ONLY: YES")
           || projectYml.contains("APPLICATION_EXTENSION_API_ONLY: true"),
           "JOATShareExtension enforces APPLICATION_EXTENSION_API_ONLY: YES")
    expect(projectYml.contains("NSExtensionPointIdentifier: com.apple.share-services"),
           "JOATShareExtension uses com.apple.share-services extension point")
    expect(projectYml.contains("SUBQUERY("), "JOATShareExtension uses strict SUBQUERY activation rule")
    expect(!projectYml.contains("TRUEPREDICATE"), "JOATShareExtension NEVER uses App-Store-rejected TRUEPREDICATE")
    expect(projectYml.contains("path: ShareExtension") && projectYml.contains("path: Sources/NavigationShared.swift"),
           "JOATShareExtension compiles only ShareExtension and Sources/NavigationShared.swift")
    expect(!projectYml.contains("Sources/Brain.swift") && !projectYml.contains("Sources/Navigation.swift"),
           "JOATShareExtension does not pull main-app Brain/Navigation targets into <25MB extension")

    // Ensure DEVELOPMENT_TEAM is never hardcoded (only ${JOAT_TEAM_ID}).
    for rawLine in projectYml.components(separatedBy: .newlines) {
        let trimmed = rawLine.trimmingCharacters(in: .whitespaces)
        if trimmed.hasPrefix("DEVELOPMENT_TEAM:") {
            expectEqual(trimmed, "DEVELOPMENT_TEAM: ${JOAT_TEAM_ID}", "DEVELOPMENT_TEAM must use ${JOAT_TEAM_ID} only")
        }
    }

    let mainEntPlist = try PropertyListSerialization.propertyList(
        from: Data(contentsOf: iosDir.appendingPathComponent("JOATBrain.entitlements")),
        format: nil
    ) as? [String: Any]
    expectEqual(
        mainEntPlist?["com.apple.security.application-groups"] as? [String],
        ["group.com.joat.brain"],
        "JOATBrain.entitlements declares group.com.joat.brain"
    )
    expectEqual(
        mainEntPlist?["com.apple.developer.navigation-app"] as? Bool,
        true,
        "JOATBrain.entitlements declares com.apple.developer.navigation-app == true"
    )

    let shareEntPlist = try PropertyListSerialization.propertyList(
        from: Data(contentsOf: shareDir.appendingPathComponent("JOATShareExtension.entitlements")),
        format: nil
    ) as? [String: Any]
    expectEqual(
        shareEntPlist?["com.apple.security.application-groups"] as? [String],
        ["group.com.joat.brain"],
        "JOATShareExtension.entitlements declares group.com.joat.brain"
    )

    let shareInfoPlist = try PropertyListSerialization.propertyList(
        from: Data(contentsOf: shareDir.appendingPathComponent("Info.plist")),
        format: nil
    ) as? [String: Any]
    expectEqual(shareInfoPlist?["CFBundleShortVersionString"] as? String, "$(MARKETING_VERSION)",
                "ShareExtension Info.plist inherits $(MARKETING_VERSION)")
    expectEqual(shareInfoPlist?["CFBundleVersion"] as? String, "$(CURRENT_PROJECT_VERSION)",
                "ShareExtension Info.plist inherits $(CURRENT_PROJECT_VERSION)")
    let nsExt = shareInfoPlist?["NSExtension"] as? [String: Any]
    expectEqual(nsExt?["NSExtensionPointIdentifier"] as? String, "com.apple.share-services",
                "ShareExtension Info.plist NSExtensionPointIdentifier")
    let extRule = (nsExt?["NSExtensionAttributes"] as? [String: Any])?["NSExtensionActivationRule"] as? String ?? ""
    expect(extRule.contains("SUBQUERY(") && !extRule.contains("TRUEPREDICATE"),
           "ShareExtension Info.plist carries strict SUBQUERY activation rule")

    // 3. Archive a real MKMapItem and verify ShareLocationResolver.extractFromMapItemData extracts
    //    exact coordinates and name with 0 network geocoding!
    let mapItem = MKMapItem(
        location: CLLocation(latitude: 37.7955, longitude: -122.3937),
        address: nil
    )
    mapItem.name = "Ferry Building"
    let archived = try NSKeyedArchiver.archivedData(withRootObject: mapItem, requiringSecureCoding: true)
    let extracted = ShareLocationResolver.extractFromMapItemData(archived)
    expectEqual(extracted?.label, "Ferry Building", "extractFromMapItemData preserves MKMapItem.name")
    expectEqual(extracted?.point, NavPoint(37.7955, -122.3937), "extractFromMapItemData extracts exact coordinates")

    // 4. Priority resolution from NSExtensionItem attachments: map-item > url > vcard > plain-text
    let mapProvider = NSItemProvider()
    mapProvider.registerDataRepresentation(
        forTypeIdentifier: "com.apple.mapkit.map-item",
        visibility: .all
    ) { completion in
        completion(archived, nil)
        return nil
    }
    let textProvider = NSItemProvider(object: "Some unrelated note text" as NSString)
    let item1 = NSExtensionItem()
    item1.attachments = [textProvider, mapProvider]
    let resolvedFromMapItem = await ShareLocationResolver.resolve(from: [item1])
    expectEqual(resolvedFromMapItem?.label, "Ferry Building", "resolve(from:) prioritizes com.apple.mapkit.map-item over plain text")
    expectEqual(resolvedFromMapItem?.point, NavPoint(37.7955, -122.3937), "resolve(from:) returns exact MKMapItem coordinates")

    let urlItem = NSExtensionItem()
    urlItem.attachments = [
        NSItemProvider(object: NSURL(string: "https://maps.apple.com/?ll=41.8789,-87.6359&q=Willis+Tower&address=233+S+Wacker+Dr")!)
    ]
    let resolvedFromURL = await ShareLocationResolver.resolve(from: [urlItem])
    expectEqual(resolvedFromURL?.label, "Willis Tower", "resolve(from:) parses Apple Maps URL label")
    expectEqual(resolvedFromURL?.address, "233 S Wacker Dr", "resolve(from:) parses Apple Maps URL address")
    expectEqual(resolvedFromURL?.point, NavPoint(41.8789, -87.6359), "resolve(from:) parses Apple Maps URL coordinates")

    // 5. ShareNavigationCoordinator offline Save Place + ~300ms Darwin ack vs disconnected fallback
    let suiteName = "com.joat.test.share.coord.\(UUID().uuidString)"
    guard let shareDefaults = UserDefaults(suiteName: suiteName) else {
        expect(false, "Created isolated UserDefaults suite for ShareNavigationCoordinator")
        return
    }
    defer { shareDefaults.removePersistentDomain(forName: suiteName) }

    let dest = ResolvedShareDestination(
        label: "Ferry Building",
        address: "1 Ferry Building, San Francisco, CA",
        point: NavPoint(37.7955, -122.3937),
        rawQuery: "1 Ferry Building, San Francisco, CA"
    )
    let savedHome = ShareNavigationCoordinator.savePlace(
        destination: dest,
        name: "Home",
        defaults: shareDefaults
    )
    expectEqual(savedHome?.name, "Home", "ShareNavigationCoordinator.savePlace writes Home directly to App Group defaults")
    let decodedPlaces = try JSONDecoder().decode(
        [SavedPlace].self,
        from: shareDefaults.data(forKey: SharedNavConfig.placesKey) ?? Data()
    )
    expectEqual(decodedPlaces.count, 1, "SavedPlace persisted in SharedNavConfig.placesKey")
    expectEqual(decodedPlaces.first?.point, NavPoint(37.7955, -122.3937), "SavedPlace persisted exact coordinates")

    // Simulate background main app acknowledging PendingNavCommand within ~80ms
    Task { @MainActor in
        try? await Task.sleep(nanoseconds: 80_000_000)
        if let rawCmd = shareDefaults.data(forKey: SharedNavConfig.pendingCommandKey),
           let cmd = try? JSONDecoder().decode(PendingNavCommand.self, from: rawCmd) {
            let ack = NavCommandAck(
                commandId: cmd.id,
                startedOnGlasses: true,
                message: "Routing on Even G2",
                acknowledgedAt: Date()
            )
            shareDefaults.set(try! JSONEncoder().encode(ack), forKey: SharedNavConfig.commandAckKey)
        }
    }
    let outcomeConnected = await ShareNavigationCoordinator.dispatchStartOnGlasses(
        destination: dest,
        mode: "walking",
        alsoSavePlaceName: nil,
        defaults: shareDefaults,
        timeoutSeconds: 0.45
    )
    expectEqual(outcomeConnected, .startedInBackground("Routing on Even G2"),
                "dispatchStartOnGlasses completes in-place when startedOnGlasses == true arrives within 450ms")

    // Simulate disconnected ack (startedOnGlasses == false) -> immediately falls back to opening inbox
    shareDefaults.removeObject(forKey: SharedNavConfig.commandAckKey)
    Task { @MainActor in
        try? await Task.sleep(nanoseconds: 50_000_000)
        if let rawCmd = shareDefaults.data(forKey: SharedNavConfig.pendingCommandKey),
           let cmd = try? JSONDecoder().decode(PendingNavCommand.self, from: rawCmd) {
            let ack = NavCommandAck(
                commandId: cmd.id,
                startedOnGlasses: false,
                message: "Glasses disconnected — opening JOAT Brain",
                acknowledgedAt: Date()
            )
            shareDefaults.set(try! JSONEncoder().encode(ack), forKey: SharedNavConfig.commandAckKey)
        }
    }
    let outcomeDisconnected = await ShareNavigationCoordinator.dispatchStartOnGlasses(
        destination: dest,
        mode: "driving",
        alsoSavePlaceName: nil,
        defaults: shareDefaults,
        timeoutSeconds: 0.45
    )
    expectEqual(outcomeDisconnected, .openHostAppInbox,
                "dispatchStartOnGlasses triggers joatbrain://navigation/inbox fallback when glasses disconnected")
}

@MainActor
private func testReviewerRegressions() async {
    // 1. Navigation.spokenDirections two-way syncs when defaults / JOATSettings.shared.navigation.spokenDirections changes
    let suiteName = "com.joat.test.nav.review164.\(UUID().uuidString)"
    guard let defaults = UserDefaults(suiteName: suiteName) else {
        expect(false, "Created isolated UserDefaults suite for review #164 regressions")
        return
    }
    defer { defaults.removePersistentDomain(forName: suiteName) }

    let link = TestPluginLink()
    let nav = Navigation(link: link, defaults: defaults)
    expectEqual(nav.spokenDirections, true, "spokenDirections initially true")

    defaults.set(false, forKey: Navigation.spokenDirectionsKey)
    expectEqual(nav.spokenDirections, false, "External defaults mutation updates nav.spokenDirections to false")

    defaults.set(true, forKey: Navigation.spokenDirectionsKey)
    expectEqual(nav.spokenDirections, true, "External defaults mutation updates nav.spokenDirections back to true")

    if let runtimeNav = JOATRuntime.shared.brain?.navigation {
        let priorSetting = JOATSettings.shared.navigation.spokenDirections
        defer { JOATSettings.shared.navigation.spokenDirections = priorSetting }
        JOATSettings.shared.navigation.spokenDirections = false
        expectEqual(runtimeNav.spokenDirections, false,
                    "Toggling JOATSettings.shared.navigation.spokenDirections = false updates runtime Navigation.spokenDirections")
        JOATSettings.shared.navigation.spokenDirections = true
        expectEqual(runtimeNav.spokenDirections, true,
                    "Toggling JOATSettings.shared.navigation.spokenDirections = true updates runtime Navigation.spokenDirections")
    }

    // 2. Mid-flight disconnect / startFromPhone error MUST leave pendingCommandKey unconsumed when startedOnGlasses == false
    var connectionChecks = 0
    nav.isPluginConnected = {
        connectionChecks += 1
        // Connected on initial processPendingCommandFromDefaults gate, drops before startFromPhone completes
        return connectionChecks == 1
    }
    let midFlightDropCmd = PendingNavCommand(
        id: "cmd-midflight-drop",
        createdAt: Date(),
        action: .startOnGlasses,
        label: "Ferry Building",
        address: "1 Ferry Building, San Francisco, CA",
        point: NavPoint(37.7955, -122.3937),
        rawQuery: "1 Ferry Building, San Francisco, CA",
        mode: "walking",
        alsoSavePlaceName: nil
    )
    defaults.set(try! JSONEncoder().encode(midFlightDropCmd), forKey: SharedNavConfig.pendingCommandKey)
    defaults.removeObject(forKey: SharedNavConfig.commandAckKey)

    await nav.processPendingCommandFromDefaults()

    if let ackData = defaults.data(forKey: SharedNavConfig.commandAckKey),
       let ack = try? JSONDecoder().decode(NavCommandAck.self, from: ackData) {
        expectEqual(ack.commandId, "cmd-midflight-drop", "Mid-flight drop writes ack for cmd-midflight-drop")
        expectEqual(ack.startedOnGlasses, false, "Mid-flight drop ack reports startedOnGlasses == false")
    } else {
        expect(false, "Expected NavCommandAck on mid-flight connection drop")
    }
    expect(defaults.data(forKey: SharedNavConfig.pendingCommandKey) != nil,
           "Mid-flight failure MUST leave pendingCommandKey unconsumed for joatbrain://navigation/inbox handoff")

    // 3. Ungeocoded incoming URLs with both label and q/address search MapKit for the address/query instead of label
    guard let runtimeNav = JOATRuntime.shared.brain?.navigation else {
        expect(false, "Runtime navigation available")
        return
    }
    let priorConnected = runtimeNav.isPluginConnected
    runtimeNav.isPluginConnected = { true }
    defer {
        runtimeNav.stopFromPhone()
        runtimeNav.isPluginConnected = priorConnected
    }

    let handledUngeocodedJoat = JOATRuntime.handleIncomingURL(
        URL(string: "joatbrain://navigate?q=1600+Amphitheatre+Pkwy%2C+Mountain+View&label=Office")!
    )
    expectEqual(handledUngeocodedJoat, true, "Ungeocoded joatbrain://navigate returns true")
    expectEqual(
        runtimeNav.activeSummary?.destinationLabel,
        "1600 Amphitheatre Pkwy, Mountain View",
        "Ungeocoded joatbrain://navigate with non-saved label searches address/query instead of label"
    )
    runtimeNav.stopFromPhone()

    let handledUngeocodedAppleMaps = JOATRuntime.handleIncomingURL(
        URL(string: "https://maps.apple.com/?q=Friend&address=233+S+Wacker+Dr%2C+Chicago")!
    )
    expectEqual(handledUngeocodedAppleMaps, true, "Ungeocoded Apple Maps URL returns true")
    expectEqual(
        runtimeNav.activeSummary?.destinationLabel,
        "233 S Wacker Dr, Chicago",
        "Ungeocoded Apple Maps URL with label + address searches street address instead of label"
    )
    runtimeNav.stopFromPhone()
}

func runEntry() {
    let sema = DispatchSemaphore(value: 0)
    Task { @MainActor in
        do {
            testPreferredModeFallbackWithoutBreakingGrammar()
            await testPendingNavCommandProcessingAndPlacesReload()
            try await testIncomingURLRoutingAndShortcuts()
            try await testShareExtensionTargetIsolationAndResolver()
            await testReviewerRegressions()
            JOATRuntime.shared.brain?.pomodoro.reset()
            JOATRuntime.shared.keepAlive.stop()
            print("PASS: all \(passedAssertions) Wave 2C navigation share, Darwin handoff, URL routing, and Shortcuts assertions succeeded.")
        } catch {
            fputs("FAIL: unexpected error thrown: \(error)\n", stderr)
            exit(1)
        }
        sema.signal()
    }
    while sema.wait(timeout: .now()) == .timedOut {
        RunLoop.main.run(until: Date().addingTimeInterval(0.01))
    }
}
#endif

runEntry()
