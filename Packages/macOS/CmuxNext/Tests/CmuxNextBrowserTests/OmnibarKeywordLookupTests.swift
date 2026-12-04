import AppKit
@testable import CmuxNextBrowser
import Foundation
import Testing

/// Extension omnibox keyword lookup (`cmux_shim_omnibox_keywords`) must only run on inputs that
/// can actually start or match a keyword session (`.fieldChanged(_, .insert)` and `.key(.tab)`),
/// never on tab creation, focus, blur, URL updates, or deletion (where it blocked the main thread
/// during Shift-Cmd-L / Cmd-L).
@MainActor
struct OmnibarKeywordLookupTests {
    @Test func mayMatchExtensionKeywordOnlyForInsertAndTab() {
        let field = OmnibarInput.Field(text: "k ", selection: NSRange(location: 2, length: 0))
        #expect(OmnibarInput.fieldChanged(field, .insert).mayMatchExtensionKeyword)
        #expect(OmnibarInput.key(.tab).mayMatchExtensionKeyword)

        #expect(!OmnibarInput.focusGained(.programmatic).mayMatchExtensionKeyword)
        #expect(!OmnibarInput.focusGained(.keyboard).mayMatchExtensionKeyword)
        #expect(!OmnibarInput.focusLost.mayMatchExtensionKeyword)
        #expect(!OmnibarInput.pageURLChanged(URL(string: "https://example.com")).mayMatchExtensionKeyword)
        #expect(!OmnibarInput.searchEngineChanged.mayMatchExtensionKeyword)
        #expect(!OmnibarInput.fieldChanged(field, .delete).mayMatchExtensionKeyword)
        #expect(!OmnibarInput.fieldChanged(field, nil).mayMatchExtensionKeyword)
        #expect(!OmnibarInput.key(.enter(.currentTab)).mayMatchExtensionKeyword)
        #expect(!OmnibarInput.key(.escape).mayMatchExtensionKeyword)
        #expect(!OmnibarInput.key(.down).mayMatchExtensionKeyword)
    }

    @Test func addressBarSkipsKeywordSourceOnFocusAndURLUpdatesAndCallsItOnInsert() {
        let bar = AddressBarView()
        var reads = 0
        bar.keywordSource = {
            reads += 1
            return [OmnibarKeyword(extensionID: "ext-1", keyword: "gh", name: "GitHub")]
        }

        bar.controller.send(.pageURLChanged(URL(string: "https://example.com")))
        bar.controller.send(.focusGained(.programmatic))
        bar.controller.send(.searchEngineChanged)
        bar.controller.send(.fieldChanged(OmnibarInput.Field(text: "g", selection: NSRange(location: 1, length: 0)), .delete))
        bar.controller.send(.focusLost)
        #expect(reads == 0, "Non-keyword inputs must not query extension keywords (read \(reads) times)")

        bar.controller.send(.focusGained(.keyboard))
        bar.controller.send(.fieldChanged(OmnibarInput.Field(text: "gh ", selection: NSRange(location: 3, length: 0)), .insert))
        #expect(reads == 1, "Typing a keyword trigger must query extension keywords once (read \(reads) times)")
        #expect(bar.controller.state.keyword?.extensionID == "ext-1")
    }
}
