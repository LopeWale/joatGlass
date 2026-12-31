import XCTest
@testable import JOATBrain

@MainActor
final class R1PhoneLinkTests: XCTestCase {
    func testSixCharacterRingNamesFromIOSAreOffered() async {
        for name in ["EVEN R1_A1B2C3", "Even R1_12ef9d", "EVEN R1 XYZABC"] {
            XCTAssertTrue(R1PhoneLink.Candidate.matches(name), name)
        }
    }

    func testIdlePhoneLinkDoesNotReportBluetoothOff() async {
        XCTAssertEqual(R1PhoneLink.Phase.idle.label, "Not connected")
    }

    func testShortenedLocalNameCanUseFullIOSNameWithoutAcceptingUnrelatedDevices() async {
        let full = "EVEN R1_A1B2C3"
        for shortened in [nil, "", "Even R1", "EVEN R1_A1B2"] as [String?] {
            XCTAssertEqual(R1PhoneLink.Candidate.resolve(advertised: shortened, peripheral: full), full)
        }
        XCTAssertEqual(R1PhoneLink.Candidate.resolve(advertised: full, peripheral: nil), full)
        XCTAssertNil(R1PhoneLink.Candidate.resolve(advertised: "EVEN G2_A123", peripheral: full))
        XCTAssertNil(R1PhoneLink.Candidate.resolve(advertised: nil, peripheral: nil))
    }

    func testCancelReturnsToIdleAndRetainsSavedSelection() async throws {
        let suite = "r1.tests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let id = UUID()
        var selection = R1PhoneLink.Selection(defaults)
        XCTAssertTrue(selection.begin(id))
        XCTAssertTrue(selection.confirm(id))
        let link = R1PhoneLink(defaults: defaults)
        link.resumeSaved()
        XCTAssertEqual(link.phase, .powering)
        link.cancelAttempt()
        XCTAssertEqual(link.phase, .idle)
        XCTAssertEqual(link.saved, id)
        link.stop()
        XCTAssertNil(R1PhoneLink.Selection(defaults).saved)
    }

    func testSearchDoesNotAssumeAnIdentifierLength() async {
        for suffix in ["A12", "A1234", "A123456"] {
            XCTAssertTrue(R1PhoneLink.Candidate.matches("EVEN R1_" + suffix))
        }
    }

    func testScanSeparatesDetectedSignalsFromConnectionAndInput() async {
        var scan = R1PhoneLink.Scan()
        let id = UUID()
        XCTAssertEqual(scan.summary, "No Bluetooth signals seen")
        XCTAssertNil(scan.observe(id: id, advertised: "Speaker", peripheral: nil))
        XCTAssertEqual(scan.summary, "No R1 name matched")
        XCTAssertNil(scan.observe(id: id, advertised: "EVEN R1_ABC123", peripheral: nil, connectable: false))
        XCTAssertEqual(scan.summary, "R1 detected, unavailable to connect")
        XCTAssertEqual(scan.observe(id: id, advertised: "EVEN R1_ABC123", peripheral: nil)?.id, id)
        XCTAssertNil(scan.observe(id: id, advertised: "EVEN R1_ABC123", peripheral: nil))
        XCTAssertEqual(scan.summary, "R1 detected nearby")
        var connected = R1PhoneLink.Scan()
        XCTAssertEqual(connected.observe(id: id, advertised: nil, peripheral: "EVEN R1_ABC123", fromIOS: true)?.id, id)
        XCTAssertEqual(connected.summary, "R1 found in iOS connections")
    }

    func testOnlyNamedRingCandidatesOffered() async {
        for name in ["EVEN R1_A123", "Even R1_12ef"] {
            XCTAssertTrue(R1PhoneLink.Candidate.matches(name))
        }
        for name in ["EVEN G2_A123", "R1", "EVEN R1_", "EVEN R1_A123 extra", "Other EVEN R1_A123", "EVEN R1_A123\n", "EVEN R1_A1-B2C",
                     "EVEN R1_DFU", "EVEN R1_FAC"] {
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
