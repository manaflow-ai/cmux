public import AppKit
import CmuxNextCompat
import CmuxNextDesign
import CmuxNextDesignTokens
public import CmuxNextSidebar
public import CmuxNextUpdater
import CmuxNextWakeups

/// The "Updated to Nightly" card, native (Leo 2026-12-08: "swift on the updated to in the sidebar ... this is
/// mostly in relation to me wanting to get them to resize and move faster and be more responsive when i move
/// the dividers"). It is the changelog page's card (webviews `pages/changelog/UpdateSurfaces.tsx`,
/// `updateSurfaces.css`) drawn in AppKit, so its words lay out at the width the sidebar's own layout pass gives
/// it (``contentHeight(width:)``): no web page lays them out a frame later while the divider moves.
///
/// The look is the page's (the spec, side-session note `updated-card-spec.md`): the composer's material
/// (``UpdatedCardMaterial``), the composer's one-line box as the least height, the words 12 in from every side
/// (trimmed to the title's capitals at the top and the note's baseline at the bottom), the title on one line
/// clipped short of the host's x, the change line wrapped in full under it with its area in the text color.
/// The host draws the x on the title line (``titleLineMid``) and runs the drag this view reports (``onDrag``).
@MainActor
public final class UpdatedCardIsland: SidebarSurfaceIsland {
    private weak var updater: UpdaterService?
    /// cmux relaunched behind another app after an automatic install: the headline says "in the background".
    private let relaunchedBehind: @MainActor () -> Bool
    let card = UpdatedCardView()
    public var view: NSView { card }
    public var onHeightChange: (() -> Void)?
    public var onAction: (() -> Void)?
    public var onDismiss: (() -> Void)?
    public var onDrag: ((SidebarCardDrag) -> Void)?
    private let previewsInCard = UpdatedCardPreviewMode.tunable.value == .above
    private let hover = DemandTimer(owner: "sidebar.updated-card.preview")
    private var pointerInside = false
    private var wantsPreview = false
    private var dragging = false
    public var previewHeight: CGFloat { card.previewHeight }
    public var overlayHeight: CGFloat { previewHeight > 0 ? contentHeight + previewHeight : 0 }
    private var task: Task<Void, Never>?
    private let span: UpdateSpanNotes
    private var highlights: UpdateHighlights?
    /// Ends the loading line: the page's 1.5 s settle, after which it says what it has.
    private let loadingEnds = DemandTimer(owner: "sidebar.updated-card.loading")
    private var loadingOver = false

    /// At the card's own width; the sidebar asks ``contentHeight(width:)`` at the width it is about to give.
    public var contentHeight: CGFloat { contentHeight(width: card.bounds.width) }
    /// The card's height `width` wide: its words wrap at the sidebar's width in the same layout pass that
    /// resizes it, so a dragged sidebar divider never shows them a frame late or clipped.
    public func contentHeight(width: CGFloat) -> CGFloat { card.text == nil || width <= 0 ? 0 : card.fittingHeight(width: width) }
    public var titleLineMid: CGFloat { card.titleLineMid }
    public var contentSettled: Bool { true }
    /// The card paints the composer's material itself, as the page did: the host's frost shows only while the
    /// card stands over rows (Leo 2026-11-27: "there's a glass back that shouldnt be there").
    public var paintsOwnGlass: Bool { true }
    /// The page's CSS px were the interface scale's points; the host's corner and remembered heights read it.
    public var zoom: CGFloat { UpdatedCardView.scale }

    public init(updater: UpdaterService?, relaunchedBehind: @escaping @MainActor () -> Bool) {
        self.updater = updater
        self.relaunchedBehind = relaunchedBehind
        self.span = UpdateSpanNotes(whatsNew: updater?.whatsNew)
        card.onResize = { [weak self] in self?.onHeightChange?() }
        card.onDrag = { [weak self] drag in
            guard let self else { return }
            dragging = drag.drop == nil
            endPreview()
            onDrag?(drag)
        }
        card.onOpen = { [weak self] title in
            guard let self else { return }
            endPreview()
            _ = self.updater?.openWhatsNewForLastUpdate(focus: ChangelogFocus(area: nil, entry: title))
        }
        if let initial = updater?.surfaceHighlights(updated: true) {
            highlights = initial
            load(initial)
            render()
        }
        if !span.loaded {
            loadingEnds.schedule(after: .milliseconds(1500)) { @MainActor [weak self] in
                self?.loadingOver = true
                self?.render()
            }
        }
        // task-owner: the island's; cancelled in close().
        // main-hop-allow: the card's words follow the updater's highlights; each change sets the card's text once
        // (a handful per update), and the observation it awaits fires only when the highlights change.
        task = Task { @MainActor [weak self] in
            for await highlights in ObservationStream({ [weak self] in self?.updater?.surfaceHighlights(updated: true) }) {
                guard let self else { return }
                self.highlights = highlights
                if let highlights { load(highlights) }
                render()
            }
        }
    }

    private func load(_ highlights: UpdateHighlights) {
        span.load(highlights.changelog, from: updater?.changelogNotes) { [weak self] in self?.render() }
        if span.loaded { loadingEnds.cancel() }
    }

    private func render() {
        card.loading = highlights != nil && !span.loaded && !loadingOver
        card.text = highlights.map { UpdatedCardText($0, background: relaunchedBehind(), span: span.notes, spanLoaded: span.loaded) }
        if wantsPreview { card.showPreview(true) }
        onHeightChange?()
    }

    public func setPointerInside(_ inside: Bool) {
        guard previewsInCard, inside != pointerInside else { return }
        pointerInside = inside
        hover.cancel()
        guard !dragging, inside != wantsPreview else { return }
        let delay = inside ? DesignSettings.shared.hoverCardDelay : HoverIntentTiming.current.cardGrace
        hover.schedule(after: delay) { @MainActor [weak self] in
            guard let self, pointerInside == inside, !dragging else { return }
            wantsPreview = inside && DesignSettings.shared.showsHoverCards
            card.showPreview(wantsPreview)
        }
    }

    private func endPreview() {
        hover.cancel()
        pointerInside = false
        wantsPreview = false
        card.showPreview(false)
    }

    public func close() {
        endPreview()
        task?.cancel()
        span.cancel()
        loadingEnds.cancel()
    }
    public func setPlace(_ place: SidebarCardPlace) { card.place = place }
}
