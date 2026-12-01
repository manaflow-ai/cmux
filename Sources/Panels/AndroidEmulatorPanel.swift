import AppKit
import CmuxAndroidEmulator
import CmuxAndroidEmulatorUI
import Foundation
import Observation

/// App-level panel shim for one Android Emulator pane.
///
/// Emulator state lives in the package's `AndroidEmulatorPaneCoordinator`; this class only
/// adapts it to the workspace's `Panel` registry.
@MainActor
@Observable
final class AndroidEmulatorPanel: Panel {
    private static let livePanels = NSHashTable<AndroidEmulatorPanel>.weakObjects()

    /// Shuts down every emulator an Android pane booted. Called as cmux quits so headless
    /// VMs never outlive the app; emulators the user started elsewhere keep running.
    static func shutDownOwnedEmulatorsForApplicationTermination() {
        for panel in livePanels.allObjects {
            panel.coordinator.shutDownForApplicationTermination()
        }
    }

    let id = UUID()
    let stableSurfaceIdentity = PanelStableSurfaceIdentity()
    let panelType: PanelType = .androidEmulator
    let coordinator: AndroidEmulatorPaneCoordinator

    @ObservationIgnored private var visibleUIHostIDs: Set<UUID> = []
    private(set) var isClosed = false

    var displayTitle: String {
        let name = coordinator.displayName
        return name.isEmpty
            ? String(localized: "androidEmulator.pane.title", defaultValue: "Android Emulator")
            : name
    }

    var displayIcon: String? { "candybarphone" }

    /// The AVD this pane shows, persisted so a restored session boots it again.
    var avdID: String? { coordinator.preferredAVDID }

    /// - Parameters:
    ///   - avdID: AVD to show; nil opens the device picker.
    ///   - bootIfNeeded: When false (session restore), only re-attach to an already-running
    ///     instance and otherwise wait in the picker with `avdID` preselected.
    init(avdID: String? = nil, bootIfNeeded: Bool = true) {
        coordinator = AndroidEmulatorPaneCoordinator(preferredAVDID: avdID, bootIfNeeded: bootIfNeeded)
        Self.livePanels.add(self)
    }

    func setVisibleInUI(_ visible: Bool, hostID: UUID) {
        if visible {
            visibleUIHostIDs.insert(hostID)
        } else {
            visibleUIHostIDs.remove(hostID)
        }
        coordinator.setVisibleInUI(!visibleUIHostIDs.isEmpty && !isClosed)
    }

    func close() {
        guard !isClosed else { return }
        isClosed = true
        coordinator.close()
    }

    func focus() {
        coordinator.setActive(true)
    }

    func unfocus() {
        coordinator.setActive(false)
    }

    func triggerFlash(reason: WorkspaceAttentionFlashReason) {}
}
