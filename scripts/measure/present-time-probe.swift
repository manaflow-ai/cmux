// What macOS reports as a Metal drawable's presentedTime, per layer setting, on this Mac's own display.
// Goal screen-share-viewer-present: the viewer's replay counted every frame as unpresented (presentedTime 0)
// though the window was visible, on the active Space and not occluded. This isolates the layer setting.
// Prints `PTP mode=<name> frames=N presented=K first=<s> p50_gap_ms=<ms>` per mode.
import AppKit
import Metal
import QuartzCore

let app = NSApplication.shared
app.setActivationPolicy(.regular)
let device = MTLCreateSystemDefaultDevice()!
let queue = device.makeCommandQueue()!
let window = NSWindow(contentRect: NSRect(x: 200, y: 200, width: 640, height: 360), styleMask: [.titled], backing: .buffered, defer: false)
let view = NSView(frame: window.contentView!.bounds)
let layer = CAMetalLayer()
layer.device = device
layer.pixelFormat = .bgra8Unorm
layer.framebufferOnly = true
layer.maximumDrawableCount = 3
layer.isOpaque = true
layer.drawableSize = CGSize(width: 1280, height: 720)
view.wantsLayer = true
view.layer = layer
window.contentView = view
window.makeKeyAndOrderFront(nil)
app.activate(ignoringOtherApps: true)

struct Mode { let name: String; let sync: Bool; let transaction: Bool; let minDuration: Double? }
let modes = [
    Mode(name: "sync_off", sync: false, transaction: false, minDuration: nil),
    Mode(name: "sync_on", sync: true, transaction: false, minDuration: nil),
    Mode(name: "sync_off_transaction", sync: false, transaction: true, minDuration: nil),
    Mode(name: "sync_on_afterMin", sync: true, transaction: false, minDuration: 1.0 / 60.0),
]
let frames = 90
var index = 0

func run(_ mode: Mode, done: @escaping () -> Void) {
    layer.displaySyncEnabled = mode.sync
    layer.presentsWithTransaction = mode.transaction
    var times: [Double] = []
    let lock = NSLock()
    var sent = 0
    func tick() {
        guard sent < frames else {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
                lock.lock(); let t = times; lock.unlock()
                let shown = t.filter { $0 > 0 }.sorted()
                let gaps = zip(shown, shown.dropFirst()).map { ($1 - $0) * 1000 }.sorted()
                let p50 = gaps.isEmpty ? -1 : gaps[gaps.count / 2]
                print("PTP mode=\(mode.name) frames=\(t.count) presented=\(shown.count) first=\(shown.first ?? 0) p50_gap_ms=\(p50)")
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
            drawable.addPresentedHandler { shown in
                lock.lock(); times.append(shown.presentedTime); lock.unlock()
            }
            if let m = mode.minDuration { commands.present(drawable, afterMinimumDuration: m) } else { commands.present(drawable) }
            commands.commit()
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.0 / 60.0) { tick() }
    }
    tick()
}

func next() {
    guard index < modes.count else { print("PTP done occlusion=\(window.occlusionState.contains(.visible)) screen=\(window.screen?.frame ?? .zero)"); exit(0) }
    let mode = modes[index]; index += 1
    run(mode) { next() }
}
DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { next() }
DispatchQueue.main.asyncAfter(deadline: .now() + 90) { print("PTP timeout"); exit(2) }
app.run()
