public import AppKit
public import CmuxNextBrowserImport
public import Foundation
import CmuxNextSettings

/// The app's onboarding services with every hand-off routed through `OnboardingHandoffRouter`:
/// System Settings, the folder and file panels, the password authorization, and the sources'
/// Allow and Sign In. Everything else is forwarded unchanged (every requirement, defaults too).
@MainActor
final class OnboardingHandoffServices: OnboardingServices {
    let inner: any OnboardingServices
    let router: OnboardingHandoffRouter

    init(_ inner: any OnboardingServices, router: OnboardingHandoffRouter) {
        self.inner = inner
        self.router = router
    }

    func detectBrowsers() async -> [BrowserSource] { await inner.detectBrowsers() }
    var safariImportHelperURL: URL? { inner.safariImportHelperURL }
    func canReadSafari(at directory: URL) async -> Bool { await inner.canReadSafari(at: directory) }
    func runImport(_ plan: ImportPlan, progress: @escaping @MainActor (ImportProgress) -> Void) async throws -> ImportSummary {
        guard Self.needsPromptHandoff(plan) else {
            return try await inner.runImport(plan, progress: progress)
        }
        return try await router.during(.passwordAuthorization) {
            try await inner.runImport(plan, progress: progress)
        }
    }

    /// Chromium cookies and passwords read `<Browser> Safe Storage` from the login Keychain
    /// (triggering macOS SecurityAgent prompts), and Firefox passwords can prompt for the
    /// profile's primary password dialog.
    nonisolated static func needsPromptHandoff(_ plan: ImportPlan) -> Bool {
        plan.items.contains { item in
            if item.profile.browser.safeStorageService != nil {
                return item.kinds.contains(.cookies) || item.kinds.contains(.passwords)
            }
            return item.profile.browser.family == .firefox && item.kinds.contains(.passwords)
        }
    }
    func canImportPasswords() async -> Bool { await inner.canImportPasswords() }
    func authorizePasswordRead(reason: String) async -> Bool {
        await router.during(.passwordAuthorization) { await inner.authorizePasswordRead(reason: reason) }
    }
    func openExternal(_ url: URL) {
        router.begin(url == .systemSettingsFullDiskAccess ? .fullDiskAccess : .externalLink)
        inner.openExternal(url)
    }
    func importFromFiles(into profile: String?) {
        router.begin(.importFiles)
        inner.importFromFiles(into: profile)
    }
    func signInToCmux() {
        router.begin(.cmuxSignIn)
        inner.signInToCmux()
    }
    func openBilling(plan: String?) {
        router.begin(.checkout)
        inner.openBilling(plan: plan)
    }
    func browsersAwaitingAccess() async -> [ImportBrowser] { await inner.browsersAwaitingAccess() }
    func requestFolderAccess(for browser: ImportBrowser) async -> Bool {
        await router.during(.folderAccess) { await inner.requestFolderAccess(for: browser) }
    }
    func accessFolder(for browser: ImportBrowser) -> URL? { inner.accessFolder(for: browser) }
    func importPasswordsFromCSV(into profile: String?) {
        router.begin(.passwordCSV)
        inner.importPasswordsFromCSV(into: profile)
    }
    func importTargets() async -> [ImportTargetChoice] { await inner.importTargets() }
    func earlierImportTargets() async -> [String: String] { await inner.earlierImportTargets() }
    var computerUsePermissions: (any ComputerUsePermissionSource)? { router.wrap(inner.computerUsePermissions) }
    var agentSignIns: (any AgentSignInSource)? { router.wrap(inner.agentSignIns) }
    var firstRunChoices: (any FirstRunChoicesSource)? { inner.firstRunChoices }
    var introWalkSplit: (any IntroWalkSplitSource)? { inner.introWalkSplit }
}

/// The helper's grants, with Allow's System Settings pane and macOS alert routed through the router.
@MainActor
final class OnboardingHandoffComputerUseSource: ComputerUsePermissionSource {
    let inner: any ComputerUsePermissionSource
    let router: OnboardingHandoffRouter

    init(_ inner: any ComputerUsePermissionSource, router: OnboardingHandoffRouter) {
        self.inner = inner
        self.router = router
    }

    var helperAppURL: URL? { inner.helperAppURL }
    func permissions() -> AsyncStream<ComputerUsePermissions> { inner.permissions() }
    var personGestureNow: Bool { inner.personGestureNow }
    func openSettings(_ pane: ComputerUsePermissionPane) {
        router.begin(pane == .screenRecording ? .screenRecording : .accessibility)
        inner.openSettings(pane)
    }
    func enable() { inner.enable() }
    func restart() { inner.restart() }
    func recheck() { inner.recheck() }
    func recheckAfterGrant() { inner.recheckAfterGrant() }
}

/// The agent CLIs, with Sign In (a terminal tab in the cmux window, then the vendor's page in a
/// browser) routed through the router.
@MainActor
final class OnboardingHandoffAgentSignInSource: AgentSignInSource {
    let inner: any AgentSignInSource
    let router: OnboardingHandoffRouter

    init(_ inner: any AgentSignInSource, router: OnboardingHandoffRouter) {
        self.inner = inner
        self.router = router
    }

    func agentSignIns(recheck: Bool) async -> [OnboardingAgent] { await inner.agentSignIns(recheck: recheck) }
    func reloadAgents() async { await inner.reloadAgents() }
    func signInAgent(_ id: String) async -> Bool {
        router.begin(.agentSignIn)
        let opened = await inner.signInAgent(id)
        if !opened { router.presenter?.handoffCompleted(.agentSignIn) }
        return opened
    }
    func installAgent(_ id: String) async -> String? { await inner.installAgent(id) }
    func agentIcon(_ agent: OnboardingAgent, side: CGFloat) -> NSImage? { inner.agentIcon(agent, side: side) }
    var chiefUsesRoute: Bool { inner.chiefUsesRoute }
    /// The in-place sign-in (Settings > Accounts' forwarder): a start opens the provider's sign-in page
    /// in the cmux window (or, from an older daemon, its terminal tab), so the stage steps aside first;
    /// a start that opened nothing (a refusal, an error), a finished sign-in, or a cancel brings it back.
    var onboardingSignIn: OnboardingSignIn? {
        guard let signIn = inner.onboardingSignIn else { return nil }
        return OnboardingSignIn(state: signIn.state, refresh: signIn.refresh) { [router] action, params in
            if action == "signInStart" {
                router.begin(.agentSignIn)
                do {
                    let reply = try await signIn.run(action, params)
                    if reply?["signIn"] == nil, reply?["terminal"] == nil { router.presenter?.handoffCompleted(.agentSignIn) }
                    return reply
                } catch {
                    router.presenter?.handoffCompleted(.agentSignIn)
                    throw error
                }
            }
            let reply = try await signIn.run(action, params)
            if action == "signInCancel" || (action == "signInFinish" && reply?["finished"] != nil) {
                router.presenter?.handoffCompleted(.agentSignIn)
            }
            return reply
        }
    }
}

extension OnboardingHandoffRouter {
    func wrap(_ source: (any ComputerUsePermissionSource)?) -> (any ComputerUsePermissionSource)? {
        source.map { OnboardingHandoffComputerUseSource($0, router: self) }
    }

    func wrap(_ source: (any AgentSignInSource)?) -> (any AgentSignInSource)? {
        source.map { OnboardingHandoffAgentSignInSource($0, router: self) }
    }
}
