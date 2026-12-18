import AppIntents

// JOAT Brain's actions in the Shortcuts app (App Intents). Each runs in the
// background with the phone locked, and starts JOAT Brain first if it is not
// running, so an automation brings the brain up with no touch on the phone.

/// "Start JOAT Brain": for an automation such as the glasses connecting or
/// the phone coming off the charger.
struct StartBrainIntent: AppIntent {
    static let title: LocalizedStringResource = "Start JOAT Brain"
    static let description = IntentDescription("Starts JOAT Brain in the background so the glasses can connect to it.")
    static let supportedModes: IntentModes = .background
    static let authenticationPolicy: IntentAuthenticationPolicy = .alwaysAllowed

    @MainActor
    func perform() async throws -> some IntentResult & ReturnsValue<String> {
        let wasRunning = JOATRuntime.shared.running
        JOATRuntime.shared.start(reason: "Shortcuts: Start JOAT Brain")
        return .result(value: wasRunning ? "JOAT Brain was already running." : "JOAT Brain started.")
    }
}

/// "Show Text on Glasses": the Message automation hands over each text.
/// JOAT Brain does the rest itself: the sender's name from Contacts, the
/// group, the spam check (2026-11-12: the shortcut had a dozen steps for
/// these; now it is Find Conversations, this, and Mark as Unread).
struct ShowTextIntent: AppIntent {
    static let title: LocalizedStringResource = "Show Text on Glasses"
    static let description = IntentDescription("Shows an incoming text on the glasses when direct message relay is not configured.")
    static let isDiscoverable = false
    static let supportedModes: IntentModes = .background
    static let authenticationPolicy: IntentAuthenticationPolicy = .alwaysAllowed

    @Parameter(title: "From") var from: String
    @Parameter(title: "Message") var message: String
    @Parameter(title: "Group", description: "The group chat's name, for a text in a group. Empty for one person.")
    var group: String?

    static var parameterSummary: some ParameterSummary {
        Summary("Show \(\.$message) from \(\.$from) on the glasses") {
            \.$group
        }
    }

    @MainActor
    func perform() async throws -> some IntentResult {
        JOATRuntime.shared.start(reason: "Shortcuts: Show Text on Glasses")
        guard let messages = JOATRuntime.shared.brain?.messages else { return .result() }
        if messages.mac?.configured == true {
            Log.add("Shortcuts: ignored legacy ShowTextIntent because direct Mac Messages relay is configured")
            return .result()
        }
        // Returned before the spam check finished, iOS could suspend JOAT
        // Brain first: the text was neither saved nor shown (2026-11-09).
        await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
            messages.arrived(from: from, body: message, group: group) { cont.resume() }
        }
        return .result()
    }
}

/// "Add Group to Text": legacy phone-only Shortcuts fallback (retired when Mac Messages relay is active).
struct TextGroupIntent: AppIntent {
    static let title: LocalizedStringResource = "Add Group to Text"
    static let description = IntentDescription("Associates the latest text shown on the glasses with a group conversation.")
    static let isDiscoverable = false
    static let supportedModes: IntentModes = .background
    static let authenticationPolicy: IntentAuthenticationPolicy = .alwaysAllowed

    @Parameter(title: "Group", description: "The conversation's Group Name. Empty for one person.")
    var group: String?

    static var parameterSummary: some ParameterSummary {
        Summary("The text just shown is in \(\.$group)")
    }

    @MainActor
    func perform() async throws -> some IntentResult {
        JOATRuntime.shared.start(reason: "Shortcuts: Add Group to Text")
        guard let messages = JOATRuntime.shared.brain?.messages else { return .result() }
        if messages.mac?.configured == true { return .result() }
        messages.conversation(group: group)
        return .result()
    }
}

/// What "Get Text to Send" hands to Send Message.
struct OutgoingTextEntity: TransientAppEntity {
    static let typeDisplayRepresentation: TypeDisplayRepresentation = "Text to Send"

    @Property(title: "Recipient") var recipient: String
    @Property(title: "Message") var message: String
    @Property(title: "Name") var name: String
    /// The group chat's name for a reply in a group; nil for a 1:1 message.
    /// Returning "" for a 1:1 message caused Shortcuts' "If Group has any
    /// value" condition to evaluate true, routing individual replies into
    /// Find Conversation instead of the recipient's direct handle.
    @Property(title: "Group") var group: String?
    /// True only for a group chat, for an If that compares a yes/no.
    @Property(title: "Is Group") var isGroup: Bool

    init() {
        recipient = ""
        message = ""
        name = ""
        group = nil
        isGroup = false
    }

    var displayRepresentation: DisplayRepresentation {
        DisplayRepresentation(title: "\(message)", subtitle: "To \(name)")
    }
}

enum MessagesIntentError: Error, CustomLocalizedStringResourceConvertible {
    case nothingToSend

    var localizedStringResource: LocalizedStringResource {
        switch self {
        case .nothingToSend: "No text is waiting to be sent."
        }
    }
}

/// "Get Text to Send": the text the wearer confirmed on the glasses. Stops
/// the shortcut when there is none, so nothing empty is ever sent.
struct NextTextIntent: AppIntent {
    static let title: LocalizedStringResource = "Get Text to Send"
    static let description = IntentDescription("Returns the next confirmed outgoing text waiting to be sent.")
    static let isDiscoverable = false
    static let supportedModes: IntentModes = .background
    static let authenticationPolicy: IntentAuthenticationPolicy = .alwaysAllowed

    @MainActor
    func perform() async throws -> some IntentResult & ReturnsValue<OutgoingTextEntity> {
        JOATRuntime.shared.start(reason: "Shortcuts: Get Text to Send")
        guard let item = JOATRuntime.shared.brain?.messages.nextOutgoing() else {
            throw MessagesIntentError.nothingToSend
        }
        var entity = OutgoingTextEntity()
        entity.recipient = item.recipient
        entity.message = item.body
        entity.name = item.label
        // Nil, never "", for one person (see OutgoingTextEntity.group).
        let group = item.group?.trimmingCharacters(in: .whitespacesAndNewlines)
        entity.group = (group?.isEmpty ?? true) ? nil : group
        entity.isGroup = entity.group != nil
        return .result(value: entity)
    }
}

/// "Text Sent on Glasses": after Send Message, the lens says it went.
struct TextSentIntent: AppIntent {
    static let title: LocalizedStringResource = "Text Sent on Glasses"
    static let description = IntentDescription("Marks the pending outgoing text as sent on the glasses.")
    static let isDiscoverable = false
    static let supportedModes: IntentModes = .background
    static let authenticationPolicy: IntentAuthenticationPolicy = .alwaysAllowed

    @MainActor
    func perform() async throws -> some IntentResult {
        JOATRuntime.shared.start(reason: "Shortcuts: Text Sent on Glasses")
        JOATRuntime.shared.brain?.messages.sent()
        return .result()
    }
}

// MARK: - Glasses Navigation & Saved Places App Intents

enum NavigationModeAppEnum: String, AppEnum {
    case defaultMode = "default"
    case walking = "walking"
    case cycling = "cycling"
    case driving = "driving"

    static let typeDisplayRepresentation: TypeDisplayRepresentation = "Navigation Mode"
    static let caseDisplayRepresentations: [NavigationModeAppEnum: DisplayRepresentation] = [
        .defaultMode: DisplayRepresentation(title: "Preferred Default"),
        .walking: DisplayRepresentation(title: "Walking"),
        .cycling: DisplayRepresentation(title: "Cycling"),
        .driving: DisplayRepresentation(title: "Driving"),
    ]
}

enum NavigationIntentError: Error, CustomLocalizedStringResourceConvertible {
    case emptyDestination
    case unavailable
    case failed(String)

    var localizedStringResource: LocalizedStringResource {
        switch self {
        case .emptyDestination:
            "Enter an address, place name, or map link."
        case .unavailable:
            "Navigation is unavailable right now."
        case .failed(let detail):
            "\(detail)"
        }
    }
}

/// "Navigate on Glasses": starts turn-by-turn Even G2 navigation from Siri,
/// Spotlight, Control Center, or an iPhone Action Button shortcut.
struct NavigateOnGlassesIntent: AppIntent {
    static let title: LocalizedStringResource = "Navigate on Glasses"
    static let description = IntentDescription("Starts turn-by-turn directions to an address, saved place, or map link on Even G2 smart glasses.")
    static let supportedModes: IntentModes = .background
    static let authenticationPolicy: IntentAuthenticationPolicy = .alwaysAllowed

    @Parameter(title: "Destination") var destination: String
    @Parameter(title: "Mode", default: .defaultMode) var mode: NavigationModeAppEnum

    static var parameterSummary: some ParameterSummary {
        Summary("Navigate to \(\.$destination) on glasses") {
            \.$mode
        }
    }

    @MainActor
    func perform() async throws -> some IntentResult & ReturnsValue<String> {
        JOATRuntime.shared.start(reason: "Shortcuts: Navigate on Glasses")
        let trimmed = destination.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            throw NavigationIntentError.emptyDestination
        }
        guard let nav = JOATRuntime.shared.brain?.navigation else {
            throw NavigationIntentError.unavailable
        }

        let parsed = SharedAddressParser.parse(plainText: trimmed)
        let parsedMode: String? = {
            if case .navigate(let m) = parsed?.intent { return m }
            return nil
        }()
        let resolvedMode: String = (mode != .defaultMode)
            ? mode.rawValue
            : (parsedMode ?? nav.effectivePreferredMode)

        var candidate: NavCandidate?
        if let saved = nav.savedPlace(for: trimmed), let pt = saved.point {
            candidate = NavCandidate(
                choiceId: "place:\(saved.id)",
                label: saved.name,
                address: saved.address ?? "Saved place",
                point: pt
            )
        } else if let pt = parsed?.point, pt.isValid {
            let label = parsed?.label ?? parsed?.address ?? trimmed
            let addr = parsed?.address ?? label
            candidate = NavCandidate(
                choiceId: "intent-\(ConfirmGate.hex(8))",
                label: label,
                address: addr,
                point: pt
            )
        } else {
            let searchQuery = parsed?.rawQuery ?? trimmed
            let results = await NavigationMaps.search(
                searchQuery,
                near: nav.recentFix(maxAge: Navigation.biasMaxAge)
            )
            candidate = results.first
        }

        let targetLabel = candidate?.label ?? parsed?.label ?? parsed?.rawQuery ?? trimmed
        if nav.isPluginConnected() {
            if let err = nav.startFromPhone(
                destination: targetLabel,
                candidate: candidate,
                mode: resolvedMode
            ) {
                throw NavigationIntentError.failed(err)
            }
            return .result(value: "Started \(resolvedMode) directions to \(targetLabel) on Even G2.")
        } else {
            let pending = PendingNavCommand(
                id: UUID().uuidString.lowercased(),
                createdAt: Date(),
                action: .startOnGlasses,
                label: targetLabel,
                address: candidate?.address ?? parsed?.address ?? targetLabel,
                point: candidate?.point ?? parsed?.point,
                rawQuery: parsed?.rawQuery ?? trimmed,
                mode: resolvedMode,
                alsoSavePlaceName: nil
            )
            if let encoded = try? JSONEncoder().encode(pending) {
                JOATSettings.shared.defaults.set(encoded, forKey: SharedNavConfig.pendingCommandKey)
            }
            return .result(value: "Queued \(targetLabel) in JOAT Brain — connect your Even G2 glasses to start guidance.")
        }
    }
}

/// "Save Place in JOAT": saves an address or place into JOAT Brain's Saved Places.
struct SavePlaceIntent: AppIntent {
    static let title: LocalizedStringResource = "Save Place in JOAT"
    static let description = IntentDescription("Saves an address, map link, or place name to JOAT Brain for smart glasses navigation.")
    static let supportedModes: IntentModes = .background
    static let authenticationPolicy: IntentAuthenticationPolicy = .alwaysAllowed

    @Parameter(title: "Address") var address: String
    @Parameter(title: "Label") var label: String?

    static var parameterSummary: some ParameterSummary {
        Summary("Save \(\.$address) in JOAT") {
            \.$label
        }
    }

    @MainActor
    func perform() async throws -> some IntentResult & ReturnsValue<String> {
        JOATRuntime.shared.start(reason: "Shortcuts: Save Place")
        let trimmedAddress = address.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedAddress.isEmpty else {
            throw NavigationIntentError.emptyDestination
        }
        guard let nav = JOATRuntime.shared.brain?.navigation else {
            throw NavigationIntentError.unavailable
        }

        let parsed = SharedAddressParser.parse(plainText: trimmedAddress)
        var geocoded: NavCandidate?
        if parsed?.point == nil {
            let query = parsed?.rawQuery ?? trimmedAddress
            let results = await NavigationMaps.search(
                query,
                near: nav.recentFix(maxAge: Navigation.biasMaxAge)
            )
            geocoded = results.first
        }

        let explicitLabel = label?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let resolvedName = !explicitLabel.isEmpty
            ? explicitLabel
            : (parsed?.label ?? geocoded?.label ?? parsed?.address ?? trimmedAddress)
        let resolvedAddress = geocoded?.address ?? parsed?.address ?? trimmedAddress
        let resolvedPoint = parsed?.point ?? geocoded?.point

        guard let saved = nav.upsertPlace(
            name: resolvedName,
            address: resolvedAddress,
            point: resolvedPoint
        ) else {
            throw NavigationIntentError.failed("Could not save place in JOAT Brain.")
        }
        return .result(value: "Saved \(saved.name) in JOAT Brain.")
    }
}

struct JOATShortcuts: AppShortcutsProvider {
    static var appShortcuts: [AppShortcut] {
        AppShortcut(
            intent: NavigateOnGlassesIntent(),
            phrases: [
                "Navigate with \(.applicationName)",
                "Navigate on glasses with \(.applicationName)",
                "Start glasses navigation in \(.applicationName)",
            ],
            shortTitle: "Navigate on Glasses",
            systemImageName: "location.north.line.fill"
        )
        AppShortcut(
            intent: SavePlaceIntent(),
            phrases: [
                "Save place in \(.applicationName)",
                "Save address in \(.applicationName)",
            ],
            shortTitle: "Save Place",
            systemImageName: "mappin.and.ellipse"
        )
        AppShortcut(
            intent: StartBrainIntent(),
            phrases: [
                "Start \(.applicationName)",
            ],
            shortTitle: "Start JOAT Brain",
            systemImageName: "eyeglasses"
        )
    }
}
