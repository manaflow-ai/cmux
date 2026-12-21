#if os(macOS)
import AppKit
import CmuxMetalListCore

/// One visible row as VoiceOver sees it: an outline row with its label, value, selection, disclosure, level and
/// the presenter's named actions. Rebuilt after each frame (cheap: only visible rows).
final class ListRowElement: NSAccessibilityElement {
    var rowID = ""
    var info = ListRowAccessibility(label: "")
    var selected = false
    var index = 0
    var depth = 0
    weak var host: MetalListView?

    override func isAccessibilityEnabled() -> Bool { true }
    override func isAccessibilitySelected() -> Bool { selected }
    override func setAccessibilitySelected(_ accessibilitySelected: Bool) {
        if accessibilitySelected { host?.onSelect?(rowID, []) }
    }
    override func accessibilityIndex() -> Int { index }
    override func accessibilityDisclosureLevel() -> Int { depth }
    override func isAccessibilityDisclosed() -> Bool { info.isExpanded }
    override func setAccessibilityDisclosed(_ disclosed: Bool) {
        guard info.isExpandable, disclosed != info.isExpanded else { return }
        host?.onAccessibilityAction?(rowID, disclosed ? "Expand" : "Collapse")
    }
    override func accessibilityPerformPress() -> Bool {
        host?.onSelect?(rowID, [])
        return true
    }
    override func accessibilityCustomActions() -> [NSAccessibilityCustomAction]? {
        info.actions.map { name in
            NSAccessibilityCustomAction(name: name) { [weak self] in
                guard let self else { return false }
                self.host?.onAccessibilityAction?(self.rowID, name)
                return true
            }
        }
    }
}

extension MetalListView {
    override public func isAccessibilityElement() -> Bool { true }
    override public func accessibilityRole() -> NSAccessibility.Role? { .outline }
    override public func accessibilityLabel() -> String? { accessibilityListLabel }

    override public func accessibilityChildren() -> [Any]? { rowElements() }
    override public func accessibilityRows() -> [Any]? { rowElements() }
    override public func accessibilityVisibleRows() -> [Any]? { rowElements() }
    override public func accessibilitySelectedRows() -> [Any]? { rowElements().filter(\.selected) }

    func rowElements() -> [ListRowElement] {
        if let cache = accessibilityCache { return cache }
        let presenter = engine.presenter
        let elements = engine.drawnRows.compactMap { visible -> ListRowElement? in
            guard let row = visible.row, let index = visible.index else { return nil }
            let element = ListRowElement()
            element.host = self
            element.rowID = row.id
            element.index = index
            element.depth = row.depth
            element.info = presenter.accessibility(for: row)
            element.selected = engine.selection.contains(row.id)
            element.setAccessibilityRole(.row)
            element.setAccessibilitySubrole(element.info.isExpandable ? .outlineRow : nil)
            element.setAccessibilityLabel(element.info.label)
            element.setAccessibilityValue(element.info.value)
            element.setAccessibilityHelp(element.info.hint)
            element.setAccessibilityParent(self)
            let frame = visible.frame
            // Parent space is the view's (flipped) coordinates turned upright.
            element.setAccessibilityFrameInParentSpace(
                NSRect(x: frame.minX, y: bounds.height - frame.maxY, width: frame.width, height: frame.height))
            return element
        }
        accessibilityCache = elements
        return elements
    }

    /// One rotor per name the presenter puts rows in ("Groups", "Unread"), over every row of the list: choosing
    /// one scrolls it into view.
    override public func accessibilityCustomRotors() -> [NSAccessibilityCustomRotor] {
        var names: [String] = []
        let presenter = engine.presenter
        for item in engine.items {
            for name in presenter.accessibility(for: item.row).rotors where !names.contains(name) { names.append(name) }
        }
        return names.map { name in
            NSAccessibilityCustomRotor(label: name, itemSearchDelegate: ListRotorSearch(host: self, rotor: name))
        }
    }

    /// The element of a row after scrolling it into view (a rotor's result).
    func element(forRow id: String) -> ListRowElement? {
        engine.scrollToRow(id, position: .nearest, animated: false)
        accessibilityCache = nil
        _ = engine.frame(at: max(engine.now, CACurrentMediaTime()))
        setNeedsRedraw()
        return rowElements().first { $0.rowID == id }
    }
}

/// Searches the rows of one rotor, forward or back from the current one.
final class ListRotorSearch: NSObject, NSAccessibilityCustomRotorItemSearchDelegate {
    weak var host: MetalListView?
    let rotor: String

    init(host: MetalListView, rotor: String) {
        self.host = host
        self.rotor = rotor
    }

    func rotor(_ rotor: NSAccessibilityCustomRotor,
               resultFor searchParameters: NSAccessibilityCustomRotor.SearchParameters) -> NSAccessibilityCustomRotor.ItemResult? {
        guard let host else { return nil }
        let engine = host.engine
        let items = engine.items
        let presenter = engine.presenter
        let current = (searchParameters.currentItem?.targetElement as? ListRowElement)?.rowID
        let start = current.flatMap { engine.index(of: $0) }
        let forward = searchParameters.searchDirection == .next
        var indices: [Int]
        if let start {
            indices = forward ? Array((start + 1)..<items.count) : Array((0..<start).reversed())
        } else {
            indices = forward ? Array(0..<items.count) : Array((0..<items.count).reversed())
        }
        let filter = searchParameters.filterString.lowercased()
        for index in indices {
            let info = presenter.accessibility(for: items[index].row)
            guard info.rotors.contains(self.rotor) else { continue }
            if !filter.isEmpty, !info.label.lowercased().contains(filter) { continue }
            guard let element = host.element(forRow: items[index].row.id) else { return nil }
            // NSAccessibilityElement answers every NSAccessibilityElement protocol
            // requirement (frame, parent, identifier) at runtime; Swift only refuses
            // the static conformance because the two SDK headers disagree on the
            // identifier's nullability. Objective-C passes it as id<NSAccessibilityElement>.
            let target = unsafeBitCast(element as NSObject, to: (any NSAccessibilityElementProtocol).self)
            let result = NSAccessibilityCustomRotor.ItemResult(targetElement: target)
            result.customLabel = info.label
            return result
        }
        return nil
    }
}
#endif
