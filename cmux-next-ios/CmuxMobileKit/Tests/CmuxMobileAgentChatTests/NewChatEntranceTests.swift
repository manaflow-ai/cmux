#if os(iOS)
import Foundation
import Testing
@testable import CmuxMobileAgentChat

/// The new-chat entrance's poses: every look rests at identity (so the settled screen is the
/// screen as it was before the entrance), starts invisible, and the shipped look is `rise`.
@MainActor
@Suite struct NewChatEntranceTests {
    let parts: [NewChatEntrance.Part] = [.mark, .title, .detail]

    @Test func everyLookRestsAtIdentity() {
        for style in NewChatEntrance.Style.allCases {
            for part in parts {
                #expect(NewChatEntrance.pose(style, part, settled: true) == .rest)
            }
        }
    }

    @Test func everyLookStartsHiddenAndMoving() {
        for style in NewChatEntrance.Style.allCases {
            for part in parts {
                let start = NewChatEntrance.pose(style, part, settled: false)
                #expect(start.opacity == 0, "\(style) \(part) starts hidden")
                #expect(start != .rest, "\(style) \(part) moves")
            }
        }
    }

    /// The composer is not part of the entrance: it is drawn in place, as before (Aziz, 2026-12-03:
    /// no composer-bar motion from this replay).
    @Test func theComposerIsNotAnEntrancePart() {
        #expect(NewChatEntrance.Part(rawValue: 3) == nil)
    }

    @Test func riseShips() {
        UserDefaults.standard.removeObject(forKey: "cmux-mobile-entrance")
        #expect(NewChatEntrance.Style.current == .rise)
    }
}
#endif
