#if os(iOS)
import CmuxMobileArtifacts
import CmuxMobileDiff
import CmuxMobileMarkdown
import CmuxMobileModel
import Foundation
import Testing
import UIKit
@testable import CmuxMobileAgentChat

/// Regression tests for manaflow-ai/cmux#69228: tapping links in agent chats on iOS
/// did nothing for web/external links because `ChatTranscriptList` invoked a standalone
/// `OpenURLAction { ... return .systemAction }` directly from UIKit, where `.systemAction`
/// is a silent no-op.
@MainActor
@Suite(.serialized)
struct ChatLinkRouterTests {
    final class SilentSource: AgentSessionSource {
        let summary = AgentSessionSummary(
            id: "s-links", name: "Links", harness: "claude", agentName: "Claude",
            cwd: "/Users/me/cmux", workspaceTitle: "cmux", macName: "Mac"
        )
        func events() -> AsyncStream<AgentSessionEvent> { AsyncStream { _ in } }
        func send(_ intent: AgentClientIntent) {}
    }

    @Test func routesWebSystemCmuxFileAndUnsafeLinks() throws {
        var cmuxOpened: [URL] = []
        var filesOpened: [(String, Int?)] = []
        var externalOpened: [URL] = []

        func route(_ raw: String) throws -> ChatLinkRouter.Outcome {
            let url = try #require(URL(string: raw))
            return ChatLinkRouter.open(
                url,
                openCmux: { u in
                    guard CmuxLink(url: u) != nil else { return false }
                    cmuxOpened.append(u)
                    return true
                },
                openFile: { path, line in filesOpened.append((path, line)) },
                openExternal: { externalOpened.append($0) }
            )
        }

        // GitHub universal link and general web/system schemes open externally via UIApplication.shared.open.
        let gh = "https://github.com/manaflow-ai/cmux/issues/69228"
        #expect(try route(gh) == .external)
        #expect(try route("http://example.com/docs") == .external)
        #expect(try route("mailto:support@cmux.dev") == .external)
        #expect(try route("tel:+15551234567") == .external)
        #expect(externalOpened.map(\.absoluteString) == [gh, "http://example.com/docs", "mailto:support@cmux.dev", "tel:+15551234567"])

        // cmux:// deep links and cmux universal links route in-app, never externally.
        let tab = "cmux://tab/tab_0123456789abcdef0123456789abcdef"
        #expect(try route(tab) == .cmux)
        #expect(cmuxOpened.map(\.absoluteString) == [tab])
        #expect(externalOpened.count == 4)

        // File links open the in-app file preview, never externally.
        #expect(try route("Sources/App/main.swift:42") == .file(reference: "Sources/App/main.swift", line: 42))
        #expect(try route("file:///tmp/notes.md#L10") == .file(reference: "/tmp/notes.md", line: 10))
        #expect(filesOpened.count == 2)
        #expect(externalOpened.count == 4)

        // In-page anchors, unsafe schemes, and unrecognized cmux:// links are ignored.
        #expect(try route("#section") == .ignored)
        #expect(try route("javascript:alert(1)") == .ignored)
        #expect(try route("data:text/html,hi") == .ignored)
        #expect(try route("cmux://unknown/target") == .ignored)
        #expect(externalOpened.count == 4)
        #expect(filesOpened.count == 2)
        #expect(cmuxOpened.count == 1)
    }

    /// End-to-end regression test: a native cell configured via `ChatRowContext` (as both
    /// `AgentChatTranscript` and `SubagentTranscriptHost` do) must actually hand an `https://`
    /// link to `UIApplication.shared.open` (`ChatLinkRouter.externalOpener`), route `cmux://`
    /// through `CmuxLinkOpener.shared`, and route file links through `context.openFile`.
    /// Before #69228's fix, `context.openURL(httpsURL)` returned `.systemAction` on a standalone
    /// `OpenURLAction` and did nothing.
    @Test func chatRowContextOpensExternalCmuxAndFileLinksFromNativeAndSwiftUIPaths() throws {
        let previousExternal = ChatLinkRouter.externalOpener
        let previousCmuxHandler = CmuxLinkOpener.shared.handler
        defer {
            ChatLinkRouter.externalOpener = previousExternal
            CmuxLinkOpener.shared.handler = previousCmuxHandler
        }

        var externalOpened: [URL] = []
        var cmuxOpened: [CmuxLink] = []
        var filesOpened: [(String, Int?)] = []
        ChatLinkRouter.externalOpener = { externalOpened.append($0) }
        CmuxLinkOpener.shared.handler = { cmuxOpened.append($0) }

        let store = AgentChatStore(source: SilentSource())
        let context = ChatRowContext(store: store, surface: AgentChatSurface())
        context.openFile = OpenFileAction { path, line in filesOpened.append((path, line)) }

        let ghURL = try #require(URL(string: "https://github.com/manaflow-ai/cmux/issues/69228"))
        let tabURL = try #require(URL(string: "cmux://tab/tab_0123456789abcdef0123456789abcdef"))
        let fileURL = try #require(URL(string: "Sources/App/main.swift:18"))

        // Native cell path (`actions.openLink = { url in context.open(url) }`)
        #expect(context.open(ghURL) == .external)
        #expect(context.open(tabURL) == .cmux)
        #expect(context.open(fileURL) == .file(reference: "Sources/App/main.swift", line: 18))

        // SwiftUI `@Environment(\.openURL)` path (`context.openURL(url)`)
        context.openURL(ghURL)

        #expect(externalOpened == [ghURL, ghURL])
        #expect(cmuxOpened.count == 1)
        #expect(filesOpened.count == 1)
        #expect(filesOpened[0].0 == "Sources/App/main.swift")
        #expect(filesOpened[0].1 == 18)
    }

    @Test func inlineCodeCmuxLinksAreTappableInNativeMarkdown() throws {
        let tab = "cmux://tab/tab_0123456789abcdef0123456789abcdef"
        let text = ChatInlineText.make("Open `\(tab)` now.", font: .preferredFont(forTextStyle: .body), color: .label)
        var found: [URL] = []
        text.enumerateAttribute(NativeMarkdownLayout.linkKey, in: NSRange(location: 0, length: text.length)) { value, _, _ in
            if let url = value as? URL { found.append(url) }
        }
        #expect(found.map(\.absoluteString) == [tab])
    }
}
#endif
