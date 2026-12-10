// The window server's view of one app's windows (tests/intree-windows): which of its windows are on screen, each
// sample a JSON line {t_ms, windows: [{n, layer, x, y, w, h, alpha}]}. `onscreen PID [EVERY_MS FOR_MS]`: one sample,
// or a sample every EVERY_MS for FOR_MS. Bounds and layer need no Screen Recording permission.
import CoreGraphics
import Foundation

let args = CommandLine.arguments
guard args.count >= 2, let pid = Int(args[1]) else { fatalError("onscreen PID [EVERY_MS FOR_MS]") }
let every = args.count > 2 ? (Double(args[2]) ?? 0) / 1000 : 0
let span = args.count > 3 ? (Double(args[3]) ?? 0) / 1000 : 0
let start = Date()
repeat {
    let list = (CGWindowListCopyWindowInfo([.optionOnScreenOnly], kCGNullWindowID) as? [[String: Any]]) ?? []
    let mine = list.filter { ($0[kCGWindowOwnerPID as String] as? Int) == pid }.map { info -> [String: Any] in
        let b = info[kCGWindowBounds as String] as? [String: Double] ?? [:]
        return ["n": info[kCGWindowNumber as String] as? Int ?? 0, "layer": info[kCGWindowLayer as String] as? Int ?? 0,
                "x": b["X"] ?? 0, "y": b["Y"] ?? 0, "w": b["Width"] ?? 0, "h": b["Height"] ?? 0,
                "alpha": info[kCGWindowAlpha as String] as? Double ?? 1]
    }
    let line: [String: Any] = ["t_ms": Int(Date().timeIntervalSince(start) * 1000), "windows": mine]
    if let data = try? JSONSerialization.data(withJSONObject: line), let text = String(data: data, encoding: .utf8) {
        print(text)
        fflush(stdout)
    }
    if every > 0 { Thread.sleep(forTimeInterval: every) } // sampler cadence: a test probe, not app synchronization
} while every > 0 && Date().timeIntervalSince(start) < span
