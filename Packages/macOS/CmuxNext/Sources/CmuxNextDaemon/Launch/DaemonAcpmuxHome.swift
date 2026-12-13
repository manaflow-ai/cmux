import CmuxNextCompat
import Foundation

/// `ACPMUX_HOME` for the app's daemon when the app runs on a `HOME` other than the account's (a fleet step's
/// own HOME, a fresh-HOME launch check): the app keeps its acpmux under the account's home
/// (`AcpmuxEnvironment.resolve`, `homeDirectoryForCurrentUser`), while cmux-tui derives the home from `HOME`
/// (acp.rs `daemon_acpmux_home`). Without it the daemon's agent message pump asked a socket nobody serves and
/// every `cmux chat send --wait` stayed queued with no attempt (cloud move matrix run 48517462712). Nothing
/// when the two homes agree (the usual app: the daemon derives the same home) or a Debug test root is set.
/// Its own type, not a `DaemonLauncher` member: that type is past the god-type line budget.
enum DaemonAcpmuxHome {
    static func environment(build: BuildIdentity, processEnvironment: [String: String],
                            accountHome: URL = FileManager.default.homeDirectoryForCurrentUser) -> [String: String] {
        guard processEnvironment["CMUX_NEXT_ACPMUX_ROOT"]?.isEmpty ?? true,
              let home = processEnvironment["HOME"], !home.isEmpty else { return [:] }
        let canonical = { (url: URL) in url.standardizedFileURL.resolvingSymlinksInPath().path }
        guard canonical(URL(fileURLWithPath: home, isDirectory: true)) != canonical(accountHome) else { return [:] }
        return ["ACPMUX_HOME": build.acpmuxHome(userHome: accountHome).path]
    }
}
