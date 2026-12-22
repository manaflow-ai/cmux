import Foundation
import Testing
@testable import CmuxMobileModel

/// Settings → Folders on Macs: one choice per Mac, what each answer does to it, Allow All Macs (on by
/// default since T99, Aziz, 2026-12-15: "the default for folder access on ios should be full"), how a
/// phone from before T99 reads its saved state, and what removing a Mac and signing out take away.
@MainActor @Suite(.serialized) struct MacFolderAccessTests {
    func defaults() -> UserDefaults {
        let name = "mac-folder-access-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: name)!
        defaults.removePersistentDomain(forName: name)
        return defaults
    }

    /// T99: a new phone sees every Mac's folders without a note.
    @Test func aMacNeverChosenForIsAllowed() {
        let saved = defaults()
        let access = MacFolderAccess(defaults: saved)
        #expect(access.choice(for: "mac-a") == .allow)
        #expect(!access.hasOwnChoice("mac-a"))
        #expect(access.choices.isEmpty)
        #expect(access.allowsAllMacs)
        #expect(saved.object(forKey: MacFolderAccess.allMacsKey) == nil, "the default saves nothing")
    }

    /// T99 migration: a phone that never chose (nothing saved, as every phone before T99 that left
    /// Allow All Macs off) gets full access; an Allow All Macs saved on stays on.
    @Test func aPhoneFromBeforeThatNeverChoseGetsFullAccess() {
        let untouched = defaults()
        #expect(MacFolderAccess(defaults: untouched).choice(for: "mac-a") == .allow)
        let allowedUpFront = defaults()
        allowedUpFront.set(true, forKey: MacFolderAccess.allMacsKey)
        let access = MacFolderAccess(defaults: allowedUpFront)
        #expect(access.allowsAllMacs && access.choice(for: "mac-a") == .allow)
        // A string, as a launch argument (`-cmuxMobile.settings.macFolderAccess.allMacs NO`) gives it,
        // reads as UserDefaults reads a Bool.
        let no = defaults()
        no.set("NO", forKey: MacFolderAccess.allMacsKey)
        #expect(!MacFolderAccess(defaults: no).allowsAllMacs, "a saved NO is off")
        let yes = defaults()
        yes.set("YES", forKey: MacFolderAccess.allMacsKey)
        #expect(MacFolderAccess(defaults: yes).allowsAllMacs)
    }

    /// T99 migration: a Mac set to the old "Default" (saved `ask`, before T99 the note) follows the new
    /// default; each Mac's own Allow and Don't Allow are kept. The old value is rewritten once.
    @Test func aMacSetToTheOldDefaultFollowsTheNewOneAndOwnChoicesStay() {
        let saved = defaults()
        saved.set(["mac-a": "ask", "mac-b": "deny", "mac-c": "allow", "mac-d": "askFirst"], forKey: MacFolderAccess.choicesKey)
        let access = MacFolderAccess(defaults: saved)
        #expect(access.choice(for: "mac-a") == .allow)
        #expect(!access.hasOwnChoice("mac-a"))
        #expect(access.choice(for: "mac-b") == .deny, "an explicit Don't Allow is kept")
        #expect(access.choice(for: "mac-c") == .allow)
        #expect(access.choice(for: "mac-d") == .ask, "an explicit Ask First is kept")
        #expect(saved.dictionary(forKey: MacFolderAccess.choicesKey) as? [String: String]
                == ["mac-b": "deny", "mac-c": "allow", "mac-d": "askFirst"])
    }

    /// T99 migration: while Allow All Macs was saved on, a Mac set to the old "Default" showed the
    /// note when every other Mac did not: a narrower choice, kept as Ask First.
    @Test func aMacSetToTheOldDefaultUnderAllowAllMacsStaysAskFirst() {
        let saved = defaults()
        saved.set(true, forKey: MacFolderAccess.allMacsKey)
        saved.set(["mac-a": "ask"], forKey: MacFolderAccess.choicesKey)
        let access = MacFolderAccess(defaults: saved)
        #expect(access.choice(for: "mac-a") == .ask)
        #expect(access.choice(for: "mac-b") == .allow)
        #expect(MacFolderAccess(defaults: saved).choice(for: "mac-a") == .ask, "rewritten as askFirst, read again the same")
    }

    /// The person can still narrow it: Allow All Macs off is saved and survives a relaunch.
    @Test func turningAllowAllMacsOffIsKept() {
        let saved = defaults()
        let access = MacFolderAccess(defaults: saved)
        access.setAllowsAllMacs(false)
        #expect(access.choice(for: "mac-a") == .ask)
        #expect(saved.object(forKey: MacFolderAccess.allMacsKey) as? Bool == false)
        let relaunched = MacFolderAccess(defaults: saved)
        #expect(!relaunched.allowsAllMacs && relaunched.choice(for: "mac-a") == .ask)
        relaunched.setAllowsAllMacs(true)
        #expect(saved.object(forKey: MacFolderAccess.allMacsKey) == nil, "back on is the default again")
        #expect(MacFolderAccess(defaults: saved).choice(for: "mac-a") == .allow)
    }

    @Test func noMacNeverShowsFolders() {
        let access = MacFolderAccess(defaults: defaults())
        #expect(access.choice(for: nil) == .deny)
        #expect(access.choice(for: "") == .deny)
        access.setChoice(.allow, for: "")
        #expect(access.choices.isEmpty)
        access.setAllowsAllMacs(true)
        #expect(access.choice(for: nil) == .deny, "Allow All Macs never covers a Mac with no id")
    }

    @Test func eachMacKeepsItsOwnChoiceAcrossLaunches() {
        let saved = defaults()
        let access = MacFolderAccess(defaults: saved)
        access.setChoice(.allow, for: "mac-a")
        access.setChoice(.deny, for: "mac-b")
        #expect(access.choice(for: "mac-a") == .allow)
        #expect(access.choice(for: "mac-b") == .deny)
        #expect(access.choice(for: "mac-c") == .allow, "another Mac follows the default")

        let relaunched = MacFolderAccess(defaults: saved)
        #expect(relaunched.choice(for: "mac-a") == .allow)
        #expect(relaunched.choice(for: "mac-b") == .deny)
        #expect(relaunched.choice(for: "mac-c") == .allow)
    }

    /// T45: the first-use note's OK is the Mac's Allow; Don't Allow is a Settings choice only. The
    /// note shows only once the person turned Allow All Macs off (T99).
    @Test func theNotesOKIsTheMacsAllow() {
        let access = MacFolderAccess(defaults: defaults())
        access.setAllowsAllMacs(false)
        let browsing = MacFolderBrowsing(access: access)
        browsing.browse(macID: "mac-a", macName: "A")
        #expect(browsing.asking?.macID == "mac-a")
        browsing.acknowledge()
        #expect(access.choice(for: "mac-a") == .allow)
        #expect(browsing.browsing?.macID == "mac-a")
        #expect(access.hasOwnChoice("mac-a"))
        #expect(MacFolderChoice.ask.title == "Ask First")
        #expect(MacFolderChoice.allCases.first == .allow, "Allow, the default, is listed first")
    }

    @Test func allowAllMacsCoversOnlyMacsWithoutTheirOwnChoice() {
        let saved = defaults()
        let access = MacFolderAccess(defaults: saved)
        access.setChoice(.deny, for: "mac-b")
        access.setChoice(.ask, for: "mac-c")
        #expect(access.allowsAllMacs, "on by default")
        #expect(access.choice(for: "mac-a") == .allow, "a Mac never chosen for is allowed without asking")
        #expect(access.choice(for: "mac-b") == .deny, "a Mac's Don't Allow comes first")
        #expect(access.choice(for: "mac-c") == .ask, "a Mac set to Ask still asks")
        #expect(!access.hasOwnChoice("mac-a"))

        let relaunched = MacFolderAccess(defaults: saved)
        #expect(relaunched.allowsAllMacs)
        #expect(relaunched.choice(for: "mac-a") == .allow)
        #expect(relaunched.choice(for: "mac-c") == .ask)

        relaunched.setAllowsAllMacs(false)
        #expect(relaunched.choice(for: "mac-a") == .ask)
        #expect(saved.object(forKey: MacFolderAccess.allMacsKey) as? Bool == false, "off is the person's choice, saved")
    }

    @Test func listenersHearEachRealChange() {
        let access = MacFolderAccess(defaults: defaults())
        var heard: [String] = []
        access.onChoiceChanged { macID, choice in heard.append("\(macID ?? "*")=\(choice.rawValue)") }
        access.setChoice(.allow, for: "mac-a")
        access.setChoice(.allow, for: "mac-a")
        access.setChoice(.deny, for: "mac-a")
        access.setAllowsAllMacs(true)
        access.setAllowsAllMacs(false)
        access.setAllowsAllMacs(false)
        access.setAllowsAllMacs(true)
        // mac-a's Allow is what it already had (the default): no change to hear.
        #expect(heard == ["mac-a=deny", "*=askFirst", "*=allow"])
    }

    @Test func anUnknownSavedValueIsDropped() {
        let saved = defaults()
        saved.set(["mac-a": "bogus", "mac-b": "allow", "mac-c": "deny"], forKey: MacFolderAccess.choicesKey)
        let access = MacFolderAccess(defaults: saved)
        #expect(access.choices == ["mac-b": .allow, "mac-c": .deny])
        #expect(access.choice(for: "mac-a") == .allow)
    }

    @Test func removingAMacOrSigningOutForgetsTheChoices() {
        let saved = defaults()
        let access = MacFolderAccess(defaults: saved)
        access.setChoice(.allow, for: "mac-a")
        access.setChoice(.deny, for: "mac-b")
        access.forget(macID: "mac-a")
        #expect(access.choice(for: "mac-a") == .allow, "a Mac paired again follows the default")
        #expect(access.choice(for: "mac-b") == .deny)

        access.setAllowsAllMacs(false)
        access.forgetAll()
        #expect(access.choices.isEmpty)
        #expect(access.allowsAllMacs, "signed out: back to the default")
        #expect(saved.object(forKey: MacFolderAccess.choicesKey) == nil)
        #expect(saved.object(forKey: MacFolderAccess.allMacsKey) == nil)
        #expect(MacFolderAccess(defaults: saved).choice(for: "mac-b") == .allow)
    }
}
