import Foundation

/// The shim's page-capture functions (`CEFShim/src/shim_capture.mm`): pages' screen shares captured by the Screen
/// Sharing helper's worker instead of Chromium in cmux's process (`CEFPageCapture`). Each is nil on a shim
/// without it; `isSupported` is false on an engine without the fork's external capture API.
// crash-allow: immutable C function pointers resolved once from the loaded shim, which stays mapped for the process (as CEFShimLibrary): safe to hand between threads.
nonisolated struct CEFShimCapture: @unchecked Sendable {
    /// `cmux_shim_capture_line_fn`: a worker line, `{"gone":{}}`, or nil once the shim is done with the context.
    typealias LineFn = @convention(c) (UnsafeMutableRawPointer?, UnsafePointer<CChar>?) -> Void

    /// 1 when the engine takes captures from the host.
    let supported: (@convention(c) () -> Int32)?
    /// A new worker's descriptor (its stdin and stdout), replacing the last worker, its lines to the callback with
    /// the context; -1 when none could be made (the shim keeps nothing).
    let prepare: (@convention(c) (LineFn?, UnsafeMutableRawPointer?) -> Int32)?
    /// The worker started on that descriptor is this pid: 1 when its channel is up.
    let attach: (@convention(c) (Int32) -> Int32)?
    /// Asks the worker: 1 its grants, 2 macOS's Screen Recording prompt, 3 its sources (for request id `b`).
    let ask: (@convention(c) (Int32, Int32) -> Int32)?
    /// Grants screen-share request `token` the source the person picked (an id of the worker's list) under `label`.
    let allow: (@convention(c) (Int32, UnsafePointer<CChar>?, UnsafePointer<CChar>?) -> Int32)?
    /// Ends a tab's captures of the kinds `b` (1 its screen shares, 2 its cameras, 4 its microphones): for the Stop
    /// control still to come (no caller yet; design note §9).
    let stop: (@convention(c) (Int32, Int32) -> Void)?
    /// Before CefInitialize: pages' location comes from the helper's worker (`CEFShim/src/shim_location.mm`). 1 when
    /// it will.
    let useHelperLocation: (@convention(c) () -> Int32)?
    /// Before CefInitialize: pages' cameras and microphones are opened by the helper's worker
    /// (`CEFShim/src/shim_devices.mm`). 1 when they will.
    let useHelperDevices: (@convention(c) () -> Int32)?

    init(_ r: CEFShimLibrary.Resolver) {
        supported = r.optional("cmux_shim_capture_supported")
        prepare = r.optional("cmux_shim_capture_prepare")
        attach = r.optional("cmux_shim_capture_attach")
        ask = r.optional("cmux_shim_capture_ask")
        allow = r.optional("cmux_shim_display_capture_allow")
        stop = r.optional("cmux_shim_browser_stop_capture")
        useHelperLocation = r.optional("cmux_shim_capture_use_helper_location")
        useHelperDevices = r.optional("cmux_shim_capture_use_helper_devices")
    }

    /// Whether pages' screen shares can go to the helper with this shim and engine.
    var isSupported: Bool {
        prepare != nil && attach != nil && ask != nil && allow != nil && supported?() == 1
    }
}
