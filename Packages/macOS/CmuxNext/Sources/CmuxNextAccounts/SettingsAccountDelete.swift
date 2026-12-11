import CMUXAuthCore
public import CmuxNextCloud
public import CmuxNextCodeRouter
public import CmuxNextPages
public import CmuxNextSettings
public import Foundation

/// Settings > Accounts > Delete Account: deletes the signed-in cmux account through cmux.com's existing
/// `DELETE /api/account` (web/app/api/account/route.ts), then signs this Mac out.
///
/// It can never run on one click. The page asks for it only after the person opens the panel and types
/// ``phrase``; then this Mac's own dialog (``ConfirmingPageProvider``, drawn natively so page script cannot
/// answer it, destructive, Return presses nothing) names the account and what goes with it. Only a call the
/// person approved on that dialog (`context.isConfirmedUser`) that carries the typed phrase reaches the route.
/// A call without either is refused before any request.
///
/// Coordinator relay of the first-time-user walk-through (hq#45681), 2026-12-01: "there is no account delete".
@MainActor
public final class SettingsAccountDelete: PageProvider {
    public static let op = "cmux.settings.account.delete"
    /// What the person types on the page; the page's field and this check agree on it.
    public static let phrase = "DELETE"

    private let delete: @MainActor () async throws -> Void
    private let signOut: @MainActor () async -> Void

    /// `delete`: the route call (throws on any non-2xx answer). `signOut`: the app's own sign-out, after it.
    public init(delete: @escaping @MainActor () async throws -> Void, signOut: @escaping @MainActor () async -> Void) {
        self.delete = delete
        self.signOut = signOut
    }

    public func call(_ op: String, params: JSONValue, context: PageCallContext) async throws -> JSONValue {
        guard op == Self.op else { throw PageError.unknownOp(op) }
        guard params["confirmation"]?.stringValue == Self.phrase else {
            throw PageError(code: "cmux.account.delete.unconfirmed", message: "type \(Self.phrase) to confirm")
        }
        guard context.isConfirmedUser else {
            throw PageError(code: "cmux.account.delete.unconfirmed", message: "deleting the account needs the person's approval on the dialog")
        }
        do {
            try await delete()
        } catch let error as CodeRouterError {
            throw PageError(code: error == .notSignedIn ? "not_signed_in" : "cmux.account.delete.failed", message: error.description)
        } catch {
            throw PageError(code: "cmux.account.delete.failed", message: String(describing: error))
        }
        await signOut()
        return ["deleted": true]
    }

    /// The dialog this Mac shows before the call reaches ``call(_:params:context:)``: only for the delete op
    /// with the typed phrase (any other call goes straight on, and is refused there).
    public static func dialog(op: String, params: JSONValue, account: String?) -> PageConfirmation? {
        guard op == Self.op, params["confirmation"]?.stringValue == Self.phrase else { return nil }
        return PageConfirmation(kind: .delete, name: account ?? AccountDeleteStrings.thisAccount, detail: AccountDeleteStrings.whatGoes)
    }

    /// The Settings page's part: this Mac's dialog first, then the route as the signed-in person (`auth`, on
    /// `configuration`'s cmux.com origin), then `signOut`.
    @MainActor public static func confirming(configuration: CloudConfiguration, auth: CloudAuth, labeler: @escaping CodeRouterClient.Labeler,
                                             signOut: @escaping @MainActor () async -> Void) -> ConfirmingPageProvider {
        let inner = SettingsAccountDelete(delete: { [weak auth] in
            guard let auth else { throw CodeRouterError.notSignedIn }
            // The route deletes machines, vault and billing before the sign-in; it may take minutes (its own
            // bound is 600 s), so this call waits as long rather than the client's usual 15 s.
            let client = CodeRouterClient(baseURL: configuration.authWebOrigin, account: auth, labeler: labeler, timeout: .seconds(600))
            _ = try await client.request("DELETE", "/api/account")
        }, signOut: signOut)
        return ConfirmingPageProvider(inner: inner, presenter: DialogPageConfirmationPresenter()) { [weak auth] op, params in
            Self.dialog(op: op, params: params, account: auth?.user?.primaryEmail)
        }
    }
}

/// The dialog's words (this module's Localizable.xcstrings).
enum AccountDeleteStrings {
    static var thisAccount: String { AccountsStrings.text("accountDelete.dialog.thisAccount", "your cmux account") }

    static var whatGoes: String {
        AccountsStrings.text("accountDelete.dialog.detail",
               "This permanently deletes your cmux account, your Cloud machines and their disks, your vault sessions and backups, your paired devices, and teams where you're the only member. Active subscriptions are canceled. Shared teams stay. This can't be undone.")
    }
}
// warm-slot edit probe 2026-12-11
// warm-slot edit probe 2026-12-11
