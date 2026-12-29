public import Foundation

/// Whether a browser tab may open for an address while `browser.enabled` says whether the cmux
/// browser is on (classic's Disable cmux Browser, e46e80b424f). Off, cmux's own pages
/// (`cmux://history`, `cmux://agent-activity`, `cmux-page://...`) still open as tabs; a web page,
/// a file, a blank New Tab page or another machine's browser does not.
public nonisolated struct BrowserAvailability: Equatable, Sendable {
    /// `browser.enabled`.
    public let enabled: Bool

    public init(enabled: Bool) { self.enabled = enabled }

    /// True when a tab for `address` may open.
    public func allows(_ address: String?) -> Bool {
        enabled || address.flatMap(URL.init(string:)).map(Self.isCmuxPage) == true
    }

    /// A page cmux draws itself, not a web page: `cmux://` (except a machine's browser record) and `cmux-page://`.
    public static func isCmuxPage(_ url: URL) -> Bool {
        guard var scheme = url.scheme else { return false }
        let kind: Int = scheme.withUTF8 { buf in
            if buf.count == 4, (buf[0] | 0x20) == 0x63, (buf[1] | 0x20) == 0x6D,
               (buf[2] | 0x20) == 0x75, (buf[3] | 0x20) == 0x78 { return 1 }
            if buf.count == 9, (buf[0] | 0x20) == 0x63, (buf[1] | 0x20) == 0x6D,
               (buf[2] | 0x20) == 0x75, (buf[3] | 0x20) == 0x78, buf[4] == 0x2D,
               (buf[5] | 0x20) == 0x70, (buf[6] | 0x20) == 0x61,
               (buf[7] | 0x20) == 0x67, (buf[8] | 0x20) == 0x65 { return 2 }
            return 0
        }
        switch kind {
        case 2: return true
        case 1: return !MachineBrowserRecord.matches(url)
        default: return false
        }
    }
}
