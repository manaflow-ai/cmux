import CmuxDesignSystem
import CmuxDomain
import CmuxSessionFeature
import CmuxSettingsFeature
import SwiftUI

/// The app's root view: the session gate.
///
/// Restoring shows the launch frame, signed out shows Welcome, signed in shows the tabs. The tabs
/// are rebuilt from scratch when the account changes, so nothing of one account can show under
/// another.
public struct AppRoot: View {
    let environment: any AppEnvironment
    /// The app target's screen of one workspace (its tabs with their content). Nil: the tabs
    /// screen whose tabs say what they are.
    let workspaceScreen: WorkspaceScreenBuilder?

    public init(environment: any AppEnvironment, workspaceScreen: WorkspaceScreenBuilder? = nil) {
        self.environment = environment
        self.workspaceScreen = workspaceScreen
    }

    public var body: some View {
        content
            .tint(Palette.accent.color)
            // The Light / Dark / System choice from Settings, held from the first frame.
            .settingsAppearance()
            .animation(Motion.smooth.animation, value: stage)
    }

    @ViewBuilder private var content: some View {
        switch environment.session.state {
        case .restoring:
            LaunchScreen()
        case .signedOut:
            WelcomeScreen(session: environment.session)
                .transition(.opacity)
        case let .signedIn(account):
            if let scope = environment.scope {
                MainTabs(
                    scope: scope, session: environment.session, build: environment.build,
                    isSampleData: environment.isSampleData, workspaceScreen: workspaceScreen
                )
                .id(account.id)
                .transition(.opacity)
            } else {
                LaunchScreen()
            }
        }
    }

    /// Which of the three roots is on screen, for the cross-fade between them.
    private var stage: Int {
        switch environment.session.state {
        case .restoring: 0
        case .signedOut: 1
        case .signedIn: environment.scope == nil ? 0 : 2
        }
    }
}
