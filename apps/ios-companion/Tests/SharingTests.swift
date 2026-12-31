import XCTest
import UserNotifications
@testable import JOATBrain

final class SharingTests: XCTestCase {
    let l = UUID(), r = UUID()
    let connected = EnterpriseSystemBluetoothSnapshot(leftConnectedInIOS: true, rightConnectedInIOS: true,
        leftNotificationAccess: false, rightNotificationAccess: false)

    func testPermissionRequestRequiresCurrentPairAndKnownDenialOnBoth() {
        let pair = SharingPair(left: l, right: r, generation: 2, owner: 7)
        XCTAssertTrue(pair.canRequest(r, current: pair, snapshot: connected))
        XCTAssertFalse(pair.canRequest(UUID(), current: pair, snapshot: connected))
        XCTAssertFalse(pair.canRequest(r, current: nil, snapshot: connected))
        let stale = SharingPair(left: l, right: r, generation: 1, owner: 7)
        XCTAssertFalse(stale.canRequest(r, current: pair, snapshot: connected))
        let duplicate = SharingPair(left: r, right: r, generation: 2, owner: 7)
        XCTAssertFalse(duplicate.canRequest(r, current: duplicate, snapshot: connected))
        var partial = connected
        partial.leftConnectedInIOS = false
        XCTAssertFalse(pair.canRequest(r, current: pair, snapshot: partial))
        partial = connected
        partial.rightNotificationAccess = nil
        XCTAssertFalse(pair.canRequest(l, current: pair, snapshot: partial))
        partial.rightNotificationAccess = true
        XCTAssertFalse(pair.canRequest(l, current: pair, snapshot: partial))
        XCTAssertFalse(pair.canRequest(r, current: pair, snapshot: partial))
    }

    func testSystemProbeHasOnlyAShortCodeAndOneShotTrigger() throws {
        let first = SharingProbe.make()
        let second = SharingProbe.make()
        XCTAssertNotEqual(first.identifier, second.identifier)
        XCTAssertEqual(first.content.body, "iPhone sharing test · " + first.identifier.suffix(6))
        XCTAssertTrue(first.content.userInfo.isEmpty)
        let trigger = try XCTUnwrap(first.trigger as? UNTimeIntervalNotificationTrigger)
        XCTAssertFalse(trigger.repeats)
        XCTAssertEqual(trigger.timeInterval, 8)
    }

    #if targetEnvironment(simulator)
    @MainActor
    func testSimulatorPostsSystemNotificationWhenEnabled() async throws {
        let center = UNUserNotificationCenter.current()
        let settings = await center.notificationSettings()
        try XCTSkipUnless(settings.notificationCenterSetting == .enabled &&
            settings.authorizationStatus == .authorized, "The Simulator hasn't granted Notification Center access.")
        let request = SharingProbe.make()
        defer {
            center.removePendingNotificationRequests(withIdentifiers: [request.identifier])
            center.removeDeliveredNotifications(withIdentifiers: [request.identifier])
        }
        try await center.add(request)
        for _ in 0..<30 {
            try await Task.sleep(for: .milliseconds(500))
            if await center.deliveredNotifications().contains(where: { $0.request.identifier == request.identifier }) {
                return
            }
        }
        XCTFail("The scheduled notification never appeared in the iPhone simulator's Notification Center.")
    }
    #endif
}
