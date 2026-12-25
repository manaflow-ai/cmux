import CmuxNextDaemon
@testable import CmuxNextDaemonService
import Testing

/// A remote-terminal tab asked its machine for the terminal's public id once. A machine that had just
/// restarted had no id yet, and the tab said for good that the machine could not name the terminal.
@Suite struct RemoteTerminalAsksTests {
    private let ref = RemoteTerminalRef(sessionID: "a", terminalID: TerminalID(rawValue: "1"), sessionName: "studio")
    private let elsewhere = RemoteTerminalRef(sessionID: "b", terminalID: TerminalID(rawValue: "1"), sessionName: "cloud")

    @Test func aTerminalWithoutANameIsAskedForAgainOnceItsMachinesTerminalsChange() {
        let asks = Asks()
        #expect(asks.begin(ref))
        #expect(!asks.begin(ref), "one ask at a time")
        #expect(asks.finish(ref, named: false) == .unnamed(tell: true))
        #expect(!asks.begin(ref), "nothing changed, so the answer would be the same")
        #expect(asks.terminalsChanged(on: "b").isEmpty)
        #expect(!asks.begin(ref), "another machine's terminals changed")
        #expect(asks.terminalsChanged(on: "a") == [ref.terminalID])
        #expect(asks.begin(ref))
        #expect(asks.finish(ref, named: true) == .named)
        #expect(!asks.follows("a"))
    }

    /// The change and the answer travel separately, so the change can come first.
    @Test func aChangeDuringTheAskIsNotLost() {
        let asks = Asks()
        #expect(asks.begin(ref))
        #expect(asks.terminalsChanged(on: "a").isEmpty, "the ask still runs")
        #expect(asks.finish(ref, named: false) == .askAgain)
        #expect(asks.begin(ref))
    }

    @Test func thePersonIsToldOnce() {
        let asks = Asks()
        for first in [true, false, false] {
            #expect(asks.begin(ref))
            #expect(asks.finish(ref, named: false) == .unnamed(tell: first))
            _ = asks.terminalsChanged(on: "a")
        }
        #expect(asks.begin(elsewhere))
        #expect(asks.finish(elsewhere, named: false, settled: false) == .unnamed(tell: false), "the name may still come")
        _ = asks.terminalsChanged(on: "b")
        #expect(asks.begin(elsewhere))
        #expect(asks.finish(elsewhere, named: false) == .unnamed(tell: true))
    }
}

/// Holds the asks: `#expect` takes what it calls on as a constant, and an ask changes them.
private final class Asks {
    private var asks = RemoteTerminalAsks()

    func begin(_ ref: RemoteTerminalRef) -> Bool { asks.begin(ref) }
    func finish(_ ref: RemoteTerminalRef, named: Bool, settled: Bool = true) -> RemoteTerminalAsks.Answer {
        asks.finish(ref, named: named, settled: settled)
    }
    func terminalsChanged(on session: String) -> Set<TerminalID> { asks.terminalsChanged(on: session) }
    func follows(_ session: String) -> Bool { asks.follows(session) }
}
