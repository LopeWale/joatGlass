import SwiftUI
import UIKit
import Speech
import EventKit
import Contacts
import CoreLocation
import CoreBluetooth
import UserNotifications
import UniformTypeIdentifiers
import PencilKit

// JOAT Brain's 4-tab companion interface for iPhone & iPhone Duo:
//   1. Home   — Even G2 hero status, 2×2 subsystem tiles, AI & voice settings, Diagnostics
//   2. Mail   — Standalone multi-account Gmail (MailView.swift)
//   3. Notes  — Apple Pencil Notebook Pages, Voice QuickNotes & Prep folders (Duo SplitView)
//   4. Agents — Tailscale Mac Agent Terminal controls

extension QuickNotes.VoiceNote: Identifiable {}
extension QuickNotes.TextNote: Identifiable {}

extension View {
    /// Inhibits `NavigationSplitView` on Plus/Pro Max landscape (`horizontal == .regular`
    /// with `vertical == .compact`) so open editors and `PageEditorController.undoManager`
    /// are never unmounted on rotation; genuine `regular × regular` displays use split view.
    static func shouldUseSplitLayout(
        horizontal: UserInterfaceSizeClass?,
        vertical: UserInterfaceSizeClass?
    ) -> Bool {
        horizontal == .regular && vertical != .compact
    }
}

/// Segmented filter in the `Notes` tab (`All | Pages | Voice | Prep`).
enum NotesFilter: String, CaseIterable, Identifiable {
    case all = "All"
    case pages = "Pages"
    case voice = "Voice"
    case prep = "Prep"

    var id: String { rawValue }
}

/// The saved notes, for the Notes tab; QuickNotes tells it when they change.
@MainActor
final class NotesModel: ObservableObject {
    @Published private(set) var voice: [QuickNotes.VoiceNote] = []
    @Published private(set) var text: [QuickNotes.TextNote] = []
    @Published private(set) var trashedVoice: [QuickNotes.VoiceNote] = []
    @Published private(set) var trashedText: [QuickNotes.TextNote] = []

    func reload() {
        guard let q = JOATRuntime.shared.brain?.quickNotes else { return }
        voice = q.savedNotes
        text = q.textNotes
        trashedVoice = q.trashedVoiceNotes
        trashedText = q.trashedTextNotes
    }
}

/// What JOAT Brain needs from iOS, and whether it has it (Speech, Location, Reminders, Calendar, Contacts).
@MainActor
final class Permissions: ObservableObject {
    enum State { case allowed, notAsked, denied }
    struct Item: Identifiable {
        let id: String
        let name: String
        let why: String
        let state: State
    }
    @Published private(set) var items: [Item] = []

    init() {}

    func refresh() async {
        let bluetooth: State = switch CBManager.authorization {
        case .allowedAlways: .allowed
        case .notDetermined: .notAsked
        default: .denied
        }
        let notifSettings = await UNUserNotificationCenter.current().notificationSettings()
        let notifications: State = switch notifSettings.authorizationStatus {
        case .authorized, .provisional, .ephemeral: .allowed
        case .notDetermined: .notAsked
        default: .denied
        }
        let speech: State = switch SFSpeechRecognizer.authorizationStatus() {
        case .authorized: .allowed
        case .notDetermined: .notAsked
        default: .denied
        }
        let locationState: State = switch PhoneLocation.shared.authorization {
        case .authorizedWhenInUse, .authorizedAlways: .allowed
        case .notDetermined: .notAsked
        default: .denied
        }
        let reminders: State = switch EKEventStore.authorizationStatus(for: .reminder) {
        case .fullAccess: .allowed
        case .notDetermined: .notAsked
        default: .denied
        }
        let calendar: State = switch EKEventStore.authorizationStatus(for: .event) {
        case .fullAccess: .allowed
        case .notDetermined: .notAsked
        default: .denied
        }
        let contacts: State = switch CNContactStore.authorizationStatus(for: .contacts) {
        case .authorized, .limited: .allowed
        case .notDetermined: .notAsked
        default: .denied
        }
        items = [
            Item(id: "bluetooth", name: "Bluetooth", why: "Connects directly to your Even G2 temples.", state: bluetooth),
            Item(id: "speech", name: "Speech recognition", why: "Hears what you say to the glasses.", state: speech),
            Item(id: "location", name: "Location", why: "Shows your position and route on your glasses during navigation.", state: locationState),
            Item(id: "notifications", name: "Notifications", why: "Alerts and reminders while JOAT Brain runs in the background.", state: notifications),
            Item(id: "reminders", name: "Reminders", why: "Adds, lists and completes your reminders.", state: reminders),
            Item(id: "calendar", name: "Calendar", why: "Reads your calendar events when you ask about your schedule.", state: calendar),
            Item(id: "contacts", name: "Contacts", why: "Resolves people you text or email by voice.", state: contacts),
        ]
    }

    /// Ask iOS; a permission already refused can only change in Settings.
    func fix(_ item: Item) async {
        if item.state == .denied {
            if let url = URL(string: UIApplication.openSettingsURLString) { await UIApplication.shared.open(url) }
            return
        }
        switch item.id {
        case "bluetooth":
            JOATRuntime.shared.enterpriseSession.startScan()
        case "notifications":
            _ = try? await UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound, .badge])
        case "speech":
            _ = await withCheckedContinuation { c in SFSpeechRecognizer.requestAuthorization { c.resume(returning: $0) } }
            JOATRuntime.shared.stt.start()
        case "location":
            _ = await PhoneLocation.shared.requestPermission()
        case "reminders":
            await JOATRuntime.shared.brain?.reminders.store.requestAccess()
        case "calendar":
            if let store = JOATRuntime.shared.brain?.reminders.store.store {
                _ = try? await store.requestFullAccessToEvents()
                if EKEventStore.authorizationStatus(for: .event) == .fullAccess { store.reset() }
            } else {
                _ = try? await EKEventStore().requestFullAccessToEvents()
            }
        case "contacts":
            _ = try? await CNContactStore().requestAccess(for: .contacts)
        default:
            break
        }
        await refresh()
    }
}

// MARK: - Home

struct HomeView: View {
    @ObservedObject private var keepAlive = JOATRuntime.shared.keepAlive
    @ObservedObject private var stt = JOATRuntime.shared.stt
    @ObservedObject private var voice = JOATRuntime.shared.voice
    @ObservedObject private var onPhoneAI = OnPhoneAI.shared
    @ObservedObject private var enterpriseSession = JOATRuntime.shared.enterpriseSession
    @ObservedObject private var enterpriseSettings = JOATSettings.shared.enterprise
    @ObservedObject private var gmailStore = GmailAccountStore.shared
    @ObservedObject private var macTerminal = JOATRuntime.shared.macTerminal
    @ObservedObject var permissions: Permissions

    @Binding var selectedTab: String
    @Binding var showDiagnostics: Bool
    @Binding var showNavigation: Bool
    @Binding var showConnectors: Bool

    @ObservedObject private var aiSettings = JOATSettings.shared.ai
    @ObservedObject private var micSettings = JOATSettings.shared.mic
    @ObservedObject private var notesSettings = JOATSettings.shared.notes
    @ObservedObject private var navSettings = JOATSettings.shared.navigation
    @ObservedObject private var pomodoroSettings = JOATSettings.shared.pomodoro

    @State private var keySheetTarget: OnPhoneKeyKind?
    @State private var showingQuickAISheet = false
    @State private var showRemindersInspector = false
    @State private var showEnterpriseGlassesSheet = false
    @ObservedObject private var connectorsStore = ConnectorsStore.shared

    init(
        permissions: Permissions,
        selectedTab: Binding<String> = .constant("home"),
        showDiagnostics: Binding<Bool> = .constant(false),
        showNavigation: Binding<Bool> = .constant(false),
        showConnectors: Binding<Bool> = .constant(false)
    ) {
        self.permissions = permissions
        self._selectedTab = selectedTab
        self._showDiagnostics = showDiagnostics
        self._showNavigation = showNavigation
        self._showConnectors = showConnectors
    }

    private var glassesOK: Bool {
        enterpriseSession.isReady
    }
    private var listening: Bool { stt.engine.hasSuffix("listening") }
    private var readyAgentsCount: Int {
        macTerminal.state.agents.filter { $0.installed && $0.loggedIn }.count
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    heroCard

                    subsystemGrid

                    if let navigation = JOATRuntime.shared.brain?.navigation {
                        HomeNavigationCard(
                            navigation: navigation,
                            openNavigation: { showNavigation = true }
                        )
                    }

                    if let reminders = JOATRuntime.shared.brain?.reminders {
                        HomeRemindersCard(
                            reminders: reminders,
                            openReminders: { showRemindersInspector = true }
                        )
                    }

                    HomeConnectorsCard(
                        store: connectorsStore,
                        macSyncedCount: macTerminal.state.connectors.filter(\.enabled).count,
                        openConnectors: { showConnectors = true }
                    )

                    if !glassesOK && (enterpriseSession.licenseSummary == nil || enterpriseSettings.allSavedPairs.isEmpty) {
                        pairingGuideCard
                    }

                    let missing = permissions.items.filter { $0.state != .allowed }
                    if !missing.isEmpty {
                        permissionsBanner(missing)
                    }

                    NavigationLink {
                        GlassAlertSettings()
                    } label: {
                        HStack(spacing: 12) {
                            Image(systemName: "bell.badge.fill").foregroundStyle(.tint)
                            Text("Notifications").font(.headline)
                            Spacer()
                            Image(systemName: "chevron.right").foregroundStyle(.secondary)
                        }
                        .padding()
                        .background(.thinMaterial, in: RoundedRectangle(cornerRadius: 16))
                    }
                    .buttonStyle(.plain)

                    NavigationLink {
                        ScrollView { aiAndVoiceSettingsCard.padding() }.navigationTitle("AI & Voice")
                    } label: { settingsRow("AI & Voice", icon: "waveform") }
                    .buttonStyle(.plain)

                    NavigationLink {
                        QuickNotePreferences()
                    } label: { settingsRow("Quick Notes & Conversation", icon: "quote.bubble") }
                    .buttonStyle(.plain)

                    NavigationLink {
                        ScrollView { notesNavigationAndPomodoroSettingsCard.padding() }.navigationTitle("Notebook & Timer")
                    } label: { settingsRow("Notebook & Timer", icon: "book.closed") }
                    .buttonStyle(.plain)
                }
                .padding(16)
                .frame(maxWidth: 860)
                .frame(maxWidth: .infinity)
            }
            .background(JoatTheme.surface.ignoresSafeArea())
            .navigationTitle("JOAT Brain")
            .toolbar {
                ToolbarItem(placement: .primaryAction) {
                    Button {
                        showDiagnostics = true
                    } label: {
                        Label("Diagnostics", systemImage: "stethoscope")
                    }
                }
            }
            .navigationDestination(isPresented: $showDiagnostics) {
                DiagnosticsView(embedded: true)
            }
            .navigationDestination(isPresented: $showRemindersInspector) {
                if let reminders = JOATRuntime.shared.brain?.reminders {
                    RemindersInspectorView(reminders: reminders)
                }
            }
            .navigationDestination(isPresented: $showConnectors) {
                ConnectorsView()
            }
            .navigationDestination(isPresented: $showNavigation) {
                if let navigation = JOATRuntime.shared.brain?.navigation {
                    NavigationPlacesView(navigation: navigation)
                } else {
                    ContentUnavailableView(
                        "Starting Navigation…",
                        systemImage: "location.north.line.fill",
                        description: Text("Initializing Apple Maps navigation engine on this iPhone.")
                    )
                    .onAppear {
                        JOATRuntime.shared.start(reason: "navigation")
                    }
                }
            }
            .sheet(item: $keySheetTarget) { kind in
                OnPhoneAPIKeySheet(kind: kind, onPhoneAI: onPhoneAI)
            }
            .sheet(isPresented: $showingQuickAISheet) {
                OnPhoneAISettingsSheet(onPhoneAI: onPhoneAI)
            }
            .sheet(isPresented: $showEnterpriseGlassesSheet) {
                EnterpriseGlassesSheet(session: enterpriseSession)
            }
            .task {
                await permissions.refresh()
                if macTerminal.configured && macTerminal.state.agents.isEmpty {
                    await macTerminal.fetchState(quiet: true)
                }
            }
            .refreshable {
                await permissions.refresh()
                if macTerminal.configured {
                    await macTerminal.fetchState(quiet: true)
                }
            }
        }
    }

    private var heroCard: some View {
        let title: String = {
            if glassesOK { return "Glasses connected" }
            if enterpriseSession.bluetoothState == .poweredOff || enterpriseSession.bluetoothState == .unauthorized {
                return enterpriseSession.bluetoothState.humanDescription
            }
            if enterpriseSession.overallPhase == .connecting
                || enterpriseSession.overallPhase == .enterpriseAuthorizing
                || enterpriseSession.overallPhase == .businessAuthenticating {
                return "Connecting to Even G2…"
            }
            if enterpriseSession.licenseSummary == nil {
                return "Set up Even G2"
            }
            return "Waiting for glasses"
        }()

        let subtitle: String = {
            if let sn = enterpriseSession.readySerialNumber, enterpriseSession.isReady {
                return "Direct BLE · \(EnterpriseLicenseStore.maskSerial(sn)) · HB \(enterpriseSession.heartbeatCount)"
            }
            if let err = enterpriseSession.lastError, !err.isEmpty {
                return err
            }
            if enterpriseSession.licenseSummary == nil {
                return "Import your com.joat.brain.licenses.json file to connect directly over Bluetooth LE."
            }
            if let saved = enterpriseSettings.allSavedPairs.first {
                return "Saved G2 \(EnterpriseLicenseStore.maskSerial(saved.serialNumber)) · Wake both temples or tap Manage."
            }
            return "Tap Manage to scan and pair your licensed G2 glasses directly."
        }()

        return JoatHeroCard(
            eyebrow: "Even Realities G2 · Direct BLE",
            title: title,
            subtitle: subtitle,
            icon: glassesOK ? "eyeglasses" : "dot.radiowaves.left.and.right",
            statusColor: glassesOK ? JoatTheme.accent : JoatTheme.amber,
            actionTitle: glassesOK ? "Manage" : "Pair / Settings",
            action: { showEnterpriseGlassesSheet = true }
        ) {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 8) {
                    JoatStatusPill(
                        label: glassesOK ? "Direct BLE Ready" : enterpriseSession.overallPhase.rawValue.capitalized,
                        color: glassesOK ? JoatTheme.accent : JoatTheme.amber,
                        icon: glassesOK ? "checkmark.circle.fill" : "antenna.radiowaves.left.and.right"
                    )
                    JoatStatusPill(
                        label: listening ? "On-Device Dictation" : "Mic Standby",
                        color: listening ? JoatTheme.accent : JoatTheme.amber,
                        icon: listening ? "mic.fill" : "mic.slash"
                    )
                    if enterpriseSession.clockDriftDetected {
                        JoatStatusPill(
                            label: "Clock Sync Needed",
                            color: JoatTheme.amber,
                            icon: "clock.badge.exclamationmark"
                        )
                    }
                }
            }
        }
    }

    private var subsystemGrid: some View {
        let enabledMailCount = gmailStore.enabledAccounts.count
        let agentSummary: String = {
            guard macTerminal.configured else { return "Not linked" }
            if case .failed = macTerminal.connectionState { return "Mac offline" }
            return "\(readyAgentsCount) \(readyAgentsCount == 1 ? "agent" : "agents") ready"
        }()

        let onPhoneDetail: String = {
            if onPhoneAI.engineChoice == .mac {
                return "Relayed to Mac (/agent)"
            }
            if onPhoneAI.activeProviderSummary.hasPrefix("Apple Intelligence"), onPhoneAI.appleAvailable {
                return "Built-in iPhone model · On-device"
            }
            if onPhoneAI.anyConfigured {
                return "Runs directly on this iPhone"
            }
            return "Enable Apple Intelligence or add key"
        }()

        return LazyVGrid(
            columns: [
                GridItem(.flexible(), spacing: 12),
                GridItem(.flexible(), spacing: 12),
            ],
            spacing: 12
        ) {
            JoatMetricTile(
                title: "On-Phone AI",
                value: onPhoneAI.activeProviderSummary,
                detail: onPhoneDetail,
                icon: "sparkles",
                tint: (onPhoneAI.anyConfigured || onPhoneAI.engineChoice == .mac) ? JoatTheme.accent : JoatTheme.amber
            ) {
                showingQuickAISheet = true
            }

            JoatMetricTile(
                title: "Gmail",
                value: "\(enabledMailCount) connected",
                detail: gmailStore.defaultAccount.map { "Default: \($0.label)" } ?? "Tap to connect Gmail",
                icon: "envelope.fill",
                tint: enabledMailCount > 0 ? JoatTheme.accent : .secondary
            ) {
                selectedTab = "mail"
            }

            if let macMessages = JOATRuntime.shared.brain?.macMessages {
                MacMessagesMetricTile(macMessages: macMessages)
            } else {
                JoatMetricTile(
                    title: "Mac Messages",
                    value: "Not linked",
                    detail: "iMessage relay only · Agents → Pair Mac",
                    icon: "message.fill",
                    tint: .secondary
                )
            }

            JoatMetricTile(
                title: "Agent Terminal",
                value: agentSummary,
                detail: macTerminal.hostLabel.map { "Coding CLI only · \($0)" }
                    ?? (macTerminal.configured ? "Coding CLI only · Mac" : "Claude · Codex · Antigravity"),
                icon: "terminal.fill",
                tint: readyAgentsCount > 0 ? JoatTheme.accent : (macTerminal.configured ? JoatTheme.amber : .secondary)
            ) {
                selectedTab = "agents"
            }
        }
    }

    private var pairingGuideCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            Label("Direct Enterprise G2 Setup", systemImage: "eyeglasses")
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(JoatTheme.accent)

            Step(n: 1, "Import your com.joat.brain.licenses.json file from the Even Realities Enterprise Portal.")
            Step(n: 2, "Wake your G2 glasses and tap Scan for G2 Glasses in Enterprise G2 settings.")
            Step(n: 3, "Tap Connect once both Left and Right temples appear (no Even Realities app needed).")

            Button {
                showEnterpriseGlassesSheet = true
            } label: {
                Label("Open Enterprise G2 Setup", systemImage: "slider.horizontal.3")
                    .font(.footnote.weight(.semibold))
                    .frame(maxWidth: .infinity)
            }
            .buttonStyle(.borderedProminent)
            .tint(JoatTheme.accent)
            .padding(.top, 4)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .joatCardContainer(cornerRadius: 16, padding: 14)
    }

    private func permissionsBanner(_ missing: [Permissions.Item]) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 8) {
                Image(systemName: "hand.raised.circle.fill")
                    .foregroundStyle(JoatTheme.amber)
                Text("Permissions Needed")
                    .font(.subheadline.weight(.semibold))
            }

            ForEach(missing) { item in
                HStack(spacing: 12) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(item.name)
                            .font(.subheadline.weight(.medium))
                        Text(item.why)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                    Button(item.state == .denied ? "Settings" : "Allow") {
                        Task { await permissions.fix(item) }
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(JoatTheme.accent)
                    .controlSize(.small)
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .joatCardContainer(cornerRadius: 16, padding: 14)
    }

    private func settingsRow(_ title: String, icon: String) -> some View {
        HStack(spacing: 12) {
            Image(systemName: icon).foregroundStyle(.tint)
            Text(title).font(.headline)
            Spacer()
            Image(systemName: "chevron.right").foregroundStyle(.secondary)
        }
        .padding()
        .background(.thinMaterial, in: RoundedRectangle(cornerRadius: 16))
    }

    private var aiAndVoiceSettingsCard: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("AI & Voice Settings")
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(.secondary)

            VStack(spacing: 0) {
                HStack {
                    Label("Assistant Engine", systemImage: "cpu")
                        .font(.subheadline)
                    Spacer()
                    Picker("Assistant Engine", selection: $onPhoneAI.engineChoice) {
                        ForEach(AssistantEngineChoice.allCases) { choice in
                            Text(choice.title).tag(choice)
                        }
                    }
                    .labelsHidden()
                }
                .padding(.vertical, 10)

                Divider()

                HStack {
                    Label("Gemini Model", systemImage: "sparkles")
                        .font(.subheadline)
                    Spacer()
                    Picker("Gemini Model", selection: $onPhoneAI.geminiModel) {
                        ForEach(onPhoneAI.geminiModels) { option in
                            Text(option.title).tag(option.id)
                        }
                    }
                    .labelsHidden()
                }
                .padding(.vertical, 10)

                Divider()

                Button {
                    keySheetTarget = .gemini
                } label: {
                    HStack {
                        Label(
                            onPhoneAI.geminiConfigured ? "Rotate Gemini API Key…" : "Set Gemini API Key…",
                            systemImage: "key.fill"
                        )
                        .font(.subheadline)
                        .foregroundStyle(.primary)
                        Spacer()
                        JoatStatusPill(
                            label: onPhoneAI.geminiConfigured ? "Saved" : "Not Set",
                            color: onPhoneAI.geminiConfigured ? JoatTheme.accent : .secondary,
                            icon: onPhoneAI.geminiConfigured ? "checkmark" : nil
                        )
                        Image(systemName: "chevron.right")
                            .font(.caption2.weight(.bold))
                            .foregroundStyle(.tertiary)
                    }
                    .padding(.vertical, 10)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)

                Divider()

                Button {
                    keySheetTarget = .claude
                } label: {
                    HStack {
                        Label(
                            onPhoneAI.claudeConfigured ? "Rotate Claude API Key…" : "Set Claude API Key…",
                            systemImage: "key.horizontal.fill"
                        )
                        .font(.subheadline)
                        .foregroundStyle(.primary)
                        Spacer()
                        JoatStatusPill(
                            label: onPhoneAI.claudeConfigured ? "Saved" : "Not Set",
                            color: onPhoneAI.claudeConfigured ? JoatTheme.accent : .secondary,
                            icon: onPhoneAI.claudeConfigured ? "checkmark" : nil
                        )
                        Image(systemName: "chevron.right")
                            .font(.caption2.weight(.bold))
                            .foregroundStyle(.tertiary)
                    }
                    .padding(.vertical, 10)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)

                Divider()

                Toggle(
                    isOn: Binding(
                        get: { aiSettings.spokenReplies },
                        set: { val in
                            aiSettings.spokenReplies = val
                            if voice.spokenReplies != val { voice.spokenReplies = val }
                        }
                    )
                ) {
                    Label("Speak replies in headphones", systemImage: "headphones")
                        .font(.subheadline)
                }
                .padding(.vertical, 10)

                Divider()

                Toggle(
                    isOn: Binding(
                        get: { navSettings.spokenDirections },
                        set: { val in
                            navSettings.spokenDirections = val
                            JOATRuntime.shared.brain?.navigation.spokenDirections = val
                        }
                    )
                ) {
                    Label("Spoken turn-by-turn cues", systemImage: "location.fill.viewfinder")
                        .font(.subheadline)
                }
                .padding(.vertical, 10)

                Divider()

                HStack {
                    Label("Default Travel Mode", systemImage: "figure.walk")
                        .font(.subheadline)
                    Spacer()
                    Picker("Default Travel Mode", selection: $navSettings.preferredMode) {
                        ForEach(NavFormatters.modeOrder, id: \.self) { mode in
                            Text(NavFormatters.modeDisplayTitle(mode)).tag(mode)
                        }
                    }
                    .labelsHidden()
                }
                .padding(.vertical, 10)

                Divider()

                HStack {
                    Label("Glasses Mic Mode", systemImage: "antenna.radiowaves.left.and.right")
                        .font(.subheadline)
                    Spacer()
                    Picker(
                        "Glasses Mic Mode",
                        selection: $micSettings.mode
                    ) {
                        ForEach(MicModeChoice.allCases) { mode in
                            Text(mode.title).tag(mode)
                        }
                    }
                    .labelsHidden()
                }
                .padding(.vertical, 10)


                Divider()

                Stepper(value: $aiSettings.followUpSeconds, in: 0...30, step: 1) {
                    HStack {
                        Label("Follow-up without “Hey JOAT”", systemImage: "waveform")
                            .font(.subheadline)
                        Spacer()
                        Text(aiSettings.followUpSeconds == 0 ? "Off" : "\(Int(aiSettings.followUpSeconds)) s")
                            .font(.subheadline.monospacedDigit())
                            .foregroundStyle(.secondary)
                    }
                }
                .padding(.vertical, 10)
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 4)
            .background(
                RoundedRectangle(cornerRadius: 16, style: .continuous)
                    .fill(JoatTheme.card)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 16, style: .continuous)
                    .strokeBorder(JoatTheme.cardBorder, lineWidth: 1)
            )
        }
    }

    private var notesNavigationAndPomodoroSettingsCard: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Notes & Focus Timer Settings")
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(.secondary)

            VStack(spacing: 0) {
                Toggle(isOn: $notesSettings.autoSavePages) {
                    VStack(alignment: .leading, spacing: 4) {
                        Label("Autosave notebook pages", systemImage: "arrow.down.doc")
                            .font(.subheadline)
                        Text(notesSettings.autoSavePages
                             ? "Save changes after two seconds of inactivity and when leaving a page."
                             : "Tap Save to update the page. Leaving keeps a separate draft on this device.")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                }
                .padding(.vertical, 10)

                Divider()

                Toggle(isOn: $notesSettings.autoSummarizeOnSave) {
                    Label("AI Summary on note/page save", systemImage: "sparkles.rectangle.stack")
                        .font(.subheadline)
                }
                .padding(.vertical, 10)

                Divider()

                HStack {
                    Label("Default Paper Template", systemImage: "doc.richtext")
                        .font(.subheadline)
                    Spacer()
                    Picker("Default Paper Template", selection: $notesSettings.defaultPaperTemplate) {
                        ForEach(PaperTemplate.allCases) { tmpl in
                            Text(tmpl.title).tag(tmpl.rawValue)
                        }
                    }
                    .labelsHidden()
                }
                .padding(.vertical, 10)

                Divider()

                Stepper(value: $pomodoroSettings.focusMinutes, in: 1...120, step: 5) {
                    HStack {
                        Label("Pomodoro Focus", systemImage: "timer")
                            .font(.subheadline)
                        Spacer()
                        Text("\(pomodoroSettings.focusMinutes) min")
                            .font(.subheadline.monospacedDigit())
                            .foregroundStyle(.secondary)
                    }
                }
                .padding(.vertical, 10)

                Divider()

                Stepper(value: $pomodoroSettings.shortBreakMinutes, in: 1...60, step: 1) {
                    HStack {
                        Label("Short Break", systemImage: "cup.and.saucer")
                            .font(.subheadline)
                        Spacer()
                        Text("\(pomodoroSettings.shortBreakMinutes) min")
                            .font(.subheadline.monospacedDigit())
                            .foregroundStyle(.secondary)
                    }
                }
                .padding(.vertical, 10)

                Divider()

                Stepper(value: $pomodoroSettings.longBreakMinutes, in: 5...90, step: 5) {
                    HStack {
                        Label("Long Break", systemImage: "figure.cooldown")
                            .font(.subheadline)
                        Spacer()
                        Text("\(pomodoroSettings.longBreakMinutes) min")
                            .font(.subheadline.monospacedDigit())
                            .foregroundStyle(.secondary)
                    }
                }
                .padding(.vertical, 10)

                Divider()

                Stepper(value: $pomodoroSettings.blocksPerSet, in: 1...12, step: 1) {
                    HStack {
                        Label("Focus Blocks per Set", systemImage: "square.grid.2x2")
                            .font(.subheadline)
                        Spacer()
                        Text("\(pomodoroSettings.blocksPerSet)")
                            .font(.subheadline.monospacedDigit())
                            .foregroundStyle(.secondary)
                    }
                }
                .padding(.vertical, 10)
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 4)
            .background(
                RoundedRectangle(cornerRadius: 16, style: .continuous)
                    .fill(JoatTheme.card)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 16, style: .continuous)
                    .strokeBorder(JoatTheme.cardBorder, lineWidth: 1)
            )
        }
    }
}

struct HomeRemindersCard: View {
    @ObservedObject var reminders: Reminders
    let openReminders: () -> Void

    var body: some View {
        let open = reminders.openRecordsSnapshot
        let now = Date()
        let today = Calendar.current.startOfDay(for: now)
        let overdueCount = open.filter { r in
            guard let d = r.dueDate else { return false }
            return r.hasTime ? d < now : d < today
        }.count
        let armedCount = reminders.armedDueCount

        Button(action: openReminders) {
            HStack(alignment: .center, spacing: 12) {
                ZStack {
                    RoundedRectangle(cornerRadius: 11, style: .continuous)
                        .fill((overdueCount > 0 ? Color.orange : JoatTheme.accent).opacity(0.16))
                        .frame(width: 40, height: 40)
                    Image(systemName: "checklist")
                        .font(.system(size: 17, weight: .bold))
                        .foregroundStyle(overdueCount > 0 ? Color.orange : JoatTheme.accent)
                }

                VStack(alignment: .leading, spacing: 3) {
                    HStack(spacing: 6) {
                        Text("Reminders")
                            .font(.subheadline.weight(.bold))
                            .foregroundStyle(.primary)
                        if overdueCount > 0 {
                            JoatStatusPill(label: "\(overdueCount) overdue", color: .orange)
                        } else if armedCount > 0 {
                            JoatStatusPill(label: "\(armedCount) G2 alert\(armedCount == 1 ? "" : "s")", color: JoatTheme.accent)
                        }
                    }
                    Text(open.isEmpty ? "No open reminders · synced with Even G2" : "\(open.count) open reminder\(open.count == 1 ? "" : "s") synced with Even G2")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }

                Spacer(minLength: 4)

                Image(systemName: "chevron.right")
                    .font(.caption.weight(.bold))
                    .foregroundStyle(.secondary)
            }
            .padding(15)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(
                RoundedRectangle(cornerRadius: 18, style: .continuous)
                    .fill(JoatTheme.heroGradient)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 18, style: .continuous)
                    .strokeBorder(JoatTheme.heroBorder, lineWidth: 1)
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}

struct RemindersInspectorView: View {
    @ObservedObject var reminders: Reminders

    var body: some View {
        List {
            Section("Open Reminders (\(reminders.openRecordsSnapshot.count))") {
                if reminders.openRecordsSnapshot.isEmpty {
                    Text("No open reminders.")
                        .foregroundStyle(.secondary)
                } else {
                    ForEach(reminders.openRecordsSnapshot) { item in
                        HStack(alignment: .center, spacing: 10) {
                            Button {
                                Task { await reminders.completeFromPhone(id: item.id) }
                            } label: {
                                Image(systemName: "circle")
                                    .foregroundStyle(JoatTheme.accent)
                            }
                            .buttonStyle(.plain)

                            VStack(alignment: .leading, spacing: 2) {
                                Text(item.title)
                                    .font(.body)
                                HStack(spacing: 6) {
                                    Text(item.listTitle)
                                    if let d = item.dueDate {
                                        Text("·")
                                        Text(item.hasTime ? Reminders.displayShort(d) : d.formatted(date: .abbreviated, time: .omitted))
                                    } else {
                                        Text("· No date")
                                    }
                                }
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                if let notes = item.notes?.trimmingCharacters(in: .whitespacesAndNewlines), !notes.isEmpty {
                                    Text(notes)
                                        .font(.caption2)
                                        .foregroundStyle(.secondary)
                                        .lineLimit(2)
                                }
                            }
                            Spacer()
                        }
                        .swipeActions(edge: .trailing) {
                            Button(role: .destructive) {
                                Task { await reminders.deleteFromPhone(id: item.id) }
                            } label: {
                                Label("Delete", systemImage: "trash")
                            }
                            Button {
                                Task { await reminders.snoozeFromPhone(id: item.id, minutes: 15) }
                            } label: {
                                Label("+15m", systemImage: "clock.arrow.circlepath")
                            }
                            .tint(.orange)
                        }
                    }
                }
            }
        }
        .navigationTitle("Reminders")
        .task {
            await reminders.reloadPanel()
        }
    }
}

struct HomeNavigationCard: View {
    @ObservedObject var navigation: Navigation
    let openNavigation: () -> Void

    @ObservedObject private var navSettings = JOATSettings.shared.navigation
    @State private var launchFeedback: String?

    private var preferredMode: String { navSettings.preferredMode }

    var body: some View {
        if let active = navigation.activeSummary {
            activeCard(active)
        } else {
            idleCard
        }
    }

    private func activeCard(_ active: Navigation.ActiveRouteSummary) -> some View {
        let metrics = [
            NavFormatters.eta(active.etaMinutes),
            NavFormatters.distance(active.remainingM),
        ].compactMap { $0 }.joined(separator: " · ")

        return VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 8) {
                JoatStatusPill(
                    label: NavFormatters.modeDisplayTitle(active.mode),
                    color: JoatTheme.accent,
                    icon: NavFormatters.modeIcon(active.mode)
                )
                if !metrics.isEmpty {
                    JoatStatusPill(label: metrics, color: JoatTheme.accent)
                }
                Spacer()
                Button(role: .destructive) {
                    navigation.stopFromPhone()
                } label: {
                    Label("Stop", systemImage: "stop.fill")
                        .font(.caption.weight(.semibold))
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
            }

            Button(action: openNavigation) {
                HStack(alignment: .center, spacing: 12) {
                    ZStack {
                        RoundedRectangle(cornerRadius: 11, style: .continuous)
                            .fill(JoatTheme.accent.opacity(0.16))
                            .frame(width: 40, height: 40)
                        Image(systemName: NavFormatters.maneuverIcon(for: active.maneuver, arrived: active.arrived))
                            .font(.system(size: 17, weight: .bold))
                            .foregroundStyle(JoatTheme.accent)
                    }

                    VStack(alignment: .leading, spacing: 3) {
                        Text(active.destinationLabel)
                            .font(.subheadline.weight(.bold))
                            .foregroundStyle(.primary)
                            .lineLimit(1)
                        Text(active.instruction.isEmpty ? "Active turn-by-turn guidance on Even G2" : active.instruction)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(2)
                    }

                    Spacer(minLength: 4)

                    Image(systemName: "chevron.right")
                        .font(.caption.weight(.bold))
                        .foregroundStyle(.secondary)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
        }
        .padding(15)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: 18, style: .continuous)
                .fill(JoatTheme.heroGradient)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 18, style: .continuous)
                .strokeBorder(JoatTheme.heroBorder, lineWidth: 1)
        )
    }

    private var idleCard: some View {
        let placesCount = navigation.places.count
        let summaryText = placesCount == 0
            ? "Apple Maps search, saved places & route map on your glasses"
            : "\(placesCount) saved \(placesCount == 1 ? "place" : "places") · Walk, Cycle, or Drive"

        return VStack(alignment: .leading, spacing: 12) {
            Button(action: openNavigation) {
                HStack(alignment: .center, spacing: 12) {
                    ZStack {
                        RoundedRectangle(cornerRadius: 11, style: .continuous)
                            .fill(JoatTheme.accent.opacity(0.14))
                            .frame(width: 38, height: 38)
                        Image(systemName: "location.north.line.fill")
                            .font(.system(size: 16, weight: .semibold))
                            .foregroundStyle(JoatTheme.accent)
                    }

                    VStack(alignment: .leading, spacing: 2) {
                        Text("Navigation & Places")
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(.primary)
                        Text(summaryText)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }

                    Spacer(minLength: 6)

                    HStack(spacing: 4) {
                        Text("Open Map & Places")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(JoatTheme.accent)
                        Image(systemName: "chevron.right")
                            .font(.caption2.weight(.bold))
                            .foregroundStyle(JoatTheme.accent)
                    }
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            if !navigation.places.isEmpty {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 8) {
                        ForEach(Array(navigation.places.prefix(3))) { place in
                            Button {
                                quickLaunch(place)
                            } label: {
                                HStack(spacing: 6) {
                                    Image(systemName: NavFormatters.placeIcon(for: place.name))
                                        .font(.system(size: 11, weight: .semibold))
                                        .foregroundStyle(JoatTheme.accent)
                                    Text(place.name)
                                        .font(.caption.weight(.semibold))
                                        .foregroundStyle(.primary)
                                        .lineLimit(1)
                                    Image(systemName: NavFormatters.modeIcon(preferredMode))
                                        .font(.system(size: 10, weight: .semibold))
                                        .foregroundStyle(.secondary)
                                }
                                .padding(.horizontal, 11)
                                .padding(.vertical, 7)
                                .background(
                                    Capsule()
                                        .fill(JoatTheme.surface)
                                )
                                .overlay(
                                    Capsule()
                                        .strokeBorder(JoatTheme.cardBorder, lineWidth: 1)
                                )
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }
            }

            if let launchFeedback, !launchFeedback.isEmpty {
                HStack(spacing: 6) {
                    Image(systemName: "info.circle.fill")
                        .font(.caption)
                        .foregroundStyle(JoatTheme.amber)
                    Text(launchFeedback)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Spacer()
                    Button("Open") {
                        self.launchFeedback = nil
                        openNavigation()
                    }
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(JoatTheme.accent)
                    .buttonStyle(.plain)
                }
            }
        }
        .joatCardContainer(cornerRadius: 18, padding: 14)
    }

    private func quickLaunch(_ place: SavedPlace) {
        let candidate: NavCandidate?
        if let lat = place.latitude, let lon = place.longitude, NavPoint(lat, lon).isValid {
            candidate = NavCandidate(
                choiceId: "place:\(place.id)",
                label: place.name,
                address: place.address ?? "Saved place",
                point: NavPoint(lat, lon)
            )
        } else {
            candidate = nil
        }
        if let err = navigation.startFromPhone(destination: place.name, candidate: candidate, mode: preferredMode) {
            launchFeedback = err
        } else {
            launchFeedback = nil
        }
    }
}

private struct MacMessagesMetricTile: View {
    @ObservedObject var macMessages: MacMessages

    var body: some View {
        let statusValue = macMessages.reachable
            ? "iMessage Relay · Live"
            : (macMessages.configured ? "iMessage Relay · Standby" : "Not linked")
        let detailText = macMessages.hostLabel.map { "No Shortcuts · \($0)" }
            ?? (macMessages.configured ? "Direct Mac Relay · No Shortcuts" : "Agents → Pair Mac")
        let tintColor: Color = macMessages.reachable
            ? JoatTheme.accent
            : (macMessages.configured ? JoatTheme.amber : .secondary)

        JoatMetricTile(
            title: "Mac Messages",
            value: statusValue,
            detail: detailText,
            icon: "message.fill",
            tint: tintColor
        )
    }
}

private enum OnPhoneKeyKind: String, Identifiable {
    case gemini
    case claude

    var id: String { rawValue }

    var providerTitle: String {
        switch self {
        case .gemini: return "Gemini"
        case .claude: return "Claude"
        }
    }

    var placeholder: String {
        switch self {
        case .gemini: return "Paste Google AI Studio API key"
        case .claude: return "Paste Anthropic API key"
        }
    }

    var footer: String {
        switch self {
        case .gemini:
            return "Saved write-only in iOS Keychain (com.joat.brain.ai) for sub-second Gemini 3.5 Flash Lite streaming and handwriting OCR."
        case .claude:
            return "Saved write-only in iOS Keychain (com.joat.brain.ai) for direct on-phone Claude streaming, summaries, and AI cues."
        }
    }
}

private struct OnPhoneAPIKeySheet: View {
    let kind: OnPhoneKeyKind
    @ObservedObject var onPhoneAI: OnPhoneAI

    @State private var enteredKey = ""
    @State private var errorText: String?
    @Environment(\.dismiss) private var dismiss

    private var isConfigured: Bool {
        switch kind {
        case .gemini: return onPhoneAI.geminiConfigured
        case .claude: return onPhoneAI.claudeConfigured
        }
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    SecureField(kind.placeholder, text: $enteredKey)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                } header: {
                    Text("\(kind.providerTitle) API Key")
                } footer: {
                    Text(kind.footer)
                }

                if isConfigured {
                    Section {
                        Button(role: .destructive) {
                            switch kind {
                            case .gemini: onPhoneAI.clearGeminiKey()
                            case .claude: onPhoneAI.clearClaudeKey()
                            }
                            dismiss()
                        } label: {
                            Label("Clear Keychain Override", systemImage: "trash")
                        }
                    }
                }

                if let errorText, !errorText.isEmpty {
                    Section {
                        Text(errorText)
                            .font(.footnote)
                            .foregroundStyle(JoatTheme.amber)
                    }
                }
            }
            .navigationTitle("\(kind.providerTitle) Key")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save") {
                        let ok: Bool
                        switch kind {
                        case .gemini: ok = onPhoneAI.setGeminiKey(enteredKey)
                        case .claude: ok = onPhoneAI.setClaudeKey(enteredKey)
                        }
                        if ok {
                            enteredKey = ""
                            dismiss()
                        } else {
                            errorText = "Could not save the API key in Keychain."
                        }
                    }
                    .fontWeight(.semibold)
                    .disabled(enteredKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }
        }
        .tint(JoatTheme.accent)
    }
}

private struct OnPhoneAISettingsSheet: View {
    @ObservedObject var onPhoneAI: OnPhoneAI
    @State private var keyTarget: OnPhoneKeyKind?
    @State private var customModelDraft = ""
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    Picker("Engine", selection: $onPhoneAI.engineChoice) {
                        ForEach(AssistantEngineChoice.allCases) { choice in
                            Text(choice.title).tag(choice)
                        }
                    }
                    LabeledContent("Active Provider", value: onPhoneAI.activeProviderSummary)
                    LabeledContent("Apple Intelligence", value: onPhoneAI.appleStatusSummary)
                } header: {
                    Text("Assistant Routing")
                } footer: {
                    Text("Auto runs directly on this iPhone using Apple's built-in on-device model first (falling back to an on-phone Gemini or Claude key if set). JOAT never routes assistant turns to your Mac unless you explicitly choose Mac (/agent Relay).")
                }

                Section {
                    Picker("Model", selection: $onPhoneAI.geminiModel) {
                        ForEach(onPhoneAI.geminiModels) { option in
                            VStack(alignment: .leading, spacing: 2) {
                                Text(option.title)
                                Text(option.subtitle)
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                            .tag(option.id)
                        }
                    }

                    HStack(spacing: 8) {
                        TextField("Custom model ID (e.g. gemini-4-hydrogen)", text: $customModelDraft)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                            .font(.subheadline.monospaced())
                        Button("Use") {
                            if onPhoneAI.setCustomGeminiModel(customModelDraft) {
                                customModelDraft = ""
                            }
                        }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.small)
                        .disabled(GeminiLink.normalizeModelId(customModelDraft) == nil)
                    }

                    if onPhoneAI.geminiConfigured {
                        Button {
                            Task { await onPhoneAI.refreshGeminiModels() }
                        } label: {
                            HStack {
                                Label(
                                    onPhoneAI.refreshingGeminiModels ? "Refreshing Gemini Models…" : "Refresh Models from Google AI",
                                    systemImage: "arrow.clockwise"
                                )
                                Spacer()
                                if onPhoneAI.refreshingGeminiModels {
                                    ProgressView()
                                        .controlSize(.small)
                                }
                            }
                        }
                        .disabled(onPhoneAI.refreshingGeminiModels)
                    }
                } header: {
                    Text("Gemini Model")
                } footer: {
                    Text("Used for JOAT voice turns, tool calling, post-close note summaries, and handwriting OCR. Gemini 3.5 Flash Lite uses minimal thinking for lowest latency; Gemini 4 models use low-thinking 1M-context reasoning.")
                }

                Section("On-Phone Keychain Keys") {
                    Button {
                        keyTarget = .gemini
                    } label: {
                        HStack {
                            Label(
                                onPhoneAI.geminiConfigured ? "Rotate Gemini API Key…" : "Set Gemini API Key…",
                                systemImage: "key.fill"
                            )
                            Spacer()
                            if onPhoneAI.geminiConfigured {
                                JoatStatusPill(label: "Saved", color: JoatTheme.accent, icon: "checkmark")
                            }
                        }
                    }

                    Button {
                        keyTarget = .claude
                    } label: {
                        HStack {
                            Label(
                                onPhoneAI.claudeConfigured ? "Rotate Claude API Key…" : "Set Claude API Key…",
                                systemImage: "key.horizontal.fill"
                            )
                            Spacer()
                            if onPhoneAI.claudeConfigured {
                                JoatStatusPill(label: "Saved", color: JoatTheme.accent, icon: "checkmark")
                            }
                        }
                    }
                }
            }
            .navigationTitle("On-Phone AI")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
                }
            }
            .sheet(item: $keyTarget) { kind in
                OnPhoneAPIKeySheet(kind: kind, onPhoneAI: onPhoneAI)
            }
        }
        .tint(JoatTheme.accent)
    }
}

// MARK: - Notes (Adaptive SplitView + Pages / Voice / Prep)

enum NotesSelection: Hashable, Identifiable {
    case page(String)
    case voice(String)
    case prep(String)

    var id: String {
        switch self {
        case .page(let id): return "page:\(id)"
        case .voice(let id): return "voice:\(id)"
        case .prep(let id): return "prep:\(id)"
        }
    }
}

private struct CompactPageTarget: Identifiable {
    let id = UUID()
    let noteId: String?
    let typed: String
}

@MainActor
private enum PageThumbnailCache {
    private static var entries: [String: UIImage] = [:]

    static func thumbnail(for note: QuickNotes.VoiceNote) -> UIImage? {
        let key = "\(note.id)|\(note.updated.timeIntervalSince1970)|\(note.typed?.hashValue ?? 0)"
        if let cached = entries[key] {
            return cached
        }
        let img = PageStore.pagePreview(id: note.id, typed: note.typed ?? "")
        if let img {
            if entries.count > 48 {
                entries.removeAll(keepingCapacity: true)
            }
            entries[key] = img
        }
        return img
    }
}

/// The phone and the lenses control the same capture. Keep partial words out
/// of NotesModel so each speech update doesn't reload the notebook editor.
private struct QuickNoteSessionRow: View {
    let reloadSavedNotes: () -> Void
    @State private var live: QuickNotes.LiveSnapshot?
    @State private var showing = false
    @State private var working = false
    @State private var receipt = ""
    @ObservedObject private var settings = JOATSettings.shared.notes

    private func refresh() {
        let next = JOATRuntime.shared.brain?.quickNotes.liveSnapshot
        if live?.id != next?.id {
            if live != nil { reloadSavedNotes() }
            if next != nil { receipt = "" }
        }
        if live != next { live = next }
    }

    private func perform(_ action: String, id: String?) {
        guard !working else { return }
        guard let notes = JOATRuntime.shared.brain?.quickNotes else {
            receipt = "Quick Notes is still starting. Try again in a moment."
            return
        }
        working = true
        receipt = ""
        Task { @MainActor in
            let result = await notes.controlFromPhone(action, sessionID: id)
            refresh()
            if live == nil || live?.id == id { receipt = result }
            working = false
        }
    }

    private func status(_ note: QuickNotes.LiveSnapshot) -> String {
        if note.discardPending { return "Waiting for discard confirmation" }
        if note.saving { return "Finishing audio…" }
        if note.holding { return "Hold to talk active" }
        if !note.recording { return "Paused" }
        let mic = note.micSource == "phone" ? "iPhone" : "Glasses"
        return note.stalled ? "Waiting for audio · \(mic)" : "Recording · \(mic)"
    }

    var body: some View {
        Button {
            refresh()
            receipt = ""
            showing = true
        } label: {
            HStack(spacing: 12) {
                Image(systemName: live?.recording == true ? "waveform.circle.fill" : "waveform.circle")
                    .font(.title).foregroundStyle(JoatTheme.accent)
                VStack(alignment: .leading, spacing: 3) {
                    Text(live?.title ?? "Quick Notes").font(.headline).foregroundStyle(.primary).lineLimit(1)
                    Text(live.map(status) ?? "Record a conversation or review settings")
                        .font(.subheadline).foregroundStyle(.secondary)
                }
                Spacer()
                Image(systemName: "chevron.right").font(.caption.bold()).foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier("quickNote.session")
        .onAppear { refresh() }
        .onReceive(NotificationCenter.default.publisher(for: QuickNotes.liveChangedNotification)) { _ in refresh() }
        .sheet(isPresented: $showing) {
            NavigationStack {
                List {
                    if let note = live {
                        Section {
                            Text(note.title).font(.headline)
                            Label(status(note), systemImage: note.recording ? "waveform" : "pause.circle")
                                .foregroundStyle(note.stalled ? Color.orange : JoatTheme.accent)
                            HStack {
                                Button(note.recording ? "Pause" : "Resume") {
                                    perform(note.recording ? "pause" : "resume", id: note.id)
                                }
                                .buttonStyle(.bordered)
                                Spacer()
                                Button("Save") { perform("stop", id: note.id) }
                                    .buttonStyle(.borderedProminent)
                            }
                            .disabled(working || note.saving || note.holding || note.discardPending)
                        }
                        if settings.aiCuesEnabled && !note.cues.isEmpty {
                            Section("AI cues") {
                                ForEach(note.cues.indices.reversed(), id: \.self) { i in
                                    Text(note.cues[i]).textSelection(.enabled)
                                }
                            }
                        }
                        Section("Live transcript") {
                            if note.transcript.isEmpty {
                                Text("No words captured yet.").foregroundStyle(.secondary)
                            } else {
                                ScrollView {
                                    Text(note.transcript).textSelection(.enabled)
                                        .frame(maxWidth: .infinity, alignment: .leading)
                                }
                                .defaultScrollAnchor(.bottom)
                                .defaultScrollAnchor(.top, for: .alignment)
                                .frame(height: 250)
                                .id(note.id)
                            }
                        }
                    } else {
                        Section {
                            Button { perform("start", id: nil) } label: {
                                Label("Start Quick Note", systemImage: "record.circle")
                            }
                            .disabled(working)
                            .accessibilityIdentifier("quickNote.start")
                        } footer: {
                            Text("Use the same conversation on your iPhone and glasses. Closing this window keeps the recording open.")
                        }
                    }
                    if working { ProgressView() }
                    if !receipt.isEmpty { Text(receipt).font(.callout).accessibilityIdentifier("quickNote.receipt") }
                    NavigationLink { QuickNotePreferences() } label: {
                        Label("Conversation settings", systemImage: "slider.horizontal.3")
                    }
                }
                .navigationTitle("Quick Notes")
                .navigationBarTitleDisplayMode(.inline)
                .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { showing = false } } }
            }
            .onAppear { refresh() }
        }
    }
}

struct NotesView: View {
    @ObservedObject var model: NotesModel
    @ObservedObject private var prep = JOATRuntime.shared.prep
    @ObservedObject private var notesSettings = JOATSettings.shared.notes
    @Binding var filter: NotesFilter
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    @Environment(\.verticalSizeClass) private var verticalSizeClass

    private var usesSplitLayout: Bool {
        Self.shouldUseSplitLayout(horizontal: horizontalSizeClass, vertical: verticalSizeClass)
    }

    @State private var columnVisibility: NavigationSplitViewVisibility = .all
    @State private var searchQuery = ""
    @State private var selection: NotesSelection?
    @State private var compactPath: [NotesSelection] = []
    @State private var compactPageTarget: CompactPageTarget?
    @State private var editingTextNote: QuickNotes.TextNote?
    @State private var showingRecentlyDeleted = false
    @State private var trashUndoToast: TrashUndoToast?

    private struct TrashUndoToast: Identifiable, Equatable {
        enum Kind: Equatable {
            case quickNote(String)
            case prepNote(String)
        }
        let id = UUID()
        let title: String
        let kind: Kind
    }

    private var totalTrashedCount: Int {
        model.trashedVoice.count + model.trashedText.count + prep.trashedNotes.count
    }

    init(model: NotesModel, filter: Binding<NotesFilter> = .constant(.all)) {
        self.model = model
        self._filter = filter
    }

    private var filteredVoiceNotes: [QuickNotes.VoiceNote] {
        let base: [QuickNotes.VoiceNote]
        switch filter {
        case .all:
            base = model.voice
        case .pages:
            base = model.voice.filter { $0.page == true }
        case .voice:
            base = model.voice.filter { $0.page != true }
        case .prep:
            return []
        }
        let q = searchQuery.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !q.isEmpty else { return base }
        return base.filter { n in
            n.title.lowercased().contains(q)
                || (n.summary?.lowercased().contains(q) == true)
                || n.paragraphs.contains(where: { $0.lowercased().contains(q) })
                || n.keyPoints.contains(where: { $0.lowercased().contains(q) })
                || n.todos.contains(where: { $0.lowercased().contains(q) })
        }
    }

    private var filteredTextNotes: [QuickNotes.TextNote] {
        guard filter == .all || filter == .voice else { return [] }
        let q = searchQuery.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !q.isEmpty else { return model.text }
        return model.text.filter { $0.text.lowercased().contains(q) || $0.summary?.lowercased().contains(q) == true }
    }

    private var filteredPrepNotes: [Prep.Note] {
        let q = searchQuery.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !q.isEmpty else { return prep.notes }
        return prep.notes.filter { note in
            note.title.lowercased().contains(q)
                || note.summary.lowercased().contains(q)
                || note.points.contains(where: { $0.lowercased().contains(q) })
                || note.items.contains(where: { $0.title.lowercased().contains(q) || $0.text.lowercased().contains(q) })
        }
    }

    var body: some View {
        Group {
            if usesSplitLayout && compactPageTarget == nil {
                splitLayout
            } else {
                compactLayout
            }
        }
        .fullScreenCover(item: $compactPageTarget) { target in
            PageEditorView(
                noteId: target.noteId,
                typed: target.typed,
                drawing: target.noteId.map(PageStore.load) ?? PKDrawing(),
                embedded: false
            ) { savedId in
                model.reload()
                if let savedId {
                    selection = .page(savedId)
                }
            }
        }
        .sheet(item: $editingTextNote) { textNote in
            TextNoteEditorSheet(note: textNote) { updatedText in
                guard let notes = JOATRuntime.shared.brain?.quickNotes else { return "Notes is unavailable. Try again." }
                if let problem = notes.commitTextEdit(textNote, draft: updatedText) { return problem }
                model.reload()
                return nil
            }
        }
        .sheet(isPresented: $showingRecentlyDeleted) {
            RecentlyDeletedNotesSheet(model: model, prep: prep)
        }
        .overlay(alignment: .bottom) {
            if let toast = trashUndoToast {
                HStack(spacing: 12) {
                    Image(systemName: "trash")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.secondary)
                    Text("Moved “\(toast.title)” to Recently Deleted")
                        .font(.footnote.weight(.medium))
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                    Spacer(minLength: 4)
                    Button("Undo") {
                        undoSoftDelete(toast)
                    }
                    .font(.footnote.weight(.bold))
                    .foregroundStyle(JoatTheme.accent)
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 11)
                .background(.ultraThinMaterial, in: Capsule())
                .overlay(
                    Capsule()
                        .strokeBorder(JoatTheme.cardBorder, lineWidth: 1)
                )
                .shadow(color: .black.opacity(0.16), radius: 10, y: 4)
                .padding(.horizontal, 18)
                .padding(.bottom, 16)
                .transition(.move(edge: .bottom).combined(with: .opacity))
            }
        }
        #if DEBUG
        .onReceive(NotificationCenter.default.publisher(for: Notebook.debugOpen)) { note in
            let requestedId = note.object as? String
            let existingTyped = requestedId.flatMap { id in model.voice.first(where: { $0.id == id })?.typed } ?? ""
            if usesSplitLayout, let requestedId {
                selection = .page(requestedId)
            } else {
                compactPageTarget = CompactPageTarget(noteId: requestedId, typed: existingTyped)
            }
        }
        #endif
        .onAppear {
            recoverAndReload()
            syncRegularSelectionIfNeeded()
            #if DEBUG
            NotesView.debugSeedInsightsOnce()
            #endif
        }
        // Rows show "Reading handwriting…" / "Summarizing…" and the new summary as they land.
        .onReceive(NotificationCenter.default.publisher(for: QuickNotes.insightsChangedNotification)) { _ in model.reload() }
        .onReceive(NotificationCenter.default.publisher(for: Notebook.readingChangedNotification)) { _ in model.reload() }
        .onChange(of: filter) { _, _ in
            syncRegularSelectionIfNeeded()
        }
        .onChange(of: searchQuery) { _, _ in
            syncRegularSelectionIfNeeded()
        }
        .onChange(of: model.voice.count) { _, _ in
            syncRegularSelectionIfNeeded()
        }
        .onChange(of: prep.notes.count) { _, _ in
            syncRegularSelectionIfNeeded()
        }
        .onChange(of: usesSplitLayout) { _, isSplit in
            if isSplit {
                if selection == nil, let last = compactPath.last {
                    selection = last
                }
                syncRegularSelectionIfNeeded()
            }
        }
    }

    // MARK: - Unfolded Duo Split View

    private var splitLayout: some View {
        NavigationSplitView(columnVisibility: $columnVisibility) {
            notesListContent(isSplit: true)
                .navigationTitle("Notes")
                .toolbar { notesToolbar(isSplit: true) }
                .searchable(
                    text: $searchQuery,
                    prompt: filter == .prep ? "Search prep folders" : "Search notes, pages & ink"
                )
                .refreshable { recoverAndReload() }
        } detail: {
            splitDetailPane
        }
    }

    @ViewBuilder
    private var splitDetailPane: some View {
        switch selection {
        case .page(let noteId):
            if let note = model.voice.first(where: { $0.id == noteId }) {
                PageEditorView(
                    noteId: noteId,
                    typed: note.typed ?? "",
                    drawing: PageStore.load(noteId),
                    embedded: true
                ) { _ in
                    model.reload()
                }
                .id(noteId)
            } else {
                emptyDetailPlaceholder
            }

        case .voice(let noteId):
            if model.voice.contains(where: { $0.id == noteId }) {
                NoteDetailView(noteId: noteId, model: model)
                    .id(noteId)
            } else {
                emptyDetailPlaceholder
            }

        case .prep(let prepId):
            if prep.notes.contains(where: { $0.id == prepId }) {
                PrepNoteView(noteId: prepId)
                    .id(prepId)
            } else {
                emptyDetailPlaceholder
            }

        case nil:
            emptyDetailPlaceholder
        }
    }

    @ViewBuilder
    private var emptyDetailPlaceholder: some View {
        if filter == .prep {
            ContentUnavailableView {
                Label("Select a Prep Folder", systemImage: "folder.badge.gearshape")
            } description: {
                Text("Choose a prep folder on the left or create one for live QuickNotes AI cues.")
            } actions: {
                Button {
                    let id = prep.create()
                    selection = .prep(id)
                } label: {
                    Label("New Prep Note", systemImage: "folder.badge.plus")
                }
                .buttonStyle(.borderedProminent)
                .tint(JoatTheme.accent)
            }
        } else {
            ContentUnavailableView {
                Label("Apple Pencil Notebook", systemImage: "pencil.and.scribble")
            } description: {
                Text("Select a page or voice note on the left, or start a fresh stationery page with Apple Pencil.")
            } actions: {
                Button {
                    createAndSelectNewPageInSplit()
                } label: {
                    Label("New Page", systemImage: "square.and.pencil")
                }
                .buttonStyle(.borderedProminent)
                .tint(JoatTheme.accent)
            }
        }
    }

    // MARK: - Compact Cover Stack

    private var compactLayout: some View {
        NavigationStack(path: $compactPath) {
            notesListContent(isSplit: false)
                .navigationTitle("Notes")
                .toolbar { notesToolbar(isSplit: false) }
                .searchable(
                    text: $searchQuery,
                    prompt: filter == .prep ? "Search prep folders" : "Search notes, pages & ink"
                )
                .refreshable { recoverAndReload() }
                .navigationDestination(for: NotesSelection.self) { item in
                    switch item {
                    case .voice(let noteId):
                        NoteDetailView(noteId: noteId, model: model)
                    case .prep(let prepId):
                        PrepNoteView(noteId: prepId)
                    case .page(let pageId):
                        NoteDetailView(noteId: pageId, model: model)
                    }
                }
        }
    }

    // MARK: - Shared List Body

    private func notesListContent(isSplit: Bool) -> some View {
        List {
            Section {
                Picker("Filter", selection: $filter) {
                    ForEach(NotesFilter.allCases) { item in
                        Text(item.rawValue).tag(item)
                    }
                }
                .pickerStyle(.segmented)
                .listRowInsets(EdgeInsets(top: 4, leading: 16, bottom: 8, trailing: 16))
                .listRowBackground(Color.clear)
                .listRowSeparator(.hidden)
            }

            if (filter == .all || filter == .voice) && searchQuery.isEmpty {
                Section {
                    QuickNoteSessionRow { model.reload() }
                        .listRowBackground(JoatTheme.card)
                }
            }

            if filter == .prep {
                prepSections(isSplit: isSplit)
            } else {
                notesAndPagesSections(isSplit: isSplit)
            }

            if totalTrashedCount > 0 {
                Section {
                    Button {
                        showingRecentlyDeleted = true
                    } label: {
                        HStack(spacing: 10) {
                            Image(systemName: "trash")
                                .foregroundStyle(.secondary)
                            Text("Recently Deleted")
                                .foregroundStyle(.primary)
                            Spacer()
                            Text("\(totalTrashedCount)")
                                .font(.subheadline.monospacedDigit())
                                .foregroundStyle(.secondary)
                            Image(systemName: "chevron.right")
                                .font(.caption2.weight(.bold))
                                .foregroundStyle(.tertiary)
                        }
                    }
                    .listRowBackground(JoatTheme.card)
                } footer: {
                    Text("Deleted notes, pages, and prep folders remain recoverable here for 30 days.")
                }
            }
        }
        .listStyle(.insetGrouped)
        .scrollContentBackground(.hidden)
        .background(JoatTheme.surface.ignoresSafeArea())
    }

    @ViewBuilder
    private func notesAndPagesSections(isSplit: Bool) -> some View {
        let voices = filteredVoiceNotes
        let texts = filteredTextNotes

        if voices.isEmpty && texts.isEmpty {
            Section {
                VStack(spacing: 12) {
                    Image(systemName: filter == .pages ? "pencil.and.scribble" : (filter == .voice ? "waveform" : "note.text"))
                        .font(.system(size: 30))
                        .foregroundStyle(JoatTheme.accent)
                    Text(emptyNotesTitle)
                        .font(.subheadline.weight(.semibold))
                    Text("Tap New Page to write or type, or start a Quick Note from your iPhone or glasses.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 28)
                .listRowBackground(Color.clear)
            }
        }

        if !voices.isEmpty {
            Section(filter == .pages ? "Notebook Pages" : (filter == .voice ? "Voice Notes" : "Saved Notes & Pages")) {
                ForEach(voices) { n in
                    if n.page == true {
                        Button {
                            if isSplit {
                                selection = .page(n.id)
                            } else {
                                selection = .page(n.id)
                                compactPageTarget = CompactPageTarget(noteId: n.id, typed: n.typed ?? "")
                            }
                        } label: {
                            NotebookPageCardView(
                                note: n,
                                isSelected: isSplit && selection == .page(n.id)
                            )
                        }
                        .buttonStyle(.plain)
                        .listRowInsets(EdgeInsets(top: 8, leading: 12, bottom: 8, trailing: 12))
                        .listRowBackground(
                            isSplit && selection == .page(n.id)
                                ? JoatTheme.accent.opacity(0.12)
                                : JoatTheme.card
                        )
                        .swipeActions(edge: .trailing, allowsFullSwipe: false) {
                            Button(role: .destructive) {
                                deleteVoiceNote(n.id, title: n.title)
                            } label: {
                                Label("Delete", systemImage: "trash")
                            }
                        }
                    } else if isSplit {
                        Button {
                            selection = .voice(n.id)
                        } label: {
                            VoiceNoteRowView(note: n)
                        }
                        .buttonStyle(.plain)
                        .listRowBackground(
                            selection == .voice(n.id)
                                ? JoatTheme.accent.opacity(0.12)
                                : JoatTheme.card
                        )
                        .swipeActions(edge: .trailing, allowsFullSwipe: false) {
                            Button(role: .destructive) {
                                deleteVoiceNote(n.id, title: n.title)
                            } label: {
                                Label("Delete", systemImage: "trash")
                            }
                        }
                    } else {
                        NavigationLink(value: NotesSelection.voice(n.id)) {
                            VoiceNoteRowView(note: n)
                        }
                        .listRowBackground(JoatTheme.card)
                        .swipeActions(edge: .trailing, allowsFullSwipe: false) {
                            Button(role: .destructive) {
                                deleteVoiceNote(n.id, title: n.title)
                            } label: {
                                Label("Delete", systemImage: "trash")
                            }
                        }
                    }
                }
            }
        }

        if !texts.isEmpty {
            Section("Quick Text Notes") {
                ForEach(texts) { t in
                    Button {
                        editingTextNote = t
                    } label: {
                        QuickTextNoteRowView(note: t)
                    }
                    .buttonStyle(.plain)
                    .listRowBackground(JoatTheme.card)
                    .swipeActions(edge: .trailing, allowsFullSwipe: false) {
                        Button(role: .destructive) {
                            deleteTextNote(t)
                        } label: {
                            Label("Delete", systemImage: "trash")
                        }
                    }
                }
            }
        }
    }

    @ViewBuilder
    private func prepSections(isSplit: Bool) -> some View {
        Section {
            Button {
                let id = prep.create()
                if isSplit {
                    selection = .prep(id)
                } else {
                    compactPath = [.prep(id)]
                }
            } label: {
                Label("New prep note", systemImage: "folder.badge.plus")
                    .fontWeight(.medium)
            }
            .listRowBackground(JoatTheme.card)

            if !prep.status.isEmpty {
                Text(prep.status)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .listRowBackground(JoatTheme.card)
            }
        } footer: {
            Text("A prep folder holds typed notes, PDFs, links, and notebook pages for one conversation. Share a PDF or text file to JOAT Brain from any app to add it here.")
        }

        let items = filteredPrepNotes
        if !items.isEmpty {
            Section {
                ForEach(items) { note in
                    HStack(alignment: .top, spacing: 12) {
                        Button {
                            prep.select(note.id)
                        } label: {
                            Image(systemName: note.id == prep.active?.id ? "checkmark.circle.fill" : "circle")
                                .foregroundStyle(note.id == prep.active?.id ? JoatTheme.accent : .secondary)
                                .font(.title3)
                        }
                        .buttonStyle(.borderless)
                        .accessibilityLabel(note.id == prep.active?.id ? "In use" : "Use \(note.title)")

                        if isSplit {
                            Button {
                                selection = .prep(note.id)
                            } label: {
                                prepRowContent(note)
                            }
                            .buttonStyle(.plain)
                        } else {
                            NavigationLink(value: NotesSelection.prep(note.id)) {
                                prepRowContent(note)
                            }
                        }
                    }
                    .listRowBackground(
                        isSplit && selection == .prep(note.id)
                            ? JoatTheme.accent.opacity(0.12)
                            : JoatTheme.card
                    )
                    .swipeActions(edge: .trailing, allowsFullSwipe: false) {
                        Button(role: .destructive) {
                            deletePrepNote(note)
                        } label: {
                            Label("Delete", systemImage: "trash")
                        }
                    }
                }
            } header: {
                Text("In Use: Ticked Folder")
            } footer: {
                Text("When a QuickNote starts on the glasses, JOAT uses the active prep folder to surface live talking-point cues.")
            }
        }
    }

    private func prepRowContent(_ note: Prep.Note) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 6) {
                Image(systemName: note.id == prep.active?.id ? "folder.fill" : "folder")
                    .foregroundStyle(note.id == prep.active?.id ? JoatTheme.accent : .secondary)
                Text(note.title)
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.primary)
                    .lineLimit(1)
                Spacer()
                if note.id == prep.active?.id {
                    JoatStatusPill(label: "Active", color: JoatTheme.accent)
                }
            }
            Text(note.summary)
                .font(.caption)
                .foregroundStyle(.secondary)
        }
        .contentShape(Rectangle())
    }

    @ToolbarContentBuilder
    private func notesToolbar(isSplit: Bool) -> some ToolbarContent {
        ToolbarItem(placement: .primaryAction) {
            if filter == .prep {
                Button {
                    let id = prep.create()
                    if isSplit {
                        selection = .prep(id)
                    } else {
                        compactPath = [.prep(id)]
                    }
                } label: {
                    Label("New Prep", systemImage: "folder.badge.plus")
                }
            } else {
                Button {
                    if isSplit {
                        createAndSelectNewPageInSplit()
                    } else {
                        compactPageTarget = CompactPageTarget(noteId: nil, typed: "")
                    }
                } label: {
                    Label("New Page", systemImage: "square.and.pencil")
                }
            }
        }
    }

    private var emptyNotesTitle: String {
        if !searchQuery.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return "No matching notes"
        }
        switch filter {
        case .pages: return "No Apple Pencil pages yet"
        case .voice: return "No voice notes yet"
        default: return "No notes yet"
        }
    }

    static func createBlankPageUsingDefaultTemplate(
        quickNotes: QuickNotes,
        notesSettings: JOATSettings.NotesSettings
    ) -> String {
        let resolvedTemplate = PaperTemplate.resolve(notesSettings.defaultPaperTemplate).rawValue
        return quickNotes.createBlankPage(paperTemplate: resolvedTemplate)
    }

    private func createAndSelectNewPageInSplit() {
        guard let quickNotes = JOATRuntime.shared.brain?.quickNotes else { return }
        let newId = Self.createBlankPageUsingDefaultTemplate(
            quickNotes: quickNotes,
            notesSettings: notesSettings
        )
        model.reload()
        selection = .page(newId)
    }

    private func deleteVoiceNote(_ id: String, title: String = "") {
        if selection == .page(id) || selection == .voice(id) {
            selection = nil
        }
        JOATRuntime.shared.brain?.quickNotes.softDeleteNote(id)
        model.reload()
        presentTrashToast(
            title: title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "Note" : title,
            kind: .quickNote(id)
        )
    }

    private func deleteTextNote(_ note: QuickNotes.TextNote) {
        JOATRuntime.shared.brain?.quickNotes.softDeleteNote(note.id)
        model.reload()
        let preview = note.text.split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
        let label = preview.isEmpty ? "Text Note" : String(preview.prefix(32))
        presentTrashToast(title: label, kind: .quickNote(note.id))
    }

    private func deletePrepNote(_ note: Prep.Note) {
        if selection == .prep(note.id) { selection = nil }
        prep.softDelete(note.id)
        let label = note.title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "Prep Note" : note.title
        presentTrashToast(title: label, kind: .prepNote(note.id))
    }

    private func presentTrashToast(title: String, kind: TrashUndoToast.Kind) {
        let toast = TrashUndoToast(title: title, kind: kind)
        withAnimation(.easeInOut(duration: 0.2)) {
            trashUndoToast = toast
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 5.0) {
            if trashUndoToast?.id == toast.id {
                withAnimation(.easeInOut(duration: 0.2)) {
                    trashUndoToast = nil
                }
            }
        }
    }

    private func undoSoftDelete(_ toast: TrashUndoToast) {
        switch toast.kind {
        case .quickNote(let id):
            JOATRuntime.shared.brain?.quickNotes.restoreNote(id)
            model.reload()
        case .prepNote(let id):
            prep.restore(id)
        }
        withAnimation(.easeInOut(duration: 0.2)) {
            trashUndoToast = nil
        }
    }

    private func syncRegularSelectionIfNeeded() {
        guard usesSplitLayout else { return }
        if filter == .prep {
            if case .prep(let id) = selection, prep.notes.contains(where: { $0.id == id }) {
                return
            }
            selection = (prep.active ?? prep.notes.first).map { .prep($0.id) }
            return
        }

        switch selection {
        case .page(let id) where filteredVoiceNotes.contains(where: { $0.id == id }):
            return
        case .voice(let id) where filteredVoiceNotes.contains(where: { $0.id == id }):
            return
        default:
            if let first = filteredVoiceNotes.first {
                selection = first.page == true ? .page(first.id) : .voice(first.id)
            } else {
                selection = nil
            }
        }
    }

    private func recoverAndReload() {
        if let quickNotes = JOATRuntime.shared.brain?.quickNotes {
            Notebook.recoverIfClosed(quickNotes: quickNotes)
        }
        model.reload()
    }

    #if DEBUG
    private static var debugSeeded = false
    /// JOAT_DEBUG_NOTES_INSIGHTS=1 (with JOAT_DEBUG_NOTEBOOK_SEED=1): the seeded
    /// pages get insights as a model would give them, for Simulator screenshots.
    static func debugSeedInsightsOnce() {
        guard !debugSeeded, ProcessInfo.processInfo.environment["JOAT_DEBUG_NOTES_INSIGHTS"] == "1" else { return }
        debugSeeded = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) {
            guard let qn = JOATRuntime.shared.brain?.quickNotes else { return }
            let typedId = "debug-typed-page-1"
            qn.ensureBlankPage(id: typedId, paperTemplate: PaperTemplate.dotGrid.rawValue)
            qn.savePage(id: typedId, typed: "Standup: firmware 0.1.152 is signed off. Ask Sam for the TestFlight build notes before Thursday.",
                        inkChanged: false, paperTemplate: PaperTemplate.dotGrid.rawValue)
            qn.renameNote(typedId, to: "Standup — Firmware Sign-off")
            qn.debugSetInsights(typedId,
                                summary: "Firmware 0.1.152 is signed off; TestFlight build notes are still needed from Sam before Thursday.",
                                keyPoints: ["Firmware 0.1.152 signed off"], todos: ["Ask Sam for TestFlight build notes by Thursday"])
            qn.debugSetInsights("debug-duo-page-1",
                                summary: "Hardware walkthrough: verify G2 lens alignment and battery telemetry, send Liam the slide deck Friday at 3 pm, and book the design review room.",
                                keyPoints: ["Verify G2 lens alignment", "Check battery telemetry", "Slide deck due Friday 3 pm"],
                                todos: ["Send Liam the slide deck — Friday 3 pm", "Book design review room"])
            JOATRuntime.shared.notes.reload()
        }
    }
    #endif
}

// MARK: - Apple Pencil Page & Voice Note Cards

private struct QuickTextNoteRowView: View {
    let note: QuickNotes.TextNote

    var body: some View {
        let cleanSummary = (note.summary ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let summarizing = JOATRuntime.shared.brain?.quickNotes.isSummarizing(note.id) ?? false

        VStack(alignment: .leading, spacing: 4) {
            Text(note.text)
                .font(.subheadline)
                .foregroundStyle(.primary)
                .lineLimit(3)
            if !cleanSummary.isEmpty {
                (Text(Image(systemName: "sparkles")).foregroundStyle(JoatTheme.accent) + Text(" ") + Text(cleanSummary))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
            } else if summarizing {
                Text("Summarizing…")
                    .font(.caption2)
                    .foregroundStyle(.tertiary)
            }
            Text(note.updated.formatted(date: .abbreviated, time: .shortened))
                .font(.caption2)
                .foregroundStyle(.tertiary)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.vertical, 2)
        .contentShape(Rectangle())
    }
}

private struct TextNoteEditorSheet: View {
    let note: QuickNotes.TextNote
    let onCommit: (String) -> String?

    @State private var draft: String
    @State private var exportItem: ExportShareItem?
    @State private var copiedBanner: String?
    @Environment(\.dismiss) private var dismiss

    init(note: QuickNotes.TextNote, onCommit: @escaping (String) -> String?) {
        self.note = note
        self.onCommit = onCommit
        _draft = State(initialValue: note.text)
    }

    var body: some View {
        NavigationStack {
            VStack(alignment: .leading, spacing: 12) {
                if draft == note.text, let summary = note.summary, !summary.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    VStack(alignment: .leading, spacing: 4) {
                        Label("AI summary", systemImage: "sparkles")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(JoatTheme.accent)
                        Text(summary)
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                            .textSelection(.enabled)
                    }
                    .padding(12)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(JoatTheme.card, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                }
                TextEditor(text: $draft)
                    .font(.body)
                    .padding(8)
                    .background(JoatTheme.card, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
            }
            .padding(16)
            .background(JoatTheme.surface.ignoresSafeArea())
            .interactiveDismissDisabled(draft != note.text)
            .navigationTitle("Quick Text Note")
            .navigationBarTitleDisplayMode(.inline)
            .overlay(alignment: .bottom) {
                if let copiedBanner {
                    CopiedToastBanner(message: copiedBanner)
                        .padding(.bottom, 16)
                        .transition(.move(edge: .bottom).combined(with: .opacity))
                }
            }
            .sheet(item: $exportItem) { item in
                ExportActivitySheet(url: item.url)
            }
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
                ToolbarItemGroup(placement: .topBarTrailing) {
                    Button {
                        showCopied(NoteClipboard.copy(draft, label: "Note"))
                    } label: {
                        Label("Copy Note", systemImage: "doc.on.doc")
                    }
                    .disabled(draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)

                    Menu {
                        ForEach([NoteExportFormat.markdown, .plainText, .pdf]) { fmt in
                            Button {
                                var current = note
                                if current.text != draft { current.summary = nil }
                                current.text = draft
                                if let url = try? NoteExporter.exportTextNote(current, format: fmt) {
                                    exportItem = ExportShareItem(url: url)
                                } else {
                                    showCopied("Export failed. Check available storage and try again.")
                                }
                            } label: {
                                Label(fmt.menuTitle, systemImage: fmt.icon)
                            }
                        }
                    } label: {
                        Label("Share / Export", systemImage: "square.and.arrow.up")
                    }

                    Button("Done") {
                        if let problem = onCommit(draft) { showCopied(problem) }
                        else { dismiss() }
                    }
                    .fontWeight(.semibold)
                    .disabled(draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }
        }
    }

    private func showCopied(_ text: String) {
        withAnimation(.easeInOut(duration: 0.18)) {
            copiedBanner = text
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) {
            if copiedBanner == text {
                withAnimation(.easeInOut(duration: 0.18)) {
                    copiedBanner = nil
                }
            }
        }
    }
}

private struct NotebookPageCardView: View {
    let note: QuickNotes.VoiceNote
    let isSelected: Bool
    @ObservedObject private var notesSettings = JOATSettings.shared.notes

    private var cuesOn: Bool { notesSettings.aiCuesEnabled }

    private var templateInfo: (label: String, icon: String) {
        switch note.paperTemplate {
        case "ruled": return ("Ruled", "line.3.horizontal")
        case "dotGrid": return ("Dot Grid", "circle.grid.3x3")
        case "squareGrid": return ("Grid", "squareshape.split.3x3")
        default: return ("Blank", "doc")
        }
    }

    private var previewText: String {
        if let line = NotesInsights.rowLine(summary: note.summary, keyPoints: note.keyPoints, paragraphs: note.paragraphs) {
            return line
        }
        if Notebook.reading.contains(note.id) {
            return "Reading handwriting…"
        }
        return "Tap to sketch or write with Apple Pencil"
    }

    var body: some View {
        let thumb = PageThumbnailCache.thumbnail(for: note)
        let cueCount = cuesOn ? (note.cues?.count ?? 0) : 0

        VStack(alignment: .leading, spacing: 10) {
            if PageStore.hasPendingDraft(note.id) {
                Label("Unsaved draft", systemImage: "pencil").font(.caption).foregroundStyle(.secondary)
            }
            // Stationery preview
            ZStack(alignment: .topTrailing) {
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .fill(JoatTheme.paper)

                if let thumb {
                    Image(uiImage: thumb)
                        .resizable()
                        .scaledToFit()
                        .frame(maxWidth: .infinity, maxHeight: 112, alignment: .topLeading)
                        .padding(8)
                } else {
                    StationeryRulePreview(template: note.paperTemplate)
                        .frame(height: 54)
                        .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                }

                HStack(spacing: 4) {
                    Image(systemName: templateInfo.icon)
                        .font(.system(size: 9, weight: .bold))
                    Text(templateInfo.label)
                        .font(.system(size: 10, weight: .semibold))
                }
                .foregroundStyle(Color(red: 0.25, green: 0.24, blue: 0.22))
                .padding(.horizontal, 8)
                .padding(.vertical, 4)
                .background(Color.white.opacity(0.88), in: Capsule())
                .overlay(Capsule().strokeBorder(JoatTheme.paperBorder, lineWidth: 0.75))
                .padding(8)
            }
            .frame(height: thumb != nil ? 120 : 54)
            .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .strokeBorder(JoatTheme.paperBorder, lineWidth: 1)
            )

            VStack(alignment: .leading, spacing: 4) {
                HStack(alignment: .firstTextBaseline) {
                    Label {
                        Text(note.title.isEmpty ? "Untitled Page" : note.title)
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(.primary)
                            .lineLimit(1)
                    } icon: {
                        Image(systemName: "pencil.and.scribble")
                            .foregroundStyle(JoatTheme.accent)
                            .font(.footnote.weight(.bold))
                    }

                    Spacer()

                    Text(note.updated.formatted(date: .abbreviated, time: .shortened))
                        .font(.caption2)
                        .foregroundStyle(.tertiary)
                }

                NoteSummaryLine(note: note, fallback: previewText)

                if !note.todos.isEmpty || cueCount > 0 || Notebook.reading.contains(note.id) {
                    HStack(spacing: 6) {
                        if Notebook.reading.contains(note.id) {
                            JoatStatusPill(label: "Reading handwriting…", color: JoatTheme.amber, icon: "text.viewfinder")
                        }
                        if !note.todos.isEmpty {
                            JoatStatusPill(
                                label: "\(note.todos.count) \(note.todos.count == 1 ? "reminder" : "reminders")",
                                color: JoatTheme.accent,
                                icon: "checklist"
                            )
                        }
                        if cueCount > 0 {
                            JoatStatusPill(
                                label: "\(cueCount) \(cueCount == 1 ? "cue" : "cues")",
                                color: JoatTheme.accent,
                                icon: "sparkles"
                            )
                        }
                    }
                    .padding(.top, 2)
                }
            }
        }
        .padding(.vertical, 2)
        .contentShape(Rectangle())
    }
}

private struct StationeryRulePreview: View {
    let template: String?

    var body: some View {
        GeometryReader { geo in
            Canvas { context, size in
                let strokeColor = Color(red: 0.56, green: 0.62, blue: 0.68).opacity(0.28)
                switch template {
                case "dotGrid":
                    for x in stride(from: 14.0, to: size.width - 8, by: 14.0) {
                        for y in stride(from: 14.0, to: size.height - 6, by: 14.0) {
                            let dot = CGRect(x: x, y: y, width: 2, height: 2)
                            context.fill(Path(ellipseIn: dot), with: .color(strokeColor))
                        }
                    }
                case "squareGrid":
                    var grid = Path()
                    for x in stride(from: 16.0, to: size.width, by: 16.0) {
                        grid.move(to: CGPoint(x: x, y: 0))
                        grid.addLine(to: CGPoint(x: x, y: size.height))
                    }
                    for y in stride(from: 16.0, to: size.height, by: 16.0) {
                        grid.move(to: CGPoint(x: 0, y: y))
                        grid.addLine(to: CGPoint(x: size.width, y: y))
                    }
                    context.stroke(grid, with: .color(strokeColor), lineWidth: 0.6)
                case "ruled":
                    var rules = Path()
                    for y in stride(from: 16.0, to: size.height, by: 14.0) {
                        rules.move(to: CGPoint(x: 0, y: y))
                        rules.addLine(to: CGPoint(x: size.width, y: y))
                    }
                    context.stroke(rules, with: .color(strokeColor), lineWidth: 0.7)
                    var margin = Path()
                    margin.move(to: CGPoint(x: 32, y: 0))
                    margin.addLine(to: CGPoint(x: 32, y: size.height))
                    context.stroke(margin, with: .color(Color.red.opacity(0.18)), lineWidth: 0.7)
                default:
                    break
                }
            }
            .frame(width: geo.size.width, height: geo.size.height)
        }
    }
}

/// The 1–2 line summary under a note in the list (typed, handwritten or
/// voice): the AI summary with a sparkle, else its first words, and a
/// subtle "Summarizing…" while one is on its way.
private struct NoteSummaryLine: View {
    let note: QuickNotes.VoiceNote
    let fallback: String

    var body: some View {
        let summary = (note.summary ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let summarizing = JOATRuntime.shared.brain?.quickNotes.isSummarizing(note.id) ?? false
        VStack(alignment: .leading, spacing: 2) {
            if !summary.isEmpty {
                (Text(Image(systemName: "sparkles")).foregroundStyle(JoatTheme.accent) + Text(" ") + Text(summary))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
            } else {
                Text(fallback)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
            }
            if summarizing {
                Text("Summarizing…")
                    .font(.caption2)
                    .foregroundStyle(.tertiary)
            }
        }
    }
}

private struct VoiceNoteRowView: View {
    let note: QuickNotes.VoiceNote
    @ObservedObject private var notesSettings = JOATSettings.shared.notes

    private var cuesOn: Bool { notesSettings.aiCuesEnabled }

    var body: some View {
        let cueCount = cuesOn ? (note.cues?.count ?? 0) : 0
        VStack(alignment: .leading, spacing: 4) {
            HStack(alignment: .firstTextBaseline) {
                Label {
                    Text(note.title.isEmpty ? "Untitled" : note.title)
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                } icon: {
                    Image(systemName: "waveform")
                        .foregroundStyle(JoatTheme.accent)
                        .font(.footnote.weight(.bold))
                }
                Spacer()
                Text(note.updated.formatted(date: .abbreviated, time: .shortened))
                    .font(.caption2)
                    .foregroundStyle(.tertiary)
            }

            if let text = NotesInsights.rowLine(summary: note.summary, keyPoints: note.keyPoints, paragraphs: note.paragraphs) {
                NoteSummaryLine(note: note, fallback: text)
            }

            if !note.todos.isEmpty || cueCount > 0 {
                HStack(spacing: 6) {
                    if !note.todos.isEmpty {
                        JoatStatusPill(
                            label: "\(note.todos.count) \(note.todos.count == 1 ? "reminder" : "reminders")",
                            color: JoatTheme.accent,
                            icon: "checklist"
                        )
                    }
                    if cueCount > 0 {
                        JoatStatusPill(
                            label: "\(cueCount) \(cueCount == 1 ? "cue" : "cues")",
                            color: JoatTheme.accent,
                            icon: "sparkles"
                        )
                    }
                }
                .padding(.top, 2)
            }
        }
        .padding(.vertical, 2)
        .contentShape(Rectangle())
    }
}

// MARK: - Voice / Saved Note Detail & Shared Reminder / Prep Sheets

struct OfferSheet: Identifiable {
    let id = UUID()
    let offer: QuickNotes.ReminderOffer
}

struct NoteDetailView: View {
    let noteId: String
    @ObservedObject var model: NotesModel
    @ObservedObject private var notesSettings = JOATSettings.shared.notes

    private var cuesOn: Bool { notesSettings.aiCuesEnabled }
    @State private var sheet: OfferSheet?
    @State private var finding = false
    @State private var summarizing = false
    @State private var message = ""
    @State private var editing = false
    @State private var choosingPrep = false
    @State private var exportItem: ExportShareItem?
    @State private var copiedBanner: String?

    private var note: QuickNotes.VoiceNote? { model.voice.first { $0.id == noteId } }
    private var quickNotes: QuickNotes? { JOATRuntime.shared.brain?.quickNotes }

    var body: some View {
        if let n = note {
            let matchingAudio = AudioCheck.matchingAudioURLs(for: n)
            let joinedTranscript = n.paragraphs.filter { !$0.isEmpty }.joined(separator: "\n\n")

            List {
                if n.page == true { pageSection(n) }

                if !matchingAudio.isEmpty {
                    Section("Recording Audio") {
                        NoteAudioPlaybackBar(
                            urls: matchingAudio,
                            title: n.title.isEmpty ? "Voice-Note" : n.title,
                            date: n.created
                        ) {
                            exportNote(n, format: .wav)
                        }
                    }
                }

                Section {
                    Text(n.created.formatted(date: .complete, time: .shortened))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Button {
                        findReminders()
                    } label: {
                        Label(finding ? "Finding reminders…" : "Find reminders in this note", systemImage: "checklist")
                    }
                    .disabled(finding)
                    if !message.isEmpty {
                        Text(message)
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                            .textSelection(.enabled)
                    }
                }
                if let summary = n.summary, !summary.isEmpty {
                    Section {
                        Text(summary)
                            .textSelection(.enabled)
                    } header: {
                        sectionHeaderWithCopy("Overview") {
                            showCopied(NoteClipboard.copy(summary, label: "Overview"))
                        }
                    }
                } else {
                    Section {
                        Button(summarizing ? "Summarizing…" : "Summarize this note") {
                            summarizing = true
                            quickNotes?.summarize(n.id) { r in
                                summarizing = false
                                message = r
                                model.reload()
                            }
                        }
                        .disabled(summarizing)
                    }
                }
                if !n.keyPoints.isEmpty {
                    Section {
                        ForEach(n.keyPoints, id: \.self) {
                            Text("• \($0)")
                                .textSelection(.enabled)
                        }
                    } header: {
                        sectionHeaderWithCopy("Key points") {
                            let bullets = n.keyPoints.map { "• \($0)" }.joined(separator: "\n")
                            showCopied(NoteClipboard.copy(bullets, label: "Key Points"))
                        }
                    }
                }
                if !n.todos.isEmpty {
                    Section {
                        ForEach(n.todos, id: \.self) {
                            Text("□ \($0)")
                                .textSelection(.enabled)
                        }
                    } header: {
                        sectionHeaderWithCopy("Next steps") {
                            let items = n.todos.map { "□ \($0)" }.joined(separator: "\n")
                            showCopied(NoteClipboard.copy(items, label: "To-Dos"))
                        }
                    }
                }
                if cuesOn, let cues = n.cues, !cues.isEmpty {
                    Section {
                        ForEach(cues, id: \.self) {
                            Text($0)
                                .font(.callout)
                                .textSelection(.enabled)
                        }
                    } header: {
                        sectionHeaderWithCopy("AI cues") {
                            showCopied(NoteClipboard.copy(cues.joined(separator: "\n"), label: "Cues"))
                        }
                    }
                }
                Section {
                    if joinedTranscript.isEmpty {
                        Text("No transcript text yet.")
                            .foregroundStyle(.secondary)
                    } else if joinedTranscript.count > 4_000 {
                        SelectableTranscriptTextView(text: joinedTranscript)
                    } else {
                        Text(joinedTranscript)
                            .textSelection(.enabled)
                    }
                } header: {
                    HStack {
                        Text(n.page == true ? "Text" : "Transcript")
                        Spacer()
                        if !joinedTranscript.isEmpty {
                            Button("Copy") {
                                showCopied(NoteClipboard.copy(
                                    joinedTranscript,
                                    label: n.page == true ? "Text" : "Transcript"
                                ))
                            }
                            .font(.caption.weight(.semibold))
                            .textCase(nil)
                        }
                    }
                }
            }
            .navigationTitle(n.title.isEmpty ? "Untitled" : n.title)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItemGroup(placement: .topBarTrailing) {
                    Button {
                        let md = NoteExporter.markdown(for: n, includeCues: cuesOn)
                        showCopied(NoteClipboard.copy(md, label: "All"))
                    } label: {
                        Label("Copy All", systemImage: "doc.on.doc")
                    }

                    Menu {
                        Button {
                            let md = NoteExporter.markdown(for: n, includeCues: cuesOn)
                            showCopied(NoteClipboard.copy(md, label: "All"))
                        } label: {
                            Label("Copy All (Markdown)", systemImage: "doc.on.doc")
                        }
                        Divider()
                        ForEach([NoteExportFormat.markdown, .plainText, .pdf]) { fmt in
                            Button {
                                exportNote(n, format: fmt)
                            } label: {
                                Label(fmt.menuTitle, systemImage: fmt.icon)
                            }
                        }
                        if !matchingAudio.isEmpty {
                            Button {
                                exportNote(n, format: .wav)
                            } label: {
                                Label(NoteExportFormat.wav.menuTitle, systemImage: NoteExportFormat.wav.icon)
                            }
                        }
                    } label: {
                        Label("Share / Export", systemImage: "square.and.arrow.up")
                    }
                }
            }
            .overlay(alignment: .bottom) {
                if let copiedBanner {
                    CopiedToastBanner(message: copiedBanner)
                        .padding(.bottom, 16)
                        .transition(.move(edge: .bottom).combined(with: .opacity))
                }
            }
            .sheet(item: $exportItem) { item in
                ExportActivitySheet(url: item.url)
            }
            .sheet(item: $sheet) { s in
                ReminderReviewSheet(offer: s.offer) { result in message = result }
            }
            .fullScreenCover(isPresented: $editing) {
                PageEditorView(noteId: n.id, typed: n.typed ?? "", drawing: PageStore.load(n.id), embedded: false) { _ in
                    model.reload()
                }
            }
            .sheet(isPresented: $choosingPrep) {
                PrepTargetPicker(what: n.title.isEmpty ? "this note" : "“\(n.title)”") { target in addToPrep(n, target) }
            }
        } else {
            ContentUnavailableView("This note is gone", systemImage: "note.text")
        }
    }

    private func sectionHeaderWithCopy(_ title: String, action: @escaping () -> Void) -> some View {
        HStack {
            Text(title)
            Spacer()
            Button("Copy", action: action)
                .font(.caption.weight(.semibold))
                .textCase(nil)
        }
    }

    private func exportNote(_ n: QuickNotes.VoiceNote, format: NoteExportFormat) {
        do {
            let url = try NoteExporter.exportVoiceNote(n, format: format, includeCues: cuesOn)
            exportItem = ExportShareItem(url: url)
        } catch {
            message = error.localizedDescription
        }
    }

    private func showCopied(_ text: String) {
        withAnimation(.easeInOut(duration: 0.18)) {
            copiedBanner = text
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) {
            if copiedBanner == text {
                withAnimation(.easeInOut(duration: 0.18)) {
                    copiedBanner = nil
                }
            }
        }
    }

    @ViewBuilder
    private func pageSection(_ n: QuickNotes.VoiceNote) -> some View {
        let ink = PageStore.hasInk(n.id)
        let pasted = PageStore.images(n.id)
        Section {
            if let image = PageStore.preview(PageStore.load(n.id)) {
                Image(uiImage: image).resizable().scaledToFit().frame(maxHeight: 420)
            }
            ForEach(Array(pasted.enumerated()), id: \.offset) { _, image in
                Image(uiImage: image).resizable().scaledToFit().frame(maxHeight: 420)
                    .accessibilityLabel("Pasted image")
            }
            Button { editing = true } label: { Label("Open in Notebook", systemImage: "square.and.pencil") }
            if ink || !pasted.isEmpty, n.handwriting == nil {
                if Notebook.reading.contains(n.id) {
                    Label("Reading your page…", systemImage: "hourglass")
                } else if let quickNotes {
                    Button {
                        Notebook.read(n.id, PageStore.load(n.id), quickNotes: quickNotes)
                        model.reload()
                    } label: {
                        Label(ink ? "Read my handwriting" : "Read the pasted images", systemImage: "text.viewfinder")
                    }
                }
            }
            Button {
                guard !n.paragraphs.joined().isEmpty else { message = "This note has no text to use yet."; return }
                choosingPrep = true
            } label: { Label("Add to a prep note…", systemImage: "doc.text.magnifyingglass") }
        }
    }

    private func addToPrep(_ n: QuickNotes.VoiceNote, _ target: String?) {
        let prep = JOATRuntime.shared.prep
        guard prep.addText(
            n.paragraphs.joined(separator: "\n"),
            title: n.title.isEmpty ? "Note" : n.title,
            source: n.page == true ? "Notebook page" : "Voice note",
            to: target
        ) else { message = prep.status; return }
        let name = target.flatMap { id in prep.notes.first { $0.id == id }?.title } ?? "a new prep note"
        message = "Added to \(name): the AI cues use it when that prep note is in use."
    }

    private func findReminders() {
        guard let quickNotes else { return }
        finding = true
        message = ""
        quickNotes.proposeReminders(noteId) { offer, why in
            finding = false
            if let offer { sheet = OfferSheet(offer: offer) } else { message = why }
        }
    }
}

/// Reminders extracted from a note or page: untick any, adjust text/time, then Add.
struct ReminderReviewSheet: View {
    @State private var offer: QuickNotes.ReminderOffer
    @State private var include: [Bool]
    @State private var addProblem: String?
    @State private var adding = false
    @Environment(\.dismiss) private var dismiss
    let done: (String) -> Void

    init(offer: QuickNotes.ReminderOffer, done: @escaping (String) -> Void = { _ in }) {
        _offer = State(initialValue: offer)
        _include = State(initialValue: Array(repeating: true, count: offer.items.count))
        self.done = done
    }

    private var chosen: Int { include.filter { $0 }.count }
    private var hasEmptyTitle: Bool {
        offer.items.indices.contains { include[$0] && offer.items[$0].title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    Text("From “\(offer.title)”. Untick any you don't want; change the words or the time.")
                        .font(.footnote).foregroundStyle(.secondary)
                }
                if let addProblem { Text(addProblem).foregroundStyle(.red) }
                ForEach(offer.items.indices, id: \.self) { i in
                    Section {
                        Toggle(isOn: $include[i]) {
                            TextField("Reminder", text: $offer.items[i].title)
                        }
                        if include[i] {
                            Toggle("All day", isOn: $offer.items[i].allDay)
                            DatePicker(
                                "When",
                                selection: $offer.items[i].due,
                                displayedComponents: offer.items[i].allDay ? [.date] : [.date, .hourAndMinute]
                            )
                        }
                    }
                }
            }
            .disabled(adding)
            .interactiveDismissDisabled(adding)
            .navigationTitle("Reminders")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() }.disabled(adding) }
                ToolbarItem(placement: .confirmationAction) {
                    Button(adding ? "Adding…" : "Add \(chosen)") { add() }
                        .disabled(chosen == 0 || adding || hasEmptyTitle)
                }
            }
        }
        .tint(JoatTheme.accent)
    }

    private func add() {
        guard !adding, !hasEmptyTitle, chosen > 0, let quickNotes = JOATRuntime.shared.brain?.quickNotes else { return }
        adding = true
        var picked = offer
        picked.items = offer.items.indices.filter { include[$0] }.map { offer.items[$0] }
        addProblem = nil
        quickNotes.addReviewedReminders(picked) { result, complete in
            adding = false
            guard complete else {
                addProblem = result
                for i in offer.items.indices where quickNotes.reminders?.isCreated(origin: offer.items[i].origin) == true {
                    include[i] = false
                }
                return
            }
            done(result)
            dismiss()
        }
    }
}

// MARK: - Prep

/// One prep note: its name, what's in it, and its talking points.
struct PrepNoteView: View {
    let noteId: String
    @ObservedObject private var prep = JOATRuntime.shared.prep
    @State private var importing = false
    @State private var typing = false
    @State private var typed = ""
    @State private var name = ""
    @State private var exportItem: ExportShareItem?
    @State private var copiedBanner: String?

    private var note: Prep.Note? { prep.notes.first { $0.id == noteId } }

    var body: some View {
        if let note {
            List {
                Section {
                    TextField("Name", text: $name, prompt: Text(note.title))
                        .font(.headline)
                        .accessibilityIdentifier("Name")
                        .onSubmit { prep.rename(noteId, to: name) }
                    if note.id == prep.active?.id {
                        Label("In use", systemImage: "checkmark.circle.fill")
                            .foregroundStyle(JoatTheme.accent)
                    } else {
                        Button { prep.select(noteId) } label: { Label("Use for conversations", systemImage: "circle") }
                    }
                }
                Section {
                    Button { importing = true } label: { Label("Add files…", systemImage: "doc.badge.plus") }
                    PasteButton(payloadType: String.self) { strings in
                        DispatchQueue.main.async { prep.paste(strings.first, url: nil, to: noteId) }
                    }
                    Button { typing = true } label: { Label("Type notes…", systemImage: "square.and.pencil") }
                    if !prep.status.isEmpty {
                        Text(prep.status)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .textSelection(.enabled)
                    }
                } footer: {
                    Text("Paste takes a link (the page is read) or text. Notebook pages: open the page in Notes › AI Insights › Add to Prep.")
                }
                Section("In this prep note") {
                    if note.items.isEmpty {
                        Text("Nothing yet.").foregroundStyle(.secondary)
                    }
                    ForEach(note.items) { item in
                        VStack(alignment: .leading, spacing: 3) {
                            Text(item.title)
                                .textSelection(.enabled)
                            Text("\(item.source) · \(item.text.count.formatted()) characters")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                    .onDelete { offsets in offsets.map { note.items[$0].id }.forEach { prep.removeItem($0, from: noteId) } }
                }
                if !note.points.isEmpty {
                    Section {
                        ForEach(note.points, id: \.self) {
                            Text("– \($0)")
                                .font(.callout)
                                .textSelection(.enabled)
                        }
                    } header: {
                        HStack {
                            Text("Talking points, from all of it")
                            Spacer()
                            Button("Copy Talking Points") {
                                let bullets = note.points.map { "• \($0)" }.joined(separator: "\n")
                                showCopied(NoteClipboard.copy(bullets, label: "Talking Points"))
                            }
                            .font(.caption.weight(.semibold))
                            .textCase(nil)
                        }
                    }
                }
            }
            .scrollContentBackground(.hidden)
            .background(JoatTheme.surface.ignoresSafeArea())
            .navigationTitle(note.title)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItemGroup(placement: .topBarTrailing) {
                    Button {
                        let copyPayload = !note.points.isEmpty
                            ? note.points.map { "• \($0)" }.joined(separator: "\n")
                            : NoteExporter.plainText(for: note)
                        showCopied(NoteClipboard.copy(
                            copyPayload,
                            label: !note.points.isEmpty ? "Talking Points" : "Prep Note"
                        ))
                    } label: {
                        Label("Copy Talking Points", systemImage: "doc.on.doc")
                    }

                    Menu {
                        ForEach([NoteExportFormat.markdown, .plainText, .pdf]) { fmt in
                            Button {
                                if let url = try? NoteExporter.exportPrepNote(note, format: fmt) {
                                    exportItem = ExportShareItem(url: url)
                                } else {
                                    showCopied("Export failed. Check available storage and try again.")
                                }
                            } label: {
                                Label(fmt.menuTitle, systemImage: fmt.icon)
                            }
                        }
                    } label: {
                        Label("Share / Export", systemImage: "square.and.arrow.up")
                    }
                }
            }
            .overlay(alignment: .bottom) {
                if let copiedBanner {
                    CopiedToastBanner(message: copiedBanner)
                        .padding(.bottom, 16)
                        .transition(.move(edge: .bottom).combined(with: .opacity))
                }
            }
            .sheet(item: $exportItem) { item in
                ExportActivitySheet(url: item.url)
            }
            .onAppear { name = note.named ? note.title : "" }
            .onChange(of: note.title) { _, new in if note.named { name = new } }
            .onDisappear { if !name.isEmpty, name != note.title { prep.rename(noteId, to: name) } }
            .fileImporter(isPresented: $importing, allowedContentTypes: [.pdf, .text, .html, .rtf], allowsMultipleSelection: true) { result in
                if case .success(let urls) = result { urls.forEach { prep.addFile($0, to: noteId) } }
            }
            .sheet(isPresented: $typing) {
                NavigationStack {
                    TextEditor(text: $typed)
                        .padding()
                        .navigationTitle("Type notes")
                        .navigationBarTitleDisplayMode(.inline)
                        .toolbar {
                            ToolbarItem(placement: .cancellationAction) { Button("Cancel") { typing = false } }
                            ToolbarItem(placement: .confirmationAction) {
                                Button("Add") {
                                    guard prep.addText(typed, to: noteId) else { return }
                                    typed = ""
                                    typing = false
                                }
                                    .disabled(typed.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                            }
                        }
                }
                .tint(JoatTheme.accent)
            }
        } else {
            ContentUnavailableView("This prep note is gone", systemImage: "folder")
        }
    }

    private func showCopied(_ text: String) {
        withAnimation(.easeInOut(duration: 0.18)) {
            copiedBanner = text
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) {
            if copiedBanner == text {
                withAnimation(.easeInOut(duration: 0.18)) {
                    copiedBanner = nil
                }
            }
        }
    }
}

// MARK: - 30-Day `Recently Deleted` Trash Sheet (`RecentlyDeletedNotesSheet`)

struct RecentlyDeletedNotesSheet: View {
    @ObservedObject var model: NotesModel
    @ObservedObject var prep: Prep

    private enum PendingPurge: Identifiable {
        case quickNote(id: String, title: String)
        case prepNote(id: String, title: String)
        case emptyAll

        var id: String {
            switch self {
            case .quickNote(let id, _): return "qn:\(id)"
            case .prepNote(let id, _): return "prep:\(id)"
            case .emptyAll: return "emptyAll"
            }
        }
    }

    @State private var pendingPurge: PendingPurge?
    @Environment(\.dismiss) private var dismiss

    private var totalCount: Int {
        model.trashedVoice.count + model.trashedText.count + prep.trashedNotes.count
    }

    var body: some View {
        NavigationStack {
            Group {
                if totalCount == 0 {
                    ContentUnavailableView(
                        "No Recently Deleted Items",
                        systemImage: "trash",
                        description: Text("Deleted notes, pages, and prep folders appear here for 30 days before permanent removal.")
                    )
                } else {
                    List {
                        if !model.trashedVoice.isEmpty {
                            Section("Notes & Notebook Pages") {
                                ForEach(model.trashedVoice) { item in
                                    trashedRow(
                                        title: item.title.isEmpty ? "Untitled" : item.title,
                                        icon: item.page == true ? "doc.richtext" : "waveform",
                                        deletedAt: item.deletedAt,
                                        onRestore: {
                                            JOATRuntime.shared.brain?.quickNotes.restoreNote(item.id)
                                            model.reload()
                                        },
                                        onPurge: {
                                            pendingPurge = .quickNote(
                                                id: item.id,
                                                title: item.title.isEmpty ? "Untitled" : item.title
                                            )
                                        }
                                    )
                                }
                            }
                        }

                        if !model.trashedText.isEmpty {
                            Section("Quick Text Notes") {
                                ForEach(model.trashedText) { item in
                                    let preview = item.text.split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
                                    let label = preview.isEmpty ? "Quick Text Note" : String(preview.prefix(48))
                                    trashedRow(
                                        title: label,
                                        icon: "note.text",
                                        deletedAt: item.deletedAt,
                                        onRestore: {
                                            JOATRuntime.shared.brain?.quickNotes.restoreNote(item.id)
                                            model.reload()
                                        },
                                        onPurge: {
                                            pendingPurge = .quickNote(id: item.id, title: label)
                                        }
                                    )
                                }
                            }
                        }

                        if !prep.trashedNotes.isEmpty {
                            Section("Prep Folders") {
                                ForEach(prep.trashedNotes) { item in
                                    trashedRow(
                                        title: item.title.isEmpty ? "Prep Folder" : item.title,
                                        icon: "folder",
                                        deletedAt: item.deletedAt,
                                        onRestore: {
                                            prep.restore(item.id)
                                        },
                                        onPurge: {
                                            pendingPurge = .prepNote(
                                                id: item.id,
                                                title: item.title.isEmpty ? "Prep Folder" : item.title
                                            )
                                        }
                                    )
                                }
                            }
                        }
                    }
                }
            }
            .navigationTitle("Recently Deleted")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                if totalCount > 0 {
                    ToolbarItem(placement: .topBarLeading) {
                        Button("Empty Recently Deleted", role: .destructive) {
                            pendingPurge = .emptyAll
                        }
                    }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
                }
            }
            .alert(item: $pendingPurge) { target in
                switch target {
                case .quickNote(let id, let title):
                    return Alert(
                        title: Text("Delete “\(title)” Permanently?"),
                        message: Text("This immediately deletes the note and any associated handwriting, images, or recorded audio. This action cannot be undone."),
                        primaryButton: .destructive(Text("Delete Permanently")) {
                            JOATRuntime.shared.brain?.quickNotes.permanentDeleteNote(id)
                            model.reload()
                        },
                        secondaryButton: .cancel()
                    )
                case .prepNote(let id, let title):
                    return Alert(
                        title: Text("Delete “\(title)” Permanently?"),
                        message: Text("This permanently removes the prep folder and its talking points."),
                        primaryButton: .destructive(Text("Delete Permanently")) {
                            prep.permanentDelete(id)
                        },
                        secondaryButton: .cancel()
                    )
                case .emptyAll:
                    return Alert(
                        title: Text("Empty Recently Deleted?"),
                        message: Text("Permanently delete all \(totalCount) items and their ink, image, and audio files? This cannot be undone."),
                        primaryButton: .destructive(Text("Delete All")) {
                            JOATRuntime.shared.brain?.quickNotes.emptyTrash()
                            prep.emptyTrash()
                            model.reload()
                        },
                        secondaryButton: .cancel()
                    )
                }
            }
            .onAppear {
                model.reload()
            }
        }
    }

    private func trashedRow(
        title: String,
        icon: String,
        deletedAt: Date?,
        onRestore: @escaping () -> Void,
        onPurge: @escaping () -> Void
    ) -> some View {
        HStack(spacing: 12) {
            Image(systemName: icon)
                .foregroundStyle(.secondary)
            VStack(alignment: .leading, spacing: 3) {
                Text(title)
                    .font(.subheadline.weight(.medium))
                    .lineLimit(1)
                Text(remainingDaysLabel(deletedAt))
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
            Spacer(minLength: 8)
            Button("Restore", action: onRestore)
                .buttonStyle(.bordered)
                .tint(JoatTheme.accent)
                .controlSize(.small)
            Button(role: .destructive, action: onPurge) {
                Image(systemName: "trash.slash")
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
            .accessibilityLabel("Delete \(title) permanently")
        }
        .padding(.vertical, 2)
    }

    private func remainingDaysLabel(_ deletedAt: Date?) -> String {
        guard let deletedAt else { return "30 days remaining" }
        let elapsed = max(0, Date().timeIntervalSince(deletedAt))
        let remaining = max(1, Int(ceil((QuickNotes.trashRetentionSeconds - elapsed) / 86_400)))
        return "Deleted \(deletedAt.formatted(date: .abbreviated, time: .shortened)) · \(remaining)d left"
    }
}

/// Which prep note something goes into (a shared file, a notebook page):
/// one of them, or a new one. `chose(nil)`: a new prep note.
struct PrepTargetPicker: View {
    let what: String
    var cancelled: () -> Void = {}
    let chose: (String?) -> Void
    @ObservedObject private var prep = JOATRuntime.shared.prep
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            List {
                Section {
                    Button { chose(nil); dismiss() } label: { Label("New prep note", systemImage: "folder.badge.plus") }
                }
                if !prep.notes.isEmpty {
                    Section("Prep notes") {
                        ForEach(prep.notes) { note in
                            Button { chose(note.id); dismiss() } label: {
                                VStack(alignment: .leading, spacing: 3) {
                                    Label(note.title, systemImage: note.id == prep.active?.id ? "folder.fill" : "folder")
                                    Text(note.id == prep.active?.id ? "In use · \(note.summary)" : note.summary)
                                        .font(.caption).foregroundStyle(.secondary)
                                }
                            }
                        }
                    }
                }
            }
            .navigationTitle("Add \(what) to")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { cancelled(); dismiss() } }
            }
        }
        .tint(JoatTheme.accent)
    }
}

// MARK: - Diagnostics

struct DiagnosticsView: View {
    var embedded: Bool = false

    @ObservedObject private var log = Log.shared
    @ObservedObject private var keepAlive = JOATRuntime.shared.keepAlive
    @ObservedObject private var stt = JOATRuntime.shared.stt
    @ObservedObject private var voice = JOATRuntime.shared.voice
    @ObservedObject private var bleDiag = BleDiagnostics.shared
    @ObservedObject private var enterpriseSession = JOATRuntime.shared.enterpriseSession
    @ObservedObject private var enterpriseSettings = JOATSettings.shared.enterprise
    @ObservedObject private var notesSettings = JOATSettings.shared.notes
    @ObservedObject private var micSettings = JOATSettings.shared.mic
    @State private var noteAudio: [URL] = []
    @State private var shareLogURL: URL?
    @State private var systemSnapshot = "—"
    @State private var copiedLogToast = false

    var body: some View {
        if embedded {
            diagnosticsList
        } else {
            NavigationStack {
                diagnosticsList
            }
        }
    }

    private var diagnosticsList: some View {
        List {
            Section {
                Toggle("Save note audio", isOn: $notesSettings.saveNoteAudio)
                ForEach(noteAudio, id: \.self) { url in
                    ShareLink(item: url) {
                        Label(url.deletingPathExtension().lastPathComponent, systemImage: "waveform")
                    }
                }
                .onDelete { rows in
                    rows.map { noteAudio[$0] }.forEach { try? FileManager.default.removeItem(at: $0) }
                    noteAudio = AudioCheck.saved()
                }
                if let shareLogURL {
                    ShareLink(item: shareLogURL) {
                        Label("Share the log (.txt)", systemImage: "doc.text")
                    }
                } else {
                    Label("Preparing log export…", systemImage: "doc.text")
                        .foregroundStyle(.secondary)
                }
                Button {
                    let linesSnapshot = log.lines
                    Task {
                        let url = await Log.exportShareURLAsync(fallbackLines: linesSnapshot)
                        let text = (try? String(contentsOf: url, encoding: .utf8)) ?? linesSnapshot.joined(separator: "\n")
                        let clipped = text.utf8.count > 262_144 ? String(text.suffix(262_144)) : text
                        UIPasteboard.general.string = clipped
                        shareLogURL = url
                        copiedLogToast = true
                        try? await Task.sleep(nanoseconds: 2_000_000_000)
                        copiedLogToast = false
                    }
                } label: {
                    HStack {
                        Label(copiedLogToast ? "Copied log to clipboard" : "Copy log to clipboard", systemImage: copiedLogToast ? "checkmark.circle.fill" : "doc.on.doc")
                        Spacer()
                    }
                }
            } header: {
                Text("Audio & Log Export")
            } footer: {
                Text("Share exports a plain .txt snapshot off the main thread. Sensitive license and PCM bytes are never logged.")
            }

            Section {
                Picker("Glasses Mic Mode", selection: $micSettings.mode) {
                    ForEach(MicModeChoice.allCases) { mode in
                        Text(mode.title).tag(mode)
                    }
                }
                LabeledContent("Bluetooth", value: enterpriseSession.bluetoothState.humanDescription)
                LabeledContent("G2 Connection", value: enterpriseSession.overallPhase.rawValue)
                LabeledContent("Temples", value: "L: \(enterpriseSession.leftPhase.rawValue) · R: \(enterpriseSession.rightPhase.rawValue)")
                LabeledContent("Heartbeats Confirmed", value: "\(enterpriseSession.heartbeatCount)")
                if let metric = enterpriseSession.lastImageMetric {
                    LabeledContent("Last Image Tile", value: "\(metric.containerName) · \(metric.bytes)B (\(metric.blocks) blocks) · \(metric.durationMs)ms")
                }
                LabeledContent("Clock Sync") {
                    if let synced = enterpriseSession.lastClockSyncAt {
                        Text(enterpriseSession.clockDriftDetected ? "\(synced.formatted(date: .omitted, time: .shortened)) (drift)" : synced.formatted(date: .omitted, time: .shortened))
                            .foregroundStyle(enterpriseSession.clockDriftDetected ? .orange : .secondary)
                    } else {
                        Text("Not synced").foregroundStyle(.secondary)
                    }
                }
                LabeledContent(
                    "Non-EvenHub Frames (0x04/0x80)",
                    value: "\(bleDiag.enterpriseBusinessFrames) (\(bleDiag.lastEnterpriseServiceSummary))"
                )
                LabeledContent(
                    "AirPods / Car BT audio",
                    value: bleDiag.bluetoothAudioActive ? "Active (A2DP / CarAudio)" : "Idle"
                )
                LabeledContent(
                    "Audio route switches",
                    value: "\(bleDiag.routeChanges) (\(bleDiag.lastRouteSummary))"
                )
                Button("Reset counters") { bleDiag.resetCounters() }
                    .buttonStyle(.borderless)
            } header: {
                Text("Enterprise G2 Direct BLE")
            } footer: {
                Text("Direct BLE runs straight to your G2 temples without the Even Realities app. Switch Mic Mode to Hold to Talk or Phone Mic to reduce continuous BLE audio traffic.")
            }
            Section("Speech") {
                LabeledContent("Engine", value: stt.engine)
                LabeledContent("Hearing", value: stt.lastVolatile.isEmpty ? "—" : stt.lastVolatile)
                LabeledContent("Last sentence", value: stt.lastFinal.isEmpty ? "—" : stt.lastFinal)
                LabeledContent("Finalised after", value: stt.lastLatencyMs.map { "\($0) ms" } ?? "—")
                Button("Speak a test line") { voice.say("JOAT Brain, speaking from the phone.") }
            }
            Section("Keep-alive") {
                LabeledContent("Active", value: keepAlive.active ? "yes (\(keepAlive.mode))" : "no (\(keepAlive.mode))")
                LabeledContent("Route", value: keepAlive.route)
                HStack {
                    Button("Start") { keepAlive.start() }.buttonStyle(.borderless)
                    Spacer()
                    Button("Stop", role: .destructive) { keepAlive.stop() }.buttonStyle(.borderless)
                }
            }
            Section("System") {
                Text(systemSnapshot).font(.system(.caption, design: .monospaced))
            }
            Section {
                ForEach(Array(log.lines.enumerated().reversed()), id: \.offset) { _, line in
                    Text(line).font(.system(.caption, design: .monospaced))
                }
            } header: {
                HStack { Text("Log"); Spacer(); Button("Clear") { log.clear() }.font(.caption) }
            }
        }
        .scrollContentBackground(.hidden)
        .background(JoatTheme.surface.ignoresSafeArea())
        .navigationTitle("Diagnostics")
        .task {
            noteAudio = AudioCheck.saved()
            systemSnapshot = JOATRuntime.shared.endurance.snapshotSummary()
            shareLogURL = await Log.exportShareURLAsync(fallbackLines: log.lines)
        }
        .refreshable {
            noteAudio = AudioCheck.saved()
            systemSnapshot = JOATRuntime.shared.endurance.snapshotSummary()
            shareLogURL = await Log.exportShareURLAsync(fallbackLines: log.lines)
        }
    }
}

// MARK: - Agents

/// Configures the home Mac's Agent Terminal (Claude Code, Codex, Antigravity)
/// over Tailscale so the Mac mini stays headless while the glasses stay paired
/// to JOAT Brain on this iPhone.
struct AgentsView: View {
    @ObservedObject var model: MacTerminal = JOATRuntime.shared.macTerminal
    @State private var loginCode = ""
    @State private var copiedNote: String?
    @State private var workspaceTarget: WorkspaceSheetTarget?
    @State private var showingGeminiKeySheet = false
    @State private var addAccountTarget: AddAccountTarget?
    @State private var removalTarget: PendingAccountRemoval?

    private var readyAgents: [MacTerminal.AgentItem] {
        model.state.agents.filter { $0.installed && $0.loggedIn }
    }

    var body: some View {
        NavigationStack {
            List {
                connectionSection
                if model.configured, !readyAgents.isEmpty {
                    Section("Sessions") {
                        ForEach(readyAgents) { agent in
                            sessionRow(agent)
                        }
                    }
                }
                MacPairingSection(model: model)
                sharedConnectorsSection
                if let login = model.state.login {
                    loginSection(login)
                }
                ForEach(model.state.agents) { agent in
                    agentSection(agent)
                }
                if model.state.assistantSeat != nil || !(model.state.assistantOptions ?? []).isEmpty {
                    assistantSection
                }
                if let groups = model.state.accounts, !groups.isEmpty {
                    ForEach(groups) { group in
                        accountGroupSection(group)
                    }
                }
            }
            .listStyle(.insetGrouped)
            .scrollContentBackground(.hidden)
            .background(JoatTheme.surface.ignoresSafeArea())
            .navigationTitle("Agents")
            .toolbar {
                if model.configured {
                    ToolbarItem(placement: .primaryAction) {
                        Button {
                            Task { await model.refresh(sendRefreshAction: true) }
                        } label: {
                            Label("Refresh", systemImage: "arrow.clockwise")
                        }
                        .disabled(model.isPerformingAction)
                    }
                }
            }
            .task {
                if model.state.agents.isEmpty {
                    await model.refresh()
                } else {
                    await model.fetchState(quiet: true)
                }
            }
            .refreshable {
                await model.refresh(sendRefreshAction: true)
            }
            .onAppear { model.setViewVisible(true) }
            .onDisappear { model.setViewVisible(false) }
            .sheet(item: $workspaceTarget) { target in
                WorkspaceEditorSheet(target: target, model: model)
            }
            .sheet(isPresented: $showingGeminiKeySheet) {
                GeminiKeySheet(model: model)
            }
            .sheet(item: $addAccountTarget) { target in
                AddAccountSheet(target: target, model: model)
            }
            .confirmationDialog(
                removalTarget.map { "Remove “\($0.label)”?" } ?? "Remove account?",
                isPresented: Binding(
                    get: { removalTarget != nil },
                    set: { if !$0 { removalTarget = nil } }
                ),
                titleVisibility: .visible
            ) {
                if let target = removalTarget {
                    Button("Remove “\(target.label)”", role: .destructive) {
                        removalTarget = nil
                        Task { await model.removeAccount(provider: target.provider, profileId: target.profileId) }
                    }
                }
                Button("Cancel", role: .cancel) { removalTarget = nil }
            } message: {
                Text("Signs out and removes this saved CLI profile on your Mac.")
            }
        }
    }

    // MARK: Sections

    @ViewBuilder
    private var connectionSection: some View {
        Section {
            VStack(alignment: .leading, spacing: 10) {
                if !model.configured {
                    JoatHeroCard(
                        eyebrow: "Tailscale Terminal",
                        title: "Agent Terminal not linked",
                        subtitle: "Use Pair Mac below to connect Messages and Agent Terminal.",
                        icon: "terminal",
                        statusColor: JoatTheme.amber
                    ) {
                        JoatStatusPill(label: "Unconfigured", color: JoatTheme.amber, icon: "link.badge.plus")
                    }
                } else {
                    switch model.connectionState {
                    case .loading where model.state.agents.isEmpty:
                        JoatHeroCard(
                            eyebrow: "Tailscale Terminal",
                            title: "Connecting to your Mac…",
                            subtitle: "Reaching \(model.hostLabel ?? "Tailscale") for Claude Code, Codex, and Antigravity status.",
                            icon: "terminal.fill",
                            statusColor: JoatTheme.accent
                        ) {
                            HStack(spacing: 8) {
                                ProgressView().controlSize(.mini)
                                if let host = model.hostLabel {
                                    JoatStatusPill(label: host, color: JoatTheme.accent, icon: "network")
                                }
                            }
                        }

                    case .failed(let message):
                        JoatHeroCard(
                            eyebrow: "Tailscale Terminal",
                            title: "Mac unreachable",
                            subtitle: message,
                            icon: "exclamationmark.triangle.fill",
                            statusColor: JoatTheme.amber,
                            actionTitle: "Retry",
                            action: { Task { await model.refresh() } }
                        ) {
                            if let host = model.hostLabel {
                                JoatStatusPill(label: host, color: JoatTheme.amber, icon: "network.slash")
                            }
                        }

                    default:
                        JoatHeroCard(
                            eyebrow: "Tailscale Terminal",
                            title: readyAgents.isEmpty
                                ? "Mac connected · No agents ready"
                                : "Mac connected · \(readyAgents.count) \(readyAgents.count == 1 ? "agent" : "agents") ready",
                            subtitle: readyDetail,
                            icon: "terminal.fill",
                            statusColor: readyAgents.isEmpty ? JoatTheme.amber : JoatTheme.accent
                        ) {
                            ScrollView(.horizontal, showsIndicators: false) {
                                HStack(spacing: 8) {
                                    if let host = model.hostLabel {
                                        JoatStatusPill(label: host, color: JoatTheme.accent, icon: "network")
                                    }
                                    JoatStatusPill(
                                        label: "\(readyAgents.count)/\(max(model.state.agents.count, readyAgents.count)) Ready",
                                        color: readyAgents.isEmpty ? JoatTheme.amber : JoatTheme.accent,
                                        icon: "bolt.horizontal.fill"
                                    )
                                    if let seat = model.state.assistantSeat, !seat.isEmpty {
                                        JoatStatusPill(label: seatTitle(seat), color: JoatTheme.accent, icon: "sparkles")
                                    }
                                }
                            }
                        }
                    }
                }

                if let err = model.actionError, !err.isEmpty {
                    HStack(alignment: .top, spacing: 8) {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .foregroundStyle(JoatTheme.amber)
                        Text(err).font(.footnote)
                        Spacer()
                        Button { model.actionError = nil } label: {
                            Image(systemName: "xmark.circle.fill").foregroundStyle(.secondary)
                        }
                        .buttonStyle(.borderless)
                    }
                    .joatCardContainer(cornerRadius: 12, padding: 10)
                } else if let note = copiedNote ?? model.notice, !note.isEmpty {
                    HStack(alignment: .top, spacing: 8) {
                        Image(systemName: "checkmark.circle.fill")
                            .foregroundStyle(JoatTheme.accent)
                        Text(note).font(.footnote).foregroundStyle(.secondary)
                        Spacer()
                        Button {
                            copiedNote = nil
                            model.notice = nil
                        } label: {
                            Image(systemName: "xmark.circle.fill").foregroundStyle(.tertiary)
                        }
                        .buttonStyle(.borderless)
                    }
                    .joatCardContainer(cornerRadius: 12, padding: 10)
                }
            }
            .listRowInsets(EdgeInsets(top: 4, leading: 0, bottom: 4, trailing: 0))
            .listRowBackground(Color.clear)
            .listRowSeparator(.hidden)
        } footer: {
            if !model.configured {
                Text("Pairing stays on this iPhone across TestFlight updates.")
            } else if case .connected = model.connectionState, let host = model.hostLabel {
                Text("Connected via \(host). Open Agent Terminal from the glasses menu to pick a session and talk hands-free.")
            }
        }
    }

    private var readyDetail: String {
        if model.state.agents.isEmpty {
            return "Waiting for agent status from \(model.hostLabel ?? "your Mac")."
        }
        if readyAgents.isEmpty {
            return "Sign in or add a key below so agents can take instructions on the glasses."
        }
        let names = readyAgents.map(\.displayTitle).joined(separator: ", ")
        return "\(names) ready for the glasses."
    }

    @ViewBuilder
    private var sharedConnectorsSection: some View {
        let synced = model.state.connectors.filter(\.enabled)
        Section {
            NavigationLink {
                ConnectorsView()
            } label: {
                HStack(spacing: 10) {
                    Image(systemName: "point.3.connected.trianglepath.dotted")
                        .foregroundStyle(JoatTheme.accent)
                    VStack(alignment: .leading, spacing: 2) {
                        Text("MCP & REST Connectors")
                            .font(.subheadline.weight(.semibold))
                        Text(
                            synced.isEmpty
                                ? "Connect JOATLABS Publisher or remote MCPs to share with Mac agents"
                                : "Synced MCPs: \(synced.map(\.title).joined(separator: ", "))"
                        )
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                    }
                    Spacer()
                    if !synced.isEmpty {
                        JoatStatusPill(label: "\(synced.count) synced", color: JoatTheme.accent)
                    }
                }
                .padding(.vertical, 2)
            }
        } header: {
            Text("Shared Connectors")
        }
    }

    @ViewBuilder
    private func loginSection(_ login: MacTerminal.LoginProgress) -> some View {
        let providerLabel = MacTerminal.ProviderAccountGroup.defaultTitle(for: login.provider)
        Section {
            HStack {
                Label(loginTitle(for: login, provider: providerLabel), systemImage: loginIcon(for: login))
                    .font(.body.weight(.semibold))
                Spacer()
                if login.isActive {
                    ProgressView().controlSize(.small)
                }
            }
            if !login.message.isEmpty {
                Text(login.message).font(.footnote).foregroundStyle(.secondary)
            }
            if !login.isFinished {
                if let rawURL = login.url, let url = URL(string: rawURL) {
                    Button {
                        UIApplication.shared.open(url)
                    } label: {
                        Label("Open sign-in page in Safari", systemImage: "safari")
                    }
                    Button {
                        UIPasteboard.general.string = rawURL
                        copiedNote = "Copied sign-in link."
                    } label: {
                        Label("Copy sign-in link", systemImage: "doc.on.doc")
                    }
                }
                if let code = login.code, !code.isEmpty {
                    LabeledContent("Device code") {
                        Text(code)
                            .font(.system(.body, design: .monospaced).weight(.bold))
                            .textSelection(.enabled)
                    }
                    Button {
                        UIPasteboard.general.string = code
                        copiedNote = "Copied device code \(code)."
                    } label: {
                        Label("Copy device code", systemImage: "doc.on.doc")
                    }
                }
                if login.needsCode {
                    TextField("Paste sign-in code from browser", text: $loginCode)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .font(.system(.body, design: .monospaced))
                    Button {
                        let submitted = loginCode
                        Task {
                            if await model.submitLoginCode(submitted) {
                                loginCode = ""
                            }
                        }
                    } label: {
                        Label("Submit code", systemImage: "checkmark.circle.fill")
                    }
                    .disabled(loginCode.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || model.isPerformingAction)
                }
                Button(role: .destructive) {
                    Task { await model.cancelLogin() }
                } label: {
                    Label("Cancel sign-in", systemImage: "xmark.circle")
                }
            } else {
                Button("Dismiss") {
                    loginCode = ""
                    model.dismissFinishedLogin()
                }
            }
        } header: {
            Text("CLI Sign-In")
        }
    }

    @ViewBuilder
    private func sessionRow(_ agent: MacTerminal.AgentItem) -> some View {
        let pending = max(agent.pendingApprovals, agent.pendingApprovalItems.count)
        let switchingDisabled = model.connectionState != .connected || model.isPerformingAction
            || agent.busy || pending > 0
        DisclosureGroup {
            if let request = agent.pendingApprovalItems.first {
                Label(request.summary.isEmpty ? request.kind : request.summary, systemImage: "hand.raised")
                    .font(.callout)
                    .textSelection(.enabled)
            }
            ForEach(Array(agent.recentMessages.enumerated()), id: \.offset) { _, message in
                VStack(alignment: .leading, spacing: 4) {
                    Text(message.role == "user" ? "You" : (message.role == "status" ? "Status" : agent.displayTitle))
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.secondary)
                    Text(message.text)
                        .font(.system(.callout, design: .monospaced))
                        .textSelection(.enabled)
                }
                .padding(.vertical, 4)
            }
            Button {
                Task { await model.newSession(lane: agent.id, expectedConversationID: agent.conversationID) }
            } label: {
                Label("New session", systemImage: "plus.bubble")
            }
            .disabled(switchingDisabled)
            if !agent.sessions.isEmpty {
                Menu {
                    ForEach(agent.sessions) { item in
                        Button(item.label) {
                            Task { await model.resumeSession(provider: agent.id, sessionKey: item.key, expectedConversationID: agent.conversationID) }
                        }
                    }
                } label: {
                    Label("Resume session", systemImage: "clock.arrow.circlepath")
                }
                .disabled(switchingDisabled)
            }
        } label: {
            VStack(alignment: .leading, spacing: 4) {
                Text(agent.activeSessionTitle ?? agent.displayTitle)
                    .font(.headline)
                    .lineLimit(2)
                let status = pending > 0 ? "Approval needed" : (agent.busy ? "Working" : "Ready")
                Text([agent.activeSessionTitle == nil ? nil : agent.displayTitle,
                      model.connectionState == .connected ? status : "Last known session"]
                    .compactMap { $0 }.joined(separator: " · "))
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            }
        }
    }

    @ViewBuilder
    private func agentSection(_ agent: MacTerminal.AgentItem) -> some View {
        let badge = agentBadge(agent)
        let choices = modelChoices(for: agent)
        Section {
            HStack(alignment: .top, spacing: 10) {
                Image(systemName: badge.icon)
                    .foregroundStyle(badge.color)
                    .font(.title3)
                VStack(alignment: .leading, spacing: 2) {
                    Text(agent.displayTitle).font(.body.weight(.semibold))
                    if !agent.statusDetail.isEmpty {
                        Text(agent.statusDetail).font(.caption).foregroundStyle(.secondary)
                    } else if !agent.installed {
                        Text("Not installed on the Mac.").font(.caption).foregroundStyle(.secondary)
                    }
                }
                Spacer()
                JoatStatusPill(label: badge.label, color: badge.color)
            }
            .padding(.vertical, 2)

            if agent.installed {
                LabeledContent("Active session") {
                    Text(agent.activeSessionTitle ?? (agent.busy ? "Working…" : "Idle"))
                        .foregroundStyle(agent.activeSessionTitle != nil || agent.busy ? .primary : .secondary)
                        .lineLimit(1)
                        .truncationMode(.tail)
                }

                if !choices.isEmpty {
                    Picker("Model", selection: modelBinding(for: agent)) {
                        ForEach(choices, id: \.self) { option in
                            Text(option).tag(option)
                        }
                    }
                }

                Button {
                    workspaceTarget = WorkspaceSheetTarget(
                        provider: agent.provider,
                        title: agent.displayTitle,
                        cwd: agent.cwd
                    )
                } label: {
                    LabeledContent("Workspace") {
                        Text(shortPath(agent.cwd))
                            .font(.system(.footnote, design: .monospaced))
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .truncationMode(.middle)
                    }
                }
                .foregroundStyle(.primary)

            }

            if agent.provider.lowercased() == "antigravity" {
                Button {
                    showingGeminiKeySheet = true
                } label: {
                    Label(agent.loggedIn ? "Rotate Gemini API key…" : "Set Gemini API key…", systemImage: "key.fill")
                }
            } else if agent.installed && (!agent.loggedIn || agent.signIn == "unknown") {
                Button {
                    Task { await model.startLogin(provider: agent.provider) }
                } label: {
                    Label("Sign in on this iPhone…", systemImage: "person.badge.key")
                }
                .disabled(model.isPerformingAction)
            }
        } header: {
            Text(agent.displayTitle)
        }
    }

    private var assistantSection: some View {
        let choices = assistantChoices
        return Section {
            Picker("Assistant seat", selection: assistantSeatBinding) {
                ForEach(choices, id: \.self) { seat in
                    Text(seatTitle(seat)).tag(seat)
                }
            }
        } header: {
            Text("Mac Voice Assistant")
        } footer: {
            Text("Chooses which subscription answers general voice questions routed to your Mac.")
        }
    }

    @ViewBuilder
    private func accountGroupSection(_ group: MacTerminal.ProviderAccountGroup) -> some View {
        Section {
            if !group.installed {
                Text("\(group.title) CLI is not installed on the Mac.")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            } else {
                ForEach(group.profiles) { profile in
                    HStack(alignment: .center, spacing: 10) {
                        Image(systemName: profile.active ? "checkmark.circle.fill" : "circle")
                            .foregroundStyle(profile.active ? JoatTheme.accent : .secondary)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(profile.label).font(.body.weight(profile.active ? .semibold : .regular))
                            let sub = profileSubtitle(profile)
                            if !sub.isEmpty {
                                Text(sub).font(.caption).foregroundStyle(.secondary)
                            }
                        }
                        Spacer()
                        let pBadge = profileBadge(profile.state)
                        JoatStatusPill(label: pBadge.label, color: pBadge.color)
                        Menu {
                            if !profile.active {
                                Button {
                                    Task { await model.selectAccount(provider: group.provider, profileId: profile.profileId) }
                                } label: {
                                    Label("Use this account", systemImage: "checkmark.circle")
                                }
                            }
                            Button {
                                signInProfile(profile, in: group)
                            } label: {
                                Label("Sign in…", systemImage: "person.badge.key")
                            }
                            if !profile.isDefault {
                                Divider()
                                Button(role: .destructive) {
                                    removalTarget = PendingAccountRemoval(
                                        provider: group.provider,
                                        profileId: profile.profileId,
                                        label: profile.label
                                    )
                                } label: {
                                    Label("Remove account", systemImage: "trash")
                                }
                            }
                        } label: {
                            Image(systemName: "ellipsis.circle")
                                .font(.title3)
                                .foregroundStyle(.secondary)
                                .padding(.leading, 4)
                        }
                        .buttonStyle(.borderless)
                    }
                    .padding(.vertical, 2)
                    .swipeActions(edge: .trailing, allowsFullSwipe: false) {
                        if !profile.isDefault {
                            Button(role: .destructive) {
                                removalTarget = PendingAccountRemoval(
                                    provider: group.provider,
                                    profileId: profile.profileId,
                                    label: profile.label
                                )
                            } label: {
                                Label("Remove", systemImage: "trash")
                            }
                        }
                    }
                }
                Button {
                    addAccountTarget = AddAccountTarget(provider: group.provider, title: group.title)
                } label: {
                    Label("Add \(group.title) account…", systemImage: "person.crop.circle.badge.plus")
                }
            }
        } header: {
            Text("\(group.title) Accounts")
        }
    }

    // MARK: Helpers

    private func modelChoices(for agent: MacTerminal.AgentItem) -> [String] {
        var list: [String] = []
        if !agent.currentModel.isEmpty { list.append(agent.currentModel) }
        for opt in agent.modelOptions where !opt.isEmpty && !list.contains(opt) {
            list.append(opt)
        }
        return list
    }

    private func modelBinding(for agent: MacTerminal.AgentItem) -> Binding<String> {
        Binding(
            get: {
                if !agent.currentModel.isEmpty { return agent.currentModel }
                return agent.modelOptions.first ?? ""
            },
            set: { chosen in
                guard !chosen.isEmpty, chosen != agent.currentModel else { return }
                Task { await model.setModel(provider: agent.provider, model: chosen) }
            }
        )
    }

    private var assistantChoices: [String] {
        var list: [String] = []
        let raw = model.state.assistantOptions ?? ["claude", "codex", "local"]
        for opt in raw where !opt.isEmpty && !list.contains(opt) {
            list.append(opt)
        }
        if let current = model.state.assistantSeat, !current.isEmpty, !list.contains(current) {
            list.insert(current, at: 0)
        }
        return list
    }

    private var assistantSeatBinding: Binding<String> {
        Binding(
            get: { model.state.assistantSeat ?? assistantChoices.first ?? "claude" },
            set: { chosen in
                guard !chosen.isEmpty, chosen != model.state.assistantSeat else { return }
                Task { await model.setAssistantSeat(chosen) }
            }
        )
    }

    private func seatTitle(_ seat: String) -> String {
        switch seat.lowercased() {
        case "claude": return "Claude Code"
        case "codex": return "Codex"
        case "local", "mlx": return "Local MLX"
        default: return seat.capitalized
        }
    }

    private func signInProfile(_ profile: MacTerminal.AccountProfileItem, in group: MacTerminal.ProviderAccountGroup) {
        Task {
            if !profile.active {
                let ok = await model.selectAccount(provider: group.provider, profileId: profile.profileId)
                guard ok else { return }
            }
            _ = await model.startLogin(provider: group.provider)
        }
    }

    private func shortPath(_ path: String) -> String {
        let trimmed = path.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "Default" }
        if let range = trimmed.range(of: #"^/Users/[^/]+"#, options: .regularExpression) {
            return "~" + trimmed[range.upperBound...]
        }
        return trimmed
    }

    private func profileSubtitle(_ profile: MacTerminal.AccountProfileItem) -> String {
        let who = profile.email ?? (profile.isDefault ? "This Mac's default login" : "")
        return [who, profile.plan ?? ""].filter { !$0.isEmpty }.joined(separator: " · ")
    }

    private func agentBadge(_ agent: MacTerminal.AgentItem) -> (label: String, icon: String, color: Color) {
        if !agent.installed {
            return ("Not installed", "xmark.circle.fill", .secondary)
        }
        if !agent.loggedIn {
            let label = agent.provider.lowercased() == "antigravity" ? "Needs API key" : "Signed out"
            return (label, "exclamationmark.circle.fill", JoatTheme.amber)
        }
        let pending = max(agent.pendingApprovals, agent.pendingApprovalItems.count)
        if pending > 0 {
            return ("Approval (\(pending))", "hand.raised.circle.fill", JoatTheme.amber)
        }
        if agent.busy {
            return ("Working", "bolt.horizontal.circle.fill", JoatTheme.accent)
        }
        if agent.signIn == "unknown" {
            return ("Checking sign-in", "questionmark.circle.fill", .secondary)
        }
        return ("Ready", "checkmark.circle.fill", JoatTheme.accent)
    }

    private func profileBadge(_ state: String) -> (label: String, color: Color) {
        switch state.lowercased() {
        case "logged_in": return ("Signed in", JoatTheme.accent)
        case "limited": return ("Limit", JoatTheme.amber)
        case "logged_out": return ("Signed out", JoatTheme.amber)
        case "missing": return ("Not installed", .secondary)
        default: return ("Checking", .secondary)
        }
    }

    private func loginTitle(for login: MacTerminal.LoginProgress, provider: String) -> String {
        switch login.stage {
        case "done": return "\(provider) signed in"
        case "failed": return "\(provider) sign-in failed"
        case "cancelled": return "Sign-in cancelled"
        default: return "Sign in to \(provider)"
        }
    }

    private func loginIcon(for login: MacTerminal.LoginProgress) -> String {
        switch login.stage {
        case "done": return "checkmark.circle.fill"
        case "failed", "cancelled": return "exclamationmark.circle.fill"
        default: return "person.badge.key.fill"
        }
    }
}

private struct WorkspaceSheetTarget: Identifiable {
    let provider: String
    let title: String
    let cwd: String
    var id: String { provider }
}

private struct AddAccountTarget: Identifiable {
    let provider: String
    let title: String
    var id: String { provider }
}

private struct PendingAccountRemoval: Identifiable {
    let provider: String
    let profileId: String
    let label: String
    var id: String { "\(provider):\(profileId)" }
}

private struct WorkspaceEditorSheet: View {
    let target: WorkspaceSheetTarget
    @ObservedObject var model: MacTerminal
    @State private var cwd: String
    @State private var saving = false
    @Environment(\.dismiss) private var dismiss

    init(target: WorkspaceSheetTarget, model: MacTerminal) {
        self.target = target
        self.model = model
        _cwd = State(initialValue: target.cwd)
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    TextField("~/Developer/project", text: $cwd)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .font(.system(.body, design: .monospaced))
                } header: {
                    Text("Mac folder path")
                } footer: {
                    Text("Directory on your Mac where \(target.title) runs new Agent Terminal sessions.")
                }
                if let err = model.actionError, !err.isEmpty {
                    Section {
                        Text(err).font(.footnote).foregroundStyle(JoatTheme.amber)
                    }
                }
            }
            .navigationTitle("\(target.title) Workspace")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button(saving ? "Saving…" : "Save") {
                        saving = true
                        Task {
                            let ok = await model.setCwd(provider: target.provider, cwd: cwd)
                            saving = false
                            if ok { dismiss() }
                        }
                    }
                    .disabled(cwd.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || saving)
                }
            }
        }
        .tint(JoatTheme.accent)
    }
}

/// Write-only Gemini API key entry sheet for Antigravity on the Mac.
private struct GeminiKeySheet: View {
    @ObservedObject var model: MacTerminal
    @State private var key = ""
    @State private var saving = false
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    SecureField("Paste Gemini API key", text: $key)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                } header: {
                    Text("Gemini API Key")
                } footer: {
                    Text("Sent over Tailscale to your Mac and saved owner-only (0600) for Antigravity. Write-only: the Mac never sends this key back.")
                }
                if let err = model.actionError, !err.isEmpty {
                    Section {
                        Text(err).font(.footnote).foregroundStyle(JoatTheme.amber)
                    }
                }
            }
            .navigationTitle("Antigravity Key")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button(saving ? "Saving…" : "Save") {
                        saving = true
                        let entered = key
                        Task {
                            let ok = await model.setGeminiKey(entered)
                            saving = false
                            if ok {
                                key = ""
                                dismiss()
                            }
                        }
                    }
                    .disabled(key.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || saving)
                }
            }
        }
        .tint(JoatTheme.accent)
    }
}

private struct AddAccountSheet: View {
    let target: AddAccountTarget
    @ObservedObject var model: MacTerminal
    @State private var label = ""
    @State private var saving = false
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    TextField("Account label (e.g. Work, Personal)", text: $label)
                } header: {
                    Text("Profile Name")
                } footer: {
                    Text("Creates an isolated \(target.title) CLI home on your Mac and starts sign-in on this iPhone.")
                }
                if let err = model.actionError, !err.isEmpty {
                    Section {
                        Text(err).font(.footnote).foregroundStyle(JoatTheme.amber)
                    }
                }
            }
            .navigationTitle("New \(target.title) Account")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button(saving ? "Adding…" : "Add") {
                        saving = true
                        Task {
                            let ok = await model.addAccount(provider: target.provider, label: label)
                            saving = false
                            if ok { dismiss() }
                        }
                    }
                    .disabled(label.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || saving)
                }
            }
        }
        .tint(JoatTheme.accent)
    }
}

struct Step: View {
    let n: Int
    let text: String
    init(n: Int, _ text: String) { self.n = n; self.text = text }
    var body: some View {
        HStack(alignment: .top, spacing: 8) {
            Text("\(n).").font(.callout.monospacedDigit()).foregroundStyle(.secondary)
            Text(text).font(.callout)
        }
    }
}


private struct GlassAlertSettings: View {
    @ObservedObject private var session = JOATRuntime.shared.enterpriseSession
    @Environment(\.scenePhase) private var scenePhase

    @State private var phone = false
    @AppStorage(GlassAlerts.enabled, store: .standard) private var enabled = true
    @AppStorage(GlassAlerts.filter, store: .standard) private var filter = false
    @AppStorage(GlassAlerts.popups, store: .standard) private var popups = true
    @AppStorage(GlassAlerts.reconnect, store: .standard) private var reconnect = true
    @ObservedObject private var mail = JOATSettings.shared.mail
    @Environment(\.openURL) private var openURL

    var body: some View {
        Form {
            Picker("Destination", selection: $phone) {
                Text("Glasses").tag(false)
                Text("Phone").tag(true)
            }
            .pickerStyle(.segmented)
            .listRowBackground(Color.clear)
            if phone {
                Section("JOAT on this iPhone") {
                    Toggle("Glasses disconnected", isOn: $reconnect)
                        .onChange(of: reconnect) { _, value in
                            if !value { JOATRuntime.showReconnectNotice(false) }
                        }
                    Button("Open JOAT notification settings") {
                        if let url = URL(string: UIApplication.openNotificationSettingsURLString) { openURL(url) }
                    }
                }
            } else {
                Section {
                    LabeledContent("Right temple", value: session.systemBluetooth.rightSharing)
                    LabeledContent("Left temple", value: session.systemBluetooth.leftSharing)
                    Button("Check Bluetooth access") { session.refreshSystemBluetoothSnapshot() }
                } header: {
                    Text("iPhone system notifications")
                } footer: {
                    Text("In Settings → Bluetooth, tap ⓘ beside G2 and check Share System Notifications if available. For Messages and other apps, check Settings → Notifications → the app → Notification Center. Bluetooth access alone doesn’t confirm delivery. JOAT can’t select system apps for this connection.")
                }

                Section {
                    Toggle(isOn: $enabled) {
                        Label("JOAT alerts on glasses", systemImage: "eyeglasses")
                    }
                } footer: {
                    Text("These controls only affect JOAT cards. They don’t change iPhone system sharing.")
                }

                Section("JOAT sources") {
                    NavigationLink {
                        GlassAlertSources()
                    } label: {
                        LabeledContent {
                            Text("Select")
                        } label: {
                            Label("Automation apps", systemImage: "square.grid.2x2")
                        }
                    }
                    NavigationLink {
                        Form {
                            Section("JOAT features") {
                                GlassSourceToggle("Mail", channel: "Mail", icon: "envelope")
                                GlassSourceToggle("Pomodoro", channel: "Pomodoro", icon: "timer")
                            }
                            Section {
                                GlassSourceToggle("Mac Messages previews", channel: "Messages", icon: "desktopcomputer")
                            } footer: {
                                Text("Optional previews of synced conversations. Leave off to avoid duplicates. Reading and sending messages work independently.")
                            }
                        }
                        .navigationTitle("JOAT alerts")
                        .navigationBarTitleDisplayMode(.inline)
                    } label: {
                        Label("JOAT alerts", systemImage: "bell.badge")
                    }
                }
                .disabled(!enabled)

                Section {
                    Toggle("JOAT pop-ups", isOn: $popups)
                } header: {
                    Text("Display")
                } footer: {
                    Text("With pop-ups off, new alerts stay in the glasses inbox until you read or clear them.")
                }
                .disabled(!enabled)
                Section {
                    Toggle("Filter messages and mail", isOn: $filter)
                    if filter { Toggle("Direct mail only", isOn: $mail.directOnly) }
                    if let cards = JOATRuntime.shared.brain?.cards {
                        NavigationLink("Review filtered alerts") { FilteredAlerts(cards: cards) }
                    }
                } footer: {
                    Text(filter ? "Check unknown senders for spam. If on-device screening is unavailable, your configured AI provider may receive the sender and message text. Direct mail also excludes automated messages." : "Show all JOAT alerts from enabled sources, including unknown senders and bulk mail.")
                }
                .disabled(!enabled)
                Section {
                    NavigationLink("iPhone automation setup") { GlassAutomationSetup() }
                        .disabled(!enabled)
                }
            }
        }
        .navigationTitle("Notifications")
        .navigationBarTitleDisplayMode(.inline)
        .onAppear { session.refreshSystemBluetoothSnapshot() }
        .onChange(of: scenePhase) { _, phase in
            if phase == .active { session.refreshSystemBluetoothSnapshot() }
        }
        .onChange(of: filter) { _, _ in JOATRuntime.shared.brain?.mail.onChange?() }
        .onChange(of: enabled) { _, _ in JOATRuntime.shared.brain?.cards.preferencesChanged() }
        .onChange(of: popups) { _, _ in JOATRuntime.shared.brain?.cards.preferencesChanged() }
    }
}

private struct QuickNotePreferences: View {
    @AppStorage(QuickNotes.micPreferenceKey, store: JOATSettings.resolveDefaultStore()) private var microphone = "default"
    @AppStorage(QuickNotes.cuePopupKey, store: JOATSettings.resolveDefaultStore()) private var popups = true
    @AppStorage(QuickNotes.cueDurationKey, store: JOATSettings.resolveDefaultStore()) private var duration = 5
    @ObservedObject private var notes = JOATSettings.shared.notes
    @AppStorage(QuickNotes.transcriptKey, store: JOATSettings.resolveDefaultStore()) private var transcript = true

    var body: some View {
        Form {
            Section {
                Picker("Voice input", selection: $microphone) {
                    Text("Use JOAT setting").tag("default")
                    Text("Glasses").tag("glasses")
                    Text("iPhone").tag("phone")
                }
                .pickerStyle(.inline)
            } header: { Text("Voice input") } footer: {
                Text("Applies to new Quick Notes. You can switch microphones for one note on your glasses.")
            }
            Section {
                Toggle("Live transcript", isOn: $transcript)
            } header: { Text("Glasses display") } footer: {
                Text("You can hide the live transcript on your glasses and still see it on your iPhone.")
            }
            Section {
                Toggle("AI cues", isOn: $notes.aiCuesEnabled)
                if notes.aiCuesEnabled {
                    Toggle("Show cue pop-ups", isOn: $popups)
                    if popups {
                        Picker("Cue duration", selection: $duration) {
                            ForEach(QuickNotes.cueDurations, id: \.self) { value in
                                Text("\(value) seconds").tag(value)
                            }
                        }
                    }
                }
            } header: { Text("AI cues") } footer: {
                Text("Cues can use the prep folder selected in Notes. Turn off pop-ups to read cues from the note when you choose.")
            }
            Section {
                Toggle("Keep recording on iPhone", isOn: $notes.saveNoteAudio)
            } header: { Text("Quick Notes") } footer: {
                Text("Save audio as a WAV file with your note. You can still save the transcript without audio.")
            }
        }
        .navigationTitle("Quick Notes")
    }
}

private struct FilteredAlerts: View {
    @ObservedObject var cards: Cards

    var body: some View {
        List {
            if cards.review.isEmpty {
                ContentUnavailableView("No filtered alerts", systemImage: "tray")
            } else {
                Section {
                    ForEach(cards.review.reversed(), id: \.id) { card in
                        VStack(alignment: .leading, spacing: 6) {
                            Text(card.source).font(.headline)
                            Text(card.channel).font(.caption).foregroundStyle(.secondary)
                            Text(card.summary).lineLimit(4)
                            if cards.allows(card.channel) {
                                Button("Restore to glasses inbox") { cards.restore(card.id) }
                                    .buttonStyle(.borderless)
                            } else {
                                Text("Enable this source to restore.").font(.footnote)
                            }
                        }
                    }
                } footer: {
                    Text("The latest 100 filtered or interrupted alerts stay here. Restoring an alert keeps it unread and silent.")
                }
            }
        }
        .navigationTitle("Filtered alerts")
    }
}

private struct GlassAlertSources: View {
    @State private var search = ""
    @State private var names = [String]()

    private func reload() {
        let apps = GlassAlerts.receivedApps(matching: search)
        if apps != names { names = apps }
    }

    var body: some View {
        List {
            if names.isEmpty {
                if search.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    ContentUnavailableView("No app alerts yet", systemImage: "bell",
                        description: Text("Apps appear after an iPhone automation sends an alert to JOAT. Alerts shared directly with G2 over Bluetooth are unavailable here."))
                    NavigationLink("iPhone automation setup") { GlassAutomationSetup() }
                } else {
                    ContentUnavailableView.search(text: search)
                }
            } else {
                Section {
                    ForEach(names, id: \.self) { name in
                        GlassSourceToggle(name, channel: GlassAlerts.phonePrefix + name,
                                          icon: name == "Messages" ? "message.fill" : "square.grid.2x2.fill")
                    }
                } footer: {
                    Text("These apps sent alerts through iPhone automations. Turning an app off hides its saved alerts and stops new ones in JOAT. Direct Bluetooth sharing stays separate.")
                }
            }
        }
        .navigationTitle("Automation apps")
        .navigationBarTitleDisplayMode(.inline)
        .searchable(text: $search, placement: .navigationBarDrawer(displayMode: .always), prompt: "Search apps")
        .onAppear { reload() }
        .onChange(of: search) { _, _ in reload() }
        .onReceive(NotificationCenter.default.publisher(for: UserDefaults.didChangeNotification)) { _ in reload() }
    }
}

private struct GlassAutomationSetup: View {
    @State private var names = [String]()
    @State private var adding = false
    @State private var draft = ""

    private var proposedName: String {
        GlassAlerts.cleanName(draft)
    }

    private var canRegister: Bool {
        !proposedName.isEmpty && draft.trimmingCharacters(in: .whitespacesAndNewlines).count <= 32 &&
            !(["Messages"] + names).contains { $0.lowercased() == proposedName.lowercased() }
    }

    private func reload() {
        let incoming = UserDefaults.standard.stringArray(forKey: GlassAlerts.shortcutNames) ?? []
        let sorted = incoming.filter { $0.lowercased() != "messages" }.sorted()
        if sorted != names { names = sorted }
    }

    var body: some View {
        Form {
            Section {
                GlassSourceToggle("Messages", channel: GlassAlerts.phoneMessages, icon: "message.fill")
                DisclosureGroup("Set up Messages on this iPhone") {
                    Text("In Shortcuts → Automation, create or edit a Message automation. Choose your senders and Run Immediately. A space in Message Contains skips replies like “OK” and single emoji.")
                    Text("Add Show Text on Glasses. For From, select Sender from the incoming message. For Message, select Content. Leave Group empty.")
                    if let file = Bundle.main.url(forResource: "JOAT iPhone Alerts", withExtension: "shortcut") {
                        ShareLink(item: file) {
                            Label("Save preset to Files", systemImage: "square.and.arrow.up")
                        }
                        Text("Alternatively, open the saved file in Files and add it to Shortcuts. Run JOAT iPhone Alerts with the incoming Message as input instead of adding the action twice.")
                    }
                    Text("Enable the automation on this phone. Only matching messages reach JOAT, even with JOAT filtering off.")
                }
            }
            Section {
                ForEach(names, id: \.self) { name in
                    GlassSourceToggle(name, channel: GlassAlerts.phonePrefix + name, icon: "square.grid.2x2.fill")
                }
                Button {
                    draft = ""
                    adding = true
                } label: {
                    Label("Add automation source", systemImage: "plus.circle")
                }
            } header: { Text("Show Alert on Glasses") } footer: {
                Text("Use the App name from your Shortcut to set a preference before its first alert. Adding a name does not connect an app.")
            }
        }
        .alert("Add automation source", isPresented: $adding) {
            TextField("App name", text: $draft)
            Button("Cancel", role: .cancel) {}
            Button("Add") {
                guard canRegister, GlassAlerts.register(proposedName) != nil else { return }
                reload()
            }.disabled(!canRegister)
        } message: {
            Text("Use the same App name as in Show Alert on Glasses (up to 32 characters). Set up the automation separately in Shortcuts.")
        }
        .navigationTitle("iPhone automation setup")
        .navigationBarTitleDisplayMode(.inline)
        .onAppear { reload() }
        .onReceive(NotificationCenter.default.publisher(for: UserDefaults.didChangeNotification)) { _ in reload() }
    }
}

private struct GlassSourceToggle: View {
    let name: String
    let icon: String
    @AppStorage private var enabled: Bool

    init(_ name: String, channel: String, icon: String) {
        self.name = name
        self.icon = icon
        _enabled = AppStorage(wrappedValue: GlassAlerts.defaultAllowed(channel), GlassAlerts.sourceKey(channel), store: .standard)
    }

    var body: some View {
        Toggle(isOn: $enabled) {
            Label {
                Text(name)
            } icon: {
                Image(systemName: icon)
                    .font(.system(size: 16, weight: .medium))
                    .foregroundStyle(.white)
                    .frame(width: 28, height: 28)
                    .background(icon == "message.fill" ? Color.green : Color(white: 0.18),
                                in: RoundedRectangle(cornerRadius: 7, style: .continuous))
            }
        }
        .onChange(of: enabled) { _, _ in JOATRuntime.shared.brain?.cards.preferencesChanged() }
    }
}
