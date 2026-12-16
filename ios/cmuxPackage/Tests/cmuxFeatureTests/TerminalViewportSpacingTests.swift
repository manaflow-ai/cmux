#if canImport(UIKit)
import CMUXMobileCore
import Foundation
import Testing
import UIKit

@testable import CmuxMobileTerminal

/// In-simulator behavior coverage for the terminal's vertical spacing: the
/// rendered grid must stretch to the full viewport (bounds minus keyboard /
/// toolbar / safe-area reservation) whenever the daemon grid allows it, across
/// keyboard open/close orderings and Mac-side window resizes.
///
/// These tests mount a REAL `GhosttySurfaceView` (real libghostty surface, real
/// display link) in a window and play the exact message sequences the
/// `GhosttySurfaceRepresentable.Coordinator` plays in production:
///
/// - The view reports its natural grid via `didResize` (debounced on the
///   display link).
/// - The "Mac" (the test) echoes an effective grid back through
///   `applyConfirmedViewSize` — in production this echo is the async
///   `store.updateTerminalViewport` RPC reply, so echoes can arrive LATE and
///   OUT OF ORDER relative to newer reports.
/// - Mac window resizes arrive as daemon pushes through `applyViewSize`.
///
/// The user-visible invariants under test: empty space above the terminal
/// content (`renderRect.minY`, the render is bottom-pinned) never exceeds one
/// cell once the negotiated grid covers the phone's natural capacity — and
/// the KEYBOARD is not a grid input at all. A keyboard toggle must emit no
/// capacity report and leave the grid and render untouched in surface
/// coordinates (the host slides the full-height render so its bottom edge
/// rides the composer bar). The old design resized the grid per keyboard
/// toggle, which is where the "content pushed down, then resized to full"
/// dismissal glitch and the whole stale-echo bug class came from.
@MainActor
private final class ViewportSpacingDelegate: NSObject, GhosttySurfaceViewDelegate {
    /// Every natural-grid report the view has emitted, in order.
    private(set) var reports: [TerminalGridSize] = []
    /// The report ID stamped on each grid (last write wins per grid value),
    /// captured exactly like the production coordinator captures it, so a
    /// test echo answers the same report the coordinator's RPC would answer.
    private(set) var reportIDs: [TerminalGridSize: UInt64] = [:]
    /// When set, every report is echoed back immediately with the daemon's
    /// min-per-axis policy against this simulated Mac grid — the steady-state
    /// daemon behavior, used by the auto-fit tests where convergence needs a
    /// live negotiation loop rather than hand-scripted echoes.
    var autoEchoMacGrid: (cols: Int, rows: Int)?

    func ghosttySurfaceView(_ surfaceView: GhosttySurfaceView, didProduceInput data: Data) {}

    func ghosttySurfaceView(_ surfaceView: GhosttySurfaceView, didResize size: TerminalGridSize, reportID: UInt64) {
        reports.append(size)
        reportIDs[size] = reportID
        if let mac = autoEchoMacGrid {
            // The production coordinator settles the report by ID before it
            // applies the echo (`GhosttySurfaceRepresentable`); the sizing
            // chrome waits for that settlement.
            surfaceView.markViewportReportConfirmed(reportID: reportID)
            surfaceView.applyConfirmedViewSize(
                cols: min(size.columns, mac.cols),
                rows: min(size.rows, mac.rows),
                reportID: reportID
            )
        }
    }
}

@MainActor
private final class ViewportSpacingHarness {
    let window: UIWindow
    let view: GhosttySurfaceView
    let delegate: ViewportSpacingDelegate

    /// A keyboard overlap tall enough that the OLD design would have dropped
    /// many rows at the 10pt test font, mirroring a real iPhone keyboard.
    static let keyboardHeight: CGFloat = 336

    /// Backstop for waits on an EVENT (the debounced natural-grid report, a
    /// fill, a letterbox). Every wait returns the moment its condition holds,
    /// so this only bounds a genuine hang. The whole iOS suite runs in one
    /// simulator process, and the display-link debounce plus the surface
    /// queue's main-queue completions are starved by sibling tests: a 5s
    /// wall-clock bound failed "view never reported its natural grid" on a
    /// loaded runner (job 152864996582) with nothing wrong in the product.
    static let eventTimeout: TimeInterval = 60

    /// A composer band tall enough to change the natural row count by many
    /// rows — the remaining REAL grid input used to drive renegotiation.
    static let tallComposerBand: CGFloat = 160

    init() throws {
        let runtime = try GhosttyRuntime.shared()
        let delegate = ViewportSpacingDelegate()
        let view = GhosttySurfaceView(runtime: runtime, delegate: delegate, fontSize: 10)
        // No first-responder churn: a real software keyboard would post frame
        // notifications that race the scripted keyboard heights below.
        view.autoFocusOnWindowAttach = false
        // The xctest host has no window scene, so a Metal present can never
        // complete here; suppress render dispatch so the render-stall recovery
        // never pauses the geometry pipeline under test.
        view.isRenderDispatchSuppressed = true
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 402, height: 874))
        view.frame = window.bounds
        window.addSubview(view)
        window.isHidden = false
        self.window = window
        self.view = view
        self.delegate = delegate
        view.setNeedsLayout()
        view.layoutIfNeeded()
    }

    func tearDown() {
        view.prepareForDismantle()
        view.removeFromSuperview()
        window.isHidden = true
    }

    var snapshot: GhosttySurfaceView.DebugGeometrySnapshot {
        view.debugGeometrySnapshotForTesting()
    }

    /// Measured cell height in points; the tolerance unit for "fills".
    var cellHeightPoints: CGFloat {
        let snap = snapshot
        guard snap.cellPixelSize.height > 0 else { return 24 }
        return snap.cellPixelSize.height / max(snap.screenScale, 1)
    }

    /// Empty space above the terminal content, the exact artifact in the
    /// opencode screenshot. The natural render is bottom-pinned to the
    /// viewport, so its sub-row remainder shows at the top; a grid at least
    /// one row shorter pins to the top instead.
    var topGap: CGFloat {
        let snap = snapshot
        return snap.renderRect.minY - snap.viewportRect.minY
    }

    /// Gap between the render bottom and the viewport bottom; ~0 whenever the
    /// render fills the viewport (content rides the keyboard/toolbar edge),
    /// and the letterbox slack when a shorter grid is top-pinned.
    var bottomGap: CGFloat {
        let snap = snapshot
        return snap.viewportRect.maxY - snap.renderRect.maxY
    }

    /// Wait (yielding the main actor so the display link and the surface
    /// queue's main-queue completions can run — a synchronous run-loop pump
    /// cannot drain the main dispatch queue from inside a main-queue job)
    /// until `condition` holds. Returns false on timeout.
    @discardableResult
    func pump(timeout: TimeInterval = ViewportSpacingHarness.eventTimeout, until condition: () -> Bool) async -> Bool {
        let deadline = Date(timeIntervalSinceNow: timeout)
        while Date() < deadline {
            if condition() { return true }
            try? await Task.sleep(nanoseconds: 20_000_000)
        }
        return condition()
    }

    /// Wait a fixed interval so state that is EXPECTED to stay put has a
    /// chance to wrongly change (used before asserting an invariant held).
    func settle(_ interval: TimeInterval = 0.6) async {
        let deadline = Date(timeIntervalSinceNow: interval)
        while Date() < deadline {
            try? await Task.sleep(nanoseconds: 20_000_000)
        }
    }

    /// Wait for the next natural-grid report after `count` prior reports.
    func waitForReport(after count: Int, timeout: TimeInterval = ViewportSpacingHarness.eventTimeout) async -> TerminalGridSize? {
        guard await pump(timeout: timeout, until: { self.delegate.reports.count > count }) else { return nil }
        return delegate.reports.last
    }

    /// Play the Mac's role for one report: confirm it and echo the effective
    /// grid (`min` against the Mac's own grid, the daemon policy) tagged with
    /// the ID the view stamped on that report — exactly what the production
    /// coordinator hands back when the RPC for that report resolves.
    func echo(_ report: TerminalGridSize, macColumns: Int = .max, macRows: Int = .max) {
        let reportID = delegate.reportIDs[report] ?? 0
        view.markViewportReportConfirmed(reportID: reportID)
        view.applyConfirmedViewSize(
            cols: min(report.columns, macColumns),
            rows: min(report.rows, macRows),
            reportID: reportID
        )
    }

    /// Wait until the rendered content fills the viewport within one cell.
    func waitForFill(timeout: TimeInterval = ViewportSpacingHarness.eventTimeout) async -> Bool {
        await pump(timeout: timeout) {
            let snap = self.snapshot
            guard snap.renderRect.height > 1 else { return false }
            let cell = self.cellHeightPoints
            return self.topGap <= cell + 1 && self.bottomGap <= 1
        }
    }
}

@MainActor
@Suite("Terminal viewport vertical spacing", .serialized)
struct TerminalViewportSpacingTests {
    /// Baseline: after attach and the natural-grid handshake, the terminal
    /// fills the whole viewport (no letterbox, no top gap).
    @Test("natural grid fills the viewport after attach")
    func attachFillsViewport() async throws {
        let harness = try ViewportSpacingHarness()
        defer { harness.tearDown() }

        let report = await harness.waitForReport(after: 0)
        let initial = try #require(report, "view never reported its natural grid")
        #expect(initial.columns > 10)
        #expect(initial.rows > 10)

        harness.echo(initial)
        #expect(await harness.waitForFill(), "top gap \(harness.topGap)pt, bottom gap \(harness.bottomGap)pt, cell \(harness.cellHeightPoints)pt")
    }

    /// THE DISMISSAL GLITCH, killed at the root: a keyboard toggle must not
    /// renegotiate the grid. No capacity report goes out, the natural grid is
    /// untouched, and the render rect does not move in surface coordinates —
    /// the host slides the whole render to ride the composer bar instead.
    /// Under the old design this test fails twice over: the open emits a
    /// smaller report and the render rect shrinks/slides.
    @Test("keyboard toggle emits no report and leaves grid and render untouched")
    func keyboardToggleNeverRenegotiatesTheGrid() async throws {
        let harness = try ViewportSpacingHarness()
        defer { harness.tearDown() }

        let initial = try #require(await harness.waitForReport(after: 0))
        harness.echo(initial)
        #expect(await harness.waitForFill())
        let settled = harness.snapshot
        let reportsBefore = harness.delegate.reports.count

        // Keyboard opens: nothing about the grid may change.
        harness.view.setKeyboardHeightForTesting(ViewportSpacingHarness.keyboardHeight)
        await harness.settle(1.0)
        #expect(
            harness.delegate.reports.count == reportsBefore,
            "keyboard open must not re-report capacity. reports=\(harness.delegate.reports)"
        )
        #expect(
            harness.snapshot.renderRect == settled.renderRect,
            "keyboard open moved/resized the render in surface coordinates: \(harness.snapshot.renderRect) vs \(settled.renderRect)"
        )
        #expect(harness.snapshot.viewportRect == settled.viewportRect)
        #expect(harness.snapshot.reportedSize == settled.reportedSize)

        // Keyboard closes: still nothing (this is exactly the "pushed down,
        // then resized to full" dismissal moment of the old design).
        harness.view.setKeyboardHeightForTesting(0)
        await harness.settle(1.0)
        #expect(
            harness.delegate.reports.count == reportsBefore,
            "keyboard close must not re-report capacity. reports=\(harness.delegate.reports)"
        )
        #expect(
            harness.snapshot.renderRect == settled.renderRect,
            "keyboard close moved/resized the render: \(harness.snapshot.renderRect) vs \(settled.renderRect)"
        )
        #expect(harness.bottomGap <= 1)
    }

    /// THE OPENCODE BUG, generalized: the echo for an older smaller-grid
    /// report arrives AFTER the echo for a newer full-grid report
    /// (out-of-order async RPC replies). The stale echo must NOT re-pin the
    /// phone to the old smaller grid: the natural grid never changed
    /// afterwards, so nothing would ever re-report and the top gap would be
    /// permanent. The keyboard no longer produces reports at all, so the
    /// shrink is driven by the composer band — a real grid input.
    @Test("stale small-grid echo after a newer echo must not shrink the grid")
    func staleEchoAfterNewerEchoKeepsFill() async throws {
        let harness = try ViewportSpacingHarness()
        defer { harness.tearDown() }

        let initial = try #require(await harness.waitForReport(after: 0))
        harness.echo(initial)
        #expect(await harness.waitForFill())

        // A tall composer band opens; the report goes out but its echo is
        // DELAYED.
        let beforeOpen = harness.delegate.reports.count
        harness.view.setComposerBandHeight(ViewportSpacingHarness.tallComposerBand, animated: false)
        let openReport = try #require(await harness.waitForReport(after: beforeOpen))
        #expect(openReport.rows < initial.rows)

        // The band closes before the open echo lands; the close report's echo
        // arrives FIRST.
        let beforeClose = harness.delegate.reports.count
        harness.view.setComposerBandHeight(0, animated: false)
        let closeReport = try #require(await harness.waitForReport(after: beforeClose))
        #expect(closeReport.rows > openReport.rows)
        harness.echo(closeReport)
        #expect(await harness.waitForFill())

        // NOW the stale band-open echo lands (out-of-order RPC reply).
        harness.echo(openReport)
        await harness.settle()

        let staleRows = openReport.rows
        let snap = harness.snapshot
        #expect(
            harness.topGap <= harness.cellHeightPoints + 1,
            """
            stale echo re-pinned the grid: top gap \(harness.topGap)pt \
            (viewport \(snap.viewportRect.height)pt, render \(snap.renderRect.height)pt, \
            eff \(snap.effectiveGrid.map { "\($0.cols)x\($0.rows)" } ?? "nil"), \
            stale rows \(staleRows), natural rows \(closeReport.rows))
            """
        )
        #expect(harness.bottomGap <= 1)
    }

    /// Mac window resize arriving as a DAEMON PUSH (`applyViewSize`, the
    /// remote-grid output-stream path) rather than a report echo: a shrink
    /// letterboxes at the base font, a grow restores the fill, and a shrink
    /// too deep still lands on the top-pinned letterbox with the separator
    /// border (all slack at the bottom, none at the top). #10616 removed the
    /// stretch-to-fill auto-fit, so no push changes the user's chosen font.
    @Test("daemon-push shrink letterboxes at base font, grow restores, extreme shrink letterboxes")
    func macResizeShrinkGrowRestoresFill() async throws {
        let harness = try ViewportSpacingHarness()
        defer { harness.tearDown() }

        let initial = try #require(await harness.waitForReport(after: 0))
        harness.echo(initial)
        #expect(await harness.waitForFill())

        // Mac window shrinks by 10 rows: daemon pushes the smaller grid; the
        // renegotiation echoes flow automatically from here.
        harness.delegate.autoEchoMacGrid = (cols: initial.columns + 100, rows: initial.rows - 10)
        await harness.view.applyViewSizeAndWait(cols: initial.columns, rows: initial.rows - 10)
        let shrunkToLetterbox = await harness.pump(timeout: ViewportSpacingHarness.eventTimeout) {
            let snap = harness.snapshot
            return harness.topGap <= 1
                && harness.bottomGap > harness.cellHeightPoints
                && abs(snap.liveFontSize - snap.baseFontSize) < 0.5
        }
        #expect(shrunkToLetterbox, "push shrink: bottom gap \(harness.bottomGap)pt, live font \(harness.snapshot.liveFontSize)")

        // Mac window grows back: daemon pushes the full grid again; the font
        // decays to base and the phone still fills.
        harness.delegate.autoEchoMacGrid = (cols: initial.columns + 100, rows: 10_000)
        await harness.view.applyViewSizeAndWait(cols: initial.columns, rows: initial.rows)
        let restored = await harness.pump(timeout: ViewportSpacingHarness.eventTimeout) {
            let snap = harness.snapshot
            return harness.topGap <= harness.cellHeightPoints * 1.5
                && harness.bottomGap <= 1
                && abs(snap.liveFontSize - snap.baseFontSize) < 0.5
        }
        #expect(restored, "push grow: top gap \(harness.topGap)pt, live font \(harness.snapshot.liveFontSize)")

        // Extreme shrink (8 rows) exceeds what the maximum font can fill: the
        // residual letterbox stays top-pinned with the separator border.
        harness.delegate.autoEchoMacGrid = (cols: initial.columns + 100, rows: 8)
        await harness.view.applyViewSizeAndWait(cols: initial.columns, rows: 8)
        let letterboxed = await harness.pump(timeout: ViewportSpacingHarness.eventTimeout) {
            let snap = harness.snapshot
            return snap.effectiveGrid?.rows == 8
                && harness.topGap <= 1
                && harness.bottomGap > harness.cellHeightPoints * 2
                && snap.isLetterboxBorderVisible
        }
        #expect(letterboxed, """
            extreme shrink: eff \(harness.snapshot.effectiveGrid.map { "\($0.cols)x\($0.rows)" } ?? "nil"), \
            top gap \(harness.topGap)pt, bottom gap \(harness.bottomGap)pt, \
            border \(harness.snapshot.isLetterboxBorderVisible)
            """)
    }

    /// A dropped echo (RPC timeout) must self-heal: the coordinator calls
    /// `retryViewportReport`, the view re-reports, and a successful echo of the
    /// retry restores the full-height render.
    @Test("dropped echo self-heals through the viewport report retry")
    func droppedEchoRetriesAndFills() async throws {
        let harness = try ViewportSpacingHarness()
        defer { harness.tearDown() }

        let initial = try #require(await harness.waitForReport(after: 0))
        harness.echo(initial)
        #expect(await harness.waitForFill())

        // Open + echo so a real pin exists, then close with the echo DROPPED.
        // The composer band drives the shrink; keyboard toggles no longer
        // renegotiate the grid.
        let beforeOpen = harness.delegate.reports.count
        harness.view.setComposerBandHeight(ViewportSpacingHarness.tallComposerBand, animated: false)
        let openReport = try #require(await harness.waitForReport(after: beforeOpen))
        harness.echo(openReport)

        let beforeClose = harness.delegate.reports.count
        harness.view.setComposerBandHeight(0, animated: false)
        let closeReport = try #require(await harness.waitForReport(after: beforeClose))
        #expect(closeReport.rows > openReport.rows)

        // The Mac never answers the close report; the coordinator's nil-result
        // path re-arms the report.
        let beforeRetry = harness.delegate.reports.count
        harness.view.retryViewportReport()
        let retried = try #require(
            await harness.waitForReport(after: beforeRetry),
            "retryViewportReport never re-emitted the natural grid"
        )
        #expect(retried.rows == closeReport.rows)

        // The retry's echo lands; the render must reclaim the full viewport.
        harness.echo(retried)
        #expect(await harness.waitForFill(), "after retry echo: top gap \(harness.topGap)pt")
    }

    /// Reproduces #13474's relay feedback loop without timing luck:
    /// exhaust the timeout retry budget for one natural grid, then inject the
    /// stale-grid replay reassertion that used to reset that budget. Main would
    /// emit another report here and could repeat forever; the fixed path stays
    /// quiet until the phone's actual capacity changes.
    @Test("stale replay reasserts cannot reopen an exhausted viewport retry budget")
    func staleReplayReassertsStayBounded() async throws {
        let harness = try ViewportSpacingHarness()
        defer { harness.tearDown() }

        let initial = try #require(await harness.waitForReport(after: 0))
        harness.echo(initial)
        #expect(await harness.waitForFill())

        let beforeChange = harness.delegate.reports.count
        harness.view.setComposerBandHeight(
            ViewportSpacingHarness.tallComposerBand,
            animated: false
        )
        let unanswered = try #require(
            await harness.waitForReport(after: beforeChange),
            "natural-grid change never emitted its viewport report"
        )

        // Model three relay timeout callbacks. Each retry is allowed once and
        // emits the same natural grid with a new report ID.
        for _ in 0..<3 {
            let beforeRetry = harness.delegate.reports.count
            harness.view.retryViewportReport()
            let retry = try #require(
                await harness.waitForReport(after: beforeRetry),
                "bounded viewport retry did not emit"
            )
            #expect(retry.columns == unanswered.columns)
            #expect(retry.rows == unanswered.rows)
        }

        // One more timeout retires the unresolved negotiation without sending.
        let exhaustedCount = harness.delegate.reports.count
        harness.view.retryViewportReport()
        await harness.settle(0.3)
        #expect(harness.delegate.reports.count == exhaustedCount)

        // A stale full-grid replay now asks the view to reassert the same
        // capacity. Before #13474 this reset viewportReportRetries to zero and
        // restarted the loop. The exhausted grid now stays silent.
        harness.view.reassertViewportCapacityReport()
        await harness.settle(0.8)
        #expect(
            harness.delegate.reports.count == exhaustedCount,
            "stale replay reopened an exhausted viewport retry budget"
        )

        // A real capacity change owns a fresh budget and must still propagate.
        harness.view.setComposerBandHeight(
            ViewportSpacingHarness.tallComposerBand / 2,
            animated: false
        )
        let changed = try #require(
            await harness.waitForReport(after: exhaustedCount),
            "legitimate viewport change was suppressed after retry exhaustion"
        )
        #expect(changed.rows != unanswered.rows || changed.columns != unanswered.columns)
    }

    /// Mac-constrained rows LETTERBOX (main removed the stretch-to-fill
    /// auto-fit: the rendered font is always the user's explicit choice), and
    /// keyboard toggles change nothing about it: no report, no font change,
    /// no reflow — the grid is keyboard-invariant.
    @Test("mac-constrained rows letterbox at base font; keyboard toggles change nothing")
    func macShortWindowLetterboxesAndIgnoresKeyboard() async throws {
        let harness = try ViewportSpacingHarness()
        defer { harness.tearDown() }

        let initial = try #require(await harness.waitForReport(after: 0))
        #expect(initial.rows > 20)

        // The Mac window is 12 rows shorter than the phone's capacity; the
        // daemon min-per-axis echoes flow automatically from here on.
        let macGrid = (cols: initial.columns + 100, rows: initial.rows - 12)
        harness.delegate.autoEchoMacGrid = macGrid
        harness.echo(initial, macColumns: macGrid.cols, macRows: macGrid.rows)

        // The grant pins below capacity: top-pinned letterbox at the
        // user's base font (slack at the bottom), never a rescale. Wait for the
        // RENDER to reach the pin, not just the grant: the geometry pass that
        // shrinks the render to the granted rows runs asynchronously after
        // `applyConfirmedViewSize`, so the grant alone is still the
        // full-height render, and everything below compares against this
        // settled state.
        let letterboxed = await harness.pump(timeout: ViewportSpacingHarness.eventTimeout) {
            let snap = harness.snapshot
            return snap.effectiveGrid?.rows == macGrid.rows
                && self.renderMatchesPin(harness)
                && harness.topGap <= 1
                && harness.bottomGap > harness.cellHeightPoints
                && abs(snap.liveFontSize - snap.baseFontSize) < 0.5
        }
        #expect(letterboxed, """
            no letterbox: eff \(harness.snapshot.effectiveGrid.map { "\($0.cols)x\($0.rows)" } ?? "nil"), \
            top gap \(harness.topGap)pt, bottom gap \(harness.bottomGap)pt, \
            render \(harness.snapshot.renderRect.height)pt, \
            live font \(harness.snapshot.liveFontSize) vs base \(harness.snapshot.baseFontSize)
            """)

        // The 12 rows the Mac withheld are exactly the slack at the bottom:
        // the grid floors to whole cells, so the gap is 12 cells plus the
        // sub-cell remainder the natural grid could not use.
        let cell = harness.cellHeightPoints
        #expect(
            harness.bottomGap >= cell * 12 - 1 && harness.bottomGap <= cell * 13 + 1,
            "letterbox slack must be the 12 withheld rows: bottom gap \(harness.bottomGap)pt, cell \(cell)pt"
        )
        #expect(harness.snapshot.isLetterboxBorderVisible)

        // Keyboard toggles are invisible to the grid: no report, no font
        // change, no render movement in surface coordinates.
        let reportsBeforeKeyboard = harness.delegate.reports.count
        let settled = harness.snapshot
        harness.view.setKeyboardHeightForTesting(ViewportSpacingHarness.keyboardHeight)
        await harness.settle(1.0)
        #expect(harness.delegate.reports.count == reportsBeforeKeyboard)
        #expect(harness.snapshot.renderRect == settled.renderRect)
        #expect(abs(harness.snapshot.liveFontSize - harness.snapshot.baseFontSize) < 0.5)

        harness.view.setKeyboardHeightForTesting(0)
        await harness.settle(1.0)
        #expect(harness.delegate.reports.count == reportsBeforeKeyboard)
        #expect(harness.snapshot.renderRect == settled.renderRect)
        #expect(harness.topGap <= 1)
    }

    /// Whether the render rect currently reflects the effective pin (used to
    /// wait out the async geometry pass after a daemon push).
    private func renderMatchesPin(_ harness: ViewportSpacingHarness) -> Bool {
        let snap = harness.snapshot
        guard let eff = snap.effectiveGrid, snap.cellPixelSize.height > 0 else { return false }
        let expected = CGFloat(eff.rows) * snap.cellPixelSize.height / max(snap.screenScale, 1)
        return abs(snap.renderRect.height - expected) <= snap.cellPixelSize.height / max(snap.screenScale, 1) + 1
    }
}
#endif
