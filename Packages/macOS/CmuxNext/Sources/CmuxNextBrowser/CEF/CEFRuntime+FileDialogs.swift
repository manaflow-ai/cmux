import AppKit
import CmuxNextDesign
import Foundation

/// Page file choosers on Chromium tabs. Chromium shows its own panel unless the shim sends choosers to the
/// app (`cmux_shim_set_file_dialogs`); the app asks for that only while an agent's file offer stands on some
/// tab (`BrowserAgentFiles`, `cmux browser <tab> upload`), so a person's choosers keep Chromium's panel and
/// its accept filters. A chooser that reaches the app goes to its tab's offer first; one from a tab with no
/// offer (another tab while an agent's offer stood) asks the person with the App's panel. A cmux page
/// that records the person's pick (`CEFTab.pageFilesChosen`, the agent chat) sends its own choosers to
/// the app, and only its own (`cmux_shim_browser_set_file_dialogs`).
extension CEFRuntime {
    /// Shim modes (`CEFShimEvent.fileDialog`).
    private nonisolated enum FileDialogMode: Int32 {
        case open = 0, openMultiple = 1, folder = 2, save = 3
    }

    /// `tab`'s offer started or ended: choosers go to the app while any offer stands.
    func agentFileOfferChanged(_ tab: CEFTab, armed: Bool) {
        let wasOn = choosersGoToApp
        if armed { agentFileOffers.insert(ObjectIdentifier(tab)) } else { agentFileOffers.remove(ObjectIdentifier(tab)) }
        let isOn = choosersGoToApp
        if isOn != wasOn { shim?.setFileDialogs(isOn ? 1 : 0); fileDialogTrace.routedToApp = isOn }
    }

    /// Every chooser goes to the app: while an agent's offer stands, and always with in-tree pages (fork API 39),
    /// where the fork cancels a chooser no CEF handler takes (Chromium's panel would anchor to the page's headless
    /// window; live step ff9c0eb4: in tree `<input type=file>` opened nothing). The person then picks in the App's
    /// panel, without the page's accept filters.
    var choosersGoToApp: Bool { !agentFileOffers.isEmpty || InTreePages.shared.isActive }

    /// Sends `tab`'s own choosers to the app while it records the person's pick, else gives them back.
    func applyFileDialogRoute(_ tab: CEFTab) {
        guard let browser = tab.browserID else { return }
        shim?.browserSetFileDialogs(browser, tab.pageFilesChosen != nil ? 1 : 0)
    }

    /// True when a CEF `FILE_DIALOG_SAVE` event came from Chromium's `SavePackageFilePicker` (`IDC_SAVE_PAGE` on an
    /// HTML document): CEF's `SelectFileDoneByDelegateCallback` passes filter index 0 to `FileSelected`, which maps to
    /// `SAVE_PAGE_TYPE_UNKNOWN (-1)` and SIGTRAPs in `SavePackage::Init`. Answering with a path must never happen.
    nonisolated static func isUnsafeSavePackageDialog(mode raw: Int32, acceptTypes: [String]) -> Bool {
        guard raw == FileDialogMode.save.rawValue else { return false }
        return acceptTypes.contains { entry in
            entry.split(separator: ";").contains { part in
                let token = part.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                return token == ".mhtml" || token == ".mht"
            }
        }
    }

    /// Answers chooser `dialogID` (shim `mode`) from `tab`: its agent offer, else the person's panel.
    func answerFileDialog(_ dialogID: Int32, mode raw: Int32, acceptTypes: [String] = [], defaultPath: String, tab: CEFTab?) {
        let mode = FileDialogMode(rawValue: raw) ?? .open
        fileDialogTrace.received += 1
        if let tab, let offered = tab.agentFiles.answer(multiple: mode == .openMultiple, folder: mode == .folder, save: mode == .save) {
            fileDialogTrace.last = "agent_offer"
            return answerFileDialog(dialogID, multiple: mode == .openMultiple, offered)
        }
        let window = tab?.contentView.window
        if mode == .save {
            if Self.isUnsafeSavePackageDialog(mode: raw, acceptTypes: acceptTypes) {
                fileDialogTrace.last = "save_package_cancelled"
                fileDialogTrace.answered = "cancel"
                answerFileDialog(dialogID, multiple: false, [])
                _ = tab?.promptSavePage(suggestedPath: defaultPath)
                return
            }
            fileDialogTrace.last = "save_panel"
            return askWhereToSave(dialogID, defaultPath: defaultPath, window: window)
        }
        guard let fileInput else { fileDialogTrace.last = "no_file_input"; return answerFileDialog(dialogID, multiple: false, []) }
        fileDialogTrace.last = window == nil ? "open_panel_no_window" : "open_panel_sheet"
        fileInput.answerFileInput(allowsMultipleSelection: mode == .openMultiple, allowsDirectories: mode == .folder,
                                  window: window) { [weak self, weak tab] urls in
            // The person's pick, before the page gets it (a page that records it, `pageFilesChosen`).
            if let urls, !urls.isEmpty { tab?.pageFilesChosen?(urls) }
            self?.fileDialogTrace.answered = urls.map { "\($0.count) file(s)" } ?? "cancel"
            self?.answerFileDialog(dialogID, multiple: mode == .openMultiple, urls ?? [])
        }
    }

    /// The shim's answer: absolute paths, one per line; none cancels the chooser.
    private func answerFileDialog(_ dialogID: Int32, multiple: Bool, _ urls: [URL]) {
        let paths = urls.map { $0.path(percentEncoded: false) }.joined(separator: "\n")
        _ = paths.withCString { shim?.fileDialogAnswer(dialogID, multiple ? 1 : 0, $0) }
    }

    /// A save chooser (`showSaveFilePicker`) from a tab with no offer: the person picks where.
    private func askWhereToSave(_ dialogID: Int32, defaultPath: String, window: NSWindow?) {
        let suggested = defaultPath.isEmpty ? nil : URL(fileURLWithPath: defaultPath)
        let directory = defaultPath.hasPrefix("/") ? suggested?.deletingLastPathComponent() : nil
        let name = suggested?.lastPathComponent ?? ""
        presentSavePanel(name, directory, window) { [weak self] chosen in
            self?.fileDialogTrace.answered = chosen != nil ? "1 file(s)" : "cancel"
            self?.answerFileDialog(dialogID, multiple: false, chosen.map { [$0] } ?? [])
        }
    }

    typealias SavePanelPresenter = @MainActor (_ suggestedName: String, _ directory: URL?, _ window: NSWindow?,
                                               _ onFinish: @escaping @MainActor (URL?) -> Void) -> Void

    /// Presents a save panel (`CEFRuntime+FileDialogs`, `CEFTab+Saving`); tests replace it so they never touch
    /// AppKit's panel view service.
    var presentSavePanel: SavePanelPresenter {
        get { fileDialogTrace.presentSavePanel }
        set { fileDialogTrace.presentSavePanel = newValue }
    }

    /// The default system save panel for `presentSavePanel`.
    static func runSystemSavePanel(suggestedName: String, directory: URL?, window: NSWindow?,
                                   onFinish: @escaping @MainActor (URL?) -> Void) {
        let panel = NSSavePanel()
        panel.canCreateDirectories = true
        if let directory { panel.directoryURL = directory }
        if !suggestedName.isEmpty { panel.nameFieldStringValue = suggestedName }
        let finish: (NSApplication.ModalResponse) -> Void = { [weak panel] response in
            onFinish(response == .OK ? panel?.url : nil)
        }
        // A popup can close under its sheet: the sheet ends with it, so the chooser is still answered.
        if let window { panel.beginSheet(endingWith: window, completionHandler: finish) } else { panel.begin(completionHandler: finish) }
    }
}

/// Page file choosers that reached the app (`debug.cef` `file_dialogs`): whether choosers are routed to the app, how
/// many arrived, the path the last took and how it was answered. Diagnostics only.
struct CEFFileDialogTrace {
    var routedToApp = false
    var received = 0
    var last: String?
    var answered: String?
    /// Save-panel presenter stored here to keep `CEFRuntime.swift` unchanged; accessed via `CEFRuntime.presentSavePanel`.
    var presentSavePanel: CEFRuntime.SavePanelPresenter = CEFRuntime.runSystemSavePanel

    var reportFields: [String: String] {
        ["routed_to_app": routedToApp ? "yes" : "no", "received": String(received), "last": last ?? "none",
         "answered": answered ?? "none"]
    }
}
