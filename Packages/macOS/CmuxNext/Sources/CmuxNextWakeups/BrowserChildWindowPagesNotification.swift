public import Foundation

/// Notification and `userInfo` key constants for child-window browser page occlusion updates.
/// Shared here so both `CmuxNextPages` and `CmuxNextBrowserCore` read one source of truth without coupling.
public let browserChildWindowPagesNeedUpdateName = Notification.Name("CmuxBrowserChildWindowPagesNeedUpdate")
public let browserPagesForceUpdateKeyName = "force"
public let browserPagesGeometryOnlyKeyName = "geometryOnly"
