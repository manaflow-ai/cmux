import CmuxNextBrowser
import Foundation
import Testing

/// Leo 2026-12-10: "im seeing some workspaces come in or out of existence", "it also sometimes goes and steals
/// focus?". A page an agent drives asks for new pages and activation outside any action run: each opens behind it.
struct BrowserTabIntentAgentPageTests {
    private let url = URL(string: "https://github.com/login/oauth/authorize")!

    @Test func everyNewPageAnAgentsPageAsksForOpensBehindIt() {
        for disposition in [BrowserNewTabDisposition.foregroundTab, .backgroundTab, .linkPlacement, .popup, .newWindow] {
            guard case .openURL(let opened, let placed)? = BrowserTabIntent.openURL(url, disposition).fromAgentDrivenPage else {
                Issue.record("\(disposition) was dropped")
                continue
            }
            #expect(opened == url)
            #expect(placed == .backgroundTab, "\(disposition) opened a new window, a selected tab or the link placement")
        }
    }

    @Test func anAgentsPageSelectsNothing() {
        #expect(BrowserTabIntent.activate.fromAgentDrivenPage == nil)
        guard case .close? = BrowserTabIntent.close.fromAgentDrivenPage else {
            Issue.record("window.close() changed")
            return
        }
    }
}
