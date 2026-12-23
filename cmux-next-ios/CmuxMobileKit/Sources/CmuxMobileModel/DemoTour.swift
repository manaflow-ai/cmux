// DEBUG and Demo builds only, as the rest of the mock content.
#if DEBUG
import Foundation

/// How much sample content setup's intro pictures show (`CMUX_MOBILE_DEMO_TOUR`), by the height of the
/// display they are taken on: what fits between the screen's bars, so no line is caught half under one.
public enum DemoTour: String, Sendable {
    /// An iPhone SE, iPhone Duo folded or turned, an iPad mini turned.
    case compact
    /// Every other iPhone, iPhone Duo unfolded, an 11-inch iPad turned.
    case regular
    /// An upright iPad, and the largest one turned.
    case tall

    /// Nil outside the captures: the demo shows all it has.
    public static let current = ProcessInfo.processInfo.environment["CMUX_MOBILE_DEMO_TOUR"].flatMap(DemoTour.init(rawValue:))

    /// The last messages of Chief's sample conversation.
    public var chiefMessages: Int {
        switch self {
        case .compact: 4
        case .regular: 6
        case .tall: 8
        }
    }

    /// Sample workspaces that would sit behind the list's floating buttons.
    public var hiddenWorkspaces: Set<String> {
        switch self {
        case .compact: ["ws-design", "ws-blog", "ws-release"]
        case .regular: ["ws-blog", "ws-release"]
        case .tall: []
        }
    }
}
#endif
