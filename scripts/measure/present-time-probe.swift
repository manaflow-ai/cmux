// What macOS reports as a Metal drawable's presentedTime, per layer setting, on this Mac's own display.
// Goal screen-share-viewer-present: the viewer's replay counted every frame as unpresented (presentedTime 0)
// though the window was visible, on the active Space and not occluded. This isolates the layer setting.
// Prints `PTP mode=<name> frames=N presented=K first=<s> p50_gap_ms=<ms>` per mode, then
// `PTP lat mode=<name> n=N p50_ms=.. p95_ms=.. min_ms=.. max_ms=..`: commit to presentedTime (both CACurrentMediaTime
// seconds). The `*_timer` modes feed at a fixed 60 Hz with fixed deadlines (what the replay does, so the frame keeps
// one phase against the vsync), `*_jitter` adds a random 0-16 ms to every gap (a live stream's random phase).
import AppKit
import Metal
import QuartzCore

let app = NSApplication.shared
app.setActivationPolicy(.regular)
let device = MTLCreateSystemDefaultDevice()!
let queue = device.makeCommandQueue()!
let window = NSWindow(contentRect: NSRect(x: 200, y: 200, width: 1024, height: 768), styleMask: [.titled], backing: .buffered, defer: false)
let view = NSView(frame: window.contentView!.bounds)
let layer = CAMetalLayer()
layer.device = device
layer.pixelFormat = .bgra8Unorm
layer.framebufferOnly = true
layer.maximumDrawableCount = 3
layer.isOpaque = true
layer.drawableSize = CGSize(width: 1024, height: 768)
view.wantsLayer = true
view.layer = layer
window.contentView = view
window.makeKeyAndOrderFront(nil)
app.activate(ignoringOtherApps: true)

enum Pace { case drift, timer, jitter }
struct Mode {
    let name: String; let sync: Bool; let transaction: Bool; let minDuration: Double?
    var pace = Pace.drift; var drawables = 3
}
let modes = [
    Mode(name: "sync_off", sync: false, transaction: false, minDuration: nil),
    Mode(name: "sync_on", sync: true, transaction: false, minDuration: nil),
    Mode(name: "sync_off_transaction", sync: false, transaction: true, minDuration: nil),
    Mode(name: "sync_on_afterMin", sync: true, transaction: false, minDuration: 1.0 / 60.0),
    Mode(name: "sync_off_timer", sync: false, transaction: false, minDuration: nil, pace: .timer),
    Mode(name: "sync_off_jitter", sync: false, transaction: false, minDuration: nil, pace: .jitter),
    Mode(name: "sync_off_timer_2drawables", sync: false, transaction: false, minDuration: nil, pace: .timer, drawables: 2),
    Mode(name: "sync_on_timer", sync: true, transaction: false, minDuration: nil, pace: .timer),
]
let frames = 90
var index = 0

func run(_ mode: Mode, done: @escaping () -> Void) {
    layer.displaySyncEnabled = mode.sync
    layer.presentsWithTransaction = mode.transaction
    layer.maximumDrawableCount = mode.drawables
    var times: [Double] = []
    var latencies: [Double] = []
    var timer: DispatchSourceTimer?
    let lock = NSLock()
    var sent = 0
    var finished = false
    func tick() {
        guard sent < frames else {
            // The timer keeps firing while the last frames settle: report once.
            if finished { return }
            finished = true
            timer?.cancel()
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
                lock.lock(); let t = times; lock.unlock()
                let shown = t.filter { $0 > 0 }.sorted()
                let gaps = zip(shown, shown.dropFirst()).map { ($1 - $0) * 1000 }.sorted()
                let p50 = gaps.isEmpty ? -1 : gaps[gaps.count / 2]
                print("PTP mode=\(mode.name) frames=\(t.count) presented=\(shown.count) first=\(shown.first ?? 0) p50_gap_ms=\(p50)")
                lock.lock(); let lat = latencies.sorted(); lock.unlock()
                if lat.isEmpty { print("PTP lat mode=\(mode.name) n=0") } else {
                    print("PTP lat mode=\(mode.name) n=\(lat.count) p50_ms=\(lat[lat.count / 2]) p95_ms=\(lat[min(lat.count - 1, lat.count * 95 / 100)]) min_ms=\(lat[0]) max_ms=\(lat[lat.count - 1])")
                }
                fflush(stdout)
                done()
            }
            return
        }
        sent += 1
        if let drawable = layer.nextDrawable(), let commands = queue.makeCommandBuffer() {
            let pass = MTLRenderPassDescriptor()
            pass.colorAttachments[0].texture = drawable.texture
            pass.colorAttachments[0].loadAction = .clear
            pass.colorAttachments[0].storeAction = .store
            let v = Double(sent % 2)
            pass.colorAttachments[0].clearColor = MTLClearColor(red: v, green: 0.3, blue: 1 - v, alpha: 1)
            commands.makeRenderCommandEncoder(descriptor: pass)?.endEncoding()
            let committed = CACurrentMediaTime()
            drawable.addPresentedHandler { shown in
                lock.lock()
                times.append(shown.presentedTime)
                if shown.presentedTime > 0 { latencies.append((shown.presentedTime - committed) * 1000) }
                lock.unlock()
            }
            if let m = mode.minDuration { commands.present(drawable, afterMinimumDuration: m) } else { commands.present(drawable) }
            commands.commit()
        }
        switch mode.pace {
        case .drift: DispatchQueue.main.asyncAfter(deadline: .now() + 1.0 / 60.0) { tick() }
        case .jitter: DispatchQueue.main.asyncAfter(deadline: .now() + 1.0 / 60.0 + Double.random(in: 0 ... 0.016)) { tick() }
        case .timer: break  // the timer below fires the next one
        }
    }
    if mode.pace == .timer {
        let source = DispatchSource.makeTimerSource(queue: .main)
        source.schedule(deadline: .now(), repeating: 1.0 / 60.0, leeway: .nanoseconds(0))
        source.setEventHandler { tick() }
        timer = source
        source.resume()
        return
    }
    tick()
}

func next() {
    guard index < modes.count else { print("PTP done occlusion=\(window.occlusionState.contains(.visible)) screen=\(window.screen?.frame ?? .zero)"); exit(0) }
    let mode = modes[index]; index += 1
    run(mode) { next() }
}
DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { next() }
DispatchQueue.main.asyncAfter(deadline: .now() + 120) { print("PTP timeout"); exit(2) }
app.run()
