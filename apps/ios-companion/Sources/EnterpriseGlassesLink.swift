import Foundation
import AVFoundation

// MARK: - Enterprise Direct BLE -> Brain Adapter

@MainActor
final class EnterpriseGlassesLink: PluginLink {
    let session: EnterpriseG2SessionManager
    let presenter: GlassWorkspacePresenter

    var onUplink: ((String, [String: Any], String) -> Void)?
    var onAudio: (([Int16]) -> Void)?
    var onPluginConnected: (() -> Void)?

    var isConnected: Bool { session.isReady }

    // Active surface tracking
    private enum SurfaceMode {
        case home
        case liveVoiceAndNotes
        case list(title: String, selectable: Bool, contextLabel: String?, controlStartIndex: Int?)
        case prompt(id: String, question: String, ownerKind: String, ownerId: String)
        case navigation
        case agentTerminal
        case detailCard
    }

    private var surfaceMode: SurfaceMode = .home
    private var homePanels: [String: [String: Any]] = [:]
    private var homeTabOrder = ["notifications", "planner", "news", "pomodoro", "quicknotes"]
    private var activeHomeTabIndex = 0
    private var homeNotificationsCount = 0
    private var homeNotificationCards: [[String: Any]] = []
    private var ambientTemp = ""
    private var ambientCond = ""
    private var ambientUnread = 0
    private var activeReaderTitle = ""
    private var terminalApprovals = 0
    private var navViewKind = ""
    private var navOptions: [String] = []
    private var navChoiceIds: [String] = []

    // Live stream / cue / tool pod state
    private var activeToolTitle: String?
    private var activeToolStep: String?
    private var cueBannerText: String?
    private var lastVoiceText = "Tap or say 'JOAT' to ask anything."
    private var lastVoiceStatus = "JOAT · Ready"
    private var lastVoiceHint = "tap: menu · hold: talk"
    private var lastQuickNotesMode = false

    // Prompt Stage 1 state
    private var activePrompt: (id: String, question: String, binding: String, gen: String, ownerKind: String, ownerId: String)?
    private var activePromptPartial = ""

    // Confirm Stage 2 modal state
    private var activeConfirm: (actionId: String, challengeId: String, payloadDigest: String, previewDigest: String, diagnosticKind: String?, canRetry: Bool)?

    // List state
    private var activeListItems: [String] = []
    private var activeListRequestId: String?
    private var activeListSelection = 0
    private var activeListPreview: String?

    // Navigation state
    private var navViewTitle = "Navigation"
    private var navViewSecondary = "Preparing route…"
    private var navViewHint = "menu: mode / end"
    private var navSessionId: String?
    private var navRequestId: String?
    private var navGeneration: Int = 0
    private var navRouteId: String?
    private var navRouteRevision: Int = 0
    private var navGeometry: [NavPoint] = []
    private var navSteps: [(alongM: Double, instruction: String, maneuver: String)] = []
    private var navTotalM: Double = 0
    private var navEtaMin: Double = 1
    private var navMode: String = "walking"
    private var navLastStateSeq = 0
    private var navLastStepIdx = 0
    private var navLastMapCenter: NavPoint?
    private var navLatestBMP4: Data?
    private var navMapTask: Task<Void, Never>?

    // Agent Terminal state
    private var terminalFocus = "Agent Terminal"
    private var terminalLaneKey = "claude"
    private var terminalSessionTag = "session"
    private var terminalRoster = "Agents"
    private var terminalPod = "Ready"
    private var terminalStreamDim = ""
    private var terminalStreamBright = ""
    private var terminalFooter = "tap: action · menu: switch agent"

    // Custom GlassContainer state
    private var customDetailActions: [GlassContainerAction] = []
    var onExecuteContainerAction: ((GlassContainerAction) -> Void)?

    // Audio input source state
    private var warmZeroFrameSkipped = false
    private var activeMicSource = "glasses"
    private var phoneMicEngine: AVAudioEngine?

    // Native G2 Menu IDs
    private enum MenuID {
        static let homeMessages = 101
        static let homeMail = 102
        static let homeTasks = 103
        static let homeNavigation = 104
        static let homeTerminal = 105
        static let homeQuickNotes = 106
        static let homePomodoro = 107

        static let qnSave = 201
        static let qnCuesGroup = 202
        static let qnCuesOn = 2021
        static let qnCuesOff = 2022
        static let qnMicGroup = 203
        static let qnMicGlasses = 2031
        static let qnMicPhone = 2032
        static let qnReminders = 204
        static let qnDiscard = 205

        static let navModeGroup = 301
        static let navModeWalk = 3011
        static let navModeCycle = 3012
        static let navModeDrive = 3013
        static let navReroute = 302
        static let navEnd = 303

        static let termAgentGroup = 401
        static let termAgentClaude = 4011
        static let termAgentCodex = 4012
        static let termAgentAntigravity = 4013
        static let termNewSession = 402
        static let termVoicePrompt = 403
        static let termBack = 404

        static let modalConfirm = 501
        static let modalRetry = 502
        static let modalCancel = 503

        static let customActionBase = 600
    }

    init(session: EnterpriseG2SessionManager) {
        self.session = session
        self.presenter = GlassWorkspacePresenter(scheduler: session.scheduler)

        self.session.onPairReady = { [weak self] _ in
            guard let self else { return }
            self.presenter.reset()
            self.warmZeroFrameSkipped = false
            self.surfaceMode = .home
            self.renderHome(force: true)
            self.onPluginConnected?()
            self.emitUplink("hello", ["handoff": false])
            let micMode = JOATSettings.currentMicModeRaw()
            if micMode == "glasses" {
                self.setMicOpen(true, source: "glasses")
            }
        }
        self.session.onPairDisconnected = { [weak self] in
            self?.stopPhoneMic()
            self?.presenter.reset()
        }
        self.session.onAudioPCM = { [weak self] pcm, _, _ in
            self?.ingestGlassesAudio(pcm)
        }
        self.session.onHubEvent = { [weak self] event in
            self?.handleHubEvent(event)
        }
        self.session.onBusinessEvent = { [weak self] biz in
            self?.handleBusinessEvent(biz)
        }
    }

    // MARK: - Tool Lifecycle & Structured Container Integration

    func handleToolLifecycle(_ event: ToolLifecycleEvent) {
        guard isConnected else { return }
        switch event {
        case .started(_, let title):
            activeToolTitle = title
            activeToolStep = "Running on iPhone…"
            if case .liveVoiceAndNotes = surfaceMode {
                renderLiveVoiceAndNotes()
            }
        case .progress(_, let step):
            activeToolStep = step
            if case .liveVoiceAndNotes = surfaceMode {
                renderLiveVoiceAndNotes()
            }
        case .finished(_, let outcome):
            activeToolTitle = nil
            activeToolStep = nil
            if let spec = outcome.glassContainer {
                presentCustomGlassContainer(spec)
            } else if case .liveVoiceAndNotes = surfaceMode {
                renderLiveVoiceAndNotes()
            }
        }
    }

    func presentCustomGlassContainer(_ spec: GlassContainerSpec) {
        switch spec.kind {
        case .detailCard(let title, let subtitle, let body, let actions):
            surfaceMode = .detailCard
            customDetailActions = actions
            let menu = buildCustomActionsMenu(actions)
            presenter.present(GlassTemplates.detailCard(
                title: title,
                subtitle: subtitle,
                body: body,
                hint: actions.isEmpty ? "2x tap: home" : "menu: actions · 2x tap: home",
                menuItems: menu
            ))
        case .listPicker(let title, let preview, let items, let actions):
            surfaceMode = .list(title: title, selectable: true, contextLabel: nil, controlStartIndex: nil)
            activeListItems = items
            activeListPreview = preview
            activeListSelection = 0
            customDetailActions = actions
            presenter.present(GlassTemplates.listOrSplitInspector(
                title: title,
                previewCard: preview,
                items: items,
                hint: "scroll: pick · tap: select · 2x tap: back",
                selectable: true,
                menuItems: buildCustomActionsMenu(actions)
            ))
        }
    }

    // MARK: - PluginLink Downlinks From Brain

    func send(_ object: [String: Any]) {
        guard let kind = object["kind"] as? String else { return }

        switch kind {
        case "policy.set":
            if let micMode = object["micMode"] as? String {
                if micMode == "glasses" && isConnected {
                    setMicOpen(true, source: "glasses")
                } else if micMode == "on_demand" {
                    setMicOpen(false, source: activeMicSource)
                }
            }

        case "audio.control":
            let open = (object["open"] as? Bool) ?? false
            let src = (object["source"] as? String) ?? activeMicSource
            setMicOpen(open, source: src)

        case "hud.panel":
            if let tab = object["tab"] as? String {
                homePanels[tab] = object
            }
            let activate = (object["activate"] as? Bool) ?? false
            if activate, let tab = object["tab"] as? String,
               let idx = homeTabOrder.firstIndex(of: tab) {
                activeHomeTabIndex = idx
                if tab == "news" || tab == "pomodoro" {
                    presentHomePanelList(tab: tab)
                    return
                }
                surfaceMode = .home
            }
            if case .home = surfaceMode {
                renderHome(force: false)
            }

        case "hud.rebuild":
            surfaceMode = .home
            renderHome(force: true)

        case "hud.notifications":
            let cards = object["cards"] as? [[String: Any]]
                ?? object["notifications"] as? [[String: Any]]
                ?? []
            homeNotificationCards = cards
            homeNotificationsCount = cards.count
            if case .home = surfaceMode {
                renderHome(force: false)
            }

        case "hud.ambient":
            ambientTemp = (object["temp"] as? String) ?? ""
            ambientCond = (object["cond"] as? String) ?? ""
            if let unread = Self.intValue(object["unread"]) {
                ambientUnread = unread
            }
            if case .home = surfaceMode {
                renderHome(force: false)
            }

        case "hud.list":
            let title = (object["title"] as? String) ?? "JOAT"
            let items = object["items"] as? [String] ?? []
            let body = (object["body"] as? String) ?? ""
            let hint = (object["hint"] as? String) ?? "2x tap: back"
            let selectable = (object["selectable"] as? Bool) ?? !items.isEmpty
            let contextLabel = object["contextLabel"] as? String
            let controlStart = Self.intValue(object["controlStartIndex"])
            let reqId = object["requestId"] as? String

            if title == "QUICKNOTES · NEW NOTE" {
                lastQuickNotesMode = true
                lastVoiceStatus = "QuickNotes · New Note"
                lastVoiceText = body.isEmpty ? (items.isEmpty ? "Tap to record · Hold to talk" : items.joined(separator: "\n")) : body
                lastVoiceHint = (object["hint"] as? String) ?? "tap: record · hold: talk · menu: options"
                activeListRequestId = reqId
                surfaceMode = .liveVoiceAndNotes
                renderLiveVoiceAndNotes()
                return
            }

            if items.isEmpty && !body.isEmpty {
                activeReaderTitle = title
                activeListItems = []
                activeListRequestId = reqId
                activeListSelection = 0
                activeListPreview = body
                surfaceMode = .detailCard
                presenter.present(GlassTemplates.detailCard(
                    title: title,
                    subtitle: contextLabel,
                    body: body,
                    hint: hint,
                    menuItems: buildHomeMenu()
                ))
                return
            }

            let cardPreview = (object["terminalCard"] as? [String: String])?["bright"]
            activeListItems = items
            activeListRequestId = reqId
            activeListSelection = 0
            activeListPreview = cardPreview
            surfaceMode = .list(title: title, selectable: selectable, contextLabel: contextLabel, controlStartIndex: controlStart)
            presenter.present(GlassTemplates.listOrSplitInspector(
                title: title,
                previewCard: cardPreview,
                items: items,
                hint: hint,
                selectable: selectable,
                menuItems: buildHomeMenu()
            ))

        case "hud.text":
            let containerId = Self.intValue(object["containerId"]) ?? 0
            let text = (object["text"] as? String) ?? ""
            let contentKind = (object["contentKind"] as? String) ?? ""
            if containerId == 1, activeConfirm != nil {
                return
            }
            if containerId == 6 {
                // Home notifications summary slot (Cards.pluginConnected); keep Home active.
                if case .home = surfaceMode {
                    renderHome(force: false)
                }
                return
            }
            if containerId == 2 || contentKind == "notification" {
                cueBannerText = text.isEmpty ? nil : text
                if case .liveVoiceAndNotes = surfaceMode {
                    renderLiveVoiceAndNotes()
                }
            } else if !text.isEmpty || !contentKind.isEmpty {
                let isQN = text.contains("QUICKNOTES") || contentKind == "quicknotes"
                lastQuickNotesMode = isQN
                lastVoiceStatus = isQN ? "QuickNotes · \(activeMicSource == "phone" ? "Phone Mic" : "G2 4-Mic")" : "JOAT"
                lastVoiceText = text
                surfaceMode = .liveVoiceAndNotes
                renderLiveVoiceAndNotes()
            }

        case "assistant.conversation":
            let turns = object["turns"] as? [[String: String]] ?? []
            let state = (object["state"] as? String) ?? "ready"
            let listening = (object["listening"] as? Bool) ?? false
            let rendered = turns.suffix(4).map { turn -> String in
                let role = turn["role"] == "user" ? "You" : "JOAT"
                return "\(role): \(turn["text"] ?? "")"
            }.joined(separator: "\n\n")
            lastQuickNotesMode = false
            lastVoiceStatus = "JOAT · \(state)\(listening ? " · Listening" : "")"
            lastVoiceText = rendered.isEmpty ? "Listening…" : rendered
            lastVoiceHint = listening ? "Speak follow-up · 2x tap: dismiss" : "hold: ask · 2x tap: home"
            surfaceMode = .liveVoiceAndNotes
            renderLiveVoiceAndNotes()

        case "assistant.overlay":
            let op = (object["operation"] as? String) ?? "replace"
            if op == "replace", let text = object["text"] as? String, !text.isEmpty {
                cueBannerText = text
                if case .liveVoiceAndNotes = surfaceMode {
                    renderLiveVoiceAndNotes()
                } else if case .home = surfaceMode {
                    renderHome(force: false)
                }
            } else if op == "dismiss" {
                cueBannerText = nil
                if case .liveVoiceAndNotes = surfaceMode {
                    renderLiveVoiceAndNotes()
                }
            }

        case "prompt.present":
            let pid = (object["promptId"] as? String) ?? ""
            let question = (object["question"] as? String) ?? "Speak now"
            let binding = (object["presentationBinding"] as? String) ?? ""
            let gen = (object["connectionGeneration"] as? String) ?? ""
            let ownerKind = (object["ownerKind"] as? String) ?? ""
            let ownerId = (object["ownerId"] as? String) ?? ""
            activePrompt = (pid, question, binding, gen, ownerKind, ownerId)
            activePromptPartial = ""
            surfaceMode = .prompt(id: pid, question: question, ownerKind: ownerKind, ownerId: ownerId)
            setMicOpen(true, source: "glasses")
            presenter.present(GlassTemplates.liveVoiceAndNotes(
                status: "Dictation · \(question)",
                cueOrToolBand: nil,
                mainText: "Listening…",
                hint: "tap: review · 2x tap: cancel"
            ))
            emitUplink("prompt.ack", ["promptId": pid, "presentationBinding": binding, "connectionGeneration": gen])

        case "prompt.partial":
            let text = (object["text"] as? String) ?? ""
            activePromptPartial = text
            if let p = activePrompt {
                presenter.present(GlassTemplates.liveVoiceAndNotes(
                    status: "Dictation · \(p.question)",
                    cueOrToolBand: nil,
                    mainText: text.isEmpty ? "Listening…" : text,
                    hint: "tap: review · 2x tap: cancel"
                ))
            }

        case "prompt.cancel":
            activePrompt = nil
            activePromptPartial = ""
            setMicOpen(JOATSettings.currentMicModeRaw() == "glasses", source: "glasses")
            if case .prompt = surfaceMode {
                surfaceMode = .home
                renderHome(force: true)
            }

        case "confirm.request":
            let actionId = (object["actionId"] as? String) ?? ""
            let challengeId = (object["challengeId"] as? String) ?? ""
            let payloadDigest = (object["payloadDigest"] as? String) ?? ""
            let previewDigest = (object["previewDigest"] as? String) ?? ""
            let prompt = (object["prompt"] as? String) ?? "Confirm action?"
            let diagKind = object["diagnosticKind"] as? String
            let canRetry = (object["allowRetry"] as? Bool) ?? (diagKind == "messages")
            activeConfirm = (actionId, challengeId, payloadDigest, previewDigest, diagKind, canRetry)

            var modalMenu = [
                G2MenuItemSpec(itemId: MenuID.modalConfirm, itemName: "Confirm"),
                G2MenuItemSpec(itemId: MenuID.modalCancel, itemName: "Cancel"),
            ]
            if canRetry {
                modalMenu.insert(G2MenuItemSpec(itemId: MenuID.modalRetry, itemName: "Retry"), at: 1)
            }
            presenter.pushModal(GlassTemplates.approvalModal(
                title: diagKind == "messages" ? "Review Draft" : "Confirm Action",
                body: prompt,
                hint: canRetry ? "tap: confirm · 2x tap: retry" : "tap: confirm · 2x tap: cancel",
                menuItems: modalMenu
            ))

        case "confirm.cancel":
            let actionId = object["actionId"] as? String
            if actionId == nil || activeConfirm?.actionId == actionId {
                activeConfirm = nil
                presenter.popModal()
            }

        case "navigation.origin.request":
            handleNavigationOriginRequest(object)

        case "navigation.view":
            navSessionId = object["sessionId"] as? String
            navRequestId = object["requestId"] as? String
            navGeneration = Self.intValue(object["generation"]) ?? navGeneration
            let nav = (object["navigation"] as? [String: Any]) ?? object
            navViewKind = (nav["view"] as? String) ?? ""
            navViewTitle = (nav["primary"] as? String) ?? "Navigation"
            navViewSecondary = (nav["secondary"] as? String) ?? ""
            navViewHint = (nav["hint"] as? String) ?? "menu: mode / end"
            navOptions = nav["options"] as? [String] ?? []
            navChoiceIds = nav["choiceIds"] as? [String] ?? []
            if let mode = nav["mode"] as? String, !mode.isEmpty {
                navMode = mode
            }
            if let rem = nav["remainingDistanceM"] as? Double { navTotalM = rem }
            if let eta = nav["etaMinutes"] as? Double { navEtaMin = eta }
            if !navOptions.isEmpty && navViewKind != "guidance" {
                activeListItems = navOptions
                activeListRequestId = navRequestId
                activeListSelection = 0
                surfaceMode = .list(title: navViewTitle, selectable: true, contextLabel: "navigation", controlStartIndex: nil)
                presenter.present(GlassTemplates.listOrSplitInspector(
                    title: navViewTitle,
                    previewCard: navViewSecondary.isEmpty ? nil : navViewSecondary,
                    items: navOptions,
                    hint: navViewHint,
                    selectable: true,
                    menuItems: buildHomeMenu()
                ))
            } else {
                surfaceMode = .navigation
                renderNavigation()
            }
            if let req = navRequestId, let sid = navSessionId {
                emitUplink("navigation.view.ack", [
                    "sessionId": sid, "requestId": req, "generation": navGeneration, "outcome": "rendered"
                ])
            }

        case "navigation.route":
            installNavigationRoute(object)

        case "navigation.fix":
            processNavigationFix(object)

        case "navigation.resume":
            surfaceMode = .navigation
            renderNavigation()

        case "navigation.stop":
            navMapTask?.cancel()
            navMapTask = nil
            navRouteId = nil
            navGeometry.removeAll()
            navSteps.removeAll()
            navLatestBMP4 = nil
            if case .navigation = surfaceMode {
                surfaceMode = .home
                renderHome(force: true)
            }

        case "agent_terminal.view":
            handleAgentTerminalView(object)

        case "productivity.view":
            if let prod = object["productivity"] as? [String: Any] {
                homePanels["pomodoro"] = ["tab": "pomodoro", "pomodoro": prod]
                if case .home = surfaceMode {
                    renderHome(force: false)
                }
            }

        default:
            break
        }
    }

    // MARK: - Rendering Templates

    private func homeTabDisplayName(_ key: String) -> String {
        switch key {
        case "planner": return "Reminders"
        case "quicknotes": return "QuickNotes"
        default: return key.capitalized
        }
    }

    private func renderHome(force: Bool) {
        if force { presenter.reset() }
        let activeKey = homeTabOrder[safe: activeHomeTabIndex] ?? "notifications"
        let tabLines = homeTabOrder.map { tab -> String in
            let label = homeTabDisplayName(tab)
            return (tab == activeKey) ? "> \(label)" : "   \(label)"
        }
        let activeLabel = homeTabDisplayName(activeKey)
        var paneRows: [String]
        if activeKey == "notifications" {
            if homeNotificationCards.isEmpty {
                paneRows = ["No alerts"]
            } else {
                paneRows = homeNotificationCards.prefix(6).map { card in
                    let title = (card["title"] as? String) ?? (card["app"] as? String) ?? "Alert"
                    let body = (card["body"] as? String) ?? (card["summary"] as? String) ?? ""
                    return body.isEmpty ? title : "\(title): \(body)"
                }
            }
        } else {
            let panel = homePanels[activeKey]
            let rows = panel?["rows"] as? [String] ?? []
            let empty = (panel?["empty"] as? String) ?? "No items"
            paneRows = rows.isEmpty ? [empty] : Array(rows.prefix(6))
        }
        if let cue = cueBannerText, !cue.isEmpty {
            paneRows.insert(cue, at: 0)
        }
        let header = "JOAT · \(activeMicSource == "phone" ? "Phone Mic" : "G2 Direct") · \(homeNotificationsCount) alerts"
        let weatherLine = ambientTemp.isEmpty ? "G2 Ready" : "\(ambientTemp) \(ambientCond)".trimmingCharacters(in: .whitespaces)
        let infoLines = [
            activeLabel,
            "\(homeNotificationsCount) alerts",
            weatherLine,
        ]
        presenter.present(GlassTemplates.homeOverview(
            header: header,
            infoLines: infoLines,
            tabLines: tabLines,
            paneLabels: [activeLabel],
            paneValues: paneRows,
            hint: "swipe: tab · tap: open · menu: apps",
            menuItems: buildHomeMenu()
        ))
    }

    private func renderLiveVoiceAndNotes() {
        var band = cueBannerText
        if let t = activeToolTitle {
            let step = activeToolStep ?? "Working…"
            band = "⚙ \(t): \(step)"
        }
        let menu = lastQuickNotesMode ? buildQuickNotesMenu() : buildHomeMenu()
        presenter.present(GlassTemplates.liveVoiceAndNotes(
            status: lastVoiceStatus,
            cueOrToolBand: band,
            mainText: lastVoiceText,
            hint: lastVoiceHint,
            menuItems: menu
        ))
    }

    private func renderNavigation() {
        let status = "NAV · \(navMode.capitalized) · \(Int(max(1, navEtaMin.rounded()))) min"
        let distText = NavigationMaps.formatDistance(navTotalM)
        let footer = "\(distText) remaining · \(navViewHint)"
        let menu = [
            G2MenuItemSpec(
                itemId: MenuID.navModeGroup,
                itemName: "Mode: \(navMode.capitalized)",
                checkedIndex: navMode == "cycling" ? 1 : (navMode == "driving" ? 2 : 0),
                subItems: [
                    G2MenuSubItemSpec(itemId: MenuID.navModeWalk, itemName: "Walking"),
                    G2MenuSubItemSpec(itemId: MenuID.navModeCycle, itemName: "Cycling"),
                    G2MenuSubItemSpec(itemId: MenuID.navModeDrive, itemName: "Driving"),
                ]
            ),
            G2MenuItemSpec(itemId: MenuID.navReroute, itemName: "Reroute"),
            G2MenuItemSpec(itemId: MenuID.navEnd, itemName: "End Navigation"),
        ]
        presenter.present(GlassTemplates.navigationGuidance(
            status: status,
            primary: navViewTitle,
            secondary: navViewSecondary,
            etaFooter: footer,
            mapBMP4: navLatestBMP4,
            menuItems: menu
        ))
    }

    private func renderAgentTerminal() {
        let checked = terminalLaneKey == "codex" ? 1 : (terminalLaneKey == "antigravity" ? 2 : 0)
        let menu = [
            G2MenuItemSpec(
                itemId: MenuID.termAgentGroup,
                itemName: "Agent",
                checkedIndex: checked,
                subItems: [
                    G2MenuSubItemSpec(itemId: MenuID.termAgentClaude, itemName: "Claude"),
                    G2MenuSubItemSpec(itemId: MenuID.termAgentCodex, itemName: "Codex"),
                    G2MenuSubItemSpec(itemId: MenuID.termAgentAntigravity, itemName: "Antigravity"),
                ]
            ),
            G2MenuItemSpec(itemId: MenuID.termNewSession, itemName: "+ New Session"),
            G2MenuItemSpec(itemId: MenuID.termVoicePrompt, itemName: "Voice Prompt"),
            G2MenuItemSpec(itemId: MenuID.termBack, itemName: "Home"),
        ]
        presenter.present(GlassTemplates.agentTerminalDeck(
            header: terminalFocus,
            rosterBar: terminalRoster,
            podText: terminalPod,
            streamDim: terminalStreamDim,
            streamBright: terminalStreamBright,
            footer: terminalFooter,
            menuItems: menu
        ))
    }

    private func buildHomeMenu() -> [G2MenuItemSpec] {
        [
            G2MenuItemSpec(itemId: MenuID.homeQuickNotes, itemName: "QuickNotes"),
            G2MenuItemSpec(itemId: MenuID.homeMessages, itemName: "Messages"),
            G2MenuItemSpec(itemId: MenuID.homeMail, itemName: "Mail"),
            G2MenuItemSpec(itemId: MenuID.homeTasks, itemName: "Reminders"),
            G2MenuItemSpec(itemId: MenuID.homeNavigation, itemName: "Navigation"),
            G2MenuItemSpec(itemId: MenuID.homeTerminal, itemName: "Agent Terminal"),
            G2MenuItemSpec(itemId: MenuID.homePomodoro, itemName: "Pomodoro"),
        ]
    }

    private func buildQuickNotesMenu() -> [G2MenuItemSpec] {
        let cuesOn = JOATSettings.shared.notes.aiCuesEnabled
        let phoneMic = activeMicSource == "phone"
        return [
            G2MenuItemSpec(itemId: MenuID.qnSave, itemName: "Save QuickNote"),
            G2MenuItemSpec(
                itemId: MenuID.qnCuesGroup,
                itemName: "AI Cues",
                checkedIndex: cuesOn ? 0 : 1,
                subItems: [
                    G2MenuSubItemSpec(itemId: MenuID.qnCuesOn, itemName: "AI Cues: ON"),
                    G2MenuSubItemSpec(itemId: MenuID.qnCuesOff, itemName: "AI Cues: OFF"),
                ]
            ),
            G2MenuItemSpec(
                itemId: MenuID.qnMicGroup,
                itemName: "Mic Source",
                checkedIndex: phoneMic ? 1 : 0,
                subItems: [
                    G2MenuSubItemSpec(itemId: MenuID.qnMicGlasses, itemName: "Glasses 4-Mic"),
                    G2MenuSubItemSpec(itemId: MenuID.qnMicPhone, itemName: "Phone Room Mic"),
                ]
            ),
            G2MenuItemSpec(itemId: MenuID.qnReminders, itemName: "Create Reminders"),
            G2MenuItemSpec(itemId: MenuID.qnDiscard, itemName: "Discard"),
        ]
    }

    private func buildCustomActionsMenu(_ actions: [GlassContainerAction]) -> [G2MenuItemSpec] {
        actions.prefix(G2DisplayLimits.maxMenuItems).enumerated().map { idx, action in
            G2MenuItemSpec(itemId: MenuID.customActionBase + idx, itemName: action.label)
        }
    }

    // MARK: - Navigation Local Route Runner & BMP4 Map Updates

    private func handleNavigationOriginRequest(_ object: [String: Any]) {
        guard let sid = object["sessionId"] as? String,
              let req = object["requestId"] as? String else { return }
        let gen = (object["generation"] as? Int) ?? 1
        if let latest = PhoneLocation.shared.latest {
            emitUplink("navigation.origin", [
                "sessionId": sid,
                "requestId": req,
                "generation": gen,
                "latitude": latest.point.latitude,
                "longitude": latest.point.longitude,
            ])
        } else {
            emitUplink("navigation.origin.unavailable", [
                "sessionId": sid, "requestId": req, "generation": gen, "reason": "no_fix"
            ])
        }
    }

    private func installNavigationRoute(_ object: [String: Any]) {
        guard let sid = object["sessionId"] as? String,
              let routeId = object["routeId"] as? String,
              let plan = object["plan"] as? [String: Any] else { return }
        let rev = (object["revision"] as? Int) ?? 1
        navSessionId = sid
        navRouteId = routeId
        navRouteRevision = rev
        navLastStateSeq = 0
        navLastStepIdx = 0
        if let eta = object["etaMinutes"] as? Double { navEtaMin = eta }
        if let m = plan["mode"] as? String { navMode = m }
        if let total = plan["totalDistanceM"] as? Double { navTotalM = total }

        let rawGeom = plan["geometry"] as? [[String: Any]] ?? []
        navGeometry = rawGeom.compactMap { pt in
            guard let lat = pt["lat"] as? Double, let lon = pt["lon"] as? Double else { return nil }
            return NavPoint(lat, lon)
        }
        let rawSteps = plan["steps"] as? [[String: Any]] ?? []
        navSteps = rawSteps.map { s in
            (
                alongM: (s["alongM"] as? Double) ?? 0,
                instruction: (s["instruction"] as? String) ?? "Continue",
                maneuver: (s["maneuver"] as? String) ?? "straight"
            )
        }
        if let firstPoint = navGeometry.first {
            navLatestBMP4 = NavigationMapTiles.renderSchematicRouteBMP4(
                center: firstPoint,
                routeGeometry: navGeometry,
                zoom: NavigationMapTiles.zoom(for: navMode)
            )
            refreshNavigationBMP4Map(at: firstPoint, heading: nil)
        }
        renderNavigation()
        emitUplink("navigation.route.ack", [
            "sessionId": sid, "routeId": routeId, "revision": rev, "outcome": "installed"
        ])
    }

    private func processNavigationFix(_ object: [String: Any]) {
        guard let sid = navSessionId,
              let routeId = navRouteId,
              let lat = object["latitude"] as? Double,
              let lon = object["longitude"] as? Double,
              !navGeometry.isEmpty else { return }

        let current = NavPoint(lat, lon)
        let heading = object["heading"] as? Double
        var bestIdx = 0
        var bestDist = Double.greatestFiniteMagnitude
        for (idx, pt) in navGeometry.enumerated() {
            let d = NavigationMapTiles.moveMeters(current, pt)
            if d < bestDist {
                bestDist = d
                bestIdx = idx
            }
        }

        var walkedAlong = 0.0
        if bestIdx > 0 {
            for i in 1...bestIdx {
                walkedAlong += NavigationMapTiles.moveMeters(navGeometry[i - 1], navGeometry[i])
            }
        }
        let remaining = max(0, navTotalM - walkedAlong)
        let arrived = remaining <= 25.0
        let offRoute = bestDist >= 45.0

        var stepIdx = 0
        for (idx, step) in navSteps.enumerated() where walkedAlong >= step.alongM {
            stepIdx = idx
        }
        let activeStep = navSteps[safe: stepIdx] ?? (alongM: 0, instruction: navViewTitle, maneuver: "straight")
        let nextDist = max(0, (navSteps[safe: stepIdx + 1]?.alongM ?? navTotalM) - walkedAlong)
        navViewTitle = activeStep.instruction
        navViewSecondary = "In \(NavigationMaps.formatDistance(nextDist))"

        if let prevCenter = navLastMapCenter {
            if NavigationMapTiles.moveMeters(prevCenter, current) >= 35.0 {
                refreshNavigationBMP4Map(at: current, heading: heading)
            }
        } else {
            refreshNavigationBMP4Map(at: current, heading: heading)
        }
        renderNavigation()

        navLastStateSeq += 1
        let stateName = arrived ? "arrived" : (offRoute ? "offRoute" : "navigating")
        if stepIdx != navLastStepIdx || arrived || offRoute || navLastStateSeq == 1 {
            navLastStepIdx = stepIdx
            emitUplink("navigation.state", [
                "sessionId": sid,
                "routeId": routeId,
                "revision": navRouteRevision,
                "sequence": navLastStateSeq,
                "state": stateName,
                "stepIndex": stepIdx,
                "instruction": activeStep.instruction,
                "maneuver": activeStep.maneuver,
                "remainingDistanceM": remaining,
                "etaMinutes": navEtaMin * (navTotalM > 0 ? remaining / navTotalM : 0),
                "distanceToNextM": nextDist,
            ])
        }
    }

    private func refreshNavigationBMP4Map(at center: NavPoint, heading: Double?) {
        navLastMapCenter = center
        let geom = navGeometry
        let z = NavigationMapTiles.zoom(for: navMode)
        navMapTask?.cancel()
        navMapTask = Task { @MainActor [weak self] in
            if let bmp = await NavigationMapTiles.shared.renderNavigationBMP4Tile(
                center: center,
                zoom: z,
                routeGeometry: geom,
                wearerHeadingDegrees: heading
            ), !Task.isCancelled {
                self?.navLatestBMP4 = bmp
                if case .navigation = self?.surfaceMode {
                    self?.renderNavigation()
                }
            }
        }
    }

    // MARK: - Agent Terminal Handling

    private func handleAgentTerminalView(_ object: [String: Any]) {
        surfaceMode = .agentTerminal
        if let reqId = object["openingRequestId"] as? String, !reqId.isEmpty {
            activeListRequestId = reqId
        }
        let term = (object["terminal"] as? [String: Any]) ?? object
        if let focusDict = term["focus"] as? [String: Any] {
            terminalFocus = (focusDict["label"] as? String)
                ?? (focusDict["agentName"] as? String)
                ?? (focusDict["sessionTitle"] as? String)
                ?? "Agent Terminal"
            if let lk = focusDict["laneKey"] as? String, !lk.isEmpty { terminalLaneKey = lk }
            if let st = focusDict["sessionTag"] as? String, !st.isEmpty { terminalSessionTag = st }
        } else if let focusStr = term["focus"] as? String, !focusStr.isEmpty {
            terminalFocus = focusStr
        } else {
            terminalFocus = "Agent Terminal"
        }
        terminalLaneKey = (term["laneKey"] as? String) ?? terminalLaneKey
        terminalSessionTag = (term["sessionTag"] as? String) ?? terminalSessionTag

        if let lanes = term["lanes"] as? [[String: Any]], !lanes.isEmpty {
            let labels = lanes.compactMap { ($0["label"] as? String) ?? ($0["key"] as? String) }
            terminalRoster = labels.isEmpty ? "Agents" : labels.joined(separator: " · ")
        } else {
            let roster = term["roster"] as? [String] ?? []
            terminalRoster = roster.isEmpty ? "Agents" : roster.joined(separator: " · ")
        }

        let approvals = term["approvals"] as? [[String: Any]] ?? []
        terminalApprovals = approvals.count
        let stateText = (term["state"] as? String) ?? (term["telemetry"] as? String) ?? (term["status"] as? String) ?? "Ready"
        terminalPod = approvals.isEmpty ? stateText : "\(stateText) · \(approvals.count) approval(s)"

        let rawMessages: [String] = {
            if let msgs = term["messages"] as? [String] { return msgs }
            if let msgDicts = term["messages"] as? [[String: Any]] {
                return msgDicts.compactMap { ($0["text"] as? String) ?? ($0["summary"] as? String) }
            }
            return term["lines"] as? [String] ?? []
        }()
        let rawActivity: [String] = {
            if let acts = term["activity"] as? [String] { return acts }
            if let actDicts = term["activity"] as? [[String: Any]] {
                return actDicts.compactMap { ($0["label"] as? String) ?? ($0["text"] as? String) }
            }
            return []
        }()
        let combined = rawMessages.isEmpty ? rawActivity : rawMessages
        terminalStreamDim = rawActivity.prefix(3).joined(separator: "\n")
        terminalStreamBright = combined.suffix(4).joined(separator: "\n")
        renderAgentTerminal()
    }

    // MARK: - Incoming Hardware Events (G2 Temples, Native Menu, Audio, R1 Ring)

    private func capdataSelectedName(for title: String) -> String {
        let upper = title.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
        if upper == "AGENT TERMINAL" || upper.hasPrefix("AGENT TERMINAL · ") {
            return title
        }
        return title.components(separatedBy: " · ").first ?? title
    }

    private func presentHomePanelList(tab: String) {
        let panel = homePanels[tab]
        let rev = Self.intValue(panel?["revision"]) ?? 0
        let rows = panel?["rows"] as? [String] ?? []
        let empty = (panel?["empty"] as? String) ?? "No items"
        let reqId = "panel-\(tab)-\(rev)"
        let title = tab.uppercased()
        activeListRequestId = reqId
        activeListItems = rows
        activeListSelection = 0
        if rows.isEmpty {
            activeReaderTitle = title
            surfaceMode = .detailCard
            presenter.present(GlassTemplates.detailCard(
                title: title,
                subtitle: nil,
                body: empty,
                hint: "2x tap: home",
                menuItems: buildHomeMenu()
            ))
        } else {
            surfaceMode = .list(title: title, selectable: true, contextLabel: "panel:\(tab)", controlStartIndex: nil)
            presenter.present(GlassTemplates.listOrSplitInspector(
                title: title,
                previewCard: panel?["headline"] as? String,
                items: rows,
                hint: "tap: select · 2x tap: home",
                selectable: true,
                menuItems: buildHomeMenu()
            ))
        }
    }

    private func presentNotificationsList() {
        if homeNotificationCards.isEmpty {
            activeReaderTitle = "NOTIFICATIONS"
            activeListItems = []
            activeListRequestId = nil
            surfaceMode = .detailCard
            presenter.present(GlassTemplates.detailCard(
                title: "NOTIFICATIONS",
                subtitle: nil,
                body: "No alerts",
                hint: "2x tap: home",
                menuItems: buildHomeMenu()
            ))
            return
        }
        let items = homeNotificationCards.map { card -> String in
            let title = (card["title"] as? String) ?? (card["app"] as? String) ?? "Alert"
            let body = (card["body"] as? String) ?? (card["summary"] as? String) ?? ""
            return body.isEmpty ? title : "\(title): \(body)"
        }
        activeListItems = items
        activeListRequestId = nil
        activeListSelection = 0
        surfaceMode = .list(title: "NOTIFICATIONS", selectable: true, contextLabel: "notifications", controlStartIndex: nil)
        presenter.present(GlassTemplates.listOrSplitInspector(
            title: "NOTIFICATIONS",
            previewCard: nil,
            items: items,
            hint: "tap: dismiss · 2x tap: home",
            selectable: true,
            menuItems: buildHomeMenu()
        ))
    }

    private static func intValue(_ any: Any?) -> Int? {
        if let v = any as? Int { return v }
        if let v = any as? UInt64 { return Int(v) }
        if let v = any as? Int64 { return Int(v) }
        if let v = any as? UInt { return Int(v) }
        if let v = any as? UInt32 { return Int(v) }
        if let v = any as? NSNumber { return v.intValue }
        return nil
    }

    private func canonicalCapabilityName(for raw: String) -> String {
        switch raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "notifications", "notification": return "Notifications"
        case "planner", "tasks", "reminders", "reminder": return "Reminders"
        case "news": return "News"
        case "pomodoro": return "Pomodoro"
        case "quicknotes", "quicknote", "notes": return "QuickNotes"
        case "messages", "message": return "Messages"
        case "mail", "gmail": return "Mail"
        case "navigation", "nav": return "Navigation"
        case "agent terminal", "terminal", "agents": return "Agent Terminal"
        default: return raw
        }
    }

    private func openCapabilityFromGlass(_ rawName: String, requestId: String? = nil) {
        let canonical = canonicalCapabilityName(for: rawName)
        let reqId = (requestId?.isEmpty == false) ? requestId! : "g2-\(UUID().uuidString.prefix(8))"
        emitUplink("input", [
            "event": [
                "containerName": "capmenu",
                "selectedName": canonical,
                "requestId": reqId,
            ]
        ])
    }

    private func handleHubEvent(_ event: EnterpriseHubEvent) {
        if event.phase == "closed" {
            presenter.reset()
        }
        guard let ev = event.event else { return }

        if ev == "timeoutPageExit" {
            presenter.reset()
            return
        }
        if ev == "menuStartup" || ev == "foregroundEnter" || ev == "timeoutPageEnter" {
            if presenter.activeSpec == nil || !session.scheduler.hasPageLease {
                presenter.reset()
                surfaceMode = .home
                renderHome(force: true)
                if JOATSettings.currentMicModeRaw() == "glasses" {
                    setMicOpen(true, source: "glasses")
                }
            }
            return
        }

        if ev == "menuItemClick", let itemId = Self.intValue(event.details["itemId"]) {
            handleMenuItemClick(itemId)
            return
        }
        if ev == "menuSubitemSwitch",
           let parent = Self.intValue(event.details["parentItemId"]),
           let sub = Self.intValue(event.details["subItemId"]) {
            session.respondToMenuSubitemSwitch(parentItemId: parent, subItemId: sub, status: 0)
            handleMenuSubitemSwitch(parentId: parent, subId: sub)
            return
        }

        // Foreground modal confirmation / retry
        if let confirm = activeConfirm {
            if ev == "click" {
                activeConfirm = nil
                presenter.popModal()
                emitUplink("confirm", [
                    "actionId": confirm.actionId,
                    "challengeId": confirm.challengeId,
                    "payloadDigest": confirm.payloadDigest,
                    "previewDigest": confirm.previewDigest,
                    "decision": "accepted",
                ])
                return
            } else if ev == "doubleClick" {
                activeConfirm = nil
                presenter.popModal()
                emitUplink("confirm", [
                    "actionId": confirm.actionId,
                    "challengeId": confirm.challengeId,
                    "payloadDigest": confirm.payloadDigest,
                    "previewDigest": confirm.previewDigest,
                    "decision": confirm.canRetry ? "retry" : "declined",
                ])
                return
            }
        }

        // Stage 1 Prompt handling
        if let prompt = activePrompt {
            if ev == "click" {
                activePrompt = nil
                setMicOpen(JOATSettings.currentMicModeRaw() == "glasses", source: "glasses")
                emitUplink("input", [
                    "event": [
                        "containerName": "prompt-commit",
                        "eventType": "click",
                        "promptId": prompt.id,
                        "text": activePromptPartial,
                    ]
                ])
                return
            } else if ev == "doubleClick" {
                activePrompt = nil
                setMicOpen(JOATSettings.currentMicModeRaw() == "glasses", source: "glasses")
                emitUplink("prompt.cancel", [
                    "promptId": prompt.id,
                    "connectionGeneration": prompt.gen,
                ])
                surfaceMode = .home
                renderHome(force: true)
                return
            }
        }

        switch ev {
        case "longPress":
            if lastQuickNotesMode {
                emitUplink("input", ["event": [
                    "containerName": "capability-lifecycle",
                    "selectedName": "quicknotes-hold-start",
                    "requestId": activeListRequestId ?? "",
                ]])
            } else {
                emitUplink("input", ["event": ["containerName": "assistant-conversation", "selectedName": "ptt_start", "eventType": "longPress"]])
            }
        case "longPressRelease":
            if lastQuickNotesMode {
                emitUplink("input", ["event": [
                    "containerName": "capability-lifecycle",
                    "selectedName": "quicknotes-hold-end",
                    "requestId": activeListRequestId ?? "",
                ]])
            } else {
                emitUplink("input", ["event": ["containerName": "assistant-conversation", "selectedName": "ptt_end", "eventType": "longPressRelease"]])
            }
        case "scrollUp":
            if case .home = surfaceMode {
                activeHomeTabIndex = (activeHomeTabIndex - 1 + homeTabOrder.count) % homeTabOrder.count
                renderHome(force: false)
            } else if case .list = surfaceMode, !activeListItems.isEmpty {
                activeListSelection = max(0, activeListSelection - 1)
            }
        case "scrollDown":
            if case .home = surfaceMode {
                activeHomeTabIndex = (activeHomeTabIndex + 1) % homeTabOrder.count
                renderHome(force: false)
            } else if case .list = surfaceMode, !activeListItems.isEmpty {
                activeListSelection = min(activeListItems.count - 1, activeListSelection + 1)
            }
        case "click":
            if case .home = surfaceMode {
                let tab = homeTabOrder[safe: activeHomeTabIndex] ?? "notifications"
                if tab == "notifications" {
                    presentNotificationsList()
                } else if tab == "news" || tab == "pomodoro" {
                    presentHomePanelList(tab: tab)
                } else {
                    openCapabilityFromGlass(tab)
                }
            } else if case .list(let title, _, let contextLabel, _) = surfaceMode {
                let idx = Self.intValue(event.details["selectedItemIndex"])
                    ?? Self.intValue(event.details["selectedIndex"])
                    ?? activeListSelection
                activeListSelection = idx
                if contextLabel == "notifications" {
                    if homeNotificationCards.indices.contains(idx) {
                        let card = homeNotificationCards.remove(at: idx)
                        homeNotificationsCount = homeNotificationCards.count
                        if let traceId = (card["traceId"] as? String) ?? (card["id"] as? String) {
                            emitUplink("input", ["event": ["containerName": "notification-dismiss", "traceId": traceId]])
                        }
                    }
                    presentNotificationsList()
                } else if contextLabel == "navigation", let choiceId = navChoiceIds[safe: idx] {
                    emitUplink("navigation.action", [
                        "sessionId": navSessionId ?? "",
                        "action": "select",
                        "choiceId": choiceId,
                    ])
                } else if !customDetailActions.isEmpty, let action = customDetailActions[safe: idx] {
                    onExecuteContainerAction?(action)
                } else {
                    let selected = capdataSelectedName(for: title)
                    var evPayload: [String: Any] = [
                        "containerName": "capdata",
                        "selectedName": selected,
                        "selectedIndex": idx,
                        "requestId": activeListRequestId ?? "",
                    ]
                    if selected.uppercased() == "QUICKNOTES" {
                        evPayload["quickNotesPageIndex"] = 0
                    }
                    emitUplink("input", ["event": evPayload])
                }
            } else if case .detailCard = surfaceMode {
                let upper = activeReaderTitle.uppercased()
                if upper.hasPrefix("MESSAGES") || upper.hasPrefix("MAIL") {
                    emitUplink("input", [
                        "event": [
                            "containerName": "capmessage",
                            "selectedName": capdataSelectedName(for: activeReaderTitle),
                            "requestId": activeListRequestId ?? "",
                        ]
                    ])
                } else if upper.hasPrefix("QUICKNOTES") {
                    emitUplink("input", [
                        "event": [
                            "containerName": "capdata",
                            "selectedName": "QUICKNOTES",
                            "selectedIndex": 0,
                            "requestId": activeListRequestId ?? "",
                        ]
                    ])
                }
            } else if case .liveVoiceAndNotes = surfaceMode, lastQuickNotesMode {
                emitUplink("input", [
                    "event": [
                        "containerName": "capdata",
                        "selectedName": "QUICKNOTES",
                        "selectedIndex": 0,
                        "requestId": activeListRequestId ?? "",
                    ]
                ])
            } else if case .agentTerminal = surfaceMode, terminalApprovals > 0 {
                emitUplink("terminal.action", ["action": "approve_terminal", "laneKey": terminalLaneKey])
            }
        case "doubleClick":
            switch surfaceMode {
            case .home:
                return
            case .navigation:
                emitUplink("navigation.action", ["sessionId": navSessionId ?? "", "action": "end"])
                surfaceMode = .home
                renderHome(force: true)
            case .list(let title, _, _, _):
                let upper = title.uppercased()
                if upper.hasPrefix("QUICKNOTES · ") && upper != "QUICKNOTES · LIST" {
                    emitUplink("input", [
                        "event": [
                            "containerName": "capability-lifecycle",
                            "selectedName": "quicknotes-back",
                            "requestId": activeListRequestId ?? "",
                        ]
                    ])
                } else {
                    emitUplink("input", [
                        "event": [
                            "containerName": "capability-lifecycle",
                            "selectedName": "surface-home",
                            "requestId": activeListRequestId ?? "",
                        ]
                    ])
                    surfaceMode = .home
                    renderHome(force: true)
                }
            case .detailCard:
                let upper = activeReaderTitle.uppercased()
                if upper == "QUICKNOTES · DETAIL" {
                    openCapabilityFromGlass("QuickNotes", requestId: activeListRequestId)
                } else if upper.hasPrefix("QUICKNOTES · ") {
                    emitUplink("input", [
                        "event": [
                            "containerName": "capability-lifecycle",
                            "selectedName": "quicknotes-back",
                            "requestId": activeListRequestId ?? "",
                        ]
                    ])
                    if activeListRequestId == nil {
                        surfaceMode = .home
                        renderHome(force: true)
                    }
                } else if upper.hasPrefix("MESSAGES") {
                    openCapabilityFromGlass("Messages", requestId: activeListRequestId)
                } else if upper.hasPrefix("MAIL") {
                    openCapabilityFromGlass("Mail", requestId: activeListRequestId)
                } else {
                    emitUplink("input", [
                        "event": [
                            "containerName": "capability-lifecycle",
                            "selectedName": "surface-home",
                            "requestId": activeListRequestId ?? "",
                        ]
                    ])
                    surfaceMode = .home
                    renderHome(force: true)
                }
            case .liveVoiceAndNotes:
                if lastQuickNotesMode {
                    emitUplink("input", [
                        "event": [
                            "containerName": "capability-lifecycle",
                            "selectedName": "quicknotes-finish",
                            "requestId": activeListRequestId ?? "",
                        ]
                    ])
                } else {
                    surfaceMode = .home
                    renderHome(force: true)
                }
            case .agentTerminal:
                emitUplink("input", [
                    "event": [
                        "containerName": "capability-lifecycle",
                        "selectedName": "terminal-home",
                        "requestId": activeListRequestId ?? "",
                    ]
                ])
                surfaceMode = .home
                renderHome(force: true)
            case .prompt:
                surfaceMode = .home
                renderHome(force: true)
            }
        default:
            break
        }
    }

    private func handleMenuItemClick(_ itemId: Int) {
        switch itemId {
        case MenuID.homeQuickNotes:
            openCapabilityFromGlass("QuickNotes")
        case MenuID.homeMessages:
            openCapabilityFromGlass("Messages")
        case MenuID.homeMail:
            openCapabilityFromGlass("Mail")
        case MenuID.homeTasks:
            openCapabilityFromGlass("Reminders")
        case MenuID.homeNavigation:
            openCapabilityFromGlass("Navigation")
        case MenuID.homeTerminal:
            openCapabilityFromGlass("Agent Terminal")
        case MenuID.homePomodoro:
            activeHomeTabIndex = homeTabOrder.firstIndex(of: "pomodoro") ?? 3
            surfaceMode = .home
            renderHome(force: false)
        case MenuID.qnSave:
            emitUplink("input", ["event": ["containerName": "capability-lifecycle", "selectedName": "quicknotes-finish", "requestId": activeListRequestId ?? ""]])
            emitUplink("input", ["event": ["containerName": "capdata", "selectedName": "QUICKNOTES", "selectedIndex": 0, "requestId": activeListRequestId ?? ""]])
        case MenuID.qnReminders:
            emitUplink("input", ["event": ["containerName": "capability-lifecycle", "selectedName": "quicknotes-reminders", "requestId": activeListRequestId ?? ""]])
        case MenuID.qnDiscard:
            emitUplink("input", ["event": ["containerName": "capability-lifecycle", "selectedName": "quicknotes-finish", "requestId": activeListRequestId ?? ""]])
        case MenuID.navReroute:
            emitUplink("navigation.action", ["sessionId": navSessionId ?? "", "action": "reroute"])
        case MenuID.navEnd:
            emitUplink("navigation.action", ["sessionId": navSessionId ?? "", "action": "end"])
            surfaceMode = .home
            renderHome(force: true)
        case MenuID.termNewSession:
            emitUplink("terminal.action", ["action": "begin_terminal_input", "laneKey": terminalLaneKey])
        case MenuID.termVoicePrompt:
            emitUplink("terminal.action", ["action": "begin_terminal_input", "laneKey": terminalLaneKey])
        case MenuID.termBack:
            surfaceMode = .home
            renderHome(force: true)
        case MenuID.modalConfirm:
            if let c = activeConfirm {
                activeConfirm = nil
                presenter.popModal()
                emitUplink("confirm", [
                    "actionId": c.actionId, "challengeId": c.challengeId,
                    "payloadDigest": c.payloadDigest, "previewDigest": c.previewDigest,
                    "decision": "accepted",
                ])
            }
        case MenuID.modalRetry:
            if let c = activeConfirm {
                activeConfirm = nil
                presenter.popModal()
                emitUplink("confirm", [
                    "actionId": c.actionId, "challengeId": c.challengeId,
                    "payloadDigest": c.payloadDigest, "previewDigest": c.previewDigest,
                    "decision": "retry",
                ])
            }
        case MenuID.modalCancel:
            if let c = activeConfirm {
                activeConfirm = nil
                presenter.popModal()
                emitUplink("confirm", [
                    "actionId": c.actionId, "challengeId": c.challengeId,
                    "payloadDigest": c.payloadDigest, "previewDigest": c.previewDigest,
                    "decision": "declined",
                ])
            }
        default:
            let idx = itemId - MenuID.customActionBase
            if let action = customDetailActions[safe: idx] {
                onExecuteContainerAction?(action)
            }
        }
    }

    private func handleMenuSubitemSwitch(parentId: Int, subId: Int) {
        if parentId == MenuID.qnCuesGroup {
            let nextOn = (subId == MenuID.qnCuesOn)
            JOATSettings.shared.notes.aiCuesEnabled = nextOn
            renderLiveVoiceAndNotes()
        } else if parentId == MenuID.qnMicGroup {
            let nextSource = (subId == MenuID.qnMicPhone) ? "phone" : "glasses"
            setMicOpen(true, source: nextSource)
            renderLiveVoiceAndNotes()
        } else if parentId == MenuID.navModeGroup {
            let mode = subId == MenuID.navModeCycle ? "cycling" : (subId == MenuID.navModeDrive ? "driving" : "walking")
            navMode = mode
            emitUplink("navigation.mode", ["sessionId": navSessionId ?? "", "mode": mode])
            renderNavigation()
        } else if parentId == MenuID.termAgentGroup {
            let lane = subId == MenuID.termAgentCodex ? "codex" : (subId == MenuID.termAgentAntigravity ? "antigravity" : "claude")
            terminalLaneKey = lane
            emitUplink("input", ["event": ["containerName": "capability-lifecycle", "selectedName": "terminal-switch-\(lane)"]])
        }
    }

    private func handleBusinessEvent(_ event: EnterpriseBusinessFrameEvent) {
        BleDiagnostics.shared.recordEnterpriseBusinessFrame(serviceRaw: event.serviceRaw, bytes: event.payload.count)
    }

    // MARK: - Audio Capture (Zero-Hop G2 PCM + Phone Room Mic Fallback)

    private func setMicOpen(_ open: Bool, source: String) {
        activeMicSource = source == "phone" ? "phone" : "glasses"
        if open && activeMicSource == "phone" {
            session.scheduler.enqueueAudioControl(enabled: false)
            startPhoneMic()
        } else {
            stopPhoneMic()
            session.scheduler.enqueueAudioControl(enabled: open)
        }
    }

    private func ingestGlassesAudio(_ pcm: Data) {
        guard !pcm.isEmpty, pcm.count.isMultiple(of: 2) else { return }
        if !warmZeroFrameSkipped {
            warmZeroFrameSkipped = true
            if pcm.allSatisfy({ $0 == 0 }) {
                return
            }
        }
        let sampleCount = pcm.count / 2
        var samples = [Int16](repeating: 0, count: sampleCount)
        pcm.withUnsafeBytes { raw in
            let ptr = raw.bindMemory(to: Int16.self)
            for i in 0..<sampleCount {
                samples[i] = Int16(littleEndian: ptr[i])
            }
        }
        onAudio?(samples)
    }

    private func startPhoneMic() {
        guard phoneMicEngine == nil else { return }
        let engine = AVAudioEngine()
        let input = engine.inputNode
        let hwFormat = input.outputFormat(forBus: 0)
        guard let targetFormat = AVAudioFormat(
            commonFormat: .pcmFormatInt16,
            sampleRate: 16_000,
            channels: 1,
            interleaved: true
        ), let converter = AVAudioConverter(from: hwFormat, to: targetFormat) else {
            return
        }
        input.installTap(onBus: 0, bufferSize: 1_600, format: hwFormat) { [weak self] buffer, _ in
            let ratio = 16_000.0 / hwFormat.sampleRate
            let outCapacity = AVAudioFrameCount(max(1, Int(ceil(Double(buffer.frameLength) * ratio))))
            guard let outBuf = AVAudioPCMBuffer(pcmFormat: targetFormat, frameCapacity: outCapacity) else { return }
            var err: NSError?
            var consumed = false
            converter.convert(to: outBuf, error: &err) { _, outStatus in
                if consumed {
                    outStatus.pointee = .noDataNow
                    return nil
                }
                consumed = true
                outStatus.pointee = .haveData
                return buffer
            }
            guard err == nil, outBuf.frameLength > 0, let channel = outBuf.int16ChannelData?[0] else { return }
            let arr = Array(UnsafeBufferPointer(start: channel, count: Int(outBuf.frameLength)))
            self?.onAudio?(arr)
        }
        do {
            try AVAudioSession.sharedInstance().setCategory(.playAndRecord, mode: .measurement, options: [.defaultToSpeaker, .allowBluetoothHFP])
            try AVAudioSession.sharedInstance().setActive(true)
            try engine.start()
            phoneMicEngine = engine
        } catch {
            Log.add("enterprise phone mic start failed: \(error)")
        }
    }

    private func stopPhoneMic() {
        phoneMicEngine?.inputNode.removeTap(onBus: 0)
        phoneMicEngine?.stop()
        phoneMicEngine = nil
    }

    private func emitUplink(_ kind: String, _ payload: [String: Any]) {
        var wire = payload
        wire["kind"] = kind
        let raw: String
        if let data = try? JSONSerialization.data(withJSONObject: wire),
           let str = String(data: data, encoding: .utf8) {
            raw = str
        } else {
            raw = "{}"
        }
        onUplink?(kind, wire, raw)
    }
}

// MARK: - Dual-Mode Transport Multiplexer (Enterprise Direct BLE <-> Even Hub Loopback)

@MainActor
final class GlassesLinkMultiplexer: PluginLink {
    let enterprise: EnterpriseGlassesLink
    let loopback: LoopbackServer
    private let settings: JOATSettings

    var onUplink: ((String, [String: Any], String) -> Void)?
    var onAudio: (([Int16]) -> Void)?
    var onPluginConnected: (() -> Void)?

    var usingEnterpriseTransport: Bool {
        switch settings.enterprise.transportChoice {
        case .enterprise:
            return true
        case .evenHub:
            return false
        case .auto:
            return enterprise.isConnected
        }
    }

    var isAnyGlassesConnected: Bool {
        if usingEnterpriseTransport {
            return enterprise.isConnected
        }
        return loopback.authenticated && loopback.clients > 0
    }

    init(
        enterprise: EnterpriseGlassesLink,
        loopback: LoopbackServer,
        settings: JOATSettings = .shared
    ) {
        self.enterprise = enterprise
        self.loopback = loopback
        self.settings = settings

        self.enterprise.onUplink = { [weak self] kind, obj, raw in
            guard let self, self.usingEnterpriseTransport else { return }
            self.onUplink?(kind, obj, raw)
        }
        self.enterprise.onAudio = { [weak self] samples in
            guard let self, self.usingEnterpriseTransport else { return }
            self.onAudio?(samples)
        }
        self.enterprise.onPluginConnected = { [weak self] in
            guard let self, self.usingEnterpriseTransport else { return }
            self.onPluginConnected?()
        }

        self.loopback.onUplink = { [weak self] kind, obj, raw in
            guard let self, !self.usingEnterpriseTransport else { return }
            self.onUplink?(kind, obj, raw)
        }
        self.loopback.onAudio = { [weak self] samples in
            guard let self, !self.usingEnterpriseTransport else { return }
            self.onAudio?(samples)
        }
        self.loopback.onPluginConnected = { [weak self] in
            guard let self, !self.usingEnterpriseTransport else { return }
            self.onPluginConnected?()
        }
    }

    func send(_ object: [String: Any]) {
        if usingEnterpriseTransport {
            enterprise.send(object)
        } else {
            loopback.send(object)
        }
    }
}

private extension Array {
    subscript(safe index: Int) -> Element? {
        indices.contains(index) ? self[index] : nil
    }
}
