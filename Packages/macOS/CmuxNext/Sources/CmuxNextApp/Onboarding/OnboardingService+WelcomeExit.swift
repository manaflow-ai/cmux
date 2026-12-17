import AppKit
import CmuxNextOnboarding

/// The immersive onboarding welcome screen's shortcuts out of the walk: Import from Classic and Use as Terminal.
/// The walk closes as Skip does; what the person picked runs here once the window and settings are theirs again.
extension OnboardingService {
    /// Whether classic cmux left workspaces or settings to bring over, as Settings › Import's cmux Classic card reads
    /// it (metadata only). Unavailable until the daemon is connected; the page asks again when its welcome settles.
    func probeClassicImport() async -> ImmersiveClassicImportAvailability {
        guard let reply = try? await AppOnboardingServices(owner: self).classicImportClient().probe(.manual), reply.available else {
            return .unavailable
        }
        return reply.alreadyImported ? .alreadyImported : .available
    }

    func requestAfterOnboarding(_ intent: ImmersiveExitIntent) {
        immersiveExitIntent = intent
    }

    /// Runs the welcome screen's pick once: Use as Terminal sets Terminal First and opens a terminal tab; Import from
    /// Classic runs `workspace.importClassic`'s flow (its preview, the import, its toast). Returns what it ran.
    @discardableResult
    func runImmersiveExitIntent() async -> ImmersiveExitIntent? {
        guard let intent = immersiveExitIntent else { return nil }
        immersiveExitIntent = nil
        switch intent {
        case .terminal:
            let old = firstRunChoices.currentChoices()
            var new = old
            new.workStyle = .terminal
            firstRunChoices.apply(new, from: old)
            if let pane = focusedOrFirstPaneID() { openTerminalTab(inPaneID: pane, typing: nil) }
        case .importClassic:
            let window = services.windows.active?.window ?? NSApp.mainWindow
            _ = try? await OnboardingHandlers.importClassic(services, in: window)
            // The person answered classic's import themselves: the launch does not ask it again.
            setup.classicSettled()
        }
        return intent
    }
}
