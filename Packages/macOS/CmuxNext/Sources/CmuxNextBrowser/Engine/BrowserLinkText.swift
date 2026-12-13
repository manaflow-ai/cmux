public import Foundation

extension BrowserTab {
    /// The visible text of this page's first main-frame link to `url`: the context menu's Copy Link Text, and a
    /// Command-clicked link's text as its background tab's title while that tab loads. Empty when no link in the
    /// main frame matches or the page does not answer. One script in the page world: a page can only misreport its
    /// own text.
    public func linkText(for url: URL) async -> String {
        let script = """
        (() => { const u = \(BrowserScriptLiteral.string(url.absoluteString)); for (const a of document.links) { if (a.href === u) \
        return (a.innerText || a.textContent || '').trim().slice(0, 4096); } return ''; })()
        """
        guard case .string(let text)? = try? await evaluate(script, world: .page, gesture: .cmux) else { return "" }
        return text
    }
}

/// A JavaScript string literal of a text: quotes, backslashes, control characters and the two line separators
/// JavaScript ends a line at are escaped, so the text never leaves its string.
nonisolated struct BrowserScriptLiteral {
    static func string(_ text: String) -> String {
        var out = "\""
        for scalar in text.unicodeScalars {
            switch scalar {
            case "\"": out += "\\\""
            case "\\": out += "\\\\"
            case "\n": out += "\\n"
            case "\r": out += "\\r"
            case "\u{2028}", "\u{2029}", _ where scalar.value < 0x20 || scalar.value == 0x7f:
                out += String(format: "\\u%04x", scalar.value)
            default: out.unicodeScalars.append(scalar)
            }
        }
        return out + "\""
    }
}
