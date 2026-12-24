/// The terminal font size Classic's copied Ghostty layer sets, resolved before any NEXT
/// override or per-tab zoom. The import can run before the first terminal and its live
/// config exist. Kept outside `GhosttyRuntime`, which is over the god-type budget.
@MainActor
public enum ClassicTerminalFont {
    public static var points: Double? {
        GhosttyRuntime.defaultFilesFontSize(importedLayer: GhosttyRuntime.importedClassicConfig).map { Double($0) }
    }
}
