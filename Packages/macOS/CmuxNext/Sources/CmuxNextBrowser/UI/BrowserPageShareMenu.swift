public import AppKit
import CmuxNextCompat
public import CmuxNextDesign

/// Share… in a page's right-click menu (cx-k9go, Safari and Chrome): the
/// system share picker for the page's address, explicitly anchored to the
/// browser pane's click location (or toolbar button / pane inset when triggered
/// outside a right-click). Only web addresses are shared (never cmux:// pages
/// or file URLs).
@MainActor
public struct BrowserPageShareMenu {
    public init() {}
    /// True for shareable web addresses (`http` / `https`).
    public static func isShareable(_ url: URL?) -> Bool {
        guard let scheme = url?.scheme?.lowercased() else { return false }
        return scheme == "http" || scheme == "https"
    }

    /// Resolves the `NSSharingServicePicker` anchor for a browser page in a split pane.
    /// - Context-menu click (`clickLocation != nil`): converts top-left viewport coordinates into
    ///   `contentView` and clamps inside its bounds, falling back to the toolbar/chrome if detached.
    /// - Toolbar or shortcut trigger (`clickLocation == nil`): anchors to `triggerButton` (or the
    ///   visible overflow button / address bar), falling back to a trailing inset inside the pane
    ///   when the toolbar is hidden.
    public static func anchor(in contentView: NSView?, clickLocation: CGPoint? = nil,
                              triggerButton: NSView? = nil, chrome: BrowserChromeView? = nil) -> SharingPickerAnchor? {
        let toolbarFallbacks: [NSView?] = [
            triggerButton,
            chrome?.toolbarButtons.popupAnchor(for: .overflow),
            chrome?.addressBar,
        ]
        if let clickLocation, let contentView {
            return SharingPickerAnchor.forContextMenuClick(
                atTopLeft: clickLocation, in: contentView,
                fallbackControls: toolbarFallbacks, fallbackPane: chrome ?? contentView
            )
        }
        return SharingPickerAnchor.forControl(
            triggerButton,
            fallbackViews: [chrome?.toolbarButtons.popupAnchor(for: .overflow), chrome?.addressBar],
            fallbackPane: contentView ?? chrome
        )
    }

    /// Shows the system share picker for `url` anchored inside the browser pane.
    @discardableResult
    public static func show(_ url: URL?, in contentView: NSView?, clickLocation: CGPoint? = nil,
                            triggerButton: NSView? = nil, chrome: BrowserChromeView? = nil,
                            present: (@MainActor (URL, SharingPickerAnchor) -> Void)? = nil) -> Bool {
        guard let url, isShareable(url),
              let anchor = anchor(in: contentView, clickLocation: clickLocation,
                                  triggerButton: triggerButton, chrome: chrome) else { return false }
        if let present {
            present(url, anchor)
        } else {
            anchor.show(picker: NSSharingServicePicker(items: [url]))
        }
        return true
    }

    /// Builds the context-menu separator + Share… row for `url`.
    /// Uses an explicit action calling `NSSharingServicePicker.show(relativeTo:of:preferredEdge:)`
    /// rather than `standardShareMenuItem`, which loses view/rect anchoring inside a popped-up
    /// `NSMenu` and opens at the key window's top-left corner outside split panes.
    public static func items(for url: URL?, in contentView: NSView? = nil, clickLocation: CGPoint? = nil,
                             chrome: BrowserChromeView? = nil,
                             present: (@MainActor (URL, SharingPickerAnchor) -> Void)? = nil) -> [NSMenuItem] {
        guard let url, isShareable(url) else { return [] }
        let systemTitle = NSSharingServicePicker(items: [url]).standardShareMenuItem.title
        let title = systemTitle.isEmpty ? "Share…" : systemTitle
        let target = BrowserPageShareMenuTarget()
        target.run = { [weak target, weak contentView, weak chrome] in
            // Run on the default run-loop mode after NSMenu tracking ends so Chromium's
            // context-menu completion settles first and the popover anchors cleanly.
            MainRunLoopBlock.perform(mode: .defaultMode) { [weak target, weak contentView, weak chrome] in
                Self.show(url, in: contentView, clickLocation: clickLocation, chrome: chrome) { sharedURL, anchor in
                    if let present {
                        present(sharedURL, anchor)
                    } else {
                        let picker = NSSharingServicePicker(items: [sharedURL])
                        target?.activePicker = picker
                        anchor.show(picker: picker)
                    }
                }
            }
        }
        let item = NSMenuItem(title: title, action: nil, keyEquivalent: "")
        item.target = target
        item.action = #selector(BrowserPageShareMenuTarget.fire(_:))
        item.representedObject = target
        item.image = NSImage.menuSymbol("square.and.arrow.up")
        return [.separator(), item]
    }
}

/// Keeps a Share… menu row's action closure and active picker alive via `NSMenuItem.representedObject`.
@MainActor
private final class BrowserPageShareMenuTarget: NSObject {
    var run: (@MainActor () -> Void)?
    var activePicker: NSSharingServicePicker?

    @objc func fire(_ sender: Any?) { run?() }
}
