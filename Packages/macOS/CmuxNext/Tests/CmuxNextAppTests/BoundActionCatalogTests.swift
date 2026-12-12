import AppKit
@testable import CmuxNextActions
@testable import CmuxNextApp
@testable import CmuxNextOnboarding
import Testing

/// Every handler the app binds has its row in the catalog the app links (the pinned cmux-app-ffi
/// release). A miss leaves the action unbound (``ActionRegistry/uncataloguedBindings``), so a
/// palette entry, menu item or `cmux` verb silently does nothing; this test is where it fails.
/// Before, the miss was an `assert` at the bind, so a Debug build stopped at launch instead
/// (#40159 bound `cloud.team.*` before the re-pin carried them).
@MainActor
struct BoundActionCatalogTests {
    /// Ids a Swift handler binds that the Rust catalog has and the pinned app FFI release does not
    /// carry yet (Swift step B ahead of its re-pin, docs/ci/app-ffi-release.md). Delete each entry
    /// in the re-pin that carries it; an entry the catalog already has is not a miss and is
    /// ignored, so the re-pin bot's pull request stays green. Add to it only for that case, never
    /// for a typo.
    static let awaitingRepin: Set<ActionID> = [
        // #44169 (Screen Sharing viewer palette rows, step B) merged before its step A, #44164,
        // which adds these rows to the Rust catalog: until it lands and re-pins, they do nothing.
        "macScreen.viewOnly", "macScreen.fullControl", "macScreen.fullScreen", "macScreen.sendSwitchApp",
        "macScreen.sendSpotlight", "macScreen.reconnect", "macScreen.stopAllViewing",
        // appearance.mode (Light, Dark, Match System): rows in this same pull request; the re-pin carries them.
        "appearance.mode.system", "appearance.mode.light", "appearance.mode.dark",
        // Make cmux Yours in the palette landed with its Rust row (catalog/home.rs); the pinned app FFI gains it on re-pin.
        "home.makeItYours",
        // Edit Chief…, Set Chief Model…, Set Chief Effort… and Make Agent a Chief… (ChiefRegistryPaletteTests) land with their
        // Rust rows; the pinned app FFI gains them on re-pin.
        "home.editChief", "home.setChiefModel", "home.setChiefEffort", "home.adoptChief",
        // #46896 (the Priority view's Archived fold) adds this row to the Rust catalog
        // (cmux-action-catalog sidebar_priority.rs) and binds it in the same pull request: until the
        // re-pin carries it, Restore on an archived row does nothing.
        "sidebar.priority.restore",
        // Set My Picture…, Make This Agent a Chief and Show Last Line in Sidebar (step B) bind before
        // the re-pin carries their step A rows (#50757): until then they do nothing.
        "home.setMyAvatar", "agentPane.adoptAsChief", "terminal.pinTail",
        // Create Team… in the palette (the first-time user walkthrough, 2026-12-01) binds with its Rust row
        // (catalog/account.rs) in the same pull request; the re-pin carries it.
        "accounts.createTeam",
        // Connected Devices… (the dimensions chip and the tab's right-click, mac-terminal-size-chip) binds with its
        // Rust row (catalog/terminal.rs, step A); the re-pin carries it.
        "terminal.connectedDevices",
        // iPhone Use (feat-cmux-next-iphone-use-app) binds its phone rows before the re-pin carries their Rust rows (catalog/phone.rs, catalog/iphone_use.rs).
        "phone.doubleTap", "phone.longPress", "phone.drag", "phone.key", "phone.status", "phone.approve",
        "phone.stopAgents", "phone.approval.forget",
        // Allow Bluetooth (iu-setup-guide) binds before the re-pin carries its Rust row (catalog/iphone_use.rs).
        "phone.allowBluetooth",
    ]

    /// Known-held: the catalog dropped `toggleReactGrab` (React Grab is part of Annotate Page) and
    /// manaflow-ai/cmux#76910 drops its bind in BrowserHandlers.swift, but Leo holds #76910 (#77507). Until
    /// it lands this one bind is the only miss allowed here; `everyBoundActionIsInTheCatalog` fails once
    /// the bind is gone, so this set comes out with #76910.
    static let heldForPR76910: Set<ActionID> = ["toggleReactGrab"]

    @Test func everyBoundActionIsInTheCatalog() {
        _ = NSApplication.shared
        let services = AppServices(environment: AppEnvironment.current([:]))
        AppActions.bind(services)
        let uncatalogued = services.registry.uncataloguedBindings
        #expect(Self.heldForPR76910.allSatisfy { uncatalogued.contains($0) },
                "#76910 landed: delete heldForPR76910, its bind is gone")
        let missing = uncatalogued.filter { !Self.awaitingRepin.contains($0) && !Self.heldForPR76910.contains($0) }
        #expect(missing.isEmpty, """
            handlers bound to ids the catalog does not have (a typo, or an action the pinned app \
            FFI lacks: re-pin first, docs/ci/app-ffi-release.md): \(missing.map(\.rawValue))
            """)
    }

    /// Seed the new row until the app FFI pin includes it, then invoke the real handler.
    @Test func setupActionReopensTheEndedCardAndSelectsHomeAndChief() {
        _ = NSApplication.shared
        let defaults = UserDefaults.standard
        let keys = [FirstRunSetup.stateKey, OnboardingWindowPresenter.historyShownKey]
        let saved = keys.map { defaults.object(forKey: $0) }
        defer {
            for (key, value) in zip(keys, saved) {
                if let value { defaults.set(value, forKey: key) } else { defaults.removeObject(forKey: key) }
            }
        }
        let services = AppServices(environment: AppEnvironment.current([:]))
        let registry = services.registry
        registry.seed([ActionDescriptor(id: "home.showSetup", title: "Set Up cmux…", category: .window)])
        OnboardingHandlers.bind(into: registry, context: AppActionContext(services: services))
        var routes: [String] = []
        registry.bindEffect("home.show") { _ in routes.append("home"); return .done }
        registry.bindEffect("home.openChief") { _ in routes.append("chief"); return .done }
        services.onboarding.setup.end()
        #expect(!services.onboarding.setup.shows)

        #expect(registry.perform("home.showSetup", invocation: .init(origin: .user)))
        #expect(services.onboarding.setup.shows)
        #expect(routes == ["home", "chief"])
    }

    /// The palette's Make cmux Yours opens the tool window on its Make cmux Yours step at any time.
    @Test func makeCmuxYoursOpensTheWalkAgain() {
        _ = NSApplication.shared
        let services = AppServices(environment: AppEnvironment.current([:]))
        let registry = services.registry
        registry.seed([ActionDescriptor(id: "home.makeItYours", title: "Make cmux Yours", category: .window)])
        OnboardingHandlers.bind(into: registry, context: AppActionContext(services: services))
        #expect(registry.perform("home.makeItYours", invocation: .init(origin: .user)))
        #expect(services.onboarding.controller?.model.step == .makeItYours)
        services.onboarding.controller?.closeWithCloseButton()
    }

    /// The Team section's actions (#40159) are bound once the pin carries their rows
    /// (cmux-app-ffi-5a927eef): before it, every one was a silent miss.
    @Test func theCloudTeamActionsAreBound() {
        _ = NSApplication.shared
        let services = AppServices(environment: AppEnvironment.current([:]))
        AppActions.bind(services)
        let team: [ActionID] = [
            "cloud.team.sessions", "cloud.team.session", "cloud.team.copyLink", "cloud.team.follow",
            "cloud.team.unfollow", "cloud.team.reassign", "cloud.team.archive", "cloud.team.members",
            "cloud.group.members", "cloud.group.memberSet", "cloud.group.memberRemove",
        ]
        #expect(team.filter { services.registry.action(for: $0) == nil }.map(\.rawValue) == [])
        #expect(!services.registry.uncataloguedBindings.contains { $0.rawValue.hasPrefix("cloud.") })
    }
}
