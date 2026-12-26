import CmuxNextBridge
import CmuxNextDaemon
import Foundation
import Testing

/// A terminal of another of the person's Macs, shown here: opening, showing, focusing or resizing the view
/// never sizes it. It takes the size when the person types, pastes, clicks or uses Take over here.
struct TerminalViewerSizeTests {
    typealias Machine = TerminalAttachMachine<Int>
    private let here = CellSize(cols: 200, rows: 60), there = CellSize(cols: 120, rows: 40)

    private func claims(_ effects: [Machine.Effect]) -> [CellSize] {
        effects.compactMap { if case .claim(_, let size) = $0 { size } else { nil } }
    }

    private func opens(_ effects: [Machine.Effect]) -> [(attempt: Int, size: CellSize?)] {
        effects.compactMap { effect in
            switch effect {
            case .open(let attempt, let size), .openAfterBackoff(let attempt, let size, _): (attempt, size)
            default: nil
            }
        }
    }

    private func live(_ link: Int = 1) throws -> Machine {
        var machine = Machine(initialSize: here, targetSize: here, visible: true, restoring: true, claimsOnAttach: true, viewer: true)
        let open = try #require(opens(machine.reduce(.start)).first)
        #expect(open.size == nil, "an attach that reports a size takes the terminal's grid")
        _ = machine.reduce(.opened(link, attempt: open.attempt))
        _ = machine.reduce(.gridAnnounced(link, there))
        #expect(claims(machine.reduce(.replayDelivered(link))).isEmpty)
        return machine
    }

    @Test func openingShowingFocusingAndResizingNeverSizeIt() throws {
        var machine = try live()
        for event in [Machine.Event.resize(CellSize(cols: 90, rows: 20)), .focused, .visibility(false), .visibility(true), .resize(here)] {
            #expect(claims(machine.reduce(event)).isEmpty, "\(event)")
        }
        #expect(!machine.claimed && machine.reportedSize == nil)
    }

    @Test(arguments: ["a", "\r", "\u{1B}[A", "\u{1B}[200~paste\u{1B}[201~", "\u{1B}[<0;4;5M", "\u{1B}[<64;4;5M", "\u{3}", "\u{1B}"])
    func theirInputTakesTheSizeBeforeItIsSent(input: String) throws {
        var machine = try live()
        let data = Data(input.utf8)
        #expect(machine.reduce(.input(data)) == [.claim(1, here), .send(1, data)])
        // From here on it is a sizing view until another client sizes the terminal.
        #expect(claims(machine.reduce(.resize(there))) == [there])
        _ = machine.reduce(.gridAnnounced(1, CellSize(cols: 77, rows: 33)))
        #expect(claims(machine.reduce(.focused)).isEmpty)
        #expect(claims(machine.reduce(.input(data))) == [there])
    }

    @Test(arguments: ["\u{1B}[I", "\u{1B}[O", "\u{1B}[<35;10;4M", "\u{1B}[?62;22c", "\u{1B}[24;80R", "\u{1B}]11;rgb:0000/0000/0000\u{1B}\\",
                      "\u{1B}]10;rgb:ffff/ffff/ffff\u{07}", "\u{1B}P1+r544e\u{1B}\\", "\u{1B}[?2026;2$y", "\u{1B}[?0u", "\u{1B}[I\u{1B}[?1;2c"])
    func whatTheViewSendsByItselfDoesNot(report: String) throws {
        var machine = try live()
        let data = Data(report.utf8)
        #expect(machine.reduce(.input(data)) == [.send(1, data)])
    }

    @Test func takeOverTakesItAndANewAttachNeedsInputAgain() throws {
        var machine = try live()
        #expect(machine.reduce(.takeOver(setLatest: false)) == [.takeOver(1, here, setLatest: false)])
        let again = try #require(opens(machine.reduce(.ended(1, .connectionLost("sleep")))).first)
        #expect(again.size == nil, "a reconnect must not take the size back")
        _ = machine.reduce(.opened(2, attempt: again.attempt))
        #expect(claims(machine.reduce(.replayDelivered(2))).isEmpty)
        #expect(claims(machine.reduce(.input(Data("x".utf8)))) == [here])
    }

    @Test func keysTypedWhileItAttachesTakeTheSizeWithThem() throws {
        var machine = Machine(initialSize: here, targetSize: here, visible: true, viewer: true)
        let open = try #require(opens(machine.reduce(.start)).first)
        _ = machine.reduce(.input(Data("ls".utf8)))
        _ = machine.reduce(.opened(1, attempt: open.attempt))
        #expect(claims(machine.reduce(.replayDelivered(1))) == [here])
    }
}
