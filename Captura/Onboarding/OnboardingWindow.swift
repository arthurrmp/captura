import SwiftUI
import ScreenCaptureKit

struct OnboardingWindow: View {
    @State private var step = 0
    @State private var screenRecordingGranted = false
    @State private var checkingScreenRecording = false
    @ObservedObject var preferences: Preferences
    var onComplete: () -> Void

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
            granted: screenRecordingGranted,
            checking: checkingScreenRecording,
            onGrant: { requestScreenRecording() },
            onBack: { withAnimation { step = 0 } },
            onContinue: { withAnimation { step = 2 } }
        )
        .task { await checkScreenRecordingPermission() }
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

    // MARK: - Screen Recording Permission

    private func checkScreenRecordingPermission() async {
        do {
            _ = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
            await MainActor.run { screenRecordingGranted = true }
        } catch {
            await MainActor.run { screenRecordingGranted = false }
        }
    }

    private func requestScreenRecording() {
        checkingScreenRecording = true
        Task {
            do {
                _ = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
                await MainActor.run {
                    screenRecordingGranted = true
                    checkingScreenRecording = false
                }
            } catch {
                for _ in 0..<30 {
                    try? await Task.sleep(nanoseconds: 1_000_000_000)
                    do {
                        _ = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
                        await MainActor.run {
                            screenRecordingGranted = true
                            checkingScreenRecording = false
                        }
                        return
                    } catch {
                        continue
                    }
                }
                await MainActor.run { checkingScreenRecording = false }
            }
        }
    }

}

// MARK: - Reusable Permission Step

private struct PermissionStepView: View {
    let icon: String
    let title: String
    let description: String
    let granted: Bool
    let checking: Bool
    let onGrant: () -> Void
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

            if granted {
                Label("Access Granted", systemImage: "checkmark.circle.fill")
                    .foregroundStyle(.green)
                    .font(.headline)
            } else if checking {
                HStack(spacing: 8) {
                    ProgressView()
                        .controlSize(.small)
                    Text("Waiting for permission...")
                        .foregroundStyle(.secondary)
                        .font(.callout)
                }
            } else {
                Button("Grant Access") {
                    onGrant()
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.large)
            }

            Spacer()

            HStack {
                Button("Back") { onBack() }
                    .buttonStyle(.bordered)
                Spacer()
                Button("Continue") { onContinue() }
                    .buttonStyle(.borderedProminent)
                    .disabled(!granted)
            }
            .padding(.horizontal, 32)
            .padding(.bottom, 32)
        }
    }
}
