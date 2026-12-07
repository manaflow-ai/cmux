package import CmuxNextCloud
import CmuxNextCompat
package import CmuxNextDaemon
package import CmuxNextPages
package import CmuxNextSettings
package import Foundation
import Observation

/// Serves the Cloud page's `cmux.cloud.` namespace (webviews/src/pages/cloud) from the Cloud app
/// server: `cmux.cloud.<op>` is the server op `cloud.<op>` on `apps-run` (``CloudAppLinks/ops(local:)``).
///
/// - A page call runs with origin `script`; a call a person approved on the native sheet
///   (``PageCallContext/isConfirmedUser``) runs as `user`, so the server's user-only ops
///   (create, resize, delete, snapshots) run only after that sheet.
/// - `idempotency_key` moves from the params to the op's key. Reads send none (the server refuses
///   a key on a read).
/// - `cmux.cloud.machine.watch` is the page's change stream. The host gets no server event lines
///   yet, so the provider answers the stream from the ops it runs: a machine mutation's answer
///   (`{machine, revision}`) is an `upsert`, a delete is a `removed` at the revision the server
///   names after it. No timer, no polling.
/// - Sign-in and sign-out (confirmed ops) run the app's own account flow (`signIn`, `signOut`).
/// - `cmux.cloud.auth.watch` tells the page when the app's account changes (a sign-in or sign-out
///   from the sidebar, Settings or the CLI, a session restored after launch, a team switch): its
///   first event is the current account, then one per change of ``account``'s value, from an
///   observation (no timer). The page reads `cmux.cloud.auth.status` again on each event, so a
///   Cloud page opened while signed out shows the machines once the account signs in.
@MainActor
package final class CloudPageProvider: PageProvider {
    /// The namespace prefix the page calls.
    static let prefix = "cmux.cloud."
    package static let watchStream = "cmux.cloud.machine.watch"
    static let authStream = "cmux.cloud.auth.watch"

    private let op: CloudAppOp
    private let signIn: @MainActor () async -> Bool
    private let signOut: @MainActor () async -> Void
    private var watchers: [UUID: @MainActor (CmuxNextSettings.JSONValue) -> Void] = [:]
    /// The app's account as the page's auth stream sends it; observed while a page watches it.
    package typealias Account = @MainActor () -> CmuxNextSettings.JSONValue
    private let account: Account?
    private var accountWatchers: [UUID: @MainActor (CmuxNextSettings.JSONValue) -> Void] = [:]
    private var observingAccount = false
    /// The armed tracking of the account: one at a time, cancelled when the provider is released.
    private var accountTracking: CancellableTracking.Held?
    private var lastAccount: CmuxNextSettings.JSONValue?

    /// - Parameters:
    ///   - op: Runs one Cloud app server op (the app passes ``CloudAppLinks/ops(local:)``; tests a fake).
    ///   - signIn: The app's Cloud sign-in; true when the person signed in.
    ///   - signOut: The app's Cloud sign-out.
    ///   Both default to named functions, not async closure literals (cx-bsue).
    ///   - account: The app's account (``accountValue(signedIn:team:)``), read inside an observation;
    ///     nil: the auth stream is not served.
    package init(op: @escaping CloudAppOp, signIn: @escaping @MainActor () async -> Bool = CloudPageProvider.noSignIn,
         signOut: @escaping @MainActor () async -> Void = CloudPageProvider.noSignOut,
         account: Account? = nil) {
        self.op = op
        self.signIn = signIn
        self.signOut = signOut
        self.account = account
    }

    /// The account value the auth stream sends: whether it is signed in, the user, the team and, signed out, the line under
    /// the page's Sign In. The user is in it so a switch between two signed-in accounts with no team is a change too.
    package static func accountValue(signedIn: Bool, user: String?, team: String?, signInBackend: String? = nil) -> CmuxNextSettings.JSONValue {
        let text: (String?) -> CmuxNextSettings.JSONValue = { value in signedIn ? value.map { .string($0) } ?? .null : .null }
        return ["signedIn": .bool(signedIn), "user": text(user), "team": text(team), "signInBackend": signedIn ? .null : signInBackend.map { .string($0) } ?? .null]
    }

    /// The default sign-in: nobody signs in.
    package static func noSignIn() async -> Bool { false }
    /// The default sign-out: nothing to end.
    package static func noSignOut() async {}

    /// Live watch streams (one per Cloud page that loaded its list).
    package var watcherCount: Int { watchers.count }

    package func call(_ name: String, params: CmuxNextSettings.JSONValue, context: PageCallContext) async throws -> CmuxNextSettings.JSONValue {
        guard name.hasPrefix(Self.prefix) else { throw PageError.unknownOp(name) }
        switch name {
        case "cmux.cloud.auth.sign_in":
            guard context.isConfirmedUser else { throw PageError(code: PageNativeOp.userOnlyCode, message: name) }
            return ["signed_in": .bool(await signIn())]
        case "cmux.cloud.auth.sign_out":
            guard context.isConfirmedUser else { throw PageError(code: PageNativeOp.userOnlyCode, message: name) }
            await signOut()
            return ["signed_in": .bool(false)]
        default:
            break
        }
        let server = String(name.dropFirst("cmux.".count))
        var members = params.objectValue ?? [:]
        let key = members.removeValue(forKey: "idempotency_key")?.stringValue
        let answer = try await run(server, args: .object(members), key: key, context: context)
        await announce(server, args: members, answer: answer, context: context)
        return answer
    }

    package func subscribe(_ stream: String, filter: CmuxNextSettings.JSONValue, context: PageCallContext,
                   onEvent: @escaping @MainActor (CmuxNextSettings.JSONValue) -> Void) async throws -> PageSubscription {
        if stream == Self.authStream, account != nil { return watchAccount(onEvent) }
        guard stream == Self.watchStream else { throw PageError.unknownOp(stream) }
        // The read names where the projection stands; a server that cannot answer fails the stream.
        _ = try await run("cloud.machine.watch", args: .object([:]), key: nil, context: context)
        let id = UUID()
        watchers[id] = onEvent
        return PageSubscription { [weak self] in self?.unwatch(id) }
    }

    /// Sends the current account now (the router holds it until the subscribe reply), then each change.
    private func watchAccount(_ onEvent: @escaping @MainActor (CmuxNextSettings.JSONValue) -> Void) -> PageSubscription {
        let id = UUID()
        accountWatchers[id] = onEvent
        if !observingAccount { observeAccount() }
        if let lastAccount { onEvent(lastAccount) }
        return PageSubscription { [weak self] in self?.accountWatchers[id] = nil }
    }

    /// Re-arms one observation of the account while a page watches it; a changed value goes to every
    /// watcher. Ends with the last watcher (at the next change, which finds none).
    private func observeAccount() {
        guard let account, !accountWatchers.isEmpty else {
            observingAccount = false
            accountTracking = nil // its end cancels it
            lastAccount = nil
            return
        }
        observingAccount = true
        let (value, registration) = CancellableTracking.track { account() } onChange: { [weak self] in
            // task-owner: one hop per observed change, re-arms itself; ends with the last auth watcher
            Task { @MainActor in self?.observeAccount() }
        }
        accountTracking = registration.held
        let changed = lastAccount.map { $0 != value } ?? false
        lastAccount = value
        if changed { for watcher in accountWatchers.values { watcher(value) } }
    }

    private func unwatch(_ id: UUID) {
        watchers[id] = nil
    }

    private func run(_ server: String, args: CmuxNextSettings.JSONValue, key: String?,
                     context: PageCallContext) async throws -> CmuxNextSettings.JSONValue {
        let origin: AppsRunRequest.Origin = context.isConfirmedUser ? .user : .script
        do {
            return Self.pageJSON(try await op(server, daemonJSON(args), key, origin))
        } catch let failure as CloudAppOpFailure {
            // No daemon link or no app provider: the page's "disconnected" state, with Retry.
            if Self.linkDownCodes.contains(failure.code) {
                throw PageError(code: "cmux.protocol.transport", message: failure.message, retryable: true)
            }
            let code = failure.code.isEmpty ? "cmux.cloud.failed" : (failure.code.hasPrefix("cmux.") ? failure.code : "cmux." + failure.code)
            throw PageError(code: code, message: failure.message, retryable: failure.retryable, details: failure.details.map(Self.pageJSON))
        }
    }

    /// Codes that mean the link to the Cloud app server is down, not that the server refused.
    static let linkDownCodes: Set<String> = ["cmux.cloud.relay_unavailable", "provider.unavailable", "unavailable"]

    /// The watch events of one op's answer.
    private func announce(_ server: String, args: [String: CmuxNextSettings.JSONValue], answer: CmuxNextSettings.JSONValue,
                          context: PageCallContext) async {
        guard !watchers.isEmpty else { return }
        if server == "cloud.machine.delete", answer["deleted"]?.boolValue == true, let id = args["machine"]?.stringValue {
            guard let revision = try? await run("cloud.machine.watch", args: .object([:]), key: nil, context: context)["revision"]
            else { return }
            emit(["type": .string("removed"), "revision": revision, "id": .string(id)])
        } else if case .object = answer["machine"], let revision = answer["revision"] {
            emit(["type": .string("upsert"), "revision": revision, "machine": answer["machine"] ?? .null])
        }
    }

    private func emit(_ event: CmuxNextSettings.JSONValue) {
        for watcher in watchers.values { watcher(event) }
    }

    /// The daemon's JSON as the page's (the two modules each define the same shape); also
    /// `cmux cloud open-browser`'s route for ``BrowserTabOpen``.
    nonisolated package static func pageJSON(_ value: CmuxNextDaemon.JSONValue) -> CmuxNextSettings.JSONValue {
        switch value {
        case .null: .null
        case .bool(let flag): .bool(flag)
        case .number(let number): .number(number)
        case .string(let text): .string(text)
        case .array(let items): .array(items.map(pageJSON))
        case .object(let members): .object(members.mapValues(pageJSON))
        }
    }
}

/// The page's JSON as the daemon's.
private func daemonJSON(_ value: CmuxNextSettings.JSONValue) -> CmuxNextDaemon.JSONValue {
    switch value {
    case .null: .null
    case .bool(let flag): .bool(flag)
    case .number(let number): .number(number)
    case .string(let text): .string(text)
    case .array(let items): .array(items.map(daemonJSON))
    case .object(let members): .object(members.mapValues(daemonJSON))
    }
}

@MainActor // the strings and codes it reads are the module's main-actor ones; every start that throws them runs there
extension CloudMoveFailure {
    /// The refusal of a send whose account changed since it began (`asked`), or whose machine list is not the
    /// server's answer for the account signed in now (`listCurrent`); nil when it may go on. The rule is
    /// cmux-cloud-start-core `start`'s. A list not read yet may pass later (recover ListUnread: rerun).
    package static func accountCheck(_ asked: [String?], now: [String?], listCurrent: Bool) -> CloudMoveFailure? {
        guard let check = CloudStartCore().checkAccount(asked, now: now, listCurrent: listCurrent) else { return nil }
        return CloudMoveFailure(message: check == .accountChanged ? CloudMoveStrings.startChatAccountChanged : CloudMoveStrings.startChatListUnread, sendAgain: check != .accountChanged)
    }

    /// The start-path code of an app whose Cloud link is down (cmux-cloud-start-core `Class::AppNotConnected`).
    package static let appNotConnectedCode = "cloud.app_not_connected"

    /// The refusal of a start whose machine list stayed unread because the daemon answered the list link-down
    /// (no `credential` provider: "needs the cmux Mac app connected"), or nil for any other unread list, which
    /// keeps the rerun a list still loading gets. Its code is ``appNotConnectedCode``, which the one recovery
    /// table (cmux-cloud-start-core `recover`) shows at once: a rerun meets the same refusal until the app's link
    /// registers again. The card keeps Retry for after that, and names the daemon's words.
    package static func linkDown(_ last: CloudAppOpFailure?) -> CloudMoveFailure? {
        guard let last, CloudPageProvider.linkDownCodes.contains(last.code) else { return nil }
        return CloudMoveFailure(message: CloudMoveStrings.startChatCloudNotConnected(last.description), code: appNotConnectedCode, sendAgain: true)
    }
}
