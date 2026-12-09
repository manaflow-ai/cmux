import CCmuxLayoutReducerFFI
import CmuxNextCompat
import CoreGraphics
import Foundation
import os

/// The rows of one ``SidebarLayout`` held in Rust between calls (`cmux_sidebar_layout_*`,
/// `cmux_layout_reducer::sidebar_layout_state`), so a loose row's insert or close, a group's fold and a row's new
/// height each cross with the changed rows only and read back the change, not the rows.
///
/// Before it, every splice sent every node and every row of the row's section as JSON and decoded every row back, on
/// the main thread: 13% of 20.3 s of main-thread stalls in a 1,484-workspace session (23 stalls, the longest 184 ms).
///
/// A layout value carries its handle and the token of the rows the handle held when the two last agreed
/// (``SidebarLayout/handle``, ``SidebarLayout/token``). Copies of a layout share one handle; the token says which
/// copy it follows. A call from a copy with another token is answered ``Outcome/stale`` and changes nothing: that
/// copy seeds its own rows (`seed`) and asks again, so the handle never answers about rows the caller does not hold.
///
/// Every call runs to its end on the caller's thread, inside the lock: nothing here hops to another thread or waits
/// for one, so a splice lands in the turn that asked for it.
nonisolated final class SidebarLayoutHandle: Sendable {
    /// How a change ended.
    enum Outcome {
        /// The handle's rows changed and `body` read the change.
        case applied
        /// The rule cannot splice this change: nothing changed, lay the list out in full.
        case refused
        /// The handle holds other rows than the caller's: nothing changed, seed and ask again.
        case stale
        /// The request did not encode, or the reducer failed: lay the list out in full.
        case failed
    }

    private struct State: Sendable {
        /// The `CmuxSidebarLayout` pointer's bits (a pointer is not Sendable; the lock owns every use of it).
        var pointer: UInt
        /// What the handle was last configured with (`cmux_sidebar_layout_configure`); nil before the first change.
        var metrics: SidebarLayoutMetrics?
        var options: SidebarLayoutOptions?
    }

    private struct Config: Encodable {
        var metrics: SidebarLayoutMetrics
        var options: SidebarLayoutWire.Options
    }

    // OSAllocatedUnfairLock: layout runs off the main actor too. Held for one call into Rust and the read of its reply
    // (the reply's bytes are the handle's until its next call).
    private let state: OSAllocatedUnfairLock<State>

    init() {
        SidebarPerfCounters.add(.ffiCalls)
        state = OSAllocatedUnfairLock(initialState: State(pointer: UInt(bitPattern: cmux_sidebar_layout_new())))
    }

    deinit {
        let pointer = state.withLock { $0.pointer }
        cmux_sidebar_layout_free(OpaquePointer(bitPattern: pointer))
    }

    /// Hands the handle `layout`'s rows (`SidebarLayoutBytes`, no JSON) and answers their token; 0 when the reducer
    /// refuses them. O(rows): after a full `SidebarLayout.make`, never per change.
    func seed(_ layout: SidebarLayout) -> UInt64 {
        // About 60 bytes a row with a short id.
        var writer = SidebarLayoutBytes.Writer(capacity: 64 + layout.rows.count * 96)
        writer.layout(layout)
        let bytes = writer.bytes
        SidebarPerfCounters.add(.ffiCalls)
        SidebarPerfCounters.add(.layoutSeeds)
        SidebarPerfCounters.add(.layoutRowsSent, layout.rows.count)
        BridgeByteMeter.record(SidebarLayoutCrossing.opSeed, sent: bytes.count, received: 0)
        BridgeByteMeter.record(SidebarLayoutCrossing.opSeedRows, sent: layout.rows.count, received: 0)
        return state.withLockUnchecked { state in
            bridgeCall("sidebar.layout_seed") {
                bytes.withUnsafeBufferPointer { cmux_sidebar_layout_seed(OpaquePointer(bitPattern: state.pointer), $0.baseAddress, $0.count) }
            }
        }
    }

    /// One change (`request`: the JSON of a `sidebar_layout_state::Op`) to the rows `token` names, laid out with
    /// `metrics` and `options` (sent only when they differ from the last change's; the active workspace rides on
    /// each request). ``Outcome/applied``: `body` ran with the delta's bytes, which are the handle's until this call
    /// returns, and the rows' new token.
    func apply(token: UInt64, request: Data, rows sent: Int, metrics: SidebarLayoutMetrics, options: SidebarLayoutOptions,
               _ body: (UnsafeRawBufferPointer, UInt64) -> Void) -> Outcome {
        var shown = options
        shown.activeWorkspaceID = nil
        SidebarPerfCounters.add(.ffiCalls)
        SidebarPerfCounters.add(.layoutRowsSent, sent)
        BridgeByteMeter.record(SidebarLayoutCrossing.opRows, sent: sent, received: 0)
        return state.withLockUnchecked { state in
            let pointer = OpaquePointer(bitPattern: state.pointer)
            if state.metrics != metrics || state.options != shown {
                (state.metrics, state.options) = (nil, nil)
                guard let config = try? JSONEncoder().encode(Config(metrics: metrics, options: .init(shown))) else { return .failed }
                let code = config.withUnsafeBytes { cmux_sidebar_layout_configure(pointer, $0.bindMemory(to: UInt8.self).baseAddress, $0.count) }
                BridgeByteMeter.record(SidebarLayoutCrossing.opConfigure, sent: config.count, received: 0)
                guard code == CMUX_LAYOUT_REDUCER_OK else { return .failed }
                (state.metrics, state.options) = (metrics, shown)
            }
            var reply: UnsafePointer<UInt8>?
            var length = 0
            var next: UInt64 = 0
            let code: Int32 = bridgeCall("sidebar.layout_apply") {
                request.withUnsafeBytes {
                    cmux_sidebar_layout_apply(pointer, token, $0.bindMemory(to: UInt8.self).baseAddress, $0.count, &reply, &length, &next)
                }
            }
            BridgeByteMeter.record(SidebarLayoutCrossing.opApply, sent: request.count, received: code == CMUX_LAYOUT_REDUCER_OK ? length : 0)
            if code == CMUX_SIDEBAR_LAYOUT_REFUSED { return .refused }
            if code == CMUX_SIDEBAR_LAYOUT_STALE { return .stale }
            guard code == CMUX_LAYOUT_REDUCER_OK, let reply, next != 0 else { return .failed }
            body(UnsafeRawBufferPointer(start: reply, count: length), next)
            return .applied
        }
    }

    /// The row at `position` of the rows `token` names takes `height` (`SidebarLayout.resizeRow`): two numbers
    /// cross. The rows' new token, or 0 when the handle holds other rows (the next change seeds).
    func resize(token: UInt64, position: Int, height: CGFloat) -> UInt64 {
        guard token != 0, let position = UInt32(exactly: position) else { return 0 }
        SidebarPerfCounters.add(.ffiCalls)
        BridgeByteMeter.record(SidebarLayoutCrossing.opResize, sent: 20, received: 8)
        return state.withLockUnchecked { state in
            var next: UInt64 = 0
            let code = cmux_sidebar_layout_resize(OpaquePointer(bitPattern: state.pointer), token, position, Double(height), &next)
            return code == CMUX_LAYOUT_REDUCER_OK ? next : 0
        }
    }
}
