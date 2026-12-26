import AppKit
import CoreImage
import SwiftUI
import XCTest
@testable import JOAT

/// Synthetic credentials only; no test reads this Mac's own keys.
final class PhonePairingTests: XCTestCase {
    private let host = "mini.example.ts.net"
    private var directory: URL!

    override func setUpWithError() throws {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        for service in ["agent", "terminal", "messages"] {
            try write("synthetic-\(service)-credential\n", to: "\(service)-token")
        }
    }

    override func tearDown() { try? FileManager.default.removeItem(at: directory) }

    private func write(_ text: String, to name: String, mode: Int = 0o600) throws {
        let url = directory.appendingPathComponent(name)
        try Data(text.utf8).write(to: url)
        try FileManager.default.setAttributes([.posixPermissions: mode], ofItemAtPath: url.path)
    }

    private func fields(_ code: PhonePairingCode) throws -> [String: Any] {
        try XCTUnwrap(JSONSerialization.jsonObject(with: code.payload) as? [String: Any])
    }

    func testDrawnCodeReadsBackWithEveryCredentialInItsOwnField() throws {
        try write("\"synthetic-gemini-credential\"\n", to: "gemini-api-key")
        let code = try PhonePairingCode.make(host: "Mini.Example.ts.net.", directory: directory)
        let drawn = CIImage(cgImage: try code.image()).samplingNearest()
            .transformed(by: CGAffineTransform(scaleX: 6, y: 6))
        let detector = try XCTUnwrap(CIDetector(ofType: CIDetectorTypeQRCode, context: CIContext()))
        let read = try XCTUnwrap(detector.features(in: drawn).first as? CIQRCodeFeature).messageString
        XCTAssertEqual(read, String(decoding: code.payload, as: UTF8.self))
        let sent = try fields(code)
        XCTAssertEqual(sent["version"] as? Int, 1)
        XCTAssertEqual(sent["host"] as? String, host)
        for service in ["agent", "terminal", "messages", "gemini"] {
            XCTAssertEqual(sent[service] as? String, "synthetic-\(service)-credential")
        }
        XCTAssertTrue(code.includesGemini)
    }

    func testMissingOrExposedGeminiKeyIsLeftOutButTheMacStillPairs() throws {
        for prepare in [{}, { try self.write("synthetic-gemini-credential", to: "gemini-api-key", mode: 0o644) }] as [() throws -> Void] {
            try prepare()
            let code = try PhonePairingCode.make(host: host, directory: directory)
            XCTAssertFalse(code.includesGemini)
            XCTAssertNil(try fields(code)["gemini"])
        }
    }

    func testIncompleteSetupNamesWhatIsMissing() throws {
        try write("short", to: "messages-token")
        XCTAssertThrowsError(try PhonePairingCode.make(host: host, directory: directory)) {
            XCTAssertEqual($0 as? PhonePairingCode.Failure, .service("Messages"))
        }
        for bad in ["", "mini.local", "example.com"] {
            XCTAssertThrowsError(try PhonePairingCode.make(host: bad, directory: directory)) {
                XCTAssertEqual($0 as? PhonePairingCode.Failure, .tailscaleOffline)
            }
        }
    }

    func testOnlyARunningTailscaleNamesThisMac() {
        let running = #"{"BackendState":"Running","Self":{"DNSName":"mini.example.ts.net."}}"#
        XCTAssertEqual(PhonePairingCode.host(fromStatus: Data(running.utf8)), "mini.example.ts.net.")
        let stopped = running.replacingOccurrences(of: "Running", with: "Stopped")
        XCTAssertNil(PhonePairingCode.host(fromStatus: Data(stopped.utf8)))
        XCTAssertNil(PhonePairingCode.host(fromStatus: Data("offline".utf8)))
    }

    /// Set JOAT_RENDER_DIR to look at the sheet without showing real credentials.
    @MainActor
    func testSheetRendersEachState() throws {
        try write("synthetic-gemini-credential", to: "gemini-api-key")
        let code = try PhonePairingCode.make(host: host, directory: directory)
        let phases: [(String, PhonePairingSheet.Phase)] = [
            ("ready", .ready(code, try code.image(), until: .now.addingTimeInterval(120))),
            ("failed", .failed(PhonePairingCode.Failure.tailscaleOffline.localizedDescription)),
        ]
        for (name, phase) in phases {
            let view = NSHostingView(rootView: PhonePairingSheet(phase: phase) { code }
                .background(Color(nsColor: .windowBackgroundColor)))
            view.frame = NSRect(origin: .zero, size: view.fittingSize)
            view.layoutSubtreeIfNeeded()
            XCTAssertGreaterThan(view.fittingSize.height, 400)
            let bitmap = try XCTUnwrap(view.bitmapImageRepForCachingDisplay(in: view.bounds))
            view.cacheDisplay(in: view.bounds, to: bitmap)
            if let output = ProcessInfo.processInfo.environment["JOAT_RENDER_DIR"] {
                try bitmap.representation(using: .png, properties: [:])?
                    .write(to: URL(fileURLWithPath: output).appendingPathComponent("pairing-\(name).png"))
            }
        }
    }
}
