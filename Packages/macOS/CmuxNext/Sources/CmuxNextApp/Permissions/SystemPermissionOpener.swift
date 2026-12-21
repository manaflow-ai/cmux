import AppKit
import CmuxNextAgentPermissions
import CmuxNextCompat
import CmuxNextSettings

/// Takes the person to a grant after they pressed Continue on the card:
/// the Computer Use window for the grants cmux Remote holds, the System
/// Settings list for Full Disk Access, macOS's one prompt for the rest
/// (``SystemPermissionAccess/ask(_:target:openSettings:)``). Computer use kinds
/// first turn Computer Use on when it is off, so cmux Remote, which needs the grant, runs.
@MainActor
final class SystemPermissionOpener: PermissionSettingsOpening {
    private let setup: ComputerUseSetup
    /// Opens (or brings forward) the Computer Use window.
    private let showComputerUse: @MainActor () -> Void
    let openURL: @MainActor (URL) -> Void
    /// Asks the Computer Use helper for one of its grants by its wire name (cmux Remote's `request`).
    private let requestHelperGrant: @MainActor (String) -> Void

    init(setup: ComputerUseSetup, showComputerUse: @escaping @MainActor () -> Void,
         openURL: @escaping @MainActor (URL) -> Void = { NSWorkspace.shared.openInBackground($0) },
         requestHelperGrant: @escaping @MainActor (String) -> Void = { _ in }) {
        self.setup = setup
        self.showComputerUse = showComputerUse
        self.openURL = openURL
        self.requestHelperGrant = requestHelperGrant
    }

    /// Whether Continue on `kind` hands the person to the Computer Use window (cmux Remote's
    /// grants, with the drag panel docked to System Settings); the presenter reads this same rule.
    nonisolated static func guidesInWindow(_ kind: PermissionKind) -> Bool {
        kind.heldByComputerUseHelper && kind != .bluetooth
    }

    func open(_ kind: PermissionKind, target: String?) {
        if kind.heldByComputerUseHelper, setup.phase == .off { setup.enable() }
        switch kind {
        case .camera, .microphone, .automation, .desktopFolder, .documentsFolder, .downloadsFolder, .removableVolumes, .networkVolumes, .iCloudDrive:
            // task-owner: one macOS prompt (a refused folder: one System Settings open); the probe's next read sees the answer.
            Task { await SystemPermissionAccess().ask(kind, target: target, openSettings: openURL) }
        // The window guides both of cmux Remote's grants in order, with the drag panel docked to System Settings.
        case .accessibility, .screenRecording, .computerUse:
            showComputerUse()
        // macOS asks the helper once, the first time it uses Bluetooth (its grant request,
        // `requestGrant("bluetooth")`); the list shows where to turn it back on.
        case .bluetooth:
            requestHelperGrant("bluetooth")
            guard let url = kind.settingsURL else { return }
            openURL(url)
        case .fullDiskAccess:
            guard let url = kind.settingsURL else { return }
            openURL(url)
        }
    }
}
