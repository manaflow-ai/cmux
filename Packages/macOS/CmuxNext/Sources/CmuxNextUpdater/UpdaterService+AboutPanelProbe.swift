import AppKit

extension UpdaterService {
    /// What the About cmux panel on screen shows, top to bottom: every label's and the credits' text;
    /// nil when no About panel is open. For `debug.about_panel` (scripts/cmux-next/chrome-internal-pages-live.py).
    public func visibleAboutPanelTexts() -> [String]? {
        // AppKit's standard About panel is a private NSPanel subclass ("NSAboutPanel").
        guard let content = NSApp.windows.first(where: { $0.isVisible && $0.className.contains("About") })?.contentView else { return nil }
        var texts: [String] = []
        func collect(_ view: NSView) {
            if let field = view as? NSTextField, !field.stringValue.isEmpty { texts.append(field.stringValue) }
            if let text = view as? NSTextView, !text.string.isEmpty { texts.append(text.string) }
            view.subviews.forEach(collect)
        }
        collect(content)
        return texts
    }
}
