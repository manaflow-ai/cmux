import Foundation

/// What Meet Chief's harness step needs to set a harness up on this Mac (outputs/2026-12-09-chief-onboarding-harnesses,
/// A Tiles): each harness's setup as acpmux reports it, its install, and its in-place sign-in. The app's harness
/// settings answer it (`SettingsHarnesses`), over the same acpmux methods as the first-run Agents step; acpmux owns
/// every rule. Nothing here keeps or logs a code, key or token.
@MainActor
public protocol ChiefOnboardingSetup: AnyObject {
    /// Each harness's setup (`_acpmux/account/readiness` `providers`, by family); nil from an acpmux without it.
    func chiefSetups() async -> [String: ChiefHarnessSetup]?
    /// Installs `harness`'s CLI (`acpmux harness install`); nil when it installed, else why not.
    func chiefInstall(_ harness: String) async -> String?
    /// Starts `harness`'s sign-in in `way` (`browser`, `device`); its page opens in the browser.
    func chiefSignIn(_ harness: String, way: String) async -> ChiefSignInStart
    /// Waits for sign-in `loginId` to end, with the `code` pasted from its page when it takes one: true when it
    /// signed in, false when it ended without, nil when it still runs (a wrong code).
    func chiefSignInFinish(_ loginId: String, code: String?) async -> Bool?
    /// Stops sign-in `loginId`.
    func chiefSignInCancel(_ loginId: String) async
    /// Saves `key` as `harness`'s sign-in; nil when saved, else why not.
    func chiefSaveKey(_ harness: String, key: String) async -> String?
}

/// One harness's setup, as `_acpmux/account/readiness` reports it.
public nonisolated struct ChiefHarnessSetup: Sendable, Equatable {
    /// `notInstalled`, `signInRequired` or `ready`.
    public var state: String
    /// The signed-in account's email or login.
    public var label: String?
    /// How it signs in, best first (`browser`, `device`, `token`, `key`).
    public var ways: [String]

    public init(state: String, label: String? = nil, ways: [String] = []) {
        self.state = state
        self.label = label
        self.ways = ways
    }
}

/// A started sign-in, or why it did not start.
public nonisolated enum ChiefSignInStart: Sendable, Equatable {
    /// Running: `code` is a device code to type on the page that opened; `pastesCode`, the page shows a code
    /// to paste back in the card (Claude, Antigravity).
    case started(loginId: String, code: String?, pastesCode: Bool)
    case refused(String)
}
