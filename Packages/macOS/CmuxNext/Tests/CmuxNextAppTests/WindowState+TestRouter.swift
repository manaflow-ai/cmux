@testable import CmuxNextApp
import CmuxNextDaemon
import CmuxNextFocus

/// Tests make windows outside the app's composition root: each such window keeps its focus in an input router of its
/// own. The app's windows take its one router (`AppServices.focusInput`) through `WindowManager`; `WindowState`'s
/// initializers have no default for it, so production code cannot get a private router by accident. Nor for the app's
/// input dispatch record (`AppServices.inputDispatch`): a window without it reads every focus change as a tool's.
extension WindowState {
    convenience init() {
        self.init(focusInput: FocusInput(), input: nil)
    }

    convenience init(record: WindowRecord) {
        self.init(record: record, focusInput: FocusInput(), input: nil)
    }
}
