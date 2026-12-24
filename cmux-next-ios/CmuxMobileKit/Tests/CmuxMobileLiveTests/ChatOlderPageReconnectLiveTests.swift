import CmuxMobileAgentChat
import CmuxMobileTransport
import Foundation
import Testing
@testable import CmuxMobileLive

/// An older page asked for as the link drops, through the real hub and chat source against a fake
/// acpmux on a relay-shaped link (300 ms round trip). The reconnect variant of the UI test
/// (`ChatLongTurnOlderPageUITests`) took 8.16 s with the link down 5 s of it; this times the part
/// after the link is back, the part the phone owns (Aziz, 2026-12-19: "user waits 1-3s at most to
/// see new page above").
///
/// A read whose channel closed waits, bounded by the hub's ready grace, for the next channel and is
/// asked again on it. A link that stays down past the grace failed the read: the reader's spinner
/// ended with nothing, and nothing asked again once the link was back, so the page above stayed
/// missing until the person scrolled again. The read now waits for the link like a page that is not
/// on this phone (`earlierWaitsForLink`), and the catch-up that follows the link back reads it.
@MainActor
@Suite(.serialized, .timeLimit(.minutes(2))) struct ChatOlderPageReconnectLiveTests {
    typealias Older = ChatLongTurnOlderPageLiveTests
    typealias Middle = ChatLongTurnMiddleLiveTests
    typealias Ahead = ChatPagesAheadLiveTests

    /// The relay the UI test's stress Mac stands for: each read 300 ms away.
    static let relay = MockMacLink.Shape(roundTrip: .milliseconds(300), bytesPerSecond: 20_000_000 / 8)

    /// The source's events as they come, for a test to look at without holding the iterator.
    final class Seen {
        var events: [AgentSessionEvent] = []
        /// Older pages that brought turns (an empty one is a read that ended with nothing).
        var landed: [[String]] {
            events.compactMap { event in
                guard case .earlierPage(let page, _) = event else { return nil }
                let turns = ChatOpenSnapshotLiveTests.userMessages(page)
                return turns.isEmpty ? nil : turns
            }
        }
        var firstBatch: Bool { events.contains { if case .batch = $0 { true } else { false } } }
    }

    /// Opens the chat, asks for the page above its newest turn, drops the link once the read is at
    /// the Mac, and binds the same link again `downFor` later. Returns the ms from the rebind to the
    /// page above showing (nil: it never did within `wait` s).
    func pageAfterLinkBack(downFor: Duration, grace: Duration, wait: Double = 6) async throws -> Int? {
        let wire = Middle.Wire()
        let link = Middle.fake(wire, log: Older.log, stamp: nil, shape: Self.relay)
        let hub = AcpmuxHub()
        hub.readyGrace = grace
        await hub.bind(try await link.openChannel(service: "acpmux", args: [:]))
        let source = hub.source(sessionID: "s1", summary: Ahead.summary)
        defer { withExtendedLifetime((hub, source)) {} }
        let seen = Seen()
        let stream = source.events()
        let reader = Task { @MainActor in for await event in stream { seen.events.append(event) } }
        defer { reader.cancel() }
        await Middle.until(seconds: 10) { seen.firstBatch }
        #expect(seen.firstBatch)

        let asked = wire.otherReads
        source.loadEarlierHistory()
        // The older read reached the Mac; its answer is on the wire when the link drops.
        await Middle.until(seconds: 10) { wire.otherReads > asked }
        await hub.bind(nil)
        try await Task.sleep(for: downFor) // test: the time the link stays down, not a synchronization
        #expect(seen.landed.isEmpty, "nothing landed while the link was down")

        let back = ContinuousClock.now
        await hub.bind(try await link.openChannel(service: "acpmux", args: [:]))
        await Middle.until(seconds: wait) { !seen.landed.isEmpty }
        guard let turns = seen.landed.first else { return nil }
        #expect(turns.first == "t1", "the page above is the long turn under its prompt")
        return Middle.ms(ContinuousClock.now - back)
    }

    /// The UI test's reconnect: down 5 s, inside the hub's 10 s grace. The read is asked again on
    /// the next channel as it is ready, so the page lands within the 1-3 s a page may take.
    @Test func aPageAskedAsTheLinkDropsLandsSoonAfterItIsBack() async throws {
        let ms = try await pageAfterLinkBack(downFor: .seconds(2), grace: .seconds(10))
        Middle.timing("LONGTURN_TIMING reconnect within grace: page above \(ms ?? -1) ms after the link is back")
        let landed = try #require(ms, "the page above never landed after the link came back")
        #expect(!Middle.holdsTimes || landed < 3_000, "the page above came \(landed) ms after the link was back")
    }

    /// The bug: a link down longer than the grace failed the read, and nothing read it again when
    /// the link came back; the page above stayed missing until the person scrolled once more.
    @Test func aPageWhoseLinkStaysDownPastTheGraceLandsOnceItIsBack() async throws {
        let ms = try await pageAfterLinkBack(downFor: .seconds(2), grace: .milliseconds(500))
        Middle.timing("LONGTURN_TIMING reconnect past grace: page above \(ms ?? -1) ms after the link is back")
        let landed = try #require(ms, "the page above never landed after the link came back")
        #expect(!Middle.holdsTimes || landed < 3_000, "the page above came \(landed) ms after the link was back")
    }
}
