#if DEBUG
import AppKit
import CmuxNextDesign
import CmuxNextPages
import CmuxNextPagesTestSupport
import CmuxNextTestSupport
import Foundation
import Testing
import WebKit
@testable import CmuxNextAgentPane

/// Guards for CMUX-2279 & CMUX-2247 native paths:
/// - Early prerendered `#nt-boot` paint reveals cold New Tab without prematurely triggering full spare snapshots.
/// - Synchronous 1pt Chromium frame band (`engineDecision.engine == .cef`) prevents 1pt cold-open vertical jump.
/// - `AgentPanePageHost` initial document script uses `__cmuxBecameChat` so untouched New Tab reloads keep sync context.
/// - `AgentPaneNewTabPrefetch.cancel()` restores `parking.bounds.size` to `full`, and `AgentPaneSpareReturns.dropAll` drains returns.
@Suite(.serialized, .closesItsWindows)
@MainActor
struct NewTabInstantBootAndMicroShiftTests {
    private actor NoHost: AgentPaneHostProviding {
        func handshake(sessionId: String?) async throws -> AgentPaneHandshake { throw AgentPaneHostError.daemonStopped }
    }

    @Test func earlyBootPaintRevealsColdNewTabWithoutTriggeringFullSparePaint() async throws {
        var newTab = AgentPaneNewTab(kind: .agent)
        newTab.inputToken = "tok-boot"
        let model = AgentPaneModel(host: NoHost(), newTab: newTab)
        let file = try #require(AgentPageTestRoot.page)
        let view = try #require(AgentPaneView(model: model, source: .bundled(file), pageHost: false, testRoot: true))
        defer { view.close() }
        var bootReveals = 0
        var fullPaints = 0
        var firstPaintGatedReveals = 0
        var inputReadyTokens: [String] = []
        model.whenBootOrPainted { bootReveals += 1 }
        model.whenPainted { fullPaints += 1 }
        view.whenFirstPainted { firstPaintGatedReveals += 1 }
        model.onNewTabInputReady = { inputReadyTokens.append($0) }
        #expect(view.awaitsFirstPaint)

        _ = await model.respond(to: AgentPaneRequest(body: [
            "method": "newTab.inputReady",
            "params": ["token": "tok-boot"],
        ]))
        #expect(inputReadyTokens == ["tok-boot"])
        #expect(!model.userTouched)

        _ = await model.respond(to: AgentPaneRequest(body: [
            "method": "pane.painted",
            "params": ["newTabDrawn": true, "boot": true],
        ]))
        #expect(model.hasBootPainted)
        #expect(bootReveals == 1)
        #expect(firstPaintGatedReveals == 1, "PaneFirstPaintGated must release on cold New Tab boot paint")
        #expect(!view.awaitsFirstPaint)
        #expect(!model.hasPainted, "boot paint must not mark full hasPainted before hydrated NewTabScreen renders")
        #expect(fullPaints == 0)

        // Stale lazy-null report after boot paint must not regress or complete full paint.
        _ = await model.respond(to: AgentPaneRequest(body: [
            "method": "pane.painted",
            "params": ["newTabDrawn": false],
        ]))
        #expect(model.hasBootPainted)
        #expect(!model.hasPainted)
        #expect(fullPaints == 0)

        // Full hydrated paint completes `hasPainted` without double-firing boot waiters.
        _ = await model.respond(to: AgentPaneRequest(body: [
            "method": "pane.painted",
            "params": ["newTabDrawn": true],
        ]))
        #expect(model.hasPainted)
        #expect(fullPaints == 1)
        #expect(bootReveals == 1)
    }

    @Test func chromiumOnePointFrameBandIsAppliedSynchronouslyBeforeSessionAttaches() throws {
        let file = try #require(AgentPageTestRoot.page)
        let hosting = FakeChromiumHosting()
        let madeView = AgentPaneView(
            model: AgentPaneModel(host: NoHost(), newTab: AgentPaneNewTab(kind: .agent)),
            source: .bundled(file),
            pageHost: true,
            testRoot: true,
            chromium: hosting
        )
        let view = try #require(madeView)
        defer { view.close() }
        let page = try #require(view.page)
        try #require(page.engineDecision.engine == .cef, "setup: test page must choose Chromium")
        #expect(!page.showsChromium, "setup: chromiumSession has not attached yet in the initial synchronous turn")

        let bounds = NSRect(x: 0, y: 0, width: 800, height: 600)
        view.frame = bounds
        view.layoutSubtreeIfNeeded()

        let content = view.topBar.contentFrame(in: bounds)
        let expected = NSRect(
            x: content.minX,
            y: view.isFlipped ? content.minY - AgentPaneTopBar.chromiumFrameBand : content.minY,
            width: content.width,
            height: content.height + AgentPaneTopBar.chromiumFrameBand
        )
        #expect(view.topBar.pageFrame(in: bounds) == expected)
        #expect(page.frame == expected, "Chromium 1pt frame band must apply on initial layout before chromiumSession attaches")

        // Container top-constraint lift also reads `engineDecision.engine == .cef` synchronously.
        let host = NSView(frame: bounds)
        let containerModel = AgentPaneModel(host: NoHost())
        let madeContainerPage = AgentPanePageHost.makePage(
            root: file.deletingLastPathComponent(),
            testRoot: true,
            provider: AgentPageProvider { [weak containerModel] _ in containerModel },
            renderRate: .capped,
            chromium: hosting
        )
        let containerPage = try #require(madeContainerPage)
        defer { containerPage.close() }
        containerPage.translatesAutoresizingMaskIntoConstraints = false
        host.addSubview(containerPage)
        let topConstraint = containerPage.topAnchor.constraint(equalTo: host.topAnchor, constant: 0)
        topConstraint.isActive = true
        PageWebView.clipChromiumFrame(of: containerPage, in: host)
        #expect(topConstraint.constant == -PageWebView.chromiumFrameBand)
    }

    @Test func initialDocumentScriptUsesBecameChatGuardNotOneShotInitFlag() throws {
        let file = try #require(AgentPageTestRoot.page)
        let model = AgentPaneModel(host: NoHost(), newTab: AgentPaneNewTab(kind: .agent))
        let madePage = AgentPanePageHost.makePage(
            root: file.deletingLastPathComponent(),
            testRoot: true,
            provider: AgentPageProvider { [weak model] _ in model },
            renderRate: .capped,
            chromium: FakeChromiumHosting(),
            chatModel: model
        )
        let page = try #require(madePage)
        defer { page.close() }

        let script = try #require(page.initialDocumentScript?())
        #expect(script.contains("__cmuxBecameChat"))
        #expect(script.contains("window.__cmuxNewTabContext="))
        #expect(!script.contains("__cmuxInitNT"))
    }

    @Test func prefetchCancelRestoresFullParkingSize() throws {
        let file = try #require(AgentPageTestRoot.page)
        let view = try #require(AgentPaneView(
            model: AgentPaneModel(host: NoHost(), newTab: AgentPaneNewTab(kind: .agent)),
            source: .bundled(file),
            pageHost: false,
            testRoot: true
        ))
        defer { view.close() }

        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1000, height: 800), styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        let content = NSView(frame: NSRect(x: 0, y: 0, width: 1000, height: 800))
        window.contentView = content

        let parking = PageOffscreenParking()
        content.addSubview(parking)
        let full = CGSize(width: 1000, height: 800)
        let split = CGSize(width: 500, height: 800)
        parking.fit(to: full)
        parking.addSubview(view)

        let prefetch = AgentPaneNewTabPrefetch()
        let covers = AgentPaneSpareCovers()
        let frames = AgentPaneNewTabFrame()
        let appearance = view.effectiveAppearance.bestMatch(from: [.aqua, .darkAqua])

        prefetch.start(
            view: view,
            parking: parking,
            covers: covers,
            frames: frames,
            appearance: appearance,
            generation: frames.generation,
            full: full,
            plan: [split, full],
            valid: { true },
            finished: {}
        )
        #expect(parking.bounds.size == split, "setup: prefetch resized parking to split size")

        prefetch.cancel()
        #expect(!prefetch.active)
        #expect(parking.bounds.size == full, "cancel() must restore parking to full size, not leave it at split size")
    }

    @Test func spareReturnsDropAllRemovesAndClearsWaitingViews() throws {
        let file = try #require(AgentPageTestRoot.page)
        let view = try #require(AgentPaneView(
            model: AgentPaneModel(host: NoHost(), newTab: AgentPaneNewTab(kind: .agent)),
            source: .bundled(file),
            pageHost: false,
            testRoot: true
        ))

        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 800, height: 600), styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        let content = NSView(frame: NSRect(x: 0, y: 0, width: 800, height: 600))
        window.contentView = content
        let parking = PageOffscreenParking()
        content.addSubview(parking)
        content.addSubview(view)

        let returns = AgentPaneSpareReturns()
        #expect(returns.keep(view, in: parking, of: window))
        #expect(returns.holds(view))
        #expect(view.superview === parking)

        returns.dropAll(in: parking)
        #expect(!returns.holds(view))
        #expect(view.superview == nil)
    }

    @Test func strayBootPaintOnChatOrParkedSpareNeverMarksPaintedOrBootPainted() async {
        // Chat tab (`newTab == nil`): stray `pane.painted { boot: true }` must return early without marking painted.
        let chatModel = AgentPaneModel(host: NoHost())
        var chatPainted = 0
        chatModel.whenPainted { chatPainted += 1 }
        _ = await chatModel.respond(to: AgentPaneRequest(body: [
            "method": "pane.painted",
            "params": ["newTabDrawn": true, "boot": true],
        ]))
        #expect(!chatModel.hasPainted)
        #expect(!chatModel.hasBootPainted)
        #expect(chatPainted == 0)

        // Parked New Tab spare (`newTab.parked == true`): must NOT mark `hasBootPainted` or `hasPainted`.
        let parkedModel = AgentPaneModel(host: NoHost(), newTab: AgentPaneNewTab(kind: .agent).parkedSpare())
        var parkedBoot = 0
        parkedModel.whenBootOrPainted { parkedBoot += 1 }
        _ = await parkedModel.respond(to: AgentPaneRequest(body: [
            "method": "pane.painted",
            "params": ["newTabDrawn": true, "boot": true],
        ]))
        #expect(!parkedModel.hasPainted)
        #expect(!parkedModel.hasBootPainted)
        #expect(parkedBoot == 0)
    }

    @Test func legacyWebKitDocumentStartThemeIsSurfaceAwareAndRefreshedInPlace() throws {
        let file = try #require(AgentPageTestRoot.page)
        let model = AgentPaneModel(host: NoHost(), newTab: AgentPaneNewTab(kind: .agent))
        let view = try #require(AgentPaneView(model: model, source: .bundled(file), pageHost: false, testRoot: true))
        defer { view.close() }

        let controller = view.webView.configuration.userContentController
        let initialScripts = controller.userScripts.filter { $0.source.hasPrefix(AgentPaneTheme.legacyDocumentStartThemeMarker) }
        #expect(initialScripts.count == 1)
        let expectedNewTab = AgentPaneTheme.legacyDocumentStartThemeMarker + view.performWithTheme {
            AgentPaneTheme.webTheme(view.themeTokens, surface: .newTabPage, backgrounds: view.themeScope.surfaceBackgrounds).applyScript
        }
        #expect(initialScripts[0].source == expectedNewTab)

        // Transitioning from New Tab to chat and calling `applyTheme` must replace the tagged script in place.
        model.adoptSession("s-chat")
        view.applyTheme(force: true)
        let updatedScripts = controller.userScripts.filter { $0.source.hasPrefix(AgentPaneTheme.legacyDocumentStartThemeMarker) }
        #expect(updatedScripts.count == 1)
        let expectedChat = AgentPaneTheme.legacyDocumentStartThemeMarker + view.performWithTheme {
            AgentPaneTheme.webTheme(view.themeTokens, surface: .agentPane, backgrounds: view.themeScope.surfaceBackgrounds).applyScript
        }
        #expect(updatedScripts[0].source == expectedChat)
    }

    @Test func webKitPageHostInstallsInitialNewTabContextScriptAtDocumentStart() throws {
        let file = try #require(AgentPageTestRoot.page)
        let model = AgentPaneModel(host: NoHost(), newTab: AgentPaneNewTab(kind: .agent))
        let madePage = AgentPanePageHost.makePage(
            root: file.deletingLastPathComponent(),
            testRoot: true,
            provider: AgentPageProvider { [weak model] _ in model },
            renderRate: .capped,
            chromium: nil,
            chatModel: model
        )
        let page = try #require(madePage)
        defer { page.close() }

        let controller = page.webKitView.configuration.userContentController
        let injected = controller.userScripts.filter { $0.source.contains("window.__cmuxNewTabContext=") }
        #expect(injected.count == 1)
        #expect(injected[0].injectionTime == .atDocumentStart)
        #expect(injected[0].source.contains("__cmuxBecameChat"))
    }

    @Test func chromiumDocumentScriptsNeverDuplicateInitialNewTabContextWhenWebKitMaterialized() async throws {
        let file = try #require(AgentPageTestRoot.page)
        let model = AgentPaneModel(host: NoHost(), newTab: AgentPaneNewTab(kind: .agent))
        let hosting = FakeChromiumHosting()
        let madePage = AgentPanePageHost.makePage(
            root: file.deletingLastPathComponent(),
            testRoot: true,
            provider: AgentPageProvider { [weak model] _ in model },
            renderRate: .capped,
            chromium: hosting,
            chatModel: model
        )
        let page = try #require(madePage)
        defer { page.close() }
        // Force WebKit materialization while Chromium setup runs.
        _ = page.webKitView
        let setupScripts = hosting.made.first?.calls
            .filter { $0.method == "Page.addScriptToEvaluateOnNewDocument" }
            .compactMap { $0.params["source"] as? String }
            .filter { $0.contains("window.__cmuxNewTabContext=") } ?? []
        #expect(setupScripts.count <= 1)
    }
}
#endif
