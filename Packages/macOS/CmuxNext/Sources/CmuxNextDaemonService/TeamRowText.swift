public import CmuxNextActions
public import CmuxNextAccount
import CmuxNextCompat

/// How a team row reads on every team list (the account menu, Switch Active Team, the menu bar):
/// a person icon for the person's own team and a people icon for a shared one, and a second line
/// that says whose it is and its plan when the team has one. Leo, 2026-11-09, of the team row:
/// "i guess is team? it's kinda hard to realize tho"; of Switch Active Team: "what is this?"
@MainActor public struct TeamRowText: Equatable, Sendable {
    public var symbol: String
    public var subtitle: String

    /// `email` is the signed-in account's, shown under the person's own team.
    public init(_ row: ActiveTeam.Row, email: String?) {
        symbol = row.kind == .personal ? "person" : "person.2"
        let who = row.kind == .personal ? (email.flatMap { $0.isEmpty ? nil : $0 } ?? CloudStrings.teamKindPersonal) : CloudStrings.teamKindTeam
        subtitle = row.plan.map { "\(who) · \(CloudStrings.teamPlan(Self.planName($0)))" } ?? who
    }

    /// A plan id as its product name ("pro" is "Pro"): the id the server wrote, capitalized; cmux NEXT's own plans by
    /// their names ("next_pro" is "NEXT Pro").
    static func planName(_ id: String) -> String {
        switch id {
        case "next_plus": "NEXT Plus"
        case "next_pro": "NEXT Pro"
        case "next_max": "NEXT Max"
        default: id.prefix(1).uppercased() + id.dropFirst()
        }
    }

    /// The account's teams as the values of Switch Active Team's `team` argument.
    public static func suggestions(_ auth: CloudAuth) -> [ActionEnumCase] {
        auth.activeTeam.rows.map { row in
            let text = TeamRowText(row, email: auth.user?.primaryEmail)
            return ActionEnumCase(value: row.id, title: row.title, subtitle: text.subtitle, symbol: text.symbol)
        }
    }

    /// The active team's icon (the menu bar's team row); a shared team's before membership loads.
    public static func symbol(_ auth: CloudAuth) -> String {
        auth.activeTeam.activeRow.map { TeamRowText($0, email: nil).symbol } ?? "person.2"
    }
}
