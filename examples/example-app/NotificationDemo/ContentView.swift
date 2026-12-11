import SwiftUI
import UIKit

struct ContentView: View {
    @EnvironmentObject private var model: AppModel

    var body: some View {
        NavigationStack {
            Form {
                Section("Backend") {
                    TextField("Backend URL", text: $model.backendURL)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .keyboardType(.URL)
                    TextField("Demo secret", text: $model.secret)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                    ActionButton(title: "Check health", action: "health") { await model.checkHealth() }
                }

                Section("Push registration") {
                    LabeledContent("Permission", value: model.permissionStatus)
                    ActionButton(title: "Request permission", action: "permission") { await model.requestPermission() }
                    if !model.deviceToken.isEmpty {
                        LabeledContent("Device token", value: String(model.deviceToken.prefix(12)) + "…")
                    }
                    ActionButton(title: "Register device", action: "register", disabled: model.deviceToken.isEmpty) { await model.registerDevice() }
                    ActionButton(title: "Send alert", action: "alert", disabled: model.deviceRegistrationId.isEmpty) { await model.sendAlert() }
                }

                Section("Live Activity") {
                    LabeledContent("Running", value: model.activityRunning ? "yes" : "no")
                    if !model.activityRegistrationId.isEmpty {
                        LabeledContent("Registration", value: String(model.activityRegistrationId.prefix(8)) + "…")
                    }
                    ActionButton(title: "Start activity", action: "start", disabled: model.activityRunning) { await model.startActivity() }
                    ActionButton(title: "Update (0.5)", action: "update", disabled: !model.activityRunning) { await model.updateActivity() }
                    ActionButton(title: "End activity", action: "end", disabled: !model.activityRunning) { await model.endActivity() }
                }

                Section("Log") {
                    if model.log.isEmpty {
                        Text("No events yet.").foregroundStyle(.secondary)
                    } else {
                        ForEach(model.log, id: \.self) { line in
                            Text(line).font(.caption.monospaced())
                        }
                    }
                }
            }
            .navigationTitle("apns-kit demo")
            .scrollDismissesKeyboard(.interactively)
        }
        .onAppear {
            KeyboardDismissInstaller.shared.install()
            Task { await model.bootstrap() }
        }
    }
}

/// Button with instant press feedback, a busy spinner, and disabling while any
/// action runs — so a tap always visibly registers.
struct ActionButton: View {
    let title: String
    let action: String
    var disabled: Bool = false
    @EnvironmentObject private var model: AppModel
    let run: () async -> Void

    private var isBusy: Bool { model.busyAction == action }

    var body: some View {
        Button {
            Task { await run() }
        } label: {
            HStack(spacing: 8) {
                if isBusy { ProgressView().controlSize(.small) }
                Text(isBusy ? "Working…" : title)
                    .fontWeight(.medium)
                Spacer()
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(PressableButtonStyle())
        .disabled(disabled || model.isBusy)
        .opacity(disabled ? 0.4 : 1)
    }
}

/// Visible pressed state (scale + tint) so taps feel responsive.
struct PressableButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .padding(.vertical, 10)
            .padding(.horizontal, 12)
            .frame(maxWidth: .infinity)
            .background(
                RoundedRectangle(cornerRadius: 9)
                    .fill(Color.accentColor.opacity(configuration.isPressed ? 0.35 : 0.12))
            )
            .foregroundStyle(Color.accentColor)
            .scaleEffect(configuration.isPressed ? 0.97 : 1)
            .animation(.easeOut(duration: 0.08), value: configuration.isPressed)
    }
}

#Preview {
    ContentView().environmentObject(AppModel())
}

/// Dismisses the keyboard when tapping outside text inputs. Installs a window-level
/// tap gesture that does not cancel touches (so buttons still work) and ignores taps
/// on text fields/text views AND controls (buttons), so it never eats a button tap.
private final class KeyboardDismissInstaller: NSObject, UIGestureRecognizerDelegate {
    static let shared = KeyboardDismissInstaller()
    private var installed = false

    func install() {
        guard !installed else { return }
        guard let window = UIApplication.shared.connectedScenes
            .compactMap({ ($0 as? UIWindowScene)?.windows.first(where: { $0.isKeyWindow }) })
            .first else { return }
        let tap = UITapGestureRecognizer(target: self, action: #selector(resign))
        tap.cancelsTouchesInView = false
        tap.delegate = self
        window.addGestureRecognizer(tap)
        installed = true
    }

    @objc private func resign() {
        UIApplication.shared.sendAction(#selector(UIResponder.resignFirstResponder), to: nil, from: nil, for: nil)
    }

    func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldReceive touch: UITouch) -> Bool {
        var view = touch.view
        while let v = view {
            // Let text inputs focus and let controls (buttons) receive taps normally.
            if v is UITextField || v is UITextView || v is UIControl { return false }
            view = v.superview
        }
        return true
    }
}
