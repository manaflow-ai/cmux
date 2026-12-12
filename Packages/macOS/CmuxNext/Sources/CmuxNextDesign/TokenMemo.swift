import Foundation
import Observation
import CmuxNextCompat
import CmuxNextDesignTokens
import CmuxNextWakeups

/// One composite token (`Metrics.tabStripHeight`, `PaneChromeMetrics.current`, `OmnibarMetrics.current`), computed once and kept
/// until an input changes, so a live window resize that lays out every strip and row many times a
/// frame reads a stored value instead of re-walking dozens of tunables and settings. A window
/// resize's main-thread sample (2026-11-22, Debug) had these composites at about a fifth of the busy
/// samples: each tunable read locks the store twice and inserts a String-keyed Observation key path
/// into AppKit's per-layout access list, and one composite read makes dozens of them.
///
/// It stays live and tracked:
/// - A miss computes inside `withObservationTracking`; the first change to anything the value read
///   (a Debug Settings override, `DesignSettings`, the density) drops it. The miss runs inside the
///   caller's own tracking too, so that caller sees every input.
/// - Every read, hit or miss, registers one Observation access on the memo, which a drop mutates, so
///   a layout or view that read the composite re-runs when it changes.
/// - The change is announced in its `willSet`, before the new value is stored. From a drop until the
///   main queue's next turn (``settling``) a miss is computed once, tracked, and kept only for that turn
///   (``provisional``). The turn ends with one recompute; when it differs (a read inside the `willSet`
///   window kept the old value) the memo announces a change, so its readers lay out again.
///   Keeping nothing in that window (until 2026-12-06) made every read a recompute, and a composite's
///   compute reads the other memos, which recomputed too: the cost grew with the fan-out of the token
///   graph per level and again with every reader. A Home sidebar observer woken by a density change ran
///   before the turn ended and held the main thread 23.6 s (NIGHTLY 4764953450801, 2026-12-06 19:05).
/// - A scoped density (`DensityTokens.$scoped`, previews and tests) and the store's activation (not
///   observable: it flips once at launch) bypass or re-key the memo.
@MainActor
package final class TokenMemo<Value: Equatable> {
    private let tracking = SingleArmedTracking()
    private var stored: Value?
    private var storedEpoch = -1
    private var storedActive = false
    /// `stored` was computed while a change was landing: kept for this turn, confirmed by ``settle()``.
    private var provisional = false
    /// The compute the memo was last read with (every caller passes one static getter): ``settle()`` reruns it.
    private var recompute: (() -> Value)?
    /// Bumped by every drop (any thread: `withObservationTracking` calls back on the mutating one).
    nonisolated private let epoch = Atomic<Int>(0)
    /// Drops whose change may not have landed yet: a value computed while this is above 0 is ``provisional``.
    nonisolated private let settling = Atomic<Int>(0)
    nonisolated private let signal = TokenMemoSignal()
    /// Times ``value(_:)`` ran its `compute` (a miss, a scoped density or a settling change): tests read it.
    package private(set) var computes = 0

    package init() {}
    nonisolated deinit {}

    /// The kept value, else `compute()` (kept when nothing changed while it ran; while a change lands, for that turn).
    package func value(_ compute: @escaping () -> Value) -> Value {
        signal.access()
        guard DensityTokens.scoped == nil else { return counted(compute) }
        let active = TunableStore.shared.isActive
        let now = epoch.load(ordering: .acquiring)
        if let stored, now == storedEpoch, active == storedActive { return stored }
        // Keyed on the store's activation: a registration armed while it was inert holds no tunable (`override` returns
        // before it registers), so activation arms a fresh one that does. Tracked in the settling window too, so a
        // second write in the same turn drops the kept value again.
        let fresh = tracking.track(shape: active ? [ObjectIdentifier(TunableStore.shared)] : [], { counted(compute) },
                                   onChange: { [weak self] in self?.drop() })
        if epoch.load(ordering: .acquiring) == now {
            stored = fresh
            storedEpoch = now
            storedActive = active
            // A change is landing: this read may be inside its `willSet`, so ``settle()`` confirms the value.
            provisional = settling.load(ordering: .acquiring) != 0
            recompute = provisional ? compute : nil
        }
        return fresh
    }

    /// A drop's turn has ended. When it was the last one landing and the memo kept a value meanwhile, recompute it
    /// (the change has landed now) and announce a change when it differs.
    private func settle() {
        guard settling.wrappingSubtract(1, ordering: .acquiringAndReleasing).newValue == 0 else { return }
        guard provisional, let kept = stored, let compute = recompute else { return }
        provisional = false
        recompute = nil
        let active = TunableStore.shared.isActive
        let now = epoch.load(ordering: .acquiring)
        guard now == storedEpoch, active == storedActive else { stored = nil; return }
        let fresh = tracking.track(shape: active ? [ObjectIdentifier(TunableStore.shared)] : [], { counted(compute) },
                                   onChange: { [weak self] in self?.drop() })
        guard epoch.load(ordering: .acquiring) == now else { stored = nil; return }
        stored = fresh
        if fresh != kept { signal.changed() }
    }

    private func counted(_ compute: () -> Value) -> Value {
        computes += 1
        return compute()
    }

    nonisolated private func drop() {
        _ = settling.wrappingAdd(1, ordering: .acquiringAndReleasing)
        _ = epoch.wrappingAdd(1, ordering: .acquiringAndReleasing)
        signal.changed()
        // The change that dropped the value lands after its `willSet` returns; on the main queue's next
        // turn it has (writes are main-actor; a launch-time `settledOverride` merge is the one exception).
        MainDelivery().later { [weak self] in self?.settle() }
    }
}

/// The memo's Observation identity: one concrete, argument-free key path (made once by the runtime, cheap to
/// hash), unlike a generic class's key path, which is instantiated per read.
nonisolated private final class TokenMemoSignal: Observable, Sendable {
    private let registrar = ObservationRegistrar()
    private var generation: Int { 0 }

    func access() { registrar.access(self, keyPath: \.generation) }
    func changed() { registrar.withMutation(of: self, keyPath: \.generation) {} }
}

/// The composites a layout reads many times a frame (`Metrics.memo`), held by ``DesignSettings/shared``.
final class TokenMemos {
    let tabStripHeight = TokenMemo<CGFloat>(), tabHeight = TokenMemo<CGFloat>(), chromeRowHeight = TokenMemo<CGFloat>()
    let paneChrome = TokenMemo<PaneChromeMetrics>(), cornerFlush = TokenMemo<CornerFlush>(), sidebarRow = TokenMemo<SidebarRowTokens>()
    /// cmux-design-core replies for theme-input ops (`tokens.omnibar_ink_*`): one op per distinct theme and window.
    nonisolated let designCore = DesignCore.Cache()
    /// Replies of the design-core ops these tokens read (`tokens.corner_flush_*`), one per distinct settings-derived request.
    let core = DesignCore.Cache(limit: 512)
    /// The kept replies of the `tokens.metrics_*` rules (``MetricsRules``).
    let rules = MetricsRules()
    /// Memos of composites another module owns (``Metrics/memo(named:of:)``), by name.
    fileprivate var named: [String: AnyObject] = [:]
}

extension Metrics {
    /// The memo of a composite another module derives from these tokens (a value type this module does not know:
    /// the sidebar's columns), one per `name`, held with the design module's own memos so every kept composite of a
    /// look has one home (``DesignSettings/shared``) and no module keeps a static of its own.
    @MainActor package static func memo<Value>(named name: String, of _: Value.Type = Value.self) -> TokenMemo<Value> {
        let memos = memo
        if let kept = memos.named[name] as? TokenMemo<Value> { return kept }
        let made = TokenMemo<Value>()
        memos.named[name] = made
        return made
    }
}
