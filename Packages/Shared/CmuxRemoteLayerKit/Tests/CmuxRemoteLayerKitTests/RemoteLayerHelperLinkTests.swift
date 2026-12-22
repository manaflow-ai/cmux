import AppKit
import CmuxRemoteLayerWire
import SwiftUI
import Testing
@testable import CmuxRemoteLayerKit

/// A helper's links open in cmux (``RemoteLayerHelper/open(_:background:)``, the hosted view's `openURL`): a web link
/// goes to cmux as `link.open` when cmux said it opens links; anything else opens as it would outside cmux.
@MainActor @Suite("Links a helper opens", .serialized)
struct RemoteLayerHelperLinkTests {
    final class Record {
        /// The `link.open` messages sent, in order; a bound surface also sends its own (frame, cursor, title).
        var sent: [RemoteLayerMessage] { all.filter { $0.type == "link.open" } }
        var all: [RemoteLayerMessage] = []
        var outside: [URL] = []
    }

    /// A one-view helper whose pane is connected to a cmux that opens links (`links`), and what it did with each link.
    static func helper(links: Bool = true, connected: Bool = true) -> (RemoteLayerHelper, Record) {
        let helper = RemoteLayerHelper(name: "link-test", view: NSView())
        let record = Record()
        helper.openOutside = { record.outside.append($0) }
        helper.cmuxOpensLinks = links
        if connected { helper.linkSurface?.bind { record.all.append($0) } }
        return (helper, record)
    }

    @Test func aWebLinkOpensInCmux() throws {
        let (helper, record) = Self.helper()
        helper.open(try #require(URL(string: "https://cmux.com/docs")))
        helper.open(try #require(URL(string: "http://localhost:3000")), background: true)
        #expect(record.sent == [.openLink(.init(url: "https://cmux.com/docs")),
                                .openLink(.init(url: "http://localhost:3000", background: true))])
        #expect(record.outside.isEmpty)
    }

    @Test func anyOtherSchemeOpensOutsideCmux() throws {
        let (helper, record) = Self.helper()
        let links = ["file:///tmp/report.html", "mailto:a@b.c", "x-apple.systempreferences:x"].compactMap(URL.init(string:))
        for url in links { helper.open(url) }
        #expect(record.sent.isEmpty)
        #expect(record.outside == links)
    }

    @Test func anOlderOrDisconnectedCmuxLeavesTheLinkToTheSystem() throws {
        let url = try #require(URL(string: "https://cmux.com"))
        for (links, connected) in [(false, true), (true, false)] {
            let (helper, record) = Self.helper(links: links, connected: connected)
            helper.open(url)
            #expect(record.sent.isEmpty)
            #expect(record.outside == [url])
        }
    }

    @Test func theHostedViewsOpenURLGoesToCmux() async throws {
        let (helper, record) = Self.helper()
        let action = RemoteLayerHelper.openURLAction { helper.open($0, background: $1) }
        action(try #require(URL(string: "https://github.com/manaflow-ai/cmux/pull/1")))
        let mail = try #require(URL(string: "mailto:a@b.c"))
        action(mail)
        for _ in 0..<1000 where record.sent.isEmpty || record.outside.isEmpty { await Task.yield() }
        #expect(record.sent == [.openLink(.init(url: "https://github.com/manaflow-ai/cmux/pull/1"))])
        #expect(record.outside == [mail])
    }

    /// A helper serving several panes: a SwiftUI surface's links leave from that surface's own pane.
    @Test func aSurfacesLinkLeavesFromItsOwnPane() async throws {
        let (helper, _) = Self.helper()
        let surface = RemoteLayerSurface(rootView: Text("pane"))
        surface.linkHelper = helper
        var sent: [RemoteLayerMessage] = []
        surface.bind { if $0.type == "link.open" { sent.append($0) } }
        surface.open(try #require(URL(string: "https://cmux.com/b")), background: true)
        #expect(sent == [.openLink(.init(url: "https://cmux.com/b", background: true))])
        #expect(String(describing: type(of: surface.view)).hasPrefix("NSHostingView"))
    }

    @Test func aSwiftUIHelperHostsItsViewSizedByThePane() {
        let helper = RemoteLayerHelper(name: "swiftui-link-test", rootView: Text("Hi"))
        #expect(String(describing: type(of: helper.view)).hasPrefix("NSHostingView"))
    }
}
