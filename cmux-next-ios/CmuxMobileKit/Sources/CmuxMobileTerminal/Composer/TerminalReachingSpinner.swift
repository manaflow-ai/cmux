#if os(iOS)
import CmuxSpinner
import SwiftUI

/// The spinner beside the terminal's quiet connection line while the phone is reaching the Mac
/// (``TerminalSession/isReaching``): the connecting role's style, at the line's size.
///
/// Its own file so the composer's send button can draw the system's indicator without the
/// composer importing CmuxSpinner.
struct TerminalReachingSpinner: View {
    var body: some View {
        CmuxSpinner(.inline, role: .connecting)
    }
}
#endif
