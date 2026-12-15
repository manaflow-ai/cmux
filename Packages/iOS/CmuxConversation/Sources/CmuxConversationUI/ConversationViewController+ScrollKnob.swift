#if canImport(UIKit)
import CmuxConversationCore
import CmuxConversationGeometry
import UIKit

/// What the transcript keeps for its own scroll indicator (`ConversationScrollKnob`): the bar,
/// and the model of how much of the conversation reached so far lies above and below the screen.
@MainActor
final class ConversationScrollKnobState {
    let knob = ConversationScrollKnob()
    private(set) var model = ConversationScrollKnobModel()
    /// The place a finger dragged the indicator to, while the rows held do not reach it.
    var seeking: CGFloat?

    #if DEBUG
    /// `CMUX_CONVERSATION_KNOB_PROBE=1`: every way of placing the indicator runs beside the one
    /// drawn, over the same layouts, and each change of the window is measured
    /// (`ConversationViewController+Bench`, `cmux-next-ios/verify/chief-bench.md`).
    static let probes = ProcessInfo.processInfo.environment["CMUX_CONVERSATION_KNOB_PROBE"] == "1"
    private(set) var shadows: [ConversationScrollKnobModel] = ConversationScrollKnobState.probes
        ? ConversationScrollKnobModel.Kind.allCases.filter { $0 != .anchored }.map { ConversationScrollKnobModel(kind: $0) } : []
    var events: [ConversationScrollKnobEvent] = []
    /// What each layout since the bench last asked changed (`ConversationScrollKnobModel.change`).
    var changes: [String] = []
    /// The kind drawn (the bench draws another to record it).
    var drawn: ConversationScrollKnobModel.Kind = .anchored
    var models: [ConversationScrollKnobModel] { [model] + shadows }
    var drawnModel: ConversationScrollKnobModel { shadows.first { $0.kind == drawn } ?? model }
    #else
    var drawnModel: ConversationScrollKnobModel { model }
    #endif

    func sync(_ window: ConversationScrollKnobWindow) {
        model.sync(window)
        #if DEBUG
        for index in shadows.indices { shadows[index].sync(window) }
        #endif
    }

    func know(newest: Int) {
        model.know(newest: newest)
        #if DEBUG
        for index in shadows.indices { shadows[index].know(newest: newest) }
        #endif
    }
}

extension ConversationViewController {
    func attachScrollKnob() {
        let knob = scrollKnob.knob
        knob.geometry = { [weak self] in self?.scrollKnobGeometry() }
        knob.seek = { [weak self] in self?.seekScrollKnob(to: $0) }
        knob.grabbed = { [weak self] in
            guard let self else { return }
            // As a finger on the transcript does: a flight lands, the photo drawer goes.
            landAllFlights()
            // A scroll to the top stops where it is: the finger says where to go now.
            endScrollToTop(stoppingAt: collectionView.contentOffset.y, landing: false)
        }
        knob.released = { [weak self] in
            guard let self else { return }
            scrollKnob.seeking = nil
            isPinnedToBottom = store.isAtNewest && isNearBottom(tolerance: 44)
            trimHistoryIfResting()
            boundWindowSoon()
        }
        knob.attach(to: collectionView)
        collectionView.ownIndicator = knob
        NotificationCenter.default.addObserver(self, selector: #selector(scrollKnobModeChanged),
                                               name: UIAccessibility.voiceOverStatusDidChangeNotification, object: nil)
    }

    @objc func scrollKnobModeChanged() {
        scrollKnob.knob.refreshMode()
    }

    /// The rows as the indicator's model reads them: each acknowledged message's number and
    /// where its row ends. Rows between two messages (a date, a notice, a send not yet
    /// acknowledged) are part of the message under them.
    func scrollKnobWindow() -> ConversationScrollKnobWindow {
        var window = ConversationScrollKnobWindow()
        window.contentHeight = layout.collectionViewContentSize.height
        window.seqs.reserveCapacity(rows.count)
        window.ends.reserveCapacity(rows.count)
        var last = Int.min
        for (index, row) in rows.enumerated() {
            switch row {
            case .loadingOlder where index == 0:
                window.start = layout.frame(at: 0)?.maxY ?? 0
            case let .message(model):
                guard let seq = model.message.seq, seq > last, let frame = layout.frame(at: index) else { continue }
                window.seqs.append(seq)
                window.ends.append(frame.maxY)
                last = seq
            default:
                continue
            }
        }
        // The rows on screen can be a step behind the store (a page is measured before it
        // shows): an end is the conversation's only when the rows reach the store's.
        let first = store.messages.first { $0.seq != nil }?.seq
        window.holdsStart = store.older == .exhausted && store.hasLoadedNewest && first != nil && first == window.seqs.first
        let newest = store.messages.last { $0.seq != nil }?.seq
        window.holdsNewest = store.isAtNewest && newest == window.seqs.last
        return window
    }

    /// The transcript laid its rows out.
    func scrollKnobLaidOut() {
        let window = scrollKnobWindow()
        #if DEBUG
        if ConversationScrollKnobState.probes {
            let name = ConversationScrollKnobModel.change(from: scrollKnob.model.window, to: window, known: scrollKnob.model.known)
            if !name.isEmpty, scrollKnob.changes.count < 4096 { scrollKnob.changes.append(name) }
        }
        #endif
        scrollKnob.sync(window)
    }

    /// The reader's place in the conversation reached so far, for the indicator.
    func scrollKnobGeometry() -> ConversationScrollKnobGeometry? {
        scrollKnobGeometry(of: scrollKnob.drawnModel)
    }

    func scrollKnobGeometry(of model: ConversationScrollKnobModel) -> ConversationScrollKnobGeometry? {
        guard hasPositionedInitially, let track = scrollKnob.knob.track() else { return nil }
        let inset = collectionView.adjustedContentInset
        let top = collectionView.contentOffset.y + inset.top
        let bottom = collectionView.contentOffset.y + collectionView.bounds.height - inset.bottom
        return model.geometry(top: top, bottom: bottom, track: track.length, margin: inset.top + inset.bottom)
    }

    /// A scroll callback: the indicator shows while a finger scrolls, or the scroll coasts.
    func scrollKnobScrolled() {
        // Messages that arrived below a window far up in history are part of the conversation.
        if !store.isAtNewest, let newest = store.newestLoaded.last?.seq, newest > (scrollKnob.model.known?.upperBound ?? .max) {
            #if DEBUG
            let before = benchKnobReadings()
            #endif
            scrollKnob.know(newest: newest)
            #if DEBUG
            benchKnobEvent("live-below", from: before)
            #endif
        }
        scrollKnob.knob.scrolled(byFinger: collectionView.isTracking || collectionView.isDragging || collectionView.isDecelerating || isScrollingToTop)
    }

    // MARK: A finger on the indicator

    /// Scrolls to `place` of the conversation reached so far. In the rows held, at once; past them, to their
    /// edge, where the scroll asks for the page beyond (`maybeLoadOlder`, `maybeLoadNewer`), and
    /// again when it lands (`scrollKnobApplied`).
    func seekScrollKnob(to place: CGFloat) {
        guard let geometry = scrollKnobGeometry() else { return }
        let target = scrollKnob.drawnModel.contentY(before: geometry.before(at: place))
        if target.side > 0, place > 0.995, !store.isAtNewest {
            // The end of the conversation: the newest messages at once, as the button does.
            scrollKnob.seeking = nil
            jumpToNewest()
            return
        }
        scrollKnob.seeking = target.side == 0 ? nil : place
        let lowest = -collectionView.adjustedContentInset.top
        let y = min(max(target.y + lowest, lowest), bottomOffset.y)
        isPinnedToBottom = store.isAtNewest && y >= bottomOffset.y - 0.5
        guard abs(y - collectionView.contentOffset.y) > 0.25 else {
            // Already at the edge: the page beyond is asked for again.
            if target.side < 0 { maybeLoadOlder() } else if target.side > 0 { maybeLoadNewer() }
            return
        }
        // A plain offset: no scroll animation, and no end callbacks of one.
        UIView.performWithoutAnimation { collectionView.contentOffset.y = y }
    }

    /// Rows were applied: a place a finger still holds, and that waited for its page, is asked
    /// for again.
    func scrollKnobApplied() {
        guard let place = scrollKnob.seeking else { return }
        guard scrollKnob.knob.isDragged else {
            scrollKnob.seeking = nil
            return
        }
        Task { @MainActor [weak self] in
            guard let self, scrollKnob.knob.isDragged, scrollKnob.seeking == place else { return }
            seekScrollKnob(to: place)
        }
    }
}

#if DEBUG
/// Where one way of placing the indicator puts the bar, for the bench.
public struct ConversationScrollKnobReading: Sendable {
    /// `anchored` (the one shipped), `held` (the system's), `mean`, `heights`, `extent`.
    public var kind: String
    /// The bar's top from the top of its track, and its length.
    public var top: CGFloat
    public var length: CGFloat
    /// How far the bar's top moves per point scrolled, here.
    public var perPoint: CGFloat
    /// The content is pulled past an end.
    public var over: Bool
}

/// One change of the window or of the conversation reached, and how far it moved each
/// way's bar.
public struct ConversationScrollKnobEvent: Sendable {
    /// `trim-older`, `trim-newer`, `page-older-known`, `page-newer-known` (the window moved:
    /// nothing may change), `page-older-new`, `live`, `live-below`, `in-place`, `jump` (the
    /// conversation reached or the reader's place changed), joined by `+` when two happen at once.
    public var name: String
    /// By kind: how far the bar's top and its length changed.
    public var moved: [String: CGFloat]
    public var grew: [String: CGFloat]
}

extension ConversationViewController {
    /// Every way of placing the indicator, as it stands now (one, without the probe).
    public func benchKnobReadings() -> [ConversationScrollKnobReading] {
        scrollKnob.models.compactMap { model in
            guard let geometry = scrollKnobGeometry(of: model) else { return nil }
            let bar = geometry.bar
            return ConversationScrollKnobReading(kind: model.kind.rawValue, top: bar.top, length: bar.length,
                                                 perPoint: geometry.range > 0 ? geometry.travel / geometry.range : 0, over: geometry.over != 0)
        }
    }

    /// The window as the model last saw it, before a change.
    func benchKnobBegin() -> (window: ConversationScrollKnobWindow, known: ClosedRange<Int>?, readings: [ConversationScrollKnobReading])? {
        guard ConversationScrollKnobState.probes else { return nil }
        return (scrollKnob.model.window, scrollKnob.model.known, benchKnobReadings())
    }

    func benchKnobEnd(_ before: (window: ConversationScrollKnobWindow, known: ClosedRange<Int>?, readings: [ConversationScrollKnobReading])) {
        let name = ConversationScrollKnobModel.change(from: before.window, to: scrollKnob.model.window, known: before.known)
        guard !name.isEmpty else { return }
        benchKnobEvent(name, from: before.readings)
    }

    func benchKnobEvent(_ name: String, from before: [ConversationScrollKnobReading]) {
        guard ConversationScrollKnobState.probes else { return }
        var event = ConversationScrollKnobEvent(name: name, moved: [:], grew: [:])
        let after = benchKnobReadings()
        for reading in after {
            guard let was = before.first(where: { $0.kind == reading.kind }) else { continue }
            event.moved[reading.kind] = abs(reading.top - was.top)
            event.grew[reading.kind] = abs(reading.length - was.length)
        }
        guard !event.moved.isEmpty else { return }
        scrollKnob.events.append(event)
        if scrollKnob.events.count > 4096 { scrollKnob.events.removeFirst(2048) }
    }

    /// The changes measured since the last call, and what every layout since then changed
    /// (a row that grew outside a transcript update is in the second only).
    public func benchKnobTakeEvents() -> (events: [ConversationScrollKnobEvent], changes: [String]) {
        defer {
            scrollKnob.events = []
            scrollKnob.changes = []
        }
        return (scrollKnob.events, scrollKnob.changes)
    }

    /// The bar the app draws and the one UIKit draws, on screen (the window's coordinates), with
    /// how opaque each is: one of them is in use.
    public func benchKnobBars() -> (own: CGRect?, ownAlpha: CGFloat, system: CGRect?, systemAlpha: CGFloat) {
        var own: CGRect?, system: CGRect?
        var ownAlpha: CGFloat = 0, systemAlpha: CGFloat = 0
        func read(_ view: UIView) {
            guard !view.isHidden else { return }
            if view is ConversationScrollIndicatorBar {
                own = view.convert(view.bounds, to: nil)
                ownAlpha = CGFloat((view.layer.presentation() ?? view.layer).opacity)
            } else if NSStringFromClass(type(of: view)).contains("ScrollIndicator"), view.bounds.height > view.bounds.width {
                system = view.convert(view.bounds, to: nil)
                systemAlpha = CGFloat((view.layer.presentation() ?? view.layer).opacity)
            }
        }
        // UIKit's is a subview, or one level down in a container of its own.
        for view in collectionView.subviews {
            read(view)
            if !(view is UICollectionViewCell), NSStringFromClass(type(of: view)).hasPrefix("_") { view.subviews.forEach(read) }
        }
        return (own, ownAlpha, system, systemAlpha)
    }

    /// The track the indicator runs in, on screen: its top and its length.
    public func benchKnobTrack() -> (top: CGFloat, length: CGFloat)? {
        guard let track = scrollKnob.knob.track() else { return nil }
        return (collectionView.convert(CGPoint(x: 0, y: collectionView.bounds.minY + track.start), to: nil).y, track.length)
    }

    /// Whose indicator shows (`app`, `system`), and which way of placing it is drawn: the bench
    /// records each.
    /// `stay`: the app's bar is put on screen and left there until the list next rests.
    public func benchKnobUse(mode: String?, kind: String?, stay: Bool = false) {
        if let mode { scrollKnob.knob.modeOverride = mode != "system" }
        if let kind, let kind = ConversationScrollKnobModel.Kind(rawValue: kind) { scrollKnob.drawn = kind }
        if stay { scrollKnob.knob.benchStay() }
        collectionView.setNeedsLayout()
    }

    /// The indicator dragged to `place` of the conversation, as a finger on it does. Returns
    /// whether the rows held do not reach the place yet (the page beyond was asked for).
    public func benchKnobSeek(_ place: CGFloat) -> Bool {
        seekScrollKnob(to: place)
        defer { scrollKnob.seeking = nil }
        return scrollKnob.seeking != nil
    }

    /// Shows the indicator for a moment, as `flashScrollIndicators` does.
    public func benchKnobFlash() {
        collectionView.flashScrollIndicators()
    }

    /// One frame of the bench's trace: each way's bar, what lies above and below the screen in
    /// the model drawn, and the block under the screen's top edge (its message, weight, height).
    public func benchKnobTrace() -> String {
        func f(_ value: CGFloat) -> String { String(format: "%.3f", Double(value)) }
        var parts = benchKnobReadings().map { "\"\($0.kind)\":[\(f($0.top)),\(f($0.length))]" }
        let model = scrollKnob.model
        if let geometry = scrollKnobGeometry(of: model) {
            parts.append("\"measure\":[\(f(geometry.before)),\(f(geometry.after)),\(f(geometry.all))]")
        }
        let top = collectionView.contentOffset.y + collectionView.adjustedContentInset.top
        if let block = model.block(at: top) {
            parts.append("\"block\":[\(block.seq),\(f(block.weight)),\(f(block.height))]")
        }
        // The bar on screen, the app's and UIKit's: its top, its length and how opaque it is.
        let bars = benchKnobBars()
        if let own = bars.own { parts.append("\"own\":[\(f(own.minY)),\(f(own.height)),\(f(bars.ownAlpha)),\(f(own.width))]") }
        if let system = bars.system { parts.append("\"system\":[\(f(system.minY)),\(f(system.height)),\(f(bars.systemAlpha)),\(f(system.width))]") }
        return "{" + parts.joined(separator: ",") + "}"
    }

    /// What UIKit places its own indicator by: the offset, the content's and the list's height,
    /// the adjusted insets (top, bottom), the indicator's insets (top, bottom) and the safe
    /// area (top, bottom).
    public var benchKnobScroll: [CGFloat] {
        let inset = collectionView.adjustedContentInset, own = collectionView.verticalScrollIndicatorInsets
        let safe = collectionView.safeAreaInsets
        return [collectionView.contentOffset.y, collectionView.contentSize.height, collectionView.bounds.height,
                inset.top, inset.bottom, own.top, own.bottom, safe.top, safe.bottom]
    }

    /// The indicator's model: the stretch of the conversation reached, and its length.
    public var benchKnobKnown: (oldest: Int, newest: Int, all: CGFloat)? {
        scrollKnob.model.known.map { ($0.lowerBound, $0.upperBound, scrollKnob.model.all) }
    }
}
#endif
#endif
