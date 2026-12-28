import AppKit
@testable import CmuxNextRemoteLayerPane
import Testing

/// ``RemoteLayerStatusView`` caches resolved SF Symbol images across repeated status refreshes
/// without permanently caching `nil` misses.
@MainActor @Suite struct RemoteLayerStatusSymbolCacheTests {
    @Test func cachesSymbolLookupsAcrossRepeatPhasesAndDoesNotCacheNilMisses() {
        let view = RemoteLayerStatusView(frame: .zero)
        var lookups: [String] = []
        var allowHourglass = false
        let icon = NSImage(size: NSSize(width: 24, height: 24))
        view.resolveSymbol = { name in
            lookups.append(name)
            if name == "hourglass" { return allowHourglass ? icon : nil }
            return icon
        }

        view.show(.paused, name: "Helper")
        view.show(.paused, name: "Helper")
        view.show(.empty, name: "Helper")
        view.show(.paused, name: "Helper")
        #expect(lookups == ["play.rectangle", "rectangle.dashed"])

        // A nil miss retries on the next show rather than sticking as nil.
        view.show(.notResponding, name: "Helper")
        #expect(lookups == ["play.rectangle", "rectangle.dashed", "hourglass"])
        allowHourglass = true
        view.show(.notResponding, name: "Helper")
        view.show(.notResponding, name: "Helper")
        #expect(lookups == ["play.rectangle", "rectangle.dashed", "hourglass", "hourglass"])
    }
}
