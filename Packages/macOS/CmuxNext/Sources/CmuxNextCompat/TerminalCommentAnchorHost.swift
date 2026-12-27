/// Host contract for a terminal session (`TerminalSession`) that can scroll back to and
/// select a commented scrollback anchor without coupling `CmuxNextTerminalComments` to `CmuxNextTerminal`.
@MainActor
public protocol TerminalCommentAnchorHost: AnyObject {
    func revealCommentAnchor(_ rows: ClosedRange<Int>, quote: String) -> Bool
}
