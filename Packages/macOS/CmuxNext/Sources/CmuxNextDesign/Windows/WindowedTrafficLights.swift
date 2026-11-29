public import AppKit
import CmuxNextDesignTokens

/// A window's traffic lights in their last windowed place: their left edge, their top's distance from the window's top,
/// and their size. A window that leaves full screen puts them back there at once, and it may come back at another
/// height, so the place is kept from the window's top.
public struct WindowedTrafficLights: Sendable {
    /// cmux-design-core's `WindowedTrafficLights` (`window.windowedTrafficLights`).
    private var state = State()

    public init() {}

    /// The lights a layout found at `lights` (window coordinates) in a window `windowHeight` tall; kept only while the
    /// window is `windowed` (not in or leaving full screen).
    public mutating func note(_ lights: CGRect, windowHeight: CGFloat, windowed: Bool) {
        state = reply(Request(state: state, note: Note(lights: TopRowWireRect(lights), windowHeight: windowHeight, windowed: windowed))).state
    }

    /// Where the lights go in a window `windowHeight` tall; nil before any was noted.
    public func resting(windowHeight: CGFloat) -> CGRect? {
        reply(Request(state: state, restingHeight: windowHeight)).resting?.rect
    }

    private func reply(_ request: Request) -> Reply {
        DesignCore().value("window.windowedTrafficLights", request, else: Reply(state: request.state, resting: nil))
    }

    private nonisolated struct State: Codable, Sendable {
        struct Place: Codable, Sendable {
            let x, fromTop, width, height: CGFloat
        }

        var place: Place?
    }

    private nonisolated struct Note: Encodable {
        let lights: TopRowWireRect
        let windowHeight: CGFloat
        let windowed: Bool
    }

    private nonisolated struct Request: Encodable {
        let state: State
        var note: Note?
        var restingHeight: CGFloat?
    }

    private nonisolated struct Reply: Decodable {
        let state: State
        let resting: TopRowWireRect?
    }
}

/// cmux-design-core's window `Rect` (`{x, y, width, height}`, origin and size as given), for the top row's ops.
nonisolated struct TopRowWireRect: Codable, Sendable {
    let x, y, width, height: CGFloat

    init(_ rect: CGRect) {
        (x, y, width, height) = (rect.origin.x, rect.origin.y, rect.size.width, rect.size.height)
    }

    var rect: CGRect { CGRect(x: x, y: y, width: width, height: height) }
}
