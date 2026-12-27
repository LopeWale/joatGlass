// Standalone unit test suite for iOS Navigation Completion (Task 2):
// - NavPoint distance in meters
// - Mode-aware voice grammar (Navigation.parsedQuery) & driving policy
// - One-shot non-destructive legacy place migration, phone CRUD, selectable NAVIGATION menu,
//   clean session replacement, and turn-by-turn spoken headphone cues.
//
// Run directly via:
//   DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer xcrun swift \
//     tests/ios/test_navigation_and_grammar.swift

import Foundation

#if !JOAT_COMPILED_WITH_SOURCES
func runEntry() {
    let testFile = URL(fileURLWithPath: #filePath)
    let repoRoot = testFile
        .deletingLastPathComponent()
        .deletingLastPathComponent()
        .deletingLastPathComponent()
    let sourcesDir = repoRoot.appendingPathComponent("apps/ios-companion/Sources")
    let navSharedFile = sourcesDir.appendingPathComponent("NavigationShared.swift")
    if FileManager.default.fileExists(atPath: navSharedFile.path) {
        let tc = Process()
        tc.executableURL = URL(fileURLWithPath: "/usr/bin/xcrun")
        tc.arguments = ["swiftc", "-typecheck", navSharedFile.path]
        tc.environment = ProcessInfo.processInfo.environment
        do {
            try tc.run()
            tc.waitUntilExit()
        } catch {
            fputs("Failed to launch standalone swiftc -typecheck for NavigationShared.swift: \(error)\n", stderr)
            exit(1)
        }
        if tc.terminationStatus != 0 {
            fputs("FAIL: NavigationShared.swift failed standalone macOS swiftc -typecheck (must use Foundation + CoreLocation only)\n", stderr)
            exit(tc.terminationStatus)
        }
    }

    let sourceFiles = [
        "Log.swift",
        "JOATSettings.swift",
        "NavigationShared.swift",
        "Features.swift",
        "Confirm.swift",
        "Prompts.swift",
        "WakeGate.swift",
        "PanelPublisher.swift",
        "PhoneLocation.swift",
        "NavigationMaps.swift",
        "G2BMP4Encoder.swift",
        "G2ImageCodec.swift",
        "Navigation.swift",
    ].map { sourcesDir.appendingPathComponent($0).path }

    let tempDir = FileManager.default.temporaryDirectory
        .appendingPathComponent("joat_test_nav_\(ProcessInfo.processInfo.processIdentifier)")
    try? FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: tempDir) }

    let mainSwift = tempDir.appendingPathComponent("main.swift")
    let outBinary = tempDir.appendingPathComponent("runner")
    do {
        try FileManager.default.copyItem(at: testFile, to: mainSwift)
    } catch {
        fputs("Failed to stage main.swift: \(error)\n", stderr)
        exit(1)
    }

    let proc = Process()
    proc.executableURL = URL(fileURLWithPath: "/usr/bin/xcrun")
    proc.arguments = ["--sdk", "iphonesimulator", "swiftc", "-target", "arm64-apple-ios26.0-simulator", "-j", "4", "-suppress-warnings", "-DJOAT_COMPILED_WITH_SOURCES"] + sourceFiles + [mainSwift.path, "-o", outBinary.path]
    proc.environment = ProcessInfo.processInfo.environment
    do {
        try proc.run()
        proc.waitUntilExit()
    } catch {
        fputs("Failed to launch swiftc: \(error)\n", stderr)
        exit(1)
    }
    if proc.terminationStatus != 0 {
        exit(proc.terminationStatus)
    }

    let runProc = Process()
    runProc.executableURL = URL(fileURLWithPath: "/usr/bin/xcrun")
    runProc.arguments = ["simctl", "spawn", "booted", outBinary.path]
    runProc.environment = ProcessInfo.processInfo.environment
    do {
        try runProc.run()
        runProc.waitUntilExit()
        exit(runProc.terminationStatus)
    } catch {
        fputs("Failed to run compiled test binary: \(error)\n", stderr)
        exit(1)
    }
}
#else

import MapKit

struct CommandReply {
    let text: String
    let activated: Bool
}

protocol VoiceCommand: AnyObject {
    func handle(_ request: String) -> CommandReply?
}

enum Grammar {
    static func match(_ re: NSRegularExpression, _ text: String, groups: [String] = []) -> [String: String]? {
        let range = NSRange(text.startIndex..., in: text)
        guard let m = re.firstMatch(in: text, range: range),
              m.range.location == 0, m.range.length == range.length else { return nil }
        var out: [String: String] = [:]
        for g in groups {
            let r = m.range(withName: g)
            if r.location != NSNotFound, let rr = Range(r, in: text) { out[g] = String(text[rr]) }
        }
        return out
    }
}

private var passedAssertions = 0

private func expect(_ condition: @autoclosure () -> Bool, _ message: String, file: StaticString = #file, line: UInt = #line) {
    if !condition() {
        fputs("FAIL [\(file):\(line)]: \(message)\n", stderr)
        exit(1)
    }
    passedAssertions += 1
}

private func expectEqual<T: Equatable>(_ actual: T, _ expected: T, _ message: String, file: StaticString = #file, line: UInt = #line) {
    if actual != expected {
        fputs("FAIL [\(file):\(line)]: \(message)\n  actual:   \(actual)\n  expected: \(expected)\n", stderr)
        exit(1)
    }
    passedAssertions += 1
}

private func testPointDistance() {
    // One degree of latitude is about 111,194.9 m on the 6,371 km sphere.
    let start = NavPoint(41.8800, -87.6300)
    expectEqual(start.meters(to: start), 0, "No movement is 0 m")
    let north = NavPoint(41.8800 + 540.0 / 111_194.9, -87.6300)
    expect(abs(start.meters(to: north) - 540) < 0.5, "540 m north measures 540 m")
    let east = NavPoint(41.8800, -87.6300 + 540.0 / 111_194.9)
    expect(abs(start.meters(to: east) - 540 * cos(41.88 * .pi / 180)) < 0.5, "Longitude narrows with latitude")
    expectEqual(start.meters(to: north), north.meters(to: start), "Distance is the same both ways")
}

private func testParsedQueryAndPolicies() {
    if let q1 = Navigation.parsedQuery("walk to Starbucks") {
        expectEqual(q1.destination, "Starbucks", "walk to Starbucks destination")
        expectEqual(q1.mode, "walking", "walk to Starbucks mode")
    } else {
        expect(false, "Expected match for 'walk to Starbucks'")
    }

    if let q2 = Navigation.parsedQuery("drive home") {
        expectEqual(q2.destination, "home", "drive home destination")
        expectEqual(q2.mode, "driving", "drive home mode")
    } else {
        expect(false, "Expected match for 'drive home'")
    }

    if let q3 = Navigation.parsedQuery("bike to the park") {
        expectEqual(q3.destination, "the park", "bike to the park destination")
        expectEqual(q3.mode, "cycling", "bike to the park mode")
    } else {
        expect(false, "Expected match for 'bike to the park'")
    }

    // Post-stop dictation cleaning preserves CLI flags (-i), file extensions (.ts), domains (.com), and emails:
    expectEqual(
        Prompts.cleanStoppedText("run grep -i error in main.ts and check github.com. i'll email alex@gmail.com"),
        "Run grep -i error in main.ts and check github.com. I'll email alex@gmail.com",
        "cleanStoppedText preserves -i flags, .ts/.com extensions, and capitalizes next sentence cleanly"
    )
    expectEqual(
        Prompts.cleanStoppedText("alex@gmail.com"),
        "alex@gmail.com",
        "cleanStoppedText leaves leading email address lowercase"
    )

    if let q4 = Navigation.parsedQuery("Hey JOAT, driving directions to 233 S Wacker Dr!") {
        expectEqual(q4.destination, "233 S Wacker Dr", "driving directions destination")
        expectEqual(q4.mode, "driving", "driving directions mode")
    } else {
        expect(false, "Expected match for 'driving directions to ...'")
    }

    if let q5 = Navigation.parsedQuery("walking directions to Union Station") {
        expectEqual(q5.destination, "Union Station", "walking directions destination")
        expectEqual(q5.mode, "walking", "walking directions mode")
    } else {
        expect(false, "Expected match for 'walking directions to ...'")
    }

    if let q6 = Navigation.parsedQuery("cycling directions to Millennium Park") {
        expectEqual(q6.destination, "Millennium Park", "cycling directions destination")
        expectEqual(q6.mode, "cycling", "cycling directions mode")
    } else {
        expect(false, "Expected match for 'cycling directions to ...'")
    }

    if let q7 = Navigation.parsedQuery("navigate to Navy Pier") {
        expectEqual(q7.destination, "Navy Pier", "navigate to Navy Pier destination")
        expectEqual(q7.mode, nil, "generic navigate leaves mode nil")
    } else {
        expect(false, "Expected match for 'navigate to Navy Pier'")
    }

    expect(Navigation.parsedQuery("drive carefully today") == nil, "Non-navigation 'drive carefully' ignored")
    expect(Navigation.parsedQuery("walk the dog") == nil, "Non-navigation 'walk the dog' ignored")

    let drivePolicy = NavigationMaps.policy("driving")
    expectEqual(drivePolicy["corridorRadiusM"] as? Double, 50.0, "Driving corridorRadiusM == 50")
    expectEqual(drivePolicy["arrivalRadiusM"] as? Double, 40.0, "Driving arrivalRadiusM == 40")
    expectEqual(drivePolicy["maxAccuracyM"] as? Double, 45.0, "Driving maxAccuracyM == 45")
    expectEqual(drivePolicy["searchForwardM"] as? Double, 1500.0, "Driving searchForwardM == 1500")
}

private final class MockPluginLink: PluginLink {
    var sent: [[String: Any]] = []
    func send(_ object: [String: Any]) {
        sent.append(object)
    }
}

private func testPlaceMigrationMenuAndSessionLifecycle() {
    let suiteName = "com.joat.test.nav.\(UUID().uuidString)"
    guard let defaults = UserDefaults(suiteName: suiteName) else {
        expect(false, "Created isolated UserDefaults suite")
        return
    }
    defer { defaults.removePersistentDomain(forName: suiteName) }

    let link = MockPluginLink()
    let nav = Navigation(link: link, defaults: defaults)
    expectEqual(nav.spokenDirections, true, "spokenDirections defaults to true")

    // 1. Legacy plugin push imports once
    let legacyHome: [String: Any] = [
        "id": "legacy-home",
        "name": "Home",
        "address": "100 Main St",
        "latitude": 41.881,
        "longitude": -87.632,
    ]
    let legacyWork: [String: Any] = [
        "id": "legacy-work",
        "name": "Work",
        "address": "233 S Wacker Dr",
        "latitude": 41.8789,
        "longitude": -87.6359,
    ]
    nav.acceptPlaces(["places": [legacyHome, legacyWork]])
    expectEqual(nav.places.map(\.id), ["legacy-home", "legacy-work"], "Imported initial legacy places")

    // 2. Empty `places: []` on reconnect never wipes phone places
    nav.acceptPlaces(["places": []])
    expectEqual(nav.places.count, 2, "Empty legacy places array ignored")

    // 3. Delete `legacy-home` on phone; reconnect with `[legacyHome, legacyWork, legacyGym]`
    //    must NOT resurrect `legacy-home`, while importing new `legacy-gym` once!
    nav.removePlace(id: "legacy-home")
    expectEqual(nav.places.map(\.id), ["legacy-work"], "Removed legacy-home")

    let legacyGym: [String: Any] = [
        "id": "legacy-gym",
        "name": "Gym",
        "address": "50 E Monroe St",
        "latitude": 41.8807,
        "longitude": -87.6258,
    ]
    nav.acceptPlaces(["places": [legacyHome, legacyWork, legacyGym]])
    expectEqual(nav.places.map(\.id), ["legacy-work", "legacy-gym"], "Deleted legacy-home never resurrected; new legacy-gym imported once")

    // 4. Phone upsert & offline guard
    let coffee = nav.upsertPlace(name: "Blue Bottle", address: "313 W Wolf Point", point: NavPoint(41.888, -87.636))
    expect(coffee != nil, "Upserted phone place")
    expectEqual(nav.places.count, 3, "Three saved places stored")

    nav.isPluginConnected = { false }
    let disconnectedErr = nav.startFromPhone(destination: "Work", mode: "driving")
    expectEqual(disconnectedErr, "Connect your Even G2 glasses in JOAT Brain first.", "Disconnected startFromPhone returns helpful error")

    // 5. Connected startFromPhone + clean session replacement + selectable menu rows
    nav.isPluginConnected = { true }
    let err1 = nav.startFromPhone(destination: "Work", mode: "driving")
    expectEqual(err1, nil, "First startFromPhone succeeded")
    let firstSessionId = nav.session?.sessionId
    expect(firstSessionId != nil, "Active session created")

    let activeRows = nav.pageRows()
    expect(activeRows.count == 6, "Menu has 2 active controls + 1 prompt row + 3 saved places")
    expect(activeRows[0].hasPrefix("➤ Show active guidance (Work)"), "Row 0 shows active guidance")
    expect(activeRows[1].hasPrefix("⏹ Stop navigation (Work)"), "Row 1 stops navigation")
    expectEqual(activeRows[2], "➤ Navigate to a place…", "Row 2 opens Where to? prompt")
    expect(activeRows[3].hasPrefix("➤ Work · 233 S Wacker Dr"), "Row 3 is tappable Work saved place")

    // Tapping Row 0 sends navigation.resume
    nav.selectPageRow(0)
    expect(link.sent.contains(where: { $0.string("kind") == "navigation.resume" && $0.string("sessionId") == firstSessionId }),
           "Tapping row 0 sends navigation.resume")

    // Starting a second route cleanly replaces the first instead of rejecting!
    let err2 = nav.start("Navy Pier", initialMode: "walking")
    expectEqual(err2, nil, "Second start cleanly replaced active session")
    expect(nav.session?.sessionId != firstSessionId, "New session ID assigned")
    expect(link.sent.contains(where: { $0.string("kind") == "navigation.stop" && $0.string("sessionId") == firstSessionId }),
           "Old session sent navigation.stop on replacement")

    // Tapping Row 1 on refreshed menu stops navigation in place
    _ = nav.pageRows()
    nav.selectPageRow(1)
    expect(nav.session == nil, "Tapping Stop navigation ended session")
    expect(nav.activeSummary == nil, "activeSummary cleared on stop")
    let idleRows = nav.pageRows()
    expectEqual(idleRows[0], "➤ Navigate to a place…", "Idle menu starts with Navigate to a place…")

    // 6. Tapping '➤ Navigate to a place…' opens Prompts.ask with ownerKind == "capability"
    let prompts = Prompts(link: link)
    nav.prompts = prompts
    link.sent.removeAll()
    nav.selectPageRow(0)
    let promptFrame = link.sent.first { $0.string("kind") == "prompt.present" }
    expect(promptFrame != nil, "Tapping Navigate to a place… sends prompt.present")
    expectEqual(promptFrame?.string("ownerKind"), "capability", "prompt.present uses ownerKind == capability")
    expectEqual(promptFrame?.string("question"), "Where to?", "prompt.present asks Where to?")
    expectEqual(promptFrame?.string("field"), "destination", "prompt.present sets field == destination")
    prompts.cancel("test cleanup")
}

private func testSpokenTurnByTurnCues() {
    let suiteName = "com.joat.test.cues.\(UUID().uuidString)"
    guard let defaults = UserDefaults(suiteName: suiteName) else {
        expect(false, "Created cues UserDefaults suite")
        return
    }
    defer { defaults.removePersistentDomain(forName: suiteName) }

    let link = MockPluginLink()
    let nav = Navigation(link: link, defaults: defaults)
    var cues: [String] = []
    nav.sayCue = { cues.append($0) }

    // Seed an active driving session to a coordinate candidate and simulate origin + route + state uplinks
    let dest = NavCandidate(
        choiceId: "mk-pier",
        label: "Navy Pier",
        address: "600 E Grand Ave",
        point: NavPoint(41.8917, -87.6086)
    )
    _ = nav.startFromPhone(destination: "Navy Pier", candidate: dest, mode: "driving")
    guard let session = nav.session else {
        expect(false, "Session created for cues test")
        return
    }
    let sessionId = session.sessionId

    let sampleRoute = NavRoute(
        routeId: "mk-test-route-1",
        etaMinutes: 6.0,
        mode: "driving",
        geometry: [
            NavPoint(41.8789, -87.6359),
            NavPoint(41.8917, -87.6240),
            NavPoint(41.8917, -87.6086),
        ],
        steps: [
            NavStep(id: "step-1", maneuver: "depart", instruction: "Head north on N Wacker Dr", alongM: 0),
            NavStep(id: "step-2", maneuver: "turn_right", instruction: "Turn right onto E Grand Ave", alongM: 1400),
            NavStep(id: "step-3", maneuver: "arrive", instruction: "You have arrived at your destination", alongM: 2500),
        ]
    )
    session.injectRouteForTesting(sampleRoute, origin: NavPoint(41.8789, -87.6359), installNow: true)
    expect(link.sent.contains(where: { $0.string("kind") == "navigation.route" && $0.string("routeId") == "mk-test-route-1" }),
           "Auto-installed route sent navigation.route without preview")

    // Acknowledge route installation -> speaks start cue, claims G2 lens via navigation.resume, + updates activeSummary
    nav.handle(kind: "navigation.route.ack", message: [
        "sessionId": sessionId,
        "routeId": "mk-test-route-1",
        "revision": 1,
        "outcome": "installed",
    ])
    expect(link.sent.contains(where: { $0.string("kind") == "navigation.resume" && $0.string("sessionId") == sessionId }),
           "autoInstall route ack sends navigation.resume so Start on Glasses claims G2 lens")
    expectEqual(cues.count, 1, "Spoke route start cue on install")
    expect(cues[0].contains("Starting driving directions to Navy Pier"), "Start cue mentions mode and destination")
    expectEqual(nav.activeSummary?.phase, "guidance", "activeSummary enters guidance phase")
    expectEqual(nav.activeSummary?.routeGeometry.count, 3, "activeSummary exposes routeGeometry")

    // Advance to step-2 far out (350 m > 100 m driving threshold) -> speaks once, dedupes at 310 m
    nav.handle(kind: "navigation.state", message: [
        "sessionId": sessionId, "routeId": "mk-test-route-1", "revision": 1, "sequence": 1,
        "state": "guidance", "stepId": "step-2", "maneuver": "turn_right",
        "instruction": "Turn right onto E Grand Ave", "maneuverDistanceM": 350.0,
        "remainingDistanceM": 1450.0, "etaMinutes": 4.0,
    ])
    expectEqual(cues.count, 2, "Spoke new step cue at 350 m")
    expect(cues[1].contains("In 350 meters, turn right onto E Grand Ave"), "Formatted distant step cue")

    nav.handle(kind: "navigation.state", message: [
        "sessionId": sessionId, "routeId": "mk-test-route-1", "revision": 1, "sequence": 2,
        "state": "guidance", "stepId": "step-2", "maneuver": "turn_right",
        "instruction": "Turn right onto E Grand Ave", "maneuverDistanceM": 310.0,
    ])
    expectEqual(cues.count, 2, "Did not repeat step-2 cue before approach threshold")

    // Cross <= 100 m driving threshold (90 m) -> speaks approach cue once, dedupes at 60 m
    nav.handle(kind: "navigation.state", message: [
        "sessionId": sessionId, "routeId": "mk-test-route-1", "revision": 1, "sequence": 3,
        "state": "guidance", "stepId": "step-2", "maneuver": "turn_right",
        "instruction": "Turn right onto E Grand Ave", "maneuverDistanceM": 90.0,
    ])
    expectEqual(cues.count, 3, "Spoke <= 100 m driving approach cue")
    expect(cues[2].contains("In 90 meters, turn right onto E Grand Ave"), "Approach cue spoken at 90 m")

    nav.handle(kind: "navigation.state", message: [
        "sessionId": sessionId, "routeId": "mk-test-route-1", "revision": 1, "sequence": 4,
        "state": "guidance", "stepId": "step-2", "maneuver": "turn_right",
        "instruction": "Turn right onto E Grand Ave", "maneuverDistanceM": 60.0,
    ])
    expectEqual(cues.count, 3, "Approach cue not repeated at 60 m")

    // Wrong-way + off-route + muted check + arrival
    nav.handle(kind: "navigation.state", message: [
        "sessionId": sessionId, "routeId": "mk-test-route-1", "revision": 1, "sequence": 5,
        "state": "wrong_way",
    ])
    expectEqual(cues.count, 4, "Spoke wrong_way alert")
    expect(cues[3].contains("Wrong direction"), "Wrong direction wording")

    nav.spokenDirections = false
    expectEqual(defaults.bool(forKey: Navigation.spokenDirectionsKey), false, "Persisted spokenDirections = false")
    nav.handle(kind: "navigation.state", message: [
        "sessionId": sessionId, "routeId": "mk-test-route-1", "revision": 1, "sequence": 6,
        "state": "off_route",
    ])
    expectEqual(cues.count, 4, "Muted spokenDirections suppresses off_route audio")
    expectEqual(nav.activeSummary?.phase, "rerouting", "activeSummary still updates to rerouting while muted")

    nav.spokenDirections = true
    expectEqual(defaults.bool(forKey: Navigation.spokenDirectionsKey), true, "Persisted spokenDirections = true")
    nav.handle(kind: "navigation.state", message: [
        "sessionId": sessionId, "routeId": "mk-test-route-1", "revision": 1, "sequence": 7,
        "state": "arrived",
    ])
    expectEqual(cues.count, 5, "Spoke arrival cue once re-enabled")
    expect(cues[4].contains("You have arrived at Navy Pier"), "Arrival cue names destination")
    expectEqual(nav.activeSummary?.arrived, true, "activeSummary marked arrived")
    expectEqual(nav.activeSummary?.phase, "arrived", "activeSummary phase == arrived")
    nav.stopFromPhone()
}

private func testSharedAddressParserAndHandoffModels() {
    // 1. geo: with real coordinates vs Review Focus #5 geo:0,0?q=... Null-Island guard
    let geoCoord = SharedAddressParser.parse(url: URL(string: "geo:37.7955,-122.3937?q=Ferry+Building")!)
    expectEqual(geoCoord?.point, NavPoint(37.7955, -122.3937), "geo: parses lat,lon")
    expectEqual(geoCoord?.label, "Ferry Building", "geo: decodes + in q=")
    expectEqual(geoCoord?.intent, .navigate(mode: nil), "geo: defaults to navigate intent")

    let geoZero = SharedAddressParser.parse(url: URL(string: "geo:0,0?q=1600+Amphitheatre+Pkwy%2C+Mountain+View")!)
    expectEqual(geoZero?.point, nil, "geo:0,0?q=... MUST NOT route to Null Island (0,0)")
    expectEqual(geoZero?.rawQuery, "1600 Amphitheatre Pkwy, Mountain View", "geo:0,0 extracts decoded address query")

    // 2. EU/Japan Apple Default Navigation geo-navigation:///directions & /place
    let geoNavDir = SharedAddressParser.parse(
        url: URL(string: "geo-navigation:///directions?destination=41.8826,-87.6226")!
    )
    expectEqual(geoNavDir?.point, NavPoint(41.8826, -87.6226), "geo-navigation directions coordinate")

    let geoNavDirAddr = SharedAddressParser.parse(
        url: URL(string: "geo-navigation:///directions?destination=201+E+Randolph+St%2C+Chicago")!
    )
    expectEqual(geoNavDirAddr?.point, nil, "geo-navigation directions address leaves point nil for geocoding")
    expectEqual(geoNavDirAddr?.rawQuery, "201 E Randolph St, Chicago", "geo-navigation directions address query")

    let geoNavPlace = SharedAddressParser.parse(
        url: URL(string: "geo-navigation:///place?coordinate=35.6812,139.7671&address=Tokyo%20Station")!
    )
    expectEqual(geoNavPlace?.point, NavPoint(35.6812, 139.7671), "geo-navigation place coordinate")
    expectEqual(geoNavPlace?.address, "Tokyo Station", "geo-navigation place address")

    // 3. Apple Maps & Google Maps URLs
    let appleURL = SharedAddressParser.parse(
        url: URL(string: "https://maps.apple.com/?ll=41.8789,-87.6359&q=Willis+Tower&address=233+S+Wacker+Dr")!
    )
    expectEqual(appleURL?.point, NavPoint(41.8789, -87.6359), "Apple Maps ll=")
    expectEqual(appleURL?.label, "Willis Tower", "Apple Maps q=")
    expectEqual(appleURL?.address, "233 S Wacker Dr", "Apple Maps address=")

    let googleURL = SharedAddressParser.parse(
        url: URL(string: "https://www.google.com/maps/place/Navy+Pier/@41.8917,-87.6086,17z/data=!3m1!4b1")!
    )
    expectEqual(googleURL?.point, NavPoint(41.8917, -87.6086), "Google Maps @lat,lon")
    expectEqual(googleURL?.label, "Navy Pier", "Google Maps /place/<Name>")

    let googleSearchURL = SharedAddressParser.parse(
        url: URL(string: "https://www.google.com/maps/search/?api=1&query=313+W+Wolf+Point+Plaza")!
    )
    expectEqual(googleSearchURL?.rawQuery, "313 W Wolf Point Plaza", "Google Maps query= decodes +")

    // 4. joatbrain://navigate, joatbrain://place, joatbrain://navigation/inbox, and OAuth exclusion
    let jbNav = SharedAddressParser.parse(
        url: URL(string: "joatbrain://navigate?q=201+E+Randolph+St&lat=41.8826&lon=-87.6226&label=Millennium+Park&mode=cycling")!
    )
    expectEqual(jbNav?.intent, .navigate(mode: "cycling"), "joatbrain://navigate mode")
    expectEqual(jbNav?.point, NavPoint(41.8826, -87.6226), "joatbrain://navigate point")
    expectEqual(jbNav?.label, "Millennium Park", "joatbrain://navigate label")

    let jbPlace = SharedAddressParser.parse(
        url: URL(string: "joatbrain://place?name=Office&address=313+W+Wolf+Point+Plaza&lat=41.8881&lon=-87.6375")!
    )
    expectEqual(jbPlace?.intent, .savePlace, "joatbrain://place intent")
    expectEqual(jbPlace?.label, "Office", "joatbrain://place name")
    expectEqual(jbPlace?.address, "313 W Wolf Point Plaza", "joatbrain://place address")
    expectEqual(jbPlace?.point, NavPoint(41.8881, -87.6375), "joatbrain://place point")

    expectEqual(
        SharedAddressParser.parse(url: URL(string: "joatbrain://oauth/callback?code=abc&state=xyz")!),
        nil,
        "SharedAddressParser NEVER claims joatbrain://oauth/*"
    )
    expectEqual(
        SharedAddressParser.parse(url: URL(string: "joatbrain://navigation/inbox")!)?.intent,
        .openInbox,
        "joatbrain://navigation/inbox parses to .openInbox"
    )

    // 5. RFC 6350 / 2426 vCard ADR / FN / ORG parsing
    let vcf = """
    BEGIN:VCARD
    VERSION:3.0
    FN:Blue Bottle Coffee
    ADR;TYPE=WORK:;;313 W Wolf Point Plaza;Chicago;IL;60654;USA
    END:VCARD
    """.data(using: .utf8)!
    let parsedVCF = SharedAddressParser.parse(vCardData: vcf)
    expectEqual(parsedVCF?.label, "Blue Bottle Coffee", "vCard FN label")
    expect(parsedVCF?.rawQuery.contains("313 W Wolf Point Plaza") == true && parsedVCF?.rawQuery.contains("Chicago") == true, "vCard street + city")

    let vcfOrg = """
    BEGIN:VCARD
    VERSION:3.0
    ORG:Art Institute of Chicago
    item1.ADR;type=WORK;type=pref:;;111 S Michigan Ave;Chicago;IL;60603;United States
    GEO:41.8796;-87.6237
    END:VCARD
    """.data(using: .utf8)!
    let parsedOrgVCF = SharedAddressParser.parse(vCardData: vcfOrg)
    expectEqual(parsedOrgVCF?.label, "Art Institute of Chicago", "vCard ORG fallback label")
    expectEqual(parsedOrgVCF?.point, NavPoint(41.8796, -87.6237), "vCard GEO lat;lon")

    // 6. Plain street address extraction
    let parsedPlain = SharedAddressParser.parse(plainText: "Meet me at 233 S Wacker Dr, Chicago, IL 60606 at 5pm")
    expect(parsedPlain?.rawQuery.contains("233 S Wacker Dr") == true && parsedPlain?.rawQuery.contains("Chicago") == true, "Plain street address detected via NSDataDetector")

    // 7. PendingNavCommand expiry & NavCommandAck Codable + Notification.Name constants
    let baseNow = Date(timeIntervalSince1970: 1_796_800_000)
    let cmd = PendingNavCommand(
        id: "cmd-1",
        createdAt: baseNow,
        action: .startOnGlasses,
        label: "Navy Pier",
        address: "600 E Grand Ave, Chicago, IL",
        point: NavPoint(41.8917, -87.6086),
        rawQuery: "600 E Grand Ave, Chicago, IL",
        mode: "walking",
        alsoSavePlaceName: nil
    )
    expectEqual(cmd.isExpired(now: baseNow.addingTimeInterval(59)), false, "59s command is fresh")
    expectEqual(cmd.isExpired(now: baseNow.addingTimeInterval(61)), true, "61s command (> SharedNavConfig.maxCommandAgeSeconds) is expired")
    let ack = NavCommandAck(commandId: "cmd-1", startedOnGlasses: true, message: "Routing on Even G2", acknowledgedAt: baseNow)
    let decodedAck = try! JSONDecoder().decode(NavCommandAck.self, from: JSONEncoder().encode(ack))
    expectEqual(decodedAck, ack, "NavCommandAck round-trip Codable")
    expectEqual(Notification.Name.joatNavigationOpenUI.rawValue, "joat.navigation.openUI", "joatNavigationOpenUI notification name")
    expectEqual(Notification.Name.joatNavigationConsumeInbox.rawValue, "joat.navigation.consumeInbox", "joatNavigationConsumeInbox notification name")
}

private func testG2BMP4Encoder() {
    let width = 200
    let height = 100
    var levels = [UInt8](repeating: 0, count: width * height)
    // Mark top-left pixel (x=0, y=0) = 15, bottom-right pixel (x=199, y=99) = 7
    levels[0] = 15
    levels[(height - 1) * width + (width - 1)] = 7
    let bmp = G2BMP4Encoder.encode4BitLevels(levels, width: width, height: height)
    expect(bmp != nil, "G2BMP4Encoder produces valid BMP4 for 200x100")
    if let bmp {
        let bytes = [UInt8](bmp)
        let rowStride = G2BMP4Encoder.rowStrideBytes(width: width)
        expectEqual(rowStride, 100, "200px at 4bpp => 100B stride (4-byte aligned)")
        expectEqual(bytes.count, G2BMP4Encoder.headerByteCount + rowStride * height, "BMP4 exact file size")
        expectEqual(bytes[0], 0x42, "BMP4 'B'")
        expectEqual(bytes[1], 0x4D, "BMP4 'M'")
        // bfOffBits at offset 10..13 = 118
        expectEqual(bytes[10], 118, "BMP4 bfOffBits == 118")
        // biBitCount at offset 28..29 = 4
        expectEqual(bytes[28], 4, "BMP4 biBitCount == 4")
        // Bottom-up row order: row 0 in file is y = height - 1 (bottom), last byte low nibble = 7
        let bottomRowLastByte = bytes[G2BMP4Encoder.headerByteCount + rowStride - 1]
        expectEqual(bottomRowLastByte & 0x0F, 7, "Bottom-right pixel stored in first file row low nibble")
        // Top row (y = 0) is last row in file, first byte high nibble = 15
        let topRowFirstByte = bytes[G2BMP4Encoder.headerByteCount + (height - 1) * rowStride]
        expectEqual((topRowFirstByte >> 4) & 0x0F, 15, "Top-left pixel stored in last file row high nibble")
    }
    expect(G2BMP4Encoder.encode4BitLevels([UInt8](repeating: 0, count: 100), width: 10, height: 10) == nil, "Rejects width < minWidth (20)")
    expect(G2BMP4Encoder.encode4BitLevels([UInt8](repeating: 0, count: 300 * 100), width: 300, height: 100) == nil, "Rejects width > maxWidth (288)")
}

func runEntry() {
    let sema = DispatchSemaphore(value: 0)
    Task { @MainActor in
        testPointDistance()
        testParsedQueryAndPolicies()
        testPlaceMigrationMenuAndSessionLifecycle()
        testSpokenTurnByTurnCues()
        testSharedAddressParserAndHandoffModels()
        testG2BMP4Encoder()
        print("PASS: all \(passedAssertions) iOS navigation distance, grammar, place-migration, cue, and picture-encoding assertions succeeded.")
        sema.signal()
    }
    while sema.wait(timeout: .now()) == .timedOut {
        RunLoop.main.run(until: Date().addingTimeInterval(0.01))
    }
}
#endif

runEntry()
