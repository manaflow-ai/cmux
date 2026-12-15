import Foundation

/// EXPERIMENT ONLY: where a PagedList spends the main thread (not for merge).
@MainActor
public enum PagedListTiming {
    public static var providerCalls = 0
    public static var providerNs: UInt64 = 0
    public static var updates = 0
    public static var updateNs: UInt64 = 0
    public static var applyNs: UInt64 = 0
    public static var updateLayoutNs: UInt64 = 0
    public static var passes = 0
    public static var passNs: UInt64 = 0
    public static var willNs: UInt64 = 0
    public static var didNs: UInt64 = 0
    public static var layerNs: UInt64 = 0
    public static var layerExtraNs: UInt64 = 0
    public static func now() -> UInt64 { DispatchTime.now().uptimeNanoseconds }
    public static var fitCount = 0
    public static var fitNs: UInt64 = 0
    public static var cfgCount = 0
    public static var cfgNs: UInt64 = 0
    public static func addRaw(_ name: String, count: Int, ns: UInt64) {
        var e = named[name] ?? (0, 0, 0, 0)
        e.count += count; e.ns += ns; e.maxNs = max(e.maxNs, ns)
        named[name] = e
    }
    public static var named: [String: (count: Int, ns: UInt64, over16: Int, maxNs: UInt64)] = [:]
    public static func add(_ name: String, since start: UInt64) {
        let d = now() - start
        var e = named[name] ?? (0, 0, 0, 0)
        e.count += 1; e.ns += d; if d > 16_000_000 { e.over16 += 1 }; e.maxNs = max(e.maxNs, d)
        named[name] = e
    }
    public static var summary: String {
        func ms(_ ns: UInt64) -> String { String(format: "%.0f", Double(ns) / 1e6) }
        return "prov \(providerCalls)/\(ms(providerNs))ms upd \(updates)/\(ms(updateNs))ms apply \(ms(applyNs))ms updLayout \(ms(updateLayoutNs))ms pass \(passes)/\(ms(passNs))ms will \(ms(willNs))ms did \(ms(didNs))ms layer \(ms(layerNs))ms layerDid \(ms(layerExtraNs))ms" + named.keys.sorted().map { k in let e = named[k]!; return " \(k) \(e.count)/\(ms(e.ns))ms>16:\(e.over16) max\(ms(e.maxNs))" }.joined()
    }
}
