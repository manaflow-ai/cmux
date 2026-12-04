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
    private var frames: [(image: NSImage, size: CGSize, appearance: NSAppearance.Name?, generation: UInt64, look: Look)] = []
    /// Frames kept: the sizes of a split workspace's panes and of the whole area. The bound of the store: at most this many
    /// pictures, each at most its pane's pixels (a 1200x800 pane at 2x: 2400x1600x4 bytes, 15.4 MB; four: 61 MB at most).
    static let sizes = 4

    /// What a picture was drawn with besides its size, appearance and content: the screen's backing scale (a picture at
    /// another scale shows soft, then the page sharp: a visible change at the swap) and the page's theme (the digest the
    /// page got, ``AgentPageEvent/theme(_:surface:)``: a theme, tint or opacity change keeps aqua or darkAqua but draws
    /// other colours). A cold page finds a picture only with its own look; with none it takes the paint hold.
    public struct Look: Equatable, Sendable {
        public var scale: CGFloat
        public var theme: String?
        public init(scale: CGFloat, theme: String?) { (self.scale, self.theme) = (scale, theme) }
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

    /// `page`, a picture of a New Tab page's own area (under its omnibar row, which the pane draws itself), as the frame of
    /// its whole pane of `size`: the page at the bottom, the row's band clear above it, so the frame drawn from the pane's
    /// top-left corner puts each pixel where the page draws it. Nil when the picture is not of that pane's page (another
    /// width, or taller). Before 2026-12-04 a picture had to be the pane's size, and no New Tab page with its row ever
    /// gave one: Cmd-T with no spare showed nothing until the page painted.
    static func paneFrame(_ page: NSImage, size: CGSize) -> NSImage? {
        guard page.size.width == size.width, page.size.height <= size.height, page.size.height > 0 else { return nil }
        guard page.size != size else { return page }
        guard let pixels = page.cgImage(forProposedRect: nil, context: nil, hints: nil) else { return nil }
        let scale = CGFloat(pixels.width) / size.width, height = Int((size.height * scale).rounded())
        guard let context = CGContext(data: nil, width: pixels.width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                                      space: pixels.colorSpace ?? CGColorSpaceCreateDeviceRGB(),
                                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        context.draw(pixels, in: CGRect(x: 0, y: 0, width: pixels.width, height: pixels.height)) // the bottom: the page lies under the row
        return context.makeImage().map { NSImage(cgImage: $0, size: size) }
    }
}

extension AgentPaneView {
    /// The digest of the theme the page draws with now (``AgentPageEvent/theme(_:surface:)``'s `key`, as its drawn copies
    /// use it): the same before the page has loaded, so a cold page finds the picture of its own theme.
    var newTabTheme: String? { performWithTheme { AgentPageEvent.theme(themeTokens, surface: surfaceKind)?.value["key"]?.stringValue } }
    /// The look a New Tab picture of this page has on a screen of `scale` (its window's when nil).
    public func newTabLook(scale: CGFloat?) -> AgentPaneNewTabFrame.Look {
        AgentPaneNewTabFrame.Look(scale: scale ?? window?.backingScaleFactor ?? 2, theme: newTabTheme)
    }

    /// Keeps `image` as the frame at `size` and `appearance`, the newest one.
    func store(_ image: NSImage, size: CGSize, appearance: NSAppearance.Name?, generation: UInt64, theme: String? = nil) {
        frames.removeAll { $0.size == size && $0.appearance == appearance }
        let pixels = image.representations.first.map { CGFloat($0.pixelsWide) } ?? 0
        frames.append((image, size, appearance, generation, Look(scale: size.width > 0 && pixels > 0 ? (pixels / size.width).rounded() : 0, theme: theme)))
        if frames.count > Self.sizes { frames.removeFirst(frames.count - Self.sizes) }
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
        guard !redraw.givesNewTabFrame else { return }
        redraw.givesNewTabFrame = true
        view.model.whenPainted { [weak self, weak view, weak host, weak redraw] in
            let settle = DemandTimer(owner: "newTab.frame.settle")
            settle.schedule(after: .milliseconds(400)) { @MainActor in
                withExtendedLifetime(settle) {}
                defer { redraw?.givesNewTabFrame = false }
                guard let self, let view, let host, let redraw, view.model.newTab != nil, view.isDescendant(of: host),
                      view.window != nil, !view.isHiddenOrHasHiddenAncestor else { return }
                let size = host.bounds.size, appearance = host.effectiveAppearance.bestMatch(from: [.aqua, .darkAqua])
                let takenAt = self.generation, before = self.shows(view.model)
                guard size != .zero, before.0, self.image(size: size, appearance: appearance, look: view.newTabLook(scale: host.window?.backingScaleFactor)) == nil else { return }
                // One page frame first: an answer handed to the page before this is drawn by then.
                await withCheckedContinuation { done in redraw.afterNextFrame { done.resume() } }
                guard view.window != nil, !view.isHiddenOrHasHiddenAncestor, view.isDescendant(of: host), host.bounds.size == size,
                      let picture = await view.pageDrawsOverCovers ? redraw.clearAreaSnapshot() : redraw.snapshot(), view.snapshotKeepsClearAreas || view.pageDrawsOverCovers,
                      let snapshot = Self.paneFrame(picture, size: size), takenAt == self.generation, self.shows(view.model) == before else { return }
                self.store(snapshot, size: size, appearance: appearance, generation: takenAt, theme: view.newTabTheme)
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
