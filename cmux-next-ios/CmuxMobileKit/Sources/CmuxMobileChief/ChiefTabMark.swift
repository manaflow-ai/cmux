import Foundation

/// What the root tab bar draws for the Chief tab: the person's own Chief when they gave it an avatar,
/// else the Mac's mark for Chief, Home's house (the Mac's sidebar keeps it for the Chief row,
/// `SidebarBuiltIn.home`). Aziz, 2026-12-15: the generic speech bubble did not say Chief.
///
/// The phone knows Chief's avatar as text, an emoji or one or two letters (``ChiefSession/avatar``,
/// live from the Mac's `chief-profile-changed`). A picture avatar lives in the Mac's Chief registry,
/// which a paired device may not read, so a Chief with a picture draws the house here, as it draws
/// its monogram everywhere else on the phone.
public enum ChiefTabMark: Hashable, Sendable {
    /// No avatar of the person's own (or none known yet): the house.
    case home
    /// One Latin letter or digit, drawn as SF Symbols' own `x.circle`, so it has the bar's weight.
    case letter(String)
    /// Other text (two letters, another script) in a circle drawn like `circle`.
    case text(String)
    /// An emoji, in its own colors.
    case emoji(String)

    /// The SF Symbol the bar shows for this mark; nil for a mark the app draws itself.
    public var symbol: String? {
        switch self {
        case .home: "house"
        case .letter(let letter): "\(letter.lowercased()).circle"
        case .text, .emoji: nil
        }
    }

    /// The mark for Chief's avatar text.
    ///
    /// - Parameters:
    ///   - avatar: ``ChiefSession/avatar``: the Mac's text once known, else the default "C".
    ///   - kept: the avatar of the engine report this phone kept from Chief's Mac
    ///     (``ChiefSession/engineReport``) while the Mac has not answered on this link yet, so a
    ///     launch draws the person's Chief at once rather than the house and then the avatar.
    public static func resolve(avatar: String, kept: String? = nil) -> ChiefTabMark {
        let live = ChiefEngineReport.avatarText(avatar)
        let text = (live == ChiefIdentity.defaultAvatar ? nil : live) ?? ChiefEngineReport.avatarText(kept)
        guard let text, text != ChiefIdentity.defaultAvatar else { return .home }
        if text.contains(where: isEmoji) { return .emoji(text) }
        if text.count == 1, let scalar = text.unicodeScalars.first, scalar.isASCII,
           CharacterSet.alphanumerics.contains(scalar) {
            return .letter(text.uppercased())
        }
        return .text(text.uppercased())
    }

    /// A character drawn as an emoji: an emoji-presentation scalar, or an emoji with a modifier or
    /// variation selector after it (`☺️`). A plain digit or `#` is not.
    static func isEmoji(_ character: Character) -> Bool {
        let scalars = character.unicodeScalars
        guard let first = scalars.first else { return false }
        return first.properties.isEmojiPresentation || (scalars.count > 1 && first.properties.isEmoji)
    }
}
