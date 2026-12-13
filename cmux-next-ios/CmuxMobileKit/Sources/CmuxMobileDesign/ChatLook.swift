#if os(iOS)
import SwiftUI
import UIKit

/// The agent chat's look under the Mac's (Leo, 2026-11-17: "the lack of themeing/background
/// inheriting (these need to be improved)"). hostd decides what the chat shows (`appearance.rs`
/// `chat_look`: the theme's ground, the picture under the window's tint, the picked bubble colors);
/// the colors the theme implies come from ``CmuxMobileMacPalette`` (`ThemeTokens.derive`, the code
/// the Mac's chrome runs). This only draws them.
public struct CmuxMobileChatLook: Equatable {
    /// Whether the theme is dark: the chat's text, cards and composer take that style.
    public var isDark: Bool
    /// The theme's background, opaque.
    public var background: CmuxMobileRGBA
    /// How much of ``background`` covers ``picture`` (1 with none).
    public var backgroundOpacity: Double
    /// The Mac's picture behind the chat, once it is on this phone.
    public var picture: UIImage?
    /// The person's own messages: the Mac's picked sent color, else the theme's raised surface.
    public var userBubble: CmuxMobileRGBA
    /// Their text: the Mac's picked sent text color, else the style's label.
    public var userBubbleText: CmuxMobileRGBA?

    public init(chat: CmuxMobileMacAppearance.Chat, palette: CmuxMobileMacPalette, picture: UIImage?) {
        isDark = palette.isDark
        background = CmuxMobileRGBA(hex: chat.background)
        backgroundOpacity = picture == nil ? 1 : min(1, max(0, chat.backgroundOpacity))
        self.picture = picture
        userBubble = chat.bubbles?.sent.map { CmuxMobileRGBA(hex: $0) } ?? palette.surfaceRaised
        userBubbleText = chat.bubbles?.sentText.map { CmuxMobileRGBA(hex: $0) }
    }

    public var colorScheme: ColorScheme { isDark ? .dark : .light }
    public var interfaceStyle: UIUserInterfaceStyle { isDark ? .dark : .light }

    /// The flat color of the chat's ground (the band under the status bar, the composer's fade).
    public var groundColor: UIColor { background.uiColor }

    /// The look the chat draws now: none for now, so the chat is the stock one on the stock ground
    /// (2026-11-25, "for now just make every background black"; the options were PR #53342).
    /// ``CmuxMobileMacTheme/chatLook`` still carries the Mac's look for when it returns.
    public static var current: CmuxMobileChatLook? { nil }
}

extension UIColor {
    /// The person's own message bubble: the chat look's, else the stock bubble (the Prompt brand's
    /// under Developer > Design System). Resolved each time a view's traits resolve it, so a bubble the
    /// native rows already drew keeps its color after the switch flips until the chat lays out again.
    public static let cmuxMobileChatBubble = UIColor { traits in
        CmuxMobileChatLook.current?.userBubble.uiColor
            ?? (CmuxMobileBrand.shared.isPrompt ? CmuxBrand.Palette.bubble.uiColor : UIColor.cmuxMobileBubble).resolvedColor(with: traits)
    }

    /// The text in that bubble: the chat look's picked color, else the label.
    public static let cmuxMobileChatBubbleText = UIColor { traits in
        CmuxMobileChatLook.current?.userBubbleText?.uiColor ?? UIColor.label.resolvedColor(with: traits)
    }
}

extension Color {
    /// ``UIColor/cmuxMobileChatBubble``; read in a body, the view redraws when the look changes.
    public static var cmuxMobileChatBubble: Color {
        CmuxMobileChatLook.current.map { Color(uiColor: $0.userBubble.uiColor) }
            ?? (CmuxMobileBrand.shared.isPrompt ? CmuxBrand.Palette.bubble.color : .cmuxMobileBubble)
    }

    /// The bubble's text color when the Mac picked one, else nil (the view's own).
    public static var cmuxMobileChatBubbleText: Color? {
        CmuxMobileChatLook.current?.userBubbleText.map { Color(uiColor: $0.uiColor) }
    }
}

/// The ground behind the agent chat: the stock background, black in dark and white in light
/// (``CmuxMobileChatLook/current`` is nil for now).
public struct CmuxMobileChatBackdrop: View {
    public init(macTheme: CmuxMobileMacTheme = .shared) {}

    /// The backdrop's color at the page's top edge (the top bar reads it for its light or dark);
    /// nil over a picture. It is the color the chat draws: ``CmuxMobileChatLook/current``, not the
    /// Mac theme's chat look, which the chat does not apply yet (Aziz, 2026-12-03: a grey band
    /// over a black chat came from reading the Mac theme's background here).
    public static func topColor(look: CmuxMobileChatLook? = CmuxMobileChatLook.current) -> Color? {
        guard let look else { return .cmuxMobileBackground }
        return look.picture == nil ? Color(uiColor: look.background.uiColor) : nil
    }

    public var body: some View {
        Color.cmuxMobileBackground
    }
}

extension View {
    /// The chat's text, cards and composer in the light or dark style of the Mac's theme while the
    /// chat follows the Mac; unchanged otherwise.
    public func cmuxMobileChatLookStyle(_ look: CmuxMobileChatLook?) -> some View {
        modifier(ChatLookStyle(scheme: look?.colorScheme))
    }
}

private struct ChatLookStyle: ViewModifier {
    let scheme: ColorScheme?

    func body(content: Content) -> some View {
        if let scheme {
            content.environment(\.colorScheme, scheme)
        } else {
            content
        }
    }
}
#endif
