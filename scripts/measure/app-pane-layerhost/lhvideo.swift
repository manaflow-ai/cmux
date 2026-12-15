// lhvideo: Doom's own window, a layer-host pane and a ScreenCaptureKit pane side by side on a
// 120 Hz virtual display. One F13 flips the marker in all three; one ScreenCaptureKit stream of
// that display records the video at 120 fps and times, per frame, when each pane shows the flip.
//   lhvideo --doom-pid PID --ctxfile PATH --samples N --out DIR
import ApplicationServices
import AVFoundation
import Cocoa
import CoreMedia
import QuartzCore
import ScreenCaptureKit

setvbuf(stdout, nil, _IOLBF, 0)
var args = [String: String]()
var it = CommandLine.arguments.dropFirst().makeIterator()
while let k = it.next() { if k.hasPrefix("--") { args[String(k.dropFirst(2))] = it.next() ?? "" } }
let doomPid = pid_t(args["doom-pid"]!)!
let samples = Int(args["samples"] ?? "60")!
let outDir = args["out"] ?? "/tmp/lhvideo"
let hz = Double(args["hz"] ?? "120")!
try? FileManager.default.createDirectory(atPath: outDir, withIntermediateDirectories: true)
let W: CGFloat = 640, H: CGFloat = 400, DW = 1920, DH = 520, top: CGFloat = 60
var tb = mach_timebase_info_data_t(); mach_timebase_info(&tb)
func ms(_ t: UInt64) -> Double { Double(t) * Double(tb.numer) / Double(tb.denom) / 1e6 }
func log(_ s: String) { print("lhvideo: \(s)") }

let app = NSApplication.shared
app.setActivationPolicy(.accessory)
let vid = lh_virtual_display(UInt32(DW), UInt32(DH), hz)
guard vid != 0 else { log("no virtual display"); exit(2) }
log("virtual display \(vid) \(DW)x\(DH)@\(hz)")

final class Viewer: NSObject, SCStreamOutput {
    let layer: CALayer
    init(layer: CALayer) { self.layer = layer }
    func stream(_ s: SCStream, didOutputSampleBuffer sb: CMSampleBuffer, of type: SCStreamOutputType) {
        guard type == .screen, let pb = CMSampleBufferGetImageBuffer(sb),
              let surface = CVPixelBufferGetIOSurface(pb)?.takeUnretainedValue() else { return }
        CATransaction.begin(); CATransaction.setDisableActions(true)
        layer.contents = surface
        CATransaction.commit(); CATransaction.flush()
    }
}

final class Recorder: NSObject, SCStreamOutput {
    let lock = NSLock()
    var points: [CGPoint] = []            // marker centres, in pixels of the recorded display
    var state: [Bool?] = [nil, nil, nil]
    var flips: [[(Bool, UInt64)]] = [[], [], []]
    var writer: AVAssetWriter!, input: AVAssetWriterInput!, adaptor: AVAssetWriterInputPixelBufferAdaptor!
    var started = false, frames = 0, recording = true
    init(url: URL) {
        super.init()
        try? FileManager.default.removeItem(at: url)
        writer = try! AVAssetWriter(outputURL: url, fileType: .mp4)
        input = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: AVVideoCodecType.h264, AVVideoWidthKey: DW, AVVideoHeightKey: DH,
            AVVideoCompressionPropertiesKey: [AVVideoAverageBitRateKey: 20_000_000, AVVideoExpectedSourceFrameRateKey: 120]])
        input.expectsMediaDataInRealTime = true
        adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: input, sourcePixelBufferAttributes: nil)
        writer.add(input)
        writer.startWriting()
    }
    func stream(_ s: SCStream, didOutputSampleBuffer sb: CMSampleBuffer, of type: SCStreamOutputType) {
        guard type == .screen,
              let att = (CMSampleBufferGetSampleAttachmentsArray(sb, createIfNecessary: false) as? [[SCStreamFrameInfo: Any]])?.first,
              let raw = att[.status] as? Int, SCFrameStatus(rawValue: raw) == .complete,
              let pb = CMSampleBufferGetImageBuffer(sb) else { return }
        let disp = (att[.displayTime] as? UInt64) ?? mach_absolute_time()
        CVPixelBufferLockBaseAddress(pb, .readOnly)
        let base = CVPixelBufferGetBaseAddress(pb)!.assumingMemoryBound(to: UInt8.self)
        let bpr = CVPixelBufferGetBytesPerRow(pb)
        lock.lock()
        for (i, p) in points.enumerated() {
            let q = base + Int(p.y) * bpr + Int(p.x) * 4
            let lum = (Int(q[0]) + Int(q[1]) + Int(q[2])) / 3
            let w: Bool? = lum > 200 ? true : (lum < 40 ? false : nil)
            if let w, state[i] != w { state[i] = w; flips[i].append((w, disp)) }
        }
        lock.unlock()
        CVPixelBufferUnlockBaseAddress(pb, .readOnly)
        let pts = CMSampleBufferGetPresentationTimeStamp(sb)
        if recording {
            if !started { writer.startSession(atSourceTime: pts); started = true }
            if input.isReadyForMoreMediaData { adaptor.append(pb, withPresentationTime: pts); frames += 1 }
        }
    }
    func flip(_ i: Int, to w: Bool, after t0: UInt64) -> UInt64? {
        lock.lock(); defer { lock.unlock() }
        return flips[i].first(where: { $0.0 == w && $0.1 >= t0 })?.1
    }
}

func label(_ text: String, at x: CGFloat, in layer: CALayer) {
    let t = CATextLayer()
    t.string = text; t.fontSize = 22; t.foregroundColor = NSColor.white.cgColor
    t.frame = CGRect(x: x + 8, y: 18, width: W - 16, height: 30)   // the strip under the panes
    t.contentsScale = 1
    layer.addSublayer(t)
}

var keep: [AnyObject] = []
Task { @MainActor in
    do {
        try await Task.sleep(nanoseconds: 1_500_000_000)
        let b = CGDisplayBounds(vid)   // global, top-left origin
        let mainH = CGDisplayBounds(CGMainDisplayID()).height
        func cocoaRect(_ x: CGFloat, _ yTop: CGFloat, _ w: CGFloat, _ h: CGFloat) -> NSRect {
            NSRect(x: x, y: mainH - yTop - h, width: w, height: h)
        }
        // Backdrop with the labels.
        let bg = NSWindow(contentRect: cocoaRect(b.minX, b.minY, b.width, b.height), styleMask: .borderless, backing: .buffered, defer: false)
        bg.contentView!.wantsLayer = true
        bg.contentView!.layer!.backgroundColor = NSColor(white: 0.12, alpha: 1).cgColor
        label("Doom's own window (the floor)", at: 0, in: bg.contentView!.layer!)
        label("CALayerHost pane (no capture)", at: W, in: bg.contentView!.layer!)
        label("ScreenCaptureKit pane", at: 2 * W, in: bg.contentView!.layer!)
        bg.orderFrontRegardless(); keep.append(bg)

        // Move Doom's window onto the virtual display (Accessibility).
        let content = try await SCShareableContent.excludingDesktopWindows(true, onScreenWindowsOnly: false)
        guard let doomWin = content.windows.first(where: { $0.owningApplication?.processID == doomPid && ($0.title ?? "").hasPrefix("Doom") })
        else { log("no Doom window"); exit(2) }
        let titleH = doomWin.frame.height - H
        let axApp = AXUIElementCreateApplication(doomPid)
        var wins: CFTypeRef?
        AXUIElementCopyAttributeValue(axApp, kAXWindowsAttribute as CFString, &wins)
        guard let axWin = (wins as? [AXUIElement])?.first else { log("no AX window"); exit(2) }
        var pos = CGPoint(x: b.minX, y: b.minY + top - titleH)
        AXUIElementSetAttributeValue(axWin, kAXPositionAttribute as CFString, AXValueCreate(.cgPoint, &pos)!)
        try await Task.sleep(nanoseconds: 500_000_000)

        // Layer-host pane.
        let line = try String(contentsOfFile: args["ctxfile"]!, encoding: .utf8)
        let cid = UInt32(line.split(separator: " ").first!)!
        let lhWin = NSWindow(contentRect: cocoaRect(b.minX + W, b.minY + top, W, H), styleMask: .borderless, backing: .buffered, defer: false)
        lhWin.level = .statusBar
        lhWin.contentView!.wantsLayer = true
        guard let hostCls = NSClassFromString("CALayerHost") as? CALayer.Type else { log("no CALayerHost"); exit(2) }
        let host = hostCls.init(); host.setValue(NSNumber(value: cid), forKey: "contextId")
        host.frame = CGRect(x: 0, y: 0, width: W, height: H)
        lhWin.contentView!.layer!.addSublayer(host)
        lhWin.orderFrontRegardless(); keep.append(lhWin)

        // ScreenCaptureKit pane.
        let scWin = NSWindow(contentRect: cocoaRect(b.minX + 2 * W, b.minY + top, W, H), styleMask: .borderless, backing: .buffered, defer: false)
        scWin.level = .statusBar
        scWin.contentView!.wantsLayer = true
        let scLayer = CALayer(); scLayer.frame = CGRect(x: 0, y: 0, width: W, height: H); scLayer.contentsGravity = .resize
        scWin.contentView!.layer!.addSublayer(scLayer)
        scWin.orderFrontRegardless(); keep.append(scWin)
        let viewer = Viewer(layer: scLayer); keep.append(viewer)
        let vcfg = SCStreamConfiguration()
        vcfg.sourceRect = CGRect(x: 0, y: titleH, width: W, height: H)
        vcfg.width = Int(W); vcfg.height = Int(H)
        vcfg.minimumFrameInterval = CMTime(value: 1, timescale: 240)
        vcfg.queueDepth = 3; vcfg.pixelFormat = kCVPixelFormatType_32BGRA; vcfg.showsCursor = false
        let vs = SCStream(filter: SCContentFilter(desktopIndependentWindow: doomWin), configuration: vcfg, delegate: nil)
        try vs.addStreamOutput(viewer, type: .screen, sampleHandlerQueue: DispatchQueue(label: "viewer", qos: .userInteractive))
        try await vs.startCapture(); keep.append(vs)

        // Recorder of the whole virtual display.
        try await Task.sleep(nanoseconds: 500_000_000)
        let content2 = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
        guard let disp = content2.displays.first(where: { $0.displayID == vid }) else { log("virtual display not shareable"); exit(2) }
        let rec = Recorder(url: URL(fileURLWithPath: outDir + "/doom-120hz.mp4")); keep.append(rec)
        rec.points = [0, 1, 2].map { CGPoint(x: CGFloat($0) * W + 16, y: top + 16) }
        let rcfg = SCStreamConfiguration()
        rcfg.width = DW; rcfg.height = DH
        rcfg.minimumFrameInterval = CMTime(value: 1, timescale: CMTimeScale(hz))
        rcfg.queueDepth = 8; rcfg.pixelFormat = kCVPixelFormatType_32BGRA; rcfg.showsCursor = false
        let rs = SCStream(filter: SCContentFilter(display: disp, excludingWindows: []), configuration: rcfg, delegate: nil)
        try rs.addStreamOutput(rec, type: .screen, sampleHandlerQueue: DispatchQueue(label: "rec", qos: .userInteractive))
        try await rs.startCapture(); keep.append(rs)
        log("recording; Doom at \(pos), panes at x \(b.minX + W), \(b.minX + 2 * W)")
        Thread.detachNewThread { probe(rec, rs) }
    } catch { log("error \(error)"); exit(3) }
}

func pct(_ v: [Double], _ p: Double) -> Double {
    let s = v.sorted(); return s.isEmpty ? .nan : s[min(s.count - 1, Int(Double(s.count - 1) * p + 0.5))]
}

func probe(_ rec: Recorder, _ rs: SCStream) {
    Thread.sleep(forTimeInterval: 1.5)
    let names = ["direct", "layerhost", "sck"]
    var lat: [[Double]] = [[], [], []], lost = [0, 0, 0]
    var white = rec.state[0] ?? false
    for _ in 0..<samples {
        Thread.sleep(forTimeInterval: Double.random(in: 0.15...0.25))
        let t0 = mach_absolute_time()
        for d in [true, false] { CGEvent(keyboardEventSource: nil, virtualKey: 105, keyDown: d)!.postToPid(doomPid) }
        white.toggle()
        Thread.sleep(forTimeInterval: 0.13)
        for i in 0..<3 {
            if let t = rec.flip(i, to: white, after: t0) { lat[i].append(ms(t - t0)) } else { lost[i] += 1 }
        }
        rec.lock.lock(); if let s = rec.state[0] { white = s }; rec.lock.unlock()
    }
    rec.recording = false
    let sema = DispatchSemaphore(value: 0)
    rs.stopCapture { _ in sema.signal() }; sema.wait()
    rec.input.markAsFinished()
    rec.writer.finishWriting { sema.signal() }; sema.wait()
    var r: [String: Any] = ["hz": hz, "frames": rec.frames, "samples": samples]
    for i in 0..<3 {
        r[names[i]] = ["n": lat[i].count, "lost": lost[i], "p50_ms": pct(lat[i], 0.5), "p95_ms": pct(lat[i], 0.95), "ms": lat[i]]
        log(String(format: "%@: n=%d lost=%d p50 %.1f p95 %.1f ms", names[i], lat[i].count, lost[i], pct(lat[i], 0.5), pct(lat[i], 0.95)))
    }
    try! JSONSerialization.data(withJSONObject: r, options: [.sortedKeys]).write(to: URL(fileURLWithPath: outDir + "/latency.json"))
    log("video \(outDir)/doom-120hz.mp4, \(rec.frames) frames")
    exit(0)
}

app.run()
