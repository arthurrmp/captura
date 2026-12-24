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
            UserDefaults.captura.set(step, forKey: Self.stepKey)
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
    @State private var litShortcut: String?
    @ObservedObject var preferences: Preferences
    var onComplete: () -> Void

    static let size = NSSize(width: 580, height: 684)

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

    @MainActor
    static func window(model: OnboardingModel, preferences: Preferences, onComplete: @escaping () -> Void) -> NSWindow {
        .captura(
            "Welcome to Captura", size: size,
            content: OnboardingWindow(model: model, preferences: preferences, onComplete: onComplete)
        )
    }

    var body: some View {
        VStack(spacing: 0) {
            Group {
                switch model.step {
                case 0: welcome
                case 1: permissions
                default: shortcuts
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
            .transition(.opacity)
            footer
        }
        .animation(.easeInOut(duration: 0.25), value: model.step)
        .background(Design.ground)
        .foregroundStyle(Design.ink)
        .tint(Design.ink)
        .task { await refreshPermissionState() }
        // Event-driven refresh: coming back from System Settings re-activates
        // the app. If the checkbox was flipped while Captura ran, macOS
        // itself offers "Quit & Reopen".
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            Task { await refreshPermissionState() }
        }
    }

    private var footer: some View {
        HStack {
            if model.step > 0 {
                Button("Back") { model.step -= 1 }.buttonStyle(.ink(.plain, height: 36))
            }
            Spacer()
            switch model.step {
            case 0:
                Button("Get started") { model.step = 1 }
                    .buttonStyle(.ink(.filled, height: 36))
                    .keyboardShortcut(.defaultAction)
            case 1:
                Button("Continue") { model.step = 2 }
                    .buttonStyle(.ink(.filled, height: 36))
                    .keyboardShortcut(.defaultAction)
                    .disabled(permissionState != .granted)
            default:
                Button("Start using Captura") {
                    UserDefaults.captura.set(true, forKey: "onboardingCompleted")
                    UserDefaults.captura.removeObject(forKey: OnboardingModel.stepKey)
                    onComplete()
                }
                .buttonStyle(.ink(.filled, height: 36))
                .keyboardShortcut(.defaultAction)
            }
        }
        .padding(.horizontal, 36)
        .padding(.bottom, 28)
        .padding(.top, 12)
    }

    // MARK: - Steps

    private var welcome: some View {
        VStack(alignment: .leading, spacing: 0) {
            ZStack {
                Lake(time: .evening)
                FramedWindow()
            }
            .frame(height: 344)
            .clipped()

            VStack(alignment: .leading, spacing: 0) {
                Text("Captura").font(.system(size: 32, weight: .semibold))
                Text("Pictures and videos of your screen, light enough to send anywhere.")
                    .font(.system(size: 15))
                    .foregroundStyle(Design.quiet)
                    .padding(.top, 5)
                VStack(alignment: .leading, spacing: 13) {
                    feature("rectangle.dashed", "An area, a window, the whole screen, a long page or a video.")
                    feature("pencil.and.outline", "Point with arrows, and blur what should stay private.")
                    feature("text.viewfinder", "Copy the text out of any picture.")
                }
                .padding(.top, 26)
            }
            .padding(.horizontal, 36)
            .padding(.top, 28)
        }
    }

    private func feature(_ icon: String, _ text: String) -> some View {
        HStack(spacing: 13) {
            Image(systemName: icon).font(.system(size: 16, weight: .medium)).frame(width: 24)
            Text(text).font(.system(size: 14))
        }
    }

    private var permissions: some View {
        VStack(alignment: .leading, spacing: 0) {
            ZStack {
                Lake(time: .noon)
                SystemSettingsSample(isOn: permissionState != .notGranted).offset(y: 10)
            }
            .frame(height: 232)
            .clipped()
            VStack(alignment: .leading, spacing: 0) {
                Text("What Captura needs").font(.system(size: 24, weight: .semibold))
                Text("Your pictures never leave this Mac. Nothing is captured until you ask for it.")
                    .font(.system(size: 14))
                    .foregroundStyle(Design.quiet)
                    .padding(.top, 5)
                    .padding(.bottom, 18)

                permission(
                    "rectangle.dashed.badge.record", "Screen Recording",
                    "Turn on Captura in the list. It cannot see the screen without this."
                ) {
                    switch permissionState {
                    case .granted: done
                    case .needsRelaunch:
                        Button("Reopen Captura") { ScreenPermissions.relaunch() }.buttonStyle(.ink)
                    case .notGranted:
                        Button("Allow\u{2026}") {
                            ScreenPermissions.request()
                            ScreenPermissions.openSystemSettings()
                        }
                        .buttonStyle(.ink)
                    }
                }
                Text("macOS asks again now and then. That is normal. If the switch is on and it still does not work, remove Captura from the list with the minus button and add it again.")
                    .font(.system(size: 12))
                    .foregroundStyle(Design.quiet)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.leading, 40)
                    .padding(.bottom, 15)
                rule
                permission(
                    "accessibility", "Accessibility (optional)",
                    "Lets Captura scroll long pages for you. Without it, you scroll yourself."
                ) {
                    if accessibilityTrusted {
                        done
                    } else {
                        Button("Allow\u{2026}") {
                            ScreenPermissions.requestAccessibility()
                            ScreenPermissions.openAccessibilitySettings()
                        }
                        .buttonStyle(.quiet)
                    }
                }
                rule
                Toggle(isOn: $preferences.launchAtLogin) {
                    permissionText("power", "Open when you log in", "Runs quietly, so the shortcuts always work.")
                }
                .toggleStyle(InkSwitch())
                .padding(.vertical, 15)
            }
            .padding(.horizontal, 36)
            .padding(.top, 28)
        }
    }

    private var done: some View {
        Label("Allowed", systemImage: "checkmark")
            .font(.system(size: 13, weight: .semibold))
            .foregroundStyle(Design.quiet)
    }

    private var rule: some View { Rectangle().fill(Design.line).frame(height: 1) }

    private func permission(
        _ icon: String, _ title: String, _ detail: String, @ViewBuilder _ control: () -> some View
    ) -> some View {
        HStack(spacing: 16) {
            permissionText(icon, title, detail)
            Spacer(minLength: 0)
            control()
        }
        .padding(.vertical, 15)
    }

    private func permissionText(_ icon: String, _ title: String, _ detail: String) -> some View {
        HStack(spacing: 14) {
            Image(systemName: icon).font(.system(size: 18, weight: .medium)).frame(width: 26)
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(.system(size: 14, weight: .medium))
                Text(detail)
                    .font(.system(size: 13))
                    .foregroundStyle(Design.quiet)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private var shortcuts: some View {
        let actions = Array(ShortcutAction.screenshots.prefix(3)) + [ShortcutAction.record]
        let lit = actions.first { $0.id == litShortcut } ?? actions[0]
        return VStack(alignment: .leading, spacing: 0) {
            KeyboardStage(used: actions.compactMap { preferences[keyPath: $0.path] }, lit: preferences[keyPath: lit.path], height: 232, drop: 12)
            ShowsConflicts(preferences: preferences) {
                ScrollView {
                    VStack(alignment: .leading, spacing: 0) {
                        Text("Your shortcuts").font(.system(size: 24, weight: .semibold))
                        Text("To take a screenshot of an area, a window or the whole screen.")
                            .font(.system(size: 14))
                            .foregroundStyle(Design.quiet)
                            .padding(.top, 5)
                            .padding(.bottom, 12)
                        ShortcutConflictNote(preferences: preferences) {
                            // Seeing the note counts as the one-time offer: don't
                            // re-raise it as an alert on later launches.
                            UserDefaults.captura.set(true, forKey: SystemShortcuts.offeredKey)
                        }
                        ForEach(actions) { action in
                            if action.id != actions[0].id { rule }
                            ShortcutRow(action: action, preferences: preferences)
                                .onHover { inside in
                                    if inside { litShortcut = action.id } else if litShortcut == action.id { litShortcut = nil }
                                }
                        }
                        Text("Click a shortcut to change it. The others are in Settings, and everything is in the menu bar at the top of the screen.")
                            .font(.system(size: 13))
                            .foregroundStyle(Design.quiet)
                            .fixedSize(horizontal: false, vertical: true)
                            .padding(.top, 14)
                    }
                    .padding(.horizontal, 36)
                    .padding(.top, 28)
                    .id(ShortcutConflictNote.page)
                }
                .scrollBounceBehavior(.basedOnSize)
            }
        }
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

// MARK: - Pictures

/// What to look for in System Settings: Captura in the list, with a switch.
private struct SystemSettingsSample: View {
    let isOn: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Screen & System Audio Recording")
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(.white.opacity(0.8))
            HStack(spacing: 11) {
                Image(nsImage: NSApp.applicationIconImage).resizable().frame(width: 36, height: 36)
                Text("Captura").font(.system(size: 15, weight: .medium))
                Spacer()
                // The one switch that is not ours keeps the system's look.
                Capsule(style: .circular)
                    .fill(isOn ? Color(nsColor: .systemGreen) : .white.opacity(0.25))
                    .frame(width: 42, height: 24)
                    .overlay(alignment: isOn ? .trailing : .leading) { Circle().fill(.white).padding(2.5) }
            }
            .foregroundStyle(.white)
            .padding(.horizontal, 12)
            .frame(height: 56)
            .background(RoundedRectangle.item.fill(.white.opacity(0.1)))
        }
        .padding(16)
        .frame(width: 330)
        .background(RoundedRectangle.panel.fill(Design.graphite.opacity(0.9)))
        .animation(.snappy, value: isOn)
        .accessibilityHidden(true)
    }
}

/// The viewfinder closes in on a window, once: what Captura does, without
/// words.
private struct FramedWindow: View {
    @State private var framed = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        SampleWindow(width: 300, shadow: true)
            .padding(12)
            .overlay {
                AreaFrame(length: 30, weight: 4.5, hasEdge: false)
                    .padding(-3)
                    .padding(framed || reduceMotion ? 0 : -46)
                    .opacity(framed || reduceMotion ? 1 : 0)
            }
            .offset(y: 8)
            .onAppear {
                withAnimation(.spring(response: 0.7, dampingFraction: 0.72).delay(0.35)) { framed = true }
            }
    }
}
