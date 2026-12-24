#if DEBUG
import Foundation
import Testing
@testable import CmuxMobileModel

/// Browse Folders…: the first-use note (inform-only, T45), the grant the phone sends the Mac after
/// its OK (and which trigger it carries), the listings, the standing Allow after a Mac forgot it,
/// and the revokes when the person takes it back in Settings. The Mac side is the mock store's `MockMacFolderHost`,
/// which keeps grants and refuses as hostd does (`folders_tests.rs` tests hostd itself).
@MainActor @Suite(.serialized) struct MacFolderBrowsingTests {
    let mac = "mac-a"

    /// `MacFolderBrowsing` holds its backend weakly (as `WorkspaceCreation` owns both), so each
    /// test keeps the returned backend alive for its whole body.
    func setUp() -> (MacFolderBrowsing, MockWorkspaceCreationBackend, MacFolderAccess) {
        let name = "mac-folder-browsing-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: name)!
        defaults.removePersistentDomain(forName: name)
        let access = MacFolderAccess(defaults: defaults)
        let backend = MockWorkspaceCreationBackend(latency: .zero)
        backend.folderHost.support = .serves
        backend.folderHost.fullDisk = false
        let browsing = MacFolderBrowsing(access: access, backend: backend)
        return (browsing, backend, access)
    }

    /// T99 (Aziz, 2026-12-15: "the default for folder access on ios should be full"): a new phone's
    /// first Browse Folders… opens the folders at once, and the Mac records the up-front Allow.
    @Test func aNewPhoneBrowsesWithoutTheNote() async throws {
        let (browsing, backend, access) = setUp()
        #expect(access.choice(for: mac) == .allow)
        browsing.browse(macID: mac, macName: "Studio")
        #expect(browsing.asking == nil, "no note")
        #expect(browsing.browsing == MacFolderBrowsing.Session(macID: mac, macName: "Studio"))
        let home = try await browsing.open(on: mac, macName: "Studio")
        #expect(home.path == MockMacFolderHost.home)
        #expect(backend.folderHost.grants.map { $0.trigger } == [.allowedUpFront])
        let outside = try await browsing.list("~/Projects/budget-app", on: mac, macName: "Studio")
        #expect(outside.entries.map(\.name) == ["main.py"], "a folder no workspace is in opens")
    }

    /// T45 (Aziz: "Everything should be allowed by default."): T14's first-use alert stays, as a
    /// note, once the person turned Allow All Macs off (T99); its only answer, OK, opens the folders.
    @Test func theFirstBrowseShowsTheNoteAndOKOpensTheBrowser() {
        let (browsing, backend, access) = setUp()
        defer { withExtendedLifetime(backend) {} }
        access.setAllowsAllMacs(false)
        #expect(browsing.offersBrowsing(on: mac))
        browsing.browse(macID: mac, macName: "Studio")
        #expect(browsing.asking == MacFolderBrowsing.Ask(macID: mac, macName: "Studio"))
        #expect(browsing.browsing == nil, "the note shows first")
        browsing.acknowledge()
        #expect(browsing.asking == nil)
        #expect(browsing.browsing == MacFolderBrowsing.Session(macID: mac, macName: "Studio"))
        #expect(access.choice(for: mac) == .allow)

        browsing.browsing = nil
        browsing.browse(macID: mac, macName: "Studio")
        #expect(browsing.asking == nil, "the note shows once per Mac")
        #expect(browsing.browsing != nil)
    }

    /// SwiftUI may clear the alert's binding before its button runs: the button's own note still counts.
    @Test func anOKAfterTheNoteClosedStillCounts() {
        let (browsing, backend, access) = setUp()
        defer { withExtendedLifetime(backend) {} }
        access.setAllowsAllMacs(false)
        browsing.browse(macID: mac, macName: "Studio")
        let shown = browsing.asking
        browsing.asking = nil
        browsing.acknowledge(shown)
        #expect(access.choice(for: mac) == .allow)
        #expect(browsing.browsing?.macID == mac)
    }

    /// Don't Allow is only the person's own choice in Settings > Folders on Macs, never an answer
    /// the note offers; it keeps today's menu and the Mac never hears of a grant.
    @Test func dontAllowChosenInSettingsKeepsTodaysMenu() {
        let (browsing, backend, access) = setUp()
        access.setChoice(.deny, for: mac)
        #expect(!browsing.offersBrowsing(on: mac), "Browse Folders… leaves the menu after Don't Allow")
        browsing.browse(macID: mac, macName: "Studio")
        #expect(browsing.asking == nil && browsing.browsing == nil)
        #expect(backend.folderHost.grants.isEmpty, "the Mac never hears of a grant")
    }

    @Test func noGrantGoesToTheMacBeforeTheNote() async throws {
        let (browsing, backend, access) = setUp()
        access.setAllowsAllMacs(false)
        await #expect(throws: MacFolderError.self) {
            _ = try await browsing.open(on: mac, macName: "Studio")
        }
        #expect(backend.folderHost.grants.isEmpty)
        #expect(backend.folderHost.granted.isEmpty)
    }

    /// T45: credential and settings folders (`~/.ssh`, Library, `.config`) open like any other;
    /// only macOS's own protection (Full Disk Access) still locks.
    @Test func allowSendsTheGrantThenListsHomeWithOnlyMacOSLocks() async throws {
        let (browsing, backend, access) = setUp()
        access.setChoice(.allow, for: mac)
        let home = try await browsing.open(on: mac, macName: "Studio")
        #expect(backend.folderHost.grants.map { $0.trigger } == [.allowedOnIPhone])
        #expect(home.path == MockMacFolderHost.home)
        #expect(home.displayPath == "~")
        #expect(!home.entries.contains { $0.hidden }, "hidden items stay hidden until asked for")
        #expect(home.entries.first { $0.name == "Documents" }?.locked == .privacy)
        #expect(home.entries.first { $0.name == "Library" }?.opens == true)
        #expect(home.entries.first { $0.name == "Developer" }?.opens == true)

        let all = try await browsing.list("~", hidden: true, on: mac, macName: "Studio")
        #expect(all.entries.first { $0.name == ".ssh" }?.opens == true)
        #expect(all.entries.first { $0.name == ".config" }?.opens == true)
        #expect(all.entries.first { $0.name == ".oh-my-zsh" }?.opens == true)
        let ssh = try await browsing.list("~/.ssh", hidden: true, on: mac, macName: "Studio")
        #expect(ssh.entries.map(\.name).contains("config"))
        #expect(backend.folderHost.grants.count == 1, "a granted Mac is not granted again")

        let developer = try await browsing.list(home.path(of: home.entries.first { $0.name == "Developer" }!), on: mac, macName: "Studio")
        #expect(developer.displayPath == "~/Developer")
        #expect(developer.parent == MockMacFolderHost.home)
    }

    @Test func allowingEveryMacSkipsTheAlertAndSaysSoToTheMac() async throws {
        let (browsing, backend, access) = setUp()
        access.setAllowsAllMacs(true)
        browsing.browse(macID: mac, macName: "Studio")
        #expect(browsing.asking == nil)
        #expect(browsing.browsing != nil)
        _ = try await browsing.open(on: mac, macName: "Studio")
        #expect(backend.folderHost.grants.map { $0.trigger } == [.allowedUpFront])
    }

    @Test func aMacThatForgotTheGrantGetsTheStandingAllowAgainOnce() async throws {
        let (browsing, backend, access) = setUp()
        access.setChoice(.allow, for: mac)
        _ = try await browsing.open(on: mac, macName: "Studio")
        backend.folderHost.forgetGrants()
        let listing = try await browsing.list("~/Projects", on: mac, macName: "Studio")
        #expect(listing.entries.map(\.name) == ["budget-app", "photo-sorter"])
        #expect(backend.folderHost.grants.count == 2)
    }

    @Test func aMacsRefusalIsInThePersonsWordsWithTheMacsName() async throws {
        let (browsing, backend, access) = setUp()
        defer { withExtendedLifetime(backend) {} }
        access.setChoice(.allow, for: mac)
        _ = try await browsing.open(on: mac, macName: "Studio")
        do {
            _ = try await browsing.list("~/Documents", on: mac, macName: "Studio")
            Issue.record("Documents opened without Full Disk Access")
        } catch let error as MacFolderError {
            #expect(error.code == "privacy")
            #expect(error.message.contains("Full Disk Access") && error.message.contains("Studio"))
        }
        do {
            _ = try await browsing.list("/Users/aziz/Gone", on: mac, macName: "Studio")
            Issue.record("a missing folder listed")
        } catch let error as MacFolderError {
            #expect(error.code == "not_found")
            #expect(error.message.contains("Studio"))
        }
    }

    @Test func fullDiskAccessOpensProtectedFolders() async throws {
        let (browsing, backend, access) = setUp()
        backend.folderHost.fullDisk = true
        access.setChoice(.allow, for: mac)
        let home = try await browsing.open("~", hidden: true, on: mac, macName: "Studio")
        #expect(home.fullDisk)
        #expect(home.entries.first { $0.name == "Documents" }?.locked == nil)
        #expect(home.entries.allSatisfy { $0.locked == nil })
        let documents = try await browsing.list("~/Documents", on: mac, macName: "Studio")
        #expect(documents.entries.map(\.name).contains("Taxes"))
    }

    @Test func aMacWithItsSwitchOffOrTooOldIsSaidSoAndGetsNoGrant() async throws {
        let (browsing, backend, access) = setUp()
        access.setChoice(.allow, for: mac)
        backend.folderHost.support = .switchedOff
        #expect(browsing.offersBrowsing(on: mac), "the menu offers it and the browser says how to turn it on")
        do {
            _ = try await browsing.open(on: mac, macName: "Studio")
            Issue.record("a Mac with its switch off listed")
        } catch let error as MacFolderError {
            #expect(error.code == "off")
            #expect(error.message.contains("Let iPhones Browse Folders") && error.message.contains("Studio"))
        }
        backend.folderHost.support = .older
        #expect(!browsing.offersBrowsing(on: mac), "an older Mac's menu stays as it was")
        #expect(backend.folderHost.grants.isEmpty)
    }

    @Test func takingAllowBackRevokesOnTheMac() async throws {
        let (browsing, backend, access) = setUp()
        access.setChoice(.allow, for: mac)
        _ = try await browsing.open(on: mac, macName: "Studio")
        #expect(backend.folderHost.granted == [mac])
        access.setChoice(.deny, for: mac)
        await browsing.settleRevokes()
        #expect(backend.folderHost.revokes == [mac])
        #expect(backend.folderHost.granted.isEmpty)
    }

    @Test func endingAllowAllMacsRevokesTheMacsItCovered() async throws {
        let (browsing, backend, access) = setUp()
        browsing.knownMacs = { ["mac-a", "mac-b", "mac-c"] }
        access.setChoice(.allow, for: "mac-b")
        access.setChoice(.deny, for: "mac-c")
        #expect(access.allowsAllMacs, "on by default")
        access.setAllowsAllMacs(false)
        await browsing.settleRevokes()
        #expect(Set(backend.folderHost.revokes) == ["mac-a", "mac-c"], "mac-b keeps its own Allow")
    }

    @Test func theMacsFrameDecodes() throws {
        let json = """
        {"v":1,"path":"/Users/me/code","parent":"/Users/me","home":"/Users/me","full_disk":false,"truncated":true,
         "entries":[{"name":"app","kind":"folder","modified_ms":1796400000000,"hidden":false},
                    {"name":"notes.md","kind":"file","size":42,"hidden":false},
                    {"name":"sock","kind":"fifo"},
                    {"name":"vault","kind":"folder","locked":"quarantine"},
                    {"name":".ssh","kind":"folder","locked":"private"},
                    {"name":"Documents","kind":"folder","locked":"privacy"}]}
        """
        let listing = try JSONDecoder().decode(MacFolderListing.self, from: Data(json.utf8))
        #expect(listing.displayPath == "~/code")
        #expect(listing.truncated)
        #expect(listing.entries.map(\.kind) == [.folder, .file, .other, .folder, .folder, .folder])
        #expect(listing.entries[1].size == 42)
        // T45: another lock word (an older Mac's `private`, a newer one's) locks nothing on the
        // phone; a tap asks the Mac, which answers. macOS's own protection still locks.
        #expect(listing.entries[3].locked == nil && listing.entries[3].opens)
        #expect(listing.entries[4].locked == nil && listing.entries[4].opens)
        #expect(listing.entries[5].locked == .privacy && !listing.entries[5].opens)
        #expect(!listing.entries[2].opens && listing.entries[0].opens)
        #expect(listing.path(of: listing.entries[0]) == "/Users/me/code/app")
        #expect(MacFolderListing.display("/Volumes/x", home: "/Users/me") == "/Volumes/x")
        #expect(MacFolderListing.display("/Users/meow", home: "/Users/me") == "/Users/meow", "a sibling is not home")
    }

    @Test func theMacSaysWhatItServesInItsCapabilities() {
        #expect(MacFolderSupport(capabilities: ["folders-v1", "folders-switch-v1"]) == .serves)
        #expect(MacFolderSupport(capabilities: ["folders-switch-v1"]) == .switchedOff)
        #expect(MacFolderSupport(capabilities: ["site-data-switch-v1"]) == .older)
        #expect(MacFolderSupport(capabilities: nil) == .older)
    }

    /// No Try Again (scripts/cmux-next/check-retry-prompts.py): the browser reads again by itself
    /// while its page is shown. A dropped link or a slow Mac heals quietly (the shared bound before a
    /// line shows); what the person can act on shows at once and clears on a later read.
    @Test func retriesByItselfWithJitteredBackoff() {
        for code in ["offline", "timeout", "error", "protocol"] {
            #expect(MacFolderRetry.isTransient(MacFolderError(code: code, message: "")), "\(code) heals by itself")
        }
        for code in ["off", "not_granted", "privacy", "forbidden", "not_found", "unknown_service", "too_large"] {
            #expect(!MacFolderRetry.isTransient(MacFolderError(code: code, message: "")), "\(code) shows at once")
        }
        // Doubling from 1 s to 30 s; jitter moves each by up to a fifth either way.
        #expect(MacFolderRetry.delay(attempt: 1, jitter: 0.5) == .seconds(1))
        #expect(MacFolderRetry.delay(attempt: 2, jitter: 0.5) == .seconds(2))
        #expect(MacFolderRetry.delay(attempt: 5, jitter: 0.5) == .seconds(16))
        #expect(MacFolderRetry.delay(attempt: 40, jitter: 0.5) == .seconds(30))
        #expect(MacFolderRetry.delay(attempt: 1, jitter: 0) == .milliseconds(800))
        #expect(MacFolderRetry.delay(attempt: 1, jitter: 1) == .milliseconds(1200))
        #expect(MacFolderRetry.delay(attempt: 40, jitter: 1) == .seconds(36))
    }

    /// Search in a folder (Aziz, 2026-12-21): names holding the query, case and accents ignored,
    /// in listing order; a blank query keeps every item.
    @Test func searchNarrowsTheOpenFolder() {
        let names = ["cmux", "Café", "CMUX-next", "notes.md"]
        let listing = MacFolderListing(path: "/Users/a", parent: "/Users", home: "/Users/a", fullDisk: true,
                                       entries: names.map { MacFolderListing.Entry(name: $0, kind: .folder) })
        #expect(listing.matching("cmux").map(\.name) == ["cmux", "CMUX-next"])
        #expect(listing.matching(" cafe ").map(\.name) == ["Café"])
        #expect(listing.matching("  ").count == 4)
        #expect(listing.matching("zzz").isEmpty)
    }
}

#endif
