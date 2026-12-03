import AppShell
import CmuxAuth
import CmuxCore
import SwiftUI

/// The cmux iPhone app. It is a thin host: it picks the dependencies and shows the root.
@main
struct CmuxApp: App {
    private let launch = LaunchOptions(arguments: ProcessInfo.processInfo.arguments)
    private let dependencies: Dependencies

    init() {
        var dependencies = Dependencies.sample(startsSignedIn: launch.startsSignedIn)
        if !launch.usesSampleSession {
            // Sign-in is live; the lists stay on sample data until the link to a Mac lands.
            let name = Bundle.main.object(forInfoDictionaryKey: "CmuxAuthEnvironment") as? String
            dependencies.session = .live(environment: .named(name))
        }
        self.dependencies = dependencies
    }

    var body: some Scene {
        WindowGroup {
            RootView(dependencies: dependencies, version: BuildInfo.current.versionLine, initialTab: launch.tab)
        }
    }
}

/// What the launch arguments ask for, for screenshots and previews: `-sampleSession` replaces the
/// live sign-in with the sample one, `-signedIn` (which implies it) skips Welcome, `-tab feed` opens a tab.
struct LaunchOptions {
    let startsSignedIn: Bool
    let tab: RootTab
    var usesSampleSession: Bool { startsSignedIn || forcesSampleSession }
    private let forcesSampleSession: Bool

    init(arguments: [String]) {
        startsSignedIn = arguments.contains("-signedIn")
        forcesSampleSession = arguments.contains("-sampleSession")
        let name = arguments.firstIndex(of: "-tab").flatMap { arguments.indices.contains($0 + 1) ? arguments[$0 + 1] : nil }
        tab = name.flatMap(RootTab.init(rawValue:)) ?? .home
    }
}

/// What this build is, read from its Info.plist.
struct BuildInfo {
    let version: String
    let build: String
    let commit: String

    static let current = BuildInfo(bundle: .main)

    init(bundle: Bundle) {
        version = bundle.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? ""
        build = bundle.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? ""
        commit = bundle.object(forInfoDictionaryKey: "CmuxSourceCommit") as? String ?? ""
    }

    /// "cmux 2.0.0 (12) · abc1234".
    var versionLine: String {
        let base = "cmux \(version) (\(build))"
        return commit.isEmpty ? base : "\(base) · \(commit.prefix(7))"
    }
}
