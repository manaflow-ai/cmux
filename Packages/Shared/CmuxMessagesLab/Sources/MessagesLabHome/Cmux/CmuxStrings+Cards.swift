import Foundation

/// The chat cards' words (HomeCardRowProvider).
extension CmuxStrings {
    static var cardScreenOpen: String {
        String(localized: "home.card.screen.open", defaultValue: "Open", table: "CmuxHome", bundle: MessagesLabLocalization.bundle)
    }
    static var cardScreenOnline: String {
        String(localized: "home.card.screen.online", defaultValue: "Online", table: "CmuxHome", bundle: MessagesLabLocalization.bundle)
    }
    static var cardScreenOffline: String {
        String(localized: "home.card.screen.offline", defaultValue: "Not reachable", table: "CmuxHome", bundle: MessagesLabLocalization.bundle)
    }
    static var cardScreenChecking: String {
        String(localized: "home.card.screen.checking", defaultValue: "Checking…", table: "CmuxHome", bundle: MessagesLabLocalization.bundle)
    }
    static var cardPageOpen: String {
        String(localized: "home.card.page.open", defaultValue: "Open", table: "CmuxHome", bundle: MessagesLabLocalization.bundle)
    }
    static var cardPageShowPreview: String {
        String(localized: "home.card.page.showPreview", defaultValue: "Show Preview", table: "CmuxHome", bundle: MessagesLabLocalization.bundle)
    }
    static var cardPageLoading: String {
        String(localized: "home.card.page.loading", defaultValue: "Loading…", table: "CmuxHome", bundle: MessagesLabLocalization.bundle)
    }
    static var cardPageNoPreview: String {
        String(localized: "home.card.page.noPreview", defaultValue: "No preview", table: "CmuxHome", bundle: MessagesLabLocalization.bundle)
    }
    static func cardQuestionChose(_ choice: String) -> String {
        String(format: String(localized: "home.card.question.chose", defaultValue: "You chose %@", table: "CmuxHome",
                              bundle: MessagesLabLocalization.bundle), choice)
    }
    static var cardQuestionAnswered: String {
        String(localized: "home.card.question.answered", defaultValue: "Answered", table: "CmuxHome", bundle: MessagesLabLocalization.bundle)
    }
    static var cardQuestionSending: String {
        String(localized: "home.card.question.sending", defaultValue: "Sending…", table: "CmuxHome", bundle: MessagesLabLocalization.bundle)
    }
    static var cardQuestionReplaced: String {
        String(localized: "home.card.question.replaced", defaultValue: "A newer question replaced this one", table: "CmuxHome",
               bundle: MessagesLabLocalization.bundle)
    }
}
