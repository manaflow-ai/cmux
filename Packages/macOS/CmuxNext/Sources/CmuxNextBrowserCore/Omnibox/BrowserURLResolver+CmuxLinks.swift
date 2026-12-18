public import Foundation

extension BrowserURLResolver {
    // Keep even incomplete app addresses out of search, suggestions and prediction.
    // The existing Mac Screen and Stashed Tabs pages retain their own browser routes.
    // Keep the New Tab field's newTabIntent.ts in sync. Only link.open parses IDs.
    private nonisolated static let localLink = try? NSRegularExpression(
        pattern: #"\b(?:cmux:(?!//(?:mac-screen|stashed)(?:[/?#]|$))|cmux-(?:nightly|dev(?:-[a-z0-9.-]+)?):|https://(?:www\.)?cmux\.com(?::[0-9]*)?/(?:[a-z]{2}(?:-[a-z]{2})?/)?deeplink/artifact(?:[/?#]|$))"#,
        options: .caseInsensitive
    )

    private static func localLinkRange(_ text: String) -> NSRange? {
        guard text.contains(":") else { return nil }
        guard let localLink else { return NSRange(text.startIndex..., in: text) }
        return localLink.firstMatch(in: text, range: NSRange(text.startIndex..., in: text))?.range
    }

    public static func containsCmuxLink(_ text: String) -> Bool {
        localLinkRange(text) != nil
    }

    public static func startsWithCmuxLink(_ text: String) -> Bool {
        localLinkRange(text.trimmingCharacters(in: .whitespacesAndNewlines))?.location == 0
    }

    /// Only a whole navigation address can become a row. Never turn arbitrary app
    /// actions (installation, settings, drafts) into address bar commands.
    public static func cmuxLinkURL(_ text: String) -> URL? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard localLink != nil, localLinkRange(trimmed)?.location == 0, !containsPairingLink(trimmed),
              let url = URL(string: trimmed, encodingInvalidCharacters: false),
              url.user == nil, url.password == nil, url.port == nil,
              let host = url.host()?.lowercased() else { return nil }
        if url.scheme?.lowercased() == "https" {
            guard url.path.range(of: #"^/(?:[a-z]{2}(?:-[A-Z]{2})?/)?deeplink/artifact/?$"#, options: .regularExpression) != nil,
                  URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?.contains(where: {
                      $0.name == "id" && $0.value?.isEmpty == false
                  }) == true else { return nil }
            return url
        }
        guard ["tab", "pane", "workspace", "session", "artifact"].contains(host),
              url.path.count > 1 || (host == "artifact" && url.query != nil) else { return nil }
        return url
    }
}
