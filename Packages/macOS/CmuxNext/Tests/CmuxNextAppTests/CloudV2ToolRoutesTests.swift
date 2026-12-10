import CmuxNextActions
@testable import CmuxNextApp
import CmuxNextBridge
import CmuxNextDaemon
import CmuxNextDaemonService
import Foundation
import Testing

/// A Cloud v2 chat's machine terminal (a tab of this Mac whose program reaches the machine, ``CloudTerminalMarks``)
/// belongs to the chat that opened it: every way a person opens a terminal or browser from that tab goes to the same
/// chat, through the one rule (``CloudChatFocus``) and the one open (`CloudFrontedChats.openOnCloud`), as from the
/// chat itself. User, 2026-12-05: "selecting a cloud chat and doing ctrl + ` for cloud terminal and cmd shift L for
/// cloud browser".
@MainActor @Suite(.serialized)
struct CloudV2ToolRoutesTests {
    struct Opened: Equatable { var browser: Bool; var machine: String; var key: String }

    /// This Mac's pane showing terminal tab `term-1` (surface 7); every Cloud open is recorded in `opened`.
    @MainActor final class Fixture {
        let services: AppServices, pane: PaneModel, local: String
        let surface = SurfaceID(rawValue: 7)
        var opened: [Opened] = []
        init() throws {
            services = MachineIconTests.services()
            AppActions.bind(services)
            let screen = ScreenSnapshot(id: 1, layout: .leaf(1), panes: [PaneSnapshot(id: 1, tabs: [TabSnapshot(surface: surface)])])
            let daemon = services.machines.local
            local = daemon.machineID
            daemon.store.apply(snapshot: DaemonTree(workspaces: [WorkspaceSnapshot(id: 1, key: "ws-mac", name: "Mac", screens: [screen])]))
            daemon.store.noteHandshake(DaemonIdentity(capabilities: [DaemonCapability.frontendBrowserTabs.rawValue], generation: "v2-routes"))
            pane = try #require(daemon.store.workspaces.first?.screens.first?.panes.first)
            services.agentTabs.cloudOpenToolOverride = { [unowned self] browser, chat, _, _ in
                opened.append(Opened(browser: browser, machine: chat.machine, key: chat.key)); return true
            }
        }
        func perform(_ id: ActionID, origin: ActionOrigin = .user) {
            _ = services.registry.capturingRefusal { _ = services.registry.perform(id, invocation: ActionInvocation(target: ActionTargetRef(kind: .pane, id: pane.id), origin: origin)) }
        }
    }

    /// The marks remember which chat opened a machine terminal and a machine browser.
    @Test func theMarksKeepTheChatOfEachMachineTab() {
        let marks = CloudTerminalMarks(), surface = SurfaceID(rawValue: 3)
        #expect(marks.chat(surface: surface, browserMachine: nil) == nil)
        var landed: [SurfaceID] = []
        marks.marking(true, chat: (machine: "mac", key: "chat-1")) { landed.append($0) }(surface)
        #expect(landed == [surface] && marks.isMarked(surface))
        #expect(marks.chat(surface: surface, browserMachine: nil)?.key == "chat-1")
        marks.noteBrowser(machine: "cloud-v2:m_1", chat: (machine: "mac", key: "chat-2"))
        #expect(marks.chat(surface: nil, browserMachine: "cloud-v2:m_1")?.key == "chat-2")
        #expect(marks.chat(surface: SurfaceID(rawValue: 4), browserMachine: "cloud-v2:m_2") == nil)
        // A terminal that is no machine's is neither marked nor a chat's.
        let plain = SurfaceID(rawValue: 5)
        marks.marking(false, chat: (machine: "mac", key: "chat-1")) { _ in }(plain)
        #expect(!marks.isMarked(plain) && marks.chat(surface: plain, browserMachine: nil) == nil)
    }

    /// A surviving Cloud bridge terminal rehydrates its strip identity from process info, while an ordinary shell
    /// remains a local terminal.
    @Test func theMarksRehydrateOnlyCloudBridgeTerminals() {
        let marks = CloudTerminalMarks()
        let cloud = SurfaceID(rawValue: 6), plain = SurfaceID(rawValue: 7)
        marks.rehydrate(cloud, from: TerminalProcessInfoRequest.Response(
            command: "/tmp/cmux-cloud-v2-bridge term --thread thread-1",
            foregroundExecutable: "/tmp/cmux-cloud-v2-bridge"))
        marks.rehydrate(plain, from: TerminalProcessInfoRequest.Response(command: "/bin/zsh", foregroundExecutable: "/bin/zsh"))
        #expect(marks.isMarked(cloud))
        #expect(!marks.isMarked(plain))
    }

    /// Ctrl-` / New Terminal (`newSurface`) from a chat's machine terminal: another terminal of the same chat.
    @Test func newTerminalFromAMachineTerminalGoesToItsChat() throws {
        let f = try Fixture()
        f.services.agentTabs.cloudTerminals.mark(f.surface, chat: (machine: f.local, key: "v2-chat"))
        f.perform("newSurface")
        #expect(f.opened == [Opened(browser: false, machine: f.local, key: "v2-chat")])
    }

    /// Cmd-Shift-L / New Browser (`openBrowser`) from a chat's machine terminal: the same chat's machine browser.
    @Test func newBrowserFromAMachineTerminalGoesToItsChat() throws {
        let f = try Fixture()
        f.services.agentTabs.cloudTerminals.mark(f.surface, chat: (machine: f.local, key: "v2-chat"))
        f.perform("openBrowser")
        #expect(f.opened == [Opened(browser: true, machine: f.local, key: "v2-chat")])
    }

    /// Split Left and Up (a terminal split, no New Tab page) from a chat's machine terminal: a terminal of the same chat.
    @Test(arguments: ["splitLeft", "splitUp"])
    func terminalSplitsFromAMachineTerminalGoToItsChat(_ id: String) throws {
        let f = try Fixture()
        f.services.agentTabs.cloudTerminals.mark(f.surface, chat: (machine: f.local, key: "v2-chat"))
        f.perform(ActionID(rawValue: id))
        #expect(f.opened == [Opened(browser: false, machine: f.local, key: "v2-chat")])
    }

    /// A machine terminal whose chat is closed opens nothing and says so: never this Mac's shell (no test override,
    /// so the real route runs and finds no chat page).
    @Test(arguments: ["newSurface", "openBrowser", "splitLeft"])
    func aMachineTerminalOfAClosedChatOpensNothing(_ id: String) throws {
        let f = try Fixture()
        f.services.agentTabs.cloudOpenToolOverride = nil
        f.services.agentTabs.cloudTerminals.mark(f.surface, chat: (machine: f.local, key: "gone-chat"))
        let before = f.pane.tabs.count
        let refusal = f.services.registry.capturingRefusal { _ = f.services.registry.perform(ActionID(rawValue: id), invocation: ActionInvocation(target: ActionTargetRef(kind: .pane, id: f.pane.id), origin: .user)) }
        #expect(refusal == WorkspaceVerbStrings.cloudChatClosed)
        #expect(f.pane.tabs.count == before && f.opened.isEmpty)
    }

    /// A plain terminal of this Mac, and a script's run from a machine terminal, open here as before.
    @Test func aPlainTerminalAndAScriptsRunStayOnThisMac() throws {
        let f = try Fixture()
        f.perform("newSurface")
        f.services.agentTabs.cloudTerminals.mark(f.surface, chat: (machine: f.local, key: "v2-chat"))
        f.perform("newSurface", origin: .cli)
        #expect(f.opened.isEmpty)
    }
}
