public import AppKit
import CmuxNextPages
import CmuxNextWakeups

/// The app's last New Tab page frames (cx-ec99), one per pane size: a New Tab page that has not
/// painted draws the one at its size, so Cmd-T never shows an empty pane. Each size keeps its own,
/// so a split pane's frame never replaces the whole area's that Cmd-N's new workspace shows (Leo
/// 2026-10-20: the page shifted in a new workspace opened from a split one). They are kept with
/// what they show: a change of the chat list or of the picked model drops them (and every page's
/// own remembered frame, `AgentPageRedraw`), so no page ever draws old chats or an old model; a
/// frame's size and appearance must match the pane's, so a pane with no size yet draws none.
///
/// Each is kept with the screen its page drew (``AgentPaneNewTab/drawsSameScreen(as:)``: the folder, the picks, the
/// layout), and a page is given only a picture of its own screen. A picture of another folder's page under this
/// page's row showed that folder's chip until the page painted, and the hand-over moved it (2026-12-08: the parked
/// spare follows the focused pane's folder, and in Chromium its picture was taken once per size).
@MainActor
public final class AgentPaneNewTabFrame {
    public static let shared = AgentPaneNewTabFrame()

    /// What the frame shows besides its size and appearance.
    public struct Content: Equatable, Sendable {
        /// The first page of the chat list (its hash).
        public var chats: Int?
        /// The picked agent and model.
        public var model: String?
    }

    public private(set) var content = Content()
    /// Bumped on every content change: a frame from an older generation shows old content.
    public private(set) var generation: UInt64 = 0
    /// `source`: the page a picture was taken from while a pane showed it (``capture(_:in:)``); nil for a parked page's.
    private var frames: [(picture: AgentPagePicture, appearance: NSAppearance.Name?, generation: UInt64, screen: AgentPaneNewTab?, source: ObjectIdentifier?)] = []
    /// Frames kept: the sizes of a split workspace's panes and of the whole area, and the screens drawn at them.
    static let sizes = 4

    /// What the kept pictures did, by count (`debug.new_tab state`, "pictures"): how many a change of content
    /// dropped, and what a page that had not drawn in its pane found when it asked for one. A bench reads them
    /// before and after a Cmd-T, and over a minute of streaming chats.
    public struct Counts: Equatable, Sendable {
        /// Pictures stored, changes of content that dropped at least one, and the pictures those dropped.
        public var stores = 0, drops = 0, dropped = 0
        /// Changes of content by what changed: the chat list, the picked model.
        public var chatChanges = 0, modelChanges = 0
        /// Covers: a parked page's own remembered picture, taken for its move into a pane; and what a page that had
        /// not painted found when it asked for the kept one at its pane's size (one, none).
        public var coverOwn = 0, coverKept = 0, coverNone = 0
        /// Of ``coverNone``, the asks that found a picture at the size and look, but of another screen.
        public var coverScreen = 0
        /// A page's own remembered picture at the right size, refused for showing older content.
        public var ownStale = 0
        /// Pictures a shown page did not give because a person had used it, and kept ones dropped because their
        /// page then said it was used with no mark of the host before (``pageReportedTouch(_:)``).
        public var captureTouched = 0, droppedTouched = 0
    }
    public private(set) var counts = Counts()

    /// The counts by name, with the pictures kept now and the content's generation.
    public var report: [String: Double] {
        ["kept": Double(frames.count), "generation": Double(generation), "stores": Double(counts.stores),
         "drops": Double(counts.drops), "dropped": Double(counts.dropped), "chat_changes": Double(counts.chatChanges),
         "model_changes": Double(counts.modelChanges), "cover_own": Double(counts.coverOwn),
         "cover_kept": Double(counts.coverKept), "cover_none": Double(counts.coverNone), "cover_screen": Double(counts.coverScreen),
         "own_stale": Double(counts.ownStale), "capture_touched": Double(counts.captureTouched), "dropped_touched": Double(counts.droppedTouched)]
    }

    public init() {}

    /// The frame drawn at `size` and `appearance`, with today's content. None for a pane not laid out yet (a zero
    /// size): it has no size to pick a frame by, and the newest frame of any size drew a split pane's page top-left
    /// in a new workspace's whole area until its page painted (Lawrence 2026-11-19: Cmd-N's page shifted). Its page
    /// asks again at the layout that gives it a size (``AgentPageRedraw/askPictureAtNewSize(of:)``).
    ///
    /// The picture is the PAGE's, with where the page lay in its pane (``AgentPagePicture/page``): under an address
    /// row it is lower and shorter than the pane. It is kept by the pane's size (within half a point: the size a
    /// spare is parked at and the size its pane then has are worked out apart), never by its own: every parked spare
    /// has its row, and a store that asked for a picture as large as the pane kept none (2026-12-07).
    ///
    /// `screen` is the context of the page that asks: only a picture of a page that drew the same screen answers. Nil
    /// (a caller with no page of its own: a test, a check that any picture is kept) asks for the newest of any screen.
    ///
    /// `theme`, when given, is the theme of the pane asked for (``AgentPaneView/themeKey(in:surface:)``): a picture
    /// drawn in another one is never its cover.
    public func picture(size: CGSize, appearance: NSAppearance.Name?, screen: AgentPaneNewTab? = nil, theme: String? = nil) -> AgentPagePicture? {
        guard size != .zero else { return nil }
        return frames.last {
            $0.generation == generation && $0.appearance == appearance && AgentPagePicture.sameSize(size, $0.picture.pane) && Self.sameScreen($0.screen, screen)
                && AgentPagePicture.sameTheme($0.picture.theme, theme)
        }?.picture
    }

    /// Whether a picture kept with `kept` is one of the screen `asked` draws. A side with no context (a picture a test
    /// stored, a caller with no page) refuses nothing.
    private static func sameScreen(_ kept: AgentPaneNewTab?, _ asked: AgentPaneNewTab?) -> Bool {
        guard let kept, let asked else { return true }
        return kept.drawsSameScreen(as: asked)
    }

    /// ``picture(size:appearance:)`` for a caller that draws at its pane's top-left corner, or that works only with
    /// such pictures (the split prefetch): only a picture that fills its pane, so one taken under a row is never
    /// drawn a row too high.
    public func image(size: CGSize, appearance: NSAppearance.Name?, screen: AgentPaneNewTab? = nil, theme: String? = nil) -> NSImage? {
        picture(size: size, appearance: appearance, screen: screen, theme: theme).flatMap { $0.fillsItsPane ? $0.image : nil }
    }

    /// The picture a page that has not painted covers its pane with until it does: the kept one at `size` and
    /// `appearance` of the screen the page draws (`screen`, its context), with where it lies in the pane
    /// (``picture(size:appearance:screen:)``). Counted by whether there was one, so a bench reads how many opens
    /// found none, and how many of those found only another screen's.
    public func cover(size: CGSize, appearance: NSAppearance.Name?, screen: AgentPaneNewTab? = nil, theme: String? = nil) -> AgentPagePicture? {
        let kept = picture(size: size, appearance: appearance, screen: screen, theme: theme)
        if kept != nil { counts.coverKept += 1 } else {
            counts.coverNone += 1
            if screen != nil, picture(size: size, appearance: appearance) != nil { counts.coverScreen += 1 }
        }
        return kept
    }

    /// A page's own remembered picture was taken to cover its move into a pane.
    func ownPictureTaken() { counts.coverOwn += 1 }

    /// A page's own remembered picture at the right size was refused: the content changed after it was taken.
    func ownPictureWasStale() { counts.ownStale += 1 }

    /// Keeps `image`, a picture that fills a pane of `size`, as the newest one at `size` and `appearance`.
    func store(_ image: NSImage, size: CGSize, appearance: NSAppearance.Name?, generation: UInt64) {
        store(AgentPagePicture(image: image, page: CGRect(origin: .zero, size: size), pane: size), appearance: appearance, generation: generation)
    }

    /// Keeps `picture` as the newest one for its pane's size, `appearance` and `screen`, the context of the page it
    /// shows (nil: a picture of no page's screen, which stands for any and replaces any at its size and look).
    /// `source`: the shown page it was taken from (``pageReportedTouch(_:)``).
    func store(_ picture: AgentPagePicture, appearance: NSAppearance.Name?, generation: UInt64, screen: AgentPaneNewTab? = nil, from source: AgentPaneModel? = nil) {
        counts.stores += 1
        let screen = screen?.screenKey
        frames.removeAll {
            AgentPagePicture.sameSize($0.picture.pane, picture.pane) && $0.appearance == appearance && Self.sameScreen($0.screen, screen) && $0.picture.theme == picture.theme
        }
        frames.append((picture, appearance, generation, screen, source.map { ObjectIdentifier($0) }))
        if frames.count > Self.sizes { frames.removeFirst(frames.count - Self.sizes) }
    }

    /// Whether `model`'s page, shown in a pane, may give the app's picture: never a page a person used. Its picture
    /// would hold what they typed, picked or scrolled to, and the next New Tab page would stand over it. The host
    /// marks a key, a click, a scroll, a paste and a drop before the page gets it (``AgentPaneHostTouch``), so a
    /// picture taken while this holds shows none of them. Asked when a capture starts and when its snapshot is back.
    func givesPicture(_ model: AgentPaneModel) -> Bool {
        guard model.userTouched else { return true }
        counts.captureTouched += 1
        return false
    }

    /// `model`'s page said for the first time that it was used. Input the host did not see first (the system's
    /// dictation, a value an accessibility client set) is in the page before anyone knows: a picture taken from
    /// that page while a pane showed it may hold it, so it goes. With the host's mark set the picture was taken
    /// before the input, and stays; so does a parked page's, which has no source.
    func pageReportedTouch(_ model: AgentPaneModel) {
        guard !model.hostTouch.marked else { return }
        let kept = frames.count
        frames.removeAll { $0.source == ObjectIdentifier(model) }
        counts.droppedTouched += kept - frames.count
    }

    /// What one page draws: the chat list and model it last drew, and how many answers it got.
    private struct Page {
        weak var model: AgentPaneModel?
        var chats: Int?
        var picked: String?
        var answers = 0
    }
    private var pages: [ObjectIdentifier: Page] = [:]

    /// A page model was made: it draws the model picked now (its New Tab payload's last picks).
    public func pageMade(_ model: AgentPaneModel) {
        pages = pages.filter { $0.value.model != nil }
        pages[ObjectIdentifier(model)] = Page(model: model, chats: nil, picked: content.model)
    }

    /// `model`'s page draws today's chat list and model.
    func shows(_ model: AgentPaneModel) -> (Bool, answers: Int) {
        guard let page = pages[ObjectIdentifier(model)] else { return (false, 0) }
        return ((content.chats == nil || page.chats == content.chats) && page.picked == content.model, page.answers)
    }

    /// `view` (a New Tab page in `host`) 400 ms after it painted (its chats and chips in), clear
    /// areas left clear: what the next New Tab page draws until it paints. Only when no frame with
    /// today's content, size and appearance is held, and the page draws today's content (it drew an
    /// answer one page frame before the capture, and none came meanwhile); one capture per page at a
    /// time, never of a hidden page (perf-tabs I6).
    public func capture(_ view: AgentPaneView, in host: NSView) {
        let redraw = view.redraw
        // A page out of sight in the spare pool's parking gives no frame from here. Each one cost a show and a hide of
        // the page and a picture, and a parked page hears every change of the chat list: while chats streamed, the
        // pool took a frame and three split renders per change. Its owner hears that its cover may be old
        // (``AgentPaneSpareCovers``) and takes it again in a turn at rest.
        if host is PageOffscreenParking { redraw.newTabFrameCaptureChanged?(false); return }
        guard !redraw.givesNewTabFrame else { return }
        redraw.givesNewTabFrame = true
        view.model.whenPainted { [weak self, weak view, weak host, weak redraw] in
            let settle = DemandTimer(owner: "newTab.frame.settle")
            settle.schedule(after: .milliseconds(400)) { @MainActor in
                withExtendedLifetime(settle) {}
                defer { redraw?.givesNewTabFrame = false }
                guard let self, let view, let host, let redraw, view.model.newTab != nil, !view.pageDrawsOverCovers, view.isDescendant(of: host),
                      view.window != nil, !view.isHiddenOrHasHiddenAncestor else { return }
                let size = host.bounds.size, appearance = host.effectiveAppearance.bestMatch(from: [.aqua, .darkAqua])
                let takenAt = self.generation, before = self.shows(view.model), screen = view.model.newTab
                let theme = AgentPaneView.themeKey(in: host, surface: view.surfaceKind)
                // The page fills `host` and its picture is its own area there, under its row (``AgentPaneView/pictureArea``).
                let area = view.pictureArea
                guard size != .zero, AgentPagePicture.sameSize(view.frame.size, size), before.0, self.picture(size: size, appearance: appearance, screen: screen, theme: theme) == nil else { return }
                guard self.givesPicture(view.model) else { return }
                // One page frame first: an answer handed to the page before this is drawn by then.
                await withCheckedContinuation { done in redraw.afterNextFrame { done.resume() } }
                guard view.window != nil, !view.isHiddenOrHasHiddenAncestor, view.isDescendant(of: host), host.bounds.size == size,
                      AgentPagePicture.sameSize(view.frame.size, size), view.pictureArea == area,
                      let snapshot = await redraw.snapshot(), AgentPagePicture.sameSize(snapshot.size, area.size), view.snapshotKeepsClearAreas,
                      takenAt == self.generation, self.shows(view.model) == before, let screen, view.model.newTab?.drawsSameScreen(as: screen) == true,
                      self.givesPicture(view.model) else { return }
                var picture = AgentPagePicture(image: snapshot, page: CGRect(origin: area.origin, size: snapshot.size), pane: size)
                picture.theme = theme
                self.store(picture, appearance: appearance, generation: takenAt, screen: screen, from: view.model)
            }
        }
    }

    /// The chat list answer `model`'s page asked for (`chats.page`). The first page (no cursor, no
    /// search) sets the list: a chat's key, title, folder and time, and the row design, which the page
    /// draws; other fields (a streamed preview) move nothing.
    func chatsAnswered(_ answer: AgentPaneChatsPage, query: AgentPaneChatsQuery, to model: AgentPaneModel) {
        let key = ObjectIdentifier(model)
        pages[key, default: Page(model: model)].answers += 1
        guard query.cursor == nil, query.text?.isEmpty ?? true else { return }
        var hasher = Hasher()
        for chat in answer.chats { hasher.combine(chat.id); hasher.combine(chat.title); hasher.combine(chat.cwd); hasher.combine(chat.updatedAt) }
        hasher.combine(answer.design); hasher.combine(answer.ready); hasher.combine(answer.enabled)
        let drawn = hasher.finalize()
        pages[key]?.chats = drawn
        update(\.chats, drawn)
    }

    /// `model`'s New Tab page picked an agent or model (or dismissed the harness hint).
    public func modelChanged(_ pick: AgentPaneRememberedPick, by model: AgentPaneModel) {
        let picked = pick.agent + "/" + (pick.model ?? "") + (pick.dismissesHarnessHint ? "/hint-dismissed" : "")
            + (pick.started.map { "/started:" + $0 } ?? "")
            + (pick.forCloud ? "/cloud/" + (pick.effort ?? "") : "")
            + (pick.newChatMode.map { "/mode:\($0.bucket)/\($0.harness)/\($0.mode)\($0.forget ? "/forget" : "")" } ?? "")
            + (pick.addedRepo.map { "/repo:\($0.fullName)/\($0.at)" } ?? "")
        pages[ObjectIdentifier(model), default: Page(model: model)].picked = picked
        update(\.model, picked)
    }

    private func update<Value: Equatable>(_ field: WritableKeyPath<Content, Value>, _ value: Value) {
        guard content[keyPath: field] != value else { return }
        content[keyPath: field] = value
        generation &+= 1
        if (field as AnyKeyPath) == (\Content.chats as AnyKeyPath) { counts.chatChanges += 1 } else { counts.modelChanges += 1 }
        if !frames.isEmpty { counts.drops += 1; counts.dropped += frames.count }
        frames = []
    }
}

extension AgentPageRedraw {
    /// From the pane view's ``AgentPaneView/layout()``: a New Tab page that has not painted asks its pane for its
    /// picture (``AgentPaneView/drawsLastPage``) at each size it gets in a pane. A pane can show its page before the
    /// pane's own first layout (a new workspace's pane made with its page's view: a spare still loading), when it has
    /// no size to pick a frame by (``AgentPaneNewTabFrame/image(size:appearance:)``). A view laid out in its pane is
    /// in the pane's layout pass, so the frame at the pane's size is in the pane's first frame with this view. A view
    /// still parked (``PageOffscreenParking``: a spare its pane has not taken yet) asks nothing: its pane has no size
    /// yet and gives no picture; the move into the pane asks again (``paneWired(_:)``). A pane that already shows
    /// a picture keeps it (the closure draws none over one).
    func askPictureAtNewSize(of pane: NSView) {
        guard let view = pane as? AgentPaneView, view.model.newTab != nil, !view.model.hasPainted, view.bounds.size != pictureAskedAt,
              !view.bounds.isEmpty, !(view.superview is PageOffscreenParking), let draw = view.drawsLastPage else { return }
        pictureAskedAt = view.bounds.size
        _ = draw()
    }

    /// A pane set `view`'s ``AgentPaneView/drawsLastPage`` (each show), or `view` has another superview (a parked
    /// spare its pane took): the page asks that pane again at its next layout, also at a size it asked its last pane
    /// at (a spare closed before it painted, taken again by the next Cmd-N) or at the size it was parked at.
    func paneWired(_ view: AgentPaneView) {
        pictureAskedAt = .zero
        if view.model.newTab != nil, !view.model.hasPainted { view.needsLayout = true }
    }
}

extension AgentPagePicture {
    /// The picture covers its whole pane: a page with no bar over it. Only such a picture can be drawn at the pane's
    /// top-left corner.
    var fillsItsPane: Bool { page.origin == .zero && Self.sameSize(page.size, pane) }

    /// Whether a picture of `size` is one of a rectangle of `other`: within half a point, as one size comes from a
    /// view and the other from the picture's pixels.
    static func sameSize(_ size: CGSize, _ other: CGSize) -> Bool {
        abs(size.width - other.width) <= 0.5 && abs(size.height - other.height) <= 0.5
    }
}
