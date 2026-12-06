import Foundation

/// The action cards' words (HomeActionCardRowProvider).
extension CmuxStrings {
    static var actionCardDevBuild: String {
        String(localized: "home.actionCard.devBuild", defaultValue: "Dev build", table: "CmuxHome", bundle: MessagesLabLocalization.bundle)
    }
    static func actionCardDevBuildPR(_ number: Int) -> String {
        String(format: String(localized: "home.actionCard.devBuildPR", defaultValue: "PR #%lld dev build", table: "CmuxHome", bundle: MessagesLabLocalization.bundle), number)
    }
    static var actionCardOpen: String {
        String(localized: "home.actionCard.open", defaultValue: "Open", table: "CmuxHome", bundle: MessagesLabLocalization.bundle)
    }
    static var actionCardShow: String {
        String(localized: "home.actionCard.show", defaultValue: "Show", table: "CmuxHome", bundle: MessagesLabLocalization.bundle)
    }
    static var actionCardRetry: String {
        String(localized: "home.actionCard.retry", defaultValue: "Retry", table: "CmuxHome", bundle: MessagesLabLocalization.bundle)
    }
    static var actionCardAbsent: String {
        String(localized: "home.actionCard.absent", defaultValue: "Not downloaded", table: "CmuxHome", bundle: MessagesLabLocalization.bundle)
    }
    static var actionCardInstalled: String {
        String(localized: "home.actionCard.installed", defaultValue: "Downloaded", table: "CmuxHome", bundle: MessagesLabLocalization.bundle)
    }
    static var actionCardChecking: String {
        String(localized: "home.actionCard.checking", defaultValue: "Checking", table: "CmuxHome", bundle: MessagesLabLocalization.bundle)
    }
    static var actionCardDownloading: String {
        String(localized: "home.actionCard.downloading", defaultValue: "Downloading", table: "CmuxHome", bundle: MessagesLabLocalization.bundle)
    }
    static var actionCardPreparing: String {
        String(localized: "home.actionCard.preparing", defaultValue: "Preparing", table: "CmuxHome", bundle: MessagesLabLocalization.bundle)
    }
    static var actionCardFleet: String {
        String(localized: "home.actionCard.fleet", defaultValue: "Building on the fleet", table: "CmuxHome", bundle: MessagesLabLocalization.bundle)
    }
    static var actionCardOpening: String {
        String(localized: "home.actionCard.opening", defaultValue: "Opening", table: "CmuxHome", bundle: MessagesLabLocalization.bundle)
    }
    static var actionCardOpened: String {
        String(localized: "home.actionCard.opened", defaultValue: "Opened", table: "CmuxHome", bundle: MessagesLabLocalization.bundle)
    }
    static var actionCardFailed: String {
        String(localized: "home.actionCard.failed", defaultValue: "Failed", table: "CmuxHome", bundle: MessagesLabLocalization.bundle)
    }
    static var actionCardNoOpener: String {
        String(localized: "home.actionCard.noOpener", defaultValue: "cmux hq is not running", table: "CmuxHome", bundle: MessagesLabLocalization.bundle)
    }
    static var actionCardUnavailable: String {
        String(localized: "home.actionCard.unavailable", defaultValue: "Not in the build cache", table: "CmuxHome", bundle: MessagesLabLocalization.bundle)
    }
    static func actionCardSuperseded(_ newer: String) -> String {
        String(format: String(localized: "home.actionCard.superseded", defaultValue: "Replaced by %@", table: "CmuxHome", bundle: MessagesLabLocalization.bundle), newer)
    }
}
