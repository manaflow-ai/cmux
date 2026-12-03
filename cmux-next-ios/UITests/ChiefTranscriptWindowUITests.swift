import XCTest

/// The Chief transcript on PagedList's rules (MEM-CAP, the newest-rows pill): a Chief
/// conversation of 10,000 messages (`-cmux-mobile-chief-history`) with Chief posting while the
/// reader is far up (`-cmux-mobile-chief-arrivals`). Scrolling up through the history keeps the
/// messages held at or under the cap; arrivals below land out of view and count on the pill; the
/// pill's tap brings the newest arrival into view. Before, the window grew with every page read
/// (no cap away from the newest) and nothing counted the arrivals.
final class ChiefTranscriptWindowUITests: XCTestCase {
    /// `ConversationStore.windowTrimThreshold` (1,500) plus a page read during the last fling.
    static let cap = 1_500 + 200

    override func setUp() {
        continueAfterFailure = false
    }

    @MainActor
    func testScrollingFarUpStaysUnderTheCapAndCountsArrivals() throws {
        let app = XCUIApplication()
        app.launchEnvironment["CMUX_MOBILE_MOCK_AUTH"] = "1"
        app.launchArguments += ["-cmuxMobile.setupComplete", "YES", "-cmux-mobile-demo", "chief-open",
                                "-cmux-mobile-chief-history", "10000", "-cmux-mobile-chief-arrivals", "0.5"]
        app.launch()
        let transcript = app.collectionViews["conversation.transcript"]
        XCTAssertTrue(transcript.waitForExistence(timeout: 30), "Chief's transcript\n\(app.debugDescription)")
        attach(app, "0-open")

        // Up through the history: hard flings toward the top, each resting before the next.
        var most = 0
        var detached = false
        for fling in 0..<150 {
            transcript.swipeDown(velocity: .fast)
            let probe = Probe(transcript.value as? String)
            most = max(most, probe.held)
            detached = detached || probe.detached
            XCTAssertLessThanOrEqual(probe.held, Self.cap, "held \(probe.held) after fling \(fling)")
            if fling % 15 == 0 { attach(app, String(format: "1-up-%02d", fling)) }
            if detached { break }
        }
        XCTAssertTrue(detached, "the window left the newest messages on the device (most held \(most))")

        // Chief posts while the reader is far up: the arrivals count on the pill, out of view.
        let pill = app.buttons["pagedList.newest"]
        XCTAssertTrue(pill.waitForExistence(timeout: 10), "the newest-rows pill\n\(app.debugDescription)")
        let counted = expectation(for: NSPredicate { _, _ in Probe(transcript.value as? String).unseen >= 2 }, evaluatedWith: nil)
        wait(for: [counted], timeout: 15)
        XCTAssertFalse(app.cells.matching(NSPredicate(format: "identifier BEGINSWITH 'conversation.message.arrival_'")).firstMatch.exists,
                       "arrivals land out of view")
        attach(app, "2-pill-counted")

        pill.tap()
        let arrival = app.cells.matching(NSPredicate(format: "identifier BEGINSWITH 'conversation.message.arrival_'")).firstMatch
        XCTAssertTrue(arrival.waitForExistence(timeout: 10), "the pill brings the newest arrivals into view")
        let back = Probe(transcript.value as? String)
        XCTAssertFalse(back.detached)
        XCTAssertLessThanOrEqual(back.held, Self.cap)
        attach(app, "3-newest")
    }

    /// The transcript's DEBUG probe: `held=N detached=B unseen=N away=B`.
    struct Probe {
        var held = 0
        var detached = false
        var unseen = 0

        init(_ value: String?) {
            for part in (value ?? "").split(separator: " ") {
                let pair = part.split(separator: "=", maxSplits: 1).map(String.init)
                guard pair.count == 2 else { continue }
                switch pair[0] {
                case "held": held = Int(pair[1]) ?? 0
                case "detached": detached = pair[1] == "true"
                case "unseen": unseen = Int(pair[1]) ?? 0
                default: break
                }
            }
        }
    }

    @MainActor
    private func attach(_ app: XCUIApplication, _ name: String) {
        let shot = XCTAttachment(screenshot: app.screenshot())
        shot.name = name
        shot.lifetime = .keepAlways
        add(shot)
    }
}
