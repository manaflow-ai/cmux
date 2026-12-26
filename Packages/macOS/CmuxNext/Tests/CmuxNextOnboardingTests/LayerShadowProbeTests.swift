import AppKit
@testable import CmuxNextOnboarding
import QuartzCore
import Testing

/// Probe, never merged: when does AppKit drop a shadow that was set straight on a view's layer?
@MainActor @Suite(.serialized) struct LayerShadowProbeTests {
    private func dress(_ view: NSView) {
        view.wantsLayer = true
        view.layer?.shadowColor = NSColor.black.cgColor
        view.layer?.shadowOpacity = 0.5
        view.layer?.shadowRadius = 9
        view.layer?.shadowOffset = CGSize(width: 0, height: -5)
    }

    private func say(_ name: String, _ step: String, _ view: NSView) {
        let l = view.layer
        print("PROBE shadow \(name) | \(step): opacity=\(l?.shadowOpacity ?? -1) radius=\(l?.shadowRadius ?? -1) offset=\(l?.shadowOffset ?? .zero) view.shadow=\(view.shadow != nil)")
    }

    private func run(_ name: String, onScreen: Bool, _ make: (NSView) -> NSView) {
        let window = NSWindow(contentRect: NSRect(x: 100, y: 100, width: 300, height: 200), styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        let root = NSView(frame: NSRect(x: 0, y: 0, width: 300, height: 200))
        root.wantsLayer = true
        window.contentView = root
        if onScreen { window.orderFrontRegardless() }
        defer { window.close() }
        let label = "\(name) onScreen=\(onScreen)"
        let view = make(root)
        say(label, "made", view)
        root.layoutSubtreeIfNeeded(); say(label, "laid out", view)
        CATransaction.flush(); say(label, "committed", view)
        view.needsDisplay = true; window.displayIfNeeded(); CATransaction.flush(); say(label, "drawn again", view)
        view.frame.size.width += 10; CATransaction.flush(); say(label, "resized", view)
        view.layer?.shadowOpacity = 0.5; CATransaction.flush(); say(label, "set again while shown", view)
        view.needsLayout = true; root.layoutSubtreeIfNeeded(); window.displayIfNeeded(); CATransaction.flush(); say(label, "set again, next pass", view)
    }

    @Test func plainViews() {
        for onScreen in [false, true] {
            run("dressed before it is added", onScreen: onScreen) { root in
                let v = NSView(frame: NSRect(x: 20, y: 20, width: 80, height: 40)); dress(v); root.addSubview(v); return v
            }
            run("dressed after it is added", onScreen: onScreen) { root in
                let v = NSView(frame: NSRect(x: 20, y: 20, width: 80, height: 40)); root.addSubview(v); dress(v); return v
            }
            run("empty NSShadow first, then dressed", onScreen: onScreen) { root in
                let v = NSView(frame: NSRect(x: 20, y: 20, width: 80, height: 40)); v.wantsLayer = true; v.shadow = NSShadow(); dress(v); root.addSubview(v); return v
            }
            run("full NSShadow", onScreen: onScreen) { root in
                let v = NSView(frame: NSRect(x: 20, y: 20, width: 80, height: 40)); v.wantsLayer = true
                let s = NSShadow(); s.shadowColor = NSColor.black.withAlphaComponent(0.5); s.shadowBlurRadius = 18; s.shadowOffset = NSSize(width: 0, height: -5)
                v.shadow = s; root.addSubview(v); return v
            }
            run("onboarding key pill", onScreen: onScreen) { root in
                let hud = KeystrokeHUDNSView(frame: NSRect(x: 0, y: 0, width: 300, height: 100)); root.addSubview(hud)
                hud.setContent(keys: "K", label: "New tab"); return hud.pill
            }
        }
    }
}
