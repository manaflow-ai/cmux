/// Grid, cell measurements and visibility for one attachment. The ordered
/// command path updates the view under the lock and sends after releasing it.
extension TerminalAttachment {
    public func resize(cols: Int, rows: Int, pixelWidth: Int, pixelHeight: Int) async {
        sendResize(TerminalSizeReport(grid: CellSize(cols: cols, rows: rows),
                                      pixelWidth: pixelWidth, pixelHeight: pixelHeight))
    }

    /// Makes this view the geometry owner: only the owner resizes the PTY.
    public func claimGeometry() {
        claimGeometry(reporting: nil)
    }

    /// Keeps the stream for cached rendering but stops contributing a size
    /// (the view became hidden).
    public func releaseGeometry() {
        sendReleaseGeometry()
    }

    // MARK: Synchronous commands (any thread, sent in call order)

    public nonisolated func sendResize(_ size: CellSize) {
        sendResize(TerminalSizeReport(grid: size))
    }

    /// A passive measurement never claims the grid. A metrics-only change
    /// still reaches a daemon that can bind it to this view.
    public nonisolated func sendResize(_ report: TerminalSizeReport) {
        let next = withControl { control -> (String?, TerminalSizeReport)? in
            let wire = control.wireReport(report)
            guard !control.detached, control.lastReported != wire else { return nil }
            control.lastReported = wire
            return (control.lease, wire)
        }
        if let (lease, wire) = next { sendReport(wire, lease: lease) }
    }

    private nonisolated func sendReport(_ report: TerminalSizeReport, lease: String?) {
        if let lease {
            fireAndForget(ResizeAttachedViewRequest(surface: surface, lease: lease, report: report))
        } else {
            fireAndForget(ResizeSurfaceRequest(surface: surface, cols: report.grid.cols, rows: report.grid.rows))
        }
    }

    /// Reassert the scale when this view gains ownership without changing
    /// its viewport. A previous passive measurement may have been ignored.
    public nonisolated func resendCellPixels() {
        let next = withControl { control -> (String, TerminalSizeReport)? in
            guard !control.detached, control.supportsCellPixels, let lease = control.lease,
                  let report = control.lastReported, report.cellPixels != nil else { return nil }
            return (lease, report)
        }
        if let (lease, report) = next { sendReport(report, lease: lease) }
    }

    public nonisolated func claimGeometry(reporting size: CellSize?) {
        claimGeometry(measurement: size.map { TerminalSizeReport(grid: $0) })
    }

    /// Reports `report` (or the last reported size), then claims canonical
    /// geometry. The daemon accepts a claim only from a view that already
    /// reported a size on this attachment, so the report always goes first.
    public nonisolated func claimGeometry(measurement report: TerminalSizeReport?) {
        let next = withControl { control -> (String?, TerminalSizeReport?)? in
            guard !control.detached else { return nil }
            if let report { control.lastReported = control.wireReport(report) }
            return (control.lease, control.lastReported)
        }
        guard let (lease, wire) = next else { return }
        if let wire, let lease { sendReport(wire, lease: lease) }
        fireAndForget(SetClientSizingRequest(surface: surface, enabled: true, exclusive: true))
        // A passive view's first report establishes its viewport. Only after
        // the claim can its scale win. Keep this on the same ordered writer
        // ahead of input, without waiting for a resize acknowledgement.
        if let wire, let lease, wire.cellPixels != nil { sendReport(wire, lease: lease) }
    }

    public nonisolated func takeOver(reporting size: CellSize, setLatest: Bool) {
        takeOver(reporting: TerminalSizeReport(grid: size), setLatest: setLatest)
    }

    /// Take over ("Sized for" chip): under a policy that picks by size (`setLatest`) the terminal's
    /// policy becomes last active first, then this view reports its size and claims, which the
    /// daemon counts as activity. Sent in this order on one connection.
    public nonisolated func takeOver(reporting report: TerminalSizeReport, setLatest: Bool) {
        if setLatest, withControl({ $0.hidesInPlace }) {
            fireAndForget(SetSizePolicyRequest(surface: surface, policy: .init(mode: "latest")))
        }
        claimGeometry(measurement: report)
    }

    public nonisolated func sendReleaseGeometry() {
        let lease = withControl { control -> String? in
            control.lastReported = nil
            return control.lease
        }
        guard let lease else { return }
        fireAndForget(ReleaseAttachedViewSizeRequest(surface: surface, lease: lease))
    }

    /// The view hid (a parked tab or workspace) or shows again. Hidden, it keeps its lease, stream,
    /// viewport and claim and only stops counting toward the grid, so hiding never resizes the PTY
    /// when it is the only view, other views get the grid by their own size, and showing it again
    /// at the same size needs no claim. The attach machine sends the current scale after
    /// showing, including any change while hidden. A daemon without `shared-sizing-v1` gets the old
    /// release, and a claim of the last reported size on show.
    public nonisolated func sendHidden(_ hidden: Bool) {
        let (lease, inPlace, batches) = withControl { ($0.lease, $0.hidesInPlace, $0.batchesHidden) }
        for step in Self.hiddenSteps(hidden: hidden, lease: lease, inPlace: inPlace, batchesHidden: batches) {
            switch step {
            case .sizeCounts(let lease, let counts):
                fireAndForget(SetSizeCountsRequest(surface: surface, lease: lease, counts: counts))
            case .releaseSize(let lease):
                fireAndForget(ReleaseAttachedViewSizeRequest(surface: surface, lease: lease))
            case .claim:
                claimGeometry(reporting: nil)
            case .visibility(let visible):
                fireAndForget(SetAttachVisibilityRequest(surface: surface, visible: visible))
            }
        }
    }

    /// What `sendHidden` sends, in order.
    enum HiddenStep: Equatable, Sendable {
        case sizeCounts(lease: String, counts: Bool?)
        case releaseSize(lease: String)
        case claim
        /// `set-attach-visibility`: the daemon batches a hidden view's output (`attach-visibility-v1`).
        case visibility(Bool)
    }

    /// The commands a view that hid (`hidden`) or shows again sends, given its lease and whether the daemon hides it
    /// in place (`shared-sizing-v1`).
    /// With `attach-visibility-v1` a hidden view's output is batched to once a second: the batching starts after
    /// the view stops counting toward the grid, and ends before it counts again, so a shown view's first frame
    /// follows its waiting output (SWITCH FRAMES SF-5).
    static func hiddenSteps(hidden: Bool, lease: String?, inPlace: Bool, batchesHidden: Bool) -> [HiddenStep] {
        var sizing: [HiddenStep] = []
        if let lease {
            if inPlace {
                sizing = [.sizeCounts(lease: lease, counts: hidden ? false : nil)]
            } else {
                sizing = hidden ? [.releaseSize(lease: lease)] : [.claim]
            }
        }
        guard batchesHidden else { return sizing }
        return hidden ? sizing + [.visibility(false)] : [.visibility(true)] + sizing
    }
}
