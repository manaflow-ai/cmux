import CmuxNextTerminal
import CmuxNextTerminalSharing
import Foundation
import Testing

@MainActor
struct ManualTerminalIOTests {
    private final class Source: ManualTerminalSource {
        var attachmentDescription = "live"
        var bytes = Data()
        var sizes = [String]()
        var closes = 0
        var visible = false

        func setVisible(_ visible: Bool) { self.visible = visible }
        func close() { closes += 1 }
        func write(_ data: Data) { bytes.append(data) }
        func resize(cols: Int, rows: Int) { sizes.append("\(cols)x\(rows)") }
    }

    @Test func manualSourceReceivesOnlyItsOwnKeysUntilClosed() async {
        let source = Source()
        let io = ManualTerminalIO(source)
        let session: any TerminalIO = io
        #expect(session.predictsEcho)
        #expect(session.answersTerminalQueries)
        io.setVisible(true)
        #expect(source.visible)
        await session.write(Data([1]))
        await session.resize(cols: 109, rows: 37, pixelWidth: 0, pixelHeight: 0)
        await session.write(Data([2]))
        let held = io.close(handingOffInput: true)
        #expect(held.isEmpty)
        _ = io.close(handingOffInput: false)
        await session.write(Data([3]))
        #expect(source.bytes == Data([1, 2]))
        #expect(source.sizes == ["109x37"])
        #expect(source.closes == 1)
        #expect(io.attachmentDescription == "closed")
    }

    @Test func producerDetectsOverflowBeforeShowingAnotherPartialFrame() async {
        let io = ManualTerminalIO(Source())
        let first = io.emit(.replay(Data([0])))
        let remainder = (1...255).allSatisfy { io.emit(.output(Data([UInt8($0)]))) }
        let lost = io.emit(.output(Data([1])))
        let refused = io.emit(.presentationFence(7))
        #expect(first && remainder)
        #expect(!lost && !refused)
        var seen = [TerminalIOEvent]()
        for await event in io.events { seen.append(event) }
        #expect(seen.count == 256)
        #expect(seen.first == .replay(Data([0])))
        #expect(seen.last == .output(Data([255])))
    }

    @Test func missingOwnerCannotFallThroughToLocalTerminal() async {
        let io = ManualTerminalIO(nil)
        var seen = [TerminalIOEvent]()
        for await event in io.events { seen.append(event) }
        #expect(seen == [.status(.disconnected(.attachFailed, reconnecting: false))])
    }
}
