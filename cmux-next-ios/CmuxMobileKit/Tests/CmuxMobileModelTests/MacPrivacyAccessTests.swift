import Foundation
import Testing
@testable import CmuxMobileModel

/// A folder macOS protects on the Mac never makes the phone wait on a click there: the listing says
/// which setting opens it (hostd `locked_kind`, `locked_service`, `grants`), and the phone names the
/// exact one. An older Mac's frames (no such fields) still decode, with the Full Disk Access copy.
@Suite struct MacPrivacyAccessTests {
    @Test func aLockedFolderSaysWhichGrantOpensIt() throws {
        let json = """
        {"v":1,"path":"/Users/you","home":"/Users/you","full_disk":false,"truncated":false,
         "grants":{"desktop":true,"documents":false,"pictures":false},
         "entries":[{"name":"Desktop","kind":"folder"},
                    {"name":"Documents","kind":"folder","locked":"privacy","locked_kind":"documents",
                     "locked_service":"kTCCServiceSystemPolicyDocumentsFolder"},
                    {"name":"Pictures","kind":"folder","locked":"privacy","locked_kind":"pictures"}]}
        """
        let listing = try JSONDecoder().decode(MacFolderListing.self, from: Data(json.utf8))
        #expect(listing.grants == ["desktop": true, "documents": false, "pictures": false])
        #expect(listing.entries[0].privacyAccess == nil)
        #expect(listing.entries[1].lockedKind == "documents")
        #expect(listing.entries[1].lockedService == "kTCCServiceSystemPolicyDocumentsFolder")
        #expect(listing.entries[1].privacyAccess == .filesAndFolders(kind: "documents"))
        #expect(listing.entries[2].privacyAccess == .fullDisk, "no service: only Full Disk Access opens it")
        #expect(!listing.entries[1].opens && !listing.entries[2].opens)
    }

    @Test func anOlderMacsFramesStillDecode() throws {
        let listing = try JSONDecoder().decode(MacFolderListing.self, from: Data("""
        {"v":1,"path":"/Users/you","home":"/Users/you","full_disk":false,"truncated":false,
         "entries":[{"name":"Documents","kind":"folder","locked":"privacy"}]}
        """.utf8))
        #expect(listing.grants.isEmpty)
        #expect(listing.entries[0].lockedKind == nil && listing.entries[0].lockedService == nil)
        #expect(listing.entries[0].privacyAccess == .fullDisk, "an older Mac opens it only with Full Disk Access")

        let old = try JSONDecoder().decode(MacFolderStatus.self, from: Data(#"{"v":1,"granted":true,"home":"/Users/you","full_disk":true}"#.utf8))
        #expect(old.fullDisk && old.grants.isEmpty)
        let new = try JSONDecoder().decode(MacFolderStatus.self, from: Data(#"{"v":1,"granted":true,"home":"/Users/you","full_disk":false,"grants":{"downloads":true}}"#.utf8))
        #expect(new.grants == ["downloads": true])
    }

    @Test func theCopyNamesTheSettingAndTheMac() {
        #expect(MacPrivacyAccess.filesAndFolders(kind: "documents").title(macName: "Studio") == "Allow cmux to access Documents on Studio")
        #expect(MacPrivacyAccess.filesAndFolders(kind: nil).title(macName: "Studio") == "Allow cmux to access this folder on Studio")
        #expect(MacPrivacyAccess.filesAndFolders(kind: "documents").settingsPath
            == "On the Mac: System Settings > Privacy & Security > Files & Folders")
        #expect(MacPrivacyAccess.fullDisk.title(macName: "Studio") == "Give cmux Full Disk Access on Studio")
        #expect(MacPrivacyAccess.fullDisk.settingsPath == "On the Mac: System Settings > Privacy & Security > Full Disk Access")
    }

    /// The same places as acpmux's `data/protected-folders.json`, the home folder read off the path.
    @Test func aPathNamesItsProtectedFolder() {
        #expect(MacPrivacyAccess.folderKind(ofPath: "/Users/you/Documents/notes.md") == "documents")
        #expect(MacPrivacyAccess.folderKind(ofPath: "/Users/you/desktop") == "desktop")
        #expect(MacPrivacyAccess.folderKind(ofPath: "/Users/you/Library/Mobile Documents/x") == "iCloudDrive")
        #expect(MacPrivacyAccess.folderKind(ofPath: "/Users/you/Library/Mail/V10") == "appData")
        #expect(MacPrivacyAccess.folderKind(ofPath: "/Volumes/USB/a") == "volumes")
        #expect(MacPrivacyAccess.folderKind(ofPath: "/net/host/a") == "network")
        #expect(MacPrivacyAccess.folderKind(ofPath: "/Users/you/DocumentsOld/a") == nil, "a sibling is not the folder")
        #expect(MacPrivacyAccess.folderKind(ofPath: "/Users/you/code/a") == nil)
        #expect(MacPrivacyAccess.folderKind(ofPath: "/Users/you") == nil)
        #expect(MacPrivacyAccess.folderKind(ofPath: "~/Documents") == "documents", "Go to Folder's ~ spelling")
        #expect(MacPrivacyAccess.folderKind(ofPath: "~/Library/Messages") == "appData")
        #expect(MacPrivacyAccess.folderKind(ofPath: "~") == nil)
    }

    /// Go to Folder on a protected folder: the Mac's bare `privacy` refusal names the grant from the
    /// path the phone asked for, instead of "can't read" or a Full Disk Access ask the folder doesn't need.
    @Test func aPrivacyRefusalNamesTheGrantFromThePath() {
        let documents = MacFolderError.from(code: "privacy", reason: "", macName: "Studio", path: "~/Documents")
        #expect(documents.message == "Allow cmux to access Documents on Studio. On the Mac: System Settings > Privacy & Security > Files & Folders")
        let mail = MacFolderError.from(code: "privacy", reason: "", macName: "Studio", path: "/Users/you/Library/Mail")
        #expect(mail.message == "Give cmux Full Disk Access on Studio. On the Mac: System Settings > Privacy & Security > Full Disk Access")
        let unnamed = MacFolderError.from(code: "privacy", reason: "", macName: "Studio", path: "/opt/x")
        #expect(unnamed.message.contains("Full Disk Access"), "a folder the path doesn't name keeps today's copy")
        #expect(MacFolderError.from(code: "privacy", reason: "", macName: "Studio").code == "privacy")
        // The page's heading follows the same grant: "Needs Full Disk Access" over a Files & Folders
        // sentence told the person two different things.
        #expect(documents.access == .filesAndFolders(kind: "documents"))
        #expect(mail.access == .fullDisk)
        #expect(unnamed.access == nil)
    }
}
