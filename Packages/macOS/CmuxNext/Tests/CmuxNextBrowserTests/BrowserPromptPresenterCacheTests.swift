import AppKit
@testable import CmuxNextBrowser
import CmuxNextBrowserCore
import Testing

@MainActor @Suite(.serialized) struct BrowserPromptPresenterCacheTests {
    @Test func skipsContainerLayoutWhenPromptBarIsHiddenOrAbsent() {
        _ = NSApplication.shared
        let tab = MockBrowserEngine().makeMockTab(BrowserTabConfiguration(initialURL: nil))
        let container = NSView(frame: NSRect(x: 0, y: 0, width: 640, height: 480))
        tab.contentView.frame = container.bounds
        container.addSubview(tab.contentView)

        let presenter = BrowserPromptPresenter(tab: tab, container: container)
        defer { presenter.stop() }

        #expect(presenter.layoutPassCount == 0)
        #expect(tab.occlusionRects.isEmpty)

        // Repeated render passes with no visible prompt bar must not trigger container layout.
        presenter.render()
        presenter.render()
        #expect(presenter.layoutPassCount == 0)
        #expect(tab.occlusionRects.isEmpty)

        // Showing a bar-backed permission prompt lays out and records occlusion.
        tab.enqueuePrompt(.permission(.camera), origin: "https://example.com") { _ in }
        presenter.render()
        #expect(presenter.isShowing)
        #expect(presenter.layoutPassCount == 1)
        #expect(!tab.occlusionRects.isEmpty)

        // Dismissing the prompt clears occlusion without running another container layout pass.
        tab.pendingPrompts.first?.respond(.cancel)
        presenter.render()
        #expect(!presenter.isShowing)
        #expect(tab.occlusionRects.isEmpty)
        #expect(presenter.layoutPassCount == 1)
    }
}
