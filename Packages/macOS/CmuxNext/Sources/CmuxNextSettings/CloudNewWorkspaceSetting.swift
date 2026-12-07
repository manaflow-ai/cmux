/// The Cloud toggle (#26062) in cmux.json: where a person's new workspace runs, and what it starts with.
///
/// ```jsonc
/// "cloud": { "newWorkspacesInCloud": true, "newWorkspaceFolder": "inherit" }
/// ```
///
/// `newWorkspacesInCloud` (off by default): on, a person's New Workspace (Cmd-N, the sidebar's +)
/// gets its own new Cloud machine instead of a workspace on this Mac. `newWorkspaceFolder`:
/// `inherit` (default) copies the folder the person works in (its git working copy) to that machine
/// and opens the workspace there; `empty` starts in the machine's empty work folder. Both are
/// listed in Settings > Machines and in the palette's Toggle Setting.
public nonisolated struct CloudNewWorkspaceSetting: Sendable {
    public init() {}

    /// Whether a person's new workspace goes to a new Cloud machine; a missing or non-boolean value is off.
    public func inCloud(in root: JSONValue) -> Bool {
        root.value(at: Self.inCloudPath)?.boolValue ?? Self.inCloudDefault
    }

    /// Whether AutoCloud is on (`cloud.autoCloud`, Settings > Machines); a missing or non-boolean value is off.
    /// AutoCloud is gated behind `labs.autoCloud` until launch: with that flag off, `cloud.autoCloud` reads as off.
    public func autoCloud(in root: JSONValue) -> Bool {
        CmuxConfigSnapshot.autoCloudLab(in: root) && (root.value(at: Self.autoCloudPath)?.boolValue ?? Self.autoCloudDefault)
    }

    /// Whether a Cloud chat saves a whole-machine checkpoint between turns (`cloud.turnCheckpoints`);
    /// a missing or non-boolean value is off.
    public func turnCheckpoints(in root: JSONValue) -> Bool {
        root.value(at: Self.turnCheckpointsPath)?.boolValue ?? Self.turnCheckpointsDefault
    }

    /// Whether a Cloud start carries this Mac's GitHub CLI (`gh`) login to the person's own machine: off by default
    /// (opt-in), so only an explicit `true` in the person's own settings file (not overridden to `false` by an
    /// administrator's policy) enables it. The cmux GitHub App is always tried first, and a policy's `true` never
    /// reaches `effective` (cmux-config `limit_github_login_policy`).
    public func useMyGitHubLogin(personal: JSONValue, effective: JSONValue) -> Bool {
        personal.value(at: Self.useMyGitHubLoginPath)?.boolValue == true
            && effective.value(at: Self.useMyGitHubLoginPath)?.boolValue == true
    }

    @MainActor public static func useMyGitHubLogin(_ settings: SettingsController?) -> Bool {
        guard let settings else { return false }
        return Self().useMyGitHubLogin(personal: settings.fileRoot, effective: settings.snapshot.root)
    }

    /// Whether an administrator's policy, not the person, turned Use my GitHub login off: the person's file did not
    /// explicitly set it to `false` and `effective` says `false`. RFD 0241 tells the two apart (`policy_off` versus
    /// `off`): both remove a carried login, and Settings names which one did.
    public func useMyGitHubLoginPolicyOff(personal: JSONValue, effective: JSONValue) -> Bool {
        personal.value(at: Self.useMyGitHubLoginPath)?.boolValue != false
            && effective.value(at: Self.useMyGitHubLoginPath)?.boolValue == false
    }

    @MainActor public static func useMyGitHubLoginPolicyOff(_ settings: SettingsController?) -> Bool {
        guard let settings else { return false }
        return Self().useMyGitHubLoginPolicyOff(personal: settings.fileRoot, effective: settings.snapshot.root)
    }

    /// How the person chose to authenticate GitHub on Cloud machines (`cloud.githubAuthMode`);
    /// a missing or unknown value is `.unset`.
    public func githubAuthMode(in root: JSONValue) -> CloudGitHubAuthMode {
        root.value(at: Self.githubAuthModePath)?.stringValue.flatMap(CloudGitHubAuthMode.init(rawValue:)) ?? Self.githubAuthModeDefault
    }

    /// Whether a running Cloud chat takes Mac folders live (`cloud.addFolderLive`): Sources' Add
    /// Folder and an agent's access-request cards in every Cloud chat. A missing or non-boolean
    /// value is on (Leo, 2026-11-25: "it doesnt work if it's not \"on by default\"").
    public func addFolderLive(in root: JSONValue) -> Bool {
        root.value(at: Self.addFolderLivePath)?.boolValue ?? Self.addFolderLiveDefault
    }

    /// The Cloud environment a new Cloud chat starts from (`cloud.defaultImage`, Settings > Cloud >
    /// Default Image): `auto` or an environment id; a missing, empty or non-string value is `auto`.
    public func defaultImage(in root: JSONValue) -> String {
        guard let image = root.value(at: Self.defaultImagePath)?.stringValue, !image.isEmpty else { return Self.defaultImageDefault }
        return image
    }

    /// The team new Cloud machines and chats are made for (`cloud.activeTeam`): `personal` or a team id; a missing,
    /// empty or non-string value is `personal`.
    public func activeTeam(in root: JSONValue) -> String {
        guard let team = root.value(at: Self.activeTeamPath)?.stringValue, !team.isEmpty else { return Self.activeTeamDefault }
        return team
    }

    /// The default size for new Cloud machines and pre-warmed spares (`cloud.defaultMachineSize`,
    /// Settings > Cloud > Default Machine Size); a missing or unknown value is `auto`.
    public func defaultMachineSize(in root: JSONValue) -> CloudDefaultMachineSize {
        root.value(at: Self.defaultMachineSizePath)?.stringValue.flatMap(CloudDefaultMachineSize.init(rawValue:)) ?? Self.defaultMachineSizeDefault
    }

    /// The concrete shape for `cloud.defaultMachineSize`, or nil for `auto` (the platform's standard start shape).
    public func defaultMachineShape(in root: JSONValue) -> (cpu: Int, memoryMb: Int, diskMb: Int)? {
        Self.machineShape(for: defaultMachineSize(in: root))
    }

    /// The concrete shape for a machine size (`sm`..`2xl`), or nil for `auto`.
    public static func machineShape(for size: CloudDefaultMachineSize) -> (cpu: Int, memoryMb: Int, diskMb: Int)? {
        switch size {
        case .auto: nil
        case .sm: (cpu: 2, memoryMb: 4096, diskMb: 20480)
        case .md: (cpu: 4, memoryMb: 8192, diskMb: 32768)
        case .lg: (cpu: 8, memoryMb: 16384, diskMb: 65536)
        case .xl: (cpu: 16, memoryMb: 32768, diskMb: 131072)
        case .twoXL: (cpu: 32, memoryMb: 65536, diskMb: 131072)
        }
    }

    /// The concrete shape for a raw size string (`sm`, `md`, `lg`, `xl`, `2xl`), or nil for `auto` or unknown.
    public static func machineShape(rawSize: String) -> (cpu: Int, memoryMb: Int, diskMb: Int)? {
        CloudDefaultMachineSize(rawValue: rawSize).flatMap(machineShape(for:))
    }

    /// What a new Cloud workspace starts with; a missing or unknown value inherits.
    public func folder(in root: JSONValue) -> CloudWorkspaceFolder {
        root.value(at: Self.folderPath)?.stringValue.flatMap(CloudWorkspaceFolder.init(rawValue:)) ?? Self.folderDefault
    }
}
