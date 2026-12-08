import AppKit
import QuartzCore

/// Hosts native macOS Liquid Glass (`NSGlassEffectView` via `LabGlass.surface()`) capsules for visible
/// `HomeAgentFoldRowProvider` pill rows in the transcript's `TranscriptDocumentView`.
///
/// Because `RowCell` lives in the shared `CALayer` tree (`pinnedContent`) while `TranscriptDocumentView`
/// is a real flipped `NSView` scrolling 1:1 in front of it, mounting each pill row's glass capsules in
/// `document` lets AppKit scroll real Liquid Glass at full frame rate, naturally tucking under the
/// `Chief >` header glass and bottom compose bar. All glass views return `nil` from `hitTest(_:)` so
/// clicks, right-click menus, and scroll gestures pass straight through to `ChatController`.
final class HomeAgentPillGlassHost: CustomRowHosting {
    private let rows = NSMapTable<RowCell, HomeAgentPillGlassRowView>.weakToStrongObjects()
    private var activeCells: [WeakCell] = []

    private struct WeakCell { weak var cell: RowCell? }

    func configure(_ cell: RowCell, _ spec: RowSpec) {
        sync(cell, spec: spec)
    }

    func detach(_ cell: RowCell) {
        guard let view = rows.object(forKey: cell) else { return }
        view.removeFromSuperview()
        rows.removeObject(forKey: cell)
        activeCells.removeAll { $0.cell == nil || $0.cell === cell }
        CATransaction.begin(); CATransaction.setDisableActions(true)
        cell.bitmap.isHidden = false
        CATransaction.commit()
    }

    func didLayout(_ list: RowRecycler) {
        let visibleCells = list.visibleCells.compactMap { $0 as? RowCell }
        let visible = Set(visibleCells.map(ObjectIdentifier.init))
        for entry in activeCells {
            guard let cell = entry.cell else { continue }
            if !visible.contains(ObjectIdentifier(cell)) { detach(cell) }
        }
        for cell in visibleCells {
            if let spec = cell.spec { sync(cell, spec: spec) } else { detach(cell) }
        }
        activeCells.removeAll { $0.cell == nil }
    }

    func decorated(_ cell: RowCell) {
        guard let spec = cell.spec else { detach(cell); return }
        sync(cell, spec: spec)
    }

    private func sync(_ cell: RowCell, spec: RowSpec) {
        guard case let .part(partRow) = spec.kind,
              case let .custom(custom) = partRow.part,
              custom.kind == HomeAgentFoldRowProvider.kind,
              let payload = HomeAgentFoldRowProvider.payload(custom),
              let shape = HomeAgentFoldRowProvider.pillShape(for: payload),
              let scrollView = scrollView(for: cell),
              let demo = scrollView.demo else {
            detach(cell)
            return
        }
        if demo.threadOpen {
            // While a thread sheet is open over the transcript, hide live glass overlays so they never float above the sheet.
            detach(cell)
            return
        }
        let body = RowDraw.bodyRect(spec)
        let layout = HomeAgentPills(payload, shape: shape, width: body.width)
        guard !layout.pills.isEmpty else {
            detach(cell)
            return
        }
        let cv = demo.collection
        let contentX = cell.frame.minX + body.minX + cell.rowSnap.x + cv.frame.minX - scrollView.frame.minX
        let contentY = cell.frame.minY + body.minY + cell.rowSnap.y
        let inDocument = CGRect(x: contentX, y: contentY - scrollView.document.frame.minY,
                                width: body.width, height: body.height)
        let view: HomeAgentPillGlassRowView
        if let existing = rows.object(forKey: cell) {
            view = existing
        } else {
            view = HomeAgentPillGlassRowView()
            rows.setObject(view, forKey: cell)
            activeCells.append(WeakCell(cell: cell))
        }
        view.contentOrigin = CGPoint(x: contentX, y: contentY)
        if view.superview !== scrollView.document {
            scrollView.document.addSubview(view)
        }
        CATransaction.begin(); CATransaction.setDisableActions(true)
        cell.bitmap.isHidden = true
        CATransaction.commit()
        if view.frame != inDocument { view.frame = inDocument }
        view.isHidden = cell.isHidden
        view.alphaValue = CGFloat(cell.layer.opacity)
        view.apply(layout)
    }

    /// Finds the pane's `TranscriptScrollView` by walking `cell.layer`'s superlayer chain to `below`
    /// (`LayerHostView`) and then its ancestor `HostView`.
    private func scrollView(for cell: RowCell) -> TranscriptScrollView? {
        var layer: CALayer? = cell.layer
        while let current = layer {
            if let view = current.delegate as? NSView {
                var ancestor: NSView? = view
                while let currentView = ancestor {
                    if let host = currentView as? HostView { return host.scrollView }
                    if let scroll = currentView as? TranscriptScrollView { return scroll }
                    ancestor = currentView.superview
                }
            }
            layer = current.superlayer
        }
        return nil
    }
}

/// Container view for one agents row's Liquid Glass pills in `TranscriptDocumentView`.
private final class HomeAgentPillGlassRowView: NSView {
    var contentOrigin: CGPoint = .zero
    private var pillViews: [HomeAgentGlassPillItemView] = []

    override var isFlipped: Bool { true }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override func viewWillDraw() {
        super.viewWillDraw()
        guard let document = superview else { return }
        let target = CGRect(x: contentOrigin.x, y: contentOrigin.y - document.frame.minY,
                            width: frame.width, height: frame.height)
        if frame != target { frame = target }
    }

    func apply(_ layout: HomeAgentPills) {
        while pillViews.count < layout.pills.count {
            let item = HomeAgentGlassPillItemView()
            pillViews.append(item)
            addSubview(item)
        }
        for (index, pill) in layout.pills.enumerated() {
            let item = pillViews[index]
            item.isHidden = false
            item.apply(pill, layout: layout)
        }
        for index in layout.pills.count..<pillViews.count {
            pillViews[index].isHidden = true
        }
    }
}

/// One Liquid Glass capsule pill (`NSGlassEffectView` on macOS 26+, `LegacyGlassView` fallback).
private final class HomeAgentGlassPillItemView: NSView {
    private let glass = LabGlass.surface()
    private let content = HomeAgentGlassPillContentView()

    override init(frame: NSRect) {
        super.init(frame: frame)
        #if compiler(>=6.4)
        if #available(macOS 27.0, *) { (glass as? NSGlassEffectView)?.effectIsInteractive = true }
        #endif
        glass.contentView = content
        addSubview(glass)
    }
    required init?(coder: NSCoder) { nil }

    override var isFlipped: Bool { true }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    func apply(_ pill: HomeAgentPills.Pill, layout: HomeAgentPills) {
        let radius = layout.shape == .twoLine ? 14 : pill.rect.height / 2
        if frame != pill.rect { frame = pill.rect }
        if glass.frame != bounds { glass.frame = bounds }
        if glass.cornerRadius != radius { glass.cornerRadius = radius }
        if content.frame != glass.bounds { content.frame = glass.bounds }
        content.update(pill: pill, layout: layout)
    }
}

/// Foreground content drawn inside a Liquid Glass pill (`icon`, `title`, `time`, unread dot, `chevron`).
private final class HomeAgentGlassPillContentView: NSView {
    private var pill: HomeAgentPills.Pill?
    private var layout: HomeAgentPills?

    override var isFlipped: Bool { true }
    override var isOpaque: Bool { false }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    func update(pill: HomeAgentPills.Pill, layout: HomeAgentPills) {
        let same = self.pill.map {
            $0.peer == pill.peer && $0.title == pill.title && $0.state == pill.state
                && $0.unread == pill.unread && $0.time == pill.time && $0.rect.size == pill.rect.size
        } ?? false
        self.pill = pill
        self.layout = layout
        if !same { needsDisplay = true }
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        needsDisplay = true
    }

    override func draw(_ dirtyRect: NSRect) {
        guard let pill, let layout, let ctx = NSGraphicsContext.current?.cgContext else { return }
        effectiveAppearance.performAsCurrentDrawingAppearance {
            layout.drawContent(for: pill, in: ctx, rect: bounds, ink: .labelColor, muted: .secondaryLabelColor)
        }
    }
}
