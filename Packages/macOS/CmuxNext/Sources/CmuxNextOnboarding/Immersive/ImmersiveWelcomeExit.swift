import CmuxNextDaemon
import CmuxNextDaemonService
import Foundation

/// What the welcome screen's shortcuts out of onboarding ask the app to do once it closed.
public enum ImmersiveExitIntent: String, Sendable, Equatable {
    /// Import from cmux Classic (the welcome's button, or the Import step's row checked): the launch's import, which
    /// runs once onboarding closed, takes this as its answer (`FirstRunSetup.onboardingClassicAnswer`), with no dialog.
    case importClassic
    /// The Import step's cmux Classic row unchecked: the launch's import brings nothing and asks nothing.
    case skipClassic
    /// Skip to Terminal: Terminal First (the New Tab template) and a terminal tab in the window.
    case terminal
}

/// The welcome screen's ways out of the walk (Import from cmux Classic, Skip to Terminal): kept while onboarding
/// closes as Skip does, then run once the window and the person's own settings are back.
@MainActor
final class ImmersiveWelcomeExit {
    private(set) var intent: ImmersiveExitIntent?

    /// Keeps Skip to Terminal for ``run(adapter:store:restoreTourSettings:)``; a cmux Classic answer goes to `setup` at
    /// once, so the launch's import (which runs as soon as onboarding closed) already has it.
    func request(_ intent: ImmersiveExitIntent, setup: FirstRunSetup?) {
        switch intent {
        case .terminal: self.intent = intent
        case .importClassic: setup?.onboardingClassicAnswer = .accepted
        case .skipClassic: setup?.onboardingClassicAnswer = .declined
        }
    }

    /// Puts back the settings the Tour cleared (`restoreTourSettings`; they include the New Tab template), then runs
    /// the kept choice once, so Terminal First is written after that put-back and nothing overwrites it.
    func run(adapter: any ImmersiveOnboardingAppAdapter, store: ImmersiveTourSettingsStore,
             restoreTourSettings: () async -> Void) async {
        await restoreTourSettings()
        guard let intent else { return }
        self.intent = nil
        switch intent {
        case .terminal:
            // A snapshot a launch task may still be writing back lands first (writes queue in order).
            await store.restorePending(into: adapter.settings)
            let choices = adapter.makeOnboardingModel().makeItYours
            choices.syncChoicesFromSource()
            choices.setWorkStyle(.terminal)
            if let pane = adapter.focusedOrFirstPaneID() { adapter.openTerminalTab(inPaneID: pane, typing: nil) }
        case .importClassic, .skipClassic:
            break // The launch's import runs with the answer `request` gave it.
        }
    }

    /// Whether classic cmux left workspaces or settings to bring over, read as Settings › Import's cmux Classic card
    /// reads it (metadata only, never Classic's files). Unavailable until the daemon is up; the page asks again.
    static func probe(daemon: DaemonService) async -> ImmersiveClassicImportAvailability {
        guard let connection = daemon.connection else { return .unavailable }
        let client = ClassicImportClient(connection: connection, bundleID: Bundle.main.bundleIdentifier ?? "com.cmuxterm.app.next")
        guard let reply = try? await client.probe(.manual), reply.available else { return .unavailable }
        return reply.alreadyImported ? .alreadyImported : .available
    }
}
