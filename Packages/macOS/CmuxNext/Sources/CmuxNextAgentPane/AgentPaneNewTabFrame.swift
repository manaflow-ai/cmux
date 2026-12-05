public import AppKit
import CmuxNextDesign
import CmuxNextPages
import CmuxNextWakeups

/// The app's last New Tab page frames (cx-ec99), one per pane size: a New Tab page that has not
/// painted draws the one at its size, so Cmd-T never shows an empty pane. Each size keeps its own,
/// so a split pane's frame never replaces the whole area's that Cmd-N's new workspace shows (Leo
/// 2026-10-20: the page shifted in a new workspace opened from a split one). They are kept with
/// what they show: a change of the chat list or of the picked model drops them (and every page's
/// own remembered frame, `AgentPageRedraw`), so no page ever draws old chats or an old model; a
/// frame's size and appearance must match the pane's, so a pane with no size yet draws none.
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
    /// The sizes of the frames held with today's content (`debug.new_tab state`).
    public var sizesHeld: [CGSize] { frames.filter { $0.generation == generation }.map(\.size) }
    /// Bumped on every content change: a frame from an older generation shows old content.
    public private(set) var generation: UInt64 = 0
    private var frames: [(image: NSImage, size: CGSize, appearance: NSAppearance.Name?, generation: UInt64, look: Look, window: ObjectIdentifier?)] = []
    /// Frames kept: the sizes of a split workspace's panes and of the whole area. The bound of the store: at most this many
    /// pictures of a page's own area as the page gave it, none composed or padded to its pane, each in one form only (its
    /// decoded pixels: Chromium's PNG is decoded off the main actor and not kept, ``PageWebView/clearAreaSnapshot()``; a
    /// WebKit snapshot is pixels). One takes its area's pixels x 4 bytes: a 1200x760 pt area at 2x is 2400 x 1520 x 4 =
    /// 14.6 MB; the worst case, a 6K display at 2x (a 3008x1692 pt window, its pane area about 6016x3300 px), is about
    /// 79 MB, four 318 MB. They go at a memory warning (``dropAll()``, from the spare pool's pressure state), with
    /// their window (``windowClosed(_:)``) and at every content change.
    static let sizes = 4

    /// What a picture was drawn with besides its pane's size, appearance and content: the screen's backing scale (a picture
    /// at another scale shows soft, then the page sharp: a visible change at the swap), the page's theme (the digest the
    /// page got, ``AgentPageEvent/theme(_:surface:)``: a theme, tint or opacity change keeps aqua or darkAqua but draws
    /// other colours) and the height of the omnibar row over it (the pane draws the row; the picture lies under it, so
    /// another row height puts each pixel elsewhere). A cold page finds a picture only with its own look; with none it
    /// takes the paint hold.
    public struct Look: Equatable, Sendable {
        public var scale: CGFloat
        public var theme: String?
        /// Whole pixels of `scale`: the stored row (a pane less its picture's height) and a page's row (a pane less its
        /// page's area) are made by other sums, and with a fractional row height they differed in the last bit, so the
        /// picture never matched and nothing said why.
        public var row: CGFloat { didSet { row = Self.pixel(row, scale) } }
        public init(scale: CGFloat, theme: String?, row: CGFloat = 0) {
            (self.scale, self.theme, self.row) = (scale, theme, Self.pixel(row, scale))
        }

        static func pixel(_ points: CGFloat, _ scale: CGFloat) -> CGFloat {
            scale > 0 ? (points * scale).rounded() / scale : points.rounded()
        }
    }

    public init() {}

    /// The frame drawn at `size` and `appearance`, with today's content. None for a pane not laid out yet (a zero
    /// size): it has no size to pick a frame by, and the newest frame of any size drew a split pane's page top-left
    /// in a new workspace's whole area until its page painted (Lawrence 2026-11-19: Cmd-N's page shifted). Its page
    /// asks again at the layout that gives it a size (``AgentPageRedraw/askPictureAtNewSize(of:)``).
    /// `look`: the screen scale and theme the page draws with now; nil takes a picture of any look (a check that one is held).
    public func image(size: CGSize, appearance: NSAppearance.Name?, look: Look? = nil) -> NSImage? {
        guard size != .zero else { return nil }
        return frames.last { $0.generation == generation && $0.appearance == appearance && size == $0.size && (look == nil || look == $0.look) }?.image
    }

    /// The picture for New Tab page `view` shown in `host` (a pane's content area) of `size` (`host`'s now when nil), and
    /// the points of the row over it; nil when none has the look of a page there (``look(in:size:row:)``).
    public func picture(for view: AgentPaneView, in host: NSView, size: CGSize? = nil) -> (image: NSImage, row: CGFloat)? {
        let size = size ?? host.bounds.size
        // The row on the host window's pixels: a cold page asks before it is in its pane (no window yet), and the
        // main screen's scale (the row's fallback) differs from the pane window's on a mixed display setup.
        guard let look = look(in: host, size: size, row: view.newTabRow(in: size, scale: host.window?.backingScaleFactor)),
              let image = image(size: size, appearance: host.launchImageAppearance, look: look) else { return nil }
        return (image, Self.row(over: image, in: size))
    }

    /// The look of a New Tab page in `host` (a pane's content area, or the parking of a spare) of `size` under a row of
    /// `row` points: the backing scale of `host`'s window and the theme of `host`'s scope, which the page draws with
    /// there. The one source of a picture's look, at its store (the window it was taken in) and at its lookup (the
    /// pane's window). Nil for a host in no window: no picture is kept or looked up for it. Before 2026-12-04 a lookup
    /// read the theme of the page itself (a cold Cmd-T's page is not in its pane yet: the default theme's picture in a
    /// themed workspace), took scale 2 out of a window, and the store read the scale from the picture's pixels, which an
    /// image made from decoded pixels gave as 1 for a 2x picture: a scale-1 host never found its pictures.
    public func look(in host: NSView, size: CGSize, row: CGFloat) -> Look? {
        guard let window = host.window else { return nil }
        return Look(scale: window.backingScaleFactor, theme: theme(in: host), row: row)
    }

    /// What ``theme(in:)`` made last: a cold Cmd-T asks for the theme 2 or 3 times in its key's turn, and each digest is a
    /// JSON encode, a JSON parse and a SHA-256. It is made again when the scope, its colours or the appearance change.
    private struct ThemeMade {
        weak var scope: ThemeScope?
        let generation: Int
        let appearance: NSAppearance.Name?
        let key: String?
    }
    private var themeMade: ThemeMade?

    /// The digest of the theme that a New Tab page drawn in `view`'s scope gets (``AgentPageEvent/theme(_:surface:)``'s
    /// `key`, as the page's drawn copies use it): the key of a picture taken there, and of a lookup for a page shown there.
    public func theme(in view: NSView) -> String? {
        let scope = view.themeScope, appearance = view.launchImageAppearance
        if let made = themeMade, made.scope === scope, made.generation == scope.generation, made.appearance == appearance {
            return made.key
        }
        let key = view.performWithTheme { AgentPageEvent.theme(view.themeTokens, surface: .newTabPage)?.value["key"]?.stringValue }
        themeMade = ThemeMade(scope: scope, generation: scope.generation, appearance: appearance, key: key)
        return key
    }

    /// Whether `page`, a picture of a New Tab page's own area, is of a pane of `size`: as wide, not taller (the row the pane
    /// draws over it takes the rest). Before 2026-12-04 a picture had to be the pane's size, and no New Tab page with its
    /// row ever gave one: Cmd-T with no spare showed nothing until the page painted.
    public static func fits(_ page: NSImage, in size: CGSize) -> Bool {
        abs(page.size.width - size.width) < 0.5 && page.size.height > 0 && page.size.height <= size.height + 0.25
    }

    /// The points of a pane of `size` above `page`'s top: the row the pane draws there (the picture shows under it).
    public static func row(over page: NSImage, in size: CGSize) -> CGFloat { max(0, size.height - page.size.height) }

    /// Keeps `image` (the page's own area, ``fits(_:in:)``) as the frame of a pane of `size` and `appearance`, the newest one,
    /// drawn with `look` (``look(in:size:row:)`` in the window it was taken in). `window`: that window; its pictures go
    /// when it closes.
    func store(_ image: NSImage, size: CGSize, appearance: NSAppearance.Name?, generation: UInt64, look: Look, window: NSWindow? = nil) {
        guard Self.fits(image, in: size) else { return }
        frames.removeAll { $0.size == size && $0.appearance == appearance }
        frames.append((image, size, appearance, generation, look, window.map(ObjectIdentifier.init)))
        if frames.count > Self.sizes { frames.removeFirst(frames.count - Self.sizes) }
    }

    /// Drops every picture: the app's memory level is not normal (the spare pool's pressure state).
    public func dropAll() {
        frames = []
    }

    /// Drops the pictures taken in `window`, which closes.
    public func windowClosed(_ window: NSWindow) {
        frames.removeAll { $0.window == ObjectIdentifier(window) }
    }

    /// What one page draws: the chat list and model it last drew, and how many answers it got.
    private struct Page {
        weak var model: AgentPaneModel?
        var chats: Int?
        var picked: String?
        var answers = 0
    }
    private var pages: [ObjectIdentifier: Page] = [:]

    /// A page model was made: it draws the model picked now (its New Tab payload's last picks). `painted` runs once, when
    /// a New Tab page's first frame came (the app's bench mark of that moment, one per page).
    public func pageMade(_ model: AgentPaneModel, painted: (() -> Void)? = nil) {
        pages = pages.filter { $0.value.model != nil }
        pages[ObjectIdentifier(model)] = Page(model: model, chats: nil, picked: content.model)
        if model.newTab != nil, let painted {
            model.whenPainted(painted)
        }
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
    /// time, never of a hidden page (perf-tabs I6). Only of a parked spare in WebKit: a page the person
    /// sees can show what they typed, a caret, a hover or an open menu, which the next Cmd-T would draw;
    /// a Chromium spare gives its picture through ``AgentPageRedraw/rememberFrame(of:appearance:completion:)``
    /// (its PNG costs the main thread 80-140 ms, ``PageWebView/clearAreaSnapshot()``).
    public func capture(_ view: AgentPaneView, in host: NSView) {
        let redraw = view.redraw
        guard !redraw.givesNewTabFrame else { return }
        redraw.givesNewTabFrame = true
        view.model.whenPainted { [weak self, weak view, weak host, weak redraw] in
            let settle = DemandTimer(owner: "newTab.frame.settle")
            settle.schedule(after: .milliseconds(400)) { @MainActor in
                withExtendedLifetime(settle) {}
                defer { redraw?.givesNewTabFrame = false }
                // Parked is not untouched: a page that a person used (a typed draft) can be parked too.
                guard let self, let view, let host, let redraw, view.model.newTab != nil, view.isUntouchedNewTab, !view.pageDrawsOverCovers, view.isDescendant(of: host),
                      view.superview is PageOffscreenParking, view.window != nil, !view.isHiddenOrHasHiddenAncestor else { return }
                let size = host.bounds.size, appearance = host.effectiveAppearance.bestMatch(from: [.aqua, .darkAqua])
                let takenAt = self.generation, before = self.shows(view.model)
                guard size != .zero, before.0, let look = self.look(in: view, size: size, row: view.newTabRow(in: size)),
                      self.image(size: size, appearance: appearance, look: look) == nil else { return }
                // One page frame first: an answer handed to the page before this is drawn by then.
                await withCheckedContinuation { done in redraw.afterNextFrame { done.resume() } }
                guard view.window != nil, !view.isHiddenOrHasHiddenAncestor, view.isDescendant(of: host), host.bounds.size == size,
                      view.superview is PageOffscreenParking, view.isUntouchedNewTab, let snapshot = await redraw.snapshot(), view.snapshotKeepsClearAreas,
                      !view.pageDrawsOverCovers, takenAt == self.generation, self.shows(view.model) == before, // the engine read before the await
                      self.look(in: view, size: size, row: view.newTabRow(in: size)) == look else { return }
                self.store(snapshot, size: size, appearance: appearance, generation: takenAt, look: look, window: view.window)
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
            + (pick.started.map { "/started:" + $0 } ?? "") + (pick.folder.map { "/folder:" + $0 } ?? "") // the folder chip
            + (pick.forCloud ? "/cloud/" + (pick.effort ?? "") : "")
            + (pick.newChatMode.map { "/mode:\($0.bucket)/\($0.harness)/\($0.mode)\($0.forget ? "/forget" : "")" } ?? "")
        pages[ObjectIdentifier(model), default: Page(model: model)].picked = picked
        update(\.model, picked)
    }

    private func update<Value: Equatable>(_ field: WritableKeyPath<Content, Value>, _ value: Value) {
        guard content[keyPath: field] != value else { return }
        content[keyPath: field] = value
        generation &+= 1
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

extension AgentPaneView {
    /// The points of the omnibar row over this New Tab page's own area in a pane of `size` (the pane draws the row; a
    /// picture of the page lies under it), on `scale`'s pixels (nil: this page's window's).
    public func newTabRow(in size: CGSize, scale: CGFloat? = nil) -> CGFloat {
        max(0, size.height - topBar.contentFrame(in: NSRect(origin: .zero, size: size), scale: scale).height)
    }
}
