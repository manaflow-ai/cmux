import CmuxNextAgentPane
import CmuxNextCloud
import CmuxNextSettings
import Testing

/// RFD 0241, Settings states: a machine row carries its GitHub login state once the machine answered.
@MainActor struct GitHubLoginStatesRowTests {
    @Test func aMachineRowCarriesItsGitHubLoginState() {
        let states = GitHubLoginStates()
        let row: CmuxNextSettings.JSONValue = .object(["id": .string("vm_a"), "title": .string("Box")])
        #expect(states.row(row, id: "vm_a") == row)
        states.record("vm_a", .init(state: "no_gh_login", label: "No gh login on this Mac", nextStep: "Run gh auth login on this Mac"))
        guard case .object(let members) = states.row(row, id: "vm_a") else { Issue.record("not an object"); return }
        #expect(members["github_login"] == .object(["state": .string("no_gh_login"), "label": .string("No gh login on this Mac"),
                                                     "next_step": .string("Run gh auth login on this Mac")]))
    }
}
