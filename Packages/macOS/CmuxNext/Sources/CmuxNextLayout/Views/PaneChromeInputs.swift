import CmuxNextDesign
import CoreGraphics

/// The state a pane's chrome shows (`PaneHostView.setChrome`): equal inputs show the same dim,
/// border, tab emphasis and attention mark, so the update is skipped.
struct PaneChromeInputs: Equatable {
    var dim: CGFloat
    var dimFill: PaneOverlayView.DimFill
    var accentGlow: ThemeFlourishes.Glow?
    var tabEmphasis: ChromeEmphasis
    var border: PaneOverlayView.Border
    var attention: AttentionMark?
    var attentionSettings: AttentionSettings
    var readByEntry: Bool
    var focused: Bool
}
