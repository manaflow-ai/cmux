import Foundation

/// The label while a file or image paste uploads. What is typed meanwhile waits behind it (``TerminalPasteHold``) and
/// draws nothing, so an upload that lasts says so, and how to end it.
extension TerminalStatusBanner {
    /// An upload says so only after this long: most are over before, and flash nothing.
    static let uploadRevealDelay: CFTimeInterval = 1

    static var uploadText: String {
        String(localized: "terminal.filePaste.uploading", defaultValue: "Uploading… · Control-C to stop", table: "TerminalFilePaste", bundle: .localizedModule)
    }
}

extension TerminalSession {
    /// A paste was handed over, or some are over: the label follows what is underway now, whichever of the two it was.
    func pastesChanged() {
        guard !isClosed, view.statusLabel.showUpload(input.pastes.any) else { return }
        view.needsLayout = true
    }
}
