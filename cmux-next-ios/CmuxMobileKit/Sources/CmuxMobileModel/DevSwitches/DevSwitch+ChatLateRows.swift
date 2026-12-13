import Foundation

extension DevSwitch {
    /// Which rows of the chat's list get their exact height in the reload that puts them in, when
    /// more rows lack one than a reload measures on the main thread (96 rows, 45 ms).
    /// `budget`: the newest ones, up to the bound; the rest show at estimated heights until theirs
    /// land, wherever the reader is (a reader in the history, or at the chat's first turns after a
    /// jump to the top, saw rows on screen change height). `near`: the rows on the reader's screen
    /// and one screen each way are measured first, whatever the bound; the bound applies to the
    /// rest. Read at each reload that has such rows.
    public static let chatLateRows = DevSwitch("chat.lateRows", title: "Chat Rows Past the Measure Bound", default: "budget", [
        "budget": "Newest rows first, up to the bound", "near": "The reader's screen first, whatever the bound",
    ])
}
