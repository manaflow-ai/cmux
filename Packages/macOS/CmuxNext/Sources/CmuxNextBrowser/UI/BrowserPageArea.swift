import AppKit

/// The chrome's page area (`BrowserChromeView.contentContainer`): the shown tab's page fills it. With one chrome per
/// pane (#32909 step B) a tab switch keeps the leaving page there, hidden (`parks`), so the way back moves no window
/// (a Chromium page conceals itself when hidden); a page another pane's chrome took meanwhile is not touched.
@MainActor
struct BrowserPageArea {
    let container: NSView

    /// `page` stops showing: hidden in place when it `parks`, else out of the area.
    func leave(_ page: NSView, parks: Bool) {
        guard page.superview === container else { return }
        if parks { page.isHidden = true } else { page.removeFromSuperview() }
    }

    /// `page` shows, filling the area: unhidden when it is parked here, else added.
    func show(_ page: NSView, below sibling: NSView? = nil) {
        page.isHidden = false
        let hasSibling = sibling != nil && sibling?.superview === container && sibling !== page
        if page.superview === container {
            if hasSibling { container.addSubview(page, positioned: .below, relativeTo: sibling) }
            return
        }
        page.translatesAutoresizingMaskIntoConstraints = false
        if hasSibling {
            container.addSubview(page, positioned: .below, relativeTo: sibling)
        } else {
            container.addSubview(page)
        }
        NSLayoutConstraint.activate([
            page.topAnchor.constraint(equalTo: container.topAnchor),
            page.leadingAnchor.constraint(equalTo: container.leadingAnchor),
            page.trailingAnchor.constraint(equalTo: container.trailingAnchor),
            page.bottomAnchor.constraint(equalTo: container.bottomAnchor),
        ])
    }
}
