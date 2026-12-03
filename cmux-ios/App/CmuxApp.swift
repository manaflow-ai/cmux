import AppShell
import CmuxCore
import SwiftUI

/// The cmux iPhone app. It is a thin host: it picks the dependencies and shows the root.
@main
struct CmuxApp: App {
    private let launch = LaunchOptions(arguments: ProcessInfo.processInfo.arguments)
    private let dependencies: Dependencies

    init() {
        dependencies = .sample(startsSignedIn: launch.startsSignedIn)
    }

    var body: some Scene {
        WindowGroup {
            RootView(dependencies: dependencies, version: BuildInfo.current.versionLine, initialTab: launch.tab)
        }
    }
}

/// What the launch arguments ask for: `-signedIn` skips Welcome, `-tab feed` opens a tab.
struct LaunchOptions {
    let startsSignedIn: Bool
    let tab: RootTab

    init(arguments: [String]) {
        startsSignedIn = arguments.contains("-signedIn")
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
