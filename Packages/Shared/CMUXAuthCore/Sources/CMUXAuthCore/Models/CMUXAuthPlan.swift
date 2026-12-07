import Foundation

/// A user or team's cmux subscription plan, normalized from Stack Auth
/// `clientReadOnlyMetadata` (`cmuxNextPlan`, `cmuxPlan`) or `cloud.plan.get`.
///
/// Accounts with no paid subscription resolve to ``Tier/free`` ("Free").
public struct CMUXAuthPlan: Codable, Equatable, Hashable, Sendable {
    /// Broad plan tier for badges, hierarchy styling, and ordering.
    public enum Tier: String, Codable, Equatable, Hashable, Sendable, CaseIterable {
        case free
        case plus
        case pro
        case max
        case team
    }

    /// Stack Auth `clientReadOnlyMetadata` key for cmux NEXT subscriptions.
    public static let nextPlanMetadataKey = "cmuxNextPlan"
    /// Stack Auth `clientReadOnlyMetadata` key for classic cmux subscriptions.
    public static let classicPlanMetadataKey = "cmuxPlan"
    /// The canonical Free plan when no subscription is active.
    public static let free = CMUXAuthPlan(id: "free", tier: .free, badge: "Free", name: "Free")

    /// Canonical plan id (`free`, `next_plus`, `next_pro`, `next_max`, `next_team`, `go`, `pro`, `max`, `team`, `founders`).
    public let id: String
    /// Broad tier (`free`, `plus`, `pro`, `max`, `team`).
    public let tier: Tier
    /// Compact badge label (`Free`, `Plus`, `Pro`, `Max`, `Team`).
    public let badge: String
    /// Full product name (`Free`, `cmux NEXT Plus`, `cmux NEXT Pro`, `cmux NEXT Max`, ...).
    public let name: String

    /// Whether this plan is a paid subscription.
    public var isPaid: Bool { tier != .free }

    public init(id: String, tier: Tier, badge: String, name: String) {
        self.id = id
        self.tier = tier
        self.badge = badge
        self.name = name
    }

    /// Normalizes raw plan ids, stripping a leading `cmux_` on NEXT ids (`cmux_next_plus` -> `next_plus`).
    public static func normalizeID(_ raw: String?) -> String? {
        guard let raw else { return nil }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !trimmed.isEmpty, trimmed.count <= 64 else { return nil }
        if trimmed.hasPrefix("cmux_next_") {
            return String(trimmed.dropFirst("cmux_".count))
        }
        return trimmed
    }

    /// Rank for comparing paid plans across classic and NEXT tiers (0 for free or non-paid ids).
    public static func rank(_ raw: String?) -> Int {
        switch normalizeID(raw) {
        case "go", "plus", "next_plus":
            return 1
        case "pro", "founders", "team", "company", "next_pro", "next_team":
            return 2
        case "max", "company_max", "next_max":
            return 3
        default:
            return 0
        }
    }

    /// Resolves any raw plan id (or `nil`) into its display badge, tier, and product name.
    /// Absent, empty, `"free"`, `"none"`, and entry passes resolve to ``free`` ("Free").
    public static func resolve(_ raw: String?) -> CMUXAuthPlan {
        guard let id = normalizeID(raw) else { return .free }
        switch id {
        case "free", "none", "next_free", "next_intro", "next_taste":
            return .free
        case "next_plus":
            return CMUXAuthPlan(id: "next_plus", tier: .plus, badge: "Plus", name: "cmux NEXT Plus")
        case "next_pro":
            return CMUXAuthPlan(id: "next_pro", tier: .pro, badge: "Pro", name: "cmux NEXT Pro")
        case "next_max":
            return CMUXAuthPlan(id: "next_max", tier: .max, badge: "Max", name: "cmux NEXT Max")
        case "next_team":
            return CMUXAuthPlan(id: "next_team", tier: .team, badge: "Team", name: "cmux NEXT Team")
        case "go", "plus":
            return CMUXAuthPlan(id: id, tier: .plus, badge: "Plus", name: "cmux Plus")
        case "pro":
            return CMUXAuthPlan(id: "pro", tier: .pro, badge: "Pro", name: "cmux Pro")
        case "max", "company_max":
            return CMUXAuthPlan(id: id, tier: .max, badge: "Max", name: "cmux Max")
        case "team", "company":
            return CMUXAuthPlan(id: id, tier: .team, badge: "Team", name: "cmux Team")
        case "founders":
            return CMUXAuthPlan(id: "founders", tier: .pro, badge: "Pro", name: "cmux Founders")
        default:
            let title = id.prefix(1).uppercased() + id.dropFirst()
            return CMUXAuthPlan(id: id, tier: .pro, badge: title, name: title)
        }
    }

    /// Extracts the paid plan id from a Stack Auth `clientReadOnlyMetadata` dictionary,
    /// reading both `cmuxNextPlan` and `cmuxPlan` and choosing the higher tier
    /// (preferring `cmuxNextPlan` on equal rank). Entry passes (`next_intro`, `next_taste`)
    /// are ignored because they are not paid subscriptions.
    public static func plan(fromClientReadOnlyMetadata metadata: [String: Any]?) -> String? {
        guard let metadata else { return nil }
        let rawNext = normalizeID(metadata[nextPlanMetadataKey] as? String)
        let nextPlan: String? = switch rawNext {
        case nil, "next_intro", "next_taste":
            nil
        default:
            rawNext
        }
        let classicPlan = normalizeID(metadata[classicPlanMetadataKey] as? String)
        switch (nextPlan, classicPlan) {
        case let (next?, classic?):
            return rank(next) >= rank(classic) ? next : classic
        case let (next?, nil):
            return next
        case let (nil, classic?):
            return classic
        case (nil, nil):
            return nil
        }
    }

    /// Resolves the effective plan id for a signed-in account: the server's `cloud.plan.get`
    /// answer wins when loaded; before it arrives, the active team's or user's metadata plan
    /// is used; absent any paid plan, `"free"`.
    public static func effectivePlanID(cloudPlanID: String?, teamPlanID: String?, userPlanID: String?) -> String {
        if let cloud = normalizeID(cloudPlanID) {
            return cloud == "none" ? "free" : cloud
        }
        let team = normalizeID(teamPlanID)
        let user = normalizeID(userPlanID)
        switch (team, user) {
        case let (t?, u?):
            let chosen = rank(t) >= rank(u) ? t : u
            return chosen == "none" ? "free" : chosen
        case let (t?, nil):
            return t == "none" ? "free" : t
        case let (nil, u?):
            return u == "none" ? "free" : u
        case (nil, nil):
            return "free"
        }
    }
}
