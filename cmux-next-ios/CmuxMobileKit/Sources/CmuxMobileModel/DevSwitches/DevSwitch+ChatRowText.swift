import Foundation

extension DevSwitch {
    /// How a native transcript row puts its text on screen (`ChatRowText`). `label`: a `UILabel`
    /// per text run, drawn by UIKit when the row shows, on a layer that draws asynchronously (as
    /// before). `sync`: the same labels on plain layers. `picture`: the text is drawn off the main
    /// thread before its row shows, from the text its layout measured, and the row shows that
    /// picture; a row that shows before its picture is ready draws it on the spot.
    public static let chatRowText = DevSwitch("chat.rowText", title: "Chat Row Text", default: "label", [
        "label": "Labels drawn when shown, asynchronous layers (as before)",
        "sync": "Labels drawn when shown, plain layers",
        "picture": "Drawn ahead off the main thread",
    ])
}
