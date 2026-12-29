import AppKit
@testable import CmuxNextMacScreen
import Testing

@MainActor @Suite struct MacScreenMenuButtonCacheTests {
    @Test func menuButtonCachesSymbolConfigAndTitleAcrossRepeatedApply() throws {
        let button = MacScreenMenuButton(symbol: "display", title: "Display 1", accessibilityTitle: "Display 1", id: "test.display")
        let firstKey = try #require(button.cachedTitleKey)
        #expect(firstKey.label == "Display 1")
        let firstPointSize = try #require(button.cachedSymbolPointSize)
        let firstAttr = button.attributedTitle

        // Re-applying identical colors reuses attributedTitle and symbolConfiguration.
        button.apply(MacScreenColors())
        #expect(button.attributedTitle === firstAttr)
        #expect(button.cachedSymbolPointSize == firstPointSize)

        // Retitling updates cached title cleanly.
        button.retitle("Display 2")
        #expect(button.cachedTitleKey?.label == "Display 2")
        #expect(button.attributedTitle.string == "Display 2")
    }
}
