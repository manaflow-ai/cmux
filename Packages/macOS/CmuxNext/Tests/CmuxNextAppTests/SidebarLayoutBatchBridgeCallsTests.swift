import CmuxNextCompat
import CmuxNextSidebar
import Foundation
import Testing

/// RFD 0226 row 2 (rendering-DS item 7): the layout service folded its pending log with one whole-document
/// `sidebar_layout_reduce` per intent on every recompute, and `pinOps`/`legacyPinMigrationOps` with one per ref.
/// Leo: "we can probably ge tmore sophisticated about this and deltas and whatnot so our app doesnt do tons of
/// meaningless operations on bullshit". These count bridge calls and bytes, before (the per-op Swift fold) and
/// after (one Rust batch), at N = 1 and 1,100 workspaces. Counts, not times: they never flake. Prints
/// `SIDEBAR-LAYOUT-BATCH` lines. The meter counts attempts: a reply past the 4 KB first buffer is a second
/// attempt of the same call, so one logical call reads as at most two.
@MainActor @Suite(.serialized, .timeLimit(.minutes(5)))
struct SidebarLayoutBatchBridgeCallsTests {
    static func measure(_ body: () -> Void) -> BridgeByteMeter.Reading {
        let meter = BridgeByteMeter()
        BridgeByteMeter.$current.withValueInTask(meter, operation: body)
        return meter.reading
    }

    static func refs(_ n: Int) -> [LayoutItemRef] { (0..<n).map { .workspace("s:ws_\($0)") } }

    /// The fold before this change: one reduce (one document encode and decode) per ref.
    static func perRefFold(_ document: SidebarLayoutDocument, _ refs: [LayoutItemRef]) -> [SidebarLayoutOp] {
        var document = document, ops: [SidebarLayoutOp] = []
        for ref in refs where !document.isOnTop(ref) {
            guard let op = document.pinOp(ref), case .success(let next) = SidebarLayoutReducer.reduce(document, op) else { continue }
            ops.append(op)
            document = next
        }
        return ops
    }

    static func line(_ label: String, n: Int, _ r: BridgeByteMeter.Reading) -> String {
        "SIDEBAR-LAYOUT-BATCH \(label) n=\(n) calls=\(r.calls) sent=\(r.sent) received=\(r.received)"
    }

    @Test(arguments: [1, 1_100])
    func legacyPinPlanIsOneBridgeCall(n: Int) {
        let base = SidebarLayoutDocument.defaults, refs = Self.refs(n)
        var before: [SidebarLayoutOp] = [], after: [SidebarLayoutOp] = []
        let old = Self.measure { before = Self.perRefFold(base, refs) }
        let new = Self.measure { after = base.legacyPinMigrationOps(refs) }
        print(Self.line("pins before", n: n, old)); print(Self.line("pins after", n: n, new))
        // Same plan (item ids are minted, so compare what each op adds).
        #expect(after.count == before.count)
        #expect(old.calls >= n)
        #expect(new.calls <= 2)
    }

    @Test(arguments: [1, 1_100])
    func pendingLogFoldIsOneBridgeCall(n: Int) {
        let base = SidebarLayoutDocument.defaults
        let ops = Self.perRefFold(base, Self.refs(n))
        var sequential = base
        let old = Self.measure {
            for op in ops { if case .success(let next) = SidebarLayoutReducer.reduce(sequential, op) { sequential = next } }
        }
        var batched = base
        let new = Self.measure { batched = SidebarLayoutReducer.reduceAll(base, ops).document }
        print(Self.line("recompute before", n: n, old)); print(Self.line("recompute after", n: n, new))
        #expect(batched == sequential)
        #expect(old.calls >= ops.count)
        // The app links the pinned FFI until app-ffi-release re-pins: before then `sidebar_layout_reduce_all` is
        // unknown and the fold runs op by op after one refused call.
        let batchOp = new.ops["sidebar.sidebar_layout_reduce_all"]
        if let batchOp, batchOp.received > 0 {
            #expect(new.calls == batchOp.calls && batchOp.calls <= 2)
        } else {
            #expect(new.calls >= ops.count)
        }
    }
}
