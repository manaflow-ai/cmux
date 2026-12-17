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
    }
}
