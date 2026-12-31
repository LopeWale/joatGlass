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
        static func resolve(advertised: String?, peripheral: String?) -> String? {
            // Core Bluetooth can report different local and GAP names for the same UUID.
            // Only expand an explicitly shortened R1 name when its prefix agrees.
            if let peripheral, matches(peripheral) {
                guard let advertised, !advertised.isEmpty else { return peripheral }
                let prefix = advertised.uppercased()
                if prefix.hasPrefix("EVEN R1"), peripheral.uppercased().hasPrefix(prefix) {
                    return peripheral
                }
            }
            guard let advertised, matches(advertised) else { return nil }
            return advertised
        }

        // Name is only a search hint. Even documents no fixed suffix length.
        // Selecting the device and reconnecting it both require its Core Bluetooth UUID.
        static func matches(_ name: String) -> Bool {
            let upper = name.uppercased()
            guard upper.hasPrefix("EVEN R1_") || upper.hasPrefix("EVEN R1 ") else { return false }
            let suffix = upper.dropFirst("EVEN R1_".count)
            return !suffix.isEmpty && suffix != "DFU" && suffix != "FAC" &&
                name.utf8.allSatisfy { $0 < 128 } && suffix.allSatisfy { $0.isLetter || $0.isNumber }
        }
    }

    struct Scan {
        private var offered = Set<UUID>()
        private(set) var advertisements = 0
        private(set) var connectedMatches = 0
        private(set) var nonConnectableMatches = 0

        mutating func observe(id: UUID, advertised: String?, peripheral: String?,
                              fromIOS: Bool = false, connectable: Bool = true) -> Candidate? {
            if !fromIOS { advertisements += 1 }
            guard !offered.contains(id),
                  let name = Candidate.resolve(advertised: advertised, peripheral: peripheral) else { return nil }
            guard connectable else {
                nonConnectableMatches += 1
                return nil
            }
            if fromIOS { connectedMatches += 1 }
            offered.insert(id)
            return Candidate(id: id, name: name)
        }

        var summary: String {
            if connectedMatches > 0 { return "R1 found in iOS connections" }
            if !offered.isEmpty { return "R1 detected nearby" }
            if nonConnectableMatches > 0 { return "R1 detected, unavailable to connect" }
            return advertisements == 0 ? "No Bluetooth signals seen" : "No R1 name matched"
        }
    }

    enum Phase: Equatable {
        case idle, powering, scanning, choose, noResults, connecting, connected, reconnecting, unavailable, failed
        var label: String {
            switch self {
            case .idle: return "Not connected"
            case .powering: return "Checking Bluetooth…"
            case .scanning: return "Searching…"
            case .choose: return "Choose your ring"
            case .noResults: return "Not connected"
            case .connecting: return "Connecting…"
            case .connected: return "Connected"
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
    private var scan = Scan()
    @Published private(set) var lastScan: String?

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
        scan = Scan()
        phase = next
    }

    func stop() {
        lastScan = nil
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
            scan = Scan()
            lastScan = nil
            phase = .scanning
            // Include already connected devices that expose standard Battery
            // or Device Information services and may no longer advertise.
            for device in manager.retrieveConnectedPeripherals(withServices: [
                CBUUID(string: "180F"), CBUUID(string: "180A")
            ]) {
                consider(device, advertised: nil, fromIOS: true)
            }
            manager.scanForPeripherals(withServices: nil)
            timeout = Task { [weak self] in
                do { try await Task.sleep(for: .seconds(10)) } catch { return }
                self?.endSearch()
            }
        }
    }

    private func consider(_ device: CBPeripheral, advertised: String?, fromIOS: Bool = false, connectable: Bool = true) {
        guard phase == .scanning,
              let candidate = scan.observe(id: device.identifier, advertised: advertised, peripheral: device.name,
                                           fromIOS: fromIOS, connectable: connectable) else { return }
        peers[candidate.id] = device
        choices.append(candidate)
    }

    func centralManager(_ manager: CBCentralManager, didDiscover peripheral: CBPeripheral,
                        advertisementData: [String: Any], rssi RSSI: NSNumber) {
        guard central === manager, phase == .scanning else { return }
        consider(peripheral, advertised: advertisementData[CBAdvertisementDataLocalNameKey] as? String,
                 connectable: advertisementData[CBAdvertisementDataIsConnectable] as? Bool != false)
    }

    func endSearch() {
        guard phase == .scanning else { return }
        central?.stopScan()
        lastScan = scan.summary
        Log.recordMetric("r1 scan advertisements=\(scan.advertisements) connectedMatches=\(scan.connectedMatches) offered=\(choices.count) nonConnectable=\(scan.nonConnectableMatches)")
        timeout?.cancel()
        if choices.isEmpty { finish(.noResults) }
        else { phase = .choose }
    }

    func select(_ id: UUID) {
        guard phase == .scanning || phase == .choose, let ring = peers[id],
              let central, central.state == .poweredOn else { return }
        endSearch()
        searching = false
        scan = Scan()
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
            Log.recordMetric("r1 connect timeout")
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
        Log.recordMetric("r1 connect failed code=\((error as NSError?)?.code ?? -1)")
        finish(.failed)
    }

    func centralManager(_ manager: CBCentralManager, didDisconnectPeripheral peripheral: CBPeripheral,
                        timestamp: CFAbsoluteTime, isReconnecting: Bool, error: Error?) {
        guard central === manager, peripheral === target else { return }
        Log.recordMetric("r1 disconnect retry=\(isReconnecting) code=\((error as NSError?)?.code ?? -1)")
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
            LabeledContent("iPhone Bluetooth", value: session.bluetoothState.humanDescription)
            LabeledContent("JOAT connection to R1", value: link.phase.label)
            if let lastScan = link.lastScan { LabeledContent("Last search", value: lastScan) }
            if session.isReady {
                LabeledContent("R1-labeled gestures via G2", value: String(session.ringGestureCount))
                if let at = session.lastRingEventAt {
                    LabeledContent("Last R1 input", value: at.formatted(date: .omitted, time: .standard))
                }
                LabeledContent("Last G2 input", value: session.lastControlInput ?? "None this session")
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
            Text("JOAT reconnects your selected ring on launch. To check controls, tap the ring with JOAT open on G2 and watch Last G2 input. Some gestures arrive without a source label and won’t increase the R1 count.")
        }
        .onChange(of: scene) { _, next in
            if next == .background && link.phase == .scanning { link.endSearch() }
        }
        .onDisappear {
            if link.phase == .scanning || link.phase == .choose || (link.phase == .powering && link.saved == nil) { link.cancelAttempt() }
        }
    }
}
