@testable import CmuxNextCloudUI
import Foundation
import Testing

@MainActor
struct StudioTerminalTests {
    private final class Transport: StudioSink {
        var writes = [StudioMessage]()
        func send(_ message: StudioMessage) -> Bool { writes.append(message); return true }
        var input: [String] {
            writes.filter { $0["op"] as? String == "input" }.compactMap { $0["data"] as? String }
        }
    }

    private func packet(_ work: String, _ tab: String) -> StudioMessage {
        ["work": work, "tab": tab, "id": StudioKey.make(),
         "data": Data("welcome".utf8).base64EncodedString(), "expires": Date().timeIntervalSince1970 * 1000 + 10000]
    }

    @Test func primingIsSilentAndInputWaitsForTheExactBinding() throws {
        let wire = Transport()
        let work = StudioKey.make()
        let tab = StudioKey.make()
        let offer = try #require(StudioWarmFrame(packet(work, tab)))
        let io = StudioTerminal(work: work, tab: tab, template: "", bridge: wire)
        var events = [StudioTerminal.Event]()
        io.emit = { events.append($0); return true }
        io.prime(offer)
        io.resize(cols: 125, rows: 38)
        #expect(wire.writes.isEmpty)
        #expect(events == [.replay(offer.bytes)])
        _ = io.attach(start: Date().timeIntervalSince1970 * 1000, columns: nil, lines: nil, prepared: offer, presentationToken: 4)
        let request = try #require(wire.writes.first?["request"] as? String)
        let keys = Data("pwd\r".utf8)
        io.write(keys)
        #expect(wire.input.isEmpty)
        #expect(events.last == .presentationFence(4))
        var reply: StudioMessage = ["type": "replay", "tab": tab, "work": work, "id": offer.receipt, "request": "other", "ready": true]
        #expect(io.consume(reply) == nil)
        #expect(wire.input.isEmpty)
        reply["request"] = request
        reply["tab"] = StudioKey.make()
        #expect(io.consume(reply) == nil)
        #expect(wire.input.isEmpty)
        reply["tab"] = tab
        #expect(io.consume(reply) != nil)
        #expect(io.confirmed)
        #expect(wire.input == [keys.base64EncodedString()])
        #expect(io.consume(reply) == nil)
        #expect(wire.input.count == 1)
        io.close()
    }

    @Test func changedReceiptCannotInheritTypeahead() throws {
        let wire = Transport()
        let work = StudioKey.make()
        let tab = StudioKey.make()
        let offer = try #require(StudioWarmFrame(packet(work, tab)))
        let io = StudioTerminal(work: work, tab: tab, template: "", bridge: wire)
        io.emit = { _ in true }
        _ = io.attach(start: 0, columns: nil, lines: nil, prepared: offer, presentationToken: 2)
        let request = try #require(wire.writes.first?["request"] as? String)
        io.write(Data("sensitive\r".utf8))
        _ = io.consume(["type": "replay", "tab": tab, "work": work, "request": request, "id": StudioKey.make(), "ready": true])
        #expect(wire.input.isEmpty)
        #expect(io.mismatched && !io.confirmed)
        #expect(io.takeInputWarning())
        #expect(!io.takeInputWarning())
        io.close()
    }

    @Test func legacyReplayChunksAreScopedByTabAndFollowedByTheMatchingEnd() throws {
        let wire = Transport()
        let io = StudioTerminal(work: "workspace", tab: "tab", template: "", bridge: wire)
        var events = [StudioTerminal.Event]()
        io.emit = { events.append($0); return true }
        _ = io.attach(start: 0, columns: nil, lines: nil, prepared: nil, presentationToken: nil)
        let request = try #require(wire.writes.first?["request"] as? String)
        let chunk = Data(repeating: 65, count: 65536)
        var part: StudioMessage = ["type": "replayPart", "tab": "tab", "work": "workspace", "data": chunk.base64EncodedString()]
        _ = io.consume(part)
        part["request"] = "ignored"
        _ = io.consume(part)
        part["request"] = request
        _ = io.consume(part)
        _ = io.consume(["type": "replay", "tab": "tab", "work": "workspace", "request": request])
        #expect(events == [.starting, .replay(chunk + chunk), .connected])
        io.close()
    }

    @Test func saturatedRendererNeverReceivesAnotherInput() throws {
        let wire = Transport()
        let io = StudioTerminal(work: "w", tab: "t", template: "", bridge: wire)
        io.emit = { if case .replay = $0 { return false }; return true }
        _ = io.attach(start: 0, columns: nil, lines: nil, prepared: nil, presentationToken: nil)
        let request = try #require(wire.writes.first?["request"] as? String)
        io.write(Data("pending".utf8))
        _ = io.consume(["type": "replay", "tab": "t", "work": "w", "request": request, "ready": true])
        #expect(io.state == .displaced)
        #expect(io.takeInputWarning())
        #expect(wire.input.isEmpty)
        io.close()
    }
}
