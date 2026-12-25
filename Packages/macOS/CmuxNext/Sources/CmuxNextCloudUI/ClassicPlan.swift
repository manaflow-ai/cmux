import Foundation

/// The account's own plans, as cmux.com's `GET /api/billing/plan` says them. Classic sells and serves these machines, so
/// it is asked, not NEXT Cloud: Cloud v1 stays while NEXT Cloud is down, or refuses this build (production, a dev build).
nonisolated struct ClassicPlan: Decodable, Equatable, Sendable {
    /// The personal plan (`free`, `go`, `pro`, `max`, `founders`, …).
    var subscriptionPlanId: String?
    /// The billing team's plan (`free`, `team`).
    var teamPlanId: String?

    /// Plus (`go`), Pro, Max and Team (Austin 2026-12-24). Free, Founders and NEXT-only plans see no Cloud v1.
    var includesCloud: Bool {
        [subscriptionPlanId, teamPlanId].contains { ["go", "plus", "pro", "max", "team"].contains($0?.lowercased()) }
    }

    /// Reads a reply off the main thread.
    @concurrent static func read(_ reply: Data) async throws -> ClassicPlan {
        try JSONDecoder().decode(ClassicPlan.self, from: reply)
    }
}
