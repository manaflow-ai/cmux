package import CmuxNextDesign
import Foundation

/// Strict decoding for the page's declarative native tab-row controls.
package nonisolated struct AgentPaneTabRowTools {
    package nonisolated init() {}
    nonisolated static let maximumTools = 16
    nonisolated static let maximumMenuItems = 32
    nonisolated static let maximumTotalMenuItems = 256
    nonisolated static let maximumDepth = 2
    nonisolated static let maximumText = 64
    nonisolated static let maximumTextBytes = 256
    nonisolated static let maximumToolText = 32
    nonisolated static let maximumToolTextBytes = 128
    nonisolated static let maximumURLBytes = 2048

    nonisolated static func list(_ raw: Any?) -> [PaneTabRowTool]? {
        guard let raw = raw as? [Any], raw.count <= maximumTools else { return nil }
        var tools: [PaneTabRowTool] = []
        tools.reserveCapacity(raw.count)
        var totalMenuItems = 0
        for value in raw {
            guard let parsed = tool(value, totalMenuItems: &totalMenuItems) else { return nil }
            tools.append(parsed)
        }
        return tools
    }

    private nonisolated static func tool(_ raw: Any, totalMenuItems: inout Int) -> PaneTabRowTool? {
        guard let object = raw as? [String: Any],
              let id = text(object["id"]), let symbol = text(object["symbol"]), let label = text(object["label"]),
              object["enabled"] is Bool, object["toggled"] is Bool,
              let enabled = object["enabled"] as? Bool, let toggled = object["toggled"] as? Bool,
              let menuRows = Self.menu(object["menu"], depth: 0, totalMenuItems: &totalMenuItems) else { return nil }
        let badge: String?
        if let rawBadge = object["badge"], !(rawBadge is NSNull) {
            guard let parsed = optionalText(rawBadge) else { return nil }
            badge = parsed
        } else {
            badge = nil
        }
        let glass: Bool
        if let rawGlass = object["glass"] {
            guard let parsed = rawGlass as? Bool else { return nil }
            glass = parsed
        } else {
            glass = false
        }
        let popup: Bool
        if let rawPopup = object["popup"] {
            guard let parsed = rawPopup as? Bool else { return nil }
            popup = parsed
        } else {
            popup = false
        }
        let contextMenu: [PaneTabRowMenuItem]
        if let rawContextMenu = object["contextMenu"] {
            guard let parsed = menu(rawContextMenu, depth: 0, totalMenuItems: &totalMenuItems) else { return nil }
            contextMenu = parsed
        } else {
            contextMenu = []
        }
        let visibleText: String?
        if let rawText = object["text"], !(rawText is NSNull) {
            guard let parsed = optionalToolText(rawText) else { return nil }
            visibleText = parsed
        } else {
            visibleText = nil
        }
        return PaneTabRowTool(id: id, symbol: symbol, label: label, enabled: enabled, toggled: toggled,
                              badge: badge, menu: menuRows, text: visibleText, contextMenu: contextMenu, glass: glass,
                              popup: popup && !menuRows.isEmpty)
    }

    private nonisolated static func menu(_ raw: Any?, depth: Int, totalMenuItems: inout Int) -> [PaneTabRowMenuItem]? {
        guard let raw else { return [] }
        guard depth <= maximumDepth, let list = raw as? [Any], list.count <= maximumMenuItems else { return nil }
        var rows: [PaneTabRowMenuItem] = []
        rows.reserveCapacity(list.count)
        for value in list {
            totalMenuItems += 1
            guard totalMenuItems <= maximumTotalMenuItems,
                  let parsed = item(value, depth: depth, totalMenuItems: &totalMenuItems) else { return nil }
            rows.append(parsed)
        }
        return rows
    }

    private nonisolated static func item(_ raw: Any, depth: Int, totalMenuItems: inout Int) -> PaneTabRowMenuItem? {
        guard let object = raw as? [String: Any], let id = text(object["id"]), let label = text(object["label"]),
              object["enabled"] is Bool, let enabled = object["enabled"] as? Bool,
              let children = menu(object["children"], depth: depth + 1, totalMenuItems: &totalMenuItems) else { return nil }
        let checked: Bool?
        if let rawChecked = object["checked"], !(rawChecked is NSNull) {
            guard let parsed = optionalBool(rawChecked) else { return nil }
            checked = parsed
        } else {
            checked = nil
        }
        let role: String?
        if let rawRole = object["role"], !(rawRole is NSNull) {
            guard let parsed = optionalRole(rawRole) else { return nil }
            role = parsed
        } else {
            role = nil
        }
        let separatorBefore: Bool
        if let rawSeparator = object["separatorBefore"], !(rawSeparator is NSNull) {
            guard let parsed = rawSeparator as? Bool else { return nil }
            separatorBefore = parsed
        } else {
            separatorBefore = false
        }
        let url: String?
        if let rawURL = object["url"], !(rawURL is NSNull) {
            guard let parsed = optionalURL(rawURL) else { return nil }
            url = parsed
        } else {
            url = nil
        }
        return PaneTabRowMenuItem(id: id, label: label, enabled: enabled, checked: checked, role: role,
                                  separatorBefore: separatorBefore, children: children, url: url)
    }

    private nonisolated static func text(_ value: Any?) -> String? {
        guard let value = value as? String, !value.isEmpty,
              value.utf8.count <= maximumTextBytes, value.count <= maximumText else { return nil }
        return value
    }

    private nonisolated static func optionalText(_ value: Any?) -> String? {
        guard let value, !(value is NSNull) else { return nil }
        return text(value)
    }

    private nonisolated static func optionalToolText(_ value: Any?) -> String? {
        guard let value, !(value is NSNull), let value = value as? String,
              !value.isEmpty, !value.contains(where: \.isNewline),
              value.utf8.count <= maximumToolTextBytes, value.count <= maximumToolText else { return nil }
        return value
    }

    private nonisolated static func optionalURL(_ value: Any?) -> String? {
        guard let value, !(value is NSNull), let value = value as? String,
              value.utf8.count <= maximumURLBytes,
              !value.unicodeScalars.contains(where: { $0.value < 0x20 || $0.value == 0x7F }),
              let url = URL(string: value), let scheme = url.scheme?.lowercased(),
              (scheme == "http" || scheme == "https"), url.host != nil else { return nil }
        return value
    }

    private nonisolated static func optionalBool(_ value: Any?) -> Bool? {
        guard let value, !(value is NSNull) else { return nil }
        return value as? Bool
    }

    private nonisolated static func optionalRole(_ value: Any?) -> String? {
        guard let value, !(value is NSNull) else { return nil }
        guard let value = text(value), value == "destructive" else { return nil }
        return value
    }

    /// Switching to a cold chat selects its model before the page has sent its first tool list.
    /// Keep just the shared icons in their slots until then. No menu, badge, toggle, or action
    /// belongs to the incoming chat yet. A published [] is authoritative, including in Inspector.
    package static func loading(_ previous: [PaneTabRowTool], forChat: Bool) -> [PaneTabRowTool] {
        guard forChat else { return [] }
        return previous.compactMap { tool in
            switch tool.id {
            case "summary", "inspector", "terminal", "splitDown", "browser", "changes", "files", "preview", "newTab", "chat-menu":
                PaneTabRowTool(id: tool.id, symbol: tool.symbol, label: tool.label, enabled: false, glass: tool.glass)
            default: nil
            }
        }
    }
}
