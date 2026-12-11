import Foundation

extension DevSwitch {
    /// What the stream pace does in the reload where the answer it trails is all out and a newer
    /// answer already stands after it in the turn. `whole` (today): that reload shows the newer
    /// answer in full, and the next one starts it again at its first word, so text that was on
    /// screen goes away and comes back word by word (up to 400 bytes of it, for as long as the next
    /// delta takes). `paced`: the newer answer starts at its first word in that same reload: the
    /// pace never shows more of an answer than the next reload will.
    public static let chatPaceHandoff = DevSwitch("chat.paceHandoff", title: "Next Answer After a Paced One", default: "whole", [
        "whole": "Shown whole for one reload, then from its first word", "paced": "From its first word at once",
    ])
}
