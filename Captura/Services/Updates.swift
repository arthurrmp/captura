import SwiftUI
#if canImport(Sparkle)
import Sparkle
#endif

/// Finds, checks and installs new versions, with Sparkle. An update must be
/// signed with the key whose public half is in Info.plist.
///
/// Off when the build has no update address (`UPDATE_FEED` in project.yml), and
/// in builds without Xcode, which have no Sparkle: then nothing about updates
/// is shown.
@MainActor
final class Updates: NSObject, ObservableObject {
    static let shared = Updates()

    /// A version that was found while the user was busy with something else.
    @Published private(set) var waiting: String?
    @Published private(set) var lastCheck: Date?
    @Published private(set) var isOn = false
    @Published var isAutomatic = true {
        didSet { apply() }
    }

    #if DEBUG
    /// For the pictures: an update was found.
    func gallery() {
        isOn = true
        waiting = "0.2.0"
        lastCheck = Date().addingTimeInterval(-3 * 3600)
    }
    #endif

    static var feed: String { Bundle.main.object(forInfoDictionaryKey: "SUFeedURL") as? String ?? "" }

    #if canImport(Sparkle)
    private var controller: SPUStandardUpdaterController?

    func start() {
        guard controller == nil, !Self.feed.isEmpty else { return }
        let controller = SPUStandardUpdaterController(startingUpdater: true, updaterDelegate: self, userDriverDelegate: self)
        isAutomatic = controller.updater.automaticallyChecksForUpdates
        lastCheck = controller.updater.lastUpdateCheckDate
        self.controller = controller
        isOn = true
    }

    /// Shows the update, or says that this is the newest version.
    func check() { controller?.updater.checkForUpdates() }

    private func apply() {
        guard let updater = controller?.updater, updater.automaticallyChecksForUpdates != isAutomatic else { return }
        updater.automaticallyChecksForUpdates = isAutomatic
    }
    #else
    func start() {}
    func check() {}
    private func apply() {}
    #endif
}

#if canImport(Sparkle)
extension Updates: SPUUpdaterDelegate, SPUStandardUserDriverDelegate {
    nonisolated func updater(_ updater: SPUUpdater, didFinishUpdateCycleFor updateCheck: SPUUpdateCheck, error: (any Error)?) {
        MainActor.assumeIsolated { lastCheck = updater.lastUpdateCheckDate }
    }

    nonisolated var supportsGentleScheduledUpdateReminders: Bool { true }

    /// Captura has no window most of the time. A window that appears by itself
    /// would cover someone's work, so a daily check only leaves a note in the
    /// menu and in Settings.
    nonisolated func standardUserDriverShouldHandleShowingScheduledUpdate(_ update: SUAppcastItem, andInImmediateFocus immediateFocus: Bool) -> Bool {
        false
    }

    nonisolated func standardUserDriverWillHandleShowingUpdate(_ handleShowingUpdate: Bool, forUpdate update: SUAppcastItem, state: SPUUserUpdateState) {
        let version = update.displayVersionString
        MainActor.assumeIsolated { waiting = handleShowingUpdate ? nil : version }
    }

    nonisolated func standardUserDriverWillFinishUpdateSession() {
        MainActor.assumeIsolated { waiting = nil }
    }
}
#endif
