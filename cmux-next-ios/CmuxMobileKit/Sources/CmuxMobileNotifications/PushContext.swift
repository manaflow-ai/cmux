import Foundation
import UserNotifications

/// What a push is about, in the Mac's words (PROTOCOL.md "Sealed push context"): the
/// action, the command, file, question or last message, the tool, the agent's reason, and
/// the tab's folder and branch. The Mac's host derives it (`cmux-mobile-host`
/// `NotifyContext`) and sends it only inside a sealed box, so a push that went through the
/// backend or APNs in clear never has one. The phone shows it as it came.
public struct PushContext: Codable, Sendable, Equatable {
    /// What the agent wants or did.
    public enum Action: String, Sendable {
        case command, edit, read, fetch, search, tool, plan, question, finished, error
    }

    public var action: String?
    public var detail: String?
    public var tool: String?
    public var reason: String?
    public var folder: String?
    public var branch: String?

    public init(action: String? = nil, detail: String? = nil, tool: String? = nil, reason: String? = nil,
                folder: String? = nil, branch: String? = nil) {
        self.action = action
        self.detail = detail
        self.tool = tool
        self.reason = reason
        self.folder = folder
        self.branch = branch
    }

    enum CodingKeys: String, CodingKey { case action, detail, tool, reason, folder, branch }

    /// A field of the wrong type or an empty one counts as missing; never the whole push.
    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        func text(_ key: CodingKeys) -> String? {
            guard let value = try? c.decodeIfPresent(String.self, forKey: key) else { return nil }
            let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty ? nil : trimmed
        }
        action = text(.action)
        detail = text(.detail)
        tool = text(.tool)
        reason = text(.reason)
        folder = text(.folder)
        branch = text(.branch)
    }

    /// The action as the phone knows it; nil for none or one a newer Mac added.
    public var known: Action? { action.flatMap(Action.init(rawValue:)) }

    /// Whether `detail` is code a person reads character by character (a command, a path,
    /// a link, a pattern): set in monospaced type and never reflowed.
    public var detailIsCode: Bool {
        switch known {
        case .command, .edit, .read, .fetch, .search, .tool: true
        case .plan, .question, .finished, .error, nil: false
        }
    }

    /// The short phrase for what happened, the banner's subtitle: "Wants to run a command".
    public func phrase(kind: PushKind) -> String? {
        switch known {
        case .command: return String(localized: "Wants to run a command")
        case .edit: return String(localized: "Wants to edit a file")
        case .read: return String(localized: "Wants to read a file")
        case .fetch: return String(localized: "Wants to open a link")
        case .search: return String(localized: "Wants to search")
        case .plan: return String(localized: "Has a plan for you to review")
        case .tool:
            guard let tool else { return String(localized: "Wants to use a tool") }
            return String(localized: "Wants to use \(tool)")
        case .question: return String(localized: "Has a question")
        case .finished: return String(localized: "Finished")
        case .error: return String(localized: "Stopped with an error")
        case nil: break
        }
        switch kind {
        case .permission: return String(localized: "Needs your permission")
        case .question: return String(localized: "Has a question")
        case .completed: return String(localized: "Finished")
        case .failed: return String(localized: "Stopped with an error")
        case .chief, .terminal: return nil
        }
    }

    /// The caption over the detail in the long look ("Command", "File").
    public var detailLabel: String {
        switch known {
        case .command: String(localized: "Command")
        case .edit, .read: String(localized: "File")
        case .fetch: String(localized: "Link")
        case .search: String(localized: "Search")
        case .tool: tool ?? String(localized: "Request")
        case .plan: String(localized: "Plan")
        case .question: String(localized: "Question")
        case .finished: String(localized: "Last message")
        case .error: String(localized: "Error")
        case nil: String(localized: "Request")
        }
    }
}

extension PushPayload {
    /// The context a push shows in the new layout: present, with an action, outside Chief
    /// (whose reply reads as a message) and a program's own alert (it never stands where an
    /// agent's banner would, review L6). Nil keeps the banner the Worker writes.
    public var shownContext: PushContext? {
        guard previews, kind != .chief, let context, context.action != nil else { return nil }
        return context
    }

    /// "Claude Code · api-server": who, and where.
    public var whoAndWhere: String {
        let agent = agent ?? String(localized: "Your agent")
        guard let place = placeName, !place.isEmpty else { return agent }
        return "\(agent) · \(place)"
    }

    /// The text that says it all, in the context's words: the command, the file, the
    /// question, the last message, the error.
    public var contextDetail: String? {
        guard let context = shownContext else { return nil }
        let last = tail.last.flatMap { $0.isEmpty ? nil : $0 }
        let candidates: [String?] = switch context.known {
        case .question: [context.detail, questions.first?.question, title]
        case .finished: [context.detail, last, body]
        case .error: [context.detail, body, last]
        default: [context.detail, title, body]
        }
        return candidates.lazy.compactMap { $0 }.first { !$0.isEmpty }
    }
}

/// How a push interrupts and where it ranks in a summary, by what it is: an ask waits on the
/// person (time sensitive, first); an error comes before a finished turn; Chief's reply and a
/// program's own alert come last. The service extension sets them on the banner it writes.
public struct PushPresentation: Equatable, Sendable {
    public var interruption: UNNotificationInterruptionLevel
    public var relevance: Double

    public init(payload p: PushPayload) {
        interruption = .active
        if p.kind.isAsk || p.context?.known == .question {
            interruption = .timeSensitive
            relevance = 1
        } else if p.kind == .failed || p.state == .failed || p.context?.known == .error {
            relevance = 0.8
        } else if p.kind == .completed {
            relevance = 0.6
        } else if p.kind == .chief {
            relevance = 0.5
        } else {
            relevance = 0.3
        }
    }

    /// Writes the banner for `payload` and its interruption and relevance into `content`.
    public static func apply(_ payload: PushPayload, to content: UNMutableNotificationContent) {
        let banner = PushBanner(payload: payload)
        content.title = banner.title
        content.subtitle = banner.subtitle ?? ""
        content.body = banner.body
        let presentation = PushPresentation(payload: payload)
        content.interruptionLevel = presentation.interruption
        content.relevanceScore = presentation.relevance
    }
}
