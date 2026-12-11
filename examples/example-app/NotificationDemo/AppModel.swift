import ActivityKit
import Foundation
import SwiftUI
import UIKit
import UserNotifications

/// Observable demo state: backend config, push registration, and Live Activity
/// lifecycle. Drives ContentView and receives the device token from AppDelegate.
@MainActor
final class AppModel: ObservableObject {
    @Published var backendURL: String { didSet { UserDefaults.standard.set(backendURL, forKey: "demo.backendURL") } }
    @Published var secret: String { didSet { UserDefaults.standard.set(secret, forKey: "demo.secret") } }
    @Published var permissionStatus = "not requested"
    @Published var deviceToken = ""
    @Published var deviceRegistrationId = ""
    @Published var activityRegistrationId = ""
    @Published var activityRunning = false
    @Published var log: [String] = []
    /// Identifier of the action currently running (drives spinners / disabling).
    @Published var busyAction: String?

    private var activity: Activity<DeliveryActivityAttributes>?
    private var pushTokenTask: Task<Void, Never>?
    private let impact = UIImpactFeedbackGenerator(style: .light)
    private let notify = UINotificationFeedbackGenerator()

    init() {
        backendURL = UserDefaults.standard.string(forKey: "demo.backendURL") ?? "http://192.168.178.48:8081"
        secret = UserDefaults.standard.string(forKey: "demo.secret") ?? "dev-secret"
    }

    var client: BackendClient { BackendClient(baseURL: backendURL, secret: secret) }
    var isBusy: Bool { busyAction != nil }

    func checkHealth() async {
        begin("health", "Checking backend health…")
        do {
            let resp = try await client.health()
            note("health: \(resp["language"] ?? "?") mock=\(resp["mock"] ?? "?") registrations=\(resp["registrations"] ?? "?")")
            finish()
        } catch { note("health failed: \(error.localizedDescription)"); finish(success: false) }
    }

    func note(_ message: String) {
        let line = "[\(Date().formatted(date: .omitted, time: .standard))] \(message)"
        log.insert(line, at: 0)
        if log.count > 50 { log.removeLast() }
    }

    /// Marks an action busy, gives instant feedback (log + haptic) before any await.
    private func begin(_ name: String, _ message: String) {
        busyAction = name
        note(message)
        impact.impactOccurred()
    }

    private func finish(success: Bool = true) {
        busyAction = nil
        notify.notificationOccurred(success ? .success : .error)
    }

    func requestPermission() async {
        begin("permission", "Requesting notification permission…")
        do {
            let granted = try await UNUserNotificationCenter.current()
                .requestAuthorization(options: [.alert, .sound, .badge])
            permissionStatus = granted ? "granted" : "denied"
            note("permission \(permissionStatus)")
            if granted { UIApplication.shared.registerForRemoteNotifications() }
            finish(success: granted)
        } catch {
            permissionStatus = "error"
            note("permission error: \(error.localizedDescription)")
            finish(success: false)
        }
    }

    func setDeviceToken(_ hex: String) {
        deviceToken = hex
        note("device token received (\(hex.prefix(8))…)")
        // Auto-register so a backend restart (which clears registrations) self-heals.
        Task { await registerDevice() }
    }

    /// On launch: if already authorized, re-register for remote notifications so the
    /// device token is refreshed and auto-registered (self-heals after backend restarts).
    func bootstrap() async {
        let settings = await UNUserNotificationCenter.current().notificationSettings()
        switch settings.authorizationStatus {
        case .authorized, .provisional, .ephemeral:
            permissionStatus = "granted"
            UIApplication.shared.registerForRemoteNotifications()
        case .denied:
            permissionStatus = "denied"
        default:
            permissionStatus = "not requested"
        }
    }

    func registerDevice() async {
        guard !deviceToken.isEmpty else { note("no device token yet — request permission first"); return }
        begin("register", "Registering device with backend…")
        do {
            let resp = try await client.register(kind: "device", token: deviceToken)
            deviceRegistrationId = resp["id"] as? String ?? ""
            note("registered device → \(deviceRegistrationId.prefix(8))…")
            finish()
        } catch { note("register failed: \(error.localizedDescription)"); finish(success: false) }
    }

    func sendAlert() async {
        guard !deviceRegistrationId.isEmpty else { note("register a device first"); return }
        begin("alert", "Sending alert…")
        do {
            let resp = try await client.sendAlert(registrationId: deviceRegistrationId, title: "apns-kit", body: "Hello from the demo")
            note("alert accepted=\(resp["accepted"] ?? "?") apnsId=\(resp["apnsId"] ?? "-")")
            finish(success: (resp["accepted"] as? Bool) ?? false)
        } catch { note("alert failed: \(error.localizedDescription)"); finish(success: false) }
    }

    func startActivity() async {
        guard ActivityAuthorizationInfo().areActivitiesEnabled else {
            note("Live Activities are disabled — enable in Settings"); return
        }
        begin("start", "Starting Live Activity…")
        do {
            let attributes = DeliveryActivityAttributes(orderName: "Demo order")
            let state = DeliveryActivityAttributes.ContentState(status: "Starting", progress: 0)
            let activity = try Activity.request(
                attributes: attributes,
                content: ActivityContent(state: state, staleDate: nil),
                pushType: .token)
            self.activity = activity
            activityRunning = true
            note("activity started locally; awaiting push token")
            print("[LA] started id=\(activity.id) pushType=token")
            finish()
            pushTokenTask = Task { [weak self] in
                for await tokenData in activity.pushTokenUpdates {
                    let hex = tokenData.map { String(format: "%02x", $0) }.joined()
                    print("[LA] pushToken received: \(hex.prefix(12))… (\(tokenData.count) bytes)")
                    await self?.registerActivityToken(hex)
                }
                print("[LA] pushTokenUpdates stream ended")
            }
        } catch { note("start activity failed: \(error.localizedDescription)"); print("[LA] start failed: \(error)"); finish(success: false) }
    }

    private func registerActivityToken(_ hex: String) async {
        note("activity push token received; registering…")
        print("[LA] registering activity token with \(backendURL)")
        do {
            let resp = try await client.register(kind: "activity", token: hex)
            activityRegistrationId = resp["id"] as? String ?? ""
            note("activity token registered → \(activityRegistrationId.prefix(8))…")
            print("[LA] activity registered id=\(activityRegistrationId)")
        } catch { note("activity register failed: \(error.localizedDescription)"); print("[LA] activity register failed: \(error)") }
    }

    func updateActivity() async {
        guard let activity else { note("start an activity first"); return }
        begin("update", "Updating Live Activity…")
        let state = DeliveryActivityAttributes.ContentState(status: "On its way", progress: 0.5)
        await activity.update(ActivityContent(state: state, staleDate: nil))
        if !activityRegistrationId.isEmpty {
            do {
                let resp = try await client.activityUpdate(registrationId: activityRegistrationId, status: "On its way", progress: 0.5)
                note("remote update accepted=\(resp["accepted"] ?? "?")")
                finish(success: (resp["accepted"] as? Bool) ?? false)
            } catch { note("remote update failed: \(error.localizedDescription)"); finish(success: false) }
        } else {
            note("updated locally (no activity registration yet)")
            finish()
        }
    }

    func endActivity() async {
        guard let activity else { note("no activity to end"); return }
        begin("end", "Ending Live Activity…")
        let state = DeliveryActivityAttributes.ContentState(status: "Delivered", progress: 1)
        if !activityRegistrationId.isEmpty {
            do {
                let resp = try await client.activityEnd(registrationId: activityRegistrationId, status: "Delivered")
                note("remote end accepted=\(resp["accepted"] ?? "?")")
            } catch { note("remote end failed: \(error.localizedDescription)") }
        }
        await activity.end(ActivityContent(state: state, staleDate: nil), dismissalPolicy: .default)
        pushTokenTask?.cancel()
        self.activity = nil
        activityRunning = false
        activityRegistrationId = ""
        note("activity ended")
        finish()
    }
}
