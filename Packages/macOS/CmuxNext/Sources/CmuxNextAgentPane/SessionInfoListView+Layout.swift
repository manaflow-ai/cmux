import AppKit
import CmuxNextDesign
import CmuxNextIcons
import CmuxNextWakeups
import CmuxVisibleRows

extension SessionInfoListView {
    var total: CGFloat {
        CGFloat(slots.end) + SessionInfoMetrics.padding
    }

    static func inner(_ width: CGFloat) -> CGFloat { max(0, width - 2 * SessionInfoMetrics.edge) }

    /// Realizes the items in view at the current width: makes or refreshes their views, measures each
    /// once, restacks the slots under any whose estimate was off, and frames the views that moved.
    func place() {
        placing = true
        defer {
            placing = false
            laidThisPass = []
        }
        // Another width's fit measured the mounted views, which this pass may change.
        fit = nil
        if measuredWidth != width {
            measuredWidth = width
            measured = [:]
            slots.reset(items.indices.map { Double(extent(at: $0)) })
        }
        for _ in 0..<4 {
            scrolledWhilePlacing = false
            let clip = enclosingScrollView?.contentView.bounds
            // The first item in view keeps its place on screen when an estimate above it was off.
            let anchor = clip.flatMap { clip in items.isEmpty || clip.minY <= 0 ? nil : slots.index(at: Double(clip.minY)) }
            let anchorTop = anchor.map { slots.tops[$0] }
            let changed = realize()
            if let changed { slots.restack(from: changed) }
            resize()
            if let anchor, let anchorTop, let scroll = enclosingScrollView, slots.tops[anchor] != anchorTop {
                let origin = scroll.contentView.bounds.origin
                scroll.contentView.scroll(to: NSPoint(x: origin.x, y: origin.y + CGFloat(slots.tops[anchor] - anchorTop)))
                scroll.reflectScrolledClipView(scroll.contentView)
            }
            guard changed != nil || scrolledWhilePlacing else { break }
        }
        frameMounted()
    }

    func resize() {
        let height = total
        let changed = abs(frame.height - height) >= 0.5
        if changed || frame.width != width { setFrameSize(NSSize(width: width, height: height)) }
        if changed { onHeightChange?() }
    }

    /// The items in view and one viewport each side.
    func realizedRange() -> Range<Int> {
        let clip = enclosingScrollView?.contentView.bounds ?? .zero
        let viewport = clip.height >= 1 ? clip.height : Self.unsizedViewport
        return slots.range(top: Double(clip.minY), height: Double(viewport))
    }

    /// Unmounts what left the realized range and mounts what entered it. Returns the first index
    /// whose measured slot differs from its estimate, if any.
    func realize() -> Int? {
        let range = realizedRange()
        let responder = window?.firstResponder as? NSView
        var kept: [Int] = []
        for (key, view) in mounted {
            guard let index = indexByKey[key] else {
                view.removeFromSuperview()
                mounted[key] = nil
                continue
            }
            guard !range.contains(index) else { continue }
            if let line = view as? SessionInfoLineView,
               line.isDragging || line.isMenuOpen || responder.map({ $0.isDescendant(of: line) }) == true {
                kept.append(index)
                continue
            }
            view.removeFromSuperview()
            mounted[key] = nil
        }
        stale.formIntersection(mounted.keys)
        var changed: Int?
        // Last to first, so a new view goes in just below the next one: the list keeps item order.
        var next: NSView?
        for index in (kept + Array(range)).sorted(by: >) {
            if mount(index, below: next) { changed = min(changed ?? index, index) }
            next = mounted[keys[index]]
        }
        return changed
    }

    /// Makes or refreshes item `index`'s view and measures it once at this width. True when its
    /// measured slot differs from the one it had.
    func mount(_ index: Int, below next: NSView?) -> Bool {
        let key = keys[index], item = items[index]
        if let view = mounted[key], !Self.fits(view, item) {
            view.removeFromSuperview()
            mounted[key] = nil
        }
        if let view = mounted[key] {
            if stale.remove(key) != nil { refresh(view, item) }
        } else {
            let view = make(item)
            if let next { addSubview(view, positioned: .below, relativeTo: next) } else { addSubview(view) }
            mounted[key] = view
        }
        guard measured[key] == nil, let view = mounted[key], let height = measure(view, inner: Self.inner(width)) else { return false }
        if laidThisPass.insert(key).inserted { listWork.laidOut() }
        measured[key] = height
        return slots.set(index, extent: Double(Self.extent(item, height: height)))
    }

    /// Frames every mounted view at its slot, and keeps them in item order (accessibility, the tests).
    func frameMounted() {
        for (key, view) in mounted {
            guard let index = indexByKey[key] else { continue }
            let frame = slotFrame(items[index], top: CGFloat(slots.tops[index]), height: measured[key] ?? 0)
            if view.frame != frame {
                view.frame = frame
                if laidThisPass.insert(key).inserted { listWork.laidOut() }
            }
        }
        // Items moved (a section dragged to a new place): put the kept views back in item order.
        if !zip(subviews, subviews.dropFirst()).allSatisfy({ $0.frame.minY <= $1.frame.minY }) {
            subviews = subviews.sorted { $0.frame.minY < $1.frame.minY }
        }
    }

    /// Item `index`'s slot: its measured height's, else its estimate's.
    func extent(at index: Int, measuredOnly: Bool = true) -> CGFloat {
        let item = items[index]
        if measuredOnly, let height = measured[keys[index]] { return Self.extent(item, height: height) }
        switch item {
        case .title(let title, let action, let label):
            return Self.extent(item, height: action == nil ? textHeight(Typography.bodyEmphasized)
                                : estimate(Self.titleLine(title, action: action, label: label)))
        case .separator:
            return Self.extent(item, height: 1)
        case .line(let line):
            return Self.extent(item, height: estimate(line))
        }
    }

    /// A line's height without a view: exact for a one-line row, the subtitle taken as one line.
    func estimate(_ line: SessionInfoLine) -> CGFloat {
        var height = textHeight(line.font)
        if line.subtitle ?? line.progress != nil { height += 1 + textHeight(Typography.caption) }
        if line.segments?.isEmpty == false || line.meter != nil { height += 6 }
        return SessionInfoLineView.rowHeight(content: height)
    }

    func textHeight(_ font: NSFont) -> CGFloat {
        if let height = textHeights[font] { return height }
        let label = ChromeLabel(labelWithString: "Ag")
        label.font = font
        let height = label.naturalSize.height
        textHeights[font] = height
        return height
    }

    /// The room an item's view of `height` takes.
    static func extent(_ item: SessionInfoItem, height: CGFloat) -> CGFloat {
        switch item {
        case .title: height + 12
        case .separator: 2 * SessionInfoMetrics.groupGap + 1
        case .line: height
        }
    }

    func slotFrame(_ item: SessionInfoItem, top: CGFloat, height: CGFloat) -> CGRect {
        let inner = Self.inner(width)
        switch item {
        case .title(_, let action, _):
            return action != nil ? CGRect(x: SessionInfoMetrics.edge, y: top, width: inner, height: height)
                : CGRect(x: SessionInfoMetrics.inset, y: top + 6, width: max(0, width - 2 * SessionInfoMetrics.inset), height: height)
        case .separator:
            return CGRect(x: SessionInfoMetrics.edge, y: top + SessionInfoMetrics.groupGap, width: inner, height: 1)
        case .line:
            return CGRect(x: SessionInfoMetrics.edge, y: top, width: inner, height: height)
        }
    }

    /// A view's height at `inner`; nil for a hairline, whose height is fixed.
    func measure(_ view: NSView, inner: CGFloat) -> CGFloat? {
        if let line = view as? SessionInfoLineView { return line.height(forWidth: inner) }
        if let label = view as? ChromeLabel { return label.naturalSize.height }
        return nil
    }

    static func titleLine(_ title: String, action: String?, label: String?) -> SessionInfoLine {
        SessionInfoLine(id: "title", kind: .title, symbol: "chevron.left", title: label ?? title, detail: nil, action: action)
    }

    static func fits(_ view: NSView, _ item: SessionInfoItem) -> Bool {
        switch item {
        case .title(_, let action, _): action != nil ? view is SessionInfoLineView : view is ChromeLabel
        case .separator: view is SessionInfoHairline
        case .line: view is SessionInfoLineView
        }
    }

    func make(_ item: SessionInfoItem) -> NSView {
        switch item {
        case .title(let title, let action, let label):
            if action != nil {
                listWork.configured()
                return SessionInfoLineView(line: Self.titleLine(title, action: action, label: label), ink: ink)
            }
            let plain = ChromeLabel(labelWithString: title)
            plain.font = Typography.bodyEmphasized
            plain.textColor = ink.colors.primary
            plain.lineBreakMode = .byTruncatingTail
            return plain
        case .separator:
            let line = SessionInfoHairline()
            line.wantsLayer = true
            line.layer?.backgroundColor = ink.colors.separator.cgColor
            return line
        case .line(let value):
            listWork.configured()
            return SessionInfoLineView(line: value, ink: ink)
        }
    }

    /// Brings a kept view to its item's value; a line that already matches is left alone.
    func refresh(_ view: NSView, _ item: SessionInfoItem) {
        switch item {
        case .title(let title, let action, let label):
            if let line = view as? SessionInfoLineView {
                let value = Self.titleLine(title, action: action, label: label)
                if !line.matches(line: value, ink: ink) {
                    line.update(line: value, ink: ink)
                    listWork.configured()
                }
            } else if let plain = view as? ChromeLabel {
                if plain.stringValue != title { plain.stringValue = title }
                plain.textColor = ink.colors.primary
            }
        case .separator:
            view.layer?.backgroundColor = ink.colors.separator.cgColor
        case .line(let value):
            guard let line = view as? SessionInfoLineView, !line.matches(line: value, ink: ink) else { return }
            line.update(line: value, ink: ink)
            listWork.configured()
        }
    }

    /// Each item's key: its line's id, a separator by the item under it, the rest by kind and place;
    /// a repeated key gets its index.
    static func keys(for items: [SessionInfoItem]) -> [String] {
        var keys: [String] = []
        keys.reserveCapacity(items.count)
        var used = Set<String>()
        for (index, item) in items.enumerated() {
            var key: String
            switch item {
            case .title: key = "title"
            case .separator:
                if index + 1 < items.count, case .line(let next) = items[index + 1], let id = next.id { key = "separator:\(id)" }
                else { key = "separator#\(index)" }
            case .line(let line): key = line.id ?? "line#\(index)"
            }
            if !used.insert(key).inserted {
                key += "#\(index)"
                used.insert(key)
            }
            keys.append(key)
        }
        return keys
    }
}
