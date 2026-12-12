/// Cloud settings in cmux.json: GitHub auth mode and default machine size.
public nonisolated struct CloudNewWorkspaceSetting: Sendable {
    public init() {}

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

    /// The default size for new Cloud machines (`cloud.defaultMachineSize`,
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
}
