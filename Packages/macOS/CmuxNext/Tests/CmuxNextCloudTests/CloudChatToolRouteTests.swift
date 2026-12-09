import CmuxNextCloud
import Testing

/// A Cloud chat's Terminal and Browser open on its Cloud machine, never on this Mac (cmux#55413).
struct CloudChatToolRouteTests {
    @Test func aCloudChatsBrowserUsesItsMachinesLocalhostAndItsTerminalRunsThere() {
        // Shown in place in a Mac tab: a browser beside it on the machine's localhost, a remote terminal beside it.
        #expect(CloudChatToolRoute.resolve(.browser, onCloud: true, shownOnThisMac: true) == .browserBeside)
        #expect(CloudChatToolRoute.resolve(.terminal, onCloud: true, shownOnThisMac: true) == .terminalBeside)
        // In its machine's workspace: the pane's own browser and split already use the machine.
        #expect(CloudChatToolRoute.resolve(.browser, onCloud: true, shownOnThisMac: false) == .asLocal)
        #expect(CloudChatToolRoute.resolve(.terminal, onCloud: true, shownOnThisMac: false) == .asLocal)
    }

    @Test(arguments: [CloudChatToolRoute.Tool.browser, .terminal, .other], [true, false])
    func aLocalChatsToolsAreUnchanged(tool: CloudChatToolRoute.Tool, shown: Bool) {
        #expect(CloudChatToolRoute.resolve(tool, onCloud: false, shownOnThisMac: shown) == .asLocal)
    }
}

/// One rule decides which Cloud chat a person's new terminal or browser goes to (cmux#57249).
struct CloudChatFocusTests {
    @Test func aMacTabShowingACloudChatSendsItsToolsToThatChatsMachine() {
        let mac = CloudChatFocus.Shown(machine: "mac", key: "mac-1", fronts: ("vm-1", "chat-1"), onCloud: false, isChat: true)
        #expect(CloudChatFocus.resolve(byPerson: true, namesPlace: false, shown: mac) == .cloudChat(machine: "vm-1", key: "chat-1"))
    }

    @Test func aCloudMachinesOwnChatSendsItsToolsThere() {
        let chat = CloudChatFocus.Shown(machine: "vm-1", key: "chat-1", onCloud: true, isChat: true)
        #expect(CloudChatFocus.resolve(byPerson: true, namesPlace: false, shown: chat) == .cloudChat(machine: "vm-1", key: "chat-1"))
    }

    @Test func otherTabsScriptsAndPlacedOpensAreUnchanged() {
        let localChat = CloudChatFocus.Shown(machine: "mac", key: "c", onCloud: false, isChat: true)
        let cloudTerminal = CloudChatFocus.Shown(machine: "vm-1", key: "t", onCloud: true, isChat: false)
        let fronted = CloudChatFocus.Shown(machine: "mac", key: "m", fronts: ("vm-1", "chat-1"), onCloud: false, isChat: true)
        #expect(CloudChatFocus.resolve(byPerson: true, namesPlace: false, shown: localChat) == .asBefore)
        #expect(CloudChatFocus.resolve(byPerson: true, namesPlace: false, shown: cloudTerminal) == .asBefore)
        #expect(CloudChatFocus.resolve(byPerson: true, namesPlace: false, shown: nil) == .asBefore)
        #expect(CloudChatFocus.resolve(byPerson: false, namesPlace: false, shown: fronted) == .asBefore, "a script keeps its target")
        #expect(CloudChatFocus.resolve(byPerson: true, namesPlace: true, shown: fronted) == .asBefore, "an open that names its place keeps it")
    }

    @Test func aRemoteCloudTerminalOrCloudBrowserSendsItsToolsToThatMachine() {
        let remoteTerm = CloudChatFocus.Shown(machine: "mac", key: "rt-1", cloudMachine: "vm-1", onCloud: false, isChat: false)
        #expect(CloudChatFocus.resolve(byPerson: true, namesPlace: false, shown: remoteTerm) == .cloudTab(machine: "vm-1"))
        #expect(CloudChatFocus.resolve(byPerson: false, namesPlace: false, shown: remoteTerm) == .asBefore)
        #expect(CloudChatFocus.resolve(byPerson: true, namesPlace: true, shown: remoteTerm) == .asBefore)
    }

    /// A New Tab page from a Cloud tab: Terminal runs or types its one line there, and Browser (blank, web URL, localhost
    /// or search) opens a browser on the machine's localhost; local internal pages (`cmux:`, `chrome:`, `file:`), setup
    /// (`keep`), agent picks and multi-line commands stay this Mac's.
    @Test func aNewTabPagesPicksFromACloudChat() {
        #expect(CloudChatFocus.pick(terminal: true, browser: false, text: " ls ", run: true, keep: false, picked: true) == .terminal(typing: "ls\n"))
        #expect(CloudChatFocus.pick(terminal: true, browser: false, text: "", run: true, keep: false, picked: true) == .terminal(typing: nil))
        #expect(CloudChatFocus.pick(terminal: true, browser: false, text: "git st", run: false, keep: false, picked: true) == .terminal(typing: "git st"))
        #expect(CloudChatFocus.pick(terminal: true, browser: false, text: "a\nb", run: true, keep: false, picked: true) == nil)
        #expect(CloudChatFocus.pick(terminal: true, browser: false, text: "claude /login", run: true, keep: true, picked: true) == nil)
        #expect(CloudChatFocus.pick(terminal: false, browser: true, text: "  ", run: true, keep: false, picked: true) == .browser)
        #expect(CloudChatFocus.pick(terminal: false, browser: true, text: "example.com", run: true, keep: false, picked: true) == .browser)
        #expect(CloudChatFocus.pick(terminal: false, browser: true, text: "http://localhost:9900", run: true, keep: false, picked: true) == .browser)
        #expect(CloudChatFocus.pick(terminal: false, browser: true, text: "cmux://settings", run: true, keep: false, picked: true) == nil)
        #expect(CloudChatFocus.pick(terminal: false, browser: true, text: "chrome://history", run: true, keep: false, picked: true) == nil)
        #expect(CloudChatFocus.pick(terminal: false, browser: true, text: "file:///tmp/a.md", run: true, keep: false, picked: true) == nil)
        #expect(CloudChatFocus.pick(terminal: false, browser: false, text: "hi", run: true, keep: false, picked: true) == nil)
        #expect(CloudChatFocus.pick(terminal: true, browser: false, text: "npm i -g x", run: true, keep: false, picked: false) == nil,
                "the page's Install / Log In (not typed in its field) acts on this Mac's harness")
    }
}
