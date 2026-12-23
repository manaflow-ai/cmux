import AVFoundation
import CmuxNextCompat
public import Foundation

/// The platform reads and asks the App's probe and opener share for the grants macOS answers
/// directly (Full Disk Access, camera, microphone, automation, Files & Folders). cmux Remote's
/// grants are Computer Use Setup's, so they answer unknown or do nothing here.
extension SystemPermissionAccess {
    /// `kind`'s grant read without prompting: Full Disk Access from the TCC database, camera and
    /// microphone from `AVCaptureDevice`, automation of `target` (unknown without one) without
    /// asking, Files & Folders from TCC's preflight (``FolderAccessCheck``).
    nonisolated public func status(_ kind: PermissionKind, target: String?) async -> PermissionStatus {
        switch kind {
        case .fullDiskAccess:
            return await fullDiskAccess()
        case .camera:
            return capture(AVCaptureDevice.authorizationStatus(for: .video))
        case .microphone:
            return capture(AVCaptureDevice.authorizationStatus(for: .audio))
        case .automation:
            guard let target else { return .unknown }
            return await automation(of: target, ask: false)
        case .desktopFolder, .documentsFolder, .downloadsFolder, .removableVolumes, .networkVolumes, .iCloudDrive:
            return await folderAccess(kind)
        case .accessibility, .screenRecording, .computerUse, .bluetooth:
            return .unknown
        }
    }

    /// macOS's one prompt for `kind` after the person's Continue, returning once it is answered:
    /// camera, microphone, automation of `target` (nothing without one), and an undecided Files &
    /// Folders grant (``grantFolder(_:openSettings:)``). Full Disk Access and cmux Remote's grants
    /// do nothing here (the opener sends those to System Settings or the Computer Use window).
    nonisolated public func ask(_ kind: PermissionKind, target: String?, openSettings: @MainActor (URL) -> Void) async {
        switch kind {
        case .camera, .microphone:
            _ = await requestCaptureAccess(kind == .camera ? .video : .audio)
        case .automation:
            guard let target else { return }
            _ = await automation(of: target, ask: true)
        case .desktopFolder, .documentsFolder, .downloadsFolder, .removableVolumes, .networkVolumes, .iCloudDrive:
            await grantFolder(kind, openSettings: openSettings)
        case .fullDiskAccess, .accessibility, .screenRecording, .computerUse, .bluetooth:
            return
        }
    }

    /// A Files & Folders grant, returning once it is done. Undecided: cmux opens the folder, which
    /// makes macOS ask once. Refused or unreadable, or nothing to open (no external drive
    /// mounted): `openSettings` gets the Files & Folders list.
    nonisolated public func grantFolder(_ kind: PermissionKind, openSettings: @MainActor (URL) -> Void) async {
        switch await folderAccess(kind) {
        case .granted: return
        case .notDetermined: if await askForFolder(kind) { return }
        case .denied, .unknown: break
        }
        guard let url = kind.settingsURL else { return }
        await openSettings(url)
    }
}
