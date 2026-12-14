// Drop-to-chip latency of the cmux NEXT chat composer for a screen recording dragged from a Finder window, measured
// from outside the app (scripts/measure/composer-drop-latency.sh compiles and runs it). Leo, 2026-11-28: "dragging
// and dropping attachments of any size should never take time to load ... It is a 30-second screen share video that
// I drag from the desktop in the Finder to the Composer."
//
//   swiftc -O -swift-version 5 -o droplat composer-drop-latency.swift
//   droplat make OUT.mov SECONDS WIDTH HEIGHT        a screen-recording-like H.264 movie (moving UI, text, a cursor)
//   droplat drop OUT_JSON SHOTS_DIR CMUX_PID FILE LABEL [SETTLE_S]
//
// drop: finds FILE's item in a Finder window through the accessibility tree (the driver reveals it with `open -R`),
// moves that Finder window over the top of the cmux window (clear of the composer), streams the cmux window alone
// (ScreenCaptureKit, desktop-independent window filter, so neither the Finder window nor the drag image is in the
// frames), and drags the item with real HID mouse events: down on the item, 14 dragged steps, a 300 ms hover over the
// composer, up. t0 is mach_absolute_time just before the mouse-up is posted. Each frame is reduced to one hash per
// 8 px tile. With B0 the frame before the mouse-down, B1 the frame before the mouse-up (it may wear a drop
// highlight) and F the frame SETTLE_S (default 10) after the drop, C is the tiles where F differs from B0 (minus
// tiles that changed by themselves during a quiet window before the drag):
//   chip_ms    the first frame after t0 where 25% of C differs from both B0 and B1 (something new is drawn where the
//              attachment ends up: the chip, in whatever look it first takes)
//   settle_ms  the first frame after t0 from which 95% of C equals F for good (the attachment's final look: its
//              poster, its length badge)
// Prints DROPLAT <label> chip_ms <ms> settle_ms <ms> tiles <|C|> frames <n> hz <refresh>, or DROPLAT <label>
// blocked: <why>. Screenshots (PNG) of B0, B1, the chip frame, the settle frame and F go to SHOTS_DIR.

import AppKit
import ApplicationServices
import AVFoundation
import CoreGraphics
import CoreMedia
import CoreVideo
import Foundation
import ImageIO
import ScreenCaptureKit

setvbuf(stdout, nil, _IOLBF, 0)
func say(_ s: String) { print("DROPLAT-LOG \(s)") }
func pump(_ seconds: Double) { RunLoop.main.run(until: Date(timeIntervalSinceNow: seconds)) }
var timebase = mach_timebase_info_data_t()
mach_timebase_info(&timebase)
func ticksToMs(_ ticks: Int64) -> Double { Double(ticks) * Double(timebase.numer) / Double(timebase.denom) / 1e6 }

let args = CommandLine.arguments

// MARK: make

func makeMovie(_ path: String, seconds: Int, width: Int, height: Int) -> Bool {
    let url = URL(fileURLWithPath: path)
    try? FileManager.default.removeItem(at: url)
    guard let writer = try? AVAssetWriter(outputURL: url, fileType: .mov) else { return false }
    let input = AVAssetWriterInput(mediaType: .video, outputSettings: [
        AVVideoCodecKey: AVVideoCodecType.h264, AVVideoWidthKey: width, AVVideoHeightKey: height,
        AVVideoCompressionPropertiesKey: [AVVideoAverageBitRateKey: 12_000_000, AVVideoMaxKeyFrameIntervalKey: 60],
    ])
    input.expectsMediaDataInRealTime = false
    let adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: input, sourcePixelBufferAttributes: [
        kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
        kCVPixelBufferWidthKey as String: width, kCVPixelBufferHeightKey as String: height,
    ])
    writer.add(input)
    guard writer.startWriting() else { say("writer: \(String(describing: writer.error))"); return false }
    writer.startSession(atSourceTime: .zero)
    let fps = 30, total = seconds * fps
    let font = NSFont.monospacedSystemFont(ofSize: CGFloat(height) / 60, weight: .regular)
    for index in 0..<total {
        while !input.isReadyForMoreMediaData { usleep(2000) }
        guard let pool = adaptor.pixelBufferPool else { return false }
        var made: CVPixelBuffer?
        CVPixelBufferPoolCreatePixelBuffer(nil, pool, &made)
        guard let buffer = made else { return false }
        CVPixelBufferLockBaseAddress(buffer, [])
        let space = CGColorSpaceCreateDeviceRGB()
        if let context = CGContext(data: CVPixelBufferGetBaseAddress(buffer), width: width, height: height, bitsPerComponent: 8,
                                   bytesPerRow: CVPixelBufferGetBytesPerRow(buffer), space: space,
                                   bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue) {
            let t = Double(index) / Double(fps)
            context.setFillColor(CGColor(red: 0.12, green: 0.13, blue: 0.16, alpha: 1))
            context.fill(CGRect(x: 0, y: 0, width: width, height: height))
            // Windows that move, a sidebar, scrolling text lines and a cursor: a screen share's look and its motion.
            context.setFillColor(CGColor(red: 0.2, green: 0.22, blue: 0.27, alpha: 1))
            context.fill(CGRect(x: 0, y: 0, width: width / 6, height: height))
            for w in 0..<3 {
                let x = Double(width) * (0.2 + 0.25 * Double(w)) + 60 * sin(t + Double(w))
                let y = Double(height) * 0.2 + 40 * cos(t * 0.7 + Double(w))
                context.setFillColor(CGColor(red: 0.85 - 0.2 * Double(w), green: 0.86, blue: 0.9, alpha: 1))
                context.fill(CGRect(x: x, y: y, width: Double(width) * 0.22, height: Double(height) * 0.6))
            }
            let graphics = NSGraphicsContext(cgContext: context, flipped: false)
            NSGraphicsContext.saveGraphicsState()
            NSGraphicsContext.current = graphics
            let lines = 40
            for line in 0..<lines {
                let n = (index / 3 + line) % 997
                let text = "line \(n): the quick brown fox \(String(repeating: "jumps ", count: 1 + n % 7)) t=\(String(format: "%.2f", t))"
                (text as NSString).draw(at: CGPoint(x: Double(width) * 0.22, y: Double(height) * (0.2 + 0.015 * Double(line))),
                                        withAttributes: [.font: font, .foregroundColor: NSColor.black])
            }
            NSGraphicsContext.restoreGraphicsState()
            context.setFillColor(CGColor(red: 1, green: 1, blue: 1, alpha: 1))
            let cx = Double(width) * (0.5 + 0.4 * sin(t * 0.9)), cy = Double(height) * (0.5 + 0.4 * cos(t * 1.3))
            context.fill(CGRect(x: cx, y: cy, width: 24, height: 36))
        }
        CVPixelBufferUnlockBaseAddress(buffer, [])
        if !adaptor.append(buffer, withPresentationTime: CMTime(value: CMTimeValue(index), timescale: CMTimeScale(fps))) {
            say("append failed at \(index): \(String(describing: writer.error))"); return false
        }
    }
    input.markAsFinished()
    let done = DispatchSemaphore(value: 0)
    writer.finishWriting { done.signal() }
    done.wait()
    return writer.status == .completed
}

if args.count >= 2, args[1] == "make" {
    guard args.count >= 6, let s = Int(args[3]), let w = Int(args[4]), let h = Int(args[5]) else { exit(2) }
    let started = Date()
    let ok = makeMovie(args[2], seconds: s, width: w, height: h)
    let size = (try? FileManager.default.attributesOfItem(atPath: args[2])[.size] as? Int) ?? 0
    say("made \(args[2]) \(s)s \(w)x\(h) \(size) bytes in \(String(format: "%.1f", Date().timeIntervalSince(started)))s ok=\(ok)")
    exit(ok ? 0 : 1)
}

guard args.count >= 7, args[1] == "drop", let cmuxPid = pid_t(args[4]) else {
    FileHandle.standardError.write(Data("usage: droplat make OUT SECONDS W H | droplat drop OUT_JSON SHOTS CMUX_PID FILE LABEL [SETTLE_S]\n".utf8))
    exit(2)
}
let outFile = args[2], shotsDir = args[3], filePath = args[5], label = args[6]
let settle = args.count > 7 ? Double(args[7]) ?? 10 : 10
var result: [String: Any] = ["label": label, "file": (filePath as NSString).lastPathComponent]
func finish(_ status: String) -> Never {
    result["status"] = status
    if status != "ok" { print("DROPLAT \(label) blocked: \(status)") }
    if let data = try? JSONSerialization.data(withJSONObject: result, options: [.prettyPrinted, .sortedKeys]) {
        try? data.write(to: URL(fileURLWithPath: outFile))
    }
    exit(status == "ok" ? 0 : 1)
}

// MARK: accessibility

func attr<T>(_ element: AXUIElement, _ name: String) -> T? {
    var value: CFTypeRef?
    guard AXUIElementCopyAttributeValue(element, name as CFString, &value) == .success else { return nil }
    return value as? T
}
func frame(_ element: AXUIElement) -> CGRect? {
    var pos = CGPoint.zero, size = CGSize.zero
    guard let p: AXValue = attr(element, kAXPositionAttribute), let s: AXValue = attr(element, kAXSizeAttribute),
          AXValueGetValue(p, .cgPoint, &pos), AXValueGetValue(s, .cgSize, &size) else { return nil }
    return CGRect(origin: pos, size: size)
}
func setFrame(_ element: AXUIElement, _ rect: CGRect) {
    var pos = rect.origin, size = rect.size
    if let v = AXValueCreate(.cgPoint, &pos) { AXUIElementSetAttributeValue(element, kAXPositionAttribute as CFString, v) }
    if let v = AXValueCreate(.cgSize, &size) { AXUIElementSetAttributeValue(element, kAXSizeAttribute as CFString, v) }
}
/// The deepest-first element under `root` naming `names` (a Finder icon's or row's title, value or description).
func findNamed(_ root: AXUIElement, _ names: Set<String>, depth: Int = 0) -> AXUIElement? {
    guard depth < 14 else { return nil }
    for key in [kAXTitleAttribute, kAXValueAttribute, kAXDescriptionAttribute, "AXFilename"] {
        if let text: String = attr(root, key), names.contains(text), let f = frame(root), f.width > 4, f.height > 4 { return root }
    }
    let children: [AXUIElement] = attr(root, kAXChildrenAttribute) ?? []
    for child in children { if let hit = findNamed(child, names, depth: depth + 1) { return hit } }
    return nil
}

// MARK: windows and capture

func cmuxWindow(_ pid: pid_t) -> (CGWindowID, CGRect)? {
    guard let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] else { return nil }
    var best: (CGWindowID, CGRect)?, area: CGFloat = 0
    for w in list {
        guard (w[kCGWindowOwnerPID as String] as? Int).map({ pid_t($0) }) == pid, (w[kCGWindowLayer as String] as? Int) == 0,
              let b = w[kCGWindowBounds as String] as? NSDictionary, let r = CGRect(dictionaryRepresentation: b as CFDictionary),
              let id = w[kCGWindowNumber as String] as? Int else { continue }
        if r.width * r.height > area { area = r.width * r.height; best = (CGWindowID(id), r) }
    }
    return best
}

final class Capture: NSObject, SCStreamOutput, @unchecked Sendable {
    let queue = DispatchQueue(label: "droplat.frames", qos: .userInteractive)
    let tile = 8
    var width = 0, height = 0
    var frames: [(t: UInt64, tiles: [UInt64])] = []
    var kept: [Int: CGImage] = [:]   // frame index -> image, for frames that changed (capped)
    var lastTiles: [UInt64] = []
    var recording = true
    var keep = false             // images are kept from just before the drag on (a full window image is tens of MB)
    var lastImage: CGImage?

    func stream(_ stream: SCStream, didOutputSampleBuffer sample: CMSampleBuffer, of type: SCStreamOutputType) {
        guard recording, type == .screen, sample.isValid,
              let attachments = CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: false) as? [[SCStreamFrameInfo: Any]],
              let info = attachments.first, let raw = info[.status] as? Int, SCFrameStatus(rawValue: raw) == .complete,
              let buffer = sample.imageBuffer else { return }
        let shown = (info[.displayTime] as? UInt64) ?? mach_absolute_time()
        CVPixelBufferLockBaseAddress(buffer, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
        let w = CVPixelBufferGetWidth(buffer), h = CVPixelBufferGetHeight(buffer), rb = CVPixelBufferGetBytesPerRow(buffer)
        guard let base = CVPixelBufferGetBaseAddress(buffer) else { return }
        if w != width || h != height { width = w; height = h; frames.removeAll(); kept.removeAll() }
        let tx = (w + tile - 1) / tile, ty = (h + tile - 1) / tile
        var tiles = [UInt64](repeating: 1469598103934665603, count: tx * ty)
        for y in 0..<h {
            let row = base.advanced(by: y * rb).assumingMemoryBound(to: UInt32.self), trow = (y / tile) * tx
            for x in 0..<w {
                let i = trow + x / tile
                tiles[i] = (tiles[i] ^ UInt64(row[x])) &* 1099511628211
            }
        }
        if tiles != lastTiles || lastImage == nil, keep || lastImage == nil, let image = image(base, w, h, rb) {
            lastImage = image
            if keep, kept.count < 60 { kept[frames.count] = image }
        }
        lastTiles = tiles
        frames.append((shown, tiles))
    }

    func image(_ base: UnsafeMutableRawPointer, _ w: Int, _ h: Int, _ rb: Int) -> CGImage? {
        guard let copy = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                                   bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue),
              let dst = copy.data else { return nil }
        let drb = copy.bytesPerRow
        for y in 0..<h { memcpy(dst + y * drb, base + y * rb, w * 4) }
        return copy.makeImage()
    }

}

func save(_ image: CGImage?, _ name: String) {
    guard let image, let dest = CGImageDestinationCreateWithURL(URL(fileURLWithPath: "\(shotsDir)/\(name).png") as CFURL, "public.png" as CFString, 1, nil) else { return }
    CGImageDestinationAddImage(dest, image, nil)
    CGImageDestinationFinalize(dest)
}

// MARK: drop

let permissions: [String: Bool] = ["screen_capture": CGPreflightScreenCaptureAccess(), "post_event": CGPreflightPostEventAccess(),
                                   "accessibility": AXIsProcessTrusted()]
say("permissions \(permissions)")
result["permissions"] = permissions
guard FileManager.default.fileExists(atPath: filePath) else { finish("no file at \(filePath)") }
guard let cmuxRect = cmuxWindow(cmuxPid)?.1 else { finish("no cmux window for pid \(cmuxPid)") }
result["cmux_window"] = ["x": cmuxRect.minX, "y": cmuxRect.minY, "w": cmuxRect.width, "h": cmuxRect.height]

let name = (filePath as NSString).lastPathComponent
let names: Set<String> = [name, (name as NSString).deletingPathExtension]
guard let finderApp = NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.finder").first else { finish("Finder not running") }
let finder = AXUIElementCreateApplication(finderApp.processIdentifier)
var foundItem: AXUIElement?, foundWindow: AXUIElement?
for _ in 0..<30 {
    let windows: [AXUIElement] = attr(finder, kAXWindowsAttribute) ?? []
    for window in windows { if let hit = findNamed(window, names) { foundItem = hit; foundWindow = window; break } }
    if foundItem != nil { break }
    pump(0.3)
}
guard let item = foundItem, let finderWindow = foundWindow else { finish(permissions["accessibility"]! ? "no Finder item named \(name)" : "no accessibility permission (Finder's item cannot be found)") }
// The Finder window over the top of the cmux window, clear of the composer at its bottom.
let finderTarget = CGRect(x: cmuxRect.minX + 40, y: cmuxRect.minY + 60, width: min(560, cmuxRect.width - 80), height: min(320, cmuxRect.height * 0.4))
setFrame(finderWindow, finderTarget)
AXUIElementPerformAction(finderWindow, kAXRaiseAction as CFString)
pump(0.8)
guard let itemRect = frame(item) else { finish("Finder item has no frame") }
let start = CGPoint(x: itemRect.midX, y: itemRect.midY)
let target = CGPoint(x: cmuxRect.midX, y: cmuxRect.maxY - 70)
result["drag"] = ["from": [start.x, start.y], "to": [target.x, target.y], "finder": [finderTarget.minX, finderTarget.minY, finderTarget.width, finderTarget.height]]
if finderTarget.contains(target) { finish("the Finder window would cover the composer (cmux window too short: \(cmuxRect))") }

guard let content: SCShareableContent = {
    let s = DispatchSemaphore(value: 0); var c: SCShareableContent?
    SCShareableContent.getExcludingDesktopWindows(false, onScreenWindowsOnly: true) { got, error in
        if let error { say("SCShareableContent: \(error)") }; c = got; s.signal() }
    _ = s.wait(timeout: .now() + 10); return c
}(), let scWindow = content.windows.first(where: { $0.owningApplication?.processID == cmuxPid && $0.frame.width * $0.frame.height >= cmuxRect.width * cmuxRect.height * 0.9 })
else { finish("ScreenCaptureKit lists no cmux window (Screen Recording permission?)") }
let config = SCStreamConfiguration()
config.width = Int(scWindow.frame.width); config.height = Int(scWindow.frame.height)
config.minimumFrameInterval = CMTime(value: 1, timescale: 240)
config.queueDepth = 6
config.pixelFormat = kCVPixelFormatType_32BGRA
config.showsCursor = false
let capture = Capture()
let stream = SCStream(filter: SCContentFilter(desktopIndependentWindow: scWindow), configuration: config, delegate: nil)
do { try stream.addStreamOutput(capture, type: .screen, sampleHandlerQueue: capture.queue) } catch { finish("addStreamOutput: \(error)") }
do {
    let s = DispatchSemaphore(value: 0); var failed: Error?
    stream.startCapture { error in failed = error; s.signal() }
    _ = s.wait(timeout: .now() + 10)
    if let failed { finish("startCapture: \(failed)") }
}

func mouse(_ type: CGEventType, _ p: CGPoint) {
    CGEvent(mouseEventSource: CGEventSource(stateID: .hidSystemState), mouseType: type, mouseCursorPosition: p, mouseButton: .left)?.post(tap: .cghidEventTap)
}
mouse(.mouseMoved, start)
pump(1.2) // quiet window: tiles that change by themselves (a caret, a spinner) are noise
let quietFrom = capture.queue.sync { capture.frames.count }
pump(0.6)
capture.queue.sync { capture.keep = true; if let image = capture.lastImage { capture.kept[max(0, capture.frames.count - 1)] = image } }
pump(0.2)
let tDown = mach_absolute_time()
mouse(.leftMouseDown, start)
pump(0.15)
for step in 1...14 {
    let f = Double(step) / 14
    mouse(.leftMouseDragged, CGPoint(x: start.x + (target.x - start.x) * f, y: start.y + (target.y - start.y) * f))
    pump(0.03)
}
for wiggle in 0..<6 { mouse(.leftMouseDragged, CGPoint(x: target.x + Double(wiggle % 2), y: target.y)); pump(0.05) }
let t0 = mach_absolute_time()
let wallUp = Date().timeIntervalSince1970
mouse(.leftMouseUp, target)
pump(settle)
capture.queue.sync { capture.recording = false }
_ = { let s = DispatchSemaphore(value: 0); stream.stopCapture { _ in s.signal() }; _ = s.wait(timeout: .now() + 5) }()
result["mouse_up_unix"] = wallUp

let frames = capture.queue.sync { capture.frames }
guard frames.count > 10, let fin = frames.last?.tiles else { finish("too few frames (\(frames.count))") }
let i0 = max(0, (frames.lastIndex { $0.t < tDown } ?? 0)), i1 = max(0, (frames.lastIndex { $0.t < t0 } ?? 0))
let b0 = frames[i0].tiles, b1 = frames[i1].tiles
var noise = Set<Int>()
for i in stride(from: max(1, quietFrom), to: i0, by: 1) { for (k, v) in frames[i].tiles.enumerated() where v != frames[i - 1].tiles[k] { noise.insert(k) } }
let changed = (0..<fin.count).filter { fin[$0] != b0[$0] && !noise.contains($0) }
result["tiles_changed"] = changed.count
result["noise_tiles"] = noise.count
result["frames"] = frames.count
if changed.isEmpty { save(capture.kept[i0], "\(label)-b0"); save(capture.lastImage, "\(label)-final"); finish("nothing changed in the cmux window: the drop did not take") }
var chip: Int?, settled: Int?
for i in (i1 + 1)..<frames.count {
    let tiles = frames[i].tiles
    let fresh = changed.reduce(0) { $0 + ((tiles[$1] != b0[$1] && tiles[$1] != b1[$1]) ? 1 : 0) }
    if chip == nil, fresh * 4 >= changed.count { chip = i }
    let matching = changed.reduce(0) { $0 + (tiles[$1] == fin[$1] ? 1 : 0) }
    if matching * 100 >= changed.count * 95 { if settled == nil { settled = i } } else { settled = nil }
}
let ms = { (i: Int?) -> Double? in i.map { ticksToMs(Int64(frames[$0].t) - Int64(t0)) } }
let chipMs = ms(chip), settleMs = ms(settled)
var hz = 0.0
if frames.count > 2 { hz = Double(frames.count - 1) / (ticksToMs(Int64(frames.last!.t) - Int64(frames.first!.t)) / 1000) }
result["chip_ms"] = chipMs.map { $0 as Any } ?? NSNull()
result["settle_ms"] = settleMs.map { $0 as Any } ?? NSNull()
result["capture_hz"] = hz
// Every frame's change count after the drop: the attachment's looks over time, for reading.
result["timeline"] = ((i1)..<frames.count).compactMap { i -> [String: Any]? in
    guard i == i1 || frames[i].tiles != frames[i - 1].tiles else { return nil }
    let tiles = frames[i].tiles
    return ["ms": ticksToMs(Int64(frames[i].t) - Int64(t0)),
            "fresh": changed.reduce(0) { $0 + ((tiles[$1] != b0[$1] && tiles[$1] != b1[$1]) ? 1 : 0) },
            "final": changed.reduce(0) { $0 + (tiles[$1] == fin[$1] ? 1 : 0) }]
}
func nearestKept(_ i: Int?) -> CGImage? { guard let i else { return nil }; return capture.kept.filter { $0.key <= i }.max { $0.key < $1.key }?.value }
func finalImage() -> CGImage? { capture.lastImage }
save(nearestKept(i0), "\(label)-b0"); save(nearestKept(i1), "\(label)-b1"); save(nearestKept(chip), "\(label)-chip")
save(nearestKept(settled), "\(label)-settle"); save(finalImage(), "\(label)-final")
let fmt = { (v: Double?) in v.map { String(format: "%.1f", $0) } ?? "none" }
print("DROPLAT \(label) chip_ms \(fmt(chipMs)) settle_ms \(fmt(settleMs)) tiles \(changed.count) frames \(frames.count) hz \(String(format: "%.0f", hz))")
finish("ok")
