import AccessoryNotifications
import AccessoryTransportExtension
import ExtensionFoundation
import Foundation

@main
struct JOATNotificationProvider: AccessoryDataProvider {
    var extensionPoint: AppExtensionPoint {
        Identifier("com.apple.accessory-data-provider")
        Implementing {
            NotificationsForwarding {
                PhoneNotificationHandler(
                    preferences: { .read(UserDefaults(suiteName: ForwardingPreferences.group)) },
                    makeCodec: { PhoneNotificationPayload() }
                )
            }
        }
    }
}
