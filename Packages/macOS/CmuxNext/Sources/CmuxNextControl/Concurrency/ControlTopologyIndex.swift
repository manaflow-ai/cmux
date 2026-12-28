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
        var screenCount = 0
        var paneCount = 0
        var tabCount = 0
        for workspace in workspaces {
            screenCount += workspace.screens.count
            for screen in workspace.screens {
                paneCount += screen.panes.count
                for pane in screen.panes {
                    tabCount += pane.tabs.count
                }
            }
        }
        workspaceByKey.reserveCapacity(workspaces.count * 2)
        workspaceByExactID.reserveCapacity(workspaces.count)
        workspaceIndicesByID.reserveCapacity(workspaces.count)
        screenByHandle.reserveCapacity(screenCount)
        paneByKey.reserveCapacity(paneCount * 2)
        paneByHandle.reserveCapacity(paneCount)
        paneWorkspaceIndicesByID.reserveCapacity(paneCount)
        tabByKey.reserveCapacity(tabCount * 2)
        tabByID.reserveCapacity(tabCount)
        tabBySurface.reserveCapacity(tabCount)
        tabByTerminal.reserveCapacity(tabCount)
        tabByTerminalID.reserveCapacity(tabCount)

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
        let utf8 = key.utf8
        guard utf8.count == 36 else { return key }
        var out = [UInt8](repeating: 0, count: 36)
        out[0] = 0x77 // w
        out[1] = 0x69 // i
        out[2] = 0x6E // n
        out[3] = 0x5F // _
        var pos = 0
        var writePos = 4
        for byte in utf8 {
            if pos == 8 || pos == 13 || pos == 18 || pos == 23 {
                guard byte == 0x2D else { return key }
            } else {
                let lowered: UInt8
                if (byte >= 0x30 && byte <= 0x39) || (byte >= 0x61 && byte <= 0x66) {
                    lowered = byte
                } else if byte >= 0x41 && byte <= 0x46 {
                    lowered = byte | 0x20
                } else {
                    return key
                }
                out[writePos] = lowered
                writePos += 1
            }
            pos += 1
        }
        return String(decoding: out, as: UTF8.self)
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
