import Foundation

extension DevSwitch {
    /// What a reload of the chat list costs when only the chat's last turn changed (a streamed
    /// reveal): every turn is looked at and the whole list's rows and items are made again
    /// (`whole`), or that turn's alone, the rows before it kept from the reload before (`tail`).
    public static let chatReload = DevSwitch("chat.reload", title: "Chat List Reload", default: "whole", [
        "whole": "Every turn, every reload", "tail": "The last turn alone when nothing else changed",
    ])
}
