import Foundation

extension ControlError {
    /// `method_not_found`. An unknown method most often comes from an older
    /// `cmux` (the classic app's CLI, or a cmux-next CLI from an older build)
    /// that a shell found first on `PATH`: with a bundled CLI the message
    /// says so and names it (also as `app_cli_path`), worded so that a typo
    /// sent by this app's own CLI is not called old. The code stays the same.
    static func methodNotFound(_ method: String, appCLIPath: String?) -> ControlError {
        guard let cli = appCLIPath, !cli.isEmpty else {
            return ControlError(code: "method_not_found",
                                message: ControlStrings.format("control.error.unknownMethod", "Unknown method %@", method),
                                data: ["method": .string(method)])
        }
        return ControlError(
            code: "method_not_found",
            message: ControlStrings.format("control.error.unknownMethodOlderCLI",
                                           "Unknown method %1$@: this cmux CLI is older than this app. Use %2$@",
                                           method, cli),
            data: ["method": .string(method), "app_cli_path": .string(cli)])
    }
}
