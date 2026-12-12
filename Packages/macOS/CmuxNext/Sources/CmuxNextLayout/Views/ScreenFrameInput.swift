import AppKit
import CmuxNextDesign

/// What a screen shows once per display frame (`ScreenContentView.frameInput`): its strip pan's events
/// (`ScreenContentView.presentPan`) and the presentation the frame tick's input held (`LayoutFrameInput`).
struct ScreenFrameInput {
    /// A strip pan event showed in the current display frame (`presentPan`); the frame's tick clears it
    /// (`displayFrameBegan`).
    var panPresentedInFrame = false
    /// Strip pan events reduced but not shown yet: the next frame tick shows them in one presentation.
    var panPresentationPending = false
    /// Frame ticks the pan still keeps after its last event (`displayFrameBegan`).
    var panTicksLeft = 0
    /// A presentation asked for while the frame tick's input held them (`LayoutViewContext.holdsPresentations`): the
    /// frame's one pass shows it.
    var presentationWaiting = false
    /// A structural change that snapped waits for the next frame tick, its terminals' new sizes drawn ahead in its turn
    /// (`ScreenContentView+SnapFrame`, CLOSE MOTION 3).
    var snapWaitsForContent = false
    /// Frame ticks the held snap waited for its contents.
    var snapRefreshesWaited = 0
    /// The panes that change took out, shown as they were until it shows.
    var snapDeparted: [PaneID] = []
    /// The dividers that change took out, shown where they were until it shows.
    var snapDepartedDividers: [DividerHandleView] = []
    /// The panes that change brings back from a zoom's cover: hidden until it shows, then shown at their places.
    var snapReturning: [PaneID] = []
    /// A layout change reconciled that no pass has begun to show. The pass that shows it brings along what follows the
    /// panes (``ScreenContentView/beginShowingChange()``): the docks' backdrops, the stacking order, the rings and dims.
    var changeIsUnshown = false
    /// That change is a timed transition (a split, a close, a zoom, an unzoom): the pass that shows it is its first
    /// frame (`ScreenContentView+FrameTiming`). The panes from before it: the ones it adds are the others.
    var timedChange: TransitionFrameLog.Transition?
    var timedPanesBefore: Set<PaneID> = []
    /// The rings and dims the model asked for while that change was not shown: applied in the pass that shows it.
    var heldChrome: (@MainActor () -> Void)?
    /// The panes a layout change brought into this screen that no pass has begun to show: from the change's update
    /// until the pass that places them (`ScreenContentView+PlaceWork`).
    var unplaced: Set<PaneID> = []
    /// The panes such a change took out of this screen, shown as they were until that pass hides them
    /// (``snapDeparted``, which the pass empties after it ran the work kept for them).
    var leaving: Set<PaneID> = []
    /// What that pass runs before it places and hides them (``ScreenContentView/beforePlacing(_:_:_:)``).
    var placeWork = PlaceWork()
    /// The producers a change resized (``PaneCommitSurface``) that have not all reported ready, by pane: whether each
    /// reported, the change that asked them (a newer change of the pane makes an older report void), and which views
    /// they are (``Asked``: one the pane's content no longer names owes nothing, `ScreenContentView.owesReport`). The
    /// held change waits for them at most `ScreenContentView.commitBound` frame ticks. A pane stays here from the
    /// change's turn until its last producer reports, which can be after the change showed (a late pane).
    var commitSurfaces: [PaneID: (generation: UInt64, ready: [Bool], asked: [Asked])] = [:]
    var commitGeneration: UInt64 = 0
    /// The panes the held change resizes and waits for (``commitSurfaces``), at most
    /// `ScreenContentView.commitBound` ticks.
    var commitAwaited: Set<PaneID> = []
    /// The panes the held snap resized (``holdsSnapForContent``): notified via `notifyPaneMotionSettled()`
    /// when `presentHeldSnap()` commits so in-tree Chromium pages flush their geometry immediately.
    var snapResizedPanes: Set<PaneID> = []
    /// The panes the held snap brings in (``holdsSnapForContent``: no size before it, a split's new pane). The snap
    /// waits for their content's first picture with its other waits, inside the same bound
    /// (`NSView.paneAwaitsFirstPicture`), so a new pane never comes in on its ground alone while its picture is drawn.
    var snapNewPanes: Set<PaneID> = []

    /// A producer a change asked, held weakly: its pane's content owns it, and it can leave that content (its tab is
    /// switched away from, closed, or moved to another pane) before it reports.
    struct Asked {
        weak var surface: NSView?
    }
}
