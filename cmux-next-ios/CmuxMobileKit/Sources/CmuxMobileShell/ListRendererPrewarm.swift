#if os(iOS)
import CmuxMobileWorkspaces
import SwiftUI

/// Launch work for the Metal-drawn Workspaces list (`WorkspacesMetalList`): the app makes one in its init, keeps
/// it, and puts it over its root (`listRendererPrewarm(_:)`) so every Workspaces list shares one shader compile.
public final class ListRendererPrewarm: Sendable {
    let shaders = WorkspacesListShaders()

    /// Starts the Metal list's shader compile off the main thread when its switch is on; nothing otherwise.
    public static func start() -> ListRendererPrewarm {
        let prewarm = ListRendererPrewarm()
        prewarm.shaders.prewarmIfOn()
        return prewarm
    }
}

extension View {
    /// Hands the launch's compiled list shaders to every Metal Workspaces list below.
    public func listRendererPrewarm(_ prewarm: ListRendererPrewarm) -> some View {
        environment(\.workspacesListShaders, prewarm.shaders)
    }
}
#endif
