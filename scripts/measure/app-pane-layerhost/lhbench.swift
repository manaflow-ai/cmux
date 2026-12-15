// lhbench: show Doom's frames in a pane-like window three ways and time key to pixel.
//   --mode layerhost  CALayerHost of the CAContext Doom exports (-cacontext), no capture
//   --mode sck        ScreenCaptureKit window capture, each IOSurface set as a layer's contents
//   --mode direct     no viewer: Doom's own window (the floor)
// The observer is a ScreenCaptureKit display stream over the marker's 32x32 points. Each sample
// posts F13 to Doom (CGEvent postToPid), which flips the marker and draws at once; the latency is
// the observer frame's displayTime minus the post time. Runs inside a process with Screen Recording
// and Accessibility.
import Cocoa
import CoreMedia
import QuartzCore
import ScreenCaptureKit

setvbuf(stdout, nil, _IOLBF, 0)
var args = [String: String]()
var it = CommandLine.arguments.dropFirst().makeIterator()
while let k = it.next() { if k.hasPrefix("--") { args[String(k.dropFirst(2))] = it.next() ?? "" } }
let mode = args["mode"] ?? "layerhost"
let doomPid = pid_t(args["doom-pid"] ?? "0")!
let samples = Int(args["samples"] ?? "100")!
let hold = Double(args["hold"] ?? "0")!
let outPath = args["out"] ?? "/tmp/lhbench.json"
let W = CGFloat(Double(args["w"] ?? "640")!), H = CGFloat(Double(args["h"] ?? "400")!)
let viewerOrigin = NSPoint(x: Double(args["vx"] ?? "0")!, y: Double(args["vy"] ?? "20")!)

var tb = mach_timebase_info_data_t(); mach_timebase_info(&tb)
func ms(_ ticks: UInt64) -> Double { Double(ticks) * Double(tb.numer) / Double(tb.denom) / 1e6 }
func log(_ s: String) { print("lhbench: \(s)") }

let app = NSApplication.shared
app.setActivationPolicy(.accessory)

final class Observer: NSObject, SCStreamOutput {
    let lock = NSLock()
    var state: Bool? = nil
    var flips: [(Bool, UInt64, UInt64)] = []   // (white, displayTime, arrival)
    func stream(_ s: SCStream, didOutputSampleBuffer sb: CMSampleBuffer, of type: SCStreamOutputType) {
        guard type == .screen,
              let att = (CMSampleBufferGetSampleAttachmentsArray(sb, createIfNecessary: false) as? [[SCStreamFrameInfo: Any]])?.first,
              let raw = att[.status] as? Int, SCFrameStatus(rawValue: raw) == .complete,
              let pb = CMSampleBufferGetImageBuffer(sb) else { return }
        let arrival = mach_absolute_time()
        let disp = (att[.displayTime] as? UInt64) ?? arrival
        CVPixelBufferLockBaseAddress(pb, .readOnly)
        let base = CVPixelBufferGetBaseAddress(pb)!.assumingMemoryBound(to: UInt8.self)
        let bpr = CVPixelBufferGetBytesPerRow(pb)
        let cx = CVPixelBufferGetWidth(pb) / 2, cy = CVPixelBufferGetHeight(pb) / 2
        let p = base + cy * bpr + cx * 4
        let lum = (Int(p[0]) + Int(p[1]) + Int(p[2])) / 3
        CVPixelBufferUnlockBaseAddress(pb, .readOnly)
        let white = lum > 200 ? true : (lum < 40 ? false : nil)
        guard let w = white else { return }
        lock.lock(); if state != w { state = w; flips.append((w, disp, arrival)) }; lock.unlock()
    }
    func waitFlip(to white: Bool, after t0: UInt64, timeout: Double) -> (UInt64, UInt64)? {
        let end = Date().addingTimeInterval(timeout)
        while Date() < end {
            lock.lock(); let f = flips.last(where: { $0.0 == white && $0.2 >= t0 }); lock.unlock()
            if let f { return (f.1, f.2) }
            usleep(500)
        }
        return nil
    }
}

final class Viewer: NSObject, SCStreamOutput {
    let layer: CALayer
    var frames = 0
    init(layer: CALayer) { self.layer = layer }
    func stream(_ s: SCStream, didOutputSampleBuffer sb: CMSampleBuffer, of type: SCStreamOutputType) {
        guard type == .screen, let pb = CMSampleBufferGetImageBuffer(sb),
              let surface = CVPixelBufferGetIOSurface(pb)?.takeUnretainedValue() else { return }
        CATransaction.begin(); CATransaction.setDisableActions(true)
        layer.contents = surface
        CATransaction.commit(); CATransaction.flush()
        frames += 1
    }
}

/// The layer-host route behind a run-time check: CALayerHost must exist and take a context id.
func makeLayerHost(contextId: UInt32) -> CALayer? {
    guard let cls = NSClassFromString("CALayerHost") as? CALayer.Type else { return nil }
    let h = cls.init()
    guard h.responds(to: NSSelectorFromString("setContextId:")) else { return nil }
    h.setValue(NSNumber(value: contextId), forKey: "contextId")
    return h
}

var keep: [AnyObject] = []
let observer = Observer()
let viewerQueue = DispatchQueue(label: "viewer", qos: .userInteractive)
let observerQueue = DispatchQueue(label: "observer", qos: .userInteractive)
var effectiveMode = mode

Task { @MainActor in
    do {
        let content = try await SCShareableContent.excludingDesktopWindows(true, onScreenWindowsOnly: false)
        guard let doomWin = content.windows.first(where: { $0.owningApplication?.processID == doomPid && ($0.title ?? "").hasPrefix("Doom") }),
              let display = content.displays.first(where: { $0.frame.contains(doomWin.frame.origin) }) ?? content.displays.first
        else { log("no Doom window for pid \(doomPid)"); exit(2) }
        let titleH = doomWin.frame.height - H
        var markerRect = CGRect(x: doomWin.frame.minX, y: doomWin.frame.minY + titleH, width: 32, height: 32)
        var viewerWindow: NSWindow? = nil
        if mode != "direct" {
            let win = NSWindow(contentRect: NSRect(origin: viewerOrigin, size: NSSize(width: W, height: H)),
                               styleMask: .borderless, backing: .buffered, defer: false)
            win.level = .statusBar
            win.contentView!.wantsLayer = true
            win.contentView!.layer!.backgroundColor = NSColor.darkGray.cgColor
            var pane: CALayer? = nil
            if mode == "layerhost", let ctxFile = args["ctxfile"],
               let line = try? String(contentsOfFile: ctxFile, encoding: .utf8),
               let cid = UInt32(line.split(separator: " ").first ?? ""), let h = makeLayerHost(contextId: cid) {
                pane = h
                log("layerhost: hosting context \(cid)")
            } else if mode == "layerhost" {
                log("layerhost: unavailable, falling back to ScreenCaptureKit")
                effectiveMode = "sck"
            }
            if pane == nil {
                let l = CALayer(); l.contentsGravity = .resize; l.magnificationFilter = .nearest
                let v = Viewer(layer: l); keep.append(v)
                let cfg = SCStreamConfiguration()
                cfg.sourceRect = CGRect(x: 0, y: titleH, width: W, height: H)
                cfg.width = Int(W); cfg.height = Int(H)
                cfg.minimumFrameInterval = CMTime(value: 1, timescale: 240)
                cfg.queueDepth = 3
                cfg.pixelFormat = kCVPixelFormatType_32BGRA
                cfg.showsCursor = false
                let s = SCStream(filter: SCContentFilter(desktopIndependentWindow: doomWin), configuration: cfg, delegate: nil)
                try s.addStreamOutput(v, type: .screen, sampleHandlerQueue: viewerQueue)
                try await s.startCapture(); keep.append(s)
                pane = l
                log("sck: capturing window \(doomWin.windowID)")
            }
            pane!.frame = CGRect(x: 0, y: 0, width: W, height: H)
            win.contentView!.layer!.addSublayer(pane!)
            win.orderFrontRegardless()
            viewerWindow = win
            let screenH = NSScreen.screens[0].frame.height
            markerRect = CGRect(x: win.frame.minX, y: screenH - win.frame.maxY, width: 32, height: 32)
        }
        // Observer: the display, cropped to the marker.
        let ocfg = SCStreamConfiguration()
        ocfg.sourceRect = markerRect.offsetBy(dx: -display.frame.minX, dy: -display.frame.minY)
        ocfg.width = 32; ocfg.height = 32
        ocfg.minimumFrameInterval = CMTime(value: 1, timescale: 240)
        ocfg.queueDepth = 8
        ocfg.pixelFormat = kCVPixelFormatType_32BGRA
        ocfg.showsCursor = false
        let ofilter = SCContentFilter(display: display, excludingWindows: [])
        let os = SCStream(filter: ofilter, configuration: ocfg, delegate: nil)
        try os.addStreamOutput(observer, type: .screen, sampleHandlerQueue: observerQueue)
        try await os.startCapture(); keep.append(os)
        log("mode \(effectiveMode), marker \(markerRect), viewer \(viewerWindow?.frame ?? .zero)")
        Thread.detachNewThread { runProbe() }
    } catch { log("error \(error)"); exit(3) }
}

func post(_ down: Bool) {
    let e = CGEvent(keyboardEventSource: nil, virtualKey: 105, keyDown: down)!
    e.postToPid(doomPid)
}

func pct(_ v: [Double], _ p: Double) -> Double {
    let s = v.sorted(); return s.isEmpty ? .nan : s[min(s.count - 1, Int(Double(s.count - 1) * p + 0.5))]
}

func runProbe() {
    Thread.sleep(forTimeInterval: 1.5)
    if hold > 0 {
        log("holding \(hold)s with no probe"); print("HOLD-START"); Thread.sleep(forTimeInterval: hold); print("HOLD-END")
    }
    if samples == 0 { exit(0) }
    var disp: [Double] = [], arr: [Double] = [], lost = 0
    observer.lock.lock(); var white = observer.state ?? false; observer.lock.unlock()
    for _ in 0..<samples {
        Thread.sleep(forTimeInterval: Double.random(in: 0.08...0.16))
        let t0 = mach_absolute_time()
        post(true); post(false)
        white.toggle()
        if let (d, a) = observer.waitFlip(to: white, after: t0, timeout: 1.0) {
            disp.append(d > t0 ? ms(d - t0) : 0); arr.append(ms(a - t0))
        } else {
            lost += 1
            observer.lock.lock(); white = observer.state ?? white; observer.lock.unlock()
        }
    }
    let r: [String: Any] = [
        "mode": effectiveMode, "requested": mode, "samples": disp.count, "lost": lost,
        "display_p50_ms": pct(disp, 0.5), "display_p95_ms": pct(disp, 0.95), "display_mean_ms": disp.isEmpty ? .nan : disp.reduce(0, +) / Double(disp.count),
        "arrival_p50_ms": pct(arr, 0.5), "arrival_p95_ms": pct(arr, 0.95),
        "display_ms": disp,
    ]
    let data = try! JSONSerialization.data(withJSONObject: r, options: [.sortedKeys])
    try! data.write(to: URL(fileURLWithPath: outPath))
    log(String(format: "%@: n=%d lost=%d display p50 %.1f p95 %.1f ms (observer arrival p50 %.1f p95 %.1f)",
               effectiveMode, disp.count, lost, pct(disp, 0.5), pct(disp, 0.95), pct(arr, 0.5), pct(arr, 0.95)))
    exit(0)
}

app.run()
