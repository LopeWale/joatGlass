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
