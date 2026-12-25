import Foundation
import Testing
@testable import CmuxRemoteLayerWire

typealias M = RemoteLayerMessage

/// One message of every case, each with non-default fields, so a round trip proves every key is written and read.
let everyCase: [RemoteLayerMessage] = {
    let geometry = M.Geometry(width: 812.5, height: 600.25, screenX: -1440, screenY: 37.5, scale: 2)
    let appearance = M.Appearance(dark: true, background: "#101112", foreground: "#e0e1e2", accent: "#ff8800")
    return [
        .hello(M.Hello(version: 7, geometry: geometry, appearance: appearance, focused: true, active: false)),
        .geometry(geometry),
        .appearance(M.Appearance(dark: false, background: "#ffffff", foreground: "#000000", accent: "#0a84ff")),
        .focus(M.Focus(focused: true)),
        .activation(M.Activation(active: true)),
        .mouse(M.Mouse(seq: 11, kind: .dragged, x: 10.5, y: 20.25, button: 2, buttonNumber: 4, clicks: 3,
                       modifiers: 0x10_0000, pressure: 0.75)),
        .scroll(M.Scroll(seq: 12, x: 1, y: 2, dx: -3.5, dy: 42.125, precise: true, phase: 4, momentum: 1, modifiers: 0x8_0000)),
        .gesture(M.Gesture(seq: 13, kind: .pressure, x: 5, y: 6, phase: 2, magnification: 0.3, rotation: -12.5, dx: 1, dy: -1,
                           pressure: 0.6, stage: 2, modifiers: 0x2_0000)),
        .key(M.Key(seq: 14, kind: .down, keyCode: 36, characters: "\r", charactersIgnoringModifiers: "\r",
                   modifiers: 0x10_0000, isRepeat: true)),
        .text(M.TextInput(seq: 15, op: .mark, text: "\u{3042}\u{3044}", command: "insertNewline:", selectedLocation: 1,
                          selectedLength: 1, replacementLocation: 3, replacementLength: 2)),
        .edit(M.Edit(seq: 16, action: "paste:")),
        .drag(M.Drag(seq: 17, phase: .drop, x: 30, y: 40, operations: 17, items: [
            M.DragItem(type: "public.utf8-plain-text", string: "hello / world \"quoted\"\n"),
            M.DragItem(type: "public.png", base64: "iVBORw0KGgo="),
        ])),
        .accessibilityAction(M.AccessibilityAction(seq: 18, id: 42, verb: .setValue, value: "new \u{1F600} text")),
        .ping(M.Ping(seq: 19)),
        .quit,
        .ready(M.Ready(version: 3, pid: 4242, name: "Color Picker")),
        .context(M.Context(id: 0xDEAD_BEEF)),
        .ack(M.Ack(seq: UInt64.max)),
        .cursor(M.Cursor(name: "custom", png: "iVBORw0KGgo=", hotX: 4.5, hotY: 7)),
        .textState(M.TextState(accepts: true, hasMarkedText: true, caretX: 1, caretY: 2, caretWidth: 1.5, caretHeight: 17)),
        .dragReply(M.DragReply(seq: 17, operation: 1, accepted: true)),
        .accessibilityTree(M.AccessibilityTree(nodes: [
            M.AccessibilityNode(id: 0, parent: -1, role: "AXGroup", x: 0, y: 0, width: 400, height: 300),
            M.AccessibilityNode(id: 1, parent: 0, role: "AXButton", subrole: "AXCloseButton", label: "OK", value: "v", help: "h",
                                x: 10, y: 20, width: 80, height: 24, enabled: false, focused: true, actions: [.press, .focus, .setValue],
                                identifier: "ok"),
        ], stableIDs: true)),
        .title(M.Title(text: "A title with \u{1F600} and \"quotes\"")),
        .error(M.ErrorReport(message: "something broke", fatal: true)),
        .snapshot(M.SnapshotRequest(id: 7)),
        .picture(M.Picture(id: 7, png: "iVBORw0KGgo=", scale: 2)),
        .resized(M.Resized(width: 640.5, height: 480.25, fence: 9, canvasWidth: 2560, canvasHeight: 1440, committed: 123_456_789)),
        .fenceReleased(M.FenceReleased(fence: 12)),
        .frame,
        .access(M.Access(access: .control, blocked: "preview", socket: "/tmp/cmux.sock", cli: "/Applications/cmux.app/cmux",
                         env: ["CMUX_TAG": "dev"], request: 3, answer: "granted")),
        .accessRequest(M.AccessRequest(id: 3, access: .control)),
        .badge(M.Badge(count: 7)),
        .notify(M.Notify(title: "Build finished", body: "3 warnings")),
        .openLink(M.OpenLink(url: "https://cmux.com/docs", background: true)),
        .accessibilityHost(M.AccessibilityHost(parent: Data([1, 2, 0xFF]), window: Data([3]), windowNumber: 91_006)),
        .accessibilityElement(M.AccessibilityElement(token: Data([4, 0, 0xFE]))),
        .accessibilityFocus,
    ]
}()

func roundTrip(_ message: RemoteLayerMessage) throws -> [RemoteLayerMessage] {
    var framing = RemoteLayerFraming()
    return try framing.feed(RemoteLayerFraming.encode(message))
}

func jsonObject(_ message: RemoteLayerMessage) throws -> [String: Any] {
    let data = RemoteLayerFraming.encode(message)
    let object = try JSONSerialization.jsonObject(with: data.dropLast())
    return try #require(object as? [String: Any])
}

@Suite("Framing and coding")
struct RemoteLayerFramingTests {
    @Test("every case round-trips through encode then feed", arguments: everyCase)
    func roundTrips(_ message: RemoteLayerMessage) throws {
        let decoded = try roundTrip(message)
        #expect(decoded == [message])
    }

    @Test("the fixture covers every case once")
    func fixtureCoversEveryCase() {
        let types = everyCase.map(\.type)
        #expect(Set(types).count == types.count)
        #expect(types.count == 37)
    }

    @Test("encoded messages are one line ending in a newline")
    func oneLineEach() {
        for message in everyCase {
            let data = RemoteLayerFraming.encode(message)
            #expect(data.last == 0x0A)
            #expect(data.dropLast().contains(0x0A) == false, "\(message.type) has an embedded newline")
        }
    }

    @Test("t discriminators are pinned", arguments: [
        ("hello", 0), ("geometry", 1), ("mouse", 5), ("text", 9), ("axAction", 12), ("quit", 14),
        ("ready", 15), ("textState", 19), ("dragReply", 20), ("axTree", 21), ("error", 23), ("snapshot", 24), ("picture", 25),
        ("frame", 28), ("access", 29), ("accessRequest", 30), ("badge", 31), ("notify", 32), ("link.open", 33),
        ("axHost", 34), ("axElement", 35), ("axFocus", 36),
    ])
    func discriminators(expected: String, index: Int) throws {
        let message = everyCase[index]
        #expect(message.type == expected)
        let object = try jsonObject(message)
        #expect(object["t"] as? String == expected)
    }

    @Test("every case's t on the wire equals its type")
    func everyTypeOnWire() throws {
        let expected = ["hello", "geometry", "appearance", "focus", "activation", "mouse", "scroll", "gesture", "key", "text",
                        "edit", "drag", "axAction", "ping", "quit", "ready", "context", "ack", "cursor", "textState",
                        "dragReply", "axTree", "title", "error", "snapshot", "picture", "resized", "fenceReleased", "frame", "access", "accessRequest",
                        "badge", "notify", "link.open",
                        "axHost", "axElement", "axFocus"]
        var wire: [String] = []
        for message in everyCase { wire.append(try #require(try jsonObject(message)["t"] as? String)) }
        #expect(wire == expected)
    }

    @Test("payload keys sit beside t in one flat object")
    func flatObject() throws {
        let object = try jsonObject(.mouse(M.Mouse(seq: 9, kind: .down, x: 1, y: 2)))
        #expect(object["seq"] as? Int == 9)
        #expect(object["kind"] as? String == "down")
        #expect(Set(object.keys) == ["t", "seq", "kind", "x", "y", "button", "buttonNumber", "clicks", "modifiers", "pressure"])
        let quit = try jsonObject(.quit)
        #expect(Set(quit.keys) == ["t"])
        let frame = try jsonObject(.frame)
        #expect(Set(frame.keys) == ["t"])
        #expect(frame["t"] as? String == "frame")
    }

    @Test("badge and notify are flat: count; title and body")
    func badgeAndNotifyKeys() throws {
        let badge = try jsonObject(.badge(M.Badge(count: 4)))
        #expect(Set(badge.keys) == ["t", "count"])
        #expect(badge["count"] as? Int == 4)
        let notify = try jsonObject(.notify(M.Notify(title: "Done", body: "")))
        #expect(Set(notify.keys) == ["t", "title", "body"])
        #expect(notify["title"] as? String == "Done")
    }

    @Test("an unknown t decodes as .unknown and does not fail")
    func unknownType() throws {
        var framing = RemoteLayerFraming()
        let messages = try framing.feed(Data(#"{"t":"futureThing","extra":[1,2,3]}"#.utf8 + [0x0A]))
        #expect(messages == [.unknown("futureThing")])
        #expect(messages[0].type == "futureThing")
        // The stream goes on after it.
        let next = try framing.feed(RemoteLayerFraming.encode(.ping(M.Ping(seq: 1))))
        #expect(next == [.ping(M.Ping(seq: 1))])
    }

    @Test("a line split across two feeds is one message")
    func splitLine() throws {
        let message = everyCase[0]
        let bytes = RemoteLayerFraming.encode(message)
        var framing = RemoteLayerFraming()
        for split in [1, bytes.count / 2, bytes.count - 1] {
            let first = try framing.feed(bytes.prefix(split))
            #expect(first.isEmpty)
            let second = try framing.feed(bytes.dropFirst(split))
            #expect(second == [message])
        }
    }

    @Test("several messages in one chunk come out in order")
    func severalInOneChunk() throws {
        var chunk = Data()
        for message in everyCase { chunk.append(RemoteLayerFraming.encode(message)) }
        // A partial next message stays buffered.
        let tail = RemoteLayerFraming.encode(.ack(M.Ack(seq: 5)))
        chunk.append(tail.prefix(4))
        var framing = RemoteLayerFraming()
        let all = try framing.feed(chunk)
        #expect(all == everyCase)
        let last = try framing.feed(tail.dropFirst(4))
        #expect(last == [.ack(M.Ack(seq: 5))])
    }

    @Test("empty lines are skipped")
    func emptyLines() throws {
        var framing = RemoteLayerFraming()
        var chunk = Data([0x0A, 0x0A])
        chunk.append(RemoteLayerFraming.encode(.quit))
        chunk.append(0x0A)
        let messages = try framing.feed(chunk)
        #expect(messages == [.quit])
    }

    @Test("a line longer than maxLine throws lineTooLong")
    func lineTooLong() throws {
        var framing = RemoteLayerFraming()
        let half = Data(repeating: UInt8(ascii: "a"), count: RemoteLayerFraming.maxLine / 2 + 1)
        // Neither feed has a newline: the buffer passes maxLine on the second.
        let first = try framing.feed(half)
        #expect(first.isEmpty)
        #expect(throws: RemoteLayerFraming.Failure.lineTooLong) {
            _ = try framing.feed(half)
        }
    }

    @Test("a line of exactly maxLine bytes without its newline is not refused yet")
    func lineAtLimit() throws {
        var framing = RemoteLayerFraming()
        let messages = try framing.feed(Data(repeating: UInt8(ascii: "a"), count: RemoteLayerFraming.maxLine))
        #expect(messages.isEmpty)
    }

    @Test("malformed lines throw badMessage", arguments: [
        "not json at all",
        "{\"t\":\"mouse\"",
        "[1,2,3]",
        "{\"no\":\"type\"}",
        "{\"t\":42}",
        "{\"t\":\"mouse\",\"seq\":1}",
        "{\"t\":\"key\",\"seq\":1,\"kind\":\"sideways\",\"keyCode\":0,\"characters\":\"\",\"charactersIgnoringModifiers\":\"\",\"modifiers\":0,\"isRepeat\":false}",
    ])
    func badMessage(line: String) throws {
        var framing = RemoteLayerFraming()
        do {
            _ = try framing.feed(Data(line.utf8) + [0x0A])
            Issue.record("expected badMessage for \(line)")
        } catch {
            guard case .badMessage(let text) = error else {
                Issue.record("expected badMessage, got \(error)")
                return
            }
            #expect(text == line)
        }
    }

    @Test("badMessage quotes at most 200 bytes of the line")
    func badMessagePrefix() throws {
        var framing = RemoteLayerFraming()
        let line = String(repeating: "x", count: 1000)
        #expect(throws: RemoteLayerFraming.Failure.badMessage(String(repeating: "x", count: 200))) {
            _ = try framing.feed(Data(line.utf8) + [0x0A])
        }
    }

    @Test("feed(into:) keeps the messages before a bad line in the same chunk")
    func messagesBeforeBadLine() throws {
        var chunk = RemoteLayerFraming.encode(.focus(M.Focus(focused: true)))
        chunk.append(RemoteLayerFraming.encode(.ping(M.Ping(seq: 3))))
        chunk.append(Data("garbage\n".utf8))
        chunk.append(RemoteLayerFraming.encode(.quit))
        var framing = RemoteLayerFraming()
        var messages: [RemoteLayerMessage] = []
        #expect(throws: RemoteLayerFraming.Failure.badMessage("garbage")) {
            try framing.feed(chunk, into: &messages)
        }
        #expect(messages == [.focus(M.Focus(focused: true)), .ping(M.Ping(seq: 3))])
    }

    @Test("a long line fed in small chunks is scanned once, not once per chunk")
    func longLineIsLinear() throws {
        // Before the fix each feed searched the whole buffer again: an 8 MiB line in 8 KiB reads took ~28 s.
        let message = RemoteLayerMessage.title(M.Title(text: String(repeating: "w", count: RemoteLayerFraming.maxLine - 64)))
        let bytes = RemoteLayerFraming.encode(message)
        var framing = RemoteLayerFraming()
        var messages: [RemoteLayerMessage] = []
        let clock = ContinuousClock()
        let elapsed = try clock.measure {
            var offset = 0
            while offset < bytes.count {
                let end = min(offset + 8 * 1024, bytes.count)
                try framing.feed(bytes[offset..<end], into: &messages)
                offset = end
            }
        }
        #expect(messages == [message])
        #expect(elapsed < .seconds(5), "took \(elapsed)")
    }

    @Test("inputSequence is set for input messages and nil for the rest")
    func inputSequence() {
        let expected: [String: UInt64] = [
            "mouse": 11, "scroll": 12, "gesture": 13, "key": 14, "text": 15, "edit": 16, "drag": 17, "axAction": 18, "ping": 19,
        ]
        for message in everyCase {
            #expect(message.inputSequence == expected[message.type], "\(message.type)")
        }
        #expect(RemoteLayerMessage.unknown("mouse").inputSequence == nil)
    }

    @Test("a fence rides on geometry, resized and ready as optional keys: absent when nil, and an older peer's message decodes")
    func optionalFenceKeys() throws {
        let fenced = M.Geometry(width: 300, height: 200, screenX: 10, screenY: 20, scale: 2, fence: 41)
        #expect(try roundTrip(.geometry(fenced)) == [.geometry(fenced)])
        #expect(try jsonObject(.geometry(fenced))["fence"] as? Int == 41)
        #expect(fenced.unfenced == M.Geometry(width: 300, height: 200, screenX: 10, screenY: 20, scale: 2))
        #expect(try jsonObject(.geometry(fenced.unfenced))["fence"] == nil)
        var framing = RemoteLayerFraming()
        let old = try framing.feed(Data(#"{"t":"geometry","width":1,"height":2,"screenX":3,"screenY":4,"scale":2}"#.utf8 + [0x0A]))
        #expect(old == [.geometry(M.Geometry(width: 1, height: 2, screenX: 3, screenY: 4, scale: 2))])
        let ready = M.Ready(pid: 7, name: "Picker", fenceInbox: "com.cmuxterm.remote-layer.fence.7.99")
        #expect(try roundTrip(.ready(ready)) == [.ready(ready)])
        #expect(try jsonObject(.ready(M.Ready(pid: 7, name: "Picker")))["fenceInbox"] == nil)
        // An earlier draft's inbox, for fences without deadlines, is no inbox: cmux sends it nothing.
        let draft = try framing.feed(Data(#"{"t":"ready","version":1,"pid":7,"name":"Picker","fenceService":"com.cmuxterm.remote-layer.fence.7.1"}"#.utf8 + [0x0A]))
        #expect(draft == [.ready(M.Ready(version: 1, pid: 7, name: "Picker"))])
        // A cmux that places a canvas says so in hello; an older one's hello reads as no canvas.
        let geometry = M.Geometry(width: 1, height: 2, screenX: 3, screenY: 4, scale: 2)
        let appearance = M.Appearance(dark: true, background: "#000000", foreground: "#ffffff", accent: "#0000ff")
        let hello = M.Hello(geometry: geometry, appearance: appearance, focused: false, active: true, canvas: true)
        #expect(try roundTrip(.hello(hello)) == [.hello(hello)])
        #expect(try jsonObject(.hello(M.Hello(geometry: geometry, appearance: appearance, focused: false, active: true)))["canvas"] == nil)
        let unfencedResize = M.Resized(width: 1, height: 2)
        #expect(try roundTrip(.resized(unfencedResize)) == [.resized(unfencedResize)])
        #expect(try jsonObject(.resized(unfencedResize))["fence"] == nil)
        #expect(M.Resized(width: 1, height: 2).fence == nil)
    }

    @Test("Hello and Ready default to the protocol version")
    func defaultVersion() {
        let geometry = M.Geometry(width: 1, height: 1, screenX: 0, screenY: 0, scale: 1)
        let appearance = M.Appearance(dark: false, background: "#000000", foreground: "#ffffff", accent: "#ff0000")
        #expect(M.Hello(geometry: geometry, appearance: appearance, focused: false, active: false).version == remoteLayerProtocolVersion)
        #expect(M.Ready(pid: 1, name: "x").version == remoteLayerProtocolVersion)
        #expect(remoteLayerProtocolVersion == 2)
    }
}
