#if DEBUG
import AppKit

/// The `debug.browser.page_status` fields of Chrome's find bar and zoom bubble in a pane (captures and live checks of
/// the Chrome parity program). Its `press` runs first, through the same path as a key or a click: `find` (Cmd-F),
/// `find_type:TEXT` (types TEXT into the field as the user does), `find_next`, `find_previous` (Return, Shift-Return), `find_close`
/// (Escape), `zoom_in`, `zoom_out`, `zoom_reset` (Cmd-+, Cmd--, Cmd-0 with the bubble), `zoom_pin` (the bubble as
/// a click on the omnibox's zoom icon opens it: no timer), `bubble_in`, `bubble_out`,
/// `bubble_reset` (the bubble's own buttons, clicked). Frames are window points from the top left (`x,y,w,h`).
@MainActor
public struct BrowserBubblesDebug {
    public let fields: [String: String]
    /// `press` named one of these actions.
    let pressed: Bool

    /// - Parameter press: The action, `find_type:TEXT` for typing.
    public init(_ chrome: BrowserChromeView, press: String?) {
        let parts = press?.split(separator: ":", maxSplits: 1).map(String.init) ?? []
        let action = parts.first, text = parts.count > 1 ? parts[1] : nil
        switch action {
        case "find": chrome.perform(.findInPage)
        case "find_type": chrome.shownFindBar?.simulateTyping(text ?? "")
        case "find_next": _ = chrome.shownFindBar?.handleFieldCommand(#selector(NSResponder.insertNewline(_:)), shift: false)
        case "find_previous": _ = chrome.shownFindBar?.handleFieldCommand(#selector(NSResponder.insertNewline(_:)), shift: true)
        case "find_close": _ = chrome.shownFindBar?.handleFieldCommand(#selector(NSResponder.cancelOperation(_:)), shift: false)
        case "zoom_in", "zoom_out", "zoom_reset":
            chrome.perform(action == "zoom_in" ? .zoomIn : action == "zoom_out" ? .zoomOut : .resetZoom)
            chrome.showZoomBubble()
        case "zoom_pin": chrome.showZoomBubble(reason: .userGesture)
        case "bubble_in": chrome.shownZoomBubble?.zoomInButton.performClick(nil)
        case "bubble_out": chrome.shownZoomBubble?.zoomOutButton.performClick(nil)
        case "bubble_reset": chrome.shownZoomBubble?.resetButton.performClick(nil)
        default: break
        }
        pressed = Self.actions.contains(action ?? "")
        // Only after an action: page_status is polled (error-pages-live.py) and a plain read lays nothing out.
        if pressed { chrome.layoutSubtreeIfNeeded() }
        let find = chrome.shownFindBar
        let zoom = chrome.shownZoomBubble
        fields = [
            "find_shown": find == nil ? "0" : "1",
            "find_query": find?.query ?? "",
            "find_count": find?.countText ?? "",
            "find_steps_enabled": find.map { $0.nextButton.isEnabled ? "1" : "0" } ?? "",
            "find_field_focused": find.map { $0.field.currentEditor() != nil ? "1" : "0" } ?? "",
            "find_frame": find.map(Self.frame) ?? "",
            "omnibox_frame": Self.frame(chrome.addressBar.pill),
            "zoom_shown": zoom == nil ? "0" : "1",
            "zoom_level": zoom?.levelText ?? "",
            "zoom_frame": zoom.map(Self.frame) ?? "",
            "page_zoom": "\(Int((chrome.tab.state.zoom * 100).rounded()))",
        ]
    }

    static let actions: Set<String> = ["find", "find_type", "find_next", "find_previous", "find_close", "zoom_in", "zoom_out",
                                       "zoom_reset", "zoom_pin", "bubble_in", "bubble_out", "bubble_reset"]

    /// `view`'s frame in its window, from the top left (`x,y,w,h`).
    static func frame(_ view: NSView) -> String {
        let rect = view.convert(view.bounds, to: nil)
        let height = view.window?.contentView?.bounds.height ?? 0
        return [rect.minX, height - rect.maxY, rect.width, rect.height].map { String(format: "%.1f", $0) }.joined(separator: ",")
    }
}
#endif
