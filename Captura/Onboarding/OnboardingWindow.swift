import SwiftUI

struct OnboardingWindow: View {
    @State private var step: Int
    @State private var permissionState: PermissionState = .notGranted
    @ObservedObject var preferences: Preferences
    var onComplete: () -> Void

    enum PermissionState {
        case notGranted
        case needsRelaunch  // granted, but the app must restart to use it
        case granted
    }

    init(preferences: Preferences, initialStep: Int = 0, onComplete: @escaping () -> Void) {
        _step = State(initialValue: initialStep)
        _preferences = ObservedObject(wrappedValue: preferences)
        self.onComplete = onComplete
    }

    var body: some View {
        VStack(spacing: 0) {
            switch step {
            case 0:
                welcomeStep
            case 1:
                screenRecordingStep
            default:
                readyStep
            }
        }
        .frame(width: 480, height: 420)
        .background(.ultraThickMaterial)
    }

    // MARK: - Welcome

    private var welcomeStep: some View {
        VStack(spacing: 20) {
            Spacer()

            Image(systemName: "camera.viewfinder")
                .font(.system(size: 56, weight: .thin))
                .foregroundStyle(.secondary)

            Text("Welcome to Captura")
                .font(.largeTitle.weight(.semibold))

            Text("A fast, native screenshot tool with annotation,\nOCR, and color picking.")
                .multilineTextAlignment(.center)
                .foregroundStyle(.secondary)

            Spacer()

            Button("Get Started") {
                withAnimation { step = 1 }
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.large)
            .padding(.bottom, 32)
        }
    }

    // MARK: - Screen Recording

    private var screenRecordingStep: some View {
        PermissionStepView(
            icon: "rectangle.dashed.badge.record",
            title: "Screen Recording",
            description: "Captura needs screen recording access to capture your screen. This is required for all capture modes.",
            state: permissionState,
            onGrant: { requestScreenRecording() },
            onRelaunch: { ScreenPermissions.relaunch() },
            onBack: { withAnimation { step = 0 } },
            onContinue: { withAnimation { step = 2 } }
        )
        .task { await refreshPermissionState() }
        // No polling: re-check when the user comes back from System Settings
        // (the app becomes active again). If they toggled the checkbox while
        // Captura was running, macOS itself offers "Quit & Reopen".
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            Task { await refreshPermissionState() }
        }
    }

    // MARK: - Ready

    private var readyStep: some View {
        VStack(spacing: 20) {
            Spacer()

            Image(systemName: "checkmark.seal.fill")
                .font(.system(size: 32, weight: .thin))
                .foregroundStyle(.green)

            Text("You're All Set")
                .font(.title2.weight(.semibold))

            VStack(spacing: 6) {
                HotkeyRow(label: "Area Capture", combo: $preferences.areaHotkey)
                HotkeyRow(label: "Window Capture", combo: $preferences.windowHotkey)
                HotkeyRow(label: "Fullscreen", combo: $preferences.fullscreenHotkey)
                HotkeyRow(label: "Color Picker", combo: $preferences.colorPickerHotkey)
            }
            .font(.callout)
            .padding(14)
            .background(.quinary)
            .cornerRadius(8)
            .padding(.horizontal, 32)

            Text("Click any shortcut to change it.")
                .font(.caption)
                .foregroundStyle(.tertiary)

            Toggle("Launch Captura at login", isOn: $preferences.launchAtLogin)
                .toggleStyle(.checkbox)
                .padding(.top, 4)

            Spacer()

            Button("Start Using Captura") {
                UserDefaults.standard.set(true, forKey: "onboardingCompleted")
                onComplete()
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.large)
            .padding(.bottom, 24)
        }
    }

    // MARK: - Permission flow

    /// Non-prompting: figures out the current state when the step appears.
    private func refreshPermissionState() async {
        if !ScreenPermissions.hasAccess {
            permissionState = .notGranted
            return
        }
        permissionState = await ScreenPermissions.verifyWorks() ? .granted : .needsRelaunch
    }

    /// Shows the system dialog (once per launch) and takes the user straight
    /// to the Screen Recording pane; state refreshes when they come back.
    private func requestScreenRecording() {
        ScreenPermissions.request()
        ScreenPermissions.openSystemSettings()
    }
}

// MARK: - Reusable Permission Step

private struct PermissionStepView: View {
    let icon: String
    let title: String
    let description: String
    let state: OnboardingWindow.PermissionState
    let onGrant: () -> Void
    let onRelaunch: () -> Void
    let onBack: () -> Void
    let onContinue: () -> Void

    var body: some View {
        VStack(spacing: 20) {
            Spacer()

            Image(systemName: icon)
                .font(.system(size: 48, weight: .thin))
                .foregroundStyle(.secondary)

            Text(title)
                .font(.title.weight(.semibold))

            Text(description)
                .multilineTextAlignment(.center)
                .foregroundStyle(.secondary)
                .padding(.horizontal, 40)

            switch state {
            case .granted:
                Label("Access Granted", systemImage: "checkmark.circle.fill")
                    .foregroundStyle(.green)
                    .font(.headline)
            case .needsRelaunch:
                VStack(spacing: 10) {
                    Label("Access granted. Relaunch to apply", systemImage: "checkmark.circle")
                        .foregroundStyle(.secondary)
                        .font(.callout)
                    Button("Relaunch Captura") {
                        onRelaunch()
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.large)
                }
            case .notGranted:
                VStack(spacing: 8) {
                    Button("Grant Access") {
                        onGrant()
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.large)
                    Text("Enable Captura in System Settings, then come back here.")
                        .font(.caption)
                        .foregroundStyle(.tertiary)
                }
            }

            Spacer()

            HStack {
                Button("Back") { onBack() }
                    .buttonStyle(.bordered)
                Spacer()
                Button("Continue") { onContinue() }
                    .buttonStyle(.borderedProminent)
                    .disabled(state != .granted)
            }
            .padding(.horizontal, 32)
            .padding(.bottom, 32)
        }
    }
}
