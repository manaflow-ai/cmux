public import CmuxTheme
public import Foundation

/// Snapshot of this Mac's chrome appearance and wallpaper source for `CmuxNextMobileHost`,
/// decoupling the mobile host service from `CmuxNextDesign`.
public nonisolated struct MobileHostAppearanceSnapshot: Equatable, Sendable {
    public var input: ThemeInput
    public var tokens: ThemeTokens
    public var accentFollowsArt: Bool
    public var tint: Double
    public var terminal: [String]
    public var chromeStyle: String?
    public var hue: Double?
    public var saturation: Double?
    public var glassTransparency: Double?
    public var sidebarSurface: String?
    public var terminalFontFamily: String?
    public var terminalFontSize: Double?
    public var chatColors: [String: String]
    public var groupPalette: String?
    public var groupGradient: String?
    public var picture: URL?
    public var dark: Bool

    public init(
        input: ThemeInput, tokens: ThemeTokens, accentFollowsArt: Bool, tint: Double, terminal: [String],
        chromeStyle: String?, hue: Double?, saturation: Double?, glassTransparency: Double?,
        sidebarSurface: String?, terminalFontFamily: String?, terminalFontSize: Double?,
        chatColors: [String: String], groupPalette: String?, groupGradient: String?,
        picture: URL?, dark: Bool
    ) {
        self.input = input
        self.tokens = tokens
        self.accentFollowsArt = accentFollowsArt
        self.tint = tint
        self.terminal = terminal
        self.chromeStyle = chromeStyle
        self.hue = hue
        self.saturation = saturation
        self.glassTransparency = glassTransparency
        self.sidebarSurface = sidebarSurface
        self.terminalFontFamily = terminalFontFamily
        self.terminalFontSize = terminalFontSize
        self.chatColors = chatColors
        self.groupPalette = groupPalette
        self.groupGradient = groupGradient
        self.picture = picture
        self.dark = dark
    }
}

/// Appearance and wallpaper-copy bridge supplied to `CmuxNextMobileHost` by `CmuxNextDesign`.
public nonisolated struct MobileHostAppearanceProvider: Sendable {
    public let readSnapshot: @MainActor @Sendable () -> MobileHostAppearanceSnapshot
    public let makePhoneCopy: @Sendable (URL, Bool, URL) -> URL?

    public init(
        readSnapshot: @escaping @MainActor @Sendable () -> MobileHostAppearanceSnapshot,
        makePhoneCopy: @escaping @Sendable (URL, Bool, URL) -> URL?
    ) {
        self.readSnapshot = readSnapshot
        self.makePhoneCopy = makePhoneCopy
    }
}

/// Window-scoped dialog and sign-in title host supplied to `CmuxNextMobileHost` without importing `CmuxNextDesign`.
public nonisolated struct WindowDialogHost: Sendable {
    public let presentOnWindow: @MainActor @Sendable (CmuxDialogSpec, AnyObject, @escaping @MainActor (CmuxDialogAnswer) -> Void) -> Int
    public let dismiss: @MainActor @Sendable (Int) -> Void
    public let isOpen: @MainActor @Sendable (Int) -> Bool
    public let isAutomationLaunch: @Sendable ([String: String]) -> Bool
    public let signInTitle: @Sendable () -> String

    public init(
        presentOnWindow: @escaping @MainActor @Sendable (CmuxDialogSpec, AnyObject, @escaping @MainActor (CmuxDialogAnswer) -> Void) -> Int,
        dismiss: @escaping @MainActor @Sendable (Int) -> Void,
        isOpen: @escaping @MainActor @Sendable (Int) -> Bool,
        isAutomationLaunch: @escaping @Sendable ([String: String]) -> Bool,
        signInTitle: @escaping @Sendable () -> String
    ) {
        self.presentOnWindow = presentOnWindow
        self.dismiss = dismiss
        self.isOpen = isOpen
        self.isAutomationLaunch = isAutomationLaunch
        self.signInTitle = signInTitle
    }

    /// Safe default for tests and headless services.
    public static let noop = Self(
        presentOnWindow: { _, _, _ in 0 },
        dismiss: { _ in },
        isOpen: { _ in false },
        isAutomationLaunch: { _ in false },
        signInTitle: { "Sign In" }
    )
}
