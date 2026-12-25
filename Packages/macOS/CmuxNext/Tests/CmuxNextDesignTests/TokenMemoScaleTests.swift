import Foundation
import Observation
@testable import CmuxNextDesign
import Testing

/// The composite tokens' cost while a change lands, at Lawrence's scale (1,266 workspaces, 2026-12-06). A density
/// change drops every memo; until the main queue's next turn each memo is settling. Its readers (every sidebar row,
/// the Home header, every tab strip) read it in that window, and a composite's compute reads the other memos. When the
/// window kept nothing, each read recomputed the whole token graph below it, once per path through it: the Home
/// sidebar's header observer held the main thread 23.6 s on NIGHTLY 4764953450801 (2026-12-06 19:05, stack in
/// `HomeSidebarView.followHeaderMetrics` → `SidebarRowTokens.current` → `PaneChromeMetrics.current` →
/// `Metrics.tabStripHeight` → `Metrics.tabHeight` → `Metrics.chromeRowHeight`, every level a `TokenMemo` miss).
@MainActor @Suite(.serialized) struct TokenMemoScaleTests {
    /// Workspaces in Lawrence's sidebar on 2026-12-06: one row read per workspace.
    static let readers = 1_266

    @Observable final class Input {
        var value = 1
    }

    /// A chain of memos where each level reads the one below twice (as `Metrics.tabStripHeight` reads `tabHeight`
    /// and `browserRowGap`, and `tabHeight` reads `chromeRowHeight`): `levels` memos, 2^levels paths to the input.
    final class Graph {
        let input = Input()
        let memos: [TokenMemo<Int>]
        init(levels: Int) { memos = (0..<levels).map { _ in TokenMemo<Int>() } }
        func read(_ level: Int) -> Int {
            memos[level].value { [unowned self] in level == 0 ? self.input.value : self.read(level - 1) + self.read(level - 1) }
        }
        var computes: Int { memos.reduce(0) { $0 + $1.computes } }
    }

    private func mainTurn() async {
        await withCheckedContinuation { continuation in DispatchQueue.main.async { continuation.resume() } }
    }

    /// 1,266 readers of the top of a 10-level graph, in the turn a change lands, compute each memo once.
    @Test func readsWhileAChangeLandsComputeEachMemoOnce() async {
        let levels = 10, graph = Graph(levels: levels)
        #expect(graph.read(levels - 1) == 1 << (levels - 1))
        await mainTurn()
        let before = graph.computes
        graph.input.value = 2
        let clock = ContinuousClock(), start = clock.now
        for _ in 0..<Self.readers { #expect(graph.read(levels - 1) == 2 << (levels - 1)) }
        let elapsed = clock.now - start
        let window = graph.computes - before
        print("TokenMemoScale synthetic: \(Self.readers) reads, \(levels) levels: \(window) computes, \(elapsed)")
        #expect(window <= levels, "\(window) computes for \(Self.readers) reads of a \(levels)-level graph while a change landed")
        await mainTurn()
        #expect(graph.read(levels - 1) == 2 << (levels - 1))
        #expect(graph.computes - before <= 2 * levels, "the turn's end recomputed more than once per memo")
    }

    /// The app's own token graph: a density change, then a read of the sidebar row tokens per workspace row and the
    /// Home header, before the main queue turns. Synchronous from the change to the restore, so no other suite sees
    /// the other density.
    @Test func aDensityChangeAtLawrencesScaleComputesTheTokensOnce() async throws {
        let memos = DesignSettings.shared.tokenMemos
        let all: [() -> Int] = [{ memos.tabStripHeight.computes }, { memos.tabHeight.computes }, { memos.chromeRowHeight.computes },
                                { memos.paneChrome.computes }, { memos.cornerFlush.computes }, { memos.sidebarRow.computes }]
        let computes = { all.reduce(0) { $0 + $1() } }
        _ = SidebarRowTokens.current
        await mainTurn()
        let design = DesignSettings.shared, old = design.densityTokens
        let other = try #require(DensityPreset.allCases.map(\.tokens).first { $0.id != old.id })
        let before = computes()
        design.densityTokens = other
        // Each row lays out in its own tracking, as `WorkspaceRowView` does.
        let clock = ContinuousClock(), start = clock.now
        for _ in 0..<Self.readers {
            _ = withObservationTracking { SidebarRowTokens.current } onChange: {}
        }
        let elapsed = clock.now - start
        let window = computes() - before
        // The next change wakes every row: its cost is what each row's tracking registered.
        let changeStart = clock.now
        design.densityTokens = old
        let change = clock.now - changeStart
        print("TokenMemoScale app tokens: \(Self.readers) tracked reads of SidebarRowTokens.current after a density change: "
            + "\(window) computes, \(elapsed); the next density change woke them in \(change)")
        #expect(window <= 12, "\(window) token computes for \(Self.readers) row reads while a density change landed")
        #expect(elapsed < .milliseconds(250), "\(Self.readers) row reads took \(elapsed) while a density change landed")
        #expect(change < .milliseconds(250), "the next density change took \(change) to wake \(Self.readers) rows")
    }
}
