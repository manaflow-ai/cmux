import CmuxNextCompat
import Foundation

/// `ACPMUX_HOME` for an app launched in a different home. The app resolves its acpmux through Foundation's
/// `homeDirectoryForCurrentUser`, which honors `CFFIXED_USER_HOME`. The bundled daemon uses the account
/// database. With a fixed home, even matching `HOME` and Foundation paths need an explicit route so the
/// agent message pump reaches the app's acpmux. A Debug test root keeps its own routing.
/// Its own type, not a `DaemonLauncher` member: that type is past the god-type line budget.
enum DaemonAcpmuxHome {
    static func environment(build: BuildIdentity, processEnvironment: [String: String],
                            accountHome: URL = FileManager.default.homeDirectoryForCurrentUser) -> [String: String] {
        guard processEnvironment["CMUX_NEXT_ACPMUX_ROOT"]?.isEmpty ?? true,
              let home = processEnvironment["HOME"], !home.isEmpty else { return [:] }
        let canonical = { (url: URL) in url.standardizedFileURL.resolvingSymlinksInPath().path }
        let hasFixedHome = processEnvironment["CFFIXED_USER_HOME"]?.isEmpty == false
        guard hasFixedHome || canonical(URL(fileURLWithPath: home, isDirectory: true)) != canonical(accountHome) else { return [:] }
        return ["ACPMUX_HOME": build.acpmuxHome(userHome: accountHome).path]
    }
}
