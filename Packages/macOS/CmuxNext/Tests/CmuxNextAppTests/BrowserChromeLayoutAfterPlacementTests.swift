import AppKit
@testable import CmuxNextApp
@testable import CmuxNextBrowser
@testable import CmuxNextBrowserHost
import CmuxNextDesign
@testable import CmuxNextTabs
import CmuxNextTestSupport
import Testing

/// The browser's toolbar sat at the bottom of its pane, the page area empty above it (Aziz 2026-12-21: a
/// `file://` report opened beside a chat's terminal). However the pane gets its size, the toolbar is at the
/// top and the page fills the rest.
@MainActor @Suite(.serialized, .closesItsWindows) struct BrowserChromeLayoutAfterPlacementTests {
    static let paneFrame = NSRect(x: 450, y: 0, width: 450, height: 600)

    final class Bench {
        let window: NSWindow
        let root = NSView(frame: NSRect(x: 0, y: 0, width: 900, height: 600))
        let pane = PaneContentView(stripModel: TabStripModel(tabs: [TabItem(id: TabID("browser"), title: "Report")]),
                                   reveal: LaunchReveal(deadline: .zero))
        let page: WebKitTab
        let chrome: BrowserChromeView

        init(projected: CGSize?) {
            window = NSWindow(contentRect: root.frame, styleMask: [.titled], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.contentView = root
            pane.barPosition = .top
            pane.barOrder = .aboveToolbar
            pane.toolbarPosition = .top
            pane.frame = .zero
            pane.contentHost.frame = .zero
            pane.projectedContentSize = { projected }
            page = WebKitEngine(fileInput: NoFileInput(), stores: .inMemory()).makeWebKitTab()
            chrome = BrowserChromeView(tab: page)
        }

        var finalContent: CGSize { CGSize(width: paneFrame.width, height: paneFrame.height - pane.stripHeight) }

        func tearDown() {
            chrome.closePopupPanels()
            window.orderOut(nil)
            window.close()
            page.close()
        }

        func check(_ name: String, sourceLocation: SourceLocation = #_sourceLocation) {
            let toolbar = chrome.convert(chrome.toolbar.bounds, from: chrome.toolbar)
            let area = chrome.convert(chrome.contentContainer.bounds, from: chrome.contentContainer)
            print("OMNIBAR \(name): host=\(pane.contentHost.frame) chrome=\(chrome.frame) toolbar=\(toolbar) page=\(area) pageView=\(page.contentView.frame)")
            #expect(chrome.frame.size == pane.contentHost.bounds.size, "\(name): the chrome fills the content area", sourceLocation: sourceLocation)
            #expect(abs(toolbar.maxY - chrome.bounds.maxY) <= 1, "\(name): the toolbar is at the top", sourceLocation: sourceLocation)
            #expect(area.height > chrome.bounds.height - toolbar.height - 60, "\(name): the page fills the rest", sourceLocation: sourceLocation)
            #expect(abs(page.contentView.frame.height - area.height) <= 1, "\(name): the page view fills the page area", sourceLocation: sourceLocation)
        }
    }

    enum Projection: String, CaseIterable { case none, exact, narrower, taller }
    enum Path: String, CaseIterable { case detached, inWindow, laidOutAtZero, hiddenParent, reveal, revealHidden }

    @Test(arguments: Projection.allCases, Path.allCases)
    func aBrowserShownBeforeItsPaneIsPlacedHasItsToolbarOnTop(_ projection: Projection, _ path: Path) {
        let strip = PaneChromeMetrics.current.resolvedStripHeight(scale: 2)
        let exact = CGSize(width: Self.paneFrame.width, height: Self.paneFrame.height - strip)
        let projected: CGSize? = switch projection {
        case .none: nil
        case .exact: exact
        case .narrower: CGSize(width: exact.width / 2, height: exact.height)
        case .taller: CGSize(width: exact.width, height: exact.height + strip)
        }
        let bench = Bench(projected: projected)
        defer { bench.tearDown() }
        let parent = NSView(frame: bench.root.bounds)
        bench.root.addSubview(parent)
        bench.window.orderFrontRegardless()
        if path == .hiddenParent || path == .revealHidden { parent.isHidden = true }
        if path != .detached { parent.addSubview(bench.pane) }
        bench.pane.show(bench.chrome)
        if path == .laidOutAtZero { bench.window.layoutIfNeeded() }
        if path == .detached { parent.addSubview(bench.pane) }
        if path == .reveal || path == .revealHidden {
            bench.pane.prepareForReveal(targetRect: Self.paneFrame, scale: 2)
        } else {
            bench.pane.frame = Self.paneFrame
        }
        parent.isHidden = false
        bench.window.layoutIfNeeded()
        bench.check("\(projection.rawValue)/\(path.rawValue)")
        // At rest: a later pass keeps it.
        bench.pane.needsLayout = true
        bench.window.layoutIfNeeded()
        bench.check("\(projection.rawValue)/\(path.rawValue)/again")
        bench.pane.setFrameSize(NSSize(width: 380, height: 420))
        bench.window.layoutIfNeeded()
        bench.check("\(projection.rawValue)/\(path.rawValue)/resized")
    }

    @Test(arguments: [false, true])
    func aBrowserAnAgentDroveOffScreenComesBackWithItsToolbarOnTop(_ suspendedFirst: Bool) {
        let bench = Bench(projected: nil)
        defer { bench.tearDown() }
        let parent = NSView(frame: bench.root.bounds)
        bench.root.addSubview(parent)
        parent.addSubview(bench.pane)
        bench.window.orderFrontRegardless()
        bench.pane.frame = Self.paneFrame
        bench.pane.show(bench.chrome)
        bench.window.layoutIfNeeded()
        parent.isHidden = true
        let renders = AgentRenderWindows(windowDraws: { _ in true }, idleTimeout: nil)
        #expect(renders.keepRendering(tabID: "t", chrome: bench.chrome, webView: nil))
        if suspendedFirst { renders.suspend(tabID: "t") }
        bench.pane.prepareForReveal(targetRect: Self.paneFrame, scale: 2)
        parent.isHidden = false
        bench.window.layoutIfNeeded()
        bench.check("agent/\(suspendedFirst)")
        renders.release(tabID: "t")
        bench.window.layoutIfNeeded()
        bench.check("agent/\(suspendedFirst)/released")
    }
}
