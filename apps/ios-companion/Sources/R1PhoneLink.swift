import CoreBluetooth
import SwiftUI

/// A local BLE connection to a previously set up R1. No G2 commands, R1
/// protocol writes, health data or synthetic gestures. Only G2 reports input.
@MainActor
final class R1PhoneLink: NSObject, ObservableObject, @preconcurrency CBCentralManagerDelegate {
    static let shared = R1PhoneLink()
    struct Selection {
        private static let key = "joat.r1.selectedPhoneLink.v1"
        private let defaults: UserDefaults
        private(set) var saved: UUID?
        private(set) var pending: UUID?

        init(_ defaults: UserDefaults) {
            self.defaults = defaults
            saved = defaults.string(forKey: Self.key).flatMap(UUID.init(uuidString:))
        }

        mutating func begin(_ id: UUID) -> Bool {
            guard pending == nil, saved == nil || saved == id else { return false }
            pending = id
            return true
        }

        mutating func confirm(_ id: UUID) -> Bool {
            guard pending == id else { return false }
            saved = id
            defaults.set(id.uuidString, forKey: Self.key)
            return true
        }

        mutating func cancel() { pending = nil }

        mutating func forget() {
            pending = nil
            saved = nil
            defaults.removeObject(forKey: Self.key)
        }
    }
    struct Candidate: Identifiable, Equatable {
        let id: UUID
        let name: String
        static func matches(_ name: String) -> Bool {
            name.uppercased().range(of: #"^EVEN R1_[A-Z0-9]{4}$"#, options: .regularExpression) != nil
        }
    }

    enum Phase: Equatable {
        case idle, powering, scanning, choose, noResults, connecting, connected, reconnecting, unavailable, failed
        var label: String {
            switch self {
            case .idle: return "Off"
            case .powering: return "Checking Bluetooth…"
            case .scanning: return "Searching…"
            case .choose: return "Choose your ring"
            case .noResults: return "No R1 found"
            case .connecting: return "Connecting…"
            case .connected: return "Connected to iPhone"
            case .reconnecting: return "Reconnecting…"
            case .unavailable: return "Bluetooth unavailable"
            case .failed: return "Couldn’t connect"
            }
        }
    }

    @Published private(set) var phase = Phase.idle {
        didSet {
            if phase != oldValue { Log.recordMetric("r1 phoneLink=\(phase)") }
        }
    }
    @Published private(set) var choices: [Candidate] = []
    @Published private var selection: Selection
    var saved: UUID? { selection.saved }
    private var central: CBCentralManager?
    private var peers: [UUID: CBPeripheral] = [:]
    private var target: CBPeripheral?
    private var timeout: Task<Void, Never>?
    private var searching = false

    init(defaults: UserDefaults = .standard) {
        selection = Selection(defaults)
        super.init()
    }

    func resumeSaved() {
        guard central == nil, saved != nil else { return }
        begin(search: false)
        Log.recordMetric("r1 phoneLink=resume")
    }

    func search() {
        guard saved == nil, central == nil else { return }
        begin(search: true)
    }

    private func begin(search: Bool) {
        searching = search
        phase = .powering
        central = CBCentralManager(delegate: self, queue: .main,
            options: [CBCentralManagerOptionShowPowerAlertKey: false])
    }

    private func finish(_ next: Phase) {
        timeout?.cancel()
        timeout = nil
        if let central {
            central.delegate = nil
            if central.state == .poweredOn {
                if central.isScanning { central.stopScan() }
                if let target { central.cancelPeripheralConnection(target) }
            }
        }
        selection.cancel()
        target = nil
        central = nil
        peers.removeAll()
        choices = []
        searching = false
        phase = next
    }

    func stop() {
        selection.forget()
        finish(.idle)
    }

    func cancelAttempt() { finish(.idle) }

    func centralManagerDidUpdateState(_ manager: CBCentralManager) {
        guard central === manager else { return }
        guard manager.state == .poweredOn else {
            timeout?.cancel()
            selection.cancel()
            target = nil
            peers.removeAll()
            choices = []
            if saved == nil { finish(.unavailable) }
            else { phase = .unavailable }
            return
        }
        guard target == nil else { return }
        if let saved {
            guard let ring = manager.retrievePeripherals(withIdentifiers: [saved]).first,
                  ring.identifier == saved else { finish(.failed); return }
            connect(ring, manager)
        } else if searching {
            phase = .scanning
            // Include already connected devices that expose standard Battery
            // or Device Information services and may no longer advertise.
            for device in manager.retrieveConnectedPeripherals(withServices: [
                CBUUID(string: "180F"), CBUUID(string: "180A")
            ]) {
                consider(device, name: device.name)
            }
            manager.scanForPeripherals(withServices: nil)
            timeout = Task { [weak self] in
                do { try await Task.sleep(for: .seconds(10)) } catch { return }
                self?.endSearch()
            }
        }
    }

    private func consider(_ device: CBPeripheral, name: String?) {
        guard phase == .scanning, let name, Candidate.matches(name),
              peers[device.identifier] == nil else { return }
        peers[device.identifier] = device
        choices.append(Candidate(id: device.identifier, name: name))
    }

    func centralManager(_ manager: CBCentralManager, didDiscover peripheral: CBPeripheral,
                        advertisementData: [String: Any], rssi RSSI: NSNumber) {
        guard central === manager, advertisementData[CBAdvertisementDataIsConnectable] as? Bool != false else { return }
        consider(peripheral, name: advertisementData[CBAdvertisementDataLocalNameKey] as? String ?? peripheral.name)
    }

    func endSearch() {
        guard phase == .scanning else { return }
        central?.stopScan()
        timeout?.cancel()
        if choices.isEmpty { finish(.noResults) }
        else { phase = .choose }
    }

    func select(_ id: UUID) {
        guard phase == .scanning || phase == .choose, let ring = peers[id],
              let central, central.state == .poweredOn else { return }
        endSearch()
        searching = false
        peers.removeAll()
        choices = []
        connect(ring, central)
    }

    private func connect(_ device: CBPeripheral, _ manager: CBCentralManager) {
        guard selection.begin(device.identifier) else { finish(.failed); return }
        target = device
        phase = .connecting
        manager.connect(device, options: [CBConnectPeripheralOptionEnableAutoReconnect: true])
        limitWait()
    }

    private func limitWait() {
        timeout?.cancel()
        timeout = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(20)) } catch { return }
            self?.finish(.failed)
        }
    }

    func centralManager(_ manager: CBCentralManager, didConnect peripheral: CBPeripheral) {
        guard central === manager, peripheral === target, manager.state == .poweredOn else { return }
        timeout?.cancel()
        guard selection.confirm(peripheral.identifier) else { finish(.failed); return }
        phase = .connected
    }

    func centralManager(_ manager: CBCentralManager, didFailToConnect peripheral: CBPeripheral, error: Error?) {
        guard central === manager, peripheral === target else { return }
        finish(.failed)
    }

    func centralManager(_ manager: CBCentralManager, didDisconnectPeripheral peripheral: CBPeripheral,
                        timestamp: CFAbsoluteTime, isReconnecting: Bool, error: Error?) {
        guard central === manager, peripheral === target else { return }
        if isReconnecting, saved == peripheral.identifier {
            // iOS owns the retry, including while the phone is locked. Never
            // start a second attempt or expire a known ring during charging.
            phase = .reconnecting
        } else {
            finish(.failed)
        }
    }
}

struct R1LinkSection: View {
    @ObservedObject private var link = R1PhoneLink.shared
    @ObservedObject var session: EnterpriseG2SessionManager
    @Environment(\.scenePhase) private var scene

    var body: some View {
        Section {
            LabeledContent("iPhone Bluetooth", value: link.phase.label)
            if session.isReady {
                LabeledContent("R1 gestures via G2", value: String(session.ringGestureCount))
                if let at = session.lastRingEventAt {
                    LabeledContent("Last R1 input", value: at.formatted(date: .omitted, time: .standard))
                }
                LabeledContent("Last input", value: session.lastControlInput ?? "None this session")
            }
            ForEach(link.choices) { ring in
                Button("Connect \(ring.name)") { link.select(ring.id) }
            }
            switch link.phase {
            case .powering, .scanning, .choose, .connecting, .reconnecting:
                Button("Cancel") { link.cancelAttempt() }
            case .connected: EmptyView()
            default:
                if link.saved == nil {
                    Button("Find my R1") { link.search() }
                } else if link.phase != .unavailable {
                    Button("Reconnect R1") { link.resumeSaved() }
                }
            }
            if link.saved != nil {
                Button("Forget iPhone R1 connection", role: .destructive) { link.stop() }
            }
        } header: {
            Text("Even R1")
        } footer: {
            Text("For an R1 already paired with G2. JOAT reconnects the selected ring on launch. Forgetting this link leaves G2 controls intact. Swipe with JOAT visible on G2 to check input. Some swipes have no source label.")
        }
        .onChange(of: scene) { _, next in
            if next == .background && link.phase == .scanning { link.endSearch() }
        }
        .onDisappear {
            if link.phase == .scanning || link.phase == .choose || (link.phase == .powering && link.saved == nil) { link.cancelAttempt() }
        }
    }
}
