import AppKit
import CmuxNextActions
import CmuxNextDesign
@testable import CmuxNextSettings
import Foundation
@testable import CmuxNextApp
import Testing

/// Keeps catalog additions from reaching the Debug app's launch assertion
/// without a matching App handler.
@MainActor
struct HandlerCoverageTests {
    @Test func everyTabPaneScreenAndTerminalActionHasAnAppHandler() {
        _ = NSApplication.shared
        let services = AppServices(environment: AppEnvironment.current([:]))
        AppActions.bind(services)

        HandlerCoverage.verify(services.registry)
        let missing = services.registry.unboundActionIDs(in: HandlerCoverage.categories)
        #expect(missing.isEmpty, "catalog actions without App handlers: \(missing.map(\.rawValue).joined(separator: ", "))")
    }

    /// A same-tree build loads the tree's catalog, which can hold terminal rows the FFI step
    /// added before the App's handlers (#38590 step A, #43840): they bind unavailable, so the
    /// Debug app still launches.
    @Test func terminalRowsAheadOfTheirHandlersStillHaveOne() {
        _ = NSApplication.shared
        let services = AppServices(environment: AppEnvironment.current([:]))
        let ids: [ActionID] = ["terminal.fixLastCommand", "terminal.sendLastOutputToChat", "terminal.sendSelectionToChat"]
        services.registry.seed(ids.map { ActionDescriptor(id: $0, title: $0.rawValue, category: .terminal) })
        AppActions.bind(services)

        let missing = services.registry.unboundActionIDs(in: HandlerCoverage.categories)
        #expect(missing.isEmpty, "catalog actions without App handlers: \(missing.map(\.rawValue).joined(separator: ", "))")
    }

    /// Post-frame terminal binding used to replace Send Selection to Chat with the Labs-only Comment
    /// handler, hiding the normal draft action and registering the same action twice at launch.
    @Test func terminalSelectionSurvivesDeferredBinding() throws {
        _ = NSApplication.shared
        let services = AppServices(environment: AppEnvironment.current([:]))
        let id: ActionID = "terminal.sendSelectionToChat"
        services.registry.seed([ActionDescriptor(id: id, title: "Send Selection to Chat", category: .terminal)])
        AppActions.bind(services, deferring: true)
        AppActions.bindDeferred(services)

        let action = try #require(services.registry.action(for: id))
        #expect(!services.registry.duplicateBindings.contains(id))
        #expect(action.targetHidden?(ActionInvocation()) != true)
        #expect(action.targetUnavailableReason?(ActionInvocation()) == nil)
        #expect(action.paletteUnavailableReason?() == nil)
        #expect(action.targetTitle?(ActionInvocation()) == nil)
    }

    @Test func terminalCommentsDecorateTheDraftOnlyWhileEnabled() async throws {
        _ = NSApplication.shared
        let services = AppServices(environment: AppEnvironment.current([:]))
        let id: ActionID = "terminal.sendSelectionToChat"
        services.registry.seed([ActionDescriptor(id: id, title: "Send Selection to Chat", category: .terminal)])
        var drafts = 0
        services.registry.bindEffect(id) { _ in drafts += 1; return .done }
        TerminalHandlers.bindComments(into: services.registry, context: AppActionContext(services: services))
        let action = try #require(services.registry.action(for: id))
        let invoke = try #require(action.effect)
        _ = invoke(ActionInvocation())
        #expect(drafts == 1, "a selection works before Settings load")

        let directory = FileManager.default.temporaryDirectory.appending(path: "terminal-selection-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let file = directory.appending(path: "cmux.json")
        try Data(#"{"labs":{"commentThreads":true}}"#.utf8).write(to: file)
        let settings = SettingsController(writer: TestSettingsWriter(), registry: services.registry, design: DesignSettings(), fileURL: file,
                                          managedReader: FixedManagedPreferenceReader(ManagedPreferences()), managedWatchFiles: [])
        await settings.reload()
        services.settings = settings
        #expect(settings.snapshot.commentThreads)
        #expect(action.targetHidden?(ActionInvocation()) == true, "Comment still needs an eligible terminal and chat")
        #expect(action.targetUnavailableReason?(ActionInvocation()) != nil)
        #expect(action.targetTitle?(ActionInvocation()) != nil)
        _ = invoke(ActionInvocation())
        #expect(drafts == 1, "Comment must not fall through to a plain draft")

        try await settings.set(.bool(false), at: ["labs", "commentThreads"])
        #expect(!settings.snapshot.commentThreads)
        #expect(action.paletteUnavailableReason?() == nil)
        #expect(action.targetHidden?(ActionInvocation()) != true)
        #expect(action.targetUnavailableReason?(ActionInvocation()) == nil)
        #expect(action.targetTitle?(ActionInvocation()) == nil)
        _ = invoke(ActionInvocation())
        #expect(drafts == 2, "turning Comments off restores the draft without rebinding")
        #expect(!services.registry.duplicateBindings.contains(id))
    }

    /// A same-tree build can load a catalog that holds the floating pane rows before the App's
    /// handlers for them (decision 2026-11-17: the catalog rows land first). They bind unavailable
    /// and stay out of each menu, so the Debug app still launches and no menu offers a row that
    /// cannot run. The ids are the list of the placeholders: the change that binds a real handler
    /// takes its id out of that list, or this test is red for that id.
    @Test func floatingPaneRowsAheadOfTheirHandlersStillHaveOne() {
        _ = NSApplication.shared
        let services = AppServices(environment: AppEnvironment.current([:]))
        let ids = FloatingPanePlaceholders.ids
        services.registry.seed(ids.map { ActionDescriptor(id: $0, title: $0.rawValue, category: .pane) })
        AppActions.bind(services)

        let missing = services.registry.unboundActionIDs(in: HandlerCoverage.categories)
        #expect(missing.isEmpty, "catalog actions without App handlers: \(missing.map(\.rawValue).joined(separator: ", "))")
        for id in ids {
            #expect(services.registry.unavailableReason(for: id) != nil, "\(id.rawValue) has no reason")
            #expect(services.registry.action(for: id)?.targetHidden?(ActionInvocation()) == true, "\(id.rawValue) is not hidden")
        }
    }

    @Test func anUnboundCloudActionNamesItsAction() {
        _ = NSApplication.shared
        let services = AppServices(environment: AppEnvironment.current([:]))
        let id: ActionID = "cloudStartSession"
        services.registry.seed([ActionDescriptor(id: id, title: id.rawValue, category: .cloud)])

        AppActions.bind(services)

        let reason = services.registry.unavailableReason(for: id)
        #expect(reason?.contains(id.rawValue) == true)
        #expect(reason?.contains("Update cmux") != true)
    }
}
