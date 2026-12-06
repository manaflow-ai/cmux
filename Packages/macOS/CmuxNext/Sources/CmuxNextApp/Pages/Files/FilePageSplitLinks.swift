import CmuxNextPages
import Foundation

/// A link Shift-clicked in a file page (`cmux.markdown.openLink {split: true}`) opens in the split on the right, as
/// everywhere (`LinkRouter.opensInSplit`): a web link through Open Link in Split Right, a file by the Split Right rule.
protocol FilePageSplitLinks: AnyObject {
    /// False when it did not open (not a cmux browser link): the page's plain open runs.
    func openSplit(external url: URL) -> Bool
    func openSplit(file url: URL)
}

extension FilePageTabHost: FilePageSplitLinks {
    func openSplit(external url: URL) -> Bool {
        guard let pane = service?.pane(of: key) else { return false }
        return LinkRouter.shared.openInSplit(url, source: pane.selectedTab?.id)
    }

    func openSplit(file url: URL) {
        guard let service else { return }
        service.services.linkOpener.openFile(url, from: service.pane(of: key), markdown: FilePageKind.isMarkdown(url), splitRight: true)
    }
}
