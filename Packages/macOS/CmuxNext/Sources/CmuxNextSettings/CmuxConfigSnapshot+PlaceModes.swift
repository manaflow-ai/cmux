/// The choices every chat's place control offers (`place.modes` in `pane.tabState`), read again each time
/// it changes. Settings > Experiments' Cloud Toggle (`experiments.cloudToggle`): Local, Cloud and Auto.
/// Else AutoCloud (`cloud.autoCloud`, Settings > Machines): Local, AutoCloud (Auto) or Cloud forced onto the VM
/// for this one chat, every way while it lives (Leo, 2026-11-29: "the toggle for moving chats from local to
/// autocloud/forced cloud should be near the top in session info"). A chat with no pick stays Local: AutoCloud is an option per chat,
/// never every chat's default (Leo, 2026-11-27: "we're not putting autocloud as THE DEFAULT OPTION FOR
/// EVERY SINGLE CHAT. IT JUST SIMPLY MUST BE AN OPTION."; "remember we need to be able to toggle a chat
/// on and off of autocloud"). Neither: none, and the control is hidden.
extension CmuxConfigSnapshot {
    public var placeModes: [String] {
        Self.placeModes(cloudToggle: experimentSwitches["cloudToggle"] == true, autoCloud: CloudNewWorkspaceSetting().autoCloud(in: root))
    }

    public nonisolated static func placeModes(cloudToggle: Bool, autoCloud: Bool) -> [String] {
        cloudToggle || autoCloud ? ["local", "cloud", "auto"] : []
    }
}

/// AutoCloud's reserve (RFD 0072, `cloud.autoReservePercent`): the share of this computer Auto keeps free before it moves
/// busy chats to Cloud, and back. The daemon reads it (acpmux `reserve_shadow.rs`); Session Info's AutoCloud row sets it.
extension CmuxConfigSnapshot {
    public static let autoReservePath = ["cloud", "autoReservePercent"]

    /// The number as set; nil unset or not a number (Rust snaps it to a stop, default 50).
    public var autoReservePercent: Double? {
        if case .number(let value)? = root.value(at: Self.autoReservePath) { return value }
        return nil
    }
}
