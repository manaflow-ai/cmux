import CMUXAuthCore
import Foundation
import Testing

@Suite("CMUXAuthPlan")
struct CMUXAuthPlanTests {
    @Test("Normalizes cmux_next_* prefixes and rejects empty or oversized ids")
    func normalizesPlanIDs() {
        #expect(CMUXAuthPlan.normalizeID("cmux_next_plus") == "next_plus")
        #expect(CMUXAuthPlan.normalizeID("  CMUX_NEXT_PRO  ") == "next_pro")
        #expect(CMUXAuthPlan.normalizeID("cmux_next_max") == "next_max")
        #expect(CMUXAuthPlan.normalizeID("cmux_next_team") == "next_team")
        #expect(CMUXAuthPlan.normalizeID("pro") == "pro")
        #expect(CMUXAuthPlan.normalizeID("") == nil)
        #expect(CMUXAuthPlan.normalizeID("   ") == nil)
        #expect(CMUXAuthPlan.normalizeID(nil) == nil)
        #expect(CMUXAuthPlan.normalizeID(String(repeating: "x", count: 65)) == nil)
    }

    @Test("Resolves Free, Plus, Pro, Max, and Team plans consistently")
    func resolvesAllTiers() {
        for raw in [nil, "", " ", "free", "none", "next_free", "cmux_next_free", "next_intro", "next_taste"] {
            let plan = CMUXAuthPlan.resolve(raw)
            #expect(plan == .free)
            #expect(plan.badge == "Free")
            #expect(plan.name == "Free")
            #expect(!plan.isPaid)
        }

        let plus = CMUXAuthPlan.resolve("cmux_next_plus")
        #expect(plus == CMUXAuthPlan(id: "next_plus", tier: .plus, badge: "Plus", name: "cmux NEXT Plus"))
        #expect(plus.isPaid)

        let pro = CMUXAuthPlan.resolve("next_pro")
        #expect(pro == CMUXAuthPlan(id: "next_pro", tier: .pro, badge: "Pro", name: "cmux NEXT Pro"))

        let max = CMUXAuthPlan.resolve("cmux_next_max")
        #expect(max == CMUXAuthPlan(id: "next_max", tier: .max, badge: "Max", name: "cmux NEXT Max"))

        let team = CMUXAuthPlan.resolve("next_team")
        #expect(team == CMUXAuthPlan(id: "next_team", tier: .team, badge: "Team", name: "cmux NEXT Team"))

        #expect(CMUXAuthPlan.resolve("go") == CMUXAuthPlan(id: "go", tier: .plus, badge: "Plus", name: "cmux Plus"))
        #expect(CMUXAuthPlan.resolve("pro") == CMUXAuthPlan(id: "pro", tier: .pro, badge: "Pro", name: "cmux Pro"))
        #expect(CMUXAuthPlan.resolve("max") == CMUXAuthPlan(id: "max", tier: .max, badge: "Max", name: "cmux Max"))
        #expect(CMUXAuthPlan.resolve("team") == CMUXAuthPlan(id: "team", tier: .team, badge: "Team", name: "cmux Team"))
        #expect(CMUXAuthPlan.resolve("founders") == CMUXAuthPlan(id: "founders", tier: .pro, badge: "Pro", name: "cmux Founders"))
    }

    @Test("Metadata reads cmuxNextPlan and cmuxPlan, prefers higher tier, and ignores entry passes")
    func parsesClientReadOnlyMetadata() {
        #expect(CMUXAuthPlan.plan(fromClientReadOnlyMetadata: ["cmuxNextPlan": "cmux_next_plus"]) == "next_plus")
        #expect(CMUXAuthPlan.plan(fromClientReadOnlyMetadata: ["cmuxPlan": "pro"]) == "pro")
        // Equal rank prefers cmuxNextPlan.
        #expect(CMUXAuthPlan.plan(fromClientReadOnlyMetadata: ["cmuxPlan": "pro", "cmuxNextPlan": "next_pro"]) == "next_pro")
        // Higher rank wins across classic and NEXT.
        #expect(CMUXAuthPlan.plan(fromClientReadOnlyMetadata: ["cmuxPlan": "max", "cmuxNextPlan": "next_plus"]) == "max")
        #expect(CMUXAuthPlan.plan(fromClientReadOnlyMetadata: ["cmuxPlan": "go", "cmuxNextPlan": "next_max"]) == "next_max")
        // Entry passes are not paid plans.
        #expect(CMUXAuthPlan.plan(fromClientReadOnlyMetadata: ["cmuxNextPlan": "next_intro"]) == nil)
        #expect(CMUXAuthPlan.plan(fromClientReadOnlyMetadata: ["cmuxNextPlan": "next_taste"]) == nil)
        #expect(CMUXAuthTeam.plan(fromClientReadOnlyMetadata: ["cmuxNextPlan": "next_pro"]) == "next_pro")
        #expect(CMUXAuthUser.plan(fromClientReadOnlyMetadata: ["cmuxNextPlan": "next_max"]) == "next_max")
    }

    @Test("Effective plan prefers cloud plan, falls back to team or user plan, else free")
    func resolvesEffectivePlanID() {
        #expect(CMUXAuthPlan.effectivePlanID(cloudPlanID: "cmux_next_plus", teamPlanID: "pro", userPlanID: "max") == "next_plus")
        #expect(CMUXAuthPlan.effectivePlanID(cloudPlanID: "none", teamPlanID: "pro", userPlanID: nil) == "free")
        #expect(CMUXAuthPlan.effectivePlanID(cloudPlanID: nil, teamPlanID: "next_pro", userPlanID: "go") == "next_pro")
        #expect(CMUXAuthPlan.effectivePlanID(cloudPlanID: nil, teamPlanID: nil, userPlanID: "next_max") == "next_max")
        #expect(CMUXAuthPlan.effectivePlanID(cloudPlanID: nil, teamPlanID: nil, userPlanID: nil) == "free")
    }

    @Test("CMUXAuthUser decoding remains backward compatible when plan is omitted")
    func decodesUserWithoutAndWithPlan() throws {
        let legacyJSON = Data(#"{"id":"u1","primaryEmail":"ada@example.com","displayName":"Ada"}"#.utf8)
        let legacy = try JSONDecoder().decode(CMUXAuthUser.self, from: legacyJSON)
        #expect(legacy.plan == nil)

        let planned = CMUXAuthUser(id: "u2", primaryEmail: "ada@example.com", displayName: "Ada", plan: "next_pro")
        let roundTripped = try JSONDecoder().decode(CMUXAuthUser.self, from: JSONEncoder().encode(planned))
        #expect(roundTripped.plan == "next_pro")
    }
}
