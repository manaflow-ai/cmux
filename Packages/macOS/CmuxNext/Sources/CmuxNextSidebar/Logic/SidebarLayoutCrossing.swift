import CmuxNextActions
import CmuxNextCompat

/// What crossed between layouts and their handles (``SidebarLayoutHandle``) while a block ran, for the tests that
/// hold a change's cost to its own rows at any list length (`SidebarLayoutDeltaCostTests`). Read from the task's
/// ``BridgeByteMeter``, so a test sees only its own calls, whatever runs beside it.
nonisolated struct SidebarLayoutCrossing: Equatable, Sendable, CustomStringConvertible {
    /// The meter's op names. `opRows` and `opSeedRows` count rows, not bytes: sent is rows and nodes written, received
    /// rows read back.
    static let opSeed = "sidebar.layout_seed", opSeedRows = "sidebar.layout_seed.rows", opConfigure = "sidebar.layout_configure"
    static let opApply = "sidebar.layout_apply", opResize = "sidebar.layout_resize", opRows = "sidebar.layout_apply.rows"

    /// Seeds (every row handed over), the rows they wrote and their bytes.
    var seeds = 0, seedRows = 0, seedBytes = 0
    /// Options sent, changes asked (applied or refused) and row heights sent.
    var configures = 0, applies = 0, resizes = 0
    /// Rows and nodes the changes wrote, and rows read back.
    var rowsSent = 0, rowsRead = 0
    /// The changes' request and reply bytes (a reply holds two integers per later row of the changed section).
    var bytesSent = 0, bytesRead = 0
    /// Every other call into Rust (a new row's content lines).
    var otherCalls = 0

    /// Everything but the bytes: what must not grow with the list.
    var counts: [Int] { [seeds, seedRows, configures, applies, resizes, rowsSent, rowsRead, otherCalls] }

    var description: String {
        "seeds=\(seeds) seed_rows=\(seedRows) seed_bytes=\(seedBytes) configures=\(configures) applies=\(applies) resizes=\(resizes) "
            + "rows_sent=\(rowsSent) rows_read=\(rowsRead) bytes_sent=\(bytesSent) bytes_read=\(bytesRead) other_calls=\(otherCalls)"
    }

    /// Runs `body` and answers what crossed in it.
    @MainActor static func measure(_ body: () -> Void) -> SidebarLayoutCrossing {
        let meter = BridgeByteMeter()
        BridgeByteMeter.$current.withValueInTask(meter, operation: body)
        var crossing = SidebarLayoutCrossing()
        for (op, count) in meter.reading.ops {
            switch op {
            case opSeed: (crossing.seeds, crossing.seedBytes) = (count.calls, count.sent)
            case opSeedRows: crossing.seedRows = count.sent
            case opConfigure: crossing.configures = count.calls
            case opApply: (crossing.applies, crossing.bytesSent, crossing.bytesRead) = (count.calls, count.sent, count.received)
            case opResize: crossing.resizes = count.calls
            case opRows: (crossing.rowsSent, crossing.rowsRead) = (count.sent, count.received)
            default: crossing.otherCalls += count.calls
            }
        }
        return crossing
    }
}
