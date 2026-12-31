import Foundation
import Combine

/// The way back to the glasses: one downlink JSON object to every
/// authenticated plugin. EnterpriseGlassesLink implements it.
protocol PluginLink: AnyObject {
    func send(_ object: [String: Any])
    /// False when a live capture must wait for transport or page ownership.
    @MainActor func recoverQuickNoteInput(source: String) -> Bool
}

extension PluginLink {
    @MainActor func recoverQuickNoteInput(source: String) -> Bool {
        send(["kind": "audio.control", "open": true, "source": source,
              "reason": "quicknotes", "recoverStalledInput": true])
        return true
    }
}

/// One feature ported from the Mac engine (apps/mac/joat). It answers the
/// same uplinks with the same downlinks the Mac does, so the plugin's pages
/// render unchanged.
protocol BrainFeature: AnyObject {
    var name: String { get }
    /// Uplink kinds this feature wants. `input` is shared: a feature that
    /// takes it must ignore events for pages it does not own.
    var uplinkKinds: Set<String> { get }
    /// A plugin just authenticated: push what the Mac pushes on connect.
    func pluginConnected()
    func handle(kind: String, message: [String: Any])
}

/// Hands each uplink to the features that own its kind, on the main queue.
/// Anything nobody owns is counted and logged, so a live session shows which
/// Mac behaviour the phone still lacks.
final class FeatureRouter {
    private var features: [BrainFeature] = []
    private var unhandled: [String: Int] = [:]

    func register(_ feature: BrainFeature) {
        features.append(feature)
        Log.add("feature registered: \(feature.name) owns \(feature.uplinkKinds.sorted())")
    }

    func pluginConnected() {
        DispatchQueue.main.async { self.features.forEach { $0.pluginConnected() } }
    }

    func route(kind: String, message: [String: Any], raw: String) {
        let deliver = { @MainActor in
            let owners = self.features.filter { $0.uplinkKinds.contains(kind) }
            guard !owners.isEmpty else {
                let n = (self.unhandled[kind] ?? 0) + 1
                self.unhandled[kind] = n
                if n == 1 || n % 25 == 0 {
                    Log.add("unhandled uplink '\(kind)' ×\(n): \(raw.prefix(200))")
                }
                return
            }
            owners.forEach { $0.handle(kind: kind, message: message) }
        }
        if Thread.isMainThread {
            MainActor.assumeIsolated { deliver() }
        } else {
            DispatchQueue.main.async { deliver() }
        }
    }
}

/// Live Bluetooth, R1 Ring, G2 Mic Re-arm, and Classic-BT A2DP telemetry +
/// A/B isolation settings surfaced in `HomeView` and `DiagnosticsView`.
@MainActor
final class BleDiagnostics: ObservableObject {
    static let shared = BleDiagnostics()
    static let micModeKey = "joat.mic.mode"

    nonisolated static func currentMicModeRaw() -> String {
        JOATSettings.currentMicModeRaw()
    }

    @Published var micMode: MicModeChoice = JOATSettings.shared.mic.mode {
        didSet {
            if !isSyncingSettings, JOATSettings.shared.mic.mode != micMode {
                JOATSettings.shared.mic.mode = micMode
            }
            pushPolicyToActiveServer()
        }
    }

    @Published private(set) var routeChanges: Int = 0
    @Published private(set) var lastRouteSummary: String = "—"
    @Published private(set) var notificationServiceFrames = 0
    @Published private(set) var enterpriseBusinessFrames: Int = 0
    @Published private(set) var lastEnterpriseServiceSummary: String = "None recorded"
    @Published private(set) var bluetoothAudioActive: Bool = false

    weak var activeLink: PluginLink?
    var isActiveLinkConnected: (() -> Bool)?
    private var isSyncingSettings = false
    private var cancellables: Set<AnyCancellable> = []
    private let stamp: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "HH:mm:ss"
        return f
    }()

    private init() {
        JOATSettings.shared.mic.$mode
            .dropFirst()
            .sink { [weak self] next in
                guard let self, self.micMode != next else { return }
                self.isSyncingSettings = true
                self.micMode = next
                self.isSyncingSettings = false
            }
            .store(in: &cancellables)
    }

    func pushPolicyToActiveServer() {
        guard let link = activeLink, isActiveLinkConnected?() ?? true else { return }
        syncPolicy(to: link)
    }

    func syncPolicy(to link: PluginLink) {
        link.send([
            "kind": "policy.set",
            "micMode": micMode.rawValue,
        ])
        Log.add("tx policy.set micMode=\(micMode.rawValue)")
    }

    func recordEnterpriseBusinessFrame(serviceRaw: UInt8, bytes: Int, side: EnterpriseTempleSide) {
        if serviceRaw == 0x04 {
            notificationServiceFrames += 1
            Log.recordMetric("g2 service=0x04 side=\(side.rawValue) frames=\(notificationServiceFrames)")
        }
        enterpriseBusinessFrames += 1
        let hex = String(format: "0x%02X", serviceRaw)
        lastEnterpriseServiceSummary = "service=\(hex) (\(bytes)B)"
    }

    func recordAudioRoute(route: String, reason: String?, bluetoothActive: Bool) {
        bluetoothAudioActive = bluetoothActive
        if let reason {
            routeChanges += 1
            lastRouteSummary = "\(stamp.string(from: Date())) · \(reason) (\(route))"
        } else if lastRouteSummary == "—" {
            lastRouteSummary = route
        }
    }

    func resetCounters() {
        routeChanges = 0
    }
}

/// The conversation page's Continue / Exit (CapabilityMenu.ts sends
/// `input` with containerName "assistant-conversation").
final class ConversationInput: BrainFeature {
    let name = "conversation"
    let uplinkKinds: Set<String> = ["input", "device"]
    private let choice: (String) -> Void

    init(_ choice: @escaping (String) -> Void) { self.choice = choice }

    func pluginConnected() {
        choice("ptt_cancel")
    }

    func handle(kind: String, message: [String: Any]) {
        if kind == "device" {
            if message.string("connect") == "disconnected" {
                choice("ptt_cancel")
            }
            return
        }
        guard let event = message.object("event") else { return }
        let container = event.string("containerName")
        if container == "assistant-conversation", let action = event.string("selectedName") {
            choice(action)
            return
        }
        if container == "capmenu" {
            choice("ptt_cancel")
            return
        }
        if container == "capability-lifecycle",
           let sel = event.string("selectedName"),
           sel == "surface-feature" || sel == "surface-settings" {
            choice("ptt_cancel")
        }
    }
}

// MARK: - Small JSON helpers shared by the features

extension Dictionary where Key == String, Value == Any {
    func string(_ key: String) -> String? { self[key] as? String }
    func int(_ key: String) -> Int? { (self[key] as? NSNumber)?.intValue }
    func bool(_ key: String) -> Bool? { (self[key] as? NSNumber)?.boolValue }
    func object(_ key: String) -> [String: Any]? { self[key] as? [String: Any] }
    func array(_ key: String) -> [Any]? { self[key] as? [Any] }
}
