public import Foundation

/// The card's words.
public struct ReadGrantAskStrings {
    public init() {}
    public static func title(_ ask: ReadGrantAsk) -> String {
        switch ask.kind {
        case .read: String(localized: "readGrantAsk.title.read", defaultValue: "\(ask.who) wants to read a folder on this Mac")
        case .owner: String(localized: "readGrantAsk.title.owner", defaultValue: "\(ask.who) wants to use a protected file on this Mac")
        }
    }

    public static func lines(_ ask: ReadGrantAsk, allowsAll: Bool = false) -> [String] {
        switch ask.kind {
        case .read:
            [(ask.folder as NSString).abbreviatingWithTildeInPath,
             allowsAll
                 ? String(localized: "readGrantAsk.note.readAll", defaultValue: "Always Allow This Folder lets it read, list and search this folder and everything in it without asking again. Allow All Reads does that for every folder. It cannot change anything. Remove either in Settings > Devices > Folder Access.")
                 : String(localized: "readGrantAsk.note.read", defaultValue: "Always Allow This Folder lets it read, list and search this folder and everything in it without asking again. It cannot change anything. Remove it in Settings > Devices > Folder Access.")]
        case .owner:
            [ask.action + " " + (ask.paths.isEmpty ? [ask.folder] : ask.paths).map { ($0 as NSString).abbreviatingWithTildeInPath }.joined(separator: ", "),
             String(localized: "readGrantAsk.note.owner", defaultValue: "This touches credentials or startup files. Allow lets this one call run once, within 10 minutes.")]
        }
    }

    public static let allow = String(localized: "readGrantAsk.allowFolder", defaultValue: "Always Allow This Folder")
    public static let allowAll = String(localized: "readGrantAsk.allowAll", defaultValue: "Allow All Reads")
    public static let allowOnce = String(localized: "readGrantAsk.allowOnce", defaultValue: "Allow Once")
    public static let notNow = String(localized: "readGrantAsk.notNow", defaultValue: "Not Now")
    public static let confirmReason = String(localized: "readGrantAsk.confirmReason", defaultValue: "let another of your machines read files on this Mac")
    public static let confirmReasonAll = String(localized: "readGrantAsk.confirmReasonAll", defaultValue: "let another of your machines read any folder on this Mac")
    public static let revokeFailed = String(localized: "readGrantAsk.revokeFailed", defaultValue: "cmux could not remove it.")
    public static let confirmCancelled = String(localized: "readGrantAsk.confirmCancelled", defaultValue: "Not allowed: the confirm was cancelled.")
    public static let confirmUnavailable = String(localized: "readGrantAsk.confirmUnavailable", defaultValue: "This Mac can't ask for Touch ID or your password, so nothing was allowed.")
    public static let notTaken = String(localized: "readGrantAsk.notTaken", defaultValue: "cmux could not save your answer, so nothing was allowed. The request stays open here.")
}
