import AccessoryNotifications
import AccessorySetupKit
import SwiftUI

/// The caller owns registration and must supply the accessory endpoint identified
/// by the approved transport. An ANCS authorization flag cannot identify it.
@available(iOS 26.5, *)
@MainActor
private struct SystemNotificationApps: View {
    let session: ASAccessorySession
    let endpoint: UUID
    let activeEndpoint: @MainActor () -> UUID?
    @Environment(\.scenePhase) private var phase
    @AppStorage(ForwardingPreferences.enabledKey, store: UserDefaults(suiteName: ForwardingPreferences.group))
    private var forwarding = true
    @AppStorage(ForwardingPreferences.popupKey, store: UserDefaults(suiteName: ForwardingPreferences.group))
    private var popups = true
    @State private var decision: ForwardingDecision?
    @State private var failure: String?
    @State private var presenting = false
    @State private var generation = UUID()

    private var selectedAccessory: ASAccessory? {
        guard activeEndpoint() == endpoint else { return nil }
        return session.accessories.first {
            $0.bluetoothIdentifier == endpoint && $0.state == .authorized
        }
    }

    static func description(_ value: ForwardingDecision) -> String {
        switch value {
        case .allow: return "All eligible apps"
        case .limited: return "Selected apps"
        case .deny: return "Off"
        case .undetermined: return "Set up"
        @unknown default: return "Unknown"
        }
    }

    var body: some View {
        Section {
            Button {
                guard !presenting, phase == .active else { return }
                presenting = true
                generation = UUID()
            } label: {
                HStack {
                    Label("Mobile apps", systemImage: "square.grid.2x2")
                    Spacer()
                    if presenting {
                        ProgressView()
                    } else {
                        Text(decision.map(Self.description) ?? "Check access")
                            .foregroundStyle(.secondary)
                    }
                }
            }
            .disabled(presenting || phase != .active)
            if decision == .allow || decision == .limited {
                Toggle("Glasses notifications", isOn: $forwarding)
                Toggle("Notification pop-ups", isOn: $popups).disabled(!forwarding)
            }
        } footer: {
            Text(failure ?? "Choose which iPhone apps can forward notifications to this G2 in iOS settings.")
        }
        .task(id: generation) {
            let ticket = generation
            guard !Task.isCancelled else { return }
            await update(interactive: presenting, ticket: ticket)
            if generation == ticket { presenting = false }
        }
        .onChange(of: phase) { _, next in
            if next == .active && !presenting {
                generation = UUID()
            }
        }
        .onDisappear {
            generation = UUID()
            presenting = false
        }
    }

    private func update(interactive: Bool, ticket: UUID) async {
        failure = nil
        decision = nil
        guard let accessory = selectedAccessory else {
            failure = "This G2 isn't registered for iPhone notification forwarding."
            return
        }
        let center = AccessoryNotificationCenter()
        do {
            var value = try await center.forwardingStatus(for: accessory)
            guard generation == ticket, !Task.isCancelled else { return }
            guard selectedAccessory != nil else { throw AccessoryError.unsupportedAccessory }
            if interactive && phase == .active {
                if value == .undetermined {
                    _ = try await center.requestForwarding(for: accessory)
                } else {
                    _ = try await center.presentSettings(for: accessory, scenePersistentIdentifier: nil)
                }
                guard generation == ticket, !Task.isCancelled else { return }
                guard selectedAccessory != nil else { throw AccessoryError.unsupportedAccessory }
                value = try await center.forwardingStatus(for: accessory)
            }
            guard generation == ticket, !Task.isCancelled else { return }
            guard selectedAccessory != nil else { throw AccessoryError.unsupportedAccessory }
            decision = value
        } catch {
            guard generation == ticket, !Task.isCancelled else { return }
            switch error {
            case AccessoryError.unsupportedAccessory:
                failure = "This G2 is unavailable for notification forwarding."
            case AccessoryError.accessoryNotificationsUnavailable, AccessoryError.unsupportedPlatform:
                failure = "iOS notification forwarding is unavailable on this iPhone."
            default:
                failure = "Couldn’t verify the current iPhone selection. Try again."
            }
        }
    }
}

/// Manage forwarding only for a currently authenticated, Apple-registered
/// accessory. Never migrate pairing, open a second BLE link, or guess a side.
@available(iOS 26.5, *)
@MainActor
struct PhoneForwardingSettings: View {
    @ObservedObject var manager: EnterpriseG2SessionManager
    @State private var registration: ASAccessorySession?
    @State private var registered = Set<UUID>()
    @State private var token = UUID()

    static func match(pair: Set<UUID>, authorized: Set<UUID>) -> UUID? {
        guard pair.count == 2 else { return nil }
        let matches = pair.intersection(authorized)
        return matches.count == 1 ? matches.first : nil
    }

    private var endpoint: UUID? {
        Self.match(pair: manager.notificationEndpoints, authorized: registered)
    }

    var body: some View {
        Group {
            if let registration, let endpoint {
                SystemNotificationApps(session: registration, endpoint: endpoint,
                    activeEndpoint: { self.endpoint })
                    .id(endpoint)
            }
            SystemAlertAccess(manager: manager, reason: availability)
        }
        .onAppear { start() }
        .onDisappear {
            token = UUID()
            registered = []
            registration?.invalidate()
            registration = nil
        }
    }

    private var availability: String? {
        guard Self.configured else {
            return "This build can check Bluetooth sharing but cannot select individual iPhone apps."
        }
        guard !manager.notificationEndpoints.isEmpty else { return "Connect the saved G2 pair to check app selection." }
        guard endpoint != nil else { return "No unique G2 registration for iPhone notification forwarding." }
        return nil
    }

    private static let configured: Bool = {
        let supports = Bundle.main.object(forInfoDictionaryKey: "NSAccessorySetupKitSupports") as? [String]
        return supports?.contains("Bluetooth") == true && ForwardingPackage(appURL: Bundle.main.bundleURL).complete
    }()

    private func start() {
        guard registration == nil, Self.configured else { return }
        let session = ASAccessorySession()
        registration = session
        let ticket = UUID()
        token = ticket
        session.activate(on: .main) { [weak session] event in
            let invalidated = event.eventType == .invalidated
            Task { @MainActor in
                guard ticket == token, let session, registration === session else { return }
                if invalidated {
                    registered = []
                    registration = nil
                    return
                }
                registered = Set(session.accessories.compactMap {
                    $0.state == .authorized ? $0.bluetoothIdentifier : nil
                })
            }
        }
    }
}

/// A Bluetooth authorization check cannot stand in for per-app consent.
struct SystemAlertAccess: View {
    @ObservedObject var manager: EnterpriseG2SessionManager
    let reason: String?

    var body: some View {
        Section {
            if reason != nil {
                LabeledContent {
                    Text("Unavailable").foregroundStyle(.secondary)
                } label: {
                    Label("Mobile apps", systemImage: "square.grid.2x2")
                }
            }
            NavigationLink {
                Form {
                    Section("Share System Notifications") {
                        LabeledContent("Right temple", value: manager.systemBluetooth.rightSharing)
                        LabeledContent("Left temple", value: manager.systemBluetooth.leftSharing)
                        Button("Check Bluetooth access") { manager.refreshSystemBluetoothSnapshot() }
                    }
                    Section {
                        Text("In Settings → Bluetooth, tap ⓘ beside G2 and check Share System Notifications if available.")
                        Text("In Settings → Notifications, choose Messages or another app and check Notification Center and Show Previews. Always showing previews can expose private content on the Lock Screen.")
                    } header: {
                        Text("On your iPhone")
                    } footer: {
                        Text("Authorization alone doesn’t confirm delivery to the glasses.")
                    }
                }
                .navigationTitle("Bluetooth sharing")
                .navigationBarTitleDisplayMode(.inline)
                .onAppear { manager.refreshSystemBluetoothSnapshot() }
            } label: {
                Label("Bluetooth sharing", systemImage: "eyeglasses")
            }
        } header: {
            Text("iPhone notifications")
        } footer: {
            if let reason { Text(reason) }
        }
    }
}
