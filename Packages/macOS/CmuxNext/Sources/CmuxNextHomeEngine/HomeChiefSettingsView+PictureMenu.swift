import AppKit
import CmuxNextDesign

extension HomeChiefSettingsView {
    /// The avatar's menu: a built-in face, a custom picture, or the default.
    @objc func showPictureMenu() {
        let menu = NSMenu()
        let presets = NSMenuItem(title: HomeEngineStrings.changePicture, action: nil, keyEquivalent: "")
        let presetMenu = NSMenu()
        for preset in HomeChiefAvatarPreset.allCases {
            let item = NSMenuItem(title: preset.face, action: #selector(selectAvatarPreset(_:)), keyEquivalent: "")
            item.representedObject = preset.rawValue
            item.target = self
            presetMenu.addItem(item)
        }
        presets.submenu = presetMenu
        menu.addItem(presets)
        menu.addItem(.separator())
        let choose = NSMenuItem(title: HomeEngineStrings.choosePicture, action: #selector(choosePicture), keyEquivalent: "")
        let reset = NSMenuItem(title: HomeEngineStrings.useDefaultPicture, action: #selector(useDefaultPicture), keyEquivalent: "")
        for item in [choose, reset] {
            item.target = self
            menu.addItem(item)
        }
        menu.popUp(positioning: nil, at: CmuxPopoverAnchor.menuPoint(in: avatarButton), in: avatarButton)
    }

    @objc func choosePicture() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = HomeChiefFiles.pictureTypes
        panel.allowsMultipleSelection = false
        panel.canChooseDirectories = false
        let use = { [weak self] (response: NSApplication.ModalResponse) in
            guard response == .OK, let url = panel.url else { return }
            self?.editPicture(url)
        }
        if let window = pictureWindow() ?? window { panel.beginSheetModal(for: window, completionHandler: use) } else { use(panel.runModal()) }
    }

    @objc func useDefaultPicture() {
        usePicture(nil)
    }

    @objc func selectAvatarPreset(_ sender: NSMenuItem) {
        guard let raw = sender.representedObject as? String,
              let preset = HomeChiefAvatarPreset(rawValue: raw) else { return }
        useAvatarPreset(preset)
    }
}
