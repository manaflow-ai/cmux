@testable import CmuxNextAgentPermissions
import Testing

/// Files & Folders grants (Settings > Mobile's "Allow Everything Your iPhone Needs"): the kinds and
/// their wire names, TCC's preflight answers read as statuses without prompting, and the
/// checklist's rows and Allow.
@MainActor @Suite struct FolderAccessTests {
    @Test func thePhoneNeedsTheFilesAndFoldersGrantsInOrder() {
        #expect(PermissionKind.phoneAccess == [.desktopFolder, .documentsFolder, .downloadsFolder, .iCloudDrive, .removableVolumes,
                                               .networkVolumes])
        #expect(PermissionKind.phoneAccess.map(\.rawValue) == ["desktop_folder", "documents_folder", "downloads_folder", "icloud_drive",
                                                               "removable_volumes", "network_volumes"])
        for kind in PermissionKind.phoneAccess {
            #expect(PermissionKind(rawValue: kind.rawValue) == kind)
        }
    }

    @Test func eachFolderKindHasItsTCCServiceAndTheFilesAndFoldersList() {
        let services = PermissionKind.phoneAccess.map(\.tccService)
        #expect(services == ["kTCCServiceSystemPolicyDesktopFolder", "kTCCServiceSystemPolicyDocumentsFolder",
                             "kTCCServiceSystemPolicyDownloadsFolder", "kTCCServiceFileProviderDomain",
                             "kTCCServiceSystemPolicyRemovableVolumes", "kTCCServiceSystemPolicyNetworkVolumes"])
        for kind in PermissionKind.phoneAccess {
            #expect(kind.isFolder)
            #expect(kind.settingsAnchor == "Privacy_FilesAndFolders")
            #expect(kind.settingsURL?.absoluteString == "x-apple.systempreferences:com.apple.preference.security?Privacy_FilesAndFolders")
            #expect(!kind.usesDragHelper)
            #expect(!kind.heldByComputerUseHelper)
        }
        for kind in PermissionKind.allCases where !PermissionKind.phoneAccess.contains(kind) {
            #expect(kind.tccService == nil)
            #expect(!kind.isFolder)
        }
    }

    @Test(arguments: [(Int32(0), PermissionStatus.granted), (1, .denied), (2, .notDetermined), (3, .unknown), (-1, .unknown)])
    func preflightAnswersReadAsStatuses(_ raw: Int32, _ status: PermissionStatus) {
        let check = FolderAccessCheck(preflight: { $0 == "kTCCServiceSystemPolicyDownloadsFolder" ? raw : nil })
        #expect(check.status(.downloadsFolder) == status)
    }

    @Test func aMissingPreflightReadsUnknown() {
        #expect(FolderAccessCheck(preflight: { _ in nil }).status(.desktopFolder) == .unknown)
    }

    @Test func aKindThatIsNotAFolderNeverAsksTCC() {
        let check = FolderAccessCheck(preflight: { _ in 0 })
        #expect(check.status(.camera) == .unknown)
        #expect(check.status(.fullDiskAccess) == .unknown)
    }

    @Test func rowsOfferAllowWhileUndecidedAndSystemSettingsOnceRefused() async {
        let probe = MockPermissionProbe([.desktopFolder: .granted, .documentsFolder: .notDetermined, .downloadsFolder: .denied])
        let checklist = PermissionChecklist(kinds: [.desktopFolder, .documentsFolder, .downloadsFolder, .networkVolumes], probe: probe,
                                            grant: { _ in })
        // Not read yet: every row says to check System Settings.
        #expect(checklist.rows.map(\.status) == [.unknown, .unknown, .unknown, .unknown])
        await checklist.refresh()
        let rows = checklist.rows
        #expect(rows.map(\.kind) == [.desktopFolder, .documentsFolder, .downloadsFolder, .networkVolumes])
        #expect(rows.map(\.status) == [.granted, .notDetermined, .denied, .notDetermined])
        #expect(rows.map(\.action) == [nil, .ask, .openSettings, .ask])
        #expect(rows[0].actionTitle == nil)
        #expect(rows.allSatisfy { !$0.title.isEmpty && !$0.detail.isEmpty && !$0.statusText.isEmpty })
        #expect(!checklist.title.isEmpty)
    }

    @Test func allowRunsTheGrantThenReReads() async {
        let probe = MockPermissionProbe([.documentsFolder: .notDetermined])
        let granted = GrantLog()
        let checklist = PermissionChecklist(kinds: [.documentsFolder], probe: probe, grant: { kind in
            granted.kinds.append(kind)
            probe.set(kind, .granted) // the person answered macOS's prompt
        })
        await checklist.grant(.documentsFolder)
        #expect(granted.kinds == [.documentsFolder])
        #expect(checklist.statuses[.documentsFolder] == .granted)
        #expect(checklist.rows.first?.action == nil)
    }

    @Test func aKindTheListDoesNotHoldIsIgnored() async {
        let granted = GrantLog()
        let checklist = PermissionChecklist(kinds: [.desktopFolder], probe: MockPermissionProbe(), grant: { granted.kinds.append($0) })
        await checklist.grant(.camera)
        #expect(granted.kinds.isEmpty)
    }
}

@MainActor
private final class GrantLog {
    var kinds: [PermissionKind] = []
}
