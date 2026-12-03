import CmuxDesignSystem
import SwiftUI

/// The pressed look of a row, a tile and a text button in the Chiefs list: while it is held the
/// label stays exactly as it is (no dimming, no scale) and only a fill behind it shows.
struct ChiefPressFillStyle: ButtonStyle {
    /// The fill's corner.
    var cornerRadius: CGFloat = 8

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .background {
                RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                    .fill(Palette.fillPressed)
                    .opacity(configuration.isPressed ? 1 : 0)
            }
    }
}
