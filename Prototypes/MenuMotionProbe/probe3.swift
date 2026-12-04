// The dismiss side by side: the system NSMenu's close and cmux's (MenuDismissMotion's keyframes as Core
// Animation plays them on a menu card's layer), each read the same way through the window server: every
// ~8 ms the menu's window image (CGWindowListCreateImage) and, for the system menu, its window alpha.
// Writes OUT/compare.jsonl (t, opacity) and OUT/frames/{native,cmux}_NNN.png on a busy backdrop, one per
// 1/120 s, for the clip (ffmpeg hstack). `swiftc -O probe3.swift -o probe3 && ./probe3 OUT KEYFRAMES_JSON`.
import AppKit
import CoreGraphics
import QuartzCore

setvbuf(stdout, nil, _IONBF, 0)
let outDir = CommandLine.arguments.count > 1 ? CommandLine.arguments[1] : "/tmp/menu-probe3"
let keyframes: [Float] = CommandLine.arguments.count > 2
    ? ((try? JSONDecoder().decode([Float].self, from: Data(CommandLine.arguments[2].utf8))) ?? [])
    : []
try? FileManager.default.createDirectory(atPath: outDir + "/frames", withIntermediateDirectories: true)
let pid = getpid()

typealias CreateImage = @convention(c) (CGRect, UInt32, UInt32, UInt32) -> Unmanaged<CGImage>?
let createImage: CreateImage? = dlsym(UnsafeMutableRawPointer(bitPattern: -2), "CGWindowListCreateImage").map { unsafeBitCast($0, to: CreateImage.self) }

struct Frame { let t: Double; let alpha: Double; let image: CGImage? }

/// Samples one window (the first of ours above layer 0 matching `match`) every ~8 ms on a thread.
final class Sampler: @unchecked Sendable {
    private let lock = NSLock()
    private var frames: [Frame] = []
    private var running = false
    func start(match: @escaping @Sendable (Int, CGRect) -> Bool) {
        lock.lock(); frames = []; running = true; lock.unlock()
        Thread.detachNewThread { [self] in
            while true {
                lock.lock(); let go = running; lock.unlock()
                if !go { break }
                let t = CACurrentMediaTime()
                let list = (CGWindowListCopyWindowInfo([.optionOnScreenOnly], kCGNullWindowID) as? [[String: Any]]) ?? []
                var frame = Frame(t: t, alpha: -1, image: nil)
                for w in list where (w[kCGWindowOwnerPID as String] as? Int32) == pid {
                    let layer = w[kCGWindowLayer as String] as? Int ?? 0
                    let b = w[kCGWindowBounds as String] as? [String: Double] ?? [:]
                    let rect = CGRect(x: b["X"] ?? 0, y: b["Y"] ?? 0, width: b["Width"] ?? 0, height: b["Height"] ?? 0)
                    guard match(layer, rect) else { continue }
                    let id = w[kCGWindowNumber as String] as? UInt32 ?? 0
                    let image = createImage?(.null, 8, id, 1)?.takeRetainedValue()
                    frame = Frame(t: t, alpha: w[kCGWindowAlpha as String] as? Double ?? -1, image: image)
                    break
                }
                lock.lock(); frames.append(frame); lock.unlock()
                usleep(7000)
            }
        }
    }
    func stop() -> [Frame] {
        lock.lock(); running = false; let out = frames; lock.unlock()
        return out
    }
}

/// Mean alpha of the middle of `image` (premultiplied BGRA), 0...1: how opaque the card is.
func meanAlpha(_ image: CGImage?) -> Double {
    guard let image, image.width > 0, image.height > 0, let data = image.dataProvider?.data, let bytes = CFDataGetBytePtr(data) else { return 0 }
    let bpr = image.bytesPerRow
    var sum = 0.0, n = 0.0
    for y in stride(from: image.height / 4, to: image.height * 3 / 4, by: 3) {
        for x in stride(from: image.width / 4, to: image.width * 3 / 4, by: 3) {
            sum += Double(bytes[y * bpr + x * 4 + 3]) / 255; n += 1
        }
    }
    return n > 0 ? sum / n : 0
}

/// One clip frame: `image` at `alpha` over a busy backdrop, `size` points at 2x.
func writeFrame(_ image: CGImage?, alpha: Double, size: CGSize, label: String, to path: String) {
    let scale: CGFloat = 2
    let w = Int(size.width * scale), h = Int(size.height * scale)
    guard let ctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                              bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return }
    ctx.setFillColor(CGColor(gray: 0.12, alpha: 1)); ctx.fill(CGRect(x: 0, y: 0, width: w, height: h))
    let colors: [CGColor] = [CGColor(red: 0.9, green: 0.3, blue: 0.3, alpha: 0.6), CGColor(red: 0.3, green: 0.7, blue: 0.4, alpha: 0.6),
                             CGColor(red: 0.3, green: 0.5, blue: 0.95, alpha: 0.6), CGColor(red: 0.95, green: 0.75, blue: 0.2, alpha: 0.6)]
    for i in 0..<(w / 60 + h / 60 + 2) {
        ctx.setFillColor(colors[i % colors.count])
        let x = CGFloat(i * 120 - h)
        ctx.move(to: CGPoint(x: x, y: 0)); ctx.addLine(to: CGPoint(x: x + 60, y: 0))
        ctx.addLine(to: CGPoint(x: x + 60 + CGFloat(h), y: CGFloat(h))); ctx.addLine(to: CGPoint(x: x + CGFloat(h), y: CGFloat(h)))
        ctx.closePath(); ctx.fillPath()
    }
    if let image {
        ctx.setAlpha(CGFloat(alpha))
        let iw = CGFloat(image.width), ih = CGFloat(image.height)
        ctx.draw(image, in: CGRect(x: (CGFloat(w) - iw) / 2, y: (CGFloat(h) - ih) / 2, width: iw, height: ih))
        ctx.setAlpha(1)
    }
    let attrs: [NSAttributedString.Key: Any] = [.font: NSFont.boldSystemFont(ofSize: 28), .foregroundColor: NSColor.white]
    let nsctx = NSGraphicsContext(cgContext: ctx, flipped: false)
    NSGraphicsContext.saveGraphicsState(); NSGraphicsContext.current = nsctx
    (label as NSString).draw(at: CGPoint(x: 24, y: 20), withAttributes: attrs)
    NSGraphicsContext.restoreGraphicsState()
    guard let out = ctx.makeImage(), let dest = CGImageDestinationCreateWithURL(URL(fileURLWithPath: path) as CFURL, "public.png" as CFString, 1, nil) else { return }
    CGImageDestinationAddImage(dest, out, nil); CGImageDestinationFinalize(dest)
}

final class Probe: NSObject, NSApplicationDelegate {
    let sampler = Sampler()
    var window: NSWindow!
    var lines: [String] = []
    var nativeFrames: [Frame] = [], cmuxFrames: [Frame] = []
    var nativeDismiss = 0.0, cmuxDismiss = 0.0
    let titles = ["New Workspace in Group", "Move to New Window", "Close All in Group", "Pin Group", "Move to Top", "Ungroup"]

    func applicationDidFinishLaunching(_ note: Notification) {
        window = NSWindow(contentRect: NSRect(x: 80, y: 200, width: 600, height: 500), styleMask: [.titled], backing: .buffered, defer: false)
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
        DispatchQueue.main.asyncAfter(deadline: .now() + 1) { self.native() }
    }

    func native() {
        let menu = NSMenu(title: "probe")
        for title in titles { menu.addItem(withTitle: title, action: nil, keyEquivalent: "") }
        sampler.start { layer, _ in layer > 0 }
        let t = Timer(timeInterval: 0.5, repeats: false) { _ in self.nativeDismiss = CACurrentMediaTime(); menu.cancelTracking() }
        RunLoop.main.add(t, forMode: .common)
        menu.popUp(positioning: nil, at: NSPoint(x: 100, y: 450), in: window.contentView)
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) {
            self.nativeFrames = self.sampler.stop()
            self.mine()
        }
    }

    func mine() {
        let size = CGSize(width: 216, height: CGFloat(titles.count) * 24 + 10)
        let panel = NSPanel(contentRect: NSRect(x: 400, y: 300, width: size.width, height: size.height), styleMask: [.borderless, .nonactivatingPanel],
                            backing: .buffered, defer: false)
        panel.level = .popUpMenu
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.animationBehavior = .none
        let effect = NSVisualEffectView(frame: NSRect(origin: .zero, size: size))
        effect.material = .menu
        effect.blendingMode = .behindWindow
        effect.state = .active
        effect.wantsLayer = true
        effect.layer?.cornerRadius = 10
        effect.layer?.masksToBounds = true
        for (i, title) in titles.enumerated() {
            let label = NSTextField(labelWithString: title)
            label.font = .menuFont(ofSize: 13)
            label.frame = NSRect(x: 14, y: size.height - 5 - CGFloat(i + 1) * 24 + 4, width: size.width - 28, height: 17)
            effect.addSubview(label)
        }
        let content = NSView(frame: effect.frame)
        content.wantsLayer = true
        content.addSubview(effect)
        panel.contentView = content
        panel.orderFrontRegardless()
        sampler.start { layer, rect in layer > 0 && abs(rect.width - size.width) < 1 }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
            self.cmuxDismiss = CACurrentMediaTime()
            let layer = content.layer!
            let animation = CAKeyframeAnimation(keyPath: "opacity")
            animation.values = keyframes.map { NSNumber(value: $0) }
            animation.keyTimes = keyframes.indices.map { NSNumber(value: Double($0) / Double(max(keyframes.count - 1, 1))) }
            animation.duration = Double(keyframes.count - 1) / 120
            animation.fillMode = .forwards
            animation.isRemovedOnCompletion = false
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            layer.opacity = 0
            CATransaction.commit()
            layer.add(animation, forKey: "opacity")
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.9) {
            self.cmuxFrames = self.sampler.stop()
            panel.orderOut(nil)
            self.write(size: size)
        }
    }

    func write(size: CGSize) {
        func series(_ frames: [Frame], from start: Double, native: Bool) -> [(Double, Double, CGImage?)] {
            // The card's opacity: the window alpha for the system menu (AppKit fades the window), the image's
            // own alpha against its first full frame for cmux (it fades the layer, the window stays at 1).
            let base = frames.first(where: { $0.image != nil }).map { meanAlpha($0.image) } ?? 1
            return frames.map { f in
                let opacity = f.image == nil ? 0 : native ? max(f.alpha, 0) : meanAlpha(f.image) / max(base, 0.001)
                return ((f.t - start) * 1000, min(opacity, 1), f.image)
            }
        }
        let n = series(nativeFrames, from: nativeDismiss, native: true)
        let c = series(cmuxFrames, from: cmuxDismiss, native: false)
        for (name, s) in [("native", n), ("cmux", c)] {
            for (t, o, _) in s where t > -60 && t < 320 {
                lines.append("{\"who\":\"\(name)\",\"t_ms\":\(String(format: "%.1f", t)),\"opacity\":\(String(format: "%.3f", o))}")
            }
        }
        try? lines.joined(separator: "\n").write(toFile: outDir + "/compare.jsonl", atomically: true, encoding: .utf8)
        // One clip frame per 1/120 s from 40 ms before the dismiss to 300 ms after, the nearest sample each.
        let canvas = CGSize(width: 420, height: 300)
        var index = 0
        for step in stride(from: -40.0, through: 300.0, by: 1000.0 / 120) {
            for (name, s) in [("native", n), ("cmux", c)] {
                guard let near = s.min(by: { abs($0.0 - step) < abs($1.0 - step) }) else { continue }
                let label = name == "native" ? "System menu  \(Int(step)) ms" : "cmux  \(Int(step)) ms"
                let image = near.1 > 0.001 ? near.2 ?? s.first(where: { $0.2 != nil })?.2 : nil
                writeFrame(image, alpha: name == "native" ? near.1 : 1, size: canvas, label: label,
                           to: String(format: "%@/frames/%@_%03d.png", outDir, name, index))
            }
            index += 1
        }
        print("wrote \(lines.count) samples, \(index) frame pairs -> \(outDir)")
        NSApp.terminate(nil)
    }
}

let app = NSApplication.shared
app.setActivationPolicy(.regular)
let probe = Probe()
app.delegate = probe
app.run()
