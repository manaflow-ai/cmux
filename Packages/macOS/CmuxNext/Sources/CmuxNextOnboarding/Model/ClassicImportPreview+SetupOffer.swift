public import CmuxNextCompat
public import CmuxNextDaemon

extension ClassicImportPreview {
    /// The Set Up cmux card's cmux Classic row for this preview: what the dialog says, as the row's facts. Nil
    /// before the person consents to the read (no `counts`): the consent dialog asks, not the row.
    public var setupOffer: FirstRunSetup.ClassicOffer? {
        guard let counts else { return nil }
        let app = switch BuildIdentity(bundleID: bundleID, bundledTag: nil).kind {
        case .release: "cmux"
        case .nightly: "cmux NIGHTLY"
        case .rc: "cmux RC"
        case .staging: "cmux STAGING"
        case .dev, .unbundled: "cmux DEV"
        }
        return FirstRunSetup.ClassicOffer(workspaces: counts.workspaces, app: app, savedAt: savedAt,
                                          running: classicRunning, browserTabs: counts.browserTabs, sshWorkspaces: counts.sshWorkspaces,
                                          agentChats: counts.agentChats)
    }
}
