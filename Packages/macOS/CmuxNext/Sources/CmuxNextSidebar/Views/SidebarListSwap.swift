import AppKit
import CmuxNextDesign

/// Puts an extension's workspace list (`SidebarListReplacement`) in the built-in list's frame, or
/// gives the frame back to the built-in list. The extension draws only while it is mounted, drawn and
/// not failing; in every other case the built-in list shows, unchanged (DESIGN R5).
@MainActor
final class SidebarListSwap {
    /// The extension's view now in the list's place; nil while the built-in list draws.
    private(set) var shown: NSView?
    /// A helper app's sidebar over the whole region from the Chief entry to the last workspace row.
    let region = SidebarRegionSwap()

    /// The view to draw in the list's place, or nil for the built-in list.
    static func drawable(_ content: (any SidebarCustomContent)?) -> NSView? {
        guard let content, content.isReady, content.errorText == nil else { return nil }
        return content.view
    }

    /// Places `content`'s view over `frame` in `host` and hides `native`, or removes it and shows
    /// `native`. Called from the sidebar's layout: compares before it touches AppKit.
    func apply(_ content: (any SidebarCustomContent)?, in host: NSView, frame: NSRect, native: NSView) {
        let next = Self.drawable(content)
        if shown !== next {
            shown?.removeFromSuperview()
            shown = next
        }
        if let next {
            if next.superview !== host { host.addSubview(next, positioned: .above, relativeTo: native) }
            if next.frame != frame { next.frame = frame }
        }
        let hidesNative = next != nil
        if native.isHidden != hidesNative { native.isHidden = hidesNative }
    }

    /// The sidebar's layout: a helper app's sidebar (`region`) takes the band above the list and the list while it
    /// draws, and the extension's list then draws nothing; otherwise the list's frame goes as ``apply(_:in:frame:native:)``.
    func apply(_ content: (any SidebarCustomContent)?, region replacement: (any SidebarRegionReplacement)?, in sidebar: SidebarView,
               listFrame: NSRect) {
        let helperDraws = region.apply(replacement, in: sidebar, listFrame: listFrame)
        apply(helperDraws ? nil : content, in: sidebar, frame: listFrame, native: sidebar.edgeFade)
        if helperDraws, !sidebar.edgeFade.isHidden { sidebar.edgeFade.isHidden = true }
    }
}
