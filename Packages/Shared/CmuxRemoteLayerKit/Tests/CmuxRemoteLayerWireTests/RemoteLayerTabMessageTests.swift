import CmuxRemoteLayerWire
import Foundation
import Testing

/// The messages of PROTOCOL.md, "Tabs that last".
@Suite struct RemoteLayerTabMessageTests {
    typealias Message = RemoteLayerMessage

    static func fields(_ message: Message) throws -> [String: Any] {
        try #require(JSONSerialization.jsonObject(with: JSONEncoder().encode(message)) as? [String: Any])
    }

    static func open(instance: String? = nil, link: String? = nil, temporary: String? = nil) -> Message.SurfaceOpen {
        .init(id: "a", geometry: .init(width: 1, height: 1, screenX: 0, screenY: 0, scale: 1),
              appearance: .init(dark: false, background: "#000000", foreground: "#ffffff", accent: "#0a84ff"), focus: .init(focused: false),
              instance: instance, link: link, temporary: temporary)
    }

    @Test func theyRoundTrip() throws {
        let messages: [Message] = [.tabsCheck(.init(id: 3, links: ["cmux://tab/tab_1"])), .tabsStatus(.init(id: 3, tabs: ["cmux://tab/tab_1": "gone"])),
                                   .surfaceOpen(Self.open(instance: "tab_1", link: "cmux://tab/tab_1")), .surfaceOpen(Self.open(temporary: "preview"))]
        for message in messages {
            #expect(try JSONDecoder().decode(Message.self, from: JSONEncoder().encode(message)) == message)
        }
        #expect(try Self.fields(messages[0])["t"] as? String == "tabs.check")
        #expect(try Self.fields(messages[1])["t"] as? String == "tabs.status")
    }

    /// Without a tab the message is the one every version 2 helper already reads, and an older cmux's still decodes.
    @Test func aPaneWithNoTabHasNoNewKeys() throws {
        let message = Message.surfaceOpen(Self.open())
        #expect(try Set(Self.fields(message).keys) == ["t", "id", "geometry", "appearance", "focus", "args"])
        guard case .surfaceOpen(let open) = try JSONDecoder().decode(Message.self, from: JSONEncoder().encode(message)) else {
            Issue.record("not surface.open")
            return
        }
        #expect(open.instance == nil && open.link == nil && open.temporary == nil)
    }
}
