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

    /// A fresh tab focused before `load(cmux-page://cmux.agent/)` still claims the own renderer once its
    /// agent chat URL starts loading, and an unfocused background chat load never steals it.
    @Test func focusBeforeLoadClaimsOwnRendererOnAgentNavigation() throws {
        var named: [Int32] = []
        let renderer = CEFOwnChatRenderer(always: true) { named.append($0) }
        let chatURL = try #require(chat)
        let old = Page(), fresh = Page(), background = Page()
        renderer.focused(ObjectIdentifier(old), url: chatURL, browser: 3)
        // Fresh tab gets focus while its URL is still nil: previous owner stays until navigation proves it is a chat.
        renderer.focused(ObjectIdentifier(fresh), url: nil, browser: nil)
        #expect(renderer.named == 3)
        // Background chat loading must not steal ownership.
        renderer.navigated(ObjectIdentifier(background), url: chatURL, browser: 8)
        #expect(renderer.named == 3)
        // Focused fresh tab now loads the agent chat URL and attaches its browser.
        renderer.navigated(ObjectIdentifier(fresh), url: chatURL, browser: nil)
        renderer.attached(ObjectIdentifier(fresh), browser: 9)
        #expect(named == [3, 0, 9])
        #expect(renderer.named == 9)
    }

    /// Closing the owner clears the named browser id so the shim does not hold a closed id; closing another
    /// page leaves the owner intact.
    @Test func closingOwnerClearsNamedBrowser() {
        var named: [Int32] = []
        let renderer = CEFOwnChatRenderer(always: true) { named.append($0) }
        let a = Page(), b = Page()
        renderer.focused(ObjectIdentifier(a), url: chat, browser: 3)
        renderer.closed(ObjectIdentifier(b))
        #expect(renderer.named == 3)
        renderer.closed(ObjectIdentifier(a))
        #expect(named == [3, 0])
        #expect(renderer.named == 0)
    }
}
