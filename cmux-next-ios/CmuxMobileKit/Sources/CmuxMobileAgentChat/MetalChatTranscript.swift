// DEBUG and Demo builds only: the Metal transcript prototype (CmuxMetalTranscript) behind `chat.metal`.
#if DEBUG && os(iOS)
import CmuxAgentQuestion
import CmuxMetalTranscript
import CmuxMetalTranscriptCore
import CmuxMobileModel
import Observation
import UIKit

/// The agent chat's transcript drawn by the shared Metal renderer, in place of the UIKit list, when
/// `CMUX_METAL_TRANSCRIPT=1` is in the launch environment or the `chat.metal` developer switch is on (read when a
/// chat opens). The chat screen, its header, the composer and the keyboard stay the native ones
/// (`ChatTranscriptController`): only the list's collection view is hidden and this view drawn where it was, from
/// the top chrome's bottom to the composer's top.
///
/// It reads the same rows the list builds (`ChatTranscriptBuilder`), maps them to items (`MetalChatRows`) and gives
/// the view only what changed: an answer that grew appends its new bytes, a row that changed is replaced, new rows
/// are appended. Anything else (older history paged in above, a row removed) sets the items again, keeping the
/// reader's offset when they were not at the bottom.
@MainActor
final class MetalChatTranscript {
    /// A test's own chat is drawn by Metal, whatever the switch says.
    @TaskLocal static var isOnInThisTest = false

    static var isEnabled: Bool {
        if isOnInThisTest { return true }
        if ProcessInfo.processInfo.environment["CMUX_METAL_TRANSCRIPT"] == "1" { return true }
        return DevSwitch.chatMetal.current() == "on"
    }

    let view: MetalTranscriptUIView
    private(set) var store: AgentChatStore
    let surface: AgentChatSurface
    private var builder: ChatTranscriptBuilder
    private var memo: [String: MetalChatRows.Entry] = [:]
    private var shown: [TranscriptItem] = []
    private var images = MetalChatImages()
    private var imageIDs: [String: String] = [:]
    private var generation = 0
    /// What each item's controls act on, from the last build (`MetalChatControls`).
    var targets: [String: MetalChatRows.Target] = [:]
    /// Each pending question's card state (its page and choices), by question id.
    var questions: [String: AgentQuestionCardState] = [:]
    /// The UIKit list's row context: the handlers its rows' taps run (diffs, files, retry, disclosures).
    let context: () -> ChatRowContext?
    /// The action row's More menu, anchored on the tapped glyph.
    var moreButton: UIButton?
    /// The reader moved, or the turns under them did (`MetalChatReader`): the chat screen works out Jump to bottom again.
    var onReader: (() -> Void)?
    /// An ask for the turns past an end is on its way.
    var asksAhead = false
    /// Jump to top put the reader at the first turn held: the ones before it wait for the reader's own scroll.
    var restsAtTop = false
    /// The turns whose missing steps were asked for while their loading rows are in view, and the part each lacked.
    var asked: [String: MissingSteps] = [:]

    /// Puts the Metal transcript over `list` (hidden) in `container`, in `area` (the space between the top chrome
    /// and the composer), when the switch is on.
    static func attachIfEnabled(store: AgentChatStore, surface: AgentChatSurface, container: UIView, list: UIView,
                                area: UILayoutGuide, context: @escaping () -> ChatRowContext?) -> MetalChatTranscript? {
        guard isEnabled, let view = MetalChatLook.makeView() else { return nil }
        let transcript = MetalChatTranscript(view: view, store: store, surface: surface, context: context)
        list.isHidden = true
        // The status bar's tap is this view's: with two takers on screen it goes to neither.
        (list as? UIScrollView)?.scrollsToTop = false
        view.surface.viewport.pinsFoot = true
        view.translatesAutoresizingMaskIntoConstraints = false
        container.insertSubview(view, aboveSubview: list)
        // A chat shorter than the screen sits on the composer, as the UIKit list's does: the view is as tall as its
        // content, up to the open area.
        let fit = view.heightAnchor.constraint(equalToConstant: 0)
        fit.priority = .defaultHigh
        transcript.fit = fit
        // Until the controller says where its content rests (`rest(bottom:)`), the open area's foot.
        let bottom = view.bottomAnchor.constraint(equalTo: area.bottomAnchor, constant: -ChatTranscriptController.contentGap)
        transcript.bottom = bottom
        transcript.container = container
        NSLayoutConstraint.activate([
            view.topAnchor.constraint(greaterThanOrEqualTo: area.topAnchor),
            bottom,
            view.leadingAnchor.constraint(equalTo: container.safeAreaLayoutGuide.leadingAnchor),
            view.trailingAnchor.constraint(equalTo: container.safeAreaLayoutGuide.trailingAnchor),
            fit,
        ])
        let drawn = view.surface.onFrame
        view.surface.onFrame = { [weak transcript] in
            drawn?()
            MainActor.assumeIsolated {
                transcript?.fitHeight()
                transcript?.readerMoved()
            }
        }
        // Its height follows the rows as they change, not a frame later.
        view.surface.onStale = view.surface.onFrame
        transcript.reload()
        transcript.observe()
        return transcript
    }

    private init(view: MetalTranscriptUIView, store: AgentChatStore, surface: AgentChatSurface,
                 context: @escaping () -> ChatRowContext?) {
        self.view = view
        self.store = store
        self.surface = surface
        self.context = context
        builder = Self.builder(store)
        view.onOpenLink = { url in UIApplication.shared.open(url) }
        view.onControl = { [weak self] itemID, action in self?.control(itemID, action) }
    }

    /// The rows of the chat's own UIKit list (`ChatTranscriptList`): no session line while earlier turns are still to come.
    private static func builder(_ store: AgentChatStore) -> ChatTranscriptBuilder {
        let builder = ChatTranscriptBuilder(diffs: store.diffs)
        builder.hidesLineWhileOlder = ChatListEngine.isSteady
        return builder
    }

    private var fit: NSLayoutConstraint?
    private var bottom: NSLayoutConstraint?
    private weak var container: UIView?
    private var restsOnStack = false
    private var restInset: CGFloat?
    private var tickScheduled = false
    private var trailingGap: CGFloat = 24

    /// Where the UIKit list's content rests: `inset` above the controller view's bottom (the composer stack's top
    /// plus the content gap, `ChatTranscriptController.bottomInset`).
    /// The view's foot is that less the list's room under its last row, which the Metal transcript does not draw.
    func rest(bottom stack: CGFloat) {
        restInset = stack
        let inset = stack + trailingGap
        guard let container, let bottom else { return }
        if !restsOnStack {
            restsOnStack = true
            bottom.isActive = false
            let pinned = view.bottomAnchor.constraint(equalTo: container.bottomAnchor, constant: -inset)
            pinned.isActive = true
            self.bottom = pinned
        } else if abs(bottom.constant + inset) > 0.5 {
            bottom.constant = -inset
        }
    }

    /// The view's height follows the content's (the open area caps it).
    private func fitHeight() {
        guard let fit else { return }
        let total = CGFloat(view.surface.document.totalHeight)
        if abs(fit.constant - total) > 0.5 { fit.constant = total }
    }

    /// The tab's session was replaced: the new store's rows, from the bottom.
    func show(store: AgentChatStore) {
        guard store !== self.store else { return }
        self.store = store
        builder = Self.builder(store)
        memo = [:]
        shown = []
        imageIDs = [:]
        targets = [:]
        questions = [:]
        images = MetalChatImages()
        restsAtTop = false
        asked = [:]
        generation += 1
        reload()
        observe()
    }

    private func observe() {
        let generation = generation
        withObservationTracking {
            _ = store.turns
            _ = store.pendingPermission?.request.id
            _ = store.pendingQuestion?.id
            _ = store.diffs.version
            _ = store.startLabels
            _ = surface.permissionBarHidden
            _ = surface.disclosures.revision
        } onChange: { [weak self] in
            Task { @MainActor [weak self] in
                guard let self, self.generation == generation else { return }
                self.observe()
                self.reload()
            }
        }
    }

    func reload() {
        let turns = store.turns
        let built = builder.build(turns: turns, pendingPermission: store.pendingPermission,
                                  askOpen: store.pendingPermission != nil || store.pendingQuestion != nil,
                                  permissionBarHidden: surface.permissionBarHidden,
                                  startLabels: store.startLabels,
                                  folds: { [disclosures = surface.disclosures] in disclosures.isOpen($0) })
        keepQuestions(built)
        let items = MetalChatRows.items(built, messages: MetalChatRows.messages(turns), memo: &memo, imageIDs: &imageIDs,
                                        targets: &targets, folds: { [disclosures = surface.disclosures] in disclosures.isOpen($0) },
                                        questions: questions)
        // The UIKit list's room under its last row (18 pt under the action row, else 24).
        let tail = CGFloat(ChatTranscriptBuilder.trailingGap(after: built.last?.rows.last))
        if tail != trailingGap {
            trailingGap = tail
            if let restInset { rest(bottom: restInset) }
        }
        apply(items)
        // After the turns: a reader at the end of a window of the chat stays there as the rest comes in under them.
        view.surface.viewport.goesOn = store.hasNewerHistory
        // The working line's time moves each second while it shows one.
        let ticking = built.contains { $0.rows.contains { if case .working(_, .some) = $0.kind { true } else { false } } }
        if ticking, !tickScheduled {
            tickScheduled = true
            Task { [weak self] in
                try? await Task.sleep(for: .seconds(1))
                guard let self else { return }
                self.tickScheduled = false
                self.reload()
            }
        }
        images.load(turns: turns, itemIDs: imageIDs, into: view, source: store.source)
    }

    private static func same(_ a: TranscriptItem, _ b: TranscriptItem) -> Bool {
        a.id == b.id && a.kind == b.kind && a.role == b.role && a.status == b.status && a.title == b.title
            && a.imageSize == b.imageSize && a.text == b.text
    }

    /// `longer` starts with `shorter`, checked on the head and the last 256 bytes only: a streamed answer only
    /// grows, and a full compare of a long answer every frame is what the Metal path is meant to avoid.
    private static func extends(_ longer: [UInt8], _ shorter: [UInt8]) -> Bool {
        let n = shorter.count
        let head = min(n, 256)
        let tail = max(0, n - 256)
        return longer[0..<head].elementsEqual(shorter[0..<head]) && longer[tail..<n].elementsEqual(shorter[tail..<n])
    }

    /// Gives the view the change from `shown` to `items`.
    private func apply(_ items: [TranscriptItem]) {
        defer { shown = items; fitHeight() }
        let old = shown
        guard !old.isEmpty, !items.isEmpty else {
            if !(old.isEmpty && items.isEmpty) { view.setItems(items) }
            return
        }
        // Every shown item must still be there, in place: else set them again, the reader staying on the item they
        // were reading (history paged in above, the working line gone at a turn's end), at the bottom only if they
        // were following it.
        guard items.count >= old.count, zip(old, items).allSatisfy({ $0.id == $1.id }) else {
            view.setItems(items, keepingReader: true, passing: { [targets] in targets[$0]?.movesUp == true })
            return
        }
        for index in old.indices where !Self.same(old[index], items[index]) {
            let before = old[index], after = items[index]
            let isNewest = index == old.count - 1
            if isNewest, before.kind == after.kind, (after.kind == .text || after.kind == .thought),
               before.title == after.title, before.status == after.status,
               after.text.count > before.text.count, Self.extends(after.text, before.text) {
                view.appendText(Array(after.text[before.text.count...]))
            } else {
                view.replaceItem(at: index, with: after)
            }
        }
        if items.count > old.count { view.append(Array(items[old.count...])) }
    }
}
#endif
