import XCTest
@testable import JOATBrain

@MainActor
final class R1PhoneLinkTests: XCTestCase {
    func testOnlyNamedRingCandidatesOffered() async {
        for name in ["EVEN R1_A123", "Even R1_12ef"] {
            XCTAssertTrue(R1PhoneLink.Candidate.matches(name))
        }
        for name in ["EVEN G2_A123", "R1", "EVEN R1_", "EVEN R1_A123 extra", "Other EVEN R1_A123"] {
            XCTAssertFalse(R1PhoneLink.Candidate.matches(name))
        }
    }

    func testSaveOnlyExplicitChoiceAfterMatchingConnectionAndRejectLateSuccess() async throws {
        let suite = "r1.tests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let ring = UUID(), other = UUID()
        // A device detected by the old passive scan was never selected.
        defaults.set(other.uuidString, forKey: "joat.r1.peripheralIdentifier")
        var choice = R1PhoneLink.Selection(defaults)
        XCTAssertNil(choice.saved)
        XCTAssertFalse(choice.confirm(other))
        XCTAssertTrue(choice.begin(ring))
        XCTAssertFalse(choice.begin(other))
        XCTAssertFalse(choice.confirm(other))
        XCTAssertNil(R1PhoneLink.Selection(defaults).saved)
        choice.cancel()
        XCTAssertFalse(choice.confirm(ring))
        XCTAssertTrue(choice.begin(ring))
        XCTAssertTrue(choice.confirm(ring))
        var restored = R1PhoneLink.Selection(defaults)
        XCTAssertEqual(restored.saved, ring)
        XCTAssertFalse(restored.begin(other))
        XCTAssertTrue(restored.begin(ring))
        restored.cancel()
        XCTAssertEqual(restored.saved, ring)
        XCTAssertTrue(restored.begin(ring))
        restored.forget()
        XCTAssertFalse(restored.confirm(ring))
        XCTAssertNil(R1PhoneLink.Selection(defaults).saved)
    }
}
