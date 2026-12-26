import Foundation

/// The device owner's answer to a grant's confirm (Touch ID or the login password).
public enum JoinConsentConfirm: Sendable {
    case confirmed
    /// The person cancelled, or the check failed.
    case cancelled
    /// This Mac can't ask (no login password, a policy error): nothing is granted.
    case unavailable
}

/// What the consent gate asks of the app, so tests run it with fakes. Every call runs on the main actor.
public struct JoinConsentServices {
    /// `acpmux host join --status --json`; nil when this Mac is not joined or the run failed.
    public var status: @MainActor () async -> JoinStatus?
    /// A person-proof line to this Mac's acpmux; nil when no acpmux answers.
    public var openLine: @MainActor () async -> (any JoinConsentLine)?
    /// ``openLine`` that says why it got no line; what the model reads with. Without one given, a nil
    /// ``openLine`` is ``JoinConsentUnread/noAnswer``.
    public var open: @MainActor () async -> JoinConsentOpen
    /// `labs.machineJoin`.
    public var enabled: @MainActor () -> Bool
    /// Moves on every settings load (`SettingsController.loadCount`): a grant is sent only when no load
    /// came since it started, so the Labs switch turned off and on again in between (which no observer
    /// may see, since observation coalesces) drops it.
    public var settingsEpoch: @MainActor () -> Int
    /// SECURITY: the device owner confirms a grant of `surface` (LocalAuthentication
    /// `deviceOwnerAuthentication`) before it is sent. Default: unavailable, so nothing is granted.
    public var confirmOwner: @MainActor (JoinConsentSurface) async -> JoinConsentConfirm
    /// The person signed in to cmux in this app (nil: nobody): `signedInBrowsers` is granted only while this Mac
    /// is joined with that same account.
    public var signedIn: @MainActor () -> JoinConsentAccount?
    /// The one-time sheet already showed on this Mac (kept across launches).
    public var askShown: @MainActor () -> Bool
    public var markAskShown: @MainActor () -> Void

    public init(status: @escaping @MainActor () async -> JoinStatus?, openLine: (@MainActor () async -> (any JoinConsentLine)?)? = nil,
                enabled: @escaping @MainActor () -> Bool, settingsEpoch: @escaping @MainActor () -> Int = { 0 },
                confirmOwner: @escaping @MainActor (JoinConsentSurface) async -> JoinConsentConfirm = JoinConsentServices.cannotConfirm,
                askShown: @escaping @MainActor () -> Bool, markAskShown: @escaping @MainActor () -> Void,
                signedIn: @escaping @MainActor () -> JoinConsentAccount? = { nil },
                open: (@MainActor () async -> JoinConsentOpen)? = nil) {
        self.status = status
        // One of the two, the other made from it: a nil line without `open` is ``JoinConsentUnread/noAnswer``.
        let open: @MainActor () async -> JoinConsentOpen = open ?? { await openLine?().map(JoinConsentOpen.line) ?? .failed(.noAnswer) }
        self.open = open
        self.openLine = openLine ?? {
            if case .line(let line) = await open() { return line }
            return nil
        }
        self.enabled = enabled
        self.settingsEpoch = settingsEpoch
        self.confirmOwner = confirmOwner
        self.signedIn = signedIn
        self.askShown = askShown
        self.markAskShown = markAskShown
    }

    /// The default confirm: this Mac can't ask, so nothing is granted. A named function, not a closure
    /// literal default (an async closure default is a crash class, cx-bsue).
    @MainActor
    public static func cannotConfirm(_ surface: JoinConsentSurface) async -> JoinConsentConfirm {
        .unavailable
    }
}
