import CmuxMobileModel
import CmuxMobileSettings
import Observation
import SwiftUI

/// Connected Devices, the sheet a terminal's page menu opens: the terminal's grid and why, every
/// device that shows it with the size it asks for, and the Mac's sizing policy. The sheet itself
/// is the existing one; this holds which terminal it is open for.
@MainActor
@Observable
final class TerminalDevicesPresenter {
    /// One terminal's sheet.
    struct Item: Identifiable {
        let id = UUID()
        /// The tab whose page shows the sheet.
        let tabID: String
        let live: TerminalSizingLive
        let macID: String
        /// The terminal's number on its Mac.
        let surface: Int
        let service: (any TerminalSizingService)?
    }

    var item: Item?

    /// The sheet of `tabID`'s page, and nil for every other page.
    func binding(for tabID: String) -> Binding<Item?> {
        Binding(
            get: { [weak self] in self?.item.flatMap { $0.tabID == tabID ? $0 : nil } },
            set: { [weak self] in if $0 == nil, self?.item?.tabID == tabID { self?.item = nil } }
        )
    }
}

extension View {
    /// Connected Devices over a terminal's page, at the heights the current app shows it.
    func terminalDevicesSheet(_ presenter: TerminalDevicesPresenter, tabID: String) -> some View {
        sheet(item: presenter.binding(for: tabID)) { item in
            TerminalConnectedDevicesSheet(live: item.live, macID: item.macID, surface: item.surface, service: item.service)
                .presentationDetents([.medium, .large])
        }
    }
}
