import CmuxNextBridge
import CmuxNextDaemon
import Foundation

/// The web links of a workspace's status entries (Open All Workspace PR
/// Links): the `pr` entry's first (`cmux workspace status set pr <text>`),
/// then the other entries', in order, each link once. Only http and https.
struct WorkspacePullRequestLinks {
    let urls: [URL]

    init(_ entries: [WorkspaceStatus.Entry]) {
        let ordered = entries.filter { $0.key == SidebarMapping.pullRequestKey } + entries.filter { $0.key != SidebarMapping.pullRequestKey }
        var seen = Set<String>()
        var urls: [URL] = []
        for entry in ordered {
            for url in Self.links(in: entry.text) where seen.insert(url.absoluteString).inserted { urls.append(url) }
        }
        self.urls = urls
    }

    private nonisolated static let linkDetector = try? NSDataDetector(types: NSTextCheckingResult.CheckingType.link.rawValue)

    private nonisolated static func links(in text: String) -> [URL] {
        linkDetector?.matches(in: text, range: NSRange(text.startIndex..., in: text)).compactMap(\.url).filter { ["http", "https"].contains($0.scheme?.lowercased()) } ?? []
    }
}
