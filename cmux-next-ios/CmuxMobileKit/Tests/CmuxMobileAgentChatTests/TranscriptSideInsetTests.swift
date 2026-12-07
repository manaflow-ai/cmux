#if os(iOS)
@testable import CmuxMobileAgentChat
import CoreGraphics
import Testing
import UIKit

/// iPhone Duo's vertical bar arrives as one side's safe-area inset (the closed display is 466 pt
/// wide with 84 pt on the trailing side; Split View puts it on the leading side). The chat's
/// column is laid out between the insets, each side its own; with none it is as before.
@MainActor
@Suite struct TranscriptSideInsetTests {
    @Test func theColumnKeepsBetweenTheSideInsets() {
        let layout = ChatTranscriptLayout()
        for (left, right) in [(CGFloat(0), CGFloat(84)), (84, 0)] {
            layout.sideInsets = UIEdgeInsets(top: 0, left: left, bottom: 0, right: right)
            layout.columnCap = nil
            #expect(layout.columnWidth(in: 466) == CGFloat(466 - 84))
            // Text and Width's cap still applies inside the band.
            layout.columnCap = 300
            #expect(layout.columnWidth(in: 466) == 340)
            layout.columnCap = 400
            #expect(layout.columnWidth(in: 466) == CGFloat(466 - 84))
        }
    }

    @Test func withoutSideInsetsTheColumnIsUnchanged() {
        let layout = ChatTranscriptLayout()
        #expect(layout.sideInsets == .zero)
        #expect(layout.columnWidth(in: 402) == 402)
        layout.columnCap = 300
        #expect(layout.columnWidth(in: 402) == 340)
        #expect(layout.columnWidth(in: 320) == 320)
    }
}
#endif
