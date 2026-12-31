import AVFoundation
import UIKit
import XCTest
@testable import JOATBrain

@MainActor
final class AudioLifecycleTests: XCTestCase {
    private func interruption(_ type: AVAudioSession.InterruptionType) {
        NotificationCenter.default.post(name: AVAudioSession.interruptionNotification,
            object: AVAudioSession.sharedInstance(),
            userInfo: [AVAudioSessionInterruptionTypeKey: type.rawValue])
    }

    func testInterruptedAudioIgnoresLifecycleUntilEnd() {
        let audio = KeepAlive()
        var starts = 0
        audio.silenceStarterOverrideForTesting = { starts += 1; return true }
        audio.start()
        defer { audio.stop() }
        interruption(.began)
        for event in [UIApplication.didEnterBackgroundNotification, UIApplication.willEnterForegroundNotification] {
            NotificationCenter.default.post(name: event, object: UIApplication.shared)
            XCTAssertTrue(audio.isInterrupted)
            XCTAssertFalse(audio.active)
            XCTAssertEqual(starts, 1, "Lifecycle events cannot end an audio interruption")
        }
        interruption(.ended)
        XCTAssertFalse(audio.isInterrupted)
        XCTAssertTrue(audio.active)
        XCTAssertEqual(starts, 2)
    }

    func testMissingEndStillRetriesAfterGrace() async throws {
        let audio = KeepAlive()
        var starts = 0
        audio.silenceStarterOverrideForTesting = { starts += 1; return starts != 2 }
        audio.start()
        defer { audio.stop() }
        interruption(.began)
        defer { interruption(.ended) }
        NotificationCenter.default.post(name: UIApplication.didEnterBackgroundNotification, object: UIApplication.shared)
        XCTAssertEqual(starts, 1)
        try await Task.sleep(for: .seconds(KeepAlive.interruptionSelfHealGraceSeconds + 0.65))
        XCTAssertEqual(starts, 2)
        XCTAssertTrue(audio.isInterrupted)
        audio.check()
        XCTAssertEqual(starts, 3)
        XCTAssertTrue(audio.active)
        XCTAssertFalse(audio.isInterrupted)
    }
}

@MainActor
final class QuickNoteCaptureTests: XCTestCase {
    private struct OfflineCues: CueCompletionProvider {
        var anyConfigured: Bool { false }
        func cue(system: [[String: Any]], text: String,
                 completion: @escaping (Result<String, MacLink.Failure>) -> Void) {
            XCTFail("No provider should be invoked")
        }
    }

    private final class CaptureLink: PluginLink {
        var sent = [[String: Any]]()
        var recoveryAllowed = true
        var recoveryAttempts = 0
        @MainActor func recoverQuickNoteInput(source: String) -> Bool {
            recoveryAttempts += 1
            guard recoveryAllowed else { return false }
            send(["kind": "audio.control", "open": true, "source": source,
                  "reason": "quicknotes", "recoverStalledInput": true])
            return true
        }
        func send(_ object: [String: Any]) { sent.append(object) }
        var audio: [[String: Any]] { sent.filter { $0["kind"] as? String == "audio.control" } }
        var lastTitle: String? { sent.last { $0["kind"] as? String == "hud.list" }?["title"] as? String }
    }

    private func withCapture(_ run: (QuickNotes, CaptureLink, URL) async throws -> Void) async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let link = CaptureLink()
        let hud = Hud(link: link)
        let notes = QuickNotes(link: link, hud: hud, directory: root)
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let menu = CapabilityMenu(link: link, panels: PanelPublisher(link: link),
                                  reminders: Reminders(link: link, hud: hud, confirm: ConfirmGate(link: link)),
                                  cards: Cards(link: link, defaults: defaults), quickNotes: notes)
        notes.menu = menu
        defer { withExtendedLifetime(menu) {} }
        try await run(notes, link, root)
    }

    func testTextTargetChangesDuringDictationAcrossSaveAndRelaunch() async throws {
        enum Target: CaseIterable { case intact, restored, trashed, deleted, emptied }
        for target in Target.allCases {
            for explicitSave in [false, true] {
                try await withCapture { notes, link, root in
                    let original = "First line\nSecond line"
                    _ = notes.saveTextFromTool(original)
                    let id = try XCTUnwrap(notes.textNotes.first?.id)
                    _ = notes.resumeSavedNote(id)
                    XCTAssertTrue(notes.wantsSpeech(audioEnd: Date()))
                    notes.heard("New words", audioEnd: Date())
                    if target != .intact { notes.softDeleteNote(id) }
                    switch target {
                    case .restored: notes.restoreNote(id)
                    case .deleted: notes.permanentDeleteNote(id)
                    case .emptied: notes.emptyTrash()
                    default: break
                    }
                    if explicitSave {
                        _ = await notes.controlVoiceNoteFromTool(action: "stop", title: nil) {}
                        XCTAssertNil(notes.openVoiceNoteSnapshot)
                    }
                    for _ in 0..<2 {
                        let reopened = QuickNotes(link: link, hud: Hud(link: link), directory: root)
                        if target == .intact || target == .restored {
                            XCTAssertEqual(reopened.textNotes.first?.text, original + "\nNew words")
                            XCTAssertTrue(reopened.savedNotes.isEmpty)
                        } else {
                            XCTAssertEqual(reopened.savedNotes.count, 1)
                            XCTAssertEqual(reopened.savedNotes.first?.paragraphs, ["New words"])
                            XCTAssertEqual(reopened.savedNotes.first?.title, "Recovered QuickNote")
                            XCTAssertTrue(reopened.textNotes.isEmpty)
                            XCTAssertEqual(reopened.trashedTextNotes.first?.text, target == .trashed ? original : nil)
                        }
                    }
                }
            }
        }
    }

    func testTextNoteKeepsAudioWithoutDuplicatingTranscript() async throws {
        for explicitSave in [false, true] {
            for transcript in [false, true] {
                try await withCapture { notes, link, root in
                    _ = notes.saveTextFromTool("Planning")
                    let id = try XCTUnwrap(notes.textNotes.first?.id)
                    _ = notes.resumeSavedNote(id)
                    let captureID = try XCTUnwrap(notes.openVoiceNoteSnapshot?.id)
                    notes.recordAudioFile("spoken.wav", for: captureID)
                    if transcript { notes.heard("New words", audioEnd: Date()) }
                    if explicitSave {
                        let result = await notes.controlVoiceNoteFromTool(action: "stop", title: nil) {}
                        XCTAssertTrue(result.output.hasPrefix("Saved QuickNote"))
                    }
                    for _ in 0..<2 {
                        let reopened = QuickNotes(link: link, hud: Hud(link: link), directory: root)
                        XCTAssertEqual(reopened.textNotes.first?.text, transcript ? "Planning\nNew words" : "Planning")
                        XCTAssertEqual(reopened.savedNotes.count, 1)
                        let saved = try XCTUnwrap(reopened.savedNotes.first)
                        XCTAssertEqual(saved.id, captureID)
                        XCTAssertEqual(saved.title, "Audio · Planning")
                        XCTAssertEqual(saved.audioFiles, ["spoken.wav"])
                        XCTAssertTrue(saved.paragraphs.isEmpty)
                        XCTAssertNil(saved.resumedTextID)
                    }
                }
            }
        }
    }

    func testAppendAfterTextCaptureTargetsTextInsteadOfItsAttachment() async throws {
        for relaunch in [false, true] {
            for transcript in [false, true] {
                for query in ["last", "Planning"] {
                    try await withCapture { notes, link, root in
                        _ = notes.saveTextFromTool("Planning")
                        let id = try XCTUnwrap(notes.textNotes.first?.id)
                        _ = notes.resumeSavedNote(id)
                        let capture = try XCTUnwrap(notes.openVoiceNoteSnapshot?.id)
                        notes.recordAudioFile("meeting.wav", for: capture)
                        if transcript { notes.heard("First words", audioEnd: Date()) }
                        _ = await notes.controlVoiceNoteFromTool(action: "stop", title: nil) {}
                        let current = relaunch ? QuickNotes(link: link, hud: Hud(link: link), directory: root) : notes
                        let result = current.appendTextToNote(targetQuery: query, text: "Follow up")
                        XCTAssertTrue(result.ok)
                        XCTAssertEqual(result.id, id)
                        let reopened = QuickNotes(link: link, hud: Hud(link: link), directory: root)
                        let expected = transcript ? "Planning\nFirst words\nFollow up" : "Planning\nFollow up"
                        XCTAssertEqual(reopened.textNotes.first?.text, expected)
                        XCTAssertEqual(reopened.savedNotes.first?.id, capture)
                        XCTAssertEqual(reopened.savedNotes.first?.paragraphs, [])
                        XCTAssertEqual(reopened.savedNotes.first?.audioFiles, ["meeting.wav"])
                        let explicit = reopened.appendTextToNote(targetQuery: capture, text: "Label")
                        XCTAssertEqual(explicit.id, capture)
                    }
                }
            }
        }
    }

    func testFailedTextCaptureWriteRollsBackBothRowsAndCanRetry() async throws {
        try await withCapture { notes, link, root in
            _ = notes.saveTextFromTool("Planning")
            let id = try XCTUnwrap(notes.textNotes.first?.id)
            _ = notes.resumeSavedNote(id)
            let capture = try XCTUnwrap(notes.openVoiceNoteSnapshot?.id)
            notes.recordAudioFile("spoken.wav", for: capture)
            notes.heard("Decisions", audioEnd: Date())
            let file = root.appendingPathComponent("quicknotes.json")
            let backup = root.appendingPathComponent("before.json")
            let fm = FileManager.default
            try fm.moveItem(at: file, to: backup)
            try fm.createDirectory(at: file, withIntermediateDirectories: false)
            let failed = await notes.controlVoiceNoteFromTool(action: "stop", title: nil) {}
            XCTAssertTrue(failed.output.contains("Could not save"))
            XCTAssertEqual(notes.textNotes.first?.text, "Planning")
            XCTAssertTrue(notes.savedNotes.isEmpty)
            XCTAssertEqual(notes.openVoiceNoteSnapshot?.audioFiles, ["spoken.wav"])
            XCTAssertEqual(notes.openVoiceNoteSnapshot?.paragraphs, ["Planning", "Decisions"])
            try fm.removeItem(at: file)
            try fm.moveItem(at: backup, to: file)
            _ = await notes.controlVoiceNoteFromTool(action: "stop", title: nil) {}
            let reopened = QuickNotes(link: link, hud: Hud(link: link), directory: root)
            XCTAssertEqual(reopened.textNotes.first?.text, "Planning\nDecisions")
            XCTAssertEqual(reopened.savedNotes.first?.id, capture)
            XCTAssertEqual(reopened.savedNotes.first?.audioFiles, ["spoken.wav"])
        }
    }

    func testMissingTextBoundaryUsesOnlyAnIdentifiablePrefix() async throws {
        enum Source: CaseIterable { case live, trashed, expired, missing, edited }
        for source in Source.allCases {
            try await withCapture { notes, link, root in
                let original = "First\n\nSecond"
                _ = notes.saveTextFromTool(original)
                let id = try XCTUnwrap(notes.textNotes.first?.id)
                _ = notes.resumeSavedNote(id)
                notes.heard("Added", audioEnd: Date())
                switch source {
                case .live: break
                case .trashed, .expired: notes.softDeleteNote(id)
                case .missing: notes.permanentDeleteNote(id)
                case .edited: XCTAssertTrue(notes.updateTextNote(id, text: "First"))
                }
                let url = root.appendingPathComponent("quicknotes.json")
                var doc = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
                var voice = try XCTUnwrap(doc["voice"] as? [[String: Any]])
                voice[0].removeValue(forKey: "resumedParagraphCount")
                doc["voice"] = voice
                if source == .expired {
                    var text = try XCTUnwrap(doc["text"] as? [[String: Any]])
                    text[0]["deletedAt"] = "2000-01-01T00:00:00Z"
                    doc["text"] = text
                }
                try JSONSerialization.data(withJSONObject: doc).write(to: url)
                for _ in 0..<2 {
                    let reopened = QuickNotes(link: link, hud: Hud(link: link), directory: root)
                    switch source {
                    case .live:
                        XCTAssertEqual(reopened.textNotes.first?.text, original + "\nAdded")
                        XCTAssertTrue(reopened.savedNotes.isEmpty)
                    case .trashed, .expired:
                        XCTAssertEqual(reopened.savedNotes.first?.paragraphs, ["Added"])
                        XCTAssertEqual(reopened.trashedTextNotes.count, source == .expired ? 0 : 1)
                    case .missing, .edited:
                        XCTAssertTrue(reopened.savedNotes.isEmpty)
                        XCTAssertEqual(reopened.textNotes.first?.text, source == .edited ? "First" : nil)
                        let raw = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
                        let kept = try XCTUnwrap(raw["voice"] as? [[String: Any]])
                        XCTAssertEqual(kept.first?["paragraphs"] as? [String], ["First", "Second", "Added"])
                    }
                }
            }
        }
    }

    func testMissingBoundaryWithTruncatedOrAbsentPreviewKeepsOriginalCapturePrivate() async throws {
        for first in ["Short", String(repeating: "a", count: 36), String(repeating: "b", count: 50)] {
            try await withCapture { notes, link, root in
                _ = notes.saveTextFromTool(first + "\nDeleted words")
                let id = try XCTUnwrap(notes.textNotes.first?.id)
                _ = notes.resumeSavedNote(id)
                notes.heard("New words", audioEnd: Date())
                XCTAssertTrue(notes.updateTextNote(id, text: first))
                notes.softDeleteNote(id)
                let url = root.appendingPathComponent("quicknotes.json")
                var doc = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
                var voice = try XCTUnwrap(doc["voice"] as? [[String: Any]])
                voice[0].removeValue(forKey: "resumedParagraphCount")
                if first == "Short" { voice[0]["title"] = "" }
                doc["voice"] = voice
                try JSONSerialization.data(withJSONObject: doc).write(to: url)
                for _ in 0..<2 {
                    let reopened = QuickNotes(link: link, hud: Hud(link: link), directory: root)
                    XCTAssertTrue(reopened.savedNotes.isEmpty)
                    XCTAssertTrue(reopened.textNotes.isEmpty)
                    let raw = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
                    let kept = try XCTUnwrap(raw["voice"] as? [[String: Any]])
                    XCTAssertEqual(kept.first?["paragraphs"] as? [String], [first, "Deleted words", "New words"])
                }
            }
        }
    }

    func testHoldAndResumeCannotReopenTranscriptionWhileSaveDrains() async throws {
        let began = expectation(description: "one transcription start")
        let ended = expectation(description: "one transcription drain")
        began.assertForOverFulfill = true
        ended.assertForOverFulfill = true
        try await withCapture { notes, link, root in
            notes.beginConversationalSTT = { _ in began.fulfill(); return [] }
            _ = await notes.controlVoiceNoteFromTool(action: "start", title: "Meeting") {}
            await self.fulfillment(of: [began], timeout: 2)
            let id = try XCTUnwrap(notes.openVoiceNoteSnapshot?.id)
            let before = Date()
            notes.heard("First words", audioEnd: before)
            notes.endConversationalSTT = { [weak notes] discard in
                await MainActor.run { [weak notes] in
                    guard let notes else { return }
                    XCTAssertFalse(discard)
                    XCTAssertFalse(notes.holdStart())
                    XCTAssertEqual(notes.handle("resume note")?.text, "Saving quicknote…")
                    XCTAssertEqual(notes.resumeSavedNote(id), "Saving quicknote…")
                    XCTAssertEqual(notes.resumeExistingVoiceNote(id, hold: false), "Saving quicknote…")
                    XCTAssertNil(notes.recordingMicSource)
                    XCTAssertTrue(notes.laneOpen, "The pending drain must still accept its final words")
                    notes.heard("Last words", audioEnd: before.addingTimeInterval(10))
                    ended.fulfill()
                }
            }
            let result = await notes.controlVoiceNoteFromTool(action: "stop", title: nil) {}
            await self.fulfillment(of: [ended], timeout: 2)
            XCTAssertTrue(result.output.hasPrefix("Saved Voice Note: Meeting"))
            XCTAssertFalse(notes.laneOpen)
            let reopened = QuickNotes(link: link, hud: Hud(link: link), directory: root)
            XCTAssertEqual(reopened.savedNotes.first?.id, id)
            XCTAssertEqual(reopened.savedNotes.first?.paragraphs, ["First words", "Last words"])
        }
    }

    func testKeepDuringPendingSaveCannotRestartRecording() async throws {
        let saved = expectation(description: "voice save completed")
        try await withCapture { notes, _, _ in
            _ = await notes.controlVoiceNoteFromTool(action: "start", title: "Meeting") {}
            notes.heard("Retain this", audioEnd: Date())
            _ = notes.handle("discard note")
            notes.say = { receipt in
                XCTAssertTrue(receipt.hasPrefix("Saved Voice Note: Meeting"))
                saved.fulfill()
            }
            _ = notes.handle("save note")
            XCTAssertEqual(notes.handle("keep note")?.text, "Saving quicknote…")
            XCTAssertNil(notes.recordingMicSource)
            await self.fulfillment(of: [saved], timeout: 2)
            XCTAssertNil(notes.openVoiceNoteSnapshot)
            XCTAssertEqual(notes.savedNotes.first?.paragraphs, ["Retain this"])
        }
    }

    func testReplacementRejectsFinalSpeechAndAudioFromTheEarlierCapture() async throws {
        try await withCapture { notes, _, _ in
            notes.speechGeneration = { 17 }
            _ = await notes.controlVoiceNoteFromTool(action: "start", title: "First") {}
            let first = try XCTUnwrap(notes.activeCaptureID)
            XCTAssertTrue(notes.acceptsNoteSpeech(generation: 18))
            _ = notes.handle("discard voice note")
            _ = notes.handle("confirm discard voice note")
            notes.speechGeneration = { 18 }
            _ = notes.handle("start voice note Replacement")
            XCTAssertNotEqual(try XCTUnwrap(notes.activeCaptureID), first)
            XCTAssertFalse(notes.acceptsNoteSpeech(generation: 18))
            XCTAssertTrue(notes.acceptsNoteSpeech(generation: 19))
            XCTAssertTrue(notes.acceptsNoteSpeech(generation: 20), "Recognizer rollovers stay in the same note")
        }
    }

    func testDiscardDuringSaveCannotClaimReplacementNoteOrItsDisplay() async throws {
        try await withCapture { notes, _, _ in
            _ = await notes.controlVoiceNoteFromTool(action: "start", title: "First") {}
            notes.heard("Old text", audioEnd: Date())
            let firstID = try XCTUnwrap(notes.openVoiceNoteSnapshot?.id)
            notes.endConversationalSTT = { [weak notes] discard in
                await MainActor.run { [weak notes] in
                    guard let notes else { return }
                    XCTAssertFalse(discard)
                    _ = notes.handle("discard voice note")
                    _ = notes.handle("confirm discard voice note")
                    _ = notes.handle("start voice note Replacement")
                    notes.heard("New text", audioEnd: Date())
                }
            }
            let outcome = await notes.controlVoiceNoteFromTool(action: "stop", title: nil) {}
            XCTAssertFalse(outcome.claimsLens)
            XCTAssertNil(outcome.spokenReceipt)
            XCTAssertEqual(outcome.output, "QuickNote save cancelled.")
            let replacement = try XCTUnwrap(notes.openVoiceNoteSnapshot)
            XCTAssertNotEqual(replacement.id, firstID)
            XCTAssertEqual(replacement.paragraphs, ["New text"])
            XCTAssertTrue(notes.laneOpen)
            XCTAssertTrue(notes.savedNotes.isEmpty)
        }
    }

    func testAudioOnlyCaptureSurvivesSaveOrInterruptionAndResume() async throws {
        for explicitSave in [false, true] {
            try await withCapture { notes, link, root in
                _ = await notes.controlVoiceNoteFromTool(action: "start", title: "Conversation") {}
                let id = try XCTUnwrap(notes.openVoiceNoteSnapshot?.id)
                notes.recordAudioFile("first.wav", for: id)
                if explicitSave {
                    _ = await notes.controlVoiceNoteFromTool(action: "stop", title: nil) {}
                    XCTAssertEqual(notes.savedNotes.first?.audioFiles, ["first.wav"])
                }
                let reopened = QuickNotes(link: link, hud: Hud(link: link), directory: root)
                XCTAssertEqual(reopened.savedNotes.first?.id, id)
                _ = reopened.resumeSavedNote(id, hold: true)
                reopened.recordAudioFile("second.wav", for: id)
                _ = await reopened.controlVoiceNoteFromTool(action: "stop", title: nil) {}
                let saved = try XCTUnwrap(reopened.savedNotes.first)
                XCTAssertEqual(saved.audioFiles, ["first.wav", "second.wav"])
                XCTAssertTrue(saved.paragraphs.isEmpty)
                _ = reopened.resumeSavedNote(id, hold: true)
                _ = await reopened.controlVoiceNoteFromTool(action: "stop", title: nil) {}
                XCTAssertEqual(reopened.savedNotes.first?.updated, saved.updated)
            }
        }
    }

    func testUndoLastNoteDoesNotSkipANewerRecordingOrPage() async throws {
        try await withCapture { notes, link, root in
            _ = notes.saveTextFromTool("First text")
            _ = await notes.controlFromPhone("start", sessionID: nil)
            notes.heard("Second recording", audioEnd: Date())
            _ = notes.handle("undo last note")
            XCTAssertEqual(notes.textNotes.first?.text, "First text")
            _ = await notes.controlFromPhone("stop", sessionID: notes.liveSnapshot?.id)
            let reopened = QuickNotes(link: link, hud: Hud(link: link), directory: root)
            for model in [notes, reopened] {
                _ = model.handle("undo last note")
                XCTAssertEqual(model.textNotes.first?.text, "First text")
                XCTAssertEqual(model.savedNotes.count, 1)
                XCTAssertEqual(model.totalTrashedCount, 0)
            }
            _ = reopened.saveTextFromTool("Third text")
            _ = reopened.createBlankPage()
            _ = reopened.handle("undo last note")
            XCTAssertEqual(reopened.textNotes.count, 2)
            XCTAssertEqual(reopened.totalTrashedCount, 0)
        }
    }

    func testTextOnlyUndoAndRestoreAfterLegacyReload() async throws {
        try await withCapture { _, link, root in
            let data = Data(#"{"text":[{"id":"legacy","text":"Remember this","created":"2024-01-01T00:00:00Z","updated":"2024-01-01T00:00:00Z","deleted":false}]}"#.utf8)
            try data.write(to: root.appendingPathComponent("quicknotes.json"))
            let model = QuickNotes(link: link, hud: Hud(link: link), directory: root)
            _ = model.handle("undo last note")
            XCTAssertTrue(model.textNotes.isEmpty)
            XCTAssertEqual(model.trashedTextNotes.first?.id, "legacy")
            _ = model.handle("restore last note")
            XCTAssertEqual(model.textNotes.first?.text, "Remember this")
            XCTAssertEqual(model.totalTrashedCount, 0)
        }
    }

    func testNewWAVHasPlayableHeaderBeforePauseAndPreservesFrameOrder() async throws {
        let defaults = JOATSettings.resolveDefaultStore()
        let key = JOATSettings.NotesSettings.saveNoteAudioKey
        let original = defaults.object(forKey: key)
        defer { defaults.set(original, forKey: key) }
        defaults.set(true, forKey: key)
        try await withCapture { notes, _, root in
            _ = await notes.controlFromPhone("start", sessionID: nil)
            let session = try XCTUnwrap(notes.liveSnapshot?.id)
            let first: [Int16] = [27, -98]
            notes.audioFrame(first)
            let name = try XCTUnwrap(notes.openVoiceNoteSnapshot?.audioFiles?.first)
            let url = root.appendingPathComponent("Note audio").appendingPathComponent(name)
            let unrelated = url.deletingLastPathComponent().appendingPathComponent("existing.wav")
            try Data([7, 8]).write(to: unrelated)
            func expectWAV(_ samples: [Int16]) async throws {
                let pcm = samples.withUnsafeBufferPointer { Data(buffer: $0) }
                let expected = AudioCheck.header(dataBytes: pcm.count) + pcm
                for _ in 0..<100 {
                    if try Data(contentsOf: url) == expected { return }
                    try await Task.sleep(for: .milliseconds(10))
                }
                XCTFail("Missing or incorrect WAV checkpoint for \(samples.count) samples")
            }
            try await expectWAV(first)
            let later = Array(repeating: Int16(42), count: 16_000)
            notes.audioFrame(later)
            try await expectWAV(first + later)
            XCTAssertTrue(notes.isCapturingNoteAudio)
            notes.audioFrame([99])
            _ = await notes.controlFromPhone("stop", sessionID: session)
            try await expectWAV(first + later + [99])
            XCTAssertEqual(try Data(contentsOf: unrelated), Data([7, 8]))
        }
    }

    func testDiscardDeletesOnlyTheNewUnsharedTakeAfterClose() async throws {
        let defaults = JOATSettings.resolveDefaultStore()
        let key = JOATSettings.NotesSettings.saveNoteAudioKey
        let original = defaults.object(forKey: key)
        defer { defaults.set(original, forKey: key) }
        defaults.set(true, forKey: key)
        try await withCapture { notes, link, root in
            let directory = root.appendingPathComponent("Note audio", isDirectory: true)
            let other = root.appendingPathComponent("outside.wav")
            try Data([1, 2, 3]).write(to: other)
            _ = await notes.controlFromPhone("start", sessionID: nil)
            notes.audioFrame([1, 2, 3, 4])
            let firstSession = try XCTUnwrap(notes.liveSnapshot?.id)
            _ = await notes.controlFromPhone("stop", sessionID: firstSession)
            let originalNote = try XCTUnwrap(notes.savedNotes.first)
            let originalFile = try XCTUnwrap(originalNote.audioFiles?.first)

            _ = notes.resumeSavedNote(originalNote.id)
            notes.audioFrame([4, 5, 6, 7])
            let discarded = try XCTUnwrap(notes.openVoiceNoteSnapshot?.audioFiles?.last)
            XCTAssertNotEqual(originalFile, discarded)
            notes.recordAudioFile("../outside.wav", for: originalNote.id)
            _ = notes.handle("discard voice note")
            _ = notes.handle("confirm discard voice note")
            let discardedURL = directory.appendingPathComponent(discarded)
            for _ in 0..<100 {
                if !FileManager.default.fileExists(atPath: discardedURL.path) { break }
                try await Task.sleep(for: .milliseconds(20))
            }
            XCTAssertFalse(FileManager.default.fileExists(atPath: discardedURL.path))
            XCTAssertTrue(FileManager.default.fileExists(atPath: directory.appendingPathComponent(originalFile).path))
            XCTAssertEqual(try Data(contentsOf: other), Data([1, 2, 3]))
            XCTAssertEqual(notes.savedNotes.first?.audioFiles, [originalFile])

            _ = await notes.controlFromPhone("start", sessionID: nil)
            notes.audioFrame([7, 8, 9])
            let shared = try XCTUnwrap(notes.openVoiceNoteSnapshot?.audioFiles?.first)
            notes.recordAudioFile(shared, for: originalNote.id)
            _ = notes.handle("discard voice note")
            _ = notes.handle("confirm discard voice note")
            let loaded = QuickNotes(link: link, hud: Hud(link: link), directory: root)
            XCTAssertEqual(loaded.savedNotes.count, 1)
            XCTAssertEqual(loaded.savedNotes.first?.audioFiles, [originalFile, shared])
            XCTAssertTrue(FileManager.default.fileExists(atPath: directory.appendingPathComponent(shared).path))
        }
    }

    func testAwayRecorderDefersBusyInputRecoveryUntilAccepted() async throws {
        try await withCapture { notes, link, _ in
            _ = await notes.controlFromPhone("start", sessionID: nil)
            let id = try XCTUnwrap(notes.liveSnapshot?.id)
            notes.menu?.pluginConnected() // Retires the visible page while capture continues.
            link.recoveryAllowed = false
            let lastTitle = link.lastTitle
            try await Task.sleep(for: .seconds(6.3))
            XCTAssertGreaterThan(link.recoveryAttempts, 0, "Leaving the page must not stop the recorder's watchdog")
            XCTAssertEqual(notes.liveSnapshot?.stalled, true)
            let attempts = link.recoveryAttempts
            link.recoveryAllowed = true
            notes.checkStalledInput()
            notes.checkStalledInput()
            XCTAssertEqual(link.recoveryAttempts, attempts + 1)
            XCTAssertEqual(link.audio.last?["recoverStalledInput"] as? Bool, true)
            XCTAssertEqual(link.lastTitle, lastTitle, "Recovery must not reopen the reader")
            _ = await notes.controlFromPhone("pause", sessionID: id)
            notes.checkStalledInput(now: Date().addingTimeInterval(60))
            XCTAssertEqual(link.recoveryAttempts, attempts + 1)
            _ = await notes.controlFromPhone("stop", sessionID: id)
        }
    }

    func testHiddenGlassesTranscriptStillLiveOnPhoneAndStaleActionsAreIgnored() async throws {
        let prefs = JOATSettings.resolveDefaultStore()
        let previous = prefs.object(forKey: QuickNotes.transcriptKey)
        defer { prefs.set(previous, forKey: QuickNotes.transcriptKey) }
        prefs.set(false, forKey: QuickNotes.transcriptKey)
        try await withCapture { notes, link, root in
            _ = await notes.controlFromPhone("start", sessionID: nil)
            let first = try XCTUnwrap(notes.liveSnapshot)
            XCTAssertTrue(first.recording)
            notes.hearing("Meeting starts")
            XCTAssertEqual(notes.liveSnapshot?.transcript, "Meeting starts")
            notes.heard("Meeting starts at noon", audioEnd: Date())
            XCTAssertEqual(notes.liveSnapshot?.transcript, "Meeting starts at noon")
            notes.show()
            let hud = link.sent.last { $0["kind"] as? String == "hud.list" }
            XCTAssertFalse(try XCTUnwrap(hud?["body"] as? String).contains("Meeting starts"))
            _ = await notes.controlFromPhone("pause", sessionID: first.id)
            XCTAssertEqual(notes.liveSnapshot?.recording, false)
            _ = await notes.controlFromPhone("resume", sessionID: first.id)
            XCTAssertEqual(notes.liveSnapshot?.recording, true)
            notes.menu?.pluginConnected()
            let closed = expectation(forNotification: QuickNotes.liveChangedNotification, object: nil) { event in
                (event.object as? QuickNotes) === notes && notes.liveSnapshot == nil
            }
            _ = await notes.controlFromPhone("stop", sessionID: first.id)
            await fulfillment(of: [closed], timeout: 2)
            let saved = try XCTUnwrap(notes.savedNotes.first)
            let loaded = QuickNotes(link: link, hud: Hud(link: link), directory: root)
            XCTAssertTrue(loaded.savedNotes.first?.paragraphs.joined().contains("Meeting starts at noon") == true)
            _ = notes.resumeSavedNote(saved.id, hold: false)
            let second = try XCTUnwrap(notes.liveSnapshot)
            XCTAssertNotEqual(first.id, second.id)
            _ = await notes.controlFromPhone("stop", sessionID: first.id)
            XCTAssertEqual(notes.liveSnapshot, second)
            _ = await notes.controlFromPhone("stop", sessionID: second.id)
        }
    }

    func testContinueUnknownTitleNeverCapturesOntoUnrelatedLatestNote() async throws {
        try await withCapture { notes, link, _ in
            _ = notes.saveTextFromTool("Existing notebook")
            let before = link.audio.count
            let result = await notes.controlVoiceNoteFromTool(action: "continue", title: "Missing workshop") {
                XCTFail("An unmatched command should leave the assistant open")
            }
            XCTAssertTrue(result.output.hasPrefix("error:"))
            XCTAssertFalse(result.claimsLens)
            XCTAssertNil(notes.liveSnapshot)
            XCTAssertEqual(link.audio.count, before)
            XCTAssertEqual(notes.textNotes.first?.text, "Existing notebook")
            _ = await notes.controlVoiceNoteFromTool(action: "continue", title: "Existing notebook") {}
            let snapshot = try XCTUnwrap(notes.liveSnapshot)
            XCTAssertEqual(snapshot.transcript, "Existing notebook")
            _ = await notes.controlFromPhone("stop", sessionID: snapshot.id)
        }
    }

    func testEmptyCaptureWithoutAudioIsDiscarded() async throws {
        try await withCapture { notes, link, root in
            _ = await notes.controlVoiceNoteFromTool(action: "start", title: "Empty") {}
            _ = await notes.controlVoiceNoteFromTool(action: "stop", title: nil) {}
            let reopened = QuickNotes(link: link, hud: Hud(link: link), directory: root)
            XCTAssertTrue(reopened.savedNotes.isEmpty)
        }
    }

    func testNoteMicSelectionStaysLocalAndRestoresGlobalOnSave() async throws {
        let prefs = JOATSettings.resolveDefaultStore()
        let key = QuickNotes.micPreferenceKey
        let previous = prefs.object(forKey: key)
        defer { prefs.set(previous, forKey: key) }
        let global = JOATSettings.currentMicModeRaw()
        let choice = global == "phone" ? "glasses" : "phone"
        prefs.set(choice, forKey: key)
        try await withCapture { notes, link, _ in
            _ = await notes.controlVoiceNoteFromTool(action: "start", title: "Conversation") {}
            XCTAssertEqual(notes.recordingMicSource, choice)
            XCTAssertEqual(link.audio.last?["source"] as? String, choice)
            prefs.set("default", forKey: key)
            XCTAssertEqual(notes.recordingMicSource, choice, "Changing the preset applies to the next session")
            notes.heard("Keep this", audioEnd: Date())
            _ = await notes.controlVoiceNoteFromTool(action: "stop", title: nil) {}
            XCTAssertNil(notes.recordingMicSource)
            XCTAssertEqual(JOATSettings.currentMicModeRaw(), global)
            XCTAssertEqual(link.audio.last?["open"] as? Bool, global != "on_demand")
            if global != "on_demand" { XCTAssertEqual(link.audio.last?["source"] as? String, global) }
        }
    }

    func testStaleLivePaintAndStalledPartialCannotReplacePrepReader() async throws {
        try await withCapture { notes, link, _ in
            _ = await notes.controlVoiceNoteFromTool(action: "start", title: "Conversation") {}
            notes.hearing("First")
            notes.hearing("First unfinished")
            notes.gesture("quicknotes-prep")
            XCTAssertEqual(link.lastTitle, "QUICKNOTES · PREP")
            let starts = link.audio.count
            try await Task.sleep(for: .seconds(6.3))
            XCTAssertEqual(link.lastTitle, "QUICKNOTES · PREP")
            XCTAssertEqual(link.audio.count, starts + 1, "Exactly one recovery request while frames are absent")
            XCTAssertEqual(link.audio.last?["recoverStalledInput"] as? Bool, true)
            notes.gesture("quicknotes-back")
            _ = await notes.controlVoiceNoteFromTool(action: "stop", title: nil) {}
            XCTAssertEqual(notes.savedNotes.first?.paragraphs.joined(separator: " ").lowercased(), "first unfinished")
        }
    }

    #if DEBUG
    func testTextNoteKeepsCueOnlyCaptureOnSaveAndRecovery() async throws {
        let settings = JOATSettings.shared.notes
        let enabled = settings.aiCuesEnabled
        defer { settings.aiCuesEnabled = enabled }
        settings.aiCuesEnabled = true
        for explicitSave in [false, true] {
            try await withCapture { notes, link, root in
                let cues = Cues(provider: OfflineCues())
                notes.cues = cues
                _ = notes.saveTextFromTool("Prep")
                let id = try XCTUnwrap(notes.textNotes.first?.id)
                _ = notes.resumeSavedNote(id)
                cues.debugCue(Cues.Cue(kind: "CONCEPT", title: "Question", body: "Answer", at: Date()))
                if explicitSave {
                    let result = await notes.controlVoiceNoteFromTool(action: "stop", title: nil) {}
                    XCTAssertTrue(result.output.contains("AI cues"))
                }
                for _ in 0..<2 {
                    let reopened = QuickNotes(link: link, hud: Hud(link: link), directory: root)
                    XCTAssertEqual(reopened.textNotes.first?.text, "Prep")
                    XCTAssertEqual(reopened.savedNotes.count, 1)
                    XCTAssertEqual(reopened.savedNotes.first?.paragraphs, [])
                    XCTAssertEqual(reopened.savedNotes.first?.cues, ["Concept: Question — Answer"])
                }
            }
        }
    }

    func testCuePersistsWithoutPopupAcrossInterruptedCapture() async throws {
        let prefs = JOATSettings.resolveDefaultStore()
        let popup = prefs.object(forKey: QuickNotes.cuePopupKey)
        let settings = JOATSettings.shared.notes
        let enabled = settings.aiCuesEnabled
        defer {
            prefs.set(popup, forKey: QuickNotes.cuePopupKey)
            settings.aiCuesEnabled = enabled
        }
        settings.aiCuesEnabled = true
        prefs.set(false, forKey: QuickNotes.cuePopupKey)
        try await withCapture { notes, link, root in
            let cues = Cues(provider: OfflineCues())
            notes.cues = cues
            _ = await notes.controlVoiceNoteFromTool(action: "start", title: "Conversation") {}
            notes.heard("Two words", audioEnd: Date())
            cues.debugCue(Cues.Cue(kind: "CONCEPT", title: "Question", body: "Answer", at: Date()))
            XCTAssertFalse(link.sent.contains { $0["contentKind"] as? String == "quickNoteCue" })
            let reopened = QuickNotes(link: link, hud: Hud(link: link), directory: root)
            XCTAssertEqual(reopened.savedNotes.first?.cues, ["Concept: Question — Answer"])
            settings.aiCuesEnabled = false
            notes.gesture("quicknotes-cues")
            let list = link.sent.last { $0["kind"] as? String == "hud.list" }
            XCTAssertEqual(link.lastTitle, "QUICKNOTES · AI CUES")
            let items = try XCTUnwrap(list?["items"] as? [String])
            XCTAssertFalse(items.contains { $0.contains("Question") })
        }
    }
    #endif
}

@MainActor
final class QuickNoteCueTimingTests: XCTestCase {
    private final class Provider: CueCompletionProvider {
        var anyConfigured: Bool { true }
        var requests = [String]()
        var reply: ((Result<String, MacLink.Failure>) -> Void)?
        func cue(system: [[String: Any]], text: String,
                 completion: @escaping (Result<String, MacLink.Failure>) -> Void) {
            requests.append(text)
            reply = completion
        }
    }

    func testShortQuestionDuringReplySurvivesSilenceAndSpacing() async throws {
        let settings = JOATSettings.shared.notes
        let saved = settings.aiCuesEnabled
        defer { settings.aiCuesEnabled = saved }
        settings.aiCuesEnabled = true
        let provider = Provider()
        var clock = Date()
        var delayed: DispatchWorkItem?
        let cues = Cues(provider: provider, now: { clock }, schedule: { delay, item in
            XCTAssertEqual(delay, Cues.minGap, accuracy: 0.001)
            delayed = item
        })
        cues.begin()
        defer { cues.end() }
        cues.heard("Which project is due?", evaluateAsPausedBurst: true)
        cues.heard("Who owns the followup?", evaluateAsPausedBurst: true)
        XCTAssertEqual(provider.requests.count, 1)
        try XCTUnwrap(provider.reply)(.success("NONE"))
        XCTAssertEqual(provider.requests.count, 1)
        clock.addTimeInterval(Cues.minGap)
        try XCTUnwrap(delayed).perform()
        XCTAssertEqual(provider.requests.count, 2)
        XCTAssertTrue(provider.requests.last?.contains("Who owns the followup?") == true)
    }

    func testEndingCaptureCancelsDeferredCue() async throws {
        let settings = JOATSettings.shared.notes
        let saved = settings.aiCuesEnabled
        defer { settings.aiCuesEnabled = saved }
        settings.aiCuesEnabled = true
        let provider = Provider()
        var clock = Date()
        var delayed: DispatchWorkItem?
        let cues = Cues(provider: provider, now: { clock }, schedule: { _, item in delayed = item })
        cues.begin()
        cues.heard("Which project is due?", evaluateAsPausedBurst: true)
        try XCTUnwrap(provider.reply)(.success("NONE"))
        cues.heard("Who owns the followup?", evaluateAsPausedBurst: true)
        let work = try XCTUnwrap(delayed)
        cues.end()
        XCTAssertTrue(work.isCancelled)
        cues.begin()
        clock.addTimeInterval(Cues.minGap)
        work.perform()
        XCTAssertEqual(provider.requests.count, 1)
        cues.end()
    }
}
