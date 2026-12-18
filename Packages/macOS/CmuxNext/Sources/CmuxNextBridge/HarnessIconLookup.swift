public import CmuxAgentBrands
public import CmuxNextSidebar
public import CmuxNextTabs
public import CmuxNextDaemon

/// Each harness's own icon, drawn for the native surfaces (user 12922): what
/// ``HarnessIconArtwork`` rendered from one `_acpmux/harnesses` reply. A value the tab strip and
/// sidebar mappings take, so they stay pure; its images keep their identity until the list
/// changes, so a snapshot that draws the same icon never redraws it.
public struct HarnessIconLookup: Equatable, Sendable {
    /// No icons (the list is not read yet): every surface keeps its brand mark or kind icon.
    public static let none = HarnessIconLookup()

    /// One harness's drawn icon.
    enum Art: Equatable, Sendable {
        /// An agent mark id: the surfaces' own brand drawing.
        case brand(String)
        /// An SF Symbol name.
        case symbol(String)
        /// A full-color image (an emoji, a PNG or SVG, a monogram).
        case image(TabImage, SidebarFavicon)
    }

    var art: [String: (art: Art, isOwn: Bool)] = [:]

    public static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.art.count == rhs.art.count && lhs.art.allSatisfy { key, value in rhs.art[key].map { $0.art == value.art && $0.isOwn == value.isOwn } ?? false }
    }

    /// The icon to draw for `harness` in place of what its id suggests: the profile's own icon,
    /// or acpmux's pick for a harness whose id names no known mark.
    func custom(for harness: String?) -> Art? {
        guard let harness, let entry = art[harness] else { return nil }
        return entry.isOwn || AgentBrandCatalog.brand(for: harness) == nil ? entry.art : nil
    }

    /// The tab strip's icon for a chat on `harness`, or nil to keep the usual one.
    func tabIcon(for harness: String?) -> TabIcon? {
        custom(for: harness).map(Self.tabIcon)
    }

    /// The tab strip's icon of one drawn icon (a harness's, or a session's own, `AgentTurnStateStore.iconArt(for:)`).
    static func tabIcon(_ art: Art) -> TabIcon {
        switch art {
        case .brand(let brand): .agentMark(brand)
        case .symbol(let name): .symbol(name)
        case .image(let image, _): .image(image)
        }
    }

    /// The sidebar row's agent mark of one drawn icon: a mark id is a brand, anything else the row's `agentIcon`.
    static func sidebarMark(_ art: Art) -> (brand: String?, icon: SidebarAgentIcon?) {
        switch art {
        case .brand(let brand): (brand, nil)
        case .symbol(let name): (nil, .symbol(name))
        case .image(_, let favicon): (nil, .image(favicon))
        }
    }
}

public extension HarnessIcons {
    /// The New Agent Chat buttons' mark (``AgentTrio``): the daemon's `newChatTrio`, the placeholder
    /// trio before any reply, nil when the daemon has no agent to show (the buttons keep their glyph).
    var newChatMark: AgentTrio? {
        let agents = newChatTrio ?? AgentTrio.placeholder
        return agents.isEmpty ? nil : AgentTrio(agents)
    }
}
