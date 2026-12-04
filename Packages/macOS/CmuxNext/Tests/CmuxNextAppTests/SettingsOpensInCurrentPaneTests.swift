import CmuxNextSettingsWindow
import Testing

/// Opening Settings in workspace B while the window's Settings tab lives in workspace A took the person to A.
/// It opens in B now: A's tab closes and the window still keeps one Settings tab (nxdog77). A Settings tab
/// holding edits it would lose is shown in its workspace instead, as before.
struct SettingsOpensInCurrentPaneTests {
    private typealias Place = SettingsTabPlace
    private static let inA = Place(workspace: "ws-a", tab: "tab-settings-a", machine: "local")
    private static let appOnlyInC = Place(workspace: "ws-c", tab: "local-page-settings-c", machine: nil)

    @Test func settingsInAnotherWorkspaceClosesSoItOpensHere() {
        let move = SettingsTabMove.decide(shown: "ws-b", places: [Self.inA, Self.appOnlyInC]) { _ in false }
        #expect(move == .close([Self.inA, Self.appOnlyInC]), "Settings took the person to another workspace")
    }

    @Test func settingsInTheShownWorkspaceStays() {
        let here = Place(workspace: "ws-b", tab: "tab-settings-b", machine: "local")
        #expect(SettingsTabMove.decide(shown: "ws-b", places: [Self.inA, here]) { _ in false } == .none)
    }

    @Test func noSettingsTabOpensOneHere() {
        #expect(SettingsTabMove.decide(shown: "ws-b", places: []) { _ in false } == .none)
    }

    @Test func aTabListedTwiceClosesOnce() {
        #expect(SettingsTabMove.decide(shown: "ws-b", places: [Self.inA, Self.inA]) { _ in false } == .close([Self.inA]))
    }

    @Test func aSettingsTabWithEditsIsShownNotClosed() {
        let move = SettingsTabMove.decide(shown: "ws-b", places: [Self.appOnlyInC, Self.inA]) { $0 == Self.inA }
        #expect(move == .reveal(workspace: "ws-a"))
    }
}
