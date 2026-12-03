import AppKit
@testable import CmuxNextApp
import CmuxNextBrowser
@testable import CmuxNextDaemon
import CmuxNextTabs
import Observation
import Testing

/// In-tree pages: a page the fork refused twice falls back to its own window (`CEFInTreeHosting.fellBack`) and is
/// focused like a child-window page (`ChildPageFocus`). When focus then moves to an in-tree page, the fallen-back page
/// must lose focus: the applier's in-tree arm granted the new page and left the old one focused, so its window could
/// stay key while the in-tree page held the grant. Runs the real pane, focus coordinator and effect applier; only the
/// pages and the key-window source are doubles.
@MainActor
@Suite(.serialized, .timeLimit(.minutes(2)), .enabled(if: SameTreeDaemonBinary.url != nil, "needs the same-tree cmux-tui"))
struct InTreeFocusBlursFallenBackPageTests {
    @Test func focusMovingToAnInTreePageBlursAFallenBackPage() async throws {
        try await PinnedPageTests.withApp { services, connection in
            let controller = try #require(services.windows.active)
            let content = try #require(controller.workspaceContent)
            let pane = try #require(content.focusedPane)
            let previousKeySource = services.keyWindowSource
            services.keyWindowSource = { nil }
            defer { services.keyWindowSource = previousKeySource }

            // On the main actor like the test: a local async function in the body closure is not isolated otherwise.
            @MainActor func page(_ presentation: BrowserPresentation) async throws -> (String, FakePage) {
                let created = try await connection.newFrontendBrowserTab(url: "about:blank", engine: .webkit, in: pane.pane.handle, activate: false)
                try await PinnedPageTests.until({ services.daemon.store.tab(surface: created.surface) != nil })
                let browser = try #require(services.daemon.store.tab(surface: created.surface)?.id)
                try await PinnedPageTests.until({ pane.pane.tabs.contains { $0.id == browser } })
                try #require(services.cache.existingBrowser(browser) == nil, "the unselected tab already made its page")
                let page = FakePage(configuration: BrowserTabConfiguration(id: BrowserTabID(rawValue: browser)), presentation: presentation)
                services.cache.install(page, for: browser)
                return (browser, page)
            }
            let (fallenBackID, fallenBack) = try await page(.childWindow)
            let (inTreeID, inTree) = try await page(.inTree)

            pane.select(TabID(fallenBackID))
            PaneHandlers.focus(pane.layoutPaneID, in: content)
            try await PinnedPageTests.until({
                controller.focus.state.resolved == .browserPage(pane: pane.paneKey, tab: fallenBackID)
                    && controller.focusApplier.focusedChildWindowPageID == fallenBackID && fallenBack.focusGrants > 0
            }, report: { "SETUP: the fallen-back page was never presented and focused" })
            let blurs = fallenBack.focusBlurs

            pane.select(TabID(inTreeID))
            PaneHandlers.focus(pane.layoutPaneID, in: content)
            try await PinnedPageTests.until({
                controller.focus.state.resolved == .browserPage(pane: pane.paneKey, tab: inTreeID) && inTree.focusGrants > 0
            }, report: { "SETUP: the in-tree page was never presented and granted" })
            #expect(fallenBack.focusBlurs == blurs + 1, "the fallen-back page kept focus while the in-tree page took the grant")
            #expect(controller.focusApplier.focusedChildWindowPageID == nil, "the applier still records the fallen-back page as focused")
        }
    }

    /// The other way: focus moves from an in-tree page to a page that fell back to its own window. The in-tree page's
    /// kept focus ask goes (`dropInTreeFocusAsk`), or it would take focus back when it next shows while the fallen-back
    /// page has it. The child-window arm left it.
    @Test func focusMovingToAFallenBackPageDropsTheInTreePagesAsk() async throws {
        try await PinnedPageTests.withApp { services, connection in
            let controller = try #require(services.windows.active)
            let content = try #require(controller.workspaceContent)
            let pane = try #require(content.focusedPane)
            let previousKeySource = services.keyWindowSource
            services.keyWindowSource = { nil }
            defer { services.keyWindowSource = previousKeySource }

            // On the main actor like the test: a local async function in the body closure is not isolated otherwise.
            @MainActor func page(_ presentation: BrowserPresentation) async throws -> (String, FakePage) {
                let created = try await connection.newFrontendBrowserTab(url: "about:blank", engine: .webkit, in: pane.pane.handle, activate: false)
                try await PinnedPageTests.until({ services.daemon.store.tab(surface: created.surface) != nil })
                let browser = try #require(services.daemon.store.tab(surface: created.surface)?.id)
                try await PinnedPageTests.until({ pane.pane.tabs.contains { $0.id == browser } })
                try #require(services.cache.existingBrowser(browser) == nil, "the unselected tab already made its page")
                let page = FakePage(configuration: BrowserTabConfiguration(id: BrowserTabID(rawValue: browser)), presentation: presentation)
                services.cache.install(page, for: browser)
                return (browser, page)
            }
            let (inTreeID, inTree) = try await page(.inTree)
            let (fallenBackID, fallenBack) = try await page(.childWindow)

            pane.select(TabID(inTreeID))
            PaneHandlers.focus(pane.layoutPaneID, in: content)
            try await PinnedPageTests.until({
                controller.focus.state.resolved == .browserPage(pane: pane.paneKey, tab: inTreeID) && inTree.focusGrants > 0
                    && controller.focusApplier.focusedInTreePageID == inTreeID
            }, report: { "SETUP: the in-tree page was never presented and granted" })

            pane.select(TabID(fallenBackID))
            PaneHandlers.focus(pane.layoutPaneID, in: content)
            try await PinnedPageTests.until({
                controller.focus.state.resolved == .browserPage(pane: pane.paneKey, tab: fallenBackID)
                    && controller.focusApplier.focusedChildWindowPageID == fallenBackID && fallenBack.focusGrants > 0
            }, report: { "SETUP: the fallen-back page was never presented and focused" })
            #expect(controller.focusApplier.focusedInTreePageID == nil,
                    "the in-tree page kept its focus ask while the fallen-back page took focus")
        }
    }

    /// MockBrowserTab is in-view: forward its engine behavior and present it as `presentation`, so focus goes through
    /// FocusEffectApplier's Chromium arms (child window, in tree).
    @Observable @MainActor fileprivate final class FakePage: BrowserTab {
        private let backing: MockBrowserTab
        private let shownAs: BrowserPresentation
        @ObservationIgnored private(set) var focusGrants = 0
        @ObservationIgnored private(set) var focusBlurs = 0

        init(configuration: BrowserTabConfiguration, presentation: BrowserPresentation) {
            backing = MockBrowserEngine(kind: .cef).makeMockTab(configuration)
            shownAs = presentation
        }

        var id: BrowserTabID { backing.id }
        var engineKind: BrowserEngineKind { .cef }
        var profileID: BrowserProfileID { backing.profileID }
        var presentation: BrowserPresentation { shownAs }
        var contentView: NSView { backing.contentView }
        var state: BrowserTabState { backing.state }
        var favicon: NSImage? { backing.favicon }
        var pendingPrompts: [BrowserPrompt] { backing.pendingPrompts }
        var linkStatus: String? { backing.linkStatus }
        var delegate: (any BrowserTabDelegate)? {
            get { backing.delegate }
            set { backing.delegate = newValue }
        }
        var keyRouter: (any BrowserKeyRouting)? {
            get { backing.keyRouter }
            set { backing.keyRouter = newValue }
        }

        func load(_ url: URL) { backing.load(url) }
        func goBack() { backing.goBack() }
        func goForward() { backing.goForward() }
        func reload() { backing.reload() }
        func stop() { backing.stop() }
        func setFocused(_ focused: Bool) {
            backing.setFocused(focused)
            if focused { focusGrants += 1 } else { focusBlurs += 1 }
        }
        func setContentVisible(_ visible: Bool) { backing.setContentVisible(visible) }
        func snapshot() async throws -> CGImage { try await backing.snapshot() }
        func evaluate(_ script: String, world: BrowserScriptWorld, gesture: BrowserScriptGesture) async throws -> BrowserJSValue {
            try await backing.evaluate(script, world: world, gesture: gesture)
        }
        func find(_ text: String, direction: BrowserFindDirection, caseSensitive: Bool) async -> BrowserFindResult {
            await backing.find(text, direction: direction, caseSensitive: caseSensitive)
        }
        func clearFind() { backing.clearFind() }
        func setZoom(_ zoom: Double) { backing.setZoom(zoom) }
        func exitContentFullscreen() { backing.exitContentFullscreen() }
        func showDevTools() { backing.showDevTools() }
        func close() { backing.close() }
    }
}
