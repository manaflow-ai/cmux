import SwiftUI

/// The Chiefs list's own colors: the contact monogram and the tints of a row's swipe actions.
///
/// They are the values the list has always drawn (Messages' monogram, the system's blue, orange
/// and indigo), named here so the feature draws no literal color.
public enum ChiefsPalette {
    /// The monogram circle's gradient, top to bottom: a muted slate, lighter at the top.
    public static let monogramTop = ColorToken(
        dark: RGBA(red: 0.33, green: 0.32, blue: 0.45), light: RGBA(red: 0.66, green: 0.68, blue: 0.75)
    )
    public static let monogramBottom = ColorToken(
        dark: RGBA(red: 0.19, green: 0.18, blue: 0.27), light: RGBA(red: 0.53, green: 0.55, blue: 0.62)
    )
    /// The initials on the monogram, in both appearances.
    public static let monogramInk = ColorToken(RGBA(0xFFFFFF))

    /// Read and Unread: the system's blue.
    public static let swipeRead = ColorToken(dark: RGBA(0x0A84FF), light: RGBA(0x007AFF))
    /// Pin and Unpin: the system's orange.
    public static let swipePin = ColorToken(dark: RGBA(0xFF9F0A), light: RGBA(0xFF9500))
    /// Hide Alerts and Show Alerts: the system's indigo.
    public static let swipeAlerts = ColorToken(dark: RGBA(0x5E5CE6), light: RGBA(0x5856D6))
}

/// The Chiefs list's type roles that the shared roles do not name. Dynamic Type styles, as every role.
public enum ChiefsTypeface {
    /// A row's chevron. 13 semibold.
    public static let chevron = Font.footnote.weight(.semibold)
    /// A pinned tile's place line, and its preview bubble. 11 regular.
    public static let tileDetail = Font.caption2
    /// "No Conversations" and "No Results". 16 regular.
    public static let emptyNote = Font.callout
    /// A text button under the list ("Show 2 Hidden Conversations"). 13 semibold.
    public static let listAction = Font.footnote.weight(.semibold)
}

/// The Chiefs list's fixed sizes: Messages' conversation row and pinned tile.
public enum ChiefsSizing {
    /// The gutter that holds the unread dot, before the avatar.
    public static let gutter: CGFloat = 26
    /// From the avatar to the text.
    public static let avatarGap: CGFloat = 12
    /// The row avatar at the largest text sizes (45 pt at the default size, scaled with the text).
    public static let avatarMax: CGFloat = 64
    /// A pinned tile's avatar.
    public static let tileAvatar: CGFloat = 72
    /// A pinned tile's unread dot.
    public static let tileDot: CGFloat = 8
    /// A row's padding above and below its text.
    public static let rowPadding: CGFloat = 12
}
