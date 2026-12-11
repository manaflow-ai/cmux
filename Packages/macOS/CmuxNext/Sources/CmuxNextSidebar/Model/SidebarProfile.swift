public import CmuxNextDesign
import Foundation

/// Stable identifier of a profile (the daemon's profile id).
public nonisolated struct ProfileKey: Hashable, Sendable, Codable, CustomStringConvertible {
    public let rawValue: String
    public init(_ rawValue: String) { self.rawValue = rawValue }
    public var description: String { rawValue }
}

/// One dot in the sidebar's profile bar (plans/cmux-next/data-model.md 7):
/// a named set of workspaces the window can switch to.
public nonisolated struct SidebarProfile: Hashable, Sendable, Identifiable {
    public var id: ProfileKey
    public var name: String
    /// Tint of the dot or icon; nil draws the plain foreground dot.
    public var color: GroupColor?
    /// An SF Symbol name or one emoji shown instead of the dot, or a stored image or SVG asset.
    public var icon: String?
    /// The stored asset `icon` names, drawn as is once read (nil while it loads: the dot).
    public var image: SidebarFavicon?
    /// The Space's default computer when it is not this Mac (remote-spaces-DESIGN.md D1): while the Space is
    /// shown, a row of another computer, this Mac's too, carries its machine mark (D8, S19).
    public var computer: MachineID?
    /// The space's computer needs the person (offline, sign-in, install): a small dot at the mark's corner.
    public var needsAttention: Bool

    public init(id: ProfileKey, name: String, color: GroupColor? = nil, icon: String? = nil, image: SidebarFavicon? = nil,
                computer: MachineID? = nil, needsAttention: Bool = false) {
        self.id = id
        self.computer = computer
        self.name = name
        self.color = color
        self.icon = icon
        self.image = image
        self.needsAttention = needsAttention
    }

    /// Whether `icon` is an emoji (drawn as text) rather than a symbol name.
    public var iconIsEmoji: Bool {
        if case .emoji? = IconValue(wire: icon) { true } else { false }
    }
}
