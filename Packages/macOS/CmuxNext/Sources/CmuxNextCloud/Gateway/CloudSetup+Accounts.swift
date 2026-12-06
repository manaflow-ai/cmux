import Foundation

/// The account the composer's card names for a Cloud start (cmux: with Cloud picked, the card named this Mac's
/// "CLI login", which serves no Cloud chat).
extension CloudSetup {
    /// The connection of this Mac's a Cloud start on a family runs on (``Snapshot/choice(family:model:account:)``),
    /// as the composer's account card names it: the same row Settings > Cloud models shows, never this Mac's own
    /// CLI login, which serves no Cloud chat.
    public struct Account: Sendable, Equatable {
        public var id: String
        public var label: String
        public var kind: String?

        public init(id: String, label: String, kind: String? = nil) {
            (self.id, self.label, self.kind) = (id, label, kind)
        }

        var fields: [String: Any] {
            var fields: [String: Any] = ["id": id, "label": label]
            if let kind { fields["kind"] = kind }
            return fields
        }
    }

    /// Per family a Cloud chat runs (``setupFamilies``), the connection its start would choose, named.
    nonisolated static func accounts(_ snapshot: Snapshot) -> [String: Account] {
        setupFamilies.reduce(into: [:]) { accounts, family in
            guard let id = snapshot.choice(family: family, model: nil, account: nil).connectionID,
                  let connection = snapshot.personal?.first(where: { $0.id == id }) else { return }
            accounts[family] = Account(id: id, label: connection.label ?? id, kind: connection.kind)
        }
    }

}

extension CloudSetup.Readiness {
    /// ``accounts`` as `cloud.setupState` sends them: a family the team's key, the gateway or a machine's own
    /// login serves, or none, has no entry.
    public var accountFields: [String: Any] { accounts.mapValues(\.fields) }
}
