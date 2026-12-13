public import Foundation

/// What onboarding hands the person to: another app (System Settings, a browser), a macOS
/// permission alert, or a cmux window or panel of its own. Immersive onboarding's borderless
/// stack floats above every app, the Dock and the menu bar; each hand-off steps it aside first
/// (`OnboardingHandoffRouter`), or the thing it hands to opens behind it.
public nonisolated enum OnboardingHandoffReason: String, Sendable, Equatable, CaseIterable, Encodable {
    /// Allow on Accessibility: System Settings and macOS's "would like to control this computer" alert.
    case accessibility
    /// Allow on Screenshots: System Settings and macOS's "would like to record this screen" alert.
    case screenRecording
    /// Import's Open Settings: Full Disk Access in System Settings.
    case fullDiskAccess
    /// Import's Allow Access…: the open panel at a browser's data folder.
    case folderAccess
    /// Import from Another Browser…: the browser's export steps and the file picker.
    case importFiles
    /// Import Passwords from CSV…: the browser's export page and the file picker.
    case passwordCSV
    /// The Touch ID / password confirmation before saved passwords are read.
    case passwordAuthorization
    /// An agent's Sign In: its login in a cmux terminal tab, then the vendor's sign-in page in a browser.
    case agentSignIn
    /// Sign in to cmux (the Cloud screens): cmux.com's sign-in page in a browser.
    case cmuxSignIn
    /// A plan's checkout (Stripe) or the billing page on cmux.com in a browser (the Pricing Wall, Cloud).
    case checkout
    /// Any other URL opened in another app.
    case externalLink

    /// Whether the cmux window comes forward with it (the agent's login runs in a terminal tab there).
    public var showsAppWindow: Bool { self == .agentSignIn }

    /// Whether it goes to System Settings, the window cmux brings onto onboarding's display.
    public var opensSystemSettings: Bool { self == .accessibility || self == .screenRecording || self == .fullDiskAccess }
}

/// Where the hand-off's window is, seen from the display onboarding fills.
public nonisolated enum OnboardingHandoffPlacement: String, Sendable, Equatable, Encodable {
    /// Not found yet (still opening), or a cmux panel of its own.
    case pending
    /// Already on onboarding's display.
    case sameDisplay
    /// Was on another display; cmux moved it onto onboarding's (cmux's own Accessibility grant).
    case moved
    /// On another display and cmux could not move it: onboarding moved to that display instead.
    case followed
    /// A cmux window or panel of its own (no other app's window to place).
    case inApp
    /// On another display; neither it nor onboarding could move (an agent's login keeps the cmux window).
    case otherDisplay
}

/// What the stage shows while the person is away.
public nonisolated struct OnboardingHandoffWait: Equatable, Sendable, Encodable {
    public var reason: OnboardingHandoffReason
    public var placement: OnboardingHandoffPlacement
}
