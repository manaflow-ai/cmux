import AppKit
@testable import CmuxNextRemoteLayerPane
import CmuxRemoteLayerWire
import Testing

/// A helper's links open in cmux (`link.open`): cmux says it opens them in `hello`, and passes a web link on as a
/// link clicked in the helper's pane; any other scheme is skipped.
@MainActor @Suite(.serialized)
struct RemoteLayerPaneLinkTests {
    typealias Stand = RemoteLayerPaneSessionTests

    @Test func aHelpersWebLinkOpensAsALinkClickedInItsPane() async throws {
        let launcher = Stand.StandInLauncher()
        let session = RemoteLayerPaneSession(source: Stand.source, launcher: launcher)
        var opened: [(URL, Bool, NSView)] = []
        session.onOpenLink = { opened.append(($0, $1, $2)) }
        let window = Stand.host(session)
        defer { window.close() }
        try await Stand.until { launcher.helpers.count == 1 }
        let helper = try #require(launcher.helpers.first)
        try await Stand.until { helper.messages.contains { $0.type == "hello" } }
        guard case .hello(let hello) = try #require(helper.messages.first(where: { $0.type == "hello" })) else { return }
        #expect(hello.links == true)

        helper.send(.ready(.init(pid: 42, name: "Links")))
        helper.send(.openLink(.init(url: "javascript:alert(1)")))
        helper.send(.openLink(.init(url: "file:///etc/hosts")))
        helper.send(.openLink(.init(url: "mailto:someone@example.com")))
        helper.send(.openLink(.init(url: "https://cmux.com/docs")))
        helper.send(.openLink(.init(url: "http://localhost:3000/a?b=1", background: true)))
        try await Stand.until { opened.count == 2 }
        try await Task.sleep(for: .milliseconds(100)) // test: anything else sent would have arrived by now
        #expect(opened.map(\.0.absoluteString) == ["https://cmux.com/docs", "http://localhost:3000/a?b=1"])
        #expect(opened.map(\.1) == [false, true])
        #expect(opened.allSatisfy { $0.2 === session.view })
    }
}
