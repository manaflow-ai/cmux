import AppKit
import CmuxNextBrowser
import CmuxNextDesign
import Testing

/// Verifies ``BrowserProfileBadge/avatarImage(side:scope:)`` draws incognito, emoji, colored,
/// and neutral letter avatars via CoreGraphics ellipse primitives.
@MainActor @Suite struct ProfileBadgeAvatarDrawTests {
    @Test func rendersIncognitoEmojiColoredAndNeutralAvatars() throws {
        let badges: [BrowserProfileBadge] = [
            .incognito(name: "Incognito"),
            BrowserProfileBadge(monogram: "🚀", color: .blue, name: "Launch"),
            BrowserProfileBadge(monogram: "W", color: .green, name: "Work"),
            BrowserProfileBadge(monogram: "P", color: nil, name: "Personal"),
        ]
        for badge in badges {
            let image = badge.avatarImage(side: 18)
            let rep = try #require(image.representations.first as? NSBitmapImageRep)
            #expect(rep.pixelsWide == 36 && rep.pixelsHigh == 36)
        }
    }
}
