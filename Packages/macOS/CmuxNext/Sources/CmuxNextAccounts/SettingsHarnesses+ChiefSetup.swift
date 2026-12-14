public import CmuxNextHomeEngine
import AppKit
import CmuxNextAgentPane
import CmuxNextCompat
import CmuxNextSettings
import Foundation

/// Meet Chief's harness setup (ChiefOnboardingSetup) over the same acpmux methods as Settings > Accounts and
/// the first-run Agents step: `_acpmux/account/readiness` for each harness's state, `acpmux harness install`,
/// `_acpmux/account/sign_in*` for a sign-in (its page in the default browser), and `agent_login/api_key` for
/// OpenCode's key. acpmux owns every rule; this maps the answers. No code or key is kept or logged.
extension SettingsHarnesses: ChiefOnboardingSetup {
    /// The card's four harnesses (`families`; without it acpmux answers the first-run step's three).
    nonisolated static let chiefFamilies = ["claude", "codex", "antigravity", "opencode"]

    public func chiefSetups() async -> [String: ChiefHarnessSetup]? {
        guard let environment = environment(),
              let data = try? await callAccounts(environment, .accountReadiness, ["families": Self.chiefFamilies]),
              let value = try? JSONValue.parse(data) else { return nil }
        return Self.chiefSetups(value)
    }

    /// `{providers: [{family, state, label?, ways?}]}` by family. A reply without `ways` (an acpmux before
    /// them) gets the ways that acpmux had: Claude's pasted code in the browser, Codex's browser and device code.
    nonisolated static func chiefSetups(_ readiness: JSONValue) -> [String: ChiefHarnessSetup] {
        let fallback = ["claude": ["browser"], "codex": ["browser", "device"]]
        return (readiness["providers"]?.arrayValue ?? []).reduce(into: [:]) { out, provider in
            guard let family = provider["family"]?.stringValue, let state = provider["state"]?.stringValue else { return }
            let ways = provider["ways"]?.arrayValue?.compactMap(\.stringValue) ?? fallback[family] ?? []
            out[family] = ChiefHarnessSetup(state: state, label: provider["label"]?.stringValue, ways: ways)
        }
    }

    public func chiefInstall(_ harness: String) async -> String? {
        guard Self.chiefFamilies.contains(harness) else { return "cmux installs only the harnesses Meet Chief offers" }
        guard let environment = environment() else { return "cmux could not reach its agents service" }
        return await Self.install(harness, environment)
    }

    /// Starts the sign-in and opens its page in the person's default browser, always (Lucas 2026-12-09), not in a
    /// cmux tab as Settings > Accounts does: the card sits on the Chief chat, and the person comes back to it.
    /// Codex's own browser sign-in opens the default browser itself (`opensItself`).
    public func chiefSignIn(_ harness: String, way: String) async -> ChiefSignInStart {
        guard let environment = environment() else { return .refused("acpmux.unreachable") }
        var params: [String: any Sendable] = ["family": harness]
        // Sign in with ChatGPT (acpmux `agent_login::Flow::Browser`): an organization can turn device codes off.
        if way == "browser", harness == "codex" { params["flow"] = "browser" }
        let started: JSONValue
        do {
            started = try JSONValue.parse(try await callAccounts(environment, .accountSignIn, params))
        } catch let error as AcpmuxRPCError {
            return .refused(error.name ?? "other")
        } catch {
            return .refused("other")
        }
        guard let login = started["loginId"]?.stringValue else { return .refused("other") }
        if started["opensItself"] != .bool(true), let page = Self.signInPage(started) { NSWorkspace.shared.openInBackground(page) }
        // A pasted code only when acpmux has no callback of its own to catch the sign-in (`autoUrl`).
        let paste = started["needsCode"] == .bool(true) && started["autoUrl"] == nil
        return .started(loginId: login, code: started["userCode"]?.stringValue, pastesCode: paste)
    }

    public func chiefSignInFinish(_ loginId: String, code: String?) async -> Bool? {
        guard let environment = environment() else { return false }
        var params: [String: any Sendable] = ["loginId": loginId]
        if let code { params["code"] = code }
        do {
            let finished = try JSONValue.parse(try await callAccounts(environment, .accountSignInFinish, params))
            await refreshSignIns()
            return finished["signedIn"] == .bool(true)
        } catch let error as AcpmuxRPCError {
            // A finish already running leaves the sign-in open. A wrong code ends it: the CLI exits and acpmux drops
            // the login, so the person starts again.
            return error.name == "busy" ? nil : false
        } catch {
            return false
        }
    }

    public func chiefSignInCancel(_ loginId: String) async {
        guard let environment = environment() else { return }
        _ = try? await callAccounts(environment, .accountSignInCancel, ["loginId": loginId])
    }

    public func chiefSaveKey(_ harness: String, key: String) async -> String? {
        guard let environment = environment() else { return "cmux could not reach its agents service" }
        do {
            _ = try await callAccounts(environment, .agentLoginAPIKey, ["agent": harness, "key": key])
            await refreshSignIns()
            return nil
        } catch let error as AcpmuxRPCError {
            return error.message.isEmpty ? "the key was not saved" : error.message
        } catch {
            return "the key was not saved"
        }
    }
}
