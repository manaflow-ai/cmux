import Foundation
import Testing
@testable import CmuxRemoteLayerWire

/// `link.open`: a helper asks cmux to open a web link, and cmux says in `hello` that it does.
@Suite("The open-link message")
struct RemoteLayerOpenLinkMessageTests {
    @Test("link.open carries the link and, only when set, background")
    func wire() throws {
        let object = try jsonObject(.openLink(M.OpenLink(url: "https://cmux.com")))
        #expect(Set(object.keys) == ["t", "url"])
        #expect(object["t"] as? String == "link.open")
        var framing = RemoteLayerFraming()
        let decoded = try framing.feed(Data(#"{"t":"link.open","url":"https://a.b/c","background":true}"#.utf8 + [0x0A]))
        #expect(decoded == [.openLink(M.OpenLink(url: "https://a.b/c", background: true))])
    }

    @Test("only an http or https link with a host is a web link",
          arguments: [("https://cmux.com/x", true), ("HTTP://localhost:8080", true), ("http://", false),
                      ("file:///etc/hosts", false), ("javascript:alert(1)", false), ("cmux://x", false), ("not a url", false)])
    func webURL(url: String, web: Bool) {
        #expect((M.OpenLink(url: url).webURL != nil) == web)
    }

    @Test("hello says cmux opens links; an older hello has no links")
    func helloLinks() throws {
        let zero = M.Geometry(width: 1, height: 1, screenX: 0, screenY: 0, scale: 1)
        let look = M.Appearance(dark: false, background: "#000000", foreground: "#ffffff", accent: "#0a84ff")
        var hello = M.Hello(geometry: zero, appearance: look, focused: false, active: false)
        #expect(try jsonObject(.hello(hello))["links"] == nil)
        hello.links = true
        #expect(try roundTrip(.hello(hello)) == [.hello(hello)])
        #expect(try jsonObject(.hello(hello))["links"] as? Bool == true)
    }
}
