import Foundation
import Combine
#if canImport(CoreBluetooth)
import CoreBluetooth
#endif
#if canImport(UIKit)
import UIKit
#endif
#if canImport(EvenDevicesSDK)
import EvenDevicesSDK
#endif

// MARK: - Enterprise Bluetooth Power Monitor & OTA Package Inspector

enum EnterpriseBluetoothState: String, Equatable {
    case unknown
    case resetting
    case poweredOn
    case poweredOff
    case unauthorized
    case unsupported

    var humanDescription: String {
        switch self {
        case .unknown, .resetting: return "Starting Bluetooth…"
        case .poweredOn: return "Ready"
        case .poweredOff: return "Bluetooth is turned off"
        case .unauthorized: return "Allow Bluetooth in iOS Settings"
        case .unsupported: return "Bluetooth LE unsupported"
        }
    }
}

/// Validates a local `.evenota` firmware file against `EvenDevicesSDK`'s exact
/// `G2OtaWire.parse` header layout (`EVENOTA\0` + `evenota\0` + `s200_<version>`)
/// before closing the glasses display or touching BLE transport.
struct G2OtaPackageMetadata: Equatable {
    let rawVersion: String
    let targetVersion: String
    let componentCount: Int
    let byteCount: Int
}

enum G2OtaPackageInspector {
    enum InspectionError: Error, LocalizedError, Equatable {
        case tooSmall
        case invalidMagic
        case invalidHeader
        case invalidVersionPrefix
        case invalidTargetVersion
        case corruptedComponent

        var errorDescription: String? {
            switch self {
            case .tooSmall, .invalidMagic, .invalidHeader:
                return "Not a valid Even G2 .evenota firmware package."
            case .invalidVersionPrefix:
                return "Package version header does not match Even G2 (expected s200_*)."
            case .invalidTargetVersion:
                return "Package version number is invalid for G2 firmware readback."
            case .corruptedComponent:
                return "Firmware package failed component bounds or CRC32 verification."
            }
        }
    }

    /// Exact mirror of `G2OtaVersions.isValidTarget` (`G2OtaVersionWire.swift:17-30`).
    static func isValidTargetVersion(_ version: String) -> Bool {
        var digits = version.trimmingCharacters(in: .whitespacesAndNewlines)[...]
        if digits.first == "V" || digits.first == "v" { digits = digits.dropFirst() }
        guard (1...11).contains(digits.utf8.count) else { return false }
        var result: [UInt64] = []
        for part in digits.split(separator: ".", omittingEmptySubsequences: false) {
            guard !part.isEmpty, part.utf8.allSatisfy({ (48...57).contains($0) }),
                  let value = UInt64(part) else { return false }
            result.append(value)
        }
        while result.last == 0 { result.removeLast() }
        return !result.isEmpty
    }

    /// Exact mirror of `G2OtaWire.imageCrc` (`G2OtaWire.swift:59-73`):
    /// Castagnoli CRC32 (`0x1edc6f41`), MSB-first, initial state 0, no final XOR.
    private static let castagnoliTable: [UInt32] = (0..<256).map { i in
        var value = UInt32(i) << 24
        for _ in 0..<8 {
            value = (value << 1) ^ ((value >> 31 == 0) ? 0 : 0x1edc6f41)
        }
        return value
    }

    static func castagnoliCrc(_ body: Data) -> UInt32 {
        var crc: UInt32 = 0
        for byte in body {
            crc = (crc << 8) ^ castagnoliTable[Int(crc >> 24) ^ Int(byte)]
        }
        return crc
    }

    static func inspect(_ bytes: Data) throws -> G2OtaPackageMetadata {
        let data = Data(bytes)
        func u32(_ at: Int) -> UInt32 {
            (0..<4).reduce(UInt32(0)) { $0 | UInt32(data[at + $1]) << ($1 * 8) }
        }
        guard data.count >= 80 else { throw InspectionError.tooSmall }
        guard data[0..<8].elementsEqual("EVENOTA\0".utf8) else { throw InspectionError.invalidMagic }
        let count = Int(u32(8))
        guard count > 0, count <= (data.count - 80) / (16 + 128) else { throw InspectionError.invalidHeader }
        let footer = 64 + count * 16
        guard footer + 8 <= data.count, data[footer..<(footer + 8)].elementsEqual("evenota\0".utf8) else {
            throw InspectionError.invalidHeader
        }
        let endOfVersion = data[48..<64].firstIndex(of: 0) ?? 64
        guard endOfVersion > 48,
              data[48..<endOfVersion].allSatisfy({ (32...126).contains($0) }),
              data[endOfVersion..<64].allSatisfy({ $0 == 0 }) else {
            throw InspectionError.invalidHeader
        }
        let version = String(decoding: data[48..<endOfVersion], as: UTF8.self)
        guard version.hasPrefix("s200_"), version.count > 5 else {
            throw InspectionError.invalidVersionPrefix
        }
        let label = String(version.dropFirst("s200_".count))
        guard isValidTargetVersion(label) else {
            throw InspectionError.invalidTargetVersion
        }
        var start = footer + 16
        for i in 0..<count {
            let entry = 64 + i * 16
            guard entry + 16 <= data.count else { throw InspectionError.corruptedComponent }
            let entryStart = Int(u32(entry + 4))
            let length = Int(u32(entry + 8))
            let crc = u32(entry + 12)
            guard entryStart == start,
                  length >= 128,
                  length <= data.count - start,
                  data[(start + 20)..<(start + 24)].elementsEqual("EVEN".utf8),
                  Int(u32(start + 8)) == length - 128,
                  u32(start + 12) == crc else {
                throw InspectionError.corruptedComponent
            }
            let end = start + length
            let body = data.subdata(in: (start + 128)..<end)
            guard castagnoliCrc(body) == crc else {
                throw InspectionError.corruptedComponent
            }
            start = end
        }
        guard start == data.count else {
            throw InspectionError.corruptedComponent
        }
        return G2OtaPackageMetadata(
            rawVersion: version,
            targetVersion: label,
            componentCount: count,
            byteCount: data.count
        )
    }
}

/// Pure-Swift mirror of `G2BusinessFrame.magicRandom(in:)` (`G2BusinessWire.swift:18-23, 108-148`).
/// Firmware echoes only the low byte (`1...255`) while `EvenDevicesSDK` correlates the full
/// `magicRandom` without masking, so business payloads MUST carry a single nonzero byte magic.
enum G2BusinessMagicHelper {
    static func nextFirmwareMagic(after current: UInt8) -> UInt8 {
        current == UInt8.max ? 1 : current + 1
    }

    static func extractProtobufMagicRandom(from payload: Data) -> UInt64? {
        let bytes = Array(payload)
        var offset = 0
        var magic: UInt64?
        while offset < bytes.count {
            guard let key = readVarint(bytes, at: &offset), key >> 3 != 0 else { return nil }
            switch key & 7 {
            case 0:
                guard let value = readVarint(bytes, at: &offset) else { return nil }
                if key >> 3 == 2 {
                    guard magic == nil else { return nil }
                    magic = value
                }
            case 1:
                guard bytes.count - offset >= 8 else { return nil }
                offset += 8
            case 2:
                guard let length = readVarint(bytes, at: &offset),
                      length <= UInt64(bytes.count - offset) else { return nil }
                offset += Int(length)
            case 5:
                guard bytes.count - offset >= 4 else { return nil }
                offset += 4
            default:
                return nil
            }
        }
        return magic
    }

    static func extractFirmwareSafeMagicRandom(from payload: Data) -> UInt64? {
        guard let magic = extractProtobufMagicRandom(from: payload),
              (1...255).contains(magic) else { return nil }
        return magic
    }

    private static func readVarint(_ bytes: [UInt8], at offset: inout Int) -> UInt64? {
        var result: UInt64 = 0
        for shift in stride(from: 0, through: 63, by: 7) {
            guard offset < bytes.count else { return nil }
            let byte = bytes[offset]
            offset += 1
            if shift == 63 && byte > 1 { return nil }
            result |= UInt64(byte & 0x7f) << shift
            if byte & 0x80 == 0 { return result }
        }
        return nil
    }
}

/// Which of the saved pair's temples iOS holds a Bluetooth connection to. For display only.
struct EnterpriseSystemBluetoothSnapshot: Equatable {
#if canImport(CoreBluetooth)
    /// The G2 enterprise service, as in `EvenDevicesG2SDK.swift` (`service = uuid("8450")`).
    static let enterpriseService = CBUUID(string: "00002760-08C2-11E1-9073-0E8AC72E8450")

#endif
    var leftConnectedInIOS = false
    var rightConnectedInIOS = false
    var leftNotificationAccess: Bool?
    var rightNotificationAccess: Bool?

    private func sharing(_ connected: Bool, _ permission: Bool?) -> String {
        guard connected, let permission else { return "Unavailable" }
        return permission ? "Authorized" : "Not authorized"
    }

    var leftSharing: String { sharing(leftConnectedInIOS, leftNotificationAccess) }
    var rightSharing: String { sharing(rightConnectedInIOS, rightNotificationAccess) }
}

#if canImport(CoreBluetooth)
/// CoreBluetooth observer that never connects to anything.
/// Prevents calling `EvenDevicesG2SDK.connectG2` during cold launch while `CBCentralManager`
/// is still `.unknown`, and tells which saved temples iOS is connected to.
@MainActor
private final class PassiveBluetoothPowerMonitor: NSObject, CBCentralManagerDelegate {
    private var central: CBCentralManager?
    var onNotificationAccessChanged: (() -> Void)?

    nonisolated func centralManager(_ central: CBCentralManager, didUpdateANCSAuthorizationFor peripheral: CBPeripheral) {
        // Re-check the saved pair only. This callback can refer to another accessory.
        Task { @MainActor [weak self] in self?.onNotificationAccessChanged?() }
    }
    private let onStateChange: (EnterpriseBluetoothState) -> Void

    init(onStateChange: @escaping (EnterpriseBluetoothState) -> Void) {
        self.onStateChange = onStateChange
        super.init()
        self.central = CBCentralManager(
            delegate: self,
            queue: .main,
            options: [CBCentralManagerOptionShowPowerAlertKey: false]
        )
    }

    /// Matches the saved identifiers only. Even's SDK: "Never associate every system-connected G2
    /// with one SN by name or service membership."
    func inspectSystemPeripherals(left: UUID?, right: UUID?) -> EnterpriseSystemBluetoothSnapshot {
        guard let central, central.state == .poweredOn else {
            return EnterpriseSystemBluetoothSnapshot()
        }
        let connected = central.retrieveConnectedPeripherals(withServices: [EnterpriseSystemBluetoothSnapshot.enterpriseService])
        let l = connected.first { $0.identifier == left }
        let r = connected.first { $0.identifier == right }
        return EnterpriseSystemBluetoothSnapshot(
            leftConnectedInIOS: l != nil, rightConnectedInIOS: r != nil,
            leftNotificationAccess: l?.ancsAuthorized, rightNotificationAccess: r?.ancsAuthorized
        )
    }

    nonisolated func centralManagerDidUpdateState(_ central: CBCentralManager) {
        let mapped: EnterpriseBluetoothState
        switch central.state {
        case .poweredOn: mapped = .poweredOn
        case .poweredOff: mapped = .poweredOff
        case .unauthorized: mapped = .unauthorized
        case .unsupported: mapped = .unsupported
        case .resetting: mapped = .resetting
        case .unknown: mapped = .unknown
        @unknown default: mapped = .unknown
        }
        Task { @MainActor [weak self] in
            self?.onStateChange(mapped)
        }
    }
}
#endif

// MARK: - SDK-Agnostic Enterprise G2 Mirror Types & Protocol

enum EnterpriseTempleSide: String, Codable, Hashable {
    case left
    case right
}

enum EnterpriseConnectionPhase: String, Codable, Equatable {
    case discovered
    case waitingForForeground
    case connecting
    case enterpriseAuthorizing
    case businessAuthenticating
    case retrying
    case ready
    case disconnected
    case failed
}

enum EnterpriseCommandError: String, Error, Equatable {
    case notReady
    case busy
    case invalidText
    case invalidArguments
    case deviceRejected
    case transportFailed
    case disconnected
    case cancelled
    case unknown
}

struct EnterpriseConnectionEvent: Equatable {
    let namespace: String
    let serialNumber: String
    let side: EnterpriseTempleSide?
    let endpointID: UUID?
    let sessionGeneration: UInt64
    let attemptGeneration: UInt64?
    let phase: EnterpriseConnectionPhase
    let failure: String?
}

struct EnterpriseHubEvent {
    let namespace: String
    let serialNumber: String
    let endpointID: UUID
    let side: String
    let sessionGeneration: UInt64
    let attemptGeneration: UInt64
    let operation: UInt64
    let phase: String
    let event: String?
    let failure: String?
    let heartbeatCount: UInt32
    let details: [String: Any]
}

/// The one place JOAT reads what an Even signal means (EvenDevicesSDK 0.1.0-beta.17,
/// `G2EvenHubEvents.swift` and `G2EvenHubSession.swift`). Everything else switches on these
/// values and never compares Even's words itself.
extension EnterpriseHubEvent {
    /// Page state comes from the phase alone. Only `closed` and `failed` end a page.
    enum PageState: String {
        case opening, active, heartbeat, closing, closed, failed

        var isEnded: Bool { self == .closed || self == .failed }
    }

    enum Press: String {
        case click, doubleClick, scrollUp, scrollDown, longPress, longPressRelease
    }

    /// Which part the press came from. A label only: it never says that the ring is connected
    /// or that a page is open. The SDK sends it with system input and never with a list row.
    enum InputSource: String {
        case unspecified, rightGlasses, ring, leftGlasses
    }

    enum Signal {
        case press(Press)
        case menuOpened(widgetID: Int?)
        case menuItem(Int)
        case menuSubitem(parent: Int, item: Int)
        /// The page came to the front or left it. It still exists either way.
        case foreground(entered: Bool)
        case microphone
        case motion(x: Double, y: Double, z: Double)
        /// Even's timeout diagnostics. With menu starts, the only input that can come without a page.
        case timeout
        /// Private, terminal and unknown names: recorded, never acted on.
        case logOnly

        var name: String {
            switch self {
            case .press: return "press"
            case .menuOpened, .menuItem, .menuSubitem: return "menu"
            case .foreground: return "foreground"
            case .microphone: return "microphone"
            case .motion: return "motion"
            case .timeout: return "timeout"
            case .logOnly: return "log"
            }
        }
    }

    var pageState: PageState? { PageState(rawValue: phase) }

    var signal: Signal? {
        guard let event else { return nil }
        if let press = Press(rawValue: event) { return .press(press) }
        switch event {
        case "menuStartup":
            return .menuOpened(widgetID: number("widgetId"))
        case "menuItemClick":
            return number("itemId").map(Signal.menuItem) ?? .logOnly
        case "menuSubitemSwitch":
            guard let parent = number("parentItemId"), let item = number("subItemId") else { return .logOnly }
            return .menuSubitem(parent: parent, item: item)
        case "foregroundEnter": return .foreground(entered: true)
        case "foregroundExit": return .foreground(entered: false)
        case "audioEvent": return .microphone
        case "imuData":
            func axis(_ key: String) -> Double { (details[key] as? NSNumber)?.doubleValue ?? 0 }
            return .motion(x: axis("x"), y: axis("y"), z: axis("z"))
        case "timeoutPageEnter", "timeoutPageExit": return .timeout
        default: return .logOnly
        }
    }

    var press: Press? {
        if case .press(let press)? = signal { return press }
        return nil
    }

    var source: InputSource {
        (details["source"] as? String).flatMap(InputSource.init(rawValue:)) ?? .unspecified
    }

    var endedAbnormally: Bool { event == "abnormalExit" }

    /// Present only on list input.
    var selectedRow: Int? { number("selectedItemIndex") }
    var containerID: Int? { number("containerId") }

    private func number(_ key: String) -> Int? { (details[key] as? NSNumber)?.intValue }
}

struct EnterpriseBusinessFrameEvent {
    let serialNumber: String
    let side: EnterpriseTempleSide
    let endpointID: UUID
    let sessionGeneration: UInt64
    let attemptGeneration: UInt64
    let serviceRaw: UInt8
    let payload: Data
}

struct EnterpriseOtaProgressEvent: Equatable {
    let sn: String
    let generation: UInt64
    let operation: Int64
    let endpoint: String?
    let session: UInt64?
    let attempt: UInt64?
    let leftVersion: String?
    let rightVersion: String?
    let phase: String
    let progress: Double
    let failure: String?
}

@MainActor
protocol G2NativeSDKProtocol: AnyObject {
    func updateLicensesData(_ jsonData: Data) throws
    func scan()
    func stopScan()
    func connectG2(serialNumber: String, leftEndpoint: UUID?, rightEndpoint: UUID?)
    func disconnect()
    func syncTime(completion: @escaping (Result<Void, Error>) -> Void)
    func executeEvenHubCommand(
        name: String,
        parameters: [String: Any],
        completion: @escaping (Result<[String: Any], EnterpriseCommandError>) -> Void
    )
    func sendBusinessCommand(
        side: EnterpriseTempleSide,
        serviceRaw: UInt8,
        payload: Data,
        completion: @escaping (Result<Data, Error>) -> Void
    )
    func startOta(firmware: Data, targetVersion: String) throws -> Int64
    func cancelOta(operationId: Int64)
}

// MARK: - EvenDevicesSDK 0.1.0-beta.17 Native Adapter

#if canImport(EvenDevicesSDK)
@MainActor
final class RealEvenDevicesG2Adapter: G2NativeSDKProtocol {
    private final class EpochGate {
        var retired = false
    }

    private let sdk: EvenDevicesG2SDK
    private let gate: EpochGate

    private static func onMain(_ work: @escaping @MainActor () -> Void) {
        if Thread.isMainThread {
            MainActor.assumeIsolated(work)
        } else {
            DispatchQueue.main.async {
                MainActor.assumeIsolated(work)
            }
        }
    }

    init(
        namespace: String,
        licenseData: Data,
        autoReconnect: Bool,
        onEvent: @escaping (EnterpriseConnectionEvent) -> Void,
        onBusinessEvent: @escaping (EnterpriseBusinessFrameEvent) -> Void,
        onEvenHubEvent: @escaping (EnterpriseHubEvent) -> Void,
        onOtaEvent: @escaping (EnterpriseOtaProgressEvent) -> Void
    ) throws {
        let bundle = try EnterpriseLicenseBundle(jsonData: licenseData)
        let gate = EpochGate()
        self.gate = gate
        self.sdk = EvenDevicesG2SDK(
            namespace: namespace,
            licenseBundle: bundle,
            autoReconnect: autoReconnect,
            onEvent: { event in
                let mapped = EnterpriseConnectionEvent(
                    namespace: event.namespace,
                    serialNumber: event.serialNumber,
                    side: event.side.map { $0 == .left ? .left : .right },
                    endpointID: event.endpointID,
                    sessionGeneration: event.sessionGeneration,
                    attemptGeneration: event.attemptGeneration,
                    phase: EnterpriseConnectionPhase(rawValue: event.phase.rawValue) ?? .failed,
                    failure: event.failure?.rawValue
                )
                Self.onMain {
                    guard !gate.retired else { return }
                    onEvent(mapped)
                }
            },
            onBusinessEvent: { event in
                let mapped = EnterpriseBusinessFrameEvent(
                    serialNumber: event.serialNumber,
                    side: event.side == .left ? .left : .right,
                    endpointID: event.endpointID,
                    sessionGeneration: event.sessionGeneration,
                    attemptGeneration: event.attemptGeneration,
                    serviceRaw: event.service.rawValue,
                    payload: event.payload
                )
                Self.onMain {
                    guard !gate.retired else { return }
                    onBusinessEvent(mapped)
                }
            },
            onEvenHubEvent: { event in
                let mapped = EnterpriseHubEvent(
                    namespace: event.namespace,
                    serialNumber: event.serialNumber,
                    endpointID: event.endpointID,
                    side: event.side,
                    sessionGeneration: event.sessionGeneration,
                    attemptGeneration: event.attemptGeneration,
                    operation: event.operation,
                    phase: event.phase,
                    event: event.event,
                    failure: event.failure,
                    heartbeatCount: event.heartbeatCount,
                    details: event.details
                )
                Self.onMain {
                    guard !gate.retired else { return }
                    onEvenHubEvent(mapped)
                }
            },
            onOtaEvent: { event in
                let mapped = EnterpriseOtaProgressEvent(
                    sn: event.sn,
                    generation: event.generation,
                    operation: event.operation,
                    endpoint: event.endpoint,
                    session: event.session,
                    attempt: event.attempt,
                    leftVersion: event.leftVersion,
                    rightVersion: event.rightVersion,
                    phase: event.phase,
                    progress: event.progress,
                    failure: event.failure
                )
                Self.onMain {
                    guard !gate.retired else { return }
                    onOtaEvent(mapped)
                }
            }
        )
    }

    func retireOwner() {
        gate.retired = true
    }

    func updateLicensesData(_ jsonData: Data) throws {
        let bundle = try EnterpriseLicenseBundle(jsonData: jsonData)
        sdk.updateLicenses(bundle)
    }

    func scan() {
        sdk.scan()
    }

    func stopScan() {
        sdk.stopScan()
    }

    func connectG2(serialNumber: String, leftEndpoint: UUID?, rightEndpoint: UUID?) {
        if let left = leftEndpoint, let right = rightEndpoint,
           let pair = G2EndpointPair(left: left, right: right) {
            sdk.connectG2(serialNumber: serialNumber, endpointIDs: pair)
        } else {
            sdk.connectG2(serialNumber: serialNumber)
        }
    }

    func disconnect() {
        sdk.disconnect()
    }

    func syncTime(completion: @escaping (Result<Void, Error>) -> Void) {
        sdk.syncTime { result in
            Self.onMain {
                switch result {
                case .success:
                    completion(.success(()))
                case .failure(let err):
                    completion(.failure(err))
                }
            }
        }
    }

    func executeEvenHubCommand(
        name: String,
        parameters: [String: Any],
        completion: @escaping (Result<[String: Any], EnterpriseCommandError>) -> Void
    ) {
        sdk.executeEvenHubCommand(commandName: name, parameters: parameters) { result in
            Self.onMain {
                switch result {
                case .success(let info):
                    completion(.success(info))
                case .failure(let err):
                    completion(.failure(EnterpriseCommandError(rawValue: err.rawValue) ?? .unknown))
                }
            }
        }
    }

    func sendBusinessCommand(
        side: EnterpriseTempleSide,
        serviceRaw: UInt8,
        payload: Data,
        completion: @escaping (Result<Data, Error>) -> Void
    ) {
        guard let svc = G2BusinessService(rawValue: serviceRaw),
              let magicRandom = G2BusinessMagicHelper.extractFirmwareSafeMagicRandom(from: payload) else {
            completion(.failure(EnterpriseCommandError.invalidArguments))
            return
        }
        sdk.sendBusinessCommand(
            side: side == .left ? .left : .right,
            service: svc,
            payload: payload,
            magicRandom: magicRandom,
            responseRequired: true
        ) { result in
            Self.onMain {
                switch result {
                case .success(let data):
                    completion(.success(data))
                case .failure(let err):
                    completion(.failure(err))
                }
            }
        }
    }

    func startOta(firmware: Data, targetVersion: String) throws -> Int64 {
        try sdk.startOta(firmware: firmware, targetVersion: targetVersion)
    }

    func cancelOta(operationId: Int64) {
        sdk.cancelOta(operationId: operationId)
    }
}
#endif

// MARK: - Strict Pure-Swift License Store & Validator

enum EnterpriseLicenseValidationError: Error, Equatable, LocalizedError {
    case emptyData
    case malformedJSON
    case duplicateJSONKey
    case duplicateSerialNumber
    case unsupportedSchema
    case invalidAppID
    case invalidSerialNumber
    case invalidSignature

    var errorDescription: String? {
        switch self {
        case .emptyData: return "License file is empty."
        case .malformedJSON: return "License file is not valid portal JSON."
        case .duplicateJSONKey: return "License file contains duplicate JSON keys."
        case .duplicateSerialNumber: return "License file contains duplicate serial numbers."
        case .unsupportedSchema: return "Unsupported enterprise license schema."
        case .invalidAppID: return "Invalid app_id in license file."
        case .invalidSerialNumber: return "Serial number must be 14 ASCII characters."
        case .invalidSignature: return "License signature must be canonical 64-byte Base64."
        }
    }
}

struct EnterpriseLicenseSummary: Equatable {
    let appID: String
    let serialNumbers: [String]
    let matchesExpectedBundleID: Bool

    var count: Int { serialNumbers.count }
}

final class EnterpriseLicenseStore {
    static let expectedBundleID = "com.joat.brain"
    static let importedFilename = "enterprise-licenses.json"

    private let documentsDirectory: URL
    private let bundle: Bundle

    init(documentsDirectory: URL? = nil, bundle: Bundle = .main) {
        self.documentsDirectory = documentsDirectory
            ?? FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        self.bundle = bundle
    }

    var importedFileURL: URL {
        documentsDirectory.appendingPathComponent(Self.importedFilename)
    }

    func loadRawData() -> Data? {
        if let imported = try? Data(contentsOf: importedFileURL), !imported.isEmpty {
            return imported
        }
        if let bundled = bundle.url(forResource: "enterprise-licenses", withExtension: "json"),
           let data = try? Data(contentsOf: bundled), !data.isEmpty {
            return data
        }
        if let exact = bundle.url(forResource: "com.joat.brain.licenses", withExtension: "json"),
           let data = try? Data(contentsOf: exact), !data.isEmpty {
            return data
        }
        if let urls = bundle.urls(forResourcesWithExtension: "json", subdirectory: nil) {
            for url in urls where url.lastPathComponent.hasSuffix(".licenses.json") {
                if let data = try? Data(contentsOf: url), !data.isEmpty {
                    return data
                }
            }
        }
        return nil
    }

    func currentSummary() -> EnterpriseLicenseSummary? {
        guard let data = loadRawData() else { return nil }
        return try? Self.validate(jsonData: data, expectedBundleID: Self.expectedBundleID)
    }

    var hasValidLicense: Bool {
        currentSummary()?.serialNumbers.isEmpty == false
    }

    @discardableResult
    func saveImportedLicense(jsonData: Data) throws -> EnterpriseLicenseSummary {
        let summary = try Self.validate(jsonData: jsonData, expectedBundleID: Self.expectedBundleID)
        try FileManager.default.createDirectory(at: documentsDirectory, withIntermediateDirectories: true)
        try jsonData.write(to: importedFileURL, options: [.atomic])
        return summary
    }

    static func maskSerial(_ sn: String) -> String {
        guard sn.count > 6 else { return sn }
        return "\(sn.prefix(3))…\(sn.suffix(4))"
    }

    static func validate(
        jsonData: Data,
        expectedBundleID: String = expectedBundleID
    ) throws -> EnterpriseLicenseSummary {
        guard !jsonData.isEmpty else { throw EnterpriseLicenseValidationError.emptyData }
        try rejectDuplicateKeys(in: jsonData)
        guard let root = try? JSONSerialization.jsonObject(with: jsonData) as? [String: Any] else {
            throw EnterpriseLicenseValidationError.malformedJSON
        }

        #if canImport(EvenDevicesSDK)
        _ = try EnterpriseLicenseBundle(jsonData: jsonData)
        #endif

        if root["format"] != nil || root["licenses"] != nil {
            guard Set(root.keys) == Set(["format", "app_id", "licenses"]),
                  let format = root["format"] as? String,
                  let appID = root["app_id"] as? String,
                  let entries = root["licenses"] as? [[String: Any]] else {
                throw EnterpriseLicenseValidationError.malformedJSON
            }
            guard format == "enterprise-sdk-license-v1" else {
                throw EnterpriseLicenseValidationError.unsupportedSchema
            }
            guard (1...64).contains(appID.utf8.count) else {
                throw EnterpriseLicenseValidationError.invalidAppID
            }
            var seenSNs: Set<String> = []
            var orderedSNs: [String] = []
            for entry in entries {
                guard Set(entry.keys) == Set(["sn", "signature"]),
                      let sn = entry["sn"] as? String,
                      let sig = entry["signature"] as? String else {
                    throw EnterpriseLicenseValidationError.malformedJSON
                }
                guard seenSNs.insert(sn).inserted else {
                    throw EnterpriseLicenseValidationError.duplicateSerialNumber
                }
                try validateEntry(sn: sn, signatureBase64: sig)
                orderedSNs.append(sn)
            }
            return EnterpriseLicenseSummary(
                appID: appID,
                serialNumbers: orderedSNs,
                matchesExpectedBundleID: appID == expectedBundleID
            )
        }

        guard Set(root.keys) == Set(["schema_version", "app_id", "proofs"]),
              let schema = root["schema_version"] as? NSNumber,
              CFGetTypeID(schema) != CFBooleanGetTypeID(),
              schema.intValue == 1,
              let appID = root["app_id"] as? String else {
            throw EnterpriseLicenseValidationError.malformedJSON
        }
        guard (1...64).contains(appID.utf8.count) else {
            throw EnterpriseLicenseValidationError.invalidAppID
        }
        var orderedSNs: [String] = []
        if let proofsMap = root["proofs"] as? [String: String] {
            for (sn, sig) in proofsMap.sorted(by: { $0.key < $1.key }) {
                try validateEntry(sn: sn, signatureBase64: sig)
                orderedSNs.append(sn)
            }
        } else if let proofsList = root["proofs"] as? [[String: Any]] {
            var seenSNs: Set<String> = []
            for entry in proofsList {
                guard Set(entry.keys) == Set(["sn", "signature"]),
                      let sn = entry["sn"] as? String,
                      let sig = entry["signature"] as? String else {
                    throw EnterpriseLicenseValidationError.malformedJSON
                }
                guard seenSNs.insert(sn).inserted else {
                    throw EnterpriseLicenseValidationError.duplicateSerialNumber
                }
                try validateEntry(sn: sn, signatureBase64: sig)
                orderedSNs.append(sn)
            }
        } else {
            throw EnterpriseLicenseValidationError.malformedJSON
        }
        return EnterpriseLicenseSummary(
            appID: appID,
            serialNumbers: orderedSNs,
            matchesExpectedBundleID: appID == expectedBundleID
        )
    }

    private static func validateEntry(sn: String, signatureBase64: String) throws {
        guard sn.utf8.count == 14, sn.utf8.allSatisfy({ $0 < 0x80 }) else {
            throw EnterpriseLicenseValidationError.invalidSerialNumber
        }
        guard let decoded = Data(base64Encoded: signatureBase64),
              decoded.count == 64,
              decoded.base64EncodedString() == signatureBase64 else {
            throw EnterpriseLicenseValidationError.invalidSignature
        }
    }

    private static func rejectDuplicateKeys(in data: Data) throws {
        var scanner = JSONKeyScanner(bytes: Array(data))
        try scanner.scanRoot()
    }

    private struct JSONKeyScanner {
        let bytes: [UInt8]
        var index = 0

        mutating func scanRoot() throws {
            try scanValue()
            skipSpace()
            guard index == bytes.count else { throw EnterpriseLicenseValidationError.malformedJSON }
        }

        private mutating func skipSpace() {
            while index < bytes.count && [9, 10, 13, 32].contains(bytes[index]) {
                index += 1
            }
        }

        private mutating func scanValue() throws {
            skipSpace()
            guard index < bytes.count else { throw EnterpriseLicenseValidationError.malformedJSON }
            switch bytes[index] {
            case 123: try scanObject()
            case 91: try scanArray()
            case 34: _ = try scanString()
            default:
                let start = index
                while index < bytes.count && ![44, 93, 125, 9, 10, 13, 32].contains(bytes[index]) {
                    index += 1
                }
                guard start < index else { throw EnterpriseLicenseValidationError.malformedJSON }
            }
        }

        private mutating func scanObject() throws {
            index += 1
            skipSpace()
            var seen: Set<String> = []
            if consume(125) { return }
            while true {
                skipSpace()
                let key = try scanString()
                guard seen.insert(key).inserted else {
                    throw EnterpriseLicenseValidationError.duplicateJSONKey
                }
                skipSpace()
                guard consume(58) else { throw EnterpriseLicenseValidationError.malformedJSON }
                try scanValue()
                skipSpace()
                if consume(125) { return }
                guard consume(44) else { throw EnterpriseLicenseValidationError.malformedJSON }
            }
        }

        private mutating func scanArray() throws {
            index += 1
            skipSpace()
            if consume(93) { return }
            while true {
                try scanValue()
                skipSpace()
                if consume(93) { return }
                guard consume(44) else { throw EnterpriseLicenseValidationError.malformedJSON }
            }
        }

        private mutating func scanString() throws -> String {
            guard consume(34) else { throw EnterpriseLicenseValidationError.malformedJSON }
            let start = index - 1
            var escaped = false
            while index < bytes.count {
                let byte = bytes[index]
                index += 1
                if byte == 34 && !escaped {
                    let token = Data(bytes[start..<index])
                    guard let arr = try? JSONSerialization.jsonObject(
                        with: Data("[".utf8) + token + Data("]".utf8)
                    ) as? [String], let value = arr.first else {
                        throw EnterpriseLicenseValidationError.malformedJSON
                    }
                    return value
                }
                if byte == 92 && !escaped { escaped = true } else { escaped = false }
            }
            throw EnterpriseLicenseValidationError.malformedJSON
        }

        private mutating func consume(_ byte: UInt8) -> Bool {
            guard index < bytes.count && bytes[index] == byte else { return false }
            index += 1
            return true
        }
    }
}

// MARK: - Single-Flight ACK-Paced BLE Command Scheduler

/// Real on-device BLE command timing metric (`enterprise-ios-sdk.md:510-513`).
/// Captures wall-clock CoreBluetooth RTT from `executeEvenHubCommand` submission
/// to firmware ACK so real hardware latency is directly observable (not assumed from simulator).
struct G2CommandTimingMetric: Equatable {
    let command: String
    let detail: String
    let payloadBytes: Int
    let durationMs: Int
    let retries: Int
    let audioActive: Bool
    let succeeded: Bool
    let errorSummary: String?
    let at: Date
}

/// Serializes all `EvenDevicesSDK` EvenHub commands so `G2EvenHubSession`'s
/// single-in-flight lock (`G2EvenHubError.busy`) never drops updates.
/// Coalesces rapid `updateText` bursts per `containerId`, deduplicates `BMP4`
/// image tiles by exact bytes, and retries `.busy` heartbeat collisions cleanly.
@MainActor
final class G2CommandScheduler {
    static let busyRetryDelaySeconds: TimeInterval = 0.065
    static let maxBusyRetries = 8
    static let maxAudioNotReadyRetries = 24

    /// Uploads primary content / left-panel tiles (`home-top`, `home-bot`, `rem-card`, `nav-turn`, `nav-map`)
    /// ahead of the top header spine (`hdr-left`=17, `hdr-right`=18) so the primary HUD renders
    /// on the G2 lens first instead of waiting behind 7.1 KB of header tiles.
    static func imageUploadPriority(containerId: Int) -> Int {
        switch containerId {
        case 19: return 0 // home-top / rem-card
        case 25: return 0 // nav-turn (56x56, 1.6 KB = 1 chunk!)
        case 20: return 1 // home-bot / nav-map
        case 17: return 3 // hdr-left
        case 18: return 4 // hdr-right
        default: return 2
        }
    }

    typealias Executor = (
        _ name: String,
        _ parameters: [String: Any],
        _ completion: @escaping (Result<[String: Any], EnterpriseCommandError>) -> Void
    ) -> Void

    private struct PendingTextPatch {
        let queuedAt = ProcessInfo.processInfo.systemUptime
        let containerId: Int
        let containerName: String
        let content: String
        let textColor: Int?
        let epoch: UInt64
        let onResult: ((Result<[String: Any], EnterpriseCommandError>) -> Void)?
    }

    private struct PendingImagePatch {
        let queuedAt = ProcessInfo.processInfo.systemUptime
        let containerId: Int
        let containerName: String
        let data: Data
        let epoch: UInt64
        let onResult: ((Result<[String: Any], EnterpriseCommandError>) -> Void)?
    }

    private struct PendingLifecycleOp {
        let name: String
        let parameters: [String: Any]
        let onDone: ((Result<[String: Any], EnterpriseCommandError>) -> Void)?
    }

    private struct PendingMenuSubitemOp {
        let parentItemId: Int
        let subItemId: Int
        let status: Int
        let epoch: UInt64
    }

    private struct PendingUnpagedOp {
        let name: String
        let parameters: [String: Any]
        let onDone: ((Result<[String: Any], EnterpriseCommandError>) -> Void)?
    }

    var executor: Executor?
    var onImageTransferMetric: ((G2ImageTransferMetric) -> Void)?
    var onCommandMetric: ((G2CommandTimingMetric) -> Void)?
    var onAudioStateChanged: ((Bool) -> Void)?
    /// The glasses refused to open the microphone.
    var onAudioRefused: (() -> Void)?
    var onImagePauseExhausted: ((UInt64) -> Void)?
    /// The newest page was not accepted. Carries how many in a row, and why.
    var onPageRefused: ((_ inARow: Int, _ error: EnterpriseCommandError) -> Void)?

    private(set) var pageEpoch: UInt64 = 0
    /// `requested` is JOAT's own queued or unanswered page. Only the SDK makes it `active`.
    enum PageOwnership { case ended, requested, active }
    private(set) var pageOwnership = PageOwnership.ended
    /// The wearer chose Close JOAT in JOAT's own menu on the glasses. Even's Enterprise page: "`exit`,
    /// `abnormalExit`: The page exits." Nothing there asks the host for another page, so none is created
    /// until the firmware starts JOAT or the phone explicitly opens it.
    var closedByWearer = false
    var isPageActive: Bool { pageOwnership == .active }
    var hasPageLease: Bool { pageOwnership != .ended }
    private(set) var inFlightCommand: String?
    private(set) var commandSequence: UInt64 = 0
    var inFlight: Bool { inFlightCommand != nil }
    private(set) var audioEnabled = false

    var hasPendingImages: Bool { !pendingImages.isEmpty || inFlightCommand == "updateImage" }
    var hasPendingAudioEnable: Bool { pendingAudioEnabled == true }
    /// True while the SDK actually streams 4-mic LC3 audio. `audioEnabled` stays the wearer-facing
    /// state while a picture transfer briefly pauses the stream.
    var isAudioStreaming: Bool { audioEnabled && !audioPausedForImages }
    // A queued create reserves the lease before the SDK has a page. If a
    // new layout replaces it, the replacement still needs its own widget ID.
    var needsPageCreation: Bool {
        !hasPageLease || (!isPageActive && pendingLifecycle.contains { $0.name == "createPage" })
    }
    /// The newest page never reached the glasses and nothing newer has been queued.
    var newestPageWasRefused: Bool { failedPageEpoch == pageEpoch }
    var pageTransitionPending: Bool {
        !pendingLifecycle.isEmpty || failedPageEpoch == pageEpoch ||
            inFlightCommand == "createPage" || inFlightCommand == "rebuildPage" || inFlightCommand == "shutdownPage"
    }
    var hasPendingWork: Bool {
        inFlight || !pendingLifecycle.isEmpty || !pendingUnpaged.isEmpty || !pendingMenuResponses.isEmpty
            || pendingAudioEnabled != nil || pendingImuControl != nil || !pendingText.isEmpty || !pendingImages.isEmpty
            || audioPausedForImages
    }

    private var ready = false
    private var failedPageEpoch: UInt64?
    private var pagesRefusedInARow = 0
    private var lastSentImages: [Int: Data] = [:]
    private var inFlightImages: [Int: Data] = [:]
    private var consecutiveTextDispatches = 0
    private var lastDispatchedTextId = 0
    private var pendingLifecycle: [PendingLifecycleOp] = []
    private var pendingUnpaged: [PendingUnpagedOp] = []
    private var pendingMenuResponses: [PendingMenuSubitemOp] = []
    private var pendingAudioEnabled: Bool?
    private var pendingAudioForceSend = false
    // Dec 22 hardware log: all four Overview pictures that started while the 4-mic LC3 stream was on
    // (`audio=true`) timed out on their first 4 KB chunk after 3.0 s, and `G2EvenHubSession.fail(page)`
    // retired the page and the mic. Keep the conservative default. A wearer can
    // allow one-fragment updates during live audio without changing page startup.
    private var audioPausedForImages = false
    // The SDK stops delivering PCM on disable intent. That alone does not
    // confirm that firmware stopped transmitting after a cancelled enable.
    private var awaitingMuteConfirmation = false
    // Transport pauses are temporary. A busy retry must never become a wearer mute.
    private var imagePauseAttempts = 0
    private var retryImagePauseAt: TimeInterval = 0

    private func resetImagePauseRetry() {
        imagePauseAttempts = 0
        retryImagePauseAt = 0
    }
    var audioDeferralClock: () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }
    private var audioEnableDeferredSince: TimeInterval?
    /// A stuck transfer must not keep the microphone off. Two 4 KB chunks plus the SDK's single
    /// whole-image retry fit comfortably inside this bound on real hardware.
    static let maxAudioEnableDeferralSeconds: TimeInterval = 8.0
    static let picturesBeforeMicKey = "joat.g2.picturesBeforeMic"
    static let streamSmallImagesKey = "joat.g2.streamSmallImages"
    var streamSmallImagesProvider: () -> Bool = {
        UserDefaults.standard.bool(forKey: G2CommandScheduler.streamSmallImagesKey)
    }
    /// Diagnostic A/B switch (Enterprise G2 › Advanced), on by default. Off restores the
    /// Dec 22 order (mic first) so both sequences can be compared on the same hardware.
    var picturesBeforeMicProvider: () -> Bool = {
        UserDefaults.standard.object(forKey: G2CommandScheduler.picturesBeforeMicKey) as? Bool ?? true
    }
    private var pendingImuControl: (enabled: Bool, reportFrequency: Int)?
    private(set) var imuEnabled = false
    private var pendingText: [Int: PendingTextPatch] = [:]
    private var pendingImages: [Int: PendingImagePatch] = [:]
    private var retryWork: DispatchWorkItem?
    private var currentBusyRetries = 0
    private var currentAudioNotReadyRetries = 0
    private var closeWaiters: [() -> Void] = []
    private var pendingIntentionalCloseEvent = false

    // A native page failure retires all its containers. Recovery always recreates
    // the complete layout. Never turn an interrupted transfer into a different UI.
    private var inFlightPlainImage = false

    func consumeIntentionalCloseFlag() -> Bool {
        let wasIntentional = pendingIntentionalCloseEvent
        pendingIntentionalCloseEvent = false
        return wasIntentional
    }

    static func backoffDelay(attempt: Int, jitterFactor: Double = Double.random(in: 0.80...1.25)) -> TimeInterval {
        let base = min(0.75, 0.055 * pow(2.0, Double(max(0, attempt - 1))))
        return base * jitterFactor
    }

    func checkInvariants() -> [String] {
        var violations: [String] = []
        if !ready {
            if inFlight { violations.append("inFlight while !ready") }
            if isPageActive { violations.append("isPageActive while !ready") }
            if hasPageLease { violations.append("hasPageLease while !ready") }
            if !pendingLifecycle.isEmpty { violations.append("pendingLifecycle non-empty while !ready") }
            if !pendingUnpaged.isEmpty { violations.append("pendingUnpaged non-empty while !ready") }
            if !pendingMenuResponses.isEmpty { violations.append("pendingMenuResponses non-empty while !ready") }
            if !closeWaiters.isEmpty { violations.append("closeWaiters non-empty while !ready") }
        }
        if pendingText.values.contains(where: { $0.epoch > pageEpoch }) {
            violations.append("pendingText epoch > pageEpoch")
        }
        if pendingImages.values.contains(where: { $0.epoch > pageEpoch }) {
            violations.append("pendingImages epoch > pageEpoch")
        }
        if currentBusyRetries > Self.maxBusyRetries {
            violations.append("currentBusyRetries > maxBusyRetries")
        }
        if currentAudioNotReadyRetries > Self.maxAudioNotReadyRetries {
            violations.append("currentAudioNotReadyRetries > maxAudioNotReadyRetries")
        }
        return violations
    }

    private func setAudioEnabledState(_ enabled: Bool, forceNotify: Bool = false) {
        let changed = (audioEnabled != enabled)
        audioEnabled = enabled
        awaitingMuteConfirmation = false
        if !enabled {
            audioPausedForImages = false
            resetImagePauseRetry()
        }
        if changed || forceNotify {
            onAudioStateChanged?(enabled)
        }
    }

    private func drainCloseWaiters() {
        let waiters = closeWaiters
        closeWaiters.removeAll()
        waiters.forEach { $0() }
    }

    func setReady(_ isReady: Bool) {
        ready = isReady
        if !isReady {
            pageOwnership = .ended
            // A radio interruption does not reopen a page closed by the wearer.
            pagesRefusedInARow = 0
            inFlightCommand = nil
            inFlightPlainImage = false
            let wasAudioEnabled = audioEnabled
            audioEnabled = false
            awaitingMuteConfirmation = false
            audioPausedForImages = false
            resetImagePauseRetry()
            audioEnableDeferredSince = nil
            let droppedText = pendingText
            let droppedImages = pendingImages
            pendingLifecycle.removeAll()
            pendingUnpaged.removeAll()
            pendingMenuResponses.removeAll()
            pendingAudioEnabled = nil
            pendingAudioForceSend = false
            pendingImuControl = nil
            imuEnabled = false
            pendingText.removeAll()
            pendingImages.removeAll()
            lastSentImages.removeAll()
            inFlightImages.removeAll()
            consecutiveTextDispatches = 0
            currentBusyRetries = 0
            currentAudioNotReadyRetries = 0
            pendingIntentionalCloseEvent = false
            retryWork?.cancel()
            retryWork = nil
            if wasAudioEnabled {
                onAudioStateChanged?(false)
            }
            droppedText.values.forEach { $0.onResult?(.failure(.disconnected)) }
            droppedImages.values.forEach { $0.onResult?(.failure(.disconnected)) }
            drainCloseWaiters()
        } else {
            pump()
        }
    }

    /// Input of any kind, with or without a page, never changes who owns the display.
    func noteHubLifecycleEvent(_ state: EnterpriseHubEvent.PageState, failure: String? = nil) {
        switch state {
        case .active, .heartbeat:
            pageOwnership = .active
        case .closed, .failed:
            if state == .failed, inFlightPlainImage {
                inFlightPlainImage = false
                Log.recordMetric("g2 image failure seq=\(commandSequence) reason=\(failure ?? "-")")
            }
            pageOwnership = .ended
            // The SDK retires the page before completing the interrupted
            // command. Never replay its queued microphone intent or pictures
            // on the next page, even when the last completion reports busy.
            pendingAudioEnabled = nil
            pendingAudioForceSend = false
            audioEnableDeferredSince = nil
            currentAudioNotReadyRetries = 0
            let droppedText = pendingText, droppedImages = pendingImages
            pendingText.removeAll()
            pendingImages.removeAll()
            droppedText.values.forEach { $0.onResult?(.failure(.cancelled)) }
            droppedImages.values.forEach { $0.onResult?(.failure(.cancelled)) }
            setAudioEnabledState(false)
            imuEnabled = false
            pendingImuControl = nil
            pendingMenuResponses.removeAll()
            lastSentImages.removeAll()
            inFlightImages.removeAll()
            consecutiveTextDispatches = 0
            drainCloseWaiters()
        case .opening, .closing:
            break
        }
    }

    /// Sends the sole permitted unpaged one-way command (`G2EvenHubSession.swift:139-159`)
    /// when firmware sends `menuStartup` but the host cannot mount a page.
    func enqueueMenuStartupFailed(
        errorCode: Int,
        errorString: String,
        completion: ((Result<[String: Any], EnterpriseCommandError>) -> Void)? = nil
    ) {
        guard ready, !hasPageLease, !isPageActive else {
            completion?(.failure(ready ? .busy : .notReady))
            return
        }
        let safeMsg = G2UTF8.fit(errorString, maxBytes: 199)
        pendingUnpaged.append(PendingUnpagedOp(
            name: "menuStartupFailed",
            parameters: [
                "errorCode": max(0, errorCode),
                "errorString": safeMsg,
            ],
            onDone: completion
        ))
        pump()
    }

    func enqueueMenuSubitemResponse(parentItemId: Int, subItemId: Int, status: Int = 0) {
        guard failedPageEpoch != pageEpoch else { return }
        pendingMenuResponses.removeAll { $0.parentItemId == parentItemId }
        pendingMenuResponses.append(PendingMenuSubitemOp(
            parentItemId: parentItemId,
            subItemId: subItemId,
            status: status,
            epoch: pageEpoch
        ))
        pump()
    }

    // Bind latency to a display command queued by this gesture. An ignored
    // input or deferred render has no sample. A later animation cannot claim it.
    var nextGestureAck: (() -> Void)?

    private func measuringGesture(
        _ completion: ((Result<[String: Any], EnterpriseCommandError>) -> Void)?
    ) -> ((Result<[String: Any], EnterpriseCommandError>) -> Void)? {
        guard let record = nextGestureAck else { return completion }
        nextGestureAck = nil
        return { result in
            if case .success = result { record() }
            completion?(result)
        }
    }

    func enqueuePage(
        name: String,
        parameters: [String: Any],
        completion: ((Result<[String: Any], EnterpriseCommandError>) -> Void)? = nil
    ) {
        var effectiveName = name
        var effectiveParams = parameters
        if effectiveName == "createPage" && !needsPageCreation {
            effectiveName = "rebuildPage"
            effectiveParams.removeValue(forKey: "widgetId")
        }
        pageEpoch &+= 1
        // A replacement page has its own picture batch and microphone deadline.
        audioEnableDeferredSince = nil
        currentAudioNotReadyRetries = 0
        resetImagePauseRetry()
        failedPageEpoch = nil
        pendingIntentionalCloseEvent = false
        let supersededText = pendingText
        let supersededImages = pendingImages
        pendingMenuResponses.removeAll()
        pendingText.removeAll()
        pendingImages.removeAll()
        if effectiveName == "createPage" || effectiveName == "rebuildPage" {
            if pageOwnership == .ended { pageOwnership = .requested }
            lastSentImages.removeAll()
            inFlightImages.removeAll()
            consecutiveTextDispatches = 0
            lastDispatchedTextId = 0
            pendingLifecycle.removeAll { $0.name == "createPage" || $0.name == "rebuildPage" }
        }
        supersededText.values.forEach { $0.onResult?(.failure(.cancelled)) }
        supersededImages.values.forEach { $0.onResult?(.failure(.cancelled)) }
        pendingLifecycle.append(PendingLifecycleOp(name: effectiveName, parameters: effectiveParams,
            onDone: effectiveName == "createPage" || effectiveName == "rebuildPage" ? measuringGesture(completion) : completion))
        pump()
    }

    func enqueueShutdown(exitMode: Int = 0, completion: (() -> Void)? = nil) {
        if !hasPageLease && !isPageActive && !inFlight && pendingLifecycle.isEmpty {
            completion?()
            return
        }
        pendingIntentionalCloseEvent = true
        if let completion {
            closeWaiters.append(completion)
        }
        let supersededText = pendingText
        let supersededImages = pendingImages
        pendingMenuResponses.removeAll()
        pendingText.removeAll()
        pendingImages.removeAll()
        pendingAudioEnabled = nil
        pendingAudioForceSend = false
        audioEnableDeferredSince = nil
        currentAudioNotReadyRetries = 0
        pendingImuControl = nil
        pendingLifecycle.removeAll { $0.name != "shutdownPage" }
        supersededText.values.forEach { $0.onResult?(.failure(.cancelled)) }
        supersededImages.values.forEach { $0.onResult?(.failure(.cancelled)) }
        // One close serves every waiter. Dec 22 lines 6470-6473: four queued shutdowns each
        // reached the SDK after the page had already been retired.
        if !pendingLifecycle.contains(where: { $0.name == "shutdownPage" }) {
            pendingLifecycle.append(PendingLifecycleOp(name: "shutdownPage", parameters: ["exitMode": exitMode], onDone: nil))
        }
        pump()
    }

    func enqueueTextUpdate(
        containerId: Int,
        containerName: String,
        content: String,
        textColor: Int? = nil,
        onResult: ((Result<[String: Any], EnterpriseCommandError>) -> Void)? = nil
    ) {
        guard failedPageEpoch != pageEpoch else {
            onResult?(.failure(.cancelled))
            return
        }
        let prior = pendingText[containerId]
        pendingText[containerId] = PendingTextPatch(
            containerId: containerId,
            containerName: containerName,
            content: content,
            textColor: textColor,
            epoch: pageEpoch,
            onResult: measuringGesture(onResult)
        )
        prior?.onResult?(.failure(.cancelled))
        pump()
    }

    func enqueueImageUpdate(
        containerId: Int,
        containerName: String,
        bmp4Data: Data,
        onResult: ((Result<[String: Any], EnterpriseCommandError>) -> Void)? = nil
    ) {
        guard failedPageEpoch != pageEpoch else {
            onResult?(.failure(.cancelled))
            return
        }
        // The in-flight picture will replace the last ACK. Compare against that
        // future state so A -> B -> A restores A if B already left the queue.
        let queued = pendingImages[containerId]
        if (inFlightImages[containerId] ?? lastSentImages[containerId]) == bmp4Data {
            pendingImages.removeValue(forKey: containerId)?.onResult?(.failure(.cancelled))
            return
        }
        pendingImages[containerId] = PendingImagePatch(
            containerId: containerId,
            containerName: containerName,
            data: bmp4Data,
            epoch: pageEpoch,
            onResult: onResult
        )
        if queued?.data != bmp4Data { queued?.onResult?(.failure(.cancelled)) }
        pump()
    }

    func enqueueAudioControl(enabled: Bool, force: Bool = false) {
        if !force && !awaitingMuteConfirmation && inFlightCommand != "audioControl" && pendingAudioEnabled == nil && audioEnabled == enabled {
            return
        }
        pendingAudioEnabled = enabled
        if force { pendingAudioForceSend = true }
        pump()
    }

    func enqueueImuControl(enabled: Bool, reportFrequency: Int = 100) {
        let clampedFreq = max(100, min(1000, reportFrequency))
        if inFlightCommand != "imuControl" && pendingImuControl == nil && imuEnabled == enabled {
            return
        }
        pendingImuControl = (enabled: enabled, reportFrequency: clampedFreq)
        pump()
    }

    private func pump() {
        guard ready, !inFlight, let executor else { return }

        if !pendingLifecycle.isEmpty {
            let op = pendingLifecycle.removeFirst()
            // A rebuild queued behind a create only has a provisional lease.
            // If the preceding command lost the page, let the link recreate the
            // latest surface after backoff, without sending an invalid rebuild.
            if op.name == "rebuildPage" && !isPageActive {
                pageOwnership = .ended
                failedPageEpoch = pageEpoch
                let text = pendingText, images = pendingImages
                pendingText.removeAll()
                pendingImages.removeAll()
                pendingMenuResponses.removeAll()
                Log.recordMetric("g2 page cancelled command=rebuildPage epoch=\(pageEpoch) reason=noActivePage")
                text.values.forEach { $0.onResult?(.failure(.cancelled)) }
                images.values.forEach { $0.onResult?(.failure(.cancelled)) }
                op.onDone?(.failure(.cancelled))
                pump()
                return
            }
            // The SDK already retired the page (it does so before completing the failed command),
            // so there is nothing to close. Release the waiters without sending a stale shutdown.
            if op.name == "shutdownPage" && !isPageActive && !hasPageLease {
                Log.recordMetric("g2 page shutdown skipped epoch=\(pageEpoch) reason=pageAlreadyRetired")
                pendingIntentionalCloseEvent = false
                setAudioEnabledState(false)
                drainCloseWaiters()
                op.onDone?(.success([:]))
                pump()
                return
            }
            let opEpoch = pageEpoch
            sendCommand(name: op.name, parameters: op.parameters, onDone: op.onDone, executor: executor) { [weak self] result in
                guard let self else { return }
                var keepLeaseForAwaitingExit = false
                switch result {
                case .success(let info):
                    if op.name == "createPage" || op.name == "rebuildPage" {
                        self.pageOwnership = .active
                        self.pagesRefusedInARow = 0
                    } else if op.name == "shutdownPage" {
                        // `G2EvenHubSession.swift:290-298`: exitMode=1 returns `awaitingExit: true`
                        // and keeps the page lease + 5 s heartbeat alive until scoped `exit`.
                        if (info["awaitingExit"] as? Bool) == true {
                            keepLeaseForAwaitingExit = true
                            self.pageOwnership = .active
                        } else {
                            self.pageOwnership = .ended
                            self.setAudioEnabledState(false)
                        }
                    }
                case .failure:
                    if op.name == "createPage" || op.name == "rebuildPage" {
                        if !self.isPageActive { self.pageOwnership = .ended }
                        self.failedPageEpoch = opEpoch
                        // Purge any text/image/menu patches queued for this failed page epoch so
                        // `pump()` never fires orphaned `updateImage`/`updateText` against the
                        // previous PageDefinition (which fails with SDK `.invalidArguments`).
                        let droppedText = self.pendingText.filter { $0.value.epoch == opEpoch }
                        let droppedImages = self.pendingImages.filter { $0.value.epoch == opEpoch }
                        self.pendingText = self.pendingText.filter { $0.value.epoch != opEpoch }
                        self.pendingImages = self.pendingImages.filter { $0.value.epoch != opEpoch }
                        self.pendingMenuResponses = self.pendingMenuResponses.filter { $0.epoch != opEpoch }
                        if self.pageEpoch == opEpoch {
                            self.lastSentImages.removeAll()
                            self.inFlightImages.removeAll()
                        }
                        droppedText.values.forEach { $0.onResult?(.failure(.cancelled)) }
                        droppedImages.values.forEach { $0.onResult?(.failure(.cancelled)) }
                    } else if op.name == "shutdownPage" {
                        self.pageOwnership = .ended
                        self.setAudioEnabledState(false)
                    }
                }
                if op.name == "shutdownPage" && !keepLeaseForAwaitingExit {
                    self.drainCloseWaiters()
                }
                op.onDone?(result)
                // beta.17 emits closed(exit) before interrupted rebuildPage completes.
                // The following disconnection is no longer a refusal to redraw.
                if case .failure(let error) = result, op.name != "shutdownPage", self.ready,
                   !self.closedByWearer, !self.pendingLifecycle.contains(where: { $0.name == "shutdownPage" }),
                   self.newestPageWasRefused {
                    self.pagesRefusedInARow += 1
                    self.onPageRefused?(self.pagesRefusedInARow, error)
                }
            }
            return
        }

        if !hasPageLease && !isPageActive && !pendingUnpaged.isEmpty {
            let op = pendingUnpaged.removeFirst()
            sendCommand(name: op.name, parameters: op.parameters, onDone: op.onDone, executor: executor) { result in
                op.onDone?(result)
            }
            return
        }

        guard isPageActive else { return }

        pendingMenuResponses = pendingMenuResponses.filter { $0.epoch == pageEpoch }
        if !pendingMenuResponses.isEmpty {
            let op = pendingMenuResponses.removeFirst()
            sendCommand(
                name: "menuSubitemResponse",
                parameters: [
                    "parentItemId": op.parentItemId,
                    "subItemId": op.subItemId,
                    "status": op.status,
                ],
                executor: executor
            )
            return
        }

        // Drop stale text/image patches from older page epochs BEFORE deciding audio/image order.
        let staleText = pendingText.filter { $0.value.epoch != pageEpoch }
        let staleImages = pendingImages.filter { $0.value.epoch != pageEpoch }
        pendingText = pendingText.filter { $0.value.epoch == pageEpoch }
        pendingImages = pendingImages.filter { $0.value.epoch == pageEpoch }
        staleText.values.forEach { $0.onResult?(.failure(.cancelled)) }
        staleImages.values.forEach { $0.onResult?(.failure(.cancelled)) }

        // Audio disable is a single 1-packet command and always dispatches at once. An enable waits
        // until queued pictures are on the glasses: in the Dec 22 log every picture that started with
        // the 4-mic stream running timed out on its first chunk and retired the page and the mic.
        if let targetAudio = pendingAudioEnabled {
            let now = audioDeferralClock()
            var deferForImages = false
            if targetAudio && !pendingImages.isEmpty && !isAudioStreaming && picturesBeforeMicProvider() {
                if audioEnableDeferredSince == nil {
                    audioEnableDeferredSince = now
                    Log.recordMetric("g2 audio enable waits for images pending=\(pendingImages.count)")
                    schedulePump(after: Self.maxAudioEnableDeferralSeconds + 0.01)
                }
                deferForImages = now - (audioEnableDeferredSince ?? now) < Self.maxAudioEnableDeferralSeconds
            }
            if !deferForImages {
                pendingAudioEnabled = nil
                audioEnableDeferredSince = nil
                let wasForce = pendingAudioForceSend
                pendingAudioForceSend = false
                if !targetAudio && audioPausedForImages {
                    // The pause already has a firmware mute ACK. A user's mute
                    // cancels the automatic resume, even if a second mute would fail.
                    setAudioEnabledState(false, forceNotify: true)
                    // onAudioStateChanged may synchronously enqueue another command.
                    pump()
                    return
                } else if wasForce || awaitingMuteConfirmation || targetAudio != audioEnabled || (targetAudio && audioPausedForImages) {
                    if !targetAudio { awaitingMuteConfirmation = true }
                    sendCommand(name: "audioControl", parameters: ["enabled": targetAudio], executor: executor) { [weak self] result in
                        guard let self, self.isPageActive, self.hasPageLease else { return }
                        switch result {
                        case .success:
                            // The SDK opened the mic, but capture was already cancelled.
                            // Send the mute even though the app still reports closed.
                            self.audioPausedForImages = false
                            if targetAudio && (self.pendingAudioEnabled == false || self.pendingLifecycle.contains { $0.name == "shutdownPage" }) {
                                self.awaitingMuteConfirmation = true
                                self.pendingAudioForceSend = true
                                return
                            }
                            self.setAudioEnabledState(targetAudio, forceNotify: true)
                        case .failure:
                            if targetAudio {
                                self.setAudioEnabledState(false, forceNotify: true)
                                if self.pendingAudioEnabled == nil { self.onAudioRefused?() }
                            }
                        }
                    }
                    return
                }
            }
        }

        if let targetImu = pendingImuControl {
            pendingImuControl = nil
            if targetImu.enabled != imuEnabled {
                let params: [String: Any] = [
                    "enabled": targetImu.enabled,
                    "reportFrequency": targetImu.reportFrequency,
                ]
                sendCommand(name: "imuControl", parameters: params, executor: executor) { [weak self] result in
                    if let self, self.isPageActive, self.hasPageLease, case .success = result {
                        self.imuEnabled = targetImu.enabled
                    }
                }
                return
            }
        }

        if pendingImages.isEmpty { resetImagePauseRetry() }
        let waitingForPause = retryImagePauseAt > ProcessInfo.processInfo.systemUptime
        let prioritizedImageIds = pendingImages.keys.sorted { a, b in
            let pa = Self.imageUploadPriority(containerId: a)
            let pb = Self.imageUploadPriority(containerId: b)
            return pa != pb ? pa < pb : a < b
        }
        // Pictures are on the glasses: give the wearer their microphone back. The wearer-facing
        // state never changed, so this resume is silent.
        if audioPausedForImages && prioritizedImageIds.isEmpty {
            Log.recordMetric("g2 audio resume after images")
            sendCommand(name: "audioControl", parameters: ["enabled": true], executor: executor) { [weak self] result in
                guard let self, self.isPageActive, self.hasPageLease else { return }
                self.audioPausedForImages = false
                if case .failure = result {
                    // Treat a refused resume like a refused initial open.
                    // A newer mic request or a closing page owns its own result.
                    let notify = self.pendingAudioEnabled == nil && !self.pageTransitionPending
                    self.setAudioEnabledState(false, forceNotify: true)
                    if notify && self.pendingAudioEnabled == nil { self.onAudioRefused?() }
                }
            }
            return
        }
        if prioritizedImageIds.isEmpty {
            consecutiveTextDispatches = 0
        }
        let hasUnmountedInitialImage = prioritizedImageIds.contains { lastSentImages[$0] == nil }
        // Bound the text burst so a live feed cannot starve the next picture.
        let textBudget = hasUnmountedInitialImage ? 2 : 4
        let imageShouldPreemptText = !waitingForPause && !prioritizedImageIds.isEmpty
            && consecutiveTextDispatches >= textBudget

        // Rotate through dirty fields so a frequently refreshed low ID cannot
        // monopolize the text slots ahead of a cursor or navigation value.
        let ids = pendingText.keys
        if !imageShouldPreemptText,
           let nextTextId = ids.filter({ $0 > lastDispatchedTextId }).min() ?? ids.min(),
           let patch = pendingText.removeValue(forKey: nextTextId) {
            lastDispatchedTextId = nextTextId
            if !prioritizedImageIds.isEmpty { consecutiveTextDispatches += 1 }
            let byteLength = patch.content.utf8.count
            var params: [String: Any] = [
                "containerId": patch.containerId,
                "containerName": patch.containerName,
                "contentOffset": 0,
                "contentLength": byteLength,
                "content": patch.content,
            ]
            if let textColor = patch.textColor {
                params["textColor"] = max(0, min(4, textColor))
            }
            sendCommand(name: "updateText", parameters: params, onDone: patch.onResult, executor: executor) { result in
                patch.onResult?(result)
            }
            return
        }

        if let nextImageId = prioritizedImageIds.first,
           let patch = pendingImages.first(where: { $0.key == nextImageId })?.value {
            // A batch containing a multi-fragment map still pauses only once.
            let pauseForTransfer = isAudioStreaming && picturesBeforeMicProvider() &&
                (!streamSmallImagesProvider() || pendingImages.values.contains(where: { $0.data.count > 4096 }))
            if awaitingMuteConfirmation || pauseForTransfer {
                if waitingForPause {
                    schedulePump(after: retryImagePauseAt - ProcessInfo.processInfo.systemUptime)
                    return
                }
                pauseForImages(executor: executor)
                return
            }
            pendingImages.removeValue(forKey: nextImageId)
            consecutiveTextDispatches = 0
            inFlightImages[patch.containerId] = patch.data
            let imageEpoch = patch.epoch
            let startedAt = ProcessInfo.processInfo.systemUptime
            let params: [String: Any] = [
                "containerId": patch.containerId,
                "containerName": patch.containerName,
                "data": patch.data,
                "compressMode": 0,
            ]
            sendCommand(name: "updateImage", parameters: params, pendingImagePatch: patch, executor: executor) { [weak self] result in
                guard let self else { return }
                let now = Date()
                let durationMs = max(0, Int(((ProcessInfo.processInfo.systemUptime - startedAt) * 1000.0).rounded()))
                let errText: String? = {
                    if case .failure(let e) = result { return e.rawValue }
                    return nil
                }()
                let ok: Bool = {
                    if case .success = result { return true }
                    return false
                }()
                self.onImageTransferMetric?(G2ImageTransferMetric(
                    containerName: patch.containerName,
                    bytes: patch.data.count,
                    durationMs: durationMs,
                    succeeded: ok,
                    errorSummary: errText,
                    at: now
                ))
                guard imageEpoch == self.pageEpoch else {
                    patch.onResult?(.failure(.cancelled))
                    return
                }
                self.inFlightImages.removeValue(forKey: patch.containerId)
                switch result {
                case .success:
                    self.lastSentImages[patch.containerId] = patch.data
                    patch.onResult?(result)
                case .failure:
                    patch.onResult?(result)
                }
            }
            return
        }
    }

    private func pauseForImages(executor: @escaping Executor) {
        let epoch = pageEpoch
        Log.recordMetric("g2 audio pause for images pending=\(pendingImages.count)")
        sendCommand(name: "audioControl", parameters: ["enabled": false], imagePause: true, executor: executor) { [weak self] result in
            guard let self, self.isPageActive else { return }
            switch result {
            case .success:
                self.resetImagePauseRetry()
                if self.awaitingMuteConfirmation {
                    // An explicit off replaces the normal automatic resume.
                    self.setAudioEnabledState(false, forceNotify: true)
                } else {
                    self.audioPausedForImages = true
                }
            case .failure(let error):
                guard self.pageEpoch == epoch, !self.pendingImages.isEmpty else { return }
                // Leave text and explicit mic commands available while the map waits.
                let limit = error == .busy ? Self.maxBusyRetries : (error == .deviceRejected ? 2 : 0)
                if self.imagePauseAttempts < limit {
                    self.imagePauseAttempts += 1
                    self.retryImagePauseAt = ProcessInfo.processInfo.systemUptime
                        + Self.backoffDelay(attempt: self.imagePauseAttempts)
                    return
                }
                // The presenter evicts these tiles on failure so a later frame can retry.
                let dropped = self.pendingImages
                self.pendingImages.removeAll()
                self.resetImagePauseRetry()
                Log.recordMetric("g2 images deferred pause=\(error.rawValue) count=\(dropped.count)")
                dropped.values.forEach { $0.onResult?(.failure(error)) }
                if error == .busy || error == .deviceRejected {
                    self.onImagePauseExhausted?(epoch)
                }
            }
        }
    }

    // Only numeric layout metadata. Never log text, names, menu items or bitmap bytes.
    static func pageDiagnostic(_ parameters: [String: Any]) -> String {
        let texts = parameters["textObjects"] as? [[String: Any]] ?? []
        let images = parameters["imageObjects"] as? [[String: Any]] ?? []
        let lists = parameters["listObjects"] as? [[String: Any]] ?? []
        let menu = parameters["menu"] as? [String: Any]
        let menuCount = (menu?["items"] as? [[String: Any]])?.count ?? 0
        let bytes = texts.reduce(0) { $0 + (($1["content"] as? String)?.utf8.count ?? 0) }
        let captures = (texts + lists).filter { $0["isEventCapture"] as? Bool == true }.count
        let boxes = images.map { box in
            ["containerId", "xPosition", "yPosition", "width", "height"]
                .map { String(box[$0] as? Int ?? -1) }.joined(separator: ",")
        }.joined(separator: "|")
        return "text=\(texts.count) textBytes=\(bytes) lists=\(lists.count) menu=\(menuCount)"
            + " captures=\(captures) images=\(images.count) boxes=\(boxes)"
    }

    private func sendCommand(
        name: String,
        parameters: [String: Any],
        onDone: ((Result<[String: Any], EnterpriseCommandError>) -> Void)? = nil,
        pendingImagePatch: PendingImagePatch? = nil,
        imagePause: Bool = false,
        executor: Executor,
        onComplete: ((Result<[String: Any], EnterpriseCommandError>) -> Void)? = nil
    ) {
        commandSequence &+= 1
        let sequence = commandSequence
        inFlightCommand = name
        inFlightPlainImage = name == "updateImage"
        let epochAtSend = pageEpoch
        let startedAt = ProcessInfo.processInfo.systemUptime
        let audioAtSend = isAudioStreaming
        let retriesSoFar = currentBusyRetries + currentAudioNotReadyRetries
        let detail = (parameters["containerName"] as? String) ?? ""
        let payloadBytes: Int = {
            if let data = parameters["data"] as? Data { return data.count }
            if let content = parameters["content"] as? String { return content.utf8.count }
            return 0
        }()
        let pageCommand = name == "createPage" || name == "rebuildPage"
        if pageCommand {
            Log.recordMetric("g2 page start seq=\(sequence) epoch=\(epochAtSend) command=\(name) \(Self.pageDiagnostic(parameters))")
        }
        if name == "updateImage" {
            let id = parameters["containerId"] as? Int ?? -1
            let mode = parameters["compressMode"] as? Int ?? 0
            let now = ProcessInfo.processInfo.systemUptime
            let queueMs = Int((now - (pendingImagePatch?.queuedAt ?? now)) * 1000)
            let size = pendingImagePatch.flatMap { G2BMP4Encoder.dimensions(of: $0.data) }
                .map { "\($0.width)x\($0.height)" } ?? "-"
            Log.recordMetric("g2 image start seq=\(sequence) epoch=\(epochAtSend) id=\(id) mode=\(mode)"
                + " size=\(size) bytes=\(payloadBytes) chunks=\((payloadBytes + 4095) / 4096) audio=\(audioAtSend)"
                + " picturesFirst=\(picturesBeforeMicProvider())"
                + " queueMs=\(queueMs) pendingImages=\(pendingImages.count) pendingText=\(pendingText.count)")
        }
        executor(name, parameters) { [weak self] result in
            guard let self else { return }
            // Disconnect invalidates the slot even when the SDK has not returned.
            // A late completion must never release a new command or grant its lease.
            guard self.commandSequence == sequence, self.inFlightCommand == name else {
                Log.recordMetric("g2 stale completion seq=\(sequence) command=\(name)")
                return
            }
            self.inFlightCommand = nil
            self.inFlightPlainImage = false
            if name == "updateImage", let oldest = self.pendingText.values.map(\.queuedAt).min() {
                let waitMs = Int((ProcessInfo.processInfo.systemUptime - oldest) * 1000)
                Log.recordMetric("g2 image end seq=\(sequence) pendingText=\(self.pendingText.count) oldestTextMs=\(waitMs)")
            }
            let finishedAt = Date()
            let durationMs = max(0, Int(((ProcessInfo.processInfo.systemUptime - startedAt) * 1000.0).rounded()))
            switch result {
            case .success(let ack):
                if pageCommand {
                    Log.recordMetric("g2 page ack seq=\(sequence) epoch=\(epochAtSend) command=\(name) ms=\(durationMs)")
                }
                if name == "updateImage", let retries = ack["retries"] as? Int, retries > 0 {
                    Log.recordMetric("g2 image recovered seq=\(sequence) sdkRetries=\(retries) ms=\(durationMs)")
                }
                self.currentBusyRetries = 0
                if name == "audioControl" {
                    self.currentAudioNotReadyRetries = 0
                }
                self.onCommandMetric?(G2CommandTimingMetric(
                    command: name,
                    detail: detail,
                    payloadBytes: payloadBytes,
                    durationMs: durationMs,
                    retries: retriesSoFar,
                    audioActive: audioAtSend,
                    succeeded: true,
                    errorSummary: nil,
                    at: finishedAt
                ))
                onComplete?(result)
                self.pump()
            case .failure(let err):
                Log.recordMetric("g2 ble failed seq=\(sequence) epoch=\(epochAtSend) command=\(name) error=\(err.rawValue)"
                    + " ms=\(durationMs)" + (pageCommand ? "" : " bytes=\(payloadBytes)")
                    + " hostRetries=\(retriesSoFar) audio=\(audioAtSend)")
                self.onCommandMetric?(G2CommandTimingMetric(
                    command: name,
                    detail: detail,
                    payloadBytes: payloadBytes,
                    durationMs: durationMs,
                    retries: retriesSoFar,
                    audioActive: audioAtSend,
                    succeeded: false,
                    errorSummary: err.rawValue,
                    at: finishedAt
                ))
                // Busy refused B before it could replace A. A newer request
                // owns this slot. Retire B before callbacks can enqueue more.
                if err == .busy, self.ready, self.hasPageLease, self.pageEpoch == epochAtSend,
                   let old = pendingImagePatch, let newer = self.pendingImages[old.containerId],
                   newer.epoch == epochAtSend {
                    self.inFlightImages.removeValue(forKey: old.containerId)
                    self.currentBusyRetries = 0
                    let unchanged = self.lastSentImages[old.containerId] == newer.data
                    if unchanged { self.pendingImages.removeValue(forKey: old.containerId) }
                    old.onResult?(.failure(.cancelled))
                    if unchanged {
                        if self.pageEpoch == epochAtSend && self.hasPageLease {
                            newer.onResult?(.success(["unchanged": true]))
                        } else {
                            newer.onResult?(.failure(.cancelled))
                        }
                    }
                    self.pump()
                    return
                }
                if err == .busy, name == "updateText", let id = parameters["containerId"] as? Int,
                   self.pendingText[id] != nil {
                    self.currentBusyRetries = 0
                    onComplete?(.failure(.cancelled))
                    self.pump()
                    return
                }
                // A close can be queued while the SDK is still deciding whether
                // to accept the old page command. Never requeue it past shutdown.
                let closing = self.pendingLifecycle.contains { $0.name == "shutdownPage" }
                let isRetryableOp = ["updateText", "updateImage", "audioControl", "imuControl", "createPage", "rebuildPage", "shutdownPage", "menuSubitemResponse"].contains(name)
                if err == .busy, !imagePause, !closing, self.hasPageLease,
                   self.currentBusyRetries < Self.maxBusyRetries,
                   self.ready,
                   isRetryableOp,
                   epochAtSend == self.pageEpoch {
                    if name == "updateImage", let cid = parameters["containerId"] as? Int {
                        self.inFlightImages.removeValue(forKey: cid)
                    }
                    self.currentBusyRetries += 1
                    self.requeueOnBusy(name: name, parameters: parameters, onDone: onDone, pendingImagePatch: pendingImagePatch)
                    self.schedulePump(after: Self.backoffDelay(attempt: self.currentBusyRetries))
                } else if !closing, name == "audioControl",
                          (parameters["enabled"] as? Bool) == true,
                          err == .notReady,
                          self.currentAudioNotReadyRetries < Self.maxAudioNotReadyRetries,
                          self.ready,
                          self.isPageActive,
                          epochAtSend == self.pageEpoch {
                    self.currentAudioNotReadyRetries += 1
                    self.requeueOnBusy(name: name, parameters: parameters, onDone: onDone, pendingImagePatch: pendingImagePatch)
                    self.schedulePump(after: min(0.25, Self.backoffDelay(attempt: self.currentAudioNotReadyRetries)))
                } else {
                    self.currentBusyRetries = 0
                    if name == "audioControl" {
                        self.currentAudioNotReadyRetries = 0
                    }
                    onComplete?(result)
                    self.pump()
                }
            }
        }
    }

    private func requeueOnBusy(
        name: String,
        parameters: [String: Any],
        onDone: ((Result<[String: Any], EnterpriseCommandError>) -> Void)? = nil,
        pendingImagePatch: PendingImagePatch? = nil
    ) {
        if name == "createPage" || name == "rebuildPage" || name == "shutdownPage" {
            pendingLifecycle.insert(PendingLifecycleOp(name: name, parameters: parameters, onDone: onDone), at: 0)
        } else if name == "updateText",
           let id = parameters["containerId"] as? Int,
           let cname = parameters["containerName"] as? String,
           let content = parameters["content"] as? String,
           pendingText[id] == nil {
            pendingText[id] = PendingTextPatch(
                containerId: id,
                containerName: cname,
                content: content,
                textColor: parameters["textColor"] as? Int,
                epoch: pageEpoch,
                onResult: onDone
            )
        } else if name == "updateImage",
                  let id = parameters["containerId"] as? Int,
                  pendingImages[id] == nil {
            if let orig = pendingImagePatch {
                pendingImages[id] = orig
            } else if let cname = parameters["containerName"] as? String,
                      let data = parameters["data"] as? Data {
                pendingImages[id] = PendingImagePatch(
                    containerId: id,
                    containerName: cname,
                    data: data,
                    epoch: pageEpoch,
                    onResult: onDone
                )
            }
        } else if name == "audioControl",
                  let enabled = parameters["enabled"] as? Bool,
                  pendingAudioEnabled == nil {
            pendingAudioEnabled = enabled
            pendingAudioForceSend = true
        } else if name == "imuControl",
                  let enabled = parameters["enabled"] as? Bool,
                  pendingImuControl == nil {
            let freq = (parameters["reportFrequency"] as? Int) ?? 100
            pendingImuControl = (enabled: enabled, reportFrequency: freq)
        } else if name == "menuSubitemResponse",
                  let parent = parameters["parentItemId"] as? Int,
                  let sub = parameters["subItemId"] as? Int,
                  !pendingMenuResponses.contains(where: { $0.parentItemId == parent }) {
            pendingMenuResponses.insert(PendingMenuSubitemOp(
                parentItemId: parent,
                subItemId: sub,
                status: (parameters["status"] as? Int) ?? 0,
                epoch: pageEpoch
            ), at: 0)
        }
    }

    private func schedulePump(after delay: TimeInterval) {
        retryWork?.cancel()
        let work = DispatchWorkItem { [weak self] in
            self?.pump()
        }
        retryWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + max(0.01, delay), execute: work)
    }
}

// MARK: - Enterprise G2 Session Manager

@MainActor
final class EnterpriseG2SessionManager: ObservableObject {
    static let namespace = "com.joat.brain"

    typealias SDKFactory = (
        _ namespace: String,
        _ licenseData: Data,
        _ autoReconnect: Bool,
        _ onEvent: @escaping (EnterpriseConnectionEvent) -> Void,
        _ onBusinessEvent: @escaping (EnterpriseBusinessFrameEvent) -> Void,
        _ onEvenHubEvent: @escaping (EnterpriseHubEvent) -> Void,
        _ onOtaEvent: @escaping (EnterpriseOtaProgressEvent) -> Void
    ) throws -> G2NativeSDKProtocol

    struct CandidateDevice: Identifiable, Equatable {
        let serialNumber: String
        var leftEndpoint: UUID?
        var rightEndpoint: UUID?
        var isLicensed: Bool

        var id: String { serialNumber }
        var hasBothSides: Bool { leftEndpoint != nil && rightEndpoint != nil && leftEndpoint != rightEndpoint }
    }

    @Published private(set) var licenseSummary: EnterpriseLicenseSummary?
    @Published private(set) var lastError: String?
    @Published private(set) var scanning = false
    @Published private(set) var candidates: [CandidateDevice] = []
    @Published private(set) var leftPhase: EnterpriseConnectionPhase = .disconnected
    @Published private(set) var rightPhase: EnterpriseConnectionPhase = .disconnected
    @Published private(set) var overallPhase: EnterpriseConnectionPhase = .disconnected
    @Published private(set) var readySerialNumber: String?
    @Published private(set) var heartbeatCount: UInt32 = 0
    @Published private(set) var ringGestureCount = 0
    @Published private(set) var lastPageTimeoutAt: Date?
    @Published private(set) var pageResumedAt: Date?
    @Published private(set) var lastRingEventAt: Date?
    @Published private(set) var lastControlInput: String?
    @Published private(set) var restartingControls = false
    @Published private(set) var lastSpeakerRole = "-"
    @Published private(set) var bluetoothState: EnterpriseBluetoothState = .unknown
    @Published private(set) var systemBluetooth = EnterpriseSystemBluetoothSnapshot()
    @Published private(set) var lastClockSyncAt: Date?
    @Published private(set) var clockDriftDetected = false
    @Published private(set) var otaEvent: EnterpriseOtaProgressEvent?
    @Published private(set) var lastImageMetric: G2ImageTransferMetric?
    @Published private(set) var imageUploadCount = 0
    @Published private(set) var imageFailureCount = 0
    @Published private(set) var lastPageRttMs: Int?
    @Published private(set) var lastTextRttMs: Int?
    @Published private(set) var avgTextRttMs: Int?
    @Published private(set) var avgImageRttMs: Int?
    @Published private(set) var lastGestureToAckMs: Int?
    @Published private(set) var busyCollisionCount = 0
    @Published private(set) var totalBleCommands = 0

    /// Non-published audio direction updated silently per frame so SwiftUI does not
    /// re-render `HomeView` / sheets 10-50 times per second during glasses speech.
    private(set) var lastAudioDirection: Int?

    let licenseStore: EnterpriseLicenseStore
    let scheduler = G2CommandScheduler()

    var onPairReady: ((_ serialNumber: String) -> Void)?
    var onPairDisconnected: (() -> Void)?
    var onRestoreWorkspace: (() -> Void)?
    var onHubEvent: ((EnterpriseHubEvent) -> Void)?
    var onBusinessEvent: ((EnterpriseBusinessFrameEvent) -> Void)?
    var onAudioPCM: ((_ pcmData: Data, _ speakerRole: String, _ direction: Int?) -> Void)?
    var onTransportWakeActivity: (() -> Void)?
    /// `true` when the phone must be opened to get the glasses back, `false` once they are back.
    var onNeedsForeground: ((Bool) -> Void)?
    private var reportedNeedsForeground = false
    /// Glasses left in their case must not cause a notice.
    private var hasBeenReady = false

    /// Connected means the SDK's whole-pair ready (`side == nil`). Even's guide: "A temple's READY is
    /// insufficient; nil side is whole-pair READY." The per-temple phases are for display only.
    var hasAuthenticatedPair: Bool { readySerialNumber != nil }
    var isReady: Bool { hasAuthenticatedPair && !readySyncInFlight && !closingPageForDeviceWork }
    var hasActiveOtaOperation: Bool { activeOtaOperationId != nil }

    /// Minimum interval before repeating automatic `0x80` `syncTime` across transient BLE reconnects
    /// when no timezone or system-clock drift was detected. Initial connect (`lastClockSyncAt == nil`)
    /// and any reconnect with `clockDriftDetected == true` ALWAYS sync immediately.
    static let minAutoClockResyncInterval: TimeInterval = 30 * 60

    private static let nonRetryableFailures: Set<String> = [
        "proofNotFound",
        "authorizationMalformedResult",
        "authorizationSerialMismatch",
        "authorizationSignatureRejected",
        "businessAuthorizationViolation",
        "bluetoothUnavailable",
    ]

    static let otaInProgressMessage = "A firmware update is running. Use Cancel OTA if you need to stop it."
    static let serviceMissingMessage = "JOAT could not find the Enterprise service. Keep both temples open and nearby, then tap Connect. If this continues, check that the glasses have Enterprise-compatible firmware."
    /// Failed service discovery reports the same error as old firmware, so a pair that has
    /// worked before gets a few tries before reconnecting stops.
    static let serviceMissingRetryLimit = 3

    static let findingBothSidesMessage = "Looking for both sides of your glasses. Take them out of the case and keep them near the phone."

    /// One side answers and the other is silent. Even's advice for that is power, and "check whether
    /// another phone/app holds them".
    static func findingMessage(found: Set<EnterpriseTempleSide>) -> String {
        guard found.count == 1, let side = found.first else { return findingBothSidesMessage }
        let missing: EnterpriseTempleSide = side == .left ? .right : .left
        return "Found the \(side.rawValue) side of your glasses, still looking for the \(missing.rawValue) side. Check that it has power, and that no other phone or app is connected to it."
    }

    /// What iOS still has connected once JOAT has let go. Apple's Accessory Design Guidelines 57.12.4: "The
    /// device will maintain a connection to an accessory as long as it is paired and uses one of the
    /// available services." No API tells which service or app it is.
    static func heldByPhoneMessage(_ snapshot: EnterpriseSystemBluetoothSnapshot) -> String? {
        let sides: String
        switch (snapshot.leftConnectedInIOS, snapshot.rightConnectedInIOS) {
        case (false, false): return nil
        case (true, true): sides = "both sides"
        case (true, false): sides = "the left side"
        case (false, true): sides = "the right side"
        }
        return "JOAT is not connected. Your iPhone itself, or another app, still has \(sides) of your glasses connected."
    }

    /// The guide's advice for `deviceNotSeen`: scan again, both temples powered, and check whether
    /// another phone or app holds them.
    static let notSeenMessage = "Your phone could not find both sides of your glasses. Take them out of the case, and check that no other phone or app is connected to them."
    /// The guide: left temple first, then right, each with up to 30 seconds for the iPhone's
    /// pairing question. "Keep the host's pairing flow open until the SDK reports whole-pair READY."
    static let firstPairingHint = "If your iPhone asks to pair, tap Pair. It can ask once for each side, left first. Keep JOAT open until both sides are ready."

    /// Wait before asking the SDK for the pair again. Even's guide gives no retry interval.
    static func autoReconnectBackoffDelay(attempt: Int) -> TimeInterval {
        let table: [TimeInterval] = [1.2, 2.5, 5.0, 10.0, 20.0]
        return table[min(max(0, attempt - 1), table.count - 1)]
    }

    private let settings: JOATSettings
    private let sdkFactory: SDKFactory
    private let hasInjectedSDKFactory: Bool
    private let foregroundActiveProvider: () -> Bool
    private let preConnectDiscoveryTimeout: TimeInterval
    private let scheduleConnectionWork: (TimeInterval, DispatchWorkItem) -> Void
    private var sdk: G2NativeSDKProtocol?
    private var sessionOwnerEpoch: UInt64 = 0
    private var latestSessionGeneration: UInt64 = 0
    private var retiredPair: (serial: String, generation: UInt64)?
    private var blockedAutoConnectSerial: String?
    private var discoveredBySerial: [String: [EnterpriseTempleSide: UUID]] = [:]
    /// Temples this SDK instance has discovered since Bluetooth last came on. The iOS guide:
    /// "`connectG2(serialNumber:)` needs both temples in this SDK instance's discovery cache."
    private var sdkCachedSidesBySerial: [String: [EnterpriseTempleSide: UUID]] = [:]
    private var cachedAdmissionSerial: String?
    // A rejected UUID lookup says nothing about the SDK's advertisements.
    // A locked fallback expires on the first new sighting or radio reset.
    private var lockedCacheSerial: String?
    private var rejectedDiscoverySerials = Set<String>()

    private func resetDiscovery() {
        sdkCachedSidesBySerial.removeAll()
        discoveredBySerial.removeAll()
        cachedAdmissionSerial = nil
        lockedCacheSerial = nil
        rejectedDiscoverySerials.removeAll()
        rebuildCandidates()
    }
    private var readySessionGeneration: UInt64?
    private var hubPageID: UInt32?
    // beta.17 G2EvenHubSession.allocateOperation is process-wide, even across SDK replacement.
    private var lastHubPageOperation: UInt64 = 0
    private var readySyncInFlight = false
    private var clockSyncQueued = false
    /// JOAT's page is being closed for a clock sync or a firmware update. No feature may open one.
    private var closingPageForDeviceWork = false
    /// Published so Settings can lock its connection buttons for the length of an update.
    @Published private var activeOtaOperationId: Int64?
    /// The glasses reconnected during an update; finish the ready steps once it ends.
    private var readyDeferredForOta = false
    private var serviceMissingFailureCount = 0
    private var autoConnectAttempted = false
    /// The page is being closed before both temples are let go.
    @Published private(set) var isDisconnecting = false
    private var disconnectLimitWork: DispatchWorkItem?
    /// The SDK gives each command 3 s: one for what it is sending now, one for the close.
    static let closeBeforeDisconnectLimit: TimeInterval = 6.5
    // Disconnect holds for this launch until Connect or re-enabling auto-connect.
    private(set) var manuallyDisconnected = false
    private var pendingAutoConnectSerial: String?
    private var desiredAutoReconnectSerial: String?
    private var preConnectDiscoverySerial: String?
    private var preConnectDiscoveryWork: DispatchWorkItem?
    private var autoReconnectWork: DispatchWorkItem?
    private var autoReconnectFailureCount = 0

    // Keep this separate from timer backoff, which resets on foreground. Only
    // an active app can ask the SDK to retrieve the two bound UUIDs again.
    struct EndpointRecovery {
        private var serial = ""
        private var failures = 0

        mutating func failed(_ serial: String, reason: String?) {
            if self.serial != serial { self = Self(); self.serial = serial }
            switch reason {
            case "connectionFailed", "authorizationNotificationFailed": failures += 1
            case "deviceNotSeen": failures = 0
            default: break
            }
        }

        func needsLookup(_ target: String) -> Bool { target == serial && failures >= 2 }
    }
    private var endpointRecovery = EndpointRecovery()

    // "busy" alone cannot distinguish a live session from a draining cancellation.
    // Track the failed handshake AND the subsequent whole-pair retirement before
    // considering a fresh SDK owner. Allow one replacement per outage.
    struct AdmissionRecovery {
        private var failed: String?
        private var retired: String?
        private var replaced = false
        private(set) var attempts = 0

        mutating func noteFailure(_ serial: String) {
            failed = serial
            retired = nil
            attempts = 0
        }

        mutating func noteRetirement(_ serial: String) {
            if failed == serial { retired = serial }
        }

        mutating func progressed() {
            failed = nil
            retired = nil
            attempts = 0
        }

        mutating func retryDelay() -> TimeInterval {
            attempts = min(6, attempts + 1)
            return [1.35, 2.5, 5, 10, 20, 32][attempts - 1]
        }

        mutating func claimReplacement(for serial: String) -> Bool {
            guard !replaced, !serial.isEmpty, retired == serial, attempts >= 5 else { return false }
            replaced = true
            progressed()
            return true
        }
    }

    private var admission = AdmissionRecovery()
    /// The SDK is holding a connect call until the app is in front, and continues it by itself.
    private var sdkHoldsForegroundRequest = false
    /// The last attempt ended in `failed`. After that the SDK does not try again by itself.
    private var attemptFailed = false
    /// When the SDK said it would bring the pair back itself: after a drop, or after `retrying`.
    private var sdkRetryingSince: Date?
    /// The SDK's longest wait before an attempt is 30 s (`G2ReconnectBackoff`).
    private static let sdkRetryWindow: TimeInterval = 35
    private var sdkIsRetrying: Bool {
        sdkRetryingSince.map { Date().timeIntervalSince($0) < Self.sdkRetryWindow } ?? false
    }
    /// The glasses being connected, or connected last.
    private var connectingSerial: String?
    private var readySince: Date?
    private var lastClockSyncOffsetMinutes: Int?
    private var lastPublishedSpeakerRoleAt: Date = .distantPast
    private var recentTextRttSamples: [Int] = []
    private var recentImageRttSamples: [Int] = []
    private var activeAudioEndpointID: UUID?
    private var lastAudioEndpointPacketAt: Date = .distantPast
    private var driftObservers: [NSObjectProtocol] = []
    private var settingsCancellables: Set<AnyCancellable> = []
    #if canImport(CoreBluetooth)
    private var bluetoothMonitor: PassiveBluetoothPowerMonitor?
    #endif

    /// True iff the live `EvenDevicesG2SDK` instance holds both `.left` and `.right` `CBPeripheral`
    /// advertisements in its in-memory `candidates` map (`EvenDevicesG2SDK.swift:491, 795`).
    func sdkHasCachedPeripherals(for serialNumber: String) -> Bool {
        if !isForegroundActive && lockedCacheSerial == serialNumber { return true }
        guard let sides = sdkCachedSidesBySerial[serialNumber],
              let left = sides[.left], let right = sides[.right] else { return false }
        return left != right
    }

    /// True while a connection attempt or the search for both temples is running. The SDK answers
    /// `busy` to a second `connectG2`, so nothing may start one during this time.
    var isConnectInProgressOrRetrying: Bool {
        if readySyncInFlight || preConnectDiscoverySerial != nil || sdkHoldsForegroundRequest || sdkIsRetrying { return true }
        let activePhases: Set<EnterpriseConnectionPhase> = [
            .connecting, .enterpriseAuthorizing, .businessAuthenticating, .retrying,
        ]
        return activePhases.contains(overallPhase)
            || activePhases.contains(leftPhase)
            || activePhases.contains(rightPhase)
    }

    /// Glasses are saved once both sides have connected. Only a pair that never has can still get
    /// the iPhone's pairing question; putting paired glasses back on is an ordinary reconnect.
    var isFirstPairing: Bool {
        guard isConnectInProgressOrRetrying, let serial = connectingSerial else { return false }
        return settings.enterprise.savedPair(for: serial) == nil
    }

    init(
        licenseStore: EnterpriseLicenseStore = EnterpriseLicenseStore(),
        settings: JOATSettings = .shared,
        sdkFactory: SDKFactory? = nil,
        initialBluetoothState: EnterpriseBluetoothState? = nil,
        foregroundActiveProvider: (() -> Bool)? = nil,
        preConnectDiscoveryTimeout: TimeInterval? = nil,
        scheduleConnectionWork: @escaping (TimeInterval, DispatchWorkItem) -> Void = { delay, work in
            DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
        }
    ) {
        self.scheduleConnectionWork = scheduleConnectionWork
        self.licenseStore = licenseStore
        self.settings = settings
        self.hasInjectedSDKFactory = (sdkFactory != nil)
        // How long to look for both temples before using the saved pair instead. The search ends as
        // soon as both are found. An incomplete first scan returns control to the wearer.
        self.preConnectDiscoveryTimeout = preConnectDiscoveryTimeout ?? (sdkFactory == nil ? 2.60 : 0.0)
        self.foregroundActiveProvider = foregroundActiveProvider ?? {
            #if canImport(UIKit)
            guard Bundle.main.bundleIdentifier != nil else { return true }
            return UIApplication.shared.applicationState == .active
            #else
            return true
            #endif
        }
        if let sdkFactory {
            self.sdkFactory = sdkFactory
        } else {
            self.sdkFactory = { ns, data, autoReconnect, onEv, onBiz, onHub, onOta in
                #if canImport(EvenDevicesSDK)
                return try RealEvenDevicesG2Adapter(
                    namespace: ns,
                    licenseData: data,
                    autoReconnect: autoReconnect,
                    onEvent: onEv,
                    onBusinessEvent: onBiz,
                    onEvenHubEvent: onHub,
                    onOtaEvent: onOta
                )
                #else
                _ = (ns, data, autoReconnect, onEv, onBiz, onHub, onOta)
                throw EnterpriseCommandError.notReady
                #endif
            }
        }
        if let initialBluetoothState {
            self.bluetoothState = initialBluetoothState
        }
        self.licenseSummary = licenseStore.currentSummary()
        self.scheduler.onImageTransferMetric = { [weak self] metric in
            guard let self else { return }
            self.lastImageMetric = metric
            if metric.succeeded {
                self.imageUploadCount += 1
                self.recentImageRttSamples.append(metric.durationMs)
                if self.recentImageRttSamples.count > 16 {
                    self.recentImageRttSamples.removeFirst(self.recentImageRttSamples.count - 16)
                }
                let sum = self.recentImageRttSamples.reduce(0, +)
                self.avgImageRttMs = sum / max(1, self.recentImageRttSamples.count)
            } else {
                self.imageFailureCount += 1
            }
            Log.recordMetric("g2 img \(metric.containerName) seq=\(self.scheduler.commandSequence) bytes=\(metric.bytes) blocks=\(metric.blocks) ms=\(metric.durationMs) ok=\(metric.succeeded)\(metric.errorSummary.map { " err=\($0)" } ?? "")")
        }
        self.scheduler.onCommandMetric = { [weak self] metric in
            guard let self else { return }
            self.totalBleCommands += 1
            if !metric.succeeded, metric.errorSummary == EnterpriseCommandError.busy.rawValue {
                self.busyCollisionCount += 1
            }
            if metric.succeeded {
                switch metric.command {
                case "createPage", "rebuildPage":
                    self.lastPageRttMs = metric.durationMs
                    Log.recordMetric("g2 ble \(metric.command) rtt=\(metric.durationMs)ms audio=\(metric.audioActive ? "on" : "off") retries=\(metric.retries)")
                case "updateText":
                    self.lastTextRttMs = metric.durationMs
                    self.recentTextRttSamples.append(metric.durationMs)
                    if self.recentTextRttSamples.count > 16 {
                        self.recentTextRttSamples.removeFirst(self.recentTextRttSamples.count - 16)
                    }
                    let sum = self.recentTextRttSamples.reduce(0, +)
                    self.avgTextRttMs = sum / max(1, self.recentTextRttSamples.count)
                default:
                    break
                }
            }
        }
        self.scheduler.executor = { [weak self] name, params, completion in
            // The SDK refuses page commands while it owns the link for an update.
            guard let self, let sdk = self.sdk, self.hasAuthenticatedPair, !self.readySyncInFlight,
                  self.activeOtaOperationId == nil else {
                completion(.failure(.notReady))
                return
            }
            sdk.executeEvenHubCommand(name: name, parameters: params, completion: completion)
        }
        installSystemObservers()
        installSettingsObservers()
    }

    func reportUIError(_ message: String) {
        let trimmed = message.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        lastError = trimmed
    }

    private func cancelReconnectTimers(cancelPreConnect: Bool = true) {
        cancelReconnectWork()
        if cancelPreConnect {
            preConnectDiscoveryWork?.cancel()
            preConnectDiscoveryWork = nil
            preConnectDiscoverySerial = nil
        }
    }

    private func cancelReconnectWork() {
        guard let work = autoReconnectWork else { return }
        work.cancel()
        autoReconnectWork = nil
        stopRetryScan()
    }

    /// The guide: "Stop scanning when no longer needed." Ends the scan a retry started, never one
    /// the wearer started or one still looking for both temples.
    private func stopRetryScan() {
        guard !scanning, preConnectDiscoverySerial == nil else { return }
        sdk?.stopScan()
    }

    private func installSettingsObservers() {
        settings.enterprise.$autoConnectSavedPair
            .dropFirst()
            .sink { [weak self] enabled in
                guard let self else { return }
                if !enabled {
                    self.pendingAutoConnectSerial = nil
                    self.desiredAutoReconnectSerial = nil
                    self.autoReconnectFailureCount = 0
                    self.endpointRecovery = EndpointRecovery()
                    if self.reportedNeedsForeground {
                        self.reportedNeedsForeground = false
                        self.onNeedsForeground?(false)
                    }
                    self.cancelReconnectTimers(cancelPreConnect: false)
                    self.cancelSDKRecovery()
                } else if self.desiredAutoReconnectSerial == nil {
                    self.manuallyDisconnected = false
                    self.blockedAutoConnectSerial = nil
                    self.desiredAutoReconnectSerial = self.readySerialNumber ?? self.preferredSavedPair()?.serialNumber
                }
            }
            .store(in: &settingsCancellables)
    }

    deinit {
        for observer in driftObservers {
            NotificationCenter.default.removeObserver(observer)
        }
    }

    /// Updates observed CoreBluetooth power state and automatically drains any
    /// cold-launch or post-reset saved-pair connect deferred while Bluetooth was unavailable.
    func notifyBluetoothState(_ state: EnterpriseBluetoothState) {
        if bluetoothState != state {
            Log.recordMetric("g2 power from=\(bluetoothState.rawValue) to=\(state.rawValue) \(linkTrace)")
            bluetoothState = state
            if state != .poweredOn { systemBluetooth = EnterpriseSystemBluetoothSnapshot() }
        }
        if state != .poweredOn && state != .unknown {
            // `EvenDevicesG2SDK.swift:768` clears `candidates.removeAll()` whenever CoreBluetooth
            // leaves `.poweredOn` (excluding initial `.unknown`). Mirror that boundary exactly so
            // background reconnect never assumes stale `candidates` survived a Bluetooth reset.
            resetDiscovery()
            endpointRecovery = EndpointRecovery()
            sdkHoldsForegroundRequest = false
            admission = AdmissionRecovery()
            // Only the preliminary scan owns this provisional phase. Before connectG2
            // there is no native session to emit disconnected on a power transition.
            let interruptedScan = preConnectDiscoverySerial
            cancelReconnectTimers(cancelPreConnect: true)
            if let interruptedScan {
                stopScan()
                if overallPhase == .connecting { overallPhase = .disconnected }
                pendingAutoConnectSerial = interruptedScan
            }
            if !manuallyDisconnected, settings.enterprise.autoConnectSavedPair,
               let target = interruptedScan ?? readySerialNumber ?? automaticTarget {
                desiredAutoReconnectSerial = target
                pendingAutoConnectSerial = target
            }
        }
        guard !manuallyDisconnected else { return }
        switch state {
        case .poweredOn:
            // The SDK reconnects a pair it lost with Bluetooth as soon as Bluetooth is back.
            if sdkRetryingSince != nil { sdkRetryingSince = Date() }
            refreshSystemBluetoothSnapshot()
            if lastError == EnterpriseBluetoothState.poweredOff.humanDescription
                || lastError == EnterpriseBluetoothState.unauthorized.humanDescription
                || lastError == "G2 pair: bluetoothUnavailable" {
                lastError = nil
            }
            let candidate = pendingAutoConnectSerial ?? (!hasAuthenticatedPair && !isReady && settings.enterprise.autoConnectSavedPair ? desiredAutoReconnectSerial : nil)
            if let pending = candidate, !hasAuthenticatedPair, !isReady, !isConnectInProgressOrRetrying {
                if isForegroundActive || sdkHasCachedPeripherals(for: pending) {
                    pendingAutoConnectSerial = nil
                    connect(serialNumber: pending)
                } else {
                    pendingAutoConnectSerial = pending
                }
            }
        case .poweredOff, .unauthorized, .unsupported:
            if !isReady {
                lastError = state.humanDescription
            }
        case .unknown, .resetting:
            break
        }
    }

    func handleAppDidBecomeActive() {
        refreshSystemBluetoothSnapshot()
        checkClockDrift()
        guard !manuallyDisconnected, bluetoothState == .poweredOn, activeOtaOperationId == nil, !hasAuthenticatedPair, !isReady else { return }
        // "Foreground the app to continue": a call the SDK is holding continues by itself.
        guard !isConnectInProgressOrRetrying else { return }
        let target = pendingAutoConnectSerial
            ?? (settings.enterprise.autoConnectSavedPair ? automaticTarget : nil)
        guard let serial = target, !serial.isEmpty else { return }
        pendingAutoConnectSerial = nil
        autoReconnectFailureCount = 0
        connect(serialNumber: serial)
    }

    enum LinkCheck: String {
        /// Nothing to do: no pair wanted, Bluetooth off, or an update is running.
        case idle
        case connected
        case reconnecting
        /// iOS only lets a locked phone reconnect to glasses it has seen since Bluetooth came on.
        case needsForeground
    }

    /// Finds a dropped link that nothing is retrying and starts a reconnect. Runs every 15 s,
    /// when the app goes to the background, and from the background refresh task.
    @discardableResult
    func checkLink(reason: String) -> LinkCheck {
        checkClockDrift()
        if hasAuthenticatedPair || isReady || readySyncInFlight {
            return .connected
        }
        // `desired` is cleared by Disconnect and by permanent licence errors; leave those alone.
        guard settings.enterprise.autoConnectSavedPair,
              activeOtaOperationId == nil,
              sdk != nil,
              bluetoothState == .poweredOn,
              let serial = desiredAutoReconnectSerial ?? pendingAutoConnectSerial, !serial.isEmpty else {
            return .idle
        }
        if autoReconnectWork != nil { return .reconnecting }
        let foreground = isForegroundActive
        if !foreground, takeOverHeldRequest(serialNumber: serial) { return .reconnecting }
        if !foreground, !sdkHasCachedPeripherals(for: serial) {
            guard sdkHoldsForegroundRequest || !isConnectInProgressOrRetrying else { return .reconnecting }
            pendingAutoConnectSerial = serial
            if hasBeenReady && !reportedNeedsForeground {
                reportedNeedsForeground = true
                Log.recordMetric("enterprise g2 link down, phone must be opened to reconnect (\(reason))")
                onNeedsForeground?(true)
            }
            return .needsForeground
        }
        if isConnectInProgressOrRetrying { return .reconnecting }
        Log.recordMetric("enterprise g2 link down, reconnecting (\(reason), app=\(foreground ? "front" : "background"))")
        scheduleReconnect(serialNumber: serial, delay: 0.05)
        return .reconnecting
    }

    func checkClockDrift(now: Date = Date()) {
        guard isReady else { return }
        let currentOffset = TimeZone.current.secondsFromGMT(for: now) / 60
        let offsetChanged = lastClockSyncOffsetMinutes != nil && lastClockSyncOffsetMinutes != currentOffset
        let staleSync = lastClockSyncAt.map { now.timeIntervalSince($0) >= 6 * 3600 } ?? false
        if (offsetChanged || staleSync) && !clockDriftDetected {
            clockDriftDetected = true
            Log.recordMetric("enterprise g2 clock drift detected (offsetChanged=\(offsetChanged), stale=\(staleSync))")
        }
    }

    private var isForegroundActive: Bool {
        foregroundActiveProvider()
    }

    private func installSystemObservers() {
        let nc = NotificationCenter.default
        driftObservers.append(nc.addObserver(
            forName: .NSSystemTimeZoneDidChange,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in self?.checkClockDrift() }
        })
        #if canImport(UIKit)
        driftObservers.append(nc.addObserver(
            forName: UIApplication.significantTimeChangeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self else { return }
                if self.isReady && !self.clockDriftDetected {
                    self.clockDriftDetected = true
                }
            }
        })
        driftObservers.append(nc.addObserver(
            forName: UIApplication.didBecomeActiveNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in self?.handleAppDidBecomeActive() }
        })
        #endif
    }

    private func startBluetoothMonitorIfNeeded() {
        #if canImport(CoreBluetooth)
        guard !hasInjectedSDKFactory, Bundle.main.bundleIdentifier != nil, bluetoothMonitor == nil else { return }
        bluetoothMonitor = PassiveBluetoothPowerMonitor { [weak self] state in
            self?.notifyBluetoothState(state)
        }
        bluetoothMonitor?.onNotificationAccessChanged = { [weak self] in
            self?.refreshSystemBluetoothSnapshot()
        }
        #endif
    }

    func bootIfPossible() {
        reloadLicenseSummary()
        startBluetoothMonitorIfNeeded()
        guard let data = licenseStore.loadRawData() else { return }
        if sdk == nil {
            do {
                try initializeSDK(with: data)
            } catch {
                lastError = error.localizedDescription
                return
            }
        }
        if !manuallyDisconnected, !autoConnectAttempted,
           settings.enterprise.autoConnectSavedPair,
           !isReady,
           let saved = preferredSavedPair(), saved.serialNumber != blockedAutoConnectSerial {
            autoConnectAttempted = true
            desiredAutoReconnectSerial = saved.serialNumber
            // EvenDevicesG2SDK creates a fresh CBCentralManager starting in `.unknown`.
            // Calling connectG2 before `.poweredOn` (or while backgrounded) immediately
            // emits `.failed(.bluetoothUnavailable)` / `.waitingForForeground`. Defer until
            // CoreBluetooth is `.poweredOn` and the app is foreground `.active`.
            if bluetoothState == .poweredOn && isForegroundActive {
                connectSavedPair(saved)
            } else {
                pendingAutoConnectSerial = saved.serialNumber
                if bluetoothState == .poweredOff || bluetoothState == .unauthorized {
                    lastError = bluetoothState.humanDescription
                }
            }
        }
    }

    func reloadLicenseSummary() {
        licenseSummary = licenseStore.currentSummary()
        rebuildCandidates()
    }

    @discardableResult
    func importLicenseJSON(_ data: Data) throws -> EnterpriseLicenseSummary {
        let summary = try licenseStore.saveImportedLicense(jsonData: data)
        licenseSummary = summary
        if summary.matchesExpectedBundleID { blockedAutoConnectSerial = nil }
        lastError = summary.matchesExpectedBundleID
            ? nil
            : "License app_id '\(summary.appID)' does not match '\(EnterpriseLicenseStore.expectedBundleID)'."
        if let sdk {
            try? sdk.updateLicensesData(data)
        } else {
            try? initializeSDK(with: data)
        }
        rebuildCandidates()
        return summary
    }

    func startScan() {
        lastError = nil
        if sdk == nil {
            guard let data = licenseStore.loadRawData() else {
                lastError = "Import your com.joat.brain.licenses.json file first."
                return
            }
            do {
                try initializeSDK(with: data)
            } catch {
                lastError = error.localizedDescription
                return
            }
        }
        scanning = true
        sdk?.scan()
    }

    func stopScan() {
        scanning = false
        sdk?.stopScan()
    }

    func connect(serialNumber: String) {
        guard activeOtaOperationId == nil else {
            lastError = Self.otaInProgressMessage
            return
        }
        if isDisconnecting { letGoOfPair() }
        if readySerialNumber == serialNumber {
            pendingAutoConnectSerial = nil
            cancelReconnectTimers(cancelPreConnect: true)
            if lastError?.contains(": busy") == true {
                lastError = nil
            }
            if overallPhase != .ready {
                overallPhase = .ready
            }
            return
        }
        // Pair switching uses the explicit Disconnect action, including during authentication.
        guard !hasAuthenticatedPair, !isConnectInProgressOrRetrying else { return }
        manuallyDisconnected = false
        if blockedAutoConnectSerial == serialNumber { blockedAutoConnectSerial = nil }
        lastError = nil
        connectingSerial = serialNumber
        cancelReconnectTimers(cancelPreConnect: true)
        if settings.enterprise.autoConnectSavedPair {
            desiredAutoReconnectSerial = serialNumber
        }
        if sdk == nil {
            guard let data = licenseStore.loadRawData() else {
                lastError = "Import your com.joat.brain.licenses.json file first."
                return
            }
            do {
                try initializeSDK(with: data)
            } catch {
                lastError = error.localizedDescription
                return
            }
        }
        // Look for both temples first, as the guide's sample does. The search stops before
        // `connectG2`.
        if !sdkHasCachedPeripherals(for: serialNumber),
           preConnectDiscoveryTimeout > 0,
           isForegroundActive,
           bluetoothState == .poweredOn {
            Log.recordMetric("g2 connect discovery \(linkTrace)")
            preConnectDiscoverySerial = serialNumber
            overallPhase = .connecting
            sdk?.scan()
            let work = DispatchWorkItem { [weak self] in
                guard let self, self.preConnectDiscoverySerial == serialNumber else { return }
                self.finishConnectDispatch(serialNumber: serialNumber)
            }
            preConnectDiscoveryWork = work
            scheduleConnectionWork(preConnectDiscoveryTimeout, work)
            return
        }
        finishConnectDispatch(serialNumber: serialNumber)
    }

    /// Which of the saved temples iOS is connected to. For display only.
    @discardableResult
    func refreshSystemBluetoothSnapshot(targetSerial: String? = nil) -> EnterpriseSystemBluetoothSnapshot {
        #if canImport(CoreBluetooth)
        guard let monitor = bluetoothMonitor, bluetoothState == .poweredOn else {
            if bluetoothState != .poweredOn && systemBluetooth != EnterpriseSystemBluetoothSnapshot() {
                systemBluetooth = EnterpriseSystemBluetoothSnapshot()
            }
            return systemBluetooth
        }
        let sn = targetSerial ?? primaryKnownSerialNumber
        let pair = sn.flatMap { knownPair(for: $0) }
        let snap = monitor.inspectSystemPeripherals(left: pair?.left, right: pair?.right)
        if systemBluetooth != snap {
            Log.recordMetric("g2 connected in iOS left=\(snap.leftConnectedInIOS) right=\(snap.rightConnectedInIOS) ANCS left=[\(snap.leftSharing)] right=[\(snap.rightSharing)] \(linkTrace)")
            systemBluetooth = snap
        }
        return snap
        #else
        return systemBluetooth
        #endif
    }

    // Cached reconnects may not emit discovery. Reject any conflicting current observation.
    var sharingPair: SharingPair? {
        guard isReady, activeOtaOperationId == nil, let generation = readySessionGeneration,
              let serial = readySerialNumber, let saved = settings.enterprise.savedPair(for: serial),
              let left = UUID(uuidString: saved.leftUUID), let right = UUID(uuidString: saved.rightUUID),
              left != right else { return nil }
        let seen = discoveredBySerial[serial]
        guard seen?[.left] ?? left == left, seen?[.right] ?? right == right else { return nil }
        return SharingPair(left: left, right: right, generation: generation, owner: sessionOwnerEpoch)
    }

    var notificationEndpoints: Set<UUID> {
        guard let serial = readySerialNumber, let saved = settings.enterprise.savedPair(for: serial),
              let left = UUID(uuidString: saved.leftUUID),
              let right = UUID(uuidString: saved.rightUUID) else { return [] }
        return Self.consistentEndpoints(pair: (left, right), discovered: discoveredBySerial[serial] ?? [:])
    }

    static func consistentEndpoints(pair: (left: UUID, right: UUID),
                                    discovered: [EnterpriseTempleSide: UUID]) -> Set<UUID> {
        guard pair.left != pair.right,
              discovered[.left] == pair.left,
              discovered[.right] == pair.right else { return [] }
        return [pair.left, pair.right]
    }

    /// Both temples' identifiers for this serial: found in this run, or saved after an earlier
    /// connection. Never one side alone.
    private func knownPair(for serialNumber: String) -> (left: UUID, right: UUID)? {
        if let found = discoveredBySerial[serialNumber],
           let left = found[.left], let right = found[.right], left != right {
            return (left, right)
        }
        if let saved = settings.enterprise.savedPair(for: serialNumber),
           let left = UUID(uuidString: saved.leftUUID), let right = UUID(uuidString: saved.rightUUID),
           left != right {
            return (left, right)
        }
        return nil
    }

    /// The only place JOAT calls `connectG2`. Follows the two calls in the guide's sample:
    /// both temples discovered (`connectDiscovered`), or a saved pair (`reconnect`).
    private func finishConnectDispatch(serialNumber: String) {
        preConnectDiscoveryWork?.cancel()
        preConnectDiscoveryWork = nil
        connectingSerial = serialNumber
        let retrieveAgain = isForegroundActive && endpointRecovery.needsLookup(serialNumber)
            && knownPair(for: serialNumber) != nil
        if sdkHasCachedPeripherals(for: serialNumber) && !retrieveAgain {
            preConnectDiscoverySerial = nil
            stopScan()
            Log.recordMetric("g2 bluetooth connect using=discovered \(linkTrace)")
            overallPhase = .connecting
            cachedAdmissionSerial = serialNumber
            sdk?.connectG2(serialNumber: serialNumber, leftEndpoint: nil, rightEndpoint: nil)
            return
        }
        // Finding a saved pair needs the app in front.
        guard isForegroundActive else {
            preConnectDiscoverySerial = nil
            stopScan()
            pendingAutoConnectSerial = serialNumber
            overallPhase = .waitingForForeground
            return
        }
        guard let pair = knownPair(for: serialNumber) else {
            // No saved binding and the discovery window elapsed. No SDK
            // connection was started, so no callback can release Connect.
            preConnectDiscoverySerial = nil
            stopScan()
            overallPhase = .failed
            let found = sdkCachedSidesBySerial[serialNumber]?.keys.map(\.rawValue).sorted().joined(separator: ",") ?? ""
            Log.recordMetric("g2 discovery incomplete found=\(found.isEmpty ? "none" : found) \(linkTrace)")
            lastError = Self.notSeenMessage + " Tap Connect to search again."
            return
        }
        preConnectDiscoverySerial = nil
        stopScan()
        if retrieveAgain {
            // Dispatch proves neither temple connected. Keep using both UUIDs
            // in foreground until whole-pair READY or an explicit invalidation.
            Log.recordMetric("g2 recovery retrieving both endpoints after repeated failures")
        }
        Log.recordMetric("g2 bluetooth connect using=savedPair \(linkTrace)")
        overallPhase = .connecting
        cachedAdmissionSerial = nil
        sdk?.connectG2(serialNumber: serialNumber, leftEndpoint: pair.left, rightEndpoint: pair.right)
    }

    func connectSavedPair(_ record: SavedG2EndpointRecord) {
        connect(serialNumber: record.serialNumber)
    }

    /// The best known licensed G2 serial number for the Connect action.
    var primaryKnownSerialNumber: String? {
        if let active = readySerialNumber, !active.isEmpty { return active }
        if !settings.enterprise.preferredSerialNumber.isEmpty {
            return settings.enterprise.preferredSerialNumber
        }
        if let saved = settings.enterprise.allSavedPairs.first?.serialNumber, !saved.isEmpty {
            return saved
        }
        return licenseSummary?.serialNumbers.first
    }

    /// Even's Enterprise page ends a session with `closeEvenHub()`, then `disconnect()`. `disconnect()`
    /// alone drops JOAT's page without telling the glasses.
    func disconnect() {
        // `EvenDevicesG2SDK.disconnect()` cancels a running update.
        guard activeOtaOperationId == nil else {
            lastError = Self.otaInProgressMessage
            return
        }
        guard !isDisconnecting else { return }
        Log.recordMetric("g2 disconnect requested \(linkTrace)")
        manuallyDisconnected = true
        cancelReconnectTimers(cancelPreConnect: true)
        guard hasAuthenticatedPair, !readySyncInFlight, scheduler.hasPageLease else {
            letGoOfPair()
            return
        }
        isDisconnecting = true
        closingPageForDeviceWork = true
        let limit = DispatchWorkItem { [weak self] in
            guard let self, self.isDisconnecting else { return }
            Log.recordMetric("g2 disconnect page not closed in time \(self.linkTrace)")
            self.letGoOfPair()
        }
        disconnectLimitWork = limit
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.closeBeforeDisconnectLimit, execute: limit)
        scheduler.enqueueShutdown(exitMode: 0) { [weak self] in
            guard let self, self.isDisconnecting else { return }
            self.letGoOfPair()
        }
    }

    private func letGoOfPair() {
        // A manual close suppresses the SDK's disconnected event. Retire
        // ownership here before Connect clears the manual hold. Discovery and
        // pre-admission errors can still use the previous generation.
        if let serial = readySerialNumber ?? connectingSerial {
            retiredPair = (serial, readySessionGeneration ?? latestSessionGeneration)
        }
        connectingSerial = nil
        cachedAdmissionSerial = nil
        outage = Outage()
        invalidatedPage = nil
        scheduler.closedByWearer = false
        isDisconnecting = false
        disconnectLimitWork?.cancel()
        disconnectLimitWork = nil
        manuallyDisconnected = true
        if reportedNeedsForeground {
            reportedNeedsForeground = false
            onNeedsForeground?(false)
        }
        endpointRecovery = EndpointRecovery()
        admission = AdmissionRecovery()
        resetControlSession()
        cancelReconnectTimers(cancelPreConnect: true)
        pendingAutoConnectSerial = nil
        desiredAutoReconnectSerial = nil
        autoReconnectFailureCount = 0
        sdkHoldsForegroundRequest = false
        attemptFailed = false
        sdkRetryingSince = nil
        readySince = nil
        stopScan()
        scheduler.setReady(false)
        heartbeatCount = 0
        readySerialNumber = nil
        readySessionGeneration = nil
        readySyncInFlight = false
        closingPageForDeviceWork = false
        activeAudioEndpointID = nil
        lastAudioEndpointPacketAt = .distantPast
        leftPhase = .disconnected
        rightPhase = .disconnected
        overallPhase = .disconnected
        // The SDK can call back inline. Retire local ownership before that happens.
        sdk?.disconnect()
        onPairDisconnected?()
        checkWhatPhoneHolds()
    }

    /// The SDK reports `disconnected` before Bluetooth has let go, so iOS is asked a little later.
    private func checkWhatPhoneHolds() {
        DispatchQueue.main.asyncAfter(deadline: .now() + 2) { [weak self] in
            self?.refreshSystemBluetoothSnapshot()
        }
    }

    /// Even's guide: close the page and wait for `closed` before `syncTime` or an update. The SDK
    /// reports `closed` just before it finishes the shutdown command, so `next` runs after both.
    /// `next` gets `false` when these glasses are no longer the connected ones.
    private func closePage(then next: @escaping (Bool) -> Void) {
        let owner = sessionOwnerEpoch
        let generation = readySessionGeneration
        scheduler.enqueueShutdown(exitMode: 0) { [weak self] in
            DispatchQueue.main.async {
                next(self.map {
                    $0.hasAuthenticatedPair && $0.sessionOwnerEpoch == owner && $0.readySessionGeneration == generation
                } ?? false)
            }
        }
    }

    func syncClockNow(completion: ((Result<Void, Error>) -> Void)? = nil) {
        guard sdk != nil, isReady, activeOtaOperationId == nil else {
            completion?(.failure(EnterpriseCommandError.notReady))
            return
        }
        // One clock sync at a time. Repeated requests during display recovery used to queue a
        // shutdown and a syncTime each, racing the recovery page for ownership of the link.
        guard !clockSyncQueued else {
            completion?(.failure(EnterpriseCommandError.busy))
            return
        }
        clockSyncQueued = true
        let owner = sessionOwnerEpoch
        let targetSerial = readySerialNumber
        let targetGen = readySessionGeneration
        closingPageForDeviceWork = true
        closePage { [weak self] sameGlasses in
            guard let self, let sdk = self.sdk, sameGlasses, self.sessionOwnerEpoch == owner else {
                completion?(.failure(EnterpriseCommandError.notReady))
                return
            }
            self.readySyncInFlight = true
            self.closingPageForDeviceWork = false
            sdk.syncTime { [weak self] result in
                guard let self, self.sessionOwnerEpoch == owner,
                      self.readySerialNumber == targetSerial,
                      self.readySessionGeneration == targetGen else {
                    completion?(.failure(EnterpriseCommandError.disconnected))
                    return
                }
                self.clockSyncQueued = false
                self.readySyncInFlight = false
                switch result {
                case .success:
                    self.lastClockSyncAt = Date()
                    self.lastClockSyncOffsetMinutes = TimeZone.current.secondsFromGMT() / 60
                    self.clockDriftDetected = false
                    if self.lastError?.hasPrefix("Clock sync failed:") == true {
                        self.lastError = nil
                    }
                    Log.recordMetric("enterprise g2 clock synced")
                case .failure(let err):
                    self.lastError = "Clock sync failed: \(err)"
                }
                if !self.scheduler.closedByWearer {
                    if let restore = self.onRestoreWorkspace {
                        restore()
                    } else if let sn = self.readySerialNumber {
                        self.onPairReady?(sn)
                    }
                }
                completion?(result)
            }
        }
    }

    func startFirmwareOTA(firmwareData: Data, targetVersion: String, completion: ((Result<Int64, Error>) -> Void)? = nil) {
        guard activeOtaOperationId == nil else {
            completion?(.failure(EnterpriseCommandError.busy))
            return
        }
        guard sdk != nil, isReady else {
            completion?(.failure(EnterpriseCommandError.notReady))
            return
        }
        closingPageForDeviceWork = true
        closePage { [weak self] sameGlasses in
            guard let self, let sdk = self.sdk, sameGlasses else {
                completion?(.failure(EnterpriseCommandError.notReady))
                return
            }
            self.closingPageForDeviceWork = false
            do {
                let opId = try sdk.startOta(firmware: firmwareData, targetVersion: targetVersion)
                // The SDK can report a terminal event before `startOta` returns its ID.
                if let event = self.otaEvent, event.operation == opId, Self.isTerminalOtaPhase(event.phase) {
                    self.resumeAfterOta()
                } else {
                    self.activeOtaOperationId = opId
                }
                completion?(.success(opId))
            } catch {
                self.lastError = "OTA failed: \(error)"
                if !self.scheduler.closedByWearer { self.onRestoreWorkspace?() }
                completion?(.failure(error))
            }
        }
    }

    func cancelFirmwareOTA() {
        guard let opId = activeOtaOperationId else { return }
        sdk?.cancelOta(operationId: opId)
    }

    func respondToMenuSubitemSwitch(parentItemId: Int, subItemId: Int, status: Int = 0) {
        guard isReady else { return }
        scheduler.enqueueMenuSubitemResponse(parentItemId: parentItemId, subItemId: subItemId, status: status)
    }

    private func resetControlSession() {
        // Retiring an SDK or connection invalidates both clock operations,
        // even if a new SDK issues the same serial and generation.
        clockSyncQueued = false
        readySyncInFlight = false
        closingPageForDeviceWork = false
        hubPageID = nil
        restartingControls = false
        ringGestureCount = 0
        lastPageTimeoutAt = nil
        pageResumedAt = nil
        lastRingEventAt = nil
        lastControlInput = nil
        lastGestureToAckMs = nil
    }

    /// Renew the page that receives input. This does not pair accessories or restart Bluetooth.
    func restartControls() {
        guard isReady, !hasActiveOtaOperation, !restartingControls,
              scheduler.inFlightCommand != "shutdownPage", let restore = onRestoreWorkspace else { return }
        guard scheduler.hasPageLease else { restore(); return }
        let page = scheduler.pageEpoch
        restartingControls = true
        Log.recordMetric("g2 controls restart epoch=\(page) \(linkTrace)")
        closePage { [weak self] sameGlasses in
            guard let self, self.restartingControls, sameGlasses else { return }
            self.restartingControls = false
            guard self.isReady, !self.hasActiveOtaOperation,
                  self.scheduler.pageEpoch == page, !self.scheduler.hasPageLease else { return }
            restore()
        }
    }

    func restoreWorkspaceOnGlasses() {
        guard isReady, activeOtaOperationId == nil else { return }
        Log.recordMetric("g2 display refresh requested \(linkTrace)")
        onRestoreWorkspace?()
    }

    // MARK: - Private SDK Lifecycle

    // A remembered binding is not consent to loop after a permanent SDK refusal.
    private var automaticTarget: String? {
        let target = desiredAutoReconnectSerial ?? preferredSavedPair()?.serialNumber
        return target == blockedAutoConnectSerial ? nil : target
    }

    private func preferredSavedPair() -> SavedG2EndpointRecord? {
        let sn = settings.enterprise.preferredSerialNumber
        if !sn.isEmpty, let match = settings.enterprise.savedPair(for: sn) {
            return match
        }
        return settings.enterprise.allSavedPairs.first
    }

    private func initializeSDK(with licenseData: Data) throws {
        // Advance ownerEpoch BEFORE retiring the previous SDK so synchronous or late
        // callbacks from the old owner cannot mutate state of the new instance
        // (mirrors `examples/ios/EnterpriseSDKExample/GlassesViewController.swift`).
        sessionOwnerEpoch &+= 1
        latestSessionGeneration = 0
        retiredPair = nil
        let epoch = sessionOwnerEpoch
        resetControlSession()
        cancelReconnectTimers(cancelPreConnect: true)
        resetDiscovery()
        sdkHoldsForegroundRequest = false
        attemptFailed = false
        sdkRetryingSince = nil
        #if canImport(EvenDevicesSDK)
        if let real = sdk as? RealEvenDevicesG2Adapter {
            real.retireOwner()
        }
        #endif
        sdk?.stopScan()
        sdk?.disconnect()
        sdk = nil
        admission.progressed()
        sdk = try sdkFactory(
            Self.namespace,
            licenseData,
            true, // The guide: "`autoReconnect: true` enables native recovery of the current logical pair".
            { [weak self] event in
                guard let self, self.sessionOwnerEpoch == epoch else { return }
                self.handleConnectionEvent(event)
            },
            { [weak self] biz in
                guard let self, self.sessionOwnerEpoch == epoch else { return }
                self.handleBusinessEvent(biz)
            },
            { [weak self] hub in
                guard let self, self.sessionOwnerEpoch == epoch else { return }
                self.handleHubEvent(hub)
            },
            { [weak self] ota in
                guard let self, self.sessionOwnerEpoch == epoch else { return }
                self.handleOtaEvent(ota)
            }
        )
    }

    private func resolveReconnectTargetSerial(from eventSerial: String) -> String? {
        if !eventSerial.isEmpty { return eventSerial }
        if let desired = desiredAutoReconnectSerial, !desired.isEmpty { return desired }
        if let ready = readySerialNumber, !ready.isEmpty { return ready }
        return preferredSavedPair()?.serialNumber
    }

    /// The guide: "Explicit disconnect cancels recovery intent." For when the wearer has automatic
    /// connecting switched off. Never during an update, which `disconnect()` would cancel.
    private func cancelSDKRecovery() {
        guard sdkRetryingSince != nil || sdkHoldsForegroundRequest, activeOtaOperationId == nil else { return }
        sdkHoldsForegroundRequest = false
        sdkRetryingSince = nil
        sdk?.disconnect()
    }

    /// The SDK waits for the app to be in front when it reconnects by saved identifiers. With both
    /// temples in its discovery cache, `connectG2(serialNumber:)` works with the phone locked.
    private func takeOverHeldRequest(serialNumber: String) -> Bool {
        guard sdkHoldsForegroundRequest, !isForegroundActive, bluetoothState == .poweredOn,
              settings.enterprise.autoConnectSavedPair, activeOtaOperationId == nil,
              sdkHasCachedPeripherals(for: serialNumber) else { return false }
        // Even retains its UUID request until didBecomeActive. Keep ownership
        // with it until we actually dispatch the background-only fallback.
        scheduleReconnect(serialNumber: serialNumber, delay: 0.12, lockedFallback: true)
        return true
    }

    /// JOAT's own next attempt, for what the SDK does not repeat: an attempt that ended in `failed`,
    /// or one it holds while the phone is locked. The SDK brings back a dropped pair itself.
    private func scheduleReconnect(serialNumber: String, delay: TimeInterval, lockedFallback: Bool = false) {
        guard settings.enterprise.autoConnectSavedPair,
              activeOtaOperationId == nil,
              !serialNumber.isEmpty else { return }
        desiredAutoReconnectSerial = serialNumber
        autoReconnectWork?.cancel()
        // Backoff is idle time. Acquire a bounded scan window only when
        // the timer fires, and only if the phone is still in the foreground.
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.autoReconnectWork = nil
            guard self.settings.enterprise.autoConnectSavedPair,
                  self.activeOtaOperationId == nil,
                  self.desiredAutoReconnectSerial == serialNumber,
                  !self.hasAuthenticatedPair,
                  !self.isReady else {
                self.stopScan()
                return
            }
            guard self.bluetoothState == .poweredOn else {
                self.stopScan()
                self.pendingAutoConnectSerial = serialNumber
                return
            }
            guard !self.manuallyDisconnected else { return }
            if lockedFallback {
                guard self.sdkHoldsForegroundRequest, !self.isForegroundActive,
                      self.sdkHasCachedPeripherals(for: serialNumber) else { return }
                self.sdkHoldsForegroundRequest = false
            }
            guard !self.isConnectInProgressOrRetrying else {
                self.stopRetryScan()
                return
            }
            // Only after the delayed retry, outside the SDK callback. A fresh
            // owner must rediscover the pair before consulting saved endpoints.
            if self.isForegroundActive, self.overallPhase == .disconnected,
               self.leftPhase == .disconnected, self.rightPhase == .disconnected,
               self.admission.attempts >= 5, let data = self.licenseStore.loadRawData(),
               self.admission.claimReplacement(for: serialNumber) {
                Log.recordMetric("g2 connect stalled after retired handshake, renewing SDK owner \(self.linkTrace)")
                do {
                    try self.initializeSDK(with: data)
                    self.connect(serialNumber: serialNumber)
                } catch {
                    self.lastError = "Could not restart the glasses connection. Tap Connect to retry."
                    Log.recordMetric("g2 connect owner initialization failed")
                }
                return
            }
            self.connect(serialNumber: serialNumber)
        }
        autoReconnectWork = work
        scheduleConnectionWork(max(0.05, delay), work)
    }

    private var commandTrace: String {
        "epoch=\(scheduler.pageEpoch) pending=\(scheduler.inFlightCommand ?? "-") seq=\(scheduler.commandSequence)"
    }

    private var linkTrace: String {
        "owner=\(sessionOwnerEpoch) pair=\(overallPhase.rawValue) left=\(leftPhase.rawValue) right=\(rightPhase.rawValue)"
            + " power=\(bluetoothState.rawValue) app=\(isForegroundActive ? "front" : "background")"
            + " manual=\(manuallyDisconnected) \(commandTrace)"
    }

    // One start, one first failed attempt and one recovery per interruption.
    // Whole-pair READY alone ends an outage. Neither page events nor a single
    // temple reaching READY count as a Bluetooth recovery.
    struct Outage {
        private var lost = false
        private var failed = false

        mutating func observe(_ phase: EnterpriseConnectionPhase, pair: Bool, wasReady: Bool) -> String? {
            switch phase {
            case .disconnected where pair && wasReady && !lost:
                lost = true
                return "lost"
            case .failed where !failed:
                failed = true
                return "firstFailure"
            case .ready where pair && (lost || failed):
                self = Self()
                return "recovered"
            default: return nil
            }
        }
    }
    private var outage = Outage()
    // Even retires the page before reporting the pair loss. Preserve the
    // last page state before noteHubLifecycleEvent clears audio and heartbeat.
    private var invalidatedPage: (generation: UInt64, trace: String)?
    private var pageTrace: String {
        "\(commandTrace) heartbeat=\(heartbeatCount) mic=\(scheduler.isAudioStreaming)"
    }

    private func recordConnectionContext(_ event: EnterpriseConnectionEvent) {
        #if os(iOS)
        // Sample once per failure or pair transition. No device identifiers or route names.
        let permission: String = switch CBManager.authorization {
        case .allowedAlways: "allowed"
        case .restricted: "restricted"
        case .denied: "denied"
        case .notDetermined: "pending"
        @unknown default: "unknown"
        }
        let app = UIApplication.shared
        let context = "g2 context session=\(event.sessionGeneration) phase=\(event.phase.rawValue)"
            + " bluetooth=\(permission) refresh=\(app.backgroundRefreshStatus.rawValue)"
            + " lowPower=\(ProcessInfo.processInfo.isLowPowerModeEnabled) ios=\(UIDevice.current.systemVersion)"
            + " \(KeepAlive.currentAudioProfile)"
        Log.recordMetric(context)
        guard event.failure != "busy", activeOtaOperationId == nil, !isDisconnecting,
              let edge = outage.observe(event.phase, pair: event.side == nil, wasReady: hasAuthenticatedPair)
        else { return }
        let build = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "-"
        let precedingPage: String
        if edge == "lost", let page = invalidatedPage, page.generation == event.sessionGeneration {
            precedingPage = " beforePageInvalidation=[\(page.trace)]"
        } else {
            precedingPage = ""
        }
        Log.recordOutage("edge=\(edge) build=\(build) \(context) side=\(event.side?.rawValue ?? "pair")"
            + " failure=\(event.failure ?? "-") before=\(linkTrace) heartbeat=\(heartbeatCount)"
            + " mic=\(scheduler.isAudioStreaming) closed=\(scheduler.closedByWearer)\(precedingPage)")
        #endif
    }

    private func handleConnectionEvent(_ event: EnterpriseConnectionEvent) {
        // beta.17 includes the current session generation even on discovery.
        if event.phase == .discovered && event.sessionGeneration < latestSessionGeneration { return }
        if event.failure == "deviceNotSeen", event.side == nil {
            guard !hasAuthenticatedPair, !event.serialNumber.isEmpty else { return }
            if let target = connectingSerial ?? desiredAutoReconnectSerial, event.serialNumber != target { return }
        }
        let rejectedCache = cachedAdmissionSerial == event.serialNumber
        if event.phase != .discovered {
            // beta.17 increments generation before a new temple handshake. Only
            // pre-admission status can reuse a retired generation. A delayed
            // connecting/authorizing callback would cancel the next host retry.
            if sdkHoldsForegroundRequest, event.side != nil,
               event.sessionGeneration == latestSessionGeneration { return }
            if let target = connectingSerial, readySerialNumber == nil,
               !event.serialNumber.isEmpty, target != event.serialNumber { return }
            if retiredPair?.serial == event.serialNumber,
               retiredPair?.generation == event.sessionGeneration {
                switch event.phase {
                case .waitingForForeground, .failed:
                    guard event.side == nil else { return }
                default: return
                }
            }
            // Capture the previous state before clearing either temple. The SDK may
            // supply only a whole-pair callback, without a side or an OS error.
            let attempt = event.attemptGeneration.map { String($0) } ?? "-"
            Log.recordMetric("g2 link phase=\(event.phase.rawValue) side=\(event.side?.rawValue ?? "pair")"
                + " session=\(event.sessionGeneration) attempt=\(attempt) failure=\(event.failure ?? "-") \(linkTrace)")
            guard !manuallyDisconnected else { return }
            // A delayed event from the previous pair must not tear down the
            // active writer or replace its endpoints. Generations are per SDK owner.
            guard event.sessionGeneration >= latestSessionGeneration else { return }
            if let ready = readySerialNumber, ready != event.serialNumber,
               event.sessionGeneration == readySessionGeneration { return }
            // A pre-admission rejection uses the old generation. A same-generation
            // status from the old session cannot identify which lookup we issued.
            if event.serialNumber == cachedAdmissionSerial &&
                (event.sessionGeneration > latestSessionGeneration || event.phase == .failed || event.phase == .ready) {
                cachedAdmissionSerial = nil
            }
            latestSessionGeneration = event.sessionGeneration
            if event.phase == .disconnected && event.side == nil {
                retiredPair = (event.serialNumber, event.sessionGeneration)
            }
            if event.phase == .failed || (event.side == nil &&
                (event.phase == .ready || event.phase == .waitingForForeground ||
                 (event.phase == .disconnected && overallPhase != .failed))) {
                recordConnectionContext(event)
            }
            if event.side == nil && (event.phase == .ready || event.phase == .disconnected) {
                invalidatedPage = nil
            }
        }
        if let side = event.side, let endpoint = event.endpointID,
           !event.serialNumber.isEmpty,
           [.discovered, .connecting, .enterpriseAuthorizing, .businessAuthenticating, .ready].contains(event.phase) {
            if event.phase == .discovered {
                // Even records an advertisement before notifying us. Even an
                // out-of-window sighting can replace half of the locked pair.
                if lockedCacheSerial == event.serialNumber { lockedCacheSerial = nil }
                if rejectedDiscoverySerials.contains(event.serialNumber) {
                    guard scanning || preConnectDiscoverySerial == event.serialNumber else { return }
                }
                sdkCachedSidesBySerial[event.serialNumber, default: [:]][side] = endpoint
                if sdkHasCachedPeripherals(for: event.serialNumber) {
                    rejectedDiscoverySerials.remove(event.serialNumber)
                }
            }
            let changed = discoveredBySerial[event.serialNumber]?[side] != endpoint
            discoveredBySerial[event.serialNumber, default: [:]][side] = endpoint
            if event.phase == .discovered || changed {
                rebuildCandidates()
            }
            if event.phase == .discovered {
                if preConnectDiscoverySerial == event.serialNumber,
                   sdkHasCachedPeripherals(for: event.serialNumber) {
                    finishConnectDispatch(serialNumber: event.serialNumber)
                } else if preConnectDiscoverySerial == event.serialNumber, lastError == Self.findingBothSidesMessage {
                    lastError = Self.findingMessage(found: Set((sdkCachedSidesBySerial[event.serialNumber] ?? [:]).keys))
                }
                return
            }
        }

        // Official `EvenDevicesSDK` / `flutter_enterprise_sdk/example/lib/main.dart:220-228`:
        // `connectG2` emits `(side: nil, phase: .failed, failure: "busy")` when a session is already
        // active, mid-handshake, OR while CoreBluetooth is still draining `cancelPeripheralConnection`
        // (`!canceling.isEmpty`, `EvenDevicesG2SDK.swift:196, 565`).
        onTransportWakeActivity?()
        let nativeHandshakePhases: Set<EnterpriseConnectionPhase> = [
            .connecting, .enterpriseAuthorizing, .businessAuthenticating, .retrying,
        ]
        let hasNativeTempleHandshake = nativeHandshakePhases.contains(leftPhase) || nativeHandshakePhases.contains(rightPhase)
        if event.phase == .failed && event.failure == "busy" {
            if readySerialNumber != nil || readySyncInFlight {
                if readySerialNumber != nil && overallPhase != .ready {
                    overallPhase = .ready
                }
                return
            }
            if hasNativeTempleHandshake || preConnectDiscoverySerial != nil {
                return
            }
            // Before unlock the SDK still holds the UUID request. A busy
            // response to another attempt must not replace the locked fallback.
            if sdkHoldsForegroundRequest && !isForegroundActive { return }
            // Even consumes pendingConnection before it resumes on unlock.
            // A pair-level busy response then ends the hold, or our scheduled
            // retry sees a phantom SDK owner and can never run.
            if isForegroundActive, event.side == nil, event.serialNumber == pendingAutoConnectSerial {
                sdkHoldsForegroundRequest = false
            }
            if !manuallyDisconnected, settings.enterprise.autoConnectSavedPair,
               activeOtaOperationId == nil,
               let targetSN = resolveReconnectTargetSerial(from: event.serialNumber) {
                leftPhase = .disconnected
                rightPhase = .disconnected
                overallPhase = .disconnected
                if lastError == "G2 pair: busy" { lastError = nil }
                let delay = admission.retryDelay()
                Log.recordMetric("g2 connect busy delayMs=\(Int(delay * 1000)) \(linkTrace)")
                scheduleReconnect(serialNumber: targetSN, delay: delay)
                return
            }
        }

        if event.phase == .failed && event.failure == "connectionFailed" && event.side != nil {
            admission.noteFailure(event.serialNumber)
        } else if event.phase == .disconnected {
            // A temple can go down between the failed handshake and pair
            // retirement. It neither retires the pair nor signals progress.
            if event.side == nil { admission.noteRetirement(event.serialNumber) }
        } else if event.phase != .discovered {
            admission.progressed()
        }
        if [.connecting, .enterpriseAuthorizing, .businessAuthenticating, .retrying].contains(event.phase) {
            // The SDK has an attempt open, so a timer that would start another must not run.
            cancelReconnectWork()
        }
        sdkHoldsForegroundRequest = event.phase == .waitingForForeground && event.side == nil
        // `retrying` repeats one attempt the wearer asked for. It is not a lost pair coming back.
        let repeatsAuthorization = event.phase == .disconnected && (leftPhase == .retrying || rightPhase == .retrying)
        if event.phase == .retrying {
            sdkRetryingSince = Date()
        } else if event.phase == .disconnected && event.side == nil {
            // Without a `failed` first, the SDK reconnects by itself.
            if !attemptFailed { sdkRetryingSince = Date() }
            attemptFailed = false
        } else if event.phase != .disconnected {
            sdkRetryingSince = nil
            attemptFailed = event.phase == .failed && event.side != nil
        }

        if let side = event.side {
            switch side {
            case .left:
                if leftPhase != event.phase { leftPhase = event.phase }
            case .right:
                if rightPhase != event.phase { rightPhase = event.phase }
            }
        } else {
            if overallPhase != event.phase { overallPhase = event.phase }
            // `EvenDevicesG2SDK.retireSession` (`EvenDevicesG2SDK.swift:575`) ONLY emits whole-pair
            // `(side: nil, phase: .disconnected)` without per-temple `.disconnected` events. Clear
            // orphaned per-temple handshake phases so `isConnectInProgressOrRetrying` never deadlocks.
            if event.phase == .disconnected || event.phase == .waitingForForeground {
                if leftPhase != .disconnected { leftPhase = .disconnected }
                if rightPhase != .disconnected { rightPhase = .disconnected }
            } else if event.phase == .failed && event.failure != "busy" && readySerialNumber == nil {
                if leftPhase != .disconnected && leftPhase != .failed { leftPhase = .disconnected }
                if rightPhase != .disconnected && rightPhase != .failed { rightPhase = .disconnected }
            }
        }

        if let failure = event.failure {
            if failure == "bluetoothUnavailable" && (bluetoothState == .unknown || bluetoothState == .resetting) {
                pendingAutoConnectSerial = event.serialNumber.isEmpty ? preferredSavedPair()?.serialNumber : event.serialNumber
                if overallPhase != .disconnected { overallPhase = .disconnected }
            } else {
                let text: String
                switch failure {
                case "bluetoothUnavailable": text = bluetoothState.humanDescription
                case "enterpriseServiceMissing": text = Self.serviceMissingMessage
                case "deviceNotSeen": text = Self.notSeenMessage
                default: text = "G2 \(event.side?.rawValue ?? "pair"): \(failure)"
                }
                if lastError != text { lastError = text }
            }
        }

        if event.phase == .ready && event.side == nil {
            rejectedDiscoverySerials.remove(event.serialNumber)
            admission = AdmissionRecovery()
            endpointRecovery = EndpointRecovery()
            cancelReconnectTimers(cancelPreConnect: true)
            autoReconnectFailureCount = 0
            serviceMissingFailureCount = 0
            stopScan() // The guide: "Stop scanning when no longer needed." The SDK can have started one itself.
            if settings.enterprise.autoConnectSavedPair {
                desiredAutoReconnectSerial = event.serialNumber
            }
            if readySerialNumber == event.serialNumber,
               readySessionGeneration == event.sessionGeneration,
               (isReady || readySyncInFlight || closingPageForDeviceWork) {
                return
            }
            if overallPhase != .ready { overallPhase = .ready }
            if leftPhase != .ready { leftPhase = .ready }
            if rightPhase != .ready { rightPhase = .ready }
            resetControlSession()
            readySerialNumber = event.serialNumber
            readySessionGeneration = event.sessionGeneration
            pendingAutoConnectSerial = nil
            if lastError != nil { lastError = nil }
            persistDiscoveredEndpointsIfAvailable(serialNumber: event.serialNumber)
            refreshSystemBluetoothSnapshot(targetSerial: event.serialNumber)
            rebuildCandidates()
            Log.recordMetric("enterprise g2 pair ready sn=\(EnterpriseLicenseStore.maskSerial(event.serialNumber)) app=\(isForegroundActive ? "front" : "background") canReconnectLocked=\(sdkHasCachedPeripherals(for: event.serialNumber))")
            hasBeenReady = true
            readySince = Date()
            if reportedNeedsForeground {
                reportedNeedsForeground = false
                onNeedsForeground?(false)
            }
            completeReadySequence(serialNumber: event.serialNumber, sessionGeneration: event.sessionGeneration)
            return
        }

        // The loss rule from Even's iOS guide: a new attempt, or this ready session's own loss.
        // `busy` answers a competing request and never ends the connection.
        let isReadyOwner = readySerialNumber == event.serialNumber && readySessionGeneration == event.sessionGeneration
        if event.phase == .connecting ||
            (isReadyOwner && event.phase != .ready && event.phase != .discovered && event.failure != "busy") {
            let wasReady = readySerialNumber != nil
            if wasReady && settings.enterprise.autoConnectSavedPair, let prevSN = readySerialNumber {
                desiredAutoReconnectSerial = prevSN
            }
            readySerialNumber = nil
            readySessionGeneration = nil
            readySyncInFlight = false
            closingPageForDeviceWork = false
            scheduler.setReady(false)
            heartbeatCount = 0
            if wasReady {
                let held = readySince.map { Int(Date().timeIntervalSince($0)) } ?? 0
                Log.recordMetric("g2 BLUETOOTH LOST after=\(held)s phase=\(event.phase.rawValue) failure=\(event.failure ?? "-")"
                    + " app=\(isForegroundActive ? "front" : "background") power=\(bluetoothState.rawValue)")
                readySince = nil
                resetControlSession()
                onPairDisconnected?()
            }
        }

        // The guide: "foreground the app to continue". The SDK keeps the call and continues it then.
        if event.phase == .waitingForForeground && event.side == nil {
            if settings.enterprise.autoConnectSavedPair,
               activeOtaOperationId == nil,
               let targetSN = resolveReconnectTargetSerial(from: event.serialNumber) {
                desiredAutoReconnectSerial = targetSN
                pendingAutoConnectSerial = targetSN
                _ = takeOverHeldRequest(serialNumber: targetSN)
            }
            return
        }

        // The SDK recovers a dropped pair, not a failed attempt. That stays failed until JOAT asks again.
        if event.phase == .failed {
            // Admission can fail before a new generation exists. Even requires
            // another scan after deviceNotSeen. Keep the last whole-pair binding
            // in settings, but never join a fresh sighting to a rejected peer.
            if event.failure == "deviceNotSeen", event.side == nil,
               activeOtaOperationId == nil, !event.serialNumber.isEmpty {
                let sn = event.serialNumber
                let cached = sdkCachedSidesBySerial[sn]
                let complete = cached?[.left] != nil && cached?[.right] != nil && cached?[.left] != cached?[.right]
                lockedCacheSerial = !rejectedCache && (complete || lockedCacheSerial == sn) ? sn : nil
                rejectedDiscoverySerials.insert(sn)
                sdkCachedSidesBySerial.removeValue(forKey: event.serialNumber)
                discoveredBySerial.removeValue(forKey: event.serialNumber)
                rebuildCandidates()
            }
            var stopRetrying = event.failure.map { Self.nonRetryableFailures.contains($0) } ?? false
            if event.failure == "enterpriseServiceMissing" {
                serviceMissingFailureCount += 1
                let hasWorkedBefore = settings.enterprise.savedPair(for: event.serialNumber) != nil
                stopRetrying = !hasWorkedBefore || serviceMissingFailureCount >= Self.serviceMissingRetryLimit
            }
            if let failure = event.failure, stopRetrying {
                if failure != "busy" && failure != "bluetoothUnavailable" {
                    blockedAutoConnectSerial = resolveReconnectTargetSerial(from: event.serialNumber)
                    cancelReconnectTimers(cancelPreConnect: false)
                    desiredAutoReconnectSerial = nil
                    if reportedNeedsForeground {
                        reportedNeedsForeground = false
                        onNeedsForeground?(false)
                    }
                    pendingAutoConnectSerial = nil
                    autoReconnectFailureCount = 0
                }
                return
            }
            if settings.enterprise.autoConnectSavedPair,
               activeOtaOperationId == nil,
               let targetSN = resolveReconnectTargetSerial(from: event.serialNumber) {
                if event.side != nil || event.failure == "deviceNotSeen" {
                    endpointRecovery.failed(targetSN, reason: event.failure)
                }
                if !isForegroundActive, endpointRecovery.needsLookup(targetSN),
                   knownPair(for: targetSN) != nil, !reportedNeedsForeground {
                    // Keep attempting the cached pair while locked.
                    reportedNeedsForeground = true
                    onNeedsForeground?(true)
                }
                autoReconnectFailureCount += 1
                let delay = Self.autoReconnectBackoffDelay(attempt: autoReconnectFailureCount)
                Log.recordMetric("enterprise g2 scheduling reconnect #\(autoReconnectFailureCount) in \(String(format: "%.1f", delay))s (\(event.failure ?? "failed"))")
                scheduleReconnect(serialNumber: targetSN, delay: delay)
            }
            return
        }

        if event.phase == .disconnected && event.side == nil { checkWhatPhoneHolds() }
        if event.phase == .disconnected && event.side == nil && !repeatsAuthorization,
           !settings.enterprise.autoConnectSavedPair {
            cancelSDKRecovery()
        }
    }

    private func shouldAutoSyncClockOnReady(now: Date = Date()) -> Bool {
        guard settings.enterprise.autoSyncTimeOnConnect,
              !scheduler.hasPageLease,
              !scheduler.isPageActive,
              sdk != nil else {
            return false
        }
        let currentOffset = TimeZone.current.secondsFromGMT(for: now) / 60
        let offsetChanged = lastClockSyncOffsetMinutes != nil && lastClockSyncOffsetMinutes != currentOffset
        if offsetChanged && !clockDriftDetected {
            clockDriftDetected = true
        }
        if clockDriftDetected { return true }
        guard let lastSync = lastClockSyncAt else { return true }
        return now.timeIntervalSince(lastSync) >= Self.minAutoClockResyncInterval
    }

    private func completeReadySequence(serialNumber: String, sessionGeneration: UInt64) {
        if activeOtaOperationId != nil {
            readyDeferredForOta = true
            return
        }
        if shouldAutoSyncClockOnReady(), let sdk {
            let owner = sessionOwnerEpoch
            readySyncInFlight = true
            sdk.syncTime { [weak self] result in
                guard let self, self.sessionOwnerEpoch == owner,
                      self.readySerialNumber == serialNumber,
                      self.readySessionGeneration == sessionGeneration else { return }
                self.readySyncInFlight = false
                if case .success = result {
                    self.lastClockSyncAt = Date()
                    self.lastClockSyncOffsetMinutes = TimeZone.current.secondsFromGMT() / 60
                    self.clockDriftDetected = false
                }
                self.scheduler.setReady(true)
                self.onPairReady?(serialNumber)
            }
        } else {
            readySyncInFlight = false
            scheduler.setReady(true)
            onPairReady?(serialNumber)
        }
    }

    private func handleBusinessEvent(_ event: EnterpriseBusinessFrameEvent) {
        onBusinessEvent?(event)
    }

    private func handleHubEvent(_ event: EnterpriseHubEvent) {
        // Retiring a page or feeding its microphone is as sensitive to old
        // callbacks as forwarding a gesture. Check ownership before any side effects.
        guard !manuallyDisconnected, readySessionGeneration == event.sessionGeneration,
              readySerialNumber == event.serialNumber else { return }
        let page = (event.details["pageSessionId"] as? NSNumber).flatMap { UInt32(exactly: $0) }
        // Log only typed fields from this authenticated session. A stale press
        // must never count as input or reach a replacement page.
        func rejectedPress(_ reason: String) {
            guard let press = event.press else { return }
            Log.recordMetric("g2 input ignored reason=\(reason) event=\(press.rawValue) source=\(event.source.rawValue) session=\(event.sessionGeneration)")
        }
        if event.details["pageSessionId"] != nil && page == nil {
            rejectedPress("invalidPage")
            return
        }
        // beta.17 tags every page heartbeat with its pageSessionId. A page
        // reservation alone cannot let the retired page restart our scheduler.
        if event.pageState == .heartbeat {
            guard let page, hubPageID == page, scheduler.isPageActive else { return }
        }
        let signal = event.signal
        if event.pageState == .opening {
            // beta.17 allocates a new operation for each create, then emits
            // opening before sending. A lease reservation alone grants no input.
            guard scheduler.hasPageLease, hubPageID == nil, let page,
                  event.operation > lastHubPageOperation,
                  page == UInt32(truncatingIfNeeded: event.operation) else { return }
            lastHubPageOperation = event.operation
            hubPageID = page
        } else if let page {
            guard scheduler.hasPageLease, hubPageID == page else {
                rejectedPress(scheduler.hasPageLease ? "stalePage" : "inactivePage")
                return
            }
        } else {
            // Unscoped input is limited to connection-level SDK events.
            guard event.pageState == nil else { return }
            switch signal {
            case .menuOpened, .timeout: break
            default:
                rejectedPress("missingPage")
                return
            }
        }
        if event.pageState?.isEnded == true {
            hubPageID = nil
        }
        // Fast path for 10-50 Hz glasses PCM audio (`enterprise-ios-sdk.md:420-421`):
        // avoid mutating `@Published` properties on every audio packet so SwiftUI
        // never re-renders the view tree dozens of times per second on the main queue.
        if case .microphone? = signal,
           let pcm = event.details["audioPcm"] as? Data {
            // `EvenDevicesG2SDK.swift:629` subscribes `6402` on BOTH left and right endpoints,
            // and `G2EvenHubSession.swift:227-236` decodes each endpoint independently. Guard
            // against dual-temple interleaving so two endpoints never double-speed the mono STT stream.
            let now = Date()
            if let active = activeAudioEndpointID, active != event.endpointID {
                if event.side == "right" && now.timeIntervalSince(lastAudioEndpointPacketAt) >= 0.08 {
                    activeAudioEndpointID = event.endpointID
                } else if now.timeIntervalSince(lastAudioEndpointPacketAt) < 0.25 {
                    return
                } else {
                    activeAudioEndpointID = event.endpointID
                }
            } else {
                activeAudioEndpointID = event.endpointID
            }
            lastAudioEndpointPacketAt = now

            let role = (event.details["speakerRole"] as? String) ?? "unknown"
            let direction = event.details["direction"] as? Int
            lastAudioDirection = direction
            if role != lastSpeakerRole && (lastSpeakerRole == "-" || now.timeIntervalSince(lastPublishedSpeakerRoleAt) >= 1.5) {
                lastPublishedSpeakerRoleAt = now
                lastSpeakerRole = role
            }
            onAudioPCM?(pcm, role, direction)
            return
        }

        if event.pageState?.isEnded == true {
            activeAudioEndpointID = nil
            lastAudioEndpointPacketAt = .distantPast
            if event.failure == "disconnected", !manuallyDisconnected, !isDisconnecting,
               readySessionGeneration == event.sessionGeneration, invalidatedPage == nil {
                invalidatedPage = (event.sessionGeneration, pageTrace)
            }
            Log.recordMetric("g2 PAGE ENDED phase=\(event.phase) event=\(event.event ?? "-") failure=\(event.failure ?? "-") \(commandTrace)")
        }
        if event.pageState?.isEnded == true {
            if event.failure == "timedOut" { lastPageTimeoutAt = Date() }
            pageResumedAt = nil
        } else if event.pageState == .heartbeat, !scheduler.pageTransitionPending,
                  !scheduler.hasPendingImages,
                  lastPageTimeoutAt != nil, pageResumedAt == nil {
            pageResumedAt = Date()
        }
        logDisplayOwnership(event)
        // Explicit disconnect already retired the scheduler. Keep the SDK trace
        // without showing its expected invalidation as an error or scheduling recovery.
        if manuallyDisconnected && event.failure == "disconnected" { return }
        onTransportWakeActivity?()

        let confirmed = event.pageState?.isEnded == true ? 0 : event.heartbeatCount
        if heartbeatCount != confirmed { heartbeatCount = confirmed }
        if let state = event.pageState { scheduler.noteHubLifecycleEvent(state, failure: event.failure) }

        if isReady, let press = event.press {
            let origin: String
            switch event.source {
            case .ring:
                origin = "R1"
                ringGestureCount += 1
                lastRingEventAt = Date()
                Log.recordMetric("g2 r1 ring event=\(press.rawValue)")
            case .leftGlasses: origin = "Left temple"
            case .rightGlasses: origin = "Right temple"
            case .unspecified: origin = "Unspecified"
            }
            lastControlInput = "\(origin) · \(press.rawValue)"
        }

        if let failure = event.failure {
            if failure != "busy" {
                let command = scheduler.inFlightCommand ?? "display"
                let text = "G2 display (\(command)) \(event.phase) · \(failure)"
                if lastError != text { lastError = text }
            }
        } else if event.pageState == .active,
                  (lastError?.hasPrefix("G2 display ") == true || lastError?.hasPrefix("EvenHub ") == true) {
            lastError = nil
        }
        let previous = scheduler.nextGestureAck
        defer { scheduler.nextGestureAck = previous }
        scheduler.nextGestureAck = nil
        if isReady, let press = event.press, press != .longPressRelease, !scheduler.pageTransitionPending {
            let started = Date()
            let generation = event.sessionGeneration
            scheduler.nextGestureAck = { [weak self] in
                guard let self, self.readySessionGeneration == generation else { return }
                let ms = max(0, Int((Date().timeIntervalSince(started) * 1000).rounded()))
                if ms <= 15_000 { self.lastGestureToAckMs = ms }
            }
        }
        onHubEvent?(event)
    }

    /// Records who owns the glasses display and why it changed. Names and numbers only: never
    /// page text, the words in a list row, or audio.
    private func logDisplayOwnership(_ event: EnterpriseHubEvent) {
        switch event.signal {
        case .microphone, .motion: return
        default: break
        }
        let source = (event.details["source"] as? String) ?? "-"
        let page = (event.details["pageSessionId"] as? NSNumber)?.stringValue ?? "-"
        let detail = ["exitReasonCode", "widgetId", "value"].compactMap { key in
            (event.details[key] as? NSNumber).map { " \(key)=\($0)" }
        }.joined()
        Log.recordMetric("g2 display phase=\(event.phase) event=\(event.event ?? "-") kind=\(event.signal?.name ?? "page")"
            + " container=\(event.containerID.map(String.init) ?? "-") row=\(event.selectedRow.map(String.init) ?? "-")"
            + " source=\(source) page=\(page)"
            + " owner=\(sessionOwnerEpoch) session=\(event.sessionGeneration) attempt=\(event.attemptGeneration)"
            + " side=\(event.side) op=\(event.operation) \(commandTrace) app=\(isForegroundActive ? "front" : "background")"
            + " hb=\(event.heartbeatCount)\(event.failure.map { " failure=\($0)" } ?? "")\(detail)")
    }

    private func handleOtaEvent(_ event: EnterpriseOtaProgressEvent) {
        otaEvent = event
        guard Self.isTerminalOtaPhase(event.phase) else { return }
        if let failure = event.failure {
            lastError = "OTA \(event.phase): \(failure)"
        }
        if activeOtaOperationId == event.operation {
            activeOtaOperationId = nil
            resumeAfterOta()
        }
    }

    private static func isTerminalOtaPhase(_ phase: String) -> Bool {
        phase == "succeeded" || phase == "failed" || phase == "cancelled"
    }

    /// Brings the display back after an update, or reconnects if the update dropped the link.
    private func resumeAfterOta() {
        let deferredReady = readyDeferredForOta
        readyDeferredForOta = false
        if let serial = readySerialNumber, let generation = readySessionGeneration {
            if deferredReady {
                completeReadySequence(serialNumber: serial, sessionGeneration: generation)
            } else if !scheduler.closedByWearer {
                onRestoreWorkspace?()
            }
        } else if !settings.enterprise.autoConnectSavedPair {
            cancelSDKRecovery()
        } else if let serial = resolveReconnectTargetSerial(from: "") {
            scheduleReconnect(serialNumber: serial, delay: Self.autoReconnectBackoffDelay(attempt: 1))
        }
    }

    private func persistDiscoveredEndpointsIfAvailable(serialNumber: String) {
        guard let map = discoveredBySerial[serialNumber],
              let left = map[.left],
              let right = map[.right], left != right else { return }
        settings.enterprise.upsertSavedPair(SavedG2EndpointRecord(
            serialNumber: serialNumber,
            leftUUID: left.uuidString,
            rightUUID: right.uuidString,
            lastConnectedAt: Date()
        ))
    }

    private func rebuildCandidates() {
        let licensed = Set(licenseSummary?.serialNumbers ?? [])
        var allSerials = Set(discoveredBySerial.keys)
        for pair in settings.enterprise.allSavedPairs where !pair.serialNumber.isEmpty {
            allSerials.insert(pair.serialNumber)
        }
        if let active = readySerialNumber, !active.isEmpty {
            allSerials.insert(active)
        }
        candidates = allSerials.sorted().map { sn in
            let map = discoveredBySerial[sn] ?? [:]
            // Show a complete saved binding only until the first live sighting.
            let saved = map.isEmpty ? settings.enterprise.savedPair(for: sn) : nil
            let left = map[.left]
                ?? saved.flatMap { UUID(uuidString: $0.leftUUID) }
            let right = map[.right]
                ?? saved.flatMap { UUID(uuidString: $0.rightUUID) }
            return CandidateDevice(
                serialNumber: sn,
                leftEndpoint: left,
                rightEndpoint: right,
                isLicensed: licensed.contains(sn)
            )
        }
    }
}
