// The model already shown, given again: nothing to apply.
#if os(iOS)
import Foundation

/// SwiftUI updates the list's view twice as it mounts, with one model: the list bench's n5000 open at febce1b4 applied
/// it twice, the second time a whole snapshot and selection pass over the 4527 rows for a model with the same serial,
/// version, sections and items as the one shown (11.4 to 12.4 ms of snapshot and 2.9 to 3.0 ms of selection in the
/// open's first frame, where one pass costs half). An apply of a model already shown draws the same rows: it is
/// skipped. A model with a new serial, a membership change, a model waiting or a held order applies as before.
extension WorkspacesMetalController {
    func showsAlready(_ model: WorkspacesListModel, membershipKey: Int) -> Bool {
        Self.showsAlready(serial: model.serial, version: model.version, lastSerial: lastModel?.serial,
                          shownVersion: shownVersion, waiting: pending != nil || applyScheduled,
                          membershipChanged: self.membershipKey.map { $0 != membershipKey } ?? true,
                          heldOrder: rules.deferredSections != nil)
    }

    /// `serial` 0 is a model nobody numbered (`WorkspacesListModel.nextSerial` starts at 1): never taken as shown.
    nonisolated static func showsAlready(serial: Int, version: Int, lastSerial: Int?, shownVersion: Int, waiting: Bool,
                                         membershipChanged: Bool, heldOrder: Bool) -> Bool {
        serial != 0 && serial == lastSerial && version == shownVersion && !waiting && !membershipChanged && !heldOrder
    }
}
#endif
