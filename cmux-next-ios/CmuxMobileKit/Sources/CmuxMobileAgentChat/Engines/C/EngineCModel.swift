#if os(iOS)
import CmuxMobileDesign
import CmuxMobileModel
import Observation
import OSLog
import SwiftUI
import UIKit

/// One transcript row of engine C. A row keeps its model, by id, for as long as the transcript
/// shows it, so a streamed token sets one model's `row` and only that row's view draws again: the
/// list (`EngineCModel.rows`) changes only when a row comes or goes.
@MainActor
@Observable
final class EngineCRow: Identifiable {
    let id: String
    /// The row as the transcript builder made it last (`ChatRow` is `Equatable`: an equal row is
    /// never set, so an unchanged row is never invalidated).
    var row: ChatRow
    /// Find in Chat's current match is in this row.
    var marked = false
    /// The row arrived live (not from history): it fades in when it first shows.
    var fadesIn = false

    init(row: ChatRow) {
        id = row.id
        self.row = row
    }
}

/// Where engine C's rows are, in the row stack's own coordinates (`EngineCSpace`): written by each
/// row as it lays out, read by the bench probe, Previous/Next Turn and the load-older anchor. Not
/// observed (a row's frame changing never invalidates a view).
@MainActor
final class EngineCFrames {
    private(set) var all: [String: CGRect] = [:]
    /// Row layouts and rows shown since the chat opened (the bench's `benchCounters`).
    private(set) var layouts = 0
    private(set) var appeared = 0

    func set(_ id: String, _ frame: CGRect) {
        if all[id] == nil { appeared += 1 }
        layouts += 1
        all[id] = frame
    }

    func remove(_ id: String) { all[id] = nil }
}

/// The row stack's coordinate space (rows report their frames in it).
enum EngineCSpace {
    static let name = "engineC.rows"
}

/// The scroll view's geometry engine C acts on, from `onScrollGeometryChange`.
struct EngineCGeometry: Equatable {
    var offsetY: CGFloat = 0
    var contentHeight: CGFloat = 0
    var containerHeight: CGFloat = 0
    var insetTop: CGFloat = 0
    var insetBottom: CGFloat = 0

    init() {}

    init(_ geometry: ScrollGeometry) {
        offsetY = geometry.contentOffset.y
        contentHeight = geometry.contentSize.height
        containerHeight = geometry.containerSize.height
        insetTop = geometry.contentInsets.top
        insetBottom = geometry.contentInsets.bottom
    }

    /// The scroll view SwiftUI made, as UIKit has it now (its adjusted insets hold the header's
    /// margin, the docked composer and the keyboard).
    @MainActor
    init(_ scroll: UIScrollView) {
        offsetY = scroll.contentOffset.y
        contentHeight = scroll.contentSize.height
        containerHeight = scroll.bounds.height
        insetTop = scroll.adjustedContentInset.top
        insetBottom = scroll.adjustedContentInset.bottom
    }

    var minOffsetY: CGFloat { -insetTop }
    var maxOffsetY: CGFloat { max(minOffsetY, contentHeight + insetBottom - containerHeight) }
    /// From the newest row, the rubber band clamped off (a pull past either end is not a scroll).
    var distanceFromBottom: CGFloat {
        JumpToBottomVisibility.distance(offsetY: offsetY, minOffsetY: minOffsetY, maxOffsetY: maxOffsetY)
    }
    /// Screens of history above the reader (`AgentChatStore.readAhead`).
    var screensAbove: Double {
        let visible = containerHeight - insetTop - insetBottom
        guard visible > 1 else { return .infinity }
        return Double(max(0, offsetY - minOffsetY) / visible)
    }
    /// The top of what the reader sees, in content coordinates.
    var visibleTop: CGFloat { offsetY + insetTop }
}

/// Engine C's state for one chat: the rows, built from the store by the shared builder
/// (`ChatTranscriptBuilder`, the same rows as every engine), each in its own observable model;
/// the scroll position; following the newest turn; paging older history in and spilling it.
///
/// One per chat surface (`model(store:surface:)`): a SwiftUI view's `@State` initial value is made
/// again on every parent update, so it looks the live one up instead of building rows again.
@MainActor
@Observable
final class EngineCModel {
    /// The rows in order. Set only when a row comes, goes or moves.
    private(set) var rows: [EngineCRow] = []
    /// Space under the last row (`ChatTranscriptBuilder.trailingGap`).
    private(set) var trailingGap: CGFloat = 24
    /// The scroll view's position: the newest row at first, then wherever the reader scrolled
    /// (SwiftUI writes the top row's id back as they scroll, `scrollTargetLayout`).
    var position = ScrollPosition(idType: String.self, edge: .bottom)
    /// A tapped disclosure holds its line (`TranscriptFoldHold`): while it opens or closes, the
    /// transcript keeps the content above in place instead of the bottom.
    private(set) var foldHolds = 0

    let store: AgentChatStore
    let surface: AgentChatSurface
    let rowContext: ChatRowContext
    let frames = EngineCFrames()
    @ObservationIgnored private var builder: ChatTranscriptBuilder
    @ObservationIgnored private var models: [String: EngineCRow] = [:]
    @ObservationIgnored private var ids: [String] = []
    /// Each turn's rows as last shown, by the builder's generation: an unchanged turn is reused whole.
    @ObservationIgnored private var shownTurns: [String: ShownTurn] = [:]
    private struct ShownTurn {
        var generation: Int
        var ids: [String]
    }
    @ObservationIgnored private var markedID: String?
    @ObservationIgnored private var loaded = false
    @ObservationIgnored private var appliedHeldRefresh = 0
    @ObservationIgnored private(set) var geometry = EngineCGeometry()
    @ObservationIgnored private(set) var phase: ScrollPhase = .idle
    @ObservationIgnored private var jumpVisibility = JumpToBottomVisibility()
    /// The scroll view SwiftUI made (the bench moves it and reads its drawn offset) and the row
    /// stack's anchor view (rows' window frames as drawn).
    @ObservationIgnored weak var scrollView: UIScrollView?
    @ObservationIgnored weak var stackView: UIView?
    /// Rows waiting to fade in (Reduce Motion: none).
    @ObservationIgnored private let reducesMotion: () -> Bool = { UIAccessibility.isReduceMotionEnabled }
    /// Row builds and their time (DEBUG measurements; stored in every build so the observation
    /// macro sees no conditional members).
    @ObservationIgnored private(set) var reloads = 0
    @ObservationIgnored private(set) var reloadTime: Duration = .zero
    /// The row the reader was on when older rows went in above it, and where it was: the next
    /// layouts say how far it moved (`FRAMELOG enginec prepend`, DEBUG). The bar is 0 pt.
    @ObservationIgnored private var anchor: (id: String, top: CGFloat, checks: Int)?
    /// The oldest row shown. A chat opens on its newest `openRows` rows, so SwiftUI lays out a
    /// screen or two to place the bottom instead of the whole page (LazyVStack laid out and
    /// measured every row above the bottom on open: 1.5 to 4.7 s to the first rows, blocks up to
    /// 560 ms); the rows above join `extendRows` at a time as the reader nears the top of those
    /// shown, and SwiftUI keeps the row being read in place as they go in (the scroll position
    /// tracks it, as for a page of older history). nil: every row.
    @ObservationIgnored private var windowTop: String?
    static let openRows = 30
    static let extendRows = 40
    /// SwiftUI's own scroll geometry: `ScrollPosition.scrollTo(y:)` takes its offsets.
    @ObservationIgnored private var swiftUIGeometry = EngineCGeometry()

    // MARK: One per surface

    private final class Weak { weak var model: EngineCModel? }
    private static var live: [ObjectIdentifier: Weak] = [:]

    /// The live model of this surface's chat, else a new one.
    static func model(store: AgentChatStore, surface: AgentChatSurface) -> EngineCModel {
        let key = ObjectIdentifier(surface)
        if let model = live[key]?.model, model.store === store { return model }
        live = live.filter { $0.value.model != nil }
        let model = EngineCModel(store: store, surface: surface)
        let box = Weak()
        box.model = model
        live[key] = box
        return model
    }

    private init(store: AgentChatStore, surface: AgentChatSurface) {
        self.store = store
        self.surface = surface
        rowContext = ChatRowContext(store: store, surface: surface)
        builder = ChatTranscriptBuilder(diffs: store.diffs, mode: .chat)
        rowContext.foldHold = TranscriptFoldHold(begin: { [weak self] in self?.beginFoldHold() },
                                                 end: { [weak self] in self?.endFoldHold() })
        MemoryPressure.shared.register(self) { [weak self] in self?.relieveMemoryPressure() }
        // A chat opens on its newest turn, so it opens with the window a reader resting there keeps
        // (`spillIfResting`): past `windowTrigger` turns the oldest go to disk before the first
        // build, and scrolling up reads them back a page at a time. The rows are built for the
        // window, not for the whole history.
        if !surface.holdsTranscript, store.turns.count > AgentChatStore.windowTrigger {
            store.spillOlder(keeping: AgentChatStore.windowKeep)
        }
        observe()
        reload()
        loaded = true
    }

    // MARK: Shown

    /// The transcript is on screen: this list keeps the store's window (`spillIfResting`).
    func appeared() {
        store.shown(by: self)
        ChatBench.attach(self)
        surface.scroller = self
    }

    func disappeared() {
        store.hidden(by: self)
        ChatBench.detach(self)
        if surface.scroller === self { surface.scroller = nil }
    }

    // MARK: Store changes

    /// Watches what the rows are built from, as the current engine does (`ChatTranscriptList.observe`).
    /// A change rebuilds the rows once, later in this turn of the main queue (the store applies
    /// streamed text once per frame, so this is at most once per frame).
    private func observe() {
        let store = store
        let surface = surface
        withObservationTracking {
            _ = store.turns
            _ = store.pendingPermission?.request.id
            _ = store.pendingQuestion?.id
            _ = surface.permissionBarHidden
            _ = store.diffs.version
            _ = surface.holdsTranscript
            _ = surface.heldRefresh
            _ = surface.find?.currentBlock
            _ = store.hasEarlierHistory
        } onChange: { [weak self] in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.observe()
                // Held (the page is a card on the tab grid): no rebuild per token; the release or a
                // held refresh rebuilds once with what arrived.
                if self.surface.holdsTranscript, self.surface.heldRefresh == self.appliedHeldRefresh {
                    self.surface.noteHeldChange()
                    return
                }
                self.appliedHeldRefresh = self.surface.heldRefresh
                self.reload()
            }
        }
    }

    func reload() {
        #if DEBUG
        let start = ContinuousClock.now
        defer {
            reloads += 1
            reloadTime += start.duration(to: .now)
        }
        #endif
        let built = builder.build(turns: store.turns, pendingPermission: store.pendingPermission,
                                  askOpen: store.pendingPermission != nil || store.pendingQuestion != nil,
                                  permissionBarHidden: surface.permissionBarHidden,
                                  earlierHistory: store.hasEarlierHistory)
        var next: [String] = []
        next.reserveCapacity(ids.count + 8)
        var seen = Set<String>(minimumCapacity: ids.count + 8)
        var turns: [String: ShownTurn] = [:]
        turns.reserveCapacity(built.count)
        for turn in built {
            if let shown = shownTurns[turn.turnID], shown.generation == turn.generation,
               !shown.ids.contains(where: seen.contains) {
                seen.formUnion(shown.ids)
                next += shown.ids
                turns[turn.turnID] = shown
                continue
            }
            var turnIDs: [String] = []
            turnIDs.reserveCapacity(turn.rows.count)
            for var row in turn.rows {
                // Ids are unique by construction; a repeat from a misbehaving source still must not
                // reach ForEach (two views with one identity).
                if !seen.insert(row.id).inserted {
                    var n = 2
                    while seen.contains("\(row.id)~\(n)") { n += 1 }
                    row.id = "\(row.id)~\(n)"
                    seen.insert(row.id)
                }
                if let model = models[row.id] {
                    if model.row != row { model.row = row }
                } else {
                    let model = EngineCRow(row: row)
                    if loaded, !reducesMotion(), !store.isReplayed(Self.storeID(row)) { model.fadesIn = true }
                    models[row.id] = model
                }
                turnIDs.append(row.id)
            }
            next += turnIDs
            turns[turn.turnID] = ShownTurn(generation: turn.generation, ids: turnIDs)
        }
        shownTurns = turns
        if next != ids {
            #if DEBUG
            notePrepend(from: ids, to: next)
            #endif
            ids = next
            if models.count > next.count { models = models.filter { seen.contains($0.key) } }
        }
        if !loaded, windowTop == nil, ids.count > Self.openRows { windowTop = ids[ids.count - Self.openRows] }
        applyWindow()
        let gap = CGFloat(ChatTranscriptBuilder.trailingGap(after: built.last?.rows.last))
        if trailingGap != gap { trailingGap = gap }
        // Find in Chat's current match moved: the rows losing and taking the mark draw again.
        let marked = surface.find?.currentBlock.map(ChatTranscriptList.rowID(findBlock:))
        if marked != markedID {
            if let old = markedID { models[old]?.marked = false }
            if let marked { models[marked]?.marked = true }
            markedID = marked
        }
    }

    /// `rows` is `ids` from `windowTop` on (all of them when the window's top row went).
    private func applyWindow() {
        var start = 0
        if let top = windowTop {
            if let index = ids.firstIndex(of: top) { start = index } else { windowTop = nil }
        }
        let shown = ids[start...]
        guard shown.count != rows.count || !zip(shown, rows).allSatisfy({ $0 == $1.id }) else { return }
        rows = shown.compactMap { models[$0] }
    }

    /// The reader nears the oldest row shown: `extendRows` more go in above it.
    private func extendWindowIfNear() {
        guard let top = windowTop, foldHolds == 0, !surface.following, geometry.screensAbove < 3,
              let index = ids.firstIndex(of: top) else { return }
        let start = index - Self.extendRows
        windowTop = start > 0 ? ids[start] : nil
        #if DEBUG
        EngineCLog.line("window extend from=\(index) to=\(max(0, start)) \(geometryLine)")
        #endif
        applyWindow()
    }

    /// Every row, for a jump that may land above the window (the top, a search hit).
    private func openWindow() {
        guard windowTop != nil else { return }
        windowTop = nil
        applyWindow()
    }

    /// The reader rests at the newest row: the window closes on the newest rows again (nothing
    /// the reader sees moves: the scroll view holds its bottom edge).
    private func closeWindowIfResting() {
        guard surface.following, foldHolds == 0, position.edge == .bottom, geometry.distanceFromBottom < 2,
              ids.count > Self.openRows * 2 else { return }
        let top = ids[ids.count - Self.openRows]
        guard windowTop != top else { return }
        windowTop = top
        applyWindow()
    }

    /// The id the store marks replayed for this row (`TurnRow.id`, or the turn's), as the current
    /// engine reads it.
    private static func storeID(_ row: ChatRow) -> String {
        if case .block = row.kind, let hash = row.id.firstIndex(of: "#") { return String(row.id[..<hash]) }
        if row.id.hasPrefix("u-") || row.id.hasPrefix("cx-") { return row.turnID }
        return row.id
    }

    // MARK: Scrolling

    var following: Bool { surface.following }

    private func setFollowing(_ value: Bool) {
        if surface.following != value { surface.following = value }
    }

    /// Every scroll step and every size change: following, the jump button, paging, the tab chrome.
    func geometryChanged(from old: EngineCGeometry, to new: EngineCGeometry, onUserScroll: ((CGFloat) -> Void)?) {
        swiftUIGeometry = new
        // The distances below come from the scroll view as UIKit holds it (its adjusted insets,
        // the numbers the bench reads): from SwiftUI's geometry the jump button stayed up at the
        // newest row (the fleet bench's open frames, 2026-12-04).
        let previous = geometry
        let new = scrollView.map(EngineCGeometry.init) ?? new
        geometry = new
        let moving = phase == .tracking || phase == .interacting || phase == .decelerating
        if phase == .tracking || phase == .interacting, let onUserScroll { onUserScroll(old.offsetY - new.offsetY) }
        keepReadersBottom(from: previous, to: new)
        updateJump()
        let away = new.distanceFromBottom > 80
        if foldHolds == 0 {
            if moving {
                setFollowing(!away)
            } else if phase == .idle, !away, surface.find?.currentMatch == nil {
                setFollowing(true)
            }
        }
        extendWindowIfNear()
        readAheadIfNear()
        if phase == .idle { pinIfFollowing() }
        #if DEBUG
        checkAnchor()
        #endif
    }

    func phaseChanged(_ new: ScrollPhase) {
        phase = new
        guard new == .idle else { return }
        #if DEBUG
        EngineCLog.line("idle following=\(surface.following) \(geometryLine)")
        #endif
        pinIfFollowing()
        spillIfResting()
        closeWindowIfResting()
    }

    /// A reader scrolled up keeps the bottom of what they see above the composer when the bottom
    /// inset moves (the keyboard, the composer): what rises covers the top instead, as in Telegram
    /// and the current engine. Following, `defaultScrollAnchor(.bottom, for: .sizeChanges)` keeps
    /// the newest line there.
    private func keepReadersBottom(from old: EngineCGeometry, to new: EngineCGeometry) {
        let delta = new.insetBottom - old.insetBottom
        guard loaded, !surface.following, foldHolds == 0, phase == .idle, abs(delta) > 0.5,
              abs(new.contentHeight - old.contentHeight) < 0.5, old.containerHeight > 0 else { return }
        let target = min(max(new.offsetY + delta, new.minOffsetY), new.maxOffsetY)
        guard abs(target - new.offsetY) > 0.5 else { return }
        position.scrollTo(y: scrollY(target))
        #if DEBUG
        EngineCLog.line("keep-bottom delta=\(String(format: "%.1f", delta)) to=\(String(format: "%.1f", target))")
        #endif
    }

    /// A content offset as UIKit has it (`geometry`), as `ScrollPosition.scrollTo(y:)` takes it.
    private func scrollY(_ uikitY: CGFloat) -> CGFloat {
        uikitY + swiftUIGeometry.offsetY - geometry.offsetY
    }

    /// Following and at the newest row: the scroll view holds its bottom edge from now on (new
    /// rows and a growing answer keep the newest line on the composer), instead of the row
    /// SwiftUI tracked while the reader scrolled.
    private func pinIfFollowing() {
        guard surface.following, foldHolds == 0, position.edge != .bottom, geometry.distanceFromBottom < 2 else { return }
        var still = Transaction()
        still.disablesAnimations = true
        withTransaction(still) { position.scrollTo(edge: .bottom) }
    }

    /// Shows the jump button only for a real scroll away from the newest row: never for an empty
    /// chat or the rubber band.
    private func updateJump() {
        let shown: Bool
        if !store.hasTurns {
            jumpVisibility = JumpToBottomVisibility()
            shown = false
        } else {
            shown = jumpVisibility.update(offsetY: geometry.offsetY, minOffsetY: geometry.minOffsetY, maxOffsetY: geometry.maxOffsetY)
        }
        guard surface.showJump != shown else { return }
        #if DEBUG
        EngineCLog.line("jump shown=\(shown) \(geometryLine)")
        #endif
        withAnimation(.cmuxMobileSnap.unlessReduceMotion) { surface.showJump = shown }
    }

    /// Older history is read well before the top shows: within `AgentChatStore.readAheadScreens`
    /// screens of the oldest row, on every scroll step and size change.
    private func readAheadIfNear() {
        guard loaded, windowTop == nil, !surface.holdsTranscript, store.hasEarlierHistory, !store.isLoadingEarlier else { return }
        let screens = geometry.screensAbove
        guard screens.isFinite else { return }
        store.readAhead(screensAbove: screens)
    }

    /// The reader rests at the newest turn: turns past the window go to disk, and scrolling up
    /// brings them back.
    private func spillIfResting() {
        guard surface.following, !surface.holdsTranscript, foldHolds == 0,
              store.turns.count > AgentChatStore.windowTrigger else { return }
        store.spillOlder(keeping: AgentChatStore.windowKeep)
    }

    /// A memory warning: every turn above the one the reader is on goes to disk.
    private func relieveMemoryPressure() {
        let reading = surface.following ? nil : topVisibleRow().flatMap { models[$0.id]?.row.turnID }
        store.spillOlder(keeping: AgentChatStore.pressureKeep, protecting: reading)
    }

    /// The first row whose bottom is below the top of what the reader sees.
    func topVisibleRow() -> (id: String, frame: CGRect)? {
        let top = geometry.visibleTop
        return frames.all.filter { $0.value.maxY > top }.min { $0.value.minY < $1.value.minY }.map { ($0.key, $0.value) }
    }

    private func scroll(to edge: Edge, animated: Bool) {
        guard animated, !reducesMotion() else {
            position.scrollTo(edge: edge)
            return
        }
        // A long jump animated across rows SwiftUI has not laid out yet: cut to one screen short of
        // the end with no animation, then animate the last screen (as the current engine does).
        let screen = max(1, geometry.containerHeight)
        let target = edge == .bottom ? geometry.maxOffsetY : geometry.minOffsetY
        let distance = target - geometry.offsetY
        if abs(distance) > screen * 1.5 {
            var cut = Transaction()
            cut.disablesAnimations = true
            withTransaction(cut) { position.scrollTo(y: scrollY(target - (distance > 0 ? screen : -screen))) }
            Task { @MainActor [weak self] in
                withAnimation(.spring(duration: 0.4, bounce: 0)) { self?.position.scrollTo(edge: edge) }
            }
        } else {
            withAnimation(.spring(duration: 0.4, bounce: 0)) { position.scrollTo(edge: edge) }
        }
    }

    // MARK: Disclosures

    private func beginFoldHold() {
        // The tapped line stays where it is drawn: the scroll view holds this offset (a growing
        // body pushes the rows below down, never the content above up) until the change settles.
        if foldHolds == 0 {
            var still = Transaction()
            still.disablesAnimations = true
            withTransaction(still) { position.scrollTo(y: swiftUIGeometry.offsetY) }
        }
        foldHolds += 1
    }

    private func endFoldHold() {
        foldHolds = max(0, foldHolds - 1)
        // A disclosure's change is not the reader's scroll: following is settled when it ends.
        if foldHolds == 0 { setFollowing(geometry.distanceFromBottom <= 80) }
    }

    // MARK: Load-older anchor (DEBUG measure)

    #if DEBUG
    /// SwiftUI's scroll geometry beside the UIKit scroll view's own numbers (what the bench reads).
    var geometryLine: String {
        let g = swiftUIGeometry
        var line = String(format: "swiftui off=%.1f content=%.1f container=%.1f inset=%.1f/%.1f dist=%.1f",
                          g.offsetY, g.contentHeight, g.containerHeight, g.insetTop, g.insetBottom, g.distanceFromBottom)
        if let scroll = scrollView {
            let inset = scroll.adjustedContentInset
            let bottom = scroll.contentSize.height + inset.bottom - scroll.bounds.height
            line += String(format: " uikit off=%.1f content=%.1f bounds=%.1f inset=%.1f/%.1f dist=%.1f",
                           scroll.contentOffset.y, scroll.contentSize.height, scroll.bounds.height,
                           inset.top, inset.bottom, bottom - scroll.contentOffset.y)
        }
        return line
    }

    private func notePrepend(from old: [String], to new: [String]) {
        guard loaded, let first = old.first, let index = new.firstIndex(of: first), index > 0,
              let reading = topVisibleRow() else { return }
        anchor = (reading.id, reading.frame.minY - geometry.visibleTop, 0)
        EngineCLog.line("prepend rows=\(index) reader=\(reading.id) at=\(Int(reading.frame.minY - geometry.visibleTop))")
    }

    private func checkAnchor() {
        guard var held = anchor, let frame = frames.all[held.id] else { return }
        let drift = frame.minY - geometry.visibleTop - held.top
        held.checks += 1
        EngineCLog.line("prepend-drift reader=\(held.id) check=\(held.checks) drift=\(String(format: "%.1f", drift))")
        anchor = held.checks >= 6 ? nil : held
    }
    #endif
}

// MARK: - ChatTranscriptScrolling

extension EngineCModel: ChatTranscriptScrolling {
    func scrollTranscript(toTop: Bool, animated: Bool) {
        setFollowing(!toTop)
        guard toTop, windowTop != nil else {
            scroll(to: toTop ? .top : .bottom, animated: animated)
            return
        }
        // The oldest rows go in first; the jump runs once SwiftUI has them.
        openWindow()
        Task { @MainActor [weak self] in self?.scroll(to: .top, animated: animated) }
    }

    func scrollTranscript(toContentY y: CGFloat, animated: Bool) {
        setFollowing(false)
        let target = scrollY(max(geometry.minOffsetY, min(geometry.maxOffsetY, y - geometry.insetTop - ChatTranscriptController.findBarClearance)))
        if animated, !reducesMotion() {
            withAnimation(.spring(duration: 0.4, bounce: 0)) { position.scrollTo(y: target) }
        } else {
            position.scrollTo(y: target)
        }
    }

    func revealFindBlock(_ findBlock: String, position share: Double, animated: Bool) {
        setFollowing(false)
        let id = ChatTranscriptList.rowID(findBlock: findBlock)
        if windowTop != nil, !rows.contains(where: { $0.id == id }) { openWindow() }
        if let frame = frames.all[id] {
            scrollTranscript(toContentY: frame.minY + max(0, frame.height * CGFloat(share) - 24), animated: animated)
            return
        }
        // Not laid out yet (far from the reader): SwiftUI places it, its top under the header.
        if animated, !reducesMotion() {
            withAnimation(.spring(duration: 0.4, bounce: 0)) { position.scrollTo(id: id, anchor: .top) }
        } else {
            position.scrollTo(id: id, anchor: .top)
        }
    }

    func readingTurn(among turnIDs: [String]) -> (index: Int, aboveTop: Bool)? {
        let visibleTop = geometry.visibleTop + ChatTranscriptController.findBarClearance
        var found: (Int, Bool)?
        for (index, id) in turnIDs.enumerated() {
            guard let top = frames.all["u-\(id)"]?.minY else { continue }
            if top <= visibleTop + 1 { found = (index, top < visibleTop - 1) } else { break }
        }
        return found
    }
}

// MARK: - Bench

extension EngineCModel: ChatBenchProbe {
    var benchScrollView: UIScrollView? { scrollView }

    /// Engine C's own account per phase: rows SwiftUI laid out (each row's first frame and every
    /// change after), rows that appeared, row builds from the store and their time.
    var benchCounters: [String: Double] {
        ["rowsLaidOut": Double(frames.layouts), "rowsAppeared": Double(frames.appeared), "rowBuilds": Double(reloads),
         "rowBuildMs": Double(reloadTime.components.seconds) * 1000 + Double(reloadTime.components.attoseconds) / 1e15]
    }


    func benchVisibleRows(in window: UIWindow) -> [ChatBenchRow] {
        guard let stack = stackView, stack.window === window else { return [] }
        // The stack's drawn origin this frame (presentation layers, so an animated scroll is where
        // it is drawn), and each row's place in the stack from its last layout.
        let origin = ChatBenchRows.drawnFrame(stack, in: window).origin
        let visible = scrollView.map { ChatBenchRows.drawnFrame($0, in: window) } ?? window.bounds
        return frames.all.compactMap { id, rect in
            let drawn = rect.offsetBy(dx: origin.x, dy: origin.y)
            return drawn.intersects(visible) ? ChatBenchRow(id: id, frame: drawn) : nil
        }
        .sorted { $0.frame.minY < $1.frame.minY }
    }
}

/// Engine C's measurement lines, beside the stress rig's (`FRAMELOG`).
enum EngineCLog {
    private static let log = Logger(subsystem: "dev.cmux.mobile", category: "frames")

    static func line(_ text: String) {
        #if DEBUG
        log.notice("FRAMELOG enginec \(text, privacy: .public)")
        #endif
    }
}
#endif
