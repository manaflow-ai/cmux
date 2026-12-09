import Foundation

/// Exhaustive typestate for how a top-region `LayoutSection` renders its workspace items.
///
/// Every layer that inspects top-region workspace items (`SidebarTopProjection`, `SidebarNavigation`,
/// `SidebarView+Sections`, `SidebarModel+ItemOrder`, `SidebarDocBridging`, `SidebarListView+PinMove`,
/// `SidebarListView+PinFlight`) switches exhaustively on this enum so a pinned workspace can NEVER
/// be rendered twice (both block and list) OR stripped from both.
public nonisolated enum TopSectionWorkspaceRenderMode: Hashable, Sendable {
    /// Rendered natively as unified `WorkspaceRowView` nodes inside `SidebarSection(.custom(id)).nodes`
    /// in exact `bandOrder` alongside pinned groups. Never stripped by `SidebarTopProjection`, never
    /// drawn in a `.block` subview, and selected as `.workspace(id)`.
    case unifiedListRows

    /// Rendered as block tiles/rows inside `SidebarRegionView` (`.block(id)`).
    /// Stripped from the workspace list by `SidebarTopProjection` and selected as `.topItem(id)`.
    case blockItems
}

/// Exhaustive slot where a workspace row draws its pin icon.
/// Guarantees every pinned workspace (standalone, pinned in a pinned or unpinned group, sole-member
/// pinned group stand-in, with ownIcon, or with a leading status spinner) always renders a visible pin.
public nonisolated enum PinIconSlot: Hashable, Sendable {
    /// Filled pin in the leading icon column (aligned with Home and pinned group headers),
    /// shifting any custom workspace icon and title by one column.
    case leading
    /// Filled pin in the trailing indicator cluster (fallback when `.ownIcon` mode or a leading
    /// status spinner claims the leading slot).
    case trailing
    /// No pin icon (unpinned or loading placeholder).
    case none
}

/// Exhaustive typestate of a single workspace row's pin presentation in the sidebar.
///
/// Replaces independent booleans (`isPinnedInGroup` + `isPinnedBandRow`) so a row can never
/// simultaneously show two pins, lose its pin glyph in `sec_pinned` or inside a pinned group,
/// or disagree with VoiceOver or hover-Unpin actions.
public nonisolated enum WorkspacePinPresentation: Hashable, Sendable {
    /// Standalone top-level row in the Pinned band (`sec_pinned`).
    case pinnedInBand

    /// Sole-member row standing in for a 1-workspace pinned group (`standsForGroup == true` in `sec_pinned`).
    case pinnedGroupStandIn

    /// Member of a group pinned to that group's top prefix (`extra.pinned`), whether the group itself
    /// is pinned (`Pinned Alpha`) or unpinned (`Group 01`).
    case pinnedInGroup

    /// Regular unpinned workspace row (either loose in a machine list, or an unpinned group member).
    case unpinned

    /// Derives the row's pin presentation from its structural section, group, stand-in flag, and group-pin mark.
    public static func resolve(section: SectionID, group: GroupID?, standsForGroup: Bool = false, isPinnedInGroup: Bool) -> Self {
        let inPinnedBand: Bool = switch section {
        case .pinned, .custom(SidebarDocStore.pinnedSection): true
        case .machine, .custom: false
        }
        if standsForGroup && inPinnedBand { return .pinnedGroupStandIn }
        if group != nil { return isPinnedInGroup ? .pinnedInGroup : .unpinned }
        return inPinnedBand ? .pinnedInBand : .unpinned
    }

    public var isPinned: Bool {
        switch self {
        case .pinnedInBand, .pinnedGroupStandIn, .pinnedInGroup: true
        case .unpinned: false
        }
    }

    /// Whether clicking the leading pin icon directly unpins this workspace.
    /// False for `.pinnedGroupStandIn` because the pin belongs to the group, not the sole member.
    public var leadingPinClickUnpinsWorkspace: Bool {
        switch self {
        case .pinnedInBand, .pinnedInGroup: true
        case .pinnedGroupStandIn, .unpinned: false
        }
    }

    /// Resolves the rendered pin icon slot given competing leading visuals.
    public func iconSlot(hasOwnIcon: Bool, leadsWithOwnIcon: Bool, hasLeadingStatus: Bool, isPlaceholder: Bool) -> PinIconSlot {
        guard isPinned, !isPlaceholder else { return .none }
        if hasLeadingStatus || (hasOwnIcon && leadsWithOwnIcon) {
            return .trailing
        }
        return .leading
    }

    public var isPinnedForAccessibility: Bool { isPinned }
}

/// Single source of truth for sidebar pinning presentation rules.
public nonisolated struct SidebarPinnedState {
    public nonisolated init() {}
    /// How workspace items in `sectionID` render when the sidebar document is active (`usesDocument`).
    public static func workspaceRenderMode(for sectionID: LayoutSectionID, usesDocument: Bool) -> TopSectionWorkspaceRenderMode {
        if usesDocument && sectionID.rawValue == SidebarDocStore.pinnedSection {
            return .unifiedListRows
        }
        return .blockItems
    }
}

public nonisolated extension SidebarLayoutDocument {
    /// The values of every `kind` reference rendered in top-region **blocks** in `room`.
    /// When `usesDocument` is true and `kind == LayoutItemRef.workspaceKind`, sections whose
    /// `SidebarPinnedState.workspaceRenderMode` is `.unifiedListRows` (i.e. `sec_pinned`) are
    /// excluded because those workspaces render natively as list rows and must NOT be stripped.
    func blockRenderedTopValues(kind: String, room: String?, usesDocument: Bool) -> Set<String> {
        Set(
            sections(in: .top, room: room)
                .filter { section in
                    guard kind == LayoutItemRef.workspaceKind else { return true }
                    switch SidebarPinnedState.workspaceRenderMode(for: section.id, usesDocument: usesDocument) {
                    case .unifiedListRows: return false
                    case .blockItems: return true
                    }
                }
                .flatMap(\.items)
                .filter { $0.ref.kind == kind }
                .map(\.ref.value)
        )
    }

    /// The first top-region **block** item showing `ref` in `room`.
    /// Skips `.unifiedListRows` sections for workspace refs so clicking a unified pinned workspace
    /// selects `.workspace(id)` (highlighting its native `WorkspaceRowView`) instead of `.topItem`.
    func blockRenderedTopItem(for ref: LayoutItemRef, room: String?, usesDocument: Bool) -> LayoutItem? {
        sections(in: .top, room: room)
            .filter { section in
                guard ref.kind == LayoutItemRef.workspaceKind else { return true }
                switch SidebarPinnedState.workspaceRenderMode(for: section.id, usesDocument: usesDocument) {
                case .unifiedListRows: return false
                case .blockItems: return true
                }
            }
            .lazy
            .flatMap(\.items)
            .first { $0.ref == ref }
    }
}
