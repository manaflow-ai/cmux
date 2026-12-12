// drag-lag-sweep (scripts/measure/drag-lag.sh compiles it): a Finder-style file drag (public.file-url of a real file) moved along a path by real
// CGEvents, ended back over this helper's own window so nothing is dropped. Dev measurement only.
// Usage: drag-sweep --file PATH --start X,Y --path "x,y;x,y;..." [--duration S] [--interval-ms MS] [--loops N]
// Coordinates: global screen points, top-left origin (CGEvent space). Prints one JSON line.
import AppKit
import ApplicationServices

func arg(_ name: String) -> String? {
    let a = CommandLine.arguments
    guard let i = a.firstIndex(of: name), i + 1 < a.count else { return nil }
    return a[i + 1]
}
func pt(_ s: String) -> CGPoint { let p = s.split(separator: ",").map { Double($0.trimmingCharacters(in: .whitespaces))! }; return CGPoint(x: p[0], y: p[1]) }

let filePath = arg("--file") ?? "/etc/hosts"
let start = pt(arg("--start") ?? "30,30")
let path = (arg("--path") ?? "").split(separator: ";").map { pt(String($0)) }
let duration = Double(arg("--duration") ?? "3") ?? 3
let intervalMs = Double(arg("--interval-ms") ?? "8") ?? 8
let loops = Int(arg("--loops") ?? "1") ?? 1
let hover = CommandLine.arguments.contains("--hover")
guard CGPreflightPostEventAccess() else { print("{\"ok\":false,\"error\":\"no post-event access\"}"); exit(3) }
guard !path.isEmpty else { print("{\"ok\":false,\"error\":\"empty --path\"}"); exit(2) }

func post(_ type: CGEventType, _ p: CGPoint) {
    CGEvent(mouseEventSource: nil, mouseType: type, mouseCursorPosition: p, mouseButton: .left)?.post(tap: .cghidEventTap)
}
func nowNs() -> UInt64 { clock_gettime_nsec_np(CLOCK_UPTIME_RAW) }

final class SourceView: NSView, NSDraggingSource {
    var began: UInt64 = 0, ended: UInt64 = 0, posted = 0
    func draggingSession(_ s: NSDraggingSession, sourceOperationMaskFor c: NSDraggingContext) -> NSDragOperation { [.copy, .move, .link, .generic] }
    override func draw(_ r: NSRect) { NSColor.systemOrange.setFill(); r.fill() }
    override func mouseDown(with event: NSEvent) {
        let url = URL(fileURLWithPath: filePath) as NSURL
        let item = NSDraggingItem(pasteboardWriter: url)
        let icon = NSWorkspace.shared.icon(forFile: filePath)
        item.setDraggingFrame(NSRect(x: 0, y: 0, width: 48, height: 48), contents: icon)
        began = nowNs()
        beginDraggingSession(with: [item], event: event, source: self)
        DispatchQueue.global(qos: .userInteractive).async { self.sweep() }
    }
    func sweep() {
        usleep(150_000)
        var pts = [start]
        for _ in 0..<loops { pts += path }
        pts.append(start)
        // Total length, so speed is constant along the polyline.
        var segs: [(CGPoint, CGPoint, Double)] = []; var total = 0.0
        for i in 1..<pts.count { let d = hypot(pts[i].x - pts[i-1].x, pts[i].y - pts[i-1].y); segs.append((pts[i-1], pts[i], d)); total += d }
        let steps = max(2, Int(duration * Double(loops) * 1000 / intervalMs))
        let t0 = nowNs()
        for s in 1...steps {
            var want = total * Double(s) / Double(steps)
            var p = pts.last!
            for (a, b, d) in segs { if want <= d { let f = d == 0 ? 0 : want / d; p = CGPoint(x: a.x + (b.x - a.x) * f, y: a.y + (b.y - a.y) * f); break }; want -= d }
            post(hover ? .mouseMoved : .leftMouseDragged, p); posted += 1
            let target = t0 + UInt64(Double(s) * intervalMs * 1e6)
            let n = nowNs(); if target > n { usleep(useconds_t((target - n) / 1000)) }
        }
        usleep(100_000)
        if hover {
            DispatchQueue.main.async { print("{\"ok\":true,\"hover\":true,\"posted\":\(self.posted)}"); fflush(stdout); NSApp.terminate(nil) }
            return
        }
        post(.leftMouseUp, start)
    }
    func draggingSession(_ s: NSDraggingSession, endedAt p: NSPoint, operation: NSDragOperation) {
        ended = nowNs()
        print("{\"ok\":true,\"posted\":\(posted),\"began_uptime_ns\":\(began),\"ended_uptime_ns\":\(ended),\"operation\":\(operation.rawValue)}")
        fflush(stdout)
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) { NSApp.terminate(nil) }
    }
}

final class Delegate: NSObject, NSApplicationDelegate {
    var window: NSWindow!
    func applicationDidFinishLaunching(_ n: Notification) {
        let screenH = NSScreen.screens[0].frame.height
        let size = 40.0
        let frame = NSRect(x: start.x - size / 2, y: screenH - start.y - size / 2, width: size, height: size)
        window = NSWindow(contentRect: frame, styleMask: [.borderless], backing: .buffered, defer: false)
        window.level = .floating
        window.contentView = SourceView(frame: NSRect(x: 0, y: 0, width: size, height: size))
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
        DispatchQueue.global().asyncAfter(deadline: .now() + 0.5) {
            post(.mouseMoved, start); usleep(50_000)
            if hover { (self.window.contentView as! SourceView).sweep() } else { post(.leftMouseDown, start) }
        }
        // Bound: never outlive the sweep by much.
        DispatchQueue.main.asyncAfter(deadline: .now() + duration * Double(loops) + 15) {
            print("{\"ok\":false,\"error\":\"drag never ended (mouseDown not delivered?)\"}"); exit(4)
        }
    }
}
let app = NSApplication.shared
app.setActivationPolicy(.accessory)
let d = Delegate(); app.delegate = d
app.run()
