import Testing
@testable import CmuxMobileChief

/// The Chief tab draws the person's own Chief, else the Mac's house (Aziz, 2026-12-15).
@Suite struct ChiefTabMarkTests {
    @Test func noAvatarOfTheirOwnIsTheHouse() {
        #expect(ChiefTabMark.resolve(avatar: ChiefIdentity.defaultAvatar) == .home)
        #expect(ChiefTabMark.resolve(avatar: "") == .home)
        #expect(ChiefTabMark.resolve(avatar: "   ") == .home)
        #expect(ChiefTabMark.home.symbol == "house")
    }

    /// A picture's name (an older Mac sent profile.json's) is no avatar text: the house.
    @Test func aPictureNameIsTheHouse() {
        #expect(ChiefTabMark.resolve(avatar: "cat.png") == .home)
        #expect(ChiefTabMark.resolve(avatar: "a/b") == .home)
    }

    @Test func oneLatinLetterOrDigitIsSFSymbolsCircledLetter() {
        #expect(ChiefTabMark.resolve(avatar: "l") == .letter("L"))
        #expect(ChiefTabMark.resolve(avatar: "L").symbol == "l.circle")
        #expect(ChiefTabMark.resolve(avatar: "7").symbol == "7.circle")
    }

    @Test func otherTextIsDrawnInACircle() {
        #expect(ChiefTabMark.resolve(avatar: "az") == .text("AZ"))
        #expect(ChiefTabMark.resolve(avatar: "字") == .text("字"))
        #expect(ChiefTabMark.resolve(avatar: "é") == .text("É"))
        #expect(ChiefTabMark.resolve(avatar: "AZ").symbol == nil)
    }

    @Test func anEmojiKeepsItsColors() {
        #expect(ChiefTabMark.resolve(avatar: "🦊") == .emoji("🦊"))
        #expect(ChiefTabMark.resolve(avatar: "☺️") == .emoji("☺️"))
        #expect(ChiefTabMark.resolve(avatar: "👍🏽") == .emoji("👍🏽"))
        // A digit and `#` are emoji-capable scalars, but text unless a selector makes them emoji.
        #expect(ChiefTabMark.resolve(avatar: "#") == .text("#"))
        #expect(ChiefTabMark.resolve(avatar: "1") == .letter("1"))
    }

    /// Before the Mac answers on this link, the avatar kept from it draws at once (no house, then
    /// the avatar); the Mac's own answer wins once it has one.
    @Test func theKeptAvatarDrawsUntilTheMacAnswers() {
        #expect(ChiefTabMark.resolve(avatar: ChiefIdentity.defaultAvatar, kept: "🦊") == .emoji("🦊"))
        #expect(ChiefTabMark.resolve(avatar: "AZ", kept: "🦊") == .text("AZ"))
        #expect(ChiefTabMark.resolve(avatar: ChiefIdentity.defaultAvatar, kept: nil) == .home)
    }
}
