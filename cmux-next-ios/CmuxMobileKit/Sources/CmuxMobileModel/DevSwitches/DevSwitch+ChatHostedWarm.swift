import Foundation

extension DevSwitch {
    /// When the SwiftUI rows a turn shows as it starts (the working line, a tool call's line, a
    /// group of calls) are first built: as the first turn of a launch shows each (17 to 23 ms of
    /// the main thread in the frame the working line comes in), or once about a second after the
    /// chat's rows load, one a frame, while nothing moves. Read once a launch.
    public static let chatHostedWarm = DevSwitch("chat.hostedWarm", title: "Streaming Rows' First Build", default: "use", [
        "use": "As the first turn shows them", "rest": "After the chat loads, at rest (next launch)",
    ])
}
