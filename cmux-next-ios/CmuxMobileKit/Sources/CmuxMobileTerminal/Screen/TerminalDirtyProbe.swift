#if DEBUG
import UIKit

/// Scratch probe (to be removed): who marks the SwiftUI hosts above the terminal page for a
/// layout, with the call stack of each first mark in a frame.
enum TerminalDirtyProbe {
    static let on = CommandLine.arguments.contains("-CmuxMobileJumpPillProbe") || CommandLine.arguments.contains("-CmuxMobileFrameLog")

    struct Event {
        let time: CFTimeInterval
        let name: String
        let stack: [UInt]
    }

    nonisolated(unsafe) static var events: [Event] = []
    nonisolated(unsafe) static var tracked: [ObjectIdentifier: String?] = [:]
    nonisolated(unsafe) static var counts: [String: Int] = [:]
    nonisolated(unsafe) static var installed = false
    nonisolated(unsafe) static var dumps = 0

    static func install() {
        guard on, !installed else { return }
        installed = true
        guard let a = class_getInstanceMethod(CALayer.self, #selector(CALayer.setNeedsLayout)),
              let b = class_getInstanceMethod(CALayer.self, #selector(CALayer.cmuxProbe_setNeedsLayout)) else { return }
        method_exchangeImplementations(a, b)
    }

    static func note(_ layer: CALayer, wasDirty: Bool) {
        guard Thread.isMainThread, let view = layer.delegate as? UIView else { return }
        let key = ObjectIdentifier(type(of: view))
        let name: String?
        if let known = tracked[key] {
            name = known
        } else {
            let full = String(describing: type(of: view))
            let wanted = full == "HostingView" || full.hasPrefix("UIKitBarItemHost") || full.hasPrefix("_UIHostingView<ModifiedContent<LazyView")
            name = wanted ? String(full.prefix(24)) : nil
            tracked[key] = name
        }
        guard let name else { return }
        counts[name + (wasDirty ? " again" : " first"), default: 0] += 1
        guard !wasDirty else { return }
        events.append(Event(time: CACurrentMediaTime(), name: name, stack: Thread.callStackReturnAddresses.map(\.uintValue)))
        if events.count > 16 { events.removeFirst(events.count - 16) }
    }

    /// The marks of the last 50 ms, each with its stack, and how often each host was marked since the last dump.
    @MainActor static func dump(_ why: String, page: UIView, log: (String) -> Void) {
        guard on else { return }
        dumps += 1
        let now = CACurrentMediaTime()
        log("\(why): marks since last " + counts.sorted { $0.key < $1.key }.map { "\($0.key)=\($0.value)" }.joined(separator: ", "))
        counts.removeAll()
        defer { events.removeAll() }
        guard dumps <= 4 else { return }
        var chain: [String] = []
        var up: UIView? = page
        while let u = up {
            var item = String(String(describing: type(of: u)).prefix(40))
            if let c = u.next as? UIViewController { item += "(" + String(String(describing: type(of: c)).prefix(60)) + ")" }
            chain.append(item)
            up = u.superview
        }
        for (i, part) in chain.enumerated() { log("\(why): chain \(i) \(part)") }
        for (n, e) in events.enumerated() where now - e.time < 0.05 {
            log(String(format: "%@: mark %d %@ %.1f ms ago, %d frames", why, n, e.name, (now - e.time) * 1000, e.stack.count))
            for (i, addr) in e.stack.dropFirst(2).prefix(44).enumerated() {
                var info = Dl_info()
                guard dladdr(UnsafeRawPointer(bitPattern: addr), &info) != 0 else {
                    log("\(why): mark \(n) #\(i) 0x" + String(addr, radix: 16))
                    continue
                }
                let image = info.dli_fname.map { (String(cString: $0) as NSString).lastPathComponent } ?? "?"
                let symbol = info.dli_sname.map { String(cString: $0) } ?? "?"
                let inImage = addr - UInt(bitPattern: info.dli_fbase)
                log("\(why): mark \(n) #\(i) \(image) 0x" + String(inImage, radix: 16) + " " + String(symbol.prefix(160)))
            }
        }
    }
}

extension CALayer {
    @objc dynamic func cmuxProbe_setNeedsLayout() {
        let wasDirty = needsLayout()
        cmuxProbe_setNeedsLayout()
        TerminalDirtyProbe.note(self, wasDirty: wasDirty)
    }
}
#endif
