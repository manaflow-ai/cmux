import AppKit
@testable import CmuxNextHome
import Testing

@MainActor @Suite("HomeFirstRunHero, HomeFirstRunRow & HomeChiefOnboardingAvatar layout caches")
struct HomeFirstRunAndAvatarLayoutCacheTests {
    @Test("HomeFirstRunHero shares wrapped text heights between height(for:) and layout()")
    func sharesHeroWrappedHeights() throws {
        let hero = HomeFirstRunHero(frame: NSRect(x: 0, y: 0, width: 300, height: 180))
        let h = hero.height(for: 300)
        let afterHeight = try #require(hero.cachedTextHeights)

        hero.frame = NSRect(x: 0, y: 0, width: 300, height: h)
        hero.layoutSubtreeIfNeeded()
        #expect(hero.cachedTextHeights?.key == afterHeight.key)

        hero.frame = NSRect(x: 0, y: 0, width: 240, height: hero.height(for: 240))
        hero.layoutSubtreeIfNeeded()
        #expect(hero.cachedTextHeights?.key != afterHeight.key)
    }

    @Test("HomeFirstRunRow and HomeChiefOnboardingAvatar cache label heights across repeated layouts")
    func cachesRowAndAvatarLabelHeights() throws {
        let row = HomeFirstRunRow(title: "Start a chat", icon: .terminal)
        row.shortcut = "⌘N"
        row.frame = NSRect(x: 0, y: 0, width: 300, height: HomeFirstRunRow.height)
        row.layoutSubtreeIfNeeded()
        let firstLabel = try #require(row.cachedLabelHeight)
        let firstShortcut = try #require(row.cachedShortcutHeight)

        row.needsLayout = true
        row.layoutSubtreeIfNeeded()
        #expect(row.cachedLabelHeight?.key == firstLabel.key)
        #expect(row.cachedShortcutHeight?.key == firstShortcut.key)

        let avatar = HomeChiefOnboardingAvatar(frame: NSRect(x: 0, y: 0, width: HomeChiefOnboardingAvatar.side, height: HomeChiefOnboardingAvatar.side))
        avatar.show(name: "Chief")
        avatar.layoutSubtreeIfNeeded()
        let firstAvatar = try #require(avatar.cachedLabelHeights)

        avatar.needsLayout = true
        avatar.layoutSubtreeIfNeeded()
        #expect(avatar.cachedLabelHeights?.key == firstAvatar.key)

        avatar.applyScale(1.2)
        avatar.layoutSubtreeIfNeeded()
        #expect(avatar.cachedLabelHeights?.key != firstAvatar.key)
    }
}
