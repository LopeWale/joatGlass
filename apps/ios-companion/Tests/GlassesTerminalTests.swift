import XCTest
@testable import JOATBrain

/// A Mac that answers `/terminal` from memory.
private final class TerminalMacStub: URLProtocol {
    static var offline = false
    static var state: [String: Any] = [:]
    /// Status and body for a `/v1/config` action; nil answers with the state.
    static var onAction: ((String) -> (Int, [String: Any])?)?
    static var actions: [String] = []
    static var stateReads = 0
    static var decisionIDs: [String] = []

    static func reset() {
        offline = false
        state = [:]
        onAction = nil
        actions = []
        stateReads = 0
        decisionIDs = []
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        var body = Data()
        if let stream = request.httpBodyStream {
            stream.open()
            var buffer = [UInt8](repeating: 0, count: 4096)
            while case let n = stream.read(&buffer, maxLength: buffer.count), n > 0 { body.append(contentsOf: buffer[0..<n]) }
            stream.close()
        }
        let requestBody = try? JSONSerialization.jsonObject(with: body) as? [String: Any]
        let action = requestBody?["action"] as? String
        let decisionID = requestBody?["approvalId"] as? String
        let url = request.url!
        DispatchQueue.main.async { [self] in
            if Self.offline {
                client?.urlProtocol(self, didFailWithError: URLError(.cannotConnectToHost))
                return
            }
            var answer: (Int, [String: Any]) = (200, Self.state)
            if let action {
                Self.actions.append(action)
                if action == "decide_approval" { Self.decisionIDs.append(decisionID ?? "") }
                if let custom = Self.onAction?(action) { answer = custom } else { answer.1 = Self.state }
            } else {
                Self.stateReads += 1
            }
            let response = HTTPURLResponse(url: url, statusCode: answer.0, httpVersion: nil, headerFields: nil)!
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: try! JSONSerialization.data(withJSONObject: answer.1))
            client?.urlProtocolDidFinishLoading(self)
        }
    }
    override func stopLoading() {}
}

private final class SentLink: PluginLink {
    var sent: [[String: Any]] = []
    func send(_ object: [String: Any]) { sent.append(object) }
    func all(_ kind: String) -> [[String: Any]] { sent.filter { $0["kind"] as? String == kind } }
    var view: [String: Any] { all("agent_terminal.view").last?["terminal"] as? [String: Any] ?? [:] }
}

@MainActor
final class GlassesTerminalTests: XCTestCase {
    private let link = SentLink()
    private var prompts: Prompts!
    private var glasses: GlassesTerminal!
    private var session: URLSession!

    override func setUp() async throws {
        TerminalMacStub.reset()
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [TerminalMacStub.self]
        session = URLSession(configuration: config)
        prompts = Prompts(link: link)
        let mac = MacTerminal(config: .init(url: "https://mini.example.ts.net/terminal", token: "synthetic"), session: session)
        glasses = GlassesTerminal(link: link, macTerminal: mac, prompts: prompts)
        glasses.busyPollSeconds = 0.05
        glasses.idlePollSeconds = 0.05
    }

    override func tearDown() async throws {
        glasses.retireFromMenu()
        session.invalidateAndCancel()
        TerminalMacStub.reset()
    }

    private func claude(loggedIn: Bool = true, signIn: String? = "logged_in") -> [String: Any] {
        var agent: [String: Any] = [
            "name": "claude", "provider": "claude", "title": "Claude", "installed": true, "loggedIn": loggedIn,
            "busy": false, "pendingApprovals": 0, "recentMessages": [["role": "assistant", "text": "Hello"]],
        ]
        agent["signIn"] = signIn
        return ["agents": [agent]]
    }

    private func eventually(_ what: String, _ done: () -> Bool) async throws {
        for _ in 0..<300 where !done() { try await Task.sleep(nanoseconds: 10_000_000) }
        XCTAssertTrue(done(), what)
    }

    private func openClaude() async throws {
        func pick(_ title: String) {
            glasses.handle(kind: "input", message: ["event": [
                "terminalPickerID": link.all("hud.list").last?["terminalPickerID"] as? String ?? "",
                "containerName": "capdata", "selectedName": title, "selectedIndex": 0, "requestId": "r1"]])
        }
        glasses.openPicker(requestId: "r1")
        try await eventually("agent list") {
            (link.all("hud.list").last?["items"] as? [String])?.first?.contains("Loading") == false
        }
        pick("AGENT TERMINAL")
        try await eventually("session list") {
            (link.all("hud.list").last?["title"] as? String)?.hasPrefix("AGENT TERMINAL · ") == true
        }
        pick(link.all("hud.list").last?["title"] as? String ?? "")
        try await eventually("terminal") { !link.view.isEmpty }
    }

    private func tap(_ action: String) {
        glasses.handle(kind: "terminal.action", message: ["kind": "terminal.action", "action": action,
            "laneKey": link.view["laneKey"] as? String ?? "",
            "openingSelectionId": link.view["openingSelectionId"] as? String ?? ""])
    }

    private func title() -> String? { link.view["terminalTitle"] as? String }
    private func reason() -> String { link.view["terminalReason"] as? String ?? "" }

    func testNamedSessionOpensDirectlyWithoutStartingANewTurn() async throws {
        var agent = try XCTUnwrap((claude()["agents"] as? [[String: Any]])?.first)
        agent["activeSessionTitle"] = "Review notifications"
        TerminalMacStub.state = ["agents": [agent]]
        glasses.openPicker(requestId: "r1")
        try await eventually("session comes before provider") {
            (link.all("hud.list").last?["items"] as? [String])?.first?.contains("Review notifications") == true
        }
        let rows = try XCTUnwrap(link.all("hud.list").last?["items"] as? [String])
        XCTAssertEqual(rows.count, 2)
        let picker = try XCTUnwrap(link.all("hud.list").last?["terminalPickerID"] as? String)
        func select(_ label: String, pickerID: String) {
            glasses.handle(kind: "input", message: ["event": ["containerName": "capdata",
                "terminalPickerID": pickerID, "selectedName": "AGENT TERMINAL", "selectedRow": label, "selectedIndex": 0, "requestId": "r1"]])
        }
        select("old row", pickerID: picker)
        select(rows[0], pickerID: "prior-render")
        await Task.yield()
        XCTAssertTrue(link.view.isEmpty)
        select(rows[0], pickerID: picker)
        try await eventually("open active session") { self.link.view["returnToSessionHome"] as? Bool == true }
        XCTAssertTrue(TerminalMacStub.actions.isEmpty)
        XCTAssertTrue(link.all("prompt.present").isEmpty)
    }

    func testNewSessionRejectsOtherLanesAndReplayedSelections() async throws {
        TerminalMacStub.state = claude()
        try await openClaude()
        let selection = try XCTUnwrap(link.view["openingSelectionId"] as? String)
        func create(_ lane: String, _ opening: String) {
            glasses.handle(kind: "input", message: ["event": [
                "containerName": "capability-lifecycle", "selectedName": "terminal-new-session",
                "requestId": "r1", "laneKey": lane, "openingSelectionId": opening]])
        }
        glasses.handle(kind: "terminal.action", message: ["action": "cancel_terminal",
            "laneKey": "codex", "openingSelectionId": selection])
        glasses.handle(kind: "terminal.action", message: ["action": "cancel_terminal",
            "laneKey": "claude", "openingSelectionId": "old"])
        create("codex", selection)
        create("claude", "retired")
        await Task.yield()
        XCTAssertTrue(TerminalMacStub.actions.isEmpty)
        create("claude", selection)
        create("claude", selection)
        try await eventually("one new session") { TerminalMacStub.actions == ["new_session"] }
        XCTAssertNotEqual(link.view["openingSelectionId"] as? String, selection)
        tap("cancel_terminal")
        try await eventually("cancel only the current selection") { TerminalMacStub.actions == ["new_session", "cancel_run"] }
    }

    func testOnlyTheDisplayedApprovalCanBeDecided() async throws {
        TerminalMacStub.state = claude()
        try await openClaude()
        var agent = try XCTUnwrap((claude()["agents"] as? [[String: Any]])?.first)
        agent["pendingApprovals"] = 2
        agent["pendingApprovalItems"] = [["id": "first", "summary": "Run check"], ["id": "second", "summary": "Other"]]
        TerminalMacStub.state = ["agents": [agent]]
        try await eventually("approval on lens") { self.link.view["approvalId"] as? String == "first" }
        let selection = try XCTUnwrap(link.view["openingSelectionId"] as? String)
        func decide(_ id: String, _ selected: String) {
            glasses.handle(kind: "terminal.action", message: ["action": "deny_terminal",
                "laneKey": "claude", "openingSelectionId": selected, "approvalId": id])
        }
        decide("old", selection)
        decide("first", "previous-visit")
        tap("approve_terminal")
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertTrue(TerminalMacStub.decisionIDs.isEmpty)
        decide("first", selection)
        try await eventually("exact request sent") { TerminalMacStub.decisionIDs == ["first"] }
    }

    func testAnUnreachableMacIsCheckedOnTapAndTheAgentComesBackByItself() async throws {
        TerminalMacStub.state = claude()
        try await openClaude()
        try await eventually("ready") { link.view["state"] as? String == "ready" }

        TerminalMacStub.offline = true
        try await eventually("offline") { title() == "CAN'T REACH YOUR MAC" }
        XCTAssertEqual(link.view["state"] as? String, "unavailable")

        // Neither tap may open the microphone while the Mac is away.
        for action in ["retry_terminal", "begin_terminal_input"] {
            let before = link.sent.count
            tap(action)
            try await eventually("checking is visible") {
                link.sent.dropFirst(before).contains {
                    ($0["terminal"] as? [String: Any])?["terminalTitle"] as? String == "CHECKING YOUR MAC"
                }
            }
            try await eventually("still offline") { title() == "CAN'T REACH YOUR MAC" }
        }
        XCTAssertTrue(link.all("prompt.present").isEmpty)

        TerminalMacStub.offline = false
        try await eventually("ready without another tap") { link.view["state"] as? String == "ready" }
        XCTAssertNil(title())
        tap("begin_terminal_input")
        try await eventually("the next tap opens the mic") { link.all("prompt.present").count == 1 }
    }

    func testASignedOutAgentSaysWhatToDoAndNeverOpensTheMic() async throws {
        TerminalMacStub.state = claude(loggedIn: false, signIn: "logged_out")
        try await openClaude()
        try await eventually("signed out") { title() == "SIGNED OUT" }
        XCTAssertEqual(reason(), "Sign in to Claude Code in JOAT Brain › Agents.")
        tap("begin_terminal_input")
        try await eventually("the Mac looks at the sign-in again") { TerminalMacStub.actions == ["refresh"] }
        XCTAssertTrue(link.all("prompt.present").isEmpty)

        TerminalMacStub.state = claude()
        try await eventually("ready") { link.view["state"] as? String == "ready" }

        var missing = claude(loggedIn: false, signIn: "missing")
        var agent = (missing["agents"] as! [[String: Any]])[0]
        agent["installed"] = false
        missing["agents"] = [agent]
        TerminalMacStub.state = missing
        try await eventually("not installed") { title() == "NOT INSTALLED" }
        XCTAssertEqual(reason(), "Install Claude Code on your Mac, then tap.")
    }

    func testAnUnreadSignInIsUsableFromNewAndOldMacs() throws {
        func decode(_ doc: [String: Any]) throws -> MacTerminal.AgentItem {
            try XCTUnwrap(JSONDecoder().decode(MacTerminal.StateSnapshot.self,
                                               from: JSONSerialization.data(withJSONObject: doc)).agents.first)
        }
        let new = try decode(claude(loggedIn: true, signIn: "unknown"))
        XCTAssertEqual(new.signIn, "unknown")
        XCTAssertTrue(new.loggedIn)

        // An older Mac sends no signIn, and an unread one as loggedIn=false.
        var old = claude(loggedIn: false, signIn: nil)
        func accounts(_ state: String) -> [[String: Any]] {
            [["provider": "claude", "activeProfileId": "default", "profiles": [["profileId": "default", "state": state]]]]
        }
        old["accounts"] = accounts("unknown")
        XCTAssertEqual(try decode(old).signIn, "unknown")
        XCTAssertTrue(try decode(old).loggedIn)
        old["accounts"] = accounts("logged_out")
        XCTAssertFalse(try decode(old).loggedIn)
    }

    func testAnActionErrorStaysUntilTheWearerActsAgain() async throws {
        TerminalMacStub.state = claude()
        TerminalMacStub.onAction = { $0 == "send_instruction" ? (500, ["error": "The CLI stopped."]) : nil }
        try await openClaude()
        try await eventually("ready") { link.view["state"] as? String == "ready" }
        tap("begin_terminal_input")
        try await eventually("mic") { prompts.active }
        prompts.heard("Run the tests")
        try await eventually("the error shows") { reason().contains("The CLI stopped.") }

        let reads = TerminalMacStub.stateReads
        try await eventually("routine refreshes") { TerminalMacStub.stateReads >= reads + 5 }
        XCTAssertTrue(reason().contains("The CLI stopped."), "A routine refresh must not clear the error")
        XCTAssertEqual(link.view["state"] as? String, "failed")

        tap("begin_terminal_input")
        try await eventually("mic again") { prompts.active }
        prompts.cancel("test over")
        try await eventually("cleared by the next action") { link.view["state"] as? String == "ready" }
    }

    func testAnEndedPromptSaysWhyUnlessTheWearerCancelled() async throws {
        TerminalMacStub.state = claude()
        try await openClaude()
        try await eventually("ready") { link.view["state"] as? String == "ready" }
        func end(_ kind: String, _ extra: [String: Any]) async throws {
            tap("begin_terminal_input")
            try await eventually("mic") { prompts.active }
            let id = link.all("prompt.present").last?["promptId"] as? String ?? ""
            prompts.handle(kind: kind, message: ["promptId": id].merging(extra) { $1 })
            XCTAssertFalse(prompts.active)
        }
        try await end("prompt.ack", ["success": false])
        try await eventually("refused mic") { reason() == "The mic did not open. Tap to try again." }
        try await end("prompt.cancel", [:])
        try await eventually("a cancel needs no error") { link.view["state"] as? String == "ready" && reason().isEmpty }

        var why: Prompts.Unanswered?
        func ask() { prompts.ask("?", ownerKind: "terminal", ownerId: "t", field: "instruction", seconds: 1) { _ in why = self.prompts.unanswered } }
        ask()
        try await eventually("silent timeout") { why == .nothingHeard }
        why = nil
        ask()
        prompts.hearing("Run the")
        try await eventually("unsent timeout") { why == .notSent }
    }
}
