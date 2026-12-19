import AppKit
import AVFoundation
import CmuxNextAgentPermissions
import CmuxNextCompat
import CmuxNextSettings

/// Takes the person to a grant after they pressed Continue on the card:
/// the Computer Use window for the grants cmux Remote holds, the System
/// Settings list for Full Disk Access, macOS's one prompt for camera,
/// microphone, automation and an undecided Files & Folders grant (the Files &
/// Folders list once it was refused). Computer use kinds first turn Computer Use
/// on when it is off, so cmux Remote, which needs the grant, runs.
@MainActor
final class SystemPermissionOpener: PermissionSettingsOpening {
    private let setup: ComputerUseSetup
    /// Opens (or brings forward) the Computer Use window.
    private let showComputerUse: @MainActor () -> Void
    private let openURL: @MainActor (URL) -> Void

    init(setup: ComputerUseSetup, showComputerUse: @escaping @MainActor () -> Void,
         openURL: @escaping @MainActor (URL) -> Void = { NSWorkspace.shared.openInBackground($0) }) {
        self.setup = setup
        self.showComputerUse = showComputerUse
        self.openURL = openURL
    }

    /// Whether Continue on `kind` hands the person to the Computer Use window (cmux Remote's
    /// grants, with the drag panel docked to System Settings); the presenter reads this same rule.
    nonisolated static func guidesInWindow(_ kind: PermissionKind) -> Bool {
        kind.heldByComputerUseHelper
    }

    func open(_ kind: PermissionKind, target: String?) {
        if kind.heldByComputerUseHelper, setup.phase == .off { setup.enable() }
        switch kind {
        case .camera, .microphone:
            // task-owner: one macOS prompt; the probe's next read sees the answer.
            Task { _ = await requestCaptureAccess(kind == .camera ? .video : .audio) }
        case .automation:
            guard let target else { return }
            // task-owner: one macOS prompt, off the main actor (the call blocks until the person answers).
            Task { _ = await SystemPermissionAccess().automation(of: target, ask: true) }
        // The window guides both of cmux Remote's grants in order, with the drag panel docked to System Settings.
        case .accessibility, .screenRecording, .computerUse:
            showComputerUse()
        case .fullDiskAccess:
            guard let url = kind.settingsURL else { return }
            openURL(url)
        case .desktopFolder, .documentsFolder, .downloadsFolder, .removableVolumes, .networkVolumes, .iCloudDrive:
            // task-owner: one macOS prompt or one System Settings open; the probe's next read sees the answer.
            Task { await grantFolder(kind) }
        }
    }

    /// ``open(_:target:)``, returning once it is done: for a Files & Folders grant after the
    /// person answered macOS's prompt (Settings > Mobile re-reads then).
    func grant(_ kind: PermissionKind) async {
        guard kind.isFolder else { return open(kind, target: nil) }
        await grantFolder(kind)
    }

    /// An undecided grant: cmux opens the folder, which makes macOS ask once. A refused or
    /// unreadable one, or nothing to open (no external drive mounted): the Files & Folders list.
    private func grantFolder(_ kind: PermissionKind) async {
        let access = SystemPermissionAccess()
        switch await access.folderAccess(kind) {
        case .granted: return
        case .notDetermined: if await access.askForFolder(kind) { return }
        case .denied, .unknown: break
        }
        guard let url = kind.settingsURL else { return }
        openURL(url)
    }
}
