import Foundation

extension DevSwitch {
    /// What a memory warning spills when the reader is above the newest row. `all` (today): nothing
    /// unless no turn waits for its heights on either side, so at the first turns of a long chat,
    /// where one turn above always waits, the warning keeps every turn in memory (178 turns, the
    /// scroll bench 2026-12-12). `sides`: each side waits only for its own turns, as the spill at
    /// rest does. Read at each warning.
    public static let chatPressureSpill = DevSwitch("chat.pressureSpill", title: "Chat Memory Warning Spill", default: "all", [
        "all": "Only when no turn waits on either side", "sides": "Each side waits for its own turns",
    ])
}
