import AppKit
import CmuxNextActions
@testable import CmuxNextApp
import CmuxNextCloud
import CmuxNextDaemon
import CmuxNextTabs
import CmuxNextWindowRules
import Foundation
import Testing
import CmuxNextRemoteView

/// In a workspace whose chat runs on a Cloud machine, a new terminal opens on that machine; New Terminal Tab on This
/// Mac keeps it here; after the chat comes back, new terminals are local again (Leo, 2026-12-01: "a new terminal would
/// be inside that VM ... right-click the new terminal button or whatever it is to be able to make a local terminal").
/// Every entry point (the strip's +, Ctrl-`, the palette, `cmux tab new-terminal`, the header's Terminal and `cloud
/// terminal`) asks ``RemoteTerminalService/newTerminalPlace(besides:in:home:onThisMac:)``, which these drive.
@MainActor @Suite(.serialized)
struct NewTerminalOnChatMachineTests {
    /// A workspace of this Mac with a tab showing a Cloud chat in place and a terminal of this Mac.
    private static func cloudChatWorkspace(_ services: AppServices, machine: String) throws -> (pane: PaneModel, mac: AgentTabKey, chat: AgentTabKey) {
        let local = services.machines.local
        let chatTab = TabSnapshot(surface: SurfaceID(rawValue: 1), tabResourceID: "mac-chat", kind: .conversation, cwd: "/Users/me/app")
        let shell = TabSnapshot(surface: SurfaceID(rawValue: 2), tabResourceID: "mac-shell", kind: .pty, cwd: "/Users/me/app")
        let screen = ScreenSnapshot(id: 1, layout: .leaf(1), panes: [PaneSnapshot(id: 1, tabs: [chatTab, shell])])
        local.store.apply(snapshot: DaemonTree(workspaces: [WorkspaceSnapshot(id: 1, key: "ws-mac", name: "Mac", screens: [screen])]))
        let mac = AgentTabKey(machine: local.machineID, key: "mac-chat"), chat = AgentTabKey(machine: machine, key: "cloud-chat")
        services.agentTabs.frontedChats.front(mac, with: CloudFrontedChats.Front(machine: machine, key: chat.key, workspace: "ws-cloud"))
        let pane = try #require(local.store.workspaces.first?.screens.first?.panes.first, "the workspace has no pane")
        return (pane, mac, chat)
    }

    @Test func aNewTerminalBesideACloudChatRunsOnItsMachine() throws {
        let services = MachineIconTests.services()
        let session = MachineIconTests.cloudMachine(services, id: "vm-term-\(UUID().uuidString.prefix(8))")
        let (pane, _, chat) = try Self.cloudChatWorkspace(services, machine: session.machineID)
        let local = services.machines.local, shell = pane.tabs.last

        let routed = services.remoteTerminals.newTerminalPlace(besides: shell, in: pane, home: local, onThisMac: false)
        #expect(routed.place == .machine(session.machineID, chat: true), "the strip's +, Ctrl-`, the palette and the CLI open on the chat's machine")
        #expect(routed.machine === session.daemon)
        #expect(routed.chat?.chat == chat, "it starts in the agent's folder, read from the chat's own tab")

        let here = services.remoteTerminals.newTerminalPlace(besides: shell, in: pane, home: local, onThisMac: true)
        #expect(here.place == .pane, "New Terminal Tab on This Mac and --on-this-mac open a plain tab here")
        #expect(services.remoteTerminals.cloudChat(in: pane, home: local, selected: nil) != nil, "a terminal of this Mac there is badged This Mac")
    }

    @Test func afterTheChatComesBackNewTerminalsAreLocalAgain() throws {
        let services = MachineIconTests.services()
        let session = MachineIconTests.cloudMachine(services, id: "vm-back-\(UUID().uuidString.prefix(8))")
        let (pane, _, chat) = try Self.cloudChatWorkspace(services, machine: session.machineID)
        services.agentTabs.frontedChats.gone(chat)
        let place = services.remoteTerminals.newTerminalPlace(besides: pane.tabs.last, in: pane, home: services.machines.local, onThisMac: false)
        #expect(place.place == .pane)
        #expect(services.remoteTerminals.cloudChat(in: pane, home: services.machines.local, selected: nil) == nil, "no This Mac badge once the chat is back")
    }

    /// A Cloud machine's own workspace already runs its terminals there; This Mac's terminal is a tab of that workspace.
    @Test func inTheMachinesOwnWorkspaceThisMacIsTheAlternate() throws {
        let services = MachineIconTests.services()
        let session = MachineIconTests.cloudMachine(services, id: "vm-own-\(UUID().uuidString.prefix(8))")
        let tab = TabSnapshot(surface: SurfaceID(rawValue: 1), tabResourceID: "vm-shell", kind: .pty, cwd: "/root/app")
        let screen = ScreenSnapshot(id: 1, layout: .leaf(1), panes: [PaneSnapshot(id: 1, tabs: [tab])])
        session.daemon.store.apply(snapshot: DaemonTree(workspaces: [WorkspaceSnapshot(id: 1, key: "ws-vm", name: "VM", screens: [screen])]))
        let pane = try #require(session.daemon.store.workspaces.first?.screens.first?.panes.first)
        #expect(services.remoteTerminals.newTerminalPlace(besides: pane.tabs.first, in: pane, home: session.daemon, onThisMac: false).place == .pane)
        let here = services.remoteTerminals.newTerminalPlace(besides: pane.tabs.first, in: pane, home: session.daemon, onThisMac: true)
        #expect(here.place == .thisMac)
        #expect(here.machine === services.machines.local)
    }

    /// The rule's round trip: the facts the app sends and the answers it reads back (cmux-window-rules `new_terminal`).
    @Test func theRulesAnswerThroughTheFFI() throws {
        let rules = NewTerminalRules()
        let facts = NewTerminalRules.Facts(onThisMac: false, opensOnChatMachine: true, paneOnThisMac: true, selectedMachine: nil, chatMachine: "vm-1")
        #expect(try #require(rules.place(facts), "the FFI did not answer") == .machine("vm-1", chat: true))
        var off = facts
        off.opensOnChatMachine = false
        #expect(rules.place(off) == .pane, "newTerminal.opensOnChatMachine off keeps terminals here")
        let paused = NewTerminalRules.WakeFacts(answers: false, paused: true, waking: false, refused: false, gone: false, elapsedMs: 0)
        #expect(rules.wake(paused) == .resume, "a paused machine is resumed, then waited on")
        // Right after a resume the machine reads running while its daemon does not answer yet: wait, never time out at once.
        let resumed = NewTerminalRules.WakeFacts(answers: false, paused: false, waking: true, refused: false, gone: false, elapsedMs: 30_000)
        #expect(rules.wake(resumed) == .wait)
        let late = NewTerminalRules.WakeFacts(answers: false, paused: false, waking: true, refused: false, gone: false, elapsedMs: 240_000)
        #expect(rules.wake(late) == .giveUp("timedOut"))
        #expect(RemoteStrings.wakeGaveUp("timedOut", machine: "Box") == RemoteStrings.wakeTimedOut("Box"))
    }

    /// A terminal whose Cloud machine paused says so in plain words, with Connect to wake it.
    @Test func aPausedMachinesTerminalSaysPaused() async throws {
        let services = MachineIconTests.services()
        let session = MachineIconTests.cloudMachine(services, id: "vm-pause-\(UUID().uuidString.prefix(8))")
        session.machine.status = .paused
        let view = RemoteTerminalPlaceholderView(frame: .zero)
        view.onConnect = {}
        view.show(machine: session.machine.title, state: .paused, snapshot: nil)
        #expect(view.accessibilityLabel() == RemoteTerminalPlaceholderView.statusText(.paused, machine: session.machine.title))
    }

    /// `cloud terminal` on the chat's machine opens beside the chat; it used to open a separate workspace.
    @Test func cloudTerminalOpensBesideTheChatNotInANewWorkspace() throws {
        let services = MachineIconTests.services()
        let session = MachineIconTests.cloudMachine(services, id: "vm-cli-\(UUID().uuidString.prefix(8))")
        _ = try Self.cloudChatWorkspace(services, machine: session.machineID)
        let local = services.machines.local, before = local.store.workspaces.count
        var opened: [String: ActionResultValue]?
        let work = services.registry.capturingWork { opened = services.remoteTerminals.besideChat(on: session) }
        work.forEach { $0.cancel() }
        let result = try #require(opened, "`cloud terminal` found no chat on its machine")
        guard case .string(let machine)? = result["machine_id"] else { Issue.record("no machine_id in \(result)"); return }
        #expect(machine == session.machineID)
        #expect(local.store.workspaces.count == before, "no separate workspace")
        #expect(work.count == 1, "a machine not answering yet is woken first, then the terminal opens")
    }

    /// A split from a pane beside a Cloud chat runs on its machine too; asked for this Mac, the pane's own split runs.
    @Test func aSplitBesideACloudChatRunsOnItsMachine() throws {
        let services = MachineIconTests.services()
        let session = MachineIconTests.cloudMachine(services, id: "vm-split-\(UUID().uuidString.prefix(8))")
        let (pane, _, _) = try Self.cloudChatWorkspace(services, machine: session.machineID)
        let local = services.machines.local, shell = pane.tabs.last
        var routed = false
        let work = services.registry.capturingWork {
            routed = services.remoteTerminals.openTerminal(besides: shell, in: pane, home: local, cwd: nil, splitting: .right)
        }
        work.forEach { $0.cancel() }
        #expect(routed, "Split Right beside the chat opens on its machine")
        #expect(work.count == 1)
        #expect(!services.remoteTerminals.openTerminal(besides: shell, in: pane, home: local, cwd: nil, onThisMac: true, splitting: .down),
                "on this Mac: the pane's own split")
    }

    /// A paused chat machine is woken for a new terminal ("Waking <machine>"), never refused at once.
    @Test func aPausedChatMachineIsWokenForANewTerminal() throws {
        let services = MachineIconTests.services()
        let session = MachineIconTests.cloudMachine(services, id: "vm-wake-\(UUID().uuidString.prefix(8))")
        session.machine.status = .paused
        let (pane, _, _) = try Self.cloudChatWorkspace(services, machine: session.machineID)
        let shown = services.refusalHUD.shownCount
        var routed = false
        let work = services.registry.capturingWork {
            routed = services.remoteTerminals.openTerminal(besides: pane.tabs.last, in: pane, home: services.machines.local, cwd: nil)
        }
        work.forEach { $0.cancel() }
        #expect(routed)
        #expect(work.count == 1, "the wait for the machine is the terminal's work")
        #expect(services.refusalHUD.shownCount == shown, "no refusal for a paused machine: \(services.refusalHUD.message ?? "")")
    }
}
