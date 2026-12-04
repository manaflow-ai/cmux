#if os(iOS)
@testable import CmuxMobileAuth
import Testing

/// The phone's own team fetch lists the teams the auth coordinator lists: never a cmux VM personal
/// tenant (CMUX-380). With them in, the team count flipped between the two lists (4, 2, 4, 2).
@Suite struct AccountTeamsTests {
    @Test func vmPersonalTenantsAreNotTeams() {
        let teams = CmuxMobileAuthModel.accountTeams([
            (id: "team-a", name: "Acme", vmPersonalTenant: false),
            (id: "vm-1", name: "Personal VM", vmPersonalTenant: true),
            (id: "team-b", name: "Beta", vmPersonalTenant: false),
            (id: "vm-2", name: "Personal VM", vmPersonalTenant: true),
        ])
        #expect(teams.map(\.id) == ["team-a", "team-b"])
        #expect(teams.map(\.name) == ["Acme", "Beta"])
    }

    @Test func onlyTenantsMeansNoTeams() {
        #expect(CmuxMobileAuthModel.accountTeams([(id: "vm-1", name: "Personal VM", vmPersonalTenant: true)]).isEmpty)
        #expect(CmuxMobileAuthModel.accountTeams([]).isEmpty)
    }
}
#endif
