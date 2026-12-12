import AppKit
import SwiftUI

/// Holds the AppKit view behind a trigger, so the inspector can open from the trigger's frame on screen.
final class LabAnchorBox {
    weak var view: NSView?

    var screenRect: CGRect? {
        guard let view, let window = view.window else { return nil }
        return window.convertToScreen(view.convert(view.bounds, to: nil))
    }
}

struct LabAnchorProbe: NSViewRepresentable {
    let box: LabAnchorBox

    func makeNSView(context: Context) -> NSView {
        let view = LabPassthroughView()
        box.view = view
        return view
    }

    func updateNSView(_ nsView: NSView, context: Context) {
        box.view = nsView
    }
}

final class LabPassthroughView: NSView {
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
}
