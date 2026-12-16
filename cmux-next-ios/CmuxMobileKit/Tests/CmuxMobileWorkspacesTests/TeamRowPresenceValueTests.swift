#if os(iOS)
import CmuxMobileDesign
import Testing

/// The Teams drawer row reads its Macs to VoiceOver from the Design catalog:
/// before, it was a literal in a package (never translated) and said
/// "0 of 1 Macs online" for a one-Mac team.
@Suite struct TeamRowPresenceValueTests {
    @Test func countsAgreeWithTheTotal() {
        #expect(SidebarTeamRow.presenceValue(online: 0, total: 1) == "0 of 1 Mac online")
        #expect(SidebarTeamRow.presenceValue(online: 1, total: 1) == "1 of 1 Mac online")
        #expect(SidebarTeamRow.presenceValue(online: 1, total: 2) == "1 of 2 Macs online")
        #expect(SidebarTeamRow.presenceValue(online: 6, total: 8) == "6 of 8 Macs online")
    }

    @Test func aTeamWithoutMacsSaysSo() {
        #expect(SidebarTeamRow.presenceValue(online: 0, total: 0) == "No Macs")
    }
}
#endif
