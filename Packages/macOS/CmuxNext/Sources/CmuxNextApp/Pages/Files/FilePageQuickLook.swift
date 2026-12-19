import AppKit
import Quartz

/// The system Quick Look panel used for local Office documents opened through cmux's file route.
@MainActor
final class FilePageQuickLook: NSObject, QLPreviewPanelDataSource {
    private var file: URL?

    func show(_ file: URL) {
        guard let panel = QLPreviewPanel.shared() else { return }
        self.file = file
        panel.dataSource = self
        panel.reloadData()
        panel.makeKeyAndOrderFront(nil)
    }

    func numberOfPreviewItems(in panel: QLPreviewPanel?) -> Int {
        file == nil ? 0 : 1
    }

    func previewPanel(_ panel: QLPreviewPanel?, previewItemAt index: Int) -> (any QLPreviewItem)? {
        index == 0 ? file as NSURL? : nil
    }
}
