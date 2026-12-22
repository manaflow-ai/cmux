#if os(iOS)
import CmuxMobileWorkspaces

/// Launch work for the Metal-drawn Workspaces list (`WorkspacesMetalList`), for the app's init.
public enum ListRendererPrewarm {
    /// Compiles the Metal list's shaders off the main thread when its switch is on; nothing otherwise.
    public static func start() {
        WorkspacesMetalList.prewarmIfOn()
    }
}
#endif
