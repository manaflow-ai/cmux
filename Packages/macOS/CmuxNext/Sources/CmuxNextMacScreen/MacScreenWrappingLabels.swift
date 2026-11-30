import AppKit

/// The wrapping labels of the page's last build (Leo 2026-11-29: "i seemed to beachball extremely hard on the scren
/// sharing screen like there were so many hosts"). `layoutPage` fits each to its width; walking every row's views to
/// find them, up to four passes a layout, cost the main thread on a fleet of over a hundred hosts.
@MainActor
final class MacScreenWrappingLabels {
    private(set) var labels: [MacScreenText] = []

    /// The build ended with `views` under the page.
    func endBuild(_ views: [NSView]) {
        labels = views.compactMap { ($0 as? MacScreenText).flatMap { $0.wraps ? $0 : nil } }
    }
}
