public import CmuxNextCompat
import Foundation

extension TerminalResumeCommandRequest {
    /// What the request does to the stored command: `.unchanged` only reads it, `.set` stores the
    /// line, `.clear` removes it (absent, a string, an explicit null on the wire).
    public typealias Change = FieldUpdate<String>
}
