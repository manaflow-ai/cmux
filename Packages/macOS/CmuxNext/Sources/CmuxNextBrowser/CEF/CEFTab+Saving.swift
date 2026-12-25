import AppKit
public import Foundation

extension CEFTab: BrowserURLSaving {
    /// Save Link As…, Save Image As…: downloads `url` with this tab's session
    /// into the chosen file (`CEFDownloads`); a tab without a page, or a
    /// download the shim does not start, shows as a failed download.
    public func save(_ url: URL, to destination: URL) {
        if pageInfoSettings.managedBlockAllDownloads {
            emit(.download(.blocked(sourceURL: url, suggestedName: url.lastPathComponent,
                                   site: committedURL.flatMap(PageInfoSite.origin(of:)),
                                   reason: Strings.downloadBlockedBySite)))
            return
        }
        BrowserDownload.startSave(url, to: destination, start: {
            guard let browserID else { return false }
            return runtime.downloads.save(url, to: destination, browser: browserID)
        }, deliver: { emit(.download($0)) })
    }

    /// Save Page As… without Chromium's `SavePackageFilePicker`: asks where to save with cmux's panel, then downloads
    /// the current page URL with this tab's session (`CEFDownloads`). Returns false when the tab has no savable URL.
    @discardableResult
    func promptSavePage(suggestedPath: String = "") -> Bool {
        guard let url = committedURL ?? state.url,
              BrowserDownload.savableSchemes.contains(url.scheme?.lowercased() ?? "") else { return false }
        let name = Self.suggestedSaveFilename(for: url, pageTitle: state.title, suggestedPath: suggestedPath)
        let directory = suggestedPath.hasPrefix("/")
            ? URL(fileURLWithPath: suggestedPath).deletingLastPathComponent()
            : DownloadDestination.defaultDirectory
        runtime.presentSavePanel(name, directory, contentView.window) { [weak self] destination in
            guard let destination else { return }
            self?.save(url, to: destination)
        }
        return true
    }

    /// Pure: the filename offered by Save Page As… for `url`, preferring `suggestedPath`'s basename, else a URL file
    /// with an extension (e.g. a direct image or PDF), else the page title with `.html`, else the path/host/fallback.
    nonisolated static func suggestedSaveFilename(for url: URL, pageTitle: String?, suggestedPath: String = "") -> String {
        if !suggestedPath.isEmpty {
            return DownloadDestination.sanitizedFilename(suggestedPath)
        }
        let last = url.lastPathComponent
        if !last.isEmpty, last != "/", !url.pathExtension.isEmpty {
            return DownloadDestination.sanitizedFilename(last)
        }
        if let title = pageTitle?.trimmingCharacters(in: .whitespacesAndNewlines), !title.isEmpty {
            let clean = DownloadDestination.sanitizedFilename(title.replacingOccurrences(of: "/", with: "-"))
            let lower = clean.lowercased()
            return (lower.hasSuffix(".html") || lower.hasSuffix(".htm")) ? clean : "\(clean).html"
        }
        if !last.isEmpty, last != "/" {
            return "\(DownloadDestination.sanitizedFilename(last)).html"
        }
        if let host = url.host, !host.isEmpty {
            return "\(DownloadDestination.sanitizedFilename(host)).html"
        }
        return "page.html"
    }
}
