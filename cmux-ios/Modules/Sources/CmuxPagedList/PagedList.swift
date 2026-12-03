import CmuxDesignSystem
import SwiftUI
import UIKit

/// The one infinite-scroll list for the iPhone app (docs/paged-list.md): pages load as the reader
/// scrolls down (`.down`: the Feed, chat lists, workspaces) or up (`.up`: a chat's history, which
/// opens at its newest row at the bottom). Rows are SwiftUI; the list under them is UIKit's
/// (`PagedListController`), which reads ahead of the reader, never moves what they read when a page
/// or a live row lands, keeps an `.up` list on its newest row through the keyboard and new rows,
/// and draws the first page's loading, failure and empty states (a failed first page is read again
/// on its own, ``AutoRetry``, and offers Retry) and the edge's spinner, Try Again and end. A screen
/// can draw the loading and failure states itself (``pagedLoadingState(_:)``,
/// ``pagedFailedState(_:)``).
///
/// Drive it from a ``PagedListModel``, or from a screen's own model (items, phase, edge, and the
/// two actions). Options: a bottom accessory pinned to the keyboard (any view), how the rows answer
/// the bottom edge moving, a newest-rows indicator drawn by the screen, prefetching, and whether new
/// rows at the newest end slide in.
public struct PagedList<Item: Identifiable & Equatable, Row: View, Empty: View>: View where Item.ID: Sendable {
    let direction: PagedListDirection
    let sections: [PagedListSection<Item>]
    let phase: PagedListPhase
    let edge: PagedListEdge
    let loadMore: @MainActor () -> Void
    let retry: @MainActor () async -> Void
    let row: (Item) -> Row
    let empty: () -> Empty
    var swipeActions: ((Item) -> [PagedListAction])?
    var allowsFullSwipe = true
    var appearance: PagedListAppearance = .plain
    var minRowHeight: CGFloat?
    var sectionSpacing: CGFloat?
    var sectionHeader: ((PagedListSectionHead) -> AnyView)?
    var sectionFooter: ((PagedListSectionHead) -> AnyView)?
    var listHeader: (() -> AnyView)?
    var listFooter: (() -> AnyView)?
    var onSelect: (@MainActor (Item) -> Void)?
    var selectable: ((Item) -> Bool)?
    var onAway: (@MainActor (Bool) -> Void)?
    var endLabel: LocalizedStringKey?
    // placeholder-ok: the first page of a list with nothing kept to draw (a screen with kept rows passes `.loaded`).
    var loadingLabel: LocalizedStringKey = "Loading…"
    var failureTitle: LocalizedStringKey = "Couldn't load"
    var loadingView: (() -> AnyView)?
    var failedView: ((PagedListFailure) -> AnyView)?
    var identifier = "pagedList"
    var probe: PagedListProbe?
    var cachesHeights = true
    var refresh: (@MainActor () async -> Void)?
    var newerEdge: PagedListEdge = .end
    var loadNewer: (@MainActor () -> Void)?
    var onReading: (@MainActor (Item.ID) -> Void)?
    var showNewest: (@MainActor () -> Void)?
    var beyondWindow = 0
    var accessory: (() -> AnyView)?
    var accessoryBackground: AnyShapeStyle?
    var followsKeyboard = true
    var pinning: PagedListBottomPinning?
    var indicator: ((PagedListNewest) -> AnyView)?
    var animatesNewest = true
    var prefetch: (([Item]) -> Void)?
    var cancelPrefetch: (([Item]) -> Void)?
    /// Reads a first page that failed again on its own (``AutoRetry``), and at once when the person
    /// taps the failure's Retry.
    @State private var autoRetry = AutoRetry()
    /// Why the first page last failed: the failure stays on screen while it is read again.
    @State private var lastFailure: String?

    public init(
        direction: PagedListDirection,
        items: [Item],
        phase: PagedListPhase,
        edge: PagedListEdge,
        loadMore: @escaping @MainActor () -> Void,
        retry: @escaping @MainActor () async -> Void,
        @ViewBuilder row: @escaping (Item) -> Row,
        @ViewBuilder empty: @escaping () -> Empty
    ) {
        self.init(direction: direction, sections: [PagedListSection("", items: items)], phase: phase, edge: edge,
                  loadMore: loadMore, retry: retry, row: row, empty: empty)
    }

    /// A list of sections (docs/paged-list.md, "Sections"), each with its rows and an optional
    /// header and footer that scroll with them. Paging reads at the list's ends: the older edge is
    /// below the last section of a `.down` list (above the first of an `.up` one), so the section
    /// at that end is the one that grows. A row that holds no data (a "Scan QR" row, a "New Chat"
    /// row) is an item like the others: give the list an enum of row kinds and draw each in `row`.
    public init(
        direction: PagedListDirection,
        sections: [PagedListSection<Item>],
        phase: PagedListPhase,
        edge: PagedListEdge,
        loadMore: @escaping @MainActor () -> Void,
        retry: @escaping @MainActor () async -> Void,
        @ViewBuilder row: @escaping (Item) -> Row,
        @ViewBuilder empty: @escaping () -> Empty
    ) {
        self.direction = direction
        self.sections = sections
        self.phase = phase
        self.edge = edge
        self.loadMore = loadMore
        self.retry = retry
        self.row = row
        self.empty = empty
    }

    public var body: some View {
        content
            .autoRetry(autoRetry, failing: firstPageFailed) { await retry() }
            .onChange(of: phase, initial: true) { _, phase in
                if case .failed(let message) = phase { lastFailure = message }
            }
    }

    /// What the list draws for its first page (``PagedListFirstPage``).
    private var firstPage: PagedListFirstPage {
        .resolve(phase: phase, isEmpty: isEmpty, atEnd: edge == .end, failureShows: autoRetry.isQuietLineShown,
                 lastFailure: lastFailure)
    }

    /// The first page failed with nothing kept to draw (the state ``failedState(_:)`` shows).
    private var firstPageFailed: Bool {
        if case .failed = phase, isEmpty { return true }
        return false
    }

    /// Nothing to draw: no rows, and no section header or footer, nor a list header or footer, that
    /// shows without rows (a Settings section of static text is not empty).
    private var isEmpty: Bool {
        listHeader == nil && listFooter == nil
            && sections.allSatisfy { $0.items.isEmpty && $0.header == nil && $0.footer == nil }
    }

    @ViewBuilder private var content: some View {
        if accessory != nil || indicator != nil {
            // UIKit lays out the rows, the accessory and the keyboard together: the host takes the
            // whole height and insets the rows itself.
            let host = PagedListHostRepresentable(config: config, overlay: overlay, accessory: accessory?(),
                                                  accessoryBackground: accessoryBackground, followsKeyboard: followsKeyboard,
                                                  indicator: indicator)
            if accessory != nil {
                // The host reaches the screen's bottom edge, under the keyboard: UIKit puts the
                // accessory on the keyboard and insets the rows by it. The top keeps the screen's
                // safe area (its bars, a banner), as the plain list does.
                host.ignoresSafeArea(.keyboard).ignoresSafeArea(.container, edges: .bottom)
            } else {
                // Only an indicator: laid out as the plain list (a bar the screen puts under the
                // list with `safeAreaInset` insets the rows).
                host
            }
        } else {
            plain
        }
    }

    /// The first page's state, over the rows of a list with an accessory (nil: the rows show).
    private var overlay: AnyView? {
        switch firstPage {
        case .loading: AnyView(loadingState)
        case .failed(let message): AnyView(failedState(message))
        case .empty: AnyView(emptyState)
        case .rows: nil
        }
    }

    /// The screen's own (``pagedLoadingState(_:)``), else a spinner over the loading label,
    /// centered. The screen's view gets the list's whole room, from its top.
    @ViewBuilder private var loadingState: some View {
        Group {
            if let loadingView {
                loadingView().frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
            } else {
                // placeholder-ok: the first page of a list with nothing kept to draw (a screen with kept rows passes `.loaded`).
                VStack(spacing: Spacing.s) {
                    Spinner().accessibilityHidden(true)
                    Text(loadingLabel)
                        .font(Typeface.body)
                        .foregroundStyle(Palette.label2)
                }
                .accessibilityElement(children: .combine)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("\(identifier).loading")
    }

    /// The first page failed and the quiet bound has passed (a shorter failure keeps the loading
    /// state while `autoRetry` reads again): why, and Retry. The list keeps reading on its own
    /// too; the state stays, its Retry spinning, while a read runs. The screen's own
    /// (``pagedFailedState(_:)``), else a glyph, the title, the message and a Retry capsule,
    /// centered.
    @ViewBuilder private func failedState(_ message: String) -> some View {
        let autoRetry = autoRetry
        let failure = PagedListFailure(message: message, isRetrying: autoRetry.isRetryingNow) { autoRetry.retryNow() }
        Group {
            if let failedView {
                failedView(failure).frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
            } else {
                PagedListFailureState(title: failureTitle, failure: failure)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("\(identifier).failed")
    }

    private var config: PagedListConfig<Item, Row> {
        PagedListConfig(direction: direction, sections: sections, edge: edge, newerEdge: newerEdge, loadMore: loadMore,
                        loadNewer: loadNewer, retry: retry, row: row, swipeActions: swipeActions, endLabel: endLabel,
                        identifier: identifier, probe: probe, cachesHeights: cachesHeights, refresh: refresh,
                        onReading: onReading, showNewest: showNewest, beyondWindow: beyondWindow, pinning: pinning,
                        animatesNewest: animatesNewest, prefetch: prefetch, cancelPrefetch: cancelPrefetch,
                        allowsFullSwipe: allowsFullSwipe, appearance: appearance, minRowHeight: minRowHeight,
                        sectionSpacing: sectionSpacing, sectionHeader: sectionHeader, sectionFooter: sectionFooter,
                        listHeader: listHeader, listFooter: listFooter, onSelect: onSelect, selectable: selectable, onAway: onAway)
    }

    @ViewBuilder private var plain: some View {
        switch firstPage {
        case .loading:
            loadingState
        case .failed(let message):
            failedState(message)
        case .empty:
            if let refresh {
                // An empty list still refreshes: a row that appears later (a chat archived on
                // the Mac) is one pull away, as it was with the old List's `.refreshable`.
                ScrollView {
                    emptyState.containerRelativeFrame([.horizontal, .vertical])
                }
                .refreshable { await refresh() }
            } else {
                emptyState
            }
        case .rows:
            PagedListRepresentable(config: config)
        }
    }

    private var emptyState: some View {
        empty()
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .accessibilityElement(children: .contain)
            .accessibilityIdentifier("\(identifier).empty")
    }

    /// Trailing swipe actions per row (UIKit's swipe), in any section; none for a row that returns
    /// none. A full swipe runs the first action unless `allowsFullSwipe` is false (or it is disabled).
    /// A leading swipe is never offered: a rightward swipe from the leading edge is the team sidebar's.
    public func pagedSwipeActions(allowsFullSwipe: Bool = true, _ actions: @escaping (Item) -> [PagedListAction]) -> Self {
        var copy = self
        copy.swipeActions = actions
        copy.allowsFullSwipe = allowsFullSwipe
        return copy
    }

    /// The rows' look: `.plain` (the default) or the system's `.insetGrouped` (a Settings page, a
    /// `Form`), whose rows get the system's margins, minimum height (`minRowHeight`, 44 by default),
    /// separators, grouped background and tap highlight. The screen draws the background behind the list.
    public func pagedAppearance(_ appearance: PagedListAppearance, minRowHeight: CGFloat? = nil) -> Self {
        var copy = self
        copy.appearance = appearance
        copy.minRowHeight = minRowHeight
        return copy
    }

    /// The gap above each section but the first (the look's own by default).
    public func pagedSectionSpacing(_ spacing: CGFloat?) -> Self {
        var copy = self
        copy.sectionSpacing = spacing
        return copy
    }

    /// Draws each section's header (a section with a `header`) as the screen likes, instead of the
    /// system's text; it is drawn again when the section's header or `info` changes. It scrolls with
    /// the rows (never pinned). The view gets no environment from the screen: pass it what it reads.
    public func pagedSectionHeader(@ViewBuilder _ header: @escaping (PagedListSectionHead) -> some View) -> Self {
        var copy = self
        copy.sectionHeader = { AnyView(header($0)) }
        return copy
    }

    /// Draws each section's footer (a section with a `footer`) as the screen likes; see
    /// ``pagedSectionHeader(_:)``.
    public func pagedSectionFooter(@ViewBuilder _ footer: @escaping (PagedListSectionHead) -> some View) -> Self {
        var copy = self
        copy.sectionFooter = { AnyView(footer($0)) }
        return copy
    }

    /// A view above every section that scrolls with the rows (Home's pinned tiles, an intro): a
    /// change of its height above the reader moves nothing they read, as a row's doesn't. It is
    /// drawn again on each update of the list. No environment from the screen: pass it what it reads.
    public func pagedHeader(@ViewBuilder _ header: @escaping () -> some View) -> Self {
        var copy = self
        copy.listHeader = { AnyView(header()) }
        return copy
    }

    /// A view below every section (and the older edge) that scrolls with the rows; see ``pagedHeader(_:)``.
    public func pagedFooter(@ViewBuilder _ footer: @escaping () -> some View) -> Self {
        var copy = self
        copy.listFooter = { AnyView(footer()) }
        return copy
    }

    /// A tap on a row selects it (the system's highlight, then `action`), for rows that open
    /// something: push with `navigationDestination(item:)` or a path (a `NavigationLink` inside a row
    /// gets no navigation from the screen). `selectable` leaves out rows that hold their own control
    /// (a toggle, a menu, a picker): those take their own taps and never highlight.
    public func pagedOnSelect(selectable: ((Item) -> Bool)? = nil, _ action: @escaping @MainActor (Item) -> Void) -> Self {
        var copy = self
        copy.onSelect = action
        copy.selectable = selectable
        return copy
    }

    /// The reader left the newest end (true: more than half a screen away) or came back to it
    /// (false: within a quarter), the same moments ``PagedListNewest/isAway`` changes.
    public func pagedOnAwayChange(_ action: @escaping @MainActor (Bool) -> Void) -> Self {
        var copy = self
        copy.onAway = action
        return copy
    }

    /// The label at the edge once the oldest row shows (none by default).
    public func pagedEndLabel(_ label: LocalizedStringKey?) -> Self {
        var copy = self
        copy.endLabel = label
        return copy
    }

    /// The first page's loading label and failure title.
    public func pagedLabels(loading: LocalizedStringKey, failure: LocalizedStringKey) -> Self {
        var copy = self
        copy.loadingLabel = loading
        copy.failureTitle = failure
        return copy
    }

    /// The first page's loading state, drawn by the screen in place of the list's centered spinner
    /// and label (docs/paged-list.md, "The first page's states"). The view gets the list's whole
    /// room and is laid out from its top: a line at the top of the list stays there, a view that
    /// centers itself takes the room (`.frame(maxHeight: .infinity)`).
    public func pagedLoadingState(@ViewBuilder _ view: @escaping () -> some View) -> Self {
        var copy = self
        copy.loadingView = { AnyView(view()) }
        return copy
    }

    /// The first page's failure state, drawn by the screen in place of the list's glyph, title,
    /// message and Retry. It shows when the list's own would (past the quiet bound, through the
    /// reads that follow) and gets the message, whether the person's Retry runs, and Retry
    /// itself (``PagedListFailure``): a failure state always offers it. Laid out as
    /// ``pagedLoadingState(_:)``'s view.
    public func pagedFailedState(@ViewBuilder _ view: @escaping (PagedListFailure) -> some View) -> Self {
        var copy = self
        copy.failedView = { AnyView(view($0)) }
        return copy
    }

    /// The accessibility identifier of the list (`<id>`), its states (`<id>.loading`, `.failed`,
    /// `.empty`) and its edge (`<id>.edge.more|loading|failed|end`).
    public func pagedIdentifier(_ identifier: String) -> Self {
        var copy = self
        copy.identifier = identifier
        return copy
    }

    /// What a lab or test learns as the list works.
    public func pagedProbe(_ probe: PagedListProbe?) -> Self {
        var copy = self
        copy.probe = probe
        return copy
    }

    /// Pull to refresh at the top of a `.down` list (SwiftUI's `.refreshable` does not reach the
    /// UIKit list under the rows).
    public func pagedRefresh(_ action: @escaping @MainActor () async -> Void) -> Self {
        var copy = self
        copy.refresh = action
        return copy
    }

    /// Off for rows whose height depends on state outside the item (they are measured each time).
    public func pagedCachesHeights(_ caches: Bool) -> Self {
        var copy = self
        copy.cachesHeights = caches
        return copy
    }

    /// Pins `accessory` (any view: a composer, a reply bar, a toolbar) to the list's bottom: it rides
    /// the keyboard (in the keyboard's own animation, and with the finger as the keyboard is dragged
    /// down) unless `followsKeyboard` is false, and the list's bottom edge is its top, so the rows go
    /// up with it as ``pagedBottomPinning(_:)`` says. It stays (with its focus) through the first
    /// page's states. The accessory gets no environment from the screen: pass it what it reads.
    public func pagedBottomAccessory(followsKeyboard: Bool = true, @ViewBuilder _ accessory: @escaping () -> some View) -> Self {
        var copy = self
        copy.accessory = { AnyView(accessory()) }
        copy.followsKeyboard = followsKeyboard
        copy.accessoryBackground = nil
        return copy
    }

    /// ``pagedBottomAccessory(followsKeyboard:_:)`` on a `background` that reaches from the
    /// accessory's top to the screen's bottom edge (under the home indicator, and behind the
    /// keyboard as it moves), as a chat's composer bar does. Without one, the rows show under the
    /// accessory and below it (a floating composer).
    public func pagedBottomAccessory(followsKeyboard: Bool = true, background: some ShapeStyle,
                                     @ViewBuilder _ accessory: @escaping () -> some View) -> Self {
        var copy = pagedBottomAccessory(followsKeyboard: followsKeyboard, accessory)
        copy.accessoryBackground = AnyShapeStyle(background)
        return copy
    }

    /// How the rows answer the list's bottom edge moving (the keyboard, an accessory that grows, a
    /// bar under the list). Default: `.ridesBottomEdge` for `.up`, `.keepsRows` for `.down`.
    public func pagedBottomPinning(_ pinning: PagedListBottomPinning) -> Self {
        var copy = self
        copy.pinning = pinning
        return copy
    }

    /// A newest-rows indicator the screen draws (none by default): what it gets says how many rows
    /// arrived at the newest end since the reader left it, whether the reader is away, and how to
    /// jump back. ``PagedListNewestPill`` is a ready-made one.
    public func pagedNewestIndicator(@ViewBuilder _ indicator: @escaping (PagedListNewest) -> some View) -> Self {
        var copy = self
        copy.indicator = { AnyView(indicator($0)) }
        return copy
    }

    /// Rows about to come into view (`prefetch`) and rows that no longer will (`cancel`), from
    /// UIKit's prefetching: start their images or other slow data ahead of the reader.
    public func pagedPrefetch(_ prefetch: @escaping ([Item]) -> Void, cancel: (([Item]) -> Void)? = nil) -> Self {
        var copy = self
        copy.prefetch = prefetch
        copy.cancelPrefetch = cancel
        return copy
    }

    /// New rows at the newest end slide in while the reader is there (on by default; Reduce Motion
    /// always puts them in place at once).
    public func pagedAnimatesNewest(_ animates: Bool) -> Self {
        var copy = self
        copy.animatesNewest = animates
        return copy
    }
}

extension PagedList {
    /// Every row, top to bottom, across the sections.
    var items: [Item] { sections.count == 1 ? sections[0].items : sections.flatMap(\.items) }
}

extension PagedList where Empty == EmptyView {
    public init(
        direction: PagedListDirection,
        sections: [PagedListSection<Item>],
        phase: PagedListPhase,
        edge: PagedListEdge,
        loadMore: @escaping @MainActor () -> Void,
        retry: @escaping @MainActor () async -> Void,
        @ViewBuilder row: @escaping (Item) -> Row
    ) {
        self.init(direction: direction, sections: sections, phase: phase, edge: edge, loadMore: loadMore, retry: retry, row: row) { EmptyView() }
    }

    public init(
        direction: PagedListDirection,
        items: [Item],
        phase: PagedListPhase,
        edge: PagedListEdge,
        loadMore: @escaping @MainActor () -> Void,
        retry: @escaping @MainActor () async -> Void,
        @ViewBuilder row: @escaping (Item) -> Row
    ) {
        self.init(direction: direction, items: items, phase: phase, edge: edge, loadMore: loadMore, retry: retry, row: row) { EmptyView() }
    }
}

extension PagedList where Item: Sendable {
    /// A list over a ``PagedListModel``. The screen reads the first page (`.task { await model.loadFirst() }`).
    public init(
        _ model: PagedListModel<Item>,
        @ViewBuilder row: @escaping (Item) -> Row,
        @ViewBuilder empty: @escaping () -> Empty
    ) {
        self.init(direction: model.direction, items: model.items, phase: model.phase, edge: model.edge,
                  loadMore: { Task { await model.loadMore() } }, retry: { await model.retry() }, row: row, empty: empty)
        newerEdge = model.newerEdge
        loadNewer = { model.loadNewer() }
        onReading = { model.reading($0) }
        showNewest = { model.showNewest() }
        beyondWindow = model.unseenNewest
    }

    /// A list over a ``PagedListModel`` whose rows show in sections: `sections` groups the rows the
    /// model holds (its window, when memory is bounded) in the order they show, for example with
    /// ``PagedListSection/runs(of:key:header:footer:)``. Only the rows in the window are held, in
    /// whichever section they are (docs/paged-list.md, "Sections and memory").
    public init(
        _ model: PagedListModel<Item>,
        sections: ([Item]) -> [PagedListSection<Item>],
        @ViewBuilder row: @escaping (Item) -> Row,
        @ViewBuilder empty: @escaping () -> Empty
    ) {
        self.init(direction: model.direction, sections: sections(model.items), phase: model.phase, edge: model.edge,
                  loadMore: { Task { await model.loadMore() } }, retry: { await model.retry() }, row: row, empty: empty)
        newerEdge = model.newerEdge
        loadNewer = { model.loadNewer() }
        onReading = { model.reading($0) }
        showNewest = { model.showNewest() }
        beyondWindow = model.unseenNewest
    }
}

/// The edge's row: a spinner while more pages exist (the reader rarely reaches it: the page is read
/// two screens ahead), Try Again after a failure, and the end label. One height for the spinner and
/// the end; the failure is taller. The list keeps the rows being read when the edge changes state on
/// screen (``PagedListEdgeStateTests``).
struct PagedListEdgeView: View {
    let edge: PagedListEdge
    var end: PagedListEnd = .older
    let endLabel: LocalizedStringKey?
    let identifier: String
    let retry: @MainActor () async -> Void

    /// The spinner's and the end's height.
    static let restHeight: CGFloat = 52
    /// The edge's spinner (the old small control size).
    static let spinnerSide: CGFloat = 14

    var body: some View {
        let framed = states
            .padding(.horizontal, Spacing.l)
            .frame(maxWidth: .infinity, minHeight: Self.restHeight)
        Group {
            if spins {
                // The edge itself is the element, so it is read ("Loading more", not the spinner's
                // own "Loading") and found by its identifier.
                framed
                    .accessibilityElement(children: .ignore)
                    // placeholder-ok: the rows past the ones held are on their way; nothing is kept for them.
                    .accessibilityLabel(Text("Loading more"))
            } else {
                framed.accessibilityElement(children: .contain)
            }
        }
        .accessibilityIdentifier("\(identifier).\(end == .older ? "edge" : "newer").\(stateName)")
    }

    private var spins: Bool {
        switch edge {
        case .more, .loading: true
        case .failed, .end: false
        }
    }

    @ViewBuilder private var states: some View {
        Group {
            switch edge {
            case .more, .loading:
                // placeholder-ok: the rows past the ones held are on their way; nothing is kept for them.
                Spinner(size: Self.spinnerSide)
            case .failed(let message):
                VStack(spacing: 6) {
                    Text(message)
                        .font(Typeface.rowSubtitle)
                        .foregroundStyle(Palette.label2)
                        .multilineTextAlignment(.center)
                    // The edge turns into a spinner as the read starts, which would cancel a task
                    // owned by the button: the retry runs unowned.
                    // retry-prompt-ok: a failed page of older rows is read again when the reader asks, never on its own, so a list left open never pages in a loop while the link is down
                    PagedListRetryButton(String(localized: "Try Again")) { [retry] in Task { await retry() } }
                        .accessibilityIdentifier("\(identifier).retry")
                }
                .padding(.vertical, Spacing.s)
            case .end:
                if let endLabel {
                    Text(endLabel)
                        .font(Typeface.rowSubtitle)
                        .foregroundStyle(Palette.label2)
                }
            }
        }
    }

    private var stateName: String {
        switch edge {
        case .more: "more"
        case .loading: "loading"
        case .failed: "failed"
        case .end: "end"
        }
    }
}

/// Everything the UIKit side reads from a ``PagedList`` on each update.
struct PagedListConfig<Item: Identifiable & Equatable, Row: View> where Item.ID: Sendable {
    let direction: PagedListDirection
    let sections: [PagedListSection<Item>]
    let edge: PagedListEdge
    let newerEdge: PagedListEdge
    let loadMore: @MainActor () -> Void
    let loadNewer: (@MainActor () -> Void)?
    let retry: @MainActor () async -> Void
    let row: (Item) -> Row
    let swipeActions: ((Item) -> [PagedListAction])?
    let endLabel: LocalizedStringKey?
    let identifier: String
    let probe: PagedListProbe?
    let cachesHeights: Bool
    let refresh: (@MainActor () async -> Void)?
    let onReading: (@MainActor (Item.ID) -> Void)?
    let showNewest: (@MainActor () -> Void)?
    let beyondWindow: Int
    let pinning: PagedListBottomPinning?
    let animatesNewest: Bool
    let prefetch: (([Item]) -> Void)?
    let cancelPrefetch: (([Item]) -> Void)?
    var allowsFullSwipe = true
    var appearance: PagedListAppearance = .plain
    var minRowHeight: CGFloat?
    var sectionSpacing: CGFloat?
    var sectionHeader: ((PagedListSectionHead) -> AnyView)?
    var sectionFooter: ((PagedListSectionHead) -> AnyView)?
    var listHeader: (() -> AnyView)?
    var listFooter: (() -> AnyView)?
    var onSelect: (@MainActor (Item) -> Void)?
    var selectable: ((Item) -> Bool)?
    var onAway: (@MainActor (Bool) -> Void)?

    @MainActor
    func makeController() -> PagedListController<Item, Row> {
        // The look is the list's for good: a screen that switches it gets a new list (`.id`).
        let controller = PagedListController(direction: direction, appearance: appearance, row: row,
                                             edgeView: { _, _ in AnyView(EmptyView()) })
        controller.collectionView.accessibilityIdentifier = identifier
        return controller
    }

    @MainActor
    func apply(to controller: PagedListController<Item, Row>) {
        controller.row = row
        let endLabel = endLabel
        let identifier = identifier
        let retry = retry
        controller.edgeView = { edge, end in
            AnyView(PagedListEdgeView(edge: edge, end: end, endLabel: end == .older ? endLabel : nil, identifier: identifier, retry: retry))
        }
        controller.edgeHasEndView = endLabel != nil
        controller.swipeActions = swipeActions
        controller.allowsFullSwipe = allowsFullSwipe
        controller.minRowHeight = minRowHeight ?? 44
        controller.sectionSpacing = sectionSpacing
        controller.sectionHeader = sectionHeader
        controller.sectionFooter = sectionFooter
        controller.listHeader = listHeader
        controller.listFooter = listFooter
        controller.onSelect = onSelect
        controller.selectable = selectable
        controller.onAway = onAway
        controller.loadMore = loadMore
        controller.loadNewer = loadNewer ?? {}
        controller.onReading = onReading
        controller.showNewest = showNewest
        controller.probe = probe
        controller.cachesHeights = cachesHeights
        controller.pinning = pinning ?? (direction == .up ? .ridesBottomEdge : .keepsRows)
        controller.animatesNewest = animatesNewest
        controller.prefetch = prefetch
        controller.cancelPrefetch = cancelPrefetch
        if controller.newest.beyondWindow != beyondWindow { controller.newest.beyondWindow = beyondWindow }
        controller.setRefresh(refresh)
        if listHeader != nil || listFooter != nil { controller.redrawChrome() }
        controller.update(sections: sections, edge: edge, newerEdge: newerEdge)
    }
}

/// A plain list: the collection view itself is the SwiftUI view.
struct PagedListRepresentable<Item: Identifiable & Equatable, Row: View>: UIViewRepresentable where Item.ID: Sendable {
    let config: PagedListConfig<Item, Row>

    func makeCoordinator() -> PagedListController<Item, Row> { config.makeController() }

    func makeUIView(context: Context) -> PagedListCollectionView { context.coordinator.collectionView }

    func updateUIView(_ view: PagedListCollectionView, context: Context) {
        config.apply(to: context.coordinator)
    }
}

/// A list with a bottom accessory or a newest-rows indicator: the host holds them with the rows.
struct PagedListHostRepresentable<Item: Identifiable & Equatable, Row: View>: UIViewControllerRepresentable where Item.ID: Sendable {
    let config: PagedListConfig<Item, Row>
    let overlay: AnyView?
    let accessory: AnyView?
    let accessoryBackground: AnyShapeStyle?
    let followsKeyboard: Bool
    let indicator: ((PagedListNewest) -> AnyView)?

    func makeCoordinator() -> PagedListController<Item, Row> { config.makeController() }

    func makeUIViewController(context: Context) -> PagedListHostController {
        PagedListHostController(list: context.coordinator.collectionView, newest: context.coordinator.newest)
    }

    func updateUIViewController(_ host: PagedListHostController, context: Context) {
        host.loadViewIfNeeded()
        host.setAccessory(accessory, background: accessoryBackground, followsKeyboard: followsKeyboard)
        host.setIndicator(indicator, direction: config.direction)
        host.setOverlay(overlay)
        config.apply(to: context.coordinator)
    }
}
