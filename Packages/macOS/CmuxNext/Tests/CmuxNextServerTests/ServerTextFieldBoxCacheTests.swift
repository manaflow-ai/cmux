import AppKit
import CmuxNextDesign
@testable import CmuxNextServer
import Testing

@MainActor
@Suite(.serialized)
struct ServerTextFieldBoxCacheTests {
    @Test func intrinsicContentSizeCachesFieldHeightAndInvalidatesOnFontOrControlSizeChange() {
        let field = ThemedTextField(string: "host.local")
        field.font = Typography.body
        let box = ServerTextFieldBox(field: field, autofocus: false)

        var measures = 0
        box.measureFieldHeight = { target in
            measures += 1
            return target.intrinsicContentSize.height
        }

        let first = box.intrinsicContentSize
        #expect(measures == 1)
        #expect(first.width == NSView.noIntrinsicMetric)
        #expect(first.height > 0)

        // Repeated intrinsicContentSize queries with unchanged font, controlSize, and scale hit cache.
        let second = box.intrinsicContentSize
        #expect(second == first)
        #expect(measures == 1)

        // Changing field font invalidates the cache.
        field.font = Typography.caption
        _ = box.intrinsicContentSize
        #expect(measures == 2)
        _ = box.intrinsicContentSize
        #expect(measures == 2)

        // Changing controlSize invalidates the cache.
        field.controlSize = .small
        _ = box.intrinsicContentSize
        #expect(measures == 3)

        // Backing property changes invalidate the cache.
        box.viewDidChangeBackingProperties()
        _ = box.intrinsicContentSize
        #expect(measures == 4)
    }
}
