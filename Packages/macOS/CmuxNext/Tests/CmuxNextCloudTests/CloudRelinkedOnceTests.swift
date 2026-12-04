@testable import CmuxNextCloud
import CmuxNextDaemon
import Foundation
import Testing

/// start-session's anchor wait under a machine daemon restart (`CloudWait.relinkedOnce`).
@MainActor @Suite(.timeLimit(.minutes(1)))
struct CloudRelinkedOnceTests {
    private struct NotConnected: Error {}

    /// The anchor wait's view of one link: its connection epoch, whether it holds, and what ran.
    @MainActor final class Anchor {
        var epoch = 1
        var held = true
        var tries = 0
        var relinks = 0
    }

    /// start-session's anchor wait under a daemon restart (`CloudWait.relinkedOnce`, prod 2026-11-07: a new VM's updater
    /// restarted its daemon and the start answered "didn't connect" 13 s in): a failure while the link dropped relinks and
    /// looks once more; a failure with the link up, or a relink that fails, throws as it is.
    @Test func anAnchorWaitThatLostItsLinkRelinksAndLooksOnceMore() async throws {
        let restarted = Anchor()
        let found = try await CloudWait.relinkedOnce(epoch: { restarted.epoch }, held: { restarted.held },
                                                     relink: { restarted.relinks += 1; restarted.held = true; return true }) {
            restarted.tries += 1
            if restarted.tries == 1 { restarted.epoch += 1; restarted.held = false; throw NotConnected() } // the daemon restarted under the wait
            return "workspace-1"
        }
        #expect(found == "workspace-1")
        #expect((restarted.tries, restarted.relinks) == (2, 1))

        let steady = Anchor()
        await #expect(throws: NotConnected.self) {
            try await CloudWait.relinkedOnce(epoch: { steady.epoch }, held: { steady.held }, relink: { steady.relinks += 1; return true }) {
                steady.tries += 1
                throw NotConnected()
            }
        }
        #expect((steady.tries, steady.relinks) == (1, 0), "a link that held is not dialed again")

        let lost = Anchor()
        lost.held = false
        await #expect(throws: NotConnected.self) {
            try await CloudWait.relinkedOnce(epoch: { lost.epoch }, held: { lost.held }, relink: { lost.relinks += 1; return false }) {
                lost.tries += 1
                throw NotConnected()
            }
        }
        #expect((lost.tries, lost.relinks) == (1, 1), "a relink that fails looks no more")
    }

    /// The keyed acpmux restart beside start-session's chat open ends the open's request (an EOF) before the store's
    /// epoch moves, with the link still held: the open threw, and the start was refused as cloud.machine.not_connected.
    /// With `dropped` (``CloudWait/linkDropped(_:)``, opt-in ``CloudWait/startRelinkOnDropKey``) it relinks and opens
    /// once more; without it, it throws as before. A failure that is no drop still throws at once.
    @Test func anOpenWhoseRequestTheRestartEndedRelinksWhenAskedTo() async throws {
        func race(dropped: @escaping (any Error) -> Bool) async -> (opened: Bool, tries: Int, relinks: Int) {
            let open = Anchor()
            let made = try? await CloudWait.relinkedOnce(epoch: { open.epoch }, held: { open.held }, dropped: dropped,
                                                         relink: { open.relinks += 1; return true }) {
                open.tries += 1
                if open.tries == 1 { throw DaemonError.connectionClosed(reason: "EOF") } // the store has not heard yet
                return "chat-1"
            }
            return (made == "chat-1", open.tries, open.relinks)
        }
        let before = await race(dropped: { _ in false })
        #expect((before.opened, before.tries, before.relinks) == (false, 1, 0), "default: the open's EOF refuses the start")
        let after = await race(dropped: CloudWait.linkDropped)
        #expect((after.opened, after.tries, after.relinks) == (true, 2, 1), "opt-in: relinks and opens once more")

        let steady = Anchor()
        await #expect(throws: NotConnected.self) {
            try await CloudWait.relinkedOnce(epoch: { steady.epoch }, held: { steady.held }, dropped: CloudWait.linkDropped,
                                             relink: { steady.relinks += 1; return true }) {
                steady.tries += 1
                throw NotConnected()
            }
        }
        #expect((steady.tries, steady.relinks) == (1, 0), "a failure that is no drop is not dialed again")
    }

    /// ``CloudWait/startOpenDropped(_:)``: off by default (no failure counts), on with ``CloudWait/startRelinkOnDropKey``.
    @Test func startSessionsDropRuleIsOffUntilItsKeyIsSet() throws {
        let suite = "cmux.test.startRelinkOnDrop.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let eof = DaemonError.connectionClosed(reason: "EOF")
        #expect(!CloudWait.startOpenDropped(defaults)(eof), "off by default")
        defaults.set(true, forKey: CloudWait.startRelinkOnDropKey)
        #expect(CloudWait.startOpenDropped(defaults)(eof))
        #expect(!CloudWait.startOpenDropped(defaults)(DaemonError.notConnected), "only a drop the Rust rule names")
    }
}
