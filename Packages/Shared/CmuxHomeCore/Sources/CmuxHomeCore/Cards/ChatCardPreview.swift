import Foundation

/// A page preview card: a live thumbnail of a web page (a dev build's page, a local server, a pull request's
/// preview), its title, Open and a larger view in place.
public struct ChatCardPreview: Sendable, Hashable {
    /// The page: `http` or `https` with a host.
    public var url: URL
    /// The card's title; the page's host when nil.
    public var title: String?
    /// One short line under the title.
    public var note: String?

    /// A card for `url`.
    public init(url: URL, title: String? = nil, note: String? = nil) {
        self.url = url
        self.title = title
        self.note = note
    }

    /// The title as shown: the given one, else the page's host.
    public var shownTitle: String { title ?? url.host() ?? url.absoluteString }

    /// Whether the page is on this computer (`localhost`, `127.0.0.1`, `::1`): a client draws its thumbnail
    /// on sight. A page elsewhere loads only after the person asks, as a link preview does, so reading a
    /// message never makes a request to a site the sender picked.
    public var isLocal: Bool {
        guard let host = url.host()?.lowercased() else { return false }
        return host == "localhost" || host == "127.0.0.1" || host == "::1" || host == "[::1]" || host.hasSuffix(".localhost")
    }

    /// The page's link line.
    public var markdown: String { "[\(shownTitle)](\(url.absoluteString))" }

    static func read(_ fields: ChatCardFields) -> Result<ChatCardPreview, ChatCardRefusal> {
        do throws(ChatCardRefusal) {
            let raw = try fields.required("url", max: 2048)
            guard let url = URL(string: raw), let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https",
                  url.host()?.isEmpty == false else { return .failure(.field("url")) }
            return .success(ChatCardPreview(url: url, title: try fields.line("title", max: 80), note: try fields.line("note", max: 140)))
        } catch {
            return .failure(error)
        }
    }
}
