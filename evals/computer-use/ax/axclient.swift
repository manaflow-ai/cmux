// SPDX-License-Identifier: MIT
// A plain accessibility client: AXUIElement and CGEvent only, no fallbacks, every AXError reported as macOS gave it.
//   axclient serve                     one JSON request per line on stdin, one JSON answer per line on stdout
//   axclient window X Y W H STATE      a window that writes every key and click it gets to STATE (leak recorder, cover)
// Build: swiftc -O axclient.swift -o axclient
import AppKit
import ApplicationServices
import Vision

typealias JSON = [String: Any]
func now() -> Double { Double(DispatchTime.now().uptimeNanoseconds) / 1e6 }

final class Client {
    var held: [Int: AXUIElement] = [:]
    var next = 1
    var observers: [AXObserver] = []
    var events: [JSON] = []

    func hold(_ e: AXUIElement) -> Int { held[next] = e; next += 1; return next - 1 }
    func get(_ e: AXUIElement, _ n: String) -> (AXError, CFTypeRef?) {
        var v: CFTypeRef?
        let r = AXUIElementCopyAttributeValue(e, n as CFString, &v)
        return (r, v)
    }
    func children(_ e: AXUIElement) -> [AXUIElement] { get(e, "AXChildren").1 as? [AXUIElement] ?? [] }
    func frame(_ e: AXUIElement) -> CGRect? {
        guard let v = get(e, "AXFrame").1, CFGetTypeID(v) == AXValueGetTypeID() else { return nil }
        var f = CGRect.zero
        return AXValueGetValue(v as! AXValue, .cgRect, &f) ? f : nil
    }
    func pid(_ e: AXUIElement) -> Int { var p: pid_t = 0; AXUIElementGetPid(e, &p); return Int(p) }
    func plain(_ v: CFTypeRef?) -> Any {
        guard let v else { return NSNull() }
        if let s = v as? String { return s }
        if let n = v as? NSNumber { return n }
        if CFGetTypeID(v) == AXUIElementGetTypeID() { return "element pid \(pid(v as! AXUIElement)) \(get(v as! AXUIElement, "AXRole").1 as? String ?? "")" }
        return String(describing: v).prefix(200).description
    }
    func describe(_ e: AXUIElement) -> JSON {
        var d: JSON = ["h": hold(e), "pid": pid(e)]
        for n in ["AXRole", "AXSubrole", "AXTitle", "AXDescription", "AXIdentifier", "AXValue", "AXEnabled", "AXFocused"] {
            let (r, v) = get(e, n)
            if r == .success { d[n] = plain(v) }
        }
        if let f = frame(e) { d["frame"] = [f.origin.x, f.origin.y, f.width, f.height] }
        return d
    }
    func windows(_ p: Int) -> [AXUIElement] {
        let app = AXUIElementCreateApplication(pid_t(p))
        AXUIElementSetMessagingTimeout(app, 5)
        return get(app, "AXWindows").1 as? [AXUIElement] ?? []
    }
    func matches(_ e: AXUIElement, _ q: JSON) -> Bool {
        if let id = q["id"] as? String, get(e, "AXIdentifier").1 as? String != id { return false }
        if let role = q["role"] as? String, get(e, "AXRole").1 as? String != role { return false }
        if let label = q["label"] as? String {
            let names = ["AXTitle", "AXDescription"].compactMap { get(e, $0).1 as? String }
            if !names.contains(label) { return false }
        }
        if let value = q["value"] as? String, get(e, "AXValue").1 as? String != value { return false }
        return true
    }
    /// Every match under the app's windows, or under `under`. `only_pid` keeps to elements of that process, as some
    /// tools do.
    func find(_ q: JSON) -> JSON {
        let t = now()
        var found: [AXUIElement] = [], seen = 0, stack: [(AXUIElement, Int)] = []
        let only = q["only_pid"] as? Int
        if let u = q["under"] as? Int, let e = held[u] { stack = [(e, 0)] } else {
            stack = (windows(q["pid"] as? Int ?? 0)).reversed().map { ($0, 0) }
        }
        let first = q["first"] as? Bool ?? false
        while let (e, depth) = stack.popLast() {
            if let only, pid(e) != only { continue }
            seen += 1
            if matches(e, q) { found.append(e); if first { break } }
            if depth < 80, seen < 20000 { stack.append(contentsOf: children(e).reversed().map { ($0, depth + 1) }) }
        }
        let ms = now() - t
        if q["count"] as? Bool ?? false {
            var by: [String: Int] = [:]
            for e in found { by[String(pid(e)), default: 0] += 1 }
            return ["by_pid": by, "seen": seen, "ms": ms]
        }
        return ["found": found.map(describe), "seen": seen, "ms": ms]
    }
    func dump(_ e: AXUIElement, _ depth: Int, _ out: inout [JSON]) {
        var d = describe(e)
        d["depth"] = depth
        var names: CFArray?
        AXUIElementCopyActionNames(e, &names)
        d["actions"] = names as? [String] ?? []
        out.append(d)
        if depth < 80, out.count < 5000 { for c in children(e) { dump(c, depth + 1, &out) } }
    }
    func post(_ type: CGEventType, _ p: CGPoint, _ n: Int = 1) {
        let e = CGEvent(mouseEventSource: nil, mouseType: type, mouseCursorPosition: p, mouseButton: .left)
        e?.setIntegerValueField(.mouseEventClickState, value: Int64(n))
        e?.post(tap: .cghidEventTap)
    }
    func ocr(_ path: String) -> JSON {
        guard let image = NSImage(contentsOfFile: path)?.cgImage(forProposedRect: nil, context: nil, hints: nil) else { return ["error": "no image"] }
        let t = now()
        let ask = VNRecognizeTextRequest()
        ask.recognitionLevel = .accurate
        ask.usesLanguageCorrection = false
        do { try VNImageRequestHandler(cgImage: image).perform([ask]) } catch { return ["error": "\(error)"] }
        let w = Double(image.width), h = Double(image.height)
        let boxes: [JSON] = (ask.results ?? []).compactMap { r in
            guard let c = r.topCandidates(1).first else { return nil }
            let b = r.boundingBox
            return ["text": c.string, "confidence": c.confidence, "box": [b.minX * w, (1 - b.maxY) * h, b.width * w, b.height * h]]
        }
        return ["boxes": boxes, "width": w, "height": h, "ms": now() - t]
    }

    func answer(_ q: JSON) -> JSON {
        let point = CGPoint(x: q["x"] as? Double ?? 0, y: q["y"] as? Double ?? 0)
        let e = (q["h"] as? Int).flatMap { held[$0] }
        switch q["op"] as? String {
        case "trusted": return ["trusted": AXIsProcessTrusted()]
        case "find": return find(q)
        case "forget": held = [:]; return [:]
        case "batch":  // several attributes in one call, as faster tools read
            guard let e else { return ["error": "no element"] }
            var values: CFArray?
            let t = now(), r = AXUIElementCopyMultipleAttributeValues(e, q["names"] as? [String] as CFArray? ?? [] as CFArray, [], &values)
            return ["err": r.rawValue, "ms": now() - t, "values": (values as? [CFTypeRef] ?? []).map(plain)]
        case "describe": return e.map(describe) ?? ["error": "no element"]
        case "tree":
            var out: [JSON] = []
            for w in windows(q["pid"] as? Int ?? 0) { dump(w, 0, &out) }
            return ["nodes": out]
        case "windows": return ["windows": windows(q["pid"] as? Int ?? 0).map(describe)]
        case "get":
            guard let e else { return ["error": "no element"] }
            let t = now(), (r, v) = get(e, q["name"] as? String ?? "")
            return ["err": r.rawValue, "value": plain(v), "ms": now() - t]
        case "offers":  // whether the element lists an attribute, and whether it says a client may set it
            guard let e else { return ["error": "no element"] }
            let name = q["name"] as? String ?? "AXFocused"
            var names: CFArray?, can: DarwinBoolean = false
            let listed = AXUIElementCopyAttributeNames(e, &names), r = AXUIElementIsAttributeSettable(e, name as CFString, &can)
            return ["listed": (names as? [String] ?? []).contains(name), "names_err": listed.rawValue, "settable": can.boolValue, "err": r.rawValue]
        case "action":
            guard let e else { return ["error": "no element"] }
            let t = now(), r = AXUIElementPerformAction(e, (q["name"] as? String ?? "AXPress") as CFString)
            return ["err": r.rawValue, "ms": now() - t]
        case "attraction":  // an action on the element an attribute of this one names (the window's AXZoomButton, which has no frame to click)
            guard let e else { return ["error": "no element"] }
            let v = get(e, q["attr"] as? String ?? "AXZoomButton").1
            guard let v, CFGetTypeID(v) == AXUIElementGetTypeID() else { return ["error": "no element in that attribute"] }
            let t = now(), r = AXUIElementPerformAction(v as! AXUIElement, (q["name"] as? String ?? "AXPress") as CFString)
            return ["err": r.rawValue, "ms": now() - t]
        case "set":
            guard let e else { return ["error": "no element"] }
            var v = q["value"] as CFTypeRef? ?? NSNull()
            if let s = q["size"] as? [Double] { var z = CGSize(width: s[0], height: s[1]); v = AXValueCreate(.cgSize, &z)! }
            if let s = q["point"] as? [Double] { var z = CGPoint(x: s[0], y: s[1]); v = AXValueCreate(.cgPoint, &z)! }
            let t = now(), r = AXUIElementSetAttributeValue(e, (q["name"] as? String ?? "AXValue") as CFString, v)
            return ["err": r.rawValue, "ms": now() - t]
        case "chain":
            var out: [String] = [], at = e
            while let x = at, out.count < 40 {
                out.append("\(get(x, "AXRole").1 as? String ?? "?")@\(pid(x))")
                let up = get(x, "AXParent").1
                at = up.flatMap { CFGetTypeID($0) == AXUIElementGetTypeID() ? ($0 as! AXUIElement) : nil }
            }
            return ["chain": out]
        case "hit":
            var found: AXUIElement?
            let root = (q["pid"] as? Int).map { AXUIElementCreateApplication(pid_t($0)) } ?? AXUIElementCreateSystemWide()
            let t = now(), r = AXUIElementCopyElementAtPosition(root, Float(point.x), Float(point.y), &found)
            return ["err": r.rawValue, "ms": now() - t, "element": found.map(describe) as Any? ?? NSNull()]
        case "focused":
            let root = (q["pid"] as? Int).map { AXUIElementCreateApplication(pid_t($0)) } ?? AXUIElementCreateSystemWide()
            let (r, v) = get(root, "AXFocusedUIElement")
            guard let v, CFGetTypeID(v) == AXUIElementGetTypeID() else { return ["err": r.rawValue] }
            return ["err": r.rawValue, "element": describe(v as! AXUIElement)]
        case "click":
            let t = now()
            post(.mouseMoved, point)
            post(.leftMouseDown, point)
            usleep(20000)
            post(.leftMouseUp, point)
            return ["ms": now() - t]
        case "rightclick":
            for type in [CGEventType.rightMouseDown, .rightMouseUp] {
                CGEvent(mouseEventSource: nil, mouseType: type, mouseCursorPosition: point, mouseButton: .right)?.post(tap: .cghidEventTap)
                usleep(20000)
            }
            return [:]
        case "move":
            post(.mouseMoved, point)
            return [:]
        case "drag":  // the left button held from (x, y) to (tx, ty) in small steps, as a hand does
            let to = CGPoint(x: q["tx"] as? Double ?? 0, y: q["ty"] as? Double ?? 0)
            post(.mouseMoved, point)
            usleep(200_000)
            post(.leftMouseDown, point)
            usleep(100_000)
            for i in 1...20 {
                post(.leftMouseDragged, CGPoint(x: point.x + (to.x - point.x) * Double(i) / 20, y: point.y + (to.y - point.y) * Double(i) / 20))
                usleep(12_000)
            }
            usleep(100_000)
            post(.leftMouseUp, to)
            return [:]
        case "follow":  // the drag above (or a press of `press`) on another thread, and the held element's frame against `window`'s all the way
            guard let e, let w = (q["window"] as? Int).flatMap({ held[$0] }) else { return ["error": "no element"] }
            var rows: [[Double]] = []
            let box = q.filter { $0.key != "op" }.merging(["op": "drag"]) { a, _ in a }
            let press = (q["press"] as? Int).flatMap { held[$0] }
            let done = DispatchSemaphore(value: 0)
            Thread.detachNewThread {
                if let press { usleep(100_000); AXUIElementPerformAction(press, "AXPress" as CFString) } else { _ = Client().answer(box) }
                done.signal()
            }
            let t = now()
            var more = 60  // at least 0.6 s after the button is up or the press returned
            while more > 0 {
                if done.wait(timeout: .now()) == .success { done.signal(); more -= 1 }
                if let a = frame(w), let f = frame(e), let b = frame(w) { rows.append([now() - t, a.minX, a.minY, f.minX, f.minY, b.minX, b.minY]) }
                usleep(10_000)
            }
            return ["rows": rows]
        case "wheel":
            post(.mouseMoved, point)
            let w = CGEvent(scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 1, wheel1: Int32(q["dy"] as? Int ?? 0), wheel2: 0, wheel3: 0)
            w?.location = point
            w?.post(tap: .cghidEventTap)
            return [:]
        case "type":  // real key events, one per character, to whatever has the keyboard
            for c in q["text"] as? String ?? "" {
                var u = Array(String(c).utf16)
                for down in [true, false] {
                    let k = CGEvent(keyboardEventSource: nil, virtualKey: 0, keyDown: down)
                    k?.flags = []  // else a Command just released can stay on
                    k?.keyboardSetUnicodeString(stringLength: u.count, unicodeString: &u)
                    k?.post(tap: .cghidEventTap)
                    usleep(8000)
                }
            }
            return [:]
        case "key":
            let flags = CGEventFlags(rawValue: UInt64(q["flags"] as? Int ?? 0))
            for down in [true, false] {
                let k = CGEvent(keyboardEventSource: nil, virtualKey: CGKeyCode(q["code"] as? Int ?? 0), keyDown: down)
                k?.flags = flags
                k?.post(tap: .cghidEventTap)
                usleep(8000)
            }
            return [:]
        case "front":
            let a = NSWorkspace.shared.frontmostApplication
            return ["pid": Int(a?.processIdentifier ?? 0), "name": a?.localizedName ?? ""]
        case "activate":
            return ["ok": NSRunningApplication(processIdentifier: pid_t(q["pid"] as? Int ?? 0))?.activate(options: [.activateAllWindows]) ?? false]
        case "observe":
            let p = pid_t(q["pid"] as? Int ?? 0)
            var o: AXObserver?
            let r = AXObserverCreate(p, { _, element, name, me in
                let c = Unmanaged<Client>.fromOpaque(me!).takeUnretainedValue()
                c.events.append(["name": name as String, "at": now(), "pid": c.pid(element), "id": c.get(element, "AXIdentifier").1 as? String ?? "",
                                 "role": c.get(element, "AXRole").1 as? String ?? ""])
            }, &o)
            guard let o else { return ["err": r.rawValue] }
            observers.append(o)
            let target = e ?? AXUIElementCreateApplication(p)
            var results: JSON = [:]
            for n in q["names"] as? [String] ?? [] {
                results[n] = AXObserverAddNotification(o, target, n as CFString, Unmanaged.passUnretained(self).toOpaque()).rawValue
            }
            CFRunLoopAddSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(o), .defaultMode)
            return ["err": r.rawValue, "added": results]
        case "events": defer { events = [] }; return ["events": events]
        case "ocr": return ocr(q["path"] as? String ?? "")
        default: return ["error": "unknown op"]
        }
    }
}

final class Recorder: NSView {
    var path = "", log: [JSON] = []
    override var acceptsFirstResponder: Bool { true }
    func write(_ k: String, _ v: String) {
        log.append(["at": now(), "kind": k, "value": v])
        try? JSONSerialization.data(withJSONObject: ["log": log, "pid": Int(getpid())]).write(to: URL(fileURLWithPath: path), options: .atomic)
    }
    override func keyDown(with e: NSEvent) { write("key", e.characters ?? "") }
    override func mouseDown(with e: NSEvent) { write("mouse", "\(e.locationInWindow)") }
    override func scrollWheel(with e: NSEvent) { write("wheel", "\(e.scrollingDeltaY)") }
}

let args = CommandLine.arguments
if args.count >= 7, args[1] == "window" {
    let v = args[2...5].compactMap { Double($0) }
    NSApplication.shared.setActivationPolicy(.regular)
    let w = NSWindow(contentRect: NSRect(x: 0, y: 0, width: v[2], height: v[3]), styleMask: [.titled], backing: .buffered, defer: false)
    w.title = "Recorder"
    let r = Recorder(frame: .zero)
    r.path = args[6]
    w.contentView = r
    w.setFrameTopLeftPoint(NSPoint(x: v[0], y: NSScreen.screens[0].frame.height - v[1]))
    DispatchQueue.main.async { w.makeKeyAndOrderFront(nil); w.makeFirstResponder(r); NSApp.activate(); r.write("up", "") }
    NSApplication.shared.run()
}
let client = Client()
Thread.detachNewThread {
    while let line = readLine() {
        guard let q = try? JSONSerialization.jsonObject(with: Data(line.utf8)) as? JSON else { continue }
        DispatchQueue.main.sync {
            let a = client.answer(q)
            let d = (try? JSONSerialization.data(withJSONObject: a)) ?? Data("{\"error\":\"answer not JSON\"}".utf8)
            FileHandle.standardOutput.write(d + Data("\n".utf8))
        }
    }
    exit(0)
}
RunLoop.main.run()
