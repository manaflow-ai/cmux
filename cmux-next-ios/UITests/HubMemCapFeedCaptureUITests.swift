import XCTest

/// MEM-CAP (the link hub holds at most 1,024 chat summaries): the Feed of a Mac with 3,000 chats,
/// read through the real `LiveFeed` and `AcpmuxHub` path (`LiveFeedFixture`,
/// `CMUX_MOBILE_FEED_LIVE_FIXTURE_CHATS`). The same scenes on the base and on the change should
/// look the same: the newest chats' cards on top, and every chat that waits on an ask under
/// Needs You, most of them far past the newest rows the hub reads.
final class HubMemCapFeedCaptureUITests: UIStateCaptureCase {
    typealias C = UIStateCaptureCase

    private static let feed = ["-cmux-mobile-tab", "feed", "-devswitch.features.feed", "on"]
    private static let env = ["CMUX_MOBILE_FEED_LIVE_FIXTURE": "1", "CMUX_MOBILE_FEED_LIVE_FIXTURE_CHATS": "3000"]

    @MainActor
    func testFeedOfAMacWithThousandsOfChats() {
        let g = "hub-mem-cap"
        capture([
            Scene(group: g, id: "feed-3000-chats", args: Self.feed, env: Self.env, settle: 6),
            Scene(group: g, id: "feed-3000-chats-needs-you", args: Self.feed, env: Self.env, settle: 6) { app in
                C.tap(app.buttons.matching(NSPredicate(format: "label BEGINSWITH 'Needs you'")).firstMatch, "Needs you chip")
            },
            Scene(group: g, id: "feed-3000-chats-scrolled", args: Self.feed, env: Self.env, settle: 6) { app in
                C.scrollDown(app, times: 3)
            },
        ])
    }
}
