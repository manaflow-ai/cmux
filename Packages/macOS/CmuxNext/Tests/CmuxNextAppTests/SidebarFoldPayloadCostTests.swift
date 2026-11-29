import CmuxNextActions
import CmuxNextCompat
@testable import CmuxNextSidebar
import Foundation
import Testing

/// Hang 0d177a2cec (cosmic-gray, 3.7 s and 4.8 s on main): `SidebarLayout.make` runs `foldingDone` once per group and
/// list, and each call JSON-encoded every settled chat (`ListOptions.settled`, sorted) plus a workspace slot for every
/// model index, so a layout cost lists x settled chats. One list's fold request must not grow with the settled chats
/// of other lists, and must fold its own settled members as before.
@MainActor @Suite(.serialized) struct SidebarFoldPayloadCostTests {
    static func ws(_ i: Int) -> SidebarWorkspace { SidebarWorkspace(id: WorkspaceID("fp-\(i)"), title: "w\(i)") }

    /// Bytes one 4-member list's fold sends, with `others` settled chats elsewhere, and its drawn result.
    static func fold(others: Int) -> (sent: Int, drawn: [(index: Int, depth: Int)]) {
        let members = (0..<4).map(ws)
        var o = SidebarLayoutOptions()
        o.settled = Set((0..<others).map { WorkspaceID("other-\($0)") } + [members[1].id])
        let meter = BridgeByteMeter()
        let drawn = BridgeByteMeter.$current.withValueInTask(meter) {
            SidebarLayout.foldingDone((0..<4).map { ($0, 0) }, workspace: { members.indices.contains($0) ? members[$0] : nil },
                                      fold: SidebarDoneFoldID(section: .pinned, group: GroupID("g")), options: o)
        }
        return (meter.reading.ops["sidebar.sidebar_list_rules"]?.sent ?? 0, drawn)
    }

    @Test func foldRequestIsFlatInOtherListsSettledChats() {
        let small = Self.fold(others: 10), large = Self.fold(others: 5000)
        print("fold sent bytes: others=10 \(small.sent), others=5000 \(large.sent)")
        #expect(small.sent > 0)
        #expect(large.sent == small.sent, "a list's fold sent \(large.sent) bytes with 5000 settled chats elsewhere, \(small.sent) with 10")
    }

    @Test func ownSettledMemberStillFolds() {
        let drawn = Self.fold(others: 5000).drawn
        #expect(drawn.map(\.index) == [0, 2, 3, SidebarLayout.settledFoldIndex])
        #expect(drawn.last?.depth == 1)
    }
}
