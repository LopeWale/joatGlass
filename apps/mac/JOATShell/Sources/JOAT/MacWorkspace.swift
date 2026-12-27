import SwiftUI

private struct WorkspaceDestinationKey: FocusedValueKey {
    typealias Value = Binding<String>
}

extension FocusedValues {
    var workspaceDestination: Binding<String>? {
        get { self[WorkspaceDestinationKey.self] }
        set { self[WorkspaceDestinationKey.self] = newValue }
    }
}

struct MacNavigationCommands: Commands {
    @FocusedValue(\.workspaceDestination) private var destination

    var body: some Commands {
        CommandMenu("Go") {
            ForEach(Array(MacDestination.allCases.enumerated()), id: \.element) { index, page in
                Button(page.title) { destination?.wrappedValue = page.rawValue }
                    .keyboardShortcut(KeyEquivalent(Character(String(index + 1))), modifiers: .command)
                    .disabled(destination == nil)
            }
        }
    }
}

enum MacDestination: String, CaseIterable, Identifiable {
    case overview, glasses, intelligence, news, access, diagnostics

    var id: String { rawValue }
    var title: String { rawValue.capitalized }
    var symbol: String {
        switch self {
        case .overview: "square.grid.2x2"
        case .glasses: "eyeglasses"
        case .intelligence: "brain"
        case .news: "newspaper"
        case .access: "hand.raised"
        case .diagnostics: "waveform.path.ecg"
        }
    }
}

/// Presentation of the existing engine snapshot. A fresh file alone cannot
/// prove that this shell owns a running engine, or that the iPhone reaches it.
/// The glasses connect to JOAT Brain on the iPhone, never to this Mac, so
/// nothing here claims to know whether they are connected.
struct MacReadiness {
    let status: EngineStatus
    let engineRunning: Bool
    var now = Date()

    /// The phone keeps a request open for up to 25 seconds, so a linked,
    /// running JOAT Brain is heard from well inside this.
    static let phoneWindow: TimeInterval = 90

    var isLive: Bool { engineRunning && status.isFresh }
    var phoneSeen: Bool { isLive && status.phone.lastSeen > 0 }
    var phoneConnected: Bool {
        phoneSeen && now.timeIntervalSince1970 - status.phone.lastSeen < Self.phoneWindow
    }
    /// The older route: the JOAT plugin inside the Even app, dialing this Mac.
    var relayConnected: Bool { isLive && status.glasses == "connected" }
    var linked: Bool { phoneConnected || relayConnected }
    var ready: Bool { linked && status.stt == "ready" && status.llm == "ready" }

    var title: String {
        if !engineRunning { return "Start JOAT to get connected" }
        if !isLive { return "Waiting for the engine" }
        if !linked { return phoneSeen ? "Your iPhone is away" : "Connect your iPhone" }
        if !ready { return "Getting your assistant ready" }
        return "Your Mac is ready"
    }

    var detail: String {
        if !engineRunning { return "Start the engine so your iPhone and glasses can use this Mac." }
        if !isLive { return "The engine is running, but a current status update has not arrived." }
        if !linked {
            return phoneSeen
                ? "This Mac last heard from JOAT Brain at \(phoneLastSeen). Open it on your iPhone to reconnect."
                : "Open JOAT Brain on your iPhone. If it isn’t linked to this Mac yet, scan the pairing code in Glasses."
        }
        if !ready { return "Your iPhone is linked. Speech or the language model on this Mac is still getting ready." }
        return phoneConnected
            ? "Your iPhone is linked. Messages and your agents are available from the glasses."
            : "The JOAT plugin in the Even app is connected to this Mac."
    }

    private var phoneLastSeen: String {
        Date(timeIntervalSince1970: status.phone.lastSeen).formatted(date: .omitted, time: .shortened)
    }

    var phoneValue: String {
        guard isLive else { return "Not reporting" }
        if phoneConnected { return "Connected" }
        return phoneSeen ? "Last seen \(phoneLastSeen)" : "Not seen yet"
    }

    var messagesValue: String {
        guard isLive else { return "Not reporting" }
        return ["ready": "Ready", "read_only": "Read only", "checking": "Checking",
                "not_responding": "Not responding", "unreadable": "Needs access"][status.phone.messages] ?? "Off"
    }

    var messagesDetail: String {
        guard isLive else { return "Reads and sends through Messages on this Mac" }
        switch status.phone.messages {
        case "read_only":
            return "To send, allow JOAT to control Messages in System Settings › Privacy & Security › Automation."
        case "not_responding":
            return "Messages on this Mac didn’t answer. JOAT is checking again."
        case "unreadable":
            return "Allow JOAT in System Settings › Privacy & Security › Full Disk Access."
        default:
            return "Reads and sends through Messages on this Mac"
        }
    }

    static func agentTitle(_ provider: String) -> String {
        ["claude": "Claude", "codex": "Codex", "antigravity": "Antigravity"][provider] ?? provider.capitalized
    }

    func agentValue(_ agent: EngineStatus.Phone.Agent) -> String {
        guard isLive else { return "Not reporting" }
        return ["ready": "Ready", "running": "Working", "approval_required": "Needs approval",
                "signed_out": "Signed out", "not_installed": "Not installed"][agent.state] ?? "Checking"
    }

    func agentDetail(_ agent: EngineStatus.Phone.Agent) -> String {
        switch agent.state {
        case "not_installed": return "Install it on this Mac to use it from the glasses."
        case "signed_out": return "Sign in from Agents in JOAT Brain on your iPhone."
        default: return agent.model.isEmpty || agent.model == "default" ? "Default model" : "Model: \(agent.model)"
        }
    }

    func agentHealthy(_ agent: EngineStatus.Phone.Agent) -> Bool {
        isLive && ["ready", "running", "approval_required"].contains(agent.state)
    }

    func value(_ value: String) -> String {
        isLive ? value.replacingOccurrences(of: "_", with: " ").capitalized : "Not reporting"
    }
}

struct WorkspacePage<Content: View>: View {
    let title: String
    let subtitle: String
    @ViewBuilder let content: () -> Content

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 24) {
                VStack(alignment: .leading, spacing: 6) {
                    Text(title).font(.largeTitle.weight(.semibold))
                    Text(subtitle).font(.callout).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                content()
            }
            .frame(maxWidth: 900, alignment: .leading)
            .padding(28)
            .frame(maxWidth: .infinity, alignment: .topLeading)
        }
    }
}

struct ServiceRow: View {
    let title: String
    let symbol: String
    let value: String
    var detail: String? = nil
    var healthy = false

    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            Image(systemName: symbol).font(.title3).foregroundStyle(.secondary)
                .frame(width: 24, height: 24)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 3) {
                Text(title).font(.headline)
                if let detail {
                    Text(detail).font(.callout).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            Spacer(minLength: 12)
            Label(value, systemImage: healthy ? "checkmark.circle.fill" : "circle.dotted")
                .font(.callout)
                .foregroundStyle(healthy ? Color.green : Color.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(.vertical, 10)
        .accessibilityElement(children: .combine)
    }
}

/// Claude, Codex and Antigravity as the glasses' Agent Terminal sees them.
struct AgentStatusRows: View {
    let readiness: MacReadiness

    var body: some View {
        if readiness.isLive && !readiness.status.phone.agents.isEmpty {
            ForEach(Array(readiness.status.phone.agents.enumerated()), id: \.offset) { index, agent in
                if index > 0 { Divider() }
                ServiceRow(title: MacReadiness.agentTitle(agent.provider), symbol: "terminal",
                           value: readiness.agentValue(agent), detail: readiness.agentDetail(agent),
                           healthy: readiness.agentHealthy(agent))
            }
        } else {
            WorkspaceNotice(text: readiness.isLive ? "No agents are set up on this Mac."
                                                  : "Agent status appears when the engine is running.")
                .padding(.vertical, 10)
        }
    }
}

struct WorkspaceNotice: View {
    let text: String
    var isError = false

    var body: some View {
        Label(text, systemImage: isError ? "exclamationmark.circle" : "info.circle")
            .font(.callout)
            .foregroundStyle(isError ? Color.orange : Color.secondary)
            .fixedSize(horizontal: false, vertical: true)
            .textSelection(.enabled)
    }
}

struct PrimaryGlassAction: ViewModifier {
    func body(content: Content) -> some View {
        if #available(macOS 26.0, *) {
            content.buttonStyle(.glassProminent).controlSize(.large)
        } else {
            content.buttonStyle(.borderedProminent).controlSize(.large)
        }
    }
}

extension View {
    func primaryGlassAction() -> some View { modifier(PrimaryGlassAction()) }
}
