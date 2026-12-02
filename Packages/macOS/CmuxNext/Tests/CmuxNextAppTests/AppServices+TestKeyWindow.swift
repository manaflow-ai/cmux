import AppKit
import class CmuxNextAgentPane.AgentPaneStateFiles
import struct CmuxNextAgentPane.NewTabPlaces
import CmuxNextCompat
import class CmuxNextDaemon.WorkspaceModel
import class CmuxNextDesign.LaunchReveal
@testable import CmuxNextApp

extension AppServices {
    /// The services a test builds. The sources read the application object only if the test made one
    /// (`NSApplication.shared`; a GUI-lane test can have a real key window), and never unwrap the global:
    /// with none, there is no key window and the app is not active. Only the test target has this
    /// initializer, so the app's composition root (`AppDelegate`) must pass both sources.
    /// `heldKeyReplay`: the app's own (`NSApp.sendEvent`) unless a test of the creation hold passes its window's.
    /// `agentPaneStateFiles`: the agent panes' state files the services own (a quit test holds one's queue).
    /// `newTabPlaceSource`: the app's own map of one workspace for a New Tab page's bar unless a test passes one that counts.
    /// `memoryPressureSource`: the kernel's unless a test passes one it drives (`ManualMemoryPressureSource`).
    convenience init(environment: AppEnvironment, launchReveal: LaunchReveal = .shared, agentPaneEnvironment: [String: String]? = nil,
                     memoryPressureSource: any MemoryPressureSource = KernelMemoryPressureSource(),
                     heldKeyReplay: @escaping HeldKeyReplay = { event, _, _ in NSApp?.sendEvent(event) },
                     agentPaneStateFiles: AgentPaneStateFiles = AgentPaneStateFiles(),
                     newTabPlaceSource: @escaping @MainActor (WorkspaceModel) -> NewTabPlaces.Source = { NewTabPlaces.Source($0) }) {
        self.init(environment: environment, keyWindowSource: { NSApp?.keyWindow }, appActiveSource: { NSApp?.isActive ?? false },
                  heldKeyReplay: heldKeyReplay, launchReveal: launchReveal, agentPaneEnvironment: agentPaneEnvironment,
                  memoryPressureSource: memoryPressureSource, agentPaneStateFiles: agentPaneStateFiles, newTabPlaceSource: newTabPlaceSource)
    }
}
