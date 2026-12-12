@testable import CmuxNextAgentPane
import CmuxNextSettings
import Foundation
import Testing

/// A probe reads a remote chat's link state and its first live paint from `cmux events`, not
/// from the window's accessibility tree; a chat on this Mac publishes nothing.
@MainActor
struct RemoteChatEventsTests {
    final class Published { var events: [(name: String, payload: [String: JSONValue])] = [] }

    @Test func linkStatesAndALivePaintArePublished() {
        let published = Published()
        let events = RemoteChatEvents()
        events.publish = { published.events.append(($0, $1)) }
        events.peerOf = { $0 == "walk-remote/chat" ? "walk-remote" : nil }
        events.now = { Date(timeIntervalSince1970: 1_700_000_000.25) }

        events.linkChanged(peer: "walk-remote", state: "reconnecting")
        events.linkChanged(peer: nil, state: "connected")
        events.linkChanged(peer: "walk-remote", state: "")
        events.linkChanged(peer: "walk-remote", state: "connected")
        var last = events.livePainted(session: "walk-remote/chat", last: nil)
        last = events.livePainted(session: "walk-remote/chat", last: last) // a repaint of the same chat
        #expect(last == "walk-remote/chat")
        // A chat with no machine keeps the pane's last chat, so its next paint asks again.
        #expect(events.livePainted(session: "local-chat", last: last) == "walk-remote/chat")
        #expect(events.livePainted(session: nil, last: last) == "walk-remote/chat")

        #expect(published.events.map(\.name) == [RemoteChatEvents.linkEvent, RemoteChatEvents.linkEvent, RemoteChatEvents.livePaintEvent])
        #expect(published.events[0].payload["state"] == .string("reconnecting"))
        #expect(published.events[0].payload["at_ms"] == .number(1_700_000_000_250))
        let paint = published.events[2].payload
        #expect(paint["session"] == .string("walk-remote/chat") && paint["peer"] == .string("walk-remote"))
        #expect(paint["link"] == .string("connected"))
    }

    @Test func aPaneThatShowsAnotherChatAndComesBackPublishesAgain() {
        let published = Published()
        let events = RemoteChatEvents()
        events.publish = { published.events.append(($0, $1)) }
        events.peerOf = { _ in "walk-remote" }
        var last = events.livePainted(session: "walk-remote/a", last: nil)
        last = events.livePainted(session: "walk-remote/b", last: last)
        last = events.livePainted(session: "walk-remote/b", last: last)
        _ = events.livePainted(session: "walk-remote/a", last: last)
        #expect(published.events.map { $0.payload["session"] } == [.string("walk-remote/a"), .string("walk-remote/b"), .string("walk-remote/a")])
    }

    /// A tab opened by `cmux agent open-tab` can draw before the lane list names its machine: the paint is
    /// published once the machine is known, at the time it drew, and only once.
    @Test func aPaintBeforeTheMachineIsKnownIsPublishedOnTheNextPaint() {
        let published = Published()
        let events = RemoteChatEvents()
        var known = false
        var clock = 1_700_000_000.0
        events.publish = { published.events.append(($0, $1)) }
        events.peerOf = { _ in known ? "walk-remote" : nil }
        events.now = { Date(timeIntervalSince1970: clock) }

        var last = events.livePainted(session: "walk-remote/chat", last: nil)
        #expect(last == nil && published.events.isEmpty)
        known = true
        clock += 2
        last = events.livePainted(session: "walk-remote/chat", last: last)
        last = events.livePainted(session: "walk-remote/chat", last: last)
        #expect(last == "walk-remote/chat")
        #expect(published.events.map(\.name) == [RemoteChatEvents.livePaintEvent])
        #expect(published.events[0].payload["at_ms"] == .number(1_700_000_000_000))
    }

    @Test func aPaintBeforeTheMachineIsKnownIsPublishedOnTheLinkPush() {
        let published = Published()
        let events = RemoteChatEvents()
        var known = false
        events.publish = { published.events.append(($0, $1)) }
        events.peerOf = { _ in known ? "walk-remote" : nil }

        let last = events.livePainted(session: "walk-remote/chat", last: nil)
        known = true
        events.linkChanged(peer: "walk-remote", state: "connected")
        #expect(published.events.map(\.name) == [RemoteChatEvents.linkEvent, RemoteChatEvents.livePaintEvent])
        #expect(published.events[1].payload["link"] == .string("connected"))
        // The pane's next paint records the chat without a second event.
        #expect(events.livePainted(session: "walk-remote/chat", last: last) == "walk-remote/chat")
        #expect(published.events.count == 2)
    }

    @Test func chatsOnThisMacWaitBoundedly() {
        let published = Published()
        let events = RemoteChatEvents()
        events.publish = { published.events.append(($0, $1)) }
        for i in 0..<50 { _ = events.livePainted(session: "local-\(i)", last: nil) }
        events.peerOf = { _ in "walk-remote" }
        events.publishWaiting()
        #expect(published.events.count == 8)
    }

    @Test func eachMachineLinkCarriesItsEvents() {
        let link = AgentPaneMachineLink()
        link.events.linkChanged(peer: "walk-remote", state: "offline")
        #expect(link.events.links["walk-remote"] == "offline")
    }
}
