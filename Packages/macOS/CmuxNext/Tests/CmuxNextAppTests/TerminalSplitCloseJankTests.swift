import AppKit
@testable import CmuxNextApp
import CmuxNextBridge
import CmuxNextCompat
@testable import CmuxNextLayout
@testable import CmuxNextTerminal
import CmuxNextTestSupport
import Foundation
import GhosttyNextKit
import Testing

/// Repro and regression suite for terminal split/close jank on primary-screen terminals
/// (e.g. a shell with scrollback whose cursor sits on the bottom row).
///
/// Observed defects on vertical split (`Cmd-Shift-D`) and pane close (`Cmd-W`):
/// 1. Closing a split below a primary-screen terminal whose cursor is on the last row pins the
///    held old-height surface to `.bottom` of the newly grown `TerminalHostView`, leaving a huge
///    blank gap at the top under the tab bar while `holdsForCommitMotion` blocks the already-drawn
///    `GHOSTTY_HOST_FRAME_READY` frame until the motion ends.
/// 2. Splitting a primary-screen terminal triggers `placeSurface()` on frame 0 while
///    `ridesCommitMotion == false` (picking `anchor = .bottom`), then `panesPlaced()` sets
///    `ridesCommitMotion = true`; any subsequent `TerminalHostView.layout()` during the motion
///    skips the `!ridesCommitMotion` branch and flips `anchor` to `.top`, teleporting the text
///    to the top (chopping off the prompt) until the new frame lands.
@MainActor @Suite(.serialized, .closesItsWindows, .timeLimit(.minutes(1)),
                  .enabled(if: ["CMUX_TEST_REQUIRE_GUI", "CMUX_CI_DISPLAY_ROUTED"].contains { ProcessInfo.processInfo.environment[$0] == "1" }))
struct TerminalSplitCloseJankTests {
    typealias Frames = TerminalKeyResizeFrameTests

    static let singleP1 = [LayoutScreen(id: "s", name: "s", layout: .columns([
        LayoutColumn(id: "c0", width: 1, root: .leaf("p1")),
    ]))]

    static let twoStacked = [LayoutScreen(id: "s", name: "s", layout: .columns([
        LayoutColumn(id: "c0", width: 1, root: .split("x", axis: .vertical, ratio: 0.5, a: .leaf("p1"), b: .leaf("p2"))),
    ]))]

    static let threeStacked = [LayoutScreen(id: "s", name: "s", layout: .columns([
        LayoutColumn(id: "c0", width: 1, root: .split(
            "x", axis: .vertical, ratio: 1.0 / 3.0,
            a: .leaf("p1"),
            b: .split("y", axis: .vertical, ratio: 0.5, a: .leaf("p2"), b: .leaf("p3"))
        )),
    ]))]

    private static func makeVerticalRig() async throws -> Frames.PaneScreen {
        let rig = try await Frames.PaneScreen(axis: .vertical, announcesGrids: true)
        rig.root.context.commitMotionOverride = true
        await Frames.settle(rig)
        return rig
    }

    private static func stateName(_ state: ghostty_host_frame_e) -> String {
        switch state {
        case GHOSTTY_HOST_FRAME_NONE: "none"
        case GHOSTTY_HOST_FRAME_HIDDEN: "hidden"
        case GHOSTTY_HOST_FRAME_SHOWN: "shown"
        case GHOSTTY_HOST_FRAME_READY: "ready"
        case GHOSTTY_HOST_FRAME_READY_PROGRAM: "ready_program"
        case GHOSTTY_HOST_FRAME_PRESENTED: "presented"
        case GHOSTTY_HOST_FRAME_PENDING: "pending"
        case GHOSTTY_HOST_FRAME_HELD: "held"
        default: "other(\(state.rawValue))"
        }
    }

    @Test func closingBottomSplitNeverLeavesTopBlankGapOnPrimaryScreenTerminal() async throws {
        let rig = try await Self.makeVerticalRig()
        defer { rig.close() }
        let screen = try #require(rig.root.screenViews.values.first)
        let host = rig.sessions[0].view
        let surface = rig.sessions[0].surfaceView
        let presenter = TerminalFramePresenter.forWindow(rig.window)

        let beforeHeight = host.bounds.height
        try #require(surface.lane?.showsAlternateScreen == false, "SETUP: p1 must be on primary screen")

        // Close p2 so p1 grows vertically to fill the column (Cmd-W on bottom split).
        rig.model.apply(screens: Self.singleP1)
        rig.root.syncWithModel()
        // Wait briefly for draw-ahead frame to be ready, just as real display ticks do.
        _ = await Frames.commits(rig, seconds: 1) { _ in
            surface.frameOwnership.ahead != nil && surface.hostFrame(present: false) == GHOSTTY_HOST_FRAME_READY
        }

        var topGaps: [String] = []
        var heldWhileReady = 0
        var trace: [String] = []

        for step in 1...60 {
            _ = await Frames.stepFrame(rig)
            let area = host.terminalBounds
            let topGap = area.maxY - surface.frame.maxY
            let heightLag = area.height - surface.frame.height
            let state = surface.hostFrame(present: false)
            let line = "f\(step) hostH=\(Int(area.height)) surfY=\(Int(surface.frame.minY)) surfH=\(Int(surface.frame.height)) "
                + "topGap=\(Int(topGap)) anchor=\(surface.frameOwnership.anchor) state=\(Self.stateName(state)) "
                + "rides=\(host.ridesCommitMotion) motion=\(screen.zoomDim.motion.inFlight) wait=\(presenter.isWaiting(surface))"
            trace.append(line)
            if topGap > 1 {
                topGaps.append(line)
            }
            if heightLag > 1, state == GHOSTTY_HOST_FRAME_READY, presenter.isWaiting(surface) {
                heldWhileReady += 1
            }
            if !screen.zoomDim.motion.inFlight && !presenter.isWaiting(surface) && abs(heightLag) <= 1 {
                break
            }
            await Frames.refreshOfTime()
        }

        print("REPRO CLOSE (\(Int(beforeHeight)) -> \(Int(host.bounds.height))):\n" + trace.prefix(20).joined(separator: "\n"))
        #expect(topGaps.isEmpty,
                "closing bottom split left a top blank gap in \(topGaps.count) frames:\n\(topGaps.prefix(6).joined(separator: "\n"))")
        #expect(heldWhileReady == 0,
                "closing bottom split held an already-drawn primary-screen READY frame for \(heldWhileReady) frames:\n\(trace.prefix(10).joined(separator: "\n"))")
    }

    @Test func splittingDownNeverFlipsAnchorOrHoldsReadyPrimaryScreenFrame() async throws {
        let rig = try await Self.makeVerticalRig()
        defer { rig.close() }
        let screen = try #require(rig.root.screenViews.values.first)
        let host = rig.sessions[0].view
        let surface = rig.sessions[0].surfaceView
        let presenter = TerminalFramePresenter.forWindow(rig.window)

        let beforeHeight = host.bounds.height
        try #require(surface.lane?.showsAlternateScreen == false, "SETUP: p1 must be on primary screen")

        // Split down to 3 stacked panes so p1 shrinks from 1/2 to 1/3 height (Cmd-Shift-D).
        rig.model.apply(screens: Self.threeStacked)
        rig.root.syncWithModel()
        _ = await Frames.commits(rig, seconds: 1) { _ in
            surface.frameOwnership.ahead != nil && surface.hostFrame(present: false) == GHOSTTY_HOST_FRAME_READY
        }

        var origins: [(step: Int, minY: CGFloat, maxY: CGFloat, anchor: PaneMotionAnchor, height: CGFloat)] = []
        var heldWhileReady = 0
        var trace: [String] = []

        for step in 1...60 {
            _ = await Frames.stepFrame(rig)
            // On step 2, simulate a normal chrome/focus layout pass on the host during commit motion.
            if step == 2 {
                host.needsLayout = true
                host.layoutSubtreeIfNeeded()
                await Frames.commit()
            }
            let area = host.terminalBounds
            let state = surface.hostFrame(present: false)
            let heightDiff = abs(area.height - surface.frame.height)
            let line = "f\(step) hostH=\(Int(area.height)) surfY=\(Int(surface.frame.minY)) surfH=\(Int(surface.frame.height)) "
                + "anchor=\(surface.frameOwnership.anchor) state=\(Self.stateName(state)) "
                + "rides=\(host.ridesCommitMotion) motion=\(screen.zoomDim.motion.inFlight) wait=\(presenter.isWaiting(surface))"
            trace.append(line)
            if heightDiff > 1 {
                origins.append((step, surface.frame.minY, surface.frame.maxY, surface.frameOwnership.anchor, surface.frame.height))
                if state == GHOSTTY_HOST_FRAME_READY, presenter.isWaiting(surface) {
                    heldWhileReady += 1
                }
            }
            if !screen.zoomDim.motion.inFlight && !presenter.isWaiting(surface) && heightDiff <= 1 {
                break
            }
            await Frames.refreshOfTime()
        }

        let distinctAnchors = Set(origins.map(\.anchor))
        print("REPRO SPLIT (\(Int(beforeHeight)) -> \(Int(host.bounds.height))):\n" + trace.prefix(20).joined(separator: "\n"))
        #expect(distinctAnchors.count <= 1,
                "split flipped surface anchor mid-motion (\(origins)):\n\(trace.prefix(10).joined(separator: "\n"))")
        #expect(heldWhileReady == 0,
                "split held an already-drawn primary-screen READY frame for \(heldWhileReady) frames:\n\(trace.prefix(10).joined(separator: "\n"))")
    }
}
