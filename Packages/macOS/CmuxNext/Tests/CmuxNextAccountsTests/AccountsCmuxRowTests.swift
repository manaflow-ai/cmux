import AppKit
import CmuxNextAccounts
import CmuxNextCloud
import Testing

/// Settings > Accounts, cmux's own row: who is signed in, a sign-in in
/// progress, a failed one, and the gestures each state offers.
@MainActor
@Suite struct AccountsCmuxRowTests {
    private func ids(_ row: AccountsPageState.Cmux) -> [String] { row.buttons.map(\.id) }

    @Test func aSignedInAccountOffersSwitchAndSignOut() {
        let services = MockAccountsServices()
        let row = AccountsModel(services: services).pageState.cmux
        #expect(row.status == "Signed in")
        #expect(row.detail == "dev@example.com")
        #expect(ids(row) == ["cmux.switchAccount", "cmux.signOut"])
        #expect(row.buttons.last?.destructive == true)
    }

    /// A dev build's row says which Cloud backend it talks to, signed in or out; with no backend
    /// (release, RC) the row has no such line.
    @Test func aDevBuildsRowNamesItsCloudBackend() {
        let label = "https://cmux-dev-backend-1.tail137216.ts.net:3850 (this tag's backend.json)"
        let services = MockAccountsServices()
        services.cmuxSignInState = CmuxAccountState(signedIn: false, backend: label)
        #expect(AccountsModel(services: services).pageState.cmux.note == "Cloud backend: \(label)")
        services.isSignedInToCmux = false
        #expect(AccountsModel(services: services).pageState.cmux.note == "Cloud backend: \(label)")
        services.cmuxSignInState = CmuxAccountState(signedIn: false)
        #expect(AccountsModel(services: services).pageState.cmux.note == nil)
        services.isSignedInToCmux = true
        #expect(AccountsModel(services: services).pageState.cmux.note == nil)
    }

    @Test func aSignInInProgressOffersTheBrowserAndCancel() {
        let services = MockAccountsServices()
        services.isSignedInToCmux = false
        services.cmuxSignInState = CmuxAccountState(signedIn: false, signingIn: true, waitingForBrowser: true)
        let row = AccountsModel(services: services).pageState.cmux
        #expect(row.busy)
        #expect(ids(row) == ["cmux.continueInBrowser", "cmux.cancelSignIn"])
        #expect(row.note != nil)
        #expect(row.error == nil)
    }

    /// A side copy: the page's answer would go to another app from the default browser, so nothing offers it, and a
    /// sign-in that found no window says so.
    @Test func aBuildWhoseAnswerGoesToAnotherAppOffersNoBrowser() {
        let source = FakeCmuxAccountSource()
        source.signInOpensInBrowser = false
        source.isSigningIn = true
        source.signInWaitsInBrowser = true
        let services = MockAccountsServices()
        services.isSignedInToCmux = false
        services.cmuxSignInState = CmuxAccountState(source)
        let row = AccountsModel(services: services).pageState.cmux
        #expect(ids(row) == ["cmux.cancelSignIn"])
        #expect(row.note == nil)

        source.isSigningIn = false
        source.signInFailed = true
        source.signInNeedsWindow = true
        services.cmuxSignInState = CmuxAccountState(source)
        let failed = AccountsModel(services: services).pageState.cmux
        #expect(ids(failed) == ["cmux.signIn"])
        #expect(failed.error == "Sign-in opens in a cmux window. Open one, then try again.")
    }

    /// The reason and its diagnostic code stay in the log, not on screen.
    @Test func aFailedSignInSaysSoAndOffersSignInAgain() {
        let services = MockAccountsServices()
        services.isSignedInToCmux = false
        services.cmuxSignInState = CmuxAccountState(signedIn: false, failed: true)
        let row = AccountsModel(services: services).pageState.cmux
        #expect(ids(row) == ["cmux.signIn"])
        #expect(row.statusKind == "attention")
        #expect(row.error == "Sign-in did not finish. Try again.")
    }

    /// Switch Account runs while signed in: the row shows its progress with
    /// the current account, and Cancel.
    @Test func aSwitchInProgressShowsProgressWithTheCurrentAccount() {
        let services = MockAccountsServices()
        services.cmuxSignInState = CmuxAccountState(signedIn: false, signingIn: true)
        let row = AccountsModel(services: services).pageState.cmux
        #expect(row.status == "Signing in…")
        #expect(row.detail == "dev@example.com")
        #expect(row.busy)
        #expect(ids(row) == ["cmux.continueInBrowser", "cmux.cancelSignIn"])
    }

    @Test func pageActionsReachTheServices() async {
        let services = MockAccountsServices()
        let model = AccountsModel(services: services)
        for name in ["cmux.signOut", "cmux.signIn", "cmux.cancelSignIn", "cmux.continueInBrowser", "cmux.switchAccount"] {
            let action = AccountsPageAction(action: name, provider: nil, account: nil, secret: nil)
            #expect(action != nil)
            if let action { await model.perform(action) }
        }
        #expect(services.calls.filter { $0.hasPrefix("cmux:") } ==
            ["cmux:signOut", "cmux:signIn", "cmux:cancelSignIn", "cmux:continueInBrowser", "cmux:switchAccount"])
        #expect(AccountsPageAction(action: "cmux.nope", provider: nil, account: nil, secret: nil) == nil)
    }

    @Test func emailsAreMasked() {
        #expect(CmuxAccountState.mask("leo@example.com") == "l…@e…")
        #expect(CmuxAccountState.mask("no-at-sign") == nil)
        #expect(CmuxAccountState.mask(nil) == nil)
    }

    /// Edge ended every popup as canceledLogin (2026-10-19): Automatic signs
    /// in through the default browser unless that browser is Safari.
    @Test func automaticKeepsThePopupForSafariOnly() {
        #expect(!CloudSignInWindow.automatic.opensDefaultBrowser(defaultBrowser: "com.apple.Safari"))
        #expect(CloudSignInWindow.automatic.opensDefaultBrowser(defaultBrowser: "com.microsoft.edgemac"))
        #expect(CloudSignInWindow.automatic.opensDefaultBrowser(defaultBrowser: "com.google.Chrome"))
        #expect(!CloudSignInWindow.automatic.opensDefaultBrowser(defaultBrowser: nil))
        #expect(!CloudSignInWindow.popup.opensDefaultBrowser(defaultBrowser: "com.microsoft.edgemac"))
        #expect(CloudSignInWindow.defaultBrowser.opensDefaultBrowser(defaultBrowser: "com.apple.Safari"))
    }

    /// Sign-in opens in a cmux browser tab when the app can open one, so a
    /// passkey and the emailed code work without leaving cmux; Debug Settings
    /// can still pick the popup or the default browser.
    @Test func automaticSignsInInACmuxTabWhenTheAppCan() {
        #expect(CloudSignInWindow.automatic.place(defaultBrowser: "com.microsoft.edgemac", inApp: true) == .inApp)
        #expect(CloudSignInWindow.inApp.place(defaultBrowser: "com.apple.Safari", inApp: true) == .inApp)
        #expect(CloudSignInWindow.automatic.place(defaultBrowser: "com.microsoft.edgemac", inApp: false) == .defaultBrowser)
        #expect(CloudSignInWindow.automatic.place(defaultBrowser: "com.apple.Safari", inApp: false) == .popup)
        #expect(CloudSignInWindow.popup.place(defaultBrowser: nil, inApp: true) == .popup)
        #expect(CloudSignInWindow.defaultBrowser.place(defaultBrowser: nil, inApp: true) == .defaultBrowser)
    }

    /// The Debug Settings choice maps onto Cloud's window by raw value.
    @Test func everySignInWindowChoiceNamesACloudWindow() {
        #expect(SignInWindowChoice.allCases.map(\.rawValue) == CloudSignInWindow.allCases.map(\.rawValue))
        #expect(AccountTunables.signInWindow.value == .automatic)
    }

    @Test func theRowReadsCloudAuthThroughItsSource() {
        let source = FakeCmuxAccountSource()
        source.isSigningIn = true
        source.signInWaitsInBrowser = true
        #expect(CmuxAccountState(source) == CmuxAccountState(signedIn: false, signingIn: true, waitingForBrowser: true))
        // The sign-in finishes: Cloud auth is signed in and no longer signing in.
        source.isSigningIn = false
        source.signInWaitsInBrowser = false
        source.isSignedIn = true
        source.accountEmail = "leo@example.com"
        #expect(CmuxAccountState(source) == CmuxAccountState(signedIn: true, label: "leo@example.com"))
        // Switch Account signs in again while signed in; the row shows both.
        source.isSigningIn = true
        #expect(CmuxAccountState(source) == CmuxAccountState(signedIn: true, label: "leo@example.com", signingIn: true))
        // Whitespace email falls back to trimmed accountName; both blank yields nil.
        source.isSigningIn = false
        source.accountEmail = "   "
        source.accountName = "  Leo  "
        #expect(CmuxAccountState(source) == CmuxAccountState(signedIn: true, name: "Leo", label: "Leo"))
        source.accountName = " "
        #expect(CmuxAccountState(source) == CmuxAccountState(signedIn: true, label: nil))
    }

    @Test func aSignedInAccountExposesDisplayNameInitialsAndProfileAvatar() async throws {
        let rep = try #require(NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 8, pixelsHigh: 8, bitsPerSample: 8,
                                                samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                                                colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0))
        let png = try #require(rep.representation(using: .png, properties: [:]))
        let inlineURL = "data:image/png;base64,\(png.base64EncodedString())"
        let avatars = AccountAvatarImages()
        let source = FakeCmuxAccountSource()
        source.isSignedIn = true
        source.accountName = "  Austin Wang  "
        source.accountEmail = "austin@manaflow.ai"
        source.accountProfileImageURL = inlineURL

        // First read kicks off decoding through the shared avatar loader.
        let initial = CmuxAccountState(source, avatars: avatars)
        #expect(initial.name == "Austin Wang")
        #expect(initial.label == "austin@manaflow.ai")
        for _ in 0..<50 where avatars.dataURLs[inlineURL] == nil { await Task.yield() }

        let loaded = CmuxAccountState(source, avatars: avatars)
        let avatar = try #require(loaded.avatar)
        #expect(avatar.hasPrefix("data:image/png;base64,"))

        let services = MockAccountsServices()
        services.cmuxSignInState = loaded
        let row = AccountsModel(services: services).pageState.cmux
        #expect(row.name == "Austin Wang")
        #expect(row.detail == "dev@example.com")
        #expect(row.avatar == avatar)
        #expect(row.initials == "AW")

        // When signed in with only a display name (no email), detail stays nil instead of duplicating name.
        source.accountEmail = nil
        let nameOnly = CmuxAccountState(source, avatars: avatars)
        services.isSignedInToCmux = false
        services.cmuxSignInState = nameOnly
        let nameOnlyRow = AccountsModel(services: services).pageState.cmux
        #expect(nameOnlyRow.name == "Austin Wang")
        #expect(nameOnlyRow.detail == nil)
        #expect(nameOnlyRow.avatar == avatar)
        #expect(nameOnlyRow.initials == "AW")

        // Signed out clears name, detail, avatar, and initials.
        services.cmuxSignInState = .signedOut
        let signedOutRow = AccountsModel(services: services).pageState.cmux
        #expect(signedOutRow.name == nil)
        #expect(signedOutRow.detail == nil)
        #expect(signedOutRow.avatar == nil)
        #expect(signedOutRow.initials == nil)
    }

    @Test func gesturesRunTheSourcesSignInAndTheAppsSignOut() async {
        let source = FakeCmuxAccountSource()
        var signedOut = false, refreshes = 0
        for action in [CmuxAccountAction.switchAccount, .cancelSignIn, .continueInBrowser, .signOut] {
            source.run(action, signOut: { signedOut = true }, refresh: { refreshes += 1 })
        }
        for _ in 0..<200 where refreshes < 2 { await Task.yield() }
        #expect(source.calls == ["begin:true", "cancel", "continue"])
        #expect(signedOut)
        #expect(refreshes == 2)
    }
}

/// Cloud auth's account surface, recorded.
@MainActor
private final class FakeCmuxAccountSource: CmuxAccountSource {
    var isSignedIn = false
    var accountEmail: String?
    var accountName: String?
    var accountProfileImageURL: String?
    var isSigningIn = false
    var signInWaitsInBrowser = false
    var signInFailed = false
    var signInOpensInBrowser = true
    var signInNeedsWindow = false
    var calls: [String] = []

    func beginSignIn(selectAccount: Bool) -> Task<Bool, Never> {
        calls.append("begin:\(selectAccount)")
        return Task { true }
    }

    func cancelSignIn() { calls.append("cancel") }

    func continueSignInInBrowser() -> Bool {
        calls.append("continue")
        return true
    }
}
