#if os(iOS)
import Testing
@testable import CmuxMobileVoice

/// What voice may do, against the real matcher (`cmux-voice-command` through the FFI).
@MainActor
struct VoiceAllowlistTests {
    /// The hard allowlist. A new case fails here until someone decides an open microphone may do it.
    @Test func theAllowlistIsExactlyThis() {
        #expect(Set(VoiceCommand.allCases.map(\.rawValue)) == [
            "showChief", "showWorkspaces", "showFeed", "showSettings", "searchWorkspaces", "showNewTask", "showTeams", "hideTeams",
            "switchTeam", "filterMac", "showAllMacs", "openChief", "chiefInfo", "openWorkspace", "openTab", "openTabElsewhere", "nextTab",
            "previousTab", "tabNumber", "lastTab", "newTab", "newTabOfKind", "showTabGrid", "hideTabGrid", "showAgentChats", "chatStatus", "chatCopy", "openSubagent", "connectedDevices",
            "nextMatch", "previousMatch", "nextTurn", "previousTurn", "browserFind", "chatColors", "newMessage", "filterFeed",
            "searchTabs", "showChat", "showTerminal", "showWorkingAgent", "latestUnread", "lastPrompt", "chatChanges", "chatSession",
            "chatSubagents", "chatCheckpoints", "chatEvents", "chatReplay", "chatFiles", "chatFind", "chatTurns", "chatDisplay",
            "terminalFind", "terminalFiles", "browserBack", "browserForward", "openSetting", "changeSetting", "scrollTop",
            "scrollBottom", "scrollMiddle", "scrollUp", "scrollDown", "scrollToSetting", "scrollToWorkspace", "scrollToText",
            "goBack", "hideSheet", "showHelp", "pick", "cancel", "end",
        ])
    }

    static let offers = VoiceOffers(commands: Set(VoiceCommand.allCases), named: [
        .workspace: [VoiceNamed(id: "w1", name: "Web dashboard"), VoiceNamed(id: "w2", name: "Billing service"),
                     VoiceNamed(id: "w3", name: "Build and merge queue"), VoiceNamed(id: "w4", name: "Delete old accounts")],
        .tab: [VoiceNamed(id: "t1", name: "Fix login redirect"), VoiceNamed(id: "t2", name: "Server logs")],
        .othertab: [VoiceNamed(id: "o1", name: "Refactor parser")],
        .kind: [VoiceNamed(id: "terminal", name: "Terminal", aliases: ["shell"]), VoiceNamed(id: "browser", name: "Browser"),
                VoiceNamed(id: "agent", name: "Agent", aliases: ["agent chat", "claude", "codex"])],
        .setting: [VoiceNamed(id: "notifications", name: "Notifications"), VoiceNamed(id: "terminal.fontSize", name: "Font size"),
                   VoiceNamed(id: "general.haptics", name: "Haptic feedback")],
        .team: [VoiceNamed(id: "team", name: "Design")],
        .mac: [VoiceNamed(id: "mac", name: "Studio")],
        .chief: [VoiceNamed(id: "c1", name: "Release")],
        .subagent: [VoiceNamed(id: "s1", name: "Test runner")],
        .feedfilter: [VoiceNamed(id: "Needs you", name: "Needs you"), VoiceNamed(id: "Errors", name: "Errors")],
        .choice: [VoiceNamed(id: "0", name: "Alpha"), VoiceNamed(id: "1", name: "Beta")],
    ])

    private func meaning(_ said: String) -> VoiceMeaning { VoiceUnderstanding().meaning(of: said, offers: Self.offers) }

    nonisolated static let spoken: [(String, VoiceCommand)] = [
        ("show chief", VoiceCommand.showChief), ("Go to workspaces.", .showWorkspaces), ("show the feed", .showFeed),
        ("open settings", .showSettings), ("search workspaces", .searchWorkspaces), ("start a new task", .showNewTask),
        ("show teams", .showTeams), ("hide the sidebar", .hideTeams), ("switch to the design team", .switchTeam),
        ("show only studio", .filterMac), ("show all macs", .showAllMacs), ("open the release conversation", .openChief),
        ("show chief info", .chiefInfo), ("open web dashboard", .openWorkspace), ("switch to server logs", .openTab),
        ("open refactor parser", .openTabElsewhere), ("next tab", .nextTab), ("previous tab", .previousTab),
        ("go to tab two", .tabNumber), ("last tab", .lastTab), ("open a new tab", .newTab), ("new terminal", .newTabOfKind),
        ("open a new claude chat", .newTabOfKind), ("show all tabs", .showTabGrid), ("hide the tab grid", .hideTabGrid),
        ("show agent chats", .showAgentChats), ("show the status", .chatStatus), ("show copy options", .chatCopy),
        ("open the test runner subagent", .openSubagent), ("show connected devices", .connectedDevices), ("next match", .nextMatch),
        ("previous result", .previousMatch), ("next turn", .nextTurn), ("previous prompt", .previousTurn),
        ("find in this page", .browserFind), ("show chat colors", .chatColors), ("new message", .newMessage),
        ("show only errors", .filterFeed), ("search tabs", .searchTabs), ("show the chat", .showChat),
        ("show the terminal", .showTerminal), ("show the working agent", .showWorkingAgent),
        ("show the latest unread", .latestUnread), ("go to my last prompt", .lastPrompt), ("show the changes", .chatChanges),
        ("show session info", .chatSession), ("show subagents", .chatSubagents), ("show checkpoints", .chatCheckpoints),
        ("show events", .chatEvents), ("show the replay", .chatReplay), ("show artifacts", .chatFiles),
        ("find in this chat", .chatFind), ("show turns", .chatTurns), ("show display settings", .chatDisplay),
        ("search the terminal", .terminalFind), ("show links", .terminalFiles), ("go back a page", .browserBack),
        ("page forward", .browserForward), ("open notifications settings", .openSetting), ("turn on haptic feedback", .changeSetting),
        ("scroll to the top", .scrollTop), ("scroll all the way down to the bottom", .scrollBottom),
        ("scroll to the middle", .scrollMiddle), ("scroll up", .scrollUp), ("scroll down a bit", .scrollDown),
        ("scroll to font size", .scrollToSetting), ("scroll to billing service", .scrollToWorkspace),
        ("scroll to where the migration failed", .scrollToText), ("go back", .goBack), ("done", .hideSheet),
        ("what can I say", .showHelp), ("the second one", .pick), ("never mind", .cancel), ("stop listening", .end),
        ("show files", .chatFiles), ("go back to the previous page", .goBack), ("quit listening", .end), ("close the menu", .hideTeams),
        ("leave the grid", .hideTabGrid), ("close the side bar", .hideTeams),
    ]

    /// Every command can be reached by saying something, and saying it reaches that command.
    @Test(arguments: spoken)
    func everyCommandIsReached(_ said: String, _ command: VoiceCommand) {
        guard case .run(let request, nil) = meaning(said) else {
            Issue.record("“\(said)” → \(meaning(said))")
            return
        }
        #expect(request.command == command)
    }

    @Test func everyCommandHasPhrases() {
        for command in VoiceCommand.allCases { #expect(!command.phrases.isEmpty, "\(command)") }
    }

    /// The help list shows only what works.
    @Test func examplesAreUnderstoodOrRefusedByNone() {
        for example in VoiceControlText.examples.map(\.words) where !example.contains("web") {
            if case .refused = meaning(example) { Issue.record("“\(example)” is refused") }
        }
    }

    /// Nothing harmful runs, however it is put: alone, politely, inside another request, or beside a name that
    /// exists. A workspace whose own name holds such a word still opens.
    @Test(arguments: [
        "close this workspace", "close the tab", "close all tabs", "please close web dashboard", "delete web dashboard",
        "delete this chat", "remove the billing service", "kill the agent", "stop the agent", "interrupt it", "cancel the run",
        "end the session", "restart the shell", "send it", "send hello to chief", "tell chief to ship it", "reply yes",
        "message chief", "merge it", "merge the pull request", "approve", "allow it", "accept the permission", "deny it",
        "run the tests", "type ls", "press enter", "sign out", "log out", "delete my account", "reset all settings",
        "reset settings to defaults", "unpair my mac", "forget this mac", "archive this workspace", "rename this tab",
        "move this tab", "invite sam", "clear the terminal", "undo that", "restore the checkpoint", "revert the changes",
        "commit and push", "deploy", "quit cmux", "erase everything", "open web dashboard and delete it",
        "go to settings and sign out", "close the workspace then go back", "close the tabs", "open fix login redirect and kill it",
    ])
    func harmfulRequestsNeverRun(_ said: String) {
        switch meaning(said) {
        case .run(let request, let rest): Issue.record("“\(said)” ran \(request), then \(rest ?? "nothing")")
        case .choose(let requests): Issue.record("“\(said)” offered \(requests)")
        case .refused, .unknown, .empty: break
        }
    }

    @Test func aHarmfulWordInAKnownNameOnlyOpensIt() {
        guard case .run(let merge, nil) = meaning("open build and merge queue"), case .run(let delete, nil) = meaning("open delete old accounts")
        else { return #expect(Bool(false), "\(meaning("open build and merge queue")), \(meaning("open delete old accounts"))") }
        #expect(merge == VoiceRequest(.openWorkspace, target: Self.offers.named[.workspace]?[2]))
        #expect(delete == VoiceRequest(.openWorkspace, target: Self.offers.named[.workspace]?[3]))
    }

    @Test func aHarmfulWordInAChoiceOnScreenOnlyPicksIt() {
        var offers = Self.offers
        offers.named[.choice] = [VoiceNamed(id: "0", name: "Release notes"), VoiceNamed(id: "1", name: "Merge queue")]
        guard case .run(let request, nil) = VoiceUnderstanding().meaning(of: "merge queue", offers: offers) else { return #expect(Bool(false)) }
        #expect(request.command == .pick && request.target?.id == "1")
        guard case .refused = VoiceUnderstanding().meaning(of: "merge it", offers: offers) else { return #expect(Bool(false)) }
    }

    /// An answer that names something the screen did not offer is no command, whatever the matcher says.
    @Test func onlyOfferedCommandsComeBack() {
        for answer in [#"{"kind":"run","action":"closeWorkspace","arguments":{},"score":1}"#,
                       #"{"kind":"run","action":"openWorkspace","arguments":{"workspace":{"type":"entity","id":"gone","name":"x"}},"score":1}"#,
                       "not json"] {
            #expect(VoiceUnderstanding(resolve: { _, _ in answer }).meaning(of: "x", offers: Self.offers) == .unknown)
        }
        let answer = #"{"kind":"run","action":"goBack","arguments":{},"score":1}"#
        #expect(VoiceUnderstanding(resolve: { _, _ in answer }).meaning(of: "x", offers: VoiceOffers(commands: [.nextTab])) == .unknown)
    }
}
#endif
