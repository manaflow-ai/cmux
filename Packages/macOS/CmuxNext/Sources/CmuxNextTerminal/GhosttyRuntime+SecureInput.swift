import Foundation
import GhosttyNextKit

/// `macos-auto-secure-input` and `macos-secure-input-indication`: what a terminal does at a
/// password prompt (``TerminalPasswordInputPolicy``). Both default to true, as in Ghostty and as
/// classic cmux did (secure input at `sudo`, the lock badge with `terminal.showPasswordInputIndicator`).
extension GhosttyRuntime {
    /// The two keys of the applied config; the defaults when none loaded.
    var passwordInputPolicy: TerminalPasswordInputPolicy {
        guard let config else { return TerminalPasswordInputPolicy() }
        return Self.passwordInputPolicy(config)
    }

    /// The policy of a config made of `text` (Ghostty config lines), for tests.
    nonisolated static func passwordInputPolicy(configText text: String) -> TerminalPasswordInputPolicy {
        guard let config = ghostty_config_new() else { return TerminalPasswordInputPolicy() }
        defer { ghostty_config_free(config) }
        text.withCString { ghostty_config_load_string(config, $0, UInt(text.utf8.count), "test") }
        ghostty_config_finalize(config)
        return passwordInputPolicy(config)
    }

    nonisolated static func passwordInputPolicy(_ config: ghostty_config_t) -> TerminalPasswordInputPolicy {
        func bool(_ key: String) -> Bool? {
            var value = false
            let found = withUnsafeMutablePointer(to: &value) { pointer in
                key.withCString { ghostty_config_get(config, pointer, $0, UInt(key.utf8.count)) }
            }
            return found ? value : nil
        }
        return TerminalPasswordInputPolicy(autoSecureInput: bool("macos-auto-secure-input") ?? true,
                                           indication: bool("macos-secure-input-indication") ?? true)
    }
}
