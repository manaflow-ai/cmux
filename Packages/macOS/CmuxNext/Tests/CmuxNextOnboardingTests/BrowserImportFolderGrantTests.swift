import AppKit
import CmuxNextBrowserImport
import CmuxNextPages
@testable import CmuxNextOnboarding
import Foundation
import Testing

/// Import from Browser asks for each browser's profile folder before it reads
/// anything there (Zen's flow: the open panel at the folder, a security-scoped
/// bookmark kept per browser). Passwords get one explainer right before the
/// Keychain prompt, and a CSV import stands in when the Keychain key is not
/// allowed or the build cannot read saved passwords.
@MainActor @Suite(.serialized) struct BrowserImportFolderGrantTests {
    // MARK: Grants on disk

    /// A home with one Chrome profile (`Default`, with bookmarks).
    private static func chromeHome() throws -> URL {
        let home = FileManager.default.temporaryDirectory.appending(path: "folder-grant-\(UUID().uuidString)", directoryHint: .isDirectory)
        let chrome = home.appending(path: "Library/Application Support/Google/Chrome", directoryHint: .isDirectory)
        let profile = chrome.appending(path: "Default", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: profile, withIntermediateDirectories: true)
        let state = #"{"profile":{"info_cache":{"Default":{"name":"Work"}},"profiles_order":["Default"]}}"#
        try Data(state.utf8).write(to: chrome.appending(path: "Local State"))
        try Data(#"{"roots":{}}"#.utf8).write(to: profile.appending(path: "Bookmarks"))
        return home
    }

    private static func grants(_ home: URL) -> BrowserFolderGrants {
        BrowserFolderGrants(environment: ImportEnvironment(homeDirectory: home, locateApp: { _ in nil }), store: MemoryBrowserFolderGrantStore())
    }

    @Test func aBrowserWithoutAGrantIsListedButNotRead() throws {
        let home = try Self.chromeHome()
        defer { try? FileManager.default.removeItem(at: home) }
        let grants = Self.grants(home)

        #expect(grants.awaiting().contains(.chrome))
        #expect(!grants.detect().contains { $0.browser == .chrome })
        #expect(grants.folder(.chrome).path.hasSuffix("Library/Application Support/Google/Chrome"))
    }

    @Test func onlyTheBrowsersOwnFolderGrantsAccess() throws {
        let home = try Self.chromeHome()
        defer { try? FileManager.default.removeItem(at: home) }
        let grants = Self.grants(home)

        // The parent folder, or a profile inside, is not the grant the panel asked for.
        #expect(throws: BrowserFolderGrants.GrantError.self) {
            try grants.grant(home.appending(path: "Library/Application Support", directoryHint: .isDirectory), for: .chrome)
        }
        #expect(throws: BrowserFolderGrants.GrantError.self) {
            try grants.grant(grants.folder(.chrome).appending(path: "Default", directoryHint: .isDirectory), for: .chrome)
        }
        #expect(!grants.isGranted(.chrome))

        try grants.grant(grants.folder(.chrome), for: .chrome)
        #expect(grants.isGranted(.chrome))
        #expect(!grants.awaiting().contains(.chrome))
        let chrome = try #require(grants.detect().first { $0.browser == .chrome })
        #expect(chrome.profiles.map(\.displayName) == ["Work"])

        grants.revoke(.chrome)
        #expect(!grants.isGranted(.chrome))
        #expect(grants.awaiting().contains(.chrome))
    }

    @Test func aGrantSurvivesANewStoreReader() throws {
        let home = try Self.chromeHome()
        defer { try? FileManager.default.removeItem(at: home) }
        let store = MemoryBrowserFolderGrantStore()
        let environment = ImportEnvironment(homeDirectory: home, locateApp: { _ in nil })
        try BrowserFolderGrants(environment: environment, store: store).grant(
            environment.dataDirectory(.chrome), for: .chrome)

        // The bookmark is what is kept: a later launch resolves it.
        #expect(BrowserFolderGrants(environment: environment, store: store).isGranted(.chrome))
    }

    // MARK: The step

    private static func until(_ condition: () -> Bool, within timeout: Duration = .seconds(5)) async {
        let deadline = ContinuousClock.now + timeout
        while !condition(), ContinuousClock.now < deadline { try? await Task.sleep(for: .milliseconds(10)) }
    }

    private static func profile(_ browser: ImportBrowser, passwords: DataAvailability) -> BrowserSourceProfile {
        BrowserSourceProfile(browser: browser, directoryName: "Default", displayName: "Work",
                             path: URL(fileURLWithPath: "/tmp/\(browser.rawValue)/Default"),
                             availability: [.bookmarks: .available, .history: .available, .passwords: passwords])
    }

    @Test func setupOffersDiscoveredFolderThenImportsOnlyItsSelectedProfile() async throws {
        let home = try Self.chromeHome()
        defer { try? FileManager.default.removeItem(at: home) }
        let grants = Self.grants(home)
        let fork = home.appending(path: "Library/Application Support/FixtureFork", directoryHint: .isDirectory)
        try FileManager.default.copyItem(at: grants.folder(.chrome), to: fork)
        let slack = home.appending(path: "Library/Application Support/Slack", directoryHint: .isDirectory)
        try FileManager.default.copyItem(at: fork, to: slack)
        let services = MockOnboardingServices()
        services.awaitingAccess = grants.awaiting()
        let browser = try #require(services.awaitingAccess.first { $0.rawValue == "found.fixturefork" })
        let embedded = try #require(services.awaitingAccess.first { $0.rawValue == "found.slack" })
        #expect(embedded.kind == .appWithEmbeddedBrowser)
        let model = OnboardingModel(services: services, step: .importData)
        let setup = SetupModalState(model: model)
        defer { setup.stop() }
        setup.selectStep(.importData)
        let step = model.importer
        await Self.until { step.phase == .ready }
        #expect(step.awaitingAccess.contains(.chrome))
        #expect(step.awaitingAccess.filter { $0 == browser }.count == 1)
        #expect(!step.awaitingAccess.contains(embedded))
        #expect(step.profiles.isEmpty)

        try grants.grant(fork, for: browser)
        try grants.grant(slack, for: embedded)
        services.sources = grants.detect()
        #expect(services.sources.contains { $0.browser == embedded })
        services.awaitingAccess = grants.awaiting()
        services.grantsAccess = true
        let provider = SetupModalPageProvider(state: setup)
        let context = PageCallContext(page: "cmux.onboarding", userGesture: true, gestureEvent: 1)
        _ = try await provider.call("cmux.onboarding.import.askAccess", params: ["browser": .string(browser.rawValue)], context: context)
        await Self.until { services.detections == 2 && step.phase == .ready }
        #expect(services.accessRequests == [browser])
        #expect(step.awaitingAccess.contains(.chrome))
        #expect(!step.awaitingAccess.contains(browser))
        #expect(step.profiles.map(\.browser) == [browser])
        #expect(step.profiles.map(\.displayName) == ["Work"])
        #expect(services.plans.isEmpty)
        setup.advancePrimary()
        await Self.until { !services.plans.isEmpty }
        #expect(services.plans.first?.items.map { $0.profile.browser } == [browser])
    }

    @Test func discoveryUsesAppIdentityEvenWhenDisplayNamesAreMisleading() throws {
        let home = try Self.chromeHome()
        defer { try? FileManager.default.removeItem(at: home) }
        let chrome = Self.grants(home).folder(.chrome)
        for (folder, bundle, label) in [("Fork", "example.fork", "Slack"), ("Chat", "com.tinyspeck.slackmacgap", "Fork")] {
            try FileManager.default.copyItem(at: chrome, to: home.appending(path: "Library/Application Support/\(folder)"))
            let contents = home.appending(path: "\(folder).app/Contents", directoryHint: .isDirectory)
            try FileManager.default.createDirectory(at: contents, withIntermediateDirectories: true)
            let info = ["CFBundleIdentifier": bundle, "CFBundleDisplayName": label]
            try PropertyListEncoder().encode(info).write(to: contents.appending(path: "Info.plist"))
        }
        let environment = ImportEnvironment(homeDirectory: home, locateApp: { _ in nil },
                                            locateAppNamed: { home.appending(path: "\($0).app", directoryHint: .isDirectory) })
        let found = BrowserSourceDiscovery(environment: environment).browsers()
        let fork = try #require(found.first { $0.rawValue == "found.fork" })
        let chat = try #require(found.first { $0.rawValue == "found.chat" })
        #expect(fork.displayName == "Slack")
        #expect(chat.displayName == "Fork")
        #expect(ImportStepModel.isSetupBrowser(fork, nil))
        #expect(!ImportStepModel.isSetupBrowser(chat, nil))
    }

    @Test func immersiveImportKeepsDiscoveredProfileWithoutAnInstalledApp() async throws {
        let home = try Self.chromeHome()
        defer { try? FileManager.default.removeItem(at: home) }
        let grants = Self.grants(home)
        let fork = home.appending(path: "Library/Application Support/FixtureFork", directoryHint: .isDirectory)
        try FileManager.default.copyItem(at: grants.folder(.chrome), to: fork)
        let browser = try #require(grants.awaiting().first { $0.rawValue == "found.fixturefork" })
        try grants.grant(fork, for: browser)
        let services = MockOnboardingServices()
        services.sources = grants.detect()
        let model = OnboardingModel(services: services, step: .importData)
        let state = ImmersiveOnboardingState(model: model, host: nil)
        state.stage = .importData
        let provider = ImmersiveOnboardingPageProvider(state: state, surface: .overlay)
        let context = PageCallContext(page: "cmux.onboarding.immersive", userGesture: true, gestureEvent: 1)
        _ = try await provider.call("cmux.onboarding.immersive", params: ["action": "importDetect"], context: context)
        await Self.until { model.importer.phase == .ready }
        #expect(model.importer.profiles.map(\.browser) == [browser])
        _ = try await provider.call("cmux.onboarding.immersive", params: ["action": "importStart"], context: context)
        await Self.until { !services.plans.isEmpty }
        #expect(services.plans.first?.items.map { $0.profile.browser } == [browser])
    }

    @Test func setupOpensOnePanelFromTheListAndKeepsSelectionOnCancel() async throws {
        let services = MockOnboardingServices()
        let firefox = Self.profile(.firefox, passwords: .absent)
        services.sources = [BrowserSource(browser: .firefox, appURL: nil, profiles: [firefox])]
        services.awaitingAccess = [.chrome]
        services.grantsAccess = false
        let model = OnboardingModel(services: services, step: .importData)
        let state = SetupModalState(model: model)
        let step = model.importer
        state.selectStep(.importData)
        await Self.until { step.phase == .ready }
        let provider = SetupModalPageProvider(state: state)
        func click(_ event: TimeInterval) async throws {
            let context = PageCallContext(page: "cmux.onboarding", userGesture: true, gestureEvent: event)
            _ = try await provider.call("cmux.onboarding.import.askAccess", params: ["browser": "chrome"], context: context)
        }

        step.toggle(firefox)
        let selection = step.selectedProfiles
        try await click(1)
        #expect(step.phase == .ready)
        #expect(step.explainingAccess == nil)
        await Self.until { !step.requestingAccess }
        #expect(services.accessRequests == [.chrome])
        #expect(services.detections == 1)
        #expect(step.awaitingAccess == [.chrome])
        #expect(step.selectedProfiles == selection)
        #expect(step.canEditSelection)

        services.grantsAccess = true
        services.awaitingAccess = []
        services.sources.append(BrowserSource(browser: .chrome, appURL: nil, profiles: [Self.profile(.chrome, passwords: .absent)]))
        try await click(2)
        await Self.until { step.phase == .ready && step.awaitingAccess.isEmpty }
        #expect(services.accessRequests == [.chrome, .chrome])
        #expect(services.detections == 2)
        #expect(step.profiles.map(\.browser).contains(.chrome))
        #expect(services.plans.isEmpty)
    }

    @Test func continueOpensThePanelForThatBrowserThenLooksAgain() async {
        let services = MockOnboardingServices()
        services.awaitingAccess = [.chrome]
        let onboarding = OnboardingModel(services: services, step: .importData)
        let step = onboarding.importer
        step.detect()
        await Self.until { step.phase == .ready }
        #expect(step.awaitingAccess == [.chrome])

        step.askAccess(.chrome)
        #expect(step.phase == .explainingAccess(.chrome))
        #expect(onboarding.primaryTitle == OnboardingStrings.continueTitle)

        // The grant is made: the browser's profiles are read now.
        services.grantsAccess = true
        services.sources = [BrowserSource(browser: .chrome, appURL: nil, profiles: [Self.profile(.chrome, passwords: .absent)])]
        services.awaitingAccess = []
        onboarding.next()
        await Self.until { step.phase == .ready && !step.profiles.isEmpty }
        #expect(services.accessRequests == [.chrome])
        #expect(services.detections == 2)
        #expect(step.awaitingAccess.isEmpty)
        #expect(step.profiles.map(\.browser) == [.chrome])
    }

    @Test func cancelOrARefusedPanelReadsNothing() async {
        let services = MockOnboardingServices()
        services.awaitingAccess = [.chrome]
        let step = OnboardingModel(services: services, step: .importData).importer
        step.detect()
        await Self.until { step.phase == .ready }

        step.askAccess(.chrome)
        step.cancelAccess()
        #expect(step.phase == .ready)
        #expect(services.accessRequests.isEmpty)

        step.askAccess(.chrome)
        services.grantsAccess = false
        step.continueAccess()
        await Self.until { services.accessRequests == [.chrome] && !step.requestingAccess }
        // Still on the explainer, saying the folder was not allowed; nothing detected again.
        #expect(step.phase == .explainingAccess(.chrome))
        #expect(step.accessNotGranted)
        #expect(services.detections == 1)
    }

    @Test func setupWaitsForPasswordConsentBeforeAdvancing() async {
        let services = MockOnboardingServices()
        services.passwordStore = true
        services.sources = [BrowserSource(browser: .chrome, appURL: nil, profiles: [Self.profile(.chrome, passwords: .available)])]
        let locked = BrowserSourceProfile(browser: .safari, directoryName: "Default", displayName: "Safari",
                                          path: URL(fileURLWithPath: "/mock/Safari"), availability: [.history: .needsFullDiskAccess])
        services.sources.append(BrowserSource(browser: .safari, appURL: nil, profiles: [locked]))
        let model = OnboardingModel(services: services, step: .importData)
        let setup = SetupModalState(model: model)
        defer { setup.stop() }
        setup.selectStep(.importData)
        await Self.until { model.importer.phase == .ready }
        setup.advancePrimary()
        #expect(setup.step == .importData)
        #expect(model.importer.needsFullDiskAccess)
        setup.windowBecameKey()
        #expect(model.importer.isConfirmingPasswords)
        setup.advancePrimary()
        #expect(!model.importer.authorizing)
        #expect(services.authorizationReasons.isEmpty)
        #expect(services.plans.isEmpty)
    }

    @Test func theKeychainExplainerComesRightBeforePasswordsAreRead() async {
        let services = MockOnboardingServices()
        services.passwordStore = true
        services.sources = [BrowserSource(browser: .chrome, appURL: nil, profiles: [Self.profile(.chrome, passwords: .available)])]
        let onboarding = OnboardingModel(services: services, step: .importData)
        let step = onboarding.importer
        step.detect()
        await Self.until { step.phase == .ready }

        onboarding.next()
        #expect(step.isConfirmingPasswords)
        #expect(onboarding.primaryTitle == OnboardingStrings.beginImporting)
        #expect(onboarding.skipTitle == OnboardingStrings.skipImporting)
        #expect(step.passwordKeychainItems == ["Chrome Safe Storage"])
        #expect(services.plans.isEmpty)
    }

    @Test func backAndProgressOnTheFolderExplainer() async {
        let services = MockOnboardingServices()
        services.awaitingAccess = [.chrome]
        let onboarding = OnboardingModel(services: services, step: .importData)
        let step = onboarding.importer
        step.detect()
        await Self.until { step.phase == .ready }
        #expect(!onboarding.canGoBack)
        #expect(onboarding.flowProgress == nil)

        step.askAccess(.chrome)
        #expect(onboarding.canGoBack)
        #expect(onboarding.flowProgress == 0.5)
        onboarding.goBack()
        #expect(step.phase == .ready)
        #expect(services.accessRequests.isEmpty)
        #expect(!onboarding.canGoBack)
    }

    @Test func backAndProgressOnTheKeychainExplainer() async {
        let services = MockOnboardingServices()
        services.passwordStore = true
        services.sources = [BrowserSource(browser: .chrome, appURL: nil, profiles: [Self.profile(.chrome, passwords: .available)])]
        let onboarding = OnboardingModel(services: services, step: .importData)
        let step = onboarding.importer
        step.detect()
        await Self.until { step.phase == .ready }

        onboarding.next()
        #expect(step.isConfirmingPasswords)
        #expect(onboarding.canGoBack)
        #expect(onboarding.flowProgress == 0.75)
        onboarding.goBack()
        #expect(step.phase == .ready)
        #expect(services.plans.isEmpty)
        #expect(services.authorizationReasons.isEmpty)
    }

    @Test func noBackWhileTouchIDIsUp() async {
        let services = MockOnboardingServices()
        services.passwordStore = true
        services.holdsAuthorization = true
        services.sources = [BrowserSource(browser: .chrome, appURL: nil, profiles: [Self.profile(.chrome, passwords: .available)])]
        let onboarding = OnboardingModel(services: services, step: .importData)
        let step = onboarding.importer
        step.detect()
        await Self.until { step.phase == .ready }
        onboarding.next()
        // Begin Importing is a second click, not the first one repeated (`justStarted`).
        await Self.until { !step.justStarted }
        onboarding.next()
        await Self.until { services.authorizationReasons.count == 1 }
        #expect(services.authorizationReasons.count == 1)
        #expect(!onboarding.canGoBack)
        services.answerAuthorizations()
    }

    @Test func skipImportingWhileTouchIDIsUpReadsNothing() async {
        let services = MockOnboardingServices()
        services.passwordStore = true
        services.holdsAuthorization = true
        services.sources = [BrowserSource(browser: .chrome, appURL: nil, profiles: [Self.profile(.chrome, passwords: .available)])]
        let onboarding = OnboardingModel(services: services, step: .importData)
        let step = onboarding.importer
        step.detect()
        await Self.until { step.phase == .ready }

        onboarding.next()
        await Self.until { !step.justStarted }
        onboarding.next()
        await Self.until { services.authorizationReasons.count == 1 }
        #expect(services.authorizationReasons.count == 1, "the Touch ID sheet is up")
        // Skip Importing (or Escape) while the Touch ID sheet is up, then Touch ID succeeds.
        onboarding.skipStep()
        services.answerAuthorizations()
        await Self.until({ !services.plans.isEmpty }, within: .milliseconds(300))
        #expect(services.plans.isEmpty)
        #expect(!step.isConfirmingPasswords)
    }

    @Test func cancellingAllowAccessAfterAnImportKeepsItsSummary() async {
        let services = MockOnboardingServices()
        services.awaitingAccess = [.firefox]
        services.sources = [BrowserSource(browser: .chrome, appURL: nil, profiles: [Self.profile(.chrome, passwords: .absent)])]
        let step = OnboardingModel(services: services, step: .importData).importer
        step.detect()
        await Self.until { step.phase == .ready }
        step.start()
        await Self.until { if case .finished = step.phase { true } else { false } }
        let finished = step.phase
        guard case .finished = finished else {
            Issue.record("the import did not finish: \(finished)")
            return
        }

        step.askAccess(.firefox)
        #expect(step.phase == .explainingAccess(.firefox))
        step.cancelAccess()
        #expect(step.phase == finished)
    }

    @Test func aRefusedKeychainKeyOffersTheCSVImport() async {
        let services = MockOnboardingServices()
        services.passwordStore = true
        services.passwordAuthorization = false
        services.sources = [BrowserSource(browser: .chrome, appURL: nil, profiles: [Self.profile(.chrome, passwords: .available)])]
        let step = OnboardingModel(services: services, step: .importData).importer
        step.detect()
        await Self.until { step.phase == .ready }
        #expect(!step.offersPasswordCSV)

        step.start()
        step.start()
        await Self.until { step.authorizationDenied }
        #expect(step.offersPasswordCSV)
        step.importPasswordsFromCSV()
        #expect(services.csvImports == [nil])
    }

    @Test func aBuildThatCannotReadPasswordsOffersTheCSVImport() async {
        let services = MockOnboardingServices()
        services.passwordStore = true
        // The readers are compiled out: the profile's passwords are export-only.
        services.sources = [BrowserSource(browser: .chrome, appURL: nil,
                                          profiles: [Self.profile(.chrome, passwords: .unsupported(.exportFromSource))])]
        let step = OnboardingModel(services: services, step: .importData).importer
        step.detect()
        await Self.until { step.phase == .ready }
        #expect(step.kindChoices.contains(.passwords) == false)
        #expect(step.offersPasswordCSV)
    }

    @Test func folderAccessPanelClearsIdentifierAndTargetsEachBrowsersFolder() {
        let panel = NSOpenPanel()
        let chromeFolder = URL(fileURLWithPath: "/tmp/Google/Chrome", isDirectory: true)
        let arcFolder = URL(fileURLWithPath: "/tmp/Arc/User Data", isDirectory: true)

        BrowserFolderAccess.configurePanel(panel, for: .chrome, folder: chromeFolder)
        #expect(panel.identifier == nil, "NSWindow.identifier persists NSOSPLastRootDirectory and overrides other browsers' directoryURL")
        #expect(panel.contentView?.accessibilityIdentifier() == "cmux.browserImport.folderAccess")
        #expect(panel.directoryURL?.standardizedFileURL.path == chromeFolder.standardizedFileURL.path)

        BrowserFolderAccess.configurePanel(panel, for: .arc, folder: arcFolder)
        #expect(panel.identifier == nil)
        #expect(panel.directoryURL?.standardizedFileURL.path == arcFolder.standardizedFileURL.path)
    }
}
