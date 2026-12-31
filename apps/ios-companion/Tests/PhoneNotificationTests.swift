import AccessoryNotifications
import AccessoryTransportExtension
import Synchronization
import XCTest
@testable import JOATBrain

@available(iOS 26.5, *)
final class PhoneNotificationTests: XCTestCase {
    private final class Capture: NotificationAccessoryCodec, NotificationsForwarding.AccessoryNotificationsSession {
        let changes = Mutex<[ForwardedChange]>([])
        let reject = Mutex(false)
        let block = Mutex(false)
        let started = XCTestExpectation(description: "transport started")
        let recovered = XCTestExpectation(description: "transport recovered")
        let failed = XCTestExpectation(description: "rejected send")
        func encode(_ change: ForwardedChange) throws -> AccessoryMessage {
            changes.withLock { $0.append(change) }
            return AccessoryMessage { AccessoryMessage.Payload(data: Data()) }
        }
        func invalidate() {}
        func send(message: AccessoryMessage) async throws {
            if block.withLock({ $0 }) {
                started.fulfill()
                while block.withLock({ $0 }) { try await Task.sleep(for: .milliseconds(5)) }
            }
            if reject.withLock({ $0 }) {
                failed.fulfill()
                throw AccessoryMessage.Error.transportFailed
            }
            recovered.fulfill()
        }
        func sendResponse(_ response: NotificationResponse) async throws { XCTFail("Unexpected response") }
        func removeNotifications(identifiers: [AccessoryNotification.Identifier]) async throws {
            XCTFail("Unexpected change to phone notifications")
        }
    }

    private func sample(_ source: String, body: String = "Body") -> AccessoryNotification {
        .init(identifier: .init(notificationIdentifier: "reused", sourceIdentifier: source),
              sourceName: "Same name", deliveryDate: Date(timeIntervalSince1970: 100),
              title: "Subject", subtitle: "Details", body: NSAttributedString(string: body))
    }

    @MainActor
    func testRegisteredAccessoryMustBelongToActivePair() {
        let left = UUID(), right = UUID(), other = UUID()
        let pair: Set<UUID> = [left, right]
        let checked = EnterpriseG2SessionManager.consistentEndpoints
        XCTAssertEqual(checked((left, right), [.left: other]), [])
        XCTAssertEqual(checked((left, right), [.right: other]), [])
        XCTAssertEqual(checked((left, right), [.right: right]), [])
        XCTAssertEqual(checked((left, right), [:]), [])
        XCTAssertEqual(checked((left, right), [.left: left, .right: right]), pair)
        let match = PhoneForwardingSettings.match
        XCTAssertNil(match([], [right]))
        XCTAssertNil(match([left], [left]))
        XCTAssertNil(match(pair, [other]))
        XCTAssertNil(match(pair, pair))
        XCTAssertEqual(match(pair, [other, right]), right)
        XCTAssertEqual(match(pair, [left]), left)
    }

    func testSystemAuthorizedSessionWithFreshPreferences() async throws {
        let suite = "joat.test.\(UUID().uuidString)"
        let store = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { store.removePersistentDomain(forName: suite) }
        XCTAssertFalse(ForwardingPreferences.read(nil).enabled)
        let capture = Capture()
        let handler = PhoneNotificationHandler(preferences: {
            .read(UserDefaults(suiteName: suite))
        }) { capture }
        handler.activate(capture)
        defer { handler.didInvalidate() }
        // Only the iOS-authorized session supplies these notifications.
        let first = sample("example.a")
        let second = sample("example.b")
        _ = try await handler.addNotification(first, alertingContext: .init(notificationCanAlert: true))
        store.set(false, forKey: ForwardingPreferences.popupKey)
        _ = try await handler.addNotification(second, alertingContext: .init(notificationCanAlert: true))
        store.set(false, forKey: ForwardingPreferences.enabledKey)
        _ = try await handler.addNotification(sample("paused"), alertingContext: .init())
        XCTAssertEqual(capture.changes.withLock { $0 }, [
            .add(ForwardedCard(first), mayAlert: true), .add(ForwardedCard(second), mayAlert: false)
        ])
    }

    func testExtensionKitRequiresNotificationCapabilityAndBothTransportExtensions() throws {
        let fm = FileManager.default
        let host = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? fm.removeItem(at: host) }
        func install(_ point: String, capabilities: [String] = []) throws {
            let folder = host.appendingPathComponent("Extensions/\(point).appex")
            try fm.createDirectory(at: folder, withIntermediateDirectories: true)
            let attributes: [String: Any] = ["EXExtensionPointIdentifier": point, "EXCapabilities": capabilities]
            let data = try PropertyListSerialization.data(fromPropertyList: ["EXAppExtensionAttributes": attributes],
                                                          format: .binary, options: 0)
            try data.write(to: folder.appendingPathComponent("Info.plist"))
        }
        try install("com.apple.accessory-data-provider")
        XCTAssertFalse(ForwardingPackage(appURL: host).hasProvider)
        try install("com.apple.accessory-data-provider", capabilities: ["AccessoryNotifications.NotificationsForwarding"])
        XCTAssertTrue(ForwardingPackage(appURL: host).hasProvider)
        XCTAssertFalse(ForwardingPackage(appURL: host).complete)
        try install("com.apple.accessory-transport-extension")
        XCTAssertFalse(ForwardingPackage(appURL: host).complete)
        try install("com.apple.accessory-transport-security")
        XCTAssertTrue(ForwardingPackage(appURL: host).complete)
    }

    func testTransientFailureRetriesUpdateBeforeLaterAdd() async throws {
        let capture = Capture()
        let handler = PhoneNotificationHandler(preferences: { .init(enabled: true, popups: true) }) { capture }
        handler.activate(capture)
        defer { handler.didInvalidate() }
        capture.reject.withLock { $0 = true }
        let update = sample("example.update")
        handler.updateNotification(update)
        await fulfillment(of: [capture.failed], timeout: 2)
        capture.reject.withLock { $0 = false }
        await fulfillment(of: [capture.recovered], timeout: 2)
        let next = sample("example.next")
        _ = try await handler.addNotification(next, alertingContext: .init())
        XCTAssertEqual(capture.changes.withLock { $0 }, [
            .update(ForwardedCard(update)), .add(ForwardedCard(next), mayAlert: false)
        ])
    }

    func testAppIdentityQuietDeliveryAndOrderedChanges() async throws {
        let capture = Capture()
        let handler = PhoneNotificationHandler(preferences: { .init(enabled: true, popups: true) }) { capture }
        handler.activate(capture)
        let a = sample("example.a"), b = sample("example.b")
        let alert = try await handler.addNotification(a, alertingContext: .init(notificationCanAlert: true, suppressedByFocus: true))
        XCTAssertFalse(alert)
        handler.updateNotification(a)
        handler.removeNotification(identifier: a.identifier)
        handler.removeAllNotifications()
        let result = try await handler.addNotification(b, alertingContext: .init(notificationCanAlert: true))
        XCTAssertFalse(result)
        XCTAssertEqual(capture.changes.withLock { $0 }, [
            .add(ForwardedCard(a), mayAlert: false), .update(ForwardedCard(a)),
            .remove(a.identifier), .clear, .add(ForwardedCard(b), mayAlert: true)
        ])
        XCTAssertNotEqual(ForwardedCard(a).id, ForwardedCard(b).id)
        XCTAssertEqual(ForwardedCard(a).body, "Body")
    }

    func testReplaceDuringSendCancelsWholeQueue() async throws {
        let first = Capture(), second = Capture()
        first.block.withLock { $0 = true }
        let handler = PhoneNotificationHandler(preferences: { .init(enabled: true, popups: true) }) { first }
        handler.activate(first)
        let inFlight = Task { try await handler.addNotification(sample("old"), alertingContext: .init()) }
        await fulfillment(of: [first.started], timeout: 2)
        handler.updateNotification(sample("old"))
        handler.removeAllNotifications()
        handler.didInvalidate()
        let replacement = PhoneNotificationHandler(preferences: { .init(enabled: true, popups: true) }) { second }
        replacement.activate(second)
        handler.updateNotification(sample("delayed"))
        handler.didInvalidate()
        do {
            _ = try await inFlight.value
            XCTFail("Old session completed")
        } catch is CancellationError {}
        _ = try await replacement.addNotification(sample("new"), alertingContext: .init())
        XCTAssertEqual(first.changes.withLock { $0.count }, 1)
        XCTAssertEqual(second.changes.withLock { $0 }, [.add(ForwardedCard(sample("new")), mayAlert: false)])
    }

    func testRetryFailedRemovalBeforeNewContent() async throws {
        let capture = Capture()
        let handler = PhoneNotificationHandler(preferences: { .init(enabled: true, popups: true) }) { capture }
        handler.activate(capture)
        capture.reject.withLock { $0 = true }
        let old = sample("example.a").identifier
        handler.removeNotification(identifier: old)
        await fulfillment(of: [capture.failed], timeout: 2)
        capture.reject.withLock { $0 = false }
        await fulfillment(of: [capture.recovered], timeout: 2)
        let next = sample("example.b")
        _ = try await handler.addNotification(next, alertingContext: .init())
        XCTAssertEqual(capture.changes.withLock { $0 }, [
            .remove(old), .add(ForwardedCard(next), mayAlert: false)
        ])
    }

    func testFullQueueKeepsLatestUpdateWithoutCrossingRemoval() async throws {
        let capture = Capture()
        let handler = PhoneNotificationHandler(preferences: { .init(enabled: true, popups: true) }) { capture }
        handler.activate(capture)
        defer { handler.didInvalidate() }
        capture.block.withLock { $0 = true }
        handler.removeAllNotifications()
        await fulfillment(of: [capture.started], timeout: 2)
        let removed = sample("removed")
        handler.updateNotification(removed)
        handler.removeNotification(identifier: removed.identifier)
        handler.updateNotification(sample("active"))
        for n in 0..<30 { handler.updateNotification(sample("other-" + String(n))) }
        let latest = sample("active", body: "Latest")
        handler.updateNotification(latest)
        handler.updateNotification(sample("removed", body: "After removal"))
        XCTAssertEqual(handler.waitingCount, 33)
        capture.block.withLock { $0 = false }
        let deadline = ContinuousClock.now + .seconds(3)
        while handler.waitingCount > 0 && ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(5))
        }
        _ = try await handler.addNotification(sample("barrier"), alertingContext: .init())
        let changes = capture.changes.withLock { $0 }
        XCTAssertEqual(Array(changes.prefix(3)), [.clear, .update(ForwardedCard(removed)), .remove(removed.identifier)])
        XCTAssertEqual(changes.count, 35)
        XCTAssertTrue(changes.contains(.update(ForwardedCard(latest))))
        XCTAssertFalse(changes.contains(.update(ForwardedCard(sample("active")))))
    }

    func testCancelFullQueueThenRefillBehindStalledTransport() async throws {
        let capture = Capture()
        let handler = PhoneNotificationHandler(preferences: { .init(enabled: true, popups: true) }) { capture }
        handler.activate(capture)
        defer { handler.didInvalidate() }
        capture.block.withLock { $0 = true }
        handler.removeAllNotifications()
        await fulfillment(of: [capture.started], timeout: 2)
        let pending = (0..<32).map { _ in
            Task { try await handler.addNotification(sample("cancelled"), alertingContext: .init()) }
        }
        let deadline = ContinuousClock.now + .seconds(3)
        while handler.waitingCount < 32 && ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(5))
        }
        XCTAssertEqual(handler.waitingCount, 32)
        let ids = (0..<40).map { sample("withdrawn-\($0)").identifier }
        for id in ids { handler.removeNotification(identifier: id) }
        XCTAssertEqual(handler.waitingCount, 72)
        for item in pending { item.cancel() }
        for item in pending {
            do {
                _ = try await item.value
                XCTFail("Cancelled caller forwarded a notification")
            } catch is CancellationError {}
        }
        XCTAssertEqual(handler.waitingCount, 40)
        capture.block.withLock { $0 = false }
        let finish = ContinuousClock.now + .seconds(3)
        while handler.waitingCount > 0 && ContinuousClock.now < finish {
            try await Task.sleep(for: .milliseconds(5))
        }
        let barrier = sample("new")
        _ = try await handler.addNotification(barrier, alertingContext: .init())
        let expected: [ForwardedChange] = [.clear] + ids.map(ForwardedChange.remove) + [.add(ForwardedCard(barrier), mayAlert: false)]
        XCTAssertEqual(capture.changes.withLock { $0 }, expected)
    }

    func testTransportFailureAndRevocation() async throws {
        let capture = Capture()
        let handler = PhoneNotificationHandler(preferences: { .init(enabled: true, popups: true) }) { capture }
        handler.activate(capture)
        capture.reject.withLock { $0 = true }
        do {
            _ = try await handler.addNotification(sample("example.a"), alertingContext: .init())
            XCTFail("Rejected by transport")
        } catch AccessoryMessage.Error.transportFailed {}
        handler.didInvalidate()
        handler.updateNotification(sample("example.b"))
        do {
            _ = try await handler.addNotification(sample("example.b"), alertingContext: .init())
            XCTFail("Invalidated session")
        } catch is CancellationError {}
        XCTAssertEqual(capture.changes.withLock { $0.count }, 1)
    }
}
