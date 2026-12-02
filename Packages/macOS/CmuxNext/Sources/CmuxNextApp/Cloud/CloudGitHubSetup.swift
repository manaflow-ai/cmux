import CmuxNextActions
import CmuxNextPages
import CmuxNextCloud
import Foundation

/// Set Up GitHub on This Machine (`cmux cloud setup-github`): the person's git identity from this
/// Mac, and GitHub for the Cloud machine's git.
///
/// By default through the cmux GitHub App (``CloudGitHubApp``): `cmux github setup` makes the
/// machine's git ask its Cloud agent for a short-lived token scoped to one repo each time, and no
/// GitHub token is stored on the machine. Only when the App or the team's connection is not there
/// (or the machine has no Cloud agent) does the machine sign in itself through GitHub's device flow:
/// it runs its own `gh auth login --web`, GitHub gives it a one-time code, the person approves that
/// code in their own browser, and GitHub hands the machine a token of its own, which stays there.
///
/// No token leaves this Mac either way. The result carries only `ok`, `method`, `fallback_reason`,
/// `user_name`, `user_email`, `gh_status` and, while a sign-in waits, `device_code` and `verification_uri`.
///
/// The command runs through the Worker's exec (`POST /v1/cloud/machines/{id}/exec`, ``run(_:app:machine:on:)``),
/// as the machine's work user (`cmux`), the account terminals and agents run as, so `--global` git config and gh's
/// config land in that user's home. The API takes one shell string, so the two values from this Mac
/// are the only caller data in it: ``validated(_:)`` refuses control characters, and the script
/// single-quotes each value. One shell parses the string once and nothing parses the values again:
/// they reach `git config` as one argv entry each. The check, the script and the reading of its
/// answer are Rust's (cmux-cloud-machine `github_setup`, ops `cloud_model_github_setup_*`).
nonisolated enum CloudGitHubSetup {
    /// `git config --global user.name` and `user.email` as this Mac has them; nil when unset.
    struct GitIdentity: Equatable, Sendable, Codable {
        var name: String?
        var email: String?
    }

    /// Where gh stands on the machine after the run (`gh_status`).
    enum GitHubStatus: String, Equatable, Sendable, Codable {
        /// `cmux github setup` ran: git asks the cmux GitHub App for each repo's token.
        case app
        /// `gh auth status` already passed: nothing was started.
        case loggedIn = "logged_in"
        /// The device flow is waiting for the person to enter `device_code`.
        case pending
        /// The image has no `gh`.
        case missing
        /// The sign-in did not start or printed no code.
        case failed
    }

    /// Whether the git identity reached the machine.
    enum IdentityStatus: String, Equatable, Sendable, Codable {
        case set, skipped, failed
    }

    /// What the machine reported.
    struct Outcome: Equatable, Sendable, Codable {
        var identity: IdentityStatus
        var gitHub: GitHubStatus
        var deviceCode: String?
        /// The run was asked to use the App, and the machine has no Cloud agent or `cmux github`.
        var appNotOnMachine = false

        /// Nothing failed: the identity was set (or this Mac had none to set), and git uses the App,
        /// or gh is signed in or waits for the person's approval.
        var ok: Bool { identity != .failed && (gitHub == .app || gitHub == .loggedIn || gitHub == .pending) }
    }

    /// Why the machine signs in to GitHub itself instead of using the App (`fallback_reason`).
    enum Fallback: String, Equatable, Sendable, Codable {
        /// The team has no usable connection to the App (the token endpoint's `integration.not_found`).
        case notConnected = "not_connected"
        /// This deployment has no App.
        case notConfigured = "not_configured"
        /// The check did not answer.
        case unknown
        /// The machine has no Cloud agent or no `cmux github` (an older image).
        case notOnMachine = "not_on_machine"
    }

    /// The machine's answer read: what it reported, why it signed in itself (nil when git uses
    /// the App) and `action.run`'s `result`, only the agreed keys and never a token.
    struct Reading: Equatable, Sendable {
        var outcome: Outcome
        var fallback: Fallback?
        var fields: [String: ActionResultValue]
    }

    /// Where the person enters the code. A constant, never read from the machine: the app opens
    /// only this page, whatever the machine prints.
    static let verificationURI = "https://github.com/login/device"

    /// The exec's own timeout (the Cloud API's `timeoutMs`; Rust's `github_setup::TIMEOUT_MS`).
    static let timeoutMs = 25_000

    // MARK: Values from this Mac

    /// This Mac's global git identity, as git prints it (unchecked; see ``validated(_:)``).
    static func localIdentity(git: any MarkdownGitRunning = ProcessMarkdownGitRunner(),
                              home: String = NSHomeDirectory()) async -> GitIdentity {
        async let name = git.run(["config", "--global", "--get", "user.name"], in: home)
        async let email = git.run(["config", "--global", "--get", "user.email"], in: home)
        let read: (MarkdownGitOutput?) -> String? = { output in
            guard let output, output.status == 0 else { return nil }
            return output.output
        }
        return GitIdentity(name: read(await name), email: read(await email))
    }

    /// `identity` with each value trimmed (git ends its output with a newline), empty values
    /// dropped, and a refusal for a value with a control character or longer than 256 characters
    /// (op `cloud_model_github_setup_validate`). An FFI that does not answer refuses too.
    static func validated(_ identity: GitIdentity) throws -> GitIdentity {
        struct Reply: Decodable { var identity: GitIdentity? }
        guard let checked = CloudMachineRules().call("cloud_model_github_setup_validate", identity, as: Reply.self)?.identity else {
            throw ActionFailure(message: CloudStrings.gitHubIdentityUnsafe)
        }
        return checked
    }

    // MARK: The machine's command

    /// The one exec script (op `cloud_model_github_setup_command`). It prints `cmux-git: set|skipped|failed`
    /// and then `cmux-gh: app|logged_in|missing|failed|pending <code>`, and nothing that came from gh except
    /// the code. With `app`, the App's helper first; the device flow runs only when the machine cannot use
    /// it. A rerun stops the previous sign-in first. Nil when the FFI does not answer.
    static func command(_ identity: GitIdentity, app: Bool = false) -> String? {
        struct Request: Encodable { var identity: GitIdentity, app: Bool }
        struct Reply: Decodable { var command: String }
        return CloudMachineRules().call("cloud_model_github_setup_command", Request(identity: identity, app: app), as: Reply.self)?.command
    }

    /// Runs the setup on `machine` through `api`, the Worker machines client (`CloudService.machineAPI`),
    /// asked for the App when `app` is ready; a machine still coming up is asked again (``CloudDaemon/execWhileComingUp``).
    static func run(_ identity: GitIdentity, app: CloudGitHubApp, machine: String, on api: CloudDaemon) async throws -> Reading {
        guard let command = command(identity, app: app == .ready) else { throw ActionFailure(message: CloudStrings.gitHubFailed) }
        let ran = try await api.execWhileComingUp(machine, command: command, timeoutMs: timeoutMs)
        return read(exitCode: ran.exitCode, stdout: ran.stdout, app: app, identity: identity)
    }

    // MARK: Reading the answer

    /// The outcome the script printed, its fallback for `app` and its result fields (op
    /// `cloud_model_github_setup_read`). A code is taken only in GitHub's shape (`XXXX-XXXX`); a run
    /// that did not finish is `failed`. An FFI that does not answer reads as a failed run.
    static func read(exitCode: Int, stdout: String, app: CloudGitHubApp, identity: GitIdentity = .init()) -> Reading {
        struct Request: Encodable { var exitCode: Int, stdout: String, app: String, identity: GitIdentity }
        struct Reply: Decodable { var outcome: Outcome, fallback: Fallback?, fields: [String: Field] }
        let request = Request(exitCode: exitCode, stdout: stdout, app: app.rawValue, identity: identity)
        guard let reply = CloudMachineRules().call("cloud_model_github_setup_read", request, as: Reply.self) else {
            return Reading(outcome: Outcome(identity: .failed, gitHub: .failed), fallback: .unknown,
                           fields: ["ok": .bool(false), "gh_status": .string("failed"), "method": .string("device"), "fallback_reason": .string("unknown")])
        }
        return Reading(outcome: reply.outcome, fallback: reply.fallback, fields: reply.fields.mapValues(\.value))
    }

    /// A result field: the rules answer only booleans and strings.
    private struct Field: Decodable {
        var value: ActionResultValue
        init(from decoder: any Decoder) throws {
            let single = try decoder.singleValueContainer()
            value = try (try? single.decode(Bool.self)).map(ActionResultValue.bool) ?? .string(single.decode(String.self))
        }
    }

    /// The toast a person sees after the run: when the machine signed in itself, why first.
    static func summary(_ outcome: Outcome, fallback: Fallback?) -> String {
        var gitHub: String
        switch outcome.gitHub {
        case .app: gitHub = CloudStrings.gitHubAppReady
        case .pending: gitHub = CloudStrings.gitHubEnterCode(outcome.deviceCode ?? "")
        case .loggedIn: gitHub = CloudStrings.gitHubAlreadySignedIn
        case .missing: gitHub = CloudStrings.gitHubMissing
        case .failed: gitHub = CloudStrings.gitHubFailed
        }
        if let fallback { gitHub = CloudStrings.gitHubFallback(fallback) + " " + gitHub }
        return outcome.identity == .failed ? CloudStrings.gitHubIdentityFailed + " " + gitHub : gitHub
    }
}
