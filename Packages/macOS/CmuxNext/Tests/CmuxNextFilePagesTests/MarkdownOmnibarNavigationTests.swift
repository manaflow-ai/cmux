import CmuxNextFiles
@testable import CmuxNextFilePages
import AppKit
@testable import CmuxNextBrowser
import CmuxNextDesign
import CmuxNextPages
import CmuxNextSettings
import CmuxNextTestSupport
import Foundation
import Testing

/// The Markdown tab's omnibar is the browser's row with Back, Forward and Reload
/// (plans/cmux-next/markdown-omnibar-DESIGN.md section 2b): the page's history message reaches the
/// host, the buttons follow it, and each button runs its action on the tab.
@MainActor @Suite(.closesItsWindows) struct MarkdownOmnibarNavigationTests {
    private final class Host: FilePageHosting {
        var history: [(canBack: Bool, canForward: Bool)] = []
        var showsOmnibar: Bool { true }
        var roots: FileWorkspaceRoots { FileWorkspaceRoots(folders: []) }
        var remoteImages: Bool { false }
        func recents() -> JSONValue { ["items": []] }
        func record(_ url: URL) {}
        func chooseFile(start: URL?) async -> URL? { nil }
        func look() -> JSONValue { .object([:]) }
        func listenLook(_ onLook: @escaping @MainActor (JSONValue) -> Void) -> () -> Void { {} }
        func setPreference(key: String, value: JSONValue, by writer: SettingWriter) async throws {}
        func opened(_ url: URL) {}
        func openExternal(_ url: URL) {}
        func openFile(_ url: URL) {}
        func openAppLink(_ url: URL) -> Bool { false }
        func isRecent(_ path: String) -> Bool { false }
        func confirmOpen(_ url: URL, userGesture: Bool) async -> Bool { false }
        func edited(_ url: URL, text: String, baseHash: String?, writable: Bool) -> RecoveryDraftAcceptance { .kept }
        func saved(_ url: URL, hash: String) {}
        func historyChanged(canBack: Bool, canForward: Bool) { history.append((canBack, canForward)) }
    }

    private final class NoImages: RemoteImageFetching {
        func fetch(_ url: URL) async -> PageResource? { nil }
    }

    @Test func thePagesHistoryMessageReachesTheHost() async throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: "md-nav-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let url = folder.appending(path: "a.md")
        try Data("# A\n".utf8).write(to: url)
        let host = Host()
        let provider = FilePageProvider(kind: .markdown, file: url, host: host, libraries: nil, images: NoImages())
        defer { provider.close() }
        let context = PageCallContext(page: FilePageKind.markdown.namespace)
        _ = try await provider.call("cmux.markdown.history", params: ["canBack": true, "canForward": false], context: context)
        _ = try await provider.call("cmux.markdown.history", params: ["canBack": false, "canForward": true], context: context)
        #expect(host.history.map(\.canBack) == [true, false])
        #expect(host.history.map(\.canForward) == [false, true])
    }

    @Test func theButtonsFollowTheHistoryAndRunTheTabsActions() throws {
        var ran: [String] = []
        let actions = MarkdownOmnibarActions(
            open: { _, _ in }, returnFocus: {}, liveLink: { _ in nil }, openInBrowser: { _ in },
            back: { ran.append("back") }, forward: { ran.append("forward") }, reload: { ran.append("reload") })
        let bar = MarkdownOmnibarBar(suggestionEngine: OmniboxSuggestionEngine(), actions: actions)
        let back = try #require(bar.toolbar.backButton)
        let forward = try #require(bar.toolbar.forwardButton)
        let reload = try #require(bar.toolbar.reloadButton)

        // The empty state: nothing to go back to, nothing to reload.
        #expect(!back.isEnabled && !forward.isEnabled && !reload.isEnabled)

        bar.show(URL(fileURLWithPath: "/tmp/a.md"))
        #expect(reload.isEnabled)
        #expect(!back.isEnabled && !forward.isEnabled)

        bar.setHistory(canBack: true, canForward: false)
        #expect(back.isEnabled && !forward.isEnabled)
        bar.setHistory(canBack: false, canForward: true)
        #expect(!back.isEnabled && forward.isEnabled)

        bar.setHistory(canBack: true, canForward: true)
        back.performClick(nil)
        forward.performClick(nil)
        reload.performClick(nil)
        #expect(ran == ["back", "forward", "reload"])
    }

    /// Lucas 2026-12-05, of the repo chip at the bar's end ("cmux · main ?"): "for files in the omnibar we should not
    /// display this". The file's git place stays in the Share menu.
    @Test func theBarShowsNoRepoChip() async throws {
        let bar = MarkdownOmnibarBar(suggestionEngine: OmniboxSuggestionEngine(), actions: MarkdownOmnibarActions(
            open: { _, _ in }, returnFocus: {}, liveLink: { _ in nil }, openInBrowser: { _ in },
            back: {}, forward: {}, reload: {}))
        bar.show(URL(fileURLWithPath: #filePath)) // a file in a git checkout, where the tests run in one
        for _ in 0..<200 where bar.location == nil { try await Task.sleep(for: .milliseconds(25)) }
        #expect(bar.location != nil, "git answered")
        let chip = try #require(bar.toolbar.addressBar.badges.arrangedSubviews.first { $0 is MachineBadgeView })
        #expect(chip.isHidden)
        #expect(bar.toolbar.addressBar.machineBadgeMenu == nil)
    }

    @Test func theRowIsTheBrowserToolbarsHeight() {
        let bar = MarkdownOmnibarBar(suggestionEngine: OmniboxSuggestionEngine(), actions: MarkdownOmnibarActions(
            open: { _, _ in }, returnFocus: {}, liveLink: { _ in nil }, openInBrowser: { _ in },
            back: {}, forward: {}, reload: {}))
        // In a window, as in the app: the row is on the window's pixel grid. With no window AppKit fits a half-point row
        // (Compact's 30.5 pt) to whole points.
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 600, height: 200), styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        window.contentView?.addSubview(bar)
        #expect(bar.toolbar.preferredHeight == OmnibarStyle.toolbarHeight(scale: window.backingScaleFactor))
        // The row sizes the bar (its intrinsic height), so a density change resizes the Markdown tab's row too.
        #expect(bar.fittingSize.height == bar.toolbar.preferredHeight)
    }

    /// The settings rows and the omnibar clamp `browser.omnibar.height` and `fontSize` to the same ranges.
    @Test func theOmnibarSizeRangesMatchTheSettingsRows() {
        #expect(BrowserOmnibarSetting.heightRange == OmnibarMetrics.heightRange)
        #expect(BrowserOmnibarSetting.fontSizeRange == OmnibarMetrics.fontSizeRange)
    }
}
