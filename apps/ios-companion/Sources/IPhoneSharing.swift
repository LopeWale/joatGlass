import CoreBluetooth
import SwiftUI
import UserNotifications

struct SharingPair: Equatable {
    let left: UUID
    let right: UUID
    let generation: UInt64
    let owner: UInt64

    func canRequest(_ id: UUID, current: Self?, snapshot: EnterpriseSystemBluetoothSnapshot) -> Bool {
        self == current && left != right && (id == left || id == right) &&
        snapshot.leftConnectedInIOS && snapshot.rightConnectedInIOS &&
        snapshot.leftNotificationAccess == false && snapshot.rightNotificationAccess == false
    }
}

enum SharingProbe {
    static func make() -> UNNotificationRequest {
        let id = "sharing-" + UUID().uuidString
        let content = UNMutableNotificationContent()
        content.title = "JOAT Brain"
        content.body = "iPhone sharing test · " + id.suffix(6)
        return UNNotificationRequest(identifier: id, content: content,
            trigger: UNTimeIntervalNotificationTrigger(timeInterval: 8, repeats: false))
    }
}

// The SDK owns the data connection. On explicit user request, hold a temporary
// Core Bluetooth reference only to the selected, already-connected temple.
// No discovery, GATT writes, reconnection or changes to the SDK's delegate.
@MainActor
private final class SharingRequest: NSObject, ObservableObject, @preconcurrency CBCentralManagerDelegate {
    @Published private(set) var busy = false
    @Published private(set) var result: String?
    private var central: CBCentralManager?
    private var target: CBPeripheral?
    private var request: (SharingPair, UUID)?
    private weak var manager: EnterpriseG2SessionManager?
    private var timeout: Task<Void, Never>?

    func begin(_ pair: SharingPair, id: UUID, manager: EnterpriseG2SessionManager) {
        guard !busy, UIApplication.shared.applicationState == .active,
              pair.canRequest(id, current: manager.sharingPair,
                              snapshot: manager.refreshSystemBluetoothSnapshot()) else { return }
        self.manager = manager
        request = (pair, id)
        result = nil
        busy = true
        central = CBCentralManager(delegate: self, queue: .main,
            options: [CBCentralManagerOptionShowPowerAlertKey: false])
        timeout = Task { [weak self] in
            for _ in 0..<60 {
                do { try await Task.sleep(for: .milliseconds(500)) } catch { return }
                guard let self, self.busy else { return }
                guard self.manager?.sharingPair == pair else { return self.end() }
                if self.target?.ancsAuthorized == true { return self.end("Sharing authorized by iOS.") }
            }
            self?.end("No confirmation. Check Share System Notifications in Bluetooth settings.")
        }
    }

    func centralManagerDidUpdateState(_ central: CBCentralManager) {
        guard central === self.central, let (pair, id) = request, let manager else { return }
        if central.state == .unknown { return }
        guard central.state == .poweredOn else { return end("Bluetooth unavailable.") }
        guard target == nil else { return }
        let devices = central.retrieveConnectedPeripherals(withServices: [EnterpriseSystemBluetoothSnapshot.enterpriseService])
        guard UIApplication.shared.applicationState == .active,
              pair.canRequest(id, current: manager.sharingPair, snapshot: manager.refreshSystemBluetoothSnapshot()),
              let device = devices.first(where: { $0.identifier == id }), !device.ancsAuthorized else {
            return end()
        }
        target = device
        central.connect(device, options: [CBConnectPeripheralOptionRequiresANCS: true])
    }

    func centralManager(_ central: CBCentralManager, didUpdateANCSAuthorizationFor peripheral: CBPeripheral) {
        guard central === self.central, peripheral === target, let (pair, _) = request else { return }
        guard manager?.sharingPair == pair else { return end() }
        end(peripheral.ancsAuthorized ? "Sharing authorized by iOS." : "iOS hasn’t confirmed sharing. Check Bluetooth settings.")
    }

    func centralManager(_ central: CBCentralManager, didFailToConnect peripheral: CBPeripheral, error: Error?) {
        guard central === self.central, peripheral === target else { return }
        end("Unable to request sharing. Check Bluetooth settings.")
    }

    func centralManager(_ central: CBCentralManager, didDisconnectPeripheral peripheral: CBPeripheral, error: Error?) {
        guard central === self.central, peripheral === target else { return }
        end("Connection changed. Check the glasses before trying again.")
    }

    func end(_ message: String? = nil) {
        timeout?.cancel()
        timeout = nil
        central?.delegate = nil
        if let target, central?.state == .poweredOn { central?.cancelPeripheralConnection(target) }
        target = nil
        central = nil
        request = nil
        busy = false
        result = message
        manager?.refreshSystemBluetoothSnapshot()
        manager = nil
    }
}

struct SharingControls: View {
    @ObservedObject var manager: EnterpriseG2SessionManager
    @StateObject private var sharing = SharingRequest()
    @Environment(\.scenePhase) private var phase
    @State private var selecting = false
    @State private var selectedPair: SharingPair?
    @State private var probe: Task<Void, Never>?
    @State private var status: String?
    @State private var needsSettings = false
    @Environment(\.openURL) private var openURL

    var body: some View {
        Form {
            controls
            Section {
                Text("In Settings → Bluetooth, tap ⓘ beside G2 and check Share System Notifications if available.")
                Text("In Settings → Notifications, choose Messages or another app and check Notification Center and Show Previews. Always showing previews can expose private content on the Lock Screen.")
            } header: {
                Text("On your iPhone")
            }
        }
        .onChange(of: phase) { _, value in
            if value == .background { sharing.end() }
            if value == .active { manager.refreshSystemBluetoothSnapshot() }
        }
        .onChange(of: manager.sharingPair) { _, _ in
            sharing.end()
            probe?.cancel()
            probe = nil
            status = nil
            selecting = false
        }
        .onDisappear {
            sharing.end()
            probe?.cancel()
            probe = nil
            status = nil
        }
    }

    @ViewBuilder private var controls: some View {
        Section {
            LabeledContent("Right temple", value: manager.systemBluetooth.rightSharing)
            LabeledContent("Left temple", value: manager.systemBluetooth.leftSharing)
            if sharing.busy {
                ProgressView("Waiting for iPhone permission")
            } else if let pair = manager.sharingPair,
                      pair.canRequest(pair.right, current: pair, snapshot: manager.systemBluetooth) {
                Button("Request iPhone sharing") {
                    selectedPair = pair
                    selecting = true
                }
                .confirmationDialog("Which G2 entry offers Share System Notifications in Settings → Bluetooth?",
                                    isPresented: $selecting, titleVisibility: .visible) {
                    if let selectedPair {
                        Button("Right temple") { sharing.begin(selectedPair, id: selectedPair.right, manager: manager) }
                        Button("Left temple") { sharing.begin(selectedPair, id: selectedPair.left, manager: manager) }
                    }
                    Button("Cancel", role: .cancel) {}
                }
            }
            Button("Check Bluetooth access") { manager.refreshSystemBluetoothSnapshot() }
        } header: {
            Text("Share System Notifications")
        } footer: {
            Text(sharing.result ?? "iOS reports permission separately for each temple. Permission alone does not confirm delivery.")
        }
        Section {
            Button("Test iPhone notification") { runProbe() }
                .disabled(probe != nil || sharing.busy)
            if needsSettings {
                Button("Open JOAT notification settings") {
                    if let url = URL(string: UIApplication.openNotificationSettingsURLString) { openURL(url) }
                }
            }
        } footer: {
            Text(status ?? "Connect your G2 to compare an iPhone alert with what you see on the glasses. This tests JOAT Brain as the source. Other apps have separate settings.")
        }
    }

    private func runProbe() {
        let pair = manager.sharingPair
        needsSettings = false
        probe = Task { @MainActor in
            defer { if !Task.isCancelled { probe = nil } }
            let center = UNUserNotificationCenter.current()
            var settings = await center.notificationSettings()
            if settings.authorizationStatus == .notDetermined && !Task.isCancelled {
                do {
                    _ = try await center.requestAuthorization(options: [.alert, .sound, .badge])
                    settings = await center.notificationSettings()
                } catch {
                    if !Task.isCancelled { status = "iOS couldn’t request notification access. Try again." }
                    return
                }
            }
            guard !Task.isCancelled, manager.sharingPair == pair else { return }
            guard settings.authorizationStatus == .authorized, settings.notificationCenterSetting == .enabled else {
                needsSettings = true
                status = "Enable notifications and Notification Center for JOAT Brain on this iPhone to run the test."
                return
            }
            let alert = SharingProbe.make()
            let code = alert.identifier.suffix(6)
            do {
                try await center.add(alert)
                guard !Task.isCancelled else { throw CancellationError() }
                status = pair == nil
                    ? "iPhone only. Look for \(code) in Notification Center in 8 seconds."
                    : "Look for \(code) on your glasses in 8 seconds."
                try await Task.sleep(for: .seconds(11))
                let delivered = await center.deliveredNotifications()
                guard !Task.isCancelled, manager.sharingPair == pair else { return }
                status = delivered.contains(where: { $0.request.identifier == alert.identifier })
                    ? "Found \(code) in iPhone Notification Center." + (pair == nil ? " No G2 connected for this test." : " Check the glasses for the same code.")
                    : "Couldn’t confirm \(code) in Notification Center. It may have been cleared or delayed."
            } catch {
                center.removePendingNotificationRequests(withIdentifiers: [alert.identifier])
                if !Task.isCancelled { status = "iOS couldn’t schedule the test notification." }
            }
        }
    }
}
