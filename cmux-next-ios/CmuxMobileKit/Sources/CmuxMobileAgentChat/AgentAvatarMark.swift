#if os(iOS)
import CmuxAgentBrands
import CmuxMobileDesign
import SwiftUI
import UIKit

/// An agent's avatar, the one rule the Feed's rows draw it by: the harness's SF Symbol on the
/// raised gray circle.
///
/// Where the agent runs can set the outline (`AgentAvatarHost`, behind `terminalShapeEnabled`): a GUI
/// agent chat (the native chat pane) sits in a circle, a terminal agent (Claude Code, Codex in a
/// terminal tab) in a continuous rounded square (Leo 2026-11-24, "a small subscript symbol? but
/// wouldn't that look kinda dingleberry-esque?"; the variants it was picked from:
/// `AgentAvatarHostGallery`).
public enum AgentAvatarMark {
    /// A terminal avatar's corner radius as a share of its side (the continuous curve of an app icon).
    public static let tileCornerShare = AgentBrandCatalog.terminalTileCornerShare

    /// `experiments.terminalAgentMark` (off by default, as on the Mac): whether a terminal agent's avatar takes the rounded
    /// square. Off, every avatar keeps its circle; the gallery (`AgentAvatarHostGallery`) passes its host directly.
    public static var terminalShapeEnabled: Bool { UserDefaults.standard.bool(forKey: "experiments.terminalAgentMark") }

    /// The corner radius of an avatar `side` points across: a circle's for a chat, a tile's for a terminal.
    public static func cornerRadius(side: CGFloat, host: AgentAvatarHost) -> CGFloat {
        host == .terminal ? side * tileCornerShare : side / 2
    }

    /// A brand mark's side as a share of the avatar's (the gallery's variants).
    public static let markShare: CGFloat = 0.5
    /// The symbol's point size as a share of the circle's diameter.
    public static let symbolShare: CGFloat = 0.42

    /// The SF Symbol of a harness.
    public static func fallbackSymbol(_ harness: String) -> String {
        switch harness {
        case "claude": "asterisk"
        case "codex": "chevron.left.forwardslash.chevron.right"
        case "cursor": "cursorarrow.rays"
        case "gemini": "sparkles"
        case "opencode": "curlybraces"
        case "terminal": "terminal"
        default: "sparkle"
        }
    }

    /// The symbol image of `harness` for an avatar `side` points across (a template, tinted by its image view).
    public static func symbol(_ harness: String, side: CGFloat) -> UIImage? {
        UIImage(systemName: fallbackSymbol(harness),
                withConfiguration: UIImage.SymbolConfiguration(pointSize: side * symbolShare, weight: .medium))
    }
}

/// The avatar in SwiftUI, by `AgentAvatarMark`'s rule.
public struct AgentAvatar: View {
    private let harness: String
    private let side: CGFloat
    private let host: AgentAvatarHost

    public init(harness: String, side: CGFloat = 32, host: AgentAvatarHost = .chat) {
        self.harness = harness
        self.side = side
        self.host = host
    }

    public var body: some View {
        Image(systemName: AgentAvatarMark.fallbackSymbol(harness))
            .font(.system(size: side * AgentAvatarMark.symbolShare, weight: .medium))
            .frame(width: side, height: side)
            .background(Color.cmuxMobileSurfaceRaised,
                        in: RoundedRectangle(cornerRadius: AgentAvatarMark.cornerRadius(side: side, host: host), style: .continuous))
            .accessibilityHidden(true)
    }
}

/// Where an agent runs, which sets its avatar's outline (`AgentAvatarMark`): `chat`, the native agent
/// chat pane (a circle); `terminal`, a CLI agent in a terminal tab (a rounded square).
public enum AgentAvatarHost: Hashable, Sendable {
    case chat
    case terminal
}
#endif
