import CmuxAppShell
import CmuxDomain
import CmuxFixtures
import CmuxWorkspacesFeature
import SwiftUI
#if canImport(CmuxLiveBridge)
import CmuxLiveBridge
#endif
#if canImport(CmuxLiveTabContent)
import CmuxLiveTabContent
#endif

/// The composition root: the only place that knows which implementation stands behind the app's
/// ports. Everything below it sees `AppEnvironment` and CmuxDomain.
@main
struct CmuxApp: App {
    @State private var environment: any AppEnvironment
    /// The screen of one workspace, with what its tabs show. Made once: the terminals behind it
    /// live as long as the app.
    @State private var workspaceScreen: WorkspaceScreenBuilder?

    init() {
        let environment = Composition.makeEnvironment()
        _environment = State(initialValue: environment)
        _workspaceScreen = State(initialValue: Composition.makeWorkspaceScreen(for: environment))
    }

    var body: some Scene {
        WindowGroup {
            AppRoot(environment: environment, workspaceScreen: workspaceScreen)
        }
    }
}

@MainActor
enum Composition {
    /// `-cmux-fixture SCENARIO` runs the whole app on made-up data in that scenario (UI tests,
    /// screenshots, the offline demo). Without it the app is live.
    static func makeEnvironment() -> any AppEnvironment {
        let build = BuildInfo.current
        if let name = UserDefaults.standard.string(forKey: "cmux-fixture") {
            return FixtureEnvironment(scenario: FixtureScenario(rawValue: name) ?? .populated, build: build)
        }
        #if canImport(CmuxLiveBridge)
        return LiveAppEnvironment(build: build)
        #else
        return FixtureEnvironment(scenario: .signedOut, build: build)
        #endif
    }

    /// What the tabs of a workspace show: for the live app, each terminal tab is its terminal on
    /// its Mac; on made-up data, each is the scripted sample shell. A build without the terminal
    /// gets nil, and the shell's tabs say what they are.
    static func makeWorkspaceScreen(for environment: any AppEnvironment) -> WorkspaceScreenBuilder? {
        #if canImport(CmuxLiveTabContent)
        let content = (environment as? LiveAppEnvironment).map { LiveTabContent(environment: $0) } ?? .demo()
        return { workspace, tabs in
            AnyView(WorkspaceScreen(workspace: workspace, tabs: tabs, content: content))
        }
        #else
        return nil
        #endif
    }
}

extension BuildInfo {
    /// This build, read from the bundle: version, build number, the dev tag and the commit.
    static var current: BuildInfo {
        let info = Bundle.main.infoDictionary ?? [:]
        func text(_ key: String) -> String? {
            guard let value = info[key] as? String, !value.isEmpty else { return nil }
            return value
        }
        return BuildInfo(
            version: text("CFBundleShortVersionString") ?? "0",
            build: text("CFBundleVersion") ?? "0",
            tag: text("CmuxMobileDevTag").map { $0.hasPrefix(".") ? String($0.dropFirst()) : $0 },
            commit: text("CmuxMobileSourceCommit").map { String($0.prefix(10)) }
        )
    }
}
