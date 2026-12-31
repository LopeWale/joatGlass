import Foundation

/// Drives the 3-level Agent Terminal capability (`AGENT TERMINAL` ->
/// `AGENT TERMINAL · <LANE>` -> 5-container `agent_terminal.view`) directly
/// from `JOAT Brain` on the iPhone, relaying state and actions to `MacTerminal`
/// (`/terminal` over Tailscale) while keeping the Enterprise G2 display, speech
/// recognition (`Transcriber` + `Prompts`), and JOAT Assistant on this iPhone.
final class GlassesTerminal: BrainFeature {
    let name = "glasses terminal"
    let uplinkKinds: Set<String> = ["terminal.action", "input"]

    private enum Screen: Equatable {
        case closed
        case agentPicker(requestId: String?)
        case sessionPicker(laneKey: String, requestId: String?)
        case liveSession(laneKey: String, requestId: String, selectionId: String)
    }

    private enum SessionRowAction: Equatable {
        case active
        // Bind both pickers to the rendered conversation, even if the names
        // stay identical when another controller changes this lane.
        case switchSession(resumeKey: String?, expectedConversationID: String?)
    }

    private struct OptimisticTurn: Equatable {
        let laneKey: String
        let userText: String
        let baselineMessages: [MacTerminal.RecentMessage]
        let runningUntil: Date
        var sawBusy: Bool

        func isStillRunning(at now: Date, agent: MacTerminal.AgentItem?) -> Bool {
            if agent?.busy == true { return true }
            if sawBusy { return false }
            if let agent {
                let approvals = max(agent.pendingApprovals, agent.pendingApprovalItems.count)
                if approvals > 0 { return false }
                // /v1/state is a rolling six-message tail. A quick reply can
                // replace an old row without increasing the count or showing busy.
                if agent.recentMessages != baselineMessages,
                   let last = agent.recentMessages.last,
                   last.role.lowercased() != "user" {
                    return false
                }
            }
            return now < runningUntil
        }
    }

    private let link: PluginLink
    private let macTerminal: MacTerminal
    /// Optional runtime hook so tests overriding `AssistantRuntimeHooks.sharedMacTerminal`
    /// transparently drive the same `MacTerminal` instance.
    var overrideMacTerminal: (() -> MacTerminal?)?
    private let prompts: Prompts
    weak var menu: CapabilityMenu?

    var busyPollSeconds: TimeInterval = 0.7
    var idlePollSeconds: TimeInterval = 3.0

    private var screen: Screen = .closed
    private var visitRevision: Int = 0 {
        didSet {
            displayedConversationID = nil
            resumedVisit = false
            terminalVisitID = UUID().uuidString
            displayedRunID = nil
            runSelectionID = nil
        }
    }
    private var displayedConversationID: String?
    private var resumedVisit = false
    private var terminalVisitID = UUID().uuidString
    private var displayedRunID: String?
    private var runSelectionID: String?
    private func renderedSelection(_ selection: String) -> String {
        // A delayed hold from turn A must not stop turn B in the same conversation.
        if let runSelectionID { return runSelectionID }
        guard let id = displayedConversationID else { return String(selection.prefix(128)) }
        // Menu and tap events carry only the selection. Rotate it when a second
        // controller replaces a conversation under the same provider.
        return String(selection.prefix(63)) + "/" + String(id.prefix(64))
    }
    private enum PickerTarget: Equatable {
        case provider(String)
        case session(String, SessionRowAction)
    }
    private var pickerID = UUID().uuidString
    private var pickerTargets: [PickerTarget] = []
    private var returnToSessionHome = false
    private var sessionRows: [SessionRowAction] = []
    private var lastRenderedPickerItems: [String] = []
    private var lastRenderedPickerSelectable: Bool = false
    private var lastSessionPickerTitleUpper: String?
    private var lastEmittedPayloadJSON: String?
    private var optimisticTurn: OptimisticTurn?
    /// The last action's error, shown until the wearer acts again.
    private var lastInlineError: String?
    /// The visit whose tap is asking the Mac again right now.
    private var checkingRevision: Int?
    private var sessionTagByLane: [String: String] = [:]
    private var sessionNonceByLane: [String: Int] = [:]
    private var ownsActivePrompt = false
    private var pollTask: Task<Void, Never>?
    private var switchingRevision: Int?
    private var decidingRevision: Int?
    private var decidingApprovalID: String?

    @MainActor
    var activeTerminal: MacTerminal {
        overrideMacTerminal?() ?? macTerminal
    }

    var isOpen: Bool {
        screen != .closed
    }

    init(link: PluginLink, macTerminal: MacTerminal, prompts: Prompts, menu: CapabilityMenu? = nil) {
        self.link = link
        self.macTerminal = macTerminal
        self.prompts = prompts
        self.menu = menu
    }

    // MARK: - BrainFeature Lifecycle

    func pluginConnected() {
        retireInternal(notifyMenu: false)
    }

    /// Capture a live visit before the transport resets. Never replay a prompt,
    /// an approval, a pending mutation or a cached conversation on reconnect.
    @MainActor
    func prepareReconnect(canRestore: @escaping @MainActor () -> Bool = { true }) -> (@MainActor () -> Void)? {
        guard case .liveSession(let lane, _, _) = screen else { return nil }
        defer { retireInternal(notifyMenu: true) }
        let mac = activeTerminal
        guard !ownsActivePrompt, decidingRevision != visitRevision, switchingRevision != visitRevision,
              let config = mac.config, let id = displayedConversationID,
              let shown = mac.state.agents.first(where: { $0.id == lane }),
              shown.conversationID == id, shown.hasApprovalCount,
              shown.pendingApprovals == 0, shown.pendingApprovalItems.isEmpty else { return nil }
        let fromHome = returnToSessionHome
        var consumed = false
        return { [weak self] in
            guard let self, !consumed else { return }
            consumed = true
            guard self.screen == .closed, self.menu?.activeCapability == nil, canRestore() else { return }
            let revision = self.visitRevision
            Task { @MainActor [weak self] in
                guard let self, self.visitRevision == revision, self.activeTerminal === mac,
                      mac.config == config, canRestore(),
                      await mac.fetchState(quiet: true, transcriptLane: lane),
                      mac.config == config, self.activeTerminal === mac, self.visitRevision == revision,
                      self.screen == .closed, self.menu?.activeCapability == nil, canRestore(),
                      let current = mac.state.agents.first(where: { $0.id == lane }),
                      current.conversationID == id, current.hasApprovalCount,
                      current.pendingApprovals == 0, current.pendingApprovalItems.isEmpty else { return }
                let requestID = "reconnect-" + ConfirmGate.hex(8)
                self.visitRevision += 1
                self.returnToSessionHome = fromHome
                self.resumedVisit = true
                self.screen = .liveSession(laneKey: lane, requestId: requestID, selectionId: requestID)
                self.menu?.syncTerminalVisit(requestId: requestID)
                self.emitCurrentTerminalViewIfOpen(force: true)
                self.startPolling()
            }
        }
    }

    /// Called by `CapabilityMenu` when the wearer navigates away from Agent Terminal
    /// (e.g., Home, another capability row, or menu close).
    func retireFromMenu() {
        retireInternal(notifyMenu: false)
    }

    private func retireInternal(notifyMenu: Bool) {
        visitRevision += 1
        stopPolling()
        if ownsActivePrompt {
            ownsActivePrompt = false
            prompts.cancel("left Agent Terminal")
        }
        screen = .closed
        pickerTargets = []
        sessionRows = []
        lastRenderedPickerItems = []
        lastRenderedPickerSelectable = false
        lastSessionPickerTitleUpper = nil
        lastEmittedPayloadJSON = nil
        optimisticTurn = nil
        lastInlineError = nil
        if notifyMenu {
            menu?.leaveTerminalIfOpen()
        }
    }

    // MARK: - Level 1: Agent Picker (`AGENT TERMINAL`)

    func openPicker(requestId: String?) {
        stopPolling()
        if ownsActivePrompt {
            ownsActivePrompt = false
            prompts.cancel("opened Agent Terminal picker")
        }
        visitRevision += 1
        let rev = visitRevision
        screen = .agentPicker(requestId: requestId)
        sessionRows = []
        lastEmittedPayloadJSON = nil
        optimisticTurn = nil
        lastInlineError = nil
        menu?.syncTerminalVisit(requestId: requestId)

        let performInitialPaintAndSync: @MainActor () -> Void = { [weak self] in
            guard let self, self.visitRevision == rev else { return }
            let terminal = self.activeTerminal
            terminal.reloadConfig()
            guard terminal.configured else {
                self.pickerTargets = []
                self.sendHudList(
                    [
                        "title": "AGENT TERMINAL",
                        "items": [
                            "Mac Agent Terminal is not linked yet.",
                            "JOAT Brain → Agents → Pair Mac.",
                        ],
                        "hint": "2x tap: back",
                        "selectable": false,
                    ],
                    requestId: requestId
                )
                return
            }

            let hadCached = !terminal.state.agents.isEmpty
            if hadCached {
                self.paintAgentPicker(agents: terminal.state.agents, requestId: requestId)
            } else {
                self.pickerTargets = []
                self.lastRenderedPickerItems = ["Loading agents from your Mac…"]
                self.lastRenderedPickerSelectable = false
                self.sendHudList(
                    [
                        "title": "AGENT TERMINAL",
                        "items": ["Loading agents from your Mac…"],
                        "hint": "2x tap: back",
                        "selectable": false,
                    ],
                    requestId: requestId
                )
            }

            Task { @MainActor [weak self] in
                guard let self, self.visitRevision == rev else { return }
                await terminal.fetchState(quiet: hadCached)
                guard self.visitRevision == rev,
                      case .agentPicker(let curReq) = self.screen,
                      curReq == requestId else { return }

                if terminal.state.agents.isEmpty || terminal.connectionFailed {
                    self.pickerTargets = []
                    let offlineItems: [String]
                    if case .failed(let err) = terminal.connectionState {
                        offlineItems = [
                            "Can't reach your Mac over Tailscale.",
                            Self.compactText(err, maxChars: 60),
                        ]
                    } else {
                        offlineItems = [
                            "Add an agent in JOAT on your Mac.",
                            "Intelligence → Agent connections",
                        ]
                    }
                    self.lastRenderedPickerItems = offlineItems
                    self.lastRenderedPickerSelectable = false
                    self.sendHudList(
                        [
                            "title": "AGENT TERMINAL",
                            "items": offlineItems,
                            "hint": "2x tap: back",
                            "selectable": false,
                        ],
                        requestId: requestId
                    )
                } else {
                    let fresh = Self.buildAgentPickerModel(from: terminal.state.agents)
                    if !hadCached || fresh.rows != self.lastRenderedPickerItems || fresh.targets != self.pickerTargets || !self.lastRenderedPickerSelectable {
                        self.paintAgentPicker(agents: terminal.state.agents, requestId: requestId)
                    } else {
                        self.pickerTargets = fresh.targets
                    }
                }
            }
        }

        if Thread.isMainThread {
            MainActor.assumeIsolated { performInitialPaintAndSync() }
        } else {
            Task { @MainActor in performInitialPaintAndSync() }
        }
    }

    @MainActor
    private func paintAgentPicker(agents: [MacTerminal.AgentItem], requestId: String?) {
        let built = Self.buildAgentPickerModel(from: agents)
        pickerTargets = built.targets
        lastRenderedPickerItems = built.rows
        lastRenderedPickerSelectable = true
        sendHudList(
            [
                "title": "AGENT TERMINAL",
                "items": built.rows,
                "hint": "tap: open · 2x tap: back",
                "selectable": true,
                "terminalCard": Self.buildFleetTerminalCard(from: agents),
            ],
            requestId: requestId
        )
    }

    private static func buildAgentPickerModel(from agents: [MacTerminal.AgentItem]) -> (targets: [PickerTarget], rows: [String]) {
        var providers: [(PickerTarget, String)] = []
        var live: [(PickerTarget, String)] = []
        var create: [(PickerTarget, String)] = []
        var saved: [(PickerTarget, String)] = []
        for agent in agents.prefix(18) {
            let key = agent.id
            guard !key.isEmpty else { continue }
            let label = agent.displayTitle
            let pending = max(agent.pendingApprovals, agent.pendingApprovalItems.count) > 0
            providers.append((.provider(key), formatAgentPickerRow(agent)))
            if pending || agent.busy || agent.activeSessionTitle != nil || !agent.recentMessages.isEmpty {
                let status = pending ? "Review" : (agent.busy ? "Running" : "Open")
                let title = agent.activeSessionTitle ?? agent.recentMessages.last(where: { $0.role == "user" })?.text
                    ?? agent.recentMessages.last?.text ?? "Current session"
                live.append((.session(key, .active), "\(status) · \(label) · \(compactText(title, maxChars: 36))"))
            }
            guard !pending, !agent.busy, agent.installed, agent.loggedIn else { continue }
            let start = SessionRowAction.switchSession(resumeKey: nil, expectedConversationID: agent.conversationID)
            create.append((.session(key, start), "+ New session · \(label)"))
            if let recent = agent.sessions.first {
                let resume = SessionRowAction.switchSession(resumeKey: recent.key, expectedConversationID: agent.conversationID)
                saved.append((.session(key, resume), "Resume · \(label) · \(compactText(recent.label, maxChars: 36))"))
            }
        }
        // Preserve the full per-agent list, setup and older sessions under the wire cap.
        let choices = Array((live + create + saved).prefix(20 - providers.count)) + providers
        return (choices.map { $0.0 }, choices.map { $0.1 })
    }

    static func formatAgentPickerRow(_ agent: MacTerminal.AgentItem) -> String {
        let title = agent.displayTitle
        if !agent.installed || !agent.loggedIn {
            return "\(title) · setup needed"
        }
        let approvals = max(agent.pendingApprovals, agent.pendingApprovalItems.count)
        if approvals > 0 {
            return "\(title) · approval needed"
        }
        if agent.busy {
            if let summary = activeSummary(for: agent), !summary.isEmpty {
                return "\(title) · running · \(summary)"
            }
            return "\(title) · running"
        }
        return "\(title) · ready"
    }

    // MARK: - Voice Entry Points

    /// Voice opens:
    /// - `"open claude"` / `"open codex"` / `"open antigravity"` -> jumps straight
    ///   into that agent's Level-2 session picker (`AGENT TERMINAL · <LANE>`).
    /// - `"open terminal"` / `"open agent terminal"` -> opens Level-1 `AGENT TERMINAL`.
    func openByVoice(agentHint: String) {
        let requestId = "voice-" + ConfirmGate.hex(6)
        guard let targetProvider = Self.resolveAgentHint(agentHint) else {
            openPicker(requestId: requestId)
            return
        }

        stopPolling()
        if ownsActivePrompt {
            ownsActivePrompt = false
            prompts.cancel("opened Agent Terminal by voice")
        }
        visitRevision += 1
        let rev = visitRevision
        screen = .sessionPicker(laneKey: targetProvider, requestId: requestId)
        lastEmittedPayloadJSON = nil
        optimisticTurn = nil
        lastInlineError = nil
        menu?.syncTerminalVisit(requestId: requestId)

        let performInitialPaintAndSync: @MainActor () -> Void = { [weak self] in
            guard let self, self.visitRevision == rev else { return }
            let terminal = self.activeTerminal
            terminal.reloadConfig()
            guard terminal.configured else {
                self.screen = .agentPicker(requestId: requestId)
                self.sendHudList(
                    [
                        "title": "AGENT TERMINAL",
                        "items": [
                            "Mac Agent Terminal is not linked yet.",
                            "JOAT Brain → Agents → Pair Mac.",
                        ],
                        "hint": "2x tap: back",
                        "selectable": false,
                    ],
                    requestId: requestId
                )
                return
            }

            let hadCached = !terminal.state.agents.isEmpty
            if hadCached {
                let resolvedLane = Self.findAgent(matching: targetProvider, in: terminal.state.agents).map {
                    $0.name.isEmpty ? $0.provider : $0.name
                } ?? targetProvider
                self.screen = .sessionPicker(laneKey: resolvedLane, requestId: requestId)
                self.paintSessionPicker(laneKey: resolvedLane, agents: terminal.state.agents, requestId: requestId)
            } else {
                self.sessionRows = []
                self.lastRenderedPickerItems = ["Loading sessions from your Mac…"]
                self.lastRenderedPickerSelectable = false
                self.sendHudList(
                    [
                        "title": "AGENT TERMINAL · \(targetProvider.uppercased())",
                        "items": ["Loading sessions from your Mac…"],
                        "hint": "2x tap: back",
                        "selectable": false,
                    ],
                    requestId: requestId
                )
            }

            Task { @MainActor [weak self] in
                guard let self, self.visitRevision == rev else { return }
                await terminal.fetchState(quiet: hadCached)
                guard self.visitRevision == rev,
                      case .sessionPicker(_, let curReq) = self.screen,
                      curReq == requestId else { return }

                if terminal.state.agents.isEmpty || terminal.connectionFailed {
                    if case .failed(let err) = terminal.connectionState {
                        self.sendHudList(
                            [
                                "title": "AGENT TERMINAL · \(targetProvider.uppercased())",
                                "items": [
                                    "Can't reach your Mac over Tailscale.",
                                    Self.compactText(err, maxChars: 60),
                                ],
                                "hint": "2x tap: back",
                                "selectable": false,
                            ],
                            requestId: requestId
                        )
                    } else {
                        self.paintSessionPicker(laneKey: targetProvider, agents: [], requestId: requestId)
                    }
                    return
                }

                let resolvedLane = Self.findAgent(matching: targetProvider, in: terminal.state.agents).map {
                    $0.name.isEmpty ? $0.provider : $0.name
                } ?? targetProvider
                self.screen = .sessionPicker(laneKey: resolvedLane, requestId: requestId)
                self.pickerTargets = Self.buildAgentPickerModel(from: terminal.state.agents).targets
                let fresh = Self.buildSessionPickerModel(laneKey: resolvedLane, agents: terminal.state.agents)
                if !hadCached || fresh.rows != self.lastRenderedPickerItems || fresh.actions != self.sessionRows || !self.lastRenderedPickerSelectable {
                    self.paintSessionPicker(laneKey: resolvedLane, agents: terminal.state.agents, requestId: requestId)
                } else {
                    self.sessionRows = fresh.actions
                }
            }
        }

        if Thread.isMainThread {
            MainActor.assumeIsolated { performInitialPaintAndSync() }
        } else {
            Task { @MainActor in performInitialPaintAndSync() }
        }
    }

    /// Opens a live Level-3 5-container `agent_terminal.view` directly for a voice tool
    /// action (e.g., `PhoneToolBelt` `agent_terminal_action` with `open_on_glasses: true`).
    /// Emits the voice prelude (`AGENT TERMINAL`, `selectable: false`) so `CapabilityMenu.ts`
    /// binds `terminalOpening = { requestId, selectionId: requestId }`, followed immediately
    /// by `agent_terminal.view`.
    @MainActor
    func openSessionByVoice(provider: String) {
        stopPolling()
        if ownsActivePrompt {
            ownsActivePrompt = false
            prompts.cancel("opened live Agent Terminal session")
        }
        let requestId = "voice-" + ConfirmGate.hex(6)
        let terminal = activeTerminal
        let resolvedLane = Self.findAgent(matching: provider, in: terminal.state.agents).map {
            $0.name.isEmpty ? $0.provider : $0.name
        } ?? (Self.resolveAgentHint(provider) ?? provider)
        let displayTitle = Self.findAgent(matching: resolvedLane, in: terminal.state.agents)?.displayTitle
            ?? Self.defaultDisplayTitle(for: resolvedLane)

        visitRevision += 1
        returnToSessionHome = false
        screen = .liveSession(laneKey: resolvedLane, requestId: requestId, selectionId: requestId)
        lastEmittedPayloadJSON = nil
        optimisticTurn = nil
        lastInlineError = nil
        menu?.syncTerminalVisit(requestId: requestId)

        sendHudList(
            [
                "title": "AGENT TERMINAL",
                "items": ["Opening \(displayTitle)…"],
                "hint": CapabilityMenu.backHint,
                "selectable": false,
            ],
            requestId: requestId
        )
        emitTerminalView(laneKey: resolvedLane, requestId: requestId, selectionId: requestId, force: true)
        startPolling()
    }

    static func resolveAgentHint(_ raw: String) -> String? {
        let cleaned = raw
            .lowercased()
            .replacingOccurrences(of: "_", with: " ")
            .replacingOccurrences(of: "-", with: " ")
            .split(whereSeparator: { $0.isWhitespace })
            .joined(separator: " ")
        switch cleaned {
        case "claude", "claude code":
            return "claude"
        case "codex", "openai":
            return "codex"
        case "antigravity", "gemini":
            return "antigravity"
        default:
            return nil
        }
    }

    // MARK: - Level 2: Session Picker (`AGENT TERMINAL · <LANE_UPPER>`)

    @MainActor
    private func openSessionPickerFromAgentTap(laneKey: String, requestId: String?) {
        stopPolling()
        visitRevision += 1
        let rev = visitRevision
        screen = .sessionPicker(laneKey: laneKey, requestId: requestId)
        lastEmittedPayloadJSON = nil
        optimisticTurn = nil
        lastInlineError = nil

        let terminal = activeTerminal
        paintSessionPicker(laneKey: laneKey, agents: terminal.state.agents, requestId: requestId)

        Task { @MainActor [weak self] in
            guard let self, self.visitRevision == rev else { return }
            await terminal.fetchState(quiet: true)
            guard self.visitRevision == rev,
                  case .sessionPicker(let curLane, let curReq) = self.screen,
                  curLane == laneKey, curReq == requestId else { return }
            let fresh = Self.buildSessionPickerModel(laneKey: laneKey, agents: terminal.state.agents)
            if fresh.rows != self.lastRenderedPickerItems || fresh.actions != self.sessionRows {
                self.paintSessionPicker(laneKey: laneKey, agents: terminal.state.agents, requestId: requestId)
            } else {
                self.sessionRows = fresh.actions
            }
        }
    }

    @MainActor
    private func paintSessionPicker(laneKey: String, agents: [MacTerminal.AgentItem], requestId: String?, error: String? = nil) {
        let built = Self.buildSessionPickerModel(laneKey: laneKey, agents: agents)
        let agent = Self.findAgent(matching: laneKey, in: agents)
        sessionRows = built.actions
        lastRenderedPickerItems = built.rows
        lastRenderedPickerSelectable = true
        lastSessionPickerTitleUpper = "AGENT TERMINAL · \(built.laneUpper)"
        var card = Self.buildAgentTerminalCard(laneUpper: built.laneUpper, agent: agent)
        if let error {
            card["bright"] = "SESSION NOT OPENED\n\n" + Self.compactText(error, maxChars: 72)
            card["dim"] = "\n\n\n\n\nChoose a session or go back"
        }
        sendHudList(
            [
                "title": "AGENT TERMINAL · \(built.laneUpper)",
                "items": built.rows,
                "hint": "tap: open · 2x tap: agents",
                "selectable": true,
                "terminalCard": card,
            ],
            requestId: requestId
        )
    }

    private static func buildSessionPickerModel(
        laneKey: String,
        agents: [MacTerminal.AgentItem]
    ) -> (laneUpper: String, rows: [String], actions: [SessionRowAction]) {
        let agent = findAgent(matching: laneKey, in: agents)
        let canonicalLane = agent.map { $0.name.isEmpty ? $0.provider : $0.name } ?? laneKey
        let laneUpper = canonicalLane.uppercased()

        var rows: [String] = []
        var actions: [SessionRowAction] = []

        if let agent {
            let trimmedTitle = agent.activeSessionTitle?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            if !trimmedTitle.isEmpty {
                rows.append("Active · \(compactText(trimmedTitle, maxChars: 48))")
                actions.append(.active)
            } else if !agent.recentMessages.isEmpty || agent.busy || agent.pendingApprovals > 0 || !agent.pendingApprovalItems.isEmpty {
                let fallbackTitle = activeSummary(for: agent) ?? "Current session"
                rows.append("Active · \(fallbackTitle)")
                actions.append(.active)
            }
        }

        rows.append("+ New session")
        actions.append(.switchSession(resumeKey: nil, expectedConversationID: agent?.conversationID))

        if let agent {
            for session in agent.sessions.prefix(max(0, 18 - rows.count)) {
                let key = session.key.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !key.isEmpty else { continue }
                let label = session.label.trimmingCharacters(in: .whitespacesAndNewlines)
                rows.append(label.isEmpty ? key : label)
                actions.append(.switchSession(resumeKey: key, expectedConversationID: agent.conversationID))
            }
        }

        return (laneUpper, rows, actions)
    }

    // MARK: - Level 3: Live 5-Container Terminal (`agent_terminal.view`)

    @MainActor
    private func openLiveSessionFromPicker(
        laneKey: String,
        action: SessionRowAction,
        requestId: String,
        selectionId: String
    ) {
        stopPolling()
        if ownsActivePrompt {
            ownsActivePrompt = false
            prompts.cancel("opened terminal session")
        }
        visitRevision += 1
        let rev = visitRevision
        switch screen {
        case .agentPicker: returnToSessionHome = true
        case .liveSession: break // + New session in the menu retains the back destination.
        default: returnToSessionHome = false
        }
        switchingRevision = action == .active ? nil : rev
        screen = .liveSession(laneKey: laneKey, requestId: requestId, selectionId: selectionId)
        lastEmittedPayloadJSON = nil
        optimisticTurn = nil
        lastInlineError = nil

        Task { @MainActor [weak self] in
            guard let self, self.visitRevision == rev else { return }
            let terminal = self.activeTerminal
            let agent = Self.findAgent(matching: laneKey, in: terminal.state.agents)
            let targetName = agent.map { $0.name.isEmpty ? $0.provider : $0.name } ?? laneKey

            switch action {
            case .active:
                self.emitTerminalView(laneKey: targetName, requestId: requestId, selectionId: selectionId, force: true)
                await terminal.fetchState(quiet: true, transcriptLane: laneKey)
                guard self.visitRevision == rev,
                      case .liveSession(let curLane, let curReq, let curSel) = self.screen,
                      curLane == laneKey, curReq == requestId, curSel == selectionId else { return }
                self.emitTerminalView(laneKey: targetName, requestId: requestId, selectionId: selectionId, force: false)

            case .switchSession(let resumeKey, let expectedConversationID):
                // A lane is reused by successive sessions. While the Mac switches,
                // do not expose the previous conversation or authorize its actions.
                let status = resumeKey == nil ? "Starting new session…" : "Resuming session…"
                self.emitTerminalView(laneKey: laneKey, requestId: requestId,
                                      selectionId: selectionId, force: true, transientStatus: status)
                let ok: Bool
                if let agent, agent.id == laneKey, !agent.busy,
                   agent.conversationID == expectedConversationID,
                   agent.pendingApprovals == 0, agent.pendingApprovalItems.isEmpty,
                   agent.installed, agent.loggedIn, !terminal.connectionFailed {
                    if let resumeKey {
                        ok = await terminal.resumeSession(provider: laneKey, sessionKey: resumeKey,
                                                          expectedConversationID: expectedConversationID)
                    } else {
                        ok = await terminal.newSession(lane: laneKey, expectedConversationID: expectedConversationID)
                    }
                } else {
                    ok = false
                    self.lastInlineError = "Session unavailable. Go back and choose again."
                }
                guard self.visitRevision == rev else { return }
                self.switchingRevision = nil
                guard ok else {
                    // A failed resume must not turn a subsequent tap into dictation
                    // on the session that was open before the attempt.
                    self.lastInlineError = self.lastInlineError ?? terminal.actionError ?? "Could not open the requested session."
                    self.screen = .sessionPicker(laneKey: laneKey, requestId: requestId)
                    self.menu?.syncTerminalVisit(requestId: requestId)
                    self.paintSessionPicker(laneKey: laneKey, agents: terminal.state.agents,
                                            requestId: requestId, error: self.lastInlineError)
                    return
                }
                let keyLower = laneKey.lowercased()
                if let sessionKey = resumeKey {
                    self.sessionTagByLane[keyLower] = Self.sanitizeSessionTag(sessionKey)
                } else {
                    let nextNonce = (self.sessionNonceByLane[keyLower] ?? 0) + 1
                    self.sessionNonceByLane[keyLower] = nextNonce
                    self.sessionTagByLane[keyLower] = "new-\(nextNonce)"
                }
                self.emitTerminalView(laneKey: laneKey, requestId: requestId, selectionId: selectionId, force: true)
            }

            self.startPolling()
        }
    }

    @MainActor
    private func emitCurrentTerminalViewIfOpen(force: Bool) {
        guard case .liveSession(let laneKey, let reqId, let selId) = screen else { return }
        emitTerminalView(laneKey: laneKey, requestId: reqId, selectionId: selId, force: force)
    }

    @MainActor
    private func emitTerminalView(
        laneKey: String,
        requestId: String,
        selectionId: String,
        force: Bool,
        transientStatus: String? = nil
    ) {
        let terminal = activeTerminal
        terminal.visibleTranscriptLane = { [weak self, weak terminal] in
            guard let self, self.activeTerminal === terminal,
                  case .liveSession(let lane, _, _) = self.screen else { return nil }
            return lane
        }
        let agents = terminal.state.agents
        let agent = transientStatus == nil ? Self.findAgent(matching: laneKey, in: agents) : nil
        let laneName = agent.map { $0.name.isEmpty ? $0.provider : $0.name } ?? laneKey

        let conversationID = agent?.conversationID
        if let previous = displayedConversationID, previous != conversationID {
            optimisticTurn = nil
            if ownsActivePrompt {
                ownsActivePrompt = false
                prompts.cancel("terminal conversation changed")
                lastInlineError = "Session changed. Your instruction was not sent."
            }
        }
        let runID = agent?.busy == true ? agent?.runID : nil
        if displayedRunID != runID || displayedConversationID != conversationID {
            displayedRunID = runID
            runSelectionID = runID == nil ? nil : UUID().uuidString
        }
        displayedConversationID = conversationID
        // A poll can expose the next request before the earlier POST returns.
        if decidingRevision == visitRevision, agent?.pendingApprovalItems.first?.id != decidingApprovalID {
            decidingRevision = nil
            decidingApprovalID = nil
        }

        // Reconcile optimistic user turn once the Mac snapshot reflects completion or busy handover.
        let now = Date()
        if var opt = optimisticTurn, opt.laneKey == laneKey {
            if agent?.busy == true {
                opt.sawBusy = true
                optimisticTurn = opt
            }
            if !opt.isStillRunning(at: now, agent: agent) {
                optimisticTurn = nil
            }
        }

        let sessionTag = sessionTagByLane[laneName.lowercased()] ?? "session"
        let payload = Self.buildTerminalViewPayload(
            returnToSessionHome: returnToSessionHome, resumedVisit: resumedVisit, visitID: terminalVisitID,
            laneName: laneName,
            sessionTag: sessionTag,
            agent: agent,
            allAgents: agents,
            configured: terminal.configured,
            connectionState: terminal.connectionState,
            requestId: requestId,
            selectionId: renderedSelection(selectionId),
            optimisticTurn: (optimisticTurn?.laneKey == laneKey) ? optimisticTurn : nil,
            inlineError: lastInlineError,
            checking: checkingRevision == visitRevision,
            transientStatus: transientStatus,
            now: now
        )

        let canonicalJSON: String? = {
            guard let data = try? JSONSerialization.data(withJSONObject: payload, options: [.sortedKeys]) else {
                return nil
            }
            return String(data: data, encoding: .utf8)
        }()

        if !force, let canonicalJSON, canonicalJSON == lastEmittedPayloadJSON {
            return
        }
        lastEmittedPayloadJSON = canonicalJSON
        link.send(payload)
        let termObj = payload["terminal"] as? [String: Any]
        Log.add("tx agent_terminal.view \(termObj?["focus"] as? String ?? laneName) approvals=\(termObj?["approvals"] as? Int ?? 0)")
    }

    private static func buildTerminalViewPayload(
        returnToSessionHome: Bool, resumedVisit: Bool, visitID: String,
        laneName: String,
        sessionTag: String = "session",
        agent: MacTerminal.AgentItem?,
        allAgents: [MacTerminal.AgentItem],
        configured: Bool,
        connectionState: MacTerminal.ConnectionState,
        requestId: String,
        selectionId: String,
        optimisticTurn: OptimisticTurn?,
        inlineError: String?,
        checking: Bool = false,
        transientStatus: String? = nil,
        now: Date = Date()
    ) -> [String: Any] {
        // Preserve the cached transcript, but only publish actionable state
        // while the Mac is reachable. A later successful poll restores it.
        let offline: Bool
        if case .failed = connectionState { offline = true } else { offline = !configured }
        let approvalCount = offline ? 0 : (agent.map { max($0.pendingApprovals, $0.pendingApprovalItems.count) } ?? 0)
        let optRunning = optimisticTurn?.isStillRunning(at: now, agent: agent) == true
        let isBusy = (agent?.busy == true) || optRunning

        let blocker = unavailability(
            of: agent, laneName: laneName, configured: configured, connectionState: connectionState
        )
        let state: String
        if offline {
            state = "unavailable"
        } else if isBusy {
            state = "running"
        } else {
            state = blocker == nil ? "ready" : "unavailable"
        }
        // The error of the wearer's own action takes the status line of an idle agent.
        let failed = state == "ready" && approvalCount == 0 && inlineError?.isEmpty == false

        let focus = String("\(laneName) · \(state)".prefix(96))
        let lanes: [String]
        let lanesDetail: [[String: Any]]
        if allAgents.isEmpty {
            let label = offline ? "offline" : (isBusy ? "running" : "ready")
            lanes = [String("\(laneName): \(label)".prefix(48))]
            let canonicalKey = resolveAgentHint(laneName) ?? laneName.lowercased()
            lanesDetail = [[
                "key": String(canonicalKey.prefix(32)),
                "label": String(defaultDisplayTitle(for: laneName).prefix(32)),
                "state": label,
            ]]
        } else {
            lanes = Array(allAgents.prefix(3).map { item -> String in
                let itemName = item.name.isEmpty ? item.provider : item.name
                let itemBusy = item.busy || (itemName.caseInsensitiveCompare(laneName) == .orderedSame && isBusy)
                let label = offline ? "offline" : (itemBusy ? "running" : "ready")
                return String("\(itemName): \(label)".prefix(48))
            })
            lanesDetail = Array(allAgents.prefix(3).map { item -> [String: Any] in
                let itemName = item.name.isEmpty ? item.provider : item.name
                let canonicalKey = resolveAgentHint(itemName) ?? itemName.lowercased()
                let itemApprovals = max(item.pendingApprovals, item.pendingApprovalItems.count)
                let itemBusy = item.busy || (itemName.caseInsensitiveCompare(laneName) == .orderedSame && isBusy)
                let itemState: String
                if offline || !item.installed || !item.loggedIn {
                    itemState = "offline"
                } else if itemApprovals > 0 {
                    itemState = "approval"
                } else if itemBusy {
                    itemState = "running"
                } else {
                    itemState = "ready"
                }
                var entry: [String: Any] = [
                    "key": String(canonicalKey.prefix(32)),
                    "label": String(item.displayTitle.prefix(32)),
                    "state": itemState,
                ]
                if !offline && itemApprovals > 0 {
                    entry["approvals"] = itemApprovals
                }
                return entry
            })
        }

        var rawMessages = agent?.recentMessages ?? []
        if let opt = optimisticTurn {
            let alreadyPresent = rawMessages != opt.baselineMessages && rawMessages.contains {
                $0.role.lowercased() == "user"
                    && $0.text.trimmingCharacters(in: .whitespacesAndNewlines) == opt.userText
            }
            if !alreadyPresent {
                rawMessages.append(MacTerminal.RecentMessage(role: "user", text: opt.userText))
            }
        }
        let retainedMessages = Array(rawMessages.suffix(48))
        let truncated = agent?.historyTruncated == true || rawMessages.count > retainedMessages.count
            || retainedMessages.contains { $0.text.count > 4000 }
        var mappedMessages: [[String: String]] = retainedMessages.enumerated().map { idx, msg in
            [
                "id": "m-\(idx)",
                "role": wireRole(msg.role),
                "text": msg.text.count > 4000 ? "…" + String(msg.text.suffix(3999)) : msg.text,
            ]
        }

        if truncated {
            mappedMessages.insert(["id": "history-limit", "role": "status", "text": "Earlier output omitted"], at: 0)
        }
        var title: String?
        var reason = ""
        var activityLines: [String] = []

        if state == "unavailable" {
            title = checking ? "CHECKING YOUR MAC" : blocker?.title
        } else if failed {
            title = ""
        }
        if let inlineError, !inlineError.isEmpty {
            // The phone's own sentence is cut short on the glasses' status card.
            let cleanErr = inlineError == MacTerminal.unreachableMessage
                ? "Can't reach your Mac. Is JOAT open and Tailscale on?"
                : compactText(inlineError, maxChars: 160)
            reason = String(cleanErr.prefix(64))
            activityLines.append("[!] \(cleanErr)")
            if !failed && state != "unavailable" {
                // The status card shows the approval or the running step.
                mappedMessages.append(["id": "m-error", "role": "status", "text": cleanErr])
            }
        } else if state == "unavailable", let blocker {
            reason = checking ? "One moment…" : String(blocker.reason.prefix(64))
            activityLines.append(reason)
        } else if let agent {
            if !agent.statusDetail.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                activityLines.append(agent.statusDetail.trimmingCharacters(in: .whitespacesAndNewlines))
            } else {
                activityLines.append(isBusy ? "Working…" : "Ready")
            }
        } else {
            activityLines.append(isBusy ? "Working…" : "Ready")
        }

        if approvalCount > 0 {
            let firstApprovalSummary = firstApprovalSummaryText(for: agent)
            activityLines.append("[approval] \(firstApprovalSummary)")
            activityLines.append("[!] Approval needed: \(firstApprovalSummary)")
        }

        let activity = String(activityLines.joined(separator: "\n").prefix(1200))
        let toolCount = countToolSteps(messages: retainedMessages, statusDetail: agent?.statusDetail ?? "", isBusy: isBusy)

        var terminalDict: [String: Any] = [
            "openingRequestId": String(requestId.prefix(128)),
            "openingSelectionId": String(selectionId.prefix(128)),
            "returnToSessionHome": returnToSessionHome,
            "resumedVisit": resumedVisit,
            "visitId": visitID,
            "state": transientStatus != nil && !offline ? "running" : (failed ? "failed" : state),
            "focus": focus,
            "lanes": lanes,
            "lanesDetail": lanesDetail,
            "activity": offline ? activity : (transientStatus ?? activity),
            "terminalReason": String((offline ? reason : (transientStatus ?? reason)).prefix(64)),
            "approvals": approvalCount,
            "laneKey": laneName,
            "conversationId": agent?.conversationID ?? String("\(laneName)-\(sessionTag)".prefix(128)),
            "messages": mappedMessages,
            "historyTruncated": truncated,
            "inputRequired": false,
            "taskRecovery": false,
            "toolCount": toolCount,
            "supportsSessionMenu": true,
        ]
        if approvalCount > 0 {
            terminalDict["approvalId"] = agent?.pendingApprovalItems.first?.id ?? ""
            terminalDict["approvalSummary"] = firstApprovalSummaryText(for: agent)
        }
        if let title { terminalDict["terminalTitle"] = title }
        if let ws = workspaceBasename(from: agent?.cwd ?? "") {
            terminalDict["workspace"] = ws
        }

        return [
            "kind": "agent_terminal.view",
            "terminal": terminalDict,
        ]
    }

    /// Why this agent cannot take an instruction now and what to do about it,
    /// or nil when it can. Lines fit the glasses' two-line status card.
    private static func unavailability(
        of agent: MacTerminal.AgentItem?,
        laneName: String,
        configured: Bool,
        connectionState: MacTerminal.ConnectionState
    ) -> (title: String, reason: String)? {
        guard configured else {
            return ("MAC NOT PAIRED", "Pair your Mac in JOAT Brain › Agents.")
        }
        if case .failed(let error) = connectionState {
            switch error {
            case MacTerminal.unreachableMessage:
                return ("CAN'T REACH YOUR MAC", "Open JOAT on your Mac, check Tailscale, then tap.")
            case MacTerminal.refusedMessage:
                return ("PAIRING REFUSED", "Pair your Mac again in JOAT Brain › Agents.")
            default:
                return ("MAC PROBLEM", compactText(error, maxChars: 64))
            }
        }
        guard let agent else {
            return connectionState == .connected
                ? ("AGENT NOT FOUND", "Your Mac does not list \(defaultDisplayTitle(for: laneName)).")
                : ("CHECKING YOUR MAC", "One moment…")
        }
        if max(agent.pendingApprovals, agent.pendingApprovalItems.count) > 0 { return nil }
        if !agent.installed {
            return ("NOT INSTALLED", "Install \(agent.displayTitle) on your Mac, then tap.")
        }
        if !agent.loggedIn {
            return agent.provider.lowercased() == "antigravity"
                ? ("KEY NEEDED", "Add a Gemini key in JOAT Brain › Agents, then tap.")
                : ("SIGNED OUT", "Sign in to \(agent.displayTitle) in JOAT Brain › Agents.")
        }
        return nil
    }

    private static func wireRole(_ raw: String) -> String {
        switch raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "user":
            return "user"
        case "status", "tool", "system", "notice":
            return "status"
        default:
            return "assistant"
        }
    }

    private static func firstApprovalSummaryText(for agent: MacTerminal.AgentItem?) -> String {
        guard let item = agent?.pendingApprovalItems.first else {
            return "Tool execution requested"
        }
        let summary = item.summary.split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
        let kind = item.kind.trimmingCharacters(in: .whitespacesAndNewlines)
        if summary.isEmpty {
            return kind.isEmpty ? "Tool execution requested" : kind
        }
        if kind.isEmpty || summary.lowercased().hasPrefix(kind.lowercased() + ":") {
            return compactText(summary, maxChars: 180)
        }
        return compactText("\(kind): \(summary)", maxChars: 180)
    }

    // MARK: - Live Polling (Level 3 Only)

    @MainActor
    private func startPolling() {
        guard pollTask == nil else { return }
        let rev = visitRevision
        pollTask = Task { @MainActor [weak self] in
            // stopPolling already releases a cancelled task. Its eventual
            // wake-up must not discard a replacement task's handle.
            defer { if !Task.isCancelled, self?.visitRevision == rev { self?.pollTask = nil } }
            while !Task.isCancelled {
                guard let self, self.visitRevision == rev,
                      case .liveSession(let laneKey, let reqId, let selId) = self.screen else {
                    return
                }
                let terminal = self.activeTerminal
                let agent = Self.findAgent(matching: laneKey, in: terminal.state.agents)
                let isBusy = (agent?.busy == true) || (self.optimisticTurn?.isStillRunning(at: Date(), agent: agent) == true)
                let delaySeconds = max(0.05, isBusy ? self.busyPollSeconds : self.idlePollSeconds)
                try? await Task.sleep(nanoseconds: UInt64(delaySeconds * 1_000_000_000))
                guard !Task.isCancelled, self.visitRevision == rev,
                      case .liveSession(let curLane, let curReq, let curSel) = self.screen,
                      curLane == laneKey, curReq == reqId, curSel == selId else {
                    return
                }
                guard terminal.configured else { continue }
                await terminal.fetchState(quiet: true, transcriptLane: laneKey)
                guard !Task.isCancelled, self.visitRevision == rev,
                      case .liveSession(let afterLane, let afterReq, let afterSel) = self.screen,
                      afterLane == laneKey, afterReq == reqId, afterSel == selId else {
                    return
                }
                self.emitTerminalView(laneKey: laneKey, requestId: reqId, selectionId: selId, force: false)
            }
        }
    }

    private func stopPolling() {
        pollTask?.cancel()
        pollTask = nil
    }

    // MARK: - Uplinks (`input` & `terminal.action`)

    func handle(kind: String, message: [String: Any]) {
        switch kind {
        case "input":
            handleInput(message)
        case "terminal.action":
            handleTerminalAction(message)
        default:
            break
        }
    }

    private func handleInput(_ message: [String: Any]) {
        guard let event = message.object("event"),
              let container = event.string("containerName") else { return }
        let selected = event.string("selectedName")
        let requestId = event.string("requestId")

        switch container {
        case "capdata":
            guard let selected, let index = event.int("selectedIndex") else { return }
            let upper = selected.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
            guard upper == "AGENT TERMINAL" || upper.hasPrefix("AGENT TERMINAL · ") else { return }

            let shown = pickerID
            guard event.string("terminalPickerID") == shown else { return }
            if let visible = event.string("selectedRow") {
                guard lastRenderedPickerItems.indices.contains(index),
                      lastRenderedPickerItems[index].utf16Prefix(64) == visible else { return }
            }
            let revision = visitRevision
            switch screen {
            case .agentPicker(let curReq):
                guard upper == "AGENT TERMINAL", isMatchingRequest(requestId) else { return }
                guard pickerTargets.indices.contains(index) else {
                    Log.add("glasses terminal: agent row \(index) out of bounds (\(pickerTargets.count)); refreshing")
                    openPicker(requestId: curReq)
                    return
                }
                let target = pickerTargets[index]
                let selection = event.string("traceId") ?? ConfirmGate.hex(12)
                Task { @MainActor [weak self] in
                    guard let self, self.visitRevision == revision, self.pickerID == shown else { return }
                    switch target {
                    case .provider(let lane):
                        self.openSessionPickerFromAgentTap(laneKey: lane, requestId: curReq)
                    case .session(let lane, let action):
                        self.openLiveSessionFromPicker(laneKey: lane, action: action,
                            requestId: curReq ?? requestId ?? selection, selectionId: selection)
                    }
                }

            case .sessionPicker(let laneKey, let curReq):
                guard isMatchingRequest(requestId) else { return }
                guard upper != "AGENT TERMINAL" else { return }
                if upper.hasPrefix("AGENT TERMINAL · ") {
                    let matchesLane = upper == "AGENT TERMINAL · \(laneKey.uppercased())"
                        || upper == "AGENT TERMINAL · \(Self.defaultDisplayTitle(for: laneKey).uppercased())"
                        || (lastSessionPickerTitleUpper != nil && upper == lastSessionPickerTitleUpper)
                    if !matchesLane {
                        return
                    }
                }
                guard sessionRows.indices.contains(index) else {
                    Log.add("glasses terminal: session row \(index) out of bounds (\(sessionRows.count))")
                    return
                }
                let action = sessionRows[index]
                let resolvedReq = (curReq?.isEmpty == false ? curReq : nil)
                    ?? (requestId?.isEmpty == false ? requestId : nil)
                    ?? ("voice-" + ConfirmGate.hex(6))
                let traceId = event.string("traceId") ?? resolvedReq
                Task { @MainActor [weak self] in
                    guard let self, self.visitRevision == revision, self.pickerID == shown else { return }
                    self.openLiveSessionFromPicker(
                        laneKey: laneKey,
                        action: action,
                        requestId: resolvedReq,
                        selectionId: traceId
                    )
                }

            default:
                break
            }

        case "capability-lifecycle":
            guard let selected else { return }
            switch selected {
            case "terminal-home":
                guard isMatchingRequest(requestId) else { return }
                if let trace = event.string("traceId"),
                   case .liveSession(_, _, let selId) = screen,
                   trace != selId {
                    return
                }
                retireInternal(notifyMenu: true)

            case "terminal-agents":
                guard screen != .closed, isMatchingRequest(requestId) else { return }
                openPicker(requestId: requestId ?? currentRequestId)

            case "terminal-sessions":
                guard let laneKey = currentLaneKey, isMatchingRequest(requestId) else { return }
                let resolvedReq = requestId ?? currentRequestId
                stopPolling()
                if ownsActivePrompt {
                    ownsActivePrompt = false
                    prompts.cancel("returned to terminal sessions")
                }
                visitRevision += 1
                let rev = visitRevision
                screen = .sessionPicker(laneKey: laneKey, requestId: resolvedReq)
                lastEmittedPayloadJSON = nil
                optimisticTurn = nil
                lastInlineError = nil
                menu?.syncTerminalVisit(requestId: resolvedReq)
                Task { @MainActor [weak self] in
                    guard let self, self.visitRevision == rev else { return }
                    let terminal = self.activeTerminal
                    self.paintSessionPicker(laneKey: laneKey, agents: terminal.state.agents, requestId: resolvedReq)
                    await terminal.fetchState(quiet: true)
                    guard self.visitRevision == rev,
                          case .sessionPicker(let curLane, let curReq) = self.screen,
                          curLane == laneKey, curReq == resolvedReq else { return }
                    self.paintSessionPicker(laneKey: laneKey, agents: terminal.state.agents, requestId: resolvedReq)
                }

            case "terminal-switch-claude", "terminal-switch-codex", "terminal-switch-antigravity":
                guard case .liveSession(let laneKey, let curReq, let origin) = screen,
                      requestId == curReq, event.string("laneKey") == laneKey,
                      event.string("openingSelectionId") == renderedSelection(origin),
                      switchingRevision != visitRevision, decidingRevision != visitRevision else { return }
                let targetProvider = String(selected.dropFirst("terminal-switch-".count))
                let revision = visitRevision
                Task { @MainActor [weak self] in
                    guard let self, self.visitRevision == revision,
                          self.decidingRevision != revision,
                          event.string("openingSelectionId") == self.renderedSelection(origin) else { return }
                    guard let agent = Self.findAgent(matching: targetProvider, in: self.activeTerminal.state.agents) else {
                        // No unique lane for this provider. Let the wearer choose from the roster.
                        self.openPicker(requestId: curReq)
                        return
                    }
                    if self.ownsActivePrompt {
                        self.ownsActivePrompt = false
                        self.prompts.cancel("switched terminal agent")
                    }
                    self.openSessionPickerFromAgentTap(laneKey: agent.id, requestId: curReq)
                }

            case "terminal-new-session":
                guard case .liveSession(let laneKey, let curReq, let origin) = screen,
                      requestId == curReq, event.string("laneKey") == laneKey,
                      event.string("openingSelectionId") == renderedSelection(origin) else { return }
                guard switchingRevision != visitRevision, decidingRevision != visitRevision else { return }
                let revision = visitRevision
                Task { @MainActor [weak self] in
                    guard let self, self.visitRevision == revision, self.decidingRevision != revision,
                          event.string("openingSelectionId") == self.renderedSelection(origin) else { return }
                    self.openLiveSessionFromPicker(
                        laneKey: laneKey,
                        action: .switchSession(resumeKey: nil, expectedConversationID: self.displayedConversationID),
                        requestId: curReq, selectionId: ConfirmGate.hex(12))
                }

            default:
                if selected.hasPrefix("surface-"), !selected.hasPrefix("surface-context-menu") {
                    retireInternal(notifyMenu: false)
                }
            }

        case "menu":
            if selected == "closed" {
                retireInternal(notifyMenu: false)
            }

        default:
            break
        }
    }

    private func handleTerminalAction(_ message: [String: Any]) {
        guard case .liveSession(let laneKey, let reqId, let selId) = screen,
              switchingRevision != visitRevision, decidingRevision != visitRevision,
              let action = message.string("action"),
              message.string("openingSelectionId") == renderedSelection(selId),
              message.string("laneKey") == laneKey else { return }
        let shownConversation = displayedConversationID
        let shownRun = displayedRunID

        Task { @MainActor [weak self] in
            guard let self,
                  case .liveSession(let curLane, let curReq, let curSel) = self.screen,
                  curLane == laneKey, curReq == reqId, curSel == selId,
                  self.displayedConversationID == shownConversation, self.displayedRunID == shownRun,
                  self.switchingRevision != self.visitRevision,
                  self.decidingRevision != self.visitRevision else { return }

            let terminal = self.activeTerminal
            if terminal.connectionFailed && (action == "approve_terminal" || action == "deny_terminal") {
                self.emitCurrentTerminalViewIfOpen(force: true)
                return
            }
            let agent = Self.findAgent(matching: laneKey, in: terminal.state.agents)
            guard agent?.conversationID == shownConversation else {
                self.lastInlineError = "Session changed. Review the current session."
                self.emitCurrentTerminalViewIfOpen(force: true)
                return
            }
            let providerName = agent.map { $0.name.isEmpty ? $0.provider : $0.name } ?? laneKey
            let displayTitle = agent?.displayTitle ?? Self.defaultDisplayTitle(for: laneKey)

            switch action {
            case "begin_terminal_input":
                guard !self.ownsActivePrompt, self.optimisticTurn == nil else { return }
                self.lastInlineError = nil
                // The microphone only opens for an agent that can take the words.
                guard Self.unavailability(
                    of: agent, laneName: laneKey, configured: terminal.configured,
                    connectionState: terminal.connectionState
                ) == nil else {
                    await self.checkMac(laneKey: laneKey)
                    return
                }
                if let agent, agent.busy || max(agent.pendingApprovals, agent.pendingApprovalItems.count) > 0 {
                    self.emitCurrentTerminalViewIfOpen(force: true)
                    return
                }
                let promptVisit = self.visitRevision
                self.ownsActivePrompt = true
                self.prompts.ask(
                    "What should \(displayTitle) do?",
                    ownerKind: "terminal",
                    ownerId: "term-" + ConfirmGate.hex(8),
                    field: "instruction"
                ) { [weak self] said in
                    guard let self, self.ownsActivePrompt, self.visitRevision == promptVisit else { return }
                    self.ownsActivePrompt = false
                    let clean = said?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                    guard !clean.isEmpty else {
                        switch self.prompts.unanswered {
                        case .nothingHeard: self.lastInlineError = "Nothing heard. Tap to try again."
                        case .notSent: self.lastInlineError = "Not sent. Speak, then tap to send."
                        case .micRefused: self.lastInlineError = "The mic did not open. Tap to try again."
                        case .cancelled: break
                        }
                        // Always re-emit the live terminal view when dictation finishes empty so
                        // `EnterpriseGlassesLink`'s `terminalInlinePrompt.transcribing` clears cleanly.
                        Task { @MainActor [weak self] in
                            guard let self, self.visitRevision == promptVisit, !self.ownsActivePrompt else { return }
                            self.emitCurrentTerminalViewIfOpen(force: true)
                        }
                        return
                    }
                    Task { @MainActor [weak self] in
                        guard let self, self.visitRevision == promptVisit, !self.ownsActivePrompt,
                              case .liveSession(let activeLane, let activeReq, let activeSel) = self.screen,
                              activeLane == laneKey, activeReq == reqId, activeSel == selId else { return }
                        await self.submitSpokenInstruction(
                            clean,
                            laneKey: laneKey,
                            providerName: providerName,
                            requestId: reqId,
                            selectionId: selId,
                            expectedConversationID: shownConversation
                        )
                    }
                }

            case "approve_terminal", "deny_terminal":
                guard let id = message.string("approvalId"), !id.isEmpty,
                      message.string("laneKey") == providerName,
                      id == agent?.pendingApprovalItems.first?.id,
                      message.string("openingSelectionId") == self.renderedSelection(selId) else {
                    self.lastInlineError = "Request changed. Review the current request."
                    self.emitCurrentTerminalViewIfOpen(force: true)
                    return
                }
                self.lastInlineError = nil
                let decision = action == "approve_terminal" ? "approve" : "deny"
                let rev = self.visitRevision
                self.decidingRevision = rev
                self.decidingApprovalID = id
                let ok = await terminal.decideApproval(decision: decision, provider: providerName,
                                                       approvalID: id, expectedConversationID: shownConversation)
                guard self.visitRevision == rev, self.decidingRevision == rev, self.decidingApprovalID == id else { return }
                defer {
                    if self.decidingRevision == rev, self.decidingApprovalID == id {
                        self.decidingRevision = nil
                        self.decidingApprovalID = nil
                    }
                }
                guard self.displayedConversationID == shownConversation else { return }
                if !ok {
                    self.lastInlineError = terminal.actionError ?? "Approval could not be confirmed."
                    await terminal.fetchState(quiet: true, transcriptLane: laneKey)
                    guard self.visitRevision == rev else { return }
                }
                self.emitCurrentTerminalViewIfOpen(force: true)
                self.startPolling()

            case "cancel_terminal":
                self.lastInlineError = nil
                let ok = await terminal.cancelRun(provider: providerName, expectedConversationID: shownConversation,
                                                  expectedRunID: shownRun)
                guard case .liveSession(laneKey, reqId, selId) = self.screen,
                      self.displayedConversationID == shownConversation, self.displayedRunID == shownRun else { return }
                if ok { self.optimisticTurn = nil }
                if !ok { self.lastInlineError = terminal.actionError }
                self.emitCurrentTerminalViewIfOpen(force: false)
                self.startPolling()

            case "retry_terminal":
                await self.checkMac(laneKey: laneKey)

            default:
                break
            }
        }
    }

    /// The wearer's tap on an agent that is not ready: ask the Mac now, and
    /// have it look at the sign-in again when that is what blocks the agent.
    @MainActor
    private func checkMac(laneKey: String) async {
        let rev = visitRevision
        guard checkingRevision != rev else { return }
        checkingRevision = rev
        lastInlineError = nil
        stopPolling() // Its request would make this one's answer look stale.
        emitCurrentTerminalViewIfOpen(force: true)
        let terminal = activeTerminal
        await terminal.refresh()
        if visitRevision == rev, terminal.connectionState == .connected,
           let agent = Self.findAgent(matching: laneKey, in: terminal.state.agents),
           Self.unavailability(of: agent, laneName: laneKey, configured: true, connectionState: .connected) != nil {
            await terminal.refresh(sendRefreshAction: true)
        }
        if checkingRevision == rev { checkingRevision = nil }
        guard visitRevision == rev else { return }
        emitCurrentTerminalViewIfOpen(force: true)
        startPolling()
    }

    @MainActor
    private func submitSpokenInstruction(
        _ instruction: String,
        laneKey: String,
        providerName: String,
        requestId: String,
        selectionId: String,
        expectedConversationID: String?
    ) async {
        let terminal = activeTerminal
        guard let agent = Self.findAgent(matching: laneKey, in: terminal.state.agents),
              agent.conversationID == expectedConversationID, displayedConversationID == expectedConversationID,
              agent.id == providerName, !terminal.connectionFailed, !agent.busy,
              agent.pendingApprovals == 0, agent.pendingApprovalItems.isEmpty,
              agent.installed, agent.loggedIn else {
            lastInlineError = "Not sent. Check the current agent."
            emitCurrentTerminalViewIfOpen(force: true)
            return
        }
        lastInlineError = nil
        optimisticTurn = OptimisticTurn(
            laneKey: laneKey,
            userText: instruction,
            baselineMessages: agent.recentMessages,
            runningUntil: Date().addingTimeInterval(5.0),
            sawBusy: false
        )
        emitTerminalView(laneKey: laneKey, requestId: requestId, selectionId: selectionId, force: false)
        startPolling()

        let ok = await terminal.sendInstruction(provider: providerName, instruction: instruction,
                                                expectedConversationID: expectedConversationID)
        guard case .liveSession(let curLane, let curReq, let curSel) = screen,
              curLane == laneKey, curReq == requestId, curSel == selectionId,
              displayedConversationID == expectedConversationID else { return }

        if !ok {
            optimisticTurn = nil
            lastInlineError = terminal.actionError ?? "Could not send instruction to your Mac."
            emitTerminalView(laneKey: laneKey, requestId: requestId, selectionId: selectionId, force: false)
            return
        }

        // Keep the 5s optimistic running grace window active across `POST /v1/config` 200 OK so
        // the glasses HUD never snaps back to `ready` before `agent.busy` flips on `/v1/state`.
        emitTerminalView(laneKey: laneKey, requestId: requestId, selectionId: selectionId, force: false)
        startPolling()

        let rev = visitRevision
        Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 250_000_000)
            guard let self, self.visitRevision == rev,
                  case .liveSession(let afterLane, let afterReq, let afterSel) = self.screen,
                  afterLane == laneKey, afterReq == requestId, afterSel == selectionId,
                  terminal.configured else { return }
            await terminal.fetchState(quiet: true, transcriptLane: laneKey)
            guard self.visitRevision == rev,
                  case .liveSession(let postLane, let postReq, let postSel) = self.screen,
                  postLane == laneKey, postReq == requestId, postSel == selectionId else { return }
            self.emitTerminalView(laneKey: laneKey, requestId: requestId, selectionId: selectionId, force: false)
        }
    }

    // MARK: - Helpers

    private var currentRequestId: String? {
        switch screen {
        case .closed: return nil
        case .agentPicker(let r), .sessionPicker(_, let r): return r
        case .liveSession(_, let r, _): return r
        }
    }

    private var currentLaneKey: String? {
        switch screen {
        case .closed, .agentPicker: return nil
        case .sessionPicker(let lane, _), .liveSession(let lane, _, _): return lane
        }
    }

    private func isMatchingRequest(_ incoming: String?) -> Bool {
        let normIncoming = incoming?.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let inc = normIncoming, !inc.isEmpty else { return true }
        let normCurrent = currentRequestId?.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let cur = normCurrent, !cur.isEmpty else { return true }
        return inc == cur
    }

    private func sendHudList(_ list: [String: Any], requestId: String?) {
        // Identical labels can point to different Mac sessions on refresh.
        // Keep their opaque keys local and echo only the rendered list identity.
        var list = list
        pickerID = UUID().uuidString
        list["terminalPickerID"] = pickerID
        if let menu {
            menu.sendList(list, requestId: requestId)
            return
        }
        var wire = list
        wire["kind"] = "hud.list"
        let items = (list["items"] as? [String] ?? []).prefix(20).map { $0.utf16Prefix(64) }
        wire["items"] = Array(items)
        if let t = list["title"] as? String { wire["title"] = t.utf16Prefix(46) }
        if let h = list["hint"] as? String { wire["hint"] = h.utf16Prefix(96) }
        if let card = list["terminalCard"] as? [String: String],
           let mode = card["mode"], (mode == "fleet" || mode == "agent") {
            wire["terminalCard"] = [
                "mode": mode,
                "bright": (card["bright"] ?? " ").utf16Prefix(400),
                "dim": (card["dim"] ?? " ").utf16Prefix(400),
            ]
        }
        if wire["selectable"] == nil { wire["selectable"] = false }
        if let requestId { wire["requestId"] = String(requestId.prefix(128)) }
        link.send(wire)
    }

    static func workspaceBasename(from rawCwd: String) -> String? {
        var trimmed = rawCwd.trimmingCharacters(in: .whitespacesAndNewlines)
        while trimmed.count > 1 && trimmed.hasSuffix("/") {
            trimmed.removeLast()
        }
        guard !trimmed.isEmpty, trimmed != "/", trimmed != "~" else { return nil }
        let component = trimmed.split(separator: "/").last.map(String.init) ?? trimmed
        let cleaned = component.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleaned.isEmpty, cleaned != "~", cleaned != ".", cleaned != ".." else { return nil }
        return String(cleaned.prefix(32))
    }

    private static func buildFleetTerminalCard(from agents: [MacTerminal.AgentItem]) -> [String: String] {
        var working = 0
        var approvals = 0
        var ready = 0
        var firstWorkspace: String?
        for item in agents {
            if firstWorkspace == nil {
                firstWorkspace = workspaceBasename(from: item.cwd)
            }
            let appr = max(item.pendingApprovals, item.pendingApprovalItems.count)
            if !item.installed || !item.loggedIn {
                continue
            } else if appr > 0 {
                approvals += appr
            } else if item.busy {
                working += 1
            } else {
                ready += 1
            }
        }
        let headline: String
        if approvals > 0 {
            headline = "◆ \(approvals) Approval needed"
        } else if working > 0 {
            headline = "■ \(working) Working now"
        } else {
            headline = ready > 0 ? "● Ready" : "Set up agents on iPhone"
        }
        let wsLine = firstWorkspace.map { "[\($0)]" } ?? "Mac CLI fleet"
        return [
            "mode": "fleet",
            "bright": ["SESSIONS · \(agents.count) AGENTS", " ", headline, " ", " ", " "].joined(separator: "\n"),
            "dim": [
                " ",
                "● \(working) Working · ○ \(ready) Ready",
                " ",
                wsLine,
                " ",
                "» Tap right to open",
            ].joined(separator: "\n"),
        ]
    }

    private static func buildAgentTerminalCard(laneUpper: String, agent: MacTerminal.AgentItem?) -> [String: String] {
        let title = (agent?.displayTitle ?? laneUpper).uppercased()
        let appr = agent.map { max($0.pendingApprovals, $0.pendingApprovalItems.count) } ?? 0
        let badge: String
        if let agent, (!agent.installed || !agent.loggedIn) {
            badge = "○ SETUP NEEDED"
        } else if appr > 0 {
            badge = "◆ APPROVAL NEEDED"
        } else if agent?.busy == true {
            badge = "■ WORKING"
        } else {
            badge = "● READY"
        }
        let ws = workspaceBasename(from: agent?.cwd ?? "").map { "[\($0)]" } ?? "Mac workspace"
        let saved = agent?.sessions.count ?? 0
        let summary = agent.flatMap { activeSummary(for: $0) } ?? "Ready for new prompt"
        return [
            "mode": "agent",
            "bright": [title, " ", badge, " ", " ", " "].joined(separator: "\n"),
            "dim": [
                " ",
                ws,
                " ",
                "\(saved) saved session\(saved == 1 ? "" : "s")",
                summary,
                "» Tap session or + New",
            ].joined(separator: "\n"),
        ]
    }

    private static func sanitizeSessionTag(_ raw: String) -> String {
        let allowed = CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789._:-")
        let filtered = String(raw.unicodeScalars.filter { allowed.contains($0) })
        let trimmed = String(filtered.prefix(64))
        return trimmed.isEmpty ? "session" : trimmed
    }

    private static func countToolSteps(
        messages: [MacTerminal.RecentMessage],
        statusDetail: String,
        isBusy: Bool
    ) -> Int {
        var count = 0
        for msg in messages.reversed() {
            let role = msg.role.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            if role == "user" {
                break
            }
            if role == "tool" {
                count += 1
                continue
            }
            for rawLine in msg.text.split(separator: "\n", omittingEmptySubsequences: true) {
                let line = rawLine.trimmingCharacters(in: .whitespaces)
                if line.hasPrefix("⏺") || line.hasPrefix("[tool]") {
                    count += 1
                }
            }
        }
        if isBusy {
            let trimmedDetail = statusDetail.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmedDetail.hasPrefix("⏺") || trimmedDetail.hasPrefix("[tool]") {
                count = max(count, 1)
            }
        }
        return count
    }

    static func findAgent(matching key: String, in agents: [MacTerminal.AgentItem]) -> MacTerminal.AgentItem? {
        let lower = key.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !lower.isEmpty else { return nil }
        // Match the Mac endpoint's exact-lane precedence before provider aliases.
        if let exact = agents.first(where: { $0.id.lowercased() == lower }) { return exact }
        let aliases = agents.filter { $0.provider.lowercased() == lower || $0.displayTitle.lowercased() == lower }
        return aliases.count == 1 ? aliases.first : nil
    }

    static func defaultDisplayTitle(for key: String) -> String {
        switch key.lowercased() {
        case "claude", "claude code": return "Claude Code"
        case "codex": return "Codex"
        case "antigravity": return "Antigravity"
        default:
            return key.isEmpty ? "Agent" : key.prefix(1).uppercased() + key.dropFirst()
        }
    }

    private static func activeSummary(for agent: MacTerminal.AgentItem) -> String? {
        if let title = agent.activeSessionTitle?.trimmingCharacters(in: .whitespacesAndNewlines),
           !title.isEmpty {
            return compactText(title, maxChars: 34)
        }
        let detail = agent.statusDetail.trimmingCharacters(in: .whitespacesAndNewlines)
        if !detail.isEmpty, detail.lowercased() != "ready", detail.lowercased() != "idle" {
            return compactText(detail, maxChars: 34)
        }
        if let lastUser = agent.recentMessages.last(where: { $0.role.lowercased() == "user" }) {
            let text = compactText(lastUser.text, maxChars: 34)
            if !text.isEmpty { return text }
        }
        if let lastAny = agent.recentMessages.last {
            let text = compactText(lastAny.text, maxChars: 34)
            if !text.isEmpty { return text }
        }
        return nil
    }

    private static func compactText(_ raw: String, maxChars: Int) -> String {
        let oneLine = raw.split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
        guard oneLine.count > maxChars else { return oneLine }
        return String(oneLine.prefix(max(1, maxChars - 1))).trimmingCharacters(in: .whitespaces) + "…"
    }
}
