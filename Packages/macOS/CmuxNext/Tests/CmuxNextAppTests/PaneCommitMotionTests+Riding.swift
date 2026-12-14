import AppKit
import CmuxNextDesign
@testable import CmuxNextLayout
@testable import CmuxNextTerminal
import Testing

/// The test double of `PaneLayoutCommitTests` rides its pane's move, as a terminal's host does: its content has its
/// final size in the frame that shows a change. It writes down the move's begin and end it hears, and the word that
/// the move is a zoom (``rideLog``).
extension PaneLayoutCommitTests.Content: PaneCommitMotionRiding {
    func paneCommitMotionWillZoom() { rideLog.append("zoom") }
    func paneCommitMotionDidBegin() { rideLog.append("begin") }
    func paneCommitMotionDidEnd() { rideLog.append("end") }

    private static var rideLogKey: UInt8 = 0

    /// The begins and ends this view heard, in order. Kept on the view, so it goes with it: a view made at a dead one's
    /// address (a split's new pane) never reads what that one heard.
    var rideLog: [String] {
        get { objc_getAssociatedObject(self, &PaneLayoutCommitTests.Content.rideLogKey) as? [String] ?? [] }
        set { objc_setAssociatedObject(self, &PaneLayoutCommitTests.Content.rideLogKey, newValue, .OBJC_ASSOCIATION_RETAIN_NONATOMIC) }
    }
}

/// `PaneCommitMotionTests`, who moves: the product's default, a fixture that pins the motion, which pane content
/// rides, an act with a pane that does not ride, and a content that keeps its own old picture.
extension PaneCommitMotionTests {
    /// A pane content as the app builds it: a container with one content area that fills it.
    static func content() -> (view: NSView, area: PaneContentAreaView) {
        let view = NSView(frame: CGRect(x: 0, y: 0, width: 400, height: 300))
        let area = PaneContentAreaView(frame: view.bounds)
        view.addSubview(area)
        return (view, area)
    }

    /// With no pin of a test, the pane animations setting at its default and Reduce Motion off, a split moves its
    /// panes: the motion is on in the product's default.
    @Test func byDefaultASplitMovesItsPanes() throws {
        let begun = try Self.begin(Self.split, off: "no pin")
        defer { begun.harness.window.closeAfterTest() }
        let context = begun.harness.root.context
        try #require(context.reduceMotionOverride == nil && context.commitMotionOverride == nil, "SETUP: the context has a pin")
        #expect(context.animatesPaneLayout, "SETUP: the pane animations setting is not at its default")
        let on = !context.reduceMotion && context.animatesPaneLayout
        #expect(context.movesPanesAtCommit == on, "with no pin the switch is \(context.movesPanesAtCommit); Reduce Motion is \(context.reduceMotion)")
        #expect(Self.inFlight(begun.screen) == on, "with no pin, the pane animations on and Reduce Motion \(context.reduceMotion) a split's panes move: \(!on)")
    }

    /// A fixture that pins Reduce Motion to off and does not ask for the motion gets none: a split shows in one
    /// frame, as before the motion. Each fixture that counts the frames of a change stands on this.
    @Test func aFixtureThatPinsTheMotionGetsNoMoveUnlessItAsks() throws {
        let (before, after) = Commit.layouts(of: Commit.Change(name: Self.split.name, holds: false))
        let harness = Commit.Harness(before, focused: Commit.left, holds: false)
        defer { harness.window.closeAfterTest() }
        Commit.rest(harness)
        let screen = try #require(harness.screen)
        let context = harness.root.context
        try #require(context.reduceMotionOverride == false && context.commitMotionOverride == nil, "SETUP: the fixture does not pin the motion as the old fixtures do")
        #expect(!context.movesPanesAtCommit, "a fixture that pins Reduce Motion to off and asks for no motion has the switch on")
        harness.model.apply(screens: after)
        let new = Commit.Rest(harness.model.screens, in: screen, style: context.style)
        harness.root.syncWithModel()
        let asks = harness.root.advanceFrame(Self.dt)
        #expect(new.isShown(by: Commit.shown(screen)), "the first frame after the split does not show its layout alone: \(Commit.shown(screen).panes)")
        #expect(!Self.inFlight(screen), "a pane has a move on its layer in a fixture that did not ask for the motion")
        #expect(!asks || !harness.root.advanceFrame(Self.dt) || !harness.root.advanceFrame(Self.dt), "frames run on after a split with the motion off")
    }

    /// An external unhosted child window view: opts out of commit-motion riding because the clip cannot cut its window.
    final class OwnWindowView: NSView, PaneContentOwnWindow {
        var drawsInOwnWindow = true
    }

    /// Riding is default-on for all in-window pane views with non-degenerate (`>= 1x1 pt`) area. Only views drawing
    /// in an external window (`PaneContentOwnWindow.drawsInOwnWindow == true`) or degenerate `< 1 pt` areas opt out.
    @Test func aPaneWhoseAreaShowsATerminalRides() {
        let (view, area) = Self.content()
        let terminal = TerminalHostView()
        terminal.frame = area.bounds
        area.addSubview(terminal)
        #expect(view.paneRidesCommitMotion, "a terminal's host fills the pane's content area and the pane does not ride")
        let inWindowCover = NSView(frame: area.bounds)
        area.addSubview(inWindowCover)
        #expect(view.paneRidesCommitMotion, "an in-window view filling the area should ride by default")
        let ownWindow = OwnWindowView(frame: area.bounds)
        area.addSubview(ownWindow)
        #expect(!view.paneRidesCommitMotion, "a view drawing in its own window fills the area over the terminal and the pane rides")
        #expect(view.paneCommitMotionOptOutReason?.contains("draws in own window") == true)
        ownWindow.isHidden = true
        #expect(view.paneRidesCommitMotion, "a hidden own-window view over the terminal stops the ride")
        ownWindow.isHidden = false
        ownWindow.drawsInOwnWindow = false
        #expect(view.paneRidesCommitMotion, "an own-window view currently hosted in-window should ride")
        ownWindow.drawsInOwnWindow = true
        ownWindow.frame = CGRect(x: 0, y: 0, width: area.bounds.width, height: 30)
        #expect(view.paneRidesCommitMotion, "a bar over only part of the area stops the ride")
        inWindowCover.isHidden = true
        terminal.isHidden = true
        #expect(!view.paneRidesCommitMotion, "an area whose visible direct subview draws in its own window should not ride")
        ownWindow.isHidden = true
        #expect(view.paneRidesCommitMotion, "a non-degenerate empty in-window area should ride by default")
    }

    /// Non-degenerate areas and plain in-window views ride by default; degenerate `< 1 pt` areas opt out with a reason.
    @Test func aPaneThatWaitsForItsTerminalRides() {
        let (view, area) = Self.content()
        #expect(view.paneRidesCommitMotion, "a non-degenerate empty area should ride by default")
        area.waitingGround = CGColor(gray: 0.1, alpha: 1)
        #expect(view.paneRidesCommitMotion, "an area that waits for its terminal does not ride")
        #expect(NSView(frame: view.frame).paneRidesCommitMotion, "a non-degenerate plain in-window view should ride by default")
        #expect(!NSView(frame: .zero).paneRidesCommitMotion, "a degenerate 0x0 view should opt out of riding")
        #expect(NSView(frame: .zero).paneCommitMotionOptOutReason?.contains("degenerate area") == true)
        area.frame = CGRect(x: 0, y: 0, width: 400, height: 0.5)
        #expect(!view.paneRidesCommitMotion, "an area shorter than 1 pt should opt out of riding")
    }

    /// An act whose panes do not all ride (one draws in its own unhosted window) shows in one frame. No pane moves,
    /// the frame that shows the act has its layout alone (the closed pane is hidden in it), and no frame runs on.
    @Test(arguments: [PaneCommitMotionTests.split, PaneCommitMotionTests.close])
    func anActWithAPaneThatDoesNotRideShowsInOneFrame(_ act: Act) throws {
        var placed = false
        let begun = try Self.begin(act) { harness in
            guard let content = harness.provider.contents[Commit.left] else { return }
            let area = PaneContentAreaView(frame: content.bounds)
            area.autoresizingMask = [.width, .height]
            let page = OwnWindowView(frame: area.bounds)
            page.autoresizingMask = [.width, .height]
            area.addSubview(page)
            content.addSubview(area)
            placed = true
        }
        defer { begun.harness.window.closeAfterTest() }
        try #require(placed, "SETUP: the pane has no content")
        let rides = begun.harness.provider.contents[Commit.left]?.paneRidesCommitMotion
        try #require(rides == false, "SETUP: a pane whose area shows an own-window view rides: \(String(describing: rides))")
        #expect(begun.harness.root.context.movesPanesAtCommit, "SETUP: the motion is off")
        #expect(begun.new.isShown(by: Commit.shown(begun.screen)), "the first frame after the act does not show its layout alone: \(Commit.shown(begun.screen).panes)")
        #expect(!Self.inFlight(begun.screen), "a pane has a move on its layer in an act with a pane that does not ride")
        #expect(!begun.harness.root.advanceFrame(Self.dt) || !begun.harness.root.advanceFrame(Self.dt), "frames run on after an act that shows in one frame")
    }

    /// A content that keeps its own old picture and rides, in a content area of the double's view.
    final class Holder: NSView, PaneCommitMotionHolding, PaneCommitMotionRiding {
        weak var content: PaneLayoutCommitTests.Content?
        var log: [String] = []
        var paneCommitMotionHoldKind: PaneCommitMotionHoldKind { .ownPicture }
        func beginPaneCommitMotionHold() { log.append("begin at \(content?.sizes.count ?? -1) sizes") }
        func endPaneCommitMotionHold() { log.append("end") }
    }

    /// A split's old pane gets smaller. A content that keeps its own old picture hears the start of its hold before
    /// its pane's content hears a size, gets no ground strip, and hears the end one time, in the frame that ends the
    /// motion.
    @Test func aContentThatKeepsItsOwnPictureHearsItsHoldAroundTheMotion() throws {
        let holder = Holder()
        var sizes = -1
        let begun = try Self.begin(Self.split) { harness in
            guard let content = harness.provider.contents[Commit.left] else { return }
            let area = PaneContentAreaView(frame: content.bounds)
            area.autoresizingMask = [.width, .height]
            holder.frame = area.bounds
            holder.autoresizingMask = [.width, .height]
            holder.content = content
            area.addSubview(holder)
            content.addSubview(area)
            sizes = content.sizes.count
        }
        defer { begun.harness.window.closeAfterTest() }
        try #require(sizes >= 0, "SETUP: the pane has no content")
        try #require(Self.inFlight(begun.screen), "no pane moves: the split shows in one frame")
        #expect(holder.log == ["begin at \(sizes) sizes"], "in the frame that shows the split the holder heard \(holder.log)")
        let host = try #require(Self.hosts(of: begun.screen)[Commit.left])
        let strips = (host.layer?.sublayers ?? []).filter { $0.name == Self.groundStrip }
        #expect(strips.isEmpty, "a content that keeps its own picture has a ground strip beside it")
        var frame = 1
        while Self.inFlight(begun.screen), frame < Commit.frames {
            #expect(holder.log.count == 1, "frame \(frame) of the motion: the holder heard \(holder.log)")
            _ = begun.harness.root.advanceFrame(Self.dt)
            frame += 1
        }
        #expect(holder.log == ["begin at \(sizes) sizes", "end"], "after the motion's end the holder heard \(holder.log)")
    }
}
