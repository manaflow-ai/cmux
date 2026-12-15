import CmuxNextDaemon
import CmuxNextDesign
import CmuxNextImportCards
import CmuxNextImportSuggestions
@testable import CmuxNextOnboarding
import CmuxNextPages
import Foundation
import Testing

/// An upgrade from classic cmux asks the classic import exactly once on its first launch, on every onboarding path:
/// the immersive walk finished or skipped (no Set Up card: the dialog asks once it closes), onboarding skipped
/// (`--skip-onboarding`), onboarding already finished on an earlier launch, the Set Up card's cmux Classic row
/// answered, Meet Chief skipped before the card, and the card hidden (skipping setup) while its row still asked.
/// Before, Hide left the ask unanswered and that launch showed no prompt at all.
@MainActor @Suite(.serialized) struct ClassicImportOnePromptTests {
    private static let replaced = ["cli.install.offeredAtLaunch"]
    private static let plan = FirstRunSetup.ClassicOffer(workspaces: 3, app: "cmux", savedAt: 1_793_000_000, running: false)
    private static let quiet = SetupCardEnvironment(account: { (true, nil) }, signInAccount: {}, cliState: { "installed" }, installCLI: { _ in },
                                                    openAgents: {})

    /// One launch's migration through ``FirstRunSetup/classicMigration(seam:offer:dialog:screenReader:imported:_:)``:
    /// it asks `plan` once (unless `asks` is false: classic has nothing, or it was already imported), and counts the
    /// dialog's asks; the dialog answers Import.
    @MainActor private final class Launch {
        var dialogs = 0

        func start(_ setup: FirstRunSetup, asks: Bool = true) -> Task<ClassicImportAnswer?, Never> {
            Task { @MainActor in
                try? await setup.classicMigration(seam: nil, offer: { $0 }, dialog: { [self] _ in dialogs += 1; return .accepted },
                                                  screenReader: { false }) { confirm -> ClassicImportAnswer? in
                    guard asks else { return nil }
                    return await confirm(ClassicImportOnePromptTests.plan)
                }
            }
        }

        /// Prompts the person saw: the dialog's, plus the card row's when it was the one answered.
        func prompts(_ setup: FirstRunSetup) -> Int { dialogs + (setup.classicAnswer == nil ? 0 : 1) }
    }

    private func defaults(_ state: String? = nil) throws -> UserDefaults {
        let suite = "cmux-classic-one-prompt-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(testSuiteName: suite))
        defaults.removePersistentDomain(forName: suite)
        if let state { defaults.set(state, forKey: FirstRunSetup.stateKey) }
        return defaults
    }

    private func click(_ event: TimeInterval) -> PageCallContext {
        PageCallContext(page: PageDescriptor.setupCard.id, userGesture: true, gestureEvent: event)
    }

    private func until(_ done: () -> Bool) async {
        let deadline = ContinuousClock.now + .seconds(5)
        // test-only: waits for the launch's ask to reach the card, bounded by the deadline
        while !done(), ContinuousClock.now < deadline { try? await Task.sleep(for: .milliseconds(10)) }
    }

    /// No Set Up card this launch: the immersive walk (completed or skipped alike; the launch never routes a card,
    /// it waits for the walk to close), `--skip-onboarding`, and onboarding finished on an earlier launch. The dialog
    /// asks, once.
    @Test(arguments: ["immersive", "skipOnboarding", "finishedEarlier"])
    func withNoCardTheDialogAsksOnce(_ path: String) async throws {
        let store = try defaults(path == "finishedEarlier" ? "ended" : nil)
        let setup = FirstRunSetup(defaults: store, skipsOnboarding: path == "skipOnboarding")
        if path == "finishedEarlier" { #expect(setup.route(isFirstRun: false, replacedKeys: Self.replaced) == .cardOwns) }
        #expect(!setup.shows, "\(path)")
        let launch = Launch()
        #expect(await launch.start(setup).value == .accepted, "\(path)")
        #expect(launch.dialogs == 1 && launch.prompts(setup) == 1 && setup.classic == nil, "\(path)")
    }

    /// The Set Up card shows (a first run on the Home card): its cmux Classic row asks, the person's click there is the
    /// one prompt (Import or Not Now), and no dialog follows; Hide (skipping setup) while it asks hands the ask to the
    /// dialog in this launch, also once.
    @Test(arguments: ["importClassic", "declineClassic", "hide"])
    func onTheCardTheRowOrElseTheDialogAsksOnce(_ press: String) async throws {
        let setup = FirstRunSetup(defaults: try defaults())
        #expect(setup.route(isFirstRun: true, replacedKeys: Self.replaced) == .startCard)
        let provider = SetupCardPageProvider(setup: setup, agents: nil, environment: Self.quiet)
        defer { provider.stop() }
        let launch = Launch()
        let run = launch.start(setup)
        await until { setup.classic != nil }
        if press == "hide" {
            _ = try await provider.call("cmux.setup.hide", params: [:], context: click(1))
        } else {
            _ = try await provider.call("cmux.setup.run", params: ["action": ["kind": .string(press)]], context: click(1))
        }
        let answer = await run.value
        #expect(answer == (press == "declineClassic" ? ClassicImportAnswer.declined : ClassicImportAnswer.accepted), "\(press)")
        #expect(launch.dialogs == (press == "hide" ? 1 : 0) && launch.prompts(setup) == 1, "\(press)")
        #expect(press != "hide" || (!setup.shows && setup.classic == nil), "Hide ends the card and leaves no row asking")
    }

    /// Meet Chief ("Hey, I'm Chief... Continue / Skip") holds the card back: the ask waits on the row while it
    /// holds, and once Skip ends Meet Chief the card is drawn and its row is the one prompt; skipping the card too
    /// (Hide) brings the dialog, once.
    @Test(arguments: [false, true])
    func skippingMeetChiefStillAsksOnce(_ hidesCard: Bool) async throws {
        let setup = FirstRunSetup(defaults: try defaults(), cardWait: .milliseconds(50))
        var meetChief = true
        setup.cardHeld = { meetChief }
        #expect(setup.route(isFirstRun: true, replacedKeys: Self.replaced) == .startCard)
        let launch = Launch()
        let run = launch.start(setup)
        await until { setup.classic != nil }
        try await Task.sleep(for: .milliseconds(150))
        #expect(launch.dialogs == 0, "no dialog over Meet Chief")
        meetChief = false
        let provider = SetupCardPageProvider(setup: setup, agents: nil, environment: Self.quiet)
        defer { provider.stop() }
        if hidesCard {
            _ = try await provider.call("cmux.setup.hide", params: [:], context: click(1))
        } else {
            _ = try await provider.call("cmux.setup.run", params: ["action": ["kind": .string("importClassic")]], context: click(1))
        }
        #expect(await run.value == .accepted)
        #expect(launch.dialogs == (hidesCard ? 1 : 0) && launch.prompts(setup) == 1)
    }

    /// Nothing to import, or already imported: the migration never asks, and neither the row nor the dialog shows.
    @Test func nothingToImportAsksNothing() async throws {
        let setup = FirstRunSetup(defaults: try defaults())
        #expect(setup.route(isFirstRun: true, replacedKeys: Self.replaced) == .startCard)
        let launch = Launch()
        #expect(await launch.start(setup, asks: false).value == nil)
        #expect(launch.prompts(setup) == 0 && setup.classic == nil && !setup.awaitsClassic)
    }

    /// The prompt is short: a title, at most one line, and Import / Not Now.
    @Test func thePromptIsATitleAtMostOneLineAndTwoButtons() {
        let consent = ClassicImportPreview(counts: nil, bundleID: "com.cmuxterm.app", savedAt: 0, classicRunning: false).dialogSpec()
        #expect(consent.title == ClassicImportPreviewStrings.consentTitle && consent.lines == [ClassicImportPreviewStrings.consentLine])
        #expect(consent.buttons.map(\.title) == [ClassicImportPreviewStrings.notNow, ClassicImportPreviewStrings.importButton])

        let counts = ClassicImportReply.Preview(workspaces: 8, browserTabs: 2, agentChats: 1)
        let plain = ClassicImportPreview(counts: counts, bundleID: "com.cmuxterm.app", savedAt: 1, classicRunning: false).dialogSpec()
        #expect(plain.title == ClassicImportPreviewStrings.countTitle(8) && plain.lines.isEmpty)

        let open = ClassicImportPreview(counts: counts, bundleID: "com.cmuxterm.app.nightly", savedAt: 1, classicRunning: true).dialogSpec()
        #expect(open.lines == [String(format: ClassicImportPreviewStrings.quitFirst, "cmux NIGHTLY")])

        // Every caution at once (classic open, Cloud VMs left, an interrupted run's workspaces replaced): still one
        // line, the one that ends terminals.
        let every = ClassicImportReply.Preview(workspaces: 12, skippedCloudVMs: 2, cleanupWorkspaces: 3, sshWorkspaces: 2)
        let cautions = ClassicImportPreview(counts: every, bundleID: "com.cmuxterm.app", savedAt: 1, classicRunning: true).dialogSpec()
        #expect(cautions.lines == [ClassicImportPreviewStrings.interruptedClose(3)])
    }
}
