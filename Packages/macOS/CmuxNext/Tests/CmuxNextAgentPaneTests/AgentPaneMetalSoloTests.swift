import AppKit
import CmuxMetalTranscript
import CmuxMetalTranscriptCore
import CmuxNextActions
import CmuxNextDesign
@testable import CmuxNextAgentPane
import Foundation
import Testing

#if DEBUG || CMUX_BENCH_HOOKS
/// Metal only (Aziz, dogfooding the `metal-transcript` build: "is there a way for me to only focus on metal"), at the
/// pane: the page keeps the pane's whole frame for its composer, the Metal transcript lies over everything above the
/// composer's stack at full width, and the page is told to hide its own transcript. Switch Metal Transcript Layout
/// flips a laid-out pane to side by side and back and keeps the pick in Debug Settings' file; with no pick, the
/// `metal-transcript` build opens in Metal only and every other build side by side.
@Suite("Metal transcript, Metal only", .serialized)
@MainActor
struct AgentPaneMetalSoloTests {
    private actor NoHost: AgentPaneHostProviding {
        func handshake(sessionId: String?) async throws -> AgentPaneHandshake { throw AgentPaneHostError.daemonStopped }
    }

    /// The pane is not flipped: y runs up from its foot, so over a 120 pt stack Metal starts at y 120.
    static let frame = NSRect(x: 0, y: 0, width: 800, height: 600)

    /// Debug Settings' store as a DEV launch has it: the layout registered, writing to its own file.
    static func store(file: URL) -> TunableStore {
        let store = TunableStore()
        store.register([AgentPaneMetalLayout.tunable.descriptor])
        store.activate(file: file, preloadedData: nil)
        return store
    }

    /// What a pane reads in a build that is (`prototype`) or is not the prototype's, with Debug Settings' `store`.
    static func picks(_ store: TunableStore, prototype: Bool = true) -> AgentPaneMetalPicks {
        AgentPaneMetalPicks(store: store, prototype: prototype)
    }

    /// A chat's pane with its Metal side on, reading `picks`, and every script it sends its page.
    static func pane(_ picks: AgentPaneMetalPicks) throws -> (AgentPaneView, AgentPaneMetalSide, scripts: () -> [String]) {
        let file = try #require(AgentPageTestRoot.page)
        let pane = try #require(AgentPaneView(model: AgentPaneModel(host: NoHost(), sessionId: "solo-\(UUID().uuidString)"),
                                              source: .bundled(file)))
        final class Scripts { var sent: [String] = [] }
        let scripts = Scripts()
        pane.evaluateScript = { scripts.sent.append($0) }
        let side = try #require(AgentPaneMetalSide.side(of: pane, create: true))
        side.on = true
        side.picks = picks
        return (pane, side, { scripts.sent })
    }

    /// What the page was last told about its transcript: `solo` (hidden) or `split` (shown).
    static func pageMark(_ pane: AgentPaneView, scripts: [String]) -> String? {
        if let page = pane.page { return page.liveDocumentAttributes[AgentPaneMetalSolo.attribute] }
        return scripts.last { $0.contains("data-\(AgentPaneMetalSolo.attribute)") }
            .map { $0.contains("'solo'") ? "solo" : $0.contains("'split'") ? "split" : "?" }
    }

    /// The room the chat keeps under its last row's buttons, to the end of what the Metal view scrolls.
    static func footRoom(_ side: AgentPaneMetalSide) throws -> CGFloat {
        let document = side.view.surface.document
        let last = document.laidBlock(try #require(document.blocks.indices.last)).block
        return last.height - (try #require(last.controls.map(\.rect.maxY).max()))
    }

    /// Rows this app cannot read are asked for again, and once the page gives them up the pane shows React's transcript, not the last
    /// rows that did read. Up to 65217beb such a post was answered as taken, and the chat stood still.
    @Test(.timeLimit(.minutes(1))) func aPageThatGivesUpHasItsTranscriptBack() async throws {
        let file = FileManager.default.temporaryDirectory.appending(path: "metal-solo-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: file) }
        let chat = try AgentPaneMetalPageReplay(nil, solo: Self.store(file: file))
        let row: [String: Any] = ["id": "reply", "v": 1, "k": "text", "seq": 1, "text": "Oak"]
        await chat.takes(try AgentPaneMetalPageReaderTests.whole([row, AgentPaneMetalPageReaderTests.end], session: chat.session, list: 1))
        #expect(chat.side.view.superview === chat.pane && Self.pageMark(chat.pane, scripts: []) == "solo")
        let later: [String: Any] = ["op": "splice", "at": 0, "remove": 1, "rows": [["id": "reply", "v": 2, "k": "of a later page"] as [String: Any]]]
        let asksAgain = await chat.post(try AgentPaneMetalStreamReplay.frame(["s": chat.session, "g": 1, "n": 1, "count": 2, "ops": [later]]))
        #expect(asksAgain == true && chat.side.on)
        _ = try await chat.pane.pageEvents?.call(AgentPageOps.namespace + "pane.metalRows", params: .object(["gaveUp": .bool(true)]),
                                                 context: AgentPaneMetalPageReplay.context)
        chat.layOut(Self.frame.size)
        #expect(!chat.side.on && chat.side.view.superview == nil && Self.pageMark(chat.pane, scripts: []) == "split")
    }

    /// Metal only: the page keeps the whole frame (its composer stays where it is), Metal covers all of it above the
    /// stack the page reported at full width, as native UI the page leaves to it, over the page in the pane, and the
    /// page hides its own transcript. A taller stack (a draft's new line) lays the pane out again, Metal's foot at its top.
    @Test func metalOnlyDrawsMetalAtFullWidthOverAHiddenReactTranscript() throws {
        let file = FileManager.default.temporaryDirectory.appending(path: "metal-solo-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: file) }
        let picks = Self.picks(Self.store(file: file))
        let (pane, side, scripts) = try Self.pane(picks)
        // The page's bottom stack: its top 120 CSS px above the page's foot, at zoom 1.
        pane.model.setToastAvoidance(AgentPaneSessionInfoOverlay(rect: CGRect(x: 0, y: 480, width: 800, height: 120), zoom: 1))
        let page = AgentPaneMetalSide.split(pane, Self.frame)

        #expect(picks.layout == .metalOnly)
        #expect(page == Self.frame, "the page lost width: its composer would move")
        #expect(side.view.frame == NSRect(x: 0, y: 120, width: 800, height: 480))
        #expect(side.view.superview === pane)
        let order = pane.subviews
        #expect((order.firstIndex(of: side.view) ?? -1) > (order.firstIndex(of: pane.pageContent) ?? Int.max),
                "Metal is under the page")
        #expect(Self.pageMark(pane, scripts: scripts()) == "solo", "React's transcript was not hidden")
        #expect(pane.metalNativeRects(in: pane.pageContent) == [pane.pageContent.convert(side.view.frame, from: pane)])

        // The draft grows: the stack's top rises 80 px; the pane lays out again before its next frame, and Metal's
        // foot follows it there.
        pane.needsLayout = false
        pane.model.setToastAvoidance(AgentPaneSessionInfoOverlay(rect: CGRect(x: 0, y: 400, width: 800, height: 200), zoom: 1))
        #expect(pane.needsLayout)
        #expect(AgentPaneMetalSide.split(pane, Self.frame) == Self.frame)
        #expect(side.view.frame == NSRect(x: 0, y: 200, width: 800, height: 400))

        // A page that has not reported its stack yet: Metal stops at the height the last report had, not the pane's foot.
        let (fresh, freshSide, _) = try Self.pane(picks)
        _ = AgentPaneMetalSide.split(fresh, Self.frame)
        #expect(freshSide.view.frame == NSRect(x: 0, y: 200, width: 800, height: 400))
    }

    /// The page's own menus and bars over the transcript are the page's: Metal draws nothing there, its page's window keeps
    /// those rects, and a click there is the page's (verify 768eb1fe: the find bar was all under Metal, and the first 9 px of
    /// the slash menu). They follow the page's reports, and none is left out once they close or side by side.
    @Test func whatThePageDrawsOverTheTranscriptShows() throws {
        let file = FileManager.default.temporaryDirectory.appending(path: "metal-solo-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: file) }
        let (pane, side, _) = try Self.pane(Self.picks(Self.store(file: file)))
        pane.model.setToastAvoidance(AgentPaneSessionInfoOverlay(rect: CGRect(x: 0, y: 480, width: 800, height: 120), zoom: 1))
        pane.pageContent.frame = AgentPaneMetalSide.split(pane, Self.frame)
        let page = pane.pageContent
        /// Whose page point (`x`, `y` from its top) is: the page's window keeps it, or Metal takes a click there.
        func owner(_ x: CGFloat, _ y: CGFloat) -> String {
            let point = NSPoint(x: x, y: Self.frame.height - y)
            let left = pane.metalNativeRects(in: page).contains { $0.contains(page.convert(point, from: pane)) }
            return (left ? "" : "page") + (side.view.hitTest(point) == nil ? "" : "metal")
        }
        #expect(owner(650, 27) == "metal")

        // The find bar at the top, and a menu that starts in the transcript and ends under the composer's top (y 480).
        pane.model.sessionInfo.updateOverlays([
            AgentPaneSessionInfoOverlay(rect: CGRect(x: 500, y: 10, width: 290, height: 34), radius: 17, zoom: 1),
            AgentPaneSessionInfoOverlay(rect: CGRect(x: 20, y: 300, width: 240, height: 240), radius: 12, zoom: 1),
        ])
        pane.applySessionInfoOverlays()
        #expect(owner(650, 27) == "page", "the find bar is under Metal")
        #expect([301, 479].map { owner(100, $0) } == ["page", "page"], "the menu is cut")
        #expect([owner(490, 27), owner(650, 50), owner(300, 400)] == ["metal", "metal", "metal"])
        #expect(side.view.layer?.mask != nil)

        pane.model.sessionInfo.updateOverlays([])
        pane.applySessionInfoOverlays()
        #expect([owner(650, 27), owner(100, 400)] == ["metal", "metal"])
        #expect(side.view.layer?.mask == nil)
    }

    /// A page that waits out of the window for its first frame leaves Metal's rect uncovered already, where it will be once
    /// the page is back: its window came back whole and showed its empty view over the transcript for a frame (verify on
    /// 26550e7, at every relaunch).
    @Test func aPageHeldOutOfTheWindowLeavesMetalsRectForItsReturn() throws {
        let file = FileManager.default.temporaryDirectory.appending(path: "metal-solo-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: file) }
        let picks = Self.picks(Self.store(file: file))
        let (pane, side, _) = try Self.pane(picks)
        pane.frame = Self.frame
        let home = pane.topBar.pageFrame(in: pane.bounds)
        pane.pageContent.frame = AgentPaneMetalSide.split(pane, home)
        let shown = pane.metalNativeRects(in: pane.pageContent)
        #expect(shown == [pane.pageContent.convert(side.view.frame, from: pane)])
        pane.holdsPageAway = true
        pane.pageContent.frame = pane.heldPageFrame(of: home)
        #expect(!pane.pageContent.frame.intersects(pane.bounds))
        #expect(pane.metalNativeRects(in: pane.pageContent) == shown)
    }

    /// A picture of the page has no transcript in it: the page hides its own under Metal. One that stands over the pane until
    /// the page draws (a relaunch's) leaves Metal's rect and the header's native tools in sight, and a new document's cover
    /// goes under Metal (verify on 768eb1fe, M4: a relaunch showed the transcript, then an empty one until the page painted).
    @Test func aPictureOfThePageLeavesTheTranscriptInSight() throws {
        let file = FileManager.default.temporaryDirectory.appending(path: "metal-solo-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: file) }
        let picks = Self.picks(Self.store(file: file))
        let (pane, side, _) = try Self.pane(picks)
        pane.frame = Self.frame
        let place = { pane.pageContent.frame = AgentPaneMetalSide.split(pane, pane.topBar.pageFrame(in: pane.bounds)) }
        place()
        pane.model.setToastAvoidance(AgentPaneSessionInfoOverlay(rect: CGRect(x: 0, y: 480, width: 800, height: 120), zoom: 1))
        place()
        // The pane in its pane's content area, whose picture lies over all of it.
        let area = NSView(frame: Self.frame)
        area.addSubview(pane)
        /// Whether the picture covers the pane at the header's tools, in the transcript, and at the composer.
        func covered() throws -> [Bool] {
            let picture = NSView(frame: area.bounds)
            picture.wantsLayer = true
            area.addSubview(picture)
            defer { picture.removeFromSuperview() }
            pane.keepNativeUI(over: picture)
            let shape = try #require(picture.layer?.mask as? CAShapeLayer).path
            return [CGPoint(x: 740, y: 580), CGPoint(x: 100, y: 300), CGPoint(x: 100, y: 60)].map { shape?.contains($0) == true }
        }
        pane.model.tabRow.holes = [CGRect(x: 680, y: 560, width: 120, height: 40)]
        // The tools lie over the transcript's top too: two places that overlap are both left.
        #expect(try covered() == [false, false, true])

        pane.model.markPainted()
        pane.pageRenderFailed()
        try #require(pane.documentCover.isShown)
        let order = [pane.pageContent, pane.documentCover.view, side.view].map { pane.subviews.firstIndex(of: $0) ?? -1 }
        #expect(order[0] >= 0 && order[0] < order[1] && order[1] < order[2], "\(order)")

        // Side by side the page has its transcript, and so has its picture.
        let registry = ActionRegistry(catalog: [])
        AgentPaneMetalLayoutAction(picks: picks).bind(into: registry)
        try #require(registry.perform(AgentPaneMetalLayoutAction.id, argument: "side-by-side"))
        place()
        #expect(try covered() == [false, true, true])
    }

    /// A tab opens over the stack it was closed with (a long draft's too), and one not seen yet over the newest.
    @Test func aTabOpensOverTheStackItWasClosedWith() throws {
        let suite = "metal-stacks-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        #expect(AgentPaneMetalStackHeights(defaults: defaults).height(tab: "a") == 88)
        AgentPaneMetalStackHeights(defaults: defaults).remember(168, tab: "a")
        AgentPaneMetalStackHeights(defaults: defaults).remember(108, tab: "b")
        let next = AgentPaneMetalStackHeights(defaults: defaults)
        #expect(next.height(tab: "a") == 168 && next.height(tab: "b") == 108 && next.height(tab: "c") == 108)
    }

    /// The action flips a laid-out pane: side by side gives the page its left half back with its transcript shown and
    /// Metal the right half; again, Metal only. Each pick is in the store, and its file, which the next launch reads.
    @Test(.timeLimit(.minutes(1)))
    func theActionFlipsTheLayoutLiveAndTheNextLaunchKeepsIt() async throws {
        let file = FileManager.default.temporaryDirectory.appending(path: "metal-solo-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: file) }
        let store = Self.store(file: file)
        let picks = Self.picks(store)
        let registry = ActionRegistry(catalog: [])
        AgentPaneMetalLayoutAction(picks: picks).bind(into: registry)
        let id = AgentPaneMetalLayoutAction.id
        #expect(registry.descriptor(for: id)?.cliName == "debug metal-transcript-layout")
        #expect(registry.descriptor(for: id)?.isPaletteVisible == true)
        let (pane, side, scripts) = try Self.pane(picks)
        pane.model.setToastAvoidance(AgentPaneSessionInfoOverlay(rect: CGRect(x: 0, y: 480, width: 800, height: 120), zoom: 1))
        let footer = MacAgentPaneMarks.card + ["footer-end", "copy=action.copy"].joined(separator: MacAgentPaneMarks.field)
        side.view.setItems([TranscriptItem(id: "a1", role: .assistant, kind: .text, string: "Four beds, one table."),
                            TranscriptItem(id: "reply-footer-1", role: .assistant, kind: .tool, title: footer, text: [])])
        #expect(AgentPaneMetalSide.split(pane, Self.frame) == Self.frame)
        // The last row stands over the composer as it does on React's page: the composer's 88 px band is under the
        // Metal view here, and in its right half side by side.
        let soloRoom = try Self.footRoom(side)

        #expect(registry.perform(id))
        #expect(picks.layout == .sideBySide)
        #expect(AgentPaneMetalLayout.tunable.override(in: store) == .sideBySide)
        #expect(AgentPaneMetalSide.split(pane, Self.frame) == NSRect(x: 0, y: 0, width: 400, height: 600))
        #expect(side.view.frame == NSRect(x: 400, y: 0, width: 400, height: 600))
        #expect(Self.pageMark(pane, scripts: scripts()) == "split", "React's transcript stayed hidden")
        #expect(pane.metalNativeRects(in: pane.pageContent).isEmpty)
        #expect(try Self.footRoom(side) - soloRoom == 88)

        #expect(registry.perform(id))
        #expect(picks.layout == .metalOnly)
        #expect(AgentPaneMetalSide.split(pane, Self.frame) == Self.frame)
        #expect(side.view.frame == NSRect(x: 0, y: 120, width: 800, height: 480))
        #expect(Self.pageMark(pane, scripts: scripts()) == "solo")
        #expect(try Self.footRoom(side) == soloRoom)

        // A layout by name; a name it does not know is refused and changes nothing.
        #expect(registry.perform(id, argument: "side-by-side"))
        #expect(picks.layout == .sideBySide)
        _ = registry.perform(id, argument: "sideways")
        #expect(picks.layout == .sideBySide)
        #expect(registry.perform(id, argument: "metal-only"))
        #expect(picks.layout == .metalOnly)

        // The pane follows a pick by itself, with no layout pass of its own: React's transcript shows again before the
        // page gives up half its width, and Metal takes the width back at once.
        let deadline = Date().addingTimeInterval(10)
        #expect(registry.perform(id, argument: "side-by-side"))
        while Self.pageMark(pane, scripts: scripts()) != "split", Date() < deadline { try? await Task.sleep(for: .milliseconds(10)) }
        #expect(Self.pageMark(pane, scripts: scripts()) == "split")
        #expect(side.view.frame == NSRect(x: 0, y: 120, width: 800, height: 480))
        pane.needsLayout = false
        #expect(registry.perform(id, argument: "metal-only"))
        while !pane.needsLayout, Date() < deadline { try? await Task.sleep(for: .milliseconds(10)) }
        #expect(pane.needsLayout)

        // The next launch: Debug Settings' file, read as a launch reads it, opens in the last pick.
        while (try? String(contentsOf: file, encoding: .utf8))?.contains("\"metal-only\"") != true, Date() < deadline {
            try? await Task.sleep(for: .milliseconds(10))
        }
        let next = TunableStore()
        next.register([AgentPaneMetalLayout.tunable.descriptor])
        next.activate(file: file, preloadedData: try Data(contentsOf: file))
        #expect(AgentPaneMetalLayout.tunable.value(in: next) == .metalOnly)
    }

    /// With no pick, the build tagged `metal-transcript` opens its panes in Metal only and every other build side by
    /// side; a pick wins over the build's own either way.
    @Test func withNoPickTheLayoutFollowsTheBundleTag() throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: "metal-solo-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: folder) }
        let prototype = try AgentPaneMetalSwitchTests.app("cmux DEV metal-transcript", id: "com.cmuxterm.app.debug.metal.transcript",
                                                         tag: "metal-transcript", in: folder)
        let other = try AgentPaneMetalSwitchTests.app("cmux DEV other", id: "com.cmuxterm.app.debug.other", tag: "other", in: folder)
        let nightly = try AgentPaneMetalSwitchTests.app("cmux NIGHTLY", id: "com.cmuxterm.app.nightly", tag: nil, in: folder)
        #expect(AgentPaneMetalLayout.isPrototype(bundle: prototype, debug: true))
        #expect(!AgentPaneMetalLayout.isPrototype(bundle: prototype, debug: false))
        #expect(!AgentPaneMetalLayout.isPrototype(bundle: other, debug: true))
        #expect(!AgentPaneMetalLayout.isPrototype(bundle: nightly, debug: true))

        for (bundle, page) in [(prototype, Self.frame), (other, NSRect(x: 0, y: 0, width: 400, height: 600))] {
            let file = folder.appending(path: "tunables-\(UUID().uuidString).json")
            let picks = Self.picks(Self.store(file: file), prototype: AgentPaneMetalLayout.isPrototype(bundle: bundle, debug: true))
            let (pane, _, _) = try Self.pane(picks)
            #expect(AgentPaneMetalSide.split(pane, Self.frame) == page, "\(bundle.bundleIdentifier ?? "")")
            // The pick wins over the build's own.
            let picked: AgentPaneMetalLayout = page == Self.frame ? .sideBySide : .metalOnly
            picks.store.set(AgentPaneMetalLayout.tunable.key, picked.tunableValue)
            #expect(picks.layout == picked)
        }
    }
}
#endif
