import Foundation
public import Observation

/// O(1) incremental sparse indexes maintained directly by ``DaemonStore`` and pushed up from
/// ``TabModel`` on mutations (same zero-Task pattern as `DaemonStore+Unread.swift`).
///
/// Replaces per-workspace `ObservedItems` / `ObservedItemsFeed` background tasks for browser tabs,
/// terminal resources, favicons, folders, attention marks, active work/commands, and agent sessions.
/// While `DaemonStore.overlayLifted == true`, revision bumps are held and flushed once on restore.
@Observable @MainActor
public final class StoreSparseIndex {
    private struct TabFacts: Equatable {
        weak var tab: TabModel?
        var workspaceID: String?
        var isBrowser: Bool
        var terminalResource: String?
        var faviconKey: String? // "\(url ?? "")\t\(faviconURL ?? "")"
        var absFolder: String?
        var hasAttention: Bool
        var isActiveWork: Bool
        var agentSessionKey: String? // "\(host)\t\(session ?? "")"
        var hasGlance: Bool

        static func == (lhs: TabFacts, rhs: TabFacts) -> Bool {
            lhs.workspaceID == rhs.workspaceID && lhs.isBrowser == rhs.isBrowser
                && lhs.terminalResource == rhs.terminalResource && lhs.faviconKey == rhs.faviconKey
                && lhs.absFolder == rhs.absFolder && lhs.hasAttention == rhs.hasAttention
                && lhs.isActiveWork == rhs.isActiveWork && lhs.agentSessionKey == rhs.agentSessionKey
                && lhs.hasGlance == rhs.hasGlance
        }
    }

    /// Bumped only when browser tabs (or their workspace ownership) change.
    public private(set) var browserTabsRevision: UInt64 = 0
    /// Bumped only when terminal resource IDs (`term_…`) change.
    public private(set) var terminalResourceRevision: UInt64 = 0
    /// Bumped only when browser tabs with non-nil `faviconURL` change URL, favicon, or membership.
    public private(set) var faviconsRevision: UInt64 = 0
    /// Bumped only when the set of unique absolute folders across tabs changes.
    public private(set) var foldersRevision: UInt64 = 0
    /// Bumped only when tabs with non-nil `attention.requestID` change (or a marked tab's title/reason changes).
    public private(set) var attentionRevision: UInt64 = 0
    /// Bumped only when tabs with active agent work / program status / presence / foreground command change.
    public private(set) var activeWorkRevision: UInt64 = 0
    /// Bumped only when tabs carrying an `agentSession` come, go, or change host/session.
    public private(set) var agentSessionRevision: UInt64 = 0
    /// Bumped only when tabs eligible for Home agent glances (`agentSession != nil` or live `agent != nil`) change.
    public private(set) var agentGlanceRevision: UInt64 = 0

    @ObservationIgnored private var facts: [ObjectIdentifier: TabFacts] = [:]
    @ObservationIgnored private var browserMap: [ObjectIdentifier: TabModel] = [:]
    @ObservationIgnored private var terminalCounts: [String: Int] = [:]
    @ObservationIgnored private var faviconMap: [ObjectIdentifier: TabModel] = [:]
    @ObservationIgnored private var folderCounts: [String: Int] = [:]
    @ObservationIgnored private var attentionMap: [ObjectIdentifier: TabModel] = [:]
    @ObservationIgnored private var activeWorkMap: [ObjectIdentifier: TabModel] = [:]
    @ObservationIgnored private var agentSessionMap: [ObjectIdentifier: TabModel] = [:]
    @ObservationIgnored private var agentGlanceMap: [ObjectIdentifier: TabModel] = [:]

    @ObservationIgnored private var heldDepth = 0
    @ObservationIgnored private var heldBefore: [ObjectIdentifier: TabFacts?] = [:]
    @ObservationIgnored private var heldForcedBits: UInt16 = 0
    @ObservationIgnored weak var store: DaemonStore?

    private static let bitBrowser: UInt16 = 1 << 0
    private static let bitTerminal: UInt16 = 1 << 1
    private static let bitFavicon: UInt16 = 1 << 2
    private static let bitFolder: UInt16 = 1 << 3
    private static let bitAttention: UInt16 = 1 << 4
    private static let bitActiveWork: UInt16 = 1 << 5
    private static let bitAgentSession: UInt16 = 1 << 6
    private static let bitAgentGlance: UInt16 = 1 << 7

    public init() {}

    nonisolated deinit {}

    // MARK: O(1) / O(sparse) Observed Readers

    public var browserTabs: [(tab: TabModel, workspace: WorkspaceModel)] {
        _ = browserTabsRevision
        return browserMap.values.compactMap { tab in
            guard let ws = unobservedWorkspace(holding: tab) else { return nil }
            return (tab, ws)
        }
    }

    public var terminalResourceIDs: [String] {
        _ = terminalResourceRevision
        return Array(terminalCounts.keys)
    }

    public var faviconTabs: [(tab: TabModel, workspace: WorkspaceModel)] {
        _ = faviconsRevision
        return faviconMap.values.compactMap { tab in
            guard let ws = unobservedWorkspace(holding: tab) else { return nil }
            return (tab, ws)
        }
    }

    public var folders: [String] {
        _ = foldersRevision
        return Array(folderCounts.keys)
    }

    public var attentionTabs: [(tab: TabModel, workspace: WorkspaceModel)] {
        _ = attentionRevision
        return attentionMap.values.compactMap { tab in
            guard let ws = unobservedWorkspace(holding: tab) else { return nil }
            return (tab, ws)
        }
    }

    public var activeWorkTabs: [TabModel] {
        _ = activeWorkRevision
        return Array(activeWorkMap.values)
    }

    public var agentSessionTabs: [(tab: TabModel, workspace: WorkspaceModel)] {
        _ = agentSessionRevision
        return agentSessionMap.values.compactMap { tab in
            guard let ws = unobservedWorkspace(holding: tab) else { return nil }
            return (tab, ws)
        }
    }

    public var agentGlanceTabs: [(tab: TabModel, workspace: WorkspaceModel)] {
        _ = agentGlanceRevision
        return agentGlanceMap.values.compactMap { tab in
            guard let ws = unobservedWorkspace(holding: tab) else { return nil }
            return (tab, ws)
        }
    }

    /// O(1) non-observing parent lookup (reads neither `tabListRevision` nor `workspaces`).
    public func unobservedWorkspace(holding tab: TabModel) -> WorkspaceModel? {
        guard let store else { return nil }
        return store.index.pane(holding: tab).flatMap(store.index.screen(holding:)).flatMap(store.index.workspace(holding:))
    }

    /// O(1) non-observing workspace handle lookup by surface (for `RestoredNewTabPages.shows`).
    public func unobservedWorkspaceHandle(holdingSurface surface: SurfaceID) -> WorkspaceHandle? {
        guard let store, let tab = store.index.tabsBySurface[surface] else { return nil }
        return unobservedWorkspace(holding: tab)?.handle
    }

    // MARK: Hold / Flush (Overlay Coalescing)

    func beginHold() { heldDepth += 1 }

    func endHoldAndFlush() {
        guard heldDepth > 0 else { return }
        heldDepth -= 1
        if heldDepth == 0 { flushDirty() }
    }

    private func recordBeforeHold(_ oid: ObjectIdentifier, old: TabFacts?) {
        guard heldDepth > 0, heldBefore[oid] == nil else { return }
        heldBefore[oid] = old
    }

    private func markDirty(_ bits: UInt16, forced: Bool = false) {
        guard bits != 0 else { return }
        if heldDepth > 0 {
            if forced { heldForcedBits |= bits }
            return
        }
        bump(bits)
    }

    private func flushDirty() {
        var netBits = heldForcedBits
        heldForcedBits = 0
        if !heldBefore.isEmpty {
            let touched = heldBefore
            heldBefore.removeAll(keepingCapacity: true)
            for (oid, before) in touched {
                let after = facts[oid]
                guard before != after else { continue }
                netBits |= Self.diffBits(from: before, to: after)
            }
        }
        if netBits != 0 { bump(netBits) }
    }

    private static func diffBits(from old: TabFacts?, to new: TabFacts?) -> UInt16 {
        var bits: UInt16 = 0
        let oldB = old?.isBrowser ?? false, newB = new?.isBrowser ?? false
        if oldB != newB || (newB && old?.workspaceID != new?.workspaceID) { bits |= bitBrowser }
        if old?.terminalResource != new?.terminalResource { bits |= bitTerminal }
        if old?.faviconKey != new?.faviconKey || (new?.faviconKey != nil && old?.workspaceID != new?.workspaceID) { bits |= bitFavicon }
        if old?.absFolder != new?.absFolder { bits |= bitFolder }
        let oldA = old?.hasAttention ?? false, newA = new?.hasAttention ?? false
        if oldA != newA || (newA && old?.workspaceID != new?.workspaceID) { bits |= bitAttention }
        if (old?.isActiveWork ?? false) != (new?.isActiveWork ?? false) { bits |= bitActiveWork }
        if old?.agentSessionKey != new?.agentSessionKey || (new?.agentSessionKey != nil && old?.workspaceID != new?.workspaceID) { bits |= bitAgentSession }
        let oldG = old?.hasGlance ?? false, newG = new?.hasGlance ?? false
        if oldG != newG || (newG && old?.workspaceID != new?.workspaceID) { bits |= bitAgentGlance }
        return bits
    }

    private func bump(_ bits: UInt16) {
        if (bits & Self.bitBrowser) != 0 { browserTabsRevision &+= 1 }
        if (bits & Self.bitTerminal) != 0 { terminalResourceRevision &+= 1 }
        if (bits & Self.bitFavicon) != 0 { faviconsRevision &+= 1 }
        if (bits & Self.bitFolder) != 0 { foldersRevision &+= 1 }
        if (bits & Self.bitAttention) != 0 { attentionRevision &+= 1 }
        if (bits & Self.bitActiveWork) != 0 { activeWorkRevision &+= 1 }
        if (bits & Self.bitAgentSession) != 0 { agentSessionRevision &+= 1 }
        if (bits & Self.bitAgentGlance) != 0 { agentGlanceRevision &+= 1 }
    }

    // MARK: Incremental Maintenance

    func clearAll() {
        for fact in facts.values { fact.tab?.sparseIndex = nil }
        facts.removeAll(keepingCapacity: true)
        var dirty: UInt16 = 0
        if !browserMap.isEmpty { browserMap.removeAll(keepingCapacity: true); dirty |= Self.bitBrowser }
        if !terminalCounts.isEmpty { terminalCounts.removeAll(keepingCapacity: true); dirty |= Self.bitTerminal }
        if !faviconMap.isEmpty { faviconMap.removeAll(keepingCapacity: true); dirty |= Self.bitFavicon }
        if !folderCounts.isEmpty { folderCounts.removeAll(keepingCapacity: true); dirty |= Self.bitFolder }
        if !attentionMap.isEmpty { attentionMap.removeAll(keepingCapacity: true); dirty |= Self.bitAttention }
        if !activeWorkMap.isEmpty { activeWorkMap.removeAll(keepingCapacity: true); dirty |= Self.bitActiveWork }
        if !agentSessionMap.isEmpty { agentSessionMap.removeAll(keepingCapacity: true); dirty |= Self.bitAgentSession }
        if !agentGlanceMap.isEmpty { agentGlanceMap.removeAll(keepingCapacity: true); dirty |= Self.bitAgentGlance }
        markDirty(dirty, forced: true)
    }

    func indexTab(_ tab: TabModel, workspaceID: String?) {
        tab.sparseIndex = self
        let oid = ObjectIdentifier(tab)
        let old = facts[oid]
        recordBeforeHold(oid, old: old)
        let next = Self.extract(tab, workspaceID: workspaceID)
        applyTransition(oid: oid, tab: tab, old: old, new: next)
        facts[oid] = next
    }

    func removeTab(_ tab: TabModel) {
        let oid = ObjectIdentifier(tab)
        if tab.sparseIndex === self { tab.sparseIndex = nil }
        guard let old = facts.removeValue(forKey: oid) else { return }
        recordBeforeHold(oid, old: old)
        applyTransition(oid: oid, tab: tab, old: old, new: nil)
    }

    /// Called synchronously when a workspace's name/title changes: bumps `attentionRevision` only if
    /// that workspace actually holds a marked attention tab.
    func workspaceDidRename(_ workspace: WorkspaceModel) {
        guard !attentionMap.isEmpty else { return }
        if attentionMap.values.contains(where: { unobservedWorkspace(holding: $0) === workspace }) {
            markDirty(Self.bitAttention, forced: true)
        }
    }

    /// Called synchronously from `TabModel` property `didSet`s when a tracked sparse attribute mutates.
    func tabDidMutate(_ tab: TabModel, notifyAttentionContent: Bool = false, notifyActiveWorkContent: Bool = false) {
        let oid = ObjectIdentifier(tab)
        guard let old = facts[oid] else { return }
        recordBeforeHold(oid, old: old)
        let wsID = unobservedWorkspace(holding: tab)?.id ?? old.workspaceID
        let next = Self.extract(tab, workspaceID: wsID)
        let forceAtt = notifyAttentionContent && (old.hasAttention || next.hasAttention)
        let forceWork = notifyActiveWorkContent && (old.isActiveWork || next.isActiveWork)
        applyTransition(oid: oid, tab: tab, old: old, new: next, forceAttention: forceAtt, forceActiveWork: forceWork)
        if heldDepth > 0 {
            if forceAtt { heldForcedBits |= Self.bitAttention }
            if forceWork { heldForcedBits |= Self.bitActiveWork }
        }
        facts[oid] = next
        if let store {
            let pane = store.index.pane(holding: tab)?.handle
            store.bus.recordTabChanged(tab.id, pane: pane, workspace: wsID)
        }
    }

    private func applyTransition(oid: ObjectIdentifier, tab: TabModel, old: TabFacts?, new: TabFacts?,
                                 forceAttention: Bool = false, forceActiveWork: Bool = false) {
        var dirty: UInt16 = 0
        // 1. Browser
        let oldBrowser = old?.isBrowser ?? false
        let newBrowser = new?.isBrowser ?? false
        if oldBrowser != newBrowser || (newBrowser && old?.workspaceID != new?.workspaceID) {
            if newBrowser { browserMap[oid] = tab } else { browserMap[oid] = nil }
            dirty |= Self.bitBrowser
        }
        // 2. Terminal resource
        if old?.terminalResource != new?.terminalResource {
            if let oldTerm = old?.terminalResource, let c = terminalCounts[oldTerm] {
                if c <= 1 { terminalCounts[oldTerm] = nil; dirty |= Self.bitTerminal } else { terminalCounts[oldTerm] = c - 1 }
            }
            if let newTerm = new?.terminalResource {
                let c = terminalCounts[newTerm] ?? 0
                terminalCounts[newTerm] = c + 1
                if c == 0 { dirty |= Self.bitTerminal }
            }
        }
        // 3. Favicon
        if old?.faviconKey != new?.faviconKey || (new?.faviconKey != nil && old?.workspaceID != new?.workspaceID) {
            if new?.faviconKey != nil { faviconMap[oid] = tab } else { faviconMap[oid] = nil }
            dirty |= Self.bitFavicon
        }
        // 4. Absolute folder
        if old?.absFolder != new?.absFolder {
            if let oldDir = old?.absFolder, let c = folderCounts[oldDir] {
                if c <= 1 { folderCounts[oldDir] = nil; dirty |= Self.bitFolder } else { folderCounts[oldDir] = c - 1 }
            }
            if let newDir = new?.absFolder {
                let c = folderCounts[newDir] ?? 0
                folderCounts[newDir] = c + 1
                if c == 0 { dirty |= Self.bitFolder }
            }
        }
        // 5. Attention
        let oldAtt = old?.hasAttention ?? false
        let newAtt = new?.hasAttention ?? false
        if oldAtt != newAtt || forceAttention || (newAtt && old?.workspaceID != new?.workspaceID) {
            if newAtt { attentionMap[oid] = tab } else { attentionMap[oid] = nil }
            dirty |= Self.bitAttention
        }
        // 6. Active work / running commands
        let oldWork = old?.isActiveWork ?? false
        let newWork = new?.isActiveWork ?? false
        if oldWork != newWork || forceActiveWork {
            if newWork { activeWorkMap[oid] = tab } else { activeWorkMap[oid] = nil }
            dirty |= Self.bitActiveWork
        }
        // 7. Agent session
        if old?.agentSessionKey != new?.agentSessionKey || (new?.agentSessionKey != nil && old?.workspaceID != new?.workspaceID) {
            if new?.agentSessionKey != nil { agentSessionMap[oid] = tab } else { agentSessionMap[oid] = nil }
            dirty |= Self.bitAgentSession
        }
        // 8. Agent glance
        let oldGlance = old?.hasGlance ?? false
        let newGlance = new?.hasGlance ?? false
        if oldGlance != newGlance || (newGlance && old?.workspaceID != new?.workspaceID) {
            if newGlance { agentGlanceMap[oid] = tab } else { agentGlanceMap[oid] = nil }
            dirty |= Self.bitAgentGlance
        }
        markDirty(dirty)
    }

    private static func extract(_ tab: TabModel, workspaceID: String?) -> TabFacts {
        let isBrowser = tab.kind == .browser
        let faviconKey: String? = if isBrowser, let fav = tab.faviconURL { "\(tab.url ?? "")\t\(fav)" } else { nil }
        let absFolder: String? = tab.cwd.flatMap { $0.hasPrefix("/") ? $0 : nil }
        let hasAttention = tab.attention?.requestID != nil
        let isActiveWork = tab.agent != nil || !tab.programStatus.isEmpty || tab.presence != nil
            || tab.commandSinceMs != nil || tab.titleActivity != nil
        let agentSessionKey: String? = tab.agentSession.map { "\($0.host)\t\($0.session ?? "")" }
        let hasGlance = agentSessionKey != nil || (tab.agent != nil && !tab.dead)
        return TabFacts(tab: tab, workspaceID: workspaceID, isBrowser: isBrowser,
                        terminalResource: tab.terminalResourceID?.rawValue, faviconKey: faviconKey,
                        absFolder: absFolder, hasAttention: hasAttention, isActiveWork: isActiveWork,
                        agentSessionKey: agentSessionKey, hasGlance: hasGlance)
    }
}
