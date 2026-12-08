import AppKit
import CmuxNextDesign
public import CmuxNextSettings
public import Foundation

/// Two-finger Back / Forward over a page (webviews/src/swipeNavigation): the router only carries it.
/// The host forwards trackpad events on ``PageNativeOp/pageSwipe`` (``PageSwipeForwarder``); the page
/// decides and answers with ``PageNativeOp/historyNavigate`` or ``PageNativeOp/swipeRelease``.
public extension PageNativeOp {
    /// Stream every page may subscribe to: one trackpad scroll event over the page,
    /// `{g, phase, momentum, dx, dy, inverted, time, back?, forward?}` (``PageSwipeEvent``).
    static let pageSwipe = "cmux.page.swipe"
    /// Built in for every page: run the app's Go Back (`{back: true, g}`) or Go Forward for forwarded
    /// gesture `g`; answers `{navigated}`.
    static let historyNavigate = "cmux.app.history.navigate"
    /// Built in for every page: `{g}`, the page is done with forwarded gesture `g`.
    static let swipeRelease = "cmux.app.swipe.release"
    /// Built in for every page (app health, webviews/src/pages/shared/pageHealth.ts): `{handled, edits?, rest?}`,
    /// the page is alive, has handled that many key and pointer presses, holds unsaved edits now
    /// (`edits: true`, `[data-cmux-unsaved-edits]`), and with `rest: true` beats no more until
    /// something happens in it (its last beat before a rest). Answers `{rest}`: whether this host
    /// takes rest beats, so the page may stop beating (told false or nothing, it keeps its 2 s beat).
    static let pageHeartbeat = "cmux.page.heartbeat"
    /// Host to page, `{}` → `{saved}`: the page saves its scroll and draft now; the host reloads it next.
    static let pageSaveState = "cmux.page.save_state"
    /// Built in for every page, `{}` → `{inSight}`: whether the person can see this page now, or the
    /// host keeps it drawn away for a pane to take back (``PageWebView/isShownForHealth``). A page asks
    /// before it reloads itself (webviews/src/agent-session/acpmux/hiddenRebuild.ts): Chromium's
    /// `visibilityState` flaps hidden and visible within milliseconds, so it alone is not the answer.
    static let pageSight = "cmux.page.sight"
    /// Built in for every page: `{pattern}` (`alignment`, `levelChange`), the trackpad tick a page's
    /// drag-to-reorder plays each time its drop slot moves (webviews `ui/dragReorderHaptics.ts`), through
    /// the one native performer (`DragReorderHaptics`), which honours the system's haptic setting.
    static let dragReorderHaptic = "cmux.app.haptic.drag_reorder"
    /// The streams the router serves itself, for every page.
    static let builtInStreams: Set<String> = [pageCommand, pageConnection, pagePopup, pageSwipe]
}

extension PageRouter {
    /// Answers the ops the router serves itself with no descriptor entry: the title bar double-click,
    /// the drag-reorder tick, the swipe's two and the app health heartbeat. Nil for every other op.
    func hostCall(_ op: String, params: JSONValue) throws -> JSONValue? {
        switch op {
        case PageNativeOp.pageHeartbeat:
            guard !closed else { throw PageError.closed }
            let handled = params["handled"]?.doubleValue.flatMap { $0.isFinite && $0 >= 0 ? UInt64(min($0, 9_007_199_254_740_991)) : nil } ?? 0
            // No host feed: nothing times the page, so it may rest.
            let takesRest = heartbeat?(handled, params["edits"]?.boolValue == true, params["rest"]?.boolValue == true) ?? true
            return ["rest": .bool(takesRest)]
        case PageNativeOp.pageSight:
            guard !closed else { throw PageError.closed }
            // No host feed (tests, a view not wired): in sight, so the page keeps its document.
            return ["inSight": .bool(inSight?() ?? true)]
        case PageNativeOp.titleBarDoubleClick:
            guard !closed else { throw PageError.closed }
            titleBarDoubleClick?()
            return .object([:])
        case PageNativeOp.dragReorderHaptic:
            guard !closed else { throw PageError.closed }
            guard let pattern = params["pattern"]?.stringValue.flatMap(NSHapticFeedbackManager.FeedbackPattern.init(dragReorderBridgeName:))
            else { throw PageError.invalidParams("pattern must be alignment or levelChange") }
            pattern.playForDragReorder()
            return .object([:])
        case PageNativeOp.historyNavigate:
            guard !closed else { throw PageError.closed }
            guard let back = params["back"]?.boolValue else { throw PageError.invalidParams("back must be a boolean") }
            guard let gesture = params["g"]?.doubleValue, let id = Int(exactly: gesture) else {
                throw PageError.invalidParams("g must be the forwarded gesture's id")
            }
            return ["navigated": .bool(historyNavigate?(back, id) ?? false)]
        case PageNativeOp.swipeRelease:
            guard !closed else { throw PageError.closed }
            if let gesture = params["g"]?.doubleValue, let id = Int(exactly: gesture) { swipeRelease?(id) }
            return .object([:])
        default:
            return nil
        }
    }

    /// Whether page code listens on ``PageNativeOp/pageSwipe`` (no listener: nothing is forwarded).
    public var hasSwipeSubscriber: Bool {
        !closed && builtIn.values.contains(PageNativeOp.pageSwipe)
    }

    /// Sends one forwarded trackpad event to the page's swipe subscribers.
    public func publishSwipe(_ event: JSONValue) {
        for sub in builtIn.filter({ $0.value == PageNativeOp.pageSwipe }).keys.sorted() { deliver(sub: sub, event) }
    }
}
