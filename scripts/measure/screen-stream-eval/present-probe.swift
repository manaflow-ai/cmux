// present-probe: how long a marker-style redraw takes from its commit to the display time
// ScreenCaptureKit reports for the frame that shows it (the eval's commit_to_vsync_ms, same clocks),
// for several ways of putting the pixels on screen. The screen-share budget gate's Screen stage is
// draw + this; on the 60 Hz bench Macs it measured about 26.6 ms p50, one frame more than a vsync wait.
//
//   swiftc -O -o present-probe present-probe.swift
//   ./present-probe PATH SAMPLES [DISPLAY_ID]
//     PATH: appkit  NSView draw, display() + CATransaction.flush() (the mac-marker's bump())
//           layer   a layer-backed view's layer.backgroundColor set in an explicit transaction + flush
//           metal   CAMetalLayer, presentsWithTransaction=false, displaySyncEnabled=true (also prints
//                   Metal's own presentedTime - commit)
//           metal-nosync  the same with displaySyncEnabled=false
//     DISPLAY_ID: the display to draw on and capture (default the main display).
// Prints one JSON line: {"path", "hz", "n", "commit_to_display_ms": {p50, p95, min, max}, "presented_ms": ...}.
// Test hosts only: it puts a 64x64 window at the display's top-left, above everything.

import AppKit
import Metal
import QuartzCore
import ScreenCaptureKit

setvbuf(stdout, nil, _IONBF, 0)
let args = CommandLine.arguments
guard args.count >= 3, let samples = Int(args[2]), ["appkit", "layer", "metal", "metal-nosync"].contains(args[1]) else {
    FileHandle.standardError.write(Data("usage: present-probe appkit|layer|metal|metal-nosync SAMPLES [DISPLAY_ID]\n".utf8))
    exit(2)
}
let path = args[1]
let wantedID: CGDirectDisplayID = args.count > 3 ? CGDirectDisplayID(args[3]) ?? CGMainDisplayID() : CGMainDisplayID()

var timebase = mach_timebase_info_data_t()
mach_timebase_info(&timebase)
func ms(_ ticks: Int64) -> Double { Double(ticks) * Double(timebase.numer) / Double(timebase.denom) / 1e6 }

func fail(_ text: String) -> Never {
    print("{\"path\":\"\(path)\",\"error\":\"\(text)\"}")
    exit(3)
}

let app = NSApplication.shared
app.setActivationPolicy(.regular)
guard let screen = NSScreen.screens.first(where: {
    ($0.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? CGDirectDisplayID) == wantedID
}) else { fail("no NSScreen for display \(wantedID)") }
let hz = screen.maximumFramesPerSecond
let modeHz = CGDisplayCopyDisplayMode(wantedID)?.refreshRate ?? 0
let side: CGFloat = 64
let rect = NSRect(x: screen.frame.minX, y: screen.frame.maxY - side, width: side, height: side)

final class FlatView: NSView {
    var white = false
    override func draw(_ dirtyRect: NSRect) {
        (white ? NSColor.white : NSColor.black).setFill()
        bounds.fill()
    }
}

let window = NSWindow(contentRect: rect, styleMask: [.borderless], backing: .buffered, defer: false)
window.level = .screenSaver
window.isOpaque = true
var flat: FlatView?
var plain: NSView?
var metalLayer: CAMetalLayer?
let device = MTLCreateSystemDefaultDevice()
let queue = device?.makeCommandQueue()
switch path {
case "appkit":
    let view = FlatView(frame: NSRect(origin: .zero, size: rect.size))
    window.contentView = view
    flat = view
case "layer":
    let view = NSView(frame: NSRect(origin: .zero, size: rect.size))
    view.wantsLayer = true
    view.layer?.backgroundColor = NSColor.black.cgColor
    window.contentView = view
    plain = view
default:
    guard let device else { fail("no Metal device") }
    let view = NSView(frame: NSRect(origin: .zero, size: rect.size))
    let layer = CAMetalLayer()
    layer.device = device
    layer.pixelFormat = .bgra8Unorm
    layer.framebufferOnly = true
    layer.presentsWithTransaction = false
    layer.displaySyncEnabled = path == "metal"
    layer.maximumDrawableCount = 3
    layer.drawableSize = CGSize(width: side * screen.backingScaleFactor, height: side * screen.backingScaleFactor)
    view.layer = layer
    view.wantsLayer = true
    window.contentView = view
    metalLayer = layer
}
window.orderFrontRegardless()

/// The newest captured frame: its display time (mach ticks) and whether its center is white.
final class Sink: NSObject, SCStreamOutput {
    let lock = NSLock()
    var waiting: (white: Bool, after: UInt64, done: (UInt64) -> Void)?
    func stream(_ stream: SCStream, didOutputSampleBuffer buffer: CMSampleBuffer, of type: SCStreamOutputType) {
        guard type == .screen,
              let attachments = CMSampleBufferGetSampleAttachmentsArray(buffer, createIfNecessary: false) as? [[SCStreamFrameInfo: Any]],
              let info = attachments.first,
              let raw = info[.status] as? Int, SCFrameStatus(rawValue: raw) == .complete,
              let display = info[.displayTime] as? UInt64,
              let pixels = CMSampleBufferGetImageBuffer(buffer) else { return }
        CVPixelBufferLockBaseAddress(pixels, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(pixels, .readOnly) }
        guard let base = CVPixelBufferGetBaseAddress(pixels) else { return }
        let row = CVPixelBufferGetBytesPerRow(pixels)
        let (w, h) = (CVPixelBufferGetWidth(pixels), CVPixelBufferGetHeight(pixels))
        let p = base.advanced(by: (h / 2) * row + (w / 2) * 4).assumingMemoryBound(to: UInt8.self)
        let white = p[1] > 128
        lock.lock()
        defer { lock.unlock() }
        if let wait = waiting, wait.white == white {
            waiting = nil
            wait.done(display)
        }
    }
}

let sink = Sink()
var stream: SCStream?
/// False when ScreenCaptureKit could not start (no Screen Recording grant): only Metal's presentedTime is measured.
var captured = true
var sckError: String?

func set(_ white: Bool) -> (commit: UInt64, presented: UInt64?) {
    switch path {
    case "appkit":
        flat!.white = white
        flat!.display()
        CATransaction.flush()
        return (mach_absolute_time(), nil)
    case "layer":
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        plain!.layer!.backgroundColor = (white ? NSColor.white : NSColor.black).cgColor
        CATransaction.commit()
        CATransaction.flush()
        return (mach_absolute_time(), nil)
    default:
        guard let drawable = metalLayer!.nextDrawable(), let buffer = queue?.makeCommandBuffer() else { fail("no drawable") }
        let pass = MTLRenderPassDescriptor()
        pass.colorAttachments[0].texture = drawable.texture
        pass.colorAttachments[0].loadAction = .clear
        pass.colorAttachments[0].storeAction = .store
        let v: Double = white ? 1 : 0
        pass.colorAttachments[0].clearColor = MTLClearColor(red: v, green: v, blue: v, alpha: 1)
        buffer.makeRenderCommandEncoder(descriptor: pass)?.endEncoding()
        let presented = DispatchSemaphore(value: 0)
        var at: CFTimeInterval = 0
        drawable.addPresentedHandler { d in at = d.presentedTime; presented.signal() }
        buffer.present(drawable)
        buffer.commit()
        let commit = mach_absolute_time()
        _ = presented.wait(timeout: .now() + 0.2)
        // presentedTime is CACurrentMediaTime seconds (mach time); 0 when the frame was dropped.
        let ticks = at > 0 ? UInt64(at * 1e9 * Double(timebase.denom) / Double(timebase.numer)) : nil
        return (commit, ticks)
    }
}

func pct(_ values: [Double]) -> [String: Double] {
    guard !values.isEmpty else { return [:] }
    let s = values.sorted()
    func q(_ f: Double) -> Double { (s[min(s.count - 1, Int(f * Double(s.count - 1) + 0.5))] * 100).rounded() / 100 }
    return ["p50": q(0.5), "p95": q(0.95), "min": q(0), "max": q(1)]
}

func measure() {
    var shown: [Double] = [], presented: [Double] = []
    var missed = 0
    var white = false
    for _ in 0 ..< samples {
        usleep(UInt32.random(in: 40_000 ... 60_000))  // a random phase against the vsync
        white.toggle()
        let done = DispatchSemaphore(value: 0)
        var display: UInt64 = 0
        if captured {
            sink.lock.lock()
            sink.waiting = (white, 0, { display = $0; done.signal() })
            sink.lock.unlock()
        }
        let target = white
        let (commit, at) = DispatchQueue.main.sync { set(target) }
        if let at { presented.append(ms(Int64(bitPattern: at &- commit))) }
        if !captured { continue }
        if done.wait(timeout: .now() + 0.5) == .timedOut {
            missed += 1
            sink.lock.lock(); sink.waiting = nil; sink.lock.unlock()
            continue
        }
        shown.append(ms(Int64(bitPattern: display &- commit)))
    }
    var out: [String: Any] = ["path": path, "hz": hz, "mode_hz": Int(modeHz.rounded()), "display": wantedID,
                              "n": shown.count, "missed": missed, "commit_to_display_ms": pct(shown)]
    if !presented.isEmpty { out["presented_ms"] = pct(presented) }
    if let sckError { out["sck_error"] = sckError }
    let data = try! JSONSerialization.data(withJSONObject: out, options: [.sortedKeys])
    print(String(decoding: data, as: UTF8.self))
    exit(0)
}

Task {
    do {
        let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
        guard let display = content.displays.first(where: { $0.displayID == wantedID }) else { fail("SCK has no display \(wantedID)") }
        let config = SCStreamConfiguration()
        let local = CGRect(x: 0, y: 0, width: side, height: side)  // display points, top-left origin
        config.sourceRect = local
        config.width = 16
        config.height = 16
        config.minimumFrameInterval = CMTime(value: 1, timescale: 240)
        config.queueDepth = 3
        config.showsCursor = false
        config.pixelFormat = kCVPixelFormatType_32BGRA
        let s = SCStream(filter: SCContentFilter(display: display, excludingWindows: []), configuration: config, delegate: nil)
        try s.addStreamOutput(sink, type: .screen, sampleHandlerQueue: DispatchQueue(label: "sck"))
        try await s.startCapture()
        stream = s
    } catch {
        // Still measure Metal's own presentedTime; the AppKit and layer paths then have no number.
        captured = false
        sckError = error.localizedDescription
    }
    try? await Task.sleep(nanoseconds: 1_000_000_000)
    Thread.detachNewThread(measure)
}
app.run()
