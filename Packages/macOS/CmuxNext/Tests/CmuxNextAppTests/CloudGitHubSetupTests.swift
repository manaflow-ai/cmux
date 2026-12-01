import CmuxNextActions
import CmuxNextAccount
@testable import CmuxNextApp
import CmuxNextPages
import Foundation
import Testing

/// Set Up GitHub on This Machine (`cmux cloud setup-github --target machine:<id>`): the git
/// identity from this Mac reaches the machine as data, never as shell code; a non-person run must
/// name its machine; and the result carries only the agreed keys, never a token. The script and
/// its reading are Rust's (cmux-cloud-machine `github_setup`, whose tests run the script in a real
/// shell); these check the app's bridge to them.
@MainActor @Suite(.serialized)
struct CloudGitHubSetupTests {
    // MARK: Quoting

    @Test func theFullCommandHoldsTheValuesOnlyQuoted() throws {
        let command = try #require(CloudGitHubSetup.command(.init(name: "O'Brien; rm -rf ~", email: "o@example.com")))
        #expect(command.contains(#"git config --global user.name 'O'\''Brien; rm -rf ~'"#))
        #expect(command.contains("git config --global user.email 'o@example.com'"))
        #expect(!command.contains("O'Brien;"), "the name appears unquoted")
    }

    @Test func noIdentitySkipsGitConfig() throws {
        let command = try #require(CloudGitHubSetup.command(.init(name: nil, email: nil)))
        #expect(command.contains("echo 'cmux-git: skipped'"))
        #expect(!command.contains("git config"))
    }

    @Test func theAppRunsBeforeTheDeviceFlowOnlyWhenAsked() throws {
        let app = try #require(CloudGitHubSetup.command(.init(), app: true))
        let device = try #require(CloudGitHubSetup.command(.init(), app: false))
        #expect(app.contains("cmux github setup"))
        #expect(!device.contains("cmux github setup"))
        let helper = try #require(app.range(of: "cmux github setup")), flow = try #require(app.range(of: "nohup sh -c"))
        #expect(helper.lowerBound < flow.lowerBound)
    }

    // MARK: Validation

    /// A value as a test argument, printed escaped. Swift Testing prints a String argument as is
    /// on its console lines: the NUL ended that line early and lost its newline, so the next
    /// test's line joined it and the test-run wrapper lost that test's finish (it read as never
    /// finished, and the run as cut short, on feat-cmux-next 2026-10-28).
    struct Unsafe: CustomTestStringConvertible, Sendable {
        let value: String
        var testDescription: String { value.debugDescription }
    }

    @Test(arguments: ["Ann\nrm -rf ~", "Ann\0", "Ann\u{1B}[31m", "Ann\rLee", "Ann\u{7F}", String(repeating: "a", count: 257)].map(Unsafe.init))
    func aValueWithAControlCharacterOrTooLongIsRefused(value: Unsafe) {
        #expect(throws: ActionFailure(message: CloudStrings.gitHubIdentityUnsafe)) {
            try CloudGitHubSetup.validated(.init(name: value.value, email: "a@b.c"))
        }
    }

    @Test func aControlCharacterArgumentPrintsEscaped() {
        for value in ["Ann\nrm -rf ~", "Ann\0", "Ann\u{1B}[31m", "Ann\rLee", "Ann\u{7F}"] {
            let printed = String(describingForTest: Unsafe(value: value))
            #expect(!printed.unicodeScalars.contains { $0.properties.generalCategory == .control }, "\(printed.debugDescription)")
        }
    }

    @Test func gitsTrailingNewlineIsTrimmedAndEmptyIsUnset() throws {
        let identity = try CloudGitHubSetup.validated(.init(name: "Ann Lee\n", email: "\n"))
        #expect(identity == .init(name: "Ann Lee", email: nil))
    }

    @Test func theLocalIdentityIsReadFromGlobalGitConfig() async {
        let identity = await CloudGitHubSetup.localIdentity(git: FakeGit(values: ["user.name": "Ann Lee\n"]), home: "/Users/ann")
        #expect(identity == .init(name: "Ann Lee\n", email: nil))
    }

    // MARK: Results

    @Test func aPendingSignInAnswersWithTheCodeAndGitHubsPage() {
        let identity = CloudGitHubSetup.GitIdentity(name: "Ann Lee", email: "ann@example.com")
        let read = CloudGitHubSetup.read(exitCode: 0, stdout: "cmux-git: set\ncmux-gh: pending AB12-CD34\n", app: .notConnected, identity: identity)
        #expect(read.outcome == .init(identity: .set, gitHub: .pending, deviceCode: "AB12-CD34"))
        #expect(read.fields == [
            "ok": .bool(true), "method": .string("device"), "fallback_reason": .string("not_connected"), "user_name": .string("Ann Lee"), "user_email": .string("ann@example.com"),
            "gh_status": .string("pending"), "device_code": .string("AB12-CD34"),
            "verification_uri": .string("https://github.com/login/device"),
        ])
    }

    @Test func theResultCarriesOnlyTheAgreedKeys() {
        let allowed: Set<String> = ["ok", "method", "fallback_reason", "user_name", "user_email", "gh_status", "device_code", "verification_uri"]
        let identity = CloudGitHubSetup.GitIdentity(name: "Ann", email: "a@b.c")
        for stdout in ["cmux-git: set\ncmux-gh: logged_in", "cmux-git: skipped\ncmux-gh: missing", "cmux-git: failed\ncmux-gh: failed",
                       "cmux-git: set\ncmux-gh: pending AB12-CD34", "gho_secret_token\ncmux-gh: pending gho_secret_token",
                       "cmux-git: set\ncmux-gh: app", "cmux-git: set\ncmux-app: unavailable\ncmux-gh: logged_in"] {
            let fields = CloudGitHubSetup.read(exitCode: 0, stdout: stdout, app: .unknown, identity: identity).fields
            #expect(Set(fields.keys).isSubset(of: allowed))
            #expect(!fields.values.contains(.string("gho_secret_token")))
        }
    }

    @Test func aFailedExecIsAFailure() {
        let read = CloudGitHubSetup.read(exitCode: 124, stdout: "cmux-git: set\ncmux-gh: pending AB12-CD34\n", app: .ready)
        #expect(read.outcome == .init(identity: .set, gitHub: .failed, deviceCode: nil))
        #expect(!read.outcome.ok)
        #expect(read.fallback == .unknown)
    }

    @Test func theAppOutcomeIsOkAndNamesItsMethod() {
        let read = CloudGitHubSetup.read(exitCode: 0, stdout: "cmux-git: set\ncmux-gh: app\n", app: .ready, identity: .init(name: "Ann", email: nil))
        #expect(read.outcome == .init(identity: .set, gitHub: .app))
        #expect(read.outcome.ok)
        #expect(read.fallback == nil)
        #expect(read.fields == ["ok": .bool(true), "method": .string("app"), "gh_status": .string("app"), "user_name": .string("Ann")])
        #expect(CloudGitHubSetup.summary(read.outcome, fallback: nil) == CloudStrings.gitHubAppReady)
    }

    /// Why the machine signed in itself: the App's check, else a ready App the machine could not use.
    @Test func theFallbackSaysWhyInPlainWords() {
        let stdout = "cmux-git: set\ncmux-app: unavailable\ncmux-gh: pending AB12-CD34\n"
        let unavailable = CloudGitHubSetup.read(exitCode: 0, stdout: stdout, app: .ready)
        #expect(unavailable.outcome.appNotOnMachine)
        #expect(unavailable.fallback == .notOnMachine)
        #expect(unavailable.fields["fallback_reason"] == .string("not_on_machine"))
        #expect(CloudGitHubSetup.read(exitCode: 0, stdout: stdout, app: .needsReauth).fallback == .notConnected)
        #expect(CloudGitHubSetup.read(exitCode: 0, stdout: stdout, app: .notConfigured).fallback == .notConfigured)
        let summary = CloudGitHubSetup.summary(unavailable.outcome, fallback: .notConnected)
        #expect(summary.hasPrefix(CloudStrings.gitHubFallback(.notConnected)))
        #expect(summary.hasSuffix(CloudStrings.gitHubEnterCode("AB12-CD34")))
    }

    @Test func theConfirmSaysWhichWayBeforeAnythingRuns() {
        let ann = CloudGitHubSetup.GitIdentity(name: "Ann", email: "a@b.c"), none = CloudGitHubSetup.GitIdentity()
        #expect(CloudGitHubHandlers.confirmBody(ann, app: .ready) == CloudStrings.gitHubAppConfirmBody(name: "Ann", email: "a@b.c"))
        #expect(CloudGitHubHandlers.confirmBody(none, app: .ready) == CloudStrings.gitHubAppConfirmNoIdentity)
        #expect(CloudGitHubHandlers.confirmBody(ann, app: .notConnected)
            == CloudStrings.gitHubFallback(.notConnected) + " " + CloudStrings.gitHubConfirmBody(name: "Ann", email: "a@b.c"))
        #expect(CloudGitHubHandlers.confirmBody(none, app: .unknown)
            == CloudStrings.gitHubFallback(.unknown) + " " + CloudStrings.gitHubConfirmNoIdentity)
    }

    // MARK: Target

    /// A CLI, MCP, script, page or remote run with no `--target machine:<id>` is refused, even with
    /// one Cloud machine (#23155): the action never picks the machine the person's window shows.
    @Test(arguments: [ActionOrigin.cli, .mcp, .script, .remote, .page])
    func aRunThatIsNotThePersonsNeedsAMachineTarget(origin: ActionOrigin) {
        let f = CloudCLITargetTests.fixture()
        let registry = ActionRegistry(catalog: f.services.registry.descriptors)
        CloudGitHubHandlers.bind(into: registry, context: f.context, reason: { nil })
        #expect(f.services.machines.cloud.count == 1)
        let refusal = registry.capturingRefusal {
            _ = registry.perform("cloudSetupGitHub", invocation: ActionInvocation(origin: origin))
        }
        #expect(refusal == CloudStrings.noMachine)
    }

    @Test func theActionIsACLIVerbOnAMachineThatAnswersWithItsResult() throws {
        let descriptor = try #require(ActionRegistry(catalog: CloudCLITargetTests.fixture().services.registry.descriptors)
            .descriptor(for: "cloudSetupGitHub"))
        #expect(descriptor.cliName == "cloud setup-github")
        #expect(descriptor.targets == [.machine])
        #expect(descriptor.waitsForResult)
    }

    // MARK: Helpers

    nonisolated struct FakeGit: MarkdownGitRunning {
        var values: [String: String]
        func run(_ arguments: [String], in folder: String) async -> MarkdownGitOutput? {
            guard arguments.prefix(3) == ["config", "--global", "--get"], let key = arguments.last, let value = values[key] else {
                return MarkdownGitOutput(status: 1, output: "")
            }
            return MarkdownGitOutput(status: 0, output: value)
        }
    }

    @Test func theAppCheckAnswersByItsDeadlineEvenWhenItsWorkIgnoresCancel() async {
        let started = ContinuousClock().now
        // A mint that does not stop on cancel (an unstructured task's value) still loses the race.
        let answer = await CloudService.firstAnswer(within: .milliseconds(200), otherwise: CloudGitHubApp.unknown) {
            await Task.detached { try? await Task.sleep(for: .seconds(5)); return CloudGitHubApp.ready }.value
        }
        #expect(answer == .unknown)
        #expect(ContinuousClock().now - started < .seconds(2), "the check waited for the work it gave up on")
        let fast = await CloudService.firstAnswer(within: .seconds(5), otherwise: CloudGitHubApp.unknown) { .ready }
        #expect(fast == .ready)
    }
}
