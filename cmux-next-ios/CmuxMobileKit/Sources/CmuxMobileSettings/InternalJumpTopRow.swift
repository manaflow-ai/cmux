#if os(iOS)
import CmuxMobileModel
import SwiftUI

/// Settings > Internal: how the chat's Jump to top reaches the first turn (`InternalSettings.chatJumpTop`).
/// Its own view, so the section file gains one line. Read when the chat opens and when the jump
/// is made: the next chat opened has it.
struct InternalJumpTopRow: View {
    @AppStorage(InternalSettings.chatJumpTopKey) private var choice = InternalSettings.chatJumpTopDefault

    var body: some View {
        Picker(selection: $choice) {
            ForEach(InternalSettings.chatJumpTops, id: \.value) { option in
                Text(verbatim: option.title).tag(option.value)
            }
        } label: {
            SettingsLabel(verbatim: "Chat Jump to Top", symbol: "arrow.up.to.line")
        }
        .pickerStyle(.menu)
        .accessibilityIdentifier("settings.internal.chatJumpTop")
    }
}
#endif
