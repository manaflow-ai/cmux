#if os(iOS)
@preconcurrency import CmuxMetalList
@preconcurrency import CmuxMetalListCore
import CmuxMobileDesign
import CmuxMobileModel
import Foundation
import SwiftUI
import Testing
import UIKit
@testable import CmuxMobileWorkspaces

/// When the Metal list animates, by the UICollectionView list's rules (the verifier at e24ba45d: the Metal list
/// animated under a moving list, applied a live reorder mid-scroll, and animated changes above the row being read),
/// and the owner's scrolls: `scrollTo`'s completion after the scroll ends (it ran before the scroll, so a popover
/// placed from it pointed at the row's old place), and Reveal's press fill.
@MainActor
@Suite(.serialized) struct WorkspacesMetalMotionRulesTests {
    private func turn(_ seconds: TimeInterval = 0.02) { RunLoop.current.run(until: Date().addingTimeInterval(seconds)) }

    private struct Host {
        let controller: WorkspacesMetalController
        let list: MetalListView
        let window: UIWindow
        let actions: WorkspacesCollectionActions
    }

    private func host(rows: Int = 60) throws -> Host {
        let store = AppStore.mock()
        let creator = WorkspaceCreator(store: store, backend: MockWorkspaceCreationBackend(latency: .zero))
        let owner = WorkspacesList(store: store, creator: creator, open: { _ in })
        let actions = WorkspacesCollectionActions(
            row: { model in WorkspaceListRow(model: model, host: owner).equatable() },
            content: { _, _ in AnyView(EmptyView()) },
            menu: { _, _ in nil },
            swipe: { _, _ in nil },
            refresh: nil
        )
        let controller = WorkspacesMetalController(control: WorkspacesListControl())
        let view = controller.makeView()
        let screen = UIViewController()
        view.frame = screen.view.bounds
        view.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        screen.view.addSubview(view)
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 402, height: 874))
        window.rootViewController = screen
        window.makeKeyAndVisible()
        controller.update(model: WorkspacesApplyPerFrameTests.model(rows, version: 1), actions: actions, animated: false,
                          membershipKey: 0)
        view.layoutIfNeeded()
        for _ in 0..<5 { turn() }
        return Host(controller: controller, list: try #require(controller.list), window: window, actions: actions)
    }

    /// The same rows, the last one moved to the top.
    private func reordered(_ count: Int, version: Int) -> WorkspacesListModel {
        var model = WorkspacesApplyPerFrameTests.model(count, version: version)
        var ids = model.sections[0].items
        ids.insert(ids.removeLast(), at: 0)
        model.sections = [ListSectionIDs(id: "recent", items: ids)]
        return model
    }

    /// The UIKit list's curves (the Metal list sprang its rows at 0.35 s, then eased them in and out over 0.3 s, the
    /// live path's curve): UIKit's batch update for rows (a 0.3 s spring, no bounce, fitted to the UIKit list's fold),
    /// SwiftUI's for a row's parts, `smooth` for a scroll to a row.
    @Test func theMotionIsTheUIKitLists() {
        let motion = WorkspacesMetalController.motion
        let batch = ListCurve.spring(ListSpring(response: 0.3, dampingFraction: 1))
        #expect(motion.move == batch && motion.insert == batch && motion.remove == batch)
        #expect(motion.insertOffset == 0 && motion.removeOffset == 0 && motion.insertScale == 1)
        #expect(motion.primitive == .spring(ListSpring(response: 0.35, dampingFraction: 1)))
        #expect(motion.primitiveCurves[ListTag("mark")] == .spring(ListSpring(response: 0.25, dampingFraction: 1)))
        #expect(motion.appearScales[ListTag("pin")] == 0.6)
        #expect(motion.crossfades.contains(ListTag("line")))
        #expect(motion.scroll == ListSpring(response: 0.35, dampingFraction: 1))
    }

    @Test func aChangeUnderAMovingListShowsAtOnce() throws {
        let host = try host()
        defer { host.window.isHidden = true }
        host.controller.fingerMoves = { _ in true }
        let before = host.controller.animatedApplyCount
        // A row comes (membership changed): animated at rest, at once under a moving list.
        host.controller.update(model: WorkspacesApplyPerFrameTests.model(61, version: 2), actions: host.actions, animated: true,
                               membershipKey: 1)
        turn()
        #expect(host.controller.animatedApplyCount == before)
        #expect(host.controller.rules.unanimatedWhileScrolling == 1)
    }

    @Test func aReorderWaitsForTheListToRestAndAnimatesThenAtTheTop() throws {
        let host = try host()
        defer { host.window.isHidden = true }
        var moving = true
        host.controller.fingerMoves = { _ in moving }
        let shown = host.controller.shownSections
        host.controller.update(model: reordered(60, version: 2), actions: host.actions, animated: false, membershipKey: 0)
        turn()
        #expect(host.controller.shownSections == shown, "the order waits while the list moves")
        #expect(host.controller.rules.deferredReorders == 1)
        turn(0.25)
        #expect(host.controller.shownSections == shown, "still moving: still held")
        moving = false
        let deadline = Date().addingTimeInterval(1)
        while host.controller.shownSections == shown, Date() < deadline { turn(0.01) }
        #expect(host.controller.shownSections == reordered(60, version: 2).sections, "at rest the order shows")
        #expect(host.controller.rules.restedApplies == 1)
        if !UIAccessibility.isReduceMotionEnabled {
            #expect(host.list.engine.hasMotion, "at the top the held order slides into place")
        }
    }

    @Test func aReorderAtRestAtTheTopAnimates() throws {
        let host = try host()
        defer { host.window.isHidden = true }
        host.controller.fingerMoves = { _ in false }
        let before = host.controller.animatedApplyCount
        host.controller.update(model: reordered(60, version: 2), actions: host.actions, animated: false, membershipKey: 0)
        turn()
        if !UIAccessibility.isReduceMotionEnabled {
            #expect(host.controller.animatedApplyCount == before + 1, "a row moving to the top slides there")
        }
    }

    @Test func aChangeAboveTheRowBeingReadShowsAtOnce() throws {
        let host = try host(rows: 200)
        defer { host.window.isHidden = true }
        host.controller.fingerMoves = { _ in false }
        host.list.engine.setOffset(2_000)
        host.list.setNeedsRedraw()
        for _ in 0..<5 { turn() }
        let before = host.controller.animatedApplyCount
        // A row goes from the top of the list (animated by the owner), far above the screen.
        var model = WorkspacesApplyPerFrameTests.model(200, version: 2)
        model.sections = [ListSectionIDs(id: "recent", items: Array(model.sections[0].items.dropFirst()))]
        host.controller.update(model: model, actions: host.actions, animated: true, membershipKey: 1)
        turn()
        #expect(host.controller.animatedApplyCount == before)
        #expect(host.controller.rules.unanimatedAboveReader == 1)
    }

    /// A change shown at once that takes the row being read keeps the next row of the screen where it was, as the UIKit
    /// list's `restore`: at 8df3ff14 the engine kept the offset and every row on screen moved up by the rows that went
    /// (the list bench's n50 collapse, after which each fold showed at once).
    @Test func aChangeThatTakesTheRowBeingReadKeepsTheNextRowInPlace() throws {
        let host = try host(rows: 200)
        defer { host.window.isHidden = true }
        host.controller.fingerMoves = { _ in false }
        host.list.engine.setOffset(2_000)
        host.list.setNeedsRedraw()
        for _ in 0..<5 { turn() }
        let clearTop = CGFloat(host.list.engine.contentInsetTop)
        let ids = WorkspacesApplyPerFrameTests.model(200, version: 2).sections[0].items
        let reader = try #require(host.list.engine.lastFrame.rows
            .filter { $0.index != nil && ids.contains($0.id) && $0.frame.midY > clearTop }
            .min { $0.frame.minY < $1.frame.minY }?.id)
        let at = try #require(ids.firstIndex(of: reader))
        let next = ids[at + 1]
        let before = try #require(host.controller.rowFrame(next, in: host.list))
        // The row being read and the three above it go (a group folded there, the Mac closing them).
        let gone = Set(ids[(at - 3)...at])
        var model = WorkspacesApplyPerFrameTests.model(200, version: 2)
        model.sections = [ListSectionIDs(id: "recent", items: ids.filter { !gone.contains($0) })]
        host.controller.update(model: model, actions: host.actions, animated: true, membershipKey: 1)
        host.list.setNeedsRedraw()
        for _ in 0..<4 { turn() }
        #expect(host.controller.rules.unanimatedAboveReader == 1)
        #expect(host.controller.rules.keptReader == 1)
        let after = try #require(host.controller.rowFrame(next, in: host.list))
        #expect(abs(after.minY - before.minY) < 0.5, "\(next) stays: \(before.minY) -> \(after.minY)")
    }

    @Test func scrollToCompletesWhenTheScrollEnds() throws {
        let host = try host(rows: 200)
        defer { host.window.isHidden = true }
        var done = false
        var scrolledThen: Bool?
        let last = WorkspacesListModel.rowID("w199")
        host.controller.scrollTo(last, atTop: false, animated: true) {
            done = true
            scrolledThen = host.list.engine.scroller.isAnimating
        }
        if !UIAccessibility.isReduceMotionEnabled {
            #expect(!done, "the completion waits for the scroll")
        }
        let deadline = Date().addingTimeInterval(3)
        while !done, Date() < deadline { turn() }
        #expect(done)
        #expect(scrolledThen == false, "the scroll had ended when the completion ran")
        let frame = try #require(host.controller.rowFrame(last, in: host.list))
        #expect(frame.maxY <= host.list.bounds.height + 1, "the row is on screen then: \(frame)")
    }

    @Test func revealFlashesThePressFillAndFadesIt() async throws {
        let host = try host(rows: 200)
        defer { host.window.isHidden = true }
        let id = WorkspacesListModel.rowID("w150")
        host.controller.reveal(id)
        let deadline = Date().addingTimeInterval(3)
        while host.controller.revealedFill == nil, Date() < deadline { turn() }
        let fill = try #require(host.controller.revealedFill)
        // The token's colour, as resolved where the fill is: each `uiColor` is a new dynamic colour, and two of them
        // are never equal as objects.
        let traits = fill.traitCollection
        #expect(fill.backgroundColor?.resolvedColor(with: traits)
            == CmuxMobileTheme.standard.colors.fillPressed.uiColor.resolvedColor(with: traits))
        let row = try #require(host.controller.rowFrame(id, in: host.list.scrollView))
        #expect(abs(fill.frame.midY - row.midY) < 12, "over the revealed row: \(fill.frame) \(row)")
        // It fades (held 0.4 s, then 1.2 s), and is gone after. The fade's completion is a main-queue block, which a
        // nested run loop inside this main-actor test never runs (the main queue does not drain inside its own job):
        // the test lets the main actor go.
        #expect(fill.layer.animationKeys()?.isEmpty == false)
        // Not before the fade ends, and gone soon after: a single look at 1.8 s missed it on a loaded simulator host
        // (the full kit run at f12c7d8f, 3638 s), 200 ms after the fade's end.
        let start = Date()
        try await Task.sleep(for: .milliseconds(1500))
        #expect(fill.superview != nil, "still fading at 1.5 s")
        while fill.superview != nil, Date().timeIntervalSince(start) < 4 { try await Task.sleep(for: .milliseconds(50)) }
        #expect(fill.superview == nil, "gone after the fade (\(Date().timeIntervalSince(start)) s)")
    }
}
#endif
