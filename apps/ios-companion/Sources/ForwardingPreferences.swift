import Foundation

/// iOS owns the list of permitted apps. JOAT can further limit display, never
/// expand the phone's selection. No message content goes into this app group.
struct ForwardingPreferences: Equatable, Sendable {
    static let group = "group.com.joat.brain"
    static let enabledKey = "systemForwarding.enabled.v1"
    static let popupKey = "systemForwarding.popups.v1"
    var enabled: Bool
    var popups: Bool

    static func read(_ store: UserDefaults?) -> Self {
        guard let store else { return Self(enabled: false, popups: false) }
        // iOS only delivers selected sources to an authorized session.
        // An absent local override must not mute that first delivery.
        func flag(_ key: String) -> Bool {
            guard let value = store.object(forKey: key) else { return true }
            return (value as? Bool) == true
        }
        return Self(enabled: flag(enabledKey), popups: flag(popupKey))
    }
}

/// Check the installed ExtensionKit products before starting accessory setup.
/// This describes packaging only. It cannot establish device compatibility.
struct ForwardingPackage {
    let points: Set<String>
    var hasProvider: Bool { points.contains("com.apple.accessory-data-provider") }
    var complete: Bool {
        hasProvider && points.contains("com.apple.accessory-transport-security")
            && points.contains("com.apple.accessory-transport-extension")
    }

    init(appURL: URL) {
        let manager = FileManager.default
        let extensions = ["Extensions", "PlugIns"].flatMap {
            (try? manager.contentsOfDirectory(at: appURL.appendingPathComponent($0),
                                              includingPropertiesForKeys: nil)) ?? []
        }
        points = Set(extensions.compactMap { url -> String? in
            guard url.pathExtension == "appex",
                  let data = try? Data(contentsOf: url.appendingPathComponent("Info.plist")),
                  let info = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any],
                  let attributes = info["EXAppExtensionAttributes"] as? [String: Any],
                  let id = attributes["EXExtensionPointIdentifier"] as? String else { return nil }
            if id == "com.apple.accessory-data-provider" {
                let capabilities = attributes["EXCapabilities"] as? [String]
                guard capabilities?.contains("AccessoryNotifications.NotificationsForwarding") == true else { return nil }
            }
            return id
        })
    }
}
