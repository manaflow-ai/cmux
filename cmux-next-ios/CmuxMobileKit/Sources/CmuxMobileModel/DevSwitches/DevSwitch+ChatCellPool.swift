import Foundation

extension DevSwitch {
    /// Which reuse pool a changed chat row's cell is dequeued from when the list reconfigures it. The
    /// collection view traps when a reconfigure dequeues from another pool than the cell it holds for the
    /// row's path came from.
    /// `read`: the list compares the pool the row last drew from with the pool it reads for the row now, and
    /// the cell provider reads the row again when the collection view asks. `kept`: the pool each row's cell
    /// was dequeued from is recorded where it is dequeued, the list decides from that record, and the provider
    /// dequeues what the list decided for the length of the update. `cell`: the list reads the pool from the
    /// cell the collection view shows at the row's path, reconfigures only a row whose cell came from the pool
    /// the provider will dequeue, reloads a row whose cell came from another, and leaves a row with no cell
    /// on screen to be drawn when it comes into view.
    public static let chatCellPool = DevSwitch("chat.cellPool", title: "Chat Cell Pool", default: "read", [
        "read": "Read the row again at each dequeue", "kept": "Dequeue what the update decided, by the row's last dequeue",
        "cell": "Reconfigure only a cell that came from the pool the update dequeues",
    ])
}
