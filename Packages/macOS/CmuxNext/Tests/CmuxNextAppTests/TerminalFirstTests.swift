import AppKit
import CmuxNextActions
@testable import CmuxNextApp
import CmuxNextDaemon
import CmuxNextDesign
@testable import CmuxNextSettings
import CmuxNextTabs
import Foundation
import Testing

/// Terminal-First (`app.terminalFirst`, Settings > General > Work Style), the one switch cmux 2.0 feedback asked for
/// (Chief felt forced on; no single way back to a plain shell): every way a person opens a workspace or a window starts
/// with a terminal, never the New Tab page, and Show Chief (Cmd-I) says Chief is off instead of bringing it back.
/// Before the switch, only Cmd-T read the terminal template: Cmd-N, New Window and New Space opened the New Tab page.
@MainActor @Suite(.serialized, .timeLimit(.minutes(3)), .enabled(if: SameTreeDaemonBinary.url != nil, "needs the same-tree cmux-tui"))
struct TerminalFirstTests {
    @Test func everyNewWorkspaceAndWindowOpensATerminalAndChiefStaysOff() async throws {
        try await PasswordManagerRouteTests.withApp { services, _ in
            services.agentTabs.localHost = AgentSessionRef.host(installID: "terminal-first")
            try #require(services.agentTabs.canHostChat, "this build has no New Tab page, so nothing would open one")
            let directory = FileManager.default.temporaryDirectory.appending(path: "terminal-first-\(UUID().uuidString)")
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: directory) }
            let url = directory.appending(path: "cmux.json")
            try Data(#"{"app":{"terminalFirst":true}}"#.utf8).write(to: url)
            let settings = SettingsController(registry: services.registry, design: DesignSettings(), fileURL: url,
                                              managedReader: FixedManagedPreferenceReader(ManagedPreferences()), managedWatchFiles: [])
            await settings.reload()
            services.settings = settings

            @MainActor func tabs(_ id: String) -> [TabModel] {
                services.machines.allWorkspaces.first { $0.0.id == id }?.0.screens.flatMap(\.panes).flatMap(\.tabs) ?? []
            }
            @MainActor func described(_ tabs: [TabModel]) -> String {
                tabs.map { "\($0.id) \($0.kind) page=\(services.agentTabs.isNewTabPage($0.id))" }.joined(separator: ", ")
            }
            /// Runs `action` as the person and returns the tabs of the one workspace it made, once it lists a tab.
            @MainActor func newWorkspace(_ action: ActionID) async throws -> [TabModel] {
                let before = Set(services.machines.allWorkspaces.map(\.0.id))
                #expect(services.registry.perform(action, invocation: ActionInvocation(origin: .user)), "\(action) refused")
                @MainActor func made() -> String? { services.machines.allWorkspaces.first { !before.contains($0.0.id) && !tabs($0.0.id).isEmpty }?.0.id }
                try await PasswordManagerRouteTests.until({ made() != nil }, report: { "\(action) made no workspace with a tab" })
                return tabs(try #require(made()))
            }

            // Cmd-N (`newTab`): a terminal, not the New Tab page.
            let cmdN = try await newWorkspace("newTab")
            #expect(!cmdN.isEmpty && cmdN.allSatisfy { $0.kind == .pty && !services.agentTabs.isNewTabPage($0.id) },
                    "Cmd-N opened \(described(cmdN))")

            // New Window (Cmd-Shift-N): its first workspace is a terminal too.
            let window = try await newWorkspace("newWindow")
            #expect(!window.isEmpty && window.allSatisfy { $0.kind == .pty && !services.agentTabs.isNewTabPage($0.id) },
                    "New Window opened \(described(window))")

            // Show Chief (Cmd-I) refuses and says how to turn Chief on, rather than opening it.
            let refusal = services.registry.capturingRefusal {
                _ = services.registry.perform("home.openChiefDock", invocation: ActionInvocation(origin: .user))
            }
            #expect(refusal?.contains("Terminal-First") == true, "Cmd-I with Chief off answered \(refusal ?? "nothing")")
        }
    }
}
