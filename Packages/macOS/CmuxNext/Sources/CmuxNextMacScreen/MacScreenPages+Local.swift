import AppKit
import CmuxNextCompat
import CmuxNextRemoteView
import CmuxNextDevices
import CmuxNextWakeups
import CmuxScreenKit
import Foundation

/// This Mac's app pane in Screen Sharing's tabs (``MacScreenLocalHost``), and the titles every tab takes.
extension MacScreenPages {
    /// The home page's title, "Screen Sharing".
    public static var homeTitle: String { L.t("macScreen.tab.homeTitle", "Screen Sharing") }

    /// "This Mac": the picker's row and an app pane's tab.
    nonisolated static var thisMacTitle: String { L.t("macScreen.picker.thisMac", "This Mac") }

    /// A record's title: "This Mac", its device's name, or "Screen Sharing".
    func recordTitle(_ record: MacScreenRecord) -> String {
        if record.local { return Self.thisMacTitle }
        return record.deviceID.map(deviceName) ?? Self.homeTitle
    }

    /// One of This Mac's windows in tab `tab`: it connects at once, with no hub to ask.
    func showLocal(_ record: MacScreenRecord, in tab: MacScreenTab) {
        let key = tab.key
        let pane = MacScreenPane(thisMacWindow: record.window, name: Self.thisMacTitle, preferences: defaultPreferences)
        pane.session?.encodeProfile = encodeProfile
        pane.session?.maxFpsCap = maxFpsCap
        pane.session?.sessionReports = sessionReports
        pane.handlers.closeTab = { [weak self] in self?.events.closeTab(key) }
        pane.handlers.openHome = { [weak self] in self?.replace(key, with: MacScreenRecord(macID: nil)) }
        pane.handlers.isLocalShortcut = { [weak self] event in self?.isLocalShortcut(event) ?? false }
        pane.handlers.keyboardChanged = { [weak self] in self?.systemShortcuts.update() }
        pane.model.systemShortcuts = systemShortcuts
        tab.install(pane)
        pane.start()
        events.titleChanged(key)
    }

    /// A device pane's picks from its record: a run link's display, and `app-pane open --device --window`'s window.
    func applyPicks(_ record: MacScreenRecord, to pane: MacScreenPane) {
        pane.session?.linkedDisplay = record.display
        guard let window = record.window else { return }
        pane.session?.wantedWindow = window
        pane.model.currentWindow = window
    }
}
