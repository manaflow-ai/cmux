import AppKit
import CmuxNextDesign
import Testing

/// The traffic lights' windowed place, through `window.windowedTrafficLights`. cmux-design-core's
/// `windowed_traffic_lights_keep_distance_from_top` and `windowed_traffic_lights_matrix` hold the distance from the
/// window's top and the frames `ShellWindow` had before the move; this holds that a full-screen note keeps the last
/// windowed place across the op's state round trip.
@MainActor struct WindowedTrafficLightsTests {
    @Test func aFullScreenPlaceIsNotKept() {
        var lights = WindowedTrafficLights()
        lights.note(CGRect(x: 12, y: 670, width: 52, height: 16), windowHeight: 700, windowed: true)
        lights.note(CGRect(x: 0, y: 0, width: 52, height: 16), windowHeight: 1000, windowed: false)
        #expect(lights.resting(windowHeight: 700) == CGRect(x: 12, y: 670, width: 52, height: 16))
    }
}
