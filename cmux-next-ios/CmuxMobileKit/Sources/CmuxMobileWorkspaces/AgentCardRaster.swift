#if os(iOS)
import CmuxMobileAgentChat
import CmuxMobileDesign
import CmuxMobileModel
import CmuxTabsKit
import Observation
import QuartzCore
import SwiftUI
import UIKit

/// What an agent card's snapshot was drawn from: the turns it shows and how
/// it is drawn. A card shows its snapshot only while every field matches.
struct AgentCardRasterKey: Equatable {
    var turns: [AgentTurn]
    var colorScheme: ColorScheme
    /// The page size the card is laid out at (the kit scales it down).
    var page: CGSize
    /// Page points from the top the picture holds: a card's, the whole page (`AgentTabCard.pictureKey`).
    var visibleHeight: CGFloat
    var topInset: CGFloat
    var bottomInset: CGFloat
    /// Pixels per page point: the card's on-screen resolution.
    var scale: CGFloat
    /// The screen's scale, which the page lays its text out at; nil: `scale`. A still lays out at
    /// its own density (the card's, smaller), and text rounded to other pixels pushed an edited
    /// file's folder off its row in the picture (2026-12-05).
    var layoutScale: CGFloat?
    /// What the rows load before they can be drawn as a still is ready: their sent images'
    /// thumbnails (`AgentChatPreview.picturesReady`; a picture runs no `.task`).
    var pictures = true
    /// The chat's diffs as drawn (`ChatDiffCache.version`): an edit's snippet and the
    /// edited-files card draw once their diff lands, and the picture is drawn again then.
    var diffs = 0
    /// The person's text size: a still is drawn outside the card's view tree, so the picture
    /// is drawn at this one, as the page is (the card's own environment's).
    var textSize: DynamicTypeSize = .large
    /// The chat's Text and Width (its text size step and column), which its page draws in.
    var display = ChatDisplaySettings()

    /// Drawn the same way (scheme, size, insets, resolution, text), whatever the
    /// turns: an older picture of the same layout stands in until the new
    /// one is drawn, as a terminal's last frame does.
    func sameLayout(_ other: AgentCardRasterKey) -> Bool {
        colorScheme == other.colorScheme && page == other.page && visibleHeight == other.visibleHeight
            && topInset == other.topInset && bottomInset == other.bottomInset && scale == other.scale
            && layoutScale == other.layoutScale && textSize == other.textSize && display == other.display
    }

    /// Whether a card for this key may show `picture`: one drawn for this
    /// key, or (while a newer one waits) an older one of the same layout when
    /// this key can be drawn at all. A key that cannot be drawn (an image
    /// still loading) shows the live preview: an older picture would freeze
    /// the card on what it showed before the image arrived.
    func mayShow(_ picture: AgentCardRasterKey) -> Bool {
        picture == self || (isDrawable && picture.sameLayout(self))
    }

    /// A card is a still of its page, a running turn included (its working
    /// label would animate every frame on a live card; the card's copy follows
    /// the chat at most once a second, `AgentCardFeed`). An image attachment
    /// without its bytes loads them in a `.task`, which never runs in a
    /// picture: that turn is drawn live (bytes already in the turn draw).
    var isDrawable: Bool {
        let pendingImage = turns.contains { $0.attachments.contains { $0.kind == .image && $0.data == nil } }
        return !pendingImage && pictures && page.width > 0 && visibleHeight > 0
    }
}

extension AgentCardRasterKey {
    /// The key a card for `feed` asks for now: a built card's (`AgentTabCard`) and one drawn
    /// before it is built (`WorkspaceTabsSource.nextAgentCardAhead`).
    @MainActor
    /// Reads (and so observes) what the card waits for: decoded thumbnails and the chat's diffs.
    static func current(_ feed: AgentCardFeed, turns: [AgentTurn]? = nil, colorScheme: ColorScheme, page: CGSize,
                        visibleHeight: CGFloat, topInset: CGFloat, bottomInset: CGFloat, scale: CGFloat,
                        layoutScale: CGFloat? = nil, textSize: DynamicTypeSize = .large) -> AgentCardRasterKey {
        let turns = turns ?? feed.turns
        return AgentCardRasterKey(turns: turns, colorScheme: colorScheme, page: page, visibleHeight: visibleHeight,
                                  topInset: topInset, bottomInset: bottomInset, scale: scale, layoutScale: layoutScale,
                                  pictures: AgentChatPreview.picturesReady(turns), diffs: feed.store.diffs.version,
                                  textSize: textSize, display: ChatDisplayPreferences.shared.settings(for: feed.store.summary))
    }
}

/// Agent cards drawn once as pictures. A chat's preview is a full page of
/// transcript (markdown, edits, attachments) and cost about 45 ms to build,
/// so a grid card that scrolled into view (or came back after it was
/// released) missed frames. Terminal and browser cards are already pictures
/// of their pages; an agent card becomes one too, drawn while the grid rests
/// (`TabsDataSource.overviewIdleChanged`), one per frame, for cards the grid
/// has built, each time their turns or appearance change, and shown by every
/// later build of the card.
@MainActor
final class AgentCardRasterizer: NSObject {
    /// Feeds waiting for a picture, oldest request first.
    private var queue: [(feed: AgentCardFeed, key: AgentCardRasterKey)] = []
    /// Most recently drawn last; the oldest picture goes past `limit`.
    private var drawn: [ObjectIdentifier] = []
    private var owners: [ObjectIdentifier: AgentCardFeed] = [:]
    /// The thumbnails of the one card waiting for a picture (`AgentChatPreview.picturesResident(_:holding:)`):
    /// held until its picture is drawn, so one let go by the cache's bound while the card waits for
    /// another is not decoded again (two that do not fit the bound together evicted each other on
    /// every frame). One card at a time: the card waiting stays first in the queue until its
    /// decodes land, so held images never add up across cards beyond the cache's bound (one card
    /// shows at most six cropped thumbnails), and the hold is let go when the grid moves or hides
    /// and on a memory warning.
    private var held: (id: ObjectIdentifier, hold: AgentChatPreview.PictureHold)?
    private var link: CADisplayLink?
    private(set) var idle = false
    /// How pictures are drawn now (scheme, size, resolution): the last key
    /// a card asked for, the template for cards not built yet.
    private(set) var lastKey: AgentCardRasterKey?
    /// While the grid rests and no built card waits: the next card not built
    /// yet to draw (nearest first), or nil when the nearest `limit` are drawn.
    var ahead: (@MainActor (AgentCardRasterKey) -> (AgentCardFeed, AgentCardRasterKey)?)?
    /// Pictures kept (about 2.3 MB each: a whole page at a column card's resolution): an
    /// 80-tab grid's agent cards, at most about 46 MB. A picture holds the whole page, not only
    /// the band its grid card shows: the card stands in for its page while it zooms open
    /// (`tabsKitCardAnchored`), and a picture of the band left the page's lower part empty
    /// until the zoom landed, where it came in at once.
    let limit: Int
    /// Pictures drawn (tests and the rig's log).
    private(set) var renders = 0

    /// Built cards on screen now, per feed (`setShown`; a grid card and its long-press preview
    /// are two): a memory warning keeps their pictures.
    private var shown: [ObjectIdentifier: Int] = [:]

    init(limit: Int = 20, memoryPressure: MemoryPressure = .shared) {
        self.limit = limit
        super.init()
        memoryPressure.register(self) { [weak self] in self?.relieveMemoryPressure() }
    }

    /// A memory warning: the thumbnails held for the card waiting go, and so does every
    /// picture no card on screen shows (about 2.3 MB each). A card built again asks for its
    /// picture (`AgentTabCard`) and shows the live preview until it is drawn, as a card never
    /// drawn does; the cards on screen keep theirs, so nothing the person sees changes.
    func relieveMemoryPressure() {
        held = nil
        for id in drawn where shown[id] == nil { owners.removeValue(forKey: id)?.raster = nil }
        drawn.removeAll { shown[$0] == nil }
    }

    /// A built card is on screen (`AgentTabCard` appeared) or left it.
    func setShown(_ feed: AgentCardFeed, _ shown: Bool) {
        let id = ObjectIdentifier(feed)
        let count = (self.shown[id] ?? 0) + (shown ? 1 : -1)
        self.shown[id] = count > 0 ? count : nil
    }

    /// Whether a waiting card holds thumbnails now (tests).
    var holdsThumbnails: Bool { held != nil }

    /// The card wants its picture for `key` (it shows the live preview until then).
    func want(_ feed: AgentCardFeed, _ key: AgentCardRasterKey) {
        lastKey = key
        if feed.raster?.key == key || feed.liveOnly == key { return }
        queue.removeAll { $0.feed === feed }
        guard key.isDrawable else {
            if held?.id == ObjectIdentifier(feed) { held = nil }
            return
        }
        queue.append((feed, key))
        startIfNeeded()
    }

    func setIdle(_ idle: Bool) {
        self.idle = idle
        if idle {
            startIfNeeded()
        } else {
            // The grid moves or hides: no card is drawn until it rests, so nothing is held for one.
            held = nil
            stop()
        }
    }

    private func startIfNeeded() {
        guard idle, link == nil, !queue.isEmpty || ahead != nil else { return }
        let link = CADisplayLink(target: self, selector: #selector(frame))
        link.preferredFrameRateRange = CAFrameRateRange(minimum: 30, maximum: 60, preferred: 60)
        link.add(to: .main, forMode: .common)
        self.link = link
    }

    private func stop() {
        link?.invalidate()
        link = nil
    }

    /// One display frame: draws the next card waiting (internal for tests).
    @objc func frame() {
        guard idle else { return stop() }
        let next: (AgentCardFeed, AgentCardRasterKey)?
        if let first = queue.first {
            next = first
        } else if let template = lastKey {
            next = ahead?(template)
        } else {
            next = nil
        }
        guard let (feed, key) = next else { return stop() }
        let id = ObjectIdentifier(feed)
        guard feed.raster?.key != key, feed.liveOnly != key, key.isDrawable else {
            dequeue(feed)
            if held?.id == id { held = nil }
            return
        }
        // One card at a time holds its thumbnails: another card's are let go.
        let hold = (held?.id == id ? held?.hold : nil) ?? AgentChatPreview.PictureHold()
        held = (id, hold)
        // A thumbnail the cache let go since the key was ready is decoded again first: this card
        // stays first and waits for that decode (it lands in `hold`), holding the thumbnails it
        // has, rather than being drawn with a placeholder.
        guard AgentChatPreview.picturesResident(key.turns, holding: hold) else {
            if queue.first?.feed !== feed {
                dequeue(feed)
                queue.insert((feed, key), at: 0)
            }
            return
        }
        dequeue(feed)
        held = nil
        // Rows a picture cannot draw (math is a web view): the card stays live for these turns,
        // and an older picture does not stand in for them.
        guard AgentChatPreview.drawsAsStill(store: feed.store, turns: key.turns) else {
            feed.liveOnly = key
            feed.raster = nil
            drawn.removeAll { $0 == id }
            owners[id] = nil
            return
        }
        if let image = AgentChatPreview.drawing(hold, { Self.render(feed, key) }) {
            feed.raster = (key, image)
            renders += 1
            remember(feed)
        }
    }

    /// Draws `feed`'s picture for `key` now, outside the grid's own frames: a page shows and
    /// rests, and the cards the grid would show first are drawn before it opens
    /// (`WorkspaceTabsSource.drawOneCardAhead`). False when nothing was drawn: the picture is
    /// there, the key cannot be drawn yet (a thumbnail decoding, asked for again here), or its
    /// rows stay live.
    func drawNow(_ feed: AgentCardFeed, _ key: AgentCardRasterKey) -> Bool {
        guard feed.raster?.key != key, feed.liveOnly != key, key.isDrawable else { return false }
        let hold = AgentChatPreview.PictureHold()
        guard AgentChatPreview.picturesResident(key.turns, holding: hold) else { return false }
        guard AgentChatPreview.drawsAsStill(store: feed.store, turns: key.turns) else {
            feed.liveOnly = key
            return false
        }
        guard let image = AgentChatPreview.drawing(hold, { Self.render(feed, key) }) else { return false }
        // A built card's request for the same picture is answered.
        queue.removeAll { $0.feed === feed && $0.key == key }
        feed.raster = (key, image)
        renders += 1
        remember(feed)
        return true
    }

    private func dequeue(_ feed: AgentCardFeed) {
        if queue.first?.feed === feed { queue.removeFirst() } else { queue.removeAll { $0.feed === feed } }
    }

    /// Whether `feed` has a picture for `key` (or never can: an image still loading, or math).
    func isDone(_ feed: AgentCardFeed, _ key: AgentCardRasterKey) -> Bool {
        feed.raster?.key == key || feed.liveOnly == key || !key.isDrawable
    }

    private func remember(_ feed: AgentCardFeed) {
        let id = ObjectIdentifier(feed)
        drawn.removeAll { $0 == id }
        drawn.append(id)
        owners[id] = feed
        while drawn.count > limit {
            let old = drawn.removeFirst()
            owners.removeValue(forKey: old)?.raster = nil
        }
    }

    /// Forgets a feed's picture (its tab closed).
    func drop(_ feed: AgentCardFeed) {
        let id = ObjectIdentifier(feed)
        queue.removeAll { $0.feed === feed }
        drawn.removeAll { $0 == id }
        owners[id] = nil
        shown[id] = nil
        if held?.id == id { held = nil }
    }

    /// The card's preview as the kit lays it out (full page, top aligned,
    /// clipped to what the card shows), at the card's pixel resolution and laid out at the
    /// screen's (`layoutScale`: text rounded to the card's pixels pushed an edited file's folder
    /// off its row). Drawn as its page draws (`TabsKitStill`), with the app's tint: `ImageRenderer`
    /// drew the answer's More button as a yellow prohibited sign, a prompt's bubble as a gray bar
    /// down the right edge and the share glyph blue (Aziz, 2026-12-04). Its moving views (a running
    /// subagent's dots, the Working row's spinner and shimmer) at rest (`cmuxMobileStill`), as every
    /// tab preview draws them, and its rows as a still (`StillDrawing`): the live card's rows size
    /// against the grid's scroll view, as wide as the page.
    static func render(_ feed: AgentCardFeed, _ key: AgentCardRasterKey) -> UIImage? {
        let content = AgentChatPreview(store: feed.store, turns: key.turns, topInset: key.topInset, bottomInset: key.bottomInset)
            .stillDrawing(containerWidth: key.page.width)
            .frame(width: key.page.width, height: key.page.height)
            .frame(width: key.page.width, height: key.visibleHeight, alignment: .top)
            .clipped()
            .cmuxMobileTint()
            .cmuxMobileStill()
            .environment(\.colorScheme, key.colorScheme)
            .environment(\.dynamicTypeSize, key.textSize)
            .environment(\.displayScale, key.layoutScale ?? key.scale)
        return TabsKitStill.image(content, layout: CGSize(width: key.page.width, height: key.visibleHeight), scale: key.scale,
                                  style: key.colorScheme == .dark ? .dark : .light)
    }
}

/// A grid card of a chat not read yet this launch is built before its transcript: it shows the
/// chat's empty page, and its rows came in as a cut once the chat was read, one frame at another
/// scroll position than the picture that followed (2026-12-14, the first grid of a launch: three
/// cards in a row, about 90 ms apart, well after the zoom had landed). The arrival dissolves in
/// instead: the card's ground covers the rows in the frame they arrive and clears over `fade`.
/// A card that has rows or a picture when it is built never dissolves: only the change from
/// nothing to something does.
enum AgentCardArrival {
    /// The dissolve's length (seconds).
    static let fade = 0.18

    /// Whether the card has something of its chat to show: a picture that may show, or turns.
    static func filled(turnsEmpty: Bool, hasPicture: Bool) -> Bool { hasPicture || !turnsEmpty }
}

/// The rows a chat's card shows above its page's top bar's lower edge, covered while the card
/// stands in for its page in a zoom to the page. The page hides those rows under its bar (its
/// scroll view's soft top edge); the card shows them, the page's top being the card's. Without
/// the cover they crossed the status bar's clock as the card grew and went in the dissolve at
/// the landing (2026-12-15). The cover comes in over the first part of the flight, and goes
/// again when the zoom is turned back to the grid, where the card shows those rows. One opacity
/// animation each way, run by the render server: nothing is drawn again per frame.
private struct BarZoneCover: View {
    /// The top bar's lower edge on the page (page points).
    let barBottom: CGFloat
    let covers: Bool
    @State private var shown = false

    /// The cover is whole down to `soft` points above the bar's edge and clear just below it.
    private static let soft: CGFloat = 28
    private static let below: CGFloat = 4

    var body: some View {
        let height = barBottom + Self.below
        let ground = Color.cmuxMobileBackground
        LinearGradient(stops: [.init(color: ground, location: 0),
                               .init(color: ground, location: height > 0 ? max(0, barBottom - Self.soft) / height : 0),
                               .init(color: ground.opacity(0), location: 1)],
                       startPoint: .top, endPoint: .bottom)
            .frame(height: height)
            .opacity(shown ? 1 : 0)
            .allowsHitTesting(false)
            .accessibilityHidden(true)
            // motion: allow a 0.2 s fade of a cover in place (nothing moves).
            .onAppear { withAnimation(.easeIn(duration: 0.2)) { shown = covers } }
            // motion: allow the same fade in place, back out when the zoom turns to the grid (nothing moves).
            .onChange(of: covers) { _, covers in withAnimation(.easeInOut(duration: 0.18)) { shown = covers } }
    }
}

/// An agent tab's grid card: its picture when one matches, else the live
/// preview (and a request for the picture).
struct AgentTabCard: View {
    let feed: AgentCardFeed
    let rasterizer: AgentCardRasterizer
    /// Card width over page width (`WorkspaceTabsSource.cardScale`).
    let cardScale: CGFloat
    let page: CGSize
    let topInset: CGFloat
    let bottomInset: CGFloat
    /// The page's side insets (iPhone Duo: the floating Workspaces list, the side strip): the chat
    /// is laid out between them, where the page's transcript is, which is what a card of the
    /// page's band shows. 0 on iPhone.
    var leading: CGFloat = 0
    var trailing: CGFloat = 0
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.displayScale) private var displayScale
    @Environment(\.dynamicTypeSize) private var textSize
    /// Drawn into a still (the dock's, a dragged card): the preview itself, the whole page the
    /// still shows, and no request for a
    /// picture or count of cards shown, for a card that is never on screen. It reads the chat's
    /// turns as they are now, not the feed's copy (which catches up only while the grid rests):
    /// the dock showed a chat that filled in after its card was made as its empty state ("What
    /// should Greeting Message do?"). The still's own watch draws it again when they change, at
    /// most every `QuickSlidePreviewStore.minInterval`.
    @Environment(\.tabsKitStill) private var still
    /// The card stands in for its page in a zoom, and the zoom heads to the page (`BarZoneCover`).
    @Environment(\.tabsKitCardAnchored) private var anchored
    @Environment(\.tabsKitCardOpening) private var opening

    private struct PictureRequest: Equatable {
        var key: AgentCardRasterKey
        var drawn: Bool
    }

    var body: some View {
        if leading == 0, trailing == 0 {
            chat
        } else {
            chat.padding(.leading, leading).padding(.trailing, trailing).background(Color.cmuxMobileBackground)
        }
    }

    /// The chat's own size: the page between its side insets.
    private var chatSize: CGSize { CGSize(width: max(1, page.width - leading - trailing), height: page.height) }

    @ViewBuilder private var chat: some View {
        if still {
            AgentChatPreview(store: feed.store, topInset: topInset, bottomInset: bottomInset)
        } else {
            onScreen(Self.pictureKey(feed, colorScheme: colorScheme, page: chatSize, topInset: topInset, bottomInset: bottomInset,
                                     displayScale: displayScale, cardScale: cardScale, textSize: textSize))
        }
    }

    /// The key of a card's picture: the whole page at the card's resolution. The grid card clips
    /// it to its band, and the card standing in for its page in a zoom shows all of it
    /// (`AgentCardRasterizer.limit`).
    static func pictureKey(_ feed: AgentCardFeed, colorScheme: ColorScheme, page: CGSize, topInset: CGFloat, bottomInset: CGFloat,
                           displayScale: CGFloat, cardScale: CGFloat, textSize: DynamicTypeSize) -> AgentCardRasterKey {
        AgentCardRasterKey.current(feed, colorScheme: colorScheme, page: page, visibleHeight: page.height,
                                   topInset: topInset, bottomInset: bottomInset, scale: displayScale * cardScale,
                                   layoutScale: displayScale, textSize: textSize)
    }

    private func onScreen(_ key: AgentCardRasterKey) -> some View {
        let picture = feed.raster.flatMap { key.mayShow($0.key) ? $0.image : nil }
        let filled = AgentCardArrival.filled(turnsEmpty: feed.turns.isEmpty, hasPicture: picture != nil)
        // One container (a `Group` hands its modifiers to whichever branch is in, so the cover
        // would start again, clear, when the picture replaces the rows).
        return ZStack {
            // The picture, also while a newer one waits for the grid to rest:
            // building a card never lays out a page of transcript then.
            if let picture {
                Image(uiImage: picture)
                    .resizable()
                    .frame(width: chatSize.width, height: key.visibleHeight)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
                    .background(Color.cmuxMobileBackground)
            } else {
                AgentChatPreview(store: feed.store, turns: feed.turns, topInset: topInset, bottomInset: bottomInset)
            }
        }
        // The chat's rows arriving on a card built before them dissolve in (`AgentCardArrival`):
        // the card's ground covers them in the frame they arrive and clears over `fade`. A cover,
        // not a transition on the rows: their picture replaces the live rows a frame or two
        // later, and a view that came in then would be at full strength at once.
        .keyframeAnimator(initialValue: 0.0, trigger: filled) { content, cover in
            content.overlay { Color.cmuxMobileBackground.opacity(cover).allowsHitTesting(false) }
        } keyframes: { _ in
            KeyframeTrack {
                MoveKeyframe(1.0)
                LinearKeyframe(0.0, duration: AgentCardArrival.fade, timingCurve: .easeOut)
            }
        }
        .overlay(alignment: .top) {
            if anchored { BarZoneCover(barBottom: max(0, topInset - 8), covers: opening) }
        }
        .onAppear { rasterizer.setShown(feed, true) }
        .onDisappear { rasterizer.setShown(feed, false) }
        // Asked again when its picture is dropped (the cache's oldest goes, or a memory warning).
        .onChange(of: PictureRequest(key: key, drawn: feed.raster?.key == key), initial: true) { _, request in
            guard !request.drawn else { return }
            // A key that cannot be drawn: the old picture goes (the card is live until it can).
            if !request.key.isDrawable, feed.raster != nil { rasterizer.drop(feed); feed.raster = nil }
            rasterizer.want(feed, request.key)
        }
    }
}
#endif
