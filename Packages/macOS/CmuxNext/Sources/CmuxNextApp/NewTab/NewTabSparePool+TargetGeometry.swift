import AppKit
import CmuxNextAgentPane
import CmuxNextBridge
import CmuxNextDesign
import CmuxNextLayout

extension NewTabSparePool {
    static func newTabContentSize(in pane: PaneController) -> NSSize { paneTargetTerminalContentSize(pane, addingTab: true) ?? pane.view.contentHost.bounds.size }
    func singlePaneNewTabSize(in window: NSWindow) -> NSSize? { services.windows.controllers.first { $0.window === window }.flatMap { windowSinglePaneContentSize($0) } }
    var spare: (window: Int, view: AgentPaneView)? {
        guard let view = slot.peek, view.superview === parking, let window = target else { return nil }
        return (window.windowNumber, view)
    }
    func holdEmpty() {
        held = true
        dropAll()
    }
    func endHold() {
        held = false
        scheduleWarm()
    }
    /// What the parked pages' turns at rest read (`AgentPaneParkedSpares`): the pane a Cmd-T fills, whether the app is busy
    /// (an open in flight, input not rested, the target window's layout moving or resizing), the spares and their split sizes.
    var parkedHost: AgentPaneParkedSpares.Host {
        .init(size: { [weak self] in self?.targetPaneSize }, busy: { [weak self] in self?.parkedBusy ?? true }, inputs: { [weak self] in self?.services.inputDispatch.inputCount ?? 0 }, whenInput: { [weak self] in self?.services.inputDispatch.onInput = $0 },
              views: { [weak self] in self?.slot.all ?? [] }, splits: { [weak self] in self?.splitSizes(for: $0) }, span: { BenchSpans.measure($0, $1) }, surplus: { [weak self] in self?.slot.takeSurplus() }, returned: { [weak self] in self?.returned($0) ?? false })
    }
    private var targetLayout: LayoutRootView? { services.windows.controllers.first { $0.window === target }?.content?.layoutView }
    private var parkedBusy: Bool { refills.isOpening || !services.inputDispatch.inputQuiet(for: parked.quiet) || targetLayout?.isInLayoutMotion == true || target?.inLiveResize == true }
    /// The pane the spare is parked for changed (its size, focus, selected tab; each frame of a divider drag): no layout here.
    func paneLayoutDidChange(in window: NSWindow?) {
        onPaneLayoutChange?()
        guard let window, window === target, parking.superview != nil else { return }
        if targetIdentity != preparedFor { schedulePrepare() }
        parked.layoutChanged(moving: targetLayout?.isInLayoutMotion == true)
    }
    static func splitContentSize(in pane: PaneController, zone: PaneDropZone) -> NSSize? { guard var size = pane.workspace?.layoutView.newSplitPaneSize(splitting: pane.layoutPaneID, zone: zone) else { return nil }; let full = newTabContentSize(in: pane); size.width = max(0, size.width - (pane.view.bounds.width - full.width)); size.height = max(0, size.height - (pane.view.bounds.height - full.height)); return size }
    static func dividerContentSize(in pane: PaneController, insertion: DividerInsertion) -> NSSize? { guard let change = insertion.sizing.first, let size = pane.workspace?.layoutView.newDividerPaneSize(splitting: change.split, ratio: change.ratio) else { return nil }; let full = newTabContentSize(in: pane); return NSSize(width: max(0, size.width - (pane.view.bounds.width - full.width)), height: max(0, size.height - (pane.view.bounds.height - full.height))) }
    /// The pane content sizes a split of the target pane gives, for `view`'s split frames; nil while it is not the next spare, an open is in flight or the layout moves.
    func splitSizes(for view: AgentPaneView) -> AgentPaneParkedSpares.Splits? {
        guard !refills.isOpening, view === slot.peek, let pane = targetPane, pane.workspace?.layoutView.isInLayoutMotion != true else { return nil }
        let full = Self.newTabContentSize(in: pane), identity = targetIdentity, sizes = [PaneDropZone.right, .bottom].compactMap { Self.splitContentSize(in: pane, zone: $0) }
        return .init(full: full, sizes: sizes, identity: identity.map { [AnyHashable($0)] } ?? [], renders: { NewPlacementPlan.newTabPrefetch(parked: full, splits: sizes, cached: $0) }, valid: { [weak self, weak view, weak pane] in
            guard let self, let view, let pane else { return false }
            return !self.refills.isOpening && view === self.slot.peek && view.superview === self.parking && self.targetIdentity == identity && self.targetPaneSize == full && pane.workspace?.layoutView.isInLayoutMotion != true
        })
    }
}
