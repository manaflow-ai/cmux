import Foundation

extension DevSwitch {
    /// When a workspace tab's chat reads where its composer rests, after the keyboard landed or the
    /// composer's own spring did. `timed` (today): at once, from the composer's bottom as SwiftUI last
    /// reported it. After a long frame (a send: 394 to 572 ms measured) the keyboard's clock is up while
    /// that report is still from the middle of the keyboard's travel (787 for 832): taken as the resting
    /// place, it moved the dock and every row by 45 pt for one frame, then back. `afterFrames`: two
    /// drawn frames later, when SwiftUI has reported where the composer is now.
    public static let chatRestMeasure = DevSwitch("chat.restMeasure", title: "Chat Composer Rest Measure", default: "timed", [
        "timed": "Read at once", "afterFrames": "Read two frames later",
    ])
}
