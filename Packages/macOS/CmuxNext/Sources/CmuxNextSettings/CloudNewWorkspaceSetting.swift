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
    public func autoCloud(in root: JSONValue) -> Bool {
        root.value(at: Self.autoCloudPath)?.boolValue ?? Self.autoCloudDefault
    }

    /// Whether a Cloud chat saves a whole-machine checkpoint between turns (`cloud.turnCheckpoints`);
    /// a missing or non-boolean value is off.
    public func turnCheckpoints(in root: JSONValue) -> Bool {
        root.value(at: Self.turnCheckpointsPath)?.boolValue ?? Self.turnCheckpointsDefault
    }

    /// Only an explicit opt-in shares this Mac's personal GitHub CLI login with a Cloud machine.
    public func useMyGitHubLogin(personal: JSONValue, effective: JSONValue) -> Bool {
        personal.value(at: Self.useMyGitHubLoginPath)?.boolValue == true
            && effective.value(at: Self.useMyGitHubLoginPath)?.boolValue == true
    }

    @MainActor public static func useMyGitHubLogin(_ settings: SettingsController?) -> Bool {
        guard let settings else { return false }
        return Self().useMyGitHubLogin(personal: settings.fileRoot, effective: settings.snapshot.root)
    }

    /// A Cloud start card's Use my GitHub login, on the person's own click: turns the opt-in on in their
    /// settings file, then answers whether it counts now (a team or device policy that turns it off still wins).
    @MainActor public static func turnOnUseMyGitHubLogin(_ settings: SettingsController) async -> Bool {
        do { try await settings.set(.bool(true), at: useMyGitHubLoginPath) } catch { return false }
        return useMyGitHubLogin(settings)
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

    /// What a new Cloud workspace starts with; a missing or unknown value inherits.
    public func folder(in root: JSONValue) -> CloudWorkspaceFolder {
        root.value(at: Self.folderPath)?.stringValue.flatMap(CloudWorkspaceFolder.init(rawValue:)) ?? Self.folderDefault
    }
}
