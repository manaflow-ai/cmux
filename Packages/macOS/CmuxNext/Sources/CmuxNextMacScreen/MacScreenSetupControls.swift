import AppKit
import CmuxNextDesign
import CmuxNextDevices

/// Set Up cmux and Start cmux on NAME as a Mac's row in Your Devices draws them: buttons, menu rows and a run's steps.
@MainActor
struct MacScreenSetupControls {
    let setup: MacScreenDeviceSetup?

    /// The More menu of a row that can't connect: Set Up cmux only.
    func menu(_ device: MacScreenHomeSnapshot.Device) -> NSMenu {
        let menu = NSMenu()
        menu.autoenablesItems = false
        menu.addItem(menuItem(device))
        return menu
    }

    func menuItem(_ device: MacScreenHomeSnapshot.Device) -> NSMenuItem {
        let item = NSMenuItem.macScreen(L.t("macScreen.setup.setUp", "Set Up cmux")) { [weak setup = self.setup] in
            setup?.run(.setup, id: device.id, name: device.name)
        }
        item.isEnabled = device.setup.canRun(.setup)
        return item
    }

    /// Start cmux on NAME: the row's default button while the Mac is offline (and while it starts).
    func startButton(_ device: MacScreenHomeSnapshot.Device, compact: Bool) -> MacScreenButton {
        let button = MacScreenButton(MacScreenSetupChecklist.startTitle(device.name), role: .primary, compact: compact,
                                     id: "macScreen.home.start.\(device.name)") { [weak setup = self.setup] in
            setup?.run(.start, id: device.id, name: device.name)
        }
        button.isEnabled = device.setup.canRun(.start)
        return button
    }

    /// Set Up cmux as a button (the placements that do not keep it in the More menu).
    func setupButton(_ device: MacScreenHomeSnapshot.Device, compact: Bool) -> MacScreenButton {
        let button = MacScreenButton(L.t("macScreen.setup.setUp", "Set Up cmux"), compact: compact,
                                     id: "macScreen.home.setUp.\(device.name)") { [weak setup = self.setup] in
            setup?.run(.setup, id: device.id, name: device.name)
        }
        button.isEnabled = device.setup.canRun(.setup)
        return button
    }

    func checklist(_ run: MacScreenDeviceRun, device: MacScreenHomeSnapshot.Device) -> NSView {
        MacScreenSetupChecklist.make(run, name: device.name, id: "macScreen.home.setupSteps.\(device.name)") { [weak setup = self.setup] in
            setup?.dismiss(id: device.id)
        }
    }
}

/// Where a Mac's row puts Set Up cmux and Start cmux on NAME. The page draws ``standard``; the
/// Screen Sharing gallery draws every one (`AAMacScreenSharingGalleryTests`).
enum MacScreenSetupPlacement: String, CaseIterable {
    /// Start in the row's buttons, as its default button while the Mac is offline; Set Up cmux in
    /// the More menu.
    case standard
    /// Both as small buttons on a line under the name and status, the row's buttons as they were.
    case below
    /// Both in the row's buttons: Set Up cmux plain, Start the default button while offline.
    case buttons
}
