import CmuxNextDesign
import CmuxNextDesignTokens
@testable import CmuxNextSidebar
import Foundation
import Testing

/// The hover card the Rust `sidebar_hover_card_rules` op lays out says exactly what the Swift rules said
/// (`LegacyHoverCardContent`, the code before swift-out sidebar step B), over every layout and option.
@MainActor @Suite struct WorkspaceHoverCardRustParityTests {
    private static let now = Date(timeIntervalSince1970: 1_800_000_000)

    private static func link(_ port: Int) -> WorkspacePortLinks.Link {
        let json = #"{"port":\#(port),"label":"localhost:\#(port)","url":"http://localhost:\#(port)/"}"#
        return try! JSONDecoder().decode(WorkspacePortLinks.Link.self, from: Data(json.utf8))
    }

    private static func links(_ ports: String) -> [WorkspacePortLinks.Link]? { ports.contains("5173") ? [link(5173)] : nil }

    private static var workspaces: [SidebarWorkspace] {
        var plain = SidebarWorkspace(id: CmuxNextSidebar.WorkspaceID("plain"), title: "plain")
        plain.directory = "/Users/leo"

        var busy = SidebarWorkspace(id: CmuxNextSidebar.WorkspaceID("busy"), title: "Fix the build", lastActivity: now.addingTimeInterval(-7_200))
        busy.directory = "/Users/leo/src/cmux"
        busy.branch = "lane/fix-build"
        busy.ports = "5173, 8080"
        busy.agentName = "Claude Code"
        busy.agentDisplayName = "builder"
        busy.agentFormerName = "fixer"
        busy.lastMessage = "Done, the build is green."
        busy.notificationText = "Tests passed"
        busy.muted = true
        busy.workspaceDescription = "  my notes  "
        busy.activity = .working(progress: nil)
        busy.presence = [SidebarPresence(id: "a", name: "Claude Code", activity: .editing, target: "main.swift:3"),
                         SidebarPresence(id: "b", name: "Codex", activity: .browsing)]
        busy.reported = SidebarWorkspaceStatus(entries: (0..<5).map { .init(key: "k\($0)", text: "entry \($0)", icon: "star") })
        busy.checklist = (0..<8).map { SidebarChecklistItem(id: "c\($0)", text: "item \($0)", state: $0 % 2 == 0 ? .done : .todo) }
        busy.detail = SidebarWorkspaceDetail(activitySince: now.addingTimeInterval(-300), model: "opus", task: "Fix the build",
                                             command: "make test", commandSince: now.addingTimeInterval(-42),
                                             contextTokens: 312_000, contextWindow: 1_000_000)

        var waits = SidebarWorkspace(id: CmuxNextSidebar.WorkspaceID("waits"), title: "Deploy", lastActivity: now.addingTimeInterval(-30))
        waits.activity = .waiting(kind: nil)
        waits.unread = .count(3)
        waits.pullRequest = "#12"
        waits.directory = "/home/ubuntu"
        waits.detail = SidebarWorkspaceDetail(needsInput: "Allow rm?")

        var chip = SidebarWorkspace(id: CmuxNextSidebar.WorkspaceID("chip"), title: "chip")
        chip.agentChip = .needsYou
        chip.lastMessage = "hello"
        chip.ports = "words only"
        return [plain, busy, waits, chip]
    }

    private static let badges: [SidebarPullRequestBadge?] = [
        nil,
        SidebarPullRequestBadge(count: 2, status: .open, items: [
            SidebarPullRequestItem(url: "u", repository: "manaflow/cmux", number: 7, title: "Fix", state: .merged, additions: 3, deletions: 1),
            SidebarPullRequestItem(url: "u", repository: "manaflow/cmux", number: 6, title: "", state: .closed),
        ]),
    ]

    private static let machines: [SidebarMachine?] = [
        nil,
        SidebarMachine(id: .local, name: "This Mac", kind: .local),
        SidebarMachine(id: CmuxNextSidebar.MachineID("air-blue"), name: "air-blue", kind: .ssh, status: .offline),
        SidebarMachine(id: CmuxNextSidebar.MachineID("cloud"), name: "cloud", kind: .cloud, status: .connected),
        SidebarMachine(id: CmuxNextSidebar.MachineID("srv"), name: "srv", kind: .server, status: .connecting),
    ]

    private static let timeline = [
        SidebarTimelineEntry(kind: .waiting, date: now.addingTimeInterval(-10)),
        SidebarTimelineEntry(kind: .finished, date: now.addingTimeInterval(-60)),
        SidebarTimelineEntry(kind: .started, date: now.addingTimeInterval(-90), isNotice: true),
        SidebarTimelineEntry(kind: .prompt, date: now.addingTimeInterval(-600), text: "Fix the build"),
        SidebarTimelineEntry(kind: .failed, date: now.addingTimeInterval(-900)),
        SidebarTimelineEntry(kind: .prompt, date: now.addingTimeInterval(-1_200), text: "Start"),
    ]

    /// The card as text, with the legacy type's name read as the shipped one.
    private static func said(_ value: Any) -> String {
        String(describing: value).replacingOccurrences(of: "LegacyHoverCardContent", with: "WorkspaceHoverCardContent")
    }

    @Test func cardMatchesTheSwiftRulesOverEveryLayoutAndOption() {
        var checked = 0
        for workspace in Self.workspaces {
            for machine in Self.machines {
                for badge in Self.badges {
                    for layout in WorkspaceHoverCardOptions.Layout.allCases {
                        for flags in 0..<8 {
                            var options = WorkspaceHoverCardOptions()
                            options.layout = layout
                            options.showsTimings = flags & 1 != 0
                            options.showsGit = flags & 2 != 0
                            options.showsPorts = flags & 4 != 0
                            options.showsPrompts = flags != 3
                            options.showsWaiting = flags != 5
                            for looked in [nil, Self.now.addingTimeInterval(-700)] as [Date?] {
                                let rust = WorkspaceHoverCardContent.make(
                                    workspace, machine: machine, now: Self.now, options: options, timeline: Self.timeline,
                                    looked: looked, pullRequests: badge, home: "/Users/leo", portLinks: Self.links)
                                let swift = LegacyHoverCardContent.make(
                                    workspace, machine: machine, now: Self.now, options: options, timeline: Self.timeline,
                                    looked: looked, pullRequests: badge, home: "/Users/leo", portLinks: Self.links)
                                #expect(Self.said(rust) == Self.said(swift), "\(workspace.title) \(layout) \(flags)")
                                checked += 1
                            }
                        }
                    }
                }
            }
        }
        #expect(checked == 4 * 5 * 2 * 5 * 8 * 2)
    }

    @Test func classicPreviewFolderAndConnectionMatchTheSwiftRules() {
        for workspace in Self.workspaces {
            for badge in Self.badges {
                #expect(Self.said(WorkspaceHoverCardContent.make(workspace, machine: nil, now: Self.now, pullRequests: badge, home: "/Users/leo"))
                    == Self.said(LegacyHoverCardContent.make(workspace, machine: nil, now: Self.now, pullRequests: badge, home: "/Users/leo")))
                for showsGit in [true, false] {
                    #expect(Self.said(WorkspaceHoverCardContent.preview(workspace, pullRequests: badge, showsGit: showsGit))
                        == Self.said(LegacyHoverCardContent.preview(workspace, pullRequests: badge, showsGit: showsGit)))
                }
            }
        }
        for directory in [nil, "", "~", "/", "/root", "/Users/leo", "/Users/Shared", "/home/ubuntu", "/home/ubuntu/src", "/Users/leo/src/cmux/"] as [String?] {
            #expect(WorkspaceHoverCardContent.meaningfulFolder(directory, home: "/Users/leo")
                == LegacyHoverCardContent.meaningfulFolder(directory, home: "/Users/leo"), "\(directory ?? "nil")")
        }
        for status in [SidebarMachine.Status.connected, .connecting, .reconnecting, .offline, .updateAvailable, .updateRequired] {
            #expect(WorkspaceHoverCardContent.connectionTone(status) == LegacyHoverCardContent.connectionTone(status))
            #expect(WorkspaceHoverCardContent.connectionWord(status) == LegacyHoverCardContent.connectionWord(status))
        }
    }
}
