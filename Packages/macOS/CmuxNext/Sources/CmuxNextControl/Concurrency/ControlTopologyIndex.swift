import Foundation
struct ControlTopologyIndex: Sendable {
    struct ScreenRef: Sendable { let workspace: Int; let screen: Int }
    struct PaneRef: Sendable { let workspace: Int; let screen: Int; let pane: Int }
    struct TabRef: Sendable { let workspace: Int; let screen: Int; let pane: Int; let tab: Int }

    let workspaceByKey: [String: Int]
    let workspaceByExactID: [String: Int]
    let workspaceIndicesByID: [String: [Int]]
    let screenByHandle: [String: ScreenRef]
    let paneByKey: [String: PaneRef]
    let paneByHandle: [String: PaneRef]
    let paneWorkspaceIndicesByID: [String: [Int]]
    let tabByKey: [String: TabRef]
    let tabByID: [String: TabRef]
    let tabBySurface: [String: TabRef]
    let tabByTerminal: [String: TabRef]
    let tabByTerminalID: [String: TabRef]

    init(_ workspaces: [ControlWorkspaceInfo]) {
        var workspaceByKey: [String: Int] = [:]
        var workspaceByExactID: [String: Int] = [:]
        var workspaceIndicesByID: [String: [Int]] = [:]
        var screenByHandle: [String: ScreenRef] = [:]
        var paneByKey: [String: PaneRef] = [:]
        var paneByHandle: [String: PaneRef] = [:]
        var paneWorkspaceIndicesByID: [String: [Int]] = [:]
        var tabByKey: [String: TabRef] = [:]
        var tabByID: [String: TabRef] = [:]
        var tabBySurface: [String: TabRef] = [:]
        var tabByTerminal: [String: TabRef] = [:]
        var tabByTerminalID: [String: TabRef] = [:]
        workspaceByKey.reserveCapacity(workspaces.count * 2)
        workspaceByExactID.reserveCapacity(workspaces.count)
        workspaceIndicesByID.reserveCapacity(workspaces.count)

        for (wi, workspace) in workspaces.enumerated() {
            if workspaceByKey[workspace.id] == nil { workspaceByKey[workspace.id] = wi }
            if workspaceByKey[workspace.handle] == nil { workspaceByKey[workspace.handle] = wi }
            if let resource = workspace.resourceID, workspaceByKey[resource] == nil { workspaceByKey[resource] = wi }
            if workspaceByExactID[workspace.id] == nil { workspaceByExactID[workspace.id] = wi }
            workspaceIndicesByID[workspace.id, default: []].append(wi)

            for (si, screen) in workspace.screens.enumerated() {
                if screenByHandle[screen.handle] == nil {
                    screenByHandle[screen.handle] = ScreenRef(workspace: wi, screen: si)
                }
                for (pi, pane) in screen.panes.enumerated() {
                    let paneRef = PaneRef(workspace: wi, screen: si, pane: pi)
                    if paneByKey[pane.id] == nil { paneByKey[pane.id] = paneRef }
                    if paneByKey[pane.handle] == nil { paneByKey[pane.handle] = paneRef }
                    if paneByHandle[pane.handle] == nil { paneByHandle[pane.handle] = paneRef }
                    paneWorkspaceIndicesByID[pane.id, default: []].append(wi)

                    for (ti, tab) in pane.tabs.enumerated() {
                        let tabRef = TabRef(workspace: wi, screen: si, pane: pi, tab: ti)
                        if tabByKey[tab.id] == nil { tabByKey[tab.id] = tabRef }
                        if tabByKey[tab.surface] == nil { tabByKey[tab.surface] = tabRef }
                        if tabByID[tab.id] == nil { tabByID[tab.id] = tabRef }
                        if tabBySurface[tab.surface] == nil { tabBySurface[tab.surface] = tabRef }
                        if let term = tab.terminalID {
                            if tabByTerminal[term] == nil { tabByTerminal[term] = tabRef }
                            if tabByTerminalID[term] == nil { tabByTerminalID[term] = tabRef }
                        }
                        if let termRes = tab.terminalResourceID, tabByTerminal[termRes] == nil {
                            tabByTerminal[termRes] = tabRef
                        }
                    }
                }
            }
        }
        self.workspaceByKey = workspaceByKey
        self.workspaceByExactID = workspaceByExactID
        self.workspaceIndicesByID = workspaceIndicesByID
        self.screenByHandle = screenByHandle
        self.paneByKey = paneByKey
        self.paneByHandle = paneByHandle
        self.paneWorkspaceIndicesByID = paneWorkspaceIndicesByID
        self.tabByKey = tabByKey
        self.tabByID = tabByID
        self.tabBySurface = tabBySurface
        self.tabByTerminal = tabByTerminal
        self.tabByTerminalID = tabByTerminalID
    }
}

/// Which window, workspace, pane, and tab have focus (app-local state).
public struct ControlFocus: Sendable, Hashable {
    public var windowID: String?
    public var workspaceID: String?
    public var paneID: String?
    public var tabID: String?

    public init(windowID: String? = nil, workspaceID: String? = nil, paneID: String? = nil, tabID: String? = nil) {
        self.windowID = windowID
        self.workspaceID = workspaceID
        self.paneID = paneID
        self.tabID = tabID
    }
}

public struct ControlWindowInfo: Sendable, Hashable {
    public var id: String
    /// Workspace shown.
    public var workspaceID: String?
    /// Every workspace the window's sidebar lists, in order (each workspace
    /// belongs to exactly one window).
    public var workspaceIDs: [String]
    public var isKey: Bool
    public var isVisible: Bool
    public var focusedPaneID: String?
    /// Kept off screen: a saved window none of whose workspaces a machine
    /// reports yet, or a Cloud window waiting for its machine.
    public var isHidden = false
    /// The workspaces the window's sidebar shows now (its current room,
    /// reported by a machine); nil means all of `workspaceIDs`.
    public var visibleWorkspaceIDs: [String]?

    /// The typed id clients print and pass (`win_<32 hex>`), derived
    /// bijectively from the stored UUID; `id` stays the record key.
    public var publicID: String { Self.publicID(forKey: id) }

    public static let publicPrefix = "win_"

    public static func publicID(forKey key: String) -> String {
        guard let uuid = UUID(uuidString: key) else { return key }
        return publicPrefix + uuid.uuidString.lowercased().replacingOccurrences(of: "-", with: "")
    }

    public init(id: String, workspaceID: String?, workspaceIDs: [String] = [], isKey: Bool, isVisible: Bool, focusedPaneID: String?) {
        self.id = id
        self.workspaceID = workspaceID
        self.workspaceIDs = workspaceIDs
        self.isKey = isKey
        self.isVisible = isVisible
        self.focusedPaneID = focusedPaneID
    }
}
