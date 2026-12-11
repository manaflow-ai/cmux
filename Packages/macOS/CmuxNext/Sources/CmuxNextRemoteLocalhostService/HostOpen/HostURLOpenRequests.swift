import CmuxNextDaemon

/// `url-open-subscribe` (cmux-tui/spec/commands.md): this connection hears `url-open` for
/// exactly `terminal_ids` (at most 256), the terminals of a host daemon whose `BROWSER` asks.
struct URLOpenSubscribeRequest: DaemonRequest {
    typealias Response = JSONValue
    static let command = "url-open-subscribe"
    var terminalIDs: [String]

    enum CodingKeys: String, CodingKey { case terminalIDs = "terminal_ids" }
}

/// `url-open-claim`: takes one request before it is answered; `claimed` false when it expired.
struct URLOpenClaimRequest: DaemonRequest {
    typealias Response = JSONValue
    static let command = "url-open-claim"
    var requestID: String

    enum CodingKeys: String, CodingKey { case requestID = "request_id" }
}

/// `url-open-result`: whether the page opened. The host's opener prints the address when not.
struct URLOpenResultRequest: DaemonRequest {
    typealias Response = JSONValue
    static let command = "url-open-result"
    var requestID: String
    var opened: Bool

    enum CodingKeys: String, CodingKey {
        case requestID = "request_id"
        case opened
    }
}
