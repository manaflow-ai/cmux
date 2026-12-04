/// The choices every chat's place control offers (`place.modes` in `pane.tabState`): Local, Cloud forced onto the VM
/// for this one chat, and AutoCloud (Auto), for every chat with no setting (Leo, 2026-12-01: "this is not an
/// experiment. dont do off by default"; 2026-11-29: "the toggle for moving chats from local to autocloud/forced cloud
/// should be near the top in session info"). Whether a person may pick Cloud or AutoCloud is the plan's gate (Rust
/// `priority::control`'s `blocked`), which Session Info and the composer draw: the choices show either way. A chat
/// with no pick stays Local: AutoCloud is an option per chat, never every chat's default (Leo, 2026-11-27: "we're not
/// putting autocloud as THE DEFAULT OPTION FOR EVERY SINGLE CHAT. IT JUST SIMPLY MUST BE AN OPTION.").
extension CmuxConfigSnapshot {
    public var placeModes: [String] { Self.offeredPlaceModes }

    public nonisolated static let offeredPlaceModes: [String] = ["local", "cloud", "auto"]
}
