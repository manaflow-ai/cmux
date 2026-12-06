import AppKit
import CmuxNextBrowser
import Testing

/// The browser chrome's own chords (Cmd-L, Cmd-R, Cmd-F, Cmd-[) run with Zhuyin, Kana, Russian or
/// Pinyin on: their keys type `ㄠ`, `り`, `к` or `【` without Command, which named no command before.
@MainActor @Suite struct BrowserChromeCommandNonASCIIInputTests {
    static func key(_ typed: String, code: UInt16, _ flags: NSEvent.ModifierFlags = .command) throws -> NSEvent {
        try #require(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: flags, timestamp: 0, windowNumber: 0,
                                      context: nil, characters: typed, charactersIgnoringModifiers: typed,
                                      isARepeat: false, keyCode: code))
    }

    @Test func chromeChordsReadTheUSKey() throws {
        #expect(BrowserChromeCommand.matching(try Self.key("ㄠ", code: 37)) == .focusAddressBar)
        #expect(BrowserChromeCommand.matching(try Self.key("к", code: 15)) == .reload)
        #expect(BrowserChromeCommand.matching(try Self.key("は", code: 3)) == .findInPage)
        #expect(BrowserChromeCommand.matching(try Self.key("【", code: 33)) == .goBack)
        #expect(BrowserChromeCommand.matching(try Self.key("ㄕ", code: 5, [.command, .shift])) == .findPrevious)
    }

    @Test func typingIsNoCommand() throws {
        #expect(BrowserChromeCommand.matching(try Self.key("ㄠ", code: 37, [])) == nil)
    }
}
