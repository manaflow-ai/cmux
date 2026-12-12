import AppKit
import CmuxNextActions
import CmuxNextPhone

extension PhoneHandlers {
    /// New Simulator Pane (palette, View menu, `cmux pane new-simulator`): a new pane right of the
    /// targeted or focused one, with a phone tab on a simulator no open tab shows yet (else the
    /// default phone, whose picker offers the rest). It used to run `phone.show`, which selects the
    /// window's one phone tab: with a phone tab open nothing new appeared (2026-12-11 feedback).
    static func bindNewSimulatorPane(into registry: ActionRegistry, context: AppActionContext, page: PhonePageTab) {
        let services = context.services
        _ = registry.bindEffect("palette.newSimulatorPane", effect: { invocation in
            guard let pane = context.paneController(invocation) else { return .refused(MiscHandlerStrings.noPane) }
            page.nextDevice = services.phones.paneDevice(besides: page.shownDevices)
            defer { page.nextDevice = nil }
            var refused: String?
            let opened = services.pages.openInSplit(.phone, beside: pane, focus: invocation.allowsViewChange) { refused = $0 }
            if let refused { return .refused(refused) }
            return opened == nil ? .refused(MiscHandlerStrings.noPane) : .done
        })
    }
}
