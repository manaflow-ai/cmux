public import Foundation

/// Refusal codes for the agent page's `chat.rows.*` host contract.
public nonisolated enum ChatRowsRefusal: String, Error, Sendable {
    /// No client at all (no wrapper, an ABI mismatch): the page runs v1 for the chat.
    case off = "chat.rows.off"
    /// The core refused the page or blob now: one page is out, or the first window has not come.
    case busy = "chat.rows.busy"
    /// The pane holds its maximum number of subs.
    case limit = "chat.rows.limit"
    /// A name of another shape, one the handle holds, or a sid this page did not open.
    case name = "chat.rows.name"
    /// The core refused the sub request itself: the code the page route gives any malformed params.
    case request = "cmux.protocol.invalid_params"
}

/// Host seam for the agent page's `chat.rows.*` operations, implemented by `AcpmuxChatRowsHost`.
public nonisolated protocol ChatRowsHosting: AnyObject, Sendable {
    func open(sid: String, request: Data) async -> Result<String, ChatRowsRefusal>
    func close(sid: String) async -> Result<Void, ChatRowsRefusal>
    func page(sid: String, request: Data) async -> Result<Void, ChatRowsRefusal>
    func blob(sid: String, id: String, request: Data) async -> Result<String, ChatRowsRefusal>
    func taken(batch number: Int)
    func setHidden(_ hidden: Bool)
    func pageGone()
}

/// Shared constants for the `chat.rows.*` page contract.
public nonisolated struct ChatRowsContract {
    public nonisolated init() {}
    /// Fixed script body used to deliver a JSON batch to `window.cmuxChatRows.receive`.
    public static let receiveBody = "window.cmuxChatRows.receive(JSON.parse(batch));"
}
