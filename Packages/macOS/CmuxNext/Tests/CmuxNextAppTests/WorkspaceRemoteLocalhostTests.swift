import AppKit
import CmuxNextActions
@testable import CmuxNextApp
import CmuxNextDaemon
import CmuxNextDesign
import Foundation
import Testing

/// cx-d0d.41: whose localhost a workspace's browser tabs reach is the person's own choice, kept
/// in personal state. A palette run sets it at once; a command's run (the CLI) changes it only
/// after the person approves it on the native card that takes only their own click or Touch ID, and a declined
/// card changes nothing. Runs against a same-tree cmux-tui daemon.
@MainActor @Suite(.serialized, .timeLimit(.minutes(3)), .enabled(if: SameTreeDaemonBinary.url != nil, "needs the same-tree cmux-tui"))
struct WorkspaceRemoteLocalhostTests {
    static let action: ActionID = "workspace.setRemoteLocalhost"

    @Test func thePersonsChoiceWinsAndACommandNeedsTheirApproval() async throws {
        try await PinnedPageTests.withApp { services, _ in
            let workspace = try #require(services.daemon.store.workspaces.first { $0.screens.contains { !$0.panes.isEmpty } })
            let target = ActionTargetRef(kind: .workspace, id: workspace.id)
            let localhost = services.remoteLocalhost
            let stored = {
                WindowProfiles.qualified(workspace.id, machines: services.machines).flatMap {
                    services.machines.local.store.personal.workspace(session: $0.session, key: $0.key)?.remoteLocalhost
                }
            }
            func invocation(_ choice: String, _ origin: ActionOrigin) -> ActionInvocation {
                ActionInvocation(target: target, arguments: ["localhost": .string(choice)], origin: origin)
            }
            /// The person's card, while it shows.
            @MainActor func card() -> CmuxFloatingDialogPanel? {
                NSApp.windows.lazy.compactMap { $0 as? CmuxFloatingDialogPanel }
                    .first { $0.dialogView?.spec.title == ConfirmationStrings.remoteLocalhostTitle }
            }
            /// Runs as a command and answers its card; returns the run's failure.
            @MainActor func command(_ choice: String, approve: Bool) async throws -> ActionWorkFailure? {
                let work = services.registry.capturingWork { _ = services.registry.perform(Self.action, invocation: invocation(choice, .cli)) }
                try #require(work.count == 1, "a command's run waits for the person")
                try await PasswordManagerRouteTests.until({ card() != nil })
                let shown = try #require(card()), view = try #require(shown.dialogView)
                #expect(view.spec.defaultButton == nil, "Return confirms")
                let confirm = try #require(view.buttonView(CmuxPersonConfirmation.confirmID))
                confirm.performClick(nil)
                #expect(!confirm.accessibilityPerformPress())
                #expect(card() != nil, "a press that is not the person's click answered the card")
                // The panel read the person's own click, or they chose Cancel.
                if approve { shown.onPersonPress?(CmuxPersonConfirmation.confirmID) } else { view.buttonView(CmuxPersonConfirmation.cancelID)?.performClick(nil) }
                return await work[0].value
            }

            #expect(localhost.isEnabled(workspace: workspace.id), "browser.remoteLocalhost is on by default")

            // The palette: the person's own run applies at once.
            #expect(services.registry.perform(Self.action, invocation: invocation("thisMac", .user)))
            try await PasswordManagerRouteTests.until({ stored() == false }, report: { "stored \(String(describing: stored()))" })
            #expect(!localhost.isEnabled(workspace: workspace.id), "the person's choice overrides the setting")

            // A command the person declines changes nothing.
            let declined = try await command("machine", approve: false)
            #expect(declined?.refusal == .unavailable, "a declined card refuses the run: \(String(describing: declined))")
            try await Task.sleep(for: .milliseconds(300))
            #expect(stored() == false)

            // A command the person approves applies.
            let approved = try await command("machine", approve: true)
            #expect(approved == nil, "\(String(describing: approved))")
            try await PasswordManagerRouteTests.until({ stored() == true }, report: { "stored \(String(describing: stored()))" })
            #expect(localhost.isEnabled(workspace: workspace.id))

            // Follow Settings clears the choice.
            #expect(services.registry.perform(Self.action, invocation: invocation("setting", .user)))
            try await PasswordManagerRouteTests.until({ stored() == nil }, report: { "stored \(String(describing: stored()))" })
        }
    }
}
