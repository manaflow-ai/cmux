public import Foundation

/// Fixed URLs the app builds from literals. `URL(string:)` is optional, so a
/// literal goes through `url`, which never traps: a literal that did not
/// parse would become a file URL of the same text. StaticURLTests checks
/// that every case parses, so that fallback is never taken.
public nonisolated enum StaticURL: String, CaseIterable {
    case documentation = "https://cmux.com/next/docs"
    case pricing = "https://cmux.com/next/pricing"
    /// Help > Troubleshooting and Support: docs, Discord, GitHub issues and email in one page.
    case support = "https://cmux.com/support"
    /// The cmux Discord (Manaflow's server; the invite README.md and cmux.com link).
    case discord = "https://discord.gg/xsgFEVrWCZ"
    /// cmux's own X account, @cmux (user 2026-10-27: "we have @cmux now").
    case x = "https://x.com/cmux"
    case github = "https://github.com/manaflow-ai/cmux"
    case blank = "about:blank"

    public var url: URL { URL(string: rawValue) ?? URL(fileURLWithPath: rawValue) }

    /// Help > Documentation's page: cmux.com/next/docs, or `topic`'s page under it when the topic is a plain path
    /// (letters, digits, `-`, `_`, `/`); anything else opens the docs home.
    private static let allowedTopicChars = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-_/"))
    private static let topicTrimChars = CharacterSet(charactersIn: "/ ")

    public static func documentationURL(topic: String?) -> URL {
        var url = StaticURL.documentation.url
        if let topic = topic?.trimmingCharacters(in: Self.topicTrimChars), !topic.isEmpty,
           topic.unicodeScalars.allSatisfy(Self.allowedTopicChars.contains) {
            url.append(path: topic)
        }
        return url
    }
}
