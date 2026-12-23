import AppKit
@testable import CmuxRemoteLayerKit
@testable import CmuxRemoteLayerWire
import SwiftUI
import Testing

/// Scratch only. Prints what happens; the log is read by hand.
@MainActor @Suite("Scratch menu clash", .serialized)
struct MenuClashScratchTests {
    typealias Host = RemoteLayerAccessibilityHostTests
    enum During: String, CaseIterable { case nothing, pressBefore, appKitPress, swiftUIPress }
    struct Save: View { var body: some View { Button("Save") {} } }

    /// What `NSApplication.run()` does, for a while: a stop of the main run loop ends one wait for an event, not the process.
    private func runApp(for seconds: Double, orUntil done: () -> Bool = { false }) {
        let end = Date(timeIntervalSinceNow: seconds)
        while Date.now < end, !done() {
            if let event = NSApp.nextEvent(matching: .any, until: Date(timeIntervalSinceNow: 0.02), inMode: .default, dequeue: true) { NSApp.sendEvent(event) }
        }
    }

    private func press(_ element: NSObject) { _ = element.perform(NSSelectorFromString("accessibilityPerformPress")) }

    /// The open-menu test's own steps, with a press of a control of another window at a chosen time.
    @Test(arguments: During.allCases, 0..<5) func theOpenMenuTest(_ during: During, _ round: Int) async throws {
        let content = NSView(), pane = try Host.Pane(content)
        defer { pane.close() }
        let other = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 200, height: 100), styleMask: [.borderless], backing: .buffered, defer: false)
        other.isReleasedWhenClosed = false
        let push = NSButton(title: "Push", target: nil, action: nil), hosted = NSHostingView(rootView: Save())
        push.frame = NSRect(x: 0, y: 0, width: 80, height: 30)
        hosted.frame = NSRect(x: 0, y: 40, width: 80, height: 40)
        other.contentView?.addSubview(push)
        other.contentView?.addSubview(hosted)
        defer { other.close() }
        other.alphaValue = 0
        other.ignoresMouseEvents = true
        other.orderBack(nil)
        var loops: [Bool] = []
        let watcher = RemoteLayerTrackingLoops { loops.append($0) }
        defer { withExtendedLifetime(watcher) {} }
        try await pane.until { pane.surface != nil }
        let surface = try #require(pane.surface)
        func shows(_ title: String) -> Bool {
            pane.messages.contains { if case .surface(_, .accessibilityTree(let tree)) = $0 { tree.nodes.contains { $0.label == title } } else { false } }
        }
        func add(_ title: String) { content.addSubview(NSButton(title: title, target: nil, action: nil)); surface.contentChanged() }
        if during == .pressBefore { press(push.cell!); runApp(for: 0.3) }
        surface.input.tracking = true
        add("first item")
        try await pane.until { shows("first item") }
        try pane.offer()
        try await pane.until { !pane.elements.isEmpty }
        add("second item")
        runApp(for: 0.1)
        if during == .appKitPress { press(push.cell!) }
        if during == .swiftUIPress { for child in hosted.accessibilityChildren() ?? [] { if let child = child as? NSObject, child.responds(to: NSSelectorFromString("accessibilityPerformPress")) { press(child) } } }
        runApp(for: 0.3)
        print("CLASH \(during.rawValue) round \(round): menu flag \(surface.input.tracking), item sent \(shows("second item")), real loops seen \(loops)")
    }

    @MainActor final class Watch: NSObject, NSMenuDelegate {
        let menu = NSMenu()
        var open = false, log: [String] = []
        let start = ContinuousClock.now
        func note(_ text: String) { log.append("\(Int(start.duration(to: .now) / .milliseconds(1))) ms \(text)") }
        func menuWillOpen(_ menu: NSMenu) { open = true; note("menu opens") }
        func menuDidClose(_ menu: NSMenu) { open = false; note("menu closes") }
    }

    enum Act: String, CaseIterable { case nothing, appKitPress, swiftUIPress, focusField }

    /// A real menu of the helper is open, and an assistive app presses another control, or focuses a field.
    @Test(arguments: Act.allCases, 0..<3) func aRealMenu(_ act: Act, _ round: Int) async throws {
        let content = NSView(frame: NSRect(x: 0, y: 0, width: 300, height: 200)), pane = try Host.Pane(content), watch = Watch()
        defer { pane.close() }
        let push = NSButton(checkboxWithTitle: "Push", target: nil, action: nil), hosted = NSHostingView(rootView: Save()), field = NSTextField(string: "")
        push.frame = NSRect(x: 0, y: 0, width: 80, height: 30)
        hosted.frame = NSRect(x: 0, y: 40, width: 80, height: 40)
        field.frame = NSRect(x: 100, y: 0, width: 100, height: 24)
        for view in [push, hosted, field] { content.addSubview(view) }
        try await pane.until { pane.surface != nil }
        let surface = try #require(pane.surface)
        try pane.offer()
        try await pane.until { !pane.elements.isEmpty }
        watch.menu.delegate = watch
        for title in ["One", "Two", "Three"] { watch.menu.addItem(withTitle: title, action: nil, keyEquivalent: "") }
        func trees() -> Int { pane.messages.filter { if case .surface(_, .accessibilityTree) = $0 { true } else { false } }.count }
        var last: Bool?, sent = 0, falseWhileOpen = 0, samples = 0
        surface.window.orderBack(nil)
        let sampler = Timer(timeInterval: 0.002, repeats: true) { _ in MainActor.assumeIsolated {
            if watch.open { samples += 1; if !surface.input.tracking { falseWhileOpen += 1 } }
            if surface.input.tracking != last { last = surface.input.tracking; watch.note("helper believes a menu is open: \(surface.input.tracking)") }
            if trees() != sent { sent = trees(); watch.note("tree sent, menu open \(watch.open)") }
        } }
        RunLoop.main.add(sampler, forMode: .common)
        let actor = Timer(timeInterval: 0.6, repeats: false) { _ in MainActor.assumeIsolated {
            watch.note("act \(act.rawValue), menu open \(watch.open)")
            switch act {
            case .nothing: break
            case .appKitPress: press(push.cell!)
            case .swiftUIPress: for child in hosted.accessibilityChildren() ?? [] { if let child = child as? NSObject, child.responds(to: NSSelectorFromString("accessibilityPerformPress")) { press(child) } }
            case .focusField:
                let kind = NSClassFromString("NSAccessibilityAttributeAccessorInfo") as! NSObject.Type, accessor = kind.init()
                accessor.perform(NSSelectorFromString("setAttribute:"), with: "AXFocused")
                let name = NSSelectorFromString("setSetter:")
                unsafeBitCast(accessor.method(for: name)!, to: (@convention(c) (NSObject, Selector, Selector) -> Void).self)(accessor, name, #selector(NSAccessibilityProtocol.setAccessibilityFocused(_:)))
                accessor.perform(#selector(RemoteLayerAttributeAccessorMethods.setAttributeValue(for:withValue:)), with: field.cell, with: true)
            }
            watch.note("act done, menu open \(watch.open), items \(watch.menu.accessibilityChildren()?.count ?? -1), checkbox \(push.state.rawValue)")
        } }
        RunLoop.main.add(actor, forMode: .common)
        let closer = Timer(timeInterval: 1.8, repeats: false) { _ in MainActor.assumeIsolated { watch.note("asked to close"); watch.menu.cancelTracking() } }
        RunLoop.main.add(closer, forMode: .common)
        var closed = false
        RunLoop.main.perform(inModes: [.default]) { MainActor.assumeIsolated { _ = watch.menu.popUp(positioning: nil, at: NSPoint(x: 10, y: 10), in: content); watch.note("popUp returned"); closed = true } }
        runApp(for: 4) { closed }
        runApp(for: 0.4)
        sampler.invalidate(); actor.invalidate(); closer.invalidate()
        print("MENU \(act.rawValue) round \(round): believed closed in \(falseWhileOpen) of \(samples) samples while open; at the end \(surface.input.tracking); focus asked \(pane.focusAsked)\n   " + watch.log.joined(separator: "\n   "))
    }

    @Test func theApplicationsClass() { print("NSAPP class \(object_getClass(NSApp).map(NSStringFromClass) ?? "?") observed \(NSApp.observationInfo != nil)") }
}
