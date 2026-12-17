import Foundation

/// The titles of the alert a Mac's refusal shows (`onManageFailure`, `onGroupFailure`) and the
/// Stop All Agents toast line, from the Model catalog. They were English literals, so a German
/// phone read "Couldn't rename cmux" under a German alert button. Keys with English defaults:
/// the module also builds on Linux, where only the defaults exist.
public enum ManageFailureText {
    static func rename(_ name: String) -> String {
        String(localized: "mobile.manage.failure.rename", defaultValue: "Couldn't rename \(name)", bundle: .module)
    }
    static func close(_ name: String) -> String {
        String(localized: "mobile.manage.failure.close", defaultValue: "Couldn't close \(name)", bundle: .module)
    }
    static func duplicate(_ name: String) -> String {
        String(localized: "mobile.manage.failure.duplicate", defaultValue: "Couldn't duplicate \(name)", bundle: .module)
    }
    static func delete(_ name: String) -> String {
        String(localized: "mobile.manage.failure.delete", defaultValue: "Couldn't delete \(name)", bundle: .module)
    }
    static func move(_ name: String) -> String {
        String(localized: "mobile.manage.failure.move", defaultValue: "Couldn't move \(name)", bundle: .module)
    }
    static func moveToItsPlace(_ name: String) -> String {
        String(localized: "mobile.manage.failure.moveToItsPlace", defaultValue: "Couldn't move \(name) to its place", bundle: .module)
    }
    static func moveToGroup(_ name: String, group: String) -> String {
        String(localized: "mobile.manage.failure.moveToGroup", defaultValue: "Couldn't move \(name) to \(group)", bundle: .module)
    }
    static func removeFromGroup(_ name: String) -> String {
        String(localized: "mobile.manage.failure.removeFromGroup", defaultValue: "Couldn't remove \(name) from its group", bundle: .module)
    }
    static func makeGroupFor(_ name: String) -> String {
        String(localized: "mobile.manage.failure.makeGroupFor", defaultValue: "Couldn't make a group for \(name)", bundle: .module)
    }
    static func makeGroup(_ name: String) -> String {
        String(localized: "mobile.manage.failure.makeGroup", defaultValue: "Couldn't make the group \(name)", bundle: .module)
    }
    static func merge(_ source: String, into destination: String) -> String {
        String(localized: "mobile.manage.failure.merge", defaultValue: "Couldn't merge \(source) into \(destination)", bundle: .module)
    }
    static func changeColor(_ name: String) -> String {
        String(localized: "mobile.manage.failure.changeColor", defaultValue: "Couldn't change the color of \(name)", bundle: .module)
    }
    static func removeColor(_ name: String) -> String {
        String(localized: "mobile.manage.failure.removeColor", defaultValue: "Couldn't remove the color of \(name)", bundle: .module)
    }
    static func changeIcon(_ name: String) -> String {
        String(localized: "mobile.manage.failure.changeIcon", defaultValue: "Couldn't change the icon of \(name)", bundle: .module)
    }
    static func clearName(_ name: String) -> String {
        String(localized: "mobile.manage.failure.clearName", defaultValue: "Couldn't clear the name of \(name)", bundle: .module)
    }
    static func pin(_ name: String, pinned: Bool) -> String {
        pinned
            ? String(localized: "mobile.manage.failure.pin", defaultValue: "Couldn't pin \(name)", bundle: .module)
            : String(localized: "mobile.manage.failure.unpin", defaultValue: "Couldn't unpin \(name)", bundle: .module)
    }
    static func mark(_ name: String, unread: Bool) -> String {
        unread
            ? String(localized: "mobile.manage.failure.markUnread", defaultValue: "Couldn't mark \(name) as unread", bundle: .module)
            : String(localized: "mobile.manage.failure.markRead", defaultValue: "Couldn't mark \(name) as read", bundle: .module)
    }
    static var sortWorkspaces: String {
        String(localized: "mobile.manage.failure.sort", defaultValue: "Couldn't sort the workspaces", bundle: .module)
    }

    // Stop All Agents' toast line. One agent has its own key, so the English default reads
    // right on Linux; every other count is a plural entry in the catalog.
    static func stopped(_ count: Int) -> String {
        count == 1
            ? String(localized: "mobile.agents.stopAll.stopped.one", defaultValue: "Stopped 1 agent.", bundle: .module)
            : String(localized: "mobile.agents.stopAll.stopped", defaultValue: "Stopped \(count) agents.", bundle: .module)
    }
    static func keptRunning(_ count: Int) -> String {
        count == 1
            ? String(localized: "mobile.agents.stopAll.kept.one",
                     defaultValue: "1 started on the Mac keeps running: stop it on the Mac.", bundle: .module)
            : String(localized: "mobile.agents.stopAll.kept",
                     defaultValue: "\(count) started on the Mac keep running: stop them on the Mac.", bundle: .module)
    }
    static func couldNotStop(_ count: Int) -> String {
        count == 1
            ? String(localized: "mobile.agents.stopAll.failed.one", defaultValue: "Couldn't stop 1.", bundle: .module)
            : String(localized: "mobile.agents.stopAll.failed", defaultValue: "Couldn't stop \(count).", bundle: .module)
    }
}
