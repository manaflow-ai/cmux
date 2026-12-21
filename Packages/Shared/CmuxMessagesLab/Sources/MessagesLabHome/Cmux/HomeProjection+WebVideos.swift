import AppKit
import CmuxHomeCore

/// cmux: the Chief pane's linked videos (HomeWebVideos, HomeMapping+WebVideos): a ready one plays in its bubble and opens
/// large like an attachment video; a web video's card loads it on the click, or opens the link in the browser when no
/// video came; a local video's card (missing, or no movie) shows the file in Finder.
extension HomeProjection {
    /// Redraws a message's web video parts when one changed (loading, ready, refused), in place.
    func refreshWebVideo(_ source: String) {
        guard !stopped, let store = controller.store else { return }
        for item in shown where !item.isRetracted {
            let names = item.parts.contains { part in
                if case .text(let text, _) = part { return HomeMapping.namesVideo(text, source) }
                return false
            }
            let id = HomeMapping.id(item, aliases: aliases)
            guard names, let message = store.state.message(id) else { continue }
            let parts = HomeMapping.projectedParts(item, me: me, summary: shownSummary, media: core.media, links: core.links, videos: webVideos).parts
            // A video is one part whatever its state, so the rows stay; anything else maps the transcript again.
            guard parts.count == message.parts.count else { rebuild(); return }
            var next = message.parts
            for (index, part) in parts.enumerated() {
                guard case let .attachment(want) = part, HomeWebVideos.source(want.id) == source,
                      case let .attachment(have)? = message.parts[checked: index], have.id == want.id, have != want else { continue }
                next.update(at: index) { $0 = part }
            }
            if next != message.parts { controller.dispatch(.cmuxSetParts(id, next)) }
        }
    }

    /// The bubble or card `attachment` of `message` when it is a web video's.
    private func webVideo(_ message: ID, _ attachment: ID) -> Attachment? {
        guard HomeWebVideos.source(attachment) != nil else { return nil }
        return controller.store?.state.message(message)?.parts.lazy.compactMap { part -> Attachment? in
            if case let .attachment(a) = part, a.id == attachment { return a }
            return nil
        }.first
    }

    /// A click on a ready web video plays or pauses it in its bubble; true when `attachment` is a web video's.
    func toggleWebVideo(_ ref: PartRef, _ attachment: ID) -> Bool {
        guard HomeWebVideos.source(attachment) != nil else { return false }
        if let a = webVideo(ref.messageId, attachment), let playback = webVideos.attachmentRef(for: a) {
            video.toggle(ref, attachment: playback, source: webVideos)
        }
        return true
    }

    /// The expand button, a double-click or View Larger on a ready web video; true when it is a web video's.
    func openWebVideo(_ ref: PartRef, _ attachment: ID) -> Bool {
        guard HomeWebVideos.source(attachment) != nil else { return false }
        if let a = webVideo(ref.messageId, attachment), let playback = webVideos.attachmentRef(for: a) {
            video.openLarge(ref, attachment: playback, source: webVideos, in: controller.host)
        }
        return true
    }

    /// A click on a web video's card: Load Video loads it (the first request to its site), a card with no video opens
    /// the link in the browser, a loading one waits; true when `attachment` is a web video's.
    func openWebVideoCard(_ attachment: ID) -> Bool {
        guard let source = HomeWebVideos.source(attachment) else { return false }
        if let path = HomeWebVideos.localPath(source) {
            switch webVideos.state(source) {
            // A ready one's Open in its menu opens the file itself, as an attachment's does (attachmentFile).
            case .ready: return false
            case .failed:
                // Finder shows the file, or its folder when nothing is there (yet): the bubble plays it once the file
                // changes and the reply draws again (HomeWebVideos.stamp).
                let file = URL(fileURLWithPath: path)
                if FileManager.default.fileExists(atPath: path) {
                    NSWorkspace.shared.activateFileViewerSelecting([file])
                } else if FileManager.default.fileExists(atPath: file.deletingLastPathComponent().path) {
                    NSWorkspace.shared.activateFileViewerSelecting([file.deletingLastPathComponent()])
                }
            case .idle, .loading, .needsClick: break
            }
            return true
        }
        switch webVideos.state(source) {
        case .idle, .needsClick: webVideos.load(source)
        case .failed: if let url = WebLink.url(source) { controller.onOpenLink(url, false) }
        case .loading: break
        // A ready one's Open in its menu opens its local copy, as an attachment's does (attachmentFile).
        case .ready: return false
        }
        return true
    }

    /// A ready web video's local copy under its shown name (Open With, Save As), as an attachment's
    /// (`HomeAttachmentOpen.namedCopy`); nil for any other part.
    func webVideoFile(_ message: ID, _ attachment: ID) async -> URL? {
        guard let source = HomeWebVideos.source(attachment), let file = webVideos.file(source) else { return nil }
        // A file on this Mac already has its name and place: Open With and Save As take it as it is.
        if HomeWebVideos.localPath(source) != nil { return file }
        let name = webVideo(message, attachment)?.fileName ?? file.lastPathComponent
        let hash = file.deletingPathExtension().lastPathComponent
        let opener = HomeAttachmentOpen(folder: HomeMedia.directory)
        return await Task.detached(priority: .userInitiated) {
            (try? opener.namedCopy(of: file, name: name, hash: hash)) ?? file
        }.value
    }
}

/// An https link the card may open (never another scheme).
private enum WebLink {
    static func url(_ source: String) -> URL? {
        guard let url = URL(string: source), url.scheme?.lowercased() == "https" else { return nil }
        return url
    }
}
