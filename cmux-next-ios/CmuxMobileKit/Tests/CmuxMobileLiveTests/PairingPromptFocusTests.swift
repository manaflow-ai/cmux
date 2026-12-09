#if os(iOS)
import CmuxMobileModel
import Testing
@testable import CmuxMobileLive

/// The phone tells the person about a Mac's pairing ("Approve this iPhone on …") only for the Mac
/// they are using (2026-12-03: the banner came up for Aziz's other Mac while he worked on his
/// first one, after the focus fell to the first online Mac).
@Suite struct PairingPromptFocusTests {
    let studio = MacDevice(id: "studio", name: "Studio", isOnline: true)
    let laptop = MacDevice(id: "laptop", name: "MacBook Pro (2)", isOnline: true)

    @Test func aMacThePersonDidNotPickAsksNothing() {
        var team = Team(id: "t", name: "Me", macs: [studio, laptop])
        team.pickedMacID = "studio"
        #expect(LiveCoordinator.asksPerson(about: "studio", showing: nil, team: team))
        #expect(!LiveCoordinator.asksPerson(about: "laptop", showing: nil, team: team))
    }

    @Test func openingThatMacsScreensAsks() {
        var team = Team(id: "t", name: "Me", macs: [studio, laptop])
        team.pickedMacID = "studio"
        #expect(LiveCoordinator.asksPerson(about: "laptop", showing: ["laptop"], team: team))
        // A screen of every Mac (Workspaces, the Feed) is not opening one of them.
        #expect(!LiveCoordinator.asksPerson(about: "laptop", showing: ["studio", "laptop"], team: team))
    }

    @Test func anOnlyMacAsksWithNoPick() {
        #expect(LiveCoordinator.asksPerson(about: "studio", showing: nil, team: Team(id: "t", name: "Me", macs: [studio])))
        #expect(!LiveCoordinator.asksPerson(about: "laptop", showing: nil, team: Team(id: "t", name: "Me", macs: [studio, laptop])))
        #expect(!LiveCoordinator.asksPerson(about: "studio", showing: nil, team: nil))
    }
}
#endif
