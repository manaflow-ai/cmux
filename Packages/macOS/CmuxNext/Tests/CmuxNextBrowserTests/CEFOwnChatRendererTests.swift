import Foundation
import Testing
@testable import CmuxNextBrowser

/// The agent chat the person types in gets a renderer of its own (chat-typing-while-streaming): the most
/// recently focused agent chat's browser is named to the shim, which answers its document with the
/// own-renderer headers; every other chat keeps sharing the one chat renderer.
@MainActor
@Suite struct CEFOwnChatRendererTests {
    final class Page {}
    let chat = URL(string: "cmux-page://cmux.agent/")
    let web = URL(string: "https://example.com/")

    @Test func theFocusedChatIsNamed() {
        var named: [Int32] = []
        let renderer = CEFOwnChatRenderer(always: true) { named.append($0) }
        let a = Page(), b = Page()
        renderer.focused(ObjectIdentifier(a), url: chat, browser: 3)
        renderer.focused(ObjectIdentifier(b), url: chat, browser: 5)
        #expect(named == [3, 5])
    }

    @Test func aWebPageOrAnotherCmuxPageKeepsTheChat() {
        var named: [Int32] = []
        let renderer = CEFOwnChatRenderer(always: true) { named.append($0) }
        let a = Page(), w = Page(), m = Page()
        renderer.focused(ObjectIdentifier(a), url: chat, browser: 3)
        renderer.focused(ObjectIdentifier(w), url: web, browser: 4)
        renderer.focused(ObjectIdentifier(m), url: URL(string: "cmux-page://cmux.markdown/"), browser: 6)
        #expect(named == [3])
        #expect(renderer.named == 3)
    }

    /// A new chat is focused before Chromium made its browser: it is named in the turn its browser is
    /// attached, before the shim answers its first document (one UI turn later).
    @Test func aChatFocusedBeforeItsBrowserIsNamedOnAttach() {
        var named: [Int32] = []
        let renderer = CEFOwnChatRenderer(always: true) { named.append($0) }
        let old = Page(), new = Page()
        renderer.focused(ObjectIdentifier(old), url: chat, browser: 3)
        renderer.focused(ObjectIdentifier(new), url: chat, browser: nil)
        renderer.attached(ObjectIdentifier(old), browser: 3)
        renderer.attached(ObjectIdentifier(new), browser: 9)
        #expect(named == [3, 0, 9])
    }

    /// Only while a chat streams (memory-per-chat): with nothing streaming, the focused chat shares, and the
    /// owner is named when a chat starts streaming and unnamed when the last one stops.
    @Test func theChatIsNamedOnlyWhileAChatStreams() {
        var named: [Int32] = []
        let renderer = CEFOwnChatRenderer(always: false) { named.append($0) }
        let a = Page(), b = Page()
        renderer.focused(ObjectIdentifier(a), url: chat, browser: 3)
        #expect(named.isEmpty)
        renderer.setStreaming(true)
        renderer.focused(ObjectIdentifier(b), url: chat, browser: 5)
        renderer.setStreaming(false)
        renderer.setStreaming(false)
        #expect(named == [3, 5, 0])
        #expect(renderer.named == 0)
    }

    @Test func theOverrideReadsAlways() {
        #expect(CEFOwnChatRenderer.alwaysFromEnvironment(["CMUX_NEXT_OWN_CHAT_RENDERER": "always"]))
        #expect(!CEFOwnChatRenderer.alwaysFromEnvironment([:]))
    }

    /// A large chat's browser is marked to the shim whatever streams, from the browser it has or the one it gets.
    @Test func aLargeChatIsMarkedWithItsBrowser() {
        var marks: [String] = []
        let renderer = CEFOwnChatRenderer(always: false, name: { _ in }, mark: { marks.append("\($0):\($1)") })
        let big = Page(), later = Page()
        renderer.setDedicated(ObjectIdentifier(big), browser: 4, true)
        renderer.setDedicated(ObjectIdentifier(big), browser: 4, true)
        renderer.setDedicated(ObjectIdentifier(later), browser: nil, true)
        renderer.attached(ObjectIdentifier(later), browser: 7)
        renderer.attached(ObjectIdentifier(later), browser: 8)
        renderer.setDedicated(ObjectIdentifier(big), browser: 4, false)
        renderer.closed(ObjectIdentifier(later))
        #expect(marks == ["4:true", "7:true", "7:false", "8:true", "4:false", "8:false"])
        #expect(renderer.dedicated.isEmpty)
    }

    /// While a large chat runs in the isolated renderer, a small focused chat is not named: it would join the large
    /// chat there. A large focused chat stays named; with no large chat left the small one is named again.
    @Test func aSmallChatNeverJoinsTheLargeChats() {
        var named: [Int32] = []
        let renderer = CEFOwnChatRenderer(always: true, name: { named.append($0) })
        let small = Page(), big = Page()
        renderer.focused(ObjectIdentifier(small), url: chat, browser: 3)
        renderer.setDedicated(ObjectIdentifier(big), browser: 5, true)
        renderer.focused(ObjectIdentifier(big), url: chat, browser: 5)
        renderer.focused(ObjectIdentifier(small), url: chat, browser: 3)
        renderer.setDedicated(ObjectIdentifier(big), browser: 5, false)
        #expect(named == [3, 0, 5, 0, 3])
    }

    /// A closed owner is no longer named.
    @Test func aClosedOwnerIsUnnamed() {
        var named: [Int32] = []
        let renderer = CEFOwnChatRenderer(always: true, name: { named.append($0) })
        let a = Page()
        renderer.focused(ObjectIdentifier(a), url: chat, browser: 3)
        renderer.closed(ObjectIdentifier(a))
        #expect(named == [3, 0])
    }
}
