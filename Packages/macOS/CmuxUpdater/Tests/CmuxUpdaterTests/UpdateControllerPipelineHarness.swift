import Foundation
@testable import CmuxUpdaterTestSupport
@testable import CmuxUpdater

@MainActor
struct Harness {
    let updater: FakeUpdater
    let clock: TestDeadlineClock
    let controller: UpdateController
    let defaults: UserDefaults
    let suiteName: String
    var model: UpdateStateModel { controller.model }

    /// `hostBundle`: the app Sparkle would replace; by default a folder this process owns, as an
    /// installed app is (the test runner's own bundle sits in Xcode, which needs a password to replace).
    init(automaticDownloads: Bool = false, hostBundle: Bundle = Harness.ownedAppBundle) {
        let suiteName = "cmux.updater.pipeline-tests.\(UUID().uuidString)"
        let defaults = UserDefaults(testSuiteName: suiteName)!
        defaults.removePersistentDomain(forName: suiteName)
        // The pipeline tests exercise an explicit host choice. Seed the shared preference so
        // each fixture owns its download policy instead of relying on registered defaults.
        defaults.set(automaticDownloads, forKey: UpdateSettings.automaticallyUpdateKey)
        let updater = FakeUpdater()
        let clock = TestDeadlineClock()
        self.updater = updater
        self.clock = clock
        self.defaults = defaults
        self.suiteName = suiteName
        self.controller = UpdateController(
            log: NoopUpdateLog(),
            clock: clock,
            hostBundle: hostBundle,
            defaults: defaults,
            isDevLikeBundle: false,
            updaterFactory: { _, _ in updater }
        )
    }

    /// An app folder in this process's temporary folder: writable, and owned by this account.
    static let ownedAppBundle: Bundle = {
        let app = FileManager.default.temporaryDirectory
            .appending(path: "cmux-updater-tests-\(getpid())/cmux.app", directoryHint: .isDirectory)
        try? FileManager.default.createDirectory(at: app, withIntermediateDirectories: true)
        return Bundle(url: app)!
    }()

    func finishSparkleCycle(error: (any Error)? = nil) {
        updater.sessionInProgress = false
        controller.driver.handleDidFinishUpdateCycle(.updates, error: error)
    }
}
