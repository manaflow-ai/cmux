public import CmuxNextSettings
public import Foundation

public extension PageDescriptor {
    /// The Review inbox page (webviews/src/pages/review; Leo, 2026-12-14: "man ok cmux ought to have a
    /// better way to surface and examine all these..."): the pull requests that need the person's
    /// decision, as cards, with Ship, Try, Comment and Not now. Its three ops are relayed to the local
    /// acpmux's `_acpmux/review/*`, which reads GitHub, decides the cards and runs every action.
    static let review = PageDescriptor(id: "cmux.review", resource: "review", namespaces: ["cmux.review."])
}

/// `cmux.review.inbox {repo?, base?, prs?, freshSecs?}`, `cmux.review.act {repo?, pr, action, head?,
/// text?}` and `cmux.review.media {url}`: one request each to this app's acpmux (`_acpmux/review/inbox`,
/// `act`, `media`), its answer back to the page as is. Every param is checked here first, so a page can
/// only name a repo, a base, pull request numbers, one of the four actions, a head, a comment and a
/// media URL; an act always says `via: "app"`. `send` delivers one request line and returns the reply
/// line (nil: no acpmux to ask) under the deadline it is given.
@MainActor
public final class ReviewPageProvider: PageProvider {
    public typealias Send = @Sendable (Data, Duration) async throws -> Data?

    /// The daemon's own bounds are longer (a 90 s route, a 180 s ship); these wait for them.
    static let inboxDeadline: Duration = .seconds(150)
    static let actDeadline: Duration = .seconds(210)
    static let mediaDeadline: Duration = .seconds(90)
    static let actions: Set<String> = ["ship", "try", "comment", "later"]
    /// Pull requests one inbox call may name.
    static let maxPRs = 200

    private let send: Send

    public init(send: @escaping Send) {
        self.send = send
    }

    public func call(_ op: String, params: JSONValue, context: PageCallContext) async throws -> JSONValue {
        let (method, request, deadline) = try Self.request(op, params)
        let line: JSONValue = ["jsonrpc": "2.0", "id": 1, "method": .string(method), "params": .object(request)]
        let reply: Data?
        do {
            reply = try await send(Data((line.compactText + "\n").utf8), deadline)
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            throw PageError(code: "cmux.review.unavailable", message: Self.unavailable, retryable: true)
        }
        guard let reply, let message = try? JSONValue.parse(reply) else {
            throw PageError(code: "cmux.review.unavailable", message: Self.unavailable, retryable: true)
        }
        if let failure = message["error"]?["message"]?.stringValue {
            throw PageError(code: "cmux.review.failed", message: failure, retryable: op == "cmux.review.inbox")
        }
        return message["result"] ?? .null
    }

    /// The acpmux method, its params and its deadline for `op`, or ``PageError/invalidParams(_:)``.
    static func request(_ op: String, _ params: JSONValue) throws -> (String, [String: JSONValue], Duration) {
        func text(_ key: String, max: Int, lines: Bool = false) throws -> String? {
            guard let value = params[key], !value.isNull else { return nil }
            guard let text = value.stringValue, text.utf8.count <= max, lines || !text.contains(where: \.isNewline) else {
                throw PageError.invalidParams("\(key) must be a string of at most \(max) bytes")
            }
            return text
        }
        func number(_ value: JSONValue?) -> Int? {
            guard let n = value?.intValue, n > 0 else { return nil }
            return n
        }
        var request: [String: JSONValue] = [:]
        if let repo = try text("repo", max: 201) { request["repo"] = .string(repo) }
        switch op {
        case "cmux.review.inbox":
            if let base = try text("base", max: 256) { request["base"] = .string(base) }
            if let value = params["prs"], !value.isNull {
                guard let list = value.arrayValue, list.count <= maxPRs else {
                    throw PageError.invalidParams("prs must be a list of at most \(maxPRs) pull request numbers")
                }
                let prs = try list.map { item -> JSONValue in
                    guard let n = number(item) else { throw PageError.invalidParams("prs must be pull request numbers") }
                    return .number(Double(n))
                }
                request["prs"] = .array(prs)
            }
            if let value = params["freshSecs"], !value.isNull {
                guard let secs = value.intValue, (0...3600).contains(secs) else {
                    throw PageError.invalidParams("freshSecs must be an integer from 0 to 3600")
                }
                request["freshSecs"] = .number(Double(secs))
            }
            return ("_acpmux/review/inbox", request, inboxDeadline)
        case "cmux.review.act":
            guard let pr = number(params["pr"]) else { throw PageError.invalidParams("pr must be a pull request number") }
            guard let action = params["action"]?.stringValue, actions.contains(action) else {
                throw PageError.invalidParams("action must be ship, try, comment or later")
            }
            request["pr"] = .number(Double(pr))
            request["action"] = .string(action)
            if let head = try text("head", max: 64) { request["head"] = .string(head) }
            if let comment = try text("text", max: 65_536, lines: true) { request["text"] = .string(comment) }
            request["via"] = "app"
            return ("_acpmux/review/act", request, actDeadline)
        case "cmux.review.media":
            guard let url = try text("url", max: 2048), url.hasPrefix("https://") else {
                throw PageError.invalidParams("url must be an https URL")
            }
            return ("_acpmux/review/media", ["url": .string(url)], mediaDeadline)
        default:
            throw PageError.unknownOp(op)
        }
    }

    /// The tab's title.
    public static var title: String { t("review.tab.title", "Review Inbox") }

    static var unavailable: String {
        t("review.unavailable", "The agent service is not running or did not answer, so the inbox cannot be read yet.")
    }

    private static func t(_ key: StaticString, _ value: String.LocalizationValue) -> String {
        String(localized: key, defaultValue: value, bundle: .localizedModule)
    }
}
