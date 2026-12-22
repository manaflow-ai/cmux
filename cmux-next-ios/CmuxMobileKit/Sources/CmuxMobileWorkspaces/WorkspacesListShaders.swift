#if os(iOS)
import CmuxMetalList
import SwiftUI

/// The Metal Workspaces list's shaders (`ListPipelineCache`), compiled once per launch: the app makes one at
/// launch, starts the compile off the main thread when the list's switch is on, and hands it to every list
/// through the environment (`workspacesListShaders`).
public final class WorkspacesListShaders: Sendable {
    let pipelines = ListPipelineCache()

    public init() {}

    /// With the Metal list's switch on (`WorkspacesMetalList`), compiles its shaders now, off the main thread, so
    /// the list's first frame does not wait on them; nothing otherwise.
    public func prewarmIfOn() {
        if WorkspacesMetalList.isOn { pipelines.prewarm() }
    }
}

extension EnvironmentValues {
    /// The launch's Metal list shaders; nil (a preview, a demo root): each list compiles its own.
    @Entry public var workspacesListShaders: WorkspacesListShaders? = nil
}
#endif
