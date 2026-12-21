import CmuxNextBridge
import CmuxNextDaemon
import Foundation
import Testing

/// A pane flashed and rendered badly (reported on 2.0.0): every replay wiped the view's retry
/// history (#79277), so a link that went live and dropped again re-attached at once, forever, and a
/// busy pane that kept falling behind looped replay, live, overflow, replay with no cap. Each turn
/// rebuilt the surface from a fresh replay and showed a held frame.
struct TerminalAttachFlapTests {
    typealias Machine = TerminalAttachMachine<Int>

    /// The attempt the effects open, and the backoff step it waits first (0: at once).
    private func opened(_ effects: [Machine.Effect]) -> (attempt: Int, wait: Int)? {
        for effect in effects {
            switch effect {
            case .open(let attempt, _): return (attempt, 0)
            case .openAfterBackoff(let attempt, _, let failed): return (attempt, failed)
            default: continue
            }
        }
        return nil
    }

    /// A visible view live on link 1.
    private func liveView() throws -> Machine {
        var machine = Machine(initialSize: CellSize(cols: 80, rows: 24), visible: true)
        let first = try #require(opened(machine.reduce(.start)))
        _ = machine.reduce(.opened(1, attempt: first.attempt))
        _ = machine.reduce(.replayDelivered(1))
        #expect(machine.liveLink == 1)
        return machine
    }

    @Test func aLinkThatGoesLiveAndDropsAgainAndAgainBacksOff() throws {
        var machine = try liveView()
        var link = 1
        var waits: [Int] = []
        for _ in 1...10 {
            let next = try #require(opened(machine.reduce(.ended(link, .connectionLost("dropped")))))
            waits.append(next.wait)
            link += 1
            _ = machine.reduce(.opened(link, attempt: next.attempt))
            _ = machine.reduce(.replayDelivered(link))
            #expect(machine.liveLink == link)
        }
        // The first drop of a link that was fine re-attaches at once (#79277); repeated drops slow down.
        #expect(waits.first == 0)
        for (index, wait) in waits.enumerated().dropFirst() {
            #expect(wait >= index, "drop \(index + 1) re-attached after backoff step \(wait): \(waits)")
        }
    }

    @Test func aPaneThatKeepsFallingBehindStopsAtMaxAttempts() throws {
        var machine = try liveView()
        var link = 1
        var reattaches = 0
        while let next = opened(machine.reduce(.ended(link, .overflow))) {
            reattaches += 1
            try #require(reattaches <= Machine.maxAttempts, "a pane that keeps falling behind re-attaches forever")
            link += 1
            _ = machine.reduce(.opened(link, attempt: next.attempt))
            _ = machine.reduce(.replayDelivered(link))
        }
        #expect(reattaches == Machine.maxAttempts)
        #expect(machine.liveLink == nil)
        #expect(machine.status == .disconnected(.fellBehind, reconnecting: false))

        // Retry gives the pane its full budget again.
        let retry = try #require(opened(machine.reduce(.reconnect)))
        #expect(retry.wait == 0)
        link += 1
        _ = machine.reduce(.opened(link, attempt: retry.attempt))
        _ = machine.reduce(.replayDelivered(link))
        #expect(opened(machine.reduce(.ended(link, .overflow))) != nil)
    }

    /// Drops the live `link` `times` times, each re-attach going live again; returns the last link.
    private func flap(_ machine: inout Machine, from link: Int, times: Int) throws -> Int {
        var link = link
        for _ in 0..<times {
            let next = try #require(opened(machine.reduce(.ended(link, .connectionLost("dropped")))))
            link += 1
            _ = machine.reduce(.opened(link, attempt: next.attempt))
            _ = machine.reduce(.replayDelivered(link))
        }
        return link
    }

    @Test func aLinkThatProvedItHoldsReattachesAtOnceWhenItDrops() throws {
        var machine = try liveView()
        var link = try flap(&machine, from: 1, times: 5)
        // The link carried enough output past its replay: its drop does not inherit the flapping.
        _ = machine.reduce(.sustained(link))
        #expect(opened(machine.reduce(.ended(link, .connectionLost("later"))))?.wait == 0)

        // A stale link's proof counts for nothing.
        machine = try liveView()
        link = try flap(&machine, from: 1, times: 5)
        _ = machine.reduce(.sustained(link - 1))
        #expect((opened(machine.reduce(.ended(link, .connectionLost("later"))))?.wait ?? 0) > 0)
    }

    @Test func aPaneThatProvedItHoldsGetsItsOverflowBudgetBack() throws {
        var machine = try liveView()
        var link = 1
        for _ in 1...(Machine.maxAttempts - 1) {
            let next = try #require(opened(machine.reduce(.ended(link, .overflow))))
            link += 1
            _ = machine.reduce(.opened(link, attempt: next.attempt))
            _ = machine.reduce(.replayDelivered(link))
        }
        _ = machine.reduce(.sustained(link))
        // A full budget again: maxAttempts more overflows re-attach before the pane stops.
        for _ in 1...Machine.maxAttempts {
            let next = try #require(opened(machine.reduce(.ended(link, .overflow))))
            link += 1
            _ = machine.reduce(.opened(link, attempt: next.attempt))
            _ = machine.reduce(.replayDelivered(link))
        }
        #expect(opened(machine.reduce(.ended(link, .overflow))) == nil)
    }

    /// Input and focus on the live view come with every rebuild (the surface answers the replay's
    /// queries), so they prove nothing; focus on a view waiting out its backoff is the person's.
    @Test func onlyAnEventThatReattachesClearsTheDrops() throws {
        var machine = try liveView()
        var link = try flap(&machine, from: 1, times: 4)
        _ = machine.reduce(.input(Data("\u{1b}[?62c".utf8)))
        _ = machine.reduce(.focused)
        let waiting = try #require(opened(machine.reduce(.ended(link, .connectionLost("dropped")))))
        #expect(waiting.wait >= 4)

        // A key during the backoff re-attaches at once, but the next drop still backs off.
        let keyed = try #require(opened(machine.reduce(.input(Data("a".utf8)))))
        #expect(keyed.wait == 0)
        link += 1
        _ = machine.reduce(.opened(link, attempt: keyed.attempt))
        _ = machine.reduce(.replayDelivered(link))
        #expect((opened(machine.reduce(.ended(link, .connectionLost("dropped"))))?.wait ?? 0) > 0)

        // Focus during the backoff (a click) clears them: the next drop re-attaches at once.
        let clicked = try #require(opened(machine.reduce(.focused)))
        link += 1
        _ = machine.reduce(.opened(link, attempt: clicked.attempt))
        _ = machine.reduce(.replayDelivered(link))
        #expect(opened(machine.reduce(.ended(link, .connectionLost("dropped"))))?.wait == 0)
    }
}
