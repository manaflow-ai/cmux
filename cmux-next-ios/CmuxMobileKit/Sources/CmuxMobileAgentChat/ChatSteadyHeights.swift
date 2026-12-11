#if os(iOS)
import CmuxMobileModel
import QuartzCore
import SwiftUI
import UIKit

/// Which list core the agent chat's transcript runs on (`devswitch.chat.list`).
///
/// `steady` is the list built on three rules a chat list needs to stand still (the way Telegram's
/// does): a row goes into the list only once its exact height is known, a page of older rows goes
/// in as one step with the reader's row held where it is, and the main thread's share of that work
/// is bounded per frame. `classic` puts rows in at estimated heights and resizes them once their
/// cells measure themselves.
enum ChatListEngine {
    static let switchName = "chat.list"

    /// Every build runs `steady` (with the first-show check) unless the switch says `classic`; only
    /// developer builds (Debug, Demo) have the switch. Unit tests construct the transcript directly
    /// and keep `classic`.
    static var isSteady: Bool {
        if NSClassFromString("XCTestCase") != nil { return false }
        return UserDefaults.standard.string(forKey: DevSwitches.key(switchName)) != "classic"
    }

    /// `steady-trust`: a SwiftUI row's cell takes the height measured off screen and never measures
    /// itself on its first show (less work while scrolling). Otherwise the first show checks it.
    static var trustsMeasures: Bool {
        UserDefaults.standard.string(forKey: DevSwitches.key(switchName)) == "steady-trust"
    }

    /// `chat.cellFit` at `cell`: a SwiftUI row's cell is laid out before it measures itself
    /// (`ChatRowCell.preferredLayoutAttributesFitting`). Developer builds only, read once a launch
    /// (every sizing pass asks); `CMUX_MOBILE_CHAT_CELL_FIT` says it for one launch.
    static let fitsCell: Bool = {
        #if DEBUG
        if let asked = ProcessInfo.processInfo.environment["CMUX_MOBILE_CHAT_CELL_FIT"] { return asked == "cell" }
        return DevSwitch.chatCellFit.current() == "cell"
        #else
        return false
        #endif
    }()

    /// `chat.nativeKinds`: at `sized` and `more`, SwiftUI rows whose height their words decide take
    /// it from a text measure (`ChatHostedHeights`); at `more` the person's steered message also
    /// draws natively. Developer builds only, read once a launch; `CMUX_MOBILE_CHAT_NATIVE_KINDS`
    /// says it for one launch.
    enum NativeKinds: String { case today, sized, more }

    static let nativeKinds: NativeKinds = {
        #if DEBUG
        if let asked = ProcessInfo.processInfo.environment["CMUX_MOBILE_CHAT_NATIVE_KINDS"] { return NativeKinds(rawValue: asked) ?? .today }
        return NativeKinds(rawValue: DevSwitch.chatNativeKinds.current()) ?? .today
        #else
        return .today
        #endif
    }()

    static var moreNativeKinds: Bool { nativeKinds == .more }
    static var sizesFromText: Bool { nativeKinds != .today }

    /// `chat.openLand` at `together`: the rows a chat opens on are first drawn in the frame the
    /// composer takes its place (`ChatTranscriptController.holdOpeningRows`). Developer builds
    /// only, read once a launch; `CMUX_MOBILE_CHAT_OPEN_LAND` says it for one launch.
    static let landsOpenTogether: Bool = {
        #if DEBUG
        if let asked = ProcessInfo.processInfo.environment["CMUX_MOBILE_CHAT_OPEN_LAND"] { return asked == "together" }
        return DevSwitch.chatOpenLand.current() == "together"
        #else
        return false
        #endif
    }()

    /// `devswitch.chat.landing = whole`: a page of older turns is made ready before its turns go into
    /// the chat, and goes in with one reload (`ChatTranscriptList.stage`). Otherwise, as before, the
    /// turns go in as they arrive and the list takes them in over several reloads.
    static var landsWhole: Bool {
        UserDefaults.standard.string(forKey: DevSwitches.key("chat.landing")) == "whole"
    }

    /// `devswitch.chat.pageShift = once`: rows that go in above a reader move the offset by their height
    /// once in the list's update, not at each of the two times UIKit asks, and the controller takes up
    /// no following from offsets written inside that update (`ChatTranscriptList.keepsReaderThroughPage`).
    /// `chat.landing` at `whole` implies it. `CMUX_MOBILE_CHAT_PAGE_SHIFT` says it for one DEBUG launch.
    static var shiftsPageOnce: Bool {
        #if DEBUG
        if let bench = ProcessInfo.processInfo.environment["CMUX_MOBILE_CHAT_PAGE_SHIFT"] { return bench == "once" }
        #endif
        return UserDefaults.standard.string(forKey: DevSwitches.key("chat.pageShift")) == "once"
    }

    /// `chat.openLand` at `resting`: while a chat's history is on its way the composer is drawn as it will rest
    /// once the turns are in (collapsed), so the first rows are placed on the height the stack keeps
    /// (`AgentChatBottomStack`). Developer builds only, read once a launch; `CMUX_MOBILE_CHAT_OPEN_LAND` says it
    /// for one launch.
    static let opensResting: Bool = {
        #if DEBUG
        if let asked = ProcessInfo.processInfo.environment["CMUX_MOBILE_CHAT_OPEN_LAND"] { return asked == "resting" }
        return DevSwitch.chatOpenLand.current() == "resting"
        #else
        return false
        #endif
    }()

    #if DEBUG
    /// `CMUX_MOBILE_CHAT_BENCH_FOLLOW_MOTION=1` (`ChatTranscriptController.reducesMotion`).
    static let benchFollowMotion = ProcessInfo.processInfo.environment["CMUX_MOBILE_CHAT_BENCH_FOLLOW_MOTION"] == "1"
    #endif

    /// `chat.openEmpty` at `known`: a chat its source knows to have no turn does not rest its composer for the
    /// load (`AgentChatStore.opensEmpty`). Read once a launch; `CMUX_MOBILE_CHAT_OPEN_EMPTY` says it for one
    /// DEBUG launch.
    static let knowsEmptyAtOpen: Bool = {
        #if DEBUG
        if let asked = ProcessInfo.processInfo.environment["CMUX_MOBILE_CHAT_OPEN_EMPTY"] { return asked == "known" }
        #endif
        return DevSwitch.chatOpenEmpty.current() == "known"
    }()

    /// `chat.openArrival` at `rise`: a turn that begins under rows already drawn, inside the open window, is
    /// risen to (`ChatTranscriptController.follow`). Read once a launch; `CMUX_MOBILE_CHAT_OPEN_ARRIVAL` says it
    /// for one DEBUG launch.
    static let risesToOpenArrival: Bool = {
        #if DEBUG
        if let asked = ProcessInfo.processInfo.environment["CMUX_MOBILE_CHAT_OPEN_ARRIVAL"] { return asked == "rise" }
        #endif
        return DevSwitch.chatOpenArrival.current() == "rise"
    }()
}

/// Numbers the transcript reports for whoever listens (the developer performance dashboard reads
/// these three notification names; nothing in the chat depends on a listener).
enum ChatPerfSignal {
    static let gaugeName = Notification.Name("cmux.perf.gauge")
    static let countName = Notification.Name("cmux.perf.count")
    static let eventName = Notification.Name("cmux.perf.event")

    /// The last value of `name` (rows in the list, rows waiting).
    static func gauge(_ name: String, _ value: Double) {
        #if DEBUG
        NotificationCenter.default.post(name: gaugeName, object: nil, userInfo: ["name": name, "value": value])
        #endif
    }

    /// Adds `by` to `name` (points of content moved, rows measured).
    static func count(_ name: String, _ by: Double = 1) {
        #if DEBUG
        NotificationCenter.default.post(name: countName, object: nil, userInfo: ["name": name, "by": by])
        #endif
    }

    /// A marker on the timeline.
    static func event(_ name: String, _ detail: String) {
        #if DEBUG
        NotificationCenter.default.post(name: eventName, object: nil, userInfo: ["name": name, "detail": detail])
        #endif
    }

    /// The calling thread's own CPU time so far, in milliseconds: what a piece of work cost the main
    /// thread whatever else the device was doing (a wall clock on a loaded host counts the wait too).
    static func cpuMs() -> Double {
        Double(clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID)) / 1e6
    }
}

/// The `steady` list's row heights: every row's exact height for the state it is in, known before
/// the row is put into the list.
///
/// - A native row's height comes from its layout, made off the main thread (`ChatNativeLayouts`);
///   the height is kept here after the layout itself is dropped (rows far from the reader keep
///   8 bytes, not their attributed text).
/// - A SwiftUI row has no height until a view draws it. It is measured here in a cell that is
///   never on screen (one per row kind, so a measure updates a view tree instead of building one),
///   on the main thread, a few milliseconds per frame.
@MainActor
final class ChatSteadyHeights {
    /// What a height was measured for: the row's content revision and its disclosures.
    struct State: Equatable {
        var revision: Int
        var fold: Int
        /// Measured as a SwiftUI row (a native row's layout gives its own height, which can differ
        /// by a fraction of a point for the same content).
        var hosted: Bool
    }

    private struct Known {
        var state: State
        var height: CGFloat
    }

    private var known: [String: Known] = [:]
    #if DEBUG
    /// The last heights noted per row (the scroll bench's seed-miss report).
    private(set) var trace: [String: [String]] = [:]
    #endif

    /// The row's exact height in `state`, if known.
    func height(_ id: String, _ state: State) -> CGFloat? {
        guard let entry = known[id], entry.state == state else { return nil }
        return entry.height
    }

    func note(_ id: String, _ state: State, height: CGFloat) {
        known[id] = Known(state: state, height: height)
        #if DEBUG
        if Self.probes {
            trace[id, default: []].append("r\(state.revision) f\(state.fold % 1000) \(state.hosted ? "hosted" : "native") \(height)")
            if let count = trace[id]?.count, count > 5 { trace[id]?.removeFirst(count - 5) }
        }
        #endif
    }

    /// The width or text size changed: no height holds.
    func reset() {
        known = [:]
        queue = []
        landedIDs = []
        stopLink()
    }

    func retain(_ ids: Set<String>) {
        known = known.filter { ids.contains($0.key) }
    }

    // MARK: Measuring SwiftUI rows off screen

    /// Hidden, inside the transcript: its cells take the transcript's traits (its text size
    /// override, its light or dark style), so a row measures as it will draw.
    private let host = UIView()
    private var sizers: [String: ChatRowCell] = [:]
    private var sizerUse = 0
    /// Rows measured on the main thread, and the time it took (the dashboard's counters).
    private(set) var measures = 0
    #if DEBUG
    /// The scroll bench keeps each row's last noted heights.
    static let probes = ProcessInfo.processInfo.environment["CMUX_MOBILE_CHAT_BENCH"] == "1"
    #endif

    func attach(to view: UIView) {
        host.isHidden = true
        host.isUserInteractionEnabled = false
        host.isAccessibilityElement = false
        host.accessibilityElementsHidden = true
        host.frame = CGRect(x: 0, y: -4000, width: 10, height: 10)
        view.addSubview(host)
    }

    /// The height `row` draws at in a cell `width` wide: the same content, margins and fitting
    /// call as the cell on screen (`ChatRowLookup.configure`, `ChatRowCell`).
    func measure(_ row: ChatRow, context: ChatRowContext, width: CGFloat, fromText: Bool = true) -> CGFloat {
        // `devswitch.chat.nativeKinds` at `sized` or `more`: a row whose height its words decide builds no view here.
        if fromText, ChatListEngine.sizesFromText,
           let height = ChatHostedHeights.height(row, width: width - 40, category: host.traitCollection.preferredContentSizeCategory,
                                                 disclosures: context.surface.disclosures) {
            #if DEBUG
            if ChatHostedCensus.isOn { ChatHostedCensus.fromText(row) }
            if ChatHostedHeights.checks {
                ChatHostedCensus.checked(row, fromText: height, measured: measure(row, context: context, width: width, fromText: false))
            }
            #endif
            return height
        }
        let start = CACurrentMediaTime()
        let openMark = ChatOpenTrace.mark()
        defer { ChatOpenTrace.end("row.measure", openMark) }
        #if DEBUG
        let census = ChatHostedCensus.isOn
        let censusCpu = census ? ChatHostedCensus.cpuMs() : 0
        #endif
        let key = row.hostedReuseKey
        let cell: ChatRowCell
        if let made = sizers[key] {
            cell = made
        } else {
            cell = ChatRowCell(frame: CGRect(x: 0, y: 0, width: width, height: 44))
            host.addSubview(cell)
            sizers[key] = cell
        }
        if abs(cell.bounds.width - width) > 0.5 { cell.frame = CGRect(x: 0, y: 0, width: width, height: cell.bounds.height) }
        if keepsSizers { parkedContext = context }
        cell.contentConfiguration = Self.content(row, context: context)
        func fit() -> CGSize {
            cell.layoutIfNeeded()
            cell.contentView.setNeedsLayout()
            cell.contentView.layoutIfNeeded()
            return cell.contentView.systemLayoutSizeFitting(
                CGSize(width: width, height: UIView.layoutFittingCompressedSize.height),
                withHorizontalFittingPriority: .required, verticalFittingPriority: .fittingSizeLevel)
        }
        let size = fit()
        measures += 1
        ChatPerfSignal.count("chat.measureMs", (CACurrentMediaTime() - start) * 1000)
        #if DEBUG
        if census {
            ChatHostedCensus.measured(row, cpuMs: ChatHostedCensus.cpuMs() - censusCpu,
                                      accessibilitySize: cell.traitCollection.preferredContentSizeCategory.isAccessibilityCategory,
                                      disclosures: context.surface.disclosures)
        }
        #endif
        releaseSizersWhenIdle()
        return max(1, ceil(size.height))
    }

    /// A sizer's content for `row`: the content and margins of the cell on screen.
    private static func content(_ row: ChatRow, context: ChatRowContext) -> some UIContentConfiguration {
        let keepsState = row.keepsViewState
        return UIHostingConfiguration {
            ChatRowTop {
                ChatRowView(row: row, context: context)
                    .id(keepsState ? row.id : "reused")
            }
            // Measured as it rests: nothing here animates in.
            .transaction { $0.disablesAnimations = true }
        }
        .margins(.horizontal, 20)
        .margins(.vertical, 0)
    }

    /// (`devswitch.chat.landing = whole`) The sizers keep their hosting views between measures.
    /// An emptied sizer makes a whole new hosting view for its next row, 13 to 45 ms in one piece
    /// (the scroll bench, by its stacks: `_UIHostingView.init` under `measure`), and while the
    /// reader flings back, pages land about a second apart: that fell into the fling again and again.
    var keepsSizers = false
    /// What a parked sizer is drawn with: the last measure's.
    private var parkedContext: ChatRowContext?
    /// A line of text that watches nothing in the store.
    private static let parkedRow = ChatRow(id: "parked-sizer#0", turnID: "parked-sizer",
                                           kind: .sessionStart(Date(timeIntervalSince1970: 0), earlier: false), gap: 0)

    /// A sizer keeps the last row it measured, and that row's views watch the store: let go of
    /// them a second after the last measure, so a streaming answer redraws nothing off screen.
    /// (Keeping the sizers: the row is swapped for one that watches nothing, the hosting view stays.)
    private func releaseSizersWhenIdle() {
        sizerUse &+= 1
        let use = sizerUse
        Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(1))
            guard let self, self.sizerUse == use, self.queue.isEmpty else { return }
            if self.keepsSizers, let context = self.parkedContext {
                for cell in self.sizers.values { cell.contentConfiguration = Self.content(Self.parkedRow, context: context) }
                ChatPerfSignal.count("chat.sizersParked")
            } else {
                for cell in self.sizers.values { cell.contentConfiguration = nil }
            }
        }
    }

    // MARK: Rows waiting for a height

    /// The row `id` as it is now and whether it still needs a measure here (nil: it is gone, has a
    /// height, or became a native row).
    var pending: (String) -> (row: ChatRow, state: State)? = { _ in nil }
    var context: () -> ChatRowContext? = { nil }
    var width: () -> CGFloat = { 0 }
    /// The reader's finger or a fling moves the list: a smaller share of each frame goes to measuring.
    var isScrolling: () -> Bool = { false }
    /// Rows measured since the last call: the list puts them in.
    var landed: ([String]) -> Void = { _ in }
    /// A row measured from the queue and its height (`ChatTranscriptList`'s kept heights).
    var measured: ((ChatRow, State, CGFloat) -> Void)?
    #if DEBUG
    /// One frame's measuring from the queue: the main thread's CPU time when it began, and the rows
    /// measured (the page landing ledger).
    var spent: ((Double, Int) -> Void)?
    #endif

    private var queue: [String] = []
    private var landedIDs: [String] = []
    private var lastFlush: CFTimeInterval = 0
    private var link: CADisplayLink?

    /// Milliseconds of each frame spent measuring: while the list rests, and while it scrolls.
    static let restBudget: Double = 0.006
    static let scrollBudget: Double = 0.0025

    /// The SwiftUI rows to measure, nearest the reader first. Replaces what was waiting.
    func setQueue(_ ids: [String]) {
        queue = ids
        if queue.isEmpty {
            if landedIDs.isEmpty { stopLink() }
            return
        }
        guard link == nil else { return }
        let link = CADisplayLink(target: SteadyLinkTarget(self), selector: #selector(SteadyLinkTarget.tick(_:)))
        link.add(to: .main, forMode: .common)
        self.link = link
    }

    var waiting: Int { queue.count }

    private func stopLink() {
        link?.invalidate()
        link = nil
    }

    fileprivate func frame() {
        let start = CACurrentMediaTime()
        let openMark = ChatOpenTrace.mark()
        defer { ChatOpenTrace.end("steady.frame", openMark) }
        #if DEBUG
        let cpuStart = ChatPerfSignal.cpuMs()
        let measuresBefore = measures
        defer { if measures != measuresBefore { spent?(cpuStart, measures - measuresBefore) } }
        #endif
        let budget = isScrolling() ? Self.scrollBudget : Self.restBudget
        let width = width()
        if width > 0, let context = context() {
            var index = 0
            while index < queue.count {
                let id = queue[index]
                index += 1
                guard let job = pending(id) else { continue }
                let height = measure(job.row, context: context, width: width)
                note(id, job.state, height: height)
                measured?(job.row, job.state, height)
                landedIDs.append(id)
                if CACurrentMediaTime() - start >= budget { break }
            }
            queue.removeFirst(index)
        }
        // The list takes rows in a few at a time: one change to it per batch, not per row.
        let now = CACurrentMediaTime()
        guard !landedIDs.isEmpty, queue.isEmpty || landedIDs.count >= 12 || now - lastFlush > 0.1 else {
            if queue.isEmpty, landedIDs.isEmpty { stopLink() }
            return
        }
        lastFlush = now
        let ids = landedIDs
        landedIDs = []
        if queue.isEmpty { stopLink() }
        landed(ids)
    }
}

/// Breaks the display link's retain of the heights.
@MainActor
private final class SteadyLinkTarget: NSObject {
    private weak var owner: ChatSteadyHeights?
    init(_ owner: ChatSteadyHeights) { self.owner = owner }
    @objc func tick(_ link: CADisplayLink) {
        guard let owner else {
            link.invalidate()
            return
        }
        owner.frame()
    }
}
#endif
