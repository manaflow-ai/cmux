import Testing
@testable import CmuxNextDaemon

/// A view that has attached but not reported its size yet (`viewport` nil) is not "Sized for" anyone:
/// after an app restart the re-attached terminal showed the hatch until its first grid report
/// (Leo, 2026-12-14: "often on restart to update, there's thsi diagonal black and white thing").
struct TerminalSizeNoticeBeforeFirstSizeTests {
    private static func state(mine: CellSize?) -> TerminalSizeState {
        TerminalSizeState(
            generation: 3, cols: 120, rows: 40, owners: ["other"], policy: TerminalSizePolicy(mode: "latest"),
            reason: "latest", participants: [
                TerminalSizeParticipant(id: "me", deviceKind: "mac", deviceName: "Studio", viewport: mine),
                TerminalSizeParticipant(id: "other", deviceKind: "iphone", deviceName: "Pocket",
                                        viewport: CellSize(cols: 120, rows: 40)),
            ])
    }

    @Test func aViewWithNoSizeYetIsNotToldSomeoneElseSizesIt() {
        #expect(Self.state(mine: nil).notice(for: "me") == nil)
    }

    @Test func onceItHasASizeThatDiffersItIsToldWhoSizesTheGrid() {
        let notice = Self.state(mine: CellSize(cols: 80, rows: 24)).notice(for: "me")
        #expect(notice?.ownerName == "Pocket")
        #expect(notice?.cols == 120 && notice?.rows == 40)
    }

    @Test func aViewWhoseSizeMatchesTheGridGetsNoNotice() {
        #expect(Self.state(mine: CellSize(cols: 120, rows: 40)).notice(for: "me") == nil)
    }
}
