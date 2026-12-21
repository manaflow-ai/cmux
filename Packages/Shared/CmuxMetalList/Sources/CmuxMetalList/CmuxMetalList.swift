@_exported import CmuxMetalListCore

/// The Metal list renderer (glyph atlas, instanced quads, NSView and UIView hosts). README.md has the design.
public enum CmuxMetalList {
    /// `CMUX_METAL_LIST=1`: the Mac sidebar and the iPhone Workspaces list draw with Metal (debug switch).
    public static let environmentSwitch = "CMUX_METAL_LIST"
}
