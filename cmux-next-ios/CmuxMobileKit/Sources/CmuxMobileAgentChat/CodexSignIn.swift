import Foundation
import Observation

// A Cloud Codex chat that is not signed in on its own machine: the failed turn's card offers
// Codex's device code sign-in in the chat, as the Mac's does (webviews `CloudSignIn.tsx`, the
// same copy). Leo, 2026-12-02: "ik we have to do the device code". One tap starts it on the chat's
// machine; the card shows the code, the page (it opens in the browser) and Copy code, waits for
// the approval on OpenAI's own page, then says Signed in, or why it stopped.
//
// What may run is decided in Rust, never here: the phone ACP adapter maps only Codex's device
// step (cmux-cloud-phone-acp `sign_in_command`), the machine's cmux-tui holds it to the owner's
// signed role on a machine of the person's own (`agent_session_attach.rs` `phone_device_step`),
// and acpmux checks the same shape again (`server/agent_login.rs`). This file renders what those
// answer. No credential passes through the phone: it sees the one-time code and the page only.

/// The sign-in a failed turn offers (acpmux's `signIn` on a signed-out turn). Codex only.
public struct AgentSignInOffer: Hashable, Sendable, Codable {
    public var agent: String

    public init(agent: String) {
        self.agent = agent
    }

    /// The one offer a phone takes: Codex's device code (acpmux `codex_device_sign_in::action`).
    public static let codexDeviceCode = AgentSignInOffer(agent: "codex")
}

/// One step of the device code sign-in, on the chat's machine.
public enum AgentSignInStep: Hashable, Sendable {
    case start
    case finish(loginID: String)
    case cancel(loginID: String)
}

/// The code and page the machine's `codex login --device-auth` gave.
public struct AgentSignInCode: Hashable, Sendable {
    public var loginID: String
    public var userCode: String
    public var url: URL

    public init(loginID: String, userCode: String, url: URL) {
        self.loginID = loginID
        self.userCode = userCode
        self.url = url
    }
}

/// Why a sign-in stopped: acpmux's `reason` (`agent_login/reason.rs`), as the Mac words it.
public enum AgentSignInFailure: String, Hashable, Sendable, CaseIterable {
    case expired
    case denied
    case deviceAuthOff = "device_auth_off"
    case sharedMachine = "shared_machine"
    case remoteRefused = "remote_refused"
    case unknownSession = "unknown_session"
    case busy
    case cliMissing = "cli_missing"
    case unsupported
    case failed

    public init(reason: String?) {
        self = reason.flatMap(AgentSignInFailure.init(rawValue:)) ?? .failed
    }

    public var message: String {
        switch self {
        case .expired: String(localized: "The sign-in expired. Start again.")
        case .denied: String(localized: "The sign-in was declined on its page. Try again.")
        case .deviceAuthOff:
            String(localized: "Device code sign-in is off. Turn it on in ChatGPT Settings > Security, or ask your workspace owner.")
        case .sharedMachine:
            String(localized: "This is a shared team machine; sign-in is only available on your own machine.")
        case .remoteRefused: String(localized: "Sign-in on this machine works only from your own devices.")
        case .unknownSession: String(localized: "This chat isn't on that machine anymore. Open the chat again.")
        case .busy: String(localized: "Another sign-in is running. Try again shortly.")
        case .cliMissing: String(localized: "The agent isn't installed on this machine.")
        case .unsupported, .failed: String(localized: "Sign-in didn't finish. Try again.")
        }
    }

    /// A refusal that trying again cannot change (the Mac shows no Retry for these).
    public var isFinal: Bool { self == .sharedMachine || self == .remoteRefused || self == .unsupported }
}

/// The machine's answer to one step.
public enum AgentSignInReply: Hashable, Sendable {
    /// `start`: the device code and its page.
    case code(AgentSignInCode)
    /// `finish`: approved (`signedIn: true`).
    case signedIn
    /// `finish` without the approval, or `cancel`.
    case notSignedIn
    /// The machine refused the step (`{refused: {reason}}`).
    case refused(AgentSignInFailure)

    /// The reply from a step's answer: Rust decided, this only reads its fields.
    public static func parse(_ step: AgentSignInStep, _ answer: JSONValue) -> AgentSignInReply {
        if let refused = answer["refused"] {
            return .refused(AgentSignInFailure(reason: refused["reason"]?.stringValue))
        }
        switch step {
        case .start:
            guard let loginID = answer["loginId"]?.stringValue, !loginID.isEmpty,
                  let userCode = answer["userCode"]?.stringValue, !userCode.isEmpty,
                  let page = answer["url"]?.stringValue, let url = URL(string: page),
                  url.scheme == "https"
            else { return .refused(.failed) }
            return .code(AgentSignInCode(loginID: loginID, userCode: userCode, url: url))
        case .finish:
            return answer["signedIn"] == .bool(true) ? .signedIn : .notSignedIn
        case .cancel:
            return .notSignedIn
        }
    }
}

/// What the card draws.
public enum CodexSignInCardState: Hashable, Sendable {
    /// Sign in to Codex.
    case offer
    /// Getting a code from the machine.
    case starting
    /// The code and the page, waiting for the approval. `copied`: Copy code was just tapped.
    case code(AgentSignInCode, copied: Bool)
    /// Approved: Send again resends the failed prompt.
    case signedIn
    case failed(AgentSignInFailure)
}

/// The card's state over one chat's sign-in steps. The steps go to the chat's machine through
/// `run` (the chat's `AgentSessionSource.signIn`); a stale answer (after Cancel or a new start)
/// is dropped.
@MainActor
@Observable
public final class CodexSignInModel {
    public private(set) var state: CodexSignInCardState
    @ObservationIgnored private let run: @MainActor (AgentSignInStep) async throws -> AgentSignInReply
    @ObservationIgnored private let copy: @MainActor (String) -> Void
    @ObservationIgnored private let open: @MainActor (URL) -> Void
    @ObservationIgnored private var generation = 0
    @ObservationIgnored private var loginID: String?

    public init(
        state: CodexSignInCardState = .offer,
        run: @escaping @MainActor (AgentSignInStep) async throws -> AgentSignInReply,
        copy: @escaping @MainActor (String) -> Void,
        open: @escaping @MainActor (URL) -> Void
    ) {
        self.state = state
        self.run = run
        self.copy = copy
        self.open = open
    }

    /// Sign in to Codex (or Retry): a code from the machine, already copied, its page opened, then
    /// the wait for the approval.
    public func start() async {
        generation += 1
        let mine = generation
        state = .starting
        let reply: AgentSignInReply
        do { reply = try await run(.start) } catch { return fail(.failed, mine) }
        guard mine == generation else { return }
        switch reply {
        case .code(let code):
            loginID = code.loginID
            copy(code.userCode)
            state = .code(code, copied: true)
            open(code.url)
            await wait(code, mine)
        case .refused(let failure):
            fail(failure, mine)
        case .signedIn, .notSignedIn:
            fail(.failed, mine)
        }
    }

    private func wait(_ code: AgentSignInCode, _ mine: Int) async {
        let reply: AgentSignInReply
        do { reply = try await run(.finish(loginID: code.loginID)) } catch { return fail(.failed, mine) }
        guard mine == generation else { return }
        loginID = nil
        switch reply {
        case .signedIn: state = .signedIn
        case .refused(let failure): fail(failure, mine)
        case .notSignedIn, .code: fail(.failed, mine)
        }
    }

    private func fail(_ failure: AgentSignInFailure, _ mine: Int) {
        guard mine == generation else { return }
        state = .failed(failure)
    }

    public func copyCode() {
        guard case .code(let code, _) = state else { return }
        copy(code.userCode)
        state = .code(code, copied: true)
    }

    public func openPage() {
        guard case .code(let code, _) = state else { return }
        open(code.url)
    }

    /// Cancel: stops the sign-in on the machine and goes back to the offer.
    public func cancel() async {
        generation += 1
        state = .offer
        guard let loginID else { return }
        self.loginID = nil
        _ = try? await run(.cancel(loginID: loginID))
    }
}
