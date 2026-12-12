#if os(iOS) && DEBUG
import Foundation
import os

/// DEBUG only, `-cmux-mobile-terminal-e2e`: what the terminal composer got and what it sent, one log line per
/// event (subsystem `dev.cmux.mobile`, category `composer-e2e`), so a rig that types a line can tell where a
/// missing character went: `key` is a character the keyboard handed the field, `change` the field's text after
/// an edit, `send` the text the composer sent to the Mac. pair-e2e's typing count
/// (`scripts/ci/cmux_next_pair_e2e.py`, `terminal=typing`) reads them from the phone's log. Run
/// 20261211T194344Z-47990 had two lines reach the Mac short with nothing to say which hop lost them.
/// The text is the rig's own test lines; nothing is logged without the flag.
enum ComposerKeyTrace {
    static let isOn = ProcessInfo.processInfo.arguments.contains("-cmux-mobile-terminal-e2e")
    private static let log = Logger(subsystem: "dev.cmux.mobile", category: "composer-e2e")

    static func key(_ text: String) {
        guard isOn else { return }
        log.info("key \(text, privacy: .public)")
    }

    static func changed(_ text: String) {
        guard isOn else { return }
        log.info("change len=\(text.count, privacy: .public) \(text, privacy: .public)")
    }

    static func sent(_ text: String) {
        guard isOn else { return }
        log.info("send len=\(text.count, privacy: .public) \(text, privacy: .public)")
    }
}
#endif
