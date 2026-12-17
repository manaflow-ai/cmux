public import AppKit
import CmuxNextCompat
import ImageIO
import UniformTypeIdentifiers

extension SendFeedbackView {
    /// Reads the picked files off the main thread, then adds them (``addReadImages(_:)``).
    func addImages(_ urls: [URL]) {
        guard !isSubmitting, !didSend else { return }
        let previous = adding
        let task = Task { [weak self] in
            await previous?.value
            guard !Task.isCancelled else { return }
            let read = await FeedbackAttachment.read(urls)
            guard !Task.isCancelled else { return }
            self?.addReadImages(read)
        }
        adding = task
        cleanup.withLock { $0.adding = task }
    }

    /// Converts pasted clipboard PNG/TIFF data off the main thread, writes a 0600 file inside a per-composer 0700
    /// temp directory, and attaches it. Cleans up immediately if the composer closed mid-write.
    func addPastedImage(_ image: FeedbackPastedImage) {
        guard !isSubmitting, !didSend else { return }
        pastedImageCount += 1
        let index = pastedImageCount
        let dir = cleanup.withLock { state -> URL in
            if let existing = state.pastedTempDir { return existing }
            let fresh = FileManager.default.temporaryDirectory
                .appendingPathComponent("cmux-feedback-paste-\(UUID().uuidString)", isDirectory: true)
            state.pastedTempDir = fresh
            return fresh
        }
        let previous = adding
        let task = Task { [weak self] in
            await previous?.value
            guard !Task.isCancelled else { return }
            let url: URL? = await Task.detached(priority: .userInitiated) {
                let pngData: Data? = switch image {
                case let .png(data):
                    data
                case let .tiff(tiffData):
                    Self.pngData(fromTIFF: tiffData)
                }
                guard let pngData, !pngData.isEmpty else { return nil }
                do {
                    try FileManager.checked.createDirectory(
                        at: dir,
                        withIntermediateDirectories: true,
                        attributes: [.posixPermissions: 0o700]
                    )
                    let target = dir.appendingPathComponent("screenshot-\(index).png")
                    try pngData.blockingWrite(to: target, options: .atomic)
                    try? FileManager.checked.setAttributes([.posixPermissions: 0o600], ofItemAtPath: target.path)
                    return target
                } catch {
                    return nil
                }
            }.value
            guard let url else { return }
            guard let self, !Task.isCancelled else {
                Task.detached(priority: .utility) { try? FileManager.checked.removeItem(at: url) }
                return
            }
            let read = await FeedbackAttachment.read([url])
            guard !Task.isCancelled else { return }
            self.addReadImages(read)
        }
        adding = task
        cleanup.withLock { $0.adding = task }
    }

    private nonisolated static func pngData(fromTIFF data: Data) -> Data? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              let cgImage = CGImageSourceCreateImageAtIndex(source, 0, nil) else { return nil }
        let out = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(out as CFMutableData, UTType.png.identifier as CFString, 1, nil)
        else { return nil }
        CGImageDestinationAddImage(dest, cgImage, nil)
        guard CGImageDestinationFinalize(dest) else { return nil }
        return out as Data
    }

    /// Adds read files: one already attached is skipped, past the limit stops with
    /// "You can attach up to 10 files.", and one that could not be read says so and the rest still attach.
    func addReadImages(_ read: [(url: URL, attachment: FeedbackAttachment?)]) {
        var known = Set(draft.attachments.map(\.standardizedPath))
        var issue: String?
        for (url, attachment) in read {
            let path = url.standardizedFileURL.path
            if known.contains(path) { continue }
            if draft.attachments.count >= settings.maxAttachmentCount {
                issue = FeedbackStrings.tooManyFiles
                break
            }
            guard let attachment else {
                issue = FeedbackStrings.invalidImageSelection
                continue
            }
            draft.attachments.append(attachment)
            known.insert(path)
        }
        problemText = issue
        refresh()
    }

    func removeAttachment(id: UUID) {
        draft.attachments.removeAll { $0.id == id }
        problemText = nil
        refresh()
    }

    func droppedMediaURLs(from info: any NSDraggingInfo) -> [URL] {
        let options: [NSPasteboard.ReadingOptionKey: Any] = [.urlReadingFileURLsOnly: true]
        guard let urls = info.draggingPasteboard.readObjects(forClasses: [NSURL.self], options: options) as? [URL] else {
            return []
        }
        return urls.filter(FeedbackMessageTextView.isSupportedMediaURL)
    }

    /// The system Open panel for images and videos.
    static let openPanelChooser: ImageChooser = { done in
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = true
        var types: [UTType] = [.image, .movie]
        if let webm = UTType(filenameExtension: "webm") { types.append(webm) }
        panel.allowedContentTypes = types
        panel.title = FeedbackStrings.attachFilesTitle
        panel.prompt = FeedbackStrings.attachImagesPrompt
        panel.begin { response in
            if response == .OK { done(panel.urls) }
        }
    }
}
