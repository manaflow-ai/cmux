import Foundation
import Testing
@testable import CmuxMobileModel

/// Settings → Folders on Macs: one choice per Mac (Aziz, 2026-12-04: "ask them for permission with a
/// native alert the first time the folder information is needed"), what each answer does to it, the
/// up-front Allow for every Mac (onboarding), and what removing a Mac and signing out take away.
@MainActor @Suite(.serialized) struct MacFolderAccessTests {
    func defaults() -> UserDefaults {
        let name = "mac-folder-access-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: name)!
        defaults.removePersistentDomain(forName: name)
        return defaults
    }

    @Test func aMacNeverChosenForAsks() {
        let access = MacFolderAccess(defaults: defaults())
        #expect(access.choice(for: "mac-a") == .ask)
        #expect(!access.hasOwnChoice("mac-a"))
        #expect(access.choices.isEmpty)
        #expect(!access.allowsAllMacs)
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
        #expect(access.choice(for: "mac-c") == .ask, "another Mac is not touched")

        let relaunched = MacFolderAccess(defaults: saved)
        #expect(relaunched.choice(for: "mac-a") == .allow)
        #expect(relaunched.choice(for: "mac-b") == .deny)
        #expect(relaunched.choice(for: "mac-c") == .ask)
    }

    /// T45: the first-use note's OK is the Mac's Allow; Don't Allow is a Settings choice only.
    @Test func theNotesOKIsTheMacsAllow() {
        let access = MacFolderAccess(defaults: defaults())
        let browsing = MacFolderBrowsing(access: access)
        browsing.browse(macID: "mac-a", macName: "A")
        #expect(browsing.asking?.macID == "mac-a")
        browsing.acknowledge()
        #expect(access.choice(for: "mac-a") == .allow)
        #expect(browsing.browsing?.macID == "mac-a")
        #expect(access.hasOwnChoice("mac-a"))
        #expect(MacFolderChoice.ask.title == "Default")
    }

    @Test func allowAllMacsCoversOnlyMacsWithoutTheirOwnChoice() {
        let saved = defaults()
        let access = MacFolderAccess(defaults: saved)
        access.setChoice(.deny, for: "mac-b")
        access.setChoice(.ask, for: "mac-c")
        access.setAllowsAllMacs(true)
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
        #expect(saved.object(forKey: MacFolderAccess.allMacsKey) == nil, "off leaves nothing saved")
    }

    @Test func listenersHearEachRealChange() {
        let access = MacFolderAccess(defaults: defaults())
        var heard: [String] = []
        access.onChoiceChanged { macID, choice in heard.append("\(macID ?? "*")=\(choice.rawValue)") }
        access.setChoice(.allow, for: "mac-a")
        access.setChoice(.allow, for: "mac-a")
        access.setChoice(.deny, for: "mac-a")
        access.setAllowsAllMacs(true)
        access.setAllowsAllMacs(true)
        access.setAllowsAllMacs(false)
        #expect(heard == ["mac-a=allow", "mac-a=deny", "*=allow", "*=ask"])
    }

    @Test func anUnknownSavedValueIsDropped() {
        let saved = defaults()
        saved.set(["mac-a": "bogus", "mac-b": "allow", "mac-c": "deny"], forKey: MacFolderAccess.choicesKey)
        let access = MacFolderAccess(defaults: saved)
        #expect(access.choices == ["mac-b": .allow, "mac-c": .deny])
        #expect(access.choice(for: "mac-a") == .ask)
    }

    @Test func removingAMacOrSigningOutForgetsTheChoices() {
        let saved = defaults()
        let access = MacFolderAccess(defaults: saved)
        access.setChoice(.allow, for: "mac-a")
        access.setChoice(.deny, for: "mac-b")
        access.forget(macID: "mac-a")
        #expect(access.choice(for: "mac-a") == .ask, "a Mac paired again asks again")
        #expect(access.choice(for: "mac-b") == .deny)

        access.setAllowsAllMacs(true)
        access.forgetAll()
        #expect(access.choices.isEmpty)
        #expect(!access.allowsAllMacs)
        #expect(saved.object(forKey: MacFolderAccess.choicesKey) == nil)
        #expect(saved.object(forKey: MacFolderAccess.allMacsKey) == nil)
        #expect(MacFolderAccess(defaults: saved).choice(for: "mac-b") == .ask)
    }
}
