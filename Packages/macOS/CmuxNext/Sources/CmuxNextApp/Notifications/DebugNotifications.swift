import AppKit
import CmuxNextDesign
import CmuxNextNotifications
import CmuxNextSettings

/// `debug.notifications`: unread tabs with their source, the attention marks
/// each window draws, banners asked for, the arrival and dismissal log, and
/// the live preferences. `{"action": "click", "surface": <handle>}` runs the
/// banner click path (`DesktopNotifier.open`), for windows no one can click;
/// `{"action": "reply", "surface": <handle>, "id": <banner id>, "text": <text>}` runs a reply
/// banner's Send (`DesktopNotifier.reply`).
/// `{"action": "allow" | "deny", "surface": <handle>, "id": <banner id>}` runs an approval
/// banner's Allow once or Deny (`DesktopNotifier.approve`).
/// `{"action": "mark_read", "surface": <handle>, "id": <banner id>}` runs a banner's Mark as Read
/// (`DesktopNotifier.markRead`).
/// `{"action": "dismiss_highlight", "workspace": <id>}` hides that
/// workspace's attention rings until a newer notification (cx-epgo).
enum DebugNotifications {
    @MainActor
    static func handle(_ params: [String: JSONValue], services: AppServices) -> JSONValue {
        let center = services.notifications
        if params["action"]?.stringValue == "click" {
            let surface = params["surface"]?.doubleValue.map { UInt64($0) }
            center.desktop.open(id: params["id"]?.stringValue ?? "", surface: surface)
        }
        if params["action"]?.stringValue == "reply", let text = params["text"]?.stringValue {
            let surface = params["surface"]?.doubleValue.map { UInt64($0) }
            center.desktop.reply(id: params["id"]?.stringValue ?? "", surface: surface, text: text)
        }
        if let action = params["action"]?.stringValue, ["allow", "deny", "always_allow"].contains(action) {
            let surface = params["surface"]?.doubleValue.map { UInt64($0) }
            center.desktop.approve(id: params["id"]?.stringValue ?? "", surface: surface, allow: action != "deny", always: action == "always_allow")
        }
        if params["action"]?.stringValue == "mark_read" {
            let surface = params["surface"]?.doubleValue.map { UInt64($0) }
            center.desktop.markRead(id: params["id"]?.stringValue ?? "", surface: surface)
        }
        let store = services.daemon.store
        // `{"action": "dismiss_highlight", "workspace": <id>}`: the Dismiss Highlight path (cx-epgo).
        if params["action"]?.stringValue == "dismiss_highlight", let id = params["workspace"]?.stringValue,
           let workspace = store.workspaces.first(where: { $0.id == id }) {
            center.dismissHighlight(workspace)
        }
        var unread: [JSONValue] = []
        for workspace in store.workspaces {
            for screen in workspace.screens {
                for pane in screen.panes {
                    for tab in pane.tabs where tab.hasUnread {
                        unread.append([
                            "workspace": .string(workspace.id), "pane": .string(pane.id), "tab": .string(tab.id),
                            "surface": .number(Double(tab.surface.rawValue)),
                            "notification": .number(Double(tab.notification?.notification.rawValue ?? 0)),
                            "source": .string(center.source(of: tab).rawValue),
                        ])
                    }
                }
            }
        }
        let windows: [JSONValue] = services.windows.controllers.map { controller in
            let marks = controller.content?.layoutModel.attention ?? [:]
            return [
                "id": .string(controller.state.id), "window_key": .bool(controller.focus.state.windowKey), "viewed": .bool(NotificationCenterService.shownFocus(controller).flatMap(\.tab).map { center.isViewed($0) } ?? false),
                "attention": .array(marks.keys.sorted().map { .string($0.rawValue) }),
                "focused_tab": NotificationCenterService.shownFocus(controller).flatMap(\.tab).map(JSONValue.string) ?? .null,
            ]
        }
        let prefs = center.preferences
        let attention = DesignSettings.shared.attention
        return [
            "unread": .array(unread),
            "windows": .array(windows),
            "banners": .array(center.desktop.posted.map(banner)),
            "authorization": .string(center.desktop.authorization),
            "log": .array(center.log.map(JSONValue.string)),
            "output": .object(services.environment.output.report.mapValues(JSONValue.number)), // the standard error writer's lines: written, dropped, waiting, and how long they waited (OutputLines)
            "feed_log": .array((center.feedDriver?.log ?? []).map(JSONValue.string)),
            "dock_badge": center.dockBadge.label.map(JSONValue.string) ?? .null,
            "dismissed_highlights": .object(Dictionary(uniqueKeysWithValues: center.dismissedHighlights.map { key, value in
                ("\(key.machine):\(key.session ?? ""):\(key.id)", .number(Double(value)))
            })),
            "highlight_look": .string(AttentionHighlightLook.tunable.value.rawValue),
            "preferences": [
                "dismissal": .string(prefs.dismissal.rawValue), "desktop": .string(prefs.desktop.rawValue),
                "sound": .string(prefs.sound), "muted_workspaces": .array(prefs.mutedWorkspaces.sorted().map(JSONValue.string)),
                "attention_style": .string(attention.style.rawValue), "attention_width": .number(Double(attention.width)),
                "shows_on_tab": .bool(attention.showsOnTab), "shows_on_sidebar": .bool(attention.showsOnSidebar),
            ],
        ]
    }

    /// One banner the app asked for, as `notifications.banners` lists it (`Posted.controlJSON`), with
    /// its status badge (`attachment`: byte count and the PNG as base64, null when the banner had none).
    static func banner(_ banner: DesktopNotifier.Posted) -> JSONValue {
        var fields = banner.controlJSON.objectValue ?? [:]
        fields["attachment"] = banner.attachment.map { ["bytes": .number(Double($0.count)), "png_base64": .string($0.base64EncodedString())] } ?? .null
        return .object(fields)
    }
}
