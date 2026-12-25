import CmuxHomeCore
import CmuxNextCloud
import CmuxNextHomeModel
import Foundation
import CmuxNextCompat

// HomeDirectory's `compose.directory.*` requests and answers: the decisions live in cmux-home-rules.

extension HomeDirectory {
    /// Runs `compose.NAME` on a JSON request whose values come from the owner's untyped replies; nil when it
    /// cannot (the linked library lacks it, stopping a debug build, as ``HomeComposeRules`` does).
    /// Nonisolated: the encode and decode run on the caller's thread, never as main-actor work.
    nonisolated static func composeRule(_ name: String, _ request: [String: Any]) -> Any? {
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

extension HomeDirectory {
    /// `directory::Failure`: what a call threw, as the step rule reads it.
    nonisolated static func failure(_ error: any Error) -> [String: Any] {
        switch error {
        case FeedServiceError.signedOut: ["kind": "signedOut"]
        case FeedServiceError.owner(let code, let message): ["kind": "owner", "code": code, "message": message]
        default: ["kind": "other"]
        }
    }

    /// A rename or primary change's answer: nil when done, else `directory::RenameFailure`.
    static func changeFailure(_ done: [String: Any]) -> HomeChiefRenameFailure? {
        if done["badReply"] != nil { return .noConnection }
        guard let failure = done["failure"] as? [String: Any] else { return nil }
        return switch failure["kind"] as? String {
        case "signedOut": .signedOut
        case "changedElsewhere": .changedElsewhere
        case "invalidName": .invalidName
        case "notFound": .notFound
        case "refused": .refused(failure["reason"] as? String ?? "")
        // No answer, or one that could not be read: the card's "try again in a moment".
        default: .noConnection
        }
    }

    /// `value` as a JSON request value (nil as JSON null).
    nonisolated static func json(_ value: String?) -> Any { value.map { $0 as Any } ?? NSNull() }

    /// A generated wire value as JSON (`JSONSerialization`'s objects).
    nonisolated static func encode(_ value: some Encodable) -> Any {
        (try? JSONCoders.encode(value)).flatMap { try? JSONSerialization.jsonObject(with: $0, options: [.fragmentsAllowed]) } ?? NSNull()
    }

    /// A rule's JSON answer as its generated wire type; nil when it is missing or does not read.
    nonisolated static func decode<T: Decodable>(_ value: Any?) -> T? {
        guard let value, JSONSerialization.isValidJSONObject(value),
              let data = try? JSONSerialization.data(withJSONObject: value) else { return nil }
        return try? JSONCoders.decode(T.self, from: data)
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
    /// `directory_flow::ChannelPerson`: `{"email"}` or `{"account"}`, with the label its result names.
    var flowEntry: [String: String] {
        switch self {
        case .email(let address): ["email": address, "label": label]
        case .account(let id): ["account": id, "label": label]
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
