import AppKit
@testable import CmuxNextApp
import CmuxNextDesign
import CmuxNextDaemon
@testable import CmuxNextKeepAwake
@testable import CmuxNextSettings
import Foundation
import Testing

/// Keep-awake starts after the first frame (launch piece 7, cmuxterm-hq docs/design/launch-shell-first.md). A hold
/// taken before that, by the Keep Mac Awake action or the iPhone host, began with no menu bar to tell. `start` shows it.
@MainActor @Suite(.serialized)
struct KeepAwakeMenuBarTests {
    /// Its power-source monitor has an unretained context: never freed in this process (as CmdTTabListReadersTests).
    private static var kept: [KeepAwakeService] = []

    @Test func aHoldTakenBeforeStartShowsOnTheMenuBarOnceItStarts() async throws {
        _ = NSApplication.shared
        let services = AppServices(environment: AppEnvironment.current([:]))
        let directory = FileManager.default.temporaryDirectory.appending(path: "keep-awake-menu-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appending(path: "cmux.json")
        try Data("{}".utf8).write(to: url)
        let settings = SettingsController(writer: TestSettingsWriter(), registry: services.registry, design: DesignSettings(), fileURL: url,
                                          managedReader: FixedManagedPreferenceReader(ManagedPreferences()), managedWatchFiles: [])
        await settings.reload()
        let keepAwake = KeepAwakeService()
        Self.kept.append(keepAwake)
        let menuBar = services.menuBarExtra

        keepAwake.toggleManual() // the Keep Mac Awake action, run before the first frame
        defer { keepAwake.toggleManual() } // ends the hold this test began
        #expect(menuBar.keepingAwake == nil, "fixture: nothing told the menu bar before start")

        keepAwake.start(settings: settings, store: services.daemon.store, menuBar: menuBar)
        #expect(menuBar.keepingAwake != nil, "the hold taken before start is not on the menu bar after it")
    }
}

extension KeepAwakeService {
    func start(settings: SettingsController, store: DaemonStore, menuBar: MenuBarExtra? = nil,
               hasWorkingChat: @escaping @MainActor () -> Bool = { false },
               tabsWorking: @escaping @MainActor @Sendable ([TabModel]) -> Bool = { _ in false }) {
        start(waitForSettings: { await settings.waitForLoad(atLeast: 1) },
              readSettings: {
                  let s = settings.snapshot.sessions
                  return KeepAwakeSettings(
                      agents: KeepAwakePowerMode(rawValue: s.keepAwake.rawValue) ?? .pluggedIn,
                      commands: s.keepAwakeForCommands,
                      phone: KeepAwakePowerMode(rawValue: s.phoneKeepAwake.rawValue) ?? .pluggedIn,
                      phoneWhileConnected: s.phoneKeepsAwakeWhileConnected)
              },
              workspaces: { [weak store] in store?.workspaces },
              readWorkspace: { ws, readCmds in
                  let tabs = ws.screens.flatMap(\.panes).flatMap(\.tabs)
                  let cmds: [KeepAwakeCommandEntry] = readCmds ? tabs.compactMap {
                      guard let since = $0.commandSinceMs else { return nil }
                      return KeepAwakeCommandEntry.from(KeepAwakeTabCommandSnapshot(
                          commandSinceMs: since, commandSeenAt: $0.commandSeenAt,
                          lastOutputMs: $0.lastOutputMs, lastOutputSeenAt: $0.lastOutputSeenAt,
                          hasAgent: $0.agent != nil || $0.agentSession != nil, isTerminal: $0.kind == .pty))
                  } : []
                  return KeepAwakeWorkspaceWork(agentsWorking: tabsWorking(tabs), commands: cmds)
              },
              onKeepingAwake: { [weak menuBar] in menuBar?.keepingAwake = $0 },
              hasWorkingChat: hasWorkingChat)
    }
}
