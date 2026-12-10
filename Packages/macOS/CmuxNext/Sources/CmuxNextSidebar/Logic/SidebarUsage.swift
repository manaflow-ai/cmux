public import Foundation

/// The footer's plan usage readout data (Leo 2026-12-10: "the bottom left i wanted the usage as an option"): every
/// signed-in Claude and Codex account as acpmux's `_acpmux/accounts/usage` answers it. Labels, order, each account's
/// fullest window (`peak`) and the note for an account with nothing to show are decided in Rust
/// (`cmux-tui/crates/acpmux/src/server/accounts/summary.rs`); this only decodes them and picks what fits the line.
public struct SidebarUsage: Equatable, Sendable {
    public struct Window: Equatable, Sendable, Decodable {
        public var id: String
        public var label: String
        public var short: String
        public var usedPercent: Double
        public var resetsAt: Int?

        public init(id: String, label: String, short: String, usedPercent: Double, resetsAt: Int? = nil) {
            (self.id, self.label, self.short, self.usedPercent, self.resetsAt) = (id, label, short, usedPercent, resetsAt)
        }
    }

    public struct Account: Equatable, Sendable, Decodable {
        public var id: String
        public var family: String
        public var provider: String
        public var name: String?
        public var plan: String?
        public var state: String
        public var note: String?
        public var windows: [Window]
        public var peak: Window?

        public init(id: String, family: String, provider: String, name: String? = nil, plan: String? = nil,
                    state: String = "ok", note: String? = nil, windows: [Window], peak: Window? = nil) {
            (self.id, self.family, self.provider, self.name, self.plan) = (id, family, provider, name, plan)
            (self.state, self.note, self.windows) = (state, note, windows)
            self.peak = peak ?? windows.max { $0.usedPercent < $1.usedPercent }
        }
    }

    public var accounts: [Account]
    public var checkedAt: Date

    public init(accounts: [Account], checkedAt: Date = Date()) {
        (self.accounts, self.checkedAt) = (accounts, checkedAt)
    }

    /// What the footer line shows: per provider its first account with a window (acpmux lists each provider's
    /// default account first), in acpmux's order (Claude, then Codex).
    public var shown: [Account] {
        var seen = Set<String>()
        return accounts.filter { $0.peak != nil && seen.insert($0.family).inserted }
    }

    /// The reply of `_acpmux/accounts/usage`; nil when it is not one.
    public static func decode(_ data: Data) -> SidebarUsage? {
        struct Reply: Decodable { var checkedAt: Double?; var accounts: [Account] }
        guard let reply = try? JSONDecoder().decode(Reply.self, from: data) else { return nil }
        return SidebarUsage(accounts: reply.accounts,
                            checkedAt: reply.checkedAt.map { Date(timeIntervalSince1970: $0) } ?? Date())
    }

    /// How long until `resetsAt` (unix seconds), as "2h 14m", "3d 4h" or "12m"; nil once it has passed.
    public static func resetIn(_ resetsAt: Int?, now: Date = Date()) -> String? {
        guard let resetsAt else { return nil }
        let seconds = Int(TimeInterval(resetsAt) - now.timeIntervalSince1970)
        guard seconds > 0 else { return nil }
        let (days, hours, minutes) = (seconds / 86_400, seconds % 86_400 / 3600, seconds % 3600 / 60)
        if days > 0 { return "\(days)d \(hours)h" }
        if hours > 0 { return "\(hours)h \(minutes)m" }
        return "\(max(1, minutes))m"
    }

    /// At or past this the readout draws the window in the danger tint.
    public static let nearLimit: Double = 90
}
