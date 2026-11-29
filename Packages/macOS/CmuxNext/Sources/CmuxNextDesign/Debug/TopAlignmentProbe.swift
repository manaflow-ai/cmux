public import AppKit
import CmuxNextDesignTokens

/// A view that reports frames for `debug.top_alignment` (the window top's shared lines, Leo
/// 2026-11-07: "align the top bit of the sidebar with the tabs/vice versa, and likewise the top of
/// the sidebar with the subsequent elements below"). Each frame is in the view's own coordinates;
/// the probe converts them.
@MainActor
public protocol TopAlignmentReporting: NSView {
    /// What the view is (`tabs`, `sidebar`): the probe keeps the topmost, then leftmost, of each kind.
    var topAlignmentKind: String { get }
    /// Named frames in this view's coordinates; a zero-width frame names an x line.
    func topAlignmentFrames() -> [String: CGRect]
}

/// `debug.top_alignment`: a window's top-row and sidebar-column frames in window points from the
/// top-left, rounded to 0.01, short enough for one tour step's output: the traffic lights, the
/// toolbar band's buttons (by accessibility identifier) and each ``TopAlignmentReporting`` kind.
@MainActor
public struct TopAlignmentProbe {
    public let window: NSWindow

    public init(window: NSWindow) { self.window = window }

    /// The report as a JSONSerialization graph. The probe reads the visible views' frames; which button and
    /// which reporter of each kind the report keeps, and the rounding, are cmux-design-core's
    /// `window.topAlignment` (`src/window/diagnostics.rs`).
    public func report() -> [String: Any] {
        guard let content = window.contentView else { return [:] }
        let height = content.bounds.height
        func topLeft(_ rect: CGRect, in view: NSView) -> Request.Rect {
            let inWindow = view.convert(rect, to: nil)
            return Request.Rect(CGRect(x: inWindow.minX, y: height - inWindow.maxY, width: inWindow.width, height: inWindow.height))
        }
        var views: [Request.View] = []
        var pending: [NSView] = [content]
        while let view = pending.popLast() {
            guard !view.isHidden, view.alphaValue > 0 else { continue }
            let identifier = view.accessibilityIdentifier()
            let reporter = view as? any TopAlignmentReporting
            if !identifier.isEmpty || reporter != nil {
                let frames = reporter.map { reporter in reporter.topAlignmentFrames().mapValues { topLeft($0, in: reporter) } }
                views.append(Request.View(identifier: identifier.isEmpty ? nil : identifier, bounds: topLeft(view.bounds, in: view),
                                          kind: reporter?.topAlignmentKind, frames: frames ?? [:]))
            }
            pending.append(contentsOf: view.subviews)
        }
        let request = Request(scale: Double(window.backingScaleFactor), window: .init(window.frame), height: height,
                              lights: WindowTitlebar.trafficLightsFrame(in: window).map(Request.Rect.init), views: views)
        guard let body = try? JSONEncoder().encode(request), let reply = DesignCore().raw("window.topAlignment", body),
              let object = try? JSONSerialization.jsonObject(with: reply) as? [String: Any] else { return [:] }
        return object
    }

    /// `window.topAlignment`'s request.
    nonisolated struct Request: Encodable, Sendable {
        nonisolated struct Rect: Encodable, Sendable {
            var x, y, width, height: Double

            init(_ rect: CGRect) {
                (x, y, width, height) = (rect.origin.x, rect.origin.y, rect.size.width, rect.size.height)
            }
        }

        nonisolated struct View: Encodable, Sendable {
            var identifier: String?
            var bounds: Rect
            var kind: String?
            var frames: [String: Rect]
        }

        var scale: Double
        var window: Rect
        var height: Double
        var lights: Rect?
        var views: [View]
    }
}
