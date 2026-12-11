import AppKit
import CmuxNextSettings
import os

/// Window invariants checked after every membership transition and
/// reported by `debug.windows` (and in `debug.focus`): a window exists only
/// while it owns at least one workspace, every workspace has one window,
/// and controllers match the registry. The only window without a workspace
/// allowed is the unregistered launch window while it shows the daemon's
/// connecting state.
enum WindowInvariants {
    static func problems(_ manager: WindowManager) -> [String] {
        let value = manager.registry.value
        var problems = value.violations()
        for controller in manager.controllers where controller.state.id != manager.launchWindowID {
            let id = controller.state.id
            guard let window = value.window(id) else {
                problems.append("window \(id) is on screen but not registered")
                continue
            }
            if !window.isOpen { problems.append("window \(id) is on screen but closed") }
            if window.workspaceIDs.isEmpty { problems.append("window \(id) has 0 workspaces") }
            if manager.awaitingContent[id] == nil, !window.workspaceIDs.isEmpty, !manager.hasMirroredWorkspace(window) {
                problems.append("window \(id) is presented but none of its workspaces is mirrored")
            }
        }
        for window in value.openWindows where manager.controller(for: window.id) == nil && !manager.deferredWindows.contains(window.id) {
            problems.append("open window \(window.id) has no controller")
        }
        return problems
    }

    /// `debug.windows`: every registered window and whether the invariants hold.
    static func report(_ manager: WindowManager) -> JSONValue {
        let value = manager.registry.value
        let problems = problems(manager)
        return .object([
            "windows": .array(value.windows.map { window -> JSONValue in
                let controller = manager.controller(for: window.id)
                var fields = pageFields(state: manager.states[window.id], controller: controller)
                fields["drawn"] = controller?.content.map { .string($0.workspace.id) } ?? .null // the workspace the window draws (nil: a page or the waiting view)
                return .object(fields.merging([
                    "id": .string(window.id),
                    "open": .bool(window.isOpen),
                    "workspaces": .array(window.workspaceIDs.map(JSONValue.string)),
                    "guests": .array(window.guests.sorted().map(JSONValue.string)), // another window's, shown here too
                    "space": manager.states[window.id].map { .string($0.profileID.rawValue) } ?? .null,
                    "selected": manager.states[window.id]?.workspaceID.map(JSONValue.string) ?? .null,
                    "has_controller": .bool(controller != nil),
                    "visible": .bool(controller?.window?.isVisible ?? false),
                    "awaiting_content": .bool(manager.awaitingContent[window.id] != nil),
                ]) { _, new in new })
            }),
            "recency": .array(value.recency.map(JSONValue.string)),
            // The window server's order of the shown windows: a debug read (the app keeps `recency`).
            "z_order": .array(NSApp.orderedWindows.compactMap { w in manager.controllers.first { $0.window === w }.map { .string($0.state.id) } }),
            "launch_window": manager.launchWindowID.map(JSONValue.string) ?? .null,
            "controllers": .number(Double(manager.controllers.count)),
            "problems": .array(problems.map(JSONValue.string)),
            "violations_seen": .number(Double(manager.invariantViolations)),
            "consistent": .bool(problems.isEmpty),
        ])
    }

    /// The page fields of one window in `debug.windows`.
    /// `page` is the window state's top page, `shown_page` the one drawn.
    static func pageFields(state: WindowState?, controller: WindowController?) -> [String: JSONValue] {
        ["page": state?.page.map { .string($0.rawValue) } ?? .null,
         "shown_page": controller?.shownTopPage.map { .string($0.rawValue) } ?? .null]
    }

    static let logger = Logger(subsystem: "com.cmuxterm.app.next", category: "app.windows")
}
