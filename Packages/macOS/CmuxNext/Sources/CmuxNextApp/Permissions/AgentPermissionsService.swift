import AppKit
import CmuxNextAgentPermissions
import CmuxNextOnboarding

/// Agent permission requests in the App (plans/cmux-next/agent-permissions-DESIGN.md):
/// the request store over the system probe and opener, and the presenter
/// that shows the card. Made on the first request; the composition root
/// for the module.
@MainActor
final class AgentPermissionsService {
    let requests: AgentPermissionRequests
    /// The grant reads `permissions.status` answers from.
    let probe: SystemPermissionProbe
    let opener: SystemPermissionOpener
    /// Settings > Mobile's "Allow Everything Your iPhone Needs" (``PhoneAccessPageRoute``): the phone's Files & Folders grants.
    let phoneAccess: PermissionChecklist
    private let setup: ComputerUseSetup
    private let presenter: PermissionRequestPresenter

    init(services: AppServices) {
        let setup = services.onboarding.computerUseSetup
        self.setup = setup
        let probe = SystemPermissionProbe(setup: setup)
        self.probe = probe
        let opener = SystemPermissionOpener(setup: setup, showComputerUse: { [weak services] in
            services?.onboarding.show(step: .computerUse)
        }, requestHelperGrant: { [weak services] permission in
            // task-owner: one grant request to cmux Remote's helper; the probe's next read sees the answer.
            Task { await services?.cmuxRemote.requestGrant(permission) }
        })
        let requests = AgentPermissionRequests(probe: probe, opener: opener)
        self.opener = opener
        self.requests = requests
        phoneAccess = PermissionChecklist(kinds: PermissionKind.phoneAccess, probe: probe) { [weak opener] kind in if let opener { await SystemPermissionAccess().grantFolder(kind, openSettings: opener.openURL) } }
        // The Computer Use window guides cmux Remote's grants, so the card steps aside after Continue.
        presenter = PermissionRequestPresenter(requests: requests, appURL: { [weak setup] kind in
            kind.heldByComputerUseHelper ? setup?.helperAppURL : Bundle.main.bundleURL
        }, guidedElsewhere: { kind in
            SystemPermissionOpener.guidesInWindow(kind)
        })
        presenter.start()
    }

    /// Whether this build can grant `kind` at all: computer use kinds need an
    /// embedded cmux Remote and must not be turned off by policy.
    func canGrant(_ kind: PermissionKind) -> Bool {
        guard kind.heldByComputerUseHelper else { return true }
        return setup.phase != .unavailable && setup.phase != .disabledByPolicy
    }
}
