import AppKit
import CmuxNextActions
@testable import CmuxNextApp
import CmuxNextDaemon
import CmuxNextDesign
import CmuxNextOnboarding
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

/// The launch's Agent-First or Terminal-First question (``WorkStyleAsk``): asked once per install, saved as the
/// person's own `app.terminalFirst`, and never over a value the person already set.
@MainActor @Suite(.serialized) struct WorkStyleAskTests {
    static func settings(_ json: String) async throws -> (SettingsController, URL) {
        let directory = FileManager.default.temporaryDirectory.appending(path: "work-style-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let url = directory.appending(path: "cmux.json")
        try Data(json.utf8).write(to: url)
        let settings = SettingsController(writer: TestSettingsWriter(), registry: ActionRegistry(catalog: []), design: DesignSettings(), fileURL: url,
                                          managedReader: FixedManagedPreferenceReader(ManagedPreferences()), managedWatchFiles: [])
        await settings.reload()
        return (settings, url)
    }

    @Test func terminalFirstIsAskedOnceAndSavedAsTheOneSetting() async throws {
        let (settings, url) = try await Self.settings(#"{"tabs":{"newTabTemplate":"classic"}}"#)
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let defaults = try #require(UserDefaults(suiteName: "work-style-\(UUID().uuidString)"))
        final class Shown { var specs: [CmuxDialogSpec] = [] }
        let seen = Shown()
        let answer: (String) -> (CmuxDialogSpec, CmuxDialogScope) async -> CmuxDialogAnswer = { button in
            { spec, _ in seen.specs.append(spec); return CmuxDialogAnswer(button: button, role: .normal) }
        }
        // Skipped onboarding (captures, tests) never asks.
        #expect(await WorkStyleAsk.askOnce(settings: settings, launchAsks: false, in: nil, defaults: defaults, present: answer(WorkStyleAsk.terminalFirstButton)) == nil)
        #expect(seen.specs.isEmpty)

        #expect(await WorkStyleAsk.askOnce(settings: settings, launchAsks: true, in: nil, defaults: defaults, present: answer(WorkStyleAsk.terminalFirstButton)) == .terminal)
        #expect(seen.specs.map(\.identifier) == [WorkStyleAsk.identifier])
        #expect(seen.specs.first?.buttons.map(\.id) == [WorkStyleAsk.agentFirstButton, WorkStyleAsk.terminalFirstButton])
        let file = try JSONC.parse(String(contentsOf: url, encoding: .utf8))
        #expect(file.value(at: ["app", "terminalFirst"])?.boolValue == true)
        #expect(file.value(at: ["tabs", "newTabTemplate"])?.stringValue == "classic", "the person's own template stays")
        #expect(settings.snapshot.terminalFirst && settings.snapshot.newTabOpensTerminal)

        // Answered: the next launch does not ask again.
        #expect(await WorkStyleAsk.askOnce(settings: settings, launchAsks: true, in: nil, defaults: defaults, present: answer(WorkStyleAsk.agentFirstButton)) == nil)
        #expect(seen.specs.count == 1)
    }

    @Test func aDismissalAsksAgainAndAPersonsOwnValueIsTheirAnswer() async throws {
        let defaults = try #require(UserDefaults(suiteName: "work-style-\(UUID().uuidString)"))
        let (fresh, freshURL) = try await Self.settings("{}")
        defer { try? FileManager.default.removeItem(at: freshURL.deletingLastPathComponent()) }
        let dismissed = await WorkStyleAsk.askOnce(settings: fresh, launchAsks: true, in: nil, defaults: defaults) { _, _ in
            CmuxDialogAnswer(button: "", role: .cancel, isDismissal: true)
        }
        #expect(dismissed == nil)
        #expect(WorkStyleAsk.shouldAsk(fresh.snapshot, launchAsks: true, defaults: defaults), "nobody answered: ask on the next launch")
        #expect(!fresh.snapshot.terminalFirst)

        let (set, setURL) = try await Self.settings(#"{"app":{"terminalFirst":false}}"#)
        defer { try? FileManager.default.removeItem(at: setURL.deletingLastPathComponent()) }
        #expect(!WorkStyleAsk.shouldAsk(set.snapshot, launchAsks: true, defaults: defaults), "a value in cmux.json is the person's answer")
        let (template, templateURL) = try await Self.settings(#"{"tabs":{"newTabTemplate":"terminal"}}"#)
        defer { try? FileManager.default.removeItem(at: templateURL.deletingLastPathComponent()) }
        #expect(!WorkStyleAsk.shouldAsk(template.snapshot, launchAsks: true, defaults: defaults), "an earlier terminal-first pick is not asked over")
    }
}
