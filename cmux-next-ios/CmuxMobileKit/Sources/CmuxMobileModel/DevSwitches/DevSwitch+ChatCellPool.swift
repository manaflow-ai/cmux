import Foundation

extension DevSwitch {
    /// Which reuse pool a changed chat row's cell is dequeued from when the list reconfigures it. The
    /// collection view traps when a reconfigure dequeues from another pool than the row's cell came from.
    /// `read`: the list compares the pool the row last drew from with the pool it reads for the row now, and
    /// the cell provider reads the row again when the collection view asks. `kept`: the pool each cell was
    /// dequeued from is recorded where it is dequeued, the list decides from that record, and the provider
    /// dequeues what the list decided for the length of the update.
    public static let chatCellPool = DevSwitch("chat.cellPool", title: "Chat Cell Pool", default: "read", [
        "read": "Read the row again at each dequeue", "kept": "Dequeue what the update decided, from the cell's own pool",
    ])
}
