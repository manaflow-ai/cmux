#if os(iOS)
import CmuxMobileModel
import Foundation
import Testing
import UIKit
@testable import CmuxMobileAgentChat

/// Chat engine C (SwiftUI, `chat.engine` = C): the rows it hands its LazyVStack and the scroll
/// numbers it acts on.
@MainActor
@Suite(.serialized) struct EngineCModelTests {
    final class Source: AgentSessionSource {
        let summary = AgentSessionSummary(id: "s", name: "S", harness: "claude", agentName: "Claude", cwd: "~", workspaceTitle: "w", macName: "m")
        func events() -> AsyncStream<AgentSessionEvent> { AsyncStream { _ in } }
        func send(_ intent: AgentClientIntent) {}
    }

    /// `count` ended turns: a prompt and a reply each.
    static func store(turns count: Int) -> AgentChatStore {
        let store = AgentChatStore(source: Source())
        let at = Date(timeIntervalSince1970: 1_000_000)
        var events: [AgentSessionEvent] = []
        for index in 0..<count {
            let turn = "t\(index)"
            events.append(.userMessage(text: "prompt \(index)", promptId: "p\(index)", turnId: turn, attachments: [], at: at))
            events.append(.turnStarted(turnId: turn, at: at))
            events.append(.update(.agentMessageChunk(text: "reply \(index)", messageId: "m\(index)")))
            events.append(.turnResult(turnId: turn, status: .completed, errorText: nil, at: at))
        }
        store.apply(.batch(events))
        return store
    }

    static func geometry(offset: CGFloat, content: CGFloat = 20_000, container: CGFloat = 800,
                         top: CGFloat = 100, bottom: CGFloat = 120) -> EngineCGeometry {
        var g = EngineCGeometry()
        g.offsetY = offset
        g.contentHeight = content
        g.containerHeight = container
        g.insetTop = top
        g.insetBottom = bottom
        return g
    }

    /// A long chat opens on its newest rows only: LazyVStack laid out every row above the bottom to
    /// place it, 1.5 to 4.7 s before the first rows showed on the fleet's iPhone 17 Pro (2026-12-04).
    @Test func opensOnItsNewestRows() {
        let store = Self.store(turns: 60)
        let model = EngineCModel.model(store: store, surface: AgentChatSurface())
        #expect(model.rows.count == EngineCModel.openRows)
        // The newest row is the transcript's last.
        let built = ChatTranscriptBuilder(diffs: store.diffs, mode: .chat)
            .build(turns: store.turns, pendingPermission: nil, askOpen: false, permissionBarHidden: false)
        #expect(model.rows.last?.id == built.last?.rows.last?.id)
    }

    @Test func aShortChatShowsEveryRow() {
        let store = Self.store(turns: 3)
        let model = EngineCModel.model(store: store, surface: AgentChatSurface())
        #expect(model.rows.count < EngineCModel.openRows)
        #expect(model.rows.first?.id == "session-start")
    }

    /// Scrolled up near the top of the rows shown, `extendRows` more go in above; far from it, none.
    @Test func theWindowGrowsAsTheReaderNearsItsTop() {
        let store = Self.store(turns: 60)
        let surface = AgentChatSurface()
        let model = EngineCModel.model(store: store, surface: surface)
        let first = model.rows.first?.id
        surface.following = false
        model.phaseChanged(.interacting)
        // Ten screens of rows above the reader: nothing goes in.
        let far = Self.geometry(offset: 5_800)
        model.geometryChanged(from: far, to: far, onUserScroll: nil)
        #expect(model.rows.count == EngineCModel.openRows)
        // A screen from the top of those shown: 40 more go in, above the first.
        let near = Self.geometry(offset: 400)
        model.geometryChanged(from: far, to: near, onUserScroll: nil)
        #expect(model.rows.count == EngineCModel.openRows + EngineCModel.extendRows)
        #expect(model.rows.contains { $0.id == first })
        #expect(model.rows.first?.id != first)
    }

    /// Back at the newest row after reading older rows, the rows shown stay (dropping rows above
    /// a bottom-anchored LazyVStack moved the newest row off the composer).
    @Test func restingAtTheNewestRowKeepsTheRowsShown() {
        let store = Self.store(turns: 60)
        let surface = AgentChatSurface()
        let model = EngineCModel.model(store: store, surface: surface)
        surface.following = false
        model.phaseChanged(.interacting)
        let near = Self.geometry(offset: 400)
        model.geometryChanged(from: near, to: near, onUserScroll: nil)
        let shown = model.rows.map(\.id)
        #expect(shown.count == EngineCModel.openRows + EngineCModel.extendRows)
        surface.following = true
        model.phaseChanged(.idle)
        #expect(model.rows.map(\.id) == shown)
    }

    /// Following at the bottom, the window never grows (the reader is not reading older rows).
    @Test func followingNeverGrowsTheWindow() {
        let store = Self.store(turns: 60)
        let surface = AgentChatSurface()
        let model = EngineCModel.model(store: store, surface: surface)
        surface.following = true
        let near = Self.geometry(offset: 400)
        model.geometryChanged(from: near, to: near, onUserScroll: nil)
        #expect(model.rows.count == EngineCModel.openRows)
    }

    /// A search hit above the window: every row goes in, so SwiftUI can place it.
    @Test func aFindHitAboveTheWindowShowsEveryRow() {
        let store = Self.store(turns: 60)
        let model = EngineCModel.model(store: store, surface: AgentChatSurface())
        let built = ChatTranscriptBuilder(diffs: store.diffs, mode: .chat)
            .build(turns: store.turns, pendingPermission: nil, askOpen: false, permissionBarHidden: false)
        let all = built.flatMap(\.rows).count
        model.revealFindBlock("t0|prompt", position: 0, animated: false)
        #expect(model.rows.count == all)
    }

    /// The bottom comes from the scroll view's adjusted insets (the docked composer and keyboard
    /// are in them): at the newest row, the jump button stays hidden whatever SwiftUI's geometry
    /// said. It showed at open before (the bench's open frames, 2026-12-04).
    @Test func atTheNewestRowTheJumpButtonStaysHidden() {
        let store = Self.store(turns: 60)
        let surface = AgentChatSurface()
        let model = EngineCModel.model(store: store, surface: surface)
        let scroll = UIScrollView(frame: CGRect(x: 0, y: 0, width: 400, height: 800))
        scroll.contentInsetAdjustmentBehavior = .never
        scroll.contentSize = CGSize(width: 400, height: 3_000)
        scroll.contentInset = UIEdgeInsets(top: 100, left: 0, bottom: 180, right: 0)
        scroll.contentOffset.y = 3_000 + 180 - 800
        model.scrollView = scroll
        // SwiftUI's geometry without the dock's inset: 180 pt short of the bottom.
        let swiftUI = Self.geometry(offset: 3_000 + 180 - 800, content: 3_000, container: 800, top: 100, bottom: 0)
        model.geometryChanged(from: swiftUI, to: swiftUI, onUserScroll: nil)
        #expect(model.geometry.distanceFromBottom == 0)
        #expect(!surface.showJump)
    }

    @Test func geometryFromTheScrollView() {
        let scroll = UIScrollView(frame: CGRect(x: 0, y: 0, width: 400, height: 800))
        scroll.contentInsetAdjustmentBehavior = .never
        scroll.contentSize = CGSize(width: 400, height: 2_000)
        scroll.contentInset = UIEdgeInsets(top: 60, left: 0, bottom: 140, right: 0)
        scroll.contentOffset.y = 1_000
        let g = EngineCGeometry(scroll)
        #expect(g.minOffsetY == -60)
        #expect(g.maxOffsetY == 2_000 + 140 - 800)
        #expect(g.distanceFromBottom == 340)
        #expect(g.visibleTop == 1_060)
    }
}
#endif
