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

/// Keep the identifier and parameter names of the original Message automation.
/// A Mac conversation connection must never suppress the iPhone's alert.
struct ShowTextIntent: AppIntent {
    static let title: LocalizedStringResource = "Show Text on Glasses"
    static let description = IntentDescription("Show an incoming message in the JOAT glasses inbox.")
    static let supportedModes: IntentModes = .background
    static let authenticationPolicy: IntentAuthenticationPolicy = .alwaysAllowed

    @Parameter(title: "From") var from: String
    @Parameter(title: "Message") var message: String
    @Parameter(title: "Group") var group: String?

    static var parameterSummary: some ParameterSummary {
        Summary("Show \(\.$message) from \(\.$from) on the glasses") { \.$group }
    }

    @MainActor
    func perform() async throws -> some IntentResult {
        guard !message.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return .result() }
        GlassAlerts.observePhoneChannels([GlassAlerts.phoneMessages])
        guard GlassAlerts.allows(GlassAlerts.phoneMessages) else { return .result() }
        let runtime = JOATRuntime.shared
        if runtime.brain == nil { runtime.start(reason: "Shortcuts: Show Text on Glasses") }
        await runtime.brain?.cards.receivePhoneText(from: from, message: message, group: group) {
            runtime.enterpriseLink.isConnected
        }
        return .result()
    }
}

/// Shortcut input explicitly selected by the wearer. This never opens a Mac
/// thread or maps a user-supplied name to an upstream read receipt.
struct ShowPhoneAlertIntent: AppIntent {
    static let title: LocalizedStringResource = "Show Alert on Glasses"
    static let description = IntentDescription("Add text from an automation to JOAT notifications.")
    static let supportedModes: IntentModes = .background
    static let authenticationPolicy: IntentAuthenticationPolicy = .alwaysAllowed

    @Parameter(title: "App name") var appName: String
    @Parameter(title: "Text") var text: String

    @MainActor
    func perform() async throws -> some IntentResult & ReturnsValue<String> {
        let body = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !body.isEmpty, let name = GlassAlerts.register(appName) else {
            return .result(value: "Provide an app name and text.")
        }
        let channel = GlassAlerts.phonePrefix + name
        GlassAlerts.observePhoneChannels([channel])
        guard GlassAlerts.allows(channel) else {
            let disabled = !GlassAlerts.isEnabled()
            return .result(value: disabled ? "Glasses notifications are off in JOAT." : "Source muted in JOAT.")
        }
        let runtime = JOATRuntime.shared
        if runtime.brain == nil { runtime.start(reason: "Shortcuts: iPhone alert") }
        guard let brain = runtime.brain else { return .result(value: "JOAT is unavailable.") }
        brain.cards.post(source: name, channel: channel, summary: body, body: body,
                         presentNow: runtime.enterpriseLink.isConnected)
        return .result(value: "Added to JOAT notifications.")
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
