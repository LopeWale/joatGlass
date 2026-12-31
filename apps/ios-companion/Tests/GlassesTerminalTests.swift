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
    static var transcriptLanes: [String] = []
    static var decisionIDs: [String] = []
    static var expectedConversations: [String] = []
    static var expectedRuns: [String] = []
    static var holdNextAction = false
    static var releaseAction: (() -> Void)?

    static func reset() {
        offline = false
        state = [:]
        onAction = nil
        actions = []
        stateReads = 0
        transcriptLanes = []
        decisionIDs = []
        expectedConversations = []
        expectedRuns = []
        holdNextAction = false
        releaseAction = nil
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
        let conversationID = requestBody?["expectedConversationId"] as? String
        let runID = requestBody?["expectedRunId"] as? String
        let url = request.url!
        let lane = request.value(forHTTPHeaderField: "X-JOAT-Terminal-Lane")
        DispatchQueue.main.async { [self] in
            if Self.offline {
                client?.urlProtocol(self, didFailWithError: URLError(.cannotConnectToHost))
                return
            }
            if let lane { Self.transcriptLanes.append(lane) }
            var answer: (Int, [String: Any]) = (200, Self.state)
            if let action {
                Self.actions.append(action)
                if let conversationID { Self.expectedConversations.append(conversationID) }
                if let runID { Self.expectedRuns.append(runID) }
                if action == "decide_approval" { Self.decisionIDs.append(decisionID ?? "") }
                if let custom = Self.onAction?(action) { answer = custom } else { answer.1 = Self.state }
            } else {
                Self.stateReads += 1
            }
            let finish = { [self, answer] in
                let response = HTTPURLResponse(url: url, statusCode: answer.0, httpVersion: nil, headerFields: nil)!
                client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
                client?.urlProtocol(self, didLoad: try! JSONSerialization.data(withJSONObject: answer.1))
                client?.urlProtocolDidFinishLoading(self)
            }
            if action != nil && Self.holdNextAction {
                Self.holdNextAction = false
                Self.releaseAction = finish
            } else {
                finish()
            }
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
        func pick(_ title: String, index: Int = 0) {
            glasses.handle(kind: "input", message: ["event": [
                "terminalPickerID": link.all("hud.list").last?["terminalPickerID"] as? String ?? "",
                "containerName": "capdata", "selectedName": title, "selectedIndex": index, "requestId": "r1"]])
        }
        glasses.openPicker(requestId: "r1")
        try await eventually("agent list") {
            (link.all("hud.list").last?["items"] as? [String])?.first?.contains("Loading") == false
        }
        let rows = try XCTUnwrap(link.all("hud.list").last?["items"] as? [String])
        let provider = try XCTUnwrap(rows.firstIndex { $0.hasPrefix("Claude Code · ") })
        pick("AGENT TERMINAL", index: provider)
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

    func testActiveTranscriptRequestsOnlyItsLaneAndKeepsConclusion() async throws {
        var agent = try XCTUnwrap((claude()["agents"] as? [[String: Any]])?.first)
        agent["conversationId"] = "conversation"
        agent["historyTruncated"] = true
        agent["recentMessages"] = [["role": "assistant", "text": String(repeating: "x", count: 4200) + " conclusion"]]
        TerminalMacStub.state = ["agents": [agent]]
        try await openClaude()
        try await eventually("live transcript requested") { TerminalMacStub.transcriptLanes.contains("claude") }
        XCTAssertEqual(Set(TerminalMacStub.transcriptLanes), ["claude"])
        XCTAssertEqual(link.view["historyTruncated"] as? Bool, true)
        let rows = try XCTUnwrap(link.view["messages"] as? [[String: String]])
        XCTAssertEqual(rows.first?["text"], "Earlier output omitted")
        XCTAssertEqual(rows.last?["text"]?.count, 4000)
        XCTAssertTrue(rows.last?["text"]?.hasSuffix(" conclusion") == true)
        agent["recentMessages"] = [["role": "assistant", "text": "short"]]
        TerminalMacStub.state = ["agents": [agent]]
        try await eventually("Mac truncation flag survives even for short rows") {
            let latest = self.link.view["messages"] as? [[String: String]]
            return latest?.last?["text"] == "short" && latest?.first?["id"] == "history-limit"
        }
    }

    func testSharedRefreshRequestsVisibleTranscriptUntilExit() async throws {
        TerminalMacStub.state = claude()
        glasses.idlePollSeconds = 60
        try await openClaude()
        try await eventually("first expanded poll") { TerminalMacStub.transcriptLanes.contains("claude") }
        TerminalMacStub.transcriptLanes = []
        let mac = glasses.activeTerminal
        await mac.fetchState(quiet: true)
        await mac.refresh(sendRefreshAction: true)
        XCTAssertEqual(TerminalMacStub.transcriptLanes, ["claude", "claude"])
        glasses.retireFromMenu()
        await mac.fetchState(quiet: true)
        XCTAssertEqual(TerminalMacStub.transcriptLanes.count, 2)
    }

    func testReconnectRestoresFreshMatchingSessionAndRotatesSelection() async throws {
        var agent = try XCTUnwrap((claude()["agents"] as? [[String: Any]])?.first)
        agent["conversationId"] = "same"
        TerminalMacStub.state = ["agents": [agent]]
        try await openClaude()
        let before = try XCTUnwrap(link.view["openingSelectionId"] as? String)
        let restore = try XCTUnwrap(glasses.prepareReconnect())
        glasses.pluginConnected()
        agent["recentMessages"] = [["role": "assistant", "text": "new result while disconnected"]]
        TerminalMacStub.state = ["agents": [agent]]
        restore()
        try await eventually("fresh transcript resumed") {
            let rows = self.link.view["messages"] as? [[String: String]]
            return self.glasses.isOpen && rows?.last?["text"] == "new result while disconnected"
        }
        XCTAssertNotEqual(link.view["openingSelectionId"] as? String, before)
        XCTAssertEqual(link.view["resumedVisit"] as? Bool, true)
        XCTAssertTrue(TerminalMacStub.actions.isEmpty)
        glasses.retireFromMenu()
        restore()
        await Task.yield()
        XCTAssertFalse(glasses.isOpen)
    }

    func testReconnectRejectsSessionChangedOnMac() async throws {
        var agent = try XCTUnwrap((claude()["agents"] as? [[String: Any]])?.first)
        agent["conversationId"] = "old"
        TerminalMacStub.state = ["agents": [agent]]
        try await openClaude()
        let restore = try XCTUnwrap(glasses.prepareReconnect())
        glasses.pluginConnected()
        let reads = TerminalMacStub.stateReads
        agent["conversationId"] = "replacement"
        TerminalMacStub.state = ["agents": [agent]]
        restore()
        try await eventually("new Mac snapshot") {
            self.glasses.activeTerminal.state.agents.first?.conversationID == "replacement"
        }
        XCTAssertGreaterThan(TerminalMacStub.stateReads, reads)
        XCTAssertFalse(glasses.isOpen)
        XCTAssertTrue(TerminalMacStub.actions.isEmpty)
    }

    func testReconnectNeverRestoresAnApproval() async throws {
        var agent = try XCTUnwrap((claude()["agents"] as? [[String: Any]])?.first)
        agent["conversationId"] = "old"
        agent["pendingApprovals"] = 1
        agent["pendingApprovalItems"] = [["id": "approval-A", "kind": "tool", "summary": "review first"]]
        TerminalMacStub.state = ["agents": [agent]]
        try await openClaude()
        XCTAssertNil(glasses.prepareReconnect())
        XCTAssertFalse(glasses.isOpen)
        XCTAssertTrue(TerminalMacStub.actions.isEmpty)
    }

    func testNamedSessionOpensDirectlyWithoutStartingANewTurn() async throws {
        var agent = try XCTUnwrap((claude()["agents"] as? [[String: Any]])?.first)
        agent["activeSessionTitle"] = "Review notifications"
        TerminalMacStub.state = ["agents": [agent]]
        glasses.openPicker(requestId: "r1")
        try await eventually("session comes before provider") {
            (link.all("hud.list").last?["items"] as? [String])?.first?.contains("Review notifications") == true
        }
        let rows = try XCTUnwrap(link.all("hud.list").last?["items"] as? [String])
        XCTAssertEqual(rows.count, 3)
        XCTAssertEqual(rows[1], "+ New session · Claude Code")
        XCTAssertEqual(rows[2], "Claude Code · ready")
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

    func testMenuSwitchRequiresCurrentVisitAndOffersSessionsBeforeDictation() async throws {
        var first = try XCTUnwrap((claude()["agents"] as? [[String: Any]])?.first)
        first["conversationId"] = "original"
        var second = first
        second["name"] = "codex"
        second["provider"] = "codex"
        second["title"] = "Codex"
        second["conversationId"] = "other"
        second["activeSessionTitle"] = "Build review"
        TerminalMacStub.state = ["agents": [first, second]]
        try await openClaude()
        tap("begin_terminal_input")
        try await eventually("first session listening") { prompts.active }
        let origin = try XCTUnwrap(link.view["openingSelectionId"] as? String)
        func switchToCodex(lane: String, opening: String) {
            glasses.handle(kind: "input", message: ["event": [
                "containerName": "capability-lifecycle", "selectedName": "terminal-switch-codex",
                "requestId": "r1", "laneKey": lane, "openingSelectionId": opening]])
        }
        switchToCodex(lane: "codex", opening: origin)
        switchToCodex(lane: "claude", opening: "old-visit")
        await Task.yield()
        XCTAssertTrue(prompts.active)
        switchToCodex(lane: "claude", opening: origin)
        try await eventually("switch shows session picker") {
            link.all("hud.list").last?["title"] as? String == "AGENT TERMINAL · CODEX"
        }
        XCTAssertFalse(prompts.active)
        XCTAssertFalse(prompts.heard("Old instruction"))
        let picker = try XCTUnwrap(link.all("hud.list").last)
        XCTAssertEqual(picker["items"] as? [String], ["Active · Build review", "+ New session"])
        XCTAssertEqual(link.view["laneKey"] as? String, "claude", "No live Codex view until a session is selected")
        glasses.handle(kind: "input", message: ["event": [
            "terminalPickerID": try XCTUnwrap(picker["terminalPickerID"] as? String),
            "containerName": "capdata", "selectedName": "AGENT TERMINAL · CODEX",
            "requestId": "r1", "selectedIndex": 0]])
        try await eventually("selected Codex session") { link.view["laneKey"] as? String == "codex" }
        XCTAssertTrue(TerminalMacStub.actions.isEmpty)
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
        try await eventually("one confirmed new session") {
            TerminalMacStub.actions == ["new_session"] && link.view["state"] as? String == "ready"
                && link.view["openingSelectionId"] as? String != selection
        }
        XCTAssertNotEqual(link.view["openingSelectionId"] as? String, selection)
        tap("cancel_terminal")
        await Task.yield()
        XCTAssertEqual(TerminalMacStub.actions, ["new_session"], "No run is active on the new session")
    }

    func testHoldTargetsOnlyTheDisplayedRunWithinOneConversation() async throws {
        var agent = try XCTUnwrap((claude()["agents"] as? [[String: Any]])?.first)
        agent["conversationId"] = "shared"
        agent["busy"] = true
        agent["runId"] = "A"
        TerminalMacStub.state = ["agents": [agent]]
        try await openClaude()
        let first = try XCTUnwrap(link.view["openingSelectionId"] as? String)
        let visit = try XCTUnwrap(link.view["visitId"] as? String)
        agent["runId"] = "B"
        TerminalMacStub.state = ["agents": [agent]]
        try await eventually("the next turn has a new input identity") {
            self.link.view["openingSelectionId"] as? String != first
        }
        XCTAssertEqual(link.view["visitId"] as? String, visit)
        glasses.handle(kind: "terminal.action", message: ["action": "cancel_terminal",
            "laneKey": "claude", "openingSelectionId": first])
        await Task.yield()
        XCTAssertTrue(TerminalMacStub.actions.isEmpty)
        tap("cancel_terminal")
        try await eventually("only run B is stopped") { TerminalMacStub.actions == ["cancel_run"] }
        XCTAssertEqual(TerminalMacStub.expectedRuns, ["B"])
        XCTAssertEqual(TerminalMacStub.expectedConversations, ["shared"])
    }

    func testBusyLegacyMacWithoutRunIdentityCannotReceiveAnUnsafeStop() async throws {
        var agent = try XCTUnwrap((claude()["agents"] as? [[String: Any]])?.first)
        agent["conversationId"] = "shared"
        agent["busy"] = true
        TerminalMacStub.state = ["agents": [agent]]
        try await openClaude()
        tap("cancel_terminal")
        try await eventually("legacy Mac notice") { reason().contains("No confirmed run") }
        XCTAssertTrue(TerminalMacStub.actions.isEmpty)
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

    func testResumeFailureCannotExposeOrDictateIntoPreviousSession() async throws {
        var agent = try XCTUnwrap((claude()["agents"] as? [[String: Any]])?.first)
        agent["sessions"] = [["key": "mac-opaque-key", "label": "Previous project"]]
        agent["conversationId"] = "before-resume"
        TerminalMacStub.state = ["agents": [agent]]
        TerminalMacStub.onAction = { _ in (409, ["error": "This session closed."]) }
        glasses.openPicker(requestId: "r1")
        try await eventually("recent session in home list") {
            (link.all("hud.list").last?["items"] as? [String])?.contains(where: { $0.contains("Previous project") }) == true
        }
        let list = try XCTUnwrap(link.all("hud.list").last)
        let rows = try XCTUnwrap(list["items"] as? [String])
        let index = try XCTUnwrap(rows.firstIndex { $0.contains("Previous project") })
        let picker = try XCTUnwrap(list["terminalPickerID"] as? String)
        glasses.handle(kind: "input", message: ["event": [
            "containerName": "capdata", "selectedName": "AGENT TERMINAL",
            "terminalPickerID": picker, "selectedIndex": index,
            "selectedRow": rows[index], "requestId": "r1"]])
        try await eventually("Mac conflict shown in picker") {
            (link.all("hud.list").last?["terminalCard"] as? [String: String])?["bright"]?.contains("This session closed.") == true
        }
        XCTAssertEqual(link.view["approvals"] as? Int, 0)
        XCTAssertEqual((link.view["messages"] as? [[String: String]])?.count, 0)
        tap("begin_terminal_input")
        tap("cancel_terminal")
        await Task.yield()
        XCTAssertFalse(prompts.active)
        XCTAssertEqual(TerminalMacStub.actions, ["resume_session"])
        XCTAssertEqual(TerminalMacStub.expectedConversations, ["before-resume"])
    }

    func testChangedLaneCannotBeReplacedByStalePickerWithIdenticalLabels() async throws {
        var agent = try XCTUnwrap((claude()["agents"] as? [[String: Any]])?.first)
        agent["conversationId"] = "rendered"
        TerminalMacStub.state = ["agents": [agent]]
        glasses.openPicker(requestId: "r1")
        try await eventually("new session shortcut") {
            (link.all("hud.list").last?["items"] as? [String])?.contains("+ New session · Claude Code") == true
        }
        let list = try XCTUnwrap(link.all("hud.list").last)
        let rows = try XCTUnwrap(list["items"] as? [String])
        let index = try XCTUnwrap(rows.firstIndex(of: "+ New session · Claude Code"))
        let picker = try XCTUnwrap(list["terminalPickerID"] as? String)
        agent["conversationId"] = "replacement"
        TerminalMacStub.state = ["agents": [agent]]
        await glasses.activeTerminal.fetchState(quiet: true)
        glasses.handle(kind: "input", message: ["event": [
            "containerName": "capdata", "selectedName": "AGENT TERMINAL",
            "terminalPickerID": picker, "selectedIndex": index, "selectedRow": rows[index], "requestId": "r1"]])
        try await eventually("session change refused") {
            (link.all("hud.list").last?["terminalCard"] as? [String: String])?["bright"]?.contains("SESSION NOT OPENED") == true
        }
        XCTAssertTrue(TerminalMacStub.actions.isEmpty)
    }

    func testSessionSwitchRequiresConfirmedReplacementAndFreshState() async throws {
        let terminal = glasses.activeTerminal
        var agent = try XCTUnwrap((claude()["agents"] as? [[String: Any]])?.first)
        agent["conversationId"] = "before"
        TerminalMacStub.state = ["agents": [agent]]
        await terminal.fetchState()
        let unchanged = await terminal.newSession(lane: "claude", expectedConversationID: "before")
        XCTAssertFalse(unchanged)
        TerminalMacStub.onAction = { _ in (200, ["ok": true]) }
        TerminalMacStub.state = [:]
        let missing = await terminal.newSession(lane: "claude", expectedConversationID: "before")
        XCTAssertFalse(missing)
        agent["conversationId"] = "after"
        TerminalMacStub.state = ["agents": [agent]]
        let opened = await terminal.newSession(lane: "claude", expectedConversationID: "before")
        XCTAssertTrue(opened)
        XCTAssertEqual(terminal.state.agents.first?.conversationID, "after")
        XCTAssertEqual(TerminalMacStub.expectedConversations, ["before", "before", "before"])
    }

    func testDelayedPostCannotRevertNewerSessionOrItsReceipt() async throws {
        let terminal = glasses.activeTerminal
        var agent = try XCTUnwrap((claude()["agents"] as? [[String: Any]])?.first)
        agent["conversationId"] = "old"
        TerminalMacStub.state = ["agents": [agent], "notice": "old receipt"]
        TerminalMacStub.holdNextAction = true
        let late = Task { await terminal.setModel(provider: "claude", model: "fixture") }
        try await eventually("first action response held") { TerminalMacStub.releaseAction != nil }
        agent["conversationId"] = "new"
        TerminalMacStub.state = ["agents": [agent], "notice": "new receipt"]
        let opened = await terminal.newSession(lane: "claude", expectedConversationID: "old")
        TerminalMacStub.releaseAction?()
        let stale = await late.value
        XCTAssertTrue(opened)
        XCTAssertFalse(stale)
        XCTAssertEqual(terminal.state.agents.first?.conversationID, "new")
        XCTAssertEqual(terminal.notice, "new receipt")
        XCTAssertFalse(terminal.isPerformingAction)
    }

    func testHeldGlassesDecisionExcludesVoiceAndOtherVisitsUntilFailureAllowsRetry() async throws {
        var agent = try XCTUnwrap((claude()["agents"] as? [[String: Any]])?.first)
        agent["conversationId"] = "first-session"
        agent["pendingApprovals"] = 1
        agent["pendingApprovalItems"] = [["approval_id": "one"]]
        TerminalMacStub.state = ["agents": [agent]]
        TerminalMacStub.onAction = { _ in (500, ["error": "Retry this decision."]) }
        try await openClaude()
        let terminal = glasses.activeTerminal
        let selection = try XCTUnwrap(link.view["openingSelectionId"] as? String)
        TerminalMacStub.holdNextAction = true
        func decide(_ action: String) {
            glasses.handle(kind: "terminal.action", message: ["action": action, "laneKey": "claude",
                "openingSelectionId": selection, "approvalId": "one"])
        }
        decide("approve_terminal")
        try await eventually("first decision held") { TerminalMacStub.releaseAction != nil }
        decide("approve_terminal")
        decide("deny_terminal")
        let repeated = await terminal.decideApproval(decision: "approve", provider: "claude", approvalID: "one")
        let voice = await terminal.decideApproval(decision: "deny", provider: "claude", expectedConversationID: "first-session")
        XCTAssertFalse(repeated)
        XCTAssertFalse(voice)
        XCTAssertTrue(terminal.actionError?.contains("already in progress") == true)
        XCTAssertTrue(terminal.isPerformingAction)
        TerminalMacStub.releaseAction?()
        try await eventually("server rejected first decision") { !terminal.isPerformingAction }
        XCTAssertEqual(TerminalMacStub.decisionIDs, ["one"])
        TerminalMacStub.onAction = nil
        TerminalMacStub.state = claude()
        let retried = await terminal.decideApproval(decision: "deny", provider: "claude", approvalID: "one")
        XCTAssertTrue(retried)
        XCTAssertEqual(TerminalMacStub.decisionIDs, ["one", "one"])
    }

    func testStaleSuccessfulDecisionCannotReplayButReplacementCanBeAnswered() async throws {
        var agent = try XCTUnwrap((claude()["agents"] as? [[String: Any]])?.first)
        agent["pendingApprovals"] = 1
        agent["pendingApprovalItems"] = [["id": "old"]]
        TerminalMacStub.state = ["agents": [agent]]
        let terminal = glasses.activeTerminal
        await terminal.fetchState()
        let stale = await terminal.decideApproval(decision: "approve", provider: "claude", approvalID: "old")
        XCTAssertFalse(stale)
        XCTAssertTrue(terminal.actionError?.contains("still pending") == true)
        await terminal.fetchState()
        let repeated = await terminal.decideApproval(decision: "deny", provider: "claude")
        XCTAssertFalse(repeated)
        XCTAssertEqual(TerminalMacStub.decisionIDs, ["old"])
        agent["pendingApprovalItems"] = [["id": "new"]]
        TerminalMacStub.state = ["agents": [agent]]
        await terminal.fetchState()
        TerminalMacStub.state = claude()
        let replacement = await terminal.decideApproval(decision: "approve", provider: "claude", approvalID: "new")
        XCTAssertTrue(replacement)
        XCTAssertEqual(TerminalMacStub.decisionIDs, ["old", "new"])
    }

    func testPendingCountOrIncompleteQueueCannotReenableSubmittedDecision() async throws {
        var lane = try XCTUnwrap((claude()["agents"] as? [[String: Any]])?.first)
        lane["pendingApprovals"] = 1
        lane["pendingApprovalItems"] = [["id": "old"]]
        TerminalMacStub.state = ["agents": [lane]]
        let terminal = glasses.activeTerminal
        await terminal.fetchState()
        let stale = await terminal.decideApproval(decision: "approve", provider: "claude")
        XCTAssertFalse(stale)
        var incomplete = lane
        incomplete.removeValue(forKey: "pendingApprovalItems")
        var missingCount = incomplete
        missingCount.removeValue(forKey: "pendingApprovals")
        var partial = lane
        partial["pendingApprovals"] = 2
        partial["pendingApprovalItems"] = [["id": "other"]]
        for agents in [[incomplete], [missingCount], [partial], []] {
            TerminalMacStub.state = ["agents": agents]
            await terminal.fetchState()
            TerminalMacStub.state = ["agents": [lane]]
            await terminal.fetchState()
            let repeated = await terminal.decideApproval(decision: "deny", provider: "claude")
            XCTAssertFalse(repeated)
            XCTAssertEqual(TerminalMacStub.decisionIDs, ["old"])
        }
    }

    func testSupersededDecisionAcknowledgesWithoutRollingBackOrReplaying() async throws {
        var lane = try XCTUnwrap((claude()["agents"] as? [[String: Any]])?.first)
        lane["pendingApprovals"] = 1
        lane["pendingApprovalItems"] = [["id": "old"]]
        TerminalMacStub.state = ["agents": [lane]]
        let terminal = glasses.activeTerminal
        await terminal.fetchState()
        TerminalMacStub.state = claude()
        TerminalMacStub.state["notice"] = "Earlier decision recorded"
        TerminalMacStub.holdNextAction = true
        let held = Task { await terminal.decideApproval(decision: "approve", provider: "claude") }
        try await eventually("decision response held") { TerminalMacStub.releaseAction != nil }
        TerminalMacStub.state = ["agents": [lane], "notice": "Newer action"]
        let changed = await terminal.setModel(provider: "claude", model: "fixture")
        XCTAssertTrue(changed)
        TerminalMacStub.releaseAction?()
        let confirmed = await held.value
        XCTAssertTrue(confirmed)
        XCTAssertEqual(terminal.notice, "Newer action")
        XCTAssertNil(terminal.actionError)
        XCTAssertEqual(terminal.state.agents.first?.pendingApprovalItems.first?.id, "old")
        let repeated = await terminal.decideApproval(decision: "deny", provider: "claude")
        XCTAssertFalse(repeated)
        XCTAssertEqual(TerminalMacStub.decisionIDs, ["old"])
        lane["pendingApprovalItems"] = [["id": "next"]]
        TerminalMacStub.state = ["agents": [lane]]
        await terminal.fetchState()
        TerminalMacStub.state = claude()
        let replacement = await terminal.decideApproval(decision: "deny", provider: "claude")
        XCTAssertTrue(replacement)
        XCTAssertEqual(TerminalMacStub.decisionIDs, ["old", "next"])
    }

    func testDecisionConflictAndDoubleTapDoNotDecideAnotherRequest() async throws {
        var agent = try XCTUnwrap((claude()["agents"] as? [[String: Any]])?.first)
        agent["pendingApprovals"] = 1
        agent["pendingApprovalItems"] = [["id": "one", "summary": "Build app"]]
        agent["conversationId"] = "first-session"
        TerminalMacStub.state = ["agents": [agent]]
        let settled = claude()
        TerminalMacStub.onAction = { _ in
            TerminalMacStub.state = settled
            return (409, ["error": "Another controller answered first."])
        }
        try await openClaude()
        let selection = try XCTUnwrap(link.view["openingSelectionId"] as? String)
        for action in ["approve_terminal", "deny_terminal"] {
            glasses.handle(kind: "terminal.action", message: ["action": action, "laneKey": "claude",
                "openingSelectionId": selection, "approvalId": "one"])
        }
        try await eventually("409 shown, no successful receipt") {
            reason().contains("Another controller") && link.view["state"] as? String == "failed"
        }
        XCTAssertEqual(TerminalMacStub.decisionIDs, ["one"])
        XCTAssertEqual(TerminalMacStub.expectedConversations, ["first-session"])
        XCTAssertNil(link.view["approvalId"])
    }

    func testVoiceActionsIgnoreDefaultSeatAndRequireOneEligibleLane() async throws {
        var first = try XCTUnwrap((claude()["agents"] as? [[String: Any]])?.first)
        first["busy"] = true
        first["pendingApprovals"] = 0
        first["pendingApprovalItems"] = []
        var second = first
        second["name"] = "reviewer"
        second["busy"] = false
        second["pendingApprovals"] = 1
        TerminalMacStub.state = ["agents": [second, first]]
        let terminal = glasses.activeTerminal
        await terminal.fetchState()
        let lanes = terminal.state.agents
        XCTAssertEqual(PhoneToolBelt.terminalActionTarget(nil, agents: lanes, approval: true)?.id, "reviewer")
        XCTAssertEqual(PhoneToolBelt.terminalActionTarget(nil, agents: lanes, approval: false)?.id, "claude")
        XCTAssertNil(PhoneToolBelt.terminalActionTarget(nil, agents: lanes + lanes, approval: false))
        XCTAssertNil(PhoneToolBelt.terminalActionTarget(nil, agents: lanes + lanes, approval: true))
    }

    func testExactLaneWinsOverEarlierProviderAlias() async throws {
        var named = try XCTUnwrap((claude()["agents"] as? [[String: Any]])?.first)
        named["pendingApprovals"] = 1
        named["pendingApprovalItems"] = [["id": "named"]]
        var other = named
        other["name"] = "reviewer"
        other["pendingApprovalItems"] = [["id": "other"]]
        TerminalMacStub.state = ["agents": [other, named]]
        let terminal = glasses.activeTerminal
        await terminal.fetchState()
        XCTAssertEqual(GlassesTerminal.findAgent(matching: "claude", in: terminal.state.agents)?.id, "claude")
        named["pendingApprovals"] = 0
        named["pendingApprovalItems"] = [[String: String]]()
        TerminalMacStub.state = ["agents": [other, named]]
        let ok = await terminal.decideApproval(decision: "deny", provider: "claude", approvalID: "named")
        XCTAssertTrue(ok)
        XCTAssertEqual(TerminalMacStub.decisionIDs, ["named"])
    }

    func testConversationReplacementCancelsDictationAndRetiresPreviousGestures() async throws {
        var agent = try XCTUnwrap((claude()["agents"] as? [[String: Any]])?.first)
        agent["conversationId"] = "previous"
        TerminalMacStub.state = ["agents": [agent]]
        try await openClaude()
        let selection = try XCTUnwrap(link.view["openingSelectionId"] as? String)
        tap("begin_terminal_input")
        try await eventually("microphone opened") { prompts.active }
        agent["conversationId"] = "replacement"
        TerminalMacStub.state = ["agents": [agent]]
        try await eventually("replacement cleared active prompt") {
            link.view["conversationId"] as? String == "replacement" && !prompts.active
        }
        XCTAssertFalse(prompts.heard("Do not send"))
        XCTAssertNotEqual(link.view["openingSelectionId"] as? String, selection)
        glasses.handle(kind: "terminal.action", message: ["action": "cancel_terminal",
            "laneKey": "claude", "openingSelectionId": selection])
        tap("begin_terminal_input")
        try await eventually("fresh prompt") { prompts.active }
        prompts.heard("Check project")
        try await eventually("only the new instruction was sent") { !TerminalMacStub.actions.isEmpty }
        XCTAssertEqual(TerminalMacStub.actions, ["send_instruction"])
        XCTAssertEqual(TerminalMacStub.expectedConversations, ["replacement"])
    }

    func testQuickVoiceReplyAtFullMacTailCompletesWithoutBusyPoll() async throws {
        var agent = try XCTUnwrap((claude()["agents"] as? [[String: Any]])?.first)
        let tail = (0..<6).map { ["role": "assistant", "text": "Old row \($0)"] }
        agent["recentMessages"] = tail
        TerminalMacStub.state = ["agents": [agent]]
        try await openClaude()
        TerminalMacStub.onAction = { _ in
            agent["recentMessages"] = Array(tail.dropFirst(2)) + [
                ["role": "user", "text": "Check project"], ["role": "assistant", "text": "Complete"]
            ]
            TerminalMacStub.state = ["agents": [agent]]
            return (200, TerminalMacStub.state)
        }
        tap("begin_terminal_input")
        tap("begin_terminal_input")
        try await eventually("voice prompt") { prompts.active }
        prompts.heard("Check project")
        try await eventually("reply replaces old rows and clears working state") {
            (link.view["messages"] as? [[String: String]])?.last?["text"] == "Complete"
                && link.view["state"] as? String == "ready"
        }
        XCTAssertEqual(link.all("prompt.present").count, 1)
        XCTAssertEqual(TerminalMacStub.actions, ["send_instruction"])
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
