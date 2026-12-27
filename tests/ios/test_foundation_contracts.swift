// Foundation contracts regression suite for Wave 1:
// - Task 1: Zero-UIKit JOATSettings over App Group, non-destructive migration,
//   recursion-safe UserDefaults.didChangeNotification sync, non-clobbering
//   Pomodoro.Checkpoint JSON merge, live Mail.$directOnly filtering,
//   OnPhoneAI.shared consolidation, and idempotent AssistantRuntimeHooks wiring.
//
// Run directly via:
//   DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer xcrun swift \
//     tests/ios/test_foundation_contracts.swift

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
        .appendingPathComponent("joat_test_foundation_\(ProcessInfo.processInfo.processIdentifier)")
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

    // Pre-check: when JOATSettings.swift exists, verify it compiles standalone on macOS
    // with ZERO UIKit / SwiftUI imports. Its one partner is the picture format enum in G2ImageCodec.swift.
    let settingsFile = sourcesDir.appendingPathComponent("JOATSettings.swift")
    if FileManager.default.fileExists(atPath: settingsFile.path) {
        let tc = Process()
        tc.executableURL = URL(fileURLWithPath: "/usr/bin/xcrun")
        tc.arguments = ["swiftc", "-typecheck", settingsFile.path, sourcesDir.appendingPathComponent("G2ImageCodec.swift").path]
        tc.environment = env
        do {
            try tc.run()
            tc.waitUntilExit()
        } catch {
            fputs("Failed to launch standalone swiftc -typecheck for JOATSettings.swift: \(error)\n", stderr)
            exit(1)
        }
        if tc.terminationStatus != 0 {
            fputs("FAIL: JOATSettings.swift failed standalone macOS swiftc -typecheck (must use Foundation + Combine only)\n", stderr)
            exit(tc.terminationStatus)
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
    let outBinary = tempDir.appendingPathComponent("foundation_runner")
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
    let runProc = Process()
    runProc.executableURL = URL(fileURLWithPath: "/usr/bin/xcrun")
    runProc.arguments = ["simctl", "spawn", simUDID, outBinary.path]
    runProc.environment = env
    for (k, v) in env {
        runProc.environment?["SIMCTL_CHILD_\(k)"] = v
    }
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
import Combine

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
        fputs("FAIL [\(file):\(line)]: \(message) — expected \(expected), got \(actual)\n", stderr)
        exit(1)
    }
    passedAssertions += 1
}

private final class DummyContractLink: PluginLink {
    var sent: [[String: Any]] = []
    func send(_ message: [String: Any]) {
        sent.append(message)
    }
}

@MainActor
private func testJOATSettingsAndOOPConsolidation() async {
    // 1. Non-destructive standard -> App Group migration preserves existing group keys & copies all joat.* keys
    let srcSuite = "com.joat.test.std.\(UUID().uuidString)"
    let dstSuite = "com.joat.test.grp.\(UUID().uuidString)"
    let src = UserDefaults(suiteName: srcSuite)!
    let dst = UserDefaults(suiteName: dstSuite)!
    defer {
        src.removePersistentDomain(forName: srcSuite)
        dst.removePersistentDomain(forName: dstSuite)
    }
    src.set("gemini", forKey: "joat.ai.engine")
    src.set("gemini-4-hydrogen", forKey: "joat.ai.geminiModel")
    src.set(true, forKey: "joat.cues.enabled")
    src.set("driving", forKey: "joat.navigation.preferredMode")
    src.set("custom-value", forKey: "joat.custom.futureKey")
    dst.set("cycling", forKey: "joat.navigation.preferredMode") // pre-existing in group must NOT be overwritten

    JOATSettings.migrateStandardToAppGroupIfNeeded(from: src, to: dst)
    expectEqual(dst.bool(forKey: JOATSettings.migrationFlagKey), true, "Migration sets joat.migration.appGroup.v1")
    expectEqual(dst.string(forKey: "joat.ai.engine"), "gemini", "Migrated joat.ai.engine")
    expectEqual(dst.string(forKey: "joat.ai.geminiModel"), "gemini-4-hydrogen", "Migrated joat.ai.geminiModel")
    expectEqual(dst.bool(forKey: "joat.cues.enabled"), true, "Migrated joat.cues.enabled")
    expectEqual(dst.string(forKey: "joat.custom.futureKey"), "custom-value", "Migrated arbitrary joat.* prefix key")
    expectEqual(dst.string(forKey: "joat.navigation.preferredMode"), "cycling", "Never overwrites non-nil group key")
    expectEqual(src.string(forKey: "joat.ai.engine"), "gemini", "Never deletes source .standard key")

    // Idempotency: once migrationFlagKey is true, future calls are no-ops
    src.set("claude", forKey: "joat.ai.engine")
    src.set("after-migration", forKey: "joat.custom.newKey")
    JOATSettings.migrateStandardToAppGroupIfNeeded(from: src, to: dst)
    expectEqual(dst.string(forKey: "joat.ai.engine"), "gemini", "Migration runs at most once")
    expectEqual(dst.string(forKey: "joat.custom.newKey"), nil, "Post-migration source key not re-copied")

    // 2. Defaults & clamping on clean store
    let cleanSuite = "com.joat.test.clean.\(UUID().uuidString)"
    let cleanDefaults = UserDefaults(suiteName: cleanSuite)!
    defer { cleanDefaults.removePersistentDomain(forName: cleanSuite) }
    let s = JOATSettings(defaults: cleanDefaults)
    expectEqual(s.ai.engineChoice, .auto, "Default engineChoice == .auto")
    expectEqual(s.ai.geminiModel, "gemini-3.5-flash-lite", "Default geminiModel")
    expectEqual(s.ai.spokenReplies, false, "Default spokenReplies == false")
    expectEqual(s.ai.followUpSeconds, 8.0, "Default followUpSeconds == 8.0")
    s.ai.followUpSeconds = 99
    expectEqual(s.ai.followUpSeconds, 30.0, "followUpSeconds clamps to 0...30 upper bound")
    s.ai.followUpSeconds = -5
    expectEqual(s.ai.followUpSeconds, 0.0, "followUpSeconds clamps to 0...30 lower bound")
    expectEqual(s.mic.mode, .glasses, "Default mic.mode == .glasses")
    expectEqual(s.mic.resumePolicy, .auto, "Default mic.resumePolicy == .auto")
    expectEqual(s.notes.aiCuesEnabled, false, "Default aiCuesEnabled == false")
    expectEqual(s.notes.autoSummarizeOnSave, true, "Default autoSummarizeOnSave == true")
    expectEqual(s.notes.saveNoteAudio, false, "Default saveNoteAudio == false")
    expectEqual(s.notes.defaultPaperTemplate, "ruled", "Default paperTemplate == ruled")
    expectEqual(s.navigation.spokenDirections, true, "Default spokenDirections == true")
    expectEqual(s.navigation.preferredMode, "walking", "Default preferredMode == walking")
    s.navigation.preferredMode = "spaceship"
    expectEqual(s.navigation.preferredMode, "walking", "Invalid navigation.preferredMode normalizes to walking")
    s.navigation.preferredMode = "cycling"
    expectEqual(s.navigation.preferredMode, "cycling", "Valid navigation.preferredMode persists cycling")
    expectEqual(s.mail.directOnly, true, "Default mail.directOnly == true")
    expectEqual(s.pomodoro.focusMinutes, 25, "Default focusMinutes == 25")
    expectEqual(s.pomodoro.shortBreakMinutes, 5, "Default shortBreakMinutes == 5")
    expectEqual(s.pomodoro.longBreakMinutes, 15, "Default longBreakMinutes == 15")
    expectEqual(s.pomodoro.blocksPerSet, 4, "Default blocksPerSet == 4")

    // 3. Review Focus #2: Editing PomodoroSettings preserves active CountdownTimer & Stopwatch in Checkpoint JSON,
    // and external UserDefaults writes synchronize @Published properties without recursion
    var activeCheckpoint = Pomodoro.Checkpoint()
    activeCheckpoint.phase = "focus"
    activeCheckpoint.completed = 2
    activeCheckpoint.countdown = Pomodoro.CountdownTimerState(
        active: true, running: true, remainingMs: 180_000, lengthMs: 300_000, presetSeconds: 300, endsAtUnixMs: 9_999_999
    )
    activeCheckpoint.stopwatch = Pomodoro.StopwatchState(
        active: true, running: true, elapsedMs: 42_000, startedAtUnixMs: 8_888_888, lastLapCumulativeMs: 20_000, lapsMs: [20_000], lapCount: 1
    )
    cleanDefaults.set(try! JSONEncoder().encode(activeCheckpoint), forKey: "joat.pomodoro.checkpoint.v1")
    NotificationCenter.default.post(name: UserDefaults.didChangeNotification, object: cleanDefaults)

    s.pomodoro.focusMinutes = 45
    s.pomodoro.blocksPerSet = 6
    let decodedAfterEdit = try! JSONDecoder().decode(
        Pomodoro.Checkpoint.self,
        from: cleanDefaults.data(forKey: "joat.pomodoro.checkpoint.v1")!
    )
    expectEqual(decodedAfterEdit.focusMs, 45 * 60_000, "Updated focusMs in checkpoint JSON")
    expectEqual(decodedAfterEdit.blocksPerSet, 6, "Updated blocksPerSet in checkpoint JSON")
    expectEqual(decodedAfterEdit.phase, "focus", "Preserved active Pomodoro phase")
    expectEqual(decodedAfterEdit.completed, 2, "Preserved completed blocks count")
    expectEqual(decodedAfterEdit.countdown?.active, true, "Preserved running CountdownTimerState")
    expectEqual(decodedAfterEdit.countdown?.remainingMs, 180_000, "Preserved countdown remainingMs")
    expectEqual(decodedAfterEdit.stopwatch?.active, true, "Preserved running StopwatchState")
    expectEqual(decodedAfterEdit.stopwatch?.lapCount, 1, "Preserved stopwatch lapCount")

    cleanDefaults.set(true, forKey: "joat.cues.enabled")
    NotificationCenter.default.post(name: UserDefaults.didChangeNotification, object: cleanDefaults)
    expectEqual(s.notes.aiCuesEnabled, true, "External UserDefaults write updates @Published aiCuesEnabled")

    // 4. Live Mail.$directOnly reactivity: flipping JOATSettings.shared.mail.directOnly immediately
    // fires mail.onChange and updates mail.pageList().threadIds.count from 1 to 2 without polling
    let priorDirectOnly = JOATSettings.shared.mail.directOnly
    JOATSettings.shared.mail.directOnly = true
    defer { JOATSettings.shared.mail.directOnly = priorDirectOnly }

    let mailSuite = "com.joat.test.mail.\(UUID().uuidString)"
    let mailDefaults = UserDefaults(suiteName: mailSuite)!
    defer { mailDefaults.removePersistentDomain(forName: mailSuite) }
    let seedAccount = GmailAccount(
        id: "acct-foundation-mail",
        label: "Work",
        email: "wearer@example.com",
        displayName: "Wearer",
        enabled: true,
        isDefault: true,
        addedAt: Date()
    )
    mailDefaults.set(try! JSONEncoder().encode([seedAccount]), forKey: GmailAccountStore.defaultsKey)
    let isolatedAccountStore = GmailAccountStore(defaults: mailDefaults, service: "com.joat.test.gmail.\(UUID().uuidString)")
    let link = DummyContractLink()
    let hud = Hud(link: link)
    let confirm = ConfirmGate(link: link)
    let cards = Cards(link: link, defaults: mailDefaults)
    let mail = Mail(hud: hud, confirm: confirm, cards: cards, accountStore: isolatedAccountStore)
    mail.seedUnreadMessageForTesting(
        account: seedAccount,
        uid: 101,
        fromName: "Alice Direct",
        fromEmail: "alice@example.com",
        subject: "Q4 Architecture",
        body: "Can we review at 3pm?",
        isBulk: false
    )
    mail.seedUnreadMessageForTesting(
        account: seedAccount,
        uid: 102,
        fromName: "Newsletter Bot",
        fromEmail: "noreply@newsletter.example.com",
        subject: "Weekly Digest",
        body: "Unsubscribe anytime",
        isBulk: true
    )
    expectEqual(mail.pageList().threadIds.count, 1, "With directOnly == true, pageList shows only 1 direct thread")

    var mailOnChangeCount = 0
    var countObservedInsideOnChange = 0
    mail.onChange = {
        mailOnChangeCount += 1
        countObservedInsideOnChange = mail.pageList().threadIds.count
    }
    JOATSettings.shared.mail.directOnly = false
    expectEqual(mailOnChangeCount, 1, "Flipping JOATSettings.shared.mail.directOnly immediately fires mail.onChange")
    expectEqual(countObservedInsideOnChange, 2, "Inside mail.onChange, mail.pageList().threadIds.count is already 2")
    expectEqual(mail.pageList().threadIds.count, 2, "With directOnly == false, pageList shows both direct and bulk threads")

    JOATSettings.shared.mail.directOnly = false
    expectEqual(mailOnChangeCount, 1, "A repeated filter value does not redraw the inbox")
    JOATSettings.shared.mail.directOnly = true
    expectEqual(mailOnChangeCount, 2, "Restoring direct mail refreshes the inbox once")
    expectEqual(countObservedInsideOnChange, 1, "Restoring direct mail hides bulk mail before notifying")

    // 5. OnPhoneAI.shared area provider + AssistantRuntimeHooks idempotent registration in JOATRuntime.start
    var areaQueried = false
    OnPhoneAI.shared.setAreaProvider {
        areaQueried = true
        return (context: "Chicago, United States", city: "Chicago", country: "US")
    }
    let resolvedArea = await OnPhoneAI.shared.claude.area?()
    expectEqual(areaQueried, true, "OnPhoneAI.setAreaProvider forwards to single shared ClaudeLink")
    expectEqual(resolvedArea?.city, "Chicago", "Shared area provider returns expected city")

    AssistantRuntimeHooks.sharedVoice = nil
    AssistantRuntimeHooks.sharedPrep = nil
    AssistantRuntimeHooks.sharedMacTerminal = nil
    JOATRuntime.shared.start(reason: "test")
    expect(AssistantRuntimeHooks.sharedVoice?() != nil, "JOATRuntime.start wires AssistantRuntimeHooks.sharedVoice")
    expect(AssistantRuntimeHooks.sharedPrep?() != nil, "JOATRuntime.start wires AssistantRuntimeHooks.sharedPrep")
    expect(AssistantRuntimeHooks.sharedMacTerminal?() != nil, "JOATRuntime.start wires AssistantRuntimeHooks.sharedMacTerminal")

    // Idempotent second call when brain != nil still ensures hooks stay wired
    AssistantRuntimeHooks.sharedVoice = nil
    JOATRuntime.shared.start(reason: "test-idempotent")
    expect(AssistantRuntimeHooks.sharedVoice?() != nil, "Repeated JOATRuntime.start re-wires hooks idempotently")
}

@MainActor
private func testNoteAudioTrashAndEditingRefCountContracts() async {
    let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("joat_contracts_\(UUID().uuidString)")
    try! FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: tmp) }

    // 1. AudioCheck.keepAudio backed by JOATSettings + AudioCheck.header(dataBytes:) + legacy WAV fallback
    let priorKeepAudio = JOATSettings.shared.notes.saveNoteAudio
    defer { JOATSettings.shared.notes.saveNoteAudio = priorKeepAudio }
    JOATSettings.shared.notes.saveNoteAudio = true
    expectEqual(AudioCheck.keepAudio, true, "AudioCheck.keepAudio reflects JOATSettings.shared.notes.saveNoteAudio")
    JOATSettings.shared.notes.saveNoteAudio = false
    expectEqual(AudioCheck.keepAudio, false, "AudioCheck.keepAudio turns false when setting disabled")

    let hdr = AudioCheck.header(dataBytes: 320)
    expectEqual(hdr.count, 44, "WAV RIFF header is 44 bytes")

    let audioDir = tmp.appendingPathComponent("Note audio", isDirectory: true)
    try! FileManager.default.createDirectory(at: audioDir, withIntermediateDirectories: true)
    let baseDate = Date(timeIntervalSince1970: 1_796_800_000)

    let legacyWav1 = audioDir.appendingPathComponent("Note 2026-12-08 19.24.33.wav")
    let legacyWav2 = audioDir.appendingPathComponent("Note_2026-12-08_19.28.10.wav")
    let unrelatedWav = audioDir.appendingPathComponent("Note 2026-12-07 08.00.00.wav")
    for u in [legacyWav1, legacyWav2, unrelatedWav] {
        try! AudioCheck.header(dataBytes: 0).write(to: u)
    }
    try! FileManager.default.setAttributes([.creationDate: baseDate.addingTimeInterval(2)], ofItemAtPath: legacyWav1.path)
    try! FileManager.default.setAttributes([.creationDate: baseDate.addingTimeInterval(120)], ofItemAtPath: legacyWav2.path)
    try! FileManager.default.setAttributes([.creationDate: baseDate.addingTimeInterval(-3600)], ofItemAtPath: unrelatedWav.path)

    let legacyNote = QuickNotes.VoiceNote(
        id: "legacy-v1", title: "Monte Carlo", state: "saved",
        created: baseDate, updated: baseDate.addingTimeInterval(600), paragraphs: ["Hello"]
    )
    expectEqual(
        AudioCheck.matchingAudioURLs(for: legacyNote, folder: audioDir).map(\.lastPathComponent),
        ["Note 2026-12-08 19.24.33.wav", "Note_2026-12-08_19.28.10.wav"],
        "Legacy VoiceNote with audioFiles == nil matches WAVs in [created - 5s, updated + 15s] sorted oldest-first"
    )

    // 2. Legacy quicknotes.json decoding + legacy TextNote(deleted: true) -> deletedAt migration
    let iso = ISO8601DateFormatter()
    let legacyUpdated = Date(timeIntervalSince1970: 1_796_850_000)
    let legacyJSON = """
    {
      "voice": [
        {
          "id": "old-voice-1",
          "title": "Old Lecture",
          "state": "saved",
          "created": "\(iso.string(from: legacyUpdated))",
          "updated": "\(iso.string(from: legacyUpdated))",
          "paragraphs": ["First sentence."]
        }
      ],
      "text": [
        {
          "id": "old-deleted-text-1",
          "text": "Migrated legacy deleted text note",
          "created": "\(iso.string(from: legacyUpdated))",
          "updated": "\(iso.string(from: legacyUpdated))",
          "deleted": true
        }
      ]
    }
    """.data(using: .utf8)!
    try! legacyJSON.write(to: tmp.appendingPathComponent("quicknotes.json"))

    let link = DummyContractLink()
    let qn = QuickNotes(link: link, hud: Hud(link: link), directory: tmp)
    expectEqual(qn.savedNotes.map(\.id), ["old-voice-1"], "Decoded legacy VoiceNote without optional keys")
    expect(qn.textNotes.isEmpty, "Legacy deleted TextNote excluded from active textNotes")
    expectEqual(qn.trashedTextNotes.map(\.id), ["old-deleted-text-1"], "Legacy deleted == true TextNote migrated into trashedTextNotes")
    expectEqual(qn.trashedTextNotes.first?.deletedAt, legacyUpdated, "Migrated TextNote.deletedAt equals updated timestamp")

    // 3. Untouched blank page permanent cleanup vs user soft-delete, needsOCR, audioFiles, custom init(from:) reload, restore, and 30-day purge
    let untouchedId = qn.createBlankPage(paperTemplate: "ruled")
    qn.deleteEmptyPageIfUntouched(untouchedId)
    expect(!qn.savedNotes.contains(where: { $0.id == untouchedId }), "Untouched blank page removed from savedNotes")
    expect(!qn.trashedVoiceNotes.contains(where: { $0.id == untouchedId }), "Untouched blank page never clutters Recently Deleted")

    let pageId = qn.createBlankPage(paperTemplate: "dotGrid")
    _ = qn.savePage(id: pageId, typed: "Diagram notes", inkChanged: true, paperTemplate: "dotGrid")
    expectEqual(qn.savedNotes.first(where: { $0.id == pageId })?.needsOCR, true, "savePage(inkChanged: true) sets needsOCR = true")

    qn.recordAudioFile("Note-2026-12-09_18.30.00-123456.wav", for: pageId)
    qn.recordAudioFile("Note-2026-12-09_18.30.00-123456.wav", for: pageId) // deduplicated
    let explicitWav = audioDir.appendingPathComponent("Note-2026-12-09_18.30.00-123456.wav")
    try! AudioCheck.header(dataBytes: 0).write(to: explicitWav)
    let savedPage = qn.savedNotes.first(where: { $0.id == pageId })!
    expectEqual(savedPage.audioFiles, ["Note-2026-12-09_18.30.00-123456.wav"], "recordAudioFile deduplicates filenames")
    expectEqual(
        AudioCheck.matchingAudioURLs(for: savedPage, folder: audioDir).map(\.lastPathComponent),
        ["Note-2026-12-09_18.30.00-123456.wav"],
        "matchingAudioURLs resolves explicit audioFiles first"
    )

    qn.softDeleteNote(pageId)
    expect(qn.savedNotes.first(where: { $0.id == pageId }) == nil, "Soft-deleted page hidden from savedNotes")
    expectEqual(qn.trashedVoiceNotes.map(\.id), [pageId], "Soft-deleted page appears in trashedVoiceNotes")
    expectEqual(qn.totalTrashedCount, 2, "totalTrashedCount counts trashed voice + trashed text notes")

    // Reload from disk to prove custom VoiceNote/TextNote init(from:) decodes deletedAt, needsOCR, and audioFiles
    let qnReloaded = QuickNotes(link: link, hud: Hud(link: link), directory: tmp)
    expectEqual(qnReloaded.trashedVoiceNotes.map(\.id), [pageId], "Reloaded QuickNotes decodes VoiceNote.deletedAt")
    expectEqual(qnReloaded.trashedVoiceNotes.first?.needsOCR, true, "Reloaded QuickNotes decodes VoiceNote.needsOCR")
    expectEqual(qnReloaded.trashedVoiceNotes.first?.audioFiles, ["Note-2026-12-09_18.30.00-123456.wav"], "Reloaded QuickNotes decodes VoiceNote.audioFiles")

    qn.restoreNote(pageId)
    expect(qn.savedNotes.contains(where: { $0.id == pageId }), "Restored page returns to savedNotes")
    expect(qn.trashedVoiceNotes.isEmpty, "Trash voice notes empty after restore")

    // pageRead clears needsOCR = false and defaults offerReminders to false
    qn.pageRead(pageId, handwriting: "Handwritten architecture flow", summarize: false)
    expectEqual(qn.savedNotes.first(where: { $0.id == pageId })?.needsOCR, false, "pageRead sets needsOCR = false")
    qn.pageReady(pageId) // default offerReminders: Bool = false compiles cleanly

    // 30-day expiry purge removes items older than 30 * 86_400s while keeping fresh trash items
    qn.softDeleteNote(pageId)
    let future31Days = Date().addingTimeInterval(31 * 86_400)
    qn.purgeExpiredTrash(now: future31Days)
    expect(qn.trashedVoiceNotes.isEmpty, "purgeExpiredTrash purges >30d trashed VoiceNote")

    // 4. Prep.allNotes persistence across reload (soft-deleted Prep.Note is NOT dropped by persist())
    let prep = Prep(directory: tmp, aiEnabled: false)
    let prepId = prep.create(title: "Board Review")
    let prepKeepId = prep.create(title: "Active Prep")
    prep.softDelete(prepId)
    expectEqual(prep.notes.map(\.id), [prepKeepId], "Prep soft-delete hides note from active notes")
    expectEqual(prep.trashedNotes.map(\.id), [prepId], "Prep soft-delete exposes note in trashedNotes")

    let prepReloaded = Prep(directory: tmp, aiEnabled: false)
    expectEqual(prepReloaded.notes.map(\.id), [prepKeepId], "Reloaded Prep keeps active note")
    expectEqual(prepReloaded.trashedNotes.map(\.id), [prepId], "Reloaded Prep preserves soft-deleted note in prep.json")

    prep.restore(prepId)
    expect(prep.notes.contains(where: { $0.id == prepId }) && prep.trashedNotes.isEmpty, "Prep.restore restores soft-deleted note")
    prep.remove(prepId) // remove delegates to softDelete
    expectEqual(prep.trashedNotes.map(\.id), [prepId], "Prep.remove delegates to softDelete")
    prep.purgeExpiredTrash(now: Date().addingTimeInterval(31 * 86_400))
    expect(prep.trashedNotes.isEmpty, "Prep.purgeExpiredTrash purges >30d trashed Prep.Note")

    // 5. Reference-counted editingPageCounts across overlapping split/compact view transitions
    qn.beginEditingPage(pageId) // compact PageView appears
    qn.beginEditingPage(pageId) // split PageView mounts before compact dismantles
    qn.endEditingPage(pageId)   // compact PageView dismantles
    expectEqual(qn.isEditingPage(pageId), true, "Page remains locked while second host is still mounted")
    qn.endEditingPage(pageId)
    expectEqual(qn.isEditingPage(pageId), false, "Page unlocks once ref-count reaches 0")
    qn.endEditingPage(pageId)   // extra end call clamps safely
    expectEqual(qn.isEditingPage(pageId), false, "Extra endEditingPage call never underflows")

    // 6. Verifier #145 regression: purging / permanently deleting earlier trashed notes while a VoiceNote
    // is open MUST rebind openIndex (never crash out of bounds or corrupt the active open note),
    // and updateTextNote / proposeReminders ignore soft-deleted notes.
    let olderTrashA = qn.createBlankPage(paperTemplate: "ruled")
    _ = qn.savePage(id: olderTrashA, typed: "Older trashed page A", inkChanged: false)
    let olderTrashB = qn.createBlankPage(paperTemplate: "ruled")
    _ = qn.savePage(id: olderTrashB, typed: "Older trashed page B", inkChanged: false)
    let olderTrashC = qn.createBlankPage(paperTemplate: "ruled")
    _ = qn.savePage(id: olderTrashC, typed: "Older trashed page C", inkChanged: false)
    qn.softDeleteNote(olderTrashA)
    qn.softDeleteNote(olderTrashB)
    qn.softDeleteNote(olderTrashC)

    let softTextReply = qn.handle("take a note Soft deleted text check")
    expect(softTextReply != nil, "Created text note via QuickNotes.handle")
    let softTextId = qn.textNotes.first!.id
    qn.softDeleteNote(softTextId)
    qn.updateTextNote(softTextId, text: "Should not mutate trashed text note")
    expectEqual(
        qn.trashedTextNotes.first(where: { $0.id == softTextId })?.text,
        "Soft deleted text check",
        "updateTextNote ignores soft-deleted TextNote"
    )

    var remindersCompletionMsg = ""
    let strongReminders = Reminders(link: link, hud: Hud(link: link), confirm: ConfirmGate(link: link))
    qn.reminders = strongReminders
    qn.macLink = MacLink(config: .init(url: "https://127.0.0.1:9/agent", token: "dummy"))
    qn.proposeReminders(softTextId) { _, msg in
        remindersCompletionMsg = msg
    }
    expectEqual(remindersCompletionMsg, "That note no longer exists.", "proposeReminders ignores soft-deleted TextNote")
    qn.proposeReminders(olderTrashA) { _, msg in
        remindersCompletionMsg = msg
    }
    expectEqual(remindersCompletionMsg, "That note no longer exists.", "proposeReminders ignores soft-deleted VoiceNote")
    qn.macLink = nil

    let startReply = qn.handle("start a voice note Live Capture")
    expect(startReply != nil && qn.hasOpenNote, "Started open VoiceNote after earlier trashed items")
    qn.permanentDeleteNote(olderTrashA)
    expectEqual(qn.openVoiceNoteSnapshot?.title, "Live Capture", "openIndex rebound after permanentDeleteNote")
    qn.purgeExpiredTrash(now: Date().addingTimeInterval(31 * 86_400))
    expectEqual(qn.openVoiceNoteSnapshot?.title, "Live Capture", "openIndex rebound after purgeExpiredTrash")
    qn.heard("captured before discard", audioEnd: Date())
    expectEqual(qn.openVoiceNoteSnapshot?.paragraphs, ["captured before discard"], "heard() writes cleanly after permanentDelete & purgeExpiredTrash")
    _ = qn.handle("discard voice note")
    _ = qn.handle("confirm discard")
    expectEqual(qn.hasOpenNote, false, "Closed first open VoiceNote")

    let preOpenTrash = qn.createBlankPage(paperTemplate: "ruled")
    _ = qn.savePage(id: preOpenTrash, typed: "Trash before second open note", inkChanged: false)
    qn.softDeleteNote(preOpenTrash)
    _ = qn.handle("start a voice note Live During EmptyTrash")
    expectEqual(qn.hasOpenNote, true, "Second open VoiceNote active at end of stored.voice")
    qn.emptyTrash()
    qn.heard("Still open after emptyTrash", audioEnd: Date())
    expectEqual(
        qn.openVoiceNoteSnapshot?.paragraphs,
        ["Still open after emptyTrash"],
        "openIndex rebound cleanly on emptyTrash() and heard() writes to open note without out-of-bounds crash"
    )
    _ = qn.handle("pause voice note")
    _ = qn.handle("save voice note")
    for _ in 0..<80 where qn.hasOpenNote {
        try? await Task.sleep(nanoseconds: 50_000_000)
    }
    expectEqual(
        qn.savedNotes.first(where: { $0.title == "Live During EmptyTrash" })?.paragraphs,
        ["Still open after emptyTrash"],
        "Open VoiceNote saved intact after emptyTrash()"
    )
}

func runEntry() {
    let sema = DispatchSemaphore(value: 0)
    Task { @MainActor in
        await testJOATSettingsAndOOPConsolidation()
        await testNoteAudioTrashAndEditingRefCountContracts()
        JOATRuntime.shared.brain?.pomodoro.reset()
        JOATRuntime.shared.keepAlive.stop()
        print("PASS: all \(passedAssertions) Wave 1 foundation contract assertions succeeded.")
        sema.signal()
    }
    while sema.wait(timeout: .now()) == .timedOut {
        RunLoop.main.run(until: Date().addingTimeInterval(0.01))
    }
}
#endif

runEntry()
