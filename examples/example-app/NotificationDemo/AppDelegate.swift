import UIKit

/// Captures the APNs device token and forwards it to the app model.
class AppDelegate: NSObject, UIApplicationDelegate {
    var onDeviceToken: ((String) -> Void)?
    var onRegistrationError: ((String) -> Void)?

    func application(_ application: UIApplication,
                     didRegisterForRemoteNotificationsWithDeviceToken deviceToken: Data) {
        let hex = deviceToken.map { String(format: "%02x", $0) }.joined()
        onDeviceToken?(hex)
    }

    func application(_ application: UIApplication,
                     didFailToRegisterForRemoteNotificationsWithError error: Error) {
        onRegistrationError?(error.localizedDescription)
    }
}
