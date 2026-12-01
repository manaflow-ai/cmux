import CmuxNextDaemon
import Foundation
import Testing
@testable import CmuxNextCloud

/// RFD 0241, Settings states: each `sync-github-login` answer's state, label and next step, kept per machine.
@MainActor struct GitHubLoginStatesTests {
    @Test func aSyncAnswerCarriesItsStateLabelAndNextStep() {
        let entry = GitHubLoginStates.Entry(answer: ["ok": true, "carry": "forgotten", "state": "shared_machine",
                                                     "label": "Team machine", "next_step": "Team machines use the GitHub App"])
        #expect(entry == .init(state: "shared_machine", label: "Team machine", nextStep: "Team machines use the GitHub App"))
    }

    @Test func theUnflaggedOpOrAnOlderCmuxRecordsNothing() {
        #expect(GitHubLoginStates.Entry(answer: ["ok": true, "login": "octo"]) == nil)
        #expect(GitHubLoginStates.Entry(answer: ["ok": false, "error_code": "transport"]) == nil)
    }

    @Test func noLabelReadsAsTheStateAndAnEmptyNextStepAsNone() {
        let entry = GitHubLoginStates.Entry(answer: ["ok": true, "state": "synced", "next_step": ""])
        #expect(entry == .init(state: "synced", label: "synced", nextStep: nil))
    }

    @Test func theLatestAnswerPerMachineWins() {
        let states = GitHubLoginStates()
        states.record("vm_a", .init(state: "syncing", label: "Syncing", nextStep: nil))
        states.record("vm_a", .init(state: "synced", label: "Synced", nextStep: nil))
        states.record("vm_b", .init(state: "no_gh_login", label: "No gh login on this Mac", nextStep: "Run gh auth login on this Mac"))
        #expect(states.byMachine["vm_a"]?.state == "synced")
        #expect(states.byMachine.count == 2)
    }

    @Test func aMachineRowCarriesItsGitHubLoginState() {
        let states = GitHubLoginStates()
        let row: JSONValue = .object(["id": .string("vm_a"), "title": .string("Box")])
        #expect(states.row(row, id: "vm_a") == row)
        states.record("vm_a", .init(state: "no_gh_login", label: "No gh login on this Mac", nextStep: "Run gh auth login on this Mac"))
        guard case .object(let members) = states.row(row, id: "vm_a") else { Issue.record("not an object"); return }
        #expect(members["github_login"] == .object(["state": .string("no_gh_login"), "label": .string("No gh login on this Mac"),
                                                     "next_step": .string("Run gh auth login on this Mac")]))
    }
}
