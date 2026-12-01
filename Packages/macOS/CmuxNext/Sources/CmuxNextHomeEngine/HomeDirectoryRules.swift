import CmuxHomeCore
import CmuxNextCloud
import CmuxNextHomeModel
import Foundation

// HomeDirectory's `compose.directory.*` requests and answers: the decisions live in cmux-home-rules.

extension HomeDirectory {
    /// `compose.directory.members`: the owner's members, me left out, sorted by name, each id once.
    static func members(from value: Any?, excluding me: String?) -> [HomeContact] {
        let list = rule("directory.members", ["value": value ?? NSNull(), "me": me.map { $0 as Any } ?? NSNull()]) as? [[String: Any]] ?? []
        return list.compactMap { member in
            guard let id = member["id"] as? String, let name = member["name"] as? String else { return nil }
            return HomeContact(id: ParticipantID(id), name: name, source: .team)
        }
    }

    /// Runs `compose.NAME` on a JSON request whose values come from the owner's untyped replies; nil when it
    /// cannot (the linked library lacks it, stopping a debug build, as ``HomeComposeRules`` does).
    /// Nonisolated: the encode and decode run on the caller's thread, never as main-actor work.
    nonisolated static func rule(_ name: String, _ request: [String: Any]) -> Any? {
        do {
            let data = try JSONSerialization.data(withJSONObject: request, options: [.fragmentsAllowed])
            let reply = try HomeRules.callJSON("compose.\(name)", String(decoding: data, as: UTF8.self))
            return try JSONSerialization.jsonObject(with: Data(reply.utf8), options: [.fragmentsAllowed])
        } catch {
            assertionFailure(String(describing: error))
            return nil
        }
    }
}

/// `compose.directory.*`'s failure request (`directory::Failure`) and its tagged answer.
nonisolated enum DirectoryFailure {
    struct Request: Encodable {
        struct Error: Encodable {
            var kind: String
            var code: String?
            var message: String?
        }

        var error: Error

        init(_ error: any Swift.Error) {
            self.error = switch error {
            case FeedServiceError.signedOut: Error(kind: "signedOut")
            case FeedServiceError.owner(let code, let message): Error(kind: "owner", code: code, message: message)
            default: Error(kind: "other")
            }
        }
    }

    struct Answer: Decodable {
        var kind: String
        var reason: String?
    }
}

/// `compose.directory.sessionScope`'s request and answer.
nonisolated struct DirectoryScopeRequest: Encodable {
    var key: String
    var previous: String
}

nonisolated struct DirectoryScopeAnswer: Decodable {
    var changed: Bool
}

extension HomeChannelPerson {
    /// `directory::Person`: `{"email"}` or `{"account"}`.
    var planEntry: [String: String] {
        switch self {
        case .email(let address): ["email": address]
        case .account(let id): ["account": id]
        }
    }
}

/// `compose.directory.chiefNamed`'s request.
nonisolated struct DirectoryChiefRequest: Encodable {
    struct Chief: Encodable {
        var id: String
        var name: String
    }

    var chiefs: [Chief]
    var text: String
}
