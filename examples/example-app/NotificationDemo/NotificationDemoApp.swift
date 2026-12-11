import SwiftUI

@main
struct NotificationDemoApp: App {
    @UIApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    @StateObject private var model = AppModel()

    var body: some Scene {
        WindowGroup {
            ContentView()
                .environmentObject(model)
                .onAppear {
                    appDelegate.onDeviceToken = { [weak model] token in
                        Task { @MainActor in model?.setDeviceToken(token) }
                    }
                    appDelegate.onRegistrationError = { [weak model] message in
                        Task { @MainActor in model?.note("registration error: \(message)") }
                    }
                }
        }
    }
}
