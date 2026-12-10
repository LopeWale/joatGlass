import SwiftUI
import CoreFoundation

/// Cross-process App Group + Darwin coordinator for `JOATShareExtension`.
enum ShareNavigationCoordinator {
    enum StartOutcome: Equatable {
        case startedInBackground(String)
        case openHostAppInbox
    }

    private static let validModes: Set<String> = ["walking", "cycling", "driving"]

    static func resolveDefaults() -> UserDefaults {
        UserDefaults(suiteName: SharedNavConfig.appGroupId) ?? .standard
    }

    static func preferredMode(in defaults: UserDefaults = resolveDefaults()) -> String {
        let raw = defaults.string(forKey: SharedNavConfig.preferredModeKey)?
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased() ?? "walking"
        return validModes.contains(raw) ? raw : "walking"
    }

    @discardableResult
    static func savePlace(
        destination: ResolvedShareDestination,
        name: String,
        defaults: UserDefaults = resolveDefaults()
    ) -> SavedPlace? {
        let cleanName = String(collapseWhitespace(name).prefix(40))
        guard !cleanName.isEmpty else { return nil }

        let rawAddr = String(collapseWhitespace(destination.address).prefix(120))
        let cleanAddress: String? = rawAddr.isEmpty ? nil : rawAddr
        let validPoint: NavPoint? = (destination.point?.isValid == true) ? destination.point : nil
        guard cleanAddress != nil || validPoint != nil else { return nil }

        var places: [SavedPlace] = []
        if let existingData = defaults.data(forKey: SharedNavConfig.placesKey),
           let decoded = try? JSONDecoder().decode([SavedPlace].self, from: existingData) {
            places = decoded
        }

        let targetKey = normalizedPlaceKey(cleanName)
        let resolvedId: String
        if let existing = places.first(where: { normalizedPlaceKey($0.name) == targetKey }) {
            resolvedId = existing.id
        } else {
            resolvedId = "place-" + randomHex(8)
        }

        let saved = SavedPlace(
            id: resolvedId,
            name: cleanName,
            address: cleanAddress,
            latitude: validPoint?.latitude,
            longitude: validPoint?.longitude
        )

        if let idx = places.firstIndex(where: { $0.id == resolvedId }) {
            places[idx] = saved
        } else {
            places.append(saved)
            if places.count > 50 {
                places = Array(places.prefix(50))
            }
        }

        if let encoded = try? JSONEncoder().encode(places) {
            defaults.set(encoded, forKey: SharedNavConfig.placesKey)
        }
        postDarwinNotification(SharedNavConfig.placesChangedDarwinName)
        return saved
    }

    @MainActor
    static func dispatchStartOnGlasses(
        destination: ResolvedShareDestination,
        mode: String,
        alsoSavePlaceName: String?,
        defaults: UserDefaults = resolveDefaults(),
        timeoutSeconds: TimeInterval = 0.45
    ) async -> StartOutcome {
        let cleanMode = validModes.contains(mode) ? mode : preferredMode(in: defaults)
        let cleanSave = alsoSavePlaceName
            .map(collapseWhitespace)
            .flatMap { $0.isEmpty ? nil : String($0.prefix(40)) }

        let cmdId = UUID().uuidString.lowercased()
        let command = PendingNavCommand(
            id: cmdId,
            createdAt: Date(),
            action: .startOnGlasses,
            label: destination.label,
            address: destination.address,
            point: destination.point,
            rawQuery: destination.rawQuery,
            mode: cleanMode,
            alsoSavePlaceName: cleanSave
        )

        defaults.removeObject(forKey: SharedNavConfig.commandAckKey)
        guard let encoded = try? JSONEncoder().encode(command) else {
            return .openHostAppInbox
        }
        defaults.set(encoded, forKey: SharedNavConfig.pendingCommandKey)
        postDarwinNotification(SharedNavConfig.commandDarwinName)

        let deadline = Date().addingTimeInterval(max(0.05, timeoutSeconds))
        while Date() < deadline {
            if let ackData = defaults.data(forKey: SharedNavConfig.commandAckKey),
               let ack = try? JSONDecoder().decode(NavCommandAck.self, from: ackData),
               ack.commandId == cmdId {
                if ack.startedOnGlasses {
                    return .startedInBackground(ack.message)
                } else {
                    return .openHostAppInbox
                }
            }
            try? await Task.sleep(nanoseconds: 50_000_000)
        }

        if let ackData = defaults.data(forKey: SharedNavConfig.commandAckKey),
           let ack = try? JSONDecoder().decode(NavCommandAck.self, from: ackData),
           ack.commandId == cmdId,
           ack.startedOnGlasses {
            return .startedInBackground(ack.message)
        }
        return .openHostAppInbox
    }

    private static func postDarwinNotification(_ name: String) {
        CFNotificationCenterPostNotification(
            CFNotificationCenterGetDarwinNotifyCenter(),
            CFNotificationName(name as CFString),
            nil,
            nil,
            true
        )
    }

    private static func normalizedPlaceKey(_ text: String) -> String {
        var words = text.lowercased()
            .replacingOccurrences(of: #"[^\w\s'-]"#, with: " ", options: .regularExpression)
            .split(whereSeparator: { $0.isWhitespace })
            .map(String.init)
        while let first = words.first, ["my", "the", "our"].contains(first) {
            words.removeFirst()
        }
        return words.joined(separator: " ")
    }

    private static func collapseWhitespace(_ raw: String) -> String {
        raw.split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
    }

    private static func randomHex(_ count: Int) -> String {
        let digits = Array("0123456789abcdef")
        var out = ""
        out.reserveCapacity(count)
        for _ in 0..<count {
            out.append(digits[Int.random(in: 0..<digits.count)])
        }
        return out
    }
}

/// Compact `< 25 MB` SwiftUI sheet hosted inside `JOATShareExtension`.
struct ShareNavigationView: View {
    private enum SavePreset: String, CaseIterable, Identifiable {
        case home = "Home"
        case work = "Work"
        case custom = "Custom…"

        var id: String { rawValue }
    }

    let extensionItems: [NSExtensionItem]
    let onComplete: () -> Void
    let onCancel: () -> Void
    let onOpenInboxURL: (URL) -> Void

    @State private var isResolving = true
    @State private var destination: ResolvedShareDestination?
    @State private var selectedMode: String
    @State private var isStarting = false
    @State private var statusBanner: String?
    @State private var savePreset: SavePreset = .custom
    @State private var customPlaceName = ""
    @State private var savedConfirmation: String?

    private static let bgColor = Color(red: 0.04, green: 0.06, blue: 0.05)
    private static let cardColor = Color(red: 0.09, green: 0.12, blue: 0.11)
    private static let emerald = Color(red: 0.00, green: 0.90, blue: 0.60)

    init(
        extensionItems: [NSExtensionItem],
        onComplete: @escaping () -> Void,
        onCancel: @escaping () -> Void,
        onOpenInboxURL: @escaping (URL) -> Void
    ) {
        self.extensionItems = extensionItems
        self.onComplete = onComplete
        self.onCancel = onCancel
        self.onOpenInboxURL = onOpenInboxURL
        _selectedMode = State(initialValue: ShareNavigationCoordinator.preferredMode())
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    if isResolving {
                        resolvingSection
                    } else if let dest = destination {
                        destinationCard(dest)
                        modePickerSection
                        startButton(dest)
                        savePlaceCard(dest)
                    } else {
                        unavailableSection
                    }
                }
                .padding(16)
            }
            .background(Self.bgColor.ignoresSafeArea())
            .navigationTitle("JOAT Brain")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { onCancel() }
                        .foregroundStyle(.secondary)
                }
            }
        }
        .preferredColorScheme(.dark)
        .task {
            let resolved = await ShareLocationResolver.resolve(from: extensionItems)
            destination = resolved
            if let resolved {
                customPlaceName = resolved.label
            }
            isResolving = false
        }
    }

    private var resolvingSection: some View {
        HStack(spacing: 12) {
            ProgressView()
                .tint(Self.emerald)
            Text("Resolving location…")
                .font(.subheadline)
                .foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity, alignment: .center)
        .padding(.vertical, 36)
    }

    private var unavailableSection: some View {
        VStack(spacing: 12) {
            Image(systemName: "mappin.slash")
                .font(.system(size: 30, weight: .semibold))
                .foregroundStyle(.secondary)
            Text("No address or map location found")
                .font(.headline)
            Text("Share a location from Apple Maps, Google Maps, Contacts, Messages, or Safari to send directions to Even G2.")
                .font(.footnote)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
            Button("Close") { onCancel() }
                .buttonStyle(.bordered)
                .tint(Self.emerald)
                .padding(.top, 4)
        }
        .frame(maxWidth: .infinity)
        .padding(24)
        .background(Self.cardColor, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
    }

    private func destinationCard(_ dest: ResolvedShareDestination) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .firstTextBaseline) {
                Label("Even G2 Navigation", systemImage: "eyeglasses")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(Self.emerald)
                Spacer()
                coordinateBadge(dest.point)
            }

            Text(dest.label)
                .font(.title3.weight(.bold))
                .foregroundStyle(.primary)
                .fixedSize(horizontal: false, vertical: true)

            if !dest.address.isEmpty && dest.address.caseInsensitiveCompare(dest.label) != .orderedSame {
                Text(dest.address)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Self.cardColor, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
    }

    private func coordinateBadge(_ point: NavPoint?) -> some View {
        Group {
            if let point {
                Text(String(format: "%.4f, %.4f", point.latitude, point.longitude))
                    .font(.caption2.monospacedDigit())
                    .padding(.horizontal, 8)
                    .padding(.vertical, 3)
                    .background(Self.emerald.opacity(0.15), in: Capsule())
                    .foregroundStyle(Self.emerald)
            } else {
                Text("Address lookup")
                    .font(.caption2)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 3)
                    .background(Color.white.opacity(0.08), in: Capsule())
                    .foregroundStyle(.secondary)
            }
        }
    }

    private var modePickerSection: some View {
        Picker("Mode", selection: $selectedMode) {
            Text("Walk").tag("walking")
            Text("Cycle").tag("cycling")
            Text("Drive").tag("driving")
        }
        .pickerStyle(.segmented)
    }

    private func startButton(_ dest: ResolvedShareDestination) -> some View {
        VStack(spacing: 8) {
            Button {
                guard !isStarting else { return }
                isStarting = true
                Task { @MainActor in
                    let outcome = await ShareNavigationCoordinator.dispatchStartOnGlasses(
                        destination: dest,
                        mode: selectedMode,
                        alsoSavePlaceName: nil
                    )
                    switch outcome {
                    case .startedInBackground:
                        statusBanner = "Started on Even G2"
                        try? await Task.sleep(nanoseconds: 220_000_000)
                        onComplete()
                    case .openHostAppInbox:
                        if let inboxURL = URL(string: "joatbrain://navigation/inbox") {
                            onOpenInboxURL(inboxURL)
                        } else {
                            onComplete()
                        }
                    }
                }
            } label: {
                HStack(spacing: 8) {
                    if let statusBanner {
                        Image(systemName: "checkmark.circle.fill")
                        Text(statusBanner)
                            .fontWeight(.semibold)
                    } else if isStarting {
                        ProgressView()
                            .tint(.black)
                        Text("Connecting to Even G2…")
                            .fontWeight(.semibold)
                    } else {
                        Image(systemName: "location.north.line.fill")
                        Text("Start on Glasses")
                            .fontWeight(.semibold)
                    }
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 13)
                .background(Self.emerald, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                .foregroundStyle(.black)
            }
            .buttonStyle(.plain)
            .disabled(isStarting)
        }
    }

    private func savePlaceCard(_ dest: ResolvedShareDestination) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Save Place")
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(.primary)

            HStack(spacing: 8) {
                ForEach(SavePreset.allCases) { preset in
                    let active = savePreset == preset
                    Button {
                        savePreset = preset
                        savedConfirmation = nil
                    } label: {
                        Text(preset.rawValue)
                            .font(.caption.weight(.semibold))
                            .padding(.horizontal, 12)
                            .padding(.vertical, 7)
                            .background(
                                active ? Self.emerald.opacity(0.22) : Color.white.opacity(0.07),
                                in: Capsule()
                            )
                            .foregroundStyle(active ? Self.emerald : .primary)
                    }
                    .buttonStyle(.plain)
                }
            }

            if savePreset == .custom {
                TextField("Place name", text: $customPlaceName)
                    .textFieldStyle(.roundedBorder)
                    .submitLabel(.done)
            }

            HStack {
                Button {
                    let chosenName: String
                    switch savePreset {
                    case .home: chosenName = "Home"
                    case .work: chosenName = "Work"
                    case .custom:
                        let trimmed = customPlaceName.trimmingCharacters(in: .whitespacesAndNewlines)
                        chosenName = trimmed.isEmpty ? dest.label : trimmed
                    }
                    if let saved = ShareNavigationCoordinator.savePlace(destination: dest, name: chosenName) {
                        savedConfirmation = "Saved “\(saved.name)”"
                    }
                } label: {
                    Label("Save Place", systemImage: "bookmark.fill")
                        .font(.subheadline.weight(.medium))
                        .padding(.horizontal, 14)
                        .padding(.vertical, 9)
                        .background(Color.white.opacity(0.10), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                        .foregroundStyle(.primary)
                }
                .buttonStyle(.plain)

                if let savedConfirmation {
                    Label(savedConfirmation, systemImage: "checkmark.circle.fill")
                        .font(.caption.weight(.medium))
                        .foregroundStyle(Self.emerald)
                }
            }
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Self.cardColor, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
    }
}
