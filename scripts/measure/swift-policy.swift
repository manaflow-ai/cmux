import AppKit
import CmuxNextCompat
import QuartzCore

// Process start is recorded by the parent in the same mach uptime clock.
@main
struct Probe {
    @MainActor
    static func main() {
        let id = Bundle.main.bundleIdentifier!
        precondition(id == CommandLine.arguments[1])
        #if CMUX_BLOCKING_CHECKS
        let compiled = true
        #else
        let compiled = false
        #endif
        // The accessor reports the active runtime policy even in compiled-in builds.
        let enabled = BlockingDetector.forProcess().isCompiledIn
        precondition(!enabled)
        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)
        app.finishLaunching()
        let window = NSWindow(contentRect: NSRect(x: 100, y: 100, width: 460, height: 100),
                              styleMask: [.titled], backing: .buffered, defer: false)
        let field = NSTextField(frame: NSRect(x: 10, y: 30, width: 440, height: 36))
        field.stringValue = "Swift fixture "
        window.contentView!.addSubview(field)
        window.orderFrontRegardless()
        window.display()
        CATransaction.flush()
        precondition(window.isVisible)
        let first = DispatchTime.now().uptimeNanoseconds

        let cpuStart = clock()
        let idleStart = ProcessInfo.processInfo.systemUptime
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 2))
        let elapsed = ProcessInfo.processInfo.systemUptime - idleStart
        let cpu = 100 * Double(clock() - cpuStart) / Double(CLOCKS_PER_SEC) / elapsed

        var updates = [Double]()
        var hash: UInt64 = first
        let start = DispatchTime.now().uptimeNanoseconds
        for index in 0..<100_000 {
            hash = blockingCall(.syncWait) { (hash &* 33) ^ UInt64(index) }
        }
        let loop = DispatchTime.now().uptimeNanoseconds - start
        for _ in 0..<32 {
            let before = DispatchTime.now().uptimeNanoseconds
            field.stringValue = blockingCall(.syncWait) { field.stringValue + "x" }
            window.displayIfNeeded()
            CATransaction.flush()
            updates.append(Double(DispatchTime.now().uptimeNanoseconds - before) / 1e6)
            RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.016))
        }
        let report: [String: Any] = [
            "bundle": id, "compiled": compiled, "active": enabled, "first_ns": first,
            "idle_pct": cpu, "updates_ms": updates, "loop_ms": Double(loop) / 1e6,
            "checksum": hash,
        ]
        print(String(decoding: try! JSONSerialization.data(withJSONObject: report), as: UTF8.self))
    }
}
