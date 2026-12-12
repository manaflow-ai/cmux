import Foundation

/// The Markdown omnibar's Share menu strings (table `FilePages`).
nonisolated enum MarkdownShareStrings {
    static var copyPath: String {
        String(localized: "markdownShare.copyPath", defaultValue: "Copy Path", table: "FilePages", bundle: .module.inAppLanguage)
    }

    static var copyGitHubLink: String {
        String(localized: "markdownShare.copyGitHubLink", defaultValue: "Copy GitHub Link", table: "FilePages", bundle: .module.inAppLanguage)
    }

    static var copyGitHubLinkLastPushed: String {
        String(localized: "markdownShare.copyGitHubLinkLastPushed", defaultValue: "Copy GitHub Link (Last Pushed Version)",
               table: "FilePages", bundle: .module.inAppLanguage)
    }

    static var noGitHubLink: String {
        String(localized: "markdownShare.noGitHubLink", defaultValue: "No GitHub Link: Commit and Push First", table: "FilePages", bundle: .module.inAppLanguage)
    }

    static var copyLiveLink: String {
        String(localized: "markdownShare.copyLiveLink", defaultValue: "Copy Local Live Link", table: "FilePages", bundle: .module.inAppLanguage)
    }

    static var openLiveLink: String {
        String(localized: "markdownShare.openLiveLink", defaultValue: "Open Live Link in Browser", table: "FilePages", bundle: .module.inAppLanguage)
    }

    static var revealInFinder: String {
        String(localized: "markdownShare.revealInFinder", defaultValue: "Reveal in Finder", table: "FilePages", bundle: .module.inAppLanguage)
    }

    static var liveShareLater: String {
        String(localized: "markdownShare.liveShareLater", defaultValue: "Live Share with Presence (Coming Later)", table: "FilePages", bundle: .module.inAppLanguage)
    }
}
