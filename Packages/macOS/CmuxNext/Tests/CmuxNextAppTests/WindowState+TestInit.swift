@testable import CmuxNextApp
import CmuxNextCompat
import CmuxNextDaemon
import CmuxNextFocus
import Foundation

/// The window state as tests made it before it took the app's sidebar row changes (`rows:`): a test's window gets
/// row changes nobody hears. The app has no such init, so it cannot make a window without its own.
extension WindowState {
    convenience init(id: String = UUID().uuidString.lowercased(), workspaceID: String? = nil, machineID: String? = nil, focusInput: FocusInput) {
        self.init(id: id, workspaceID: workspaceID, machineID: machineID, focusInput: focusInput, rows: WorkspaceRowChanges())
    }

    convenience init(record: WindowRecord, focusInput: FocusInput) {
        self.init(record: record, focusInput: focusInput, rows: WorkspaceRowChanges())
    }
}
