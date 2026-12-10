@testable import CmuxNextBrowser
import Testing

/// A link address goes into the page's script as a string literal (`BrowserTab.linkText(for:)`): no address a page
/// links to may end that string and run as script.
struct BrowserScriptLiteralTests {
    @Test func aTextStaysInsideItsString() {
        #expect(BrowserScriptLiteral.string("https://a.example/x?q=1") == "\"https://a.example/x?q=1\"")
        #expect(BrowserScriptLiteral.string("a\"b\\c") == "\"a\\\"b\\\\c\"")
        #expect(BrowserScriptLiteral.string("a\nb\rc\td") == "\"a\\nb\\rc\\u0009d\"")
        #expect(BrowserScriptLiteral.string("a\u{2028}b\u{2029}c") == "\"a\\u2028b\\u2029c\"")
        #expect(BrowserScriptLiteral.string("é漢🙂") == "\"é漢🙂\"")
    }
}
