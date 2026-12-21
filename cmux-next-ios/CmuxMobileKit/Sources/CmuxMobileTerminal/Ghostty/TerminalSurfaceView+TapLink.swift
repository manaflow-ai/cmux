#if os(iOS)
import Foundation

extension TerminalSurfaceView {
    /// The OSC 8 link (`ESC ] 8 ; ; URI`) on viewport cell `cell` as a link a tap opens: an
    /// `http(s)` page or a file on the Mac (``TerminalSelectionLink/hyperlinkURL(_:)``). Claude
    /// Code and Codex set a link's target this way under text that can read as anything, so the
    /// text finder alone misses it. Nil while a program reads the mouse (the tap is its click).
    func tapLink(atViewport cell: TerminalCellPoint) -> URL? {
        hyperlinks(at: [cell]).lazy.compactMap(TerminalSelectionLink.hyperlinkURL).first
    }
}
#endif
