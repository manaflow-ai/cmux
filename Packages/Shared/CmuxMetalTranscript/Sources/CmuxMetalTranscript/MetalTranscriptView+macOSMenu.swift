#if os(macOS)
import AppKit
import CmuxMetalTranscriptCore

/// The menu of a right click (or a control-click). One off the selection selects the word or the link under it first, as Safari and
/// Chrome do. A host with a menu of its own opens that (``MetalTranscriptNSView/onMenu``); else Look Up, Copy, Copy Link, Open
/// Link, Select All, and the system's Services.
extension MetalTranscriptNSView {
    override public func rightMouseDown(with event: NSEvent) {
        if !offersMenu(event) { super.rightMouseDown(with: event) }
    }

    override public func menu(for event: NSEvent) -> NSMenu? {
        dismissTip()
        if event.type == .leftMouseDown, offersMenu(event) {
            menuTaken = event.timestamp
            return nil
        }
        return ownMenu(at: selectForMenu(event).point)
    }

    /// Whether the host opens its own menu for `event`.
    private func offersMenu(_ event: NSEvent) -> Bool {
        guard let onMenu else { return false }
        onPointer?(.pressed(inPage(convert(event.locationInWindow, from: nil))))
        let (point, onSelection) = selectForMenu(event)
        return onMenu(surface.viewport.pointed(at: point, selection: onSelection ? surface.selection : nil), convert(event.locationInWindow, from: nil))
    }

    /// Selects what a right click there does; where it is, in the transcript's points, and whether that was selected before it.
    private func selectForMenu(_ event: NSEvent) -> (point: CGPoint, onSelection: Bool) {
        let point = inPage(convert(event.locationInWindow, from: nil))
        switch surface.viewport.menuSelection(at: point, now: surface.selection) {
        case .stays(let onIt): return (point, onIt)
        case .takes(let selection):
            surface.selection = selection
            surface.selectionRests = true
        case .clears(let position):
            surface.selection = nil
            surface.caret = position.map { TranscriptSelection(anchor: $0, focus: $0) }
        }
        setNeedsRedraw()
        return (point, false)
    }

    private func ownMenu(at point: CGPoint) -> NSMenu {
        let menu = NSMenu()
        if let lookUp = lookUpItem(at: inView(point)) {
            menu.addItem(lookUp)
            menu.addItem(.separator())
            menu.addItem(withTitle: String(localized: "Copy"), action: #selector(copy(_:)), keyEquivalent: "")
        }
        if let url = surface.link(at: point) {
            let copyLink = NSMenuItem(title: String(localized: "Copy Link"), action: #selector(copyLink(_:)), keyEquivalent: "")
            copyLink.representedObject = url
            menu.addItem(copyLink)
            let openLink = NSMenuItem(title: String(localized: "Open Link"), action: #selector(openLink(_:)), keyEquivalent: "")
            openLink.representedObject = url
            menu.addItem(openLink)
        }
        if !menu.items.isEmpty { menu.addItem(.separator()) }
        menu.addItem(withTitle: String(localized: "Select All"), action: #selector(selectAll(_:)), keyEquivalent: "")
        for item in menu.items where item.action != nil { item.target = self }
        return menu
    }

    /// Look Up of what is selected, shown at `point` of the view; nil with nothing selected.
    public func lookUpItem(at point: NSPoint) -> NSMenuItem? {
        guard let text = surface.selectedText?.replacingOccurrences(of: "\n", with: " ") else { return nil }
        let shown = text.count > 24 ? String(text.prefix(24)) + "…" : text
        let item = NSMenuItem(title: String(localized: "Look Up “\(shown)”"), action: #selector(lookUpSelection(_:)), keyEquivalent: "")
        item.representedObject = NSValue(point: point)
        item.target = self
        return item
    }

    @objc func lookUpSelection(_ sender: NSMenuItem) {
        guard let text = surface.selectedText else { return }
        showDefinition(for: NSAttributedString(string: text), at: (sender.representedObject as? NSValue)?.pointValue ?? .zero)
    }

    @objc private func copyLink(_ sender: NSMenuItem) {
        guard let url = sender.representedObject as? URL else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.writeObjects([url as NSURL])
        NSPasteboard.general.setString(url.absoluteString, forType: .string)
    }

    @objc private func openLink(_ sender: NSMenuItem) {
        guard let url = sender.representedObject as? URL else { return }
        open(url)
    }

    override public func quickLook(with event: NSEvent) {
        let point = inPage(convert(event.locationInWindow, from: nil))
        guard let word = surface.word(at: point) else { return }
        showDefinition(for: NSAttributedString(string: word), at: inView(point))
    }
}
#endif
