import CmuxAppShell
import CmuxDomain
import CmuxFixtures
import SwiftUI
#if canImport(CmuxLiveBridge)
import CmuxLiveBridge
#endif

/// The composition root: the only place that knows which implementation stands behind the app's
/// ports. Everything below it sees `AppEnvironment` and CmuxDomain.
@main
struct CmuxApp: App {
    @State private var environment: any AppEnvironment = Composition.makeEnvironment()

    var body: some Scene {
        WindowGroup {
            AppRoot(environment: environment)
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
