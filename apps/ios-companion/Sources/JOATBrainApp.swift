import SwiftUI
import Contacts
import EventKit
import BackgroundTasks
import UniformTypeIdentifiers
import UserNotifications

@main
struct JOATBrainApp: App {
    init() {
        // Started at process launch, not when the screen appears: an AppIntent
        // launch can start JOAT Brain in the background with no screen.
        #if DEBUG && !targetEnvironment(simulator)
        SavedMacConnection.seedLocalInstall()
        AIKeychain.seedLocalGemini()
        #endif
        JOATRuntime.shared.start(reason: "launch")
        R1PhoneLink.shared.resumeSaved()
    }

    var body: some Scene {
        WindowGroup { ContentView() }
    }
}

/// Everything the brain runs, created once per process whether the app was
/// opened by hand or launched in the background by `StartBrainIntent`.
@MainActor
final class JOATRuntime: NSObject, UNUserNotificationCenterDelegate {
    static let shared = JOATRuntime()

    let enterpriseSession = EnterpriseG2SessionManager()
    lazy var enterpriseLink = EnterpriseGlassesLink(session: enterpriseSession)
    let keepAlive = KeepAlive()
    /// Answers the wearer: Apple dictation, taught the assistant's wake names.
    let stt = Transcriber(kind: .dictation(words: WakeGate.sttContextualWords), label: "dictation")
    let voice = Voice()
    /// Prep notes for QuickNotes' AI cues (Prep.swift, Cues.swift).
    let prep = Prep(claude: OnPhoneAI.shared.claude)
    /// The saved notes, for the Notes tab.
    let notes = NotesModel()
    /// The Mac's Agent Terminal controls over Tailscale, for the Agents tab.
    let macTerminal = MacTerminal()
    /// Whether Claude is configured on this phone.
    var claudeConfigured: Bool { OnPhoneAI.shared.claudeConfigured }
    let endurance = Endurance()
    private(set) var brain: Brain?
    var running: Bool { brain != nil }
    private static let bgRefreshTaskId = "com.joat.brain.refresh"
    private static var bgTaskRegistered = false

    private override init() {
        super.init()
    }

    func start(reason: String) {
        AssistantRuntimeHooks.sharedVoice = { [weak self] in self?.voice }
        AssistantRuntimeHooks.sharedPrep = { [weak self] in self?.prep }
        AssistantRuntimeHooks.sharedMacTerminal = { [weak self] in self?.macTerminal }
        macTerminal.autoSyncLocalConnectors = true
        macTerminal.connectorsStore = ConnectorsStore.shared
        ConnectorsStore.shared.macTerminal = macTerminal
        guard brain == nil else {
            // Already running: ensure background audio, STT, and active transport are healthy.
            keepAlive.check()
            stt.check()
            enterpriseSession.bootIfPossible()
            return
        }
        let hasAppBundle = Bundle.main.bundleIdentifier != nil
        let stateLabel: String = {
            guard hasAppBundle else { return "headless" }
            return UIApplication.shared.applicationState == .background ? "background" : "foreground"
        }()
        let build = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "-"
        Log.recordMetric("g2 launch build=\(build) app=\(stateLabel)")
        if hasAppBundle {
            UNUserNotificationCenter.current().delegate = self
            registerBackgroundRefreshIfNeeded()
        }
        BleDiagnostics.shared.activeLink = enterpriseLink
        BleDiagnostics.shared.isActiveLinkConnected = { [enterpriseLink] in enterpriseLink.isConnected }
        enterpriseSession.onTransportWakeActivity = { [keepAlive] in
            keepAlive.check()
        }
        keepAlive.onWatchdogTick = { [enterpriseSession] in
            MainActor.assumeIsolated { _ = enterpriseSession.checkLink(reason: "15 s check") }
        }
        enterpriseSession.onNeedsForeground = { needed in Self.showReconnectNotice(needed) }
        enterpriseSession.bootIfPossible()
        enterpriseLink.onPhoneMicStateChanged = { [keepAlive] active in
            keepAlive.setPhoneMicActive(active)
        }
        keepAlive.start()
        let b = Brain(stt: stt, shadow: nil, voice: voice, macTerminal: macTerminal, enterprise: enterpriseLink)
        brain = b
        let cues = Cues(claude: OnPhoneAI.shared.claude)
        cues.prep = prep
        b.quickNotes.prep = prep
        b.quickNotes.cues = cues
        b.quickNotes.onStoreChange = { [notes] in Task { @MainActor in notes.reload() } }
        b.start()
        // Any legacy notebook draft left open when JOAT Brain last stopped is saved.
        Notebook.recoverDraft(quickNotes: b.quickNotes)
        #if DEBUG
        DebugSeed.launched(b)
        #endif
    }

    private func registerBackgroundRefreshIfNeeded() {
        guard !Self.bgTaskRegistered else { return }
        Self.bgTaskRegistered = true
        BGTaskScheduler.shared.register(forTaskWithIdentifier: Self.bgRefreshTaskId, using: nil) { [weak self] task in
            guard let refreshTask = task as? BGAppRefreshTask else {
                task.setTaskCompleted(success: true)
                return
            }
            let work = Task { @MainActor in
                guard let self else {
                    refreshTask.setTaskCompleted(success: false)
                    return
                }
                self.scheduleBackgroundRefresh()
                self.keepAlive.check()
                var link = self.enterpriseSession.checkLink(reason: "background refresh")
                // iOS gives about 30 s; hold it while the glasses reconnect.
                let deadline = Date().addingTimeInterval(20)
                while link == .reconnecting, Date() < deadline, !Task.isCancelled {
                    try? await Task.sleep(nanoseconds: 500_000_000)
                    link = self.enterpriseSession.checkLink(reason: "background refresh")
                }
                Log.add("background refresh: glasses \(link.rawValue)")
                refreshTask.setTaskCompleted(success: link == .connected || link == .idle)
            }
            refreshTask.expirationHandler = { work.cancel() }
        }
    }

    private static let reconnectNoticeId = "joat.glasses.reconnect"

    static func showReconnectNotice(_ needed: Bool) {
        guard Bundle.main.bundleIdentifier != nil else { return }
        let center = UNUserNotificationCenter.current()
        guard needed, UserDefaults.standard.object(forKey: GlassAlerts.reconnect) as? Bool != false else {
            center.removeDeliveredNotifications(withIdentifiers: [reconnectNoticeId])
            center.removePendingNotificationRequests(withIdentifiers: [reconnectNoticeId])
            return
        }
        let content = UNMutableNotificationContent()
        content.title = "Glasses disconnected"
        content.body = "Open JOAT Brain to reconnect them."
        center.add(UNNotificationRequest(identifier: reconnectNoticeId, content: content, trigger: nil))
    }

    func scheduleBackgroundRefresh() {
        guard Bundle.main.bundleIdentifier != nil else { return }
        let req = BGAppRefreshTaskRequest(identifier: Self.bgRefreshTaskId)
        req.earliestBeginDate = Date(timeIntervalSinceNow: 15 * 60)
        try? BGTaskScheduler.shared.submit(req)
    }

    /// Prompts once when opened for standalone glasses permissions (Contacts,
    /// Reminders, Calendars Full Access, Notifications Immediate, and Location Always).
    func askPermissions() {
        #if DEBUG
        if ProcessInfo.processInfo.environment["JOAT_SKIP_SIM_PROMPTS"] == "1" { return }
        #endif
        if CNContactStore.authorizationStatus(for: .contacts) == .notDetermined {
            CNContactStore().requestAccess(for: .contacts) { granted, _ in
                Log.add("contacts \(granted ? "allowed" : "not allowed")")
            }
        }
        if RemindersStore.status == .notDetermined {
            Task { await brain?.reminders.store.requestAccess() }
        }
        if EKEventStore.authorizationStatus(for: .event) == .notDetermined {
            let store = EKEventStore()
            Task {
                let granted = (try? await store.requestFullAccessToEvents()) ?? false
                Log.add("calendars \(granted ? "full access" : "not allowed")")
            }
        }
        if Bundle.main.bundleIdentifier != nil {
            let center = UNUserNotificationCenter.current()
            center.getNotificationSettings { settings in
                guard settings.authorizationStatus == .notDetermined else { return }
                center.requestAuthorization(options: [.alert, .sound, .badge]) { granted, _ in
                    Log.add("notifications \(granted ? "allowed" : "not allowed")")
                }
            }
        }
        PhoneLocation.shared.requestAlwaysUpgradeIfNeeded()
    }

    static func handleIncomingURL(_ url: URL) -> Bool {
        if url.scheme?.lowercased() == MCPOAuthCoordinator.callbackScheme,
           url.host?.lowercased() == "oauth" {
            MCPOAuthCoordinator.shared.handleCallbackURL(url)
            return true
        }

        if url.isFileURL && url.pathExtension.lowercased() == "vcf" {
            let scoped = url.startAccessingSecurityScopedResource()
            let data = try? Data(contentsOf: url)
            if scoped { url.stopAccessingSecurityScopedResource() }
            Prep.dropInboxCopy(url)
            if let data, let parsed = SharedAddressParser.parse(vCardData: data) {
                JOATRuntime.shared.handleParsedLocation(parsed)
            } else {
                NotificationCenter.default.post(name: .joatNavigationOpenUI, object: nil)
            }
            return true
        }

        if let parsed = SharedAddressParser.parse(url: url) {
            JOATRuntime.shared.handleParsedLocation(parsed)
            return true
        }

        return false
    }

    func handleParsedLocation(_ parsed: ParsedSharedLocation) {
        start(reason: "Incoming navigation URL")
        let nav = brain?.navigation

        switch parsed.intent {
        case .openInbox:
            NotificationCenter.default.post(name: .joatNavigationOpenUI, object: nil)
            NotificationCenter.default.post(name: .joatNavigationConsumeInbox, object: nil)

        case .savePlace:
            let cleanLabel = parsed.label?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let cleanAddress = parsed.address?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let cleanQuery = parsed.rawQuery.trimmingCharacters(in: .whitespacesAndNewlines)
            let resolvedName = !cleanLabel.isEmpty
                ? cleanLabel
                : (!cleanAddress.isEmpty ? cleanAddress : cleanQuery)

            if !resolvedName.isEmpty, parsed.point != nil || !cleanAddress.isEmpty {
                _ = nav?.upsertPlace(
                    name: resolvedName,
                    address: cleanAddress.isEmpty ? nil : cleanAddress,
                    point: parsed.point
                )
            }
            if parsed.point == nil && !cleanQuery.isEmpty, let nav {
                Task { @MainActor in
                    let found = await NavigationMaps.search(
                        cleanQuery,
                        near: nav.recentFix(maxAge: Navigation.biasMaxAge)
                    )
                    if let first = found.first {
                        _ = nav.upsertPlace(
                            name: resolvedName.isEmpty ? first.label : resolvedName,
                            address: cleanAddress.isEmpty ? first.address : cleanAddress,
                            point: first.point
                        )
                    }
                }
            }
            NotificationCenter.default.post(name: .joatNavigationOpenUI, object: nil)

        case .navigate(let requestedMode):
            let cleanLabel = parsed.label?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let cleanAddress = parsed.address?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let cleanQuery = parsed.rawQuery.trimmingCharacters(in: .whitespacesAndNewlines)
            let resolvedLabel = !cleanLabel.isEmpty
                ? cleanLabel
                : (!cleanAddress.isEmpty ? cleanAddress : cleanQuery)
            let resolvedAddress = !cleanAddress.isEmpty ? cleanAddress : resolvedLabel
            let resolvedMode = requestedMode.flatMap { ["walking", "cycling", "driving"].contains($0) ? $0 : nil }
                ?? (nav?.effectivePreferredMode ?? JOATSettings.shared.navigation.preferredMode)

            if let nav, nav.isPluginConnected() {
                var directCandidate: NavCandidate?
                if let pt = parsed.point, pt.isValid {
                    directCandidate = NavCandidate(
                        choiceId: "url-\(ConfirmGate.hex(8))",
                        label: resolvedLabel.isEmpty ? "Destination" : resolvedLabel,
                        address: resolvedAddress.isEmpty
                            ? String(format: "%.5f, %.5f", pt.latitude, pt.longitude)
                            : resolvedAddress,
                        point: pt
                    )
                }
                let destinationText: String
                if directCandidate != nil {
                    destinationText = !resolvedLabel.isEmpty ? resolvedLabel : cleanQuery
                } else if !resolvedLabel.isEmpty, nav.savedPlace(for: resolvedLabel) != nil {
                    destinationText = resolvedLabel
                } else {
                    destinationText = !cleanQuery.isEmpty
                        ? cleanQuery
                        : (!cleanAddress.isEmpty ? cleanAddress : resolvedLabel)
                }
                _ = nav.startFromPhone(
                    destination: destinationText,
                    candidate: directCandidate,
                    mode: resolvedMode
                )
                NotificationCenter.default.post(name: .joatNavigationOpenUI, object: nil)
            } else {
                let pending = PendingNavCommand(
                    id: UUID().uuidString.lowercased(),
                    createdAt: Date(),
                    action: .startOnGlasses,
                    label: resolvedLabel,
                    address: resolvedAddress,
                    point: parsed.point,
                    rawQuery: !cleanQuery.isEmpty ? cleanQuery : resolvedLabel,
                    mode: resolvedMode,
                    alsoSavePlaceName: nil
                )
                if let encoded = try? JSONEncoder().encode(pending) {
                    JOATSettings.shared.defaults.set(encoded, forKey: SharedNavConfig.pendingCommandKey)
                }
                NotificationCenter.default.post(name: .joatNavigationOpenUI, object: nil)
                NotificationCenter.default.post(name: .joatNavigationConsumeInbox, object: nil)
            }
        }
    }

    nonisolated func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        willPresent notification: UNNotification,
        withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void
    ) {
        completionHandler([.banner, .list])
    }
}

/// A file shared to JOAT Brain, waiting for its prep note.
struct SharedFile: Identifiable {
    let url: URL
    var id: String { url.absoluteString }
}

private struct LaunchRoute {
    let tab: String
    let notesFilter: NotesFilter
    let showDiagnostics: Bool
    let showNavigation: Bool
    let showConnectors: Bool

    static func resolve() -> LaunchRoute {
        let rawArg = Self.commandLineValue(for: "-JOATTab")
            ?? UserDefaults.standard.string(forKey: "JOATTab")
            ?? ProcessInfo.processInfo.environment["JOAT_TAB"]
            ?? "home"
        switch rawArg.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "mail":
            return LaunchRoute(tab: "mail", notesFilter: .all, showDiagnostics: false, showNavigation: false, showConnectors: false)
        case "notes":
            return LaunchRoute(tab: "notes", notesFilter: .all, showDiagnostics: false, showNavigation: false, showConnectors: false)
        case "pages", "notebook":
            return LaunchRoute(tab: "notes", notesFilter: .pages, showDiagnostics: false, showNavigation: false, showConnectors: false)
        case "voice":
            return LaunchRoute(tab: "notes", notesFilter: .voice, showDiagnostics: false, showNavigation: false, showConnectors: false)
        case "prep":
            return LaunchRoute(tab: "notes", notesFilter: .prep, showDiagnostics: false, showNavigation: false, showConnectors: false)
        case "agents", "terminal":
            return LaunchRoute(tab: "agents", notesFilter: .all, showDiagnostics: false, showNavigation: false, showConnectors: false)
        case "diagnostics":
            return LaunchRoute(tab: "home", notesFilter: .all, showDiagnostics: true, showNavigation: false, showConnectors: false)
        case "navigation", "nav", "places":
            return LaunchRoute(tab: "home", notesFilter: .all, showDiagnostics: false, showNavigation: true, showConnectors: false)
        case "connectors", "mcp":
            return LaunchRoute(tab: "home", notesFilter: .all, showDiagnostics: false, showNavigation: false, showConnectors: true)
        default:
            return LaunchRoute(tab: "home", notesFilter: .all, showDiagnostics: false, showNavigation: false, showConnectors: false)
        }
    }

    private static func commandLineValue(for flag: String) -> String? {
        let args = ProcessInfo.processInfo.arguments
        guard let idx = args.firstIndex(of: flag), args.indices.contains(idx + 1) else {
            return nil
        }
        return args[idx + 1]
    }
}

struct ContentView: View {
    @StateObject private var permissions = Permissions()
    @ObservedObject private var notes = JOATRuntime.shared.notes
    @ObservedObject private var macTerminal = JOATRuntime.shared.macTerminal
    @ObservedObject private var keepAlive = JOATRuntime.shared.keepAlive
    @Environment(\.scenePhase) private var phase

    @State private var tab: String
    @State private var notesFilter: NotesFilter
    @State private var showDiagnostics: Bool
    @State private var showNavigation: Bool
    @State private var showConnectors: Bool
    @State private var shared: SharedFile?

    init() {
        let route = LaunchRoute.resolve()
        _tab = State(initialValue: route.tab)
        _notesFilter = State(initialValue: route.notesFilter)
        _showDiagnostics = State(initialValue: route.showDiagnostics)
        _showNavigation = State(initialValue: route.showNavigation)
        _showConnectors = State(initialValue: route.showConnectors)
    }

    var body: some View {
        tabContent
            .modifier(DebugDuoTraitModifier())
    }

    private var tabContent: some View {
        TabView(selection: $tab) {
            HomeView(
                permissions: permissions,
                selectedTab: $tab,
                showDiagnostics: $showDiagnostics,
                showNavigation: $showNavigation,
                showConnectors: $showConnectors
            )
            .tabItem { Label("Home", systemImage: "eyeglasses") }
            .tag("home")

            MailView()
                .tabItem { Label("Mail", systemImage: "envelope.fill") }
                .tag("mail")

            NotesView(model: notes, filter: $notesFilter)
                .tabItem { Label("Notes", systemImage: "pencil.and.scribble") }
                .tag("notes")

            AgentsView(model: macTerminal)
                .tabItem { Label("Agents", systemImage: "terminal") }
                .tag("agents")
        }
        .tint(JoatTheme.accent)
        // Share › JOAT Brain on a PDF or text file (CFBundleDocumentTypes):
        // choose its prep folder and jump straight to Notes › Prep.
        // OAuth 2.1 callbacks (`joatbrain://oauth/callback`) route to MCPOAuthCoordinator.
        .onOpenURL { url in
            if JOATRuntime.handleIncomingURL(url) { return }
            shared = SharedFile(url: url)
        }
        .onReceive(NotificationCenter.default.publisher(for: .joatNavigationOpenUI)) { _ in
            tab = "home"
            showNavigation = true
        }
        .sheet(item: $shared) { file in
            PrepTargetPicker(what: "“\(file.url.lastPathComponent)”", cancelled: { Prep.dropInboxCopy(file.url) }) { target in
                JOATRuntime.shared.prep.addFile(file.url, to: target)
                notesFilter = .prep
                tab = "notes"
            }
        }
        .onAppear {
            JOATRuntime.shared.start(reason: "opened")
            JOATRuntime.shared.askPermissions()
            notes.reload()
        }
        .onChange(of: phase) { _, new in
            Log.add("scene \(new)")
            if new == .background {
                JOATRuntime.shared.scheduleBackgroundRefresh()
                JOATRuntime.shared.enterpriseSession.checkLink(reason: "app closed or phone locked")
            } else if new == .active {
                keepAlive.check()
                JOATRuntime.shared.stt.check()
                JOATRuntime.shared.enterpriseSession.handleAppDidBecomeActive()
                notes.reload()
                Task { await permissions.refresh() }
                if tab == "agents" || macTerminal.state.login?.isActive == true {
                    Task { await macTerminal.fetchState(quiet: true) }
                }
            }
        }
    }
}

private struct DebugDuoTraitModifier: ViewModifier {
    func body(content: Content) -> some View {
        #if DEBUG
        if ProcessInfo.processInfo.environment["JOAT_DUO_UNFOLDED"] == "1" {
            content
                .environment(\.horizontalSizeClass, .regular)
                .onAppear {
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) {
                        for scene in UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene }) {
                            scene.requestGeometryUpdate(.iOS(interfaceOrientations: .landscapeRight)) { _ in }
                        }
                    }
                }
        } else {
            content
                .onAppear {
                    if ProcessInfo.processInfo.environment["JOAT_FORCE_PORTRAIT"] == "1" {
                        DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) {
                            for scene in UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene }) {
                                scene.requestGeometryUpdate(.iOS(interfaceOrientations: .portrait)) { _ in }
                            }
                        }
                    }
                }
        }
        #else
        content
        #endif
    }
}
