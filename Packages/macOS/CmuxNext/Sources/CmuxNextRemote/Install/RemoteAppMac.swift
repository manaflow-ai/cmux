public import Foundation

/// A Mac that runs the cmux app. Its daemons, their terminals and its agents belong to that app, and
/// updating it is a choice of the person there: nothing another Mac does over ssh may stop, restart
/// or replace a cmux-tui it has. The scripts ask on the machine itself (``function``), so the answer
/// holds at the moment they act.
public enum RemoteAppMac {
    /// The shell function `cmux_app_here`: true when a process of the app runs (the app, its cmux-tui
    /// or its acpmux; they stay when it is closed), or a daemon of an app's session. A Mac whose
    /// processes cannot be read counts as one; another system never does, whatever its sessions are
    /// called (`host_probe.rs`'s `APP_RUNS_CHECK` asks the same).
    static let function = """
        cmux_app_here() {
          [ "$(uname -s 2>/dev/null)" = Darwin ] || return 1
          if ! seen=$(ps -U "$(id -u)" -o comm= 2>/dev/null) || ! ran=$(ps -U "$(id -u)" -o args= 2>/dev/null) || [ -z "$seen" ]; then return 0; fi
          case "$seen
        " in *"/Contents/MacOS/cmux
        "*|*"/Contents/MacOS/cmux DEV"*|*".app/Contents/Resources/bin/cmux"*|*".app/Contents/Resources/bin/acpmux"*) return 0 ;; esac
          printf '%s\\n' "$ran" | grep -Eq -e '--headless .*--session cmux-app([ -]|$)'
        }

        """

    /// What ``unlessAppRuns(_:)``'s script prints when it did nothing.
    static let skipped = "cmux-restart-skipped"

    /// `script` for such a machine: on one that runs the app it does nothing and says ``skipped``.
    public static func unlessAppRuns(_ script: String) -> String {
        function + "if cmux_app_here; then echo \(skipped); exit 0; fi\n" + script
    }

    /// Whether `host` is one; nil when it did not answer.
    @concurrent public static func answers(_ host: SSHHost, environment: [String: String]) async -> Bool? {
        let script = function + "if cmux_app_here; then echo cmux-app-yes; else echo cmux-app-no; fi\n"
        guard let result = try? await SSHProcessRunner.run(SSHCommandLine().script(host), input: .data(Data(script.utf8)), environment: environment,
                                                           deadline: .seconds(20), label: "cmux app check \(host.destination)"), result.status == 0 else { return nil }
        if result.stdout.contains("cmux-app-yes") { return true }
        return result.stdout.contains("cmux-app-no") ? false : nil
    }
}
