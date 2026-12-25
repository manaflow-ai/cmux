import Foundation
@testable import MessagesLabSidebar
import Testing

@MainActor @Suite(.serialized) struct SidebarLanguageTests {
    @Test func useStringsUpdatesSidebarBundleAndNewViewDoesNotResetIt() throws {
        defer { SidebarLocalization.bundle = CmuxSidebarView.packageStrings }

        let base = CmuxSidebarView.packageStrings
        let deURL = try #require(base.url(forResource: "de", withExtension: "lproj"))
        let deBundle = try #require(Bundle(url: deURL))

        let first = CmuxSidebarView(frame: .zero)
        first.useStrings(deBundle)
        #expect(SidebarLocalization.bundle === deBundle)

        // Creating another CmuxSidebarView must preserve the active language bundle.
        _ = CmuxSidebarView(frame: .zero)
        #expect(SidebarLocalization.bundle === deBundle)
    }
}
