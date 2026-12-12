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
    private var conversationTurns: [(role: String, text: String)] = []
    private var activeConversationOverlay = false
    private var conversationState = "ready"
    private var conversationScrollFromTail = 0
    private var conversationContinuePrompt = false
    private var activeReminderCardDict: [String: Any]?
    private var spineClockTimer: DispatchWorkItem?
    private var notificationCardTimer: DispatchWorkItem?

    private struct NotificationPopupState {
        let id: String
        let app: String
        let sender: String
        let body: String
        let atMs: Double
        let browsing: Bool
    }
    private var activeNotificationPopup: NotificationPopupState?
    private var currentBasePageSpec: G2PageSpec?
    private var micIsCurrentlyOpen = false
    private var imuTraceEnabled = false

    private static let homeDateFormatter: DateFormatter = {
        let df = DateFormatter()
        df.locale = Locale(identifier: "en_US")
        df.dateFormat = "EEE, MMM d"
        return df
    }()

    /// Rolling window of G2 hardware 4-mic speakerRole + direction tags so Brain &
    /// QuickNotes can distinguish wearer ("self") from nearby speakers ("other").
    private struct SpeakerSample {
        let at: Date
        let role: String
        let direction: Int?
    }
    private var recentSpeakerSamples: [SpeakerSample] = []

    // Prompt Stage 1 state
    private var activePrompt: (id: String, question: String, binding: String, gen: Int, ownerKind: String, ownerId: String)?
    private var activePromptPartial = ""

    // Confirm Stage 2 modal state
    private var activeConfirm: (actionId: String, challengeId: String, sessionId: String, payloadDigest: String, previewDigest: String, diagnosticKind: String?, messageUIActionId: String?, canRetry: Bool)?

    // Timers & due-reminder state
    private var overlaySettleWork: DispatchWorkItem?
    private var reminderStatusTimer: DispatchWorkItem?
    private var failedPageRecoveryWork: DispatchWorkItem?
    private var activeReminderDue: (id: String, attemptId: String, generation: Int)?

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
    private var navManeuver: String = "continue"
    private var navSpeedMps: Double = 0
    private var navHeading: Double?
    private var navProgressM: Double = 0
    private var navManeuverAlongM: Double?
    private var navManeuverLabel: String?
    private var navLastStateSeq = 0
    private var navLastStepIdx = 0
    private var navLastMapCenter: NavPoint?
    private var navLastFixPoint: NavPoint?
    private var navLatestBMP4: Data?
    private var navMapTask: Task<Void, Never>?

    // Agent Terminal state
    private var terminalFocus = "Agent Terminal"
    private var terminalLaneKey = "claude"
    private var terminalSessionTag = "session"
    private var terminalRoster = "Agents"
    private var terminalPod = "Ready"
    private var terminalPodDim = "Ready"
    private var terminalPodBright = ""
    private var terminalPodTall = false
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
    private let audioMeter = AudioMeter()
    private(set) var lastGlassesSpeakerRole = "unknown"
    private(set) var lastGlassesDirection: Int?

    // Native G2 Menu IDs
    private enum MenuID {
        static let homeMessages = 101
        static let homeMail = 102
        static let homeTasks = 103
        static let homeNavigation = 104
        static let homeTerminal = 105
        static let homeQuickNotes = 106
        static let homePomodoro = 107

        static let qnUndo = 200
        static let qnSave = 201
        static let qnCuesGroup = 202
        static let qnCuesOn = 2021
        static let qnCuesOff = 2022
        static let qnMicGroup = 203
        static let qnMicGlasses = 2031
        static let qnMicPhone = 2032
        static let qnReminders = 204
        static let qnDiscard = 205
        static let qnPrep = 206
        static let qnCuesView = 207
        static let qnAdd = 208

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
            self.scheduleSpineClockTick()
            self.renderHome(force: true)
            self.onPluginConnected?()
            self.emitUplink("hello", ["handoff": false])
            self.emitUplink("device", [
                "deviceRole": "glasses",
                "connect": "connected",
                "micSource": self.activeMicSource,
            ])
            if let latest = PhoneLocation.shared.latest {
                self.emitUplink("location", [
                    "latitude": latest.point.latitude,
                    "longitude": latest.point.longitude,
                    "accuracy": latest.accuracy ?? 25.0,
                ])
            }
            let micMode = JOATSettings.currentMicModeRaw()
            if micMode == "glasses" {
                self.setMicOpen(true, source: "glasses")
            }
        }
        self.session.onPairDisconnected = { [weak self] in
            self?.spineClockTimer?.cancel()
            self?.spineClockTimer = nil
            self?.notificationCardTimer?.cancel()
            self?.notificationCardTimer = nil
            self?.activeNotificationPopup = nil
            self?.activeConversationOverlay = false
            self?.conversationScrollFromTail = 0
            self?.currentBasePageSpec = nil
            self?.recentSpeakerSamples.removeAll()
            self?.stopPhoneMic()
            self?.presenter.reset()
        }
        self.session.onAudioPCM = { [weak self] pcm, role, direction in
            self?.ingestGlassesAudio(pcm, speakerRole: role, direction: direction)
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
            if activeConversationOverlay {
                renderAssistantConversationOverlay()
            } else if case .liveVoiceAndNotes = surfaceMode {
                renderLiveVoiceAndNotes()
            }
        case .progress(_, let step):
            activeToolStep = step
            if activeConversationOverlay {
                renderAssistantConversationOverlay()
            } else if case .liveVoiceAndNotes = surfaceMode {
                renderLiveVoiceAndNotes()
            }
        case .finished(_, let outcome):
            activeToolTitle = nil
            activeToolStep = nil
            if let spec = outcome.glassContainer {
                activeConversationOverlay = false
                presentCustomGlassContainer(spec)
            } else if activeConversationOverlay {
                renderAssistantConversationOverlay()
            } else if case .liveVoiceAndNotes = surfaceMode {
                renderLiveVoiceAndNotes()
            }
        }
    }

    private func presentBaseSurface(_ spec: G2PageSpec) {
        currentBasePageSpec = spec
        if activeConfirm == nil && activePrompt == nil && !activeConversationOverlay && activeNotificationPopup == nil {
            presenter.present(spec)
        }
    }

    func presentCustomGlassContainer(_ spec: GlassContainerSpec) {
        switch spec.kind {
        case .detailCard(let title, let subtitle, let body, let actions):
            surfaceMode = .detailCard
            activeReaderTitle = title
            activeListPreview = body
            customDetailActions = actions
            let menu = buildCustomActionsMenu(actions)
            let (sl, sr) = makeSpine(label: spineLabel(from: title))
            let fullBody = (subtitle?.isEmpty == false) ? "\(subtitle!)\n\n\(body)" : body
            presentBaseSurface(GlassTemplates.joatReaderPage(
                spineLeft: sl,
                spineRight: sr,
                body: fullBody,
                hint: actions.isEmpty ? "2x tap: home" : "menu: actions · 2x tap: home",
                menuItems: menu
            ))
        case .listPicker(let title, let preview, let items, let actions):
            surfaceMode = .list(title: title, selectable: true, contextLabel: nil, controlStartIndex: nil)
            activeListItems = items
            activeListPreview = preview
            activeListSelection = 0
            customDetailActions = actions
            let (sl, sr) = makeSpine(label: spineLabel(from: title))
            presentBaseSurface(GlassTemplates.joatListPage(
                spineLeft: sl,
                spineRight: sr,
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

        case "imu.control":
            let open = (object["open"] as? Bool) ?? (object["enabled"] as? Bool) ?? false
            let pace = Self.intValue(object["paceMs"]) ?? Self.intValue(object["reportFrequency"]) ?? 100
            session.scheduler.enqueueImuControl(enabled: open, reportFrequency: pace)

        case "imu.trace":
            imuTraceEnabled = (object["enabled"] as? Bool) ?? false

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
            ambientTemp = (object["temperature"] as? String) ?? (object["temp"] as? String) ?? ""
            ambientCond = (object["condition"] as? String) ?? (object["cond"] as? String) ?? ""
            if let unread = Self.intValue(object["unread"]) {
                ambientUnread = unread
            }
            if case .home = surfaceMode {
                renderHome(force: false)
            }

        case "location.refresh":
            let reqId = object["requestId"] as? String
            if let latest = PhoneLocation.shared.latest {
                emitUplink("location", [
                    "latitude": latest.point.latitude,
                    "longitude": latest.point.longitude,
                    "accuracy": latest.accuracy ?? 25.0,
                    "refreshId": reqId ?? "",
                ])
            } else if PhoneLocation.shared.isAuthorized {
                Task { @MainActor [weak self] in
                    if let pt = await PhoneLocation.shared.requestOneShot(timeout: 2.5) {
                        self?.emitUplink("location", [
                            "latitude": pt.latitude,
                            "longitude": pt.longitude,
                            "accuracy": PhoneLocation.shared.latest?.accuracy ?? 25.0,
                            "refreshId": reqId ?? "",
                        ])
                    }
                }
            }

        case "hud.list":
            dismissNotificationPopupIfActive(restoreUnderlying: false)
            activeConversationOverlay = false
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
                let (sl, sr) = makeSpine(label: spineLabel(from: title))
                let fullBody = (contextLabel?.isEmpty == false) ? "\(contextLabel!)\n\n\(body)" : body
                let upper = title.uppercased()
                let isSavedQN = upper == "QUICKNOTES · NOTE" || (upper == "QUICKNOTES · DETAIL" && !selectable)
                presentBaseSurface(GlassTemplates.joatReaderPage(
                    spineLeft: sl,
                    spineRight: sr,
                    body: fullBody,
                    hint: hint,
                    menuItems: isSavedQN ? buildSavedQuickNoteMenu() : buildHomeMenu()
                ))
                return
            }

            let cardPreview = (object["terminalCard"] as? [String: String])?["bright"]
            activeReminderCardDict = object["reminderCard"] as? [String: Any]
            activeListItems = items
            activeListRequestId = reqId
            activeListSelection = 0
            activeListPreview = cardPreview
            let upperTitle = title.uppercased()
            surfaceMode = .list(title: title, selectable: selectable, contextLabel: contextLabel, controlStartIndex: controlStart)
            let (sl, sr) = makeSpine(label: spineLabel(from: title))
            if activeReminderCardDict != nil || (upperTitle.hasPrefix("REMINDERS") && !upperTitle.contains("SETUP")) {
                let remBMP4 = G2HudRasterizer.shared.renderReminderCard(from: activeReminderCardDict)
                presentBaseSurface(GlassTemplates.joatRemindersSplitPage(
                    spineLeft: sl,
                    spineRight: sr,
                    reminderCardBMP4: remBMP4,
                    items: items,
                    hint: hint,
                    menuItems: buildHomeMenu()
                ))
            } else if upperTitle.hasPrefix("POMODORO") {
                let (tkDim, tkBright) = composeTimekeepingCard(from: homePanels["pomodoro"]?["pomodoro"] as? [String: Any])
                presentBaseSurface(GlassTemplates.joatTimekeepingSplitPage(
                    spineLeft: sl,
                    spineRight: sr,
                    dimText: tkDim,
                    brightText: tkBright,
                    items: items,
                    hint: hint,
                    menuItems: buildHomeMenu()
                ))
            } else {
                presentBaseSurface(GlassTemplates.joatListPage(
                    spineLeft: sl,
                    spineRight: sr,
                    items: items,
                    hint: hint,
                    selectable: selectable,
                    menuItems: buildHomeMenu()
                ))
            }

        case "hud.text":
            let containerId = Self.intValue(object["containerId"]) ?? 0
            let text = (object["text"] as? String) ?? ""
            let contentKind = (object["contentKind"] as? String) ?? ""
            let traceId = (object["traceId"] as? String) ?? ""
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
                // Notifications and QuickNotes AI cues pop up as the floating NotificationCard
                // over the dimmed underlying page (NotificationCard.ts + QuickNotes.swift:1366),
                // NEVER mixing into Home's News/Reminders/Pomodoro/QuickNotes right pane or
                // shrinking QuickNotes' transcript.
                if text.isEmpty {
                    if let popup = activeNotificationPopup,
                       traceId.isEmpty || popup.id == traceId {
                        dismissNotificationPopupIfActive(restoreUnderlying: true)
                    }
                    return
                }
                if activeConfirm == nil && activePrompt == nil && !activeConversationOverlay {
                    presentTransientNotificationPopup(traceId: traceId, rawText: text)
                }
            } else if !text.isEmpty || !contentKind.isEmpty {
                let isQN = text.contains("QUICKNOTES") || contentKind == "quicknotes"
                if isQN {
                    lastQuickNotesMode = true
                    lastVoiceStatus = "QUICKNOTES"
                    lastVoiceText = text
                    surfaceMode = .liveVoiceAndNotes
                    renderLiveVoiceAndNotes()
                } else {
                    lastQuickNotesMode = false
                    conversationTurns = [("assistant", text)]
                    conversationState = "ready"
                    conversationScrollFromTail = 0
                    conversationContinuePrompt = false
                    activeConversationOverlay = true
                    renderAssistantConversationOverlay()
                }
            }

        case "assistant.conversation":
            dismissNotificationPopupIfActive(restoreUnderlying: false)
            let op = (object["operation"] as? String) ?? "replace"
            if op == "dismiss" {
                activeConversationOverlay = false
                conversationTurns.removeAll()
                conversationScrollFromTail = 0
                conversationContinuePrompt = false
                restoreCurrentBaseSurface()
                return
            }
            let turns = object["turns"] as? [[String: String]] ?? []
            let state = (object["state"] as? String) ?? "ready"
            var parsedTurns = turns.suffix(8).map { t in
                ((t["role"] ?? "assistant"), (t["text"] ?? ""))
            }
            if parsedTurns.isEmpty {
                if let u = object["user"] as? String, !u.isEmpty {
                    parsedTurns.append(("user", u))
                }
                if let a = object["assistant"] as? String, !a.isEmpty {
                    parsedTurns.append(("assistant", a))
                }
            }
            conversationTurns = parsedTurns
            conversationState = state
            conversationScrollFromTail = 0
            conversationContinuePrompt = false
            activeConversationOverlay = true
            renderAssistantConversationOverlay()

        case "assistant.overlay":
            let op = (object["operation"] as? String) ?? "replace"
            if op == "replace", let text = object["text"] as? String, !text.isEmpty {
                overlaySettleWork?.cancel()
                overlaySettleWork = nil
                cueBannerText = text
                if case .liveVoiceAndNotes = surfaceMode {
                    renderLiveVoiceAndNotes()
                } else if case .home = surfaceMode {
                    renderHome(force: false)
                }
            } else if op == "settle" {
                overlaySettleWork?.cancel()
                let ms = Self.intValue(object["dismissAfterMs"]) ?? 6_000
                let work = DispatchWorkItem { [weak self] in
                    guard let self else { return }
                    self.overlaySettleWork = nil
                    self.cueBannerText = nil
                    if case .liveVoiceAndNotes = self.surfaceMode {
                        self.renderLiveVoiceAndNotes()
                    } else if case .home = self.surfaceMode {
                        self.renderHome(force: false)
                    }
                }
                overlaySettleWork = work
                DispatchQueue.main.asyncAfter(deadline: .now() + Double(max(100, ms)) / 1000.0, execute: work)
            } else if op == "dismiss" {
                overlaySettleWork?.cancel()
                overlaySettleWork = nil
                cueBannerText = nil
                if case .liveVoiceAndNotes = surfaceMode {
                    renderLiveVoiceAndNotes()
                } else if case .home = surfaceMode {
                    renderHome(force: false)
                }
            }

        case "prompt.present":
            dismissNotificationPopupIfActive(restoreUnderlying: false)
            activeConversationOverlay = false
            let pid = (object["promptId"] as? String) ?? (object["id"] as? String) ?? ""
            let question = (object["question"] as? String) ?? "Speak now"
            let binding = (object["presentationBinding"] as? String) ?? (object["binding"] as? String) ?? ""
            let gen = Self.intValue(object["connectionGeneration"])
                ?? Int((object["connectionGeneration"] as? String) ?? (object["gen"] as? String) ?? "0")
                ?? 0
            let ownerKind = (object["ownerKind"] as? String) ?? ""
            let ownerId = (object["ownerId"] as? String) ?? ""
            let src = (object["source"] as? String) ?? activeMicSource
            activePrompt = (pid, question, binding, gen, ownerKind, ownerId)
            activePromptPartial = ""
            setMicOpen(true, source: src)
            renderPromptReplyCard()
            emitUplink("prompt.ack", [
                "promptId": pid,
                "presentationBinding": binding,
                "connectionGeneration": gen,
                "success": true,
            ])

        case "prompt.partial":
            let text = (object["text"] as? String) ?? ""
            activePromptPartial = text
            if activePrompt != nil {
                renderPromptReplyCard()
            }

        case "prompt.cancel":
            activePrompt = nil
            activePromptPartial = ""
            setMicOpen(JOATSettings.currentMicModeRaw() == "glasses", source: "glasses")
            restoreCurrentBaseSurface()

        case "confirm.request":
            // Cancel any transient notification popup or Stage 1 prompt so Confirm owns the modal stack.
            notificationCardTimer?.cancel()
            notificationCardTimer = nil
            activeNotificationPopup = nil
            activePrompt = nil
            activePromptPartial = ""
            activeConversationOverlay = false
            let actionId = (object["actionId"] as? String) ?? ""
            let challengeId = (object["challengeId"] as? String) ?? ""
            let sessionId = (object["sessionId"] as? String) ?? ""
            let payloadDigest = (object["payloadDigest"] as? String) ?? ""
            let previewDigest = (object["previewDigest"] as? String) ?? ""
            let prompt = (object["prompt"] as? String) ?? "Confirm action?"
            let diagKind = object["diagnosticKind"] as? String
            let msgUIActionId = object["messageUIActionId"] as? String
            let canRetry = (object["allowRetry"] as? Bool) ?? (diagKind == "messages" || diagKind == "mail" || msgUIActionId != nil)
            activeConfirm = (actionId, challengeId, sessionId, payloadDigest, previewDigest, diagKind, msgUIActionId, canRetry)

            var modalMenu = [
                G2MenuItemSpec(itemId: MenuID.modalConfirm, itemName: "Confirm"),
                G2MenuItemSpec(itemId: MenuID.modalCancel, itemName: "Cancel"),
            ]
            if canRetry {
                modalMenu.insert(G2MenuItemSpec(itemId: MenuID.modalRetry, itemName: "Retry"), at: 1)
            }
            if let draft = Self.parseMessageDraft(prompt) {
                let (sl, sr) = makeSpine(label: currentUnderlayTitle())
                presenter.pushModal(GlassTemplates.joatAssistantConversation(
                    spineLeft: sl,
                    spineRight: sr,
                    turns: [
                        ("assistant", draft.question),
                        ("user", draft.body),
                    ],
                    state: "ready",
                    footerText: "tap: confirm · 2x tap: retry",
                    underlay: currentBasePageSpec,
                    underlayImagesForClipBottom: { [weak self] clipBottom in
                        self?.underlayClippedImages(clipTop: nil, clipBottom: clipBottom, dim: false) ?? []
                    },
                    menuItems: modalMenu
                ))
            } else if diagKind == "messages" || diagKind == "mail" {
                let (sl, sr) = makeSpine(label: currentUnderlayTitle())
                presenter.pushModal(GlassTemplates.joatAssistantConversation(
                    spineLeft: sl,
                    spineRight: sr,
                    turns: [
                        ("assistant", diagKind == "mail" ? "Send email?" : "Send message?"),
                        ("user", prompt),
                    ],
                    state: "ready",
                    footerText: canRetry ? "tap: confirm · 2x tap: retry" : "tap: confirm · 2x tap: cancel",
                    underlay: currentBasePageSpec,
                    underlayImagesForClipBottom: { [weak self] clipBottom in
                        self?.underlayClippedImages(clipTop: nil, clipBottom: clipBottom, dim: false) ?? []
                    },
                    menuItems: modalMenu
                ))
            } else {
                let (sl, sr) = makeSpine(label: currentUnderlayTitle())
                let modalTitle = diagKind == "terminal" ? "CHECK WHAT WAS HEARD" : "CONFIRM ACTION"
                let choices = diagKind == "terminal"
                    ? "TAP · send   SWIPE · say it again"
                    : (canRetry ? "TAP · confirm   2X TAP · retry" : "TAP · confirm   2X TAP · cancel")
                presenter.pushModal(GlassTemplates.joatConfirmationPage(
                    spineLeft: sl,
                    spineRight: sr,
                    title: modalTitle,
                    question: prompt,
                    choices: choices,
                    hint: "8 seconds · timeout cancels",
                    menuItems: modalMenu
                ))
            }

        case "confirm.cancel":
            let actionId = object["actionId"] as? String
            if actionId == nil || activeConfirm?.actionId == actionId {
                activeConfirm = nil
                presenter.popModal()
                restoreCurrentBaseSurface()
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
                let (sl, sr) = makeSpine(label: "NAVIGATION")
                presentBaseSurface(GlassTemplates.joatListPage(
                    spineLeft: sl,
                    spineRight: sr,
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
                let domain = (prod["domain"] as? String) ?? (object["domain"] as? String) ?? ""
                if domain == "reminders" {
                    reminderStatusTimer?.cancel()
                    reminderStatusTimer = nil
                    let phase = (prod["phase"] as? String) ?? ""
                    let title = (prod["title"] as? String) ?? "Reminder"
                    let primary = (prod["primary"] as? String) ?? "Reminders"
                    let secondary = (prod["secondary"] as? String) ?? ""
                    let hint = (prod["hint"] as? String) ?? "2x tap: back"
                    if phase == "due",
                       let dueId = prod["reminderDueId"] as? String,
                       let attemptId = prod["reminderDueAttemptId"] as? String,
                       let gen = Self.intValue(prod["reminderDueGeneration"]) {
                        activeReminderDue = (id: dueId, attemptId: attemptId, generation: gen)
                        emitUplink("reminder_due.ack", [
                            "reminderDueId": dueId,
                            "reminderDueAttemptId": attemptId,
                            "generation": gen,
                            "outcome": "accepted",
                        ])
                        activeReaderTitle = "REMINDERS · DUE"
                        surfaceMode = .detailCard
                        let (sl, sr) = makeSpine(label: "REMINDER DUE")
                        presentBaseSurface(GlassTemplates.joatReaderPage(
                            spineLeft: sl,
                            spineRight: sr,
                            body: "REMINDER · \(title)\n\(primary)\n\n\(secondary)",
                            hint: hint,
                            menuItems: buildHomeMenu()
                        ))
                    } else {
                        activeReminderDue = nil
                        activeReaderTitle = "REMINDERS · STATUS"
                        surfaceMode = .detailCard
                        let (sl, sr) = makeSpine(label: "REMINDERS")
                        presentBaseSurface(GlassTemplates.joatReaderPage(
                            spineLeft: sl,
                            spineRight: sr,
                            body: "\(primary)\n\(title)\n\n\(secondary)",
                            hint: hint,
                            menuItems: buildHomeMenu()
                        ))
                        if phase != "verifying" {
                            let work = DispatchWorkItem { [weak self] in
                                guard let self else { return }
                                self.reminderStatusTimer = nil
                                if case .detailCard = self.surfaceMode,
                                   self.activeReaderTitle == "REMINDERS · STATUS" {
                                    self.surfaceMode = .home
                                    self.renderHome(force: true)
                                }
                            }
                            reminderStatusTimer = work
                            DispatchQueue.main.asyncAfter(deadline: .now() + 5.0, execute: work)
                        }
                    }
                } else {
                    homePanels["pomodoro"] = ["tab": "pomodoro", "pomodoro": prod]
                    if case .home = surfaceMode {
                        renderHome(force: false)
                    }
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

    private func formattedNotificationHeader(_ card: [String: Any]) -> String {
        let sender = (card["sender"] as? String) ?? ""
        let app = (card["app"] as? String) ?? ""
        let rawTitle = (card["title"] as? String) ?? ""
        if !sender.isEmpty && !app.isEmpty && sender.lowercased() != app.lowercased() {
            return "\(sender) · \(app)"
        }
        if !sender.isEmpty { return sender }
        if !rawTitle.isEmpty { return rawTitle }
        if !app.isEmpty { return app }
        return "Alert"
    }

    // MARK: - Spine & Timekeeping Helpers

    private func currentClockString(now: Date = Date()) -> String {
        let cal = Calendar.current
        let h24 = cal.component(.hour, from: now)
        let m = cal.component(.minute, from: now)
        let h12 = h24 % 12 == 0 ? 12 : h24 % 12
        return String(format: "%d:%02d", h12, m)
    }

    private func scheduleSpineClockTick() {
        spineClockTimer?.cancel()
        let now = Date()
        let sec = Calendar.current.component(.second, from: now)
        let delay = max(1.0, Double(60 - sec) + 0.05)
        let work = DispatchWorkItem { [weak self] in
            guard let self, self.session.isReady else { return }
            self.scheduleSpineClockTick()
            if case .home = self.surfaceMode {
                self.renderHome(force: false)
            }
        }
        spineClockTimer = work
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
    }

    private func spineLabel(from title: String) -> String {
        let first = title.components(separatedBy: " · ").first?.trimmingCharacters(in: .whitespacesAndNewlines) ?? title
        return first.isEmpty ? "JOAT" : first.uppercased()
    }

    private func activeActivityChips() -> [String] {
        var chips: [String] = []
        if let pomo = homePanels["pomodoro"]?["pomodoro"] as? [String: Any],
           (pomo["running"] as? Bool) == true,
           let remMs = (pomo["remainingMs"] as? NSNumber)?.doubleValue, remMs > 0 {
            let mins = max(1, Int(ceil(remMs / 60_000.0)))
            let phase = (pomo["phase"] as? String) == "break" ? "Break" : "Focus"
            chips.append("\(phase) \(mins)m")
        }
        if !navGeometry.isEmpty, navTotalM > 0, case .navigation = surfaceMode {
            // Navigation already shows remaining distance on its own pod.
        } else if !navGeometry.isEmpty, navTotalM > 0 {
            chips.append("→ \(formatNavigationDistance(max(0, navTotalM - navProgressM)))")
        }
        return chips
    }

    private func makeSpine(label: String) -> (left: Data, right: Data) {
        G2HudRasterizer.shared.renderHeaderSpine(
            clock: currentClockString(),
            label: label,
            activities: activeActivityChips(),
            micOpen: micIsCurrentlyOpen,
            battery: nil,
            charging: false
        )
    }

    /// Pixel-measured single-line truncation matching `OverviewText.ts` `fitBand` so firmware
    /// never wraps a right-pane label (`92px`) or value (`318px`) onto a second row.
    private static func fitPaneLine(_ raw: String, maxWidth: Int) -> String {
        let single = raw.split(whereSeparator: { $0.isWhitespace || $0.isNewline }).joined(separator: " ")
        guard !single.isEmpty else { return "" }
        return G2FirmwareText.fitOneLine(single, maxWidth: maxWidth)
    }

    /// Exact port of `HudPresenter.parseMessageDraft` (`HudPresenter.ts:437-448`).
    static func parseMessageDraft(_ prompt: String) -> (question: String, body: String)? {
        let trimmed = prompt.trimmingCharacters(in: .whitespacesAndNewlines)
        func stripQuotes(_ raw: String) -> String? {
            if raw.hasPrefix("“") && raw.hasSuffix("”") && raw.count >= 2 {
                return String(raw.dropFirst().dropLast()).trimmingCharacters(in: .whitespacesAndNewlines)
            }
            if raw.hasPrefix("\"") && raw.hasSuffix("\"") && raw.count >= 2 {
                return String(raw.dropFirst().dropLast()).trimmingCharacters(in: .whitespacesAndNewlines)
            }
            return nil
        }
        if trimmed.hasPrefix("Send to "), let qMark = trimmed.range(of: "? ") {
            let recipient = String(trimmed[trimmed.index(trimmed.startIndex, offsetBy: 8)..<qMark.lowerBound])
                .trimmingCharacters(in: .whitespacesAndNewlines)
            var rest = String(trimmed[qMark.upperBound...]).trimmingCharacters(in: .whitespacesAndNewlines)
            if rest.hasPrefix("(reviewed) ") {
                rest = String(rest.dropFirst("(reviewed) ".count)).trimmingCharacters(in: .whitespacesAndNewlines)
            }
            if !recipient.isEmpty, let body = stripQuotes(rest), !body.isEmpty {
                return (question: "What do you want to say to \(recipient)?", body: body)
            }
        }
        for verb in ["Reply", "Email"] {
            let prefix = "\(verb) ("
            if trimmed.hasPrefix(prefix),
               let closeParen = trimmed.range(of: ") to "),
               let qMark = trimmed.range(of: "? ", range: closeParen.upperBound..<trimmed.endIndex) {
                let account = String(trimmed[trimmed.index(trimmed.startIndex, offsetBy: prefix.count)..<closeParen.lowerBound])
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                let recipient = String(trimmed[closeParen.upperBound..<qMark.lowerBound])
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                var rest = String(trimmed[qMark.upperBound...]).trimmingCharacters(in: .whitespacesAndNewlines)
                if rest.hasPrefix("(reviewed) ") {
                    rest = String(rest.dropFirst("(reviewed) ".count)).trimmingCharacters(in: .whitespacesAndNewlines)
                }
                if !account.isEmpty, !recipient.isEmpty, let body = stripQuotes(rest), !body.isEmpty {
                    return (question: "\(verb) (\(account)) to \(recipient)?", body: body)
                }
            }
        }
        return nil
    }

    private func currentUnderlayTitle() -> String {
        switch surfaceMode {
        case .home:
            return "JOAT"
        case .liveVoiceAndNotes:
            return lastQuickNotesMode ? "QUICKNOTES" : "JOAT"
        case .list(let title, _, _, _):
            return spineLabel(from: title)
        case .detailCard:
            return spineLabel(from: activeReaderTitle.isEmpty ? "JOAT" : activeReaderTitle)
        case .navigation:
            return "NAVIGATION"
        case .agentTerminal:
            return terminalLaneKey.isEmpty ? "AGENT TERMINAL" : terminalLaneKey.uppercased()
        case .prompt(_, _, let ownerKind, _):
            return ownerKind.isEmpty ? "JOAT" : ownerKind.uppercased()
        }
    }

    private func homeTabSpecs() -> [(key: String, label: String)] {
        homeTabOrder.map { (key: $0, label: homeTabDisplayName($0)) }
    }

    private func underlayClippedImages(clipTop: Int?, clipBottom: Int?, dim: Bool) -> [G2ImageContainerSpec] {
        switch surfaceMode {
        case .home:
            let dateStr = Self.homeDateFormatter.string(from: Date())
            let weatherStr = "\(ambientTemp) \(ambientCond)".trimmingCharacters(in: .whitespaces)
            let unreadCount = max(ambientUnread, homeNotificationsCount)
            let (topBMP, botBMP) = G2HudRasterizer.shared.renderHomeStaticTiles(
                date: dateStr,
                weather: weatherStr,
                unread: unreadCount,
                tabs: homeTabSpecs(),
                clipTop: clipTop,
                clipBottom: clipBottom,
                dim: dim
            )
            return [
                G2ImageContainerSpec(id: 19, name: "home-top", x: 0, y: 24, width: 150, height: 92, bmp4Data: topBMP),
                G2ImageContainerSpec(id: 20, name: "home-bot", x: 18, y: 116, width: 132, height: 138, bmp4Data: botBMP),
            ]
        case .list(let title, _, _, _):
            let upper = title.uppercased()
            if activeReminderCardDict != nil || (upper.hasPrefix("REMINDERS") && !upper.contains("SETUP")) {
                let remBMP = G2HudRasterizer.shared.renderReminderCard(
                    from: activeReminderCardDict,
                    clipTop: clipTop,
                    clipBottom: clipBottom,
                    dim: dim
                )
                return [
                    G2ImageContainerSpec(id: 19, name: "rem-card", x: 0, y: 35, width: 288, height: 144, bmp4Data: remBMP),
                ]
            }
            return []
        case .navigation:
            guard navGeometry.count >= 2 else { return [] }
            let geomPairs = navGeometry.map { (lat: $0.latitude, lon: $0.longitude) }
            let fixPair = navLastFixPoint.map { (lat: $0.latitude, lon: $0.longitude) }
            let (turnBMP, mapBMP) = G2HudRasterizer.shared.renderNavigationTiles(
                maneuver: navManeuver,
                mode: navMode,
                geometry: geomPairs,
                position: fixPair,
                heading: navHeading,
                speedMps: navSpeedMps,
                progressM: navProgressM,
                maneuverAlongM: navManeuverAlongM,
                maneuverLabel: navManeuverLabel ?? navigationStreetLabel(navViewTitle),
                clipTop: clipTop,
                clipBottom: clipBottom,
                dim: dim
            )
            return [
                G2ImageContainerSpec(id: 25, name: "nav-turn", x: 16, y: 38, width: 56, height: 56, bmp4Data: turnBMP),
                G2ImageContainerSpec(id: 20, name: "nav-map", x: 296, y: 56, width: 264, height: 144, bmp4Data: mapBMP),
            ]
        default:
            return []
        }
    }

    private static func notificationAge(atMs: Double, nowMs: Double = Date().timeIntervalSince1970 * 1000.0) -> String {
        let sec = max(0, (nowMs - atMs) / 1000.0)
        if sec < 60 { return "Now" }
        if sec < 3600 { return "\(Int(sec / 60))m ago" }
        if sec < 86_400 { return "\(Int(sec / 3600))h ago" }
        return "\(Int(sec / 86_400))d ago"
    }

    private func popupState(fromCard card: [String: Any], browsing: Bool) -> NotificationPopupState {
        let id = (card["id"] as? String) ?? (card["traceId"] as? String) ?? ""
        let app = ((card["app"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let sender = ((card["sender"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let body = (((card["body"] as? String) ?? (card["summary"] as? String) ?? ""))
            .split(whereSeparator: { $0.isWhitespace || $0.isNewline }).joined(separator: " ")
        let atMs = (card["at"] as? NSNumber)?.doubleValue ?? (Date().timeIntervalSince1970 * 1000.0)
        return NotificationPopupState(
            id: id,
            app: app.isEmpty ? "Notification" : app,
            sender: sender,
            body: body.isEmpty ? " " : body,
            atMs: atMs,
            browsing: browsing
        )
    }

    private func popupStateFromRenderedText(traceId: String, rawText: String) -> NotificationPopupState {
        if !traceId.isEmpty,
           let matched = homeNotificationCards.first(where: {
               (($0["id"] as? String) ?? ($0["traceId"] as? String) ?? "").lowercased() == traceId.lowercased()
           }) {
            return popupState(fromCard: matched, browsing: false)
        }
        let lines = rawText.components(separatedBy: "\n")
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
        let rawHead = (lines.first ?? "").replacingOccurrences(of: "^!!\\s*", with: "", options: .regularExpression)
        let parts = rawHead.components(separatedBy: " · ")
        let app: String
        let sender: String
        if parts.count > 1 {
            app = (parts.last ?? "").replacingOccurrences(of: "\\s*\\(\\d+\\)$", with: "", options: .regularExpression)
            sender = parts.first ?? ""
        } else {
            app = "Notification"
            sender = rawHead
        }
        let body = lines.dropFirst().joined(separator: " ")
        return NotificationPopupState(
            id: traceId,
            app: app.isEmpty ? "Notification" : app,
            sender: body.isEmpty ? "" : sender,
            body: body.isEmpty ? rawHead : body,
            atMs: Date().timeIntervalSince1970 * 1000.0,
            browsing: false
        )
    }

    private func renderActiveNotificationCard() {
        guard let popup = activeNotificationPopup else { return }
        let idx = homeNotificationCards.firstIndex {
            let cid = (($0["id"] as? String) ?? ($0["traceId"] as? String) ?? "").lowercased()
            return !popup.id.isEmpty && cid == popup.id.lowercased()
        } ?? 0
        let count = max(1, homeNotificationCards.count)
        let age = Self.notificationAge(atMs: popup.atMs)
        let meta = count > 1 ? "\(age) · \(idx + 1)/\(count)" : age
        let senderAndBody = popup.sender.isEmpty ? popup.body : "\(popup.sender): \(popup.body)"
        let (sl, sr) = makeSpine(label: currentUnderlayTitle())
        presenter.present(GlassTemplates.joatNotificationCard(
            spineLeft: sl,
            spineRight: sr,
            app: popup.app,
            meta: meta,
            senderAndBody: senderAndBody,
            underlay: currentBasePageSpec,
            underlayImagesForClipTop: { [weak self] clipTop in
                self?.underlayClippedImages(clipTop: clipTop, clipBottom: nil, dim: true) ?? []
            },
            menuItems: buildHomeMenu()
        ))
    }

    private func armNotificationAutoHideTimer() {
        notificationCardTimer?.cancel()
        notificationCardTimer = nil
        guard let popup = activeNotificationPopup, !popup.browsing else { return }
        let expectedId = popup.id
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.notificationCardTimer = nil
            if self.activeNotificationPopup?.id == expectedId {
                self.dismissNotificationPopupIfActive(restoreUnderlying: true, acknowledge: false)
            }
        }
        notificationCardTimer = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 5.0, execute: work)
    }

    private func presentTransientNotificationPopup(traceId: String, rawText: String) {
        activeNotificationPopup = popupStateFromRenderedText(traceId: traceId, rawText: rawText)
        renderActiveNotificationCard()
        armNotificationAutoHideTimer()
    }

    /// Home's Notifications tab: opens the newest unread card floating over dimmed Home (`HudPresenter.ts:2238`).
    private func browseNotifications() {
        guard let first = homeNotificationCards.first else {
            return
        }
        activeNotificationPopup = popupState(fromCard: first, browsing: true)
        notificationCardTimer?.cancel()
        notificationCardTimer = nil
        renderActiveNotificationCard()
    }

    /// Tap on a floating NotificationCard: marks it read, steps to the next unread, or closes (`HudPresenter.ts:2366`).
    private func tapNotificationCard() {
        guard let popup = activeNotificationPopup else { return }
        if !popup.id.isEmpty {
            homeNotificationCards.removeAll {
                (($0["id"] as? String) ?? ($0["traceId"] as? String) ?? "").lowercased() == popup.id.lowercased()
            }
            homeNotificationsCount = homeNotificationCards.count
            emitUplink("input", ["event": ["containerName": "notification-dismiss", "traceId": popup.id]])
        }
        if let next = homeNotificationCards.first {
            activeNotificationPopup = popupState(fromCard: next, browsing: popup.browsing)
            renderActiveNotificationCard()
            armNotificationAutoHideTimer()
        } else {
            dismissNotificationPopupIfActive(restoreUnderlying: true, acknowledge: false)
        }
    }

    /// Double-tap on NotificationCard: marks shown & remaining unread read and restores underlying page (`HudPresenter.ts:2394`).
    private func dismissAllNotificationCards() {
        notificationCardTimer?.cancel()
        notificationCardTimer = nil
        guard let popup = activeNotificationPopup else { return }
        activeNotificationPopup = nil
        var seen = Set<String>()
        var ids: [String] = []
        if !popup.id.isEmpty {
            seen.insert(popup.id.lowercased())
            ids.append(popup.id)
        }
        for card in homeNotificationCards {
            let cid = (card["id"] as? String) ?? (card["traceId"] as? String) ?? ""
            if !cid.isEmpty, seen.insert(cid.lowercased()).inserted {
                ids.append(cid)
            }
        }
        homeNotificationCards.removeAll()
        homeNotificationsCount = 0
        for id in ids {
            emitUplink("input", ["event": ["containerName": "notification-dismiss", "traceId": id]])
        }
        restoreCurrentBaseSurface()
    }

    private func dismissNotificationPopupIfActive(restoreUnderlying: Bool, acknowledge: Bool = false) {
        notificationCardTimer?.cancel()
        notificationCardTimer = nil
        guard let popup = activeNotificationPopup else { return }
        activeNotificationPopup = nil
        if acknowledge && !popup.id.isEmpty {
            homeNotificationCards.removeAll {
                (($0["id"] as? String) ?? ($0["traceId"] as? String) ?? "").lowercased() == popup.id.lowercased()
            }
            homeNotificationsCount = homeNotificationCards.count
            emitUplink("input", ["event": ["containerName": "notification-dismiss", "traceId": popup.id]])
        }
        if restoreUnderlying && activeConfirm == nil && activePrompt == nil && !activeConversationOverlay {
            restoreCurrentBaseSurface()
        }
    }

    private func renderAssistantConversationOverlay() {
        guard activeConversationOverlay else { return }
        let (sl, sr) = makeSpine(label: currentUnderlayTitle())
        // Normal JOAT replies carry NO gesture footer inside the box (`AssistantConversationSurface.ts:110-112`).
        let footer: String? = {
            if conversationContinuePrompt { return "Continue?" }
            if let t = activeToolTitle {
                return ">> \(t): \(activeToolStep ?? "Working…")"
            }
            return nil
        }()
        let turns = conversationTurns.isEmpty ? [("assistant", "Listening…")] : conversationTurns
        presenter.present(GlassTemplates.joatAssistantConversation(
            spineLeft: sl,
            spineRight: sr,
            turns: turns,
            state: conversationState,
            showListeningGlyph: false,
            scrollFromTail: conversationScrollFromTail,
            footerText: footer,
            underlay: currentBasePageSpec,
            underlayImagesForClipBottom: { [weak self] clipBottom in
                self?.underlayClippedImages(clipTop: nil, clipBottom: clipBottom, dim: false) ?? []
            },
            menuItems: buildHomeMenu()
        ))
    }

    /// Stage 1 Messages/Mail/capability reply draft in JOAT's floating box (`HudPresenter.ts:1522-1530`).
    private func renderPromptReplyCard() {
        guard let p = activePrompt else { return }
        var turns: [(role: String, text: String)] = [("assistant", p.question)]
        let spoken = activePromptPartial.trimmingCharacters(in: .whitespacesAndNewlines)
        if !spoken.isEmpty {
            turns.append(("user", spoken))
        }
        let (sl, sr) = makeSpine(label: currentUnderlayTitle())
        presenter.present(GlassTemplates.joatAssistantConversation(
            spineLeft: sl,
            spineRight: sr,
            turns: turns,
            state: "ready",
            showListeningGlyph: spoken.isEmpty,
            footerText: "tap: review · 2x tap: cancel",
            underlay: currentBasePageSpec,
            underlayImagesForClipBottom: { [weak self] clipBottom in
                self?.underlayClippedImages(clipTop: nil, clipBottom: clipBottom, dim: false) ?? []
            },
            menuItems: buildHomeMenu()
        ))
    }

    private func restoreCurrentBaseSurface() {
        switch surfaceMode {
        case .home:
            renderHome(force: false)
        case .liveVoiceAndNotes:
            renderLiveVoiceAndNotes()
        case .navigation:
            renderNavigation()
        case .agentTerminal:
            renderAgentTerminal()
        case .list(let title, let selectable, _, _):
            let upper = title.uppercased()
            let (sl, sr) = makeSpine(label: spineLabel(from: title))
            if activeReminderCardDict != nil || (upper.hasPrefix("REMINDERS") && !upper.contains("SETUP")) {
                let remBMP4 = G2HudRasterizer.shared.renderReminderCard(from: activeReminderCardDict)
                presentBaseSurface(GlassTemplates.joatRemindersSplitPage(
                    spineLeft: sl,
                    spineRight: sr,
                    reminderCardBMP4: remBMP4,
                    items: activeListItems,
                    hint: "tap: done · 2x tap: home",
                    menuItems: buildHomeMenu()
                ))
            } else if upper.hasPrefix("POMODORO") {
                let (tkDim, tkBright) = composeTimekeepingCard(from: homePanels["pomodoro"]?["pomodoro"] as? [String: Any])
                presentBaseSurface(GlassTemplates.joatTimekeepingSplitPage(
                    spineLeft: sl,
                    spineRight: sr,
                    dimText: tkDim,
                    brightText: tkBright,
                    items: activeListItems.isEmpty ? ["Start focus"] : activeListItems,
                    hint: "tap: choose · 2x tap: back",
                    menuItems: buildHomeMenu()
                ))
            } else {
                presentBaseSurface(GlassTemplates.joatListPage(
                    spineLeft: sl,
                    spineRight: sr,
                    items: activeListItems,
                    hint: "2x tap: home",
                    selectable: selectable,
                    menuItems: buildHomeMenu()
                ))
            }
        case .detailCard:
            let label = spineLabel(from: activeReaderTitle.isEmpty ? "JOAT" : activeReaderTitle)
            let (sl, sr) = makeSpine(label: label)
            let upper = activeReaderTitle.uppercased()
            let isSavedQN = upper == "QUICKNOTES · NOTE" || upper == "QUICKNOTES · DETAIL"
            presentBaseSurface(GlassTemplates.joatReaderPage(
                spineLeft: sl,
                spineRight: sr,
                body: activeListPreview ?? "",
                hint: "2x tap: back",
                menuItems: isSavedQN ? buildSavedQuickNoteMenu() : buildHomeMenu()
            ))
        case .prompt:
            surfaceMode = .home
            renderHome(force: false)
        }
    }

    /// Dominant G2 4-mic hardware speaker role (`"self"` / `"other"` / `"unknown"`) over
    /// the recent speech window ending at `endingAt`.
    func dominantSpeakerRole(endingAt: Date = Date(), window: TimeInterval = 1.6) -> (role: String, selfFrames: Int, otherFrames: Int) {
        let cutoff = endingAt.addingTimeInterval(-max(0.2, window))
        var selfCount = 0
        var otherCount = 0
        for sample in recentSpeakerSamples where sample.at >= cutoff && sample.at <= endingAt.addingTimeInterval(0.25) {
            if sample.role == "self" { selfCount += 1 }
            else if sample.role == "other" { otherCount += 1 }
        }
        if selfCount == 0 && otherCount == 0 {
            return ("unknown", 0, 0)
        }
        if selfCount >= otherCount {
            return ("self", selfCount, otherCount)
        }
        return ("other", selfCount, otherCount)
    }

    private static func formatClockDuration(_ ms: Double) -> String {
        let totalSec = max(0, Int((ms + 500) / 1000.0))
        let hours = totalSec / 3600
        let mins = (totalSec % 3600) / 60
        let secs = totalSec % 60
        if hours > 0 {
            return String(format: "%d:%02d:%02d", hours, mins, secs)
        }
        return String(format: "%02d:%02d", mins, secs)
    }

    private static func formatEndClock(_ endsAtUnixMs: Double) -> String {
        let df = DateFormatter()
        df.locale = Locale(identifier: "en_US")
        df.dateFormat = "h:mm a"
        return df.string(from: Date(timeIntervalSince1970: endsAtUnixMs / 1000.0))
    }

    private static func progressBar(fraction: Double, width: Int) -> String {
        let unit = max(1, G2FirmwareText.width("━"))
        let cells = max(1, width / unit)
        let clamped = max(0.0, min(1.0, fraction))
        let filled = Int((clamped * Double(cells)).rounded())
        return String(repeating: "━", count: filled) + String(repeating: "─", count: max(0, cells - filled))
    }

    private static func secondaryClocksLine(pomo: [String: Any], activeMode: String, nowMs: Double) -> String {
        var badges: [String] = []
        let phase = (pomo["phase"] as? String) ?? "idle"
        let running = (pomo["running"] as? Bool) ?? false
        if activeMode != "pomodoro" && phase != "idle" && phase != "timer" {
            let rem = (pomo["remainingMs"] as? NSNumber)?.doubleValue
                ?? ((pomo["endsAtUnixMs"] as? NSNumber).map { max(0, $0.doubleValue - nowMs) })
                ?? 0
            let mins = max(1, Int(ceil(rem / 60_000.0)))
            let word = phase == "focus" ? "Focus" : "Break"
            badges.append(running ? "\(word) \(mins)m" : "\(word) \(mins)m ⏸")
        }
        if activeMode != "timer", let t = pomo["timer"] as? [String: Any], (t["active"] as? Bool) == true {
            let rem = (t["remainingMs"] as? NSNumber)?.doubleValue ?? 0
            badges.append("Timer \(formatClockDuration(rem))")
        }
        if activeMode != "stopwatch", let sw = pomo["stopwatch"] as? [String: Any], (sw["active"] as? Bool) == true {
            let elapsed = (sw["elapsedMs"] as? NSNumber)?.doubleValue ?? 0
            badges.append("SW \(formatClockDuration(elapsed))")
        }
        return badges.isEmpty ? "" : "Also: \(badges.joined(separator: " · "))"
    }

    /// Exact 1:1 port of `TimekeepingCard.ts` (`pomodoro`, `timer`, and `stopwatch` modes).
    private func composeTimekeepingCard(from pomo: [String: Any]?) -> (dim: String, bright: String) {
        let w = 240
        let nowMs = Date().timeIntervalSince1970 * 1000.0
        guard let pomo else {
            return (
                [
                    G2FirmwareText.fitOneLine("● Pomo ○ Timer ○ Watch", maxWidth: w),
                    "READY · 25M FOCUS", "", "", "○ ○ ○ ○", "",
                ].joined(separator: "\n"),
                "25:00\n\(Self.progressBar(fraction: 0, width: w))"
            )
        }
        let phase = (pomo["phase"] as? String) ?? "idle"
        let mode = (pomo["mode"] as? String) ?? (phase == "timer" ? "timer" : "pomodoro")
        let topMode = G2FirmwareText.fitOneLine(
            "\(mode == "pomodoro" ? "●" : "○") Pomo \(mode == "timer" ? "●" : "○") Timer \(mode == "stopwatch" ? "●" : "○") Watch",
            maxWidth: w
        )
        let also = Self.secondaryClocksLine(pomo: pomo, activeMode: mode, nowMs: nowMs)

        if mode == "stopwatch" {
            let sw = pomo["stopwatch"] as? [String: Any]
            let swActive = (sw?["active"] as? Bool) ?? false
            let swRunning = (sw?["running"] as? Bool) ?? false
            let elapsed = (sw?["elapsedMs"] as? NSNumber)?.doubleValue ?? 0
            let clock = G2FirmwareText.fitOneLine(Self.formatClockDuration(elapsed), maxWidth: w)
            let secFrac = swRunning ? (Double(Int(elapsed / 1000.0) % 60) / 60.0) : (elapsed > 0 ? 1.0 : 0.0)
            let bar = Self.progressBar(fraction: secFrac, width: w)
            let status = swRunning ? "STOPWATCH · RUNNING" : ((swActive && elapsed > 0) ? "STOPWATCH · PAUSED" : "STOPWATCH · READY")
            let laps = (sw?["lapsMs"] as? [NSNumber])?.map(\.doubleValue) ?? []
            let lapCount = (sw?["lapCount"] as? Int) ?? laps.count
            let lapLine1 = !laps.isEmpty
                ? "Lap \(lapCount) · \(Self.formatClockDuration(laps[0]))"
                : (swRunning ? "Tap Lap to split" : "Count-up & laps")
            let lapLine2 = !also.isEmpty ? also : (laps.count > 1 ? "Lap \(max(1, lapCount - 1)) · \(Self.formatClockDuration(laps[1]))" : "")
            return (
                [
                    topMode,
                    G2FirmwareText.fitOneLine(status, maxWidth: w),
                    "", "",
                    G2FirmwareText.fitOneLine(lapLine1, maxWidth: w),
                    lapLine2.isEmpty ? "" : G2FirmwareText.fitOneLine(lapLine2, maxWidth: w),
                ].joined(separator: "\n"),
                "\(clock)\n\(bar)"
            )
        }

        if mode == "timer" {
            let t = pomo["timer"] as? [String: Any]
            let legacyTimer = (t == nil && phase == "timer")
            let active = (t?["active"] as? Bool) ?? legacyTimer
            let running = (t?["running"] as? Bool) ?? (legacyTimer && ((pomo["running"] as? Bool) ?? false))
            let lengthMs = (t?["lengthMs"] as? NSNumber)?.doubleValue ?? (legacyTimer ? ((pomo["lengthMs"] as? NSNumber)?.doubleValue ?? 300_000) : 300_000)
            let remMs = (t?["remainingMs"] as? NSNumber)?.doubleValue ?? (legacyTimer ? ((pomo["remainingMs"] as? NSNumber)?.doubleValue ?? lengthMs) : lengthMs)
            let endsAt = (t?["endsAtUnixMs"] as? NSNumber)?.doubleValue ?? (legacyTimer ? (pomo["endsAtUnixMs"] as? NSNumber)?.doubleValue : nil)
            let clock = G2FirmwareText.fitOneLine(Self.formatClockDuration(active ? remMs : lengthMs), maxWidth: w)
            let fraction = (active && lengthMs > 0) ? max(0, min(1, 1.0 - remMs / lengthMs)) : 0
            let bar = Self.progressBar(fraction: fraction, width: w)
            let subhead = running ? "COUNTDOWN · RUNNING" : (active ? "COUNTDOWN · PAUSED" : "READY · \(Self.formatClockDuration(lengthMs))")
            let metaLine = (running && endsAt != nil)
                ? "Ends \(Self.formatEndClock(endsAt!))"
                : (active ? "Paused" : "Pick preset or Start")
            return (
                [
                    topMode,
                    G2FirmwareText.fitOneLine(subhead, maxWidth: w),
                    "", "",
                    G2FirmwareText.fitOneLine(metaLine, maxWidth: w),
                    also.isEmpty ? "" : G2FirmwareText.fitOneLine(also, maxWidth: w),
                ].joined(separator: "\n"),
                "\(clock)\n\(bar)"
            )
        }

        // Pomodoro mode
        let running = (pomo["running"] as? Bool) ?? false
        let lengthMs = (pomo["lengthMs"] as? NSNumber)?.doubleValue ?? (25 * 60_000)
        let idle = (phase == "idle" || phase == "timer")
        let remainingMs = idle ? lengthMs : ((pomo["remainingMs"] as? NSNumber)?.doubleValue ?? lengthMs)
        let clock = G2FirmwareText.fitOneLine(Self.formatClockDuration(remainingMs), maxWidth: w)
        let fraction = (!idle && lengthMs > 0) ? max(0, min(1, 1.0 - remainingMs / lengthMs)) : 0
        let bar = Self.progressBar(fraction: fraction, width: w)
        let completed = (pomo["completed"] as? Int) ?? 0
        let blocksPerSet = (pomo["blocksPerSet"] as? Int) ?? 4
        let dots = (0..<blocksPerSet).map { $0 < completed ? "●" : "○" }.joined(separator: blocksPerSet > 6 ? "" : " ")
        let subhead: String = {
            if idle { return "READY · \(max(1, Int((lengthMs / 60_000.0).rounded())))M FOCUS" }
            if phase == "focus" { return "\(running ? "FOCUS" : "PAUSED") · \(min(blocksPerSet, completed + 1)) OF \(blocksPerSet)" }
            if phase == "long_break" { return running ? "LONG BREAK" : "PAUSED · LONG BREAK" }
            return running ? "SHORT BREAK" : "PAUSED · BREAK"
        }()
        let endsAt = (pomo["endsAtUnixMs"] as? NSNumber)?.doubleValue
        let line6 = !also.isEmpty ? also : ((running && endsAt != nil) ? "Ends \(Self.formatEndClock(endsAt!))" : "")
        return (
            [
                topMode,
                G2FirmwareText.fitOneLine(subhead, maxWidth: w),
                "", "",
                G2FirmwareText.fitOneLine(dots, maxWidth: w),
                line6.isEmpty ? "" : G2FirmwareText.fitOneLine(line6, maxWidth: w),
            ].joined(separator: "\n"),
            "\(clock)\n\(bar)"
        )
    }

    private func formatNavigationDistance(_ meters: Double) -> String {
        let m = max(0, meters)
        let ft = m * 3.280839895
        if ft < 20 { return "now" }
        if ft < 200 { return "\(Int((ft / 10).rounded()) * 10) ft" }
        if ft < 975 { return "\(Int((ft / 50).rounded()) * 50) ft" }
        let mi = m / 1609.344
        return mi < 10 ? String(format: "%.1f mi", mi) : "\(Int(mi.rounded())) mi"
    }

    private func navigationStreetLabel(_ instruction: String) -> String {
        let compact = instruction.split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
        let markers = [" onto ", " on to ", " into ", " toward ", " towards ", " at ", " to ", " on "]
        let lower = compact.lowercased()
        for m in markers {
            if let r = lower.range(of: m) {
                let tail = String(compact[r.upperBound...]).trimmingCharacters(in: CharacterSet(charactersIn: ". "))
                if !tail.isEmpty { return String(tail.prefix(28)) }
            }
        }
        return String(compact.prefix(28))
    }

    private func renderHome(force: Bool) {
        if force { presenter.reset() }
        let activeKey = homeTabOrder[safe: activeHomeTabIndex] ?? "notifications"
        let dateStr = Self.homeDateFormatter.string(from: Date())
        let weatherStr = "\(ambientTemp) \(ambientCond)".trimmingCharacters(in: .whitespaces)
        let unreadCount = max(ambientUnread, homeNotificationsCount)

        let (spineL, spineR) = makeSpine(label: "JOAT")
        let (homeTop, homeBot) = G2HudRasterizer.shared.renderHomeStaticTiles(
            date: dateStr,
            weather: weatherStr,
            unread: unreadCount,
            tabs: homeTabSpecs()
        )

        var paneLabels: [String] = []
        var paneValues: [String] = []
        if activeKey == "notifications" {
            if homeNotificationCards.isEmpty {
                paneLabels = ["", ""]
                paneValues = ["No new notifications", "tap: open notifications"]
            } else {
                for card in homeNotificationCards.prefix(7) {
                    let app = ((card["app"] as? String) ?? "").trimmingCharacters(in: .whitespaces)
                    let sender = ((card["sender"] as? String) ?? "").trimmingCharacters(in: .whitespaces)
                    let body = (((card["body"] as? String) ?? (card["summary"] as? String) ?? ""))
                        .split(whereSeparator: { $0.isWhitespace || $0.isNewline }).joined(separator: " ")
                    paneLabels.append(Self.fitPaneLine(app, maxWidth: 92))
                    paneValues.append(Self.fitPaneLine(sender.isEmpty ? body : "\(sender): \(body)", maxWidth: 318))
                }
                paneLabels.append("")
                paneValues.append("tap: read")
            }
        } else if activeKey == "pomodoro", let pomo = homePanels["pomodoro"]?["pomodoro"] as? [String: Any] {
            let mode = (pomo["mode"] as? String) ?? "pomodoro"
            if mode == "stopwatch", let sw = pomo["stopwatch"] as? [String: Any], (sw["active"] as? Bool) == true {
                let elapsed = (sw["elapsedMs"] as? NSNumber)?.doubleValue ?? 0
                let running = (sw["running"] as? Bool) ?? false
                let lapCount = (sw["lapCount"] as? Int) ?? ((sw["lapsMs"] as? [Any])?.count ?? 0)
                paneLabels = ["Watch"]
                paneValues = [Self.fitPaneLine("\(Self.formatClockDuration(elapsed))\(running ? "" : " · paused")", maxWidth: 318)]
                if lapCount > 0 {
                    paneLabels.append("Laps")
                    paneValues.append("\(lapCount) recorded")
                }
            } else if mode == "timer", let t = pomo["timer"] as? [String: Any], (t["active"] as? Bool) == true {
                let lengthMs = (t["lengthMs"] as? NSNumber)?.doubleValue ?? 300_000
                let remMs = (t["remainingMs"] as? NSNumber)?.doubleValue ?? lengthMs
                let running = (t["running"] as? Bool) ?? false
                let fraction = lengthMs > 0 ? max(0, min(1, 1.0 - remMs / lengthMs)) : 0
                paneLabels = ["Timer", "Left", ""]
                paneValues = [
                    "Countdown",
                    Self.fitPaneLine("\(Self.formatClockDuration(remMs))\(running ? "" : " · paused")", maxWidth: 318),
                    Self.progressBar(fraction: fraction, width: 318),
                ]
            } else {
                let phase = (pomo["phase"] as? String) ?? "idle"
                let running = (pomo["running"] as? Bool) ?? false
                let lengthMs = (pomo["lengthMs"] as? NSNumber)?.doubleValue ?? (25 * 60_000)
                let remMs = (pomo["remainingMs"] as? NSNumber)?.doubleValue ?? lengthMs
                let completed = (pomo["completed"] as? Int) ?? 0
                let sets = (pomo["blocksPerSet"] as? Int) ?? 4
                let minsLeft = max(0, Int(ceil(remMs / 60_000.0)))
                let fraction = lengthMs > 0 ? max(0, min(1, 1.0 - remMs / lengthMs)) : 0
                let bar = Self.progressBar(fraction: fraction, width: 318)
                let dots = (0..<sets).map { $0 < completed ? "●" : "○" }.joined(separator: sets > 6 ? "" : " ")
                let blockLabel = phase == "idle" ? "Ready · \(Int(lengthMs / 60_000)) min focus" : "\(phase.capitalized)\(running ? "" : " · paused")"
                paneLabels = ["Timer", "Left", "", "Cycle"]
                paneValues = [Self.fitPaneLine(blockLabel, maxWidth: 318), "\(minsLeft) min left", bar, Self.fitPaneLine(dots, maxWidth: 318)]
            }
        } else {
            let panel = homePanels[activeKey]
            let rows = panel?["rows"] as? [String] ?? []
            let empty = (panel?["empty"] as? String) ?? "No items"
            if rows.isEmpty {
                paneLabels = ["", ""]
                paneValues = [Self.fitPaneLine(empty, maxWidth: 318), "tap: open"]
            } else {
                for row in rows.prefix(8) {
                    if row.hasPrefix("["), let close = row.firstIndex(of: "]") {
                        let tag = String(row[row.index(after: row.startIndex)..<close]).trimmingCharacters(in: .whitespaces)
                        let rest = String(row[row.index(after: close)...]).trimmingCharacters(in: .whitespaces)
                        paneLabels.append(Self.fitPaneLine(tag, maxWidth: 92))
                        paneValues.append(Self.fitPaneLine(rest, maxWidth: 318))
                    } else {
                        paneLabels.append("")
                        paneValues.append(Self.fitPaneLine(row, maxWidth: 318))
                    }
                }
            }
        }

        // Transient voice receipts live in the hint strip — NEVER mixed into right-pane tab rows.
        let homeHint: String = {
            if let cue = cueBannerText, !cue.isEmpty {
                return Self.fitPaneLine(cue, maxWidth: 572)
            }
            return "tap: open · swipe: tabs · “JOAT …”"
        }()

        presentBaseSurface(GlassTemplates.joatHomeOverview(
            spineLeft: spineL,
            spineRight: spineR,
            homeTop: homeTop,
            homeBot: homeBot,
            activeTabIndex: activeHomeTabIndex,
            paneLabels: paneLabels,
            paneValues: paneValues,
            hint: homeHint,
            menuItems: buildHomeMenu()
        ))
    }

    private func renderLiveVoiceAndNotes() {
        if lastQuickNotesMode {
            let (sl, sr) = makeSpine(label: "QUICKNOTES")
            presentBaseSurface(GlassTemplates.joatReaderPage(
                spineLeft: sl,
                spineRight: sr,
                body: lastVoiceText,
                cueBand: nil,
                hint: lastVoiceHint,
                menuItems: buildQuickNotesMenu()
            ))
            return
        }
        renderAssistantConversationOverlay()
    }

    private func renderNavigation() {
        let menu = [
            G2MenuItemSpec(
                itemId: MenuID.navModeGroup,
                itemName: "Mode: \(navMode.capitalized)",
                checkedIndex: navMode == "cycling" ? 2 : (navMode == "driving" ? 3 : 1),
                subItems: [
                    G2MenuSubItemSpec(itemId: MenuID.navModeWalk, itemName: "Walking"),
                    G2MenuSubItemSpec(itemId: MenuID.navModeCycle, itemName: "Cycling"),
                    G2MenuSubItemSpec(itemId: MenuID.navModeDrive, itemName: "Driving"),
                ]
            ),
            G2MenuItemSpec(itemId: MenuID.navReroute, itemName: "Reroute"),
            G2MenuItemSpec(itemId: MenuID.navEnd, itemName: "End Navigation"),
        ]
        let (sl, sr) = makeSpine(label: "NAVIGATION")
        if navGeometry.count < 2 {
            presentBaseSurface(GlassTemplates.joatReaderPage(
                spineLeft: sl,
                spineRight: sr,
                body: "\(navViewTitle)\n\n\(navViewSecondary)",
                hint: navViewHint,
                menuItems: menu
            ))
            return
        }
        let geomPairs = navGeometry.map { (lat: $0.latitude, lon: $0.longitude) }
        let fixPair = navLastFixPoint.map { (lat: $0.latitude, lon: $0.longitude) }
        let (turnBMP, mapBMP) = G2HudRasterizer.shared.renderNavigationTiles(
            maneuver: navManeuver,
            mode: navMode,
            geometry: geomPairs,
            position: fixPair,
            heading: navHeading,
            speedMps: navSpeedMps,
            progressM: navProgressM,
            maneuverAlongM: navManeuverAlongM,
            maneuverLabel: navManeuverLabel ?? navigationStreetLabel(navViewTitle)
        )
        let remDist = max(0, navTotalM - navProgressM)
        let distStr = formatNavigationDistance(remDist)
        let speedStr = navSpeedMps >= 0.35 ? "\(Int((navSpeedMps * 2.23693629).rounded())) mph" : "0 mph"
        let etaStr = "\(Int(max(1, navEtaMin.rounded()))) min"
        let arrivalDate = Date().addingTimeInterval(max(1, navEtaMin) * 60.0)
        let af = DateFormatter()
        af.locale = Locale(identifier: "en_US")
        af.dateFormat = "h:mm a"
        let progress = navTotalM > 0 ? max(0, min(1, navProgressM / navTotalM)) : 0
        let filled = Int((progress * 8).rounded())
        let bar = String(repeating: "━", count: filled) + String(repeating: "─", count: max(0, 8 - filled))

        presentBaseSurface(GlassTemplates.joatNavigationActive(
            spineLeft: sl,
            spineRight: sr,
            turnBadgeBMP4: turnBMP,
            schematicBMP4: mapBMP,
            maneuverText: navViewSecondary.isEmpty ? navViewTitle : "\(navViewTitle)\n\(navViewSecondary)",
            podLabels: "SPD\nLEFT\nETA",
            podValues: "\(speedStr)\n\(distStr) · \(etaStr)\n\(af.string(from: arrivalDate))\n\(bar)",
            hint: navViewHint,
            menuItems: menu
        ))
    }

    private func renderAgentTerminal() {
        let checked = terminalLaneKey == "codex" ? 2 : (terminalLaneKey == "antigravity" ? 3 : 1)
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
        let headWord = terminalLaneKey.isEmpty ? "AGENT TERMINAL" : terminalLaneKey.uppercased()
        let (sl, sr) = makeSpine(label: headWord)
        presentBaseSurface(GlassTemplates.joatAgentTerminalDeck(
            spineLeft: sl,
            spineRight: sr,
            rosterBar: terminalRoster,
            podDim: terminalPodDim,
            podBright: terminalPodBright,
            podTall: terminalPodTall,
            podApproval: terminalApprovals > 0,
            streamDim: terminalStreamDim,
            streamBright: terminalStreamBright,
            footer: terminalFooter,
            menuItems: menu
        ))
    }

    private func buildHomeMenu() -> [G2MenuItemSpec] {
        [
            G2MenuItemSpec(itemId: MenuID.homeMessages, itemName: "Messages"),
            G2MenuItemSpec(itemId: MenuID.homeMail, itemName: "Mail"),
            G2MenuItemSpec(itemId: MenuID.homeTasks, itemName: "Reminders"),
            G2MenuItemSpec(itemId: MenuID.homeNavigation, itemName: "Navigation"),
            G2MenuItemSpec(itemId: MenuID.homeTerminal, itemName: "Agent Terminal"),
            G2MenuItemSpec(itemId: MenuID.homeQuickNotes, itemName: "QuickNotes"),
            G2MenuItemSpec(itemId: MenuID.homePomodoro, itemName: "Pomodoro"),
        ]
    }

    private func buildQuickNotesMenu() -> [G2MenuItemSpec] {
        let cuesOn = JOATSettings.shared.notes.aiCuesEnabled
        let phoneMic = activeMicSource == "phone"
        var items: [G2MenuItemSpec] = [
            G2MenuItemSpec(itemId: MenuID.qnUndo, itemName: "Undo last input"),
        ]
        if cuesOn {
            items.append(G2MenuItemSpec(itemId: MenuID.qnCuesView, itemName: "AI cues"))
        }
        items.append(G2MenuItemSpec(itemId: MenuID.qnPrep, itemName: "Prep notes"))
        items.append(G2MenuItemSpec(itemId: MenuID.qnSave, itemName: "Save QuickNote"))
        items.append(G2MenuItemSpec(
            itemId: MenuID.qnCuesGroup,
            itemName: "AI Cues Toggle",
            checkedIndex: cuesOn ? 1 : 2,
            subItems: [
                G2MenuSubItemSpec(itemId: MenuID.qnCuesOn, itemName: "AI Cues: ON"),
                G2MenuSubItemSpec(itemId: MenuID.qnCuesOff, itemName: "AI Cues: OFF"),
            ]
        ))
        items.append(G2MenuItemSpec(
            itemId: MenuID.qnMicGroup,
            itemName: "Mic Source",
            checkedIndex: phoneMic ? 2 : 1,
            subItems: [
                G2MenuSubItemSpec(itemId: MenuID.qnMicGlasses, itemName: "Glasses 4-Mic"),
                G2MenuSubItemSpec(itemId: MenuID.qnMicPhone, itemName: "Phone Room Mic"),
            ]
        ))
        items.append(G2MenuItemSpec(itemId: MenuID.qnDiscard, itemName: "Discard"))
        return items
    }

    private func buildSavedQuickNoteMenu() -> [G2MenuItemSpec] {
        [
            G2MenuItemSpec(itemId: MenuID.qnAdd, itemName: "Add to note"),
            G2MenuItemSpec(itemId: MenuID.qnReminders, itemName: "Create reminders"),
        ] + buildHomeMenu()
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
        let gen = Self.intValue(object["generation"]) ?? 1
        if let latest = PhoneLocation.shared.latest {
            emitUplink("navigation.origin", [
                "sessionId": sid,
                "requestId": req,
                "generation": gen,
                "latitude": latest.point.latitude,
                "longitude": latest.point.longitude,
            ])
        } else if PhoneLocation.shared.isAuthorized {
            Task { @MainActor [weak self] in
                if let pt = await PhoneLocation.shared.requestOneShot(timeout: 2.5) {
                    self?.emitUplink("navigation.origin", [
                        "sessionId": sid,
                        "requestId": req,
                        "generation": gen,
                        "latitude": pt.latitude,
                        "longitude": pt.longitude,
                    ])
                } else {
                    self?.emitUplink("navigation.origin.failed", [
                        "sessionId": sid, "requestId": req, "generation": gen, "reason": "unavailable"
                    ])
                }
            }
        } else {
            emitUplink("navigation.origin.failed", [
                "sessionId": sid, "requestId": req, "generation": gen, "reason": "unavailable"
            ])
        }
    }

    private func emitNavigationAction(_ action: String, choiceId: String? = nil) {
        var payload: [String: Any] = [
            "sessionId": navSessionId ?? "",
            "requestId": navRequestId ?? "",
            "generation": navGeneration,
            "action": action,
        ]
        if let choiceId {
            payload["choiceId"] = choiceId
        }
        emitUplink("navigation.action", payload)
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
        navProgressM = 0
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
        if let firstStep = navSteps.first {
            navViewTitle = firstStep.instruction
            navManeuver = firstStep.maneuver
            navManeuverLabel = navigationStreetLabel(firstStep.instruction)
            navManeuverAlongM = navSteps.dropFirst().first?.alongM ?? navTotalM
            navViewSecondary = "In \(formatNavigationDistance(navManeuverAlongM ?? navTotalM))"
        }
        if let firstPoint = navGeometry.first {
            navLastFixPoint = firstPoint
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
        navLastFixPoint = current
        navHeading = object["heading"] as? Double
        navSpeedMps = (object["speed"] as? Double) ?? 0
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
        navProgressM = walkedAlong
        let remaining = max(0, navTotalM - walkedAlong)
        let arrived = remaining <= 25.0
        let offRoute = bestDist >= 45.0

        var stepIdx = 0
        for (idx, step) in navSteps.enumerated() where walkedAlong >= step.alongM {
            stepIdx = idx
        }
        let activeStep = navSteps[safe: stepIdx] ?? (alongM: 0, instruction: navViewTitle, maneuver: "straight")
        let nextManeuverAlong = navSteps[safe: stepIdx + 1]?.alongM ?? navTotalM
        let nextDist = max(0, nextManeuverAlong - walkedAlong)
        navViewTitle = activeStep.instruction
        navManeuver = arrived ? "arrive" : activeStep.maneuver
        navManeuverAlongM = nextManeuverAlong
        navManeuverLabel = navigationStreetLabel(activeStep.instruction)
        navViewSecondary = "In \(formatNavigationDistance(nextDist))"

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
            let labels = lanes.compactMap { lane -> String? in
                let lbl = (lane["label"] as? String) ?? (lane["key"] as? String) ?? ""
                guard !lbl.isEmpty else { return nil }
                let isActive = ((lane["key"] as? String)?.lowercased() == terminalLaneKey.lowercased())
                    || ((lane["active"] as? Bool) == true)
                return isActive ? "[\(lbl)]" : lbl
            }
            terminalRoster = labels.isEmpty ? "[Claude]  Codex  Antigravity" : labels.joined(separator: "  ")
        } else {
            let roster = term["roster"] as? [String] ?? []
            terminalRoster = roster.isEmpty ? "[Claude]  Codex  Antigravity" : roster.joined(separator: "  ")
        }

        let approvals = term["approvals"] as? [[String: Any]] ?? []
        terminalApprovals = approvals.count
        let stateText = (term["state"] as? String) ?? (term["telemetry"] as? String) ?? (term["status"] as? String) ?? "Ready"
        let isWorking = stateText.lowercased().contains("run") || stateText.lowercased().contains("work") || stateText.lowercased().contains("think")
        terminalPod = approvals.isEmpty ? stateText : "\(stateText) · \(approvals.count) approval(s)"
        terminalPodTall = isWorking || !approvals.isEmpty
        if !approvals.isEmpty {
            terminalPodDim = "[APPROVAL REQUIRED]"
            terminalPodBright = "\(approvals.count) pending · tap to approve"
        } else if isWorking {
            terminalPodDim = "■ ■ □"
            terminalPodBright = stateText
        } else {
            terminalPodDim = ""
            terminalPodBright = stateText
        }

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
        // Wrap every message into explicit 532px single lines BEFORE splitting dim/bright layers so both
        // layers stay 1:1 row-aligned and never collide or trigger an LVGL scrollbar.
        let bodyCap = terminalPodTall ? 3 : 4
        var pairedRows: [(dim: String, bright: String)] = []
        for line in combined.suffix(8) {
            let isDim = line.hasPrefix(">") || line.hasPrefix("!") || line.hasPrefix("⏺")
            let wrapped = G2FirmwareText.wrapWords(line, maxWidth: 532)
            for row in wrapped {
                if isDim {
                    pairedRows.append((dim: row, bright: ""))
                } else {
                    pairedRows.append((dim: "", bright: row))
                }
            }
        }
        let visibleRows = Array(pairedRows.suffix(bodyCap))
        terminalStreamDim = visibleRows.map(\.dim).joined(separator: "\n")
        terminalStreamBright = visibleRows.map(\.bright).joined(separator: "\n")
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
        let (sl, sr) = makeSpine(label: title)
        if tab == "pomodoro" {
            let (tkDim, tkBright) = composeTimekeepingCard(from: panel?["pomodoro"] as? [String: Any])
            let listRows = rows.isEmpty ? [empty] : rows
            surfaceMode = .list(title: title, selectable: true, contextLabel: "panel:\(tab)", controlStartIndex: nil)
            presentBaseSurface(GlassTemplates.joatTimekeepingSplitPage(
                spineLeft: sl,
                spineRight: sr,
                dimText: tkDim,
                brightText: tkBright,
                items: listRows,
                hint: "tap: choose · 2x tap: back",
                menuItems: buildHomeMenu()
            ))
            return
        }
        if rows.isEmpty {
            activeReaderTitle = title
            surfaceMode = .detailCard
            presentBaseSurface(GlassTemplates.joatReaderPage(
                spineLeft: sl,
                spineRight: sr,
                body: empty,
                hint: "2x tap: home",
                menuItems: buildHomeMenu()
            ))
        } else {
            surfaceMode = .list(title: title, selectable: true, contextLabel: "panel:\(tab)", controlStartIndex: nil)
            presentBaseSurface(GlassTemplates.joatListPage(
                spineLeft: sl,
                spineRight: sr,
                items: rows,
                hint: "tap: select · 2x tap: home",
                selectable: true,
                menuItems: buildHomeMenu()
            ))
        }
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

    private func recreateCurrentSurface() {
        presenter.reset()
        restoreCurrentBaseSurface()
        if activePrompt != nil {
            renderPromptReplyCard()
        } else if activeNotificationPopup != nil {
            renderActiveNotificationCard()
        } else if activeConversationOverlay {
            renderAssistantConversationOverlay()
        }
        if JOATSettings.currentMicModeRaw() == "glasses" || activePrompt != nil || lastQuickNotesMode {
            setMicOpen(true, source: activeMicSource)
        }
    }

    private func acceptActiveConfirm(_ c: (actionId: String, challengeId: String, sessionId: String, payloadDigest: String, previewDigest: String, diagnosticKind: String?, messageUIActionId: String?, canRetry: Bool)) {
        activeConfirm = nil
        presenter.popModal()
        restoreCurrentBaseSurface()
        emitUplink("confirm", [
            "actionId": c.actionId,
            "challengeId": c.challengeId,
            "sessionId": c.sessionId,
            "payloadDigest": c.payloadDigest,
            "previewDigest": c.previewDigest,
            "accepted": true,
        ])
    }

    private func declineActiveConfirm(_ c: (actionId: String, challengeId: String, sessionId: String, payloadDigest: String, previewDigest: String, diagnosticKind: String?, messageUIActionId: String?, canRetry: Bool)) {
        activeConfirm = nil
        presenter.popModal()
        restoreCurrentBaseSurface()
        if let msgId = c.messageUIActionId {
            emitUplink("input", ["event": ["containerName": "message-cancel", "selectedName": msgId]])
        }
        emitUplink("confirm", [
            "actionId": c.actionId,
            "challengeId": c.challengeId,
            "sessionId": c.sessionId,
            "payloadDigest": c.payloadDigest,
            "previewDigest": c.previewDigest,
            "accepted": false,
        ])
    }

    private func retryActiveConfirm(_ c: (actionId: String, challengeId: String, sessionId: String, payloadDigest: String, previewDigest: String, diagnosticKind: String?, messageUIActionId: String?, canRetry: Bool)) {
        activeConfirm = nil
        presenter.popModal()
        restoreCurrentBaseSurface()
        emitUplink("input", [
            "event": [
                "containerName": "message-retry",
                "selectedName": c.messageUIActionId ?? c.actionId,
            ]
        ])
    }

    private func handleHubEvent(_ event: EnterpriseHubEvent) {
        if event.phase == "closed" {
            presenter.reset()
            return
        } else if event.phase == "failed" {
            presenter.reset()
            failedPageRecoveryWork?.cancel()
            let work = DispatchWorkItem { [weak self] in
                guard let self else { return }
                self.failedPageRecoveryWork = nil
                if self.session.isReady && !self.session.scheduler.hasPageLease {
                    self.recreateCurrentSurface()
                }
            }
            failedPageRecoveryWork = work
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.25, execute: work)
        }
        guard let ev = event.event else { return }

        if ev == "timeoutPageEnter" {
            return
        }
        if ev == "menuStartup" || ev == "timeoutPageExit" || ev == "foregroundEnter" {
            if !session.scheduler.hasPageLease || event.details["pageSessionId"] == nil || presenter.activeSpec == nil {
                recreateCurrentSurface()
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

        if ev == "imuData" {
            if imuTraceEnabled {
                let x = (event.details["x"] as? NSNumber)?.doubleValue ?? 0
                let y = (event.details["y"] as? NSNumber)?.doubleValue ?? 0
                let z = (event.details["z"] as? NSNumber)?.doubleValue ?? 0
                emitUplink("imu", ["x": x, "y": y, "z": z, "at": Int(Date().timeIntervalSince1970 * 1000)])
            }
            return
        }

        // Foreground modal confirmation / retry
        if let confirm = activeConfirm {
            if ev == "click" {
                acceptActiveConfirm(confirm)
                return
            } else if ev == "doubleClick" {
                if confirm.canRetry {
                    retryActiveConfirm(confirm)
                } else {
                    declineActiveConfirm(confirm)
                }
                return
            }
        }

        // Floating Notification Card (`NotificationCard.ts` + `HudPresenter.ts:2366-2411`)
        if let popup = activeNotificationPopup {
            if ev == "click" {
                tapNotificationCard()
                return
            } else if ev == "doubleClick" {
                dismissAllNotificationCards()
                return
            } else if ev == "scrollUp" || ev == "scrollDown" {
                if popup.browsing, homeNotificationCards.count > 1 {
                    let cur = homeNotificationCards.firstIndex {
                        (($0["id"] as? String) ?? ($0["traceId"] as? String) ?? "").lowercased() == popup.id.lowercased()
                    } ?? 0
                    let nextIdx = ev == "scrollDown"
                        ? (cur + 1) % homeNotificationCards.count
                        : (cur - 1 + homeNotificationCards.count) % homeNotificationCards.count
                    activeNotificationPopup = popupState(fromCard: homeNotificationCards[nextIdx], browsing: true)
                    renderActiveNotificationCard()
                } else {
                    dismissNotificationPopupIfActive(restoreUnderlying: true, acknowledge: false)
                }
                return
            }
        }

        // Stage 1 Prompt / Reply Draft handling (floating JOAT conversation box)
        if let prompt = activePrompt {
            if ev == "click" {
                activePrompt = nil
                setMicOpen(JOATSettings.currentMicModeRaw() == "glasses", source: "glasses")
                emitUplink("input", [
                    "event": [
                        "containerName": "prompt-commit",
                        "selectedName": prompt.id,
                        "eventType": "click",
                        "promptId": prompt.id,
                        "text": activePromptPartial,
                    ]
                ])
                return
            } else if ev == "doubleClick" {
                activePrompt = nil
                activePromptPartial = ""
                setMicOpen(JOATSettings.currentMicModeRaw() == "glasses", source: "glasses")
                emitUplink("prompt.cancel", [
                    "promptId": prompt.id,
                    "connectionGeneration": prompt.gen,
                ])
                restoreCurrentBaseSurface()
                return
            }
        }

        // Floating JOAT Assistant Conversation Card overlay (`AssistantConversationSurface.ts`)
        if activeConversationOverlay {
            if ev == "scrollUp" {
                let turns = conversationTurns.isEmpty ? [("assistant", "Listening…")] : conversationTurns
                let maxScroll = GlassTemplates.joatAssistantConversationMaxScroll(
                    turns: turns,
                    state: conversationState,
                    showListeningGlyph: false
                )
                conversationScrollFromTail = min(maxScroll, conversationScrollFromTail + 1)
                renderAssistantConversationOverlay()
                return
            } else if ev == "scrollDown" {
                conversationScrollFromTail = max(0, conversationScrollFromTail - 1)
                renderAssistantConversationOverlay()
                return
            } else if ev == "doubleClick" {
                activeConversationOverlay = false
                conversationTurns.removeAll()
                conversationScrollFromTail = 0
                conversationContinuePrompt = false
                restoreCurrentBaseSurface()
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
            } else if case .navigation = surfaceMode {
                if navViewKind == "destination" {
                    emitNavigationAction("retry_destination")
                } else if navViewKind == "preview" {
                    emitNavigationAction("change_mode")
                } else if navViewKind == "error" {
                    emitNavigationAction("cancel")
                }
            }
        case "scrollDown":
            if case .home = surfaceMode {
                activeHomeTabIndex = (activeHomeTabIndex + 1) % homeTabOrder.count
                renderHome(force: false)
            } else if case .list = surfaceMode, !activeListItems.isEmpty {
                activeListSelection = min(activeListItems.count - 1, activeListSelection + 1)
            } else if case .navigation = surfaceMode {
                if navViewKind == "destination" {
                    emitNavigationAction("retry_destination")
                } else if navViewKind == "preview" {
                    emitNavigationAction("change_destination")
                } else if navViewKind == "error" {
                    emitNavigationAction("cancel")
                }
            }
        case "click":
            if case .home = surfaceMode {
                let tab = homeTabOrder[safe: activeHomeTabIndex] ?? "notifications"
                if tab == "notifications" {
                    browseNotifications()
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
                if contextLabel == "navigation", let choiceId = navChoiceIds[safe: idx] {
                    let actionName = (navViewKind == "mode") ? "select_mode" : "select_destination"
                    emitNavigationAction(actionName, choiceId: choiceId)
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
                if activeReaderTitle == "REMINDERS · DUE", let due = activeReminderDue {
                    activeReminderDue = nil
                    emitUplink("reminder_due.complete", [
                        "reminderDueId": due.id,
                        "reminderDueAttemptId": due.attemptId,
                        "generation": due.generation,
                    ])
                } else if upper.hasPrefix("MESSAGES") || upper.hasPrefix("MAIL") {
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
            } else if case .navigation = surfaceMode {
                if navViewKind == "destination" {
                    emitNavigationAction("confirm_destination")
                } else if navViewKind == "preview" {
                    emitNavigationAction("start")
                } else if navViewKind == "error" {
                    emitNavigationAction("retry")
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
                emitNavigationAction("cancel")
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
        case MenuID.qnUndo:
            emitUplink("input", ["event": ["containerName": "capability-lifecycle", "selectedName": "quicknotes-undo", "requestId": activeListRequestId ?? ""]])
        case MenuID.qnCuesView:
            emitUplink("input", ["event": ["containerName": "capability-lifecycle", "selectedName": "quicknotes-cues", "requestId": activeListRequestId ?? ""]])
        case MenuID.qnPrep:
            emitUplink("input", ["event": ["containerName": "capability-lifecycle", "selectedName": "quicknotes-prep", "requestId": activeListRequestId ?? ""]])
        case MenuID.qnAdd:
            emitUplink("input", ["event": ["containerName": "capability-lifecycle", "selectedName": "quicknotes-add", "requestId": activeListRequestId ?? ""]])
        case MenuID.qnSave:
            emitUplink("input", ["event": ["containerName": "capability-lifecycle", "selectedName": "quicknotes-finish", "requestId": activeListRequestId ?? ""]])
            emitUplink("input", ["event": ["containerName": "capdata", "selectedName": "QUICKNOTES", "selectedIndex": 0, "requestId": activeListRequestId ?? ""]])
        case MenuID.qnReminders:
            emitUplink("input", ["event": ["containerName": "capability-lifecycle", "selectedName": "quicknotes-reminders", "requestId": activeListRequestId ?? ""]])
        case MenuID.qnDiscard:
            emitUplink("input", ["event": ["containerName": "capability-lifecycle", "selectedName": "quicknotes-finish", "requestId": activeListRequestId ?? ""]])
        case MenuID.navReroute:
            if let pt = navLastFixPoint ?? PhoneLocation.shared.latest?.point ?? navGeometry.first,
               let sid = navSessionId, let routeId = navRouteId {
                emitUplink("navigation.reroute.request", [
                    "sessionId": sid,
                    "routeId": routeId,
                    "baseRevision": navRouteRevision,
                    "requestId": "reroute-\(UUID().uuidString.prefix(8))",
                    "latitude": pt.latitude,
                    "longitude": pt.longitude,
                ])
            }
        case MenuID.navEnd:
            emitNavigationAction("cancel")
            surfaceMode = .home
            renderHome(force: true)
        case MenuID.termNewSession:
            emitUplink("input", [
                "event": [
                    "containerName": "capability-lifecycle",
                    "selectedName": "terminal-new-session",
                    "requestId": activeListRequestId ?? "",
                ]
            ])
        case MenuID.termVoicePrompt:
            emitUplink("terminal.action", ["action": "begin_terminal_input", "laneKey": terminalLaneKey])
        case MenuID.termBack:
            surfaceMode = .home
            renderHome(force: true)
        case MenuID.modalConfirm:
            if let c = activeConfirm {
                acceptActiveConfirm(c)
            }
        case MenuID.modalRetry:
            if let c = activeConfirm {
                retryActiveConfirm(c)
            }
        case MenuID.modalCancel:
            if let c = activeConfirm {
                declineActiveConfirm(c)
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
            if navViewKind == "mode" {
                emitNavigationAction("select_mode", choiceId: mode)
            } else if navViewKind == "preview" {
                emitNavigationAction("change_mode")
            }
            renderNavigation()
        } else if parentId == MenuID.termAgentGroup {
            let lane = subId == MenuID.termAgentCodex ? "codex" : (subId == MenuID.termAgentAntigravity ? "antigravity" : "claude")
            terminalLaneKey = lane
            emitUplink("input", [
                "event": [
                    "containerName": "capability-lifecycle",
                    "selectedName": "terminal-switch-\(lane)",
                    "requestId": activeListRequestId ?? "",
                ]
            ])
        }
    }

    private func handleBusinessEvent(_ event: EnterpriseBusinessFrameEvent) {
        BleDiagnostics.shared.recordEnterpriseBusinessFrame(serviceRaw: event.serviceRaw, bytes: event.payload.count)
    }

    // MARK: - Audio Capture (Zero-Hop G2 PCM + Phone Room Mic Fallback)

    private func setMicOpen(_ open: Bool, source: String) {
        micIsCurrentlyOpen = open
        activeMicSource = source == "phone" ? "phone" : "glasses"
        if case .home = surfaceMode {
            renderHome(force: false)
        }
        emitUplink("device", [
            "deviceRole": "glasses",
            "connect": isConnected ? "connected" : "disconnected",
            "micSource": activeMicSource,
            "micOpen": open,
        ])
        if open && activeMicSource == "phone" {
            session.scheduler.enqueueAudioControl(enabled: false)
            startPhoneMic()
        } else {
            stopPhoneMic()
            session.scheduler.enqueueAudioControl(enabled: open)
        }
    }

    private func ingestGlassesAudio(_ pcm: Data, speakerRole: String = "unknown", direction: Int? = nil) {
        guard !pcm.isEmpty, pcm.count.isMultiple(of: 2) else { return }
        lastGlassesSpeakerRole = speakerRole
        lastGlassesDirection = direction
        let now = Date()
        recentSpeakerSamples.append(SpeakerSample(at: now, role: speakerRole, direction: direction))
        if recentSpeakerSamples.count > 48 {
            recentSpeakerSamples.removeFirst(recentSpeakerSamples.count - 48)
        }
        if !warmZeroFrameSkipped {
            warmZeroFrameSkipped = true
            if pcm.allSatisfy({ $0 == 0 }) || pcm.allSatisfy({ $0 == 0xFF }) {
                return
            }
        }
        let sampleCount = pcm.count / 2
        var samples = [Int16](repeating: 0, count: sampleCount)
        let invertOther = (speakerRole == "other")
        pcm.withUnsafeBytes { raw in
            let ptr = raw.bindMemory(to: Int16.self)
            for i in 0..<sampleCount {
                let rawSample = Int16(littleEndian: ptr[i])
                samples[i] = invertOther ? Int16(bitPattern: ~UInt16(bitPattern: rawSample)) : rawSample
            }
        }
        audioMeter.add(source: "glasses", speaker: speakerRole, pcm: samples)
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
