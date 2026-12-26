import AppKit
@testable import CmuxNextApp
import CmuxNextDesign
import CmuxNextSettings
import CmuxNextTabs
@testable import CmuxNextTerminal
import CmuxNextTerminalGeometry
import CmuxNextTestSupport
import Foundation
import Testing

/// Feedback reveal-resize-bounce (cmux NIGHTLY a88f6b6): showing a workspace sent its terminals' PTYs a wrong size for
/// 5-60 ms (54x208, 53x205, 54x208). The reveal sized the surface to its predicted frame (`prepareForReveal`) and, the
/// size differing from its last frame, reported that grid at once as a forced report (`revealEarlyGrid`); the layout
/// then gave the surface its real frame, the grid the PTY already had, and reported that too. A program that reads its
/// size late (an attached Claude Code session) saw no change, did not repaint, and kept rows the smaller size moved.
/// The predicted grid now waits for the reveal's layout: the layout's grid replaces it, and a grid the PTY has sends
/// nothing. A reveal at a size that really changed still sends its grid once, in the same layout pass.
@MainActor @Suite(.serialized, .closesItsWindows) struct TerminalRevealBounceTests {
    struct Rig {
        let io: GridRecordingTerminalIO
        let session: TerminalSession
        let window: NSWindow
        let workspace: NSView

        init() throws {
            _ = NSApplication.shared
            _ = GhosttyRuntime.shared
            io = GridRecordingTerminalIO()
            session = TerminalSession(io: io)
            try #require(session.surfaceView.surface != nil, "libghostty created no surface")
            window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 900, height: 600), styleMask: [.borderless],
                              backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            workspace = NSView(frame: NSRect(x: 0, y: 0, width: 900, height: 600))
            window.contentView = workspace
            session.view.frame = workspace.bounds
            workspace.addSubview(session.view)
            workspace.layoutSubtreeIfNeeded()
        }

        func grids() async -> [TerminalGridSize] {
            session.surfaceView.bridge.takeUnretainedValue().input.focusGained()
            return await io.gridsUntilMarker()
        }

        /// The surface showed a frame at its current size, as a shown terminal has before it is hidden: the next reveal
        /// at another size is a size-changed reveal (`isSizeChangedReveal`, the path that reported the predicted grid).
        func commitShownFrame() {
            let surface = session.surfaceView
            surface.presentation.didCommitFrame(size: surface.bounds.size, scale: 2, generation: surface.frameOwnership.resizeGeneration)
        }

        func close() {
            io.finish()
            window.close()
        }
    }

    /// The report's bounce: a reveal predicts a host 3 cells narrower and a row shorter than its layout gives it. The
    /// PTY has the layout's grid, so nothing goes: no SIGWINCH.
    @Test func aRevealWhoseLayoutCorrectsThePredictedSizeSendsThePTYNothing() async throws {
        let rig = try Rig()
        defer { rig.close() }
        _ = await rig.grids()
        let had = try #require(rig.session.diagnostics.fitGrid)
        let cell = rig.session.model.cellPixelSize
        try #require(cell.width > 0 && cell.height > 0, "no cell size")
        rig.commitShownFrame()

        rig.workspace.isHidden = true
        let predicted = NSRect(x: 0, y: 0, width: 900 - 3 * cell.width / 2 - 2, height: 600 - cell.height / 2 - 1)
        rig.session.view.prepareForReveal(targetRect: predicted, scale: 2)
        rig.workspace.isHidden = false // the reveal: the predicted size goes to Ghostty, its grid waits
        let predictedGrid = try #require(rig.session.surfaceView.fittedGrid)
        try #require(predictedGrid != had, "the predicted size \(predicted.size) did not change the grid \(had)")
        rig.session.view.frame = rig.workspace.bounds // the layout's frame, in the same turn
        rig.workspace.layoutSubtreeIfNeeded()
        let sent = await rig.grids()
        #expect(sent.isEmpty, "the reveal sent the PTY \(sent): a bounce through the predicted grid \(predictedGrid)")
        #expect(rig.session.diagnostics.fitGrid == had)
        #expect(!rig.session.surfaceView.gridReports.isWaiting, "a grid still waits after the reveal's layout")
    }

    /// A real resize on reveal (the window grew while the workspace was hidden): the predicted size is right, the
    /// layout keeps it, and its grid goes once, at the reveal's layout.
    @Test func aRevealAtANewSizeTheLayoutKeepsSendsItsGridOnce() async throws {
        let rig = try Rig()
        defer { rig.close() }
        _ = await rig.grids()
        let had = try #require(rig.session.diagnostics.fitGrid)
        rig.commitShownFrame()

        rig.workspace.isHidden = true
        let grown = NSRect(x: 0, y: 0, width: 780, height: 520)
        rig.session.view.prepareForReveal(targetRect: grown, scale: 2)
        rig.workspace.isHidden = false
        rig.workspace.layoutSubtreeIfNeeded()
        let sent = await rig.grids()
        let fit = try #require(rig.session.diagnostics.fitGrid)
        #expect(fit != had)
        #expect(sent == [fit], "the reveal at a new size sent \(sent), not its grid \(fit) once")
    }

    /// A reveal prepared while the terminal is still shown (its workspace shown again before it hid): the predicted
    /// frame reaches the surface while it is shown, and its grid waits for the layout too. A dev build with an injected
    /// misprediction bounced every reveal this way (88x103, 87x100, 88x103 in 1-3 ms).
    @Test func aRevealPreparedWhileShownSendsThePTYNothing() async throws {
        let rig = try Rig()
        defer { rig.close() }
        _ = await rig.grids()
        let had = try #require(rig.session.diagnostics.fitGrid)
        let cell = rig.session.model.cellPixelSize
        try #require(cell.width > 0 && cell.height > 0, "no cell size")
        rig.commitShownFrame()

        let predicted = NSRect(x: 0, y: 0, width: 900 - 3 * cell.width / 2 - 2, height: 600 - cell.height / 2 - 1)
        rig.session.view.prepareForReveal(targetRect: predicted, scale: 2)
        rig.session.view.frame = rig.workspace.bounds
        rig.workspace.layoutSubtreeIfNeeded()
        let sent = await rig.grids()
        #expect(sent.isEmpty, "a reveal prepared while shown sent the PTY \(sent)")
        #expect(rig.session.diagnostics.fitGrid == had)
    }

    /// A reveal whose layout lands at a third size sends only that size: never the predicted grid.
    @Test func aRevealWhoseLayoutLandsElsewhereSendsOnlyTheLayoutsGrid() async throws {
        let rig = try Rig()
        defer { rig.close() }
        _ = await rig.grids()
        rig.commitShownFrame()

        rig.workspace.isHidden = true
        rig.session.view.prepareForReveal(targetRect: NSRect(x: 0, y: 0, width: 700, height: 450), scale: 2)
        rig.workspace.isHidden = false
        rig.session.view.frame = NSRect(x: 0, y: 0, width: 820, height: 540)
        rig.workspace.layoutSubtreeIfNeeded()
        let sent = await rig.grids()
        let fit = try #require(rig.session.diagnostics.fitGrid)
        #expect(sent == [fit], "the reveal sent \(sent), not only the layout's grid \(fit)")
    }
}

/// The reveal's prediction (`PaneContentView.prepareForReveal` -> `paneTargetHostBounds` ->
/// `TerminalHostView.prepareForReveal` -> `targetSurfaceFrame`) against the frame the pane's layout gives the terminal:
/// equal frames give equal grids at every font size. Single panes and split halves, tab bar top or bottom, a hidden
/// strip, vertical tabs (collapsed, expanded), 1x and 2x, the scroller styles, an accessory under the terminal.
@MainActor @Suite(.serialized, .closesItsWindows) struct TerminalRevealPredictionTests {
    enum Tabs: CaseIterable { case top, bottom, hidden, verticalCollapsed, verticalExpanded }

    /// Pane sizes: a full single pane at the report's size (54x208 at a 13 pt font), its split halves, a small pane.
    static let paneSizes: [CGSize] = [CGSize(width: 1702, height: 958), CGSize(width: 847, height: 958),
                                      CGSize(width: 1702, height: 475), CGSize(width: 523.5, height: 311)]
    /// Cell sizes in pixels at 2x for fonts from 10 to 18 pt (Ghostty's cell of the default font family).
    static let cellPixels: [CGSize] = [CGSize(width: 12, height: 26), CGSize(width: 16, height: 34),
                                       CGSize(width: 17, height: 36), CGSize(width: 22, height: 46)]
    /// Ghostty's window padding at 2x (2 pt each side, the default) and none.
    static let paddingPixels: [CGFloat] = [8, 0]

    static func grid(of size: CGSize, scale: CGFloat, cell: CGSize, padding: CGFloat) -> TerminalGridSize {
        TerminalGridSize(columns: Int(((size.width * scale).rounded(.down) - padding) / cell.width),
                         rows: Int(((size.height * scale).rounded(.down) - padding) / cell.height))
    }

    func pane(_ tabs: Tabs, size: CGSize, scale: CGFloat) -> (PaneContentView, TerminalHostView) {
        let pane = PaneContentView(stripModel: TabStripModel(), reveal: LaunchReveal(deadline: .zero))
        pane.explicitBackingScale = scale
        switch tabs {
        case .top: pane.barPosition = .top
        case .bottom: pane.barPosition = .bottom
        case .hidden: pane.hidesStrip = true
        case .verticalCollapsed: pane.showStrip(hidden: false, vertical: PaneVerticalTabs(collapsed: true, expandsOnHover: false))
        case .verticalExpanded: pane.showStrip(hidden: false, vertical: PaneVerticalTabs(collapsed: false, expandsOnHover: false))
        }
        pane.frame = NSRect(origin: .zero, size: size)
        let host = TerminalHostView(initialFrame: NSRect(x: 0, y: 0, width: 400, height: 300), initialScale: scale)
        _ = pane.show(host)
        pane.layoutSubtreeIfNeeded()
        return (pane, host)
    }

    @Test(arguments: Tabs.allCases)
    func theRevealPredictsTheFrameThePanesLayoutGivesTheTerminal(tabs: Tabs) throws {
        for scale in [CGFloat(1), 2] {
            for size in Self.paneSizes {
                let (pane, host) = pane(tabs, size: size, scale: scale)
                let laidOut = host.frame
                // Parked away (another size meanwhile), then revealed at the pane's size.
                host.frame = NSRect(x: 0, y: 0, width: 640, height: 400)
                pane.prepareForReveal(targetRect: NSRect(origin: .zero, size: size), scale: scale)
                let predictedHost = host.frame
                let predictedSurface = host.targetSurfaceFrame(for: predictedHost.size)
                pane.needsLayout = true
                pane.layoutSubtreeIfNeeded()
                let finalHost = host.frame
                let finalSurface = host.surfaceSize(forHostSize: finalHost.size)
                let label = "\(tabs) \(size) @\(scale)x"
                #expect(predictedHost.size == finalHost.size, "\(label): host predicted \(predictedHost.size), laid out \(finalHost.size)")
                #expect(finalHost.size == laidOut.size, "\(label): the layout moved the host from \(laidOut.size) to \(finalHost.size)")
                #expect(predictedSurface.size == finalSurface, "\(label): surface predicted \(predictedSurface.size), placed \(finalSurface)")
                for cell in Self.cellPixels {
                    for padding in Self.paddingPixels {
                        let predicted = Self.grid(of: predictedSurface.size, scale: scale, cell: cell, padding: padding)
                        let placed = Self.grid(of: finalSurface, scale: scale, cell: cell, padding: padding)
                        #expect(predicted == placed, "\(label) cell \(cell) padding \(padding): \(predicted) then \(placed)")
                    }
                }
            }
        }
    }

    /// The scroller strip: the prediction (`TerminalHostView.surfaceWidth`, the pinned native style) and the placement
    /// (`scrollerWidth`, the built scroller's) reserve the same strip, before and after the scroller is built.
    @Test func theRevealAndThePlacementReserveTheSameScrollerStrip() {
        let host = TerminalHostView(initialFrame: NSRect(x: 0, y: 0, width: 800, height: 600), initialScale: 2)
        host.layoutSubtreeIfNeeded()
        let reserved = TerminalScroller.reservedWidth(for: SystemScrollers.nativeStyle)
        #expect(TerminalHostView.surfaceWidth(hostWidth: 800) == 800 - reserved)
        #expect(host.scrollerWidth == reserved, "the placed surface reserves \(host.scrollerWidth) pt, the prediction \(reserved)")
        for size in [CGSize(width: 800, height: 600), CGSize(width: 1702, height: 958)] {
            #expect(host.targetSurfaceFrame(for: size).size == host.surfaceSize(forHostSize: size))
        }
    }

    /// An accessory under the terminal (the TextBox): the prediction and the placement take the same strip.
    @Test func theRevealAndThePlacementTakeTheSameAccessoryStrip() {
        let host = TerminalHostView(initialFrame: NSRect(x: 0, y: 0, width: 800, height: 600), initialScale: 2)
        let accessory = NSView()
        accessory.translatesAutoresizingMaskIntoConstraints = false
        accessory.heightAnchor.constraint(equalToConstant: 44).isActive = true
        host.bottomAccessory = accessory
        host.layoutSubtreeIfNeeded()
        for size in [CGSize(width: 800, height: 600), CGSize(width: 1702, height: 958), CGSize(width: 300, height: 30)] {
            let predicted = host.targetSurfaceFrame(for: size).size
            #expect(predicted == host.surfaceSize(forHostSize: size), "\(size): predicted \(predicted), placed \(host.surfaceSize(forHostSize: size))")
        }
    }
}
