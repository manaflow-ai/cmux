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
    static func now() -> UInt64 { DispatchTime.now().uptimeNanoseconds }
    public static var summary: String {
        func ms(_ ns: UInt64) -> String { String(format: "%.0f", Double(ns) / 1e6) }
        return "prov \(providerCalls)/\(ms(providerNs))ms upd \(updates)/\(ms(updateNs))ms apply \(ms(applyNs))ms updLayout \(ms(updateLayoutNs))ms pass \(passes)/\(ms(passNs))ms will \(ms(willNs))ms did \(ms(didNs))ms layer \(ms(layerNs))ms layerDid \(ms(layerExtraNs))ms"
    }
}
