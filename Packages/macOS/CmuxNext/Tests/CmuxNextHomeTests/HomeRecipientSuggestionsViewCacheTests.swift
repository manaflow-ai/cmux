import AppKit
@testable import CmuxNextHome
import CmuxNextHomeModel
import Testing

@Suite("HomeRecipientSuggestionsView cache")
@MainActor
struct HomeRecipientSuggestionsViewCacheTests {
    @Test func cachesPreferredHeightAndSkipsUnchangedLayout() {
        let view = HomeRecipientSuggestionsView(frame: NSRect(x: 0, y: 0, width: 320, height: 240))
        var measures = 0
        var layouts = 0
        view.onMeasurePreferredHeight = { measures += 1 }
        view.onLayoutFrames = { layouts += 1 }

        view.show(rows: [.header("Chiefs"), .newChief])
        let firstHeight = view.preferredHeight
        let secondHeight = view.preferredHeight
        #expect(firstHeight == secondHeight)
        #expect(measures == 1)

        view.layout()
        view.layout()
        #expect(layouts == 1)

        view.frame = NSRect(x: 0, y: 0, width: 400, height: 240)
        view.layout()
        #expect(layouts == 2)

        view.show(rows: [.header("Chiefs"), .newChief, .invite])
        _ = view.preferredHeight
        #expect(measures == 2)
    }
}
