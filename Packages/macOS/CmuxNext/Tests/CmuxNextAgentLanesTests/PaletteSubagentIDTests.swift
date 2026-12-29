import CmuxNextAgentActivity
@testable import CmuxNextAgentLanes
import CmuxNextDaemon
import CmuxNextPalette
import Foundation
import Testing

/// Cmd-P finds a Chief subagent's workspace by its short id (Lawrence 2026-10-23, msg 11943).
/// The Chief names each subagent's acpmux session `optchat-sub-<home>-a<N>` and opens its
/// workspace with that session's chat tab, so the chat tab is where the workspace's id is
/// stored: every subagent workspace whose chat is still in the Chief's acpmux has it, the
/// older ones too. An older Chief put the id in front of the workspace name (`a345 · task`).
/// Agent chat rows read as their chat, never as the `about:blank` their records carry.
@MainActor
struct PaletteSubagentIDTests {
    private static let chief = "chief:2e448bc2"

    private static func lane(_ id: String, _ name: String) -> AgentActivityLane {
        AgentActivityLane(id: id, name: name, title: name, peer: nil, parent: "optchat-chief:2e448bc2",
                          state: .idle, since: nil, error: nil, harness: "claude")
    }

    private static let ids = ChiefSubagentIDs(lanes: [
        "s612": lane("s612", "optchat-sub-2e448bc2-a612"),
        "s7": lane("s7", "optchat-sub-2e448bc2-a7-2"),
        "peer": lane("peer", "chief-subagents-2/optchat-sub-2e448bc2-a601"),
        "turn": lane("turn", "optchat-2e448bc2-14"),
        "mine": lane("mine", "claude-sr-2"),
    ])

    @Test func aSubagentsChatTabNamesItsWorkspace() {
        let chat = AgentSessionRef(host: Self.chief, session: "s612", harness: "claude")
        #expect(Self.ids.id(name: "Markdown pane omnibar back", chats: [chat]) == "a612")
        #expect(Self.ids.id(name: "x", chats: [AgentSessionRef(host: Self.chief, session: "s7")]) == "a7",
                "acpmux's -2 dedupe suffix is not part of the id")
        #expect(Self.ids.id(name: "x", chats: [AgentSessionRef(host: Self.chief, session: "peer")]) == "a601",
                "a cloud subagent's session is named under its peer")
    }

    @Test func otherChatsNameNoSubagent() {
        #expect(Self.ids.id(name: "cmux", chats: [AgentSessionRef(host: Self.chief, session: "turn")]) == nil)
        #expect(Self.ids.id(name: "cmux", chats: [AgentSessionRef(host: "install:me", session: "mine")]) == nil)
        #expect(Self.ids.id(name: "cmux", chats: [AgentSessionRef(host: Self.chief, session: "gone")]) == nil)
        #expect(Self.ids.id(name: "cmux", chats: [AgentSessionRef(host: Self.chief)]) == nil)
    }

    @Test func anOlderChiefsWorkspaceNameCarriesItsID() {
        #expect(Self.ids.id(name: "a212 · Chief agents", chats: []) == "a212")
        #expect(Self.ids.id(name: "a6 parity", chats: []) == nil)
        #expect(Self.ids.id(name: "a · b", chats: []) == nil)
    }

    @Test func anAgentChatRowReadsAsItsChatNotAboutBlank() {
        let entries = [
            PaletteNavigationEntry(id: "chat", kind: .tab(.agentChat), title: "about:blank", workspaceTitle: "Cmd-T tabs self-close"),
            PaletteNavigationEntry(id: "empty", kind: .tab(.agentChat), title: "", workspaceTitle: "w"),
            PaletteNavigationEntry(id: "web", kind: .tab(.browser), title: "about:blank", workspaceTitle: "w"),
            PaletteNavigationEntry(id: "shell", kind: .tab(.terminal), title: "zsh", workspaceTitle: "w"),
        ]
        let titled = PaletteNavigationEntry.titled(entries) { entry in
            ["chat": "Fix the tab close race", "empty": "Empty chat", "web": "New Tab", "shell": "never asked"][entry.id]
        }
        #expect(titled.map(\.title) == ["Fix the tab close race", "Empty chat", "New Tab", "zsh"])
    }
}

@Suite struct AgentLanesChiefParsingParityTests {
    private static func referenceSessionID(_ sessionName: String) -> String? {
        let bare = sessionName.split(separator: "/").last.map(String.init) ?? sessionName
        let parts = bare.split(separator: "-")
        guard parts.count > 3, parts[0] == "optchat", parts[1] == "sub" else { return nil }
        let text = parts[3]
        guard text.count > 1, text.first == "a", text.dropFirst().allSatisfy({ ("0"..."9").contains($0) }) else { return nil }
        return String(text)
    }

    private static func referenceWorkspaceID(_ workspaceName: String) -> String? {
        let name = workspaceName.drop(while: \.isWhitespace)
        guard let dot = name.range(of: " · ") else { return nil }
        let text = name[..<dot.lowerBound]
        guard text.count > 1, text.first == "a", text.dropFirst().allSatisfy({ ("0"..."9").contains($0) }) else { return nil }
        return String(text)
    }

    private static func referenceRole(_ name: String) -> ChiefSessionRole {
        let parts = name.split(separator: "-", omittingEmptySubsequences: false)
        guard parts.first == "optchat", parts.count >= 3 else { return .other }
        if parts[1] == "sub" { return .subagent }
        let numbers = parts.dropFirst(2)
        return parts[1] != "compact" && numbers.count <= 2 && numbers.allSatisfy { Int($0) != nil } ? .turn : .other
    }

    private static func referenceTurnNumber(_ name: String) -> Int? {
        let parts = name.split(separator: "-")
        return parts.count > 2 ? Int(parts[2]) : nil
    }

    private static func referenceSubagentNumber(_ name: String) -> Int? {
        let parts = name.split(separator: "-")
        guard parts.count > 3, parts[3].first == "a" else { return nil }
        return Int(parts[3].dropFirst())
    }

    @Test @MainActor func chiefSubagentIDsMatchReferenceAcrossEdgeCases() {
        let sessionNames = [
            "", "optchat", "optchat-sub", "optchat-sub-home", "optchat-sub-2e448bc2-a612",
            "optchat-sub-2e448bc2-a7-2", "peer/optchat-sub-2e448bc2-a601", "a/b/optchat-sub-h-a99/",
            "///", "optchat--sub--h--a42", "optchat-sub-h-a", "optchat-sub-h-b12",
            "optchat-sub-h-a12x", "optchat-2e448bc2-14", "claude-sr-2",
        ]
        for name in sessionNames {
            #expect(ChiefSubagentIDs.id(sessionName: name) == Self.referenceSessionID(name), "session=\(name)")
        }

        let workspaceNames = [
            "", "   ", "a212 · Chief agents", "  \ta0 · task", "\u{00A0}a42 · unicode space",
            "a6 parity", "a · b", "b12 · wrong letter", "a12x · bad digit", "My regular workspace · notes",
            "a999999 · big", "a12 · a34 · two dots",
        ]
        for name in workspaceNames {
            #expect(ChiefSubagentIDs.id(workspaceName: name) == Self.referenceWorkspaceID(name), "ws=\(name)")
        }
    }

    @Test func chiefSessionRoleAndNumbersMatchReference() {
        let names = [
            "", "optchat", "optchat-home", "optchat-home-1", "optchat-home-12-2", "optchat-home-12-2-3",
            "optchat-home--1", "optchat-home-abc", "optchat-home-1-abc", "optchat-compact-6b68ac4a-3",
            "optchat-sub-home-a1", "optchat-sub-home-a42-2", "optchat-sub-home-a-5", "optchat-sub-home-a",
            "optchat-sub-home-b7", "optchat-sub-home-a99999999999999999999999", "optchat-home-+7",
            "optchat-home-9999999999999999999999999", "optchat--1-2", "other-session-3-a4",
        ]
        for name in names {
            #expect(ChiefSessionRole(name: name) == Self.referenceRole(name), "name=\(name)")
            let lane = AgentActivityLane(id: name, name: name, title: name, peer: nil, parent: nil,
                                         state: .idle, since: nil, error: nil, harness: "claude")
            #expect(lane.turnNumber == Self.referenceTurnNumber(name), "turnNumber name=\(name)")
            #expect(lane.subagentNumber == Self.referenceSubagentNumber(name), "subagentNumber name=\(name)")
        }
    }
}
