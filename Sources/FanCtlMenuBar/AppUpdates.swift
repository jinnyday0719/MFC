import AppKit
import Sparkle

@MainActor
final class AppUpdates: NSObject, SPUUpdaterDelegate, SPUStandardUserDriverDelegate {
    static let shared = AppUpdates()
    var didChange: (() -> Void)?
    private(set) var availableVersion: String?
    private(set) var startupError: String?
    private var observation: NSKeyValueObservation?
    private lazy var controller = SPUStandardUpdaterController(
        startingUpdater: false, updaterDelegate: self, userDriverDelegate: self)

    var automaticallyChecks: Bool {
        get { controller.updater.automaticallyChecksForUpdates }
        set { controller.updater.automaticallyChecksForUpdates = newValue }
    }

    var canCheck: Bool { observation != nil && controller.updater.canCheckForUpdates }

    func start() {
        let defaults = UserDefaults.standard
        if defaults.object(forKey: "SUEnableAutomaticChecks") == nil,
           let previous = defaults.object(forKey: "updateCheckAtLaunchEnabled") as? Bool {
            defaults.set(previous, forKey: "SUEnableAutomaticChecks")
        }
        do {
            try controller.updater.start()
            observation = controller.updater.observe(\.canCheckForUpdates, options: [.initial, .new]) { [weak self] _, _ in
                DispatchQueue.main.async { self?.didChange?() }
            }
        } catch {
            startupError = error.localizedDescription
            didChange?()
        }
    }

    @objc func check() {
        guard canCheck else { return }
        NSApp.activate(ignoringOtherApps: true)
        controller.checkForUpdates(nil)
    }

    nonisolated var supportsGentleScheduledUpdateReminders: Bool { true }

    nonisolated func standardUserDriverShouldHandleShowingScheduledUpdate(
        _ update: SUAppcastItem, andInImmediateFocus immediateFocus: Bool
    ) -> Bool { false }

    nonisolated func standardUserDriverWillHandleShowingUpdate(
        _ handleShowingUpdate: Bool, forUpdate item: SUAppcastItem, state: SPUUserUpdateState
    ) {
        let version = item.displayVersionString
        DispatchQueue.main.async { [weak self] in
            self?.availableVersion = version
            self?.didChange?()
        }
    }

    func updaterDidNotFindUpdate(_ updater: SPUUpdater) {
        availableVersion = nil
        didChange?()
    }

    @objc(updater:userDidMakeChoice:forUpdate:state:)
    func updater(_ updater: SPUUpdater, userDidMake choice: SPUUserUpdateChoice,
                 forUpdate update: SUAppcastItem, state: SPUUserUpdateState) {
        if choice == .skip {
            availableVersion = nil
            didChange?()
        }
    }
}
