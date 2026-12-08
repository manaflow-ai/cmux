import Foundation

/// Safe Browsing, HTTPS-First, and Fork API 44 download security shim calls
/// (CMUX-2524, CMUX-2526, CMUX-2530). API 44 pointers are optional so older
/// shims and spy shims without API 44 still load cleanly.
nonisolated struct CEFShimDownloadSecurity: Sendable {
    let safeBrowsingSetEnabled: @convention(c) (Int32) -> Void
    let safeBrowsingAnswer: @convention(c) (Int32, Int32) -> Int32
    let setHTTPSFirst: @convention(c) (Int32) -> Void
    let dangerType: (@convention(c) (Int32) -> Int32)?
    let insecureStatus: (@convention(c) (Int32) -> Int32)?
    let validateDangerous: (@convention(c) (Int32) -> Int32)?
    let validateInsecure: (@convention(c) (Int32) -> Int32)?

    init(_ r: CEFShimLibrary.Resolver) throws(CEFShimLibrary.LoadError) {
        safeBrowsingSetEnabled = try r("cmux_shim_safe_browsing_set_enabled")
        safeBrowsingAnswer = try r("cmux_shim_safe_browsing_answer")
        setHTTPSFirst = try r("cmux_shim_set_https_first")
        dangerType = r.optional("cmux_shim_download_danger_type")
        insecureStatus = r.optional("cmux_shim_download_insecure_status")
        validateDangerous = r.optional("cmux_shim_download_validate_dangerous")
        validateInsecure = r.optional("cmux_shim_download_validate_insecure")
    }
}
