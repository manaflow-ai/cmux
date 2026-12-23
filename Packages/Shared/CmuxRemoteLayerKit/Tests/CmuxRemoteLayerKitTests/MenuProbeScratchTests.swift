// Scratch only: a helper in NSApplication's own loop, with cmux's end of the socket beside it. Its menu is open while an
// assistive app presses another control or focuses a field; says what the SDK believes and what cmux is told.
import AppKit
@testable import CmuxRemoteLayerKit
@testable import CmuxRemoteLayerWire
import SwiftUI
import Testing

@MainActor final class MenuProbe: NSObject, NSMenuDelegate {
    struct Save: View { let hit: () -> Void; var body: some View { Button("Save", action: hit) } }
    enum Act: String, CaseIterable { case nothing, appKitPress, swiftUIPress, focusField, focusFieldAnswered }
    let push = NSButton(checkboxWithTitle: "Push", target: nil, action: nil), first = NSTextField(string: ""), second = NSTextField(string: "")
    let content = NSView(frame: NSRect(x: 0, y: 0, width: 300, height: 200)), menu = NSMenu()
    var hosted: NSView!, helper: RemoteLayerHelper!, host: RemoteLayerMainChannel?, saves = 0
    var own: NSWindow?, returned: [Bool] = [], answers = false, seq: UInt64 = 0, pressed = 0, open = false, log: [String] = [], start = ContinuousClock.now, last: Bool?, samples = 0, wrong = 0, offered = false, asked = 0
    func note(_ text: String) { log.append("\(Int(start.duration(to: .now) / .milliseconds(1))) ms \(text)") }
    func menuWillOpen(_ menu: NSMenu) { open = true; note("menu opens") }
    func menuDidClose(_ menu: NSMenu) { open = false; note("menu closes") }
    var surface: RemoteLayerSurface? { helper?.surfaces["a"] }

    func hear(_ message: RemoteLayerMessage) {
        guard case .surface(_, let inner) = message else { return }
        switch inner {
        case .accessibilityElement: offered = true
        case .accessibilityFocus: asked += 1; note("asks for cmux's keyboard")
            if answers {  // as cmux does, with the person's (or the tool's) first keys right behind
                host?.send(.surface(id: "a", message: .activation(.init(active: true))))
                host?.send(.surface(id: "a", message: .focus(.init(focused: true))))
                key("x", 7); key("\u{F701}", 125)
            }
        case .accessibilityTree(let tree): note("tree sent, \(tree.nodes.count) nodes, menu open \(open)")
        case .textState(let state): note("text state sent, takes text \(state.accepts), menu open \(open)")
        default: break
        }
    }

    func key(_ text: String, _ code: UInt16) {
        for kind in [RemoteLayerMessage.KeyKind.down, .up] {
            seq += 1
            if let own {  // the person's key, as the window server would queue it
                if let event = NSEvent.keyEvent(with: kind == .down ? .keyDown : .keyUp, location: .zero, modifierFlags: code == 125 ? [.function, .numericPad] : [], timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: own.windowNumber, context: nil, characters: text, charactersIgnoringModifiers: text, isARepeat: false, keyCode: code) { NSApp.postEvent(event, atStart: false) }
                continue
            }
            host?.send(.surface(id: "a", message: .key(.init(seq: seq, kind: kind, keyCode: code, characters: text, charactersIgnoringModifiers: text))))
        }
    }

    /// SwiftUI's elements at any depth: the ones that can be pressed.
    func pressable(_ element: NSObject, _ depth: Int = 0) -> [NSObject] {
        let children = (element.perform(NSSelectorFromString("accessibilityChildren"))?.takeUnretainedValue() as? [NSObject]) ?? []
        return depth > 8 ? [] : children.flatMap { child in
            let role = child.responds(to: NSSelectorFromString("accessibilityRole")) ? child.perform(NSSelectorFromString("accessibilityRole"))?.takeUnretainedValue() as? String : nil
            return (role == "AXButton" ? [child] : []) + pressable(child, depth + 1)
        }
    }

    var shown: NSWindow? { own ?? surface?.window }

    func connect() {
        if own == nil { RemoteLayerApplication.adopt(.shared) }
        hosted = NSHostingView(rootView: Save { [weak self] in self?.saves += 1 })
        push.frame = NSRect(x: 0, y: 0, width: 80, height: 30)
        hosted.frame = NSRect(x: 0, y: 40, width: 80, height: 40)
        first.frame = NSRect(x: 100, y: 0, width: 100, height: 24)
        second.frame = NSRect(x: 100, y: 40, width: 100, height: 24)
        for view in [push, hosted!, first, second] { content.addSubview(view) }
        for title in ["One", "Two", "Three"] { menu.addItem(withTitle: title, action: nil, keyEquivalent: "") }
        menu.delegate = self
        if let own { own.contentView?.addSubview(content); return }
        let content = content
        helper = RemoteLayerHelper(name: "probe") { _, _ in RemoteLayerSurface(view: content) }
        var pair: [Int32] = [-1, -1]
        guard socketpair(AF_UNIX, SOCK_STREAM, 0, &pair) == 0 else { exit(3) }
        host = RemoteLayerMainChannel(fd: pair[1], label: "probe-host", onMessage: { [weak self] in self?.hear($0) }, onClose: { _ in })
        helper.connect(fd: pair[0], exitWhenClosed: false)
        let rect = RemoteLayerMessage.Geometry(width: 300, height: 200, screenX: 100, screenY: 100, scale: 2)
        let look = RemoteLayerMessage.Appearance(dark: true, background: "#111111", foreground: "#eeeeee", accent: "#aa1177")
        host?.send(.hello(.init(version: 1, geometry: rect, appearance: look, focused: false, active: false)))
        host?.send(.surfaceOpen(.init(id: "a", geometry: rect, appearance: look, focus: .init(focused: false), args: [])))
    }

    func act(_ act: Act) {
        let press = NSSelectorFromString("accessibilityPerformPress")
        switch act {
        case .nothing: break
        case .appKitPress: _ = push.cell?.perform(press)
        case .swiftUIPress:
for button in pressable(hosted) {
                pressed += 1
                returned.append(unsafeBitCast(button.method(for: press)!, to: (@convention(c) (NSObject, Selector) -> Bool).self)(button, press))
            }
        case .focusField, .focusFieldAnswered:
            guard let kind = NSClassFromString("NSAccessibilityAttributeAccessorInfo") as? NSObject.Type else { return }
            let accessor = kind.init(), name = NSSelectorFromString("setSetter:")
            accessor.perform(NSSelectorFromString("setAttribute:"), with: "AXFocused")
            unsafeBitCast(accessor.method(for: name)!, to: (@convention(c) (NSObject, Selector, Selector) -> Void).self)(accessor, name, #selector(NSAccessibilityProtocol.setAccessibilityFocused(_:)))
            accessor.perform(#selector(RemoteLayerAttributeAccessorMethods.setAttributeValue(for:withValue:)), with: second.cell, with: true)
            if own != nil, act == .focusFieldAnswered { key("x", 7); key("\u{F701}", 125) }
        }
    }

    func later(_ seconds: Double, _ body: @escaping @MainActor () -> Void) {
        RunLoop.main.add(Timer(timeInterval: seconds, repeats: false) { _ in MainActor.assumeIsolated { body() } }, forMode: .common)
    }

    func run(_ rest: [(Act, Bool, Bool, Int)]) {
        guard let (act, keyboard, withMenu, round) = rest.first else { print("PROBE done"); fflush(nil); exit(0) }
        host?.send(.surface(id: "a", message: .focus(.init(focused: keyboard))))
        host?.send(.surface(id: "a", message: .activation(.init(active: keyboard))))
        later(0.4) { [self] in
            shown?.makeFirstResponder(first)
            later(0.4) { [self] in
                (log, samples, wrong, last, start, asked) = ([], 0, 0, nil, .now, 0)
                let before = (push.state, saves)
                (first.stringValue, second.stringValue, pressed, answers) = ("", "", 0, act == .focusFieldAnswered)
                returned = []
                sampler = Timer(timeInterval: 0.002, repeats: true) { [weak self] _ in MainActor.assumeIsolated {
                    guard let self, let surface = self.surface else { return }
                    if self.open { self.samples += 1; if !surface.input.tracking { self.wrong += 1 } }
                    if surface.input.tracking != self.last { self.last = surface.input.tracking; self.note("SDK believes a menu is open: \(surface.input.tracking)") }
                } }
                RunLoop.main.add(sampler!, forMode: .common)
                later(0.6) { [self] in
                    note("ACT \(act.rawValue), menu open \(open)")
                    self.act(act)
                    note("act done, menu open \(open), items \(menu.accessibilityChildren()?.count ?? -1), checkbox changed \(push.state != before.0), saved \(saves - before.1)")
                }
                later(1.6) { [self] in
                    let editor = shown?.firstResponder as? NSTextView
                    note("LATER menu open \(open), items \(menu.accessibilityChildren()?.count ?? -1), highlighted \(menu.highlightedItem?.title ?? "none"), checkbox changed \(push.state != before.0), SwiftUI buttons pressed \(pressed) said \(returned) saved \(saves - before.1), second field has the focus \(editor != nil && editor === second.currentEditor()), its text '\(second.currentEditor()?.string ?? second.stringValue)'")
                }
                later(2.0) { [self] in note("asked to close"); menu.cancelTracking() }
                RunLoop.main.perform(inModes: [.default]) { MainActor.assumeIsolated { [self] in
                    if withMenu { _ = menu.popUp(positioning: nil, at: NSPoint(x: 10, y: 10), in: content); note("popUp returned") }
                    later(withMenu ? 0.5 : 2.3) { [self] in
                        sampler?.invalidate()
                        print("PROBE \(own == nil ? "pane" : "own window") \(act.rawValue) keyboard \(keyboard) menu \(withMenu) round \(round): wrong in \(wrong) of \(samples) samples while open; at the end \(surface?.input.tracking ?? false)\n   " + log.joined(separator: "\n   "))
                        run(Array(rest.dropFirst()))
                    }
                } }
            }
        }
    }

    func begin() {
        connect()
        later(0.5) { [self] in
            if own != nil {
                run((0..<3).flatMap { round in [true, false].flatMap { menu in Act.allCases.map { ($0, true, menu, round) } } })
                return
            }
            guard surface != nil else { print("PROBE no surface"); exit(4) }
            surface?.window.orderBack(nil)
            let pane = NSView(frame: NSRect(x: 0, y: 0, width: 300, height: 300))
            let window = NSWindow(contentRect: pane.frame, styleMask: [.borderless], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.alphaValue = 0
            window.contentView?.addSubview(pane)
            keep = window
            guard let parent = RemoteLayerRemoteElement.token(for: pane), let own = RemoteLayerRemoteElement.token(for: window) else { exit(5) }
            host?.send(.surface(id: "a", message: .accessibilityHost(.init(parent: parent, window: own, windowNumber: window.windowNumber))))
            later(0.5) { [self] in
                print("PROBE offered \(offered)")
                run((0..<2).flatMap { round in [false, true].flatMap { keyboard in [true, false].flatMap { menu in Act.allCases.map { ($0, keyboard, menu, round) } } } })
            }
        }
    }
    var keep: NSWindow?, sampler: Timer?
}

@MainActor @Suite("Scratch menu probe") struct MenuProbeScratchTests {
    /// Runs on the application's own loop, as a helper does, and ends the process there: read the log, not the result.
    @Test func theProbe() async throws {
        let app = RemoteLayerApplication.shared, probe = MenuProbe()
        app.setActivationPolicy(.accessory)
        RunLoop.main.perform(inModes: [.default]) { MainActor.assumeIsolated {
            probe.begin()
            app.run()
            print("PROBE run() returned")
        } }
        try await Task.sleep(for: .seconds(400))
        withExtendedLifetime(probe) {}
    }
}

@MainActor @Suite("Scratch own window probe") struct OwnWindowProbeScratchTests {
    /// The same views, menu and requests in an app of its own: a plain application and window, none of the SDK.
    @Test func theProbe() async throws {
        let app = NSApplication.shared, probe = MenuProbe()
        app.setActivationPolicy(.accessory)
        RunLoop.main.perform(inModes: [.default]) { MainActor.assumeIsolated {
            let window = NSWindow(contentRect: NSRect(x: 100, y: 100, width: 300, height: 200), styleMask: [.borderless], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.orderFrontRegardless()
            probe.own = window
            print("PROBE own window, application \(NSStringFromClass(object_getClass(NSApp)!))")
            probe.begin()
            app.run()
        } }
        try await Task.sleep(for: .seconds(400))
        withExtendedLifetime(probe) {}
    }
}
