// Measures the native NSMenu's appear and dismiss on the machine it runs on: the menu window's
// alpha (kCGWindowAlpha) sampled on a background thread every ~1 ms through the window server,
// for these dismiss paths: cancelTracking, Escape, Return on a row (the chosen-row blink), a
// click outside. Also when a submenu opens after the pointer rests on its row and when it closes.
// Build and run on a GUI host: `swiftc -O probe.swift -o probe && ./probe OUT_DIR`.
// Output: OUT_DIR/samples.jsonl, one line per scenario.
import AppKit
import CoreGraphics
import QuartzCore

setvbuf(stdout, nil, _IONBF, 0)
let outDir = CommandLine.arguments.count > 1 ? CommandLine.arguments[1] : "/tmp/menu-probe"
try? FileManager.default.createDirectory(atPath: outDir, withIntermediateDirectories: true)
let pid = getpid()

struct Sample: Encodable { let t: Double; let windows: [Win] }
struct Win: Encodable { let id: UInt32; let alpha: Double; let layer: Int; let x, y, w, h: Double }

final class Sampler: @unchecked Sendable {
    private let lock = NSLock()
    private var samples: [Sample] = []
    private var running = false
    func start() {
        lock.lock(); samples = []; running = true; lock.unlock()
        Thread.detachNewThread { [self] in
            while true {
                lock.lock(); let go = running; lock.unlock()
                if !go { break }
                let t = CACurrentMediaTime()
                let list = (CGWindowListCopyWindowInfo([.optionOnScreenOnly], kCGNullWindowID) as? [[String: Any]]) ?? []
                var wins: [Win] = []
                for w in list where (w[kCGWindowOwnerPID as String] as? Int32) == pid {
                    let layer = w[kCGWindowLayer as String] as? Int ?? 0
                    guard layer > 0 else { continue }
                    let b = w[kCGWindowBounds as String] as? [String: Double] ?? [:]
                    wins.append(Win(id: w[kCGWindowNumber as String] as? UInt32 ?? 0, alpha: w[kCGWindowAlpha as String] as? Double ?? -1,
                                    layer: layer, x: b["X"] ?? 0, y: b["Y"] ?? 0, w: b["Width"] ?? 0, h: b["Height"] ?? 0))
                }
                lock.lock(); samples.append(Sample(t: t, windows: wins)); lock.unlock()
                usleep(500)
            }
        }
    }
    func stop() -> [Sample] { lock.lock(); running = false; let s = samples; lock.unlock(); return s }
}

struct Report: Encodable {
    let scenario: String
    let events: [String: Double]
    let samples: [Sample]
}

final class Probe: NSObject, NSApplicationDelegate, NSMenuDelegate {
    var window: NSWindow!
    let sampler = Sampler()
    var events: [String: Double] = [:]
    var reports: [Report] = []
    var queue: [(String, () -> Void)] = []

    func applicationDidFinishLaunching(_ notification: Notification) {
        window = NSWindow(contentRect: NSRect(x: 200, y: 200, width: 700, height: 600), styleMask: [.titled], backing: .buffered, defer: false)
        window.backgroundColor = NSColor(srgbRed: 1, green: 0, blue: 0, alpha: 1)
        window.title = "menu probe"
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
        dumpAppKit()
        queue = [
            ("cancelTracking", { self.scenario(name: "cancelTracking") { menu in self.mark("dismiss"); menu.cancelTracking() } }),
            ("escape", { self.scenario(name: "escape") { _ in self.mark("dismiss"); self.key(53, "\u{1b}") } }),
            ("returnOnRow", { self.scenario(name: "returnOnRow", pre: { _ in self.key(125, "\u{F701}") }) { _ in self.mark("dismiss"); self.key(36, "\r") } }),
            ("clickOutside", { self.scenario(name: "clickOutside") { _ in self.mark("dismiss"); self.click(at: NSPoint(x: 650, y: 60)) } }),
            ("submenuHover", { self.submenuScenario() }),
            ("cancelWithoutAnimation", { self.scenario(name: "cancelWithoutAnimation") { menu in self.mark("dismiss"); menu.cancelTrackingWithoutAnimation() } }),
        ]
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) { self.next() }
    }

    func dumpAppKit() {
        var lines: [String] = []
        for name in ["NSMenu", "NSMenuItem", "NSContextMenuImpl", "NSMenuTrackingSession", "NSCocoaMenuImpl", "NSPopupMenuWindow", "NSMenuWindowManagerWindow", "_NSPopoverWindow"] {
            guard let cls = NSClassFromString(name) else { lines.append("\(name): (absent)"); continue }
            var count: UInt32 = 0
            var hits: [String] = []
            if let methods = class_copyMethodList(cls, &count) {
                for i in 0..<Int(count) {
                    let sel = NSStringFromSelector(method_getName(methods[i]))
                    let l = sel.lowercased()
                    if l.contains("anim") || l.contains("fade") || l.contains("flash") || l.contains("blink") || l.contains("delay") || l.contains("duration") { hits.append(sel) }
                }
                free(methods)
            }
            lines.append("\(name): \(hits.sorted().joined(separator: " "))")
        }
        let keys = UserDefaults.standard.dictionaryRepresentation().keys.filter { $0.lowercased().contains("menu") }.sorted()
        lines.append("defaults with menu: \(keys.joined(separator: " "))")
        try? lines.joined(separator: "\n").write(toFile: outDir + "/appkit.txt", atomically: true, encoding: .utf8)
    }

    func mark(_ name: String) { events[name] = CACurrentMediaTime() }

    func key(_ code: UInt16, _ chars: String) {
        for type in [NSEvent.EventType.keyDown, .keyUp] {
            if let e = NSEvent.keyEvent(with: type, location: .zero, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                                         windowNumber: 0, context: nil, characters: chars, charactersIgnoringModifiers: chars, isARepeat: false, keyCode: code) {
                NSApp.postEvent(e, atStart: false)
            }
        }
    }

    func click(at point: NSPoint) {
        for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
            if let e = NSEvent.mouseEvent(with: type, location: point, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                                           windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1) {
                NSApp.postEvent(e, atStart: false)
            }
        }
    }

    func makeMenu() -> NSMenu {
        let menu = NSMenu(title: "probe")
        menu.delegate = self
        for title in ["New Workspace in Group", "Move to New Window", "Close All in Group"] {
            let item = NSMenuItem(title: title, action: #selector(chosen(_:)), keyEquivalent: "")
            item.target = self
            menu.addItem(item)
        }
        menu.addItem(.separator())
        let sub = NSMenu(title: "Tools")
        for title in ["Bookmark Manager", "Manage Extensions"] {
            let item = NSMenuItem(title: title, action: #selector(chosen(_:)), keyEquivalent: "")
            item.target = self
            sub.addItem(item)
        }
        let tools = NSMenuItem(title: "Tools", action: nil, keyEquivalent: "")
        tools.submenu = sub
        menu.addItem(tools)
        return menu
    }

    @objc func chosen(_ sender: NSMenuItem) { mark("action") }
    func menuWillOpen(_ menu: NSMenu) { if events["willOpen"] == nil { mark("willOpen") } }
    func menuDidClose(_ menu: NSMenu) { if menu.title == "probe" { mark("didClose") } }

    func scenario(name: String, pre: ((NSMenu) -> Void)? = nil, dismiss: @escaping (NSMenu) -> Void) {
        events = [:]
        let menu = makeMenu()
        sampler.start()
        let t1 = Timer(timeInterval: 0.35, repeats: false) { _ in pre?(menu) }
        let t2 = Timer(timeInterval: 0.7, repeats: false) { _ in dismiss(menu) }
        RunLoop.main.add(t1, forMode: .common)
        RunLoop.main.add(t2, forMode: .common)
        mark("popUp")
        menu.popUp(positioning: nil, at: NSPoint(x: 100, y: 500), in: window.contentView)
        mark("popUpReturned")
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) {
            self.reports.append(Report(scenario: name, events: self.events, samples: self.sampler.stop()))
            self.next()
        }
    }

    func submenuScenario() {
        events = [:]
        let menu = makeMenu()
        sampler.start()
        // Highlight the Tools row by moving the real pointer onto it (no click), then off it.
        let onRow = Timer(timeInterval: 0.4, repeats: false) { _ in
            guard let frame = self.menuFrame() else { self.mark("noMenuFrame"); return }
            // Tools is the last row: about 12 pt above the bottom edge (CG coordinates: y down).
            let p = CGPoint(x: frame.minX + 40, y: frame.maxY - 14)
            self.mark("pointerOnRow")
            self.movePointer(p)
        }
        let offRow = Timer(timeInterval: 1.4, repeats: false) { _ in
            guard let frame = self.menuFrame() else { return }
            self.mark("pointerOffRow")
            self.movePointer(CGPoint(x: frame.minX + 40, y: frame.minY + 12))
        }
        let end = Timer(timeInterval: 2.4, repeats: false) { _ in self.mark("dismiss"); menu.cancelTracking() }
        for t in [onRow, offRow, end] { RunLoop.main.add(t, forMode: .common) }
        mark("popUp")
        menu.popUp(positioning: nil, at: NSPoint(x: 100, y: 500), in: window.contentView)
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) {
            self.reports.append(Report(scenario: "submenuHover", events: self.events, samples: self.sampler.stop()))
            self.next()
        }
    }

    func movePointer(_ p: CGPoint) {
        CGWarpMouseCursorPosition(p)
        if let e = CGEvent(mouseEventSource: nil, mouseType: .mouseMoved, mouseCursorPosition: p, mouseButton: .left) { e.post(tap: .cghidEventTap) }
    }

    func menuFrame() -> CGRect? {
        let list = (CGWindowListCopyWindowInfo([.optionOnScreenOnly], kCGNullWindowID) as? [[String: Any]]) ?? []
        for w in list where (w[kCGWindowOwnerPID as String] as? Int32) == pid && (w[kCGWindowLayer as String] as? Int ?? 0) > 0 {
            let b = w[kCGWindowBounds as String] as? [String: Double] ?? [:]
            return CGRect(x: b["X"] ?? 0, y: b["Y"] ?? 0, width: b["Width"] ?? 0, height: b["Height"] ?? 0)
        }
        return nil
    }

    func next() {
        guard !queue.isEmpty else {
            let enc = JSONEncoder()
            let lines = reports.compactMap { try? enc.encode($0) }.map { String(decoding: $0, as: UTF8.self) }
            try? lines.joined(separator: "\n").write(toFile: outDir + "/samples.jsonl", atomically: true, encoding: .utf8)
            print("done \(reports.count) scenarios -> \(outDir)")
            NSApp.terminate(nil)
            return
        }
        let (name, run) = queue.removeFirst()
        print("scenario \(name)")
        run()
    }
}

let app = NSApplication.shared
app.setActivationPolicy(.regular)
let probe = Probe()
app.delegate = probe
app.run()
