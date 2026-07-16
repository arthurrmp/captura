import SwiftUI

/// Externally drivable step state: a capture failure can push an already-open
/// onboarding window to the permission step, and the app can read where the
/// user was when they closed the window.
@MainActor
final class OnboardingModel: ObservableObject {
    /// Persisted so the relaunch a fresh Screen Recording grant requires
    /// resumes onboarding where the user left off, not at the welcome step.
    static let stepKey = "onboardingStep"

    @Published var step: Int {
        didSet {
            UserDefaults.standard.set(step, forKey: Self.stepKey)
        }
    }

    init(step: Int = 0) {
        self.step = step
    }
}

struct OnboardingWindow: View {
    @ObservedObject private var model: OnboardingModel
    @State private var permissionState: PermissionState = .notGranted
    @State private var accessibilityTrusted = false
    /// Conflicts the user just fixed, so the row can stay and say "Fixed"
    /// instead of vanishing under the cursor.
    @State private var fixedConflicts: [SystemShortcuts.Conflict] = []
    @ObservedObject var preferences: Preferences
    var onComplete: () -> Void

    private var step: Int { model.step }

    private var stepTransition: AnyTransition {
        .asymmetric(
            insertion: .move(edge: .trailing).combined(with: .opacity),
            removal: .move(edge: .leading).combined(with: .opacity)
        )
    }

    enum PermissionState {
        case notGranted
        case needsRelaunch  // granted, but the app must restart to use it
        case granted
    }

    init(model: OnboardingModel, preferences: Preferences, onComplete: @escaping () -> Void) {
        _model = ObservedObject(wrappedValue: model)
        _preferences = ObservedObject(wrappedValue: preferences)
        self.onComplete = onComplete
    }

    var body: some View {
        ZStack {
            switch step {
            case 0:
                welcomeStep
                    .transition(stepTransition)
            case 1:
                permissionsStep
                    .transition(stepTransition)
            default:
                readyStep
                    .transition(stepTransition)
            }
        }
        .animation(.spring(response: 0.5, dampingFraction: 0.86), value: step)
        .frame(width: 520, height: 640)
        .background(.ultraThickMaterial)
        .task { await refreshPermissionState() }
        // Event-driven refresh: coming back from System Settings re-activates
        // the app. If the checkbox was flipped while Captura ran, macOS
        // itself offers "Quit & Reopen".
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            Task { await refreshPermissionState() }
        }
    }

    // MARK: - Welcome

    private var welcomeStep: some View {
        VStack(spacing: 0) {
            Spacer()

            Image(nsImage: NSApp.applicationIconImage)
                .resizable()
                .frame(width: 96, height: 96)
                .shadow(color: .black.opacity(0.25), radius: 12, y: 6)
                .entrance(0.05, scale: true)

            Text("Captura")
                .font(.system(size: 34, weight: .bold, design: .rounded))
                .padding(.top, 14)
                .entrance(0.18)

            Text("Screenshots, but faster.")
                .font(.title3)
                .foregroundStyle(.secondary)
                .padding(.top, 2)
                .entrance(0.26)

            VStack(alignment: .leading, spacing: 18) {
                FeatureRow(
                    icon: "rectangle.dashed",
                    tint: .blue,
                    title: "Capture anything",
                    detail: "Areas, windows, full screens, and entire scrolling pages."
                )
                .entrance(0.4)
                FeatureRow(
                    icon: "pencil.and.outline",
                    tint: .orange,
                    title: "Annotate beautifully",
                    detail: "Arrows, balloons, blur, highlights. The canvas grows with you."
                )
                .entrance(0.5)
                FeatureRow(
                    icon: "text.viewfinder",
                    tint: .purple,
                    title: "Copy text from pixels",
                    detail: "On-device OCR turns any region of the screen into text."
                )
                .entrance(0.6)
            }
            .padding(.top, 34)
            .padding(.horizontal, 76)

            Spacer()

            Button("Get Started") {
                model.step = 1
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.large)
            .padding(.bottom, 36)
            .entrance(0.75)
        }
    }

    // MARK: - Permissions

    private var permissionsStep: some View {
        VStack(spacing: 0) {
            Text("Permissions")
                .font(.system(size: 26, weight: .bold, design: .rounded))
                .padding(.top, 44)
                .entrance(0.05)

            Text("Captura runs entirely on your Mac.\nThis is everything it needs, and why.")
                .multilineTextAlignment(.center)
                .foregroundStyle(.secondary)
                .padding(.top, 4)
                .entrance(0.12)

            VStack(spacing: 14) {
                PermissionRow(
                    icon: "rectangle.dashed.badge.record",
                    tint: .red,
                    title: "Screen Recording",
                    badge: "Required",
                    detail: "Lets Captura read the pixels on your displays. Nothing is captured until you press a shortcut, and nothing ever leaves this Mac."
                ) {
                    switch permissionState {
                    case .granted:
                        Label("Granted", systemImage: "checkmark.circle.fill")
                            .foregroundStyle(.green)
                            .font(.callout.weight(.medium))
                    case .needsRelaunch:
                        Button("Relaunch") {
                            ScreenPermissions.relaunch()
                        }
                        .buttonStyle(.borderedProminent)
                    case .notGranted:
                        Button("Grant\u{2026}") {
                            ScreenPermissions.request()
                            ScreenPermissions.openSystemSettings()
                        }
                        .buttonStyle(.borderedProminent)
                    }
                }
                .entrance(0.24)

                PermissionRow(
                    icon: "accessibility",
                    tint: .blue,
                    title: "Accessibility",
                    badge: "Optional",
                    detail: "Lets Captura scroll the page for you during scrolling captures. Skip it if you'd rather scroll yourself."
                ) {
                    if accessibilityTrusted {
                        Label("Granted", systemImage: "checkmark.circle.fill")
                            .foregroundStyle(.green)
                            .font(.callout.weight(.medium))
                    } else {
                        Button("Grant\u{2026}") {
                            ScreenPermissions.requestAccessibility()
                            ScreenPermissions.openAccessibilitySettings()
                        }
                        .buttonStyle(.bordered)
                    }
                }
                .entrance(0.34)

                PermissionRow(
                    icon: "power",
                    tint: .green,
                    title: "Launch at Login",
                    badge: "Optional",
                    detail: "Starts Captura quietly in the background so the hotkeys are always ready."
                ) {
                    Toggle("", isOn: $preferences.launchAtLogin)
                        .toggleStyle(.switch)
                        .labelsHidden()
                }
                .entrance(0.44)
            }
            .padding(.top, 26)
            .padding(.horizontal, 36)

            Spacer()

            HStack {
                Button("Back") { model.step = 0 }
                    .buttonStyle(.bordered)
                Spacer()
                Button("Continue") { model.step = 2 }
                    .buttonStyle(.borderedProminent)
                    .disabled(permissionState != .granted)
            }
            .padding(.horizontal, 36)
            .padding(.bottom, 32)
            .entrance(0.55)
        }
    }

    // MARK: - Ready

    private var readyStep: some View {
        // Recomputed on every body pass: editing a ShortcutRow below can
        // create or clear a collision live.
        let conflicts = SystemShortcuts.conflicts(with: preferences.allHotkeys)
        return VStack(spacing: 20) {
            Spacer()

            Image(systemName: "checkmark.seal.fill")
                .font(.system(size: 40, weight: .thin))
                .foregroundStyle(.green)
                .entrance(0.1, scale: true)

            Text("You're All Set")
                .font(.system(size: 26, weight: .bold, design: .rounded))
                .entrance(0.22)

            VStack(spacing: 0) {
                ShortcutRow(icon: "rectangle.dashed", tint: .blue, title: "Area Capture",
                            combo: $preferences.areaHotkey, others: others(excluding: \.areaHotkey))
                ShortcutRow(icon: "macwindow", tint: .cyan, title: "Window Capture",
                            combo: $preferences.windowHotkey, others: others(excluding: \.windowHotkey))
                ShortcutRow(icon: "desktopcomputer", tint: .teal, title: "Fullscreen",
                            combo: $preferences.fullscreenHotkey, others: others(excluding: \.fullscreenHotkey))
                ShortcutRow(icon: "arrow.up.and.down.text.horizontal", tint: .orange, title: "Scrolling Capture",
                            combo: $preferences.scrollCaptureHotkey, others: others(excluding: \.scrollCaptureHotkey))
                ShortcutRow(icon: "text.viewfinder", tint: .purple, title: "Capture Text (OCR)",
                            combo: $preferences.ocrCaptureHotkey, others: others(excluding: \.ocrCaptureHotkey))
                ShortcutRow(icon: "eyedropper", tint: .green, title: "Color Picker",
                            combo: $preferences.colorPickerHotkey, others: others(excluding: \.colorPickerHotkey))
            }
            .padding(.vertical, 4)
            .background(RoundedRectangle(cornerRadius: 12).fill(.quinary))
            .padding(.horizontal, 52)
            .entrance(0.34)

            Text("Click any shortcut to change it.")
                .font(.caption)
                .foregroundStyle(.tertiary)
                .entrance(0.44)

            // A Captura hotkey macOS also owns (the default fullscreen
            // \u{21E7}\u{2318}3, say) fires both apps at once. Surface the
            // collision right next to the shortcuts it involves and offer to
            // turn off just the colliding built-in.
            if !conflicts.isEmpty || !fixedConflicts.isEmpty {
                let shown = conflicts.isEmpty ? fixedConflicts : conflicts
                let combos = shown.map(\.combo.displayString).joined(separator: " and ")
                PermissionRow(
                    icon: "keyboard",
                    tint: .orange,
                    title: "Shortcut Conflict",
                    badge: combos,
                    detail: conflicts.isEmpty
                        ? "The built-in macOS shortcut is off; only Captura answers now. Re-enable it anytime in System Settings > Keyboard."
                        : conflicts.count == 1
                            ? "\(combos) is also macOS's built-in screenshot shortcut, so pressing it would trigger both apps. Turn the built-in one off? You can re-enable it anytime in System Settings."
                            : "\(combos) are also macOS's built-in screenshot shortcuts, so pressing them would trigger both apps. Turn the built-in ones off? You can re-enable them anytime in System Settings."
                ) {
                    if conflicts.isEmpty {
                        Label("Fixed", systemImage: "checkmark.circle.fill")
                            .foregroundStyle(.green)
                            .font(.callout.weight(.medium))
                    } else {
                        Button("Turn Off") {
                            fixedConflicts = conflicts
                            SystemShortcuts.turnOff(conflicts)
                        }
                        .buttonStyle(.bordered)
                    }
                }
                .padding(.horizontal, 52)
                .entrance(0.5)
                .onAppear {
                    // Seeing the row counts as the one-time offer: don't
                    // re-raise it as an alert on later launches.
                    UserDefaults.standard.set(true, forKey: SystemShortcuts.offeredKey)
                }
            }

            Spacer()

            Button("Start Using Captura") {
                UserDefaults.standard.set(true, forKey: "onboardingCompleted")
                UserDefaults.standard.removeObject(forKey: OnboardingModel.stepKey)
                onComplete()
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.large)
            .padding(.bottom, 32)
            .entrance(0.56)
        }
    }

    /// Every combo except the row's own, for duplicate rejection.
    private func others(excluding keyPath: KeyPath<Preferences, HotkeyCombo?>) -> [HotkeyCombo] {
        let all: [KeyPath<Preferences, HotkeyCombo?>] = [
            \.areaHotkey, \.windowHotkey, \.fullscreenHotkey, \.scrollCaptureHotkey,
            \.repeatLastHotkey, \.ocrCaptureHotkey, \.colorPickerHotkey,
        ]
        return all.filter { $0 != keyPath }.compactMap { preferences[keyPath: $0] }
    }

    // MARK: - State

    /// Non-prompting: figures out the current state whenever the window
    /// appears or the app becomes active again.
    private func refreshPermissionState() async {
        accessibilityTrusted = ScreenPermissions.accessibilityTrusted
        if !ScreenPermissions.hasAccess {
            permissionState = .notGranted
            return
        }
        permissionState = await ScreenPermissions.verifyWorks() ? .granted : .needsRelaunch
    }
}

// MARK: - Entrance choreography

/// Fades and floats content in with a spring, optionally scaling up, on a
/// staggered delay: the keynote feel without a single timeline to manage.
private struct Entrance: ViewModifier {
    let delay: Double
    let scale: Bool
    @State private var shown = false

    func body(content: Content) -> some View {
        content
            .opacity(shown ? 1 : 0)
            .offset(y: shown ? 0 : 16)
            .scaleEffect(scale && !shown ? 0.7 : 1)
            .onAppear {
                withAnimation(.spring(response: 0.6, dampingFraction: 0.8).delay(delay)) {
                    shown = true
                }
            }
    }
}

private extension View {
    func entrance(_ delay: Double, scale: Bool = false) -> some View {
        modifier(Entrance(delay: delay, scale: scale))
    }
}

// MARK: - Rows

private struct FeatureRow: View {
    let icon: String
    let tint: Color
    let title: String
    let detail: String

    var body: some View {
        HStack(alignment: .top, spacing: 14) {
            Image(systemName: icon)
                .font(.system(size: 19, weight: .medium))
                .foregroundStyle(tint)
                .frame(width: 30)
            VStack(alignment: .leading, spacing: 1) {
                Text(title)
                    .font(.headline)
                Text(detail)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }
}

private struct PermissionRow<Trailing: View>: View {
    let icon: String
    let tint: Color
    let title: String
    let badge: String
    let detail: String
    @ViewBuilder let trailing: () -> Trailing

    var body: some View {
        HStack(alignment: .center, spacing: 14) {
            Image(systemName: icon)
                .font(.system(size: 20, weight: .medium))
                .foregroundStyle(.white)
                .frame(width: 40, height: 40)
                .background(RoundedRectangle(cornerRadius: 9).fill(tint.gradient))

            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text(title)
                        .font(.headline)
                    Text(badge)
                        .font(.caption2.weight(.semibold))
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(Capsule().fill(.quaternary))
                        .foregroundStyle(.secondary)
                }
                Text(detail)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            Spacer(minLength: 8)

            trailing()
        }
        .padding(14)
        .background(RoundedRectangle(cornerRadius: 12).fill(.quinary))
    }
}
