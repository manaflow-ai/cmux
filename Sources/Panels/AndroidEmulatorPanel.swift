import AppKit
import CmuxAndroidEmulator
import CmuxAndroidEmulatorUI
import Foundation
import Observation
import os

/// App-level panel shim for one Android Emulator pane.
///
/// Emulator state lives in the package's `AndroidEmulatorPaneCoordinator`; this class only
/// adapts it to the workspace's `Panel` registry.
@MainActor
@Observable
final class AndroidEmulatorPanel: Panel {
    private static let livePanels = NSHashTable<AndroidEmulatorPanel>.weakObjects()

    /// Starts shutting down every emulator an Android pane booted, and returns the tasks to
    /// await, including shutdowns begun earlier by panes that already closed. Quit awaits
    /// these in its terminate-later phase so headless VMs never outlive the app; emulators
    /// the user started elsewhere keep running.
    static func beginApplicationTerminationCleanup() -> [Task<Void, Never>] {
        for panel in livePanels.allObjects {
            panel.coordinator.beginApplicationTerminationShutdown()
        }
        return AndroidEmulatorPaneCoordinator.pendingShutdownTasks
    }

    /// How long one of those tasks may take, for the quit watchdog's deadline.
    static var applicationTerminationCleanupBudget: Duration { AndroidEmulatorPaneCoordinator.shutdownBudget }

    /// Waits for `tasks`, but never longer than `applicationTerminationCleanupBudget`.
    static func waitForApplicationTerminationCleanup(_ tasks: [Task<Void, Never>]) async {
        guard !tasks.isEmpty else { return }
        let budget = applicationTerminationCleanupBudget
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            let resumed = OSAllocatedUnfairLock(initialState: false)
            let resumeOnce: @Sendable () -> Void = {
                if resumed.withLock({ done in defer { done = true }; return !done }) {
                    continuation.resume()
                }
            }
            Task.detached {
                for task in tasks { await task.value }
                resumeOnce()
            }
            Task.detached {
                try? await Task.sleep(for: budget)
                resumeOnce()
            }
        }
    }

    /// Blocking backstop for terminate paths that skipped the deferred phase.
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
