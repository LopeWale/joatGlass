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
    /// JOAT's existing start-to-start spacing policy. Enterprise beta.17
    /// serializes commands but does not document a 100 ms image minimum.
    static let imageGapSeconds: TimeInterval = 0.110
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
        let forceUncompressed: Bool
        let allowFallbackOnReject: Bool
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
    var imageCompressionModeProvider: () -> EnterpriseImageCompressionMode = { .uncompressed }
    var onImageTransferMetric: ((G2ImageTransferMetric) -> Void)?
    var onCommandMetric: ((G2CommandTimingMetric) -> Void)?
    var onImageCompressionFallback: ((EnterpriseImageCompressionMode) -> Void)?
    var onAudioStateChanged: ((Bool) -> Void)?

    private(set) var pageEpoch: UInt64 = 0
    private(set) var isPageActive = false
    private(set) var hasPageLease = false
    private(set) var inFlightCommand: String?
    private(set) var commandSequence: UInt64 = 0
    var inFlight: Bool { inFlightCommand != nil }
    private(set) var audioEnabled = false
    private(set) var lz4AutoFallbackActive = false

    var hasPendingImages: Bool { !pendingImages.isEmpty || inFlightCommand == "updateImage" }
    var hasPendingAudioEnable: Bool { pendingAudioEnabled == true }
    // A queued create reserves the lease before the SDK has a page. If a
    // new layout replaces it, the replacement still needs its own widget ID.
    var needsPageCreation: Bool {
        !hasPageLease || (!isPageActive && pendingLifecycle.contains { $0.name == "createPage" })
    }
    var pageTransitionPending: Bool {
        !pendingLifecycle.isEmpty || failedPageEpoch == pageEpoch ||
            inFlightCommand == "createPage" || inFlightCommand == "rebuildPage" || inFlightCommand == "shutdownPage"
    }
    var hasPendingWork: Bool {
        inFlight || !pendingLifecycle.isEmpty || !pendingUnpaged.isEmpty || !pendingMenuResponses.isEmpty
            || pendingAudioEnabled != nil || pendingImuControl != nil || !pendingText.isEmpty || !pendingImages.isEmpty
    }

    private var ready = false
    private var failedPageEpoch: UInt64?
    private var lastImageStartedAt: TimeInterval = -.infinity
    private var lastSentImages: [Int: Data] = [:]
    private var inFlightImages: [Int: Data] = [:]
    private var consecutiveTextDispatches = 0
    private var lastDispatchedTextId = 0
    private var pendingLifecycle: [PendingLifecycleOp] = []
    private var pendingUnpaged: [PendingUnpagedOp] = []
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
            isPageActive = false
            hasPageLease = false
            inFlightCommand = nil
            inFlightPlainImage = false
            let wasAudioEnabled = audioEnabled
            audioEnabled = false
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
            lastImageStartedAt = -.infinity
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

    func noteHubLifecycleEvent(phase: String, event: String? = nil, hasPageSessionId: Bool = true, failure: String? = nil) {
        switch phase {
        case "active", "heartbeat":
            if event == "menuStartup" && !hasPageLease {
                isPageActive = false
            } else {
                isPageActive = true
                hasPageLease = true
            }
        case "closed", "failed":
            if phase == "failed", inFlightPlainImage {
                inFlightPlainImage = false
                Log.recordMetric("g2 image failure seq=\(commandSequence) reason=\(failure ?? "-")")
            }
            isPageActive = false
            hasPageLease = false
            setAudioEnabledState(false)
            imuEnabled = false
            pendingImuControl = nil
            pendingMenuResponses.removeAll()
            lastSentImages.removeAll()
            inFlightImages.removeAll()
            consecutiveTextDispatches = 0
            drainCloseWaiters()
        case "input":
            if !hasPageSessionId {
                isPageActive = false
                hasPageLease = false
                setAudioEnabledState(false)
                imuEnabled = false
                pendingImuControl = nil
                pendingMenuResponses.removeAll()
            }
        default:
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
        failedPageEpoch = nil
        pendingIntentionalCloseEvent = false
        let supersededText = pendingText
        let supersededImages = pendingImages
        pendingMenuResponses.removeAll()
        pendingText.removeAll()
        pendingImages.removeAll()
        if effectiveName == "createPage" || effectiveName == "rebuildPage" {
            hasPageLease = true
            lastSentImages.removeAll()
            inFlightImages.removeAll()
            consecutiveTextDispatches = 0
            lastDispatchedTextId = 0
            pendingLifecycle.removeAll { $0.name == "createPage" || $0.name == "rebuildPage" }
        }
        supersededText.values.forEach { $0.onResult?(.failure(.cancelled)) }
        supersededImages.values.forEach { $0.onResult?(.failure(.cancelled)) }
        pendingLifecycle.append(PendingLifecycleOp(name: effectiveName, parameters: effectiveParams, onDone: completion))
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
        pendingImuControl = nil
        pendingLifecycle.removeAll { $0.name != "shutdownPage" }
        supersededText.values.forEach { $0.onResult?(.failure(.cancelled)) }
        supersededImages.values.forEach { $0.onResult?(.failure(.cancelled)) }
        pendingLifecycle.append(PendingLifecycleOp(name: "shutdownPage", parameters: ["exitMode": exitMode], onDone: nil))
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
        pendingText[containerId] = PendingTextPatch(
            containerId: containerId,
            containerName: containerName,
            content: content,
            textColor: textColor,
            epoch: pageEpoch,
            onResult: onResult
        )
        pump()
    }

    func enqueueImageUpdate(
        containerId: Int,
        containerName: String,
        bmp4Data: Data,
        forceUncompressed: Bool = false,
        allowFallbackOnReject: Bool = true,
        onResult: ((Result<[String: Any], EnterpriseCommandError>) -> Void)? = nil
    ) {
        guard failedPageEpoch != pageEpoch else {
            onResult?(.failure(.cancelled))
            return
        }
        // The in-flight picture will replace the last ACK. Compare against that
        // future state so A -> B -> A restores A if B already left the queue.
        let queued = pendingImages[containerId]
        if !forceUncompressed, allowFallbackOnReject,
           queued?.forceUncompressed != true, queued?.allowFallbackOnReject != false,
           (inFlightImages[containerId] ?? lastSentImages[containerId]) == bmp4Data {
            pendingImages.removeValue(forKey: containerId)?.onResult?(.failure(.cancelled))
            return
        }
        pendingImages[containerId] = PendingImagePatch(
            containerId: containerId,
            containerName: containerName,
            data: bmp4Data,
            epoch: pageEpoch,
            forceUncompressed: forceUncompressed,
            allowFallbackOnReject: allowFallbackOnReject,
            onResult: onResult
        )
        if queued?.data != bmp4Data { queued?.onResult?(.failure(.cancelled)) }
        pump()
    }

    func resetCompressionFallback() {
        lz4AutoFallbackActive = false
    }

    func invalidateImageCache() {
        lastSentImages.removeAll()
    }

    func enqueueAudioControl(enabled: Bool, force: Bool = false) {
        if !force && inFlightCommand != "audioControl" && pendingAudioEnabled == nil && audioEnabled == enabled {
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
                hasPageLease = false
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
            let opEpoch = pageEpoch
            sendCommand(name: op.name, parameters: op.parameters, onDone: op.onDone, executor: executor) { [weak self] result in
                guard let self else { return }
                var keepLeaseForAwaitingExit = false
                switch result {
                case .success(let info):
                    if op.name == "createPage" || op.name == "rebuildPage" {
                        self.isPageActive = true
                        self.hasPageLease = true
                    } else if op.name == "shutdownPage" {
                        // `G2EvenHubSession.swift:290-298`: exitMode=1 returns `awaitingExit: true`
                        // and keeps the page lease + 5 s heartbeat alive until scoped `exit`.
                        if (info["awaitingExit"] as? Bool) == true {
                            keepLeaseForAwaitingExit = true
                            self.isPageActive = true
                            self.hasPageLease = true
                        } else {
                            self.isPageActive = false
                            self.hasPageLease = false
                            self.setAudioEnabledState(false)
                        }
                    }
                case .failure:
                    if op.name == "createPage" || op.name == "rebuildPage" {
                        self.hasPageLease = self.isPageActive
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
                        self.isPageActive = false
                        self.hasPageLease = false
                        self.setAudioEnabledState(false)
                    }
                }
                if op.name == "shutdownPage" && !keepLeaseForAwaitingExit {
                    self.drainCloseWaiters()
                }
                op.onDone?(result)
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

        // Audio control (`enabled: false` or `enabled: true`) is a single 1-packet EvenHub command
        // (`< 40 ms` RTT) and MUST dispatch immediately once `isPageActive == true` so first power-on
        // under `Always On (Glasses Mic)` never leaves the 4-mic array muted behind multi-second or
        // failed initial image uploads (`https://hub.evenrealities.com/docs/enterprise/native`).
        if let targetAudio = pendingAudioEnabled {
            pendingAudioEnabled = nil
            let wasForce = pendingAudioForceSend
            pendingAudioForceSend = false
            if wasForce || targetAudio != audioEnabled {
                sendCommand(name: "audioControl", parameters: ["enabled": targetAudio], executor: executor) { [weak self] result in
                    guard let self, self.isPageActive, self.hasPageLease else { return }
                    switch result {
                    case .success:
                        // The SDK opened the mic, but capture was already cancelled.
                        // Send the mute even though the app still reports closed.
                        if targetAudio && self.pendingAudioEnabled == false {
                            self.pendingAudioForceSend = true
                            return
                        }
                        self.setAudioEnabledState(targetAudio, forceNotify: true)
                    case .failure:
                        if targetAudio {
                            self.setAudioEnabledState(false, forceNotify: true)
                        }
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
                    if let self, self.isPageActive, self.hasPageLease, case .success = result {
                        self.imuEnabled = targetImu.enabled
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
        if prioritizedImageIds.isEmpty {
            consecutiveTextDispatches = 0
        }
        let hasUnmountedInitialImage = prioritizedImageIds.contains { lastSentImages[$0] == nil }
        // Let firmware text use the host pacing gap between pictures. Once the
        // next upload is eligible, bound the burst so a live feed cannot starve it.
        let imagePathReady = ProcessInfo.processInfo.systemUptime - lastImageStartedAt >= Self.imageGapSeconds
        let textBudget = hasUnmountedInitialImage ? 2 : 4
        let imageShouldPreemptText = !prioritizedImageIds.isEmpty && imagePathReady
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
            let elapsed = ProcessInfo.processInfo.systemUptime - lastImageStartedAt
            if elapsed < Self.imageGapSeconds {
                schedulePump(after: Self.imageGapSeconds - elapsed)
                return
            }
            pendingImages.removeValue(forKey: nextImageId)
            consecutiveTextDispatches = 0
            inFlightImages[patch.containerId] = patch.data
            let imageEpoch = patch.epoch
            let requestedMode: EnterpriseImageCompressionMode = (patch.forceUncompressed || lz4AutoFallbackActive)
                ? .uncompressed
                : imageCompressionModeProvider()
            let encoded = G2ImageCodec.encode(patch.data, mode: requestedMode)
            let startedAt = ProcessInfo.processInfo.systemUptime
            lastImageStartedAt = startedAt
            let params: [String: Any] = [
                "containerId": patch.containerId,
                "containerName": patch.containerName,
                "data": encoded.data,
                "compressMode": encoded.compressMode,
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
                self.inFlightImages.removeValue(forKey: patch.containerId)
                switch result {
                case .success:
                    self.lastSentImages[patch.containerId] = patch.data
                    patch.onResult?(result)
                case .failure(let err):
                    if self.lastImageStartedAt == startedAt {
                        self.lastImageStartedAt = -.infinity
                    }
                    if (err == .deviceRejected || err == .transportFailed) && encoded.compressMode == 2 && !patch.forceUncompressed && patch.allowFallbackOnReject {
                        // Firmware rejected or timed out on this LZ4 framing -> permanently fall back to compressMode=0.
                        // `G2EvenHubSession.fail(page)` retires the active page when updateImage fails
                        // after its native retry (`G2EvenHubSession.swift:263-265, 272-274, 415-419`): ONLY
                        // re-queue in-place if the page lease is still live; otherwise report the
                        // failure so page recovery cleanly rebuilds with compressMode=0!
                        self.lz4AutoFallbackActive = true
                        self.onImageCompressionFallback?(encoded.mode)
                        if self.isPageActive && self.hasPageLease && self.pendingImages[patch.containerId] == nil {
                            self.pendingImages[patch.containerId] = PendingImagePatch(
                                containerId: patch.containerId,
                                containerName: patch.containerName,
                                data: patch.data,
                                epoch: imageEpoch,
                                forceUncompressed: true,
                                allowFallbackOnReject: false,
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
        executor: Executor,
        onComplete: ((Result<[String: Any], EnterpriseCommandError>) -> Void)? = nil
    ) {
        commandSequence &+= 1
        let sequence = commandSequence
        inFlightCommand = name
        inFlightPlainImage = name == "updateImage" && (parameters["compressMode"] as? Int ?? 0) == 0
        let epochAtSend = pageEpoch
        let startedAt = ProcessInfo.processInfo.systemUptime
        let audioAtSend = audioEnabled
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
                let isRetryableOp = ["updateText", "updateImage", "audioControl", "imuControl", "createPage", "rebuildPage", "shutdownPage", "menuSubitemResponse"].contains(name)
                if err == .busy,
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
                let isUncompressed = (parameters["compressMode"] as? Int ?? 0) == 0
                pendingImages[id] = PendingImagePatch(
                    containerId: id,
                    containerName: cname,
                    data: data,
                    epoch: pageEpoch,
                    forceUncompressed: isUncompressed,
                    allowFallbackOnReject: true,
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
    @Published private(set) var lastControlInput: String?
    @Published private(set) var restartingControls = false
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

    var hasAuthenticatedPair: Bool { readySerialNumber != nil }
    var isReady: Bool { readySerialNumber != nil && !readySyncInFlight }
    var hasActiveOtaOperation: Bool { activeOtaOperationId != nil }

    /// Minimum interval before repeating automatic `0x80` `syncTime` across transient BLE reconnects
    /// when no timezone or system-clock drift was detected. Initial connect (`lastClockSyncAt == nil`)
    /// and any reconnect with `clockDriftDetected == true` ALWAYS sync immediately.
    static let minAutoClockResyncInterval: TimeInterval = 30 * 60

    /// Dead-man fallback threshold strictly exceeding `EvenDevicesSDK`'s max 30 s `G2ReconnectBackoff`
    /// (`G2ReconnectBackoff.swift:15`) so host supervision never races `readyRecoveryPair`.
    static let nativeDisconnectDeadmanSeconds: TimeInterval = 32.0

    private static let nonRetryableFailures: Set<String> = [
        "proofNotFound",
        "authorizationMalformedResult",
        "authorizationSerialMismatch",
        "authorizationSignatureRejected",
        "businessAuthorizationViolation",
        "bluetoothUnavailable",
    ]

    static let otaInProgressMessage = "A firmware update is running. Use Cancel OTA if you need to stop it."
    static let serviceMissingMessage = "These glasses did not offer the Enterprise connection. Update them to firmware 2.5.0 or later in the Even Realities app, then tap Connect."
    /// Failed service discovery reports the same error as old firmware, so a pair that has
    /// worked before gets a few tries before reconnecting stops.
    static let serviceMissingRetryLimit = 3

    static func autoReconnectBackoffDelay(attempt: Int) -> TimeInterval {
        let table: [TimeInterval] = [1.2, 2.5, 5.0, 10.0, 20.0]
        return table[min(max(0, attempt - 1), table.count - 1)]
    }

    private let settings: JOATSettings
    private let sdkFactory: SDKFactory
    private let hasInjectedSDKFactory: Bool
    private let foregroundActiveProvider: () -> Bool
    private let preConnectDiscoveryTimeout: TimeInterval
    private var sdk: G2NativeSDKProtocol?
    private var sessionOwnerEpoch: UInt64 = 0
    private var latestSessionGeneration: UInt64 = 0
    private var discoveredBySerial: [String: [EnterpriseTempleSide: UUID]] = [:]
    /// Tracks sides discovered via `.discovered` in the CURRENT `EvenDevicesG2SDK` instance since
    /// the last Bluetooth reset (`EvenDevicesG2SDK.swift:477-492, 768`). When both `.left` and `.right`
    /// are cached in `EvenDevicesG2SDK.candidates[sn]`, `connectG2(serialNumber: sn, endpointIDs: nil)`
    /// skips CoreBluetooth UUID retrieval and reconnects even while the iPhone is locked in background.
    private var sdkCachedSidesBySerial: [String: Set<EnterpriseTempleSide>] = [:]
    private var sideGenerations: [EnterpriseTempleSide: UInt64] = [:]
    private var readySessionGeneration: UInt64?
    private var hubPageID: UInt32?
    private var readySyncInFlight = false
    /// Published so Settings can lock its connection buttons for the length of an update.
    @Published private var activeOtaOperationId: Int64?
    /// The glasses reconnected during an update; finish the ready steps once it ends.
    private var readyDeferredForOta = false
    private var serviceMissingFailureCount = 0
    private var autoConnectAttempted = false
    // Explicit Disconnect cancels reconnect intent until Connect or re-enabling auto-connect.
    private var manuallyDisconnected = false
    private var pendingAutoConnectSerial: String?
    private var desiredAutoReconnectSerial: String?
    private var preConnectDiscoverySerial: String?
    private var preConnectDiscoveryWork: DispatchWorkItem?
    private var autoReconnectWork: DispatchWorkItem?
    private var disconnectedWatchdogWork: DispatchWorkItem?
    private var waitingForForegroundRescueWork: DispatchWorkItem?
    private var autoReconnectFailureCount = 0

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
    private var sawBackgroundWaitingForForeground = false
    private var lastClockSyncOffsetMinutes: Int?
    private var lastPublishedSpeakerRoleAt: Date = .distantPast
    private var pendingGestureAt: Date?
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
        let sides = sdkCachedSidesBySerial[serialNumber] ?? []
        return sides.contains(.left) && sides.contains(.right)
    }

    /// True whenever `EvenDevicesG2SDK` already owns an in-flight connection, auth,
    /// foreground-wait, or reconnect backoff so manual deferred connect calls never
    /// collide (`.busy`) or wipe `readyRecoveryPair` (`EvenDevicesG2SDK.swift:196-208`).
    var isConnectInProgressOrRetrying: Bool {
        if readySyncInFlight || preConnectDiscoveryWork != nil { return true }
        let activePhases: Set<EnterpriseConnectionPhase> = [
            .connecting, .waitingForForeground, .enterpriseAuthorizing, .businessAuthenticating, .retrying,
        ]
        return activePhases.contains(overallPhase)
            || activePhases.contains(leftPhase)
            || activePhases.contains(rightPhase)
    }

    init(
        licenseStore: EnterpriseLicenseStore = EnterpriseLicenseStore(),
        settings: JOATSettings = .shared,
        sdkFactory: SDKFactory? = nil,
        initialBluetoothState: EnterpriseBluetoothState? = nil,
        foregroundActiveProvider: (() -> Bool)? = nil,
        preConnectDiscoveryTimeout: TimeInterval? = nil
    ) {
        self.licenseStore = licenseStore
        self.settings = settings
        self.hasInjectedSDKFactory = (sdkFactory != nil)
        // Covers >= 2 full Apple low-power BLE peripheral advertising intervals (2 x 1.285 s = 2.57 s)
        // so sleeping G2 temples populate `EvenDevicesG2SDK.candidates[sn]` on foreground connect (exits
        // immediately in ~100-300 ms via `.discovered` once both sides advertise, `line 2727`).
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
        self.scheduler.imageCompressionModeProvider = { [weak settings] in
            settings?.enterprise.imageCompressionMode ?? .uncompressed
        }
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
            Log.recordMetric("g2 img \(metric.containerName) seq=\(self.scheduler.commandSequence) mode=\(metric.mode.shortLabel) raw=\(metric.rawBytes)B wire=\(metric.wireBytes)B chunks=\(metric.chunks) ms=\(metric.durationMs) ok=\(metric.succeeded)\(metric.errorSummary.map { " err=\($0)" } ?? "")")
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
                    if let gAt = self.pendingGestureAt {
                        let gMs = max(0, Int((metric.at.timeIntervalSince(gAt) * 1000.0).rounded()))
                        if gMs <= 15_000 { self.lastGestureToAckMs = gMs }
                        self.pendingGestureAt = nil
                    }
                    Log.recordMetric("g2 ble \(metric.command) rtt=\(metric.durationMs)ms audio=\(metric.audioActive ? "on" : "off") retries=\(metric.retries)")
                case "updateText":
                    self.lastTextRttMs = metric.durationMs
                    self.recentTextRttSamples.append(metric.durationMs)
                    if self.recentTextRttSamples.count > 16 {
                        self.recentTextRttSamples.removeFirst(self.recentTextRttSamples.count - 16)
                    }
                    let sum = self.recentTextRttSamples.reduce(0, +)
                    self.avgTextRttMs = sum / max(1, self.recentTextRttSamples.count)
                    if let gAt = self.pendingGestureAt {
                        let gMs = max(0, Int((metric.at.timeIntervalSince(gAt) * 1000.0).rounded()))
                        if gMs <= 15_000 { self.lastGestureToAckMs = gMs }
                        self.pendingGestureAt = nil
                    }
                default:
                    break
                }
            }
        }
        self.scheduler.onImageCompressionFallback = { [weak self] failedMode in
            guard let self else { return }
            self.settings.enterprise.imageCompressionMode = .uncompressed
            self.lz4FallbackNotice = "\(failedMode.shortLabel) rejected by G2 firmware — fell back to safe BMP4 (mode 0)."
            Log.recordMetric("g2 img auto-fallback: \(failedMode.rawValue) rejected -> compressMode=0")
        }
        self.scheduler.executor = { [weak self] name, params, completion in
            // The SDK refuses page commands while it owns the link for an update.
            guard let self, let sdk = self.sdk, self.isReady, self.activeOtaOperationId == nil else {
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
        autoReconnectWork?.cancel()
        autoReconnectWork = nil
        disconnectedWatchdogWork?.cancel()
        disconnectedWatchdogWork = nil
        waitingForForegroundRescueWork?.cancel()
        waitingForForegroundRescueWork = nil
        if cancelPreConnect {
            preConnectDiscoveryWork?.cancel()
            preConnectDiscoveryWork = nil
            preConnectDiscoverySerial = nil
        }
    }

    private func armForegroundWaitingStallRescueIfNeeded(serialNumber: String) {
        guard settings.enterprise.autoConnectSavedPair,
              activeOtaOperationId == nil,
              !serialNumber.isEmpty else { return }
        waitingForForegroundRescueWork?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.waitingForForegroundRescueWork = nil
            guard self.settings.enterprise.autoConnectSavedPair,
                  self.activeOtaOperationId == nil,
                  !self.hasAuthenticatedPair,
                  !self.isReady,
                  self.isForegroundActive,
                  self.overallPhase == .waitingForForeground else { return }
            self.sawBackgroundWaitingForForeground = false
            self.leftPhase = .disconnected
            self.rightPhase = .disconnected
            self.overallPhase = .disconnected
            self.autoReconnectFailureCount = 0
            self.connect(serialNumber: serialNumber)
        }
        waitingForForegroundRescueWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.95, execute: work)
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
                    self.cancelReconnectTimers(cancelPreConnect: false)
                } else if self.desiredAutoReconnectSerial == nil {
                    self.manuallyDisconnected = false
                    self.desiredAutoReconnectSerial = self.readySerialNumber ?? self.preferredSavedPair()?.serialNumber
                }
                // Keep the live `EvenDevicesG2SDK`'s `autoReconnect` aligned with the Settings toggle
                // whenever idle so toggling OFF actually disables SDK-level autoReconnect.
                if !self.isReady && !self.isConnectInProgressOrRetrying,
                   self.activeOtaOperationId == nil,
                   self.sdk != nil,
                   let data = self.licenseStore.loadRawData() {
                    try? self.initializeSDK(with: data, autoReconnectOverride: enabled)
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
        }
        if state != .poweredOn && state != .unknown {
            // `EvenDevicesG2SDK.swift:768` clears `candidates.removeAll()` whenever CoreBluetooth
            // leaves `.poweredOn` (excluding initial `.unknown`). Mirror that boundary exactly so
            // background reconnect never assumes stale `candidates` survived a Bluetooth reset.
            sdkCachedSidesBySerial.removeAll()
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
               let target = interruptedScan ?? readySerialNumber ?? desiredAutoReconnectSerial ?? preferredSavedPair()?.serialNumber {
                desiredAutoReconnectSerial = target
                pendingAutoConnectSerial = target
            }
        }
        guard !manuallyDisconnected else { return }
        switch state {
        case .poweredOn:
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
        checkClockDrift()
        guard !manuallyDisconnected, bluetoothState == .poweredOn, activeOtaOperationId == nil, !hasAuthenticatedPair, !isReady else { return }
        if sawBackgroundWaitingForForeground && overallPhase == .waitingForForeground {
            // `EvenDevicesG2SDK` drains `pendingConnection` synchronously on `didBecomeActiveNotification`
            // (`EvenDevicesG2SDK.swift:152-159`), immediately transitioning out of `.waitingForForeground`.
            // If `overallPhase` is STILL `.waitingForForeground` after returning from background, rescue it now.
            sawBackgroundWaitingForForeground = false
            leftPhase = .disconnected
            rightPhase = .disconnected
            overallPhase = .disconnected
        } else if overallPhase == .waitingForForeground,
                  let stalledSN = pendingAutoConnectSerial ?? desiredAutoReconnectSerial ?? preferredSavedPair()?.serialNumber {
            armForegroundWaitingStallRescueIfNeeded(serialNumber: stalledSN)
        }
        guard !isConnectInProgressOrRetrying else { return }
        let target = pendingAutoConnectSerial
            ?? (settings.enterprise.autoConnectSavedPair ? (desiredAutoReconnectSerial ?? preferredSavedPair()?.serialNumber) : nil)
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
        if autoReconnectWork != nil || disconnectedWatchdogWork != nil { return .reconnecting }
        let foreground = isForegroundActive
        if !foreground && !sdkHasCachedPeripherals(for: serial) {
            guard !isConnectInProgressOrRetrying || overallPhase == .waitingForForeground else { return .reconnecting }
            pendingAutoConnectSerial = serial
            if hasBeenReady && !reportedNeedsForeground {
                reportedNeedsForeground = true
                Log.recordMetric("enterprise g2 link down, phone must be opened to reconnect (\(reason))")
                onNeedsForeground?(true)
            }
            return .needsForeground
        }
        if isConnectInProgressOrRetrying && (foreground || overallPhase != .waitingForForeground) {
            return .reconnecting
        }
        Log.recordMetric("enterprise g2 link down, reconnecting (\(reason), app=\(foreground ? "front" : "background"))")
        scheduleHostAutoReconnect(serialNumber: serial, delay: 0.05, passiveForegroundScan: false)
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
           let saved = preferredSavedPair() {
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
        lastError = nil
        cancelReconnectTimers(cancelPreConnect: true)
        sawBackgroundWaitingForForeground = false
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
        // Populate `EvenDevicesG2SDK.candidates[serialNumber]` via a brief bounded scan before
        // `connectG2` when foregrounded so subsequent background/locked-screen link drops can
        // reconnect via `connectG2(serialNumber: sn, endpointIDs: nil)` without `.waitingForForeground`.
        // Always stops scanning BEFORE `connectG2` to avoid 2.4 GHz scan-vs-connect contention.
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
            DispatchQueue.main.asyncAfter(deadline: .now() + preConnectDiscoveryTimeout, execute: work)
            return
        }
        finishConnectDispatch(serialNumber: serialNumber)
    }

    private func finishConnectDispatch(serialNumber: String) {
        preConnectDiscoveryWork?.cancel()
        preConnectDiscoveryWork = nil
        preConnectDiscoverySerial = nil
        stopScan()
        if sdkHasCachedPeripherals(for: serialNumber) {
            Log.recordMetric("g2 connect dispatch source=cache \(linkTrace)")
            overallPhase = .connecting
            sdk?.connectG2(serialNumber: serialNumber, leftEndpoint: nil, rightEndpoint: nil)
            return
        }
        guard isForegroundActive else {
            pendingAutoConnectSerial = serialNumber
            sawBackgroundWaitingForForeground = true
            overallPhase = .waitingForForeground
            return
        }
        let saved = settings.enterprise.savedPair(for: serialNumber)
        let left = discoveredBySerial[serialNumber]?[.left] ?? saved.flatMap { UUID(uuidString: $0.leftUUID) }
        let right = discoveredBySerial[serialNumber]?[.right] ?? saved.flatMap { UUID(uuidString: $0.rightUUID) }
        overallPhase = .connecting
        Log.recordMetric("g2 connect dispatch leftID=\(left != nil) rightID=\(right != nil) \(linkTrace)")
        sdk?.connectG2(serialNumber: serialNumber, leftEndpoint: left, rightEndpoint: right)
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

    func disconnect() {
        // `EvenDevicesG2SDK.disconnect()` cancels a running update.
        guard activeOtaOperationId == nil else {
            lastError = Self.otaInProgressMessage
            return
        }
        Log.recordMetric("g2 disconnect requested \(linkTrace)")
        manuallyDisconnected = true
        admission = AdmissionRecovery()
        resetControlSession()
        cancelReconnectTimers(cancelPreConnect: true)
        pendingAutoConnectSerial = nil
        desiredAutoReconnectSerial = nil
        autoReconnectFailureCount = 0
        sawBackgroundWaitingForForeground = false
        stopScan()
        scheduler.setReady(false)
        heartbeatCount = 0
        readySerialNumber = nil
        readySessionGeneration = nil
        readySyncInFlight = false
        activeAudioEndpointID = nil
        lastAudioEndpointPacketAt = .distantPast
        sideGenerations.removeAll()
        leftPhase = .disconnected
        rightPhase = .disconnected
        overallPhase = .disconnected
        // The SDK can call back inline. Retire local ownership before that happens.
        sdk?.disconnect()
        onPairDisconnected?()
    }

    func syncClockNow(completion: ((Result<Void, Error>) -> Void)? = nil) {
        guard sdk != nil, isReady, activeOtaOperationId == nil else {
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
                    Log.recordMetric("enterprise g2 clock synced")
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
        guard activeOtaOperationId == nil else {
            completion?(.failure(EnterpriseCommandError.busy))
            return
        }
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
                // The SDK can report a terminal event before `startOta` returns its ID.
                if let event = self.otaEvent, event.operation == opId, Self.isTerminalOtaPhase(event.phase) {
                    self.resumeAfterOta()
                } else {
                    self.activeOtaOperationId = opId
                }
                completion?(.success(opId))
            } catch {
                self.lastError = "OTA failed: \(error)"
                self.onRestoreWorkspace?()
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
        hubPageID = nil
        restartingControls = false
        ringGestureCount = 0
        lastRingEventAt = nil
        lastControlInput = nil
        pendingGestureAt = nil
        lastGestureToAckMs = nil
    }

    /// Renew the page that receives input. This does not pair accessories or restart Bluetooth.
    func restartControls() {
        guard isReady, !hasActiveOtaOperation, !imageProbeRunning, !restartingControls,
              scheduler.inFlightCommand != "shutdownPage", let restore = onRestoreWorkspace else { return }
        guard scheduler.hasPageLease else { restore(); return }
        let generation = readySessionGeneration
        let owner = sessionOwnerEpoch
        let page = scheduler.pageEpoch
        restartingControls = true
        Log.recordMetric("g2 controls restart epoch=\(page) \(linkTrace)")
        scheduler.enqueueShutdown(exitMode: 0) { [weak self] in
            // beta.17 emits closed before completing shutdown. Let both unwind first.
            DispatchQueue.main.async {
                guard let self, self.restartingControls, self.sessionOwnerEpoch == owner,
                      self.readySessionGeneration == generation else { return }
                self.restartingControls = false
                guard self.isReady, !self.hasActiveOtaOperation, !self.imageProbeRunning,
                      self.scheduler.pageEpoch == page, !self.scheduler.hasPageLease else { return }
                restore()
            }
        }
    }

    func restoreWorkspaceOnGlasses() {
        guard isReady, activeOtaOperationId == nil else { return }
        Log.recordMetric("g2 display refresh requested \(linkTrace)")
        onRestoreWorkspace?()
    }

    /// Re-enables LZ4 attempts after the user changes `imageCompressionMode` in settings
    /// and immediately re-uploads all active workspace images in the newly selected wire mode.
    func applyImageCompressionMode(_ mode: EnterpriseImageCompressionMode) {
        settings.enterprise.imageCompressionMode = mode
        scheduler.resetCompressionFallback()
        lz4FallbackNotice = nil
        imageProbeStatus = nil
        scheduler.invalidateImageCache()
        if isReady && !imageProbeRunning {
            onRestoreWorkspace?()
        }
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
        // An explicit image test must reach the glasses, or its completion would never run.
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
        let pageCmd = scheduler.needsPageCreation ? "createPage" : "rebuildPage"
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
            forceUncompressed: (mode == .uncompressed),
            allowFallbackOnReject: false
        ) { [weak self] result in
            guard let self else { return }
            let ms = max(0, Int((Date().timeIntervalSince(startedAt) * 1000.0).rounded()))
            self.imageProbeRunning = false
            switch result {
            case .success:
                self.settings.enterprise.imageCompressionMode = prevMode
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
                if err == .cancelled {
                    self.imageProbeStatus = nil
                } else {
                    self.imageProbeStatus = "FAILED (\(err.rawValue)) for \(mode.shortLabel) after \(ms) ms — restored \(prevMode.shortLabel)."
                }
                completion?(nil)
            }
        }
    }

    /// Sequentially probes all 4 LZ4 `compressMode: 2` wire framings against the live G2 firmware
    /// and stops at the first firmware-accepted mode so the wearer can confirm the striped test box
    /// on the lens. Restores `.uncompressed` cleanly if firmware rejects every LZ4 mode.
    func autoProbeBestImageCompression(completion: ((EnterpriseImageCompressionMode?) -> Void)? = nil) {
        guard isReady, sdk != nil else {
            imageProbeStatus = "Connect your G2 glasses first."
            completion?(nil)
            return
        }
        let candidates: [EnterpriseImageCompressionMode] = [.lz4Frame, .lz4SizePrefixed, .lz4RawBlock, .lz4Lvgl]
        func tryNext(_ idx: Int) {
            guard idx < candidates.count else {
                self.settings.enterprise.imageCompressionMode = .uncompressed
                self.scheduler.resetCompressionFallback()
                self.imageProbeRunning = false
                self.imageProbeStatus = "All 4 LZ4 modes were rejected by firmware — restored safe \(EnterpriseImageCompressionMode.uncompressed.shortLabel)."
                if self.isReady {
                    self.restoreWorkspaceOnGlasses()
                }
                completion?(nil)
                return
            }
            let mode = candidates[idx]
            self.testImageCompressionOnHardware(mode: mode) { [weak self] metric in
                guard let self else { return }
                if let metric, metric.succeeded {
                    self.imageProbeRunning = false
                    self.imageProbeStatus = "AUTO-DETECTED \(mode.shortLabel): \(metric.rawBytes)B -> \(metric.wireBytes)B (\(metric.chunks)ch) in \(metric.durationMs) ms. Verify striped box on glass!"
                    completion?(mode)
                } else {
                    self.imageProbeRunning = true
                    tryNext(idx + 1)
                }
            }
        }
        tryNext(0)
    }

    // MARK: - Private SDK Lifecycle

    private func preferredSavedPair() -> SavedG2EndpointRecord? {
        let sn = settings.enterprise.preferredSerialNumber
        if !sn.isEmpty, let match = settings.enterprise.savedPair(for: sn) {
            return match
        }
        return settings.enterprise.allSavedPairs.first
    }

    private func initializeSDK(with licenseData: Data, autoReconnectOverride: Bool? = nil) throws {
        // Advance ownerEpoch BEFORE retiring the previous SDK so synchronous or late
        // callbacks from the old owner cannot mutate state of the new instance
        // (mirrors `examples/ios/EnterpriseSDKExample/GlassesViewController.swift`).
        sessionOwnerEpoch &+= 1
        latestSessionGeneration = 0
        let epoch = sessionOwnerEpoch
        resetControlSession()
        cancelReconnectTimers(cancelPreConnect: true)
        sdkCachedSidesBySerial.removeAll()
        #if canImport(EvenDevicesSDK)
        if let real = sdk as? RealEvenDevicesG2Adapter {
            real.retireOwner()
        }
        #endif
        sdk?.stopScan()
        sdk?.disconnect()
        sdk = nil
        sideGenerations.removeAll()
        admission.progressed()
        sdk = try sdkFactory(
            Self.namespace,
            licenseData,
            autoReconnectOverride ?? settings.enterprise.autoConnectSavedPair,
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

    private func scheduleHostAutoReconnect(serialNumber: String, delay: TimeInterval, passiveForegroundScan: Bool) {
        guard settings.enterprise.autoConnectSavedPair,
              activeOtaOperationId == nil,
              !serialNumber.isEmpty else { return }
        desiredAutoReconnectSerial = serialNumber
        autoReconnectWork?.cancel()
        disconnectedWatchdogWork?.cancel()
        disconnectedWatchdogWork = nil
        if passiveForegroundScan,
           isForegroundActive,
           bluetoothState == .poweredOn,
           !sdkHasCachedPeripherals(for: serialNumber) {
            sdk?.scan()
        }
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
            if !self.isForegroundActive && self.overallPhase == .waitingForForeground && self.sdkHasCachedPeripherals(for: serialNumber) {
                self.sawBackgroundWaitingForForeground = false
                self.leftPhase = .disconnected
                self.rightPhase = .disconnected
                self.overallPhase = .disconnected
            }
            guard !self.manuallyDisconnected, !self.isConnectInProgressOrRetrying else { return }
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
            if self.isForegroundActive || self.sdkHasCachedPeripherals(for: serialNumber) {
                self.finishConnectDispatch(serialNumber: serialNumber)
            } else {
                self.stopScan()
                self.pendingAutoConnectSerial = serialNumber
            }
        }
        autoReconnectWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + max(0.05, delay), execute: work)
    }

    private func armDisconnectedDeadmanIfNeeded(serialNumber: String) {
        guard settings.enterprise.autoConnectSavedPair,
              activeOtaOperationId == nil,
              autoReconnectWork == nil,
              !serialNumber.isEmpty else { return }
        disconnectedWatchdogWork?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.disconnectedWatchdogWork = nil
            guard self.settings.enterprise.autoConnectSavedPair,
                  self.activeOtaOperationId == nil,
                  !self.hasAuthenticatedPair,
                  !self.isReady,
                  !self.isConnectInProgressOrRetrying,
                  self.desiredAutoReconnectSerial == serialNumber else { return }
            Log.recordMetric("g2 reconnect watchdog fired \(self.linkTrace)")
            self.scheduleHostAutoReconnect(serialNumber: serialNumber, delay: 0.10, passiveForegroundScan: true)
        }
        disconnectedWatchdogWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.nativeDisconnectDeadmanSeconds, execute: work)
    }

    private var commandTrace: String {
        "epoch=\(scheduler.pageEpoch) pending=\(scheduler.inFlightCommand ?? "-") seq=\(scheduler.commandSequence)"
    }

    private var linkTrace: String {
        "owner=\(sessionOwnerEpoch) pair=\(overallPhase.rawValue) left=\(leftPhase.rawValue) right=\(rightPhase.rawValue)"
            + " power=\(bluetoothState.rawValue) app=\(isForegroundActive ? "front" : "background")"
            + " manual=\(manuallyDisconnected) \(commandTrace)"
    }

    private func handleConnectionEvent(_ event: EnterpriseConnectionEvent) {
        if event.phase != .discovered {
            // Capture the previous state before clearing either temple. The SDK may
            // supply only a whole-pair callback, without a side or an OS error.
            let attempt = event.attemptGeneration.map { String($0) } ?? "-"
            Log.recordMetric("g2 link phase=\(event.phase.rawValue) side=\(event.side?.rawValue ?? "pair")"
                + " session=\(event.sessionGeneration) attempt=\(attempt) failure=\(event.failure ?? "-") \(linkTrace)")
            guard !manuallyDisconnected else { return }
            // A delayed event from the previous pair must not tear down the
            // active writer or replace its endpoints. Generations are per SDK owner.
            guard event.sessionGeneration >= latestSessionGeneration else { return }
            latestSessionGeneration = event.sessionGeneration
        }
        if let side = event.side, let endpoint = event.endpointID,
           !event.serialNumber.isEmpty,
           [.discovered, .connecting, .enterpriseAuthorizing, .businessAuthenticating, .ready].contains(event.phase) {
            if event.phase == .discovered {
                sdkCachedSidesBySerial[event.serialNumber, default: []].insert(side)
            }
            let changed = discoveredBySerial[event.serialNumber]?[side] != endpoint
            discoveredBySerial[event.serialNumber, default: [:]][side] = endpoint
            if event.phase == .discovered || changed {
                rebuildCandidates()
            }
            if event.phase == .discovered {
                if preConnectDiscoveryWork != nil,
                   preConnectDiscoverySerial == event.serialNumber,
                   sdkHasCachedPeripherals(for: event.serialNumber) {
                    finishConnectDispatch(serialNumber: event.serialNumber)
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
            if hasNativeTempleHandshake || preConnectDiscoveryWork != nil {
                return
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
                scheduleHostAutoReconnect(serialNumber: targetSN, delay: delay, passiveForegroundScan: false)
                return
            }
        }

        if event.phase == .failed && event.failure == "connectionFailed" && event.side != nil {
            admission.noteFailure(event.serialNumber)
        } else if event.phase == .disconnected && event.side == nil {
            admission.noteRetirement(event.serialNumber)
        } else if event.phase != .discovered {
            admission.progressed()
        }
        if [.connecting, .enterpriseAuthorizing, .businessAuthenticating, .retrying].contains(event.phase) {
            sawBackgroundWaitingForForeground = false
            waitingForForegroundRescueWork?.cancel()
            waitingForForegroundRescueWork = nil
            disconnectedWatchdogWork?.cancel()
            disconnectedWatchdogWork = nil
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
                default: text = "G2 \(event.side?.rawValue ?? "pair"): \(failure)"
                }
                if lastError != text { lastError = text }
            }
        }

        if event.phase == .ready && event.side == nil {
            admission = AdmissionRecovery()
            cancelReconnectTimers(cancelPreConnect: true)
            autoReconnectFailureCount = 0
            serviceMissingFailureCount = 0
            sawBackgroundWaitingForForeground = false
            if scanning { stopScan() }
            if settings.enterprise.autoConnectSavedPair {
                desiredAutoReconnectSerial = event.serialNumber
            }
            if readySerialNumber == event.serialNumber,
               readySessionGeneration == event.sessionGeneration,
               (isReady || readySyncInFlight) {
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
            Log.recordMetric("enterprise g2 pair ready sn=\(EnterpriseLicenseStore.maskSerial(event.serialNumber)) app=\(isForegroundActive ? "front" : "background") canReconnectLocked=\(sdkHasCachedPeripherals(for: event.serialNumber))")
            hasBeenReady = true
            if reportedNeedsForeground {
                reportedNeedsForeground = false
                onNeedsForeground?(false)
            }
            completeReadySequence(serialNumber: event.serialNumber, sessionGeneration: event.sessionGeneration)
            return
        }

        let supersedesOrMatchesReadyOwner: Bool = {
            guard let curSN = readySerialNumber else { return false }
            guard event.serialNumber.isEmpty || event.serialNumber == curSN else { return false }
            guard let readyGen = readySessionGeneration else { return true }
            return event.sessionGeneration >= readyGen
        }()
        if event.phase == .connecting ||
            (supersedesOrMatchesReadyOwner && event.phase != .ready && event.phase != .discovered && event.failure != "busy") {
            let wasReady = readySerialNumber != nil
            if wasReady && settings.enterprise.autoConnectSavedPair, let prevSN = readySerialNumber {
                desiredAutoReconnectSerial = prevSN
            }
            readySerialNumber = nil
            readySessionGeneration = nil
            readySyncInFlight = false
            scheduler.setReady(false)
            heartbeatCount = 0
            if wasReady {
                resetControlSession()
                onPairDisconnected?()
            }
        }

        // Background `.waitingForForeground` rescue (`EvenDevicesG2SDK.swift:477-492, 888`):
        // SDK's internal `maybeReconnect()` always passes non-nil `reconnectEndpoints`, stalling
        // in `.waitingForForeground` whenever the iPhone screen is locked or another app is active.
        // When `EvenDevicesG2SDK.candidates[sn]` already caches both `.left` and `.right` peripherals,
        // `connectG2(serialNumber: sn, endpointIDs: nil)` bypasses that guard and reconnects in background.
        if event.phase == .waitingForForeground && event.side == nil {
            disconnectedWatchdogWork?.cancel()
            disconnectedWatchdogWork = nil
            if settings.enterprise.autoConnectSavedPair,
               activeOtaOperationId == nil,
               let targetSN = resolveReconnectTargetSerial(from: event.serialNumber) {
                desiredAutoReconnectSerial = targetSN
                if !isForegroundActive {
                    sawBackgroundWaitingForForeground = true
                    if bluetoothState == .poweredOn && sdkHasCachedPeripherals(for: targetSN) {
                        let delay = autoReconnectFailureCount == 0
                            ? 0.12
                            : Self.autoReconnectBackoffDelay(attempt: autoReconnectFailureCount)
                        Log.recordMetric("enterprise g2 background rescue via cached peripherals sn=\(EnterpriseLicenseStore.maskSerial(targetSN))")
                        scheduleHostAutoReconnect(serialNumber: targetSN, delay: delay, passiveForegroundScan: false)
                    } else {
                        pendingAutoConnectSerial = targetSN
                    }
                } else {
                    // App is already foreground `.active` (e.g. transient `.inactive` flicker from
                    // Notification/Control Center or Dynamic Island while `maybeReconnect` ran):
                    // self-rescue if SDK's `didBecomeActiveNotification` did not immediately advance it.
                    armForegroundWaitingStallRescueIfNeeded(serialNumber: targetSN)
                }
            }
            return
        }

        // Host Auto-Reconnect Supervisor (`EvenDevicesG2SDK.swift:581-595`):
        // `EvenDevicesG2SDK.fail()` retires with `reconnect: false` after a single transient failure,
        // leaving `Connection State: failed` permanently unless the host schedules bounded backoff retries.
        if event.phase == .failed {
            var stopRetrying = event.failure.map { Self.nonRetryableFailures.contains($0) } ?? false
            if event.failure == "enterpriseServiceMissing" {
                serviceMissingFailureCount += 1
                let hasWorkedBefore = settings.enterprise.savedPair(for: event.serialNumber) != nil
                stopRetrying = !hasWorkedBefore || serviceMissingFailureCount >= Self.serviceMissingRetryLimit
            }
            if let failure = event.failure, stopRetrying {
                if failure != "busy" && failure != "bluetoothUnavailable" {
                    cancelReconnectTimers(cancelPreConnect: false)
                    desiredAutoReconnectSerial = nil
                    pendingAutoConnectSerial = nil
                    autoReconnectFailureCount = 0
                }
                return
            }
            if settings.enterprise.autoConnectSavedPair,
               activeOtaOperationId == nil,
               let targetSN = resolveReconnectTargetSerial(from: event.serialNumber) {
                autoReconnectFailureCount += 1
                let delay = Self.autoReconnectBackoffDelay(attempt: autoReconnectFailureCount)
                Log.recordMetric("enterprise g2 scheduling reconnect #\(autoReconnectFailureCount) in \(String(format: "%.1f", delay))s (\(event.failure ?? "failed"))")
                scheduleHostAutoReconnect(serialNumber: targetSN, delay: delay, passiveForegroundScan: true)
            }
            return
        }

        if event.phase == .disconnected && event.side == nil {
            if settings.enterprise.autoConnectSavedPair,
               activeOtaOperationId == nil,
               let targetSN = resolveReconnectTargetSerial(from: event.serialNumber) {
                armDisconnectedDeadmanIfNeeded(serialNumber: targetSN)
            }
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
        // Retiring a page or feeding its microphone is as sensitive to old
        // callbacks as forwarding a gesture. Check ownership before any side effects.
        guard !manuallyDisconnected, readySessionGeneration == event.sessionGeneration,
              readySerialNumber == event.serialNumber else { return }
        let page = (event.details["pageSessionId"] as? NSNumber).flatMap { UInt32(exactly: $0) }
        if event.details["pageSessionId"] != nil && page == nil { return }
        if event.phase == "opening" {
            guard scheduler.hasPageLease, let page else { return }
            hubPageID = page
        } else if let page {
            guard scheduler.hasPageLease, hubPageID == nil || hubPageID == page else { return }
        } else if event.phase == "input", event.event != "audioEvent" {
            // beta.17 routes only these three events outside a page.
            guard ["menuStartup", "timeoutPageEnter", "timeoutPageExit"].contains(event.event) else { return }
        }
        if event.phase == "closed" || event.phase == "failed" {
            hubPageID = nil
        }
        // Fast path for 10-50 Hz glasses PCM audio (`enterprise-ios-sdk.md:420-421`):
        // avoid mutating `@Published` properties on every audio packet so SwiftUI
        // never re-renders the view tree dozens of times per second on the main queue.
        if event.event == "audioEvent",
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

        if event.phase == "closed" || event.phase == "failed" {
            activeAudioEndpointID = nil
            lastAudioEndpointPacketAt = .distantPast
        }
        logDisplayOwnership(event)
        // Explicit disconnect already retired the scheduler. Keep the SDK trace
        // without showing its expected invalidation as an error or scheduling recovery.
        if manuallyDisconnected && event.failure == "disconnected" { return }
        onTransportWakeActivity?()

        let confirmed = event.phase == "closed" || event.phase == "failed" ? 0 : event.heartbeatCount
        if heartbeatCount != confirmed { heartbeatCount = confirmed }
        scheduler.noteHubLifecycleEvent(
            phase: event.phase,
            event: event.event,
            hasPageSessionId: event.details["pageSessionId"] != nil,
            failure: event.failure
        )

        if isReady, let name = event.event,
           ["click", "doubleClick", "scrollUp", "scrollDown", "longPress", "longPressRelease"].contains(name) {
            let source = event.details["source"] as? String
            let origin: String
            switch source {
            case "ring":
                origin = "R1"
                ringGestureCount += 1
                lastRingEventAt = Date()
                Log.recordMetric("g2 r1 ring event=\(name)")
            case "leftGlasses": origin = "Left temple"
            case "rightGlasses": origin = "Right temple"
            default: origin = "Unspecified"
            }
            lastControlInput = "\(origin) · \(name)"
            if name != "longPressRelease" { pendingGestureAt = Date() }
        }

        if let failure = event.failure {
            if failure != "busy" {
                let command = scheduler.inFlightCommand ?? "display"
                let text = "EvenHub \(command) \(event.phase) · \(failure)"
                if lastError != text { lastError = text }
            }
        } else if event.phase == "active", lastError?.hasPrefix("EvenHub ") == true {
            lastError = nil
        }
        onHubEvent?(event)
    }

    /// Records who owns the glasses display and why it changed. Names and IDs only: never
    /// page text, list rows or audio.
    private func logDisplayOwnership(_ event: EnterpriseHubEvent) {
        guard event.event != "imuData", event.event != "audioEvent" else { return }
        let source = (event.details["source"] as? String) ?? "-"
        let page = (event.details["pageSessionId"] as? NSNumber)?.stringValue ?? "-"
        let detail = ["exitReasonCode", "widgetId", "value"].compactMap { key in
            (event.details[key] as? NSNumber).map { " \(key)=\($0)" }
        }.joined()
        Log.recordMetric("g2 display phase=\(event.phase) event=\(event.event ?? "-") source=\(source) page=\(page)"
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
            } else {
                onRestoreWorkspace?()
            }
        } else if let serial = resolveReconnectTargetSerial(from: "") {
            armDisconnectedDeadmanIfNeeded(serialNumber: serial)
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
