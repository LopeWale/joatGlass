import Foundation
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

        var errorDescription: String? {
            switch self {
            case .tooSmall, .invalidMagic, .invalidHeader:
                return "Not a valid Even G2 .evenota firmware package."
            case .invalidVersionPrefix:
                return "Package version header does not match Even G2 (expected s200_*)."
            }
        }
    }

    static func inspect(_ bytes: Data) throws -> G2OtaPackageMetadata {
        let data = Data(bytes)
        guard data.count >= 80 else { throw InspectionError.tooSmall }
        guard data[0..<8].elementsEqual("EVENOTA\0".utf8) else { throw InspectionError.invalidMagic }
        let count = Int((0..<4).reduce(UInt32(0)) { $0 | UInt32(data[8 + $1]) << ($1 * 8) })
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
        return G2OtaPackageMetadata(
            rawVersion: version,
            targetVersion: label,
            componentCount: count,
            byteCount: data.count
        )
    }
}

#if canImport(CoreBluetooth)
/// Lightweight, passive CoreBluetooth power-state observer (never scans or connects).
/// Prevents calling `EvenDevicesG2SDK.connectG2` during cold launch while `CBCentralManager`
/// is still `.unknown`, which `EvenDevicesSDK` immediately rejects as `.bluetoothUnavailable`.
@MainActor
private final class PassiveBluetoothPowerMonitor: NSObject, CBCentralManagerDelegate {
    private var central: CBCentralManager?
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
        guard let svc = G2BusinessService(rawValue: serviceRaw) else {
            completion(.failure(EnterpriseCommandError.invalidArguments))
            return
        }
        sdk.sendBusinessCommand(
            side: side == .left ? .left : .right,
            service: svc,
            payload: payload,
            magicRandom: UInt64.random(in: 1...UInt64.max),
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

    func clearImportedLicense() {
        try? FileManager.default.removeItem(at: importedFileURL)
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

/// Serializes all `EvenDevicesSDK` EvenHub commands so `G2EvenHubSession`'s
/// single-in-flight lock (`G2EvenHubError.busy`) never drops updates.
/// Coalesces rapid `updateText` bursts per `containerId`, deduplicates `BMP4`
/// image tiles by hash with `110 ms` spacing, and retries `.busy` heartbeat
/// collisions cleanly.
@MainActor
final class G2CommandScheduler {
    static let imageGapSeconds: TimeInterval = 0.0
    static let busyRetryDelaySeconds: TimeInterval = 0.065
    static let maxBusyRetries = 6
    static let maxAudioNotReadyRetries = 8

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
        let containerId: Int
        let containerName: String
        let content: String
        let textColor: Int?
        let epoch: UInt64
    }

    private struct PendingImagePatch {
        let containerId: Int
        let containerName: String
        let data: Data
        let hash: Int
        let epoch: UInt64
        let forceUncompressed: Bool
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

    var executor: Executor?
    var imageCompressionModeProvider: () -> EnterpriseImageCompressionMode = { .uncompressed }
    var onImageTransferMetric: ((G2ImageTransferMetric) -> Void)?
    var onImageCompressionFallback: ((EnterpriseImageCompressionMode) -> Void)?

    private(set) var pageEpoch: UInt64 = 0
    private(set) var isPageActive = false
    private(set) var hasPageLease = false
    private(set) var inFlight = false
    private(set) var audioEnabled = false
    private(set) var lz4AutoFallbackActive = false

    private var ready = false
    private var failedPageEpoch: UInt64?
    private var lastImageSentAt: Date = .distantPast
    private var lastSentImageHashes: [Int: Int] = [:]
    private var inFlightImageHashes: [Int: Int] = [:]
    private var mountedImageIdsForEpoch: Set<Int> = []
    private var consecutiveTextDispatches = 0
    private var pendingLifecycle: [PendingLifecycleOp] = []
    private var pendingMenuResponses: [PendingMenuSubitemOp] = []
    private var pendingAudioEnabled: Bool?
    private var pendingAudioForceSend = false
    private var pendingImuControl: (enabled: Bool, reportFrequency: Int)?
    private(set) var imuEnabled = false
    private var pendingText: [Int: PendingTextPatch] = [:]
    private var pendingImages: [Int: PendingImagePatch] = [:]
    private var retryWork: DispatchWorkItem?
    private var currentBusyRetries = 0
    private var currentAudioNotReadyRetries = 0
    private var closeWaiters: [() -> Void] = []

    static func backoffDelay(attempt: Int, jitterFactor: Double = Double.random(in: 0.80...1.25)) -> TimeInterval {
        let base = min(0.60, 0.045 * pow(2.0, Double(max(0, attempt - 1))))
        return base * jitterFactor
    }

    func checkInvariants() -> [String] {
        var violations: [String] = []
        if !ready {
            if inFlight { violations.append("inFlight while !ready") }
            if isPageActive { violations.append("isPageActive while !ready") }
            if hasPageLease { violations.append("hasPageLease while !ready") }
            if !pendingLifecycle.isEmpty { violations.append("pendingLifecycle non-empty while !ready") }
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

    private func drainCloseWaiters() {
        let waiters = closeWaiters
        closeWaiters.removeAll()
        waiters.forEach { $0() }
    }

    func setReady(_ isReady: Bool) {
        ready = isReady
        if !isReady {
            isPageActive = false
            hasPageLease = false
            inFlight = false
            audioEnabled = false
            pendingLifecycle.removeAll()
            pendingMenuResponses.removeAll()
            pendingAudioEnabled = nil
            pendingAudioForceSend = false
            pendingImuControl = nil
            imuEnabled = false
            pendingText.removeAll()
            pendingImages.removeAll()
            lastSentImageHashes.removeAll()
            inFlightImageHashes.removeAll()
            mountedImageIdsForEpoch.removeAll()
            consecutiveTextDispatches = 0
            currentBusyRetries = 0
            currentAudioNotReadyRetries = 0
            retryWork?.cancel()
            retryWork = nil
            drainCloseWaiters()
        } else {
            pump()
        }
    }

    func noteHubLifecycleEvent(phase: String, event: String? = nil, hasPageSessionId: Bool = true) {
        switch phase {
        case "active", "heartbeat":
            if event == "menuStartup" && !hasPageLease {
                isPageActive = false
            } else {
                isPageActive = true
                hasPageLease = true
            }
        case "closed", "failed":
            isPageActive = false
            hasPageLease = false
            audioEnabled = false
            imuEnabled = false
            pendingImuControl = nil
            pendingMenuResponses.removeAll()
            lastSentImageHashes.removeAll()
            inFlightImageHashes.removeAll()
            mountedImageIdsForEpoch.removeAll()
            consecutiveTextDispatches = 0
            drainCloseWaiters()
        case "input":
            if !hasPageSessionId {
                isPageActive = false
                hasPageLease = false
            }
        default:
            break
        }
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

    func enqueuePage(
        name: String,
        parameters: [String: Any],
        completion: ((Result<[String: Any], EnterpriseCommandError>) -> Void)? = nil
    ) {
        var effectiveName = name
        var effectiveParams = parameters
        if effectiveName == "createPage" && hasPageLease {
            if !isPageActive && pendingLifecycle.contains(where: { $0.name == "createPage" }) {
                effectiveName = "createPage"
            } else {
                effectiveName = "rebuildPage"
                effectiveParams.removeValue(forKey: "widgetId")
            }
        }
        pageEpoch &+= 1
        failedPageEpoch = nil
        pendingMenuResponses.removeAll()
        pendingText.removeAll()
        pendingImages.removeAll()
        if effectiveName == "createPage" || effectiveName == "rebuildPage" {
            hasPageLease = true
            lastSentImageHashes.removeAll()
            inFlightImageHashes.removeAll()
            mountedImageIdsForEpoch.removeAll()
            consecutiveTextDispatches = 0
            pendingLifecycle.removeAll { $0.name == "createPage" || $0.name == "rebuildPage" }
        }
        pendingLifecycle.append(PendingLifecycleOp(name: effectiveName, parameters: effectiveParams, onDone: completion))
        pump()
    }

    func enqueueShutdown(exitMode: Int = 0, completion: (() -> Void)? = nil) {
        if !hasPageLease && !isPageActive && !inFlight && pendingLifecycle.isEmpty {
            completion?()
            return
        }
        if let completion {
            closeWaiters.append(completion)
        }
        pendingMenuResponses.removeAll()
        pendingText.removeAll()
        pendingImages.removeAll()
        pendingAudioEnabled = nil
        pendingAudioForceSend = false
        pendingImuControl = nil
        pendingLifecycle.removeAll { $0.name != "shutdownPage" }
        pendingLifecycle.append(PendingLifecycleOp(name: "shutdownPage", parameters: ["exitMode": exitMode], onDone: nil))
        pump()
    }

    func enqueueTextUpdate(containerId: Int, containerName: String, content: String, textColor: Int? = nil) {
        guard failedPageEpoch != pageEpoch else { return }
        pendingText[containerId] = PendingTextPatch(
            containerId: containerId,
            containerName: containerName,
            content: content,
            textColor: textColor,
            epoch: pageEpoch
        )
        pump()
    }

    func enqueueImageUpdate(
        containerId: Int,
        containerName: String,
        bmp4Data: Data,
        forceUncompressed: Bool = false,
        onResult: ((Result<[String: Any], EnterpriseCommandError>) -> Void)? = nil
    ) {
        guard failedPageEpoch != pageEpoch else {
            onResult?(.failure(.cancelled))
            return
        }
        let hash = bmp4Data.hashValue
        if !forceUncompressed,
           (lastSentImageHashes[containerId] == hash || inFlightImageHashes[containerId] == hash),
           pendingImages[containerId] == nil {
            return
        }
        pendingImages[containerId] = PendingImagePatch(
            containerId: containerId,
            containerName: containerName,
            data: bmp4Data,
            hash: hash,
            epoch: pageEpoch,
            forceUncompressed: forceUncompressed,
            onResult: onResult
        )
        pump()
    }

    func resetCompressionFallback() {
        lz4AutoFallbackActive = false
    }

    func invalidateImageCache() {
        lastSentImageHashes.removeAll()
        mountedImageIdsForEpoch.removeAll()
    }

    func enqueueAudioControl(enabled: Bool, force: Bool = false) {
        if !force && pendingAudioEnabled == nil && audioEnabled == enabled {
            return
        }
        pendingAudioEnabled = enabled
        if force { pendingAudioForceSend = true }
        pump()
    }

    func enqueueImuControl(enabled: Bool, reportFrequency: Int = 100) {
        let clampedFreq = max(100, min(1000, reportFrequency))
        if pendingImuControl == nil && imuEnabled == enabled {
            return
        }
        pendingImuControl = (enabled: enabled, reportFrequency: clampedFreq)
        pump()
    }

    private func pump() {
        guard ready, !inFlight, let executor else { return }

        if !pendingLifecycle.isEmpty {
            let op = pendingLifecycle.removeFirst()
            let opEpoch = pageEpoch
            sendCommand(name: op.name, parameters: op.parameters, onDone: op.onDone, executor: executor) { [weak self] result in
                guard let self else { return }
                switch result {
                case .success:
                    if op.name == "createPage" || op.name == "rebuildPage" {
                        self.isPageActive = true
                        self.hasPageLease = true
                    } else if op.name == "shutdownPage" {
                        self.isPageActive = false
                        self.hasPageLease = false
                        self.audioEnabled = false
                    }
                case .failure:
                    if op.name == "createPage" || op.name == "rebuildPage" {
                        self.hasPageLease = self.isPageActive
                        self.failedPageEpoch = opEpoch
                        // Purge any text/image/menu patches queued for this failed page epoch so
                        // `pump()` never fires orphaned `updateImage`/`updateText` against the
                        // previous PageDefinition (which fails with SDK `.invalidArguments`).
                        self.pendingText = self.pendingText.filter { $0.value.epoch != opEpoch }
                        self.pendingImages = self.pendingImages.filter { $0.value.epoch != opEpoch }
                        self.pendingMenuResponses = self.pendingMenuResponses.filter { $0.epoch != opEpoch }
                        if self.pageEpoch == opEpoch {
                            self.lastSentImageHashes.removeAll()
                            self.inFlightImageHashes.removeAll()
                        }
                    } else if op.name == "shutdownPage" {
                        self.isPageActive = false
                        self.hasPageLease = false
                        self.audioEnabled = false
                    }
                }
                if op.name == "shutdownPage" {
                    self.drainCloseWaiters()
                }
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
        pendingText = pendingText.filter { $0.value.epoch == pageEpoch }
        pendingImages = pendingImages.filter { $0.value.epoch == pageEpoch }

        // Disabling audio is ALWAYS immediate (never hold mic open while stopping).
        if let targetAudio = pendingAudioEnabled, targetAudio == false {
            pendingAudioEnabled = nil
            let wasForce = pendingAudioForceSend
            pendingAudioForceSend = false
            if wasForce || audioEnabled != false {
                sendCommand(name: "audioControl", parameters: ["enabled": false], executor: executor) { [weak self] result in
                    if case .success = result {
                        self?.audioEnabled = false
                    }
                }
                return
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
                    if case .success = result {
                        self?.imuEnabled = targetImu.enabled
                    }
                }
                return
            }
        }

        let prioritizedImageIds = pendingImages.keys.sorted { a, b in
            let pa = Self.imageUploadPriority(containerId: a)
            let pb = Self.imageUploadPriority(containerId: b)
            return pa != pb ? pa < pb : a < b
        }
        let hasUnmountedInitialImage = prioritizedImageIds.contains { !mountedImageIdsForEpoch.contains($0) }
        let hasUnmountedPrimaryImage = prioritizedImageIds.contains {
            !mountedImageIdsForEpoch.contains($0) && Self.imageUploadPriority(containerId: $0) <= 1
        }

        // Enabling 4-mic LC3 audio (50 pkt/s BLE traffic) runs immediately UNLESS unmounted
        // initial page images for this freshly created page are still draining. Letting initial
        // boot images finish on a quiet BLE radio eliminates audio-vs-image packet contention!
        if let targetAudio = pendingAudioEnabled, targetAudio == true, !hasUnmountedInitialImage {
            pendingAudioEnabled = nil
            let wasForce = pendingAudioForceSend
            pendingAudioForceSend = false
            if wasForce || targetAudio != audioEnabled {
                sendCommand(name: "audioControl", parameters: ["enabled": true], executor: executor) { [weak self] result in
                    if case .success = result {
                        self?.audioEnabled = true
                    }
                }
                return
            }
        }

        // Anti-starvation: NEVER let continuous 1 Hz `updateText` streams (Navigation GPS,
        // Pomodoro, Terminal) starve unmounted primary images (`nav-turn`, `nav-map`,
        // `home-top`, `home-bot`, `rem-card`) or any pending image waiting past 2 text sends.
        let imageShouldPreemptText = !prioritizedImageIds.isEmpty && (
            hasUnmountedPrimaryImage || consecutiveTextDispatches >= 2
        )

        if !imageShouldPreemptText,
           let nextTextId = pendingText.keys.sorted().first,
           let patch = pendingText.removeValue(forKey: nextTextId) {
            consecutiveTextDispatches += 1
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
            sendCommand(name: "updateText", parameters: params, executor: executor)
            return
        }

        if let nextImageId = prioritizedImageIds.first,
           let patch = pendingImages.first(where: { $0.key == nextImageId })?.value {
            let elapsed = Date().timeIntervalSince(lastImageSentAt)
            if elapsed < Self.imageGapSeconds {
                schedulePump(after: Self.imageGapSeconds - elapsed)
                return
            }
            pendingImages.removeValue(forKey: nextImageId)
            consecutiveTextDispatches = 0
            inFlightImageHashes[patch.containerId] = patch.hash
            let imageEpoch = patch.epoch
            let requestedMode: EnterpriseImageCompressionMode = (patch.forceUncompressed || lz4AutoFallbackActive)
                ? .uncompressed
                : imageCompressionModeProvider()
            let encoded = G2ImageCodec.encode(patch.data, mode: requestedMode)
            let startedAt = Date()
            let params: [String: Any] = [
                "containerId": patch.containerId,
                "containerName": patch.containerName,
                "data": encoded.data,
                "compressMode": encoded.compressMode,
            ]
            sendCommand(name: "updateImage", parameters: params, pendingImagePatch: patch, executor: executor) { [weak self] result in
                guard let self else { return }
                let now = Date()
                self.lastImageSentAt = now
                let durationMs = max(0, Int((now.timeIntervalSince(startedAt) * 1000.0).rounded()))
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
                    mode: encoded.mode,
                    compressMode: encoded.compressMode,
                    rawBytes: encoded.rawByteCount,
                    wireBytes: encoded.wireByteCount,
                    chunks: encoded.chunkCount,
                    durationMs: durationMs,
                    succeeded: ok,
                    errorSummary: errText,
                    at: now
                ))
                guard imageEpoch == self.pageEpoch else {
                    patch.onResult?(.failure(.cancelled))
                    return
                }
                self.inFlightImageHashes.removeValue(forKey: patch.containerId)
                switch result {
                case .success:
                    self.lastSentImageHashes[patch.containerId] = patch.hash
                    self.mountedImageIdsForEpoch.insert(patch.containerId)
                    patch.onResult?(result)
                case .failure(let err):
                    if err == .deviceRejected && encoded.compressMode == 2 && !patch.forceUncompressed {
                        // Firmware rejected this LZ4 framing -> auto-fallback to compressMode: 0
                        // and re-queue the exact raw BMP4 tile immediately!
                        self.lz4AutoFallbackActive = true
                        self.onImageCompressionFallback?(encoded.mode)
                        if self.pendingImages[patch.containerId] == nil {
                            self.pendingImages[patch.containerId] = PendingImagePatch(
                                containerId: patch.containerId,
                                containerName: patch.containerName,
                                data: patch.data,
                                hash: patch.hash,
                                epoch: imageEpoch,
                                forceUncompressed: true,
                                onResult: patch.onResult
                            )
                        } else {
                            patch.onResult?(result)
                        }
                    } else {
                        patch.onResult?(result)
                    }
                }
            }
            return
        }

        // If audio enable was deferred only behind unmounted images and none remain, fire it now.
        if let targetAudio = pendingAudioEnabled {
            pendingAudioEnabled = nil
            let wasForce = pendingAudioForceSend
            pendingAudioForceSend = false
            if wasForce || targetAudio != audioEnabled {
                sendCommand(name: "audioControl", parameters: ["enabled": targetAudio], executor: executor) { [weak self] result in
                    if case .success = result {
                        self?.audioEnabled = targetAudio
                    }
                }
            }
        }
    }

    private func sendCommand(
        name: String,
        parameters: [String: Any],
        onDone: ((Result<[String: Any], EnterpriseCommandError>) -> Void)? = nil,
        pendingImagePatch: PendingImagePatch? = nil,
        executor: Executor,
        onComplete: ((Result<[String: Any], EnterpriseCommandError>) -> Void)? = nil
    ) {
        inFlight = true
        let epochAtSend = pageEpoch
        executor(name, parameters) { [weak self] result in
            guard let self else { return }
            self.inFlight = false
            switch result {
            case .success:
                self.currentBusyRetries = 0
                if name == "audioControl" {
                    self.currentAudioNotReadyRetries = 0
                }
                onComplete?(result)
                self.pump()
            case .failure(let err):
                let isRetryableOp = ["updateText", "updateImage", "audioControl", "imuControl", "createPage", "rebuildPage", "shutdownPage", "menuSubitemResponse"].contains(name)
                if err == .busy,
                   self.currentBusyRetries < Self.maxBusyRetries,
                   self.ready,
                   isRetryableOp,
                   epochAtSend == self.pageEpoch {
                    if name == "updateImage", let cid = parameters["containerId"] as? Int {
                        self.inFlightImageHashes.removeValue(forKey: cid)
                    }
                    self.currentBusyRetries += 1
                    self.requeueOnBusy(name: name, parameters: parameters, onDone: onDone, pendingImagePatch: pendingImagePatch)
                    self.schedulePump(after: Self.backoffDelay(attempt: self.currentBusyRetries))
                } else if name == "audioControl",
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
                epoch: pageEpoch
            )
        } else if name == "updateImage",
                  let id = parameters["containerId"] as? Int,
                  pendingImages[id] == nil {
            if let orig = pendingImagePatch {
                pendingImages[id] = orig
            } else if let cname = parameters["containerName"] as? String,
                      let data = parameters["data"] as? Data {
                let isUncompressed = (parameters["compressMode"] as? Int ?? 0) == 0
                pendingImages[id] = PendingImagePatch(
                    containerId: id,
                    containerName: cname,
                    data: data,
                    hash: data.hashValue,
                    epoch: pageEpoch,
                    forceUncompressed: isUncompressed,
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
        var hasBothSides: Bool { leftEndpoint != nil && rightEndpoint != nil }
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
    @Published private(set) var lastRingEventAt: Date?
    @Published private(set) var lastSpeakerRole = "-"
    @Published private(set) var bluetoothState: EnterpriseBluetoothState = .unknown
    @Published private(set) var lastClockSyncAt: Date?
    @Published private(set) var clockDriftDetected = false
    @Published private(set) var otaEvent: EnterpriseOtaProgressEvent?
    @Published private(set) var lastImageMetric: G2ImageTransferMetric?
    @Published private(set) var imageUploadCount = 0
    @Published private(set) var imageFailureCount = 0
    @Published private(set) var lz4FallbackNotice: String?
    @Published private(set) var imageProbeStatus: String?
    @Published private(set) var imageProbeRunning = false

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

    var isReady: Bool { readySerialNumber != nil && !readySyncInFlight }

    private let settings: JOATSettings
    private let sdkFactory: SDKFactory
    private let hasInjectedSDKFactory: Bool
    private let foregroundActiveProvider: () -> Bool
    private var sdk: G2NativeSDKProtocol?
    private var sessionOwnerEpoch: UInt64 = 0
    private var discoveredBySerial: [String: [EnterpriseTempleSide: UUID]] = [:]
    private var sideGenerations: [EnterpriseTempleSide: UInt64] = [:]
    private var readySessionGeneration: UInt64?
    private var readySyncInFlight = false
    private var activeOtaOperationId: Int64?
    private var autoConnectAttempted = false
    private var pendingAutoConnectSerial: String?
    private var lastClockSyncOffsetMinutes: Int?
    private var lastPublishedSpeakerRoleAt: Date = .distantPast
    private var driftObservers: [NSObjectProtocol] = []
    #if canImport(CoreBluetooth)
    private var bluetoothMonitor: PassiveBluetoothPowerMonitor?
    #endif

    init(
        licenseStore: EnterpriseLicenseStore = EnterpriseLicenseStore(),
        settings: JOATSettings = .shared,
        sdkFactory: SDKFactory? = nil,
        initialBluetoothState: EnterpriseBluetoothState? = nil,
        foregroundActiveProvider: (() -> Bool)? = nil
    ) {
        self.licenseStore = licenseStore
        self.settings = settings
        self.hasInjectedSDKFactory = (sdkFactory != nil)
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
        self.scheduler.imageCompressionModeProvider = { [weak settings] in
            settings?.enterprise.imageCompressionMode ?? .uncompressed
        }
        self.scheduler.onImageTransferMetric = { [weak self] metric in
            guard let self else { return }
            self.lastImageMetric = metric
            if metric.succeeded {
                self.imageUploadCount += 1
            } else {
                self.imageFailureCount += 1
            }
            Log.add("g2 img \(metric.containerName) mode=\(metric.mode.shortLabel) raw=\(metric.rawBytes)B wire=\(metric.wireBytes)B chunks=\(metric.chunks) ms=\(metric.durationMs) ok=\(metric.succeeded)\(metric.errorSummary.map { " err=\($0)" } ?? "")")
        }
        self.scheduler.onImageCompressionFallback = { [weak self] failedMode in
            guard let self else { return }
            self.lz4FallbackNotice = "\(failedMode.shortLabel) rejected by G2 firmware — fell back to safe BMP4 (mode 0)."
            Log.add("g2 img auto-fallback: \(failedMode.rawValue) rejected -> compressMode=0")
        }
        self.scheduler.executor = { [weak self] name, params, completion in
            guard let self, let sdk = self.sdk, self.isReady else {
                completion(.failure(.notReady))
                return
            }
            sdk.executeEvenHubCommand(name: name, parameters: params, completion: completion)
        }
        installSystemObservers()
    }

    deinit {
        for observer in driftObservers {
            NotificationCenter.default.removeObserver(observer)
        }
    }

    /// Updates observed CoreBluetooth power state and automatically drains any
    /// cold-launch saved-pair connect deferred while Bluetooth was `.unknown`.
    func notifyBluetoothState(_ state: EnterpriseBluetoothState) {
        if bluetoothState != state {
            bluetoothState = state
        }
        switch state {
        case .poweredOn:
            if lastError == EnterpriseBluetoothState.poweredOff.humanDescription
                || lastError == EnterpriseBluetoothState.unauthorized.humanDescription
                || lastError == "G2 pair: bluetoothUnavailable" {
                lastError = nil
            }
            if let pending = pendingAutoConnectSerial, !isReady, overallPhase != .connecting {
                pendingAutoConnectSerial = nil
                if isForegroundActive {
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
        checkClockDrift()
        guard let pending = pendingAutoConnectSerial,
              bluetoothState == .poweredOn,
              !isReady,
              overallPhase != .connecting else { return }
        pendingAutoConnectSerial = nil
        connect(serialNumber: pending)
    }

    func checkClockDrift(now: Date = Date()) {
        guard isReady else { return }
        let currentOffset = TimeZone.current.secondsFromGMT(for: now) / 60
        let offsetChanged = lastClockSyncOffsetMinutes != nil && lastClockSyncOffsetMinutes != currentOffset
        let staleSync = lastClockSyncAt.map { now.timeIntervalSince($0) >= 6 * 3600 } ?? false
        if (offsetChanged || staleSync) && !clockDriftDetected {
            clockDriftDetected = true
            Log.add("enterprise g2 clock drift detected (offsetChanged=\(offsetChanged), stale=\(staleSync))")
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
        if !autoConnectAttempted,
           settings.enterprise.autoConnectSavedPair,
           !isReady,
           let saved = preferredSavedPair() {
            autoConnectAttempted = true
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
        stopScan()
        let saved = settings.enterprise.savedPair(for: serialNumber)
        let left = discoveredBySerial[serialNumber]?[.left] ?? saved.flatMap { UUID(uuidString: $0.leftUUID) }
        let right = discoveredBySerial[serialNumber]?[.right] ?? saved.flatMap { UUID(uuidString: $0.rightUUID) }
        overallPhase = .connecting
        sdk?.connectG2(serialNumber: serialNumber, leftEndpoint: left, rightEndpoint: right)
    }

    func connectSavedPair(_ record: SavedG2EndpointRecord) {
        connect(serialNumber: record.serialNumber)
    }

    func disconnect() {
        stopScan()
        scheduler.setReady(false)
        sdk?.disconnect()
        readySerialNumber = nil
        readySessionGeneration = nil
        readySyncInFlight = false
        sideGenerations.removeAll()
        leftPhase = .disconnected
        rightPhase = .disconnected
        overallPhase = .disconnected
        onPairDisconnected?()
    }

    func syncClockNow(completion: ((Result<Void, Error>) -> Void)? = nil) {
        guard sdk != nil, isReady else {
            completion?(.failure(EnterpriseCommandError.notReady))
            return
        }
        let restoreAudio = scheduler.audioEnabled
        let targetSerial = readySerialNumber
        let targetGen = readySessionGeneration
        scheduler.enqueueShutdown(exitMode: 0) { [weak self] in
            guard let self,
                  let sdk = self.sdk,
                  self.readySerialNumber == targetSerial,
                  self.readySessionGeneration == targetGen else {
                completion?(.failure(EnterpriseCommandError.notReady))
                return
            }
            self.readySyncInFlight = true
            sdk.syncTime { [weak self] result in
                guard let self,
                      self.readySerialNumber == targetSerial,
                      self.readySessionGeneration == targetGen else {
                    completion?(.failure(EnterpriseCommandError.disconnected))
                    return
                }
                self.readySyncInFlight = false
                switch result {
                case .success:
                    self.lastClockSyncAt = Date()
                    self.lastClockSyncOffsetMinutes = TimeZone.current.secondsFromGMT() / 60
                    self.clockDriftDetected = false
                    if self.lastError?.hasPrefix("Clock sync failed:") == true {
                        self.lastError = nil
                    }
                    Log.add("enterprise g2 clock synced")
                case .failure(let err):
                    self.lastError = "Clock sync failed: \(err)"
                }
                if let restore = self.onRestoreWorkspace {
                    restore()
                } else if let sn = self.readySerialNumber {
                    self.onPairReady?(sn)
                }
                if restoreAudio {
                    self.scheduler.enqueueAudioControl(enabled: true, force: true)
                }
                completion?(result)
            }
        }
    }

    func startFirmwareOTA(firmwareData: Data, targetVersion: String, completion: ((Result<Int64, Error>) -> Void)? = nil) {
        guard sdk != nil, isReady else {
            completion?(.failure(EnterpriseCommandError.notReady))
            return
        }
        scheduler.enqueueShutdown(exitMode: 0) { [weak self] in
            guard let self, let sdk = self.sdk, self.isReady else {
                completion?(.failure(EnterpriseCommandError.notReady))
                return
            }
            do {
                let opId = try sdk.startOta(firmware: firmwareData, targetVersion: targetVersion)
                self.activeOtaOperationId = opId
                completion?(.success(opId))
            } catch {
                self.lastError = "OTA failed: \(error)"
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

    func restoreWorkspaceOnGlasses() {
        guard isReady else { return }
        onRestoreWorkspace?()
    }

    /// Re-enables LZ4 attempts after the user changes `imageCompressionMode` in settings.
    func applyImageCompressionMode(_ mode: EnterpriseImageCompressionMode) {
        settings.enterprise.imageCompressionMode = mode
        scheduler.resetCompressionFallback()
        lz4FallbackNotice = nil
        scheduler.invalidateImageCache()
    }

    /// Live hardware benchmark/probe: temporarily opens a dedicated visual test card on the G2
    /// glasses, uploads a 240x80 BMP4 encoded with `mode`, logs exact firmware ACK + byte count
    /// + transfer ms, and restores the active workspace on completion (or tap).
    func testImageCompressionOnHardware(
        mode: EnterpriseImageCompressionMode,
        completion: ((G2ImageTransferMetric?) -> Void)? = nil
    ) {
        guard isReady, sdk != nil else {
            imageProbeStatus = "Connect your G2 glasses first."
            completion?(nil)
            return
        }
        imageProbeRunning = true
        imageProbeStatus = "Testing \(mode.shortLabel) on glasses…"
        scheduler.resetCompressionFallback()
        lz4FallbackNotice = nil

        let w = 240, h = 80
        var levels = [UInt8](repeating: 0, count: w * h)
        // High-contrast border + diagonal stripes + center bars so the wearer can instantly see
        // whether G2 firmware actually decoded pixels (not just ACKed an unreadable payload!).
        for y in 0..<h {
            for x in 0..<w {
                let border = (x < 3 || x >= w - 3 || y < 3 || y >= h - 3)
                let stripes = ((x + y) / 10) % 2 == 0 && x >= 16 && x < 96 && y >= 16 && y < h - 16
                let bars = x >= 116 && x < w - 16 && y >= 16 && y < h - 16 && ((y / 8) % 2 == 0)
                if border || stripes || bars { levels[y * w + x] = 14 }
            }
        }
        guard let rawBMP = G2BMP4Encoder.encode4BitLevels(levels, width: w, height: h) else {
            imageProbeRunning = false
            imageProbeStatus = "Failed to build test BMP4."
            completion?(nil)
            return
        }
        let encoded = G2ImageCodec.encode(rawBMP, mode: mode)
        let pageParams: [String: Any] = [
            "textObjects": [[
                "containerId": 1,
                "containerName": "probe-txt",
                "xPosition": 16,
                "yPosition": 16,
                "width": 544,
                "height": 72,
                "content": "LZ4 TEST: \(mode.shortLabel)\n\(encoded.rawByteCount)B -> \(encoded.wireByteCount)B (\(encoded.chunkCount) chunk)\nCheck box below — double-tap to exit",
                "textColor": 4,
                "borderWidth": 0,
                "borderColor": 0,
                "borderRadius": 0,
                "paddingLength": 4,
                "isEventCapture": true,
            ]],
            "imageObjects": [[
                "containerId": 29,
                "containerName": "probe-img",
                "xPosition": 168,
                "yPosition": 120,
                "width": w,
                "height": h,
            ]],
        ]
        let pageCmd = scheduler.hasPageLease ? "rebuildPage" : "createPage"
        var fullPageParams = pageParams
        if pageCmd == "createPage" { fullPageParams["widgetId"] = G2DisplayLimits.widgetId }

        let prevMode = settings.enterprise.imageCompressionMode
        settings.enterprise.imageCompressionMode = mode
        scheduler.enqueuePage(name: pageCmd, parameters: fullPageParams)
        let startedAt = Date()
        scheduler.enqueueImageUpdate(
            containerId: 29,
            containerName: "probe-img",
            bmp4Data: rawBMP,
            forceUncompressed: (mode == .uncompressed)
        ) { [weak self] result in
            guard let self else { return }
            let ms = max(0, Int((Date().timeIntervalSince(startedAt) * 1000.0).rounded()))
            self.imageProbeRunning = false
            switch result {
            case .success:
                let metric = G2ImageTransferMetric(
                    containerName: "probe-img",
                    mode: mode,
                    compressMode: encoded.compressMode,
                    rawBytes: encoded.rawByteCount,
                    wireBytes: encoded.wireByteCount,
                    chunks: encoded.chunkCount,
                    durationMs: ms,
                    succeeded: true,
                    errorSummary: nil,
                    at: Date()
                )
                self.imageProbeStatus = "ACK OK · \(mode.shortLabel): \(encoded.rawByteCount)B -> \(encoded.wireByteCount)B (\(encoded.chunkCount)ch) in \(ms) ms. Verify striped box is visible on glass!"
                completion?(metric)
            case .failure(let err):
                self.settings.enterprise.imageCompressionMode = prevMode
                self.imageProbeStatus = "FAILED (\(err.rawValue)) for \(mode.shortLabel) after \(ms) ms — restored \(prevMode.shortLabel)."
                completion?(nil)
            }
        }
    }

    // MARK: - Private SDK Lifecycle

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
        let epoch = sessionOwnerEpoch
        #if canImport(EvenDevicesSDK)
        if let real = sdk as? RealEvenDevicesG2Adapter {
            real.retireOwner()
        }
        #endif
        sdk?.stopScan()
        sdk?.disconnect()
        sdk = try sdkFactory(
            Self.namespace,
            licenseData,
            true,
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

    private func handleConnectionEvent(_ event: EnterpriseConnectionEvent) {
        if event.phase == .discovered, let side = event.side, let endpoint = event.endpointID {
            discoveredBySerial[event.serialNumber, default: [:]][side] = endpoint
            rebuildCandidates()
            return
        }

        if let side = event.side {
            sideGenerations[side] = event.sessionGeneration
            switch side {
            case .left:
                if leftPhase != event.phase { leftPhase = event.phase }
            case .right:
                if rightPhase != event.phase { rightPhase = event.phase }
            }
        } else {
            if overallPhase != event.phase { overallPhase = event.phase }
        }

        if let failure = event.failure {
            if failure == "bluetoothUnavailable" && (bluetoothState == .unknown || bluetoothState == .resetting) {
                pendingAutoConnectSerial = event.serialNumber.isEmpty ? preferredSavedPair()?.serialNumber : event.serialNumber
                if overallPhase != .disconnected { overallPhase = .disconnected }
            } else {
                let text = failure == "bluetoothUnavailable"
                    ? bluetoothState.humanDescription
                    : "G2 \(event.side?.rawValue ?? "pair"): \(failure)"
                if lastError != text { lastError = text }
            }
        }

        if event.phase == .ready && event.side == nil {
            if readySerialNumber == event.serialNumber,
               readySessionGeneration == event.sessionGeneration,
               (isReady || readySyncInFlight) {
                return
            }
            if overallPhase != .ready { overallPhase = .ready }
            readySerialNumber = event.serialNumber
            readySessionGeneration = event.sessionGeneration
            pendingAutoConnectSerial = nil
            if lastError != nil { lastError = nil }
            persistDiscoveredEndpointsIfAvailable(serialNumber: event.serialNumber)
            Log.add("enterprise g2 pair ready sn=\(EnterpriseLicenseStore.maskSerial(event.serialNumber))")
            completeReadySequence(serialNumber: event.serialNumber, sessionGeneration: event.sessionGeneration)
            return
        }

        let matchesReadyOwner = event.serialNumber == readySerialNumber && event.sessionGeneration == readySessionGeneration
        if event.phase == .connecting ||
            (matchesReadyOwner && event.phase != .ready && event.failure != "busy") {
            let wasReady = readySerialNumber != nil
            readySerialNumber = nil
            readySessionGeneration = nil
            readySyncInFlight = false
            scheduler.setReady(false)
            if wasReady {
                onPairDisconnected?()
            }
        }
    }

    private func completeReadySequence(serialNumber: String, sessionGeneration: UInt64) {
        if settings.enterprise.autoSyncTimeOnConnect, !scheduler.hasPageLease, !scheduler.isPageActive, let sdk {
            readySyncInFlight = true
            sdk.syncTime { [weak self] result in
                guard let self,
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
        // Fast path for 10-50 Hz glasses PCM audio (`enterprise-ios-sdk.md:420-421`):
        // avoid mutating `@Published` properties on every audio packet so SwiftUI
        // never re-renders the view tree dozens of times per second on the main queue.
        if event.event == "audioEvent",
           let pcm = event.details["audioPcm"] as? Data {
            let role = (event.details["speakerRole"] as? String) ?? "unknown"
            let direction = event.details["direction"] as? Int
            lastAudioDirection = direction
            let now = Date()
            if role != lastSpeakerRole && (lastSpeakerRole == "-" || now.timeIntervalSince(lastPublishedSpeakerRoleAt) >= 1.5) {
                lastPublishedSpeakerRoleAt = now
                lastSpeakerRole = role
            }
            onAudioPCM?(pcm, role, direction)
            return
        }

        if event.heartbeatCount > heartbeatCount {
            heartbeatCount = event.heartbeatCount
        }
        scheduler.noteHubLifecycleEvent(
            phase: event.phase,
            event: event.event,
            hasPageSessionId: event.details["pageSessionId"] != nil
        )

        if (event.details["source"] as? String) == "ring" {
            ringGestureCount += 1
            lastRingEventAt = Date()
        }

        if let failure = event.failure {
            if failure != "busy" {
                let text = "EvenHub \(event.phase): \(failure)"
                if lastError != text { lastError = text }
            }
        } else if event.phase == "active", lastError?.hasPrefix("EvenHub ") == true {
            lastError = nil
        }
        onHubEvent?(event)
    }

    private func handleOtaEvent(_ event: EnterpriseOtaProgressEvent) {
        otaEvent = event
        if event.phase == "succeeded" || event.phase == "failed" || event.phase == "cancelled" {
            if activeOtaOperationId == event.operation {
                activeOtaOperationId = nil
            }
            if let failure = event.failure {
                lastError = "OTA \(event.phase): \(failure)"
            }
        }
    }

    private func persistDiscoveredEndpointsIfAvailable(serialNumber: String) {
        guard let map = discoveredBySerial[serialNumber],
              let left = map[.left],
              let right = map[.right] else { return }
        settings.enterprise.upsertSavedPair(SavedG2EndpointRecord(
            serialNumber: serialNumber,
            leftUUID: left.uuidString,
            rightUUID: right.uuidString,
            lastConnectedAt: Date()
        ))
    }

    private func rebuildCandidates() {
        let licensed = Set(licenseSummary?.serialNumbers ?? [])
        candidates = discoveredBySerial.keys.sorted().map { sn in
            let map = discoveredBySerial[sn] ?? [:]
            return CandidateDevice(
                serialNumber: sn,
                leftEndpoint: map[.left],
                rightEndpoint: map[.right],
                isLicensed: licensed.contains(sn)
            )
        }
    }
}
