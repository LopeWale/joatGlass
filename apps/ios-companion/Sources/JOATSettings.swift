import Foundation
import Combine

/// User-selectable assistant engine preference (`UserDefaults` `joat.ai.engine`).
enum AssistantEngineChoice: String, CaseIterable, Identifiable, Codable {
    case auto, apple, gemini, claude, mac

    var id: String { rawValue }

    var title: String {
        switch self {
        case .auto: return "Auto (Apple On-Device First)"
        case .apple: return "Apple Intelligence (On-Device)"
        case .gemini: return "Gemini (On-Phone API)"
        case .claude: return "Claude (On-Phone API)"
        case .mac: return "Mac (/agent Relay)"
        }
    }
}

/// User-configurable microphone transport mode (`joat.mic.mode`), synced live
/// with the Even Hub plugin so the wearer can eliminate 24/7 G2 BLE audio
/// interference with the Even R1 ring, AirPods, or car Bluetooth in one tap.
enum MicModeChoice: String, CaseIterable, Identifiable, Codable {
    case glasses = "glasses"
    case onDemand = "on_demand"
    case phone = "phone"

    var id: String { rawValue }

    var title: String {
        switch self {
        case .glasses: return "Always On (Glasses Mic)"
        case .onDemand: return "Hold to Talk (Low BLE)"
        case .phone: return "Phone Mic (Zero BLE Audio)"
        }
    }
}

/// Policy when the Even G2 glasses are put back on (`joat.mic.resume`).
enum MicResumeChoice: String, CaseIterable, Identifiable, Codable {
    case auto = "auto"
    case confirm = "confirm"
    case mac = "mac"

    var id: String { rawValue }

    var title: String {
        switch self {
        case .auto: return "Resume Automatically"
        case .confirm: return "Ask on Glasses First"
        case .mac: return "Brain Decides"
        }
    }
}

/// Glasses transport selection (`joat.enterprise.transport`): direct CoreBluetooth
/// via EvenDevicesSDK vs. legacy Even Hub WebView loopback.
enum GlassesTransportChoice: String, CaseIterable, Identifiable, Codable {
    case auto = "auto"
    case enterprise = "enterprise"
    case evenHub = "even_hub"

    var id: String { rawValue }

    var title: String {
        switch self {
        case .auto: return "Auto (Direct BLE when Connected, Even Hub Fallback)"
        case .enterprise: return "Direct Enterprise BLE (No Even App)"
        case .evenHub: return "Even Hub Plugin (Loopback)"
        }
    }
}

/// Persisted CoreBluetooth endpoint pair for fast Enterprise G2 reconnection.
struct SavedG2EndpointRecord: Codable, Equatable, Identifiable {
    var serialNumber: String
    var leftUUID: String
    var rightUUID: String
    var lastConnectedAt: Date

    var id: String { serialNumber }
}

/// Single object-oriented settings domain model for JOAT Brain, backed by
/// App Group `UserDefaults` (`group.com.joat.brain`, falling back to `.standard`
/// in unsigned CLI test runners). Must remain 100% UIKit/SwiftUI-free so macOS
/// and simulator standalone `swiftc` test targets compile cleanly.
@MainActor
final class JOATSettings: ObservableObject {
    nonisolated static let appGroupId = "group.com.joat.brain"
    nonisolated static let migrationFlagKey = "joat.migration.appGroup.v1"

    private nonisolated static let explicitMigrationKeys: [String] = [
        "joat.navigation.places.v1",
        "joat.navigation.migratedPluginPlaceIds.v1",
        "joat.navigation.voiceCues",
        "joat.navigation.preferredMode",
        "joat.ai.engine",
        "joat.ai.geminiModel",
        "joat.ai.geminiModelsCache.v1",
        "joat.cues.enabled",
        "joat.mic.mode",
        "joat.mic.resume",
        "joat.voice.spokenReplies",
        "joat.followUpSeconds",
        "joat.mail.directOnly",
        "joat.diagnostics.keepNoteAudio",
        "joat.notes.autoSummarizeOnSave",
        "joat.notes.defaultTemplate",
        "joat.pomodoro.checkpoint.v1",
        "joat.enterprise.transport",
        "joat.enterprise.transportMigratedToDirectV1",
        "joat.enterprise.autoConnect",
        "joat.enterprise.autoSyncTime",
        "joat.enterprise.imageCompression",
        "joat.enterprise.imageCompressionMigratedToLZ4V1",
        "joat.enterprise.imageCompressionRevertedToBMP4V2",
        "joat.enterprise.imageCompressionCleanV3",
        "joat.enterprise.preferredSN",
        "joat.enterprise.savedPairs.v1",
    ]

    private nonisolated(unsafe) static let cachedDefaultStore: UserDefaults = {
        if FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: appGroupId) != nil,
           let groupDefaults = UserDefaults(suiteName: appGroupId) {
            migrateStandardToAppGroupIfNeeded(from: .standard, to: groupDefaults)
            return groupDefaults
        }
        return .standard
    }()

    nonisolated static func resolveDefaultStore() -> UserDefaults {
        cachedDefaultStore
    }

    nonisolated static func migrateStandardToAppGroupIfNeeded(
        from standard: UserDefaults,
        to groupDefaults: UserDefaults
    ) {
        guard standard !== groupDefaults else { return }
        guard !groupDefaults.bool(forKey: migrationFlagKey) else { return }

        var candidateKeys = Set(explicitMigrationKeys)
        for key in standard.dictionaryRepresentation().keys where key.hasPrefix("joat.") {
            candidateKeys.insert(key)
        }
        candidateKeys.remove(migrationFlagKey)

        for key in candidateKeys {
            if groupDefaults.object(forKey: key) == nil,
               let value = standard.object(forKey: key) {
                groupDefaults.set(value, forKey: key)
            }
        }
        groupDefaults.set(true, forKey: migrationFlagKey)
    }

    // MARK: - Nonisolated Snapshot Readers

    nonisolated static func currentEngineChoice() -> AssistantEngineChoice {
        resolveDefaultStore().string(forKey: AISettings.engineKey)
            .flatMap(AssistantEngineChoice.init(rawValue:)) ?? .auto
    }

    nonisolated static func currentMicModeRaw() -> String {
        let raw = resolveDefaultStore().string(forKey: MicSettings.modeKey) ?? "glasses"
        return ["glasses", "phone", "on_demand"].contains(raw) ? raw : "glasses"
    }

    nonisolated static func currentResumePolicyRaw() -> String {
        let raw = resolveDefaultStore().string(forKey: MicSettings.resumePolicyKey) ?? "auto"
        return ["auto", "confirm", "mac"].contains(raw) ? raw : "auto"
    }

    nonisolated static func keepNoteAudioEnabled() -> Bool {
        resolveDefaultStore().bool(forKey: NotesSettings.saveNoteAudioKey)
    }

    nonisolated static func currentFollowUpSeconds() -> TimeInterval {
        AISettings.clampFollowUp((resolveDefaultStore().object(forKey: AISettings.followUpSecondsKey) as? NSNumber)?.doubleValue ?? 8.0)
    }

    nonisolated static func currentMailDirectOnly() -> Bool {
        (resolveDefaultStore().object(forKey: MailSettings.directOnlyKey) as? NSNumber)?.boolValue ?? true
    }

    // MARK: - Shared Coordinator & Sub-Objects

    fileprivate final class StoreCoordinator {
        let defaults: UserDefaults
        var isWriting = false
        var isSyncing = false

        init(defaults: UserDefaults) {
            self.defaults = defaults
        }

        func write(_ body: (UserDefaults) -> Void) {
            guard !isSyncing else { return }
            isWriting = true
            defer { isWriting = false }
            body(defaults)
        }
    }

    @MainActor
    final class AISettings: ObservableObject {
        nonisolated static let engineKey = "joat.ai.engine"
        nonisolated static let geminiModelKey = "joat.ai.geminiModel"
        nonisolated static let geminiModelsCacheKey = "joat.ai.geminiModelsCache.v1"
        nonisolated static let spokenRepliesKey = "joat.voice.spokenReplies"
        nonisolated static let followUpSecondsKey = "joat.followUpSeconds"
        nonisolated static let defaultGeminiModel = "gemini-3.5-flash-lite"

        fileprivate let coord: StoreCoordinator

        @Published var engineChoice: AssistantEngineChoice {
            didSet {
                guard !coord.isSyncing else { return }
                coord.write { $0.set(engineChoice.rawValue, forKey: Self.engineKey) }
            }
        }

        @Published var geminiModel: String {
            didSet {
                let clean = Self.normalizeModel(geminiModel)
                if geminiModel != clean {
                    geminiModel = clean
                    return
                }
                guard !coord.isSyncing else { return }
                coord.write { $0.set(clean, forKey: Self.geminiModelKey) }
            }
        }

        @Published var spokenReplies: Bool {
            didSet {
                guard !coord.isSyncing else { return }
                coord.write { $0.set(spokenReplies, forKey: Self.spokenRepliesKey) }
            }
        }

        @Published var followUpSeconds: Double {
            didSet {
                let clamped = Self.clampFollowUp(followUpSeconds)
                if followUpSeconds != clamped {
                    followUpSeconds = clamped
                    return
                }
                guard !coord.isSyncing else { return }
                coord.write { $0.set(clamped, forKey: Self.followUpSecondsKey) }
            }
        }

        fileprivate init(coord: StoreCoordinator) {
            self.coord = coord
            let d = coord.defaults
            self.engineChoice = d.string(forKey: Self.engineKey).flatMap(AssistantEngineChoice.init(rawValue:)) ?? .auto
            self.geminiModel = Self.normalizeModel(d.string(forKey: Self.geminiModelKey))
            self.spokenReplies = (d.object(forKey: Self.spokenRepliesKey) as? NSNumber)?.boolValue ?? false
            self.followUpSeconds = Self.clampFollowUp((d.object(forKey: Self.followUpSecondsKey) as? NSNumber)?.doubleValue ?? 8.0)
        }

        fileprivate func reload() {
            let d = coord.defaults
            let nextEngine = d.string(forKey: Self.engineKey).flatMap(AssistantEngineChoice.init(rawValue:)) ?? .auto
            if engineChoice != nextEngine { engineChoice = nextEngine }

            let nextModel = Self.normalizeModel(d.string(forKey: Self.geminiModelKey))
            if geminiModel != nextModel { geminiModel = nextModel }

            let nextSpoken = (d.object(forKey: Self.spokenRepliesKey) as? NSNumber)?.boolValue ?? false
            if spokenReplies != nextSpoken { spokenReplies = nextSpoken }

            let nextFollowUp = Self.clampFollowUp((d.object(forKey: Self.followUpSecondsKey) as? NSNumber)?.doubleValue ?? 8.0)
            if followUpSeconds != nextFollowUp { followUpSeconds = nextFollowUp }
        }

        nonisolated static func clampFollowUp(_ raw: Double) -> Double {
            guard raw.isFinite else { return 8.0 }
            return min(30.0, max(0.0, raw))
        }

        nonisolated static func normalizeModel(_ raw: String?) -> String {
            guard var trimmed = raw?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else {
                return defaultGeminiModel
            }
            if trimmed.lowercased().hasPrefix("models/") {
                trimmed = String(trimmed.dropFirst("models/".count))
            }
            return trimmed.isEmpty ? defaultGeminiModel : trimmed
        }
    }

    @MainActor
    final class MicSettings: ObservableObject {
        nonisolated static let modeKey = "joat.mic.mode"
        nonisolated static let resumePolicyKey = "joat.mic.resume"

        fileprivate let coord: StoreCoordinator

        @Published var mode: MicModeChoice {
            didSet {
                guard !coord.isSyncing else { return }
                coord.write { $0.set(mode.rawValue, forKey: Self.modeKey) }
            }
        }

        @Published var resumePolicy: MicResumeChoice {
            didSet {
                guard !coord.isSyncing else { return }
                coord.write { $0.set(resumePolicy.rawValue, forKey: Self.resumePolicyKey) }
            }
        }

        fileprivate init(coord: StoreCoordinator) {
            self.coord = coord
            let d = coord.defaults
            self.mode = d.string(forKey: Self.modeKey).flatMap(MicModeChoice.init(rawValue:)) ?? .glasses
            self.resumePolicy = d.string(forKey: Self.resumePolicyKey).flatMap(MicResumeChoice.init(rawValue:)) ?? .auto
        }

        fileprivate func reload() {
            let d = coord.defaults
            let nextMode = d.string(forKey: Self.modeKey).flatMap(MicModeChoice.init(rawValue:)) ?? .glasses
            if mode != nextMode { mode = nextMode }

            let nextResume = d.string(forKey: Self.resumePolicyKey).flatMap(MicResumeChoice.init(rawValue:)) ?? .auto
            if resumePolicy != nextResume { resumePolicy = nextResume }
        }
    }

    @MainActor
    final class NotesSettings: ObservableObject {
        nonisolated static let aiCuesEnabledKey = "joat.cues.enabled"
        nonisolated static let autoSummarizeOnSaveKey = "joat.notes.autoSummarizeOnSave"
        nonisolated static let saveNoteAudioKey = "joat.diagnostics.keepNoteAudio"
        nonisolated static let defaultPaperTemplateKey = "joat.notes.defaultTemplate"

        fileprivate let coord: StoreCoordinator

        @Published var aiCuesEnabled: Bool {
            didSet {
                guard !coord.isSyncing else { return }
                coord.write { $0.set(aiCuesEnabled, forKey: Self.aiCuesEnabledKey) }
            }
        }

        @Published var autoSummarizeOnSave: Bool {
            didSet {
                guard !coord.isSyncing else { return }
                coord.write { $0.set(autoSummarizeOnSave, forKey: Self.autoSummarizeOnSaveKey) }
            }
        }

        @Published var saveNoteAudio: Bool {
            didSet {
                guard !coord.isSyncing else { return }
                coord.write { $0.set(saveNoteAudio, forKey: Self.saveNoteAudioKey) }
            }
        }

        @Published var defaultPaperTemplate: String {
            didSet {
                let clean = Self.normalizeTemplate(defaultPaperTemplate)
                if defaultPaperTemplate != clean {
                    defaultPaperTemplate = clean
                    return
                }
                guard !coord.isSyncing else { return }
                coord.write { $0.set(clean, forKey: Self.defaultPaperTemplateKey) }
            }
        }

        fileprivate init(coord: StoreCoordinator) {
            self.coord = coord
            let d = coord.defaults
            self.aiCuesEnabled = (d.object(forKey: Self.aiCuesEnabledKey) as? NSNumber)?.boolValue ?? false
            self.autoSummarizeOnSave = (d.object(forKey: Self.autoSummarizeOnSaveKey) as? NSNumber)?.boolValue ?? true
            self.saveNoteAudio = (d.object(forKey: Self.saveNoteAudioKey) as? NSNumber)?.boolValue ?? false
            self.defaultPaperTemplate = Self.normalizeTemplate(d.string(forKey: Self.defaultPaperTemplateKey))
        }

        fileprivate func reload() {
            let d = coord.defaults
            let nextCues = (d.object(forKey: Self.aiCuesEnabledKey) as? NSNumber)?.boolValue ?? false
            if aiCuesEnabled != nextCues { aiCuesEnabled = nextCues }

            let nextAutoSum = (d.object(forKey: Self.autoSummarizeOnSaveKey) as? NSNumber)?.boolValue ?? true
            if autoSummarizeOnSave != nextAutoSum { autoSummarizeOnSave = nextAutoSum }

            let nextAudio = (d.object(forKey: Self.saveNoteAudioKey) as? NSNumber)?.boolValue ?? false
            if saveNoteAudio != nextAudio { saveNoteAudio = nextAudio }

            let nextTemplate = Self.normalizeTemplate(d.string(forKey: Self.defaultPaperTemplateKey))
            if defaultPaperTemplate != nextTemplate { defaultPaperTemplate = nextTemplate }
        }

        private static func normalizeTemplate(_ raw: String?) -> String {
            let trimmed = raw?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            return trimmed.isEmpty ? "ruled" : trimmed
        }
    }

    @MainActor
    final class NavigationSettings: ObservableObject {
        nonisolated static let spokenDirectionsKey = "joat.navigation.voiceCues"
        nonisolated static let preferredModeKey = "joat.navigation.preferredMode"
        nonisolated static let validModes: Set<String> = ["walking", "cycling", "driving"]

        fileprivate let coord: StoreCoordinator

        @Published var spokenDirections: Bool {
            didSet {
                guard !coord.isSyncing else { return }
                coord.write { $0.set(spokenDirections, forKey: Self.spokenDirectionsKey) }
            }
        }

        @Published var preferredMode: String {
            didSet {
                let clean = Self.normalizeMode(preferredMode)
                if preferredMode != clean {
                    preferredMode = clean
                    return
                }
                guard !coord.isSyncing else { return }
                coord.write { $0.set(clean, forKey: Self.preferredModeKey) }
            }
        }

        fileprivate init(coord: StoreCoordinator) {
            self.coord = coord
            let d = coord.defaults
            self.spokenDirections = (d.object(forKey: Self.spokenDirectionsKey) as? NSNumber)?.boolValue ?? true
            self.preferredMode = Self.normalizeMode(d.string(forKey: Self.preferredModeKey))
        }

        fileprivate func reload() {
            let d = coord.defaults
            let nextSpoken = (d.object(forKey: Self.spokenDirectionsKey) as? NSNumber)?.boolValue ?? true
            if spokenDirections != nextSpoken { spokenDirections = nextSpoken }

            let nextMode = Self.normalizeMode(d.string(forKey: Self.preferredModeKey))
            if preferredMode != nextMode { preferredMode = nextMode }
        }

        nonisolated static func normalizeMode(_ raw: String?) -> String {
            let lower = raw?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() ?? ""
            return validModes.contains(lower) ? lower : "walking"
        }
    }

    @MainActor
    final class MailSettings: ObservableObject {
        nonisolated static let directOnlyKey = "joat.mail.directOnly"

        fileprivate let coord: StoreCoordinator

        @Published var directOnly: Bool {
            didSet {
                guard !coord.isSyncing else { return }
                coord.write { $0.set(directOnly, forKey: Self.directOnlyKey) }
            }
        }

        fileprivate init(coord: StoreCoordinator) {
            self.coord = coord
            let d = coord.defaults
            self.directOnly = (d.object(forKey: Self.directOnlyKey) as? NSNumber)?.boolValue ?? true
        }

        fileprivate func reload() {
            let d = coord.defaults
            let nextDirect = (d.object(forKey: Self.directOnlyKey) as? NSNumber)?.boolValue ?? true
            if directOnly != nextDirect { directOnly = nextDirect }
        }
    }

    @MainActor
    final class PomodoroSettings: ObservableObject {
        nonisolated static let checkpointKey = "joat.pomodoro.checkpoint.v1"
        nonisolated static let defaultFocusMinutes = 25
        nonisolated static let defaultShortBreakMinutes = 5
        nonisolated static let defaultLongBreakMinutes = 15
        nonisolated static let defaultBlocksPerSet = 4

        fileprivate let coord: StoreCoordinator

        /// Fires when durations are edited through `JOATSettings.pomodoro` or external
        /// `UserDefaults` mutations (never when `Pomodoro` syncs its own durations in).
        let didEditDurationsFromSettings = PassthroughSubject<
            (focusMs: Int, shortBreakMs: Int, longBreakMs: Int, blocksPerSet: Int),
            Never
        >()

        @Published var focusMinutes: Int {
            didSet {
                let clamped = Self.clampMinutes(focusMinutes, fallback: Self.defaultFocusMinutes)
                if focusMinutes != clamped {
                    focusMinutes = clamped
                    return
                }
                guard !coord.isSyncing else { return }
                persistMergedCheckpointAndNotify()
            }
        }

        @Published var shortBreakMinutes: Int {
            didSet {
                let clamped = Self.clampMinutes(shortBreakMinutes, fallback: Self.defaultShortBreakMinutes)
                if shortBreakMinutes != clamped {
                    shortBreakMinutes = clamped
                    return
                }
                guard !coord.isSyncing else { return }
                persistMergedCheckpointAndNotify()
            }
        }

        @Published var longBreakMinutes: Int {
            didSet {
                let clamped = Self.clampMinutes(longBreakMinutes, fallback: Self.defaultLongBreakMinutes)
                if longBreakMinutes != clamped {
                    longBreakMinutes = clamped
                    return
                }
                guard !coord.isSyncing else { return }
                persistMergedCheckpointAndNotify()
            }
        }

        @Published var blocksPerSet: Int {
            didSet {
                let clamped = Self.clampBlocks(blocksPerSet)
                if blocksPerSet != clamped {
                    blocksPerSet = clamped
                    return
                }
                guard !coord.isSyncing else { return }
                persistMergedCheckpointAndNotify()
            }
        }

        fileprivate init(coord: StoreCoordinator) {
            self.coord = coord
            let parsed = Self.readDurations(from: coord.defaults)
            self.focusMinutes = parsed.focusMinutes
            self.shortBreakMinutes = parsed.shortBreakMinutes
            self.longBreakMinutes = parsed.longBreakMinutes
            self.blocksPerSet = parsed.blocksPerSet
        }

        func syncFromDurations(focusMs: Int, shortBreakMs: Int, longBreakMs: Int, blocksPerSet: Int) {
            let nextFocus = Self.clampMinutes(focusMs / 60_000, fallback: Self.defaultFocusMinutes)
            let nextShort = Self.clampMinutes(shortBreakMs / 60_000, fallback: Self.defaultShortBreakMinutes)
            let nextLong = Self.clampMinutes(longBreakMs / 60_000, fallback: Self.defaultLongBreakMinutes)
            let nextBlocks = Self.clampBlocks(blocksPerSet)

            let previous = coord.isSyncing
            coord.isSyncing = true
            defer { coord.isSyncing = previous }

            if focusMinutes != nextFocus { focusMinutes = nextFocus }
            if shortBreakMinutes != nextShort { shortBreakMinutes = nextShort }
            if longBreakMinutes != nextLong { longBreakMinutes = nextLong }
            if self.blocksPerSet != nextBlocks { self.blocksPerSet = nextBlocks }
        }

        fileprivate func reload() {
            let parsed = Self.readDurations(from: coord.defaults)
            var changed = false
            if focusMinutes != parsed.focusMinutes { focusMinutes = parsed.focusMinutes; changed = true }
            if shortBreakMinutes != parsed.shortBreakMinutes { shortBreakMinutes = parsed.shortBreakMinutes; changed = true }
            if longBreakMinutes != parsed.longBreakMinutes { longBreakMinutes = parsed.longBreakMinutes; changed = true }
            if blocksPerSet != parsed.blocksPerSet { blocksPerSet = parsed.blocksPerSet; changed = true }
            if changed {
                didEditDurationsFromSettings.send((
                    focusMs: focusMinutes * 60_000,
                    shortBreakMs: shortBreakMinutes * 60_000,
                    longBreakMs: longBreakMinutes * 60_000,
                    blocksPerSet: blocksPerSet
                ))
            }
        }

        private func persistMergedCheckpointAndNotify() {
            let focusMs = focusMinutes * 60_000
            let shortMs = shortBreakMinutes * 60_000
            let longMs = longBreakMinutes * 60_000
            let blocks = blocksPerSet

            coord.write { d in
                var dict: [String: Any]
                if let existingData = d.data(forKey: Self.checkpointKey),
                   let json = try? JSONSerialization.jsonObject(with: existingData) as? [String: Any] {
                    dict = json
                } else {
                    dict = [
                        "phase": "idle",
                        "running": false,
                        "remainingMs": focusMs,
                        "lengthMs": focusMs,
                        "completed": 0,
                        "savedAtMs": Int(Date().timeIntervalSince1970 * 1000),
                        "mode": "pomodoro",
                    ]
                }

                dict["focusMs"] = focusMs
                dict["shortBreakMs"] = shortMs
                dict["longBreakMs"] = longMs
                dict["blocksPerSet"] = blocks
                if (dict["phase"] as? String ?? "idle") == "idle",
                   (dict["running"] as? Bool ?? false) == false {
                    dict["remainingMs"] = focusMs
                    dict["lengthMs"] = focusMs
                }

                if let merged = try? JSONSerialization.data(withJSONObject: dict) {
                    d.set(merged, forKey: Self.checkpointKey)
                }
            }

            didEditDurationsFromSettings.send((
                focusMs: focusMs,
                shortBreakMs: shortMs,
                longBreakMs: longMs,
                blocksPerSet: blocks
            ))
        }

        private static func readDurations(
            from defaults: UserDefaults
        ) -> (focusMinutes: Int, shortBreakMinutes: Int, longBreakMinutes: Int, blocksPerSet: Int) {
            guard let data = defaults.data(forKey: checkpointKey),
                  let dict = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                return (defaultFocusMinutes, defaultShortBreakMinutes, defaultLongBreakMinutes, defaultBlocksPerSet)
            }
            let fMs = (dict["focusMs"] as? NSNumber)?.intValue ?? (defaultFocusMinutes * 60_000)
            let sMs = (dict["shortBreakMs"] as? NSNumber)?.intValue ?? (defaultShortBreakMinutes * 60_000)
            let lMs = (dict["longBreakMs"] as? NSNumber)?.intValue ?? (defaultLongBreakMinutes * 60_000)
            let blocks = (dict["blocksPerSet"] as? NSNumber)?.intValue ?? defaultBlocksPerSet
            return (
                clampMinutes(fMs / 60_000, fallback: defaultFocusMinutes),
                clampMinutes(sMs / 60_000, fallback: defaultShortBreakMinutes),
                clampMinutes(lMs / 60_000, fallback: defaultLongBreakMinutes),
                clampBlocks(blocks)
            )
        }

        private static func clampMinutes(_ raw: Int, fallback: Int) -> Int {
            guard raw > 0 else { return min(24 * 60, max(1, raw == 0 ? 1 : fallback)) }
            return min(24 * 60, max(1, raw))
        }

        private static func clampBlocks(_ raw: Int) -> Int {
            min(12, max(1, raw))
        }
    }

    @MainActor
    final class EnterpriseGlassesSettings: ObservableObject {
        static let transportKey = "joat.enterprise.transport"
        static let transportMigratedKey = "joat.enterprise.transportMigratedToDirectV1"
        static let autoConnectKey = "joat.enterprise.autoConnect"
        static let autoSyncTimeKey = "joat.enterprise.autoSyncTime"
        static let imageCompressionKey = "joat.enterprise.imageCompression"
        static let imageCompressionRevertedKey = "joat.enterprise.imageCompressionRevertedToBMP4V2"
        static let imageCompressionCleanV3Key = "joat.enterprise.imageCompressionCleanV3"
        static let preferredSNKey = "joat.enterprise.preferredSN"
        static let savedPairsKey = "joat.enterprise.savedPairs.v1"

        private let coord: StoreCoordinator

        @Published var transportChoice: GlassesTransportChoice {
            didSet {
                guard !coord.isSyncing, transportChoice != oldValue else { return }
                coord.write { $0.set(transportChoice.rawValue, forKey: Self.transportKey) }
            }
        }

        @Published var autoConnectSavedPair: Bool {
            didSet {
                guard !coord.isSyncing, autoConnectSavedPair != oldValue else { return }
                coord.write { $0.set(autoConnectSavedPair, forKey: Self.autoConnectKey) }
            }
        }

        @Published var autoSyncTimeOnConnect: Bool {
            didSet {
                guard !coord.isSyncing, autoSyncTimeOnConnect != oldValue else { return }
                coord.write { $0.set(autoSyncTimeOnConnect, forKey: Self.autoSyncTimeKey) }
            }
        }

        @Published var imageCompressionMode: EnterpriseImageCompressionMode {
            didSet {
                guard !coord.isSyncing, imageCompressionMode != oldValue else { return }
                coord.write { $0.set(imageCompressionMode.rawValue, forKey: Self.imageCompressionKey) }
            }
        }

        @Published var preferredSerialNumber: String {
            didSet {
                guard !coord.isSyncing, preferredSerialNumber != oldValue else { return }
                coord.write {
                    if preferredSerialNumber.isEmpty {
                        $0.removeObject(forKey: Self.preferredSNKey)
                    } else {
                        $0.set(preferredSerialNumber, forKey: Self.preferredSNKey)
                    }
                }
            }
        }

        @Published private(set) var allSavedPairs: [SavedG2EndpointRecord]

        fileprivate init(coord: StoreCoordinator) {
            self.coord = coord
            let d = coord.defaults
            if !d.bool(forKey: Self.transportMigratedKey) {
                self.transportChoice = .enterprise
                d.set(GlassesTransportChoice.enterprise.rawValue, forKey: Self.transportKey)
                d.set(true, forKey: Self.transportMigratedKey)
            } else {
                let rawTransport = d.string(forKey: Self.transportKey) ?? GlassesTransportChoice.enterprise.rawValue
                self.transportChoice = GlassesTransportChoice(rawValue: rawTransport) ?? .enterprise
            }
            self.autoConnectSavedPair = d.object(forKey: Self.autoConnectKey) == nil ? true : d.bool(forKey: Self.autoConnectKey)
            self.autoSyncTimeOnConnect = d.object(forKey: Self.autoSyncTimeKey) == nil ? true : d.bool(forKey: Self.autoSyncTimeKey)
            if !d.bool(forKey: Self.imageCompressionRevertedKey) || !d.bool(forKey: Self.imageCompressionCleanV3Key) {
                // Reset any install carrying a leftover experimental LZ4 mode (`lz4_lvgl`, `lz4_frame`,
                // `lz4_size_prefixed`, `lz4_raw_block`) from hardware probing back to verified BMP4 Mode 0.
                self.imageCompressionMode = .uncompressed
                d.set(EnterpriseImageCompressionMode.uncompressed.rawValue, forKey: Self.imageCompressionKey)
                d.set(true, forKey: Self.imageCompressionRevertedKey)
                d.set(true, forKey: Self.imageCompressionCleanV3Key)
            } else {
                let rawComp = d.string(forKey: Self.imageCompressionKey) ?? EnterpriseImageCompressionMode.uncompressed.rawValue
                self.imageCompressionMode = EnterpriseImageCompressionMode(rawValue: rawComp) ?? .uncompressed
            }
            self.preferredSerialNumber = d.string(forKey: Self.preferredSNKey) ?? ""
            self.allSavedPairs = Self.decodeSavedPairs(from: d)
        }

        func savedPair(for serialNumber: String) -> SavedG2EndpointRecord? {
            allSavedPairs.first { $0.serialNumber == serialNumber }
        }

        func upsertSavedPair(_ record: SavedG2EndpointRecord) {
            var updated = allSavedPairs.filter { $0.serialNumber != record.serialNumber }
            updated.insert(record, at: 0)
            allSavedPairs = updated
            if preferredSerialNumber.isEmpty {
                preferredSerialNumber = record.serialNumber
            }
            persistSavedPairs(updated)
        }

        func removeSavedPair(for serialNumber: String) {
            let updated = allSavedPairs.filter { $0.serialNumber != serialNumber }
            allSavedPairs = updated
            if preferredSerialNumber == serialNumber {
                preferredSerialNumber = updated.first?.serialNumber ?? ""
            }
            persistSavedPairs(updated)
        }

        private func persistSavedPairs(_ pairs: [SavedG2EndpointRecord]) {
            coord.write { d in
                if let data = try? JSONEncoder().encode(pairs) {
                    d.set(data, forKey: Self.savedPairsKey)
                }
            }
        }

        fileprivate func reload() {
            let d = coord.defaults
            let rawTransport = d.string(forKey: Self.transportKey) ?? GlassesTransportChoice.enterprise.rawValue
            let nextTransport = GlassesTransportChoice(rawValue: rawTransport) ?? .enterprise
            if transportChoice != nextTransport { transportChoice = nextTransport }

            let nextAutoConnect = d.object(forKey: Self.autoConnectKey) == nil ? true : d.bool(forKey: Self.autoConnectKey)
            if autoConnectSavedPair != nextAutoConnect { autoConnectSavedPair = nextAutoConnect }

            let nextAutoSync = d.object(forKey: Self.autoSyncTimeKey) == nil ? true : d.bool(forKey: Self.autoSyncTimeKey)
            if autoSyncTimeOnConnect != nextAutoSync { autoSyncTimeOnConnect = nextAutoSync }

            let rawComp = d.string(forKey: Self.imageCompressionKey) ?? EnterpriseImageCompressionMode.uncompressed.rawValue
            let nextComp = EnterpriseImageCompressionMode(rawValue: rawComp) ?? .uncompressed
            if imageCompressionMode != nextComp { imageCompressionMode = nextComp }

            let nextSN = d.string(forKey: Self.preferredSNKey) ?? ""
            if preferredSerialNumber != nextSN { preferredSerialNumber = nextSN }

            let nextPairs = Self.decodeSavedPairs(from: d)
            if allSavedPairs != nextPairs { allSavedPairs = nextPairs }
        }

        private static func decodeSavedPairs(from defaults: UserDefaults) -> [SavedG2EndpointRecord] {
            guard let data = defaults.data(forKey: savedPairsKey),
                  let decoded = try? JSONDecoder().decode([SavedG2EndpointRecord].self, from: data) else {
                return []
            }
            return decoded
        }
    }

    // MARK: - Instance Properties & Lifecycle

    static let shared = JOATSettings()

    let defaults: UserDefaults
    let ai: AISettings
    let mic: MicSettings
    let notes: NotesSettings
    let navigation: NavigationSettings
    let mail: MailSettings
    let pomodoro: PomodoroSettings
    let enterprise: EnterpriseGlassesSettings

    private let coord: StoreCoordinator
    private var cancellables: Set<AnyCancellable> = []
    private nonisolated(unsafe) var defaultsObserver: NSObjectProtocol?

    init(defaults: UserDefaults? = nil) {
        let resolved = defaults ?? Self.resolveDefaultStore()
        let coordinator = StoreCoordinator(defaults: resolved)
        self.defaults = resolved
        self.coord = coordinator
        self.ai = AISettings(coord: coordinator)
        self.mic = MicSettings(coord: coordinator)
        self.notes = NotesSettings(coord: coordinator)
        self.navigation = NavigationSettings(coord: coordinator)
        self.mail = MailSettings(coord: coordinator)
        self.pomodoro = PomodoroSettings(coord: coordinator)
        self.enterprise = EnterpriseGlassesSettings(coord: coordinator)

        ai.objectWillChange.sink { [weak self] _ in self?.objectWillChange.send() }.store(in: &cancellables)
        mic.objectWillChange.sink { [weak self] _ in self?.objectWillChange.send() }.store(in: &cancellables)
        notes.objectWillChange.sink { [weak self] _ in self?.objectWillChange.send() }.store(in: &cancellables)
        navigation.objectWillChange.sink { [weak self] _ in self?.objectWillChange.send() }.store(in: &cancellables)
        mail.objectWillChange.sink { [weak self] _ in self?.objectWillChange.send() }.store(in: &cancellables)
        pomodoro.objectWillChange.sink { [weak self] _ in self?.objectWillChange.send() }.store(in: &cancellables)
        enterprise.objectWillChange.sink { [weak self] _ in self?.objectWillChange.send() }.store(in: &cancellables)

        let observedDefaultsId = ObjectIdentifier(resolved)
        defaultsObserver = NotificationCenter.default.addObserver(
            forName: UserDefaults.didChangeNotification,
            object: nil,
            queue: .main
        ) { [weak self] notification in
            if let sender = notification.object as AnyObject?,
               ObjectIdentifier(sender) != observedDefaultsId {
                return
            }
            MainActor.assumeIsolated {
                self?.reloadFromDefaultsIfNeeded()
            }
        }
    }

    deinit {
        if let defaultsObserver {
            NotificationCenter.default.removeObserver(defaultsObserver)
        }
    }

    private func reloadFromDefaultsIfNeeded() {
        guard !coord.isWriting, !coord.isSyncing else { return }
        coord.isSyncing = true
        defer { coord.isSyncing = false }
        ai.reload()
        mic.reload()
        notes.reload()
        navigation.reload()
        mail.reload()
        pomodoro.reload()
        enterprise.reload()
    }
}
