public import Foundation
import CmuxNextCompat

/// The cmux account signed in to this app.
public nonisolated struct JoinConsentAccount: Equatable, Sendable {
    /// The platform user id (`user_…`), the id a join names its person by (``JoinStatus/userId``).
    public var id: String
    public var email: String?

    public init(id: String, email: String?) {
        self.id = id
        self.email = email
    }
}

/// Settings > Devices' "Allow my signed-in browsers" (`signedInBrowsers`), on a model of its own
/// (`surfaces: [.signedInBrowsers]`): it shows whatever the Labs switch, since acpmux honors the grant
/// whatever the Labs switch, and a grant must never be live with nowhere to see it or turn it off.
extension JoinConsentModel {
    /// Whose browsers the consent lets in, as this Mac is joined now.
    enum BrowserAccount: Equatable {
        /// The account signed in here (its email, else its id).
        case own(String)
        /// Another account than the one signed in here (its platform id).
        case other(String)
        case unknown, signedOut, notJoined
    }

    func browserAccount(_ status: JoinStatus?) -> BrowserAccount {
        guard let status else { return .unknown }
        guard status.credentialPresent, !status.revoked else { return .notJoined }
        guard let signedIn = services.signedIn() else { return .signedOut }
        guard let joined = status.userId, !joined.isEmpty else { return .unknown }
        guard joined == signedIn.id else { return .other(joined) }
        return .own(signedIn.email.flatMap { $0.isEmpty ? nil : $0 } ?? joined)
    }

    /// SECURITY: browsers are granted only for the account of the person signed in here: acpmux binds the grant
    /// to the account this Mac is joined with, which the page must have named. Nil when it may be granted.
    func accountRefusal(_ surface: JoinConsentSurface, _ status: JoinStatus) -> String? {
        guard surface == .signedInBrowsers else { return nil }
        let account = browserAccount(status)
        if case .own = account { return nil }
        return Self.text(account)
    }

    private static func text(_ account: BrowserAccount) -> String {
        switch account {
        case .own(let name): JoinConsentStrings.browsersAccount(name)
        case .other(let id): JoinConsentStrings.browsersOtherAccount(id)
        case .unknown: JoinConsentStrings.browsersUnknownAccount
        case .signedOut: JoinConsentStrings.browsersSignedOut
        case .notJoined: JoinConsentStrings.browsersNotJoined
        }
    }

    /// The browsers' group (`devices_browsers` in the host lists); nil before the first read. The switch is
    /// acpmux's record, never a copy: an unread record disables it. A grant read as on can always be turned
    /// off; an off can be turned on only for the signed-in person's own account.
    public func browsersPageData() -> Data? {
        // Every read sets one of these (a record comes with its support).
        guard enabled, status != nil || consentSupported != nil || unread != nil else { return nil }
        let account = browserAccount(status)
        let on = consent?.signedInBrowsers == true
        var why: JoinConsentUnread?
        if let unread {
            why = unread
        } else if consentSupported == false || consent.map({ $0.signedInBrowsers == nil }) == true {
            why = .unsupported
        } else if consent == nil {
            why = .readFailed(nil)
        }
        var own = false
        if case .own = account { own = true }
        // Without a join there is nothing to allow, and nothing granted holds: that is the whole news.
        let error = account == .notJoined ? nil : lastError ?? why?.pageText(for: .signedInBrowsers)
        // Off needs no known state, only a line proven as the person's to an acpmux that has the consent.
        let canTurnOff = switch why {
        case .notRunning, .refused, .noAnswer, .readFailed: account != .notJoined
        case .olderDaemon, .unsupported, .notProven, nil: false
        }
        return try? JSONCoders.encodeSnakeCase(JoinConsentPage(
            title: JoinConsentStrings.browsersSection, joined: Self.text(account), help: JoinConsentStrings.browsersHelp,
            error: error, busy: writing, known: why == nil && (on || own),
            revokeAll: canTurnOff ? JoinConsentStrings.browsersTurnOff : nil,
            switches: [JoinConsentPage.Switch(.signedInBrowsers, on: on)]))
    }

    /// Settings opened: the first time, it reads and from then on follows acpmux's consent folder (a grant or
    /// revoke from a command line, another cmux or a join shows at once), one read per burst; each later time it
    /// reads. Before the first, nothing shows the state, so nothing reads it. Ends with the model (``following``).
    public func settingsOpened(folder: URL? = MachineConsentChanges.folder) async {
        guard following == nil, let folder else { return await refresh() }
        // task-owner: the model's `following`, cancelled with it; one read per folder burst
        following = Task { [weak self] in
            for await _ in await MachineConsentChanges(folder: folder).events() {
                guard let self, !Task.isCancelled else { return }
                await refresh()
            }
        }
    }
}
