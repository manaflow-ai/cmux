import CmuxNextCloud
public import CmuxNextDaemon
public import Foundation

/// User-facing Cloud text. Keys live in Resources/Cloud.xcstrings (en, ja).
public enum CloudStrings {
    nonisolated public static var localBackend: String {
        String(localized: "cloud.unavailable.localBackend", defaultValue: "This build has no Cloud backend. Rebuild it with ./scripts/reload.sh --tag <tag> --direct-backend.", table: "Cloud", bundle: .localizedModule)
    }
    public static var noClient: String { String(localized: "cloud.unavailable.noClient", defaultValue: "The bundled cmux-tui client is missing, so Cloud machines cannot connect. Reinstall cmux from cmux.com/download, or rebuild a local build with cmux-tui bundled.", table: "Cloud", bundle: .localizedModule) }
    /// The name a new Cloud machine gets when the person typed none (``CloudMachine/defaultName(taken:base:numbered:)``),
    /// so the sidebar and menus never title it by its raw id.
    nonisolated public static var defaultMachineName: String { String(localized: "cloud.machine.defaultName", defaultValue: "Cloud Machine", table: "Cloud", bundle: .localizedModule) }
    /// The default name when ``defaultMachineName`` is taken: "Cloud Machine 2".
    nonisolated public static func defaultMachineName(numbered number: Int) -> String {
        String(format: String(localized: "cloud.machine.defaultNameNumbered", defaultValue: "Cloud Machine %lld", table: "Cloud", bundle: .localizedModule), number)
    }
    /// A Cloud start's refusal as its card says it: the stable code for bridge callers, but actionable copy for a signed-out first send.
    nonisolated public static func startRefusal(_ code: String) -> String { code == "not_signed_in" ? signInFirst : code }
    nonisolated public static var signInFirst: String { String(localized: "cloud.failed.signInFirst", defaultValue: "Sign in to use Cloud machines: run Sign In from the command palette, or `cmux cloud sign-in`.", table: "Cloud", bundle: .localizedModule) }
    /// The Cloud toggle (#26062) is on, but this New Workspace opened on this Mac; `reason` says why.
    public static func newWorkspaceOpenedHere(_ reason: String) -> String {
        String(format: String(localized: "cloud.newWorkspace.openedHere", defaultValue: "This workspace opened on this Mac, not in Cloud. %@", table: "Cloud", bundle: .localizedModule), reason)
    }
    /// Why: no window was open to show a new Cloud machine's progress (Cmd-N with every window closed).
    public static var newWorkspaceNoWindow: String { String(localized: "cloud.newWorkspace.noWindow", defaultValue: "New workspaces start in Cloud from an open window, where the new machine's progress shows.", table: "Cloud", bundle: .localizedModule) }
    /// Under a signed-out Cloud action in the command palette and context menus: running it signs in first, then the action runs.
    nonisolated public static var signInToContinue: String { String(localized: "cloud.signIn.toContinue", defaultValue: "Sign in to use Cloud machines: choose it to sign in, then it runs.", table: "Cloud", bundle: .localizedModule) }
    /// The toast when the account's session ended on its own (revoked or expired), not by a sign-out (I29).
    public static var signedOut: String { String(localized: "cloud.signedOut.message", defaultValue: "cmux is signed out. Sign in to use Cloud and your iPhone.", table: "Cloud", bundle: .localizedModule) }
    /// The signed-out toast's button: starts sign-in.
    public static var signedOutSignIn: String { String(localized: "cloud.signedOut.signIn", defaultValue: "Sign In", table: "Cloud", bundle: .localizedModule) }
    public static var noMachine: String { String(localized: "cloud.failed.noMachine", defaultValue: "No Cloud machine is selected. Right-click a machine or pass --target machine:<id>; `cmux cloud list-machines` lists ids.", table: "Cloud", bundle: .localizedModule) }
    /// Why a Cloud machine needs an update, for its sidebar header and the
    /// Cloud diagnostics: the build it runs and what an update turns on.
    public static func compatibility(_ compat: DaemonCompatibility) -> String {
        switch compat.level {
        case .current: return ""
        // The missing capability ids stay in the Cloud diagnostics JSON
        // (`missing_features`); the text never shows them.
        case .limited:
            return String(format: String(localized: "cloud.compat.limitedUpdate", defaultValue: "This machine runs an older cmux (%@). Update it to turn on every feature of this app.", table: "Cloud", bundle: .localizedModule),
                          compat.versionLabel)
        case .incompatible:
            return String(localized: "cloud.compat.incompatibleUpdate", defaultValue: "This machine runs a version of cmux this app can't use. Update the machine to connect.", table: "Cloud", bundle: .localizedModule)
        }
    }
    /// A Cloud machine's link ended; v1 does not reconnect by itself.
    public static var linkDisconnected: String { String(localized: "cloud.link.disconnected", defaultValue: "Disconnected from the Cloud machine. Click Connect to connect again.", table: "Cloud", bundle: .localizedModule) }
    /// The same, with why the link ended (the link's own words), so a dropped link is never a guess.
    public static func linkDisconnected(because reason: String) -> String {
        String(format: String(localized: "cloud.link.disconnectedBecause", defaultValue: "Disconnected from the Cloud machine (%@). Click Connect to connect again.", table: "Cloud", bundle: .localizedModule), reason)
    }
    /// The app could not start or reach this Mac's connection helper.
    public static var linkHelperNotRunning: String { String(localized: "cloud.link.helperNotRunning", defaultValue: "The Cloud connection helper is not running on this Mac. Click Connect to start it.", table: "Cloud", bundle: .localizedModule) }
    public static var linkRevoked: String { String(localized: "cloud.link.revoked", defaultValue: "Access to this Cloud machine was revoked. Click Connect to connect again.", table: "Cloud", bundle: .localizedModule) }
    /// The toast after a person closes a workspace on a Cloud machine. Closing one workspace leaves
    /// the machine in whatever state it is in (others may still run on it), so the copy names no
    /// state; it adds the day the server deletes it if it stays paused (cmux-platform `evict_at`).
    public static func closeKeepsMachine(until date: Date?) -> String {
        guard let date else {
            return String(localized: "cloud.workspace.closeKeepsMachine", defaultValue: "The Cloud machine is kept. It pauses when idle, and you can resume it from the sidebar.", table: "Cloud", bundle: .localizedModule)
        }
        return String(format: String(localized: "cloud.workspace.closeKeepsMachineUntil", defaultValue: "The Cloud machine is kept. It pauses when idle, and you can resume it from the sidebar. If it stays paused, it is deleted on %@.", table: "Cloud", bundle: .localizedModule),
                      date.formatted(date: .abbreviated, time: .omitted))
    }
    /// Close Workspace on the last row of a window for a machine that is not connected (a paused Cloud VM): nothing closes until it connects.
    public static func closeNotConnected(_ machine: String) -> String { String(format: String(localized: "cloud.workspace.closeNotConnected", defaultValue: "%@ is not connected. Resume or reconnect it to close its workspace.", table: "Cloud", bundle: .localizedModule), machine) }
    public static func linkFailed(_ detail: String) -> String {
        String(format: String(localized: "cloud.link.failed", defaultValue: "Could not connect to the Cloud machine (%@). Click Connect to try again.", table: "Cloud", bundle: .localizedModule), detail)
    }
    /// ``linkFailed(_:)`` when the failure carried only a code: the sentence without a detail.
    public static var linkFailedNoDetail: String { String(localized: "cloud.link.failedNoDetail", defaultValue: "Could not connect to the Cloud machine. Click Connect to try again.", table: "Cloud", bundle: .localizedModule) }
    public static var notConnected: String { String(localized: "cloud.failed.notConnected", defaultValue: "The Cloud machine is not connected yet. Wait for it to connect; if it is paused, run `cmux cloud resume-machine --target machine:<id>`.", table: "Cloud", bundle: .localizedModule) }
    public static var commandRequired: String { String(localized: "cloud.failed.commandRequired", defaultValue: "Pass the command to run on the Cloud machine with --command \"<command>\".", table: "Cloud", bundle: .localizedModule) }
    /// A creation's Retry when this Mac's install now bills another team than its first send (cmuxterm-hq#4709).
    // retry-prompt-ok: creating a Cloud machine is billed to a team
    nonisolated public static var createRetryOtherTeam: String { String(localized: "cloud.failed.createRetryOtherTeam", defaultValue: "This machine was requested in another team. Switch back to that team to retry it, or dismiss it and create a new one.", table: "Cloud", bundle: .localizedModule) }
    public static var alreadySignedIn: String { String(localized: "cloud.failed.alreadySignedIn", defaultValue: "Already signed in. To switch accounts, run `cmux cloud sign-out`, then sign in again.", table: "Cloud", bundle: .localizedModule) }
    /// Team Picker's `team` names no team of this account.
    public static func noSuchTeam(_ team: String) -> String {
        String(format: String(localized: "cloud.failed.noSuchTeam", defaultValue: "No team named “%@” in this account.", table: "Cloud", bundle: .localizedModule), team)
    }
    /// A team list's second line for the person's own team, when no email is known.
    public static var teamKindPersonal: String { String(localized: "cloud.team.kind.personal", defaultValue: "Personal", table: "Cloud", bundle: .localizedModule) }
    /// A team list's second line for a team shared with other people.
    public static var teamKindTeam: String { String(localized: "cloud.team.kind.team", defaultValue: "Team", table: "Cloud", bundle: .localizedModule) }
    /// A team's plan on a team list's second line ("Pro plan"); `plan` is the plan's name.
    public static func teamPlan(_ plan: String) -> String {
        String(format: String(localized: "cloud.team.plan", defaultValue: "%@ plan", table: "Cloud", bundle: .localizedModule), plan)
    }
    public static var noTeams: String { String(localized: "cloud.failed.noTeams", defaultValue: "This account has no teams.", table: "Cloud", bundle: .localizedModule) }
    public static var invalidPort: String { String(localized: "cloud.failed.invalidPort", defaultValue: "Port must be between 1 and 65535.", table: "Cloud", bundle: .localizedModule) }
    public static var noAddress: String { String(localized: "cloud.failed.noAddress", defaultValue: "The machine has no private address yet. Check its state with `cmux cloud machine-status --target machine:<id>`; if it is paused, run `cmux cloud resume-machine --target machine:<id>` first.", table: "Cloud", bundle: .localizedModule) }
    public static var killMachineTitle: String { String(localized: "cloud.prompt.killMachine", defaultValue: "Kill this Cloud machine?", table: "Cloud", bundle: .localizedModule) }
    public static var killMachineBody: String { String(localized: "cloud.prompt.killMachineBody", defaultValue: "The machine and every terminal on it are deleted. This cannot be undone.", table: "Cloud", bundle: .localizedModule) }
    public static var kill: String { String(localized: "cloud.button.kill", defaultValue: "Kill Machine", table: "Cloud", bundle: .localizedModule) }
    public static var deleteSnapshotTitle: String { String(localized: "cloud.prompt.deleteSnapshot", defaultValue: "Delete this Cloud snapshot?", table: "Cloud", bundle: .localizedModule) }
    public static var deleteSnapshotBody: String { String(localized: "cloud.prompt.deleteSnapshotBody", defaultValue: "The snapshot is permanently deleted. This cannot be undone.", table: "Cloud", bundle: .localizedModule) }
    public static var deleteSnapshot: String { String(localized: "cloud.button.deleteSnapshot", defaultValue: "Delete Snapshot", table: "Cloud", bundle: .localizedModule) }
    /// The native confirmation of a Cloud machine create (cx-t2rz).
    public static var createConfirmTitle: String { String(localized: "cloud.create.confirm.title", defaultValue: "Create a Cloud machine?", table: "Cloud", bundle: .localizedModule) }
    /// The sidebar card of an agent's or a script's create (``createConfirmTitle`` above it).
    public static var createRequestDetail: String {
        String(localized: "cloud.create.request.detail", defaultValue: "Asked by an agent or a script. It counts against your Cloud plan.", table: "Cloud", bundle: .localizedModule)
    }
    public static var createConfirmApproval: String {
        String(localized: "cloud.create.confirm.approval", defaultValue: "The machine counts against your Cloud plan. Click Create to approve it.", table: "Cloud", bundle: .localizedModule)
    }
    public static var upgradeTitle: String { String(localized: "cloud.upgrade.title", defaultValue: "Cloud machines need a paid plan", table: "Cloud", bundle: .localizedModule) }
    public static func upgradeDetail(_ reason: CloudUpgradeReason) -> String {
        switch reason {
        case .freePlan, .server:
            String(localized: "cloud.upgrade.detail.free", defaultValue: "Your plan has no Cloud machines. Go is $10 a month and includes machines; Pro is $50 a month.", table: "Cloud", bundle: .localizedModule)
        case .atLimit, .pool:
            String(localized: "cloud.upgrade.detail.limit", defaultValue: "All the running Cloud machines your plan allows are in use. Upgrade (Pro is $50 a month) or delete one.", table: "Cloud", bundle: .localizedModule)
        }
    }
    public static var upgradeButton: String { String(localized: "cloud.upgrade.button", defaultValue: "Upgrade", table: "Cloud", bundle: .localizedModule) }
    public static var notNow: String { String(localized: "cloud.upgrade.notNow", defaultValue: "Not now", table: "Cloud", bundle: .localizedModule) }
    nonisolated public static var upgradeRequired: String {
        String(localized: "cloud.upgrade.required", defaultValue: "No Cloud machine was created: your plan needs an upgrade. See cmux.com/pricing.", table: "Cloud", bundle: .localizedModule)
    }
    public static var createConfirmButton: String { String(localized: "cloud.create.confirm.button", defaultValue: "Create", table: "Cloud", bundle: .localizedModule) }
    /// The create card's switch: creates the machine and stops asking (`cloud.agentsStartWithoutAsking` back on).
    public static var createStopAsking: String { String(localized: "cloud.create.request.stopAsking", defaultValue: "Don't Ask Again", table: "Cloud", bundle: .localizedModule) }
    nonisolated public static var createStillPending: String {
        // retry-prompt-ok: creating a Cloud machine is billed; it waits for the person's approval
        String(localized: "cloud.create.stillPending", defaultValue: "The machine still waits for approval. Try again in a minute.", table: "Cloud", bundle: .localizedModule)
    }
    public static func createConfirmSize(cpu: Int, memoryGB: Int, diskGB: Int) -> String {
        String(format: String(localized: "cloud.create.confirm.size", defaultValue: "Size: %1$d vCPU, %2$d GB memory, %3$d GB disk", table: "Cloud", bundle: .localizedModule),
               cpu, memoryGB, diskGB)
    }
    public static func createConfirmName(_ name: String) -> String {
        String(format: String(localized: "cloud.create.confirm.name", defaultValue: "Name: %@", table: "Cloud", bundle: .localizedModule), name)
    }
    nonisolated public static var createApprovalMismatch: String {
        String(localized: "cloud.create.approvalMismatch", defaultValue: "The approval request does not match the machine you confirmed, so cmux did not approve it.", table: "Cloud", bundle: .localizedModule)
    }
    nonisolated public static var createApproveInFeed: String {
        // retry-prompt-ok: creating a Cloud machine is billed; it waits for the person's approval
        String(localized: "cloud.create.approveInFeed", defaultValue: "Approve this machine in your cmux feed, then try again.", table: "Cloud", bundle: .localizedModule)
    }
    public static var cancel: String { String(localized: "cloud.button.cancel", defaultValue: "Cancel", table: "Cloud", bundle: .localizedModule) }
    /// A result toast: "<title>: <first line>".
    public static func result(_ title: String, _ summary: String) -> String {
        String(format: String(localized: "cloud.toast.result", defaultValue: "%1$@: %2$@", table: "Cloud", bundle: .localizedModule), title, summary)
    }
    public static var copy: String { String(localized: "cloud.button.copy", defaultValue: "Copy", table: "Cloud", bundle: .localizedModule) }
    public static var statusTitle: String { String(localized: "cloud.result.statusTitle", defaultValue: "Machine Status", table: "Cloud", bundle: .localizedModule) }
    public static var portsTitle: String { String(localized: "cloud.result.portsTitle", defaultValue: "Listening Ports", table: "Cloud", bundle: .localizedModule) }
    public static var toolsTitle: String { String(localized: "cloud.result.toolsTitle", defaultValue: "Machine Tools", table: "Cloud", bundle: .localizedModule) }
    public static var handoffTitle: String { String(localized: "cloud.result.handoffTitle", defaultValue: "Machine Handoff", table: "Cloud", bundle: .localizedModule) }
    public static var noPorts: String { String(localized: "cloud.result.noPorts", defaultValue: "No TCP ports are listening on this machine.", table: "Cloud", bundle: .localizedModule) }
    public static var diagnosticsTitle: String { String(localized: "cloud.result.diagnosticsTitle", defaultValue: "Cloud Diagnostics", table: "Cloud", bundle: .localizedModule) }
    public static var copyDetails: String { String(localized: "cloud.button.copyDetails", defaultValue: "Copy details", table: "Cloud", bundle: .localizedModule) }
    /// The Cloud diagnostics summary when nothing needs the person (the account's email).
    public static func diagnosticsAllWell(_ account: String) -> String {
        String(format: String(localized: "cloud.result.diagnosticsAllWell", defaultValue: "Signed in as %@. No Cloud problems found.", table: "Cloud", bundle: .localizedModule), account)
    }
    public static var snapshotTitle: String { String(localized: "cloud.result.snapshotTitle", defaultValue: "Snapshot Created", table: "Cloud", bundle: .localizedModule) }
    public static var templateTitle: String { String(localized: "cloud.result.templateTitle", defaultValue: "Template Created", table: "Cloud", bundle: .localizedModule) }
    public static var failedTitle: String { String(localized: "cloud.result.failedTitle", defaultValue: "Cloud Action Failed", table: "Cloud", bundle: .localizedModule) }

    public static var snapshotRequired: String { String(localized: "cloud.failed.snapshotRequired", defaultValue: "Pass the snapshot id with --snapshot <id>.", table: "Cloud", bundle: .localizedModule) }

    public static var filePathRequired: String { String(localized: "cloud.failed.filePathRequired", defaultValue: "Pass an absolute Cloud file path without '..'.", table: "Cloud", bundle: .localizedModule) }
    public static var fileContentsRequired: String { String(localized: "cloud.failed.fileContentsRequired", defaultValue: "Pass the file's contents with --contents \"<text>\".", table: "Cloud", bundle: .localizedModule) }
    public static var publicKeyRequired: String { String(localized: "cloud.failed.publicKeyRequired", defaultValue: "Pass an Ed25519 SSH public key with --public-key \"$(cat ~/.ssh/id_ed25519.pub)\".", table: "Cloud", bundle: .localizedModule) }
    /// A Cloud tunnel attach, detach or key rotation this Mac's agent daemon did not take.
    // retry-prompt-ok: a Cloud tunnel change the person asked for; starting the agent daemon is their step
    public static var tunnelDaemonUnavailable: String { String(localized: "cloud.failed.tunnelDaemonUnavailable", defaultValue: "This Mac's agent daemon did not take the Cloud tunnel change. Open an agent chat to start it, then try again.", table: "Cloud", bundle: .localizedModule) }
    public static var filesTitle: String { String(localized: "cloud.result.filesTitle", defaultValue: "Cloud Files", table: "Cloud", bundle: .localizedModule) }
    public static var fileContentsTitle: String { String(localized: "cloud.result.fileContentsTitle", defaultValue: "Cloud File Contents", table: "Cloud", bundle: .localizedModule) }
    public static var fileStatTitle: String { String(localized: "cloud.result.fileStatTitle", defaultValue: "Cloud File Details", table: "Cloud", bundle: .localizedModule) }
    public static var scpTitle: String { String(localized: "cloud.result.scpTitle", defaultValue: "Cloud File Transfer", table: "Cloud", bundle: .localizedModule) }
    public static var networkTitle: String { String(localized: "cloud.result.networkTitle", defaultValue: "Cloud Networks", table: "Cloud", bundle: .localizedModule) }
    public static var removeFileTitle: String { String(localized: "cloud.prompt.removeFile", defaultValue: "Remove this Cloud file?", table: "Cloud", bundle: .localizedModule) }
    public static var removeFileBody: String { String(localized: "cloud.prompt.removeFileBody", defaultValue: "The selected file or directory is permanently removed.", table: "Cloud", bundle: .localizedModule) }
    public static var removeFile: String { String(localized: "cloud.button.removeFile", defaultValue: "Remove", table: "Cloud", bundle: .localizedModule) }
    public static var deleteFirewallRuleTitle: String { String(localized: "cloud.prompt.deleteFirewallRule", defaultValue: "Delete Cloud Firewall Rule?", table: "Cloud", bundle: .localizedModule) }
    public static var deleteFirewallRuleBody: String { String(localized: "cloud.prompt.deleteFirewallRuleBody", defaultValue: "This permanently removes the selected firewall rule.", table: "Cloud", bundle: .localizedModule) }
    public static var deleteFirewallRule: String { String(localized: "cloud.button.deleteFirewallRule", defaultValue: "Delete", table: "Cloud", bundle: .localizedModule) }

    /// `cloud resize-machine` with neither `--size` nor `--disk`, or a `--disk` that is not a positive whole number.
    public static func resizeNeedsSizeOrDisk(_ sizes: String) -> String {
        String(format: String(localized: "cloud.failed.resizeNeedsSizeOrDisk", defaultValue: "Pass --size (%@), --disk with a whole number of GiB (4 GiB steps, up to 256, grow-only), or both.", table: "Cloud", bundle: .localizedModule), sizes)
    }

    public static func sizeMustBeOneOf(_ list: String) -> String {
        String(format: String(localized: "cloud.failed.sizeMustBeOneOf", defaultValue: "Size must be one of: %@.", table: "Cloud", bundle: .localizedModule), list)
    }

    public static func templateBody(_ id: String) -> String {
        String(format: String(localized: "cloud.result.templateBody", defaultValue: "Template %@ is being saved. Once it is ready, start a machine from it with Restore Cloud Machine.", table: "Cloud", bundle: .localizedModule), id)
    }

    public static func snapshotBody(_ id: String) -> String {
        String(format: String(localized: "cloud.result.snapshotBody", defaultValue: "Snapshot %@ is being taken. Once it is ready, restore it with Restore Cloud Machine.", table: "Cloud", bundle: .localizedModule), id)
    }
}

/// Why a Cloud create needs a plan upgrade (the upgrade card's text).
public nonisolated enum CloudUpgradeReason: Equatable, Sendable {
    case freePlan, server
    case atLimit(Int)
    /// The classic link's 402 for the plan's shared vCPU and memory pool, which counts only running machines.
    case pool
}

public extension CloudStrings {
    /// A Keychain call on one of cmux's own items that Rust's deadline ended (cmux-cloud-config `keychain`), as the
    /// local ``KeychainTimedOut`` or as the credential relay's refusal back through the Cloud app server (its
    /// `details.keychain`): the item as Keychain Access lists it, the seconds waited and the next step. Nil for any
    /// other error.
    nonisolated static func keychainTimedOut(_ error: any Error) -> String? {
        let stall = (error as? KeychainTimedOut)?.stall ?? (error as? CloudAppOpFailure).flatMap { KeychainStall(details: $0.details) }
        guard let stall else { return nil }
        // retry-prompt-ok: unlocking the Keychain or allowing access is the person's decision
        return String(format: String(localized: "cloud.error.keychainTimedOut",
                                     defaultValue: "The Keychain didn't answer for \"%1$@\" (account %2$@) within %3$lld s. Unlock it or allow cmux access, then try again.",
                                     table: "Cloud", bundle: .localizedModule),
                      stall.service, stall.account, Int64(stall.seconds))
    }
}
