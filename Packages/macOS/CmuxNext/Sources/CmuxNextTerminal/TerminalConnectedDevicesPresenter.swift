public import AppKit
import CmuxNextDesign

/// This Mac's Terminal Size When Shared as Connected Devices reads and writes it (`mobile.terminalSizing`,
/// `mobile.terminalSizingOrder`): the App hands in its settings, so this module needs no settings import.
@MainActor
public protocol TerminalSizingSettings {
    /// The four modes with the Settings window's titles.
    var modes: [TerminalConnectedDevicesView.Mode] { get }
    var mode: String { get }
    var order: [String] { get }
    /// One validated write; nil leaves that key.
    func write(mode: String?, order: [String]?) async throws
}

extension TerminalLinkSizing {
    /// Opens Connected Devices for this view's terminal under `view`'s dimensions chip (else its
    /// top-trailing corner), or closes it when it is open (the chip's second click). It follows
    /// the link's size state while open; its controls write `settings`; Take over runs `takeOver`.
    public func toggleConnectedDevices(over view: TerminalHostView, settings: (any TerminalSizingSettings)?,
                                       takeOver: @escaping @MainActor (Bool) -> Void) {
        if let open = popover, open.isShown {
            open.close()
            return
        }
        let popover = TerminalConnectedDevicesPopover()
        self.popover = popover
        connectedSettings = settings
        popover.content.onSetMode = { [weak self] mode, order in self?.write(mode: mode, order: order) }
        popover.content.onSetOrder = { [weak self] order in self?.write(mode: nil, order: order) }
        popover.content.onTakeOver = { [weak popover] setLatest in
            takeOver(setLatest)
            popover?.close()
        }
        popover.onClose = { [weak self, weak popover] in
            if self?.popover === popover { self?.popover = nil }
        }
        refreshConnectedDevices(error: nil)
        let shown: Bool
        if let chip = view.connectedDevicesAnchor {
            shown = popover.show(relativeTo: chip)
        } else {
            let inset = Metrics.panelInset
            shown = popover.show(relativeTo: view, rect: CGRect(x: view.bounds.maxX - inset - 1, y: view.bounds.maxY - inset - 1,
                                                                width: 1, height: 1))
        }
        if !shown { self.popover = nil }
    }

    /// The open popover shows the link's size state and the stored setting (or why a write failed).
    func refreshConnectedDevices(error: String?) {
        guard let popover else { return }
        popover.content.show(TerminalConnectedDevicesView.Content(
            sharing: sharing, modes: connectedSettings?.modes ?? [], mode: connectedSettings?.mode ?? "smallest",
            order: connectedSettings?.order ?? [], error: error))
    }

    private func write(mode: String?, order: [String]?) {
        guard let settings = connectedSettings else { return }
        Task { [weak self] in
            do {
                try await settings.write(mode: mode, order: order)
                self?.refreshConnectedDevices(error: nil)
            } catch {
                self?.refreshConnectedDevices(error: PlainErrorText.text(error))
            }
        }
    }
}
