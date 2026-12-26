import AppKit
import CmuxNextActions
import CmuxNextDesign
import CmuxNextHomeModel
import Foundation
import UniformTypeIdentifiers

extension HomeChiefSettingsView {
    // MARK: Picture

    /// The avatar's menu: a picture of your own, or the bundled one again (backgrounds plan phase 4).
    @objc func showPictureMenu() {
        presentPictureMenu(for: self)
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

    /// A chosen or dropped picture opens in Move and Scale (``HomeChiefPictureCropPanel``), as
    /// Messages edits a contact photo; Save makes the circle's square the Chief's picture. A GIF
    /// is kept whole (its frames move); a file that is no picture says so.
    @discardableResult
    func editPicture(_ source: URL) -> Task<Void, Never> {
        changeFailed = false
        // task-owner: one picture read for the editor (off the main actor); ends when the editor shows
        return Task { [weak self] in
            // The person waits for the editor: the read runs at their priority, off the main actor.
            // nil: a GIF, kept whole; .some(nil): no picture ImageIO reads.
            let image = await Task.detached(priority: .high) { () -> CGImage?? in
                HomeChiefPictureCrop.isAnimated(source) ? nil : .some(HomeChiefPictureCrop.editorImage(at: source))
            }.value
            guard let image else {
                self?.usePicture(source)  // a GIF: kept whole
                return
            }
            guard let self else { return }
            guard let image else {
                NSSound.beep()
                note(HomeEngineStrings.pictureUnreadable, kept: true)
                return
            }
            cropPanel.show(image, over: pictureWindow() ?? window) { [weak self] picture in
                self?.usePicture(picture)
            }
        }
    }
}

@MainActor
private func presentPictureMenu(for view: HomeChiefSettingsView) {
    let menu = NSMenu()
    let actions = ActionRegistry()
    let choose: ActionID = "chief.picture.choose", reset: ActionID = "chief.picture.reset"
    actions.register(Action(id: choose, title: HomeEngineStrings.choosePicture) { [weak view] in view?.choosePicture() })
    actions.register(Action(id: reset, title: HomeEngineStrings.useDefaultPicture) { [weak view] in view?.useDefaultPicture() })
    for id in [choose, reset] {
        if let item = actions.makeMenuItem(for: id) { menu.addItem(item) }
    }
    // The menu items hold their target weakly through this synchronous popup.
    withExtendedLifetime(actions) {
        _ = menu.popUp(positioning: nil, at: CmuxPopoverAnchor.menuPoint(in: view.avatarButton), in: view.avatarButton)
    }
}
