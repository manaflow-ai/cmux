public import CoreGraphics
public import Foundation
public import Observation

/// Snapshot of live data across every drawer mode, pushed event-driven by the App layer.
public nonisolated struct SidebarDrawerContent: Hashable, Sendable {
    public var threads: [SidebarDrawerItem]
    public var activity: [SidebarDrawerItem]
    public var inbox: [SidebarDrawerItem]
    public var spaces: [SidebarDrawerItem]
    public var archived: [SidebarDrawerItem]

    public init(threads: [SidebarDrawerItem] = [], activity: [SidebarDrawerItem] = [],
                inbox: [SidebarDrawerItem] = [], spaces: [SidebarDrawerItem] = [],
                archived: [SidebarDrawerItem] = []) {
        self.threads = threads
        self.activity = activity
        self.inbox = inbox
        self.spaces = spaces
        self.archived = archived
    }

    public func items(for mode: SidebarDrawerMode) -> [SidebarDrawerItem] {
        switch mode {
        case .threads: threads
        case .activity: activity
        case .inbox: inbox
        case .spaces: spaces
        case .archived: archived
        }
    }

    /// Attention badge count shown on a mode's rail tile.
    public func badgeCount(for mode: SidebarDrawerMode) -> Int {
        switch mode {
        case .threads: threads.count(where: \.needsAttention)
        case .activity: activity.count(where: \.needsAttention)
        case .inbox: inbox.count(where: \.needsAttention)
        case .spaces, .archived: 0
        }
    }

    /// Total actionable items across inbox and activity for the collapsed footer indicator dot.
    public var totalAttentionCount: Int {
        max(badgeCount(for: .inbox), badgeCount(for: .activity))
    }
}

/// User actions emitted from inside the sidebar drawer back to the App layer.
public nonisolated enum SidebarDrawerAction: Hashable, Sendable {
    case open(SidebarDrawerItem)
    case markRead(SidebarDrawerItem)
    case markAllRead(SidebarDrawerMode)
    case answer(sessionID: String, requestID: String, allow: Bool)
    case restoreArchived(String)
}

/// Per-window observable state for the swipe-in sidebar drawer.
@Observable @MainActor
public final class SidebarDrawerState {
    public static let railWidth: CGFloat = 76
    public static let minDetailWidth: CGFloat = 316
    public static let defaultWidth: CGFloat = railWidth + minDetailWidth
    public static let maxWidth: CGFloat = 560

    public var isOpen = false
    public var mode: SidebarDrawerMode = .threads
    public var content = SidebarDrawerContent()
    /// User-dragged width while the drawer is open; nil derives from the base sidebar width.
    public var customWidth: CGFloat?

    @ObservationIgnored public var onAction: ((SidebarDrawerAction) -> Void)?

    public init() {}

    public func resolvedWidth(baseSidebarWidth: CGFloat) -> CGFloat {
        let base = customWidth ?? max(Self.defaultWidth, baseSidebarWidth + Self.railWidth + 48)
        return min(max(base, Self.defaultWidth), Self.maxWidth)
    }

    public func toggle(mode: SidebarDrawerMode? = nil) {
        if let mode {
            if isOpen, self.mode == mode {
                isOpen = false
            } else {
                self.mode = mode
                isOpen = true
            }
        } else {
            isOpen.toggle()
        }
    }
}
