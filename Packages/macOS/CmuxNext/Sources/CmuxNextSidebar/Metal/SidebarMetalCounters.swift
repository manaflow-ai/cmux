// The Metal list's debug counters, read by the bench (`SidebarMetalListBenchSubject`) and the tests.
extension SidebarMetalList {
    struct Counters {
        var flushes = 0, rowsDrawn = 0, linesDrawn = 0, rects = 0, texts = 0, pictures = 0, spinners = 0, dropped = 0
        /// Rows drawn from their own template, from one taken from another row, and from a new one (`SidebarMetalTemplates`).
        var templatesKept = 0, templatesRetaken = 0, templatesMade = 0
        /// Times a scroll moved the held rows (`SidebarMetalWindow`).
        var windowMoves = 0
        /// Rows whose content the list patched in `displayed` with no new snapshot (`patchingContent`).
        var contentPatches = 0
        /// Rows drawn from a kept recording, and rows recorded as they drew (`SidebarMetalLooks`).
        var looksReplayed = 0, looksRecorded = 0, linesReplayed = 0
        /// Main thread time in `flush` and in drawing rows (`draw`), milliseconds: the sum and the longest one.
        var flushMs = 0.0, flushMsMax = 0.0, drawMs = 0.0, drawMsMax = 0.0
        /// Rows drawn before the turn's commit (`drawAhead`), not in the display link's tick.
        var rowsDrawnAhead = 0
        /// Frames drawn before the turn's commit and presented with it (`presentDueFrame`).
        var framesWithCommit = 0
        /// Frames drawn inside the update cycle, before its transaction flush (`drawInCycle`), and frames drawn at the
        /// turn's end, after it (a commit behind the views the cycle moved).
        var framesInCycle = 0, framesAtTurnEnd = 0
        /// Frames the drawable gate deferred while one of the list's own views showed (that commit shows the view apart
        /// from the Metal rows), and turns whose window's raw occlusion state said hidden while the app's sight rule said
        /// in sight (`viewsMoveApart`, r21's gate bypass read the raw state).
        var deferredWithView = 0, occlusionMisses = 0
        /// Live rows drawn by their own views, and times a row turned live or stopped (`liveRows`).
        var spinnerRows = 0, spinnerChanges = 0
        /// Live rows the Metal list drew because their own view was not shown at their slot (`viewOwns`).
        var liveFallbacks = 0
        /// The slowest row drawn (`drawMsMax`): its configure, settle and compile, milliseconds.
        var drawMaxConfigureMs = 0.0, drawMaxSettleMs = 0.0, drawMaxCompileMs = 0.0
        /// The looks drawn once after the list mounted (`prewarmLooks`): rows, milliseconds.
        var prewarmRows = 0, prewarmMs = 0.0
    }
}
