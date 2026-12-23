import CmuxMetalTranscriptCore
import CoreGraphics

/// The page's buttons, and how each looks under the pointer.
extension MacAgentPanePresenter {
    /// `side` long, a button's corner on it: at most a circle's.
    func corner(on side: CGFloat) -> Float { Float(min(buttonCorner, side / 2)) }

    /// An icon's button (conversation.css `.cv-iconbtn`): a wash behind it and the icon in the text's ink while the pointer is on
    /// it, and its name as its tooltip.
    func iconButton(_ rect: CGRect, action: String, label: String) -> PlacedControl {
        PlacedControl(rect: rect, action: action, label: label, radius: corner(on: min(rect.width, rect.height)), hover: MacColor.controlHover.index,
                      pressed: MacColor.controlPressed.index, hoverInk: MacColor.text.index).named()
    }

    /// A line that opens: all of it takes the press, and it lights in the text's ink under the pointer, with no wash behind it, held
    /// down or not. `lit`: only what is there lights (`.cv-tool:hover > .cv-tool__text`).
    func openingLine(_ rect: CGRect, label: String, lit: CGRect? = nil) -> PlacedControl {
        var line = PlacedControl(rect: rect, action: "toggle", label: label, hoverInk: MacColor.text.index)
        line.lit = lit
        return line
    }
}
