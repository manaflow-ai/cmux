import CmuxNextCloudUI
import CmuxNextCompat
import Observation

extension WindowController {
    /// Installs the Classic Cloud compatibility affordance without changing NEXT Cloud's gate.
    func installClassicCloudSidebar() {
        let sidebarView = sidebar.container.sidebarView
        sidebarView.classicCloudAvailable = services.machines.classicInventory.isClassicEntitled
        sidebarView.onClassicCloudToggle = { [weak services] in
            guard let services else { return }
            try? CloudPageService(services: services, classicOnly: true).open(focus: true)
        }
        Task { [weak sidebarView, weak services] in
            guard let services else { return }
            for await entitled in ObservationStream({ services.machines.classicInventory.isClassicEntitled }) {
                guard let sidebarView else { return }
                sidebarView.classicCloudAvailable = entitled
            }
        }
    }
}
