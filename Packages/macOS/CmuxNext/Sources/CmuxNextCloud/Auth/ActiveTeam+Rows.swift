import Foundation

/// The account's teams as every team list shows them (the account menu, Switch Active Team, the
/// menu bar), from Rust's rule (cmux-cloud-config `auth::team_rows`): whose each team is, its plan,
/// and the one active row.
extension ActiveTeam {
    /// One team of a list.
    public nonisolated struct Row: Decodable, Equatable, Sendable {
        public enum Kind: String, Decodable, Sendable {
            /// The person's own team.
            case personal
            /// A team shared with other people.
            case team
        }

        public var id: String
        public var title: String
        public var kind: Kind
        /// The team cmux works in now: at most one row is.
        public var active: Bool
        /// The plan id, lowercased, when the team has one.
        public var plan: String?

        public init(id: String, title: String, kind: Kind, active: Bool, plan: String? = nil) {
            (self.id, self.title, self.kind, self.active, self.plan) = (id, title, kind, active, plan)
        }
    }

    /// The teams this device may use, in the account's order, the active one checked.
    /// Rust answers once per change of the teams or the active one (`rowsMemo`); each read after that is a lookup.
    public var rows: [Row] {
        let input = RowsInput(teams: teams.map { .init(id: $0.id, name: $0.displayName, plan: $0.plan) }, active: id)
        if let memo = rowsMemo, memo.input == input { return memo.rows }
        let answer = Self.teamRows(input)
        rowsMemo = (input, answer)
        return answer
    }

    /// The active team's row, once membership has loaded.
    public var activeRow: Row? { rows.first(where: \.active) }

    /// The facts Rust's rule reads: its request, and the memo's key.
    nonisolated struct RowsInput: Encodable, Equatable, Sendable {
        struct Team: Encodable, Equatable, Sendable { var id: String, name: String, plan: String? }
        var teams: [Team]
        var active: String?
    }

    nonisolated static func teamRows(_ input: RowsInput) -> [Row] {
        struct Answer: Decodable { var rows: [Row] }
        // An FFI that does not answer still lists every team, by name, with the active one checked.
        return CloudStartCore().call("cloud_auth_team_rows", input, as: Answer.self)?.rows
            ?? input.teams.map { Row(id: $0.id, title: $0.name, kind: .team, active: $0.id == input.active) }
    }
}
