import Foundation
import AVFoundation
import Combine

// MARK: - Enterprise Direct BLE -> Brain Adapter

@MainActor
final class EnterpriseGlassesLink: PluginLink {
    let session: EnterpriseG2SessionManager
    let presenter: GlassWorkspacePresenter

    var onUplink: ((String, [String: Any], String) -> Void)?
    var onAudio: (([Int16]) -> Void)?
    var onPluginConnected: (() -> Void)?
    var onPhoneMicStateChanged: ((Bool) -> Void)?

    var isConnected: Bool { session.isReady }

    // A BLE gap may retire a page without ending the iPhone's conversation.
    // Retain only its identity or a read-only terminal refresh, never an action.
    private enum ResumeSurface {
        case conversation(String)
        case terminal(@MainActor () -> Void)
    }
    private var displayedSerial: String?
    private var interruptedSerial: String?
    private(set) var reconnectedSamePair = false
    private var interrupted: (serial: String, surface: ResumeSurface)?
    private var recoveryToken = UUID()
    var prepareTerminalReconnect: ((@escaping @MainActor () -> Bool) -> (@MainActor () -> Void)?)?
    var noteOwnsDisplay: () -> Bool = { false }
    private(set) var resumingConversationID: String?

    private var permitsRecovery: Bool {
        !session.manuallyDisconnected && !session.scheduler.closedByWearer &&
        !session.hasActiveOtaOperation && !noteOwnsDisplay() &&
        activePrompt == nil && activeConfirm == nil && activeNotificationPopup == nil &&
        activeAssistantOverlay == nil && terminalInlinePrompt == nil &&
        !pendingPttHold && !pendingQuickNotesHold
    }

    private func rememberDisplayOnLoss() {
        recoveryToken = UUID()
        interrupted = nil
        interruptedSerial = session.manuallyDisconnected ? nil : displayedSerial
        defer { displayedSerial = nil }
        guard let serial = displayedSerial, permitsRecovery else { return }
        // Stop live terminal polling even if an assistant is temporarily over
        // the terminal. Only one foreground owner may reclaim this display.
        if case .agentTerminal = surfaceMode {
            let token = recoveryToken
            if let resume = prepareTerminalReconnect?({ [weak self] in
                guard let self, self.recoveryToken == token, self.displayedSerial == serial,
                      self.session.isReady, self.permitsRecovery, !self.activeConversationOverlay,
                      case .home = self.surfaceMode else { return false }
                return true
            }), !activeConversationOverlay {
                interrupted = (serial, .terminal(resume))
            }
        }
        if activeConversationOverlay, let id = activeConversationId {
            switch surfaceMode {
            case .home, .agentTerminal: interrupted = (serial, .conversation(id))
            default: break
            }
        }
    }

    private func clearConversationSnapshot() {
        activeConversationOverlay = false
        activeConversationId = nil
        activeConversationRevision = 0
        conversationTurns.removeAll()
        conversationDroppedTurns = 0
        conversationScrollFromTail = 0
        conversationOverlayLineCapacity = 7
        conversationContinuePrompt = false
    }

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
    private var homeNotificationCards: [[String: Any]] = []
    /// The notification the overview's ">" stands at. Nil is the newest one, whichever that is.
    private var markedNotificationId: String?
    /// Its last place in the list, used when that notification is gone.
    private var markedNotificationIndex = 0
    private var ambientTemp = ""
    private var ambientCond = ""
    /// What the overview shows from outside this link; `Brain` sets these.
    var otherRunningWork: () -> [G2RunningWork] = { [] }
    /// Nil when no Mac is paired or it has not answered yet.
    var macOnline: () -> Bool? = { nil }
    var refreshHomeStatus: () -> Void = {}
    private var homeStatusRefreshedAt = Date.distantPast
    private var activeReaderTitle = ""
    private var terminalApprovals = 0
    private var terminalApprovalID = ""
    private var terminalApprovalSummary = ""
    private var terminalSelectionID = ""
    private var terminalVisitID = ""
    private var terminalNewSessionID = MenuID.terminalSessionBase
    private var navViewKind = ""
    private var navInteraction = "stationary"
    private var navOptions: [String] = []
    private var navChoiceIds: [String] = []
    private var navSelectedIndex = 0
    private var navDestinationLabel = ""
    private var navManeuverDistanceM: Double?
    private var navRemainingDistanceM: Double?
    private var navProgressFraction: Double?
    private var navHasSpeed = false

    // Live stream / cue / tool pod state
    private var activeToolTitle: String?
    private var activeToolStep: String?
    private var activeAssistantOverlay: (text: String, presentation: String, pages: [String], pageIndex: Int)?
    private var lastVoiceText = "Tap or say 'JOAT' to ask anything."
    private var lastVoiceStatus = "JOAT · Ready"
    private var lastVoiceHint = "tap: menu · long tap: talk"
    private var lastQuickNotesMode = false
    private var conversationTurns: [(role: String, text: String)] = []
    private var conversationTick: DispatchWorkItem?
    private var hubPageInBackground = false
    // Idle firmware page, independent of foreground, normal exit and physical wear.
    private var timeoutPageVisible = false
    private var conversationDroppedTurns = 0
    private var activeConversationOverlay = false {
        didSet {
            if !activeConversationOverlay {
                conversationTick?.cancel()
                conversationTick = nil
                continuationWork?.cancel()
                continuationWork = nil
                continuationDeadline = nil
                conversationContinuePrompt = false
            }
        }
    }
    private var activeConversationId: String?
    private var activeConversationRevision = 0
    private var retiredConversationIds: [String] = []
    private var conversationState = "ready"
    private var conversationScrollFromTail = 0
    // The JOAT card opens at its full seven lines, so a growing conversation never changes the
    // page layout. A layout change rebuilds the page and resends the header pictures, which on
    // hardware happened right as the wearer started the next follow-up.
    private var conversationOverlayLineCapacity = 7
    private var conversationContinuePrompt = false
    private var continuationWork: DispatchWorkItem?
    private var continuationDeadline: DispatchTime?
    private var conversationListening = false
    private var consecutiveFailedRecoveries = 0
    private var activeReminderCardDict: [String: Any]?
    private var activeTerminalCard: (mode: String, dim: String, bright: String)?
    private var spineClockTimer: DispatchWorkItem?
    private var notificationCardTimer: DispatchWorkItem?
    private var timekeepingTicker: DispatchWorkItem?
    private var terminalTicker: DispatchWorkItem?
    private var homeCoalesceWork: DispatchWorkItem?
    private var navCoalesceWork: DispatchWorkItem?
    private var offMainRasterGeneration: UInt64 = 0
    private var navMapRasterGeneration: UInt64 = 0
    private var navMapRasterInFlight = false
    private var navHeaderRasterInFlight = false
    private var lastNavSpineLeft: Data?
    private var lastNavSpineRight: Data?

    // Reader and Live QuickNote paging state (`HudPresenter.ts:413-432`)
    private var activeReaderPages: [String] = []
    private var activeReaderPageIndex = 0
    private var activeReaderRawHint = "2x tap: back"
    private var activeReaderScrolls = false
    private var activeReaderInset = true
    private var activeReaderSelectable = false
    private var activeReaderCuesEnabled = true
    private var activeReaderCanCreateReminders = true
    private var activeListHint = "2x tap: back"
    private(set) var awaitingListRender = false
    private var activeQuickNotesPage: (index: Int, count: Int)?
    private var activePageControls: (newerIndex: Int?, olderIndex: Int?)?
    private var pendingLongPressStartedAt: Date?
    private var pendingQuickNotesHold = false
    private var pendingPttHold = false

    private struct NotificationPopupState {
        let id: String
        let app: String
        let sender: String
        let body: String
        let atMs: Double
        let browsing: Bool
        var isCue = false
        /// Which part of a long text shows.
        var view = 0

        var text: String { sender.isEmpty ? body : "\(sender): \(body)" }
    }
    private var activeNotificationPopup: NotificationPopupState?
    private var currentBasePageSpec: G2PageSpec?
    private(set) var micIsCurrentlyOpen = false
    /// The wearer asked for the glasses mic and the enable is on its way. The header icon follows this
    /// intent so the icon picture lands before the stream starts, instead of forcing a mid-speech
    /// pause when the ACK arrives. `micIsCurrentlyOpen` still reports only firmware-acknowledged capture.
    private var glassesMicRequested = false
    private var micIconOpen: Bool { micIsCurrentlyOpen || (glassesMicRequested && activeMicSource == "glasses") }
    var clockNowProviderForTesting: (() -> Date)?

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
    private let speakerLock = NSLock()
    private nonisolated(unsafe) var recentSpeakerSamples: [SpeakerSample] = []
    private nonisolated(unsafe) var wearerRecognised = false
    private nonisolated(unsafe) var pendingAudioIngestFrames = 0
    private nonisolated(unsafe) var connectedSnapshotLocked = false

    /// Lock-protected, off-main-safe connection snapshot so background STT / speech pipelines
    /// never need `MainActor.assumeIsolated` to query G2 4-mic speaker attribution.
    nonisolated var hasConnectedGlassesSnapshot: Bool {
        speakerLock.lock()
        defer { speakerLock.unlock() }
        return connectedSnapshotLocked
    }

    private func updateConnectedSnapshot(_ connected: Bool) {
        speakerLock.lock()
        connectedSnapshotLocked = connected
        speakerLock.unlock()
    }

    // Prompt Stage 1 state (`PromptedInputController.ts:263-316`)
    private struct ActivePromptState {
        let id: String
        let question: String
        let binding: String
        let gen: String
        let ownerKind: String
        let ownerId: String
        let field: String
        var expiresAt: Date
        var commitClickedAt: Date?
    }
    private var activePrompt: ActivePromptState?
    private var activePromptPartial = ""
    private var promptOverlayLineCapacity = 3
    private var pendingPromptDismissRestoreWork: DispatchWorkItem?
    private var pendingRetryRestoreWork: DispatchWorkItem?
    private var activeCommsBinding: (capability: String, requestId: String, selectionId: String)?

    // Confirm Stage 2 modal state
    private struct ActiveConfirmState {
        let actionId: String
        let challengeId: String
        let sessionId: String
        let payloadDigest: String
        let previewDigest: String
        let prompt: String
        let diagnosticKind: String?
        let messageUIActionId: String?
        let isTerminalInput: Bool
        let canRetry: Bool
        /// How long the gate really waits (`ConfirmGate.ask` sends the deadline).
        let windowSeconds: Int
    }
    private var pendingRingApproval: DispatchWorkItem?
    private var activeConfirm: ActiveConfirmState? {
        didSet { cancelRingApproval() }
    }

    // Timers & due-reminder state
    private var overlaySettleWork: DispatchWorkItem?
    private var isSteppingNotificationCard = false
    private var notificationCardLockedLines = 1
    private var reminderStatusTimer: DispatchWorkItem?
    private var failedPageRecoveryWork: DispatchWorkItem?
    private var refusedPageRedrawWork: DispatchWorkItem?
    private var activeReminderDue: (id: String, attemptId: String, generation: Int)?

    // List state
    private struct SavedListSnapshot {
        let title: String
        let items: [String]
        let selectable: Bool
        let hint: String
        let contextLabel: String?
        let controlStartIndex: Int?
        let reminderCard: [String: Any]?
        let terminalPickerID: String?
        let terminalCard: (mode: String, dim: String, bright: String)?
        let quickNotesPage: (index: Int, count: Int)?
        let pageControls: (newerIndex: Int?, olderIndex: Int?)?
    }
    private var terminalPickerID: String?
    private var activeListItems: [String] = []
    private var activeListRequestId: String?
    private var activeListSelection = 0
    private var activeListPreview: String?
    private var cachedParentLists: [String: SavedListSnapshot] = [:]

    // Navigation state
    private var navViewTitle = "Navigation"
    private var navViewSecondary = "Preparing route…"
    private var navViewHint = "2x tap: stop"
    private var navSessionId: String?
    private var navRequestId: String?
    private var navGeneration: Int = 0
    private var navRouteId: String?
    private var navRouteRevision: Int = 0
    private var navGeometry: [NavPoint] = []
    private var navSteps: [(id: String, alongM: Double, instruction: String, maneuver: String)] = []
    private var navTotalM: Double = 0
    private var navEtaMin: Double = 1
    private var navRouteEtaMin: Double = 1
    private var navMode: String = "walking"
    private var navManeuver: String = "continue"
    private var navSpeedMps: Double = 0
    private var navHeading: Double?
    private var navProgressM: Double = 0
    private var navManeuverAlongM: Double?
    private var navManeuverLabel: String?
    private var navLastStateSeq = 0
    private var navLastStepIdx = 0
    private var navFurthestProgressM: Double = 0
    private var navWrongWayCount = 0
    private var navOffRouteCount = 0
    private var navArrivalCount = 0
    private var navRerouteRequested = false
    private var navPausedForReroute = false
    private var navLastAcceptedPoint: NavPoint?
    private var navLastSpeedSample: (point: NavPoint, atMs: Double)?
    private var navPolicyCorridorM: Double = 25.0
    private var navPolicyOffRouteSamples: Int = 3
    private var navPolicyArrivalRadiusM: Double = 25.0
    private var navPolicyArrivalSamples: Int = 2
    private var navPolicyWrongWayAngle: Double = 120.0
    private var navPolicyWrongWayBacktrackM: Double = 25.0
    private var navPolicyWrongWaySamples: Int = 3
    private var navPolicyMaxAccuracyM: Double = 45.0
    private var navLastFixPoint: NavPoint?
    /// When the last position arrived. Past `navFixStaleAfter` the page says so instead of
    /// showing the old speed as if it were live.
    private var navLastFixAt: Date?
    private var navStaleWork: DispatchWorkItem?
    var navFixStaleAfter: TimeInterval = 15
    private var navFixIsStale: Bool {
        guard navGeometry.count >= 2, let at = navLastFixAt else { return false }
        return Date().timeIntervalSince(at) >= navFixStaleAfter
    }
    private var navLastTurnBadgeBMP4: Data?
    private var navLastSchematicBMP4: Data?
    private var navLastSchematicPoint: NavPoint?
    private var navLastSchematicUpdatedAt: Date = .distantPast
    private var navLastSchematicManeuver: String = ""

    // Agent Terminal state (`NativeTerminalSurface.ts` 1:1)
    private var terminalFocus = "Agent Terminal"
    private var terminalLaneKey = "claude"
    private var terminalSessionTag = "session"
    private var terminalConversationId = ""
    private var terminalReturnsToHomeList = false
    private var terminalState = "ready"
    private var terminalWorkspace = ""
    private var terminalReason = ""
    /// Heading for `terminalReason`; nil from a brain that does not send one.
    private var terminalTitle: String?
    private var terminalActivity = ""
    private var terminalLanesRaw: [String] = []
    private var terminalLanesDetail: [[String: Any]] = []
    private var terminalMessages: [(id: String, role: String, text: String)] = []
    private var terminalToolCount: Int?
    private var terminalSupportsSessionMenu = true
    private var terminalScrollFromTail = 0
    private var terminalReadingPosition: TerminalReadingPosition?
    private var terminalThinkingSince: Date?
    private var terminalLastDoneSeconds: Int?
    private var terminalSpinnerIndex = 1
    private var terminalInlinePrompt: (id: String, question: String, partial: String, transcribing: Bool, binding: String, gen: String)?
    private var terminalRoster = "● CLAUDE · ready"
    private var terminalPodDim = "● READY"
    private var terminalPodBright = " "
    private var terminalStreamDim = " "
    private var terminalStreamBright = " "
    private var terminalFooter = "tap: speak · menu: agent · 2x: sessions"

    // Custom GlassContainer state
    private var customDetailActions: [GlassContainerAction] = []
    var onExecuteContainerAction: ((GlassContainerAction) -> Void)?

    // Audio input source state
    var phoneMicStarterOverrideForTesting: (() -> Bool)?
    private var warmZeroFrameSkipped = false
    // A reader can cover a recording, and a paused note can still be on screen.
    // Only the recorder knows whether the microphone belongs to Quick Notes.
    var recordingMicSource: (() -> String?)?
    private var requestedMicMode: String {
        recordingMicSource?() ?? JOATSettings.currentMicModeRaw()
    }
    private var activeMicSource = "glasses"
    private var phoneMicWanted = false
    private var phoneMicGeneration: UInt64 = 0
    private let phoneMicBox = PhoneMicEngineBox()
    /// Dedicated serial queue for `AVAudioSession(.playAndRecord)` + `AVAudioEngine.inputNode`
    /// bring-up/teardown so Bluetooth HFP route negotiation (AirPods / Car Bluetooth) can never
    /// stall `@MainActor` (where `EvenDevicesG2SDK`'s 5.0 s EvenHub heartbeat runs) or deadlock
    /// against CoreAudio main-queue callbacks.
    private let phoneMicQueue = DispatchQueue(label: "com.joatlabs.joatbrain.phonemic", qos: .userInitiated)
    /// Dedicated high-priority serial queue so 10-50 Hz PCM unpacking, inversion,
    /// metering, and STT handoff run OFF the main queue (`enterprise-ios-sdk.md:420-421`).
    private let audioIngestQueue = DispatchQueue(label: "com.joatlabs.joatbrain.g2audio", qos: .userInteractive)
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
        static let homeNews = 108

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

        static let tkPomodoro = 350
        static let tkTimer = 351
        static let tkStopwatch = 352

        static let termAgentGroup = 401
        static let termAgentClaude = 4011
        static let termAgentCodex = 4012
        static let termAgentAntigravity = 4013
        static let terminalSessionBase = 10_000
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
        G2HudRasterizer.shared.prewarmInBackground()
        prewarmCommonHudTilesOffMain()

        self.session.scheduler.onAudioStateChanged = { [weak self] enabled in
            guard let self else { return }
            self.clearSpeakerSamples()
            guard self.activeMicSource == "glasses" else { return }
            let iconBefore = self.micIconOpen
            let changed = (self.micIsCurrentlyOpen != enabled)
            self.micIsCurrentlyOpen = enabled
            self.glassesMicRequested = enabled
            self.emitUplink("device", [
                "deviceRole": "glasses",
                "connect": self.isConnected ? "connected" : "disconnected",
                "micSource": self.activeMicSource,
                "micOpen": enabled,
            ])
            if (changed || iconBefore != self.micIconOpen) && self.session.isReady && !self.session.restartingControls {
                self.refreshVisibleSurfaceForSpineTick()
            }
        }

        self.presenter.canRetryVisibleImages = { [weak self] in
            guard let self else { return false }
            return self.isConnected && !self.hubPageInBackground && !self.timeoutPageVisible &&
                !self.session.hasActiveOtaOperation && !self.session.isDisconnecting &&
                !self.pendingPttHold && !self.pendingQuickNotesHold && self.activePrompt == nil
        }
        self.session.scheduler.onPageRefused = { [weak self] inARow, error in
            self?.redrawAfterRefusedPage(inARow: inARow, error: error)
        }
        self.session.scheduler.onAudioRefused = { [weak self] in
            guard let self, self.activeMicSource == "glasses" else { return }
            self.reportRefusedTerminalMic()
        }

        self.session.onPairReady = { [weak self] serial in
            guard let self else { return }
            let resume = self.interrupted?.serial == serial && self.permitsRecovery
                ? self.interrupted?.surface : nil
            self.interrupted = nil
            self.reconnectedSamePair = !serial.isEmpty && self.interruptedSerial == serial
            self.interruptedSerial = nil
            defer { self.reconnectedSamePair = false }
            self.displayedSerial = serial
            if case .conversation(let id) = resume, self.activeConversationOverlay,
               self.activeConversationId == id {
                switch self.surfaceMode {
                case .home, .agentTerminal: self.resumingConversationID = id
                default: break
                }
            }
            if self.resumingConversationID == nil { self.clearConversationSnapshot() }
            defer { self.resumingConversationID = nil }
            self.updateConnectedSnapshot(true)
            self.presenter.reset()
            self.consecutiveFailedRecoveries = 0
            self.warmZeroFrameSkipped = false
            let restoreNavigation: Bool
            if case .navigation = self.surfaceMode, self.navSessionId != nil {
                restoreNavigation = true
            } else {
                restoreNavigation = false
                self.surfaceMode = .home
            }
            let micMode = self.requestedMicMode
            if micMode == "phone" {
                self.micIsCurrentlyOpen = false
                self.activeMicSource = "phone"
            } else {
                // Per official `https://hub.evenrealities.com/docs/enterprise/native`:
                // never report glasses mic open before firmware acknowledges `audioControl(enabled: true)`.
                self.micIsCurrentlyOpen = false
                self.activeMicSource = "glasses"
            }
            self.scheduleSpineClockTick()
            // Notify Brain BEFORE the first Home `createPage` so all synchronous
            // `pluginConnected()` + `hello` downlinks (`hud.notifications`, `hud.ambient`,
            // `hud.panel`) populate state before `renderHome` mounts `createPage` on frame 0.
            self.onPluginConnected?()
            self.emitUplink("hello", ["handoff": false])
            self.emitUplink("device", [
                "deviceRole": "glasses",
                "connect": "connected",
                "micSource": self.activeMicSource,
                "micOpen": self.micIsCurrentlyOpen,
            ])
            if let latest = PhoneLocation.shared.latest {
                self.emitUplink("location", [
                    "latitude": latest.point.latitude,
                    "longitude": latest.point.longitude,
                    "accuracy": latest.accuracy ?? 25.0,
                ])
            }
            self.homeCoalesceWork?.cancel()
            self.homeCoalesceWork = nil
            guard !self.session.scheduler.closedByWearer else { return }
            if micMode == "glasses" || micMode == "phone" {
                self.setMicOpen(true, source: micMode, refreshSpine: false)
            }
            if restoreNavigation, case .navigation = self.surfaceMode {
                Log.recordMetric("navigation restoring view=\(self.navViewKind) points=\(self.navGeometry.count)")
                self.renderNavigation()
            } else if case .home = self.surfaceMode {
                // The hello handler may already have restored a live QuickNote.
                self.renderHome(force: false)
                if self.resumingConversationID != nil, self.activeConversationOverlay, self.permitsRecovery {
                    self.renderAssistantConversationOverlay()
                } else if case .terminal(let refresh) = resume {
                    // FeatureRouter retires old visits asynchronously. Only request
                    // current Mac state after those callbacks finish.
                    DispatchQueue.main.async { refresh() }
                }
            }
            self.prewarmCommonHudTilesOffMain()
        }
        self.session.onPairDisconnected = { [weak self] in
            self?.rememberDisplayOnLoss()
            self?.updateConnectedSnapshot(false)
            self?.cancelControlHold()
            if let self, let confirmation = self.activeConfirm {
                self.declineActiveConfirm(confirmation, restore: false)
            }
            self?.spineClockTimer?.cancel()
            self?.spineClockTimer = nil
            self?.notificationCardTimer?.cancel()
            self?.notificationCardTimer = nil
            self?.timekeepingTicker?.cancel()
            self?.timekeepingTicker = nil
            self?.terminalTicker?.cancel()
            self?.terminalTicker = nil
            self?.homeCoalesceWork?.cancel()
            self?.homeCoalesceWork = nil
            self?.navCoalesceWork?.cancel()
            self?.navCoalesceWork = nil
            self?.offMainRasterGeneration &+= 1
            self?.failedPageRecoveryWork?.cancel()
            self?.failedPageRecoveryWork = nil
            self?.refusedPageRedrawWork?.cancel()
            self?.refusedPageRedrawWork = nil
            self?.consecutiveFailedRecoveries = 0
            self?.activeNotificationPopup = nil
            self?.glassesMicRequested = false
            self?.notificationCardLockedLines = 1
            self?.activeAssistantOverlay = nil
            self?.conversationTick?.cancel()
            self?.conversationTick = nil
            self?.continuationWork?.cancel()
            self?.continuationWork = nil
            // Keep accepting newer snapshots into the same scroll window.
            if self?.activeConversationOverlay != true || self?.interrupted == nil {
                self?.clearConversationSnapshot()
            }
            self?.activeToolTitle = nil
            self?.activeToolStep = nil
            self?.inboxFeedbackTimer?.cancel()
            self?.inboxFeedbackTimer = nil
            self?.inboxFeedbackEpoch = nil
            self?.hubPageInBackground = false
            self?.timeoutPageVisible = false
            self?.navMapRasterGeneration &+= 1
            self?.navMapRasterInFlight = false
            self?.navHeaderRasterInFlight = false
            self?.navLastTurnBadgeBMP4 = nil
            self?.navLastSchematicBMP4 = nil
            self?.navLastSchematicPoint = nil
            self?.navLastSchematicUpdatedAt = .distantPast
            self?.navLastSchematicManeuver = ""
            self?.terminalInlinePrompt = nil
            self?.activePrompt = nil
            self?.activePromptPartial = ""
            self?.promptOverlayLineCapacity = 3
            self?.pendingPromptDismissRestoreWork?.cancel()
            self?.pendingPromptDismissRestoreWork = nil
            self?.pendingRetryRestoreWork?.cancel()
            self?.pendingRetryRestoreWork = nil
            self?.activeCommsBinding = nil
            self?.currentBasePageSpec = nil
            self?.micIsCurrentlyOpen = false
            self?.clearSpeakerSamples()
            self?.stopPhoneMic()
            self?.presenter.reset()
        }
        self.session.onRestoreWorkspace = { [weak self] in
            guard let self else { return }
            self.failedPageRecoveryWork?.cancel()
            self.failedPageRecoveryWork = nil
            self.consecutiveFailedRecoveries = 0
            self.recreateCurrentSurface()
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
        pendingRetryRestoreWork?.cancel()
        pendingRetryRestoreWork = nil
        currentBasePageSpec = spec
        if failedPageRecoveryWork != nil {
            return
        }
        if activeConfirm == nil && activePrompt == nil && !activeConversationOverlay && activeNotificationPopup == nil && activeAssistantOverlay == nil {
            // Keep the original underlay for overlays, which draw their own header.
            let visible = GlassTemplates.withLiveHeader(
                spec, clock: currentClockString(), activities: activeActivityChips()
            )
            presenter.present(visible)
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
            activeReaderScrolls = false
            activeReaderPages = G2FirmwareText.paginateMeasured(fullBody, maxWidth: 544, lineCapacity: 7)
            activeReaderPageIndex = 0
            activeReaderRawHint = actions.isEmpty ? "2x tap: home" : "menu: actions · 2x tap: home"
            activeReaderInset = true
            presentBaseSurface(GlassTemplates.joatReaderPage(
                spineLeft: sl,
                spineRight: sr,
                body: activeReaderPages.first ?? fullBody,
                hint: activeReaderRawHint,
                inset: true,
                menuItems: menu
            ))
        case .listPicker(let title, let preview, let items, let actions):
            surfaceMode = .list(title: title, selectable: true, contextLabel: nil, controlStartIndex: nil)
            activeListItems = items
            activeListPreview = preview
            activeListSelection = 0
            activeListHint = "swipe: pick · tap: select · 2x tap: back"
            activeReminderCardDict = nil
            activeTerminalCard = nil
            customDetailActions = actions
            let (sl, sr) = makeSpine(label: spineLabel(from: title))
            presentBaseSurface(GlassTemplates.joatListPage(
                spineLeft: sl,
                spineRight: sr,
                items: items,
                hint: activeListHint,
                selectable: true,
                menuItems: buildCustomActionsMenu(actions)
            ))
        }
    }

    // MARK: - PluginLink Downlinks From Brain

    func recoverQuickNoteInput(source: String) -> Bool {
        let scheduler = session.scheduler
        guard !scheduler.closedByWearer, isConnected, scheduler.isPageActive,
              !scheduler.pageTransitionPending, !hubPageInBackground, !timeoutPageVisible,
              !pendingPttHold, activePrompt == nil, recordingMicSource?() == source else { return false }
        if source == "phone" {
            stopPhoneMic()
        } else {
            guard source == "glasses", !scheduler.hasPendingImages, !scheduler.hasPendingAudioEnable,
                  scheduler.inFlightCommand != "audioControl" else { return false }
        }
        setMicOpen(true, source: source, force: true, refreshSpine: false)
        return true
    }

    func send(_ object: [String: Any]) {
        guard let kind = object["kind"] as? String else { return }

        switch kind {
        case "policy.set":
            if let requested = object["micMode"] as? String {
                guard !session.scheduler.closedByWearer else { return }
                let micMode = recordingMicSource?() ?? requested
                if micMode == "glasses" && isConnected {
                    setMicOpen(true, source: "glasses")
                } else if micMode == "phone" && isConnected {
                    setMicOpen(true, source: "phone")
                } else if micMode == "on_demand" {
                    if activePrompt == nil && !pendingPttHold {
                        setMicOpen(false, source: activeMicSource)
                    }
                }
            }

        case "audio.control":
            let open = (object["open"] as? Bool) ?? false
            let src = (object["source"] as? String) ?? activeMicSource
            if open && session.scheduler.closedByWearer { return }
            if object["recoverStalledInput"] as? Bool == true {
                guard open, object["reason"] as? String == "quicknotes" else { return }
                _ = recoverQuickNoteInput(source: src)
                return
            }
            setMicOpen(open, source: src)

        case "hud.panel":
            if let tab = object["tab"] as? String {
                homePanels[tab] = object
                if tab == "pomodoro" {
                    prewarmCommonHudTilesOffMain(extraLabels: ["POMODORO"])
                }
                let activate = (object["activate"] as? Bool) ?? false
                if activate, tab == "news" || tab == "pomodoro" {
                    presentHomePanelList(tab: tab)
                    return
                }
                if case .home = surfaceMode {
                    // The overview shows running timers as tiles.
                    if tab == "pomodoro" { scheduleCoalescedHomeRender() }
                } else if case .list(let title, _, _, _) = surfaceMode {
                    let upper = title.uppercased()
                    if tab == "pomodoro" && upper.hasPrefix("POMODORO") {
                        presentHomePanelList(tab: "pomodoro")
                    } else if tab == "news" && upper == "NEWS" {
                        presentHomePanelList(tab: "news")
                    }
                }
            }

        case "hud.rebuild":
            stopSurfaceTickers()
            retireActivePromptForSurfaceTransition()
            activeAssistantOverlay = nil
            surfaceMode = .home
            renderHome(force: true)

        case "hud.notifications":
            let cards = object["cards"] as? [[String: Any]]
                ?? object["notifications"] as? [[String: Any]]
                ?? []
            // Retire a muted card without dismissing unrelated Quick Notes cues.
            let previous = homeNotificationCards
            homeNotificationCards = cards
            guard !isSteppingNotificationCard else { return }
            if let popup = activeNotificationPopup, !popup.isCue, !popup.id.isEmpty,
               previous.contains(where: { Self.cardId($0) == popup.id.lowercased() }) {
                guard let card = cards.first(where: { Self.cardId($0) == popup.id.lowercased() }) else {
                    dismissNotificationPopupIfActive(restoreUnderlying: true)
                    return
                }
                // Follow the open card by ID across edits and reordering. Keep
                // the reading position when a different notification changes.
                let refreshed = popupState(fromCard: card, browsing: popup.browsing)
                if refreshed.body != popup.body || refreshed.sender != popup.sender || refreshed.app != popup.app {
                    activeNotificationPopup = refreshed
                }
            }
            if activeNotificationPopup != nil {
                renderActiveNotificationCard()
            } else if case .home = surfaceMode {
                scheduleCoalescedHomeRender()
            }

        case "hud.ambient":
            ambientTemp = (object["temperature"] as? String) ?? (object["temp"] as? String) ?? ""
            ambientCond = (object["condition"] as? String) ?? (object["cond"] as? String) ?? ""
            if case .home = surfaceMode, !isSteppingNotificationCard, activeNotificationPopup == nil {
                scheduleCoalescedHomeRender()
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
            pendingPromptDismissRestoreWork?.cancel()
            pendingPromptDismissRestoreWork = nil
            pendingRetryRestoreWork?.cancel()
            pendingRetryRestoreWork = nil
            customDetailActions = []
            stopSurfaceTickers()
            activeConversationOverlay = false

            let title = (object["title"] as? String) ?? "JOAT"
            let rawListItems = object["items"] as? [String] ?? []
            let bodyStr = (object["body"] as? String) ?? ""
            let hint = (object["hint"] as? String) ?? "2x tap: back"
            let selectable = (object["selectable"] as? Bool) ?? !rawListItems.isEmpty
            let contextLabel = object["contextLabel"] as? String
            let controlStart = Self.intValue(object["controlStartIndex"])
            let reqId = object["requestId"] as? String
            let cuesEnabled = object["cuesEnabled"] as? Bool
            let canCreateReminders = object["noteCanCreateReminders"] as? Bool
            let normalizedTitle = title.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
            // Only a positively identified live transcript refresh can retain
            // the previous card's timer and tap target.
            if !(caseMatchesLiveNotes() && normalizedTitle == "QUICKNOTES · NEW NOTE"
                 && reqId?.isEmpty == false && reqId == activeListRequestId) {
                dismissNotificationPopupIfActive(restoreUnderlying: false)
            }
            // Preserve a visible send/action receipt overlay ONLY when a background list refresh
            // for the SAME list surface and SAME visit (`requestId`) arrives right after `hud.receipt(...)`
            // (e.g., `Messages.finishSent` calling `hud.receipt("Sent to ...")` then `onChange?()`).
            // An explicit new navigation (different title OR fresh `requestId`) MUST clear the receipt.
            let isSameListRefresh: Bool = {
                // An open conversation is a reader page, and its own refresh must not end a reply.
                let existingTitle: String
                if case .list(let listTitle, _, _, _) = surfaceMode {
                    existingTitle = listTitle
                } else if case .detailCard = surfaceMode, normalizedTitle.hasSuffix(" · CONVERSATION") {
                    existingTitle = activeReaderTitle
                } else {
                    return false
                }
                guard existingTitle.trimmingCharacters(in: .whitespacesAndNewlines).uppercased() == normalizedTitle else { return false }
                if let reqId, let activeReq = activeListRequestId, reqId != activeReq {
                    return false
                }
                return true
            }()
            if !isSameListRefresh {
                retireActivePromptForSurfaceTransition()
            }
            if !(activeAssistantOverlay?.presentation == "receipt" && isSameListRefresh) {
                activeAssistantOverlay = nil
                overlaySettleWork?.cancel()
                overlaySettleWork = nil
            }
            let parsedQuickNotesPage: (index: Int, count: Int)? = {
                guard let qnp = object["quickNotesPage"] as? [String: Any],
                      let idx = Self.intValue(qnp["index"]),
                      let cnt = Self.intValue(qnp["count"]),
                      idx >= 0, cnt > idx else { return nil }
                return (index: idx, count: cnt)
            }()
            let parsedPageControls: (newerIndex: Int?, olderIndex: Int?)? = {
                guard let pc = object["pageControls"] as? [String: Any] else { return nil }
                let newer = Self.intValue(pc["newerIndex"])
                let older = Self.intValue(pc["olderIndex"])
                guard newer != nil || older != nil else { return nil }
                return (newerIndex: newer, olderIndex: older)
            }()

            // `main.ts:1232`: `typeof msg.body === 'string' ? readerRows(msg.items, msg.body) : msg.items`
            let readerSourceRows: [String] = !bodyStr.isEmpty
                ? bodyStr.replacingOccurrences(of: "\r\n", with: "\n").components(separatedBy: "\n")
                : rawListItems

            if normalizedTitle == "QUICKNOTES · NEW NOTE" {
                lastQuickNotesMode = true
                lastVoiceStatus = "QuickNotes · New Note"
                activeListRequestId = reqId
                activeReaderTitle = title
                activeReaderSelectable = selectable
                activeReaderCuesEnabled = cuesEnabled ?? JOATSettings.shared.notes.aiCuesEnabled
                activeReaderRawHint = hint
                activeQuickNotesPage = nil
                activePageControls = nil
                let text = G2FirmwareText.readerParagraphs(readerSourceRows).joined(separator: "\n")
                let newPages = G2FirmwareText.paginateFromEnd(text, maxWidth: 544, lineCapacity: 7)
                let wasHoldingEarlier = (caseMatchesLiveNotes() && activeReaderPages.count > 1 && activeReaderPageIndex < activeReaderPages.count - 1)
                if !wasHoldingEarlier {
                    activeReaderPages = newPages
                    activeReaderPageIndex = max(0, newPages.count - 1)
                }
                lastVoiceText = activeReaderPages[safe: activeReaderPageIndex] ?? (bodyStr.isEmpty ? "Tap to record · Hold to talk" : bodyStr)
                lastVoiceHint = Self.liveNoteHint(pageCount: activeReaderPages.count, rawHint: hint)
                surfaceMode = .liveVoiceAndNotes
                renderLiveVoiceAndNotes()
                return
            }

            lastQuickNotesMode = false

            // Route EVERY `TEXT_PAGE_TITLES` (`CapabilityMenu.ts:19-32`) + body-only payloads to
            // the 16px-inset paged text reader, NEVER a firmware list container!
            if Self.usesTextPage(normalizedTitle) || (rawListItems.isEmpty && !bodyStr.isEmpty) {
                activeReaderTitle = title
                activeListItems = readerSourceRows
                activeListRequestId = reqId
                activeListSelection = 0
                activeReaderRawHint = hint
                activeReaderInset = true
                activeReaderSelectable = selectable
                activeReaderCanCreateReminders = canCreateReminders ?? true
                activeQuickNotesPage = nil
                activePageControls = nil
                activeReminderCardDict = nil
                activeTerminalCard = nil

                let text = G2FirmwareText.readerParagraphs(readerSourceRows).joined(separator: "\n")
                activeListPreview = text
                activeReaderScrolls = Self.scrollReaders.contains(normalizedTitle)
                if activeReaderScrolls {
                    let isMessages = normalizedTitle.hasPrefix("MESSAGES") || normalizedTitle.hasPrefix("MAIL")
                    activeReaderPages = G2FirmwareText.scrollViews(
                        isMessages ? G2FirmwareText.layoutHanging(text, maxWidth: 534) : G2FirmwareText.layoutLines(text, maxWidth: 534)
                    )
                } else {
                    activeReaderPages = G2FirmwareText.paginateMeasured(text, maxWidth: 544, lineCapacity: 7)
                }
                activeReaderPageIndex = 0
                surfaceMode = .detailCard
                renderDetailCardReader()
                return
            }

            // Firmware list / split page (`HudPresenter.nativeListLayout`)
            activeReminderCardDict = object["reminderCard"] as? [String: Any]
            let parsedTerminalCard = Self.composeTerminalPickerCard(
                title: title,
                items: rawListItems,
                explicit: object["terminalCard"] as? [String: Any]
            )
            terminalPickerID = object["terminalPickerID"] as? String
            activeTerminalCard = selectable ? parsedTerminalCard : nil
            awaitingListRender = true
            activeListItems = rawListItems
            activeListRequestId = reqId
            activeListSelection = 0
            activeListHint = hint
            activeListPreview = activeTerminalCard?.bright
            activeQuickNotesPage = (normalizedTitle == "QUICKNOTES" || normalizedTitle == "QUICKNOTES · EMPTY")
                ? parsedQuickNotesPage
                : nil
            activePageControls = parsedPageControls
            surfaceMode = .list(title: title, selectable: selectable, contextLabel: contextLabel, controlStartIndex: controlStart)

            // Cache parent picker/inbox snapshots so `2x tap` Back from conversations / sessions / saved notes
            // matches `CapabilityMenu.ts` instantaneously without waiting on Brain.
            let snap = SavedListSnapshot(
                title: title,
                items: rawListItems,
                selectable: selectable,
                hint: hint,
                contextLabel: contextLabel,
                controlStartIndex: controlStart,
                reminderCard: activeReminderCardDict,
                terminalPickerID: terminalPickerID,
                terminalCard: activeTerminalCard,
                quickNotesPage: activeQuickNotesPage,
                pageControls: activePageControls
            )
            if normalizedTitle == "MESSAGES" {
                cachedParentLists["MESSAGES"] = snap
            } else if normalizedTitle == "MAIL" {
                cachedParentLists["MAIL"] = snap
            } else if normalizedTitle == "QUICKNOTES" || normalizedTitle == "QUICKNOTES · EMPTY" {
                cachedParentLists["QUICKNOTES"] = snap
            } else if normalizedTitle == "AGENT TERMINAL" {
                cachedParentLists["AGENT TERMINAL"] = snap
            } else if normalizedTitle.hasPrefix("AGENT TERMINAL · "),
                      normalizedTitle != "AGENT TERMINAL · CHECK",
                      normalizedTitle != "AGENT TERMINAL · RETRY" {
                cachedParentLists["AGENT TERMINAL · SESSION"] = snap
            }

            renderCurrentListPage(title: title, selectable: selectable, hint: hint)

        case "hud.text":
            let containerId = Self.intValue(object["containerId"]) ?? 0
            let text = (object["text"] as? String) ?? ""
            let contentKind = (object["contentKind"] as? String) ?? ""
            let traceId = (object["traceId"] as? String) ?? ""
            if containerId == 1, activeConfirm != nil {
                return
            }
            if containerId == 6 {
                // Home notifications summary slot (Cards.pluginConnected); keep Home active
                // only when no notification popup or transition is on screen.
                if case .home = surfaceMode, !isSteppingNotificationCard, activeNotificationPopup == nil {
                    scheduleCoalescedHomeRender()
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
                    presentTransientNotificationPopup(traceId: traceId, rawText: text,
                                                      isCue: contentKind == "quickNoteCue")
                }
            } else if !text.isEmpty || !contentKind.isEmpty {
                let isQN = text.contains("QUICKNOTES") || contentKind == "quicknotes"
                if isQN {
                    dismissNotificationPopupIfActive(restoreUnderlying: false)
                    activeListRequestId = nil
                    lastQuickNotesMode = true
                    lastVoiceStatus = "QUICKNOTES"
                    lastVoiceText = text
                    activeReaderPages = G2FirmwareText.paginateFromEnd(text, maxWidth: 544, lineCapacity: 7)
                    activeReaderPageIndex = max(0, activeReaderPages.count - 1)
                    surfaceMode = .liveVoiceAndNotes
                    renderLiveVoiceAndNotes()
                }
                // Non-QuickNotes raw `hud.text` (e.g. confirm-gate reminders) MUST NOT
                // silently mount JOAT's AssistantConversationSurface unprompted.
            }

        case "assistant.conversation":
            let op = (object["operation"] as? String) ?? "replace"
            let incomingCid = ((object["conversationId"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            let incomingRev = Self.intValue(object["revision"]) ?? 0
            // A list may temporarily cover this conversation without retiring it.
            let sameCard = incomingCid.isEmpty
                ? activeConversationOverlay && activeConversationId == nil
                : incomingCid == activeConversationId
            if sameCard, incomingRev > 0, incomingRev < activeConversationRevision { return }
            if op == "dismiss" {
                retireConversationId(incomingCid.isEmpty ? activeConversationId : incomingCid)
                if sameCard || (incomingCid.isEmpty && activeConversationOverlay) {
                    dismissConversationOverlay(notifyBrain: false)
                }
                return
            }
            if !incomingCid.isEmpty, retiredConversationIds.contains(incomingCid) {
                return
            }
            dismissNotificationPopupIfActive(restoreUnderlying: false)
            activeAssistantOverlay = nil
            overlaySettleWork?.cancel()
            overlaySettleWork = nil
            let turns = object["turns"] as? [[String: String]] ?? []
            let state = (object["state"] as? String) ?? "ready"
            var parsedTurns = turns.suffix(16).map { t in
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
            // Follow the tail until a swipe leaves it. Anchor the first visible
            // line across partial replies, follow-up expiry and history eviction.
            let dropped = max(0, Self.intValue(object["earlierTurnCount"]) ?? 0)
            if sameCard && conversationScrollFromTail > 0 {
                let removed = max(0, dropped - conversationDroppedTurns)
                // Offsets count scroll positions, not text lines. Count the
                // positions in the surviving prefix before adding new text.
                let remaining = removed == 0 ? conversationMaxScroll() :
                    GlassTemplates.joatAssistantConversationMaxScroll(
                        turns: Array(conversationTurns.dropFirst(removed)), state: conversationState,
                        minLineCapacity: conversationOverlayLineCapacity)
                let first = max(0, remaining - conversationScrollFromTail)
                let maxScroll = GlassTemplates.joatAssistantConversationMaxScroll(
                    turns: parsedTurns, state: state, minLineCapacity: conversationOverlayLineCapacity)
                conversationScrollFromTail = max(0, maxScroll - first)
            } else {
                conversationScrollFromTail = 0
            }
            if !sameCard && !incomingCid.isEmpty { retireConversationId(activeConversationId) }
            conversationDroppedTurns = dropped
            activeConversationId = incomingCid.isEmpty ? nil : incomingCid
            activeConversationRevision = incomingRev
            retireActivePromptForSurfaceTransition()
            continuationWork?.cancel()
            continuationWork = nil
            let listening = object["listening"] as? Bool == true
            if state == "ready", parsedTurns.last?.0 == "assistant",
               let ms = Self.intValue(object["continueAfterMs"]), (1...86_400_000).contains(ms) {
                // A follow-up window expiring updates the listening flag on the
                // same finished reply. It must not restart the reading interval.
                let sameReply = sameCard && conversationState == "ready" &&
                    conversationTurns.elementsEqual(parsedTurns) { $0.role == $1.0 && $0.text == $1.1 }
                if !sameReply || continuationDeadline == nil || listening {
                    continuationDeadline = .now() + .milliseconds(ms)
                }
            } else {
                continuationDeadline = nil
            }
            conversationListening = listening
            conversationTurns = parsedTurns
            conversationState = state
            conversationContinuePrompt = false
            if !sameCard {
                conversationOverlayLineCapacity = 7
            }
            activeConversationOverlay = true
            renderAssistantConversationOverlay()

        case "assistant.overlay":
            // Exact port of `HudPresenter.showAssistantOverlay` / `paintNativeAnswerPage`:
            // dedicated full-width (`inset: false`) text page over any surface, NEVER hijacking Home's hint.
            let op = (object["operation"] as? String) ?? "replace"
            if op == "replace" || op == "append" {
                let incoming = (object["text"] as? String) ?? ""
                guard !incoming.isEmpty else { return }
                let presentation = (object["presentation"] as? String) ?? "answer"
                let answersWearer = (object["answersWearer"] as? Bool) ?? false
                if case .agentTerminal = surfaceMode, !answersWearer {
                    return
                }
                overlaySettleWork?.cancel()
                overlaySettleWork = nil
                let fullText = (op == "append") ? ((activeAssistantOverlay?.text ?? "") + incoming) : incoming
                let pages = G2FirmwareText.paginateMeasured(fullText, maxWidth: 568, lineCapacity: 7)
                let pageIndex = (op == "append")
                    ? min(activeAssistantOverlay?.pageIndex ?? 0, max(0, pages.count - 1))
                    : 0
                activeAssistantOverlay = (text: fullText, presentation: presentation, pages: pages, pageIndex: pageIndex)
                if activeConfirm == nil && activePrompt == nil && !activeConversationOverlay {
                    renderActiveAssistantOverlay()
                }
            } else if op == "settle" {
                overlaySettleWork?.cancel()
                overlaySettleWork = nil
                guard let overlay = activeAssistantOverlay else { return }
                // Multipage answers stay until the wearer explicitly dismisses (`HudPresenter.ts:1877`).
                if overlay.pages.count > 1 { return }
                let ms = max(1_000, min(15_000, Self.intValue(object["dismissAfterMs"]) ?? 5_000))
                let expectedText = overlay.text
                let work = DispatchWorkItem { [weak self] in
                    guard let self else { return }
                    self.overlaySettleWork = nil
                    if self.activeAssistantOverlay?.text == expectedText {
                        self.activeAssistantOverlay = nil
                        self.restoreCurrentBaseSurface()
                    }
                }
                overlaySettleWork = work
                DispatchQueue.main.asyncAfter(deadline: .now() + Double(ms) / 1000.0, execute: work)
            } else if op == "dismiss" {
                overlaySettleWork?.cancel()
                overlaySettleWork = nil
                if activeAssistantOverlay != nil {
                    activeAssistantOverlay = nil
                    restoreCurrentBaseSurface()
                }
            }

        case "prompt.present":
            // A prompt takes microphone ownership. Its input handler consumes the
            // eventual release, so retire the previous hold before opening it.
            // Finish a held note as a release. Menu cancellation would undo a
            // recent tap-to-pause and resume recording behind the prompt.
            cancelControlHold(finishNote: true)
            pendingPromptDismissRestoreWork?.cancel()
            pendingPromptDismissRestoreWork = nil
            pendingRetryRestoreWork?.cancel()
            pendingRetryRestoreWork = nil
            dismissNotificationPopupIfActive(restoreUnderlying: false)
            activeConversationOverlay = false
            activeAssistantOverlay = nil
            overlaySettleWork?.cancel()
            overlaySettleWork = nil
            let pid = (object["promptId"] as? String) ?? (object["id"] as? String) ?? ""
            let question = (object["question"] as? String) ?? "Speak now"
            let binding = (object["presentationBinding"] as? String) ?? (object["binding"] as? String) ?? ""
            let gen: String = {
                if let s = object["connectionGeneration"] as? String, !s.isEmpty { return s }
                if let n = Self.intValue(object["connectionGeneration"]) { return String(n) }
                if let s = object["gen"] as? String, !s.isEmpty { return s }
                return "0"
            }()
            let ownerKind = (object["ownerKind"] as? String) ?? ""
            let ownerId = (object["ownerId"] as? String) ?? ""
            let field = (object["field"] as? String) ?? ""
            let src = (object["source"] as? String) ?? activeMicSource
            let expiresMs = max(3_000, min(120_000, Self.intValue(object["expiresInMs"]) ?? 45_000))
            let nextPrompt = ActivePromptState(
                id: pid,
                question: question,
                binding: binding,
                gen: gen,
                ownerKind: ownerKind,
                ownerId: ownerId,
                field: field,
                expiresAt: Date().addingTimeInterval(Double(expiresMs) / 1000.0 + 2.0),
                commitClickedAt: nil
            )
            if activePrompt == nil {
                promptOverlayLineCapacity = 3
            }

            // Inline terminal prompt (`HudPresenter.ts:1441` + `NativeTerminalSurface.ts:1176`)
            if ownerKind == "terminal", case .agentTerminal = surfaceMode {
                activePrompt = nextPrompt
                activePromptPartial = ""
                terminalInlinePrompt = (id: pid, question: question, partial: "", transcribing: false, binding: binding, gen: gen)
                setMicOpen(true, source: src, refreshSpine: false)
                renderAgentTerminal()
            } else {
                terminalInlinePrompt = nil
                activePrompt = nextPrompt
                activePromptPartial = ""
                setMicOpen(true, source: src, refreshSpine: false)
                renderPromptReplyCard()
            }
            emitUplink("prompt.ack", [
                "promptId": pid,
                "presentationBinding": binding,
                "connectionGeneration": gen,
                "source": src,
                "success": true,
            ])

        case "prompt.partial":
            let pid = (object["promptId"] as? String) ?? ""
            let text = (object["text"] as? String) ?? ""
            if var tip = terminalInlinePrompt, (tip.id.isEmpty ? pid.isEmpty : tip.id == pid) {
                activePromptPartial = text
                tip.partial = text
                // Tapped with nothing heard: the brain is listening again.
                if text.isEmpty { tip.transcribing = false }
                terminalInlinePrompt = tip
                if var cur = activePrompt, (cur.id.isEmpty ? pid.isEmpty : cur.id == pid) {
                    cur.commitClickedAt = nil
                    // The brain's 45 s restart with every word; so does this card.
                    cur.expiresAt = max(cur.expiresAt, Date().addingTimeInterval(47))
                    activePrompt = cur
                }
                renderAgentTerminal()
            } else if var cur = activePrompt, (cur.id.isEmpty ? pid.isEmpty : cur.id == pid) {
                cur.commitClickedAt = nil
                activePrompt = cur
                activePromptPartial = text
                renderPromptReplyCard()
            }

        case "prompt.cancel":
            let pid = (object["promptId"] as? String) ?? ""
            if !pid.isEmpty,
               let cur = activePrompt, cur.id != pid,
               terminalInlinePrompt?.id != pid {
                return
            }
            let wasInline = terminalInlinePrompt != nil
            terminalInlinePrompt = nil
            activePrompt = nil
            activePromptPartial = ""
            promptOverlayLineCapacity = 3
            restoreRestingMicState(refreshSpine: false)
            // Coalesce base-surface restore by 20 ms so synchronous Stage 1 -> Stage 2
            // (`prompt.cancel` immediately followed by `confirm.request`) or replacement
            // `prompt.present` transitions in ONE atomic frame with zero flicker back to the list.
            pendingPromptDismissRestoreWork?.cancel()
            let work = DispatchWorkItem { [weak self] in
                guard let self else { return }
                self.pendingPromptDismissRestoreWork = nil
                guard self.activePrompt == nil, self.activeConfirm == nil else { return }
                if wasInline, case .agentTerminal = self.surfaceMode {
                    self.renderAgentTerminal()
                } else {
                    self.restoreCurrentBaseSurface()
                }
            }
            pendingPromptDismissRestoreWork = work
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.02, execute: work)

        case "confirm.request":
            cancelControlHold()
            // Cancel any transient notification popup or Stage 1 prompt so Confirm owns the modal stack.
            pendingPromptDismissRestoreWork?.cancel()
            pendingPromptDismissRestoreWork = nil
            pendingRetryRestoreWork?.cancel()
            pendingRetryRestoreWork = nil
            notificationCardTimer?.cancel()
            notificationCardTimer = nil
            activeNotificationPopup = nil
            activeAssistantOverlay = nil
            overlaySettleWork?.cancel()
            overlaySettleWork = nil
            terminalInlinePrompt = nil
            activePrompt = nil
            activePromptPartial = ""
            promptOverlayLineCapacity = 3
            activeConversationOverlay = false
            restoreRestingMicState(refreshSpine: false)
            let actionId = (object["actionId"] as? String) ?? ""
            let challengeId = (object["challengeId"] as? String) ?? ""
            let sessionId = (object["sessionId"] as? String) ?? ""
            let payloadDigest = (object["payloadDigest"] as? String) ?? ""
            let previewDigest = (object["previewDigest"] as? String) ?? ""
            let prompt = (object["prompt"] as? String) ?? "Confirm action?"
            let diagKind = object["diagnosticKind"] as? String
            let purpose = object["purpose"] as? String
            let msgUIActionId = object["messageUIActionId"] as? String
            let isTerminalInput = (purpose == "terminal_input" || diagKind == "terminal" || diagKind == "terminal_input")
            let canRetry = (object["allowRetry"] as? Bool) ?? (diagKind == "messages" || diagKind == "mail" || msgUIActionId != nil)
            let deadlineMs = (object["expiresAtMs"] as? NSNumber)?.doubleValue
            let secondsLeft = deadlineMs.map { ($0 / 1000 - Date().timeIntervalSince1970).rounded() } ?? 0
            let windowSeconds = Int(secondsLeft > 0 ? secondsLeft : ConfirmGate.windowSeconds(for: diagKind))
            activeConfirm = ActiveConfirmState(
                actionId: actionId,
                challengeId: challengeId,
                sessionId: sessionId,
                payloadDigest: payloadDigest,
                previewDigest: previewDigest,
                prompt: prompt,
                diagnosticKind: isTerminalInput ? "terminal_input" : diagKind,
                messageUIActionId: msgUIActionId,
                isTerminalInput: isTerminalInput,
                canRetry: canRetry,
                windowSeconds: windowSeconds
            )
            renderActiveConfirmModal()

        case "confirm.cancel":
            let actionId = object["actionId"] as? String
            if actionId == nil || activeConfirm?.actionId == actionId {
                activeConfirm = nil
                presenter.popModal(restore: false)
                if activePrompt == nil && pendingRetryRestoreWork == nil {
                    restoreCurrentBaseSurface()
                }
            }

        case "navigation.origin.request":
            handleNavigationOriginRequest(object)

        case "navigation.view":
            stopSurfaceTickers()
            dismissNotificationPopupIfActive(restoreUnderlying: false)
            activeConversationOverlay = false
            activeAssistantOverlay = nil
            navSessionId = object["sessionId"] as? String
            navRequestId = object["requestId"] as? String
            navGeneration = Self.intValue(object["generation"]) ?? navGeneration
            let nav = (object["navigation"] as? [String: Any]) ?? object
            navViewKind = (nav["view"] as? String) ?? "destination"
            navInteraction = (nav["interaction"] as? String) ?? (navViewKind == "guidance" ? "none" : "stationary")
            navViewTitle = (nav["primary"] as? String) ?? "Navigation"
            navViewSecondary = (nav["secondary"] as? String) ?? ""
            navViewHint = (nav["hint"] as? String) ?? ""
            navOptions = nav["options"] as? [String] ?? []
            navChoiceIds = nav["choiceIds"] as? [String] ?? []
            navSelectedIndex = max(0, min(max(0, navOptions.count - 1), Self.intValue(nav["selectedIndex"]) ?? 0))
            if let mode = nav["mode"] as? String, !mode.isEmpty {
                navMode = mode
            } else if navViewKind != "guidance" {
                navMode = ""
            }
            if let man = nav["maneuver"] as? String, !man.isEmpty {
                navManeuver = man
            } else if navViewKind != "guidance" {
                navManeuver = "straight"
            }
            navManeuverDistanceM = (nav["maneuverDistanceM"] as? NSNumber)?.doubleValue
            if let rem = (nav["remainingDistanceM"] as? NSNumber)?.doubleValue {
                navRemainingDistanceM = rem
                if navTotalM <= 0 { navTotalM = rem }
            } else {
                navRemainingDistanceM = nil
            }
            if let eta = (nav["etaMinutes"] as? NSNumber)?.doubleValue {
                navEtaMin = eta
            } else {
                navEtaMin = .nan
            }
            navProgressFraction = (nav["progress"] as? NSNumber)?.doubleValue
            if let spd = (nav["speedMps"] as? NSNumber)?.doubleValue {
                navSpeedMps = spd
                navHasSpeed = true
            } else {
                navSpeedMps = 0
                navHasSpeed = false
            }
            if let mapObj = nav["map"] as? [String: Any] {
                applyNavigationMapObject(mapObj)
            }
            retireActivePromptForSurfaceTransition()
            surfaceMode = .navigation
            renderNavigation()
            if let req = navRequestId, let sid = navSessionId {
                emitUplink("navigation.view.ack", [
                    "sessionId": sid,
                    "requestId": req,
                    "generation": navGeneration,
                    "outcome": "bridge_acknowledged",
                ])
            }

        case "navigation.route":
            retireActivePromptForSurfaceTransition()
            installNavigationRoute(object)

        case "navigation.fix":
            processNavigationFix(object)

        case "navigation.resume":
            guard let current = navSessionId, current == object.string("sessionId") else { return }
            retireActivePromptForSurfaceTransition()
            surfaceMode = .navigation
            renderNavigation()

        case "navigation.stop":
            if let id = object.string("sessionId"), let current = navSessionId, id != current { return }
            navSessionId = nil
            navCoalesceWork?.cancel()
            navCoalesceWork = nil
            navMapRasterGeneration &+= 1
            navMapRasterInFlight = false
            navHeaderRasterInFlight = false
            navRouteId = nil
            navGeometry.removeAll()
            navSteps.removeAll()
            navLastTurnBadgeBMP4 = nil
            navLastSchematicBMP4 = nil
            navLastSchematicPoint = nil
            navLastSchematicUpdatedAt = .distantPast
            navLastSchematicManeuver = ""
            navLastFixPoint = nil
            navStaleWork?.cancel()
            navStaleWork = nil
            navLastFixAt = nil
            navRemainingDistanceM = nil
            navManeuverDistanceM = nil
            navProgressFraction = nil
            navPausedForReroute = false
            navRerouteRequested = false
            if case .navigation = surfaceMode {
                surfaceMode = .home
                renderHome(force: true)
            }

        case "agent_terminal.view":
            handleAgentTerminalView(object)

        case "productivity.view":
            if let prod = object["productivity"] as? [String: Any] {
                let domain = (prod["domain"] as? String) ?? (object["domain"] as? String) ?? ""
                if domain == "reminders" || domain == "calendar" {
                    reminderStatusTimer?.cancel()
                    reminderStatusTimer = nil
                    let phase = (prod["phase"] as? String) ?? ""
                    let title = (prod["title"] as? String) ?? "Reminder"
                    let primary = (prod["primary"] as? String) ?? "Reminders"
                    let secondary = (prod["secondary"] as? String) ?? ""
                    let monitoringArmed = (prod["monitoringArmed"] as? Bool) ?? false
                    let phaseLabel = Self.productivityPhaseLabel(phase)
                    let domainLabel = (domain == "calendar") ? "Calendar" : "Reminders"

                    if Self.usesActionPillLayout(phase) {
                        // Exact `HudPresenter.showActionPill` (`HudPresenter.ts:3460-3464`):
                        // 5s receipt overlay returning cleanly to the underlying Reminders list or Home.
                        activeReminderDue = nil
                        overlaySettleWork?.cancel()
                        overlaySettleWork = nil
                        let text = "\(phaseLabel) · \(title)\n\(primary)"
                        let pages = G2FirmwareText.paginateMeasured(text, maxWidth: 568, lineCapacity: 7)
                        activeAssistantOverlay = (text: text, presentation: "receipt", pages: pages, pageIndex: 0)
                        if activeConfirm == nil && activePrompt == nil && !activeConversationOverlay {
                            renderActiveAssistantOverlay()
                        }
                        if phase != "verifying" {
                            let expected = text
                            let work = DispatchWorkItem { [weak self] in
                                guard let self else { return }
                                self.overlaySettleWork = nil
                                if self.activeAssistantOverlay?.text == expected {
                                    self.activeAssistantOverlay = nil
                                    self.restoreCurrentBaseSurface()
                                }
                            }
                            overlaySettleWork = work
                            DispatchQueue.main.asyncAfter(deadline: .now() + Reminders.receiptSeconds, execute: work)
                        }
                    } else {
                        // Exact `HudPresenter.renderNativeProductivityPage` (`HudPresenter.ts:3388-3443`):
                        // full-width (`inset: false`) text page with `["Reminders · PHASE", title, primary, secondary]`.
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
                        } else {
                            activeReminderDue = nil
                        }
                        let source = ["\(domainLabel) · \(phaseLabel)", title, primary, secondary]
                            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                            .filter { !$0.isEmpty }
                            .joined(separator: "\n")
                        let rawHint = Self.productivityActionHint(phase: phase, monitoringArmed: monitoringArmed)
                        activeReaderTitle = (phase == "due") ? "REMINDERS · DUE" : "REMINDERS · STATUS"
                        activeListPreview = source
                        activeReaderRawHint = rawHint
                        activeReaderInset = false
                        activeReaderScrolls = false
                        activeReaderPages = G2FirmwareText.paginateMeasured(source, maxWidth: 568, lineCapacity: 7)
                        activeReaderPageIndex = 0
                        surfaceMode = .detailCard
                        renderDetailCardReader()
                    }
                } else {
                    homePanels["pomodoro"] = ["tab": "pomodoro", "pomodoro": prod]
                    if case .home = surfaceMode {
                        renderHome(force: false)
                    } else if case .list(let title, _, _, _) = surfaceMode, title.uppercased().hasPrefix("POMODORO") {
                        presentHomePanelList(tab: "pomodoro")
                    }
                }
            }

        default:
            break
        }
    }

    // MARK: - Rendering Templates

    // MARK: - Spine, Surface Helpers & Text-Page Classification (`CapabilityMenu.ts` / `HudPresenter.ts`)

    private static let textPageTitles: Set<String> = [
        "MESSAGES · CONVERSATION", "MAIL · CONVERSATION",
        "QUICKNOTES · NOTE", "QUICKNOTES · DETAIL", "QUICKNOTES · NEW NOTE",
        "QUICKNOTES · CUE", "QUICKNOTES · PREP",
        "NOTIFICATIONS · DETAIL", "NEWS · ARTICLE", "SEARCH · RESULT",
        "MESSAGES · REVIEW", "MESSAGES · COMPOSE", "MESSAGES · SETUP", "MESSAGES · ACCESS",
        "MESSAGES · RETRY", "MESSAGES · SENT", "MESSAGES · FAILED", "MESSAGES · CANCELLED",
        "MESSAGES · UNCERTAIN",
        "MAIL · REVIEW", "MAIL · COMPOSE", "MAIL · SETUP", "MAIL · ACCESS",
        "MAIL · RETRY", "MAIL · SENT", "MAIL · FAILED", "MAIL · CANCELLED",
        "MAIL · UNCERTAIN",
        "ACTIVITY · EMPTY",
        "PLANNING · REFRESH", "PLANNING · REMINDER", "REMINDERS · DETAIL", "AGENT TERMINAL · CHECK",
    ]

    private static let reviewReaderTitles: Set<String> = [
        "MESSAGES · REVIEW", "MAIL · REVIEW", "AGENT TERMINAL · CHECK",
    ]

    /// Long texts the wearer scrolls seven lines at a time; every other text page shows `n/m`.
    private static let scrollReaders: Set<String> = [
        "NEWS · ARTICLE", "SEARCH · RESULT",
        "MESSAGES · CONVERSATION", "MAIL · CONVERSATION",
        "QUICKNOTES · NOTE", "QUICKNOTES · DETAIL",
        "QUICKNOTES · CUE", "QUICKNOTES · PREP",
    ]

    private static func usesTextPage(_ normalizedTitle: String) -> Bool {
        if textPageTitles.contains(normalizedTitle) { return true }
        return normalizedTitle.range(of: #"^(PLANNING|CALENDAR|TASKS) · (EVENT|REMINDER)$"#, options: .regularExpression) != nil
    }

    private static func liveNoteHint(pageCount: Int, rawHint: String) -> String {
        if pageCount <= 1 { return G2FirmwareText.formatHint(rawHint) }
        return G2FirmwareText.formatHint("\(rawHint) · swipe: page")
    }

    private static func scrollHint(_ rawHint: String) -> String {
        let trimmed = rawHint.trimmingCharacters(in: .whitespacesAndNewlines)
        return G2FirmwareText.formatHint(trimmed.isEmpty ? "swipe: scroll" : "swipe: scroll · \(trimmed)")
    }

    private static func answerPageHint(page: Int, count: Int) -> String {
        count > 1 ? "\(page + 1)/\(count) · swipe: page · tap: dismiss" : "tap: dismiss"
    }

    private static func textPageHint(page: Int, count: Int, macHint: String, review: Bool = false) -> String {
        let hint = G2FirmwareText.formatHint(macHint)
        if count <= 1 { return hint }
        let pageSwipes: Set<String> = ["swipe: previous", "swipe: more", "swipe: page"]
        let clauses = hint.components(separatedBy: " · ").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        let swipes = clauses.filter { $0.hasPrefix("swipe:") }
        if swipes.contains(where: { !pageSwipes.contains($0) }) {
            return "\(page + 1)/\(count) · \(hint)"
        }
        let back = page > 0 || swipes.contains(where: { $0 != "swipe: more" })
        let more = page < count - 1 || swipes.contains(where: { $0 != "swipe: previous" })
        let swipe: String? = (back && more) ? "swipe: page" : (more ? "swipe: more" : (back ? "swipe: previous" : nil))
        let last = page == count - 1
        let rest = clauses.filter { !$0.hasPrefix("swipe:") && (last || !review || !$0.hasPrefix("tap:")) }
        var out = ["\(page + 1)/\(count)"]
        if let swipe { out.append(swipe) }
        out.append(contentsOf: rest)
        return out.joined(separator: " · ")
    }

    private static func usesActionPillLayout(_ phase: String) -> Bool {
        switch phase {
        case "verifying", "saved", "monitoring", "completed", "cancelled", "not_saved": return true
        default: return false
        }
    }

    private static func productivityPhaseLabel(_ phase: String) -> String {
        switch phase {
        case "verifying": return "VERIFYING"
        case "saved": return "SAVED"
        case "monitoring": return "MONITORING"
        case "completed": return "COMPLETED"
        case "failed": return "FAILED"
        case "check": return "UNCERTAIN"
        case "cancelled": return "CANCELLED"
        case "not_saved": return "NOT SAVED"
        case "due": return "DUE NOW"
        default: return phase.uppercased()
        }
    }

    private static func productivityActionHint(phase: String, monitoringArmed: Bool) -> String {
        if phase == "due" { return "tap: complete · 2x tap: Reminders" }
        if phase == "saved" && monitoringArmed { return "2x tap: Reminders · monitoring next" }
        return "2x tap: Reminders"
    }

    /// Exact 1:1 port of `TerminalPickerCard.composeTerminalPickerCard` (`TerminalPickerCard.ts:59-125`).
    private static func composeTerminalPickerCard(
        title: String,
        items: [String],
        explicit: [String: Any]?
    ) -> (mode: String, dim: String, bright: String)? {
        let norm = title.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
        let isFleet = (norm == "AGENT TERMINAL")
        let isAgent = norm.hasPrefix("AGENT TERMINAL · ")
            && norm != "AGENT TERMINAL · CHECK"
            && norm != "AGENT TERMINAL · RETRY"
        guard isFleet || isAgent else { return nil }

        if let explicit,
           let mode = explicit["mode"] as? String, (mode == "fleet" || mode == "agent"),
           let bright = explicit["bright"] as? String,
           let dim = explicit["dim"] as? String {
            return (mode: mode, dim: dim, bright: bright)
        }

        if isFleet {
            var working = 0
            var approvals = 0
            var ready = 0
            for row in items {
                let lower = row.lowercased()
                if lower.contains("approval") { approvals += 1 }
                else if lower.contains("running") || lower.contains("working") || lower.contains("busy") { working += 1 }
                else { ready += 1 }
            }
            let header = "MAC FLEET · \(items.count) LIVE"
            let statusLine = approvals > 0
                ? "◆ \(approvals) Approval needed"
                : (working > 0 ? "■ \(working) Working now" : "● All agents ready")
            let bright = [header, " ", statusLine, " ", " ", " "].joined(separator: "\n")
            let dim = [
                " ",
                "● \(working) Working · ○ \(ready) Ready",
                " ",
                "◆ \(approvals) Approval\(approvals == 1 ? "" : "s")",
                " ",
                "» Tap right to open",
            ].joined(separator: "\n")
            return (mode: "fleet", dim: dim, bright: bright)
        }

        let laneLabel = String(norm.dropFirst("AGENT TERMINAL · ".count)).trimmingCharacters(in: .whitespaces)
        let activeRow = items.first { $0.trimmingCharacters(in: .whitespaces).lowercased().hasPrefix("active") }
        let savedCount = items.filter { row in
            let t = row.trimmingCharacters(in: .whitespaces)
            return !t.isEmpty && !t.hasPrefix("+") && !t.lowercased().hasPrefix("active")
        }.count
        let activeSummary: String = {
            guard let activeRow else { return "Ready for new prompt" }
            return activeRow.replacingOccurrences(of: #"(?i)^active\s*·\s*"#, with: "", options: .regularExpression)
                .trimmingCharacters(in: .whitespaces)
        }()
        let bright = [laneLabel.isEmpty ? "AGENT" : laneLabel, " ", activeRow != nil ? "● LIVE SESSION" : "○ READY", " ", " ", " "].joined(separator: "\n")
        let dim = [
            " ",
            "\(savedCount) saved session\(savedCount == 1 ? "" : "s")",
            " ",
            activeSummary,
            " ",
            "» Tap session or + New",
        ].joined(separator: "\n")
        return (mode: "agent", dim: dim, bright: bright)
    }

    private func caseMatchesLiveNotes() -> Bool {
        if case .liveVoiceAndNotes = surfaceMode { return lastQuickNotesMode }
        return false
    }

    private func stopSurfaceTickers() {
        timekeepingTicker?.cancel()
        timekeepingTicker = nil
        terminalTicker?.cancel()
        terminalTicker = nil
    }

    private func armTimekeepingTicker() {
        timekeepingTicker?.cancel()
        timekeepingTicker = nil
        guard session.isReady,
              case .list(let title, _, _, _) = surfaceMode,
              title.uppercased().hasPrefix("POMODORO"),
              let pomo = homePanels["pomodoro"]?["pomodoro"] as? [String: Any] else { return }
        let mode = (pomo["mode"] as? String) ?? ((pomo["phase"] as? String) == "timer" ? "timer" : "pomodoro")
        let running: Bool = {
            if mode == "stopwatch" { return (pomo["stopwatch"] as? [String: Any])?["running"] as? Bool ?? false }
            if mode == "timer" {
                if let t = pomo["timer"] as? [String: Any] { return (t["running"] as? Bool) ?? false }
                return (pomo["running"] as? Bool) ?? false
            }
            return (pomo["running"] as? Bool) ?? false
        }()
        guard running else { return }
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.timekeepingTicker = nil
            guard case .list(let t, let sel, _, _) = self.surfaceMode,
                  t.uppercased().hasPrefix("POMODORO") else { return }
            self.renderCurrentListPage(title: t, selectable: sel, hint: self.activeListHint)
        }
        timekeepingTicker = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.0, execute: work)
    }

    private func armTerminalTicker() {
        terminalTicker?.cancel()
        terminalTicker = nil
        guard session.isReady,
              case .agentTerminal = surfaceMode,
              terminalState == "running",
              terminalApprovals == 0,
              terminalInlinePrompt == nil else { return }
        let elapsed = terminalThinkingSince.map { Int(Date().timeIntervalSince($0)) } ?? 0
        let interval = elapsed < 60 ? 1.0 : 5.0
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.terminalTicker = nil
            guard case .agentTerminal = self.surfaceMode,
                  self.terminalState == "running",
                  self.terminalApprovals == 0,
                  self.terminalInlinePrompt == nil else { return }
            self.terminalSpinnerIndex = (self.terminalSpinnerIndex + 1) % 4
            self.renderAgentTerminal()
        }
        terminalTicker = work
        DispatchQueue.main.asyncAfter(deadline: .now() + interval, execute: work)
    }

    /// "4:38", or "4:38 PM" where there is room for it.
    private func currentClockString(meridiem: Bool = false) -> String {
        let date = clockNowProviderForTesting?() ?? Date()
        let cal = Calendar.current
        let h24 = cal.component(.hour, from: date)
        let m = cal.component(.minute, from: date)
        let h12 = h24 % 12 == 0 ? 12 : h24 % 12
        return String(format: "%d:%02d", h12, m) + (meridiem ? (h24 < 12 ? " AM" : " PM") : "")
    }

    /// The home status changed somewhere else (Mac, agents, notes).
    func homeStatusChanged() {
        if case .home = surfaceMode { scheduleCoalescedHomeRender() }
    }

    private func scheduleCoalescedHomeRender(delay: TimeInterval = 0.04) {
        homeCoalesceWork?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.homeCoalesceWork = nil
            if case .home = self.surfaceMode,
               !self.isSteppingNotificationCard,
               self.activeConfirm == nil,
               self.activePrompt == nil,
               !self.activeConversationOverlay,
               self.activeNotificationPopup == nil,
               self.activeAssistantOverlay == nil {
                self.renderHome(force: false)
            }
        }
        homeCoalesceWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
    }

    private func scheduleCoalescedNavRender(delay: TimeInterval = 0.05) {
        navCoalesceWork?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.navCoalesceWork = nil
            if case .navigation = self.surfaceMode {
                self.renderNavigation()
            }
        }
        navCoalesceWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
    }

    private func scheduleSpineClockTick() {
        spineClockTimer?.cancel()
        let now = clockNowProviderForTesting?() ?? Date()
        let sec = Calendar.current.component(.second, from: now)
        let delay = max(1.0, Double(60 - sec) + 0.05)
        let work = DispatchWorkItem { [weak self] in
            guard let self, self.session.isReady else { return }
            self.scheduleSpineClockTick()
            self.runSpineClockMinuteTick()
        }
        spineClockTimer = work
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
    }

    func runSpineClockMinuteTick() {
        guard session.isReady, !hubPageInBackground, !timeoutPageVisible else { return }
        guard session.scheduler.hasPageLease,
              var page = presenter.activeSpec, failedPageRecoveryWork == nil else { return }

        // Queue text even during a long image transfer. There is no need to
        // regenerate the map or reader artwork just to advance the minute.
        if !presenter.modalActive, case .home = surfaceMode,
           page.textContainers.contains(where: { $0.name == "time" }) {
            renderHome(force: false) // Also refreshes the date and what is running.
            return
        }
        if !presenter.modalActive,
           let clock = page.textContainers.firstIndex(where: { $0.name == "hdr-clock" }),
           let status = page.textContainers.firstIndex(where: { $0.name == "hdr-activity" }) {
            page.textContainers[clock].content = currentClockString()
            page.textContainers[status].content = GlassTemplates.activityText(activeActivityChips())
            presenter.present(page)
            return
        }

        // Keep the legacy image header out of an ongoing transfer or capture.
        guard !session.scheduler.inFlight, !session.scheduler.audioEnabled,
              !session.scheduler.hasPendingAudioEnable else { return }
        if case .navigation = surfaceMode, navViewKind == "guidance", !navFixIsStale { return }
        prewarmCommonHudTilesOffMain()
        refreshVisibleSurfaceForSpineTick()
    }

    private func prewarmCommonHudTilesOffMain(extraLabels: [String] = []) {
        let clock = currentClockString()
        let acts = activeActivityChips()
        let homeClock = " "
        var labels: [String] = ["JOAT"]
        let activeLbl = currentUnderlayTitle()
        if !labels.contains(activeLbl) { labels.append(activeLbl) }
        for extra in extraLabels where !labels.contains(extra) { labels.append(extra) }
        let uncachedPairs: [(String, Bool)] = labels.flatMap { lbl in
            [false, true].compactMap { mState in
                let cached = G2HudRasterizer.shared.isHeaderSpineCached(
                    clock: lbl == "JOAT" ? homeClock : clock, label: lbl,
                    activities: lbl == "JOAT" ? [] : acts, micOpen: mState
                )
                return cached ? nil : (lbl, mState)
            }
        }
        guard !uncachedPairs.isEmpty else { return }
        G2HudRasterizer.renderQueue.async {
            for (lbl, mState) in uncachedPairs {
                _ = G2HudRasterizer.shared.renderHeaderSpine(
                    clock: lbl == "JOAT" ? homeClock : clock, label: lbl,
                    activities: lbl == "JOAT" ? [] : acts, micOpen: mState
                )
            }
        }
    }

    private func refreshVisibleSurfaceForSpineTick() {
        guard session.scheduler.hasPageLease,
              presenter.activeSpec != nil,
              failedPageRecoveryWork == nil else { return }
        if activeConfirm != nil { return }
        if activePrompt != nil {
            if terminalInlinePrompt != nil, case .agentTerminal = surfaceMode {
                renderAgentTerminal()
            } else {
                renderPromptReplyCard()
            }
        } else if activeNotificationPopup != nil {
            renderActiveNotificationCard()
        } else if activeConversationOverlay {
            renderAssistantConversationOverlay()
        } else if activeAssistantOverlay != nil {
            renderActiveAssistantOverlay()
        } else {
            restoreCurrentBaseSurface()
        }
    }

    private func spineLabel(from title: String) -> String {
        let first = title.components(separatedBy: " · ").first?.trimmingCharacters(in: .whitespacesAndNewlines) ?? title
        return first.isEmpty ? "JOAT" : first.uppercased()
    }

    private static func pomodoroRemainingMs(_ pomo: [String: Any], nowMs: Double) -> Double {
        let running = (pomo["running"] as? Bool) ?? false
        if running, let endsAt = (pomo["endsAtUnixMs"] as? NSNumber)?.doubleValue {
            return max(0, endsAt - nowMs)
        }
        return max(0, (pomo["remainingMs"] as? NSNumber)?.doubleValue ?? ((pomo["lengthMs"] as? NSNumber)?.doubleValue ?? focusLengthMs))
    }

    /// The focus length set in JOAT Brain › Home.
    private static var focusLengthMs: Double { Double(JOATSettings.shared.pomodoro.focusMinutes * 60_000) }

    private static func timerRemainingMs(_ timer: [String: Any], nowMs: Double) -> Double {
        let running = (timer["running"] as? Bool) ?? false
        if running, let endsAt = (timer["endsAtUnixMs"] as? NSNumber)?.doubleValue {
            return max(0, endsAt - nowMs)
        }
        return max(0, (timer["remainingMs"] as? NSNumber)?.doubleValue ?? ((timer["lengthMs"] as? NSNumber)?.doubleValue ?? 300_000))
    }

    private static func stopwatchElapsedMs(_ sw: [String: Any], nowMs: Double) -> Double {
        let base = max(0, (sw["elapsedMs"] as? NSNumber)?.doubleValue ?? 0)
        let running = (sw["running"] as? Bool) ?? false
        if running, let startedAt = (sw["startedAtUnixMs"] as? NSNumber)?.doubleValue {
            return max(0, base + max(0, nowMs - startedAt))
        }
        return base
    }

    private func activeActivityChips() -> [String] {
        var chips: [String] = []
        let nowMs = (clockNowProviderForTesting?() ?? Date()).timeIntervalSince1970 * 1000.0
        if let pomo = homePanels["pomodoro"]?["pomodoro"] as? [String: Any],
           (pomo["running"] as? Bool) == true {
            let remMs = Self.pomodoroRemainingMs(pomo, nowMs: nowMs)
            if remMs > 0 {
                let mins = max(1, Int(ceil(remMs / 60_000.0)))
                let phase = (pomo["phase"] as? String) ?? "focus"
                let word = (phase == "break" || phase == "long_break") ? "Break" : "Focus"
                chips.append("\(word) \(mins)m")
            }
        }
        if !navGeometry.isEmpty, navTotalM > 0, case .navigation = surfaceMode {
            // Navigation already shows remaining distance on its own pod.
        } else if !navGeometry.isEmpty, navTotalM > 0 {
            let rem = navRemainingDistanceM ?? max(0, navTotalM - navProgressM)
            chips.append("→ \(formatNavigationDistance(rem))")
        }
        return chips
    }

    private func makeSpine(label: String, meridiem: Bool = false) -> (left: Data, right: Data) {
        let clock = currentClockString(meridiem: meridiem)
        return G2HudRasterizer.shared.renderHeaderSpine(
            clock: clock,
            label: label,
            activities: activeActivityChips(),
            micOpen: micIconOpen,
            battery: nil,
            charging: false
        )
    }

    /// Everything running now, for the tiles of the overview. Paused timers are not running.
    private func runningWork() -> [G2RunningWork] {
        let nowMs = (clockNowProviderForTesting?() ?? Date()).timeIntervalSince1970 * 1000.0
        func minutes(_ ms: Double) -> Int { max(1, Int(ceil(ms / 60_000.0))) }
        func done(_ left: Double, of length: Any?) -> Double? {
            guard let total = (length as? NSNumber)?.doubleValue, total > 0 else { return nil }
            return max(0, min(1, 1 - left / total))
        }
        var work: [G2RunningWork] = []
        if let pomo = homePanels["pomodoro"]?["pomodoro"] as? [String: Any] {
            let phase = (pomo["phase"] as? String) ?? "focus"
            let left = Self.pomodoroRemainingMs(pomo, nowMs: nowMs)
            if (pomo["running"] as? Bool) == true, phase != "idle", phase != "timer", left > 0 {
                work.append(G2RunningWork(
                    name: phase == "focus" ? "Focus" : "Break",
                    value: "\(minutes(left)) min left", fraction: done(left, of: pomo["lengthMs"])
                ))
            }
            if let timer = pomo["timer"] as? [String: Any], (timer["running"] as? Bool) == true {
                let left = Self.timerRemainingMs(timer, nowMs: nowMs)
                if left > 0 {
                    work.append(G2RunningWork(
                        name: "Timer", value: "\(minutes(left)) min left", fraction: done(left, of: timer["lengthMs"])
                    ))
                }
            }
            if let watch = pomo["stopwatch"] as? [String: Any], (watch["running"] as? Bool) == true {
                let past = Int(Self.stopwatchElapsedMs(watch, nowMs: nowMs) / 60_000.0)
                work.append(G2RunningWork(name: "Stopwatch", value: past < 1 ? "under 1 min" : "\(past) min"))
            }
        }
        if !navGeometry.isEmpty, navTotalM > 0 {
            let left = navRemainingDistanceM ?? max(0, navTotalM - navProgressM)
            let distance = formatNavigationDistance(left)
            work.append(G2RunningWork(
                name: "Navigation",
                value: navViewKind == "arrived" ? "arrived" : distance == "now" ? "almost there" : "\(distance) left",
                fraction: navProgressFraction ?? max(0, min(1, navProgressM / navTotalM))
            ))
        }
        return work + otherRunningWork()
    }

    /// "Thu, Dec 24  ·  41° Cloudy  ·  Mac online". A long weather text gives way to the Mac status.
    private func homeDayLine() -> String {
        let date = Self.homeDateFormatter.string(from: clockNowProviderForTesting?() ?? Date())
        let degrees = ambientTemp.trimmingCharacters(in: .whitespaces)
            .replacingOccurrences(of: "°?[FfCc]$", with: "°", options: .regularExpression)
        let condition = ambientCond.trimmingCharacters(in: .whitespaces)
        let weather = "\(degrees) \(condition.prefix(1).uppercased() + condition.dropFirst())"
            .trimmingCharacters(in: .whitespaces)
        let mac = macOnline().map { $0 ? "Mac online" : "Mac offline" }
        let gap = "  ·  "
        let others = [date, mac].compactMap { $0 }.joined(separator: gap)
        let room = 422 - G2FirmwareText.width(others + gap)
        return [date, G2FirmwareText.fitOneLine(weather, maxWidth: room), mac]
            .compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: gap)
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
            return Self.terminalHeadTitle(terminalFocus)
        case .prompt(_, _, let ownerKind, _):
            return ownerKind.isEmpty ? "JOAT" : ownerKind.uppercased()
        }
    }

    private static func notificationAge(atMs: Double, nowMs: Double = Date().timeIntervalSince1970 * 1000.0) -> String {
        let sec = max(0, (nowMs - atMs) / 1000.0)
        if sec < 60 { return "Now" }
        if sec < 3600 { return "\(Int(sec / 60))m ago" }
        if sec < 86_400 { return "\(Int(sec / 3600))h ago" }
        return "\(Int(sec / 86_400))d ago"
    }

    private static func cardId(_ card: [String: Any]) -> String {
        ((card["id"] as? String) ?? (card["traceId"] as? String) ?? "").lowercased()
    }

    /// Where the ">" stands now. When its notification is gone it stays at the same place.
    private var markedNotification: Int {
        guard let id = markedNotificationId else { return 0 }
        return homeNotificationCards.firstIndex { Self.cardId($0) == id }
            ?? max(0, min(homeNotificationCards.count - 1, markedNotificationIndex))
    }

    private func markNotification(_ index: Int, reading: Bool = false) {
        markedNotificationIndex = index
        markedNotificationId = reading || index > 0 ? homeNotificationCards[safe: index].map(Self.cardId) : nil
    }

    private var inboxFeedbackTimer: DispatchWorkItem?
    private var inboxFeedbackEpoch: UInt64?

    private var emptyInboxVisible: Bool {
        guard case .home = surfaceMode else { return false }
        return isConnected && session.isReady && !session.isDisconnecting &&
            !session.restartingControls && permitsRecovery && !activeConversationOverlay &&
            !hubPageInBackground && !timeoutPageVisible && homeNotificationCards.isEmpty
    }

    private func acknowledgeEmptyInboxInput(_ press: EnterpriseHubEvent.Press, from source: EnterpriseHubEvent.InputSource) {
        let gesture: String
        switch press {
        case .click: gesture = "Tap"
        case .doubleClick: gesture = "Double tap"
        case .scrollUp, .scrollDown: gesture = "Swipe"
        case .longPress, .longPressRelease: return
        }
        guard emptyInboxVisible else { return }
        inboxFeedbackTimer?.cancel()
        inboxFeedbackEpoch = session.scheduler.pageEpoch
        presenter.showEmptyInboxFeedback(source == .ring ? "R1 " + gesture.lowercased() : gesture)
        let timer = DispatchWorkItem { [weak self] in
            self?.inboxFeedbackTimer = nil
            self?.restoreEmptyInboxIfVisible()
        }
        inboxFeedbackTimer = timer
        DispatchQueue.main.asyncAfter(deadline: .now() + 1, execute: timer)
    }

    private func restoreEmptyInboxIfVisible() {
        guard let epoch = inboxFeedbackEpoch, inboxFeedbackTimer == nil,
              !hubPageInBackground, !timeoutPageVisible else { return }
        // A new layout owns its own resting text. Within this same layout,
        // defer restoration until the presenter can accept a text update.
        guard epoch == session.scheduler.pageEpoch else {
            inboxFeedbackEpoch = nil
            return
        }
        if session.scheduler.pageTransitionPending || presenter.modalActive {
            let retry = DispatchWorkItem { [weak self] in
                self?.inboxFeedbackTimer = nil
                self?.restoreEmptyInboxIfVisible()
            }
            inboxFeedbackTimer = retry
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5, execute: retry)
            return
        }
        inboxFeedbackEpoch = nil
        guard emptyInboxVisible else { return }
        presenter.showEmptyInboxFeedback(nil)
    }

    private func moveNotificationMark(by step: Int) {
        let from = markedNotification
        let to = max(0, min(homeNotificationCards.count - 1, from + step))
        guard to != from else { return }
        markNotification(to)
        renderHome(force: false)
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
        let meta = !popup.isCue && count > 1 ? "\(age) · \(idx + 1)/\(count)" : age
        let starts = GlassTemplates.notificationViewStarts(popup.text)
        if popup.browsing {
            notificationCardLockedLines = 6
        }
        // The overview around the card follows the ">" and the list.
        if case .home = surfaceMode, currentBasePageSpec != nil {
            currentBasePageSpec = homeOverviewPage()
        }
        // Locked geometry keeps every card in a stack on the same layout, so stepping sends only text.
        let (sl, sr) = makeSpine(label: currentUnderlayTitle(), meridiem: true)
        presenter.present(GlassTemplates.joatNotificationCard(
            spineLeft: sl,
            spineRight: sr,
            app: popup.app,
            meta: meta,
            senderAndBody: popup.text,
            underlay: currentBasePageSpec,
            menuItems: buildHomeMenu(),
            minBodyLines: notificationCardLockedLines,
            firstLine: starts[min(popup.view, starts.count - 1)]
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
                // Time on screen is not a read receipt or a tap on a Quick Notes cue.
                self.dismissNotificationPopupIfActive(restoreUnderlying: true)
            }
        }
        notificationCardTimer = work
        let seconds = popup.isCue ? QuickNotes.cueDuration() : 5.0
        DispatchQueue.main.asyncAfter(deadline: .now() + seconds, execute: work)
    }

    private func presentTransientNotificationPopup(traceId: String, rawText: String, isCue: Bool) {
        // A tap belongs to the card opened by the wearer. New arrivals
        // already live in the inbox or in the current note's cue list.
        guard activeNotificationPopup?.browsing != true else { return }
        if activeNotificationPopup == nil {
            notificationCardLockedLines = 1
        }
        activeNotificationPopup = popupStateFromRenderedText(traceId: traceId, rawText: rawText)
        activeNotificationPopup?.isCue = isCue
        renderActiveNotificationCard()
        armNotificationAutoHideTimer()
    }

    /// A tap on the overview opens the card at the ">" (`HudPresenter.ts:2238`).
    private func browseNotifications() {
        let index = markedNotification
        guard let card = homeNotificationCards[safe: index] else { return }
        markNotification(index, reading: true)
        notificationCardLockedLines = 6
        activeNotificationPopup = popupState(fromCard: card, browsing: true)
        notificationCardTimer?.cancel()
        notificationCardTimer = nil
        renderActiveNotificationCard()
    }

    /// A swipe on an opened card: first the rest of a long text, then the next or previous card.
    private func stepNotificationCard(by step: Int) {
        guard var popup = activeNotificationPopup, popup.browsing else {
            dismissNotificationPopupIfActive(restoreUnderlying: true)
            return
        }
        let view = popup.view + step
        if view >= 0, view < GlassTemplates.notificationViewStarts(popup.text).count {
            popup.view = view
            activeNotificationPopup = popup
            renderActiveNotificationCard()
            return
        }
        let count = homeNotificationCards.count
        guard count > 1 else {
            dismissNotificationPopupIfActive(restoreUnderlying: true)
            return
        }
        let current = homeNotificationCards.firstIndex { Self.cardId($0) == popup.id.lowercased() } ?? 0
        let next = (current + step + count) % count
        markNotification(next, reading: true)
        activeNotificationPopup = popupState(fromCard: homeNotificationCards[next], browsing: true)
        renderActiveNotificationCard()
    }

    /// Tap on a floating NotificationCard: marks it read, steps to the next unread, or closes (`HudPresenter.ts:2366`).
    private func tapNotificationCard() {
        guard let popup = activeNotificationPopup else { return }
        if popup.isCue {
            dismissNotificationPopupIfActive(restoreUnderlying: true)
            emitUplink("input", ["event": ["containerName": "notification-dismiss", "traceId": popup.id]])
            return
        }
        if !popup.id.isEmpty {
            homeNotificationCards.removeAll {
                (($0["id"] as? String) ?? ($0["traceId"] as? String) ?? "").lowercased() == popup.id.lowercased()
            }
        }
        if let next = homeNotificationCards.first {
            markNotification(0, reading: true)
            // Update `activeNotificationPopup` BEFORE `emitUplink` so synchronous `Cards.retire(popup.id)`
            // + `Cards.publish()` never tears down the popup or mounts Overview between cards.
            notificationCardLockedLines = 6
            activeNotificationPopup = popupState(fromCard: next, browsing: true)
            if !popup.id.isEmpty {
                isSteppingNotificationCard = true
                emitUplink("input", ["event": ["containerName": "notification-dismiss", "traceId": popup.id]])
                isSteppingNotificationCard = false
            }
            if let refreshedNext = homeNotificationCards.first {
                activeNotificationPopup = popupState(fromCard: refreshedNext, browsing: true)
                renderActiveNotificationCard()
                armNotificationAutoHideTimer()
            } else {
                activeNotificationPopup = nil
                notificationCardLockedLines = 1
                notificationCardTimer?.cancel()
                notificationCardTimer = nil
                if activeConfirm == nil && activePrompt == nil && !activeConversationOverlay && activeAssistantOverlay == nil {
                    restoreCurrentBaseSurface()
                }
            }
        } else {
            notificationCardTimer?.cancel()
            notificationCardTimer = nil
            activeNotificationPopup = nil
            notificationCardLockedLines = 1
            if !popup.id.isEmpty {
                isSteppingNotificationCard = true
                emitUplink("input", ["event": ["containerName": "notification-dismiss", "traceId": popup.id]])
                isSteppingNotificationCard = false
            }
            if activeConfirm == nil && activePrompt == nil && !activeConversationOverlay && activeAssistantOverlay == nil {
                restoreCurrentBaseSurface()
            }
        }
    }

    private func dismissNotificationPopupIfActive(restoreUnderlying: Bool) {
        notificationCardTimer?.cancel()
        notificationCardTimer = nil
        guard activeNotificationPopup != nil else { return }
        activeNotificationPopup = nil
        notificationCardLockedLines = 1
        if restoreUnderlying && activeConfirm == nil && activePrompt == nil && !activeConversationOverlay && activeAssistantOverlay == nil {
            restoreCurrentBaseSurface()
        }
    }

    private func renderActiveAssistantOverlay() {
        pendingRetryRestoreWork?.cancel()
        pendingRetryRestoreWork = nil
        guard let overlay = activeAssistantOverlay else { return }
        let idx = max(0, min(max(0, overlay.pages.count - 1), overlay.pageIndex))
        let body = overlay.pages[safe: idx] ?? overlay.text
        let hint = Self.answerPageHint(page: idx, count: max(1, overlay.pages.count))
        let (sl, sr) = makeSpine(label: currentUnderlayTitle())
        presenter.present(GlassTemplates.joatReaderPage(
            spineLeft: sl,
            spineRight: sr,
            body: body,
            hint: hint,
            inset: false,
            menuItems: buildHomeMenu()
        ))
    }

    private func conversationMaxScroll() -> Int {
        GlassTemplates.joatAssistantConversationMaxScroll(
            turns: conversationTurns, state: conversationState, minLineCapacity: conversationOverlayLineCapacity)
    }

    private var canOfferContinuation: Bool {
        session.isReady && !session.scheduler.closedByWearer && !session.hasActiveOtaOperation &&
        !hubPageInBackground && !timeoutPageVisible && activeConversationOverlay &&
        !conversationListening && conversationScrollFromTail == 0 &&
        activeConfirm == nil && activePrompt == nil && activeNotificationPopup == nil &&
        activeToolTitle == nil && !pendingPttHold
    }

    private func scheduleContinuation() {
        guard let due = continuationDeadline, !conversationContinuePrompt, canOfferContinuation else {
            continuationWork?.cancel()
            continuationWork = nil
            return
        }
        guard continuationWork == nil else { return }
        let id = activeConversationId, revision = activeConversationRevision
        let work = DispatchWorkItem { [weak self] in
            guard let self, self.activeConversationId == id,
                  self.activeConversationRevision == revision, self.continuationDeadline == due else { return }
            self.continuationWork = nil
            guard self.canOfferContinuation else { return }
            self.conversationContinuePrompt = true
            self.renderAssistantConversationOverlay()
        }
        continuationWork = work
        DispatchQueue.main.asyncAfter(deadline: due, execute: work)
    }

    private func scheduleThinkingTick() {
        scheduleContinuation()
        guard !hubPageInBackground, !timeoutPageVisible, !session.scheduler.closedByWearer,
              activeConversationOverlay, conversationState == "thinking",
              conversationTurns.last?.role == "user", conversationScrollFromTail == 0 else {
            conversationTick?.cancel()
            conversationTick = nil
            return
        }
        guard conversationTick == nil, session.isReady else { return }
        let tick = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.conversationTick = nil
            guard self.session.isReady, !self.hubPageInBackground, !self.timeoutPageVisible,
                  self.activeConversationOverlay, self.conversationState == "thinking",
                  self.conversationScrollFromTail == 0 else { return }
            if !self.session.hasActiveOtaOperation && self.activeConfirm == nil &&
               self.activePrompt == nil && self.activeNotificationPopup == nil {
                self.presenter.animateThinkingRow()
            }
            self.scheduleThinkingTick()
        }
        conversationTick = tick
        DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(750), execute: tick)
    }

    private func renderAssistantConversationOverlay() {
        pendingRetryRestoreWork?.cancel()
        pendingRetryRestoreWork = nil
        guard activeConversationOverlay, session.isReady else { return }
        scheduleThinkingTick()
        let (sl, sr) = makeSpine(label: currentUnderlayTitle())
        // Normal JOAT replies carry NO gesture footer inside the box (`AssistantConversationSurface.ts:110-112`).
        let footer: String? = {
            if conversationContinuePrompt && conversationScrollFromTail == 0 { return "Continue?" }
            if let t = activeToolTitle {
                return ">> \(t): \(activeToolStep ?? "Working…")"
            }
            return nil
        }()
        let turns = conversationTurns.isEmpty ? [("assistant", "Listening…")] : conversationTurns
        let pageSpec = GlassTemplates.joatAssistantConversation(
            spineLeft: sl,
            spineRight: sr,
            turns: turns,
            state: conversationState,
            showListeningGlyph: false,
            scrollFromTail: conversationScrollFromTail,
            footerText: footer,
            underlay: currentBasePageSpec,
            menuItems: buildHomeMenu(),
            minLineCapacity: conversationOverlayLineCapacity
        )
        // Ratchet minimum line capacity while this conversation stays open so
        // thinking -> reply -> follow-up updates in place via `updateText` (130 ms)
        // instead of emitting `rebuildPage` + re-uploading Home BMP4 tiles (5-8 s).
        let shownLines = GlassTemplates.joatAssistantConversationLines(
            turns: turns, state: conversationState, showListeningGlyph: false,
            minLineCapacity: conversationOverlayLineCapacity
        )
        conversationOverlayLineCapacity = max(5, shownLines, conversationOverlayLineCapacity)
        presenter.present(pageSpec)
    }

    /// Stage 1 Messages/Mail/capability reply draft in JOAT's floating box or generic voice prompt page (`HudPresenter.ts:1504-1530`).
    private func renderPromptReplyCard() {
        guard let p = activePrompt else { return }
        let (sl, sr) = makeSpine(label: currentUnderlayTitle())
        let isLiveCard = (p.ownerKind == "messages" || p.ownerKind == "capability")
        if !isLiveCard {
            // Exact `HudPageBuilder.promptQuestionLayout` (`HudPageBuilder.ts:482-490`): full-width text page
            let body = G2FirmwareText.paginateMeasured(p.question, maxWidth: 568, lineCapacity: 7).first ?? p.question
            presenter.present(GlassTemplates.joatReaderPage(
                spineLeft: sl,
                spineRight: sr,
                body: body,
                hint: "speak your answer · 2x tap: cancel",
                inset: false,
                menuItems: buildHomeMenu()
            ))
            return
        }
        var turns: [(role: String, text: String)] = [("assistant", p.question)]
        let spoken = activePromptPartial.trimmingCharacters(in: .whitespacesAndNewlines)
        if !spoken.isEmpty {
            turns.append(("user", spoken))
        }
        let footer = (p.ownerKind == "capability")
            ? "tap: search · 2x tap: cancel"
            : "tap: review · 2x tap: cancel"
        let pageSpec = GlassTemplates.joatAssistantConversation(
            spineLeft: sl,
            spineRight: sr,
            turns: turns,
            state: "ready",
            showListeningGlyph: spoken.isEmpty,
            footerText: footer,
            underlay: currentBasePageSpec,
            menuItems: buildHomeMenu(),
            minLineCapacity: promptOverlayLineCapacity
        )
        let shownLines = GlassTemplates.joatAssistantConversationLines(
            turns: turns, state: "ready", showListeningGlyph: spoken.isEmpty,
            minLineCapacity: promptOverlayLineCapacity
        )
        promptOverlayLineCapacity = max(3, shownLines, promptOverlayLineCapacity)
        presenter.present(pageSpec)
    }

    private func renderCurrentListPage(title: String, selectable: Bool, hint: String) {
        let upper = title.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
        let lbl = spineLabel(from: title)
        let clock = currentClockString()
        let acts = activeActivityChips()
        let mic = micIconOpen
        let needRemCard = !upper.hasPrefix("POMODORO") && !(selectable && activeTerminalCard != nil) && activeReminderCardDict != nil
        if needRemCard, let remCard = activeReminderCardDict {
            if !G2HudRasterizer.shared.isReminderCardCached(from: remCard)
                || !G2HudRasterizer.shared.isHeaderSpineCached(clock: clock, label: lbl, activities: acts, micOpen: mic) {
                offMainRasterGeneration &+= 1
                let gen = offMainRasterGeneration
                let remSnapshot = remCard
                G2HudRasterizer.renderQueue.async { [weak self] in
                    _ = G2HudRasterizer.shared.renderHeaderSpine(clock: clock, label: lbl, activities: acts, micOpen: mic)
                    _ = G2HudRasterizer.shared.renderReminderCard(from: remSnapshot)
                    DispatchQueue.main.async {
                        guard let self, self.offMainRasterGeneration == gen,
                              case .list(let curTitle, let curSel, _, _) = self.surfaceMode else { return }
                        self.renderCurrentListPage(title: curTitle, selectable: curSel, hint: self.activeListHint)
                    }
                }
                return
            }
        } else if !G2HudRasterizer.shared.isHeaderSpineCached(clock: clock, label: lbl, activities: acts, micOpen: mic) {
            offMainRasterGeneration &+= 1
            let gen = offMainRasterGeneration
            G2HudRasterizer.renderQueue.async { [weak self] in
                _ = G2HudRasterizer.shared.renderHeaderSpine(clock: clock, label: lbl, activities: acts, micOpen: mic)
                DispatchQueue.main.async {
                    guard let self, self.offMainRasterGeneration == gen,
                          case .list(let curTitle, let curSel, _, _) = self.surfaceMode else { return }
                    self.renderCurrentListPage(title: curTitle, selectable: curSel, hint: self.activeListHint)
                }
            }
            return
        }
        offMainRasterGeneration &+= 1
        awaitingListRender = false
        let (sl, sr) = makeSpine(label: lbl)
        if upper.hasPrefix("POMODORO"), let pomo = homePanels["pomodoro"]?["pomodoro"] as? [String: Any] {
            let (tkDim, tkBright) = composeTimekeepingCard(from: pomo)
            let rows = activeListItems.isEmpty ? ["Start focus"] : activeListItems
            presentBaseSurface(GlassTemplates.joatTimekeepingSplitPage(
                spineLeft: sl,
                spineRight: sr,
                dimText: tkDim,
                brightText: tkBright,
                items: rows,
                hint: hint,
                menuItems: buildTimekeepingMenu()
            ))
            armTimekeepingTicker()
        } else if selectable, let card = activeTerminalCard {
            presentBaseSurface(GlassTemplates.joatTerminalPickerPage(
                spineLeft: sl,
                spineRight: sr,
                dimText: card.dim,
                brightText: card.bright,
                items: activeListItems,
                hint: hint,
                menuItems: buildHomeMenu()
            ))
        } else if let remCard = activeReminderCardDict {
            let remBMP4 = G2HudRasterizer.shared.renderReminderCard(from: remCard)
            presentBaseSurface(GlassTemplates.joatRemindersSplitPage(
                spineLeft: sl,
                spineRight: sr,
                reminderCardBMP4: remBMP4,
                items: activeListItems,
                hint: hint,
                menuItems: buildHomeMenu()
            ))
        } else {
            presentBaseSurface(GlassTemplates.joatListPage(
                spineLeft: sl,
                spineRight: sr,
                items: activeListItems,
                hint: hint,
                selectable: selectable,
                menuItems: buildHomeMenu()
            ))
        }
    }

    private func renderDetailCardReader() {
        let title = activeReaderTitle.isEmpty ? "JOAT" : activeReaderTitle
        let upper = title.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
        let (sl, sr) = makeSpine(label: spineLabel(from: title))
        let isSavedQN = (upper == "QUICKNOTES · NOTE") || (upper == "QUICKNOTES · DETAIL" && !activeReaderSelectable)
        let menu = isSavedQN ? buildSavedQuickNoteMenu() : buildHomeMenu()
        let count = max(1, activeReaderPages.count)
        let idx = max(0, min(count - 1, activeReaderPageIndex))
        presentBaseSurface(GlassTemplates.joatReaderPage(
            spineLeft: sl,
            spineRight: sr,
            body: activeReaderPages[safe: idx] ?? (activeListPreview ?? " "),
            hint: activeReaderScrolls ? Self.scrollHint(activeReaderRawHint) : Self.textPageHint(
                page: idx, count: count, macHint: activeReaderRawHint,
                review: Self.reviewReaderTitles.contains(upper)
            ),
            inset: activeReaderInset,
            menuItems: menu
        ))
    }

    private func restoreCurrentBaseSurface() {
        switch surfaceMode {
        case .home:
            stopSurfaceTickers()
            renderHome(force: false)
        case .liveVoiceAndNotes:
            stopSurfaceTickers()
            renderLiveVoiceAndNotes()
        case .navigation:
            stopSurfaceTickers()
            renderNavigation()
        case .agentTerminal:
            renderAgentTerminal()
        case .list(let title, let selectable, _, _):
            renderCurrentListPage(title: title, selectable: selectable, hint: activeListHint)
        case .detailCard:
            stopSurfaceTickers()
            renderDetailCardReader()
        case .prompt:
            stopSurfaceTickers()
            surfaceMode = .home
            renderHome(force: false)
        }
    }

    /// Dominant G2 4-mic hardware speaker role (`"self"` / `"other"` / `"unknown"`) over
    /// the recent **voiced** speech window ending at `endingAt`.
    ///
    /// Note: `EvenDevicesSDK`'s `G2AudioPcmProcessor.swift:60-74` defaults silence and low-energy
    /// frames (`energyDiff <= 42`) to `lastMode = 0` (`speakerRole: "other"`). We therefore record
    /// ONLY voiced frames (PCM RMS >= `voicedPcmRmsThreshold`) and classify as `"self"` whenever
    /// any voiced `"self"` frames occur in the window, reserving `"other"` strictly for sustained
    /// bystander speech (`selfFrames == 0 && otherFrames >= 3`).
    nonisolated func dominantSpeakerRole(endingAt: Date = Date(), window: TimeInterval = 1.6) -> (role: String, selfFrames: Int, otherFrames: Int) {
        // Only drain `audioIngestQueue` when an undecoded PCM frame is actually in flight
        // (0.000 ms synchronous test injection or final 20 ms tail frame); avoids blocking
        // `@MainActor` on `.main` CoreBluetooth / heartbeat turns when the queue is already idle.
        speakerLock.lock()
        let hasInFlightAudio = pendingAudioIngestFrames > 0
        speakerLock.unlock()
        if hasInFlightAudio {
            audioIngestQueue.sync {}
        }
        let cutoff = endingAt.addingTimeInterval(-max(0.2, window))
        let upperBound = endingAt.addingTimeInterval(0.25)
        speakerLock.lock()
        let snapshot = recentSpeakerSamples
        speakerLock.unlock()
        var selfCount = 0
        var otherCount = 0
        for sample in snapshot where sample.at >= cutoff && sample.at <= upperBound {
            if sample.role == "self" { selfCount += 1 }
            else if sample.role == "other" { otherCount += 1 }
        }
        if selfCount > 0 {
            return ("self", selfCount, otherCount)
        }
        if otherCount >= 3 {
            return ("other", 0, otherCount)
        }
        return ("unknown", 0, otherCount)
    }

    /// The SDK starts every microphone session on "other" and switches to "self" only after a
    /// strong enough signal, so its label can be trusted only once it has said "self".
    nonisolated var hasRecognisedWearerSinceMicOpened: Bool {
        speakerLock.lock()
        defer { speakerLock.unlock() }
        return wearerRecognised
    }

    private func clearSpeakerSamples() {
        speakerLock.lock()
        wearerRecognised = false
        recentSpeakerSamples.removeAll()
        speakerLock.unlock()
    }

    private static func formatClockDuration(_ ms: Double) -> String {
        let totalSec = max(0, Int((ms + 500) / 1000.0))
        let hours = totalSec / 3600
        let mins = (totalSec % 3600) / 60
        let secs = totalSec % 60
        if hours > 0 {
            return String(format: "%02d:%02d:%02d", hours, mins, secs)
        }
        return String(format: "%02d:%02d", mins, secs)
    }

    private static func formatEndClock(_ endsAtUnixMs: Double) -> String {
        let df = DateFormatter()
        df.locale = Locale(identifier: "en_US")
        df.dateFormat = "h:mm a"
        return df.string(from: Date(timeIntervalSince1970: endsAtUnixMs / 1000.0))
    }

    private static func secondaryClocksLine(pomo: [String: Any], activeMode: String, nowMs: Double) -> String {
        var badges: [String] = []
        let phase = (pomo["phase"] as? String) ?? "idle"
        let running = (pomo["running"] as? Bool) ?? false
        if activeMode != "pomodoro" && phase != "idle" && phase != "timer" {
            let rem = pomodoroRemainingMs(pomo, nowMs: nowMs)
            let mins = max(1, Int(ceil(rem / 60_000.0)))
            let word = phase == "focus" ? "Focus" : "Break"
            badges.append(running ? "\(word) \(mins)m" : "\(word) \(mins)m ⏸")
        }
        if activeMode != "timer", let t = pomo["timer"] as? [String: Any], (t["active"] as? Bool) == true {
            let rem = timerRemainingMs(t, nowMs: nowMs)
            badges.append("Timer \(formatClockDuration(rem))")
        }
        if activeMode != "stopwatch", let sw = pomo["stopwatch"] as? [String: Any], (sw["active"] as? Bool) == true {
            let elapsed = stopwatchElapsedMs(sw, nowMs: nowMs)
            badges.append("SW \(formatClockDuration(elapsed))")
        }
        return badges.isEmpty ? "" : "Also: \(badges.joined(separator: " · "))"
    }

    /// Exact 1:1 port of `TimekeepingCard.ts` (`pomodoro`, `timer`, and `stopwatch` modes) with live wall-clock.
    private func composeTimekeepingCard(from pomo: [String: Any]) -> (dim: String, bright: String) {
        let w = 240
        let nowMs = (clockNowProviderForTesting?() ?? Date()).timeIntervalSince1970 * 1000.0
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
            let elapsed = sw.map { Self.stopwatchElapsedMs($0, nowMs: nowMs) } ?? 0
            let clock = G2FirmwareText.fitOneLine(Self.formatClockDuration(elapsed), maxWidth: w)
            let secFrac = swRunning ? (Double(Int(elapsed / 1000.0) % 60) / 60.0) : (elapsed > 0 ? 1.0 : 0.0)
            let bar = G2FirmwareText.progressBar(fraction: secFrac, width: w)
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
            let remMs: Double = {
                if let t { return Self.timerRemainingMs(t, nowMs: nowMs) }
                if legacyTimer { return Self.pomodoroRemainingMs(pomo, nowMs: nowMs) }
                return lengthMs
            }()
            let endsAt = (t?["endsAtUnixMs"] as? NSNumber)?.doubleValue ?? (legacyTimer ? (pomo["endsAtUnixMs"] as? NSNumber)?.doubleValue : nil)
            let clock = G2FirmwareText.fitOneLine(Self.formatClockDuration(active ? remMs : lengthMs), maxWidth: w)
            let fraction = (active && lengthMs > 0) ? max(0, min(1, 1.0 - remMs / lengthMs)) : 0
            let bar = G2FirmwareText.progressBar(fraction: fraction, width: w)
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
        let lengthMs = (pomo["lengthMs"] as? NSNumber)?.doubleValue ?? Self.focusLengthMs
        let idle = (phase == "idle" || phase == "timer")
        let remainingMs = idle ? lengthMs : Self.pomodoroRemainingMs(pomo, nowMs: nowMs)
        let clock = G2FirmwareText.fitOneLine(Self.formatClockDuration(remainingMs), maxWidth: w)
        let fraction = (!idle && lengthMs > 0) ? max(0, min(1, 1.0 - remainingMs / lengthMs)) : 0
        let bar = G2FirmwareText.progressBar(fraction: fraction, width: w)
        let completed = (pomo["completed"] as? Int) ?? 0
        let blocksPerSet = (pomo["blocksPerSet"] as? Int) ?? JOATSettings.shared.pomodoro.blocksPerSet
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

    /// `limit` is for the small label drawn inside the map picture. Text containers pass nil.
    private func navigationStreetLabel(_ instruction: String, limit: Int? = 28) -> String {
        func cut(_ s: String) -> String {
            guard let limit, s.count > limit else { return s }
            return "\(String(s.prefix(limit - 1)).trimmingCharacters(in: .whitespaces))…"
        }
        let compact = instruction.split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
        guard !compact.isEmpty else { return "" }
        if let regex = try? NSRegularExpression(pattern: #"\b(?:onto|on to|into|on|toward|towards|at|to)\s+(.+?)[.\s]*$"#, options: [.caseInsensitive]),
           let match = regex.firstMatch(in: compact, range: NSRange(compact.startIndex..., in: compact)),
           let r = Range(match.range(at: 1), in: compact) {
            let street = String(compact[r]).trimmingCharacters(in: .whitespacesAndNewlines)
            if !street.isEmpty {
                return cut(street)
            }
        }
        return cut(compact)
    }

    private func renderHome(force: Bool) {
        homeCoalesceWork?.cancel()
        homeCoalesceWork = nil
        customDetailActions = []
        // Never call `presenter.reset()` here while a page lease is active: doing so
        // clears the mounted layout and resends every image when Brain's `hud.rebuild` echoes right after doubleClick.
        // True disconnect/failed/closed recovery resets inside `recreateCurrentSurface()`.
        _ = force
        if Date().timeIntervalSince(homeStatusRefreshedAt) >= 20 {
            homeStatusRefreshedAt = Date()
            refreshHomeStatus()
        }
        // The mic is the only picture on the overview. Per `enterprise-ios-sdk.md:482-483`: offload
        // cold CoreGraphics + BMP4 rasterization off the main queue so CoreBluetooth callbacks and
        // UI never drop frames.
        let mic = micIconOpen
        offMainRasterGeneration &+= 1
        if !G2HudRasterizer.shared.isHeaderSpineCached(clock: " ", label: "JOAT", activities: [], micOpen: mic) {
            let gen = offMainRasterGeneration
            G2HudRasterizer.renderQueue.async { [weak self] in
                _ = G2HudRasterizer.shared.renderHeaderSpine(clock: " ", label: "JOAT", activities: [], micOpen: mic)
                DispatchQueue.main.async {
                    guard let self, self.offMainRasterGeneration == gen, case .home = self.surfaceMode else { return }
                    self.renderHome(force: false)
                }
            }
            return
        }
        presentBaseSurface(homeOverviewPage())
    }

    private func homeOverviewPage() -> G2PageSpec {
        let marked = markedNotification
        markNotification(marked, reading: activeNotificationPopup?.browsing == true)
        return GlassTemplates.joatHomeOverview(
            time: currentClockString(meridiem: true),
            day: homeDayLine(),
            micPicture: G2HudRasterizer.shared.renderHeaderSpine(
                clock: " ", label: "JOAT", activities: [], micOpen: micIconOpen
            ).right,
            running: runningWork(),
            notifications: homeNotificationCards.map { card in
                func field(_ key: String) -> String {
                    // One row shows far less than this; the body can be a whole email.
                    ((card[key] as? String) ?? "").prefix(200).split(whereSeparator: \.isWhitespace).joined(separator: " ")
                }
                return G2OverviewRow(
                    app: field("app"), sender: field("sender"),
                    body: card["body"] is String ? field("body") : field("summary")
                )
            },
            marked: marked,
            menuItems: buildHomeMenu()
        )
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
                inset: true,
                menuItems: buildQuickNotesMenu()
            ))
            return
        }
        renderAssistantConversationOverlay()
    }

    // MARK: - Navigation 1:1 Native Rendering (`NavigationHud.ts:353-677` + `HudPresenter.ts:3152-3232`)

    private static func navigationFoldWhitespace(_ text: String) -> String {
        text.split(whereSeparator: { $0.isWhitespace || $0.isNewline }).joined(separator: " ")
    }

    private static func navigationNativeDefaultHint(_ view: String) -> String {
        switch view {
        case "destination": return "tap: confirm · swipe: retry"
        case "repair": return "swipe: choose · tap: confirm"
        case "mode": return "swipe: choose · tap: continue"
        case "preview": return "tap: start · up: mode · down: place"
        case "guidance": return "2x tap: stop"
        case "uncertain": return "Pause safely · route held"
        case "wrong_way": return "Route resumes automatically"
        case "off_route": return "Checking a new route…"
        case "rerouting": return "Old directions paused"
        case "arrived": return "tap: finish"
        case "error": return "tap: retry · swipe: cancel"
        default: return "2x tap: stop"
        }
    }

    private static func navigationNativeHint(view: String, rawHint: String) -> String {
        let sayRegex = try? NSRegularExpression(pattern: #"\bsay\b"#, options: [.caseInsensitive])
        let controlRegex = try? NSRegularExpression(pattern: #"\b(?:tap|swipe|2x\s*tap|double-left|up:|down:)\b"#, options: [.caseInsensitive])
        let segments = rawHint.components(separatedBy: "·")
            .map { seg -> String in
                var s = seg.replacingOccurrences(of: #"\s*/\s*say\b"#, with: "", options: [.regularExpression, .caseInsensitive])
                s = s.replacingOccurrences(of: #"\bdouble-left\s+stops\b"#, with: "2x tap: stop", options: [.regularExpression, .caseInsensitive])
                return s.trimmingCharacters(in: .whitespacesAndNewlines)
            }
            .filter { seg in
                guard !seg.isEmpty else { return false }
                let nsRange = NSRange(seg.startIndex..., in: seg)
                if let sayRegex, sayRegex.firstMatch(in: seg, range: nsRange) != nil { return false }
                if view == "guidance" {
                    return controlRegex?.firstMatch(in: seg, range: nsRange) != nil
                }
                return true
            }
        let joined = segments.joined(separator: " · ")
        let chosen = joined.isEmpty ? navigationNativeDefaultHint(view) : joined
        return G2FirmwareText.fitOneLine(String(chosen.prefix(96)), maxWidth: 544)
    }

    private static func navigationNativeHeading(view: String, mode: String) -> String {
        switch view {
        case "destination": return "CONFIRM DESTINATION"
        case "repair": return "REPAIR DESTINATION"
        case "mode": return "TRAVEL MODE"
        case "preview":
            let prefix = mode == "driving" ? "DRIVE" : (mode == "cycling" ? "CYCLE" : "WALK")
            return "\(prefix) · ROUTE PREVIEW"
        case "guidance":
            let prefix = mode == "driving" ? "DRIVING" : (mode == "cycling" ? "CYCLING" : "WALKING")
            return "\(prefix) · ACTIVE"
        case "uncertain": return "UNCERTAIN"
        case "wrong_way": return "WRONG WAY"
        case "off_route": return "OFF ROUTE"
        case "rerouting": return "REROUTING"
        case "arrived": return "ARRIVED"
        case "error": return "NAVIGATION ERROR"
        default: return "NAVIGATION"
        }
    }

    private static func maneuverArrow(_ maneuver: String) -> String {
        switch maneuver {
        case "turn_left": return "←"
        case "turn_right": return "→"
        case "slight_left": return "↖"
        case "slight_right": return "↗"
        case "u_turn": return "↓"
        case "arrive": return "◆"
        default: return "↑"
        }
    }

    private static func maneuverTitle(_ maneuver: String) -> String {
        switch maneuver {
        case "turn_left": return "Turn left"
        case "turn_right": return "Turn right"
        case "slight_left": return "Keep left"
        case "slight_right": return "Keep right"
        case "u_turn": return "Make a U-turn"
        case "arrive": return "Arrive"
        case "depart": return "Start route"
        default: return "Continue"
        }
    }

    private static func navigationThenSegments(from rawHint: String) -> String {
        let sayRegex = try? NSRegularExpression(pattern: #"\bsay\b"#, options: [.caseInsensitive])
        let controlRegex = try? NSRegularExpression(pattern: #"\b(?:tap|swipe|2x\s*tap|double-left|up:|down:)\b"#, options: [.caseInsensitive])
        return rawHint.components(separatedBy: "·")
            .map { navigationFoldWhitespace($0) }
            .filter { seg in
                guard !seg.isEmpty else { return false }
                let range = NSRange(seg.startIndex..., in: seg)
                if sayRegex?.firstMatch(in: seg, range: range) != nil { return false }
                if controlRegex?.firstMatch(in: seg, range: range) != nil { return false }
                return true
            }
            .joined(separator: " · ")
    }

    private func navigationNativeFacts() -> String? {
        guard ["uncertain", "wrong_way", "off_route", "rerouting"].contains(navViewKind) else {
            return nil
        }
        guard let rem = navRemainingDistanceM else {
            let isSetupStatus = (navViewKind == "uncertain" && navInteraction == "none" && navGeometry.count < 2)
            return isSetupStatus ? nil : "Route held"
        }
        var facts: [String] = []
        if !navMode.isEmpty {
            facts.append(navMode == "driving" ? "Driving" : (navMode == "cycling" ? "Cycling" : "Walking"))
        }
        if navHasSpeed && navSpeedMps >= 0.35 {
            facts.append("\(max(0, Int((navSpeedMps * 2.23693629).rounded()))) mph")
        }
        facts.append("\(formatNavigationDistance(rem)) left")
        if navEtaMin.isFinite && navEtaMin >= 0 {
            facts.append("\(Int(navEtaMin.rounded())) min")
        }
        return facts.joined(separator: " · ")
    }

    private func navigationNativeOptionRows() -> [String] {
        let opts = navOptions.map { Self.navigationFoldWhitespace($0) }.filter { !$0.isEmpty }
        guard !opts.isEmpty else { return [] }
        let rows = 4 // `NAVIGATION_NATIVE_OPTION_ROWS = 7 - 3`
        let selected = max(0, min(opts.count - 1, navSelectedIndex))
        let start = min(max(0, selected - rows + 1), max(0, opts.count - rows))
        let end = min(opts.count, start + rows)
        return (start..<end).map { idx in
            "\(idx == selected ? "▶ " : "  ")\(opts[idx])"
        }
    }

    private static let streetAbbreviations: [String: String] = [
        "street": "St", "avenue": "Ave", "boulevard": "Blvd", "drive": "Dr", "road": "Rd", "lane": "Ln",
        "court": "Ct", "place": "Pl", "square": "Sq", "terrace": "Ter", "parkway": "Pkwy", "highway": "Hwy",
        "expressway": "Expy", "freeway": "Fwy", "memorial": "Mem", "north": "N", "south": "S", "east": "E",
        "west": "W", "northeast": "NE", "northwest": "NW", "southeast": "SE", "southwest": "SW",
    ]

    private static func abbreviateStreet(_ text: String) -> String {
        text.components(separatedBy: " ").map { streetAbbreviations[$0.lowercased()] ?? $0 }.joined(separator: " ")
    }

    private static func dropTowardPart(_ text: String) -> String {
        guard let r = text.range(of: #"\s+towards?\s+"#, options: [.regularExpression, .caseInsensitive]) else { return text }
        return String(text[..<r.lowerBound])
    }

    /// Wraps to `maxLines` using the fullest wording that fits: as given, with common
    /// abbreviations, then without the "toward …" part. Dots are the last resort.
    static func navigationFit(_ choices: [String], maxWidth: Int, maxLines: Int) -> String {
        for text in choices {
            let lines = G2FirmwareText.wrapParagraphs(text, maxWidth: maxWidth)
            if lines.count <= maxLines { return lines.joined(separator: "\n") }
        }
        return G2FirmwareText.fitLines(choices.last ?? "", maxWidth: maxWidth, maxLines: maxLines)
    }

    static func navigationStreetChoices(_ street: String) -> [String] {
        let short = abbreviateStreet(street)
        return [street, short, dropTowardPart(short)]
    }

    static func navigationLeadRow(distance: String, title: String, maxWidth: Int = 196) -> String {
        let parts = [distance, title].filter { !$0.isEmpty }
        let lead = parts.isEmpty ? "Continue" : parts.joined(separator: " · ")
        return navigationFit([lead, lead.replacingOccurrences(of: "Make a U-turn", with: "U-turn")], maxWidth: maxWidth, maxLines: 1)
    }

    /// Current direction: distance and turn on row 1, the street on rows 2 and 3.
    private func navigationTopManeuverBody(width: Int = 196) -> String {
        let dist = navManeuverDistanceM.map { formatNavigationDistance($0) } ?? ""
        let primary = Self.navigationFoldWhitespace(navViewTitle)
        let leadRow = Self.navigationLeadRow(distance: dist, title: primary, maxWidth: width)

        var secondary = Self.navigationFoldWhitespace(navViewSecondary)
        if !primary.isEmpty && secondary.lowercased().hasPrefix("\(primary.lowercased()) ") {
            secondary = String(secondary.dropFirst(primary.count)).trimmingCharacters(in: .whitespaces)
        }
        let street = navigationStreetLabel(secondary, limit: nil)
        let effectiveStreet = street.isEmpty ? secondary : street
        guard !effectiveStreet.isEmpty, effectiveStreet.lowercased() != primary.lowercased() else { return leadRow }
        return leadRow + "\n" + Self.navigationFit(Self.navigationStreetChoices(effectiveStreet), maxWidth: width, maxLines: 2)
    }

    /// Next direction, shown under the map: "Then ← N Halsted St", with its distance when that fits.
    private func navigationNextBody(width: Int = GlassTemplates.navNextBox.width) -> String {
        let next = Self.navigationThenSegments(from: navViewHint)
        guard !next.isEmpty else { return " " }
        if G2FirmwareText.width(next) <= width { return next }
        let parts = next.components(separatedBy: " · ")
        guard parts.count > 1, let distance = parts.last else {
            return Self.navigationFit(Self.navigationStreetChoices(next), maxWidth: width, maxLines: 2)
        }
        let turn = parts.dropLast().joined(separator: " · ")
        let short = Self.abbreviateStreet(turn)
        for head in [turn, short] where G2FirmwareText.width(head) <= width { return "\(head)\n\(distance)" }
        return Self.navigationFit(
            [next, "\(short) · \(distance)", "\(Self.dropTowardPart(short)) · \(distance)", turn, short, Self.dropTowardPart(short)],
            maxWidth: width, maxLines: 2)
    }

    private func navigationGuidanceTextBody(width: Int = 544) -> String {
        var rows: [String] = [G2FirmwareText.fitOneLine(Self.navigationNativeHeading(view: navViewKind, mode: navMode), maxWidth: width)]
        let arrow = Self.maneuverArrow(navManeuver)
        let dist = navManeuverDistanceM.map { formatNavigationDistance($0) } ?? ""
        let primary = Self.navigationFoldWhitespace(navViewTitle)
        let leadPrefix = dist.isEmpty ? arrow : "\(arrow) \(dist)"
        let lead = primary.isEmpty ? leadPrefix : "\(leadPrefix) · \(primary)"
        let leadWrapped = G2FirmwareText.fitLines(lead, maxWidth: width, maxLines: 2).components(separatedBy: "\n")
        rows.append(contentsOf: leadWrapped.filter { !$0.trimmingCharacters(in: .whitespaces).isEmpty })

        var secondary = Self.navigationFoldWhitespace(navViewSecondary)
        if !primary.isEmpty && secondary.lowercased().hasPrefix("\(primary.lowercased()) ") {
            secondary = String(secondary.dropFirst(primary.count)).trimmingCharacters(in: .whitespaces)
        }
        let thenLine = Self.navigationThenSegments(from: navViewHint)

        let speedStr = (navHasSpeed && navSpeedMps >= 0.35) ? "\(max(0, Int((navSpeedMps * 2.23693629).rounded()))) mph" : "0 mph"
        var factsParts = [speedStr]
        if let rem = navRemainingDistanceM {
            factsParts.append("\(formatNavigationDistance(rem)) left")
        }
        if navEtaMin.isFinite {
            factsParts.append("\(max(0, Int(navEtaMin.rounded()))) min")
        }
        let factsLine = G2FirmwareText.fitOneLine(factsParts.joined(separator: " · "), maxWidth: width)

        let reservedBottom = (thenLine.isEmpty ? 0 : 1) + 1
        let secondaryBudget = max(0, 7 - rows.count - reservedBottom)
        if !secondary.isEmpty && secondaryBudget > 0 {
            let secWrapped = G2FirmwareText.fitLines(secondary, maxWidth: width, maxLines: min(2, secondaryBudget)).components(separatedBy: "\n")
            rows.append(contentsOf: secWrapped.filter { !$0.trimmingCharacters(in: .whitespaces).isEmpty })
        }
        if !thenLine.isEmpty && rows.count < 6 {
            rows.append(G2FirmwareText.fitOneLine(thenLine, maxWidth: width))
        }
        if rows.count < 7 {
            rows.append(factsLine)
        }
        return rows.prefix(7).joined(separator: "\n")
    }

    private func buildNavigationMenu() -> [G2MenuItemSpec] {
        // Exact `HudPresenter.ts:3171`: "Stop navigation" leads, followed by Home capabilities (no self-duplicate).
        [G2MenuItemSpec(itemId: MenuID.navEnd, itemName: "Stop navigation")] + buildHomeMenu(excluding: [MenuID.homeNavigation])
    }

    private func renderNavigation() {
        guard isConnected else { return }
        let menu = buildNavigationMenu()
        let hint = Self.navigationNativeHint(view: navViewKind, rawHint: navViewHint)

        if navViewKind == "guidance" && navGeometry.count >= 2 {
            let geomPairs = navGeometry.map { (lat: $0.latitude, lon: $0.longitude) }
            let fixPair = navLastFixPoint.map { (lat: $0.latitude, lon: $0.longitude) }
            let streetForMap = navManeuverLabel ?? navigationStreetLabel(navViewSecondary.isEmpty ? navViewTitle : navViewSecondary)
            let mapMinInterval: TimeInterval = 4.5
            let quantumM: Double = (navMode == "driving") ? 45.0 : (navMode == "cycling" ? 25.0 : 12.0)
            let movedSinceMapM: Double = {
                guard let cur = navLastFixPoint, let prev = navLastSchematicPoint else { return .greatestFiniteMagnitude }
                return prev.meters(to: cur)
            }()
            let now = Date()
            let reuseCachedMap = navLastSchematicBMP4 != nil
                && navLastTurnBadgeBMP4 != nil
                && navManeuver == navLastSchematicManeuver
                && movedSinceMapM < quantumM
                && now.timeIntervalSince(navLastSchematicUpdatedAt) < mapMinInterval
            let clock = currentClockString()
            let acts = activeActivityChips()
            let mic = micIconOpen
            let speedArg: Double? = navHasSpeed ? navSpeedMps : nil
            let labelArg: String? = streetForMap.isEmpty ? nil : streetForMap

            let turnBMP: Data
            let mapBMP: Data

            if reuseCachedMap, let cachedTurn = navLastTurnBadgeBMP4, let cachedMap = navLastSchematicBMP4 {
                turnBMP = cachedTurn
                mapBMP = cachedMap
            } else if G2HudRasterizer.shared.isNavigationTilesCached(
                maneuver: navManeuver, mode: navMode, geometry: geomPairs, position: fixPair,
                heading: navHeading, speedMps: speedArg, progressM: navProgressM,
                maneuverAlongM: navManeuverAlongM, maneuverLabel: labelArg
            ) {
                let rendered = G2HudRasterizer.shared.renderNavigationTiles(
                    maneuver: navManeuver,
                    mode: navMode,
                    geometry: geomPairs,
                    position: fixPair,
                    heading: navHeading,
                    speedMps: speedArg,
                    progressM: navProgressM,
                    maneuverAlongM: navManeuverAlongM,
                    maneuverLabel: labelArg
                )
                turnBMP = rendered.turnBadge
                mapBMP = rendered.schematic
                navLastTurnBadgeBMP4 = turnBMP
                navLastSchematicBMP4 = mapBMP
                navLastSchematicPoint = navLastFixPoint
                navLastSchematicUpdatedAt = now
                navLastSchematicManeuver = navManeuver
            } else if let cachedTurn = navLastTurnBadgeBMP4, let cachedMap = navLastSchematicBMP4 {
                // CRITICAL: NEVER stall or drop fast left-panel firmware text (`main` maneuver +
                // `nav-val` SPD/LEFT/ETA/bar) while refreshing the right-panel `nav-map` bitmap.
                // Present updated left-panel text IMMEDIATELY with the last schematic tile, and
                // refresh `nav-map` on a dedicated non-cancelling background raster job.
                turnBMP = cachedTurn
                mapBMP = cachedMap
                if !navMapRasterInFlight {
                    navMapRasterInFlight = true
                    let gen = navMapRasterGeneration
                    let man = navManeuver, mode = navMode, hdg = navHeading
                    let prog = navProgressM, along = navManeuverAlongM
                    let fixSnapshot = navLastFixPoint
                    G2HudRasterizer.renderQueue.async { [weak self] in
                        let rendered = G2HudRasterizer.shared.renderNavigationTiles(
                            maneuver: man, mode: mode, geometry: geomPairs, position: fixPair,
                            heading: hdg, speedMps: speedArg, progressM: prog,
                            maneuverAlongM: along, maneuverLabel: labelArg
                        )
                        DispatchQueue.main.async {
                            guard let self, self.navMapRasterGeneration == gen else { return }
                            self.navMapRasterInFlight = false
                            guard case .navigation = self.surfaceMode else { return }
                            self.navLastTurnBadgeBMP4 = rendered.turnBadge
                            self.navLastSchematicBMP4 = rendered.schematic
                            self.navLastSchematicPoint = fixSnapshot
                            self.navLastSchematicUpdatedAt = Date()
                            self.navLastSchematicManeuver = man
                            self.renderNavigation()
                        }
                    }
                }
            } else {
                // Initial guidance frame before any schematic exists yet: start one background
                // raster if not already in flight, never cancelling an active initial raster on
                // subsequent 1 Hz GPS fixes.
                if !navMapRasterInFlight {
                    navMapRasterInFlight = true
                    let gen = navMapRasterGeneration
                    let man = navManeuver, mode = navMode, hdg = navHeading
                    let prog = navProgressM, along = navManeuverAlongM
                    let fixSnapshot = navLastFixPoint
                    G2HudRasterizer.renderQueue.async { [weak self] in
                        let (hl, hr) = G2HudRasterizer.shared.renderHeaderSpine(clock: clock, label: "NAVIGATION", activities: acts, micOpen: mic)
                        let rendered = G2HudRasterizer.shared.renderNavigationTiles(
                            maneuver: man, mode: mode, geometry: geomPairs, position: fixPair,
                            heading: hdg, speedMps: speedArg, progressM: prog,
                            maneuverAlongM: along, maneuverLabel: labelArg
                        )
                        DispatchQueue.main.async {
                            guard let self, self.navMapRasterGeneration == gen else { return }
                            self.navMapRasterInFlight = false
                            guard case .navigation = self.surfaceMode else { return }
                            self.lastNavSpineLeft = hl
                            self.lastNavSpineRight = hr
                            self.navLastTurnBadgeBMP4 = rendered.turnBadge
                            self.navLastSchematicBMP4 = rendered.schematic
                            self.navLastSchematicPoint = fixSnapshot
                            self.navLastSchematicUpdatedAt = Date()
                            self.navLastSchematicManeuver = man
                            self.renderNavigation()
                        }
                    }
                }
                return
            }

            let sl: Data
            let sr: Data
            if G2HudRasterizer.shared.isHeaderSpineCached(clock: clock, label: "NAVIGATION", activities: acts, micOpen: mic) {
                let spine = makeSpine(label: "NAVIGATION")
                sl = spine.0
                sr = spine.1
                lastNavSpineLeft = sl
                lastNavSpineRight = sr
            } else if let prevL = lastNavSpineLeft, let prevR = lastNavSpineRight {
                // Keep presenting fast left-panel firmware text immediately while refreshing the clock spine off-main.
                sl = prevL
                sr = prevR
                if !navHeaderRasterInFlight {
                    navHeaderRasterInFlight = true
                    let gen = navMapRasterGeneration
                    G2HudRasterizer.renderQueue.async { [weak self] in
                        let (hl, hr) = G2HudRasterizer.shared.renderHeaderSpine(clock: clock, label: "NAVIGATION", activities: acts, micOpen: mic)
                        DispatchQueue.main.async {
                            guard let self, self.navMapRasterGeneration == gen else { return }
                            self.navHeaderRasterInFlight = false
                            guard case .navigation = self.surfaceMode else { return }
                            self.lastNavSpineLeft = hl
                            self.lastNavSpineRight = hr
                            self.renderNavigation()
                        }
                    }
                }
            } else {
                let spine = makeSpine(label: "NAVIGATION")
                sl = spine.0
                sr = spine.1
                lastNavSpineLeft = sl
                lastNavSpineRight = sr
            }

            let modeWord = navMode == "driving" ? "Driving" : (navMode == "cycling" ? "Cycling" : "Walking")
            let speedStr = (navHasSpeed && navSpeedMps >= 0.35)
                ? "\(max(0, Int((navSpeedMps * 2.23693629).rounded()))) mph"
                : "0 mph"
            let speedRow = G2FirmwareText.fitOneLine(navFixIsStale ? "No GPS signal" : "\(speedStr) · \(modeWord)", maxWidth: 188)

            var leftParts: [String] = []
            let remDist = navRemainingDistanceM ?? max(0, navTotalM - navProgressM)
            if remDist.isFinite {
                leftParts.append(formatNavigationDistance(remDist))
            }
            if navEtaMin.isFinite {
                leftParts.append("\(max(0, Int(navEtaMin.rounded()))) min")
            }
            let leftRow = G2FirmwareText.fitOneLine(leftParts.isEmpty ? "—" : leftParts.joined(separator: " · "), maxWidth: 188)

            let arrivalDate = (clockNowProviderForTesting?() ?? Date()).addingTimeInterval(max(0, navEtaMin) * 60.0)
            let af = DateFormatter()
            af.locale = Locale(identifier: "en_US")
            af.dateFormat = "h:mm a"
            let etaRow = navEtaMin.isFinite ? G2FirmwareText.fitOneLine(af.string(from: arrivalDate), maxWidth: 188) : "—"

            let progress = navProgressFraction ?? (navTotalM > 0 ? max(0, min(1, navProgressM / navTotalM)) : 0)
            let barRow = G2FirmwareText.progressBar(fraction: progress, width: 188)

            presentBaseSurface(GlassTemplates.joatNavigationActive(
                spineLeft: sl,
                spineRight: sr,
                turnBadgeBMP4: turnBMP,
                schematicBMP4: mapBMP,
                maneuverText: navigationTopManeuverBody(width: 196),
                nextText: navigationNextBody(),
                podLabels: "SPD\nLEFT\nETA",
                podValues: [speedRow, leftRow, etaRow, barRow].joined(separator: "\n"),
                hint: hint,
                menuItems: menu
            ))
            return
        }

        let clock = currentClockString()
        let acts = activeActivityChips()
        let mic = micIconOpen
        if !G2HudRasterizer.shared.isHeaderSpineCached(clock: clock, label: "NAVIGATION", activities: acts, micOpen: mic) {
            offMainRasterGeneration &+= 1
            let gen = offMainRasterGeneration
            G2HudRasterizer.renderQueue.async { [weak self] in
                _ = G2HudRasterizer.shared.renderHeaderSpine(clock: clock, label: "NAVIGATION", activities: acts, micOpen: mic)
                DispatchQueue.main.async {
                    guard let self, self.offMainRasterGeneration == gen, case .navigation = self.surfaceMode else { return }
                    self.renderNavigation()
                }
            }
            return
        }
        offMainRasterGeneration &+= 1
        let (sl, sr) = makeSpine(label: "NAVIGATION")

        if navViewKind == "guidance" {
            presentBaseSurface(GlassTemplates.joatReaderPage(
                spineLeft: sl,
                spineRight: sr,
                body: navigationGuidanceTextBody(width: 544),
                hint: hint,
                inset: true,
                menuItems: menu
            ))
            return
        }

        // Pre-route (`destination`, `repair`, `mode`, `preview`), warnings (`uncertain`, `wrong_way`,
        // `off_route`, `rerouting`), `arrived`, and `error`: exact 16px-inset text page (`NavigationHud.ts:664-676`).
        var lines: [String] = [G2FirmwareText.fitOneLine(Self.navigationNativeHeading(view: navViewKind, mode: navMode), maxWidth: 544)]
        let primary = Self.navigationFoldWhitespace(navViewTitle)
        if !primary.isEmpty { lines.append(G2FirmwareText.fitOneLine(primary, maxWidth: 544)) }
        let secondary = Self.navigationFoldWhitespace(navViewSecondary)
        if !secondary.isEmpty { lines.append(G2FirmwareText.fitOneLine(secondary, maxWidth: 544)) }
        if let facts = navigationNativeFacts() { lines.append(G2FirmwareText.fitOneLine(facts, maxWidth: 544)) }
        if navViewKind == "repair" || navViewKind == "mode" {
            // `navigationNativeOptionRows()` already fits each option with its exact `"▶ "` or `"  "` prefix.
            lines.append(contentsOf: navigationNativeOptionRows())
        }
        let body = lines.prefix(7).joined(separator: "\n")
        presentBaseSurface(GlassTemplates.joatReaderPage(
            spineLeft: sl,
            spineRight: sr,
            body: body,
            hint: hint,
            inset: true,
            menuItems: menu
        ))
    }

    // MARK: - Agent Terminal 1:1 Native Rendering (`NativeTerminalSurface.ts`)

    private static let terminalWorkingPulses = ["■ □ □", "■ ■ □", "■ ■ ■", "□ ■ ■"]
    private static let terminalWorkingBars = ["━━────", "━━━───", "──━━━─", "───━━━"]

    private static func stripTerminalModelIds(_ value: String) -> String {
        var s = value.replacingOccurrences(
            of: #"\(\s*(?:gemini|claude|gpt|sonnet|opus|haiku|o[134])[^)]*\)"#,
            with: "",
            options: [.regularExpression, .caseInsensitive]
        )
        s = s.replacingOccurrences(
            of: #"\b(?:gemini-[\w.-]+|claude-(?:sonnet|opus|haiku|3|4)[\w.-]*|sonnet-[\w.-]+|opus-[\w.-]+|haiku-[\w.-]+|gpt-[\w.-]+|o[134]-[\w.-]+)\b"#,
            with: "",
            options: [.regularExpression, .caseInsensitive]
        )
        s = s.replacingOccurrences(of: #"\s*·\s*·\s*"#, with: " · ", options: .regularExpression)
        return s.split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
    }

    private static func terminalAgentTitle(_ focus: String) -> String {
        let head = (focus.components(separatedBy: " · ").first ?? "")
            .replacingOccurrences(of: #"\([^)]*\)"#, with: " ", options: .regularExpression)
        let stripped = stripTerminalModelIds(head)
        let lower = stripped.lowercased()
        if lower.hasPrefix("claude") { return "Claude" }
        if lower.hasPrefix("codex") { return "Codex" }
        if lower.hasPrefix("antigravity") { return "Antigravity" }
        if lower.hasPrefix("openclaw") { return "OpenClaw" }
        if lower.hasPrefix("hermes") { return "Hermes" }
        if stripped.isEmpty { return "Agent" }
        return stripped.prefix(1).uppercased() + stripped.dropFirst()
    }

    private static func terminalHeadTitle(_ focus: String) -> String {
        "AGENT TERMINAL" // The agent's name is on the row below.
    }

    private static func cleanTerminalMarkdown(_ value: String) -> String {
        var s = value.replacingOccurrences(
            of: #"\[([^\]\n]+)\]\((?:https?:\/\/|file:\/\/)[^)\s]*\)"#,
            with: "$1",
            options: [.regularExpression, .caseInsensitive]
        )
        s = s.replacingOccurrences(of: "`", with: "")
        return s
    }

    private static func sanitizeWorkspaceLabel(_ raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: #"/+$"#, with: "", options: .regularExpression)
        guard !trimmed.isEmpty, trimmed != "/", trimmed != "~" else { return "" }
        let parts = trimmed.split(separator: "/").map(String.init)
        let base = (parts.last ?? "").trimmingCharacters(in: .whitespaces)
        guard !base.isEmpty, base != "~" else { return "" }
        return String(base.prefix(24))
    }

    private static func justifySingleLayerLine(left: String, right: String, maxWidth: Int) -> String {
        let cleanLeft = left.split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
        let cleanRight = right.split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
        if cleanRight.isEmpty { return G2FirmwareText.fitOneLine(cleanLeft.isEmpty ? " " : cleanLeft, maxWidth: maxWidth) }
        if cleanLeft.isEmpty { return G2FirmwareText.fitOneLine(cleanRight, maxWidth: maxWidth) }
        let minJoin = "\(cleanLeft)  ·  \(cleanRight)"
        if G2FirmwareText.width(minJoin) > maxWidth {
            let simple = "\(cleanLeft) · \(cleanRight)"
            return G2FirmwareText.width(simple) <= maxWidth ? simple : G2FirmwareText.fitOneLine(simple, maxWidth: maxWidth)
        }
        var spaces = 3
        var best = "\(cleanLeft)   \(cleanRight)"
        while spaces < 48 {
            let candidate = "\(cleanLeft)\(String(repeating: " ", count: spaces + 1))\(cleanRight)"
            if G2FirmwareText.width(candidate) > maxWidth { break }
            spaces += 1
            best = candidate
        }
        return best
    }

    private static func formatTerminalToolLine(_ raw: String, maxWidth: Int = 532, prefix: String = ">> ") -> String {
        let body = raw.replacingOccurrences(of: #"^\s*⏺\s*"#, with: "", options: .regularExpression)
            .split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
        guard !body.isEmpty else { return "\(prefix.trimmingCharacters(in: .whitespaces)) tool" }
        let formatted: String
        if let regex = try? NSRegularExpression(pattern: #"^([A-Za-z0-9_./-]+)\((.*)\)$"#),
           let m = regex.firstMatch(in: body, range: NSRange(body.startIndex..., in: body)),
           let r1 = Range(m.range(at: 1), in: body),
           let r2 = Range(m.range(at: 2), in: body) {
            let tool = String(body[r1]).trimmingCharacters(in: .whitespaces)
            let detail = String(body[r2]).trimmingCharacters(in: .whitespaces)
            formatted = detail.isEmpty ? "\(prefix)\(tool)" : "\(prefix)\(tool) · \(detail)"
        } else if let colon = body.firstIndex(of: ":"), colon > body.startIndex, !body[..<colon].contains(" ") {
            let tool = String(body[..<colon]).trimmingCharacters(in: .whitespaces)
            let detail = String(body[body.index(after: colon)...]).trimmingCharacters(in: .whitespaces)
            formatted = detail.isEmpty ? "\(prefix)\(tool)" : "\(prefix)\(tool) · \(detail)"
        } else {
            formatted = "\(prefix)\(body)"
        }
        return G2FirmwareText.fitOneLine(formatted, maxWidth: maxWidth)
    }

    private static func isApprovalLine(_ line: String) -> Bool {
        line.range(of: #"^\s*\[approval\]"#, options: [.regularExpression, .caseInsensitive]) != nil
    }

    private static func parseApprovalSummary(_ raw: String) -> String? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let regex = try? NSRegularExpression(
            pattern: #"^\s*\[approval\]\s*(.+?)(?:\s*[—-]\s*say\s+['"“]?terminal\s+approve.*)?$"#,
            options: [.caseInsensitive]
        ),
        let match = regex.firstMatch(in: trimmed, range: NSRange(trimmed.startIndex..., in: trimmed)),
        let r = Range(match.range(at: 1), in: trimmed) else {
            return nil
        }
        let body = String(trimmed[r]).split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
        guard !body.isEmpty else { return nil }
        if let colon = body.firstIndex(of: ":"), colon > body.startIndex, !body[..<colon].contains(" ") {
            let kind = String(body[..<colon]).trimmingCharacters(in: .whitespaces)
            let detail = String(body[body.index(after: colon)...]).trimmingCharacters(in: .whitespaces)
            return detail.isEmpty ? kind : "\(kind) · \(detail)"
        }
        return body
    }

    private static func wrapPrefixedBlock(_ text: String, firstPrefix: String, hangingPrefix: String, maxWidth: Int) -> [String] {
        let prefixW = max(G2FirmwareText.width(firstPrefix), G2FirmwareText.width(hangingPrefix))
        let contentW = max(48, maxWidth - prefixW)
        let paragraphs = text.replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
            .components(separatedBy: "\n")
        var out: [String] = []
        var isFirst = true
        for raw in paragraphs {
            let clean = raw.split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
            guard !clean.isEmpty else { continue }
            for seg in G2FirmwareText.wrapWords(clean, maxWidth: contentW) {
                let p = isFirst ? firstPrefix : hangingPrefix
                isFirst = false
                let candidate = "\(p)\(seg.trimmingCharacters(in: .whitespaces))"
                out.append(G2FirmwareText.width(candidate) <= maxWidth ? candidate : G2FirmwareText.fitOneLine(candidate, maxWidth: maxWidth))
            }
        }
        return out
    }

    private func formatTerminalRosterLine(promptActive: Bool, maxWidth: Int = 540) -> String {
        let focusedTitle = Self.terminalAgentTitle(terminalFocus).lowercased()
        struct LaneInfo { let key: String; let label: String; let state: String; let approvals: Int }
        var lanes: [LaneInfo] = []
        if !terminalLanesDetail.isEmpty {
            for d in terminalLanesDetail.prefix(3) {
                let key = ((d["key"] as? String) ?? (d["label"] as? String) ?? "").lowercased()
                let label = (d["label"] as? String) ?? key
                let st = ((d["state"] as? String) ?? "ready").lowercased()
                let appr = Self.intValue(d["approvals"]) ?? 0
                if !label.isEmpty { lanes.append(LaneInfo(key: key, label: label, state: st, approvals: appr)) }
            }
        } else {
            for raw in terminalLanesRaw.prefix(3) {
                let clean = Self.stripTerminalModelIds(raw)
                let parts = clean.components(separatedBy: CharacterSet(charactersIn: ":·")).map { $0.trimmingCharacters(in: .whitespaces) }
                guard let name = parts.first, !name.isEmpty else { continue }
                let stRaw = (parts.dropFirst().first ?? "ready").lowercased()
                let st: String = stRaw.contains("appr") ? "approval"
                    : (stRaw.contains("run") || stRaw.contains("work") || stRaw.contains("busy")) ? "running"
                    : (stRaw.contains("off") || stRaw.contains("setup") || stRaw.contains("unavail")) ? "offline"
                    : "ready"
                lanes.append(LaneInfo(key: name.lowercased(), label: Self.terminalAgentTitle(name), state: st, approvals: 0))
            }
        }
        if lanes.isEmpty {
            let focused = Self.terminalAgentTitle(terminalFocus)
            lanes.append(LaneInfo(
                key: focused.lowercased(),
                label: focused,
                state: terminalApprovals > 0 ? "approval" : (terminalState == "running" ? "running" : "ready"),
                approvals: terminalApprovals
            ))
        }

        func buildChips(compactNames: Bool) -> String {
            lanes.map { lane -> String in
                let title = Self.terminalAgentTitle(lane.label.isEmpty ? lane.key : lane.label)
                let shortTitle = (compactNames && title == "Antigravity") ? "Antigrav" : title
                let isFocused = (title.lowercased() == focusedTitle || lane.key.lowercased() == focusedTitle)
                let appr = isFocused ? max(lane.approvals, terminalApprovals) : lane.approvals
                let busy = isFocused ? (terminalState == "running" || lane.state == "running") : (lane.state == "running")
                if isFocused {
                    // Its state is on the status line right below.
                    return "● \(shortTitle.uppercased())"
                }
                if appr > 0 { return "◆ \(shortTitle) · \(appr) appr" }
                if busy { return "◆ \(shortTitle) · work" }
                if lane.state == "offline" { return "○ \(shortTitle) · off" }
                return compactNames ? "○ \(shortTitle)" : "○ \(shortTitle) · idle"
            }.joined(separator: "  ")
        }

        let fullLeft = buildChips(compactNames: false)
        let compactLeft = buildChips(compactNames: true)
        let workspace = Self.sanitizeWorkspaceLabel(terminalWorkspace)
        if !workspace.isEmpty {
            let shortRepo = workspace.count > 14 ? "\(String(workspace.prefix(13)))…" : workspace
            for (left, right) in [(fullLeft, "[\(workspace)]"), (compactLeft, "[\(workspace)]"), (compactLeft, "[\(shortRepo)]")] {
                if G2FirmwareText.width("\(left)  \(right)") <= maxWidth {
                    return Self.justifySingleLayerLine(left: left, right: right, maxWidth: maxWidth)
                }
            }
        }
        if G2FirmwareText.width(fullLeft) <= maxWidth { return fullLeft }
        if G2FirmwareText.width(compactLeft) <= maxWidth { return compactLeft }
        return G2FirmwareText.fitOneLine(compactLeft, maxWidth: maxWidth)
    }

    private func countLatestTurnTools() -> Int {
        if let explicit = terminalToolCount, explicit >= 0 { return explicit }
        var count = 0
        for msg in terminalMessages.reversed() {
            if msg.role == "user" { break }
            for line in msg.text.components(separatedBy: .newlines) where line.trimmingCharacters(in: .whitespaces).hasPrefix("⏺") {
                count += 1
            }
        }
        for line in terminalActivity.components(separatedBy: .newlines) where line.trimmingCharacters(in: .whitespaces).hasPrefix("⏺") {
            count = max(count, 1)
        }
        return count
    }

    private func decideDisplayedApproval(_ action: String) {
        guard !terminalApprovalID.isEmpty, !terminalSelectionID.isEmpty,
              session.scheduler.isPageActive, !session.scheduler.hasPendingWork else { return }
        emitUplink("terminal.action", ["action": action, "laneKey": terminalLaneKey,
            "openingSelectionId": terminalSelectionID, "approvalId": terminalApprovalID])
    }

    private func approvalSummaryText() -> String {
        if !terminalApprovalSummary.isEmpty { return terminalApprovalSummary }
        for msg in terminalMessages.reversed() {
            for line in msg.text.components(separatedBy: .newlines).reversed() {
                if let parsed = Self.parseApprovalSummary(line) { return parsed }
            }
        }
        for line in terminalActivity.components(separatedBy: .newlines).reversed() {
            if let parsed = Self.parseApprovalSummary(line) { return parsed }
        }
        let reason = Self.stripTerminalModelIds(terminalReason)
        let act = Self.stripTerminalModelIds(terminalActivity)
        let fallback = reason.isEmpty ? act : reason
        if !fallback.isEmpty && fallback.lowercased() != "ready" { return fallback }
        return "Tool execution requested"
    }

    private func extractWorkingStepLine(maxWidth: Int) -> String {
        for raw in terminalActivity.components(separatedBy: .newlines).reversed() {
            let clean = Self.cleanTerminalMarkdown(Self.stripTerminalModelIds(raw)).trimmingCharacters(in: .whitespaces)
            if clean.isEmpty || Self.isApprovalLine(clean) { continue }
            if clean.range(of: #"^(?:ready|idle|working[.…]*)$"#, options: [.regularExpression, .caseInsensitive]) != nil { continue }
            if clean.hasPrefix("⏺") || clean.range(of: #"^[A-Za-z0-9_./-]+\(.*\)$"#, options: .regularExpression) != nil {
                return Self.formatTerminalToolLine(clean, maxWidth: maxWidth, prefix: "» ")
            }
            let stripped = clean.replacingOccurrences(of: #"^(?:\[!\]|»)\s*"#, with: "", options: .regularExpression)
            return G2FirmwareText.fitOneLine("» \(stripped)", maxWidth: maxWidth)
        }
        for msg in terminalMessages.reversed() {
            if msg.role == "user" { break }
            for line in msg.text.components(separatedBy: .newlines).reversed() {
                let t = line.trimmingCharacters(in: .whitespaces)
                if t.hasPrefix("⏺") {
                    return Self.formatTerminalToolLine(Self.cleanTerminalMarkdown(t), maxWidth: maxWidth, prefix: "» ")
                }
            }
        }
        return G2FirmwareText.fitOneLine("» Executing on Mac…", maxWidth: maxWidth)
    }

    private func buildTerminalLayeredRows(bodyWidth: Int = 532) -> [(layer: String, text: String)] {
        let msgs: [(id: String, role: String, text: String)]
        if !terminalMessages.isEmpty {
            msgs = terminalMessages
        } else if terminalState == "ready" || terminalState == "settled" {
            let act = Self.stripTerminalModelIds(terminalActivity)
            if act.isEmpty || act.lowercased().hasPrefix("ready") {
                msgs = []
            } else {
                msgs = [("__activity", "status", act)]
            }
        } else {
            let fallback = !Self.stripTerminalModelIds(terminalReason).isEmpty
                ? Self.stripTerminalModelIds(terminalReason)
                : Self.stripTerminalModelIds(terminalActivity)
            if fallback.isEmpty || fallback.range(of: #"^(?:ready|working[.…]*)$"#, options: [.regularExpression, .caseInsensitive]) != nil {
                msgs = []
            } else {
                msgs = [("__activity", "status", fallback)]
            }
        }

        var rows: [(layer: String, text: String)] = []
        for msg in msgs {
            if msg.role == "user" {
                let stripped = msg.text.replacingOccurrences(of: #"^\s*(?:YOU\s*>\s*|>\s*)"#, with: "", options: [.regularExpression, .caseInsensitive])
                let cleaned = Self.cleanTerminalMarkdown(stripped)
                for line in Self.wrapPrefixedBlock(cleaned, firstPrefix: "> ", hangingPrefix: "  ", maxWidth: bodyWidth) {
                    rows.append((layer: "dim", text: line))
                }
            } else if msg.role == "status" {
                for rawLine in msg.text.components(separatedBy: .newlines) {
                    let trimmed = rawLine.trimmingCharacters(in: .whitespaces)
                    if trimmed.isEmpty || Self.isApprovalLine(trimmed) { continue }
                    if trimmed.hasPrefix("⏺") {
                        rows.append((layer: "dim", text: Self.formatTerminalToolLine(Self.cleanTerminalMarkdown(trimmed), maxWidth: bodyWidth)))
                        continue
                    }
                    var norm = Self.cleanTerminalMarkdown(trimmed)
                    norm = norm.replacingOccurrences(of: #"^(?:\[!\]|!)\s*"#, with: "", options: .regularExpression)
                    norm = norm.replacingOccurrences(of: #"^\[resumed\]\s*"#, with: "Resumed ", options: [.regularExpression, .caseInsensitive])
                    norm = norm.replacingOccurrences(of: #"\s*[—-]\s*say\s+['"“]?terminal\s+approve.*$"#, with: "", options: [.regularExpression, .caseInsensitive])
                    norm = Self.stripTerminalModelIds(norm)
                    guard !norm.isEmpty else { continue }
                    for line in Self.wrapPrefixedBlock(norm, firstPrefix: "! ", hangingPrefix: "  ", maxWidth: bodyWidth) {
                        rows.append((layer: "dim", text: line))
                    }
                }
            } else {
                let rawBody = msg.text.replacingOccurrences(of: #"^\s*AGENT\s*>\s*"#, with: "", options: [.regularExpression, .caseInsensitive])
                var msgRows: [(layer: String, text: String)] = []
                for rawLine in rawBody.components(separatedBy: .newlines) {
                    let trimmed = rawLine.trimmingCharacters(in: .whitespaces)
                    if trimmed.isEmpty {
                        if let last = msgRows.last, last.layer != "blank" {
                            msgRows.append((layer: "blank", text: " "))
                        }
                        continue
                    }
                    if Self.isApprovalLine(trimmed) { continue }
                    if trimmed.hasPrefix("⏺") {
                        if msgRows.last?.layer == "blank" { msgRows.removeLast() }
                        msgRows.append((layer: "dim", text: Self.formatTerminalToolLine(Self.cleanTerminalMarkdown(trimmed), maxWidth: bodyWidth)))
                        continue
                    }
                    let cleanLine = Self.cleanTerminalMarkdown(trimmed)
                    guard !cleanLine.trimmingCharacters(in: .whitespaces).isEmpty else { continue }
                    for wrapped in G2FirmwareText.wrapWords(cleanLine, maxWidth: bodyWidth) {
                        msgRows.append((layer: "bright", text: wrapped))
                    }
                }
                while msgRows.last?.layer == "blank" { msgRows.removeLast() }
                rows.append(contentsOf: msgRows)
            }
        }
        return rows
    }

    private func buildTerminalMenu() -> [G2MenuItemSpec] {
        // Exact `NativeTerminalSurface.computeMenuLead` (`NativeTerminalSurface.ts:506-522`) + Home capabilities (no self-duplicate).
        var lead: [G2MenuItemSpec] = []
        if terminalSupportsSessionMenu {
            let focused = Self.terminalAgentTitle(terminalFocus).lowercased()
            var switches: [G2MenuItemSpec] = []
            if focused != "claude" { switches.append(G2MenuItemSpec(itemId: terminalNewSessionID + 1, itemName: "Switch: Claude")) }
            if focused != "codex" { switches.append(G2MenuItemSpec(itemId: terminalNewSessionID + 2, itemName: "Switch: Codex")) }
            if focused != "antigravity" { switches.append(G2MenuItemSpec(itemId: terminalNewSessionID + 3, itemName: "Switch: Antigravity")) }
            lead.append(contentsOf: switches.prefix(2))
            lead.append(G2MenuItemSpec(itemId: terminalNewSessionID, itemName: "+ New session"))
        }
        return lead + buildHomeMenu(excluding: [MenuID.homeTerminal])
    }

    // Capture at most a screenful of wrapped rows. A fresh Mac snapshot can
    // append output or evict older messages while the wearer is reading.
    struct TerminalReadingPosition {
        let start: Int
        let rows: [String]

        func offset(in lines: [String], capacity: Int, fallback: Int) -> Int {
            guard !rows.isEmpty else { return fallback }
            let match = lines.indices.filter { index in
                lines[index...].starts(with: rows)
            }.min { abs($0 - start) < abs($1 - start) }
            guard let match else { return fallback }
            return max(0, lines.count - match - capacity)
        }
    }

    private func renderAgentTerminal(keepPosition: Bool = false) {
        // The scheduler drains its queue before the new pair's ready hook.
        // A late Mac poll must never pre-mount an old transcript or prompt.
        guard session.isReady else { return }
        let prompt = terminalInlinePrompt
        let approvals = (prompt == nil) ? terminalApprovals : 0
        let isBlocked = (terminalState == "blocked" || terminalState == "unavailable" || terminalState == "approval_required")

        let podTier: String
        let bodyCap: Int
        if prompt != nil || approvals > 0 || isBlocked {
            podTier = "expanded"
            bodyCap = 3
        } else if terminalState == "running" {
            podTier = "working"
            bodyCap = 4
        } else {
            podTier = "compact"
            bodyCap = 5
        }
        let podMaxWidth = 536

        var allRows = buildTerminalLayeredRows(bodyWidth: 532)
        if podTier == "working", let last = allRows.last, last.layer == "dim", last.text.hasPrefix(">> "),
           extractWorkingStepLine(maxWidth: 532).dropFirst(2) == last.text.dropFirst(3) {
            allRows.removeLast() // The running step is already on the status card.
        }
        if keepPosition, let position = terminalReadingPosition {
            terminalScrollFromTail = position.offset(in: allRows.map { $0.text }, capacity: bodyCap,
                                                     fallback: terminalScrollFromTail)
        }
        let maxScroll = max(0, allRows.count - bodyCap)
        terminalScrollFromTail = max(0, min(maxScroll, terminalScrollFromTail))
        let endIdx = max(0, allRows.count - terminalScrollFromTail)
        let startIdx = max(0, endIdx - bodyCap)
        terminalReadingPosition = terminalScrollFromTail > 0
            ? TerminalReadingPosition(start: startIdx, rows: allRows[startIdx..<endIdx].map { $0.text })
            : nil
        let older = startIdx
        let newer = max(0, allRows.count - endIdx)

        let agentTitle = Self.terminalAgentTitle(terminalFocus)
        var visibleRows: [(layer: String, text: String)]
        if startIdx < endIdx {
            visibleRows = Array(allRows[startIdx..<endIdx])
        } else if prompt == nil && approvals == 0 && terminalState != "running" {
            visibleRows = [(layer: "dim", text: G2FirmwareText.fitOneLine("Tap to speak to \(agentTitle).", maxWidth: 532))]
        } else {
            visibleRows = []
        }

        if approvals > 0 {
            visibleRows = visibleRows.map { $0.layer == "blank" ? (layer: "blank", text: " ") : (layer: "dim", text: $0.text) }
        }
        while visibleRows.count < bodyCap {
            visibleRows.append((layer: "blank", text: " "))
        }
        let aligned = visibleRows.prefix(bodyCap)
        terminalStreamDim = aligned.map { ($0.layer == "dim" && !$0.text.trimmingCharacters(in: .whitespaces).isEmpty) ? $0.text : " " }.joined(separator: "\n")
        terminalStreamBright = aligned.map { ($0.layer == "bright" && !$0.text.trimmingCharacters(in: .whitespaces).isEmpty) ? $0.text : " " }.joined(separator: "\n")

        let elapsedSec: Int? = terminalThinkingSince.map { max(0, Int(Date().timeIntervalSince($0))) }
        let tools = countLatestTurnTools()

        // Exact `NativeTerminalSurface.composePodText` (`NativeTerminalSurface.ts:1163-1285`)
        if podTier == "expanded" {
            if let prompt {
                let header = prompt.transcribing
                    ? "■ ■ □ TRANSCRIBING…"
                    : (prompt.partial.isEmpty ? "● LISTENING" : "● LISTENING · TAP TO SEND")
                let partial = prompt.partial.split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
                if partial.isEmpty {
                    let placeholder = G2FirmwareText.fitOneLine("> Speak instruction for \(agentTitle)…", maxWidth: podMaxWidth)
                    terminalPodBright = [header, " ", " "].joined(separator: "\n")
                    terminalPodDim = [" ", placeholder, prompt.transcribing ? " " : "  Then tap to send."].joined(separator: "\n")
                } else {
                    let wrapped = Self.wrapPrefixedBlock(partial, firstPrefix: "> ", hangingPrefix: "  ", maxWidth: podMaxWidth)
                    let tail: [String] = wrapped.count <= 2
                        ? wrapped
                        : ["> …\(wrapped[wrapped.count - 2].trimmingCharacters(in: .whitespaces))", wrapped[wrapped.count - 1]]
                    let r2 = G2FirmwareText.fitOneLine(tail[safe: 0] ?? " ", maxWidth: podMaxWidth)
                    let r3 = (tail[safe: 1] != nil) ? G2FirmwareText.fitOneLine(tail[1], maxWidth: podMaxWidth) : " "
                    terminalPodBright = [header, r2, r3].joined(separator: "\n")
                    terminalPodDim = [" ", " ", " "].joined(separator: "\n")
                }
            } else if approvals > 0 {
                let title = approvals > 1
                    ? "◆ APPROVE TOOL (1/\(approvals))"
                    : "◆ APPROVE TOOL"
                let line1 = G2FirmwareText.fitOneLine(title, maxWidth: podMaxWidth)
                let summary = Self.cleanTerminalMarkdown(approvalSummaryText())
                let wrapped = G2FirmwareText.wrapWords(summary, maxWidth: podMaxWidth)
                let line2 = G2FirmwareText.fitOneLine(wrapped.first ?? "Tool execution requested", maxWidth: podMaxWidth)
                let rest = wrapped.count > 1 ? wrapped.dropFirst().joined(separator: " ") : "Confirm tool execution on glasses"
                let line3 = G2FirmwareText.fitOneLine(rest, maxWidth: podMaxWidth)
                terminalPodBright = [line1, line2, " "].joined(separator: "\n")
                terminalPodDim = [" ", " ", line3].joined(separator: "\n")
            } else {
                let line1 = G2FirmwareText.fitOneLine("◆ \(terminalTitle ?? "CONNECTION NEEDED")", maxWidth: podMaxWidth)
                let rawReason = Self.stripTerminalModelIds(terminalReason)
                let rawAct = Self.stripTerminalModelIds(terminalActivity)
                let reason = Self.cleanTerminalMarkdown(!rawReason.isEmpty ? rawReason : (!rawAct.isEmpty ? rawAct : "Check JOAT Brain connection."))
                let wrapped = G2FirmwareText.wrapWords(reason, maxWidth: podMaxWidth)
                let line2 = G2FirmwareText.fitOneLine(wrapped.first ?? " ", maxWidth: podMaxWidth)
                let line3 = wrapped.count > 1 ? G2FirmwareText.fitOneLine(wrapped.dropFirst().joined(separator: " "), maxWidth: podMaxWidth) : " "
                terminalPodBright = [line1, " ", " "].joined(separator: "\n")
                terminalPodDim = [" ", line2, line3].joined(separator: "\n")
            }
        } else if podTier == "working" {
            let idx = abs(terminalSpinnerIndex) % Self.terminalWorkingPulses.count
            let pulse = Self.terminalWorkingPulses[idx]
            let bar = Self.terminalWorkingBars[idx % Self.terminalWorkingBars.count]
            let sec = elapsedSec ?? 0
            let clock = String(format: "%02d:%02d", sec / 60, sec % 60)
            let stepTag = tools > 0 ? "  step \(tools)" : ""
            let candidate = "\(pulse) WORKING · \(clock)   \(bar)\(stepTag)"
            let line1 = G2FirmwareText.width(candidate) <= podMaxWidth
                ? candidate
                : G2FirmwareText.fitOneLine("\(pulse) WORKING · \(clock)  \(bar)", maxWidth: podMaxWidth)
            let line2 = extractWorkingStepLine(maxWidth: podMaxWidth)
            terminalPodBright = "\(line1)\n "
            terminalPodDim = " \n\(line2)"
        } else {
            let scrollStatus: String = newer > 0
                ? (older > 0 ? "▲ \(older) · ▼ \(newer) newer" : "▼ \(newer) newer")
                : (older > 0 ? "▲ \(older) older · at bottom" : "")
            if terminalState == "failed" {
                let reason = Self.stripTerminalModelIds(terminalReason)
                let title = terminalTitle ?? "RUN FAILED"
                let left = "◆ " + [title, reason].filter { !$0.isEmpty }.joined(separator: " · ")
                terminalPodBright = Self.justifySingleLayerLine(left: left, right: scrollStatus, maxWidth: podMaxWidth)
                terminalPodDim = " "
            } else if let doneSec = terminalLastDoneSeconds {
                let toolLabel = tools > 0 ? " · \(tools) \(tools == 1 ? "tool" : "tools")" : ""
                let left = "● DONE in \(String(format: "%02d:%02d", doneSec / 60, doneSec % 60))\(toolLabel)"
                terminalPodBright = Self.justifySingleLayerLine(left: left, right: scrollStatus, maxWidth: podMaxWidth)
                terminalPodDim = " "
            } else {
                let userTurns = terminalMessages.filter { $0.role == "user" }.count
                let turnsLabel = userTurns > 0 ? " · \(userTurns) \(userTurns == 1 ? "turn" : "turns")" : ""
                let toolLabel = tools > 0 ? " · \(tools) \(tools == 1 ? "tool" : "tools")" : ""
                let left = "● READY\(turnsLabel)\(toolLabel)"
                terminalPodBright = " "
                terminalPodDim = Self.justifySingleLayerLine(left: left, right: scrollStatus, maxWidth: podMaxWidth)
            }
        }

        // Exact `NativeTerminalSurface.nativeTerminalFooter` (`NativeTerminalSurface.ts:665-733`)
        terminalFooter = {
            if let prompt {
                return prompt.transcribing ? "2x: cancel" : "tap: send · 2x: cancel"
            }
            if approvals > 0 {
                let switchHint = terminalSupportsSessionMenu ? " · menu: agent" : ""
                return G2FirmwareText.fitOneLine("tap: allow · swipe: deny\(switchHint) · 2x: sessions", maxWidth: 548)
            }
            if terminalState == "running" {
                let scrollCue = newer > 0 ? "▼ \(newer) newer · " : (older > 0 ? "swipe: scroll · " : "")
                return G2FirmwareText.fitOneLine("\(scrollCue)hold: stop · 2x: sessions", maxWidth: 548)
            }
            let primary = isBlocked ? "tap: retry" : "tap: speak"
            var parts: [String] = []
            if newer > 0 && podTier != "compact" { parts.append("▼ \(newer) newer") }
            parts.append(primary)
            if older > 0 || newer > 0 { parts.append("swipe: scroll") }
            if terminalSupportsSessionMenu { parts.append("menu: agent") }
            parts.append("2x: sessions")
            let full = parts.joined(separator: " · ")
            if G2FirmwareText.width(full) <= 548 { return full }
            return G2FirmwareText.fitOneLine(parts.filter { $0 != "menu: agent" }.joined(separator: " · "), maxWidth: 548)
        }()

        terminalRoster = formatTerminalRosterLine(promptActive: prompt != nil, maxWidth: 540)

        let headWord = Self.terminalHeadTitle(terminalFocus)
        let (sl, sr) = makeSpine(label: headWord)
        let spec = GlassTemplates.joatAgentTerminalDeck(
            spineLeft: sl,
            spineRight: sr,
            rosterBar: terminalRoster,
            podDim: terminalPodDim,
            podBright: terminalPodBright,
            podTier: podTier,
            streamDim: terminalStreamDim,
            streamBright: terminalStreamBright,
            footer: terminalFooter,
            menuItems: buildTerminalMenu()
        )
        currentBasePageSpec = spec
        if activeConfirm == nil && !activeConversationOverlay && activeNotificationPopup == nil && activeAssistantOverlay == nil {
            if activePrompt == nil || terminalInlinePrompt != nil {
                presenter.present(spec)
            }
        }
        armTerminalTicker()
    }

    private func buildHomeMenu(excluding: Set<Int> = []) -> [G2MenuItemSpec] {
        let base: [G2MenuItemSpec] = [
            G2MenuItemSpec(itemId: MenuID.homeMessages, itemName: "Messages"),
            G2MenuItemSpec(itemId: MenuID.homeMail, itemName: "Mail"),
            G2MenuItemSpec(itemId: MenuID.homeTasks, itemName: "Reminders"),
            G2MenuItemSpec(itemId: MenuID.homeNavigation, itemName: "Navigation"),
            G2MenuItemSpec(itemId: MenuID.homeTerminal, itemName: "Agent Terminal"),
            G2MenuItemSpec(itemId: MenuID.homeQuickNotes, itemName: "QuickNotes"),
            G2MenuItemSpec(itemId: MenuID.homePomodoro, itemName: "Pomodoro"),
            G2MenuItemSpec(itemId: MenuID.homeNews, itemName: "News"),
        ]
        return excluding.isEmpty ? base : base.filter { !excluding.contains($0.itemId) }
    }

    private func buildTimekeepingMenu() -> [G2MenuItemSpec] {
        [
            G2MenuItemSpec(itemId: MenuID.tkPomodoro, itemName: "Pomodoro"),
            G2MenuItemSpec(itemId: MenuID.tkTimer, itemName: "Timer"),
            G2MenuItemSpec(itemId: MenuID.tkStopwatch, itemName: "Stopwatch"),
        ] + buildHomeMenu(excluding: [MenuID.homePomodoro])
    }

    private func buildQuickNotesMenu() -> [G2MenuItemSpec] {
        // Exact `HudPresenter.quickNotesMenuLead`: `Undo last input`, optional `AI cues`, `Prep notes`, + Home capabilities (no self-duplicate).
        var lead: [G2MenuItemSpec] = [
            G2MenuItemSpec(itemId: MenuID.qnUndo, itemName: "Undo last input"),
        ]
        if activeReaderCuesEnabled {
            lead.append(G2MenuItemSpec(itemId: MenuID.qnCuesView, itemName: "AI cues"))
        }
        lead.append(G2MenuItemSpec(itemId: MenuID.qnPrep, itemName: "Prep notes"))
        return lead + buildHomeMenu(excluding: [MenuID.homeQuickNotes])
    }

    private func buildSavedQuickNoteMenu() -> [G2MenuItemSpec] {
        var lead = [G2MenuItemSpec(itemId: MenuID.qnAdd, itemName: "Add to note")]
        if activeReaderCanCreateReminders {
            lead.append(G2MenuItemSpec(itemId: MenuID.qnReminders, itemName: "Create reminders"))
        }
        return lead + buildHomeMenu(excluding: [MenuID.homeQuickNotes])
    }

    private func buildCustomActionsMenu(_ actions: [GlassContainerAction]) -> [G2MenuItemSpec] {
        actions.prefix(G2DisplayLimits.maxMenuItems).enumerated().map { idx, action in
            G2MenuItemSpec(itemId: MenuID.customActionBase + idx, itemName: action.label)
        }
    }

    // MARK: - Navigation Local Route Runner (`NavigationProgress.ts` + `NavigationController.ts`)

    private func invalidateRouteTiles() {
        navMapRasterGeneration &+= 1
        navMapRasterInFlight = false
        navHeaderRasterInFlight = false
        navLastTurnBadgeBMP4 = nil
        navLastSchematicBMP4 = nil
        navLastSchematicPoint = nil
        navLastSchematicUpdatedAt = .distantPast
        navLastSchematicManeuver = ""
    }

    private func applyNavigationMapObject(_ mapObj: [String: Any]) {
        if let rawGeom = mapObj["geometry"] as? [[String: Any]] {
            let pts = Self.parseNavPoints(rawGeom)
            if pts.count >= 2 {
                if !navGeometry.elementsEqual(pts, by: { $0.latitude == $1.latitude && $0.longitude == $1.longitude }) {
                    invalidateRouteTiles()
                }
                navGeometry = pts
                if navTotalM <= 0 { navTotalM = Self.polylineDistanceM(pts) }
            }
        }
        if let pos = mapObj["position"] as? [String: Any], let pt = Self.parseNavPoint(pos) {
            navLastFixPoint = pt
        }
        if let h = (mapObj["heading"] as? NSNumber)?.doubleValue { navHeading = h }
        if let s = (mapObj["speed"] as? NSNumber)?.doubleValue { navSpeedMps = s; navHasSpeed = true }
        if let p = (mapObj["progressM"] as? NSNumber)?.doubleValue { navProgressM = p }
        if let ma = (mapObj["maneuverAlongM"] as? NSNumber)?.doubleValue { navManeuverAlongM = ma }
        if let ml = mapObj["maneuverLabel"] as? String, !ml.isEmpty { navManeuverLabel = ml }
    }

    private static func parseNavPoint(_ pt: [String: Any]) -> NavPoint? {
        let lat = (pt["latitude"] as? NSNumber)?.doubleValue ?? (pt["lat"] as? NSNumber)?.doubleValue
        let lon = (pt["longitude"] as? NSNumber)?.doubleValue ?? (pt["lon"] as? NSNumber)?.doubleValue
        guard let lat, let lon, lat.isFinite, lon.isFinite else { return nil }
        return NavPoint(lat, lon)
    }

    private static func parseNavPoints(_ raw: [[String: Any]]) -> [NavPoint] {
        raw.compactMap { parseNavPoint($0) }
    }

    private static func polylineDistanceM(_ pts: [NavPoint]) -> Double {
        guard pts.count >= 2 else { return 0 }
        var total = 0.0
        for i in 1..<pts.count {
            total += pts[i - 1].meters(to: pts[i])
        }
        return total
    }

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
                "accuracy": latest.accuracy ?? 25.0,
                "phoneFixes": true,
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
                        "accuracy": PhoneLocation.shared.latest?.accuracy ?? 25.0,
                        "phoneFixes": true,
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

    private func navigationLookahead(stepIdx: Int) -> String {
        guard let nextStep = navSteps[safe: stepIdx],
              let following = navSteps[safe: stepIdx + 1] else { return "" }
        let arrow = Self.maneuverArrow(following.maneuver)
        let street = navigationStreetLabel(following.instruction, limit: nil)
        let label = street.isEmpty ? Self.maneuverTitle(following.maneuver) : street
        let legM = max(0, following.alongM - nextStep.alongM)
        return legM >= 5 ? "Then \(arrow) \(label) · \(formatNavigationDistance(legM))" : "Then \(arrow) \(label)"
    }

    private func noteNavigationFixArrived() {
        navLastFixAt = Date()
        navStaleWork?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self, self.navFixIsStale else { return }
            self.navStaleWork = nil
            Log.add("navigation: no position for \(Int(self.navFixStaleAfter)) s")
            self.renderNavigationIfShowing()
        }
        navStaleWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + navFixStaleAfter + 0.05, execute: work)
    }

    /// Progress keeps counting behind other pages, but only repaints while Navigation is open,
    /// so a position never pulls the wearer out of Messages or Home.
    private func renderNavigationIfShowing() {
        guard case .navigation = surfaceMode else {
            homeStatusChanged()
            return
        }
        renderNavigation()
    }

    private func installNavigationRoute(_ object: [String: Any]) {
        guard let sid = object["sessionId"] as? String,
              let routeId = object["routeId"] as? String,
              let plan = object["plan"] as? [String: Any] else { return }
        let rev = Self.intValue(object["revision"]) ?? 1
        navSessionId = sid
        if let req = object["requestId"] as? String { navRequestId = req }
        if let gen = Self.intValue(object["generation"]) { navGeneration = gen }
        navRouteId = routeId
        navRouteRevision = rev
        navDestinationLabel = (object["destinationLabel"] as? String) ?? navDestinationLabel
        navLastStateSeq = 0
        navLastStepIdx = 0
        navProgressM = 0
        navFurthestProgressM = 0
        navWrongWayCount = 0
        navOffRouteCount = 0
        navArrivalCount = 0
        navRerouteRequested = false
        navPausedForReroute = false
        navLastAcceptedPoint = nil
        navLastSpeedSample = nil

        if let eta = (object["etaMinutes"] as? NSNumber)?.doubleValue {
            navRouteEtaMin = eta
            navEtaMin = eta
        }
        if let m = plan["mode"] as? String, !m.isEmpty { navMode = m }

        if let pol = plan["policy"] as? [String: Any] {
            if let v = (pol["corridorRadiusM"] as? NSNumber)?.doubleValue, v > 0 { navPolicyCorridorM = v }
            if let v = Self.intValue(pol["offRouteSamples"]), v > 0 { navPolicyOffRouteSamples = v }
            if let v = (pol["arrivalRadiusM"] as? NSNumber)?.doubleValue, v > 0 { navPolicyArrivalRadiusM = v }
            if let v = Self.intValue(pol["arrivalSamples"]), v > 0 { navPolicyArrivalSamples = v }
            if let v = (pol["wrongWayAngleDeg"] as? NSNumber)?.doubleValue, v > 90 { navPolicyWrongWayAngle = v }
            if let v = (pol["wrongWayMinBacktrackM"] as? NSNumber)?.doubleValue, v > 0 { navPolicyWrongWayBacktrackM = v }
            if let v = Self.intValue(pol["wrongWaySamples"]), v > 0 { navPolicyWrongWaySamples = v }
            if let v = (pol["maxAccuracyM"] as? NSNumber)?.doubleValue, v > 0 { navPolicyMaxAccuracyM = v }
        }

        // Support BOTH real `NavigationMaps.swift` (`latitude`/`longitude`, `distanceAlongRouteM`)
        // and legacy shorthand (`lat`/`lon`, `alongM`).
        let rawGeom = plan["geometry"] as? [[String: Any]] ?? []
        navGeometry = Self.parseNavPoints(rawGeom)
        let computedTotal = Self.polylineDistanceM(navGeometry)

        let rawSteps = plan["steps"] as? [[String: Any]] ?? []
        navSteps = rawSteps.enumerated().map { idx, s in
            let id = (s["id"] as? String) ?? "step-\(idx)"
            let along = (s["distanceAlongRouteM"] as? NSNumber)?.doubleValue
                ?? (s["alongM"] as? NSNumber)?.doubleValue
                ?? 0
            let instr = (s["instruction"] as? String) ?? "Continue"
            let man = (s["maneuver"] as? String) ?? "continue"
            return (id: id, alongM: along, instruction: instr, maneuver: man)
        }
        let stepEndTotal = navSteps.last?.alongM ?? 0
        if let explicitTotal = (plan["totalDistanceM"] as? NSNumber)?.doubleValue, explicitTotal > 0 {
            navTotalM = explicitTotal
        } else {
            navTotalM = max(computedTotal, stepEndTotal)
        }

        if let firstStep = navSteps.first {
            navViewKind = "guidance"
            navInteraction = "none"
            navManeuver = firstStep.maneuver
            navViewTitle = Self.maneuverTitle(firstStep.maneuver)
            navViewSecondary = firstStep.instruction
            navManeuverDistanceM = max(0, firstStep.alongM)
            navRemainingDistanceM = max(0, navTotalM)
            navProgressFraction = 0
            navManeuverAlongM = firstStep.alongM
            let st = navigationStreetLabel(firstStep.instruction)
            navManeuverLabel = st.isEmpty ? nil : st
            let look = navigationLookahead(stepIdx: 0)
            navViewHint = look.isEmpty ? "double-left stops" : "\(look) · double-left stops"
        }
        navCoalesceWork?.cancel()
        navCoalesceWork = nil
        invalidateRouteTiles()
        if let firstPoint = navGeometry.first {
            navLastFixPoint = firstPoint
        }
        surfaceMode = .navigation
        noteNavigationFixArrived()
        let expectsPhoneFixes = (object["phoneFixes"] as? Bool) ?? false
        if expectsPhoneFixes {
            // Coalesce with the immediately-following initial `navigation.fix` so
            // `nav-map` (19.1 KB, 113 ATT packets) uploads ONCE instead of TWICE.
            scheduleCoalescedNavRender(delay: 0.05)
        } else {
            renderNavigation()
        }
        emitUplink("navigation.route.ack", [
            "sessionId": sid, "routeId": routeId, "revision": rev, "outcome": "installed"
        ])
    }

    private func processNavigationFix(_ object: [String: Any]) {
        guard let sid = navSessionId,
              object.string("sessionId") == sid,
              let routeId = navRouteId,
              !navPausedForReroute,
              let lat = (object["latitude"] as? NSNumber)?.doubleValue,
              let lon = (object["longitude"] as? NSNumber)?.doubleValue,
              navGeometry.count >= 2 else { return }
        let current = NavPoint(lat, lon)
        guard current.isValid else { return }
        // An unusable first fix cannot replace the route's scheduled map.
        navCoalesceWork?.cancel()
        navCoalesceWork = nil
        let nowMs = Date().timeIntervalSince1970 * 1000.0
        navLastFixPoint = current
        noteNavigationFixArrived()
        if let h = (object["heading"] as? NSNumber)?.doubleValue, h.isFinite {
            navHeading = h
        }
        if let rawSpd = (object["speed"] as? NSNumber)?.doubleValue, rawSpd.isFinite, rawSpd >= 0 {
            navSpeedMps = rawSpd
            navHasSpeed = true
        } else if let prev = navLastSpeedSample {
            let dt = (nowMs - prev.atMs) / 1000.0
            if dt >= 0.4 && dt <= 30.0 {
                let moved = prev.point.meters(to: current)
                navSpeedMps = moved < 1.5 ? 0 : min(65.0, moved / dt)
                navHasSpeed = true
            } else if dt > 30.0 {
                navSpeedMps = 0
                navHasSpeed = false
            }
        }
        navLastSpeedSample = (point: current, atMs: nowMs)

        let accuracyM = (object["accuracy"] as? NSNumber)?.doubleValue ?? navPolicyMaxAccuracyM
        if accuracyM < 0 || accuracyM > navPolicyMaxAccuracyM {
            navWrongWayCount = 0; navOffRouteCount = 0; navArrivalCount = 0
            navViewKind = "uncertain"
            navInteraction = "none"
            navViewTitle = "Finding your position"
            navViewSecondary = "GPS accuracy is low"
            navViewHint = "Pause safely · double-left stops"
            renderNavigationIfShowing()
            navLastStateSeq += 1
            emitUplink("navigation.state", [
                "sessionId": sid, "routeId": routeId, "revision": navRouteRevision,
                "sequence": navLastStateSeq, "state": "uncertain",
            ])
            return
        }

        // Exact tangent-plane segment projection matching `NavigationProgressTracker` (`NavigationProgress.ts:250-288`)
        let origin = navGeometry[0]
        let cosRef = cos(origin.latitude * .pi / 180.0)
        let earthR = 6_371_000.0
        func toXY(_ p: NavPoint) -> (x: Double, y: Double) {
            (
                x: (p.longitude - origin.longitude) * .pi / 180.0 * earthR * cosRef,
                y: (p.latitude - origin.latitude) * .pi / 180.0 * earthR
            )
        }
        let curXY = toXY(current)
        let geomXY = navGeometry.map(toXY)
        let destXY = geomXY.last!

        var cumulative = 0.0
        var bestAlong = 0.0
        var bestCross = Double.greatestFiniteMagnitude
        var bestSegDx = 0.0
        var bestSegDy = 0.0
        var bestSegLen = 1.0

        for i in 0..<(geomXY.count - 1) {
            let a = geomXY[i]
            let b = geomXY[i + 1]
            let dx = b.x - a.x
            let dy = b.y - a.y
            let len = hypot(dx, dy)
            if len < 0.01 { continue }
            let rx = curXY.x - a.x
            let ry = curXY.y - a.y
            let frac = max(0.0, min(1.0, (rx * dx + ry * dy) / (len * len)))
            let px = a.x + dx * frac
            let py = a.y + dy * frac
            let cross = hypot(curXY.x - px, curXY.y - py)
            if cross < bestCross {
                bestCross = cross
                bestAlong = cumulative + len * frac
                bestSegDx = dx
                bestSegDy = dy
                bestSegLen = len
            }
            cumulative += len
        }
        let totalRouteM = max(1.0, navTotalM > 0 ? navTotalM : cumulative)
        let corridor = navPolicyCorridorM + min(accuracyM, navPolicyMaxAccuracyM)
        if bestCross > corridor {
            navOffRouteCount += 1
            navWrongWayCount = 0
            navArrivalCount = 0
            if navOffRouteCount >= navPolicyOffRouteSamples {
                navViewKind = "off_route"
                navInteraction = "none"
                navViewTitle = "Off route"
                navViewSecondary = "Stop when safe"
                navViewHint = "Rerouting · double-left stops"
                renderNavigationIfShowing()
                navLastStateSeq += 1
                emitUplink("navigation.state", [
                    "sessionId": sid, "routeId": routeId, "revision": navRouteRevision,
                    "sequence": navLastStateSeq, "state": "off_route",
                ])
                if !navRerouteRequested {
                    navRerouteRequested = true
                    navPausedForReroute = true
                    emitUplink("navigation.reroute.request", [
                        "sessionId": sid,
                        "routeId": routeId,
                        "baseRevision": navRouteRevision,
                        "requestId": "\(routeId):\(navRouteRevision):reroute",
                        "latitude": lat,
                        "longitude": lon,
                    ])
                }
            } else {
                navViewKind = "uncertain"
                navInteraction = "none"
                navViewTitle = "Finding your position"
                navViewSecondary = "Route match is uncertain"
                navViewHint = "Pause safely · double-left stops"
                renderNavigationIfShowing()
            }
            return
        }
        navOffRouteCount = 0

        let remainingM = max(0.0, totalRouteM - bestAlong)
        let endpointDistM = hypot(curXY.x - destXY.x, curXY.y - destXY.y)
        if remainingM <= navPolicyArrivalRadiusM && endpointDistM <= navPolicyArrivalRadiusM {
            navArrivalCount += 1
            navLastAcceptedPoint = current
            navFurthestProgressM = max(navFurthestProgressM, bestAlong)
            if navArrivalCount >= navPolicyArrivalSamples {
                navProgressM = bestAlong
                navRemainingDistanceM = 0
                navProgressFraction = 1
                navEtaMin = 0
                navViewKind = "arrived"
                navInteraction = "stationary"
                navManeuver = "arrive"
                navViewTitle = "You have arrived"
                navViewSecondary = navDestinationLabel.isEmpty ? "Destination" : navDestinationLabel
                navViewHint = "tap: finish"
                renderNavigationIfShowing()
                navLastStateSeq += 1
                emitUplink("navigation.state", [
                    "sessionId": sid, "routeId": routeId, "revision": navRouteRevision,
                    "sequence": navLastStateSeq, "state": "arrived",
                ])
                return
            }
        } else {
            navArrivalCount = 0
        }

        // Wrong-way check
        if let prevPt = navLastAcceptedPoint {
            let prevXY = toXY(prevPt)
            let mx = curXY.x - prevXY.x
            let my = curXY.y - prevXY.y
            let disp = hypot(mx, my)
            let backtrack = max(0.0, navFurthestProgressM - bestAlong)
            let opposing: Bool = {
                guard disp >= 4.0 else { return false }
                let dot = mx * bestSegDx + my * bestSegDy
                let angle = acos(max(-1.0, min(1.0, dot / (disp * bestSegLen)))) * 180.0 / .pi
                return angle >= navPolicyWrongWayAngle
            }()
            if opposing && backtrack >= navPolicyWrongWayBacktrackM {
                navWrongWayCount += 1
            } else if !opposing {
                navWrongWayCount = 0
            }
        }
        navLastAcceptedPoint = current
        navFurthestProgressM = max(navFurthestProgressM, bestAlong)

        if navWrongWayCount >= navPolicyWrongWaySamples {
            navProgressM = bestAlong
            navRemainingDistanceM = remainingM
            navViewKind = "wrong_way"
            navInteraction = "none"
            navManeuver = "u_turn"
            navViewTitle = "Wrong direction"
            navViewSecondary = "Turn around when safe"
            navViewHint = "Route resumes · double-left stops"
            renderNavigationIfShowing()
            navLastStateSeq += 1
            emitUplink("navigation.state", [
                "sessionId": sid, "routeId": routeId, "revision": navRouteRevision,
                "sequence": navLastStateSeq, "state": "wrong_way",
            ])
            return
        }

        // Active guidance step matching `NavigationProgressTracker.accept` (`step.distanceAlongRouteM > best.alongM + 2`)
        let stepIdx = navSteps.firstIndex(where: { $0.alongM > bestAlong + 2.0 }) ?? max(0, navSteps.count - 1)
        let activeStep = navSteps[safe: stepIdx] ?? (id: "step-0", alongM: totalRouteM, instruction: navViewSecondary, maneuver: "continue")
        let maneuverDist = max(0.0, activeStep.alongM - bestAlong)
        let total = max(1.0, bestAlong + remainingM)
        let computedEta = max(1.0, (navRouteEtaMin * remainingM / total).rounded())

        navProgressM = bestAlong
        navRemainingDistanceM = remainingM
        navManeuverDistanceM = maneuverDist
        navEtaMin = computedEta
        navProgressFraction = bestAlong / total
        navViewKind = "guidance"
        navInteraction = "none"
        navManeuver = activeStep.maneuver
        navViewTitle = Self.maneuverTitle(activeStep.maneuver)
        navViewSecondary = activeStep.instruction
        navManeuverAlongM = activeStep.alongM
        let street = navigationStreetLabel(activeStep.instruction)
        navManeuverLabel = street.isEmpty ? nil : street
        let look = navigationLookahead(stepIdx: stepIdx)
        navViewHint = look.isEmpty ? "double-left stops" : "\(look) · double-left stops"

        renderNavigationIfShowing()

        navLastStateSeq += 1
        if stepIdx != navLastStepIdx || navLastStateSeq == 1 {
            navLastStepIdx = stepIdx
            emitUplink("navigation.state", [
                "sessionId": sid,
                "routeId": routeId,
                "revision": navRouteRevision,
                "sequence": navLastStateSeq,
                "state": "guidance",
                "stepId": activeStep.id,
                "maneuver": activeStep.maneuver,
                "maneuverDistanceM": Int(maneuverDist.rounded()),
                "instruction": String(activeStep.instruction.trimmingCharacters(in: .whitespaces).prefix(128)),
                "remainingDistanceM": Int(remainingM.rounded()),
                "etaMinutes": Int(computedEta),
            ])
        }
    }

    // MARK: - Agent Terminal Handling (`GlassesTerminal.swift:803-824` + `NativeTerminalSurface.ts`)

    private func handleAgentTerminalView(_ object: [String: Any]) {
        let term = (object["terminal"] as? [String: Any]) ?? object
        let entering = { if case .agentTerminal = self.surfaceMode { return false } else { return true } }()
        let selection = term["openingSelectionId"] as? String ?? ""
        // The stop target rotates for every run. Only a new navigation visit
        // may dismiss an assistant reading surface above this terminal.
        let visit = term["visitId"] as? String ?? selection
        let refreshing = !entering && !visit.isEmpty && visit == terminalVisitID
        terminalVisitID = visit
        stopSurfaceTickers()
        if !refreshing {
            dismissNotificationPopupIfActive(restoreUnderlying: false)
            activeConversationOverlay = false
            activeAssistantOverlay = nil
        }
        customDetailActions = []
        surfaceMode = .agentTerminal
        terminalReturnsToHomeList = term["returnToSessionHome"] as? Bool ?? false
        // Real `GlassesTerminal.swift:804` puts `openingRequestId` INSIDE `terminal`, not top-level!
        if let reqId = (term["openingRequestId"] as? String) ?? (object["openingRequestId"] as? String),
           !reqId.isEmpty {
            activeListRequestId = reqId
        }
        if activePrompt == nil {
            // Clear any finished/empty inline prompt (`transcribing: true`) once a fresh view arrives.
            terminalInlinePrompt = nil
        }

        let previousLane = terminalLaneKey
        let prevConversationId = terminalConversationId
        if let focusDict = term["focus"] as? [String: Any] {
            terminalFocus = (focusDict["label"] as? String)
                ?? (focusDict["agentName"] as? String)
                ?? (focusDict["sessionTitle"] as? String)
                ?? "Agent Terminal"
            if let lk = focusDict["laneKey"] as? String, !lk.isEmpty { terminalLaneKey = lk }
            if let st = focusDict["sessionTag"] as? String, !st.isEmpty { terminalSessionTag = st }
        } else if let focusStr = term["focus"] as? String, !focusStr.isEmpty {
            terminalFocus = focusStr
            terminalLaneKey = Self.terminalAgentTitle(focusStr).lowercased()
        } else {
            terminalFocus = "Agent Terminal"
        }
        if let lk = term["laneKey"] as? String, !lk.isEmpty { terminalLaneKey = lk }
        if let st = term["sessionTag"] as? String, !st.isEmpty { terminalSessionTag = st }
        terminalConversationId = (term["conversationId"] as? String) ?? ""
        let sameSession = previousLane == terminalLaneKey && prevConversationId == terminalConversationId
        let resumed = sameSession && !terminalConversationId.isEmpty && term["resumedVisit"] as? Bool == true
        if !refreshing || !sameSession {
            if !resumed {
                terminalScrollFromTail = 0
                terminalReadingPosition = nil
            }
            terminalThinkingSince = nil
            terminalLastDoneSeconds = nil
            terminalSpinnerIndex = 1
            if !entering { terminalInlinePrompt = nil }
        }

        terminalWorkspace = (term["workspace"] as? String) ?? ""
        terminalReason = (term["terminalReason"] as? String) ?? ""
        terminalTitle = term["terminalTitle"] as? String
        if let actStr = term["activity"] as? String {
            terminalActivity = actStr
        } else if let actArr = term["activity"] as? [String] {
            terminalActivity = actArr.joined(separator: "\n")
        } else if let actDicts = term["activity"] as? [[String: Any]] {
            terminalActivity = actDicts.compactMap { ($0["label"] as? String) ?? ($0["text"] as? String) }.joined(separator: "\n")
        } else {
            terminalActivity = ""
        }

        if let lanesDetail = term["lanesDetail"] as? [[String: Any]] {
            terminalLanesDetail = lanesDetail
        } else if let lanesDicts = term["lanes"] as? [[String: Any]] {
            terminalLanesDetail = lanesDicts
        } else {
            terminalLanesDetail = []
        }
        terminalLanesRaw = (term["lanes"] as? [String]) ?? (term["roster"] as? [String]) ?? []

        // Real `GlassesTerminal.swift:815` sends `"approvals": Int` (NOT `[[String: Any]]`!)
        terminalApprovalID = term["approvalId"] as? String ?? ""
        terminalApprovalSummary = term["approvalSummary"] as? String ?? ""
        // Menu callbacks carry only an item ID. Keep it stable while polling
        // one session, and retire it when the wearer changes sessions.
        if selection != terminalSelectionID || entering {
            terminalNewSessionID = terminalNewSessionID >= 60_000 ? MenuID.terminalSessionBase : terminalNewSessionID + 4
        }
        terminalSelectionID = selection
        terminalApprovals = Self.intValue(term["approvals"])
            ?? (term["approvals"] as? [[String: Any]])?.count
            ?? 0
        terminalToolCount = Self.intValue(term["toolCount"])
        terminalSupportsSessionMenu = (term["supportsSessionMenu"] as? Bool) ?? true

        let rawState = ((term["state"] as? String) ?? (term["status"] as? String) ?? "ready").lowercased()
        terminalState = rawState

        if let msgDicts = term["messages"] as? [[String: Any]] {
            terminalMessages = msgDicts.enumerated().compactMap { idx, m in
                guard let text = (m["text"] as? String) ?? (m["summary"] as? String) else { return nil }
                let id = (m["id"] as? String) ?? "m-\(idx)"
                let role = ((m["role"] as? String) ?? "assistant").lowercased()
                return (id: id, role: role, text: text)
            }
        } else if let msgStrings = term["messages"] as? [String] {
            terminalMessages = msgStrings.enumerated().map { idx, t in
                let role = t.hasPrefix(">") ? "user" : (t.hasPrefix("!") ? "status" : "assistant")
                return (id: "m-\(idx)", role: role, text: t)
            }
        } else {
            terminalMessages = []
        }

        let working = (terminalState == "running" && terminalApprovals == 0)
        if working {
            terminalLastDoneSeconds = nil
            if terminalThinkingSince == nil {
                terminalThinkingSince = Date()
                terminalSpinnerIndex = 1
            }
        } else {
            if let since = terminalThinkingSince, (terminalState == "ready" || terminalState == "settled") {
                terminalLastDoneSeconds = max(1, Int(Date().timeIntervalSince(since)))
            } else if terminalState == "cancelled" || terminalState == "failed" || terminalMessages.isEmpty {
                terminalLastDoneSeconds = nil
            }
            terminalThinkingSince = nil
            terminalSpinnerIndex = 1
        }

        renderAgentTerminal(keepPosition: (refreshing && sameSession) || resumed)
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
        stopSurfaceTickers()
        let panel = homePanels[tab]
        let rev = Self.intValue(panel?["revision"]) ?? 0
        let rows = panel?["rows"] as? [String] ?? []
        let empty = (panel?["empty"] as? String) ?? (tab == "pomodoro" ? "Timer not loaded — hold to retry." : "No headlines yet — hold to refresh.")
        let reqId = "panel-\(tab)-\(rev)"
        let title = tab.uppercased()
        activeListRequestId = reqId
        activeListItems = rows
        activeListSelection = 0
        activeReminderCardDict = nil
        activeTerminalCard = nil
        if tab == "pomodoro" {
            let listRows = rows.isEmpty ? [empty] : rows
            activeListItems = listRows
            activeListHint = "tap: choose · 2x tap: back"
            surfaceMode = .list(title: title, selectable: true, contextLabel: "panel:\(tab)", controlStartIndex: nil)
            renderCurrentListPage(title: title, selectable: true, hint: activeListHint)
            return
        }
        if rows.isEmpty {
            activeReaderTitle = title
            activeListPreview = empty
            activeReaderRawHint = "2x tap: home"
            activeReaderInset = true
            activeReaderScrolls = false
            activeReaderPages = G2FirmwareText.paginateMeasured(empty, maxWidth: 544, lineCapacity: 7)
            activeReaderPageIndex = 0
            surfaceMode = .detailCard
            renderDetailCardReader()
        } else {
            activeListHint = "tap: select · 2x tap: home"
            surfaceMode = .list(title: title, selectable: true, contextLabel: "panel:\(tab)", controlStartIndex: nil)
            renderCurrentListPage(title: title, selectable: true, hint: activeListHint)
        }
    }

    private func restoreCachedParentList(key: String) -> Bool {
        guard let snap = cachedParentLists[key] else { return false }
        stopSurfaceTickers()
        activeListItems = snap.items
        activeListSelection = 0
        activeListHint = snap.hint
        activeReminderCardDict = snap.reminderCard
        terminalPickerID = snap.terminalPickerID
        activeTerminalCard = snap.terminalCard
        activeListPreview = snap.terminalCard?.bright
        activeQuickNotesPage = snap.quickNotesPage
        activePageControls = snap.pageControls
        surfaceMode = .list(
            title: snap.title,
            selectable: snap.selectable,
            contextLabel: snap.contextLabel,
            controlStartIndex: snap.controlStartIndex
        )
        renderCurrentListPage(title: snap.title, selectable: snap.selectable, hint: snap.hint)
        return true
    }

    private static func intValue(_ any: Any?) -> Int? {
        if let v = any as? Int { return v }
        if let v = any as? UInt64 { return Int(exactly: v) }
        if let v = any as? Int64 { return Int(v) }
        if let v = any as? UInt { return Int(exactly: v) }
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

    private func renderActiveConfirmModal() {
        guard let c = activeConfirm else { return }
        var modalMenu = [
            G2MenuItemSpec(itemId: MenuID.modalConfirm, itemName: "Confirm"),
            G2MenuItemSpec(itemId: MenuID.modalCancel, itemName: "Cancel"),
        ]
        if c.canRetry {
            modalMenu.insert(G2MenuItemSpec(itemId: MenuID.modalRetry, itemName: "Retry"), at: 1)
        }
        if let draft = Self.parseMessageDraft(c.prompt) {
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
                menuItems: modalMenu
            ))
        } else if c.diagnosticKind == "messages" || c.diagnosticKind == "mail" {
            let (sl, sr) = makeSpine(label: currentUnderlayTitle())
            presenter.pushModal(GlassTemplates.joatAssistantConversation(
                spineLeft: sl,
                spineRight: sr,
                turns: [
                    ("assistant", c.diagnosticKind == "mail" ? "Send email?" : "Send message?"),
                    ("user", c.prompt),
                ],
                state: "ready",
                footerText: c.canRetry ? "tap: confirm · 2x tap: retry" : "tap: confirm · 2x tap: cancel",
                underlay: currentBasePageSpec,
                menuItems: modalMenu
            ))
        } else {
            let (sl, sr) = makeSpine(label: currentUnderlayTitle())
            let modalTitle = c.isTerminalInput ? "CHECK WHAT WAS HEARD" : "CONFIRM ACTION"
            let choices = c.isTerminalInput
                ? "TAP · send   SWIPE · say it again"
                : (c.canRetry ? "TAP · confirm   2X TAP · retry" : "TAP · confirm   SWIPE · cancel")
            presenter.pushModal(GlassTemplates.joatConfirmationPage(
                spineLeft: sl,
                spineRight: sr,
                title: modalTitle,
                question: c.prompt,
                choices: choices,
                hint: "\(c.windowSeconds) seconds · timeout cancels",
                menuItems: modalMenu
            ))
        }
    }

    private func recreateCurrentSurface() {
        session.scheduler.closedByWearer = false
        presenter.reset()
        redrawCurrentSurface()
        let micMode = requestedMicMode
        if micMode == "glasses" || micMode == "phone" || activePrompt != nil || pendingPttHold {
            let targetSource = pendingPttHold ? "glasses" : (micMode == "on_demand" ? activeMicSource : micMode)
            setMicOpen(true, source: targetSource, force: true)
        }
    }

    private func redrawCurrentSurface() {
        restoreCurrentBaseSurface()
        if activeConfirm != nil {
            renderActiveConfirmModal()
        } else if activePrompt != nil {
            if terminalInlinePrompt != nil, case .agentTerminal = surfaceMode {
                renderAgentTerminal()
            } else {
                renderPromptReplyCard()
            }
        } else if activeNotificationPopup != nil {
            renderActiveNotificationCard()
        } else if activeConversationOverlay {
            renderAssistantConversationOverlay()
        } else if activeAssistantOverlay != nil {
            renderActiveAssistantOverlay()
        }
    }

    /// Opens JOAT's page when the glasses have none. A page that is up is left alone.
    private func openPageIfMissing() {
        guard session.isReady, !session.hasActiveOtaOperation, !session.restartingControls,
              !session.scheduler.hasPageLease else { return }
        recreateCurrentSurface()
    }

    private func freshTraceId() -> String {
        "hud-\(UUID().uuidString.replacingOccurrences(of: "-", with: "").prefix(12).lowercased())"
    }

    private func restoreRestingMicState(refreshSpine: Bool = true) {
        let mode = requestedMicMode
        if mode == "phone" {
            setMicOpen(true, source: "phone", refreshSpine: refreshSpine)
        } else if mode == "glasses" {
            setMicOpen(true, source: "glasses", refreshSpine: refreshSpine)
        } else {
            setMicOpen(false, source: activeMicSource, refreshSpine: refreshSpine)
        }
    }

    private func retireActivePromptForSurfaceTransition() {
        guard activePrompt != nil || terminalInlinePrompt != nil else { return }
        pendingPromptDismissRestoreWork?.cancel()
        pendingPromptDismissRestoreWork = nil
        terminalInlinePrompt = nil
        activePrompt = nil
        activePromptPartial = ""
        promptOverlayLineCapacity = 3
        restoreRestingMicState(refreshSpine: false)
    }

    /// No microphone for an open terminal question: close it and let the brain say why.
    private func reportRefusedTerminalMic() {
        guard let prompt = activePrompt, terminalInlinePrompt != nil else { return }
        retireActivePromptForSurfaceTransition()
        emitUplink("prompt.ack", [
            "promptId": prompt.id,
            "presentationBinding": prompt.binding,
            "connectionGeneration": prompt.gen,
            "source": activeMicSource,
            "success": false,
        ])
    }

    private func cancelActivePromptFromGlass(_ prompt: ActivePromptState, restoreSurface: Bool) {
        pendingPromptDismissRestoreWork?.cancel()
        pendingPromptDismissRestoreWork = nil
        let wasInline = terminalInlinePrompt != nil
        terminalInlinePrompt = nil
        activePrompt = nil
        activePromptPartial = ""
        promptOverlayLineCapacity = 3
        restoreRestingMicState(refreshSpine: false)
        emitUplink("prompt.cancel", [
            "promptId": prompt.id,
            "connectionGeneration": prompt.gen,
        ])
        if restoreSurface {
            if wasInline, case .agentTerminal = surfaceMode {
                renderAgentTerminal()
            } else {
                restoreCurrentBaseSurface()
            }
        }
    }

    private func schedulePostConfirmFallbackRestore() {
        pendingRetryRestoreWork?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.pendingRetryRestoreWork = nil
            if self.activePrompt == nil && self.activeConfirm == nil && self.activeAssistantOverlay == nil && !self.activeConversationOverlay {
                self.restoreCurrentBaseSurface()
            }
        }
        pendingRetryRestoreWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.02, execute: work)
    }

    private func cancelRingApproval() {
        pendingRingApproval?.cancel()
        pendingRingApproval = nil
    }

    // JOAT's own rule, with no Even source: wait briefly in case a ring double tap sends click first.
    // Not verified on real glasses. Only a ring approval waits, never navigation.
    private func queueRingApproval(_ c: ActiveConfirmState) {
        let epoch = session.scheduler.pageEpoch
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.pendingRingApproval = nil
            guard self.session.isReady, self.session.scheduler.isPageActive,
                  self.session.scheduler.pageEpoch == epoch, self.presenter.modalActive,
                  !self.session.restartingControls,
                  self.activeConfirm?.challengeId == c.challengeId else { return }
            self.acceptActiveConfirm(c)
        }
        pendingRingApproval = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.45, execute: work)
    }

    private func acceptActiveConfirm(_ c: ActiveConfirmState) {
        pendingRetryRestoreWork?.cancel()
        pendingRetryRestoreWork = nil
        activeConfirm = nil
        presenter.popModal(restore: false)
        schedulePostConfirmFallbackRestore()
        emitUplink("confirm", [
            "actionId": c.actionId,
            "challengeId": c.challengeId,
            "sessionId": c.sessionId,
            "payloadDigest": c.payloadDigest,
            "previewDigest": c.previewDigest,
            "accepted": true,
        ])
    }

    private func declineActiveConfirm(_ c: ActiveConfirmState, restore: Bool = true) {
        pendingRetryRestoreWork?.cancel()
        pendingRetryRestoreWork = nil
        activeConfirm = nil
        presenter.popModal(restore: false)
        if restore { schedulePostConfirmFallbackRestore() }
        if let msgId = c.messageUIActionId {
            var ev: [String: Any] = ["containerName": "message-cancel", "selectedName": msgId]
            if let b = activeCommsBinding {
                ev["requestId"] = b.requestId
                ev["traceId"] = b.selectionId
            }
            emitUplink("input", ["event": ev])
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

    private func retryActiveConfirm(_ c: ActiveConfirmState) {
        activeConfirm = nil
        presenter.popModal(restore: false)
        var ev: [String: Any] = [
            "containerName": "message-retry",
            "selectedName": c.messageUIActionId ?? c.actionId,
        ]
        if let b = activeCommsBinding {
            ev["requestId"] = b.requestId
            ev["traceId"] = b.selectionId
        }
        schedulePostConfirmFallbackRestore()
        emitUplink("input", ["event": ev])
    }

    private func retireConversationId(_ id: String?) {
        guard let raw = id?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty else { return }
        if !retiredConversationIds.contains(raw) {
            retiredConversationIds.append(raw)
            if retiredConversationIds.count > 32 {
                retiredConversationIds.removeFirst(retiredConversationIds.count - 32)
            }
        }
    }

    private func dismissConversationOverlay(notifyBrain: Bool) {
        let cid = activeConversationId
        let rev = activeConversationRevision
        retireConversationId(cid)
        clearConversationSnapshot()
        if session.isReady && activeConfirm == nil && activePrompt == nil && activeNotificationPopup == nil && activeAssistantOverlay == nil {
            restoreCurrentBaseSurface()
        }
        if notifyBrain {
            var ev: [String: Any] = [
                "containerName": "assistant-conversation",
                "selectedName": "exit",
            ]
            if let cid, !cid.isEmpty {
                ev["conversationId"] = cid
                ev["conversationRevision"] = rev
            }
            emitUplink("input", ["event": ev])
        }
    }

    // Keep a transient failure responsive, then space out full hybrid retries.
    // In particular, an ACK before a failed image does not reset this budget.
    static func recoveryDelay(after failures: Int, reason: String?) -> TimeInterval {
        let delays: [TimeInterval] = [0.25, 0.9, 3.24, 10, 20, 45]
        let base = delays[min(max(1, failures), delays.count) - 1]
        switch reason {
        case "busy", "timedOut", "transportRejected", "transportFailed": return max(0.85, base)
        default: return base
        }
    }

    private func scheduleFailedPageRecovery(failureReason: String? = nil) {
        failedPageRecoveryWork?.cancel()
        consecutiveFailedRecoveries += 1
        let delay = Self.recoveryDelay(after: consecutiveFailedRecoveries, reason: failureReason)
        Log.recordMetric("g2 display recovery scheduled reason=\(failureReason ?? "closed") attempt=\(consecutiveFailedRecoveries) delayMs=\(Int(delay * 1000))")
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.failedPageRecoveryWork = nil
            if self.session.isReady && !self.session.scheduler.closedByWearer && !self.session.scheduler.hasPageLease &&
                !self.session.hasActiveOtaOperation && !self.session.restartingControls {
                Log.recordMetric("g2 display recovery starting")
                self.recreateCurrentSurface()
            }
        }
        failedPageRecoveryWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
    }

    /// Even: "A `failure` of `busy` means the SDK did not accept the request. The page that was already
    /// open stays open." No page event follows, so without this the old screen stays up and every press
    /// on it is dropped.
    private func redrawAfterRefusedPage(inARow: Int, error: EnterpriseCommandError) {
        refusedPageRedrawWork?.cancel()
        refusedPageRedrawWork = nil
        guard !session.scheduler.closedByWearer else { return }
        let delay = Self.recoveryDelay(after: inARow, reason: error.rawValue)
        Log.recordMetric("g2 page refused error=\(error.rawValue) inARow=\(inARow) redrawMs=\(Int(delay * 1000))")
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.refusedPageRedrawWork = nil
            // A page the SDK ended has its own recovery, and a newer page needs no help.
            guard self.session.isReady, !self.session.scheduler.closedByWearer,
                  self.session.scheduler.newestPageWasRefused, self.failedPageRecoveryWork == nil,
                  !self.session.hasActiveOtaOperation, !self.session.restartingControls else { return }
            if self.session.scheduler.hasPageLease {
                self.redrawCurrentSurface()
            } else {
                self.recreateCurrentSurface()
            }
        }
        refusedPageRedrawWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
    }

    private var wantsGlassesMicOpen: Bool {
        let mode = requestedMicMode
        if mode == "phone" && !pendingPttHold {
            return false
        }
        if mode == "glasses" {
            return true
        }
        return activePrompt != nil || pendingPttHold
    }

    private func ensureGlassesMicSyncedIfNeeded() {
        guard session.isReady,
              session.scheduler.isPageActive,
              wantsGlassesMicOpen,
              !session.scheduler.audioEnabled,
              !session.scheduler.hasPendingAudioEnable,
              !session.scheduler.inFlight else {
            return
        }
        activeMicSource = "glasses"
        session.scheduler.enqueueAudioControl(enabled: true, force: true)
    }

    private func cancelControlHold(finishNote: Bool = false) {
        let cancelNote = pendingQuickNotesHold
        let cancelSpeech = pendingPttHold
        pendingLongPressStartedAt = nil
        pendingQuickNotesHold = false
        pendingPttHold = false
        if cancelNote {
            emitUplink("input", ["event": [
                "containerName": "capability-lifecycle",
                "selectedName": finishNote ? "quicknotes-hold-end" : "quicknotes-hold-cancel",
                "requestId": activeListRequestId ?? "",
            ]])
        }
        if cancelSpeech {
            if session.isReady && session.scheduler.isPageActive {
                setMicOpen(false, source: activeMicSource, force: true, refreshSpine: false)
            }
            emitUplink("input", ["event": [
                "containerName": "assistant-conversation", "selectedName": "ptt_cancel",
            ]])
        }
    }

    private func handleHubEvent(_ event: EnterpriseHubEvent) {
        switch event.signal {
        case .motion, .microphone, .timeout, .logOnly, .foreground(entered: true): break
        default: if event.pageState != .heartbeat { cancelRingApproval() }
        }
        // Only reset recovery backoff after a confirmed 5s heartbeat proves the page is
        // genuinely stable — `active` fires on `createPage` ACK before images
        // upload, so resetting there would turn `createPage -> image fail` into a 250ms loop.
        if event.pageState?.isEnded == true {
            continuationWork?.cancel()
            continuationWork = nil
            conversationTick?.cancel()
            conversationTick = nil
        }
        if event.pageState == .heartbeat {
            // The SDK can renew a lease between image fragments.
            if !session.scheduler.hasPendingImages { consecutiveFailedRecoveries = 0 }
            if session.restartingControls { return }
            ensureGlassesMicSyncedIfNeeded()
        } else if event.pageState == .active {
            hubPageInBackground = false
            scheduleThinkingTick()
            ensureGlassesMicSyncedIfNeeded()
        } else if event.pageState == .closed {
            let wasIntentionalClose = session.scheduler.consumeIntentionalCloseFlag()
            refusedPageRedrawWork?.cancel()
            refusedPageRedrawWork = nil
            failedPageRecoveryWork?.cancel()
            failedPageRecoveryWork = nil
            presenter.reset()
            cancelControlHold()
            if micIsCurrentlyOpen && activeMicSource == "glasses" {
                micIsCurrentlyOpen = false
                emitUplink("device", [
                    "deviceRole": "glasses",
                    "connect": isConnected ? "connected" : "disconnected",
                    "micSource": activeMicSource,
                    "micOpen": false,
                ])
            }
            // A scoped normal exit retires our page. It says nothing about
            // wearing, folding, charging or the power state of the display.
            if event.endedAbnormally {
                scheduleFailedPageRecovery(failureReason: event.failure)
            } else if !wasIntentionalClose {
                session.scheduler.closedByWearer = true
                Log.recordMetric("g2 JOAT page exited normally source=\(event.source.rawValue)")
            }
            return
        } else if event.pageState == .failed {
            let _ = session.scheduler.consumeIntentionalCloseFlag()
            presenter.reset()
            cancelControlHold()
            if micIsCurrentlyOpen && activeMicSource == "glasses" {
                micIsCurrentlyOpen = false
                emitUplink("device", [
                    "deviceRole": "glasses",
                    "connect": isConnected ? "connected" : "disconnected",
                    "micSource": activeMicSource,
                    "micOpen": false,
                ])
            }
            scheduleFailedPageRecovery(failureReason: event.failure)
        }
        guard let signal = event.signal else { return }

        // The model advances before rasterization and the firmware page ACK.
        // Never apply input from the departing page to its replacement. An
        // image upload alone does not change ownership of the controls.
        let preparingList: Bool
        if case .list = surfaceMode, activeConfirm == nil, activePrompt == nil, activeNotificationPopup == nil,
           !activeConversationOverlay, activeAssistantOverlay == nil {
            preparingList = awaitingListRender
        } else {
            preparingList = false
        }
        let changingPage = preparingList || session.scheduler.pageTransitionPending

        let press: EnterpriseHubEvent.Press
        switch signal {
        case .press(let value):
            // A foreground exit cancels the hold. A late callback from that
            // page must not start another recording or select a hidden action.
            guard !hubPageInBackground else { return }
            if value == .longPressRelease && pendingLongPressStartedAt == nil { return }
            if changingPage {
                Log.recordMetric("g2 input ignored reason=pageTransition event=\(value.rawValue) source=\(event.source.rawValue)")
                cancelControlHold()
                return
            }
            press = value
        case .foreground(let entered):
            // Even: "The page comes to the front or leaves it." The page itself stays. Ending a held
            // press when it leaves is JOAT's own choice, so the microphone cannot stay open.
            hubPageInBackground = !entered
            if entered { restoreEmptyInboxIfVisible() }
            scheduleThinkingTick()
            if !entered { cancelControlHold() }
            return
        case .menuOpened(let requestedWidget):
            cancelControlHold()
            if !session.isReady || session.hasActiveOtaOperation || (requestedWidget != nil && requestedWidget! <= 0) {
                session.scheduler.enqueueMenuStartupFailed(
                    errorCode: 1,
                    errorString: !session.isReady ? "JOAT Brain not ready" : "Invalid widgetId"
                )
                return
            }
            // It can also arrive for the page already on the glasses, which then stays as it is.
            openPageIfMissing()
            return
        case .menuItem(let itemId):
            if itemId >= MenuID.terminalSessionBase {
                guard case .agentTerminal = surfaceMode, terminalSupportsSessionMenu,
                      (terminalNewSessionID..<(terminalNewSessionID + 4)).contains(itemId),
                      presenter.activeSpec?.menuItems.contains(where: { $0.itemId == itemId }) == true else { return }
            }
            cancelControlHold()
            guard !changingPage else { return }
            if itemId != MenuID.modalConfirm && itemId != MenuID.modalRetry && itemId != MenuID.modalCancel,
               let prompt = activePrompt {
                cancelActivePromptFromGlass(prompt, restoreSurface: false)
            }
            handleMenuItemClick(itemId)
            return
        case .menuSubitem(let parent, let item):
            cancelControlHold()
            session.respondToMenuSubitemSwitch(parentItemId: parent, subItemId: item, status: 0)
            guard !changingPage else { return }
            handleMenuSubitemSwitch(parentId: parent, subId: item)
            return
        case .timeout:
            // Stop decorative updates only. Keep the page, audio and controls.
            timeoutPageVisible = event.event == "timeoutPageEnter"
            if !timeoutPageVisible { restoreEmptyInboxIfVisible() }
            scheduleThinkingTick()
            // An idle timeout is not a request to reopen a closed JOAT page.
            // Only menuStartup or an explicit phone action can undo a normal exit.
            if event.event == "timeoutPageExit", !session.scheduler.closedByWearer { openPageIfMissing() }
            return
        case .motion, .microphone, .logOnly:
            return
        }

        // Foreground modal confirmation / retry (`EventRouter.ts:412-432`)
        if let confirm = activeConfirm {
            if press == .click {
                if event.source == .ring {
                    queueRingApproval(confirm)
                } else {
                    acceptActiveConfirm(confirm)
                }
                return
            } else if press == .doubleClick {
                if confirm.canRetry {
                    retryActiveConfirm(confirm)
                } else {
                    declineActiveConfirm(confirm)
                }
                return
            } else if !confirm.canRetry && (press == .scrollUp || press == .scrollDown) {
                declineActiveConfirm(confirm)
                return
            }
            return
        }

        // Floating Notification Card (`NotificationCard.ts` + `HudPresenter.ts:2366-2411`)
        if activeNotificationPopup != nil {
            if press == .click {
                tapNotificationCard()
                return
            } else if press == .doubleClick {
                dismissNotificationPopupIfActive(restoreUnderlying: true)
                return
            } else if press == .scrollUp || press == .scrollDown {
                stepNotificationCard(by: press == .scrollDown ? 1 : -1)
                return
            }
        }

        // Stage 1 Prompt / Reply Draft / Inline Terminal Prompt (`EventRouter.ts:626-643` + `PromptedInputController.ts:263-316`).
        // Auto-retires expired or already-committed orphaned prompts so a leaked Stage 1 state can NEVER swallow R1 Ring or temple taps.
        if let curPrompt = activePrompt, Date() >= curPrompt.expiresAt {
            retireActivePromptForSurfaceTransition()
            restoreCurrentBaseSurface()
        }
        if var prompt = activePrompt {
            if press == .click {
                let now = Date()
                if let prevClick = prompt.commitClickedAt, now.timeIntervalSince(prevClick) >= 2.2 {
                    // Already tapped commit >2.2s ago (past the 1.5s empty-tap latch) with no new partial or confirm:
                    // retire the orphaned prompt and restore the active surface so taps never stay stuck.
                    emitUplink("input", [
                        "event": [
                            "containerName": "prompt-commit",
                            "selectedName": prompt.id,
                            "eventType": "click",
                            "promptId": prompt.id,
                            "text": activePromptPartial,
                        ]
                    ])
                    retireActivePromptForSurfaceTransition()
                    restoreCurrentBaseSurface()
                    return
                }
                prompt.commitClickedAt = now
                activePrompt = prompt
                if var tip = terminalInlinePrompt {
                    tip.transcribing = true
                    terminalInlinePrompt = tip
                    renderAgentTerminal()
                }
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
            } else if press == .doubleClick {
                cancelActivePromptFromGlass(prompt, restoreSurface: true)
                return
            } else if press == .scrollUp || press == .scrollDown || press == .longPress || press == .longPressRelease {
                return
            }
        }

        // Escape hatch if an inline terminal prompt is waiting on transcription (`activePrompt == nil`)
        // and the wearer double-taps to cancel it without leaving the Agent Terminal screen.
        if terminalInlinePrompt != nil, activePrompt == nil, press == .doubleClick {
            terminalInlinePrompt = nil
            activePromptPartial = ""
            restoreRestingMicState(refreshSpine: false)
            if case .agentTerminal = surfaceMode {
                renderAgentTerminal()
            }
            return
        }

        // Assistant Overlay text page (`HudPresenter.ts:2051-2069`)
        if var overlay = activeAssistantOverlay {
            if press == .click || press == .doubleClick {
                overlaySettleWork?.cancel()
                overlaySettleWork = nil
                activeAssistantOverlay = nil
                restoreCurrentBaseSurface()
                return
            } else if press == .scrollDown {
                if overlay.pageIndex + 1 < overlay.pages.count {
                    overlay.pageIndex += 1
                    activeAssistantOverlay = overlay
                    renderActiveAssistantOverlay()
                }
                return
            } else if press == .scrollUp {
                if overlay.pageIndex > 0 {
                    overlay.pageIndex -= 1
                    activeAssistantOverlay = overlay
                    renderActiveAssistantOverlay()
                }
                return
            }
        }

        // Floating JOAT Assistant Conversation Card overlay (`AssistantConversationSurface.ts` + `EventRouter.ts:966-983`)
        if activeConversationOverlay {
            if press == .scrollUp {
                let maxScroll = conversationMaxScroll()
                guard conversationScrollFromTail < maxScroll else { return }
                conversationScrollFromTail += 1
                renderAssistantConversationOverlay()
                return
            } else if press == .scrollDown {
                guard conversationScrollFromTail > 0 else { return }
                conversationScrollFromTail -= 1
                renderAssistantConversationOverlay()
                return
            } else if press == .click {
                if conversationContinuePrompt && conversationScrollFromTail == 0 {
                    guard canOfferContinuation else { return }
                    conversationContinuePrompt = false
                    continuationDeadline = nil
                    var evPayload: [String: Any] = [
                        "containerName": "assistant-conversation",
                        "selectedName": "continue",
                    ]
                    if let cid = activeConversationId, !cid.isEmpty {
                        evPayload["conversationId"] = cid
                        evPayload["conversationRevision"] = activeConversationRevision
                    }
                    emitUplink("input", ["event": evPayload])
                    renderAssistantConversationOverlay()
                } else {
                    dismissConversationOverlay(notifyBrain: true)
                }
                return
            } else if press == .doubleClick {
                dismissConversationOverlay(notifyBrain: true)
                return
            }
        }

        if case .home = surfaceMode, homeNotificationCards.isEmpty,
           press != .longPress, press != .longPressRelease {
            acknowledgeEmptyInboxInput(press, from: event.source)
            return
        }

        switch press {
        case .longPress:
            guard !pendingPttHold, !pendingQuickNotesHold else { return }
            // A poll can replace the job behind an overlay. Stop belongs only to the visible working deck.
            if case .agentTerminal = surfaceMode, terminalState == "running" {
                guard !activeConversationOverlay, activeAssistantOverlay == nil,
                      activeNotificationPopup == nil, terminalInlinePrompt == nil, terminalApprovals == 0,
                      presenter.activeSpec?.textContainers.contains(where: { $0.name == "terminal-roster" }) == true
                else { return }
            }
            pendingLongPressStartedAt = Date()
            let onNewsRefreshTarget: Bool = {
                if case .list(let title, _, _, _) = surfaceMode, title.trimmingCharacters(in: .whitespacesAndNewlines).uppercased() == "NEWS" { return true }
                if case .detailCard = surfaceMode, activeReaderTitle.trimmingCharacters(in: .whitespacesAndNewlines).uppercased() == "NEWS" { return true }
                return false
            }()
            if lastQuickNotesMode {
                pendingQuickNotesHold = true
                emitUplink("input", ["event": [
                    "containerName": "capability-lifecycle",
                    "selectedName": "quicknotes-hold-start",
                    "requestId": activeListRequestId ?? "",
                ]])
            } else if case .agentTerminal = surfaceMode, terminalState == "running" {
                emitUplink("terminal.action", ["action": "cancel_terminal", "laneKey": terminalLaneKey, "openingSelectionId": terminalSelectionID])
            } else if onNewsRefreshTarget {
                let rev = Self.intValue(homePanels["news"]?["revision"]) ?? 0
                emitUplink("input", ["event": [
                    "containerName": "caprefresh",
                    "selectedName": "NEWS",
                    "requestId": "panel-news-\(rev)",
                ]])
            } else if JOATSettings.currentMicModeRaw() == "on_demand" {
                pendingPttHold = true
                setMicOpen(true, source: "glasses")
                emitUplink("input", ["event": ["containerName": "assistant-conversation", "selectedName": "ptt_start", "eventType": "longPress"]])
            }
        case .longPressRelease:
            pendingLongPressStartedAt = nil
            if pendingQuickNotesHold {
                pendingQuickNotesHold = false
                emitUplink("input", ["event": [
                    "containerName": "capability-lifecycle",
                    "selectedName": "quicknotes-hold-end",
                    "requestId": activeListRequestId ?? "",
                ]])
            } else if pendingPttHold {
                // Finish the hold that actually began, even if a terminal poll
                // has since changed the action for a new press to Stop.
                pendingPttHold = false
                emitUplink("input", ["event": ["containerName": "assistant-conversation", "selectedName": "ptt_end", "eventType": "longPressRelease"]])
            }
        case .scrollUp:
            if case .home = surfaceMode {
                moveNotificationMark(by: -1)
            } else if case .list = surfaceMode, !activeListItems.isEmpty {
                if let explicit = event.selectedRow {
                    activeListSelection = max(0, min(activeListItems.count - 1, explicit))
                } else {
                    activeListSelection = max(0, activeListSelection - 1)
                }
            } else if case .detailCard = surfaceMode {
                if activeReaderPageIndex > 0 {
                    activeReaderPageIndex -= 1
                    renderDetailCardReader()
                }
            } else if case .liveVoiceAndNotes = surfaceMode, lastQuickNotesMode {
                if activeReaderPageIndex > 0 {
                    activeReaderPageIndex -= 1
                    lastVoiceText = activeReaderPages[safe: activeReaderPageIndex] ?? lastVoiceText
                    lastVoiceHint = Self.liveNoteHint(pageCount: activeReaderPages.count, rawHint: activeReaderRawHint)
                    renderLiveVoiceAndNotes()
                }
            } else if case .navigation = surfaceMode {
                guard navInteraction != "none" else { return }
                if navViewKind == "repair" || navViewKind == "mode" {
                    let next = max(0, navSelectedIndex - 1)
                    if next != navSelectedIndex {
                        navSelectedIndex = next
                        renderNavigation()
                    }
                } else if navViewKind == "destination" {
                    emitNavigationAction("retry_destination")
                } else if navViewKind == "preview" {
                    emitNavigationAction("change_mode")
                } else if navViewKind == "error" {
                    emitNavigationAction("cancel")
                }
            } else if case .agentTerminal = surfaceMode {
                if terminalApprovals > 0 {
                    decideDisplayedApproval("deny_terminal")
                } else {
                    terminalScrollFromTail += 1
                    renderAgentTerminal()
                }
            }
        case .scrollDown:
            if case .home = surfaceMode {
                moveNotificationMark(by: 1)
            } else if case .list = surfaceMode, !activeListItems.isEmpty {
                if let explicit = event.selectedRow {
                    activeListSelection = max(0, min(activeListItems.count - 1, explicit))
                } else {
                    activeListSelection = min(activeListItems.count - 1, activeListSelection + 1)
                }
            } else if case .detailCard = surfaceMode {
                if activeReaderPageIndex + 1 < activeReaderPages.count {
                    activeReaderPageIndex += 1
                    renderDetailCardReader()
                }
            } else if case .liveVoiceAndNotes = surfaceMode, lastQuickNotesMode {
                if activeReaderPageIndex + 1 < activeReaderPages.count {
                    activeReaderPageIndex += 1
                    lastVoiceText = activeReaderPages[safe: activeReaderPageIndex] ?? lastVoiceText
                    lastVoiceHint = Self.liveNoteHint(pageCount: activeReaderPages.count, rawHint: activeReaderRawHint)
                    renderLiveVoiceAndNotes()
                }
            } else if case .navigation = surfaceMode {
                guard navInteraction != "none" else { return }
                if navViewKind == "repair" || navViewKind == "mode" {
                    let next = min(max(0, navOptions.count - 1), navSelectedIndex + 1)
                    if next != navSelectedIndex {
                        navSelectedIndex = next
                        renderNavigation()
                    }
                } else if navViewKind == "destination" {
                    emitNavigationAction("retry_destination")
                } else if navViewKind == "preview" {
                    emitNavigationAction("change_destination")
                } else if navViewKind == "error" {
                    emitNavigationAction("cancel")
                }
            } else if case .agentTerminal = surfaceMode {
                if terminalApprovals > 0 {
                    decideDisplayedApproval("deny_terminal")
                } else if terminalScrollFromTail > 0 {
                    terminalScrollFromTail -= 1
                    renderAgentTerminal()
                }
            }
        case .click:
            if case .home = surfaceMode {
                browseNotifications()
            } else if case .list(let title, let selectable, _, _) = surfaceMode {
                guard selectable, !activeListItems.isEmpty else { return }
                // Even puts a row only on list input, so a press labelled with a part has none and uses
                // the remembered row. How a ring tap on a list arrives is not verified yet.
                // A stale row must never run a different action on the newly visible list.
                let idx = event.selectedRow ?? activeListSelection
                guard activeListItems.indices.contains(idx) else { return }
                activeListSelection = idx
                if !customDetailActions.isEmpty, let action = customDetailActions[safe: idx] {
                    onExecuteContainerAction?(action)
                } else {
                    let selected = capdataSelectedName(for: title)
                    if selected.uppercased() == "QUICKNOTES",
                       let pc = activePageControls,
                       (pc.newerIndex == idx || pc.olderIndex == idx) {
                        let evType = (pc.newerIndex == idx) ? 1 : 2
                        emitUplink("input", [
                            "event": [
                                "containerName": "cappage",
                                "selectedName": "QUICKNOTES · LIST",
                                "eventType": evType,
                                "selectedIndex": activeQuickNotesPage?.index ?? 0,
                                "requestId": activeListRequestId ?? "",
                            ]
                        ])
                        return
                    }
                    let traceId = freshTraceId()
                    let reqId = activeListRequestId ?? ""
                    let upperSel = selected.uppercased()
                    if upperSel == "MESSAGES" || upperSel == "MAIL" {
                        activeCommsBinding = (capability: upperSel, requestId: reqId, selectionId: traceId)
                    }
                    var evPayload: [String: Any] = [
                        "containerName": "capdata",
                        "selectedName": selected,
                        "selectedIndex": idx,
                        "requestId": reqId,
                        "traceId": traceId,
                    ]
                    // Exact `CapabilityMenu.ts:1482-1483`: ONLY attach `quickNotesPageIndex` on
                    // the paginated QuickNotes archive list (`quickNotesPage != nil`), NEVER on
                    // `QUICKNOTES · PREP NOTE`, `FINISH`, `DISCARD?`, `AI CUES`, or `REMINDERS`.
                    if upperSel.hasPrefix("AGENT TERMINAL"), let row = activeListItems[safe: idx] {
                        evPayload["terminalPickerID"] = terminalPickerID
                        evPayload["selectedRow"] = row
                    }
                    if upperSel == "QUICKNOTES", let qnPage = activeQuickNotesPage {
                        evPayload["quickNotesPageIndex"] = qnPage.index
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
                    guard activeReaderSelectable else { return }
                    emitUplink("input", [
                        "event": [
                            "containerName": "capmessage",
                            "selectedName": capdataSelectedName(for: activeReaderTitle),
                            "selectedIndex": 0,
                            "requestId": activeListRequestId ?? "",
                            "traceId": freshTraceId(),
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
                guard navInteraction != "none" else { return }
                switch navViewKind {
                case "destination":
                    emitNavigationAction("confirm_destination")
                case "repair":
                    if let cid = navChoiceIds[safe: navSelectedIndex] {
                        emitNavigationAction("select_destination", choiceId: cid)
                    }
                case "mode":
                    if let cid = navChoiceIds[safe: navSelectedIndex] {
                        emitNavigationAction("select_mode", choiceId: cid)
                    }
                case "preview":
                    emitNavigationAction("start")
                case "arrived":
                    emitNavigationAction("finish")
                case "error":
                    emitNavigationAction("retry")
                default:
                    break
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
            } else if case .agentTerminal = surfaceMode {
                if terminalApprovals > 0 {
                    decideDisplayedApproval("approve_terminal")
                } else if terminalState == "blocked" || terminalState == "unavailable" || terminalState == "approval_required" {
                    emitUplink("terminal.action", ["action": "retry_terminal", "laneKey": terminalLaneKey, "openingSelectionId": terminalSelectionID])
                } else if terminalState != "running" {
                    emitUplink("terminal.action", ["action": "begin_terminal_input", "laneKey": terminalLaneKey, "openingSelectionId": terminalSelectionID])
                }
            }
        case .doubleClick:
            switch surfaceMode {
            case .home:
                if markedNotification != 0 {
                    markNotification(0)
                    renderHome(force: false)
                }
            case .navigation:
                emitNavigationAction("cancel")
                surfaceMode = .home
                renderHome(force: true)
            case .list(let title, _, _, _):
                stopSurfaceTickers()
                let upper = title.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
                if upper.hasPrefix("QUICKNOTES · ") && upper != "QUICKNOTES · LIST" {
                    emitUplink("input", [
                        "event": [
                            "containerName": "capability-lifecycle",
                            "selectedName": "quicknotes-back",
                            "requestId": activeListRequestId ?? "",
                        ]
                    ])
                } else if upper == "REMINDERS · ACTIONS" || upper == "REMINDERS · DELETE?" || upper == "REMINDERS · DUE" || upper == "REMINDERS · DETAIL" {
                    emitUplink("input", [
                        "event": [
                            "containerName": "capability-lifecycle",
                            "selectedName": "planning-back",
                            "requestId": activeListRequestId ?? "",
                        ]
                    ])
                } else if upper.hasPrefix("AGENT TERMINAL · "),
                          upper != "AGENT TERMINAL · CHECK",
                          upper != "AGENT TERMINAL · RETRY" {
                    emitUplink("input", [
                        "event": [
                            "containerName": "capability-lifecycle",
                            "selectedName": "terminal-agents",
                            "requestId": activeListRequestId ?? "",
                        ]
                    ])
                    if !restoreCachedParentList(key: "AGENT TERMINAL") {
                        openCapabilityFromGlass("Agent Terminal")
                    }
                } else if upper.hasPrefix("MESSAGES · ") {
                    var evPayload: [String: Any] = [
                        "containerName": "capability-lifecycle",
                        "selectedName": "messages-list",
                        "requestId": activeListRequestId ?? "",
                    ]
                    if let b = activeCommsBinding, b.capability == "MESSAGES" {
                        evPayload["traceId"] = b.selectionId
                    }
                    emitUplink("input", ["event": evPayload])
                    if !restoreCachedParentList(key: "MESSAGES") {
                        openCapabilityFromGlass("Messages", requestId: activeListRequestId)
                    }
                } else if upper.hasPrefix("MAIL · ") {
                    var evPayload: [String: Any] = [
                        "containerName": "capability-lifecycle",
                        "selectedName": "mail-list",
                        "requestId": activeListRequestId ?? "",
                    ]
                    if let b = activeCommsBinding, b.capability == "MAIL" {
                        evPayload["traceId"] = b.selectionId
                    }
                    emitUplink("input", ["event": evPayload])
                    if !restoreCachedParentList(key: "MAIL") {
                        openCapabilityFromGlass("Mail", requestId: activeListRequestId)
                    }
                } else {
                    let lifecycleName: String
                    if upper == "AGENT TERMINAL" {
                        lifecycleName = "terminal-home"
                    } else if upper == "MESSAGES" {
                        lifecycleName = "messages-home"
                    } else if upper == "MAIL" {
                        lifecycleName = "mail-home"
                    } else {
                        lifecycleName = "surface-home"
                    }
                    var evPayload: [String: Any] = [
                        "containerName": "capability-lifecycle",
                        "selectedName": lifecycleName,
                        "requestId": activeListRequestId ?? "",
                    ]
                    if (upper == "MESSAGES" || upper == "MAIL"),
                       let b = activeCommsBinding, b.capability == upper {
                        evPayload["traceId"] = b.selectionId
                        activeCommsBinding = nil
                    }
                    let epochBefore = session.scheduler.pageEpoch
                    surfaceMode = .home
                    emitUplink("input", ["event": evPayload])
                    if case .home = surfaceMode, session.scheduler.pageEpoch == epochBefore, homeCoalesceWork == nil {
                        renderHome(force: true)
                    }
                }
            case .detailCard:
                let upper = activeReaderTitle.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
                if upper == "QUICKNOTES · NOTE" || (upper == "QUICKNOTES · DETAIL" && !activeReaderSelectable) {
                    emitUplink("input", [
                        "event": [
                            "containerName": "capability-lifecycle",
                            "selectedName": "quicknotes-list",
                            "requestId": activeListRequestId ?? "",
                        ]
                    ])
                    if !restoreCachedParentList(key: "QUICKNOTES") {
                        openCapabilityFromGlass("QuickNotes", requestId: activeListRequestId)
                    }
                } else if upper == "QUICKNOTES · DETAIL" {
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
                } else if upper == "REMINDERS · DETAIL" || upper == "REMINDERS · DUE" || upper == "REMINDERS · STATUS" {
                    emitUplink("input", [
                        "event": [
                            "containerName": "capability-lifecycle",
                            "selectedName": "planning-back",
                            "requestId": activeListRequestId ?? "",
                        ]
                    ])
                } else if upper == "NEWS · ARTICLE" {
                    presentHomePanelList(tab: "news")
                } else if upper.hasPrefix("MESSAGES") {
                    var evPayload: [String: Any] = [
                        "containerName": "capability-lifecycle",
                        "selectedName": "messages-list",
                        "requestId": activeListRequestId ?? "",
                    ]
                    if let b = activeCommsBinding, b.capability == "MESSAGES" {
                        evPayload["traceId"] = b.selectionId
                    }
                    emitUplink("input", ["event": evPayload])
                    if !restoreCachedParentList(key: "MESSAGES") {
                        openCapabilityFromGlass("Messages", requestId: activeListRequestId)
                    }
                } else if upper.hasPrefix("MAIL") {
                    var evPayload: [String: Any] = [
                        "containerName": "capability-lifecycle",
                        "selectedName": "mail-list",
                        "requestId": activeListRequestId ?? "",
                    ]
                    if let b = activeCommsBinding, b.capability == "MAIL" {
                        evPayload["traceId"] = b.selectionId
                    }
                    emitUplink("input", ["event": evPayload])
                    if !restoreCachedParentList(key: "MAIL") {
                        openCapabilityFromGlass("Mail", requestId: activeListRequestId)
                    }
                } else {
                    let epochBefore = session.scheduler.pageEpoch
                    surfaceMode = .home
                    emitUplink("input", [
                        "event": [
                            "containerName": "capability-lifecycle",
                            "selectedName": "surface-home",
                            "requestId": activeListRequestId ?? "",
                        ]
                    ])
                    if case .home = surfaceMode, session.scheduler.pageEpoch == epochBefore, homeCoalesceWork == nil {
                        renderHome(force: true)
                    }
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
                stopSurfaceTickers()
                terminalInlinePrompt = nil
                emitUplink("input", [
                    "event": [
                        "containerName": "capability-lifecycle",
                        "selectedName": terminalReturnsToHomeList ? "terminal-agents" : "terminal-sessions",
                        "requestId": activeListRequestId ?? "",
                    ]
                ])
                if terminalReturnsToHomeList || !restoreCachedParentList(key: "AGENT TERMINAL · SESSION") {
                    if !restoreCachedParentList(key: "AGENT TERMINAL") {
                        surfaceMode = .home
                        renderHome(force: true)
                    }
                }
            case .prompt:
                surfaceMode = .home
                renderHome(force: true)
            }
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
            presentHomePanelList(tab: "pomodoro")
        case MenuID.homeNews:
            presentHomePanelList(tab: "news")
        case MenuID.tkPomodoro:
            emitUplink("input", ["event": ["containerName": "capability-lifecycle", "selectedName": "timekeeping-mode-pomodoro", "requestId": activeListRequestId ?? ""]])
        case MenuID.tkTimer:
            emitUplink("input", ["event": ["containerName": "capability-lifecycle", "selectedName": "timekeeping-mode-timer", "requestId": activeListRequestId ?? ""]])
        case MenuID.tkStopwatch:
            emitUplink("input", ["event": ["containerName": "capability-lifecycle", "selectedName": "timekeeping-mode-stopwatch", "requestId": activeListRequestId ?? ""]])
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
        case terminalNewSessionID + 1: requestTerminalSwitch("claude")
        case terminalNewSessionID + 2: requestTerminalSwitch("codex")
        case terminalNewSessionID + 3: requestTerminalSwitch("antigravity")
        case terminalNewSessionID:
            guard case .agentTerminal = surfaceMode, terminalSupportsSessionMenu, !terminalSelectionID.isEmpty else { return }
            emitUplink("input", [
                "event": [
                    "containerName": "capability-lifecycle",
                    "selectedName": "terminal-new-session",
                    "laneKey": terminalLaneKey,
                    "openingSelectionId": terminalSelectionID,
                    "requestId": activeListRequestId ?? "",
                ]
            ])
        case MenuID.termVoicePrompt:
            emitUplink("terminal.action", ["action": "begin_terminal_input", "laneKey": terminalLaneKey, "openingSelectionId": terminalSelectionID])
        case MenuID.termBack:
            stopSurfaceTickers()
            terminalInlinePrompt = nil
            emitUplink("input", [
                "event": [
                    "containerName": "capability-lifecycle",
                    "selectedName": "terminal-home",
                    "requestId": activeListRequestId ?? "",
                ]
            ])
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
            activeReaderCuesEnabled = nextOn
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
            switch subId {
            case MenuID.termAgentClaude: requestTerminalSwitch("claude")
            case MenuID.termAgentCodex: requestTerminalSwitch("codex")
            case MenuID.termAgentAntigravity: requestTerminalSwitch("antigravity")
            default: break
            }
        }
    }

    private func requestTerminalSwitch(_ lane: String) {
        guard case .agentTerminal = surfaceMode, terminalSupportsSessionMenu, !terminalSelectionID.isEmpty else { return }
        emitUplink("input", [
            "event": [
                "containerName": "capability-lifecycle",
                "selectedName": "terminal-switch-\(lane)",
                "laneKey": terminalLaneKey,
                "openingSelectionId": terminalSelectionID,
                "requestId": activeListRequestId ?? "",
            ]
        ])
    }

    private func handleBusinessEvent(_ event: EnterpriseBusinessFrameEvent) {
        // `onBusinessEvent` fires for routine `0xE0` EvenHub notifications too
        // (`enterprise-ios-sdk.md:498-502`). Record only non-EvenHub (`0x04`/`0x80`)
        // frames in diagnostics so gestures never churn `BleDiagnostics`.
        guard event.serviceRaw != 0xE0 else { return }
        BleDiagnostics.shared.recordEnterpriseBusinessFrame(serviceRaw: event.serviceRaw, bytes: event.payload.count, side: event.side)
    }

    // MARK: - Audio Capture (Zero-Hop G2 PCM + Phone Room Mic Fallback)

    private func setMicOpen(_ open: Bool, source: String, force: Bool = false, refreshSpine: Bool = true) {
        let resolvedSource = source == "phone" ? "phone" : "glasses"
        let sourceChanged = (activeMicSource != resolvedSource)
        activeMicSource = resolvedSource

        if open && resolvedSource == "phone" {
            glassesMicRequested = false
            // KeepAlive yields its engine before capture starts. Only an installed,
            // running phone engine can publish an open microphone.
            let changed = sourceChanged || (!phoneMicWanted && micIsCurrentlyOpen)
            if sourceChanged || !phoneMicWanted { micIsCurrentlyOpen = false }
            if refreshSpine && changed && session.isReady {
                refreshVisibleSurfaceForSpineTick()
            }
            emitUplink("device", [
                "deviceRole": "glasses",
                "connect": isConnected ? "connected" : "disconnected",
                "micSource": activeMicSource,
                "micOpen": micIsCurrentlyOpen,
            ])
            session.scheduler.enqueueAudioControl(enabled: false, force: force)
            startPhoneMic()
            return
        }

        stopPhoneMic()
        if !open {
            // `EvenDevicesSDK` revokes PCM delivery immediately on disable (`G2EvenHubSession.swift:318`).
            let iconBefore = micIconOpen
            glassesMicRequested = false
            let changed = (micIsCurrentlyOpen != false) || sourceChanged || iconBefore
            micIsCurrentlyOpen = false
            if refreshSpine && changed && session.isReady {
                refreshVisibleSurfaceForSpineTick()
            }
            emitUplink("device", [
                "deviceRole": "glasses",
                "connect": isConnected ? "connected" : "disconnected",
                "micSource": activeMicSource,
                "micOpen": false,
            ])
            session.scheduler.enqueueAudioControl(enabled: false, force: force)
        } else {
            // Opening the 4-mic glasses array: only report `micIsCurrentlyOpen = true` immediately
            // if `session.scheduler.audioEnabled` is ALREADY firmware-acknowledged; otherwise
            // `session.scheduler.onAudioStateChanged(true)` updates `micIsCurrentlyOpen`, notifies
            // Brain, and refreshes the spine as soon as firmware ACKs `audioControl(enabled: true)`.
            let iconBefore = micIconOpen
            glassesMicRequested = true
            let alreadyAcked = session.scheduler.audioEnabled
            let changed = (micIsCurrentlyOpen != alreadyAcked) || sourceChanged || !iconBefore
            micIsCurrentlyOpen = alreadyAcked
            if refreshSpine && changed && session.isReady {
                refreshVisibleSurfaceForSpineTick()
            }
            if alreadyAcked || sourceChanged {
                emitUplink("device", [
                    "deviceRole": "glasses",
                    "connect": isConnected ? "connected" : "disconnected",
                    "micSource": activeMicSource,
                    "micOpen": alreadyAcked,
                ])
            }
            session.scheduler.enqueueAudioControl(enabled: true, force: force)
        }
    }

    /// Minimum decoded Int16 PCM RMS required to treat a glasses audio frame as voiced speech
    /// (filtering out silence frames that `G2AudioPcmProcessor` defaults to `speakerRole: "other"`).
    private static let voicedPcmRmsThreshold: Double = 200.0

    private func ingestGlassesAudio(_ pcm: Data, speakerRole: String = "unknown", direction: Int? = nil) {
        // An SDK busy response can precede PCM revocation. Stop accepting
        // glasses frames immediately on local mute or a switch to the phone.
        guard activeMicSource == "glasses", glassesMicRequested, micIsCurrentlyOpen,
              session.scheduler.isAudioStreaming, !pcm.isEmpty, pcm.count.isMultiple(of: 2) else { return }
        if !warmZeroFrameSkipped {
            warmZeroFrameSkipped = true
            if pcm.allSatisfy({ $0 == 0 }) || pcm.allSatisfy({ $0 == 0xFF }) {
                return
            }
        }
        if lastGlassesSpeakerRole != speakerRole {
            lastGlassesSpeakerRole = speakerRole
        }
        if lastGlassesDirection != direction {
            lastGlassesDirection = direction
        }
        // Per `enterprise-ios-sdk.md:175, 420-421`: copy PCM off `@MainActor` immediately and
        // run ONE single pass on `audioIngestQueue` for bit-inversion, RMS voiced-gating,
        // speaker-role tracking, metering, and STT delivery — with ZERO bounce back to `.main`.
        let invertOther = (speakerRole == "other")
        let sampleCount = pcm.count / 2
        let now = Date()
        let sink = onAudio
        let meter = audioMeter
        let threshold = Self.voicedPcmRmsThreshold
        speakerLock.lock()
        pendingAudioIngestFrames += 1
        speakerLock.unlock()
        audioIngestQueue.async { [weak self] in
            var samples = [Int16](repeating: 0, count: sampleCount)
            var sumSq: Double = 0
            pcm.withUnsafeBytes { raw in
                let ptr = raw.bindMemory(to: Int16.self)
                for i in 0..<sampleCount {
                    let rawSample = Int16(littleEndian: ptr[i])
                    let decoded = invertOther ? Int16(bitPattern: ~UInt16(bitPattern: rawSample)) : rawSample
                    samples[i] = decoded
                    let d = Double(decoded)
                    sumSq += d * d
                }
            }
            let rms = sampleCount > 0 ? sqrt(sumSq / Double(sampleCount)) : 0
            if let self {
                self.speakerLock.lock()
                if rms >= threshold {
                    if speakerRole == "self" { self.wearerRecognised = true }
                    self.recentSpeakerSamples.append(SpeakerSample(at: now, role: speakerRole, direction: direction))
                    if self.recentSpeakerSamples.count > 48 {
                        self.recentSpeakerSamples.removeFirst(self.recentSpeakerSamples.count - 48)
                    }
                }
                self.pendingAudioIngestFrames = max(0, self.pendingAudioIngestFrames - 1)
                self.speakerLock.unlock()
            }
            meter.add(source: "glasses", speaker: speakerRole, pcm: samples)
            sink?(samples)
        }
    }

    private func phoneMicDidStart(generation: UInt64) {
        guard phoneMicGeneration == generation, phoneMicWanted, activeMicSource == "phone" else { return }
        micIsCurrentlyOpen = true
        emitUplink("device", [
            "deviceRole": "glasses",
            "connect": isConnected ? "connected" : "disconnected",
            "micSource": activeMicSource,
            "micOpen": true,
        ])
        if session.isReady {
            refreshVisibleSurfaceForSpineTick()
        }
    }

    private func startPhoneMic() {
        guard !phoneMicWanted else { return }
        phoneMicWanted = true
        phoneMicGeneration &+= 1
        let gen = phoneMicGeneration
        phoneMicBox.setGeneration(gen)
        // Yield KeepAlive's `.playback` silence engine BEFORE activating `.playAndRecord`
        // and querying `engine.inputNode.outputFormat(forBus: 0)`.
        onPhoneMicStateChanged?(true)

        if let overrideStarter = phoneMicStarterOverrideForTesting {
            if overrideStarter() {
                phoneMicDidStart(generation: gen)
            } else {
                phoneMicWanted = false
                if activeMicSource == "phone" {
                    micIsCurrentlyOpen = false
                }
                onPhoneMicStateChanged?(false)
                reportRefusedTerminalMic()
            }
            return
        }
        #if targetEnvironment(simulator)
        if Bundle.main.bundleIdentifier == nil {
            // Unbundled `simctl spawn` CLI test runners must not open the host Mac's
            // physical/Bluetooth AirPods HFP input via CoreSimulator AURemoteIO.
            return
        }
        #endif

        let audioSink = self.onAudio
        phoneMicQueue.async { [weak self, box = self.phoneMicBox] in
            box.stopCurrent()
            guard box.isCurrent(gen) else { return }

            let rollbackOnMain: (String) -> Void = { message in
                DispatchQueue.main.async {
                    Log.add(message)
                    guard let self, self.phoneMicGeneration == gen, self.phoneMicWanted else { return }
                    self.phoneMicWanted = false
                    if self.activeMicSource == "phone" {
                        self.micIsCurrentlyOpen = false
                    }
                    self.onPhoneMicStateChanged?(false)
                    self.reportRefusedTerminalMic()
                }
            }

            let session = AVAudioSession.sharedInstance()
            do {
                try session.setCategory(
                    .playAndRecord,
                    mode: .measurement,
                    options: [.mixWithOthers, .defaultToSpeaker, .allowBluetoothHFP]
                )
                try session.setActive(true)
            } catch {
                rollbackOnMain("enterprise phone mic session failed: \(error)")
                return
            }

            guard box.isCurrent(gen) else { return }
            guard session.isInputAvailable, session.maximumInputNumberOfChannels > 0 else {
                rollbackOnMain("enterprise phone mic unavailable (isInputAvailable=\(session.isInputAvailable) maxInCh=\(session.maximumInputNumberOfChannels))")
                return
            }

            let engine = AVAudioEngine()
            let input = engine.inputNode
            let hwFormat = input.outputFormat(forBus: 0)
            guard hwFormat.sampleRate > 0,
                  hwFormat.channelCount > 0,
                  let targetFormat = AVAudioFormat(
                      commonFormat: .pcmFormatInt16,
                      sampleRate: 16_000,
                      channels: 1,
                      interleaved: true
                  ),
                  let converter = AVAudioConverter(from: hwFormat, to: targetFormat) else {
                rollbackOnMain("enterprise phone mic unavailable (sampleRate=\(hwFormat.sampleRate) ch=\(hwFormat.channelCount))")
                return
            }
            input.installTap(onBus: 0, bufferSize: 1_600, format: hwFormat) { buffer, _ in
                guard box.isCurrent(gen) else { return }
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
                audioSink?(arr)
            }
            do {
                try engine.start()
            } catch {
                input.removeTap(onBus: 0)
                rollbackOnMain("enterprise phone mic start failed: \(error)")
                return
            }
            if box.installIfCurrent(engine, generation: gen) {
                DispatchQueue.main.async { [weak self] in self?.phoneMicDidStart(generation: gen) }
            } else {
                input.removeTap(onBus: 0)
                engine.stop()
            }
        }
    }

    private func stopPhoneMic() {
        guard phoneMicWanted else { return }
        phoneMicWanted = false
        phoneMicGeneration &+= 1
        phoneMicBox.setGeneration(phoneMicGeneration)
        if phoneMicStarterOverrideForTesting != nil {
            onPhoneMicStateChanged?(false)
            return
        }
        #if targetEnvironment(simulator)
        if Bundle.main.bundleIdentifier == nil {
            onPhoneMicStateChanged?(false)
            return
        }
        #endif
        phoneMicQueue.async { [weak self, box = self.phoneMicBox] in
            box.stopCurrent()
            DispatchQueue.main.async {
                guard let self, !self.phoneMicWanted else { return }
                self.onPhoneMicStateChanged?(false)
            }
        }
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

private final class PhoneMicEngineBox: @unchecked Sendable {
    private let lock = NSLock()
    private var generation: UInt64 = 0
    private var engine: AVAudioEngine?

    func setGeneration(_ gen: UInt64) {
        lock.lock()
        generation = gen
        lock.unlock()
    }

    func isCurrent(_ gen: UInt64) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return generation == gen
    }

    func installIfCurrent(_ newEngine: AVAudioEngine, generation gen: UInt64) -> Bool {
        lock.lock()
        guard generation == gen else {
            lock.unlock()
            return false
        }
        let previous = engine
        engine = newEngine
        lock.unlock()
        if let previous {
            previous.inputNode.removeTap(onBus: 0)
            previous.stop()
        }
        return true
    }

    func stopCurrent() {
        lock.lock()
        let current = engine
        engine = nil
        lock.unlock()
        if let current {
            current.inputNode.removeTap(onBus: 0)
            current.stop()
        }
    }
}

private extension Array {
    subscript(safe index: Int) -> Element? {
        indices.contains(index) ? self[index] : nil
    }
}
