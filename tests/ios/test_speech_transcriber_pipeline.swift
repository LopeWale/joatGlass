// Dynamic dual-mode SpeechTranscriber pipeline, SpeechSegmentAssembler timeline
// promotion & empty-string volatile revocation, 1.2s hold preroll slicing,
// resampled targetRate arrivals clock, and FIFO transitionChain serialization tests.
//
// Run directly via:
//   DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer xcrun swift \
//     tests/ios/test_speech_transcriber_pipeline.swift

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
        .appendingPathComponent("joat_test_stt_\(ProcessInfo.processInfo.processIdentifier)")
    try? FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: tempDir) }

    var env = ProcessInfo.processInfo.environment
    if env["DEVELOPER_DIR"] == nil {
        let defaultXcode = "/Applications/Xcode.app/Contents/Developer"
        if FileManager.default.fileExists(atPath: defaultXcode) {
            env["DEVELOPER_DIR"] = defaultXcode
        }
    }
    for (k, v) in env where k.hasPrefix("JOAT_") {
        env["SIMCTL_CHILD_\(k)"] = v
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
    let outBinary = tempDir.appendingPathComponent("stt_pipeline_runner")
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
import AVFoundation
import CoreMedia
import Speech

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

private func t(_ seconds: Double) -> CMTime {
    CMTime(seconds: seconds, preferredTimescale: 1_000)
}

private func span(_ start: Double, _ end: Double) -> CMTimeRange {
    CMTimeRange(start: t(start), end: t(end))
}

// MARK: - 1, 2, 3. SpeechSegmentAssembler Promotion, Empty Revocation, & Overlap Replacement

private func testSpeechSegmentAssembler() {
    var asm = SpeechSegmentAssembler()

    // 1. Implicit resultsFinalizationTime promotion:
    let out1 = asm.ingest(
        text: "put them together",
        isFinal: false,
        range: span(0.0, 3.0),
        resultsFinalizationTime: t(0.0)
    )
    expectEqual(out1, [.volatile("put them together")], "Initial volatile clause is buffered and emitted")
    expectEqual(asm.volatileSegments.count, 1, "One volatile segment stored")

    let out2 = asm.ingest(
        text: "in a copula layer",
        isFinal: false,
        range: span(3.2, 5.0),
        resultsFinalizationTime: t(3.1)
    )
    expectEqual(
        out2,
        [.final("put them together"), .volatile("in a copula layer")],
        "Advancing resultsFinalizationTime past 0.0..<3.0 promotes r1 to .final BEFORE emitting r2 volatile"
    )
    expectEqual(asm.volatileSegments.count, 1, "Promoted segment removed; only r2 remains volatile")

    // 2. Empty-string volatile revocation:
    let out3 = asm.ingest(
        text: "uh noise",
        isFinal: false,
        range: span(5.0, 6.0),
        resultsFinalizationTime: t(3.1)
    )
    expectEqual(
        out3,
        [.volatile("in a copula layer uh noise")],
        "Contiguous non-overlapping volatile segments join chronologically"
    )
    expectEqual(asm.volatileSegments.count, 2, "Two volatile segments active")

    let out4 = asm.ingest(
        text: "   ",
        isFinal: false,
        range: span(5.0, 6.0),
        resultsFinalizationTime: t(3.1)
    )
    expectEqual(
        out4,
        [.volatile("in a copula layer")],
        "Whitespace-only volatile result revokes overlapping 5.0..<6.0 segment and re-emits remaining volatile"
    )
    expectEqual(asm.volatileSegments.count, 1, "Revoked segment removed")

    let out5 = asm.ingest(
        text: "",
        isFinal: false,
        range: span(3.2, 5.0),
        resultsFinalizationTime: t(3.1)
    )
    expectEqual(
        out5,
        [.volatile("")],
        "Revoking the last remaining volatile segment emits .volatile(\"\") so QuickNotes.partial clears stale hypotheses"
    )
    expect(asm.volatileSegments.isEmpty, "All volatile segments cleared after full revocation")

    // 3. Overlapping CMTimeRange replacement & effectivelyFinal (resultsFinalizationTime >= range.end):
    _ = asm.ingest(
        text: "in a copula layer",
        isFinal: false,
        range: span(3.2, 5.0),
        resultsFinalizationTime: t(3.1)
    )
    _ = asm.ingest(
        text: "next hypothesis",
        isFinal: false,
        range: span(5.2, 7.0),
        resultsFinalizationTime: t(3.1)
    )
    let out6 = asm.ingest(
        text: "in a copula layer.",
        isFinal: false,
        range: span(3.2, 5.0),
        resultsFinalizationTime: t(5.0)
    )
    expectEqual(
        out6,
        [.final("in a copula layer."), .volatile("next hypothesis")],
        "Result with resultsFinalizationTime >= range.end is treated as effectivelyFinal without duplicating stale volatile text, followed by remaining volatile"
    )
    expectEqual(asm.volatileSegments.count, 1, "Only 5.2..<7.0 remains volatile")

    asm.reset()
    expect(asm.volatileSegments.isEmpty, "reset() clears volatileSegments")
}

// MARK: - 4. Timestamped 1.2s Preroll Slicing & Resampled targetRate arrivals Clock

private func testPrerollSlicingAndArrivalsClock() {
    expectEqual(Transcriber.holdPrerollMaxSamples, 19_200, "Hold preroll ring buffer caps at 19,200 samples (1.20 s @ 16 kHz)")
    expectEqual(Transcriber.finalizeDrainTimeoutSeconds, 0.80, "Finalize drain timeout is 0.80 s")
    expect(
        Transcriber.finalSampleFenceTime(sessionFramesFed: 0, targetRate: 16_000) == nil,
        "Zero-frame session returns nil finalize fence time"
    )
    expectEqual(
        Transcriber.finalSampleFenceTime(sessionFramesFed: 1, targetRate: 16_000),
        CMTime(value: 0, timescale: 16_000),
        "1-sample session fences at inclusive last sample index 0"
    )
    expectEqual(
        Transcriber.finalSampleFenceTime(sessionFramesFed: 720_000, targetRate: 16_000),
        CMTime(value: 719_999, timescale: 16_000),
        "45.0s session fences at inclusive last sample (719,999 / 16,000) so SpeechAnalyzer.finalize(through:) never waits past end-of-audio"
    )
    expectEqual(
        Transcriber.analyzerOptions,
        SpeechAnalyzer.Options(priority: .userInitiated, modelRetention: .processLifetime),
        "SpeechAnalyzer retains models warm for processLifetime at .userInitiated priority"
    )
    let speechPreset = Transcriber.conversationalSpeechPreset()
    expect(!speechPreset.reportingOptions.contains(.fastResults), "Conversational SpeechTranscriber preset MUST strip .fastResults")
    expectEqual(speechPreset.reportingOptions, [.volatileResults], "Conversational SpeechTranscriber preset reports [.volatileResults] only")
    expectEqual(speechPreset.transcriptionOptions, [], "Conversational SpeechTranscriber preset keeps transcriptionOptions == []")
    expect(speechPreset.attributeOptions.contains(.audioTimeRange), "Conversational SpeechTranscriber preset includes .audioTimeRange")
    let fallbackHints = Transcriber.conversationalFallbackContentHints()
    expect(!fallbackHints.contains(.farField), "Conversational fallback DictationTranscriber removes .farField")
    expect(!fallbackHints.contains(.shortForm), "Conversational fallback DictationTranscriber removes .shortForm")
    expectEqual(
        Transcriber.conversationalFallbackReportingOptions,
        [.volatileResults],
        "Conversational fallback omits .frequentFinalization"
    )

    let stt = Transcriber(kind: .dictation(words: ["JOAT", "Hey JOAT"]), label: "preroll-test")
    let t0 = Date(timeIntervalSince1970: 1_700_000_100.0)
    // Feed eight 3,200-sample (200 ms) chunks at t0 - 1.6s .. t0 - 0.2s:
    let offsets: [TimeInterval] = [-1.6, -1.4, -1.2, -1.0, -0.8, -0.6, -0.4, -0.2]
    for (idx, off) in offsets.enumerated() {
        let marker = Int16(100 + idx)
        stt.feed(Array(repeating: marker, count: 3_200), capturedAt: t0.addingTimeInterval(off))
    }

    // tap: record (includePrerollSince == nil) -> 0 preroll:
    let tapSlice = stt.sliceHoldPrerollForTesting(includePrerollSince: nil)
    expectEqual(tapSlice.count, 0, "tap: record (includePrerollSince == nil) yields 0 preroll samples")

    // hold: talk (includePrerollSince: t0 - 1.2s) -> 6 chunks = 19,200 samples (markers 102..107):
    let holdSlice = stt.sliceHoldPrerollForTesting(includePrerollSince: t0.addingTimeInterval(-1.2))
    expectEqual(holdSlice.count, 19_200, "hold: talk slices at most 19,200 samples (1.20 s)")
    expectEqual(holdSlice.first, 102, "Oldest chunk in 1.2s preroll is t0 - 1.2s (marker 102, evicting -1.6s and -1.4s)")
    expectEqual(holdSlice.last, 107, "Newest chunk in 1.2s preroll is t0 - 0.2s (marker 107)")

    // Fence at lastLaneClosedAt = t0 - 0.7s -> excludes -1.2s, -1.0s, -0.8s; keeps -0.6s, -0.4s, -0.2s (9,600 samples):
    let fencedSince = max(t0.addingTimeInterval(-0.7), t0.addingTimeInterval(-1.2))
    let fencedSlice = stt.sliceHoldPrerollForTesting(includePrerollSince: fencedSince)
    expectEqual(fencedSlice.count, 9_600, "Preroll slice excludes chunks older than lastLaneClosedAt")
    expectEqual(fencedSlice.first, 105, "First chunk after lastLaneClosedAt (t0 - 0.7s) is t0 - 0.6s (marker 105)")

    // Resample-accurate arrivals lookup at 48 kHz and 16 kHz:
    let tChunk1 = t0.addingTimeInterval(-0.4)
    let tChunk2 = t0.addingTimeInterval(-0.2)
    let arrivals48k: [(targetFrames: Int64, capturedAt: Date)] = [
        (24_000, tChunk1),
        (48_000, tChunk2),
    ]
    expectEqual(
        Transcriber.lookupArrivalDate(endSeconds: 1.0, targetRate: 48_000, arrivals: arrivals48k),
        tChunk2,
        "lookupArrivalDate maps 1.0s @ 48 kHz (frame 48,000) to exact chunk timestamp"
    )
    expectEqual(
        Transcriber.lookupArrivalDate(endSeconds: 0.4, targetRate: 48_000, arrivals: arrivals48k),
        tChunk1,
        "lookupArrivalDate maps 0.4s @ 48 kHz (frame 19,200 <= 24,000) to first matching arrival"
    )
    let arrivals16k: [(targetFrames: Int64, capturedAt: Date)] = [
        (16_000, tChunk2),
    ]
    expectEqual(
        Transcriber.lookupArrivalDate(endSeconds: 1.0, targetRate: 16_000, arrivals: arrivals16k),
        tChunk2,
        "lookupArrivalDate maps 1.0s @ 16 kHz (frame 16,000) to exact chunk timestamp"
    )
}

// MARK: - 5. Review Focus #1 — Rapid < 0.80s enter -> exit -> enter FIFO transitionChain Serialization

@MainActor
private func testRapidTransitionChainSerialization() async {
    let stt = Transcriber(kind: .dictation(words: ["JOAT"]), label: "transition-test")
    // Install lightweight simulated session lifecycle hook so transitions exercise real async drain overlap timing
    // deterministically without depending on external speech model downloads:
    var lifecycleOrder: [String] = []
    let orderLock = NSLock()
    stt.simulatedSessionHookForTesting = { mode, generation in
        orderLock.lock()
        lifecycleOrder.append("start:\(mode):\(generation)")
        orderLock.unlock()
        try? await Task.sleep(nanoseconds: 25_000_000) // 25 ms boot work
        return {
            try? await Task.sleep(nanoseconds: 45_000_000) // 45 ms finalize(through:) drain
            orderLock.lock()
            lifecycleOrder.append("stop:\(mode):\(generation)")
            orderLock.unlock()
        }
    }

    let t0 = Date()
    stt.feed(Array(repeating: 77, count: 3_200), capturedAt: t0.addingTimeInterval(-0.2))
    expectEqual(stt.currentMode, .ambientWakeAndPrompts, "Initial mode is .ambientWakeAndPrompts")

    // Fire enter -> exit -> enter concurrently on @MainActor WITHOUT awaiting in between
    // (exact pattern of rapid QuickNotes openLane -> pause -> resume taps within < 0.80s):
    let t1 = Task { await stt.enterConversationalNoteMode(includePrerollSince: t0.addingTimeInterval(-1.2)) }
    let t2 = Task { await stt.exitConversationalNoteModeAndFinalize(discard: false) }
    let t3 = Task { await stt.enterConversationalNoteMode(includePrerollSince: nil) }

    let s1 = await t1.value
    await t2.value
    let s2 = await t3.value
    expectEqual(s1.count, 3_200, "First enterConversationalNoteMode returns 3,200 preroll samples")
    expectEqual(s2.count, 0, "Second enterConversationalNoteMode (nil preroll) returns 0 samples")
    expect(
        stt.maxConcurrentAnalyzersForTesting <= 1,
        "Active analyzer count NEVER exceeded 1 across concurrent enter -> exit -> enter (max=\(stt.maxConcurrentAnalyzersForTesting))"
    )
    expectEqual(stt.activeAnalyzerCountForTesting, 1, "Exactly 1 conversational analyzer active after enter -> exit -> enter")
    expectEqual(stt.currentMode, .conversationalNote, "Final mode after enter -> exit -> enter is .conversationalNote")

    let genAfterSecondEnter = stt.sessionGeneration
    expect(genAfterSecondEnter >= 3, "sessionGeneration increments monotonically across all 3 transitions (\(genAfterSecondEnter))")

    // Verify strict stop-before-next-start ordering in lifecycle log:
    orderLock.lock()
    let recordedOrder = lifecycleOrder
    orderLock.unlock()
    // Expect: start:conversationalNote:1, stop:conversationalNote:1, start:ambientWakeAndPrompts:2, stop:ambientWakeAndPrompts:2, start:conversationalNote:3
    expectEqual(recordedOrder.count, 5, "Every transition stopped the prior analyzer before starting the next (\(recordedOrder))")
    expect(recordedOrder[0].hasPrefix("start:conversationalNote:"), "Transition 1 started conversationalNote")
    expect(recordedOrder[1].hasPrefix("stop:conversationalNote:"), "Transition 2 stopped conversationalNote 1 before starting ambient")
    expect(recordedOrder[2].hasPrefix("start:ambientWakeAndPrompts:"), "Transition 2 booted ambientWakeAndPrompts")
    expect(recordedOrder[3].hasPrefix("stop:ambientWakeAndPrompts:"), "Transition 3 stopped ambientWakeAndPrompts before starting conversationalNote 2")
    expect(recordedOrder[4].hasPrefix("start:conversationalNote:"), "Transition 3 started conversationalNote 2")

    await stt.exitConversationalNoteModeAndFinalize(discard: true)
    expectEqual(stt.currentMode, .ambientWakeAndPrompts, "Exiting conversational mode returns to .ambientWakeAndPrompts")
    expectEqual(stt.activeAnalyzerCountForTesting, 1, "Exactly 1 ambient analyzer active after exit")

    // Zero-frame conversational session finalize (discard: false with 0 audio frames fed) completes without hanging:
    let sttZeroFrame = Transcriber(kind: .dictation(words: ["JOAT"]), label: "zero-frame-finalize")
    let startZero = Date()
    _ = await sttZeroFrame.enterConversationalNoteMode(includePrerollSince: nil)
    await sttZeroFrame.exitConversationalNoteModeAndFinalize(discard: false)
    let zeroElapsed = Date().timeIntervalSince(startZero)
    expect(zeroElapsed < 6.0, "Zero-frame exitConversationalNoteModeAndFinalize(discard: false) completes without SpeechAnalyzer hang (\(zeroElapsed)s)")

    // Reviewer #163 Fix 4: tearDown with discard == false MUST preserve prebuffered pendingChunks:
    let sttPrebuf = Transcriber(kind: .dictation(words: ["JOAT"]), label: "preserve-prebuffer")
    sttPrebuf.simulatedSessionHookForTesting = { _, _ in return {} }
    sttPrebuf.bufferSamplesForTesting(Array(repeating: 42, count: 3_200))
    expectEqual(sttPrebuf.bufferedSampleCountForTesting, 3_200, "3,200 prebuffered samples queued while activeSession == nil")
    await sttPrebuf.exitConversationalNoteModeAndFinalize(discard: false)
    expectEqual(
        sttPrebuf.bufferedSampleCountForTesting,
        3_200,
        "tearDownActiveSessionInTransition(discard: false) preserves prebuffered pendingChunks across session transitions/restarts"
    )
}

// MARK: - 6. Conditional Real G2 WAV Regression Check

private func loadWavPCM16k(url: URL) throws -> [Int16] {
    let data = try Data(contentsOf: url)
    guard data.count > 44 else { return [] }
    let pcmData = data.subdata(in: 44..<data.count)
    let count = pcmData.count / 2
    var samples = [Int16](repeating: 0, count: count)
    _ = samples.withUnsafeMutableBytes { dst in
        pcmData.copyBytes(to: dst)
    }
    return samples
}

@MainActor
private func testConditionalRealG2WavBenchmark() async {
    guard let wavDirRaw = ProcessInfo.processInfo.environment["JOAT_G2_WAV_DIR"], !wavDirRaw.isEmpty else {
        print("SKIP: JOAT_G2_WAV_DIR not set; skipping conditional real G2 WAV SpeechTranscriber regression check.")
        return
    }
    let dir = URL(fileURLWithPath: wavDirRaw)
    let wav1 = dir.appendingPathComponent("Note_2026-12-08_19.24.33.wav")
    let wav2 = dir.appendingPathComponent("Note_2026-12-08_19.38.23.wav")
    guard FileManager.default.fileExists(atPath: wav1.path),
          FileManager.default.fileExists(atPath: wav2.path) else {
        print("SKIP: G2 WAV fixtures not found in \(dir.path); skipping real WAV benchmark.")
        return
    }
    guard SpeechTranscriber.isAvailable,
          let supported = await SpeechTranscriber.supportedLocale(equivalentTo: Locale(identifier: "en-US")) else {
        print("SKIP: SpeechTranscriber en-US not available in this Simulator runtime; skipping real WAV benchmark.")
        return
    }
    let probeModule = SpeechTranscriber(locale: supported, preset: Transcriber.conversationalSpeechPreset())
    let assetStatus = await AssetInventory.status(forModules: [probeModule])
    guard assetStatus == .installed else {
        print("SKIP: SpeechTranscriber assets not installed in Simulator runtime (status=\(assetStatus)); skipping real WAV benchmark.")
        return
    }

    var totalWords = 0
    var joatHallucinations = 0
    for wav in [wav1, wav2] {
        guard let samples = try? loadWavPCM16k(url: wav), !samples.isEmpty else { continue }
        let stt = Transcriber(kind: .dictation(words: ["JOAT", "Hey JOAT"]), label: "wav-bench")
        var finals: [String] = []
        let finalsLock = NSLock()
        stt.onTaggedEvent = { tagged in
            guard tagged.mode == .conversationalNote else { return }
            if case .final(let text, _) = tagged.event {
                finalsLock.lock()
                finals.append(text)
                finalsLock.unlock()
            }
        }
        _ = await stt.enterConversationalNoteMode(includePrerollSince: nil)
        var idx = 0
        let chunkSize = 3_200
        let baseTime = Date()
        var chunkIdx = 0
        while idx < samples.count {
            let end = min(idx + chunkSize, samples.count)
            stt.feed(Array(samples[idx..<end]), capturedAt: baseTime.addingTimeInterval(Double(chunkIdx) * 0.2))
            idx = end
            chunkIdx += 1
        }
        await stt.exitConversationalNoteModeAndFinalize(discard: false, drainTimeout: 60.0)
        finalsLock.lock()
        let fullTranscript = finals.joined(separator: " ")
        finalsLock.unlock()
        let words = fullTranscript.split(whereSeparator: { $0.isWhitespace })
        totalWords += words.count
        for w in words {
            let clean = w.lowercased().trimmingCharacters(in: .punctuationCharacters)
            if clean == "joat" {
                joatHallucinations += 1
            }
        }
        print("G2 WAV \(wav.lastPathComponent): \(words.count) words transcribed via Transcriber(.conversationalNote)")
    }

    expect(totalWords >= 1_650, "Expected >= 1,650 words recovered across real G2 WAVs, got \(totalWords)")
    expectEqual(joatHallucinations, 0, "Expected 0 'JOAT' wake-word hallucinations in conversationalNote mode")
}

// MARK: - 7. Brain Mode-Tagged Cutover Isolation (P8 Bleed & Pause/Resume Duplicate Prevention)

private final class CutoverRecordingLink: PluginLink {
    var sent: [[String: Any]] = []
    func send(_ object: [String: Any]) { sent.append(object) }
}

@MainActor
private func testBrainModeTaggedCutoverIsolation() async {
    let tempDir = FileManager.default.temporaryDirectory
        .appendingPathComponent("joat_cutover_\(UUID().uuidString)")
    try? FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: tempDir) }

    let link = CutoverRecordingLink()
    let server = LoopbackServer(port: 0)
    let stt = Transcriber(kind: .dictation(words: ["JOAT", "Hey JOAT"]), label: "cutover-test")
    stt.simulatedSessionHookForTesting = { _, _ in
        return {}
    }
    let voice = Voice()
    voice.spokenReplies = false
    let brain = Brain(server: server, stt: stt, shadow: nil, voice: voice, linkOverride: link)
    brain.capabilities.handle(kind: "hello", message: ["kind": "hello", "handoff": true])

    _ = brain.quickNotes.handle("start a voice note called Lecture Cutover")
    expect(brain.quickNotes.laneOpen, "QuickNotes recording lane is open")

    // Emit late pre-open .ambientWakeAndPrompts events arriving asynchronously after laneOpen:
    stt.onTaggedEvent?(
        Transcriber.TaggedEvent(
            event: .volatile("pre-open ambient volatile"),
            mode: .ambientWakeAndPrompts,
            sessionGeneration: 1,
            usedSpeechTranscriber: false
        )
    )
    stt.onTaggedEvent?(
        Transcriber.TaggedEvent(
            event: .final("pre-open ambient lecture words", latencyMs: 25),
            mode: .ambientWakeAndPrompts,
            sessionGeneration: 1,
            usedSpeechTranscriber: false
        )
    )
    // Emit actual .conversationalNote final event from SpeechTranscriber:
    stt.onTaggedEvent?(
        Transcriber.TaggedEvent(
            event: .final("Actual note sentence with Native Punctuation?", latencyMs: 40),
            mode: .conversationalNote,
            sessionGeneration: 2,
            usedSpeechTranscriber: true
        )
    )
    try? await Task.sleep(nanoseconds: 50_000_000)

    let paragraphs1 = brain.quickNotes.openVoiceNoteSnapshot?.paragraphs ?? []
    expect(
        !paragraphs1.joined(separator: " ").contains("pre-open ambient"),
        "Late .ambientWakeAndPrompts cutover speech NEVER bleeds into QuickNotes (\(paragraphs1))"
    )
    expectEqual(
        paragraphs1,
        ["Actual note sentence with Native Punctuation?"],
        "SpeechTranscriber .conversationalNote sentence is captured cleanly"
    )

    // Rapid pause -> resume -> second sentence -> pause produces ZERO duplicate paragraphs and preserves SpeechTranscriber casing/punctuation:
    _ = brain.quickNotes.handle("pause voice note")
    try? await Task.sleep(nanoseconds: 60_000_000)
    _ = brain.quickNotes.handle("resume voice note")
    stt.onTaggedEvent?(
        Transcriber.TaggedEvent(
            event: .final("Second paragraph after pause and resume.", latencyMs: 30),
            mode: .conversationalNote,
            sessionGeneration: 4,
            usedSpeechTranscriber: true
        )
    )
    try? await Task.sleep(nanoseconds: 50_000_000)
    _ = brain.quickNotes.handle("pause voice note")
    try? await Task.sleep(nanoseconds: 60_000_000)

    let paragraphs2 = brain.quickNotes.openVoiceNoteSnapshot?.paragraphs ?? []
    expectEqual(
        paragraphs2,
        [
            "Actual note sentence with Native Punctuation?",
            "Second paragraph after pause and resume.",
        ],
        "Rapid pause -> resume captures distinct paragraphs with zero duplication and preserves SpeechTranscriber punctuation"
    )

    // Reviewer #163 Fix 2c: Reverse post-close cutover guard — when quickNotes.laneOpen == false,
    // any stale .conversationalNote event MUST be dropped (never routed to idle WakeGate.strip):
    expectEqual(brain.quickNotes.laneOpen, false, "QuickNotes lane is closed after pause drain completes")
    link.sent.removeAll()
    stt.onTaggedEvent?(
        Transcriber.TaggedEvent(
            event: .final("Hey JOAT, what time is it?", latencyMs: 10),
            mode: .conversationalNote,
            sessionGeneration: 4,
            usedSpeechTranscriber: true
        )
    )
    try? await Task.sleep(nanoseconds: 50_000_000)
    expect(
        !link.sent.contains { ($0["kind"] as? String) == "assistant.conversation" },
        "Stale .conversationalNote event after lane close is dropped and never triggers idle WakeGate assistant turn"
    )

    // Reviewer #163 Fix 2a: While isDrainingLane == true, wantsSpeech(audioEnd:) accepts fenced speech
    // unconditionally (even when audioEnd > closedAt + 1.0s due to nil latency or >5s clause):
    var releaseDrainGate: (() -> Void)?
    brain.quickNotes.endConversationalSTT = { _ in
        await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
            releaseDrainGate = { cont.resume() }
        }
    }
    _ = brain.quickNotes.handle("resume voice note")
    _ = brain.quickNotes.handle("pause voice note")
    expect(brain.quickNotes.laneOpen, "QuickNotes lane remains open while draining finalize(through:)")
    expect(
        brain.quickNotes.wantsSpeech(audioEnd: Date().addingTimeInterval(2.0)),
        "Draining QuickNotes lane accepts fenced speech unconditionally without 1.0s releaseTolerance drop"
    )
    for _ in 0..<20 where releaseDrainGate == nil {
        try? await Task.sleep(nanoseconds: 5_000_000)
    }
    releaseDrainGate?()
    try? await Task.sleep(nanoseconds: 40_000_000)

    // Reviewer #163 Fix 2b: requestDiscard() while recording drains in-flight speech via finishLaneCloseAfterDrain()
    // so choosing 'keep voice note' retains the drained speech:
    var emitDuringDiscardDrain: (() -> Void)?
    brain.quickNotes.endConversationalSTT = { [weak brain] _ in
        await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
            emitDuringDiscardDrain = {
                brain?.quickNotes.heard("Drained sentence preserved when keeping note.", audioEnd: Date())
                cont.resume()
            }
        }
    }
    _ = brain.quickNotes.handle("resume voice note")
    _ = brain.quickNotes.handle("discard voice note")
    expect(brain.quickNotes.laneOpen, "requestDiscard() keeps lane draining until endConversationalSTT finishes")
    for _ in 0..<20 where emitDuringDiscardDrain == nil {
        try? await Task.sleep(nanoseconds: 5_000_000)
    }
    emitDuringDiscardDrain?()
    try? await Task.sleep(nanoseconds: 40_000_000)
    _ = brain.quickNotes.handle("keep voice note")
    expect(
        (brain.quickNotes.openVoiceNoteSnapshot?.paragraphs ?? []).contains("Drained sentence preserved when keeping note."),
        "Speech drained during discard confirmation is preserved when user says 'keep voice note'"
    )

    brain.quickNotes.endConversationalSTT = { [weak stt] discard in
        await stt?.exitConversationalNoteModeAndFinalize(discard: discard)
    }
    _ = brain.quickNotes.handle("discard voice note")
    _ = brain.quickNotes.handle("confirm discard voice note")
}

// MARK: - 7. Prompt Cancel / Retry Ambient Utterance Cut & Per-Segment Promoted Timestamp Accuracy

@MainActor
private func testAmbientUtteranceCutAndPromotedSegmentTiming() async {
    // 7a: SpeechSegmentAssembler.ingestTimed MUST preserve an older promoted segment's own `seg.range.end.seconds`
    // (12.4s), NEVER stamping it with the newer incoming result's `range.end.seconds` (16.8s)!
    var asm = SpeechSegmentAssembler()
    let oldRange = CMTimeRange(
        start: CMTime(seconds: 10.0, preferredTimescale: 1000),
        end: CMTime(seconds: 12.4, preferredTimescale: 1000)
    )
    let newRange = CMTimeRange(
        start: CMTime(seconds: 16.0, preferredTimescale: 1000),
        end: CMTime(seconds: 16.8, preferredTimescale: 1000)
    )
    _ = asm.ingestTimed(text: "Cancelled first reply", isFinal: false, range: oldRange, resultsFinalizationTime: .zero)
    let promoted = asm.ingestTimed(
        text: "Fresh second reply",
        isFinal: false,
        range: newRange,
        resultsFinalizationTime: CMTime(seconds: 13.0, preferredTimescale: 1000)
    )
    expectEqual(promoted.count, 2, "ingestTimed emits promoted .final + new .volatile")
    if promoted.count == 2 {
        expectEqual(promoted[0].output, .final("Cancelled first reply"), "First output is promoted old segment")
        let endDiff = abs((promoted[0].endSeconds ?? 0) - 12.4)
        expect(endDiff < 0.001, "Promoted segment carries its own endSeconds=12.4 (NOT incoming 16.8), got \(String(describing: promoted[0].endSeconds))")
    }

    // 7b: Transcriber.resetAmbientUtterance rotates the active .ambientWakeAndPrompts session (`maxConcurrent <= 1`),
    // purges pre-cutoff buffered audio, and preserves post-cutoff audio!
    let stt = Transcriber(kind: .dictation(words: ["JOAT"]), label: "utterance-cut-test")
    var eventsLog: [String] = []
    let logLock = NSLock()
    stt.simulatedSessionHookForTesting = { mode, gen in
        logLock.lock()
        eventsLog.append("start:\(mode):\(gen)")
        logLock.unlock()
        return {
            logLock.lock()
            eventsLog.append("stop:\(mode):\(gen)")
            logLock.unlock()
        }
    }
    stt.start()
    try? await Task.sleep(nanoseconds: 40_000_000)
    let genBefore = stt.sessionGeneration
    let epochBefore = stt.currentUtteranceEpoch

    // Buffer pre-cancel samples timestamped 0.4s ago, cut ambient utterance, then feed post-reopen samples:
    stt.feed(Array(repeating: 11, count: 1_600), capturedAt: Date().addingTimeInterval(-0.4))
    let epochAfter = stt.resetAmbientUtterance(reason: "stage1 cancelled")
    stt.feed(Array(repeating: 22, count: 800), capturedAt: Date().addingTimeInterval(0.01))
    try? await Task.sleep(nanoseconds: 60_000_000)

    expect(epochAfter > epochBefore, "resetAmbientUtterance increments currentUtteranceEpoch (\(epochBefore)->\(epochAfter))")
    expect(stt.sessionGeneration > genBefore, "resetAmbientUtterance rotates active ambient sessionGeneration (\(genBefore)->\(stt.sessionGeneration))")
    expect(stt.maxConcurrentAnalyzersForTesting <= 1, "resetAmbientUtterance NEVER runs >1 concurrent analyzer (max=\(stt.maxConcurrentAnalyzersForTesting))")
    expectEqual(stt.bufferedSampleCountForTesting, 800, "Pre-cutoff audio (1,600 samples) purged while post-cutoff audio (800 samples) preserved")
}

func runEntry() {
    let sema = DispatchSemaphore(value: 0)
    Task { @MainActor in
        testSpeechSegmentAssembler()
        testPrerollSlicingAndArrivalsClock()
        await testRapidTransitionChainSerialization()
        await testBrainModeTaggedCutoverIsolation()
        await testConditionalRealG2WavBenchmark()
        await testAmbientUtteranceCutAndPromotedSegmentTiming()
        print("PASS: all \(passedAssertions) SpeechTranscriber pipeline assertions succeeded.")
        sema.signal()
    }
    while sema.wait(timeout: .now()) == .timedOut {
        RunLoop.main.run(until: Date().addingTimeInterval(0.01))
    }
}
#endif

runEntry()
