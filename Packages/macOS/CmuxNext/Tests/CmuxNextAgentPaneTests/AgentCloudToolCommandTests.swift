import Foundation
import Testing
@testable import CmuxNextAgentPane

/// The command a native open (Ctrl-`, Cmd-Shift-L, the palette, the menu bar, the pane toolbar, the New Tab page)
/// sends a Cloud v2 chat's page, which opens the machine's terminal or browser as its header buttons do.
struct AgentCloudToolCommandTests {
    @Test func aTerminalNamesTheChatOnly() {
        #expect(AgentCloudToolCommand(browser: false, session: "s-1").value == "cloudTool:terminal|s-1")
        // A terminal carries no address, whatever the caller passed.
        #expect(AgentCloudToolCommand(browser: false, session: "s-1", url: URL(string: "http://localhost:3000")).value == "cloudTool:terminal|s-1")
    }

    @Test func nativeHeaderIDsStayOutOfTheTerminalCommandAndBrowserAddress() {
        let id = UUID()
        let shell = AgentCloudToolCommand(browser: false, session: "s", typing: "ls | head", requestID: id)
        #expect(shell.value == "cloudTool:terminal:\(id.uuidString)|s|ls | head")
        #expect(shell.value(for: ["cloudTerminal"]) == "cloudTool:terminal|s|ls | head")
        #expect(shell.value(for: ["cloudTerminal", "cloudToolRequestID"]) == shell.value)
        let browser = AgentCloudToolCommand(browser: true, session: "s", url: URL(string: "http://localhost:3000/a"), requestID: id)
        #expect(browser.value == "cloudTool:browser:\(id.uuidString)|s|http://localhost:3000/a")
    }

    @Test func aTerminalCarriesTheCommandTypedForIt() {
        // A New Tab page's Run in Terminal: the command is the rest of the text, `|` and all, on one line.
        #expect(AgentCloudToolCommand(browser: false, session: "s-1", typing: " ls -la | head ").value == "cloudTool:terminal|s-1|ls -la | head")
        #expect(AgentCloudToolCommand(browser: false, session: "s-1", typing: "pwd\nrm -rf x").value == "cloudTool:terminal|s-1|pwd")
        #expect(AgentCloudToolCommand(browser: false, session: "s-1", typing: "  ").value == "cloudTool:terminal|s-1")
        // A browser runs nothing.
        #expect(AgentCloudToolCommand(browser: true, session: "s-1", typing: "ls").value == "cloudTool:browser|s-1")
    }

    @Test func aBrowserCarriesItsWebAddress() {
        #expect(AgentCloudToolCommand(browser: true, session: "s-1").value == "cloudTool:browser|s-1")
        #expect(AgentCloudToolCommand(browser: true, session: "s-1", url: URL(string: "http://localhost:3000/a|b")).value
            == "cloudTool:browser|s-1|http://localhost:3000/a%7Cb")
        // A local file or an internal page is never sent to the machine's browser.
        #expect(AgentCloudToolCommand(browser: true, session: "s-1", url: URL(string: "file:///etc/hosts")).value == "cloudTool:browser|s-1")
    }

    @Test func onlyAPageThatListsTheToolsTakesTheRoute() {
        #expect(AgentCloudToolCommand.offered(by: ["toggleFiles", "cloudTerminal", "cloudBrowser"]))
        #expect(!AgentCloudToolCommand.offered(by: ["toggleFiles", "toggleSideTabs"]))
        #expect(!AgentCloudToolCommand.offered(by: []))
        // A page that just connected lists nothing yet: the chat's harness still says it runs on a machine.
        #expect(AgentCloudToolCommand.offered(by: [], harness: "cloud-v2"))
        #expect(!AgentCloudToolCommand.offered(by: [], harness: "claude"))
    }
}
