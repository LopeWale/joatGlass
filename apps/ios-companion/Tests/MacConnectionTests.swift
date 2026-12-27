import XCTest
@testable import JOATBrain

@MainActor
final class MacConnectionTests: XCTestCase {
    func testAutomaticSetupKeepsRolesDistinctAndRejectsMixedHosts() throws {
        let base = "https://mini.example.ts.net"
        let routes = ["mac-link": "/agent/v1/chat/completions", "mac-terminal": "/terminal", "mac-messages": "/messages"]
        var files = try routes.mapValues { path in
            try JSONEncoder().encode(["url": base + path, "token": "synthetic-credential" + path])
        }
        let saved = try XCTUnwrap(SavedMacConnection.connection { files[$0] })
        XCTAssertEqual(saved.terminal, "synthetic-credential/terminal")
        XCTAssertEqual(saved.messages, "synthetic-credential/messages")
        XCTAssertTrue(try JSONDecoder().decode(SavedMacConnection.self, from: JSONEncoder().encode(saved)).valid)
        files["mac-messages"] = files["mac-terminal"]
        XCTAssertNil(SavedMacConnection.connection { files[$0] })
        files["mac-messages"] = try JSONEncoder().encode(["url": "https://other.example.ts.net/messages",
                                                        "token": "synthetic-credential"])
        XCTAssertNil(SavedMacConnection.connection { files[$0] })
    }

    func testScannedCodeBringsGeminiButTheMacRecordNeverKeepsIt() throws {
        let token = String(repeating: "t", count: 32), key = "synthetic-gemini-credential"
        var code: [String: Any] = ["version": 1, "host": "mini.example.ts.net",
                                   "messages": token, "terminal": token, "agent": token]
        func parse() throws -> MacPairing { try MacPairing.parse(JSONSerialization.data(withJSONObject: code)) }
        XCTAssertNil(try parse().gemini, "Codes without a Gemini key still pair the Mac")
        code["gemini"] = key
        let pair = try parse()
        XCTAssertEqual(pair.gemini, key)
        let stored = try JSONEncoder().encode(pair.macRecord)
        XCTAssertFalse(String(decoding: stored, as: UTF8.self).contains(key))
        XCTAssertEqual(try MacPairing.parse(stored).terminalConfig.token, token)
        for bad in ["", "short", key + "\n"] {
            code["gemini"] = bad
            XCTAssertThrowsError(try parse())
        }
    }

    func testTerminalErrorDoesNotBecomeEmptySuccessfulState() throws {
        for invalid in ["{}", #"{"agents":[],"ok":false}"#, #"{"agents":"bad"}"#] {
            XCTAssertThrowsError(try MacTerminal.decodeServiceState(Data(invalid.utf8)))
        }
        XCTAssertTrue(try MacTerminal.decodeServiceState(Data(#"{"agents":[]}"#.utf8)).agents.isEmpty)
    }

    func testMalformedBatchCannotSkipOrReplayMessages() throws {
        let row: [String: Any] = ["id": 42, "thread": "opaque", "text": "example"]
        XCTAssertThrowsError(try MacMessages.events(["texts": [row, ["id": 43]], "after": 43], after: 41))
        XCTAssertThrowsError(try MacMessages.events(["texts": [row], "after": 41], after: 41))
        XCTAssertThrowsError(try MacMessages.events(["texts": [], "after": 40], after: 41))
        XCTAssertThrowsError(try MacMessages.events(["texts": [row], "after": 42], after: nil))
        XCTAssertEqual(try MacMessages.events(["texts": [row], "after": 44], after: 41).texts.map(\.id), [42])
        XCTAssertEqual(try MacMessages.events(["texts": [], "after": 44], after: 41).mark, 44)
    }
}
