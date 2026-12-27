// A held row that leaves the list (a live update) takes its lifted preview and its menu with it.
#if os(iOS)
import CmuxMetalListCore
import UIKit

/// The row a finger holds, its preview lifted or its menu showing, can leave the list in a live update (a Mac closed
/// the workspace). The menu interaction kept the removed row's card over the list until the finger let go, about 1.2 s
/// after the ask in the hold probe at fd79f5a4, while the UIKit list's card stayed 0.55 s and then left its slot empty
/// for 0.5 s. Now the interaction ends as the row goes: its menu is dismissed, or, before the menu shows, its own
/// recognizers are cancelled (the preview is the system's until then and `dismissMenu` does not reach it); the
/// dismissal finds no row and the card fades where it is, as the rows close the gap. The touch opens nothing at its
/// release, as a hold whose menu built nothing (`+MenuTap`).
extension MetalListView {
    /// After the rows changed: ends the interaction of a held or menu-showing row that is no longer in the list.
    func endMenuOfGoneRow() {
        guard menuAskedRow != nil || !menusShown.isEmpty else { return }
        let held = [menuAskedRow].compactMap { $0 } + menusShown.sorted()
        guard let gone = held.first(where: { engine.index(of: $0) == nil }) else { return }
        menuAskedRow = nil
        menuOpenedInTouch = true
        onMenuHold?(nil)
        if menusShown.contains(gone) {
            menuInteraction.dismissMenu()
        } else {
            for recognizer in menuRecognizers where recognizer.isEnabled {
                recognizer.isEnabled = false
                recognizer.isEnabled = true
            }
            menuInteraction.dismissMenu()
        }
        menuOfGoneRowEnded?(gone)
    }
}
#endif
