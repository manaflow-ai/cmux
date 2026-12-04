import AppKit
import CmuxNextCompat
import CmuxNextWakeups
import UniformTypeIdentifiers

/// The context menu's Copy Image, Save Image As… and Quick Look on an image in an agent chat (the
/// user, 2026-10-21: "right click any image/video etc 'copy'"). Each acts on the image's named copy
/// (``AgentPaneImageCopies/copy(_:name:in:)``), so the pasteboard, the saved file and the preview
/// all get a real file with its type's extension.
extension AgentPaneImageCopies {
    /// Spends the person's gesture, makes `src`'s copy and runs `action` on it.
    @MainActor static func withCopy(_ src: String, name: String, in model: AgentPaneModel,
                                    _ action: @MainActor (URL) async -> Void) async -> [String: Any] {
        guard model.transport.gestures.consume() else { return AgentPaneModel.replyFailure(.gestureRequired) }
        switch await copy(src, name: name, in: model.replyLinks.imageFolder) {
        case .success(let file):
            await action(file)
            return AgentPaneReply.success()
        case .failure(let error):
            return AgentPaneModel.replyFailure(error)
        }
    }

    /// Copy: replaces the general pasteboard's contents with `item`, as Finder's Copy does (the
    /// file URL, so Finder, Messages, Mail and Slack paste the file; an image's bytes too, so
    /// Preview and apps that read only image data paste the picture).
    @discardableResult
    static func writeGeneral(_ item: NSPasteboardItem) -> Bool {
        NSPasteboard.general.clearContents()
        return NSPasteboard.general.writeObjects([item])
    }

    /// The composer's Copy and Cut (`composer.copy`): replaces the general pasteboard's contents
    /// with `items`, in order (the selection's text, then one item per attachment).
    @discardableResult
    static func writeGeneral(_ items: [NSPasteboardItem]) -> Bool {
        NSPasteboard.general.clearContents()
        return NSPasteboard.general.writeObjects(items)
    }

    /// The pasteboard item for `file` (Copy, a drag out): its file URL, its name, and an image's
    /// `data` under its type, as PNG and as TIFF (a JPEG or WebP still pastes where only PNG is read).
    @MainActor static func pasteboardItem(_ file: URL, data: Data?) -> NSPasteboardItem {
        let item = NSPasteboardItem()
        item.setString(file.absoluteString, forType: .fileURL)
        item.setString(file.lastPathComponent, forType: .string)
        if let type = UTType(filenameExtension: file.pathExtension), type.conforms(to: .image), let data {
            item.setData(data, forType: NSPasteboard.PasteboardType(type.identifier))
            // The TIFF and PNG are made when a reader asks (``AgentPaneLazyTIFF``): decoding and
            // re-encoding a large picture here held the main thread at every Copy Image (ask-80aba21356).
            let lazy = [NSPasteboard.PasteboardType.tiff, .png].filter { $0.rawValue != type.identifier }
            if !lazy.isEmpty { item.setDataProvider(AgentPaneLazyTIFF(source: data), forTypes: lazy) }
        }
        return item
    }

    /// An image file's bytes, read off the main actor; nil for another type or a failed read.
    @concurrent static func imageBytes(_ file: URL) async -> Data? {
        guard UTType(filenameExtension: file.pathExtension)?.conforms(to: .image) == true else { return nil }
        return try? Data(contentsOf: file, options: .mappedIfSafe)
    }

    /// The name Save Image As… offers: the image's name with its copy's extension (no hash), or the
    /// copy's own name when the image has none.
    static func savedName(_ name: String, file: URL) -> String {
        let leaf = (name as NSString).lastPathComponent.trimmingCharacters(in: .whitespacesAndNewlines)
        let base = (leaf as NSString).deletingPathExtension
        guard !base.isEmpty, !base.hasPrefix("."), !leaf.contains(":") else { return file.lastPathComponent }
        return "\(base).\(file.pathExtension)"
    }

    /// Save Image As…: the system save panel under `name`, then a copy of `file` where the person
    /// chose (an older file there is replaced: the panel asked); a failed write beeps (the panel
    /// only offers folders the person can write, so this is a full disk or a vanished volume).
    /// `allowed` is checked again when the panel answers (a path menu's: the chat is still local).
    @MainActor static func askToSave(_ file: URL, name: String, allowed: @escaping @MainActor () -> Bool = { true },
                                     work: BackgroundWork? = nil) {
        let panel = NSSavePanel()
        panel.nameFieldStringValue = name
        panel.canCreateDirectories = true
        panel.isExtensionHidden = false
        panel.begin { response in
            guard response == .OK, allowed(), let destination = panel.url else { return }
            // task-owner: one user-requested Save As copy off the main actor; beeps on failure and ends
            Task {
                let saved = await copySavedFile(file, to: destination, work: work)
                if !saved { NSSound.beep() }
            }
        }
    }

    @concurrent private nonisolated static func copySavedFile(_ file: URL, to destination: URL, work: BackgroundWork?) async -> Bool {
        if let work {
            return (try? await work.run(.userBlocking, mayBlock: .files, shutdown: .blockShutdown) {
                try copySavedFileSync(file, to: destination)
            }) != nil
        }
        return (try? copySavedFileSync(file, to: destination)) != nil
    }

    private nonisolated static func copySavedFileSync(_ file: URL, to destination: URL) throws {
        let files = FileManager.checked
        if files.fileExists(atPath: destination.path) {
            let staged = try stagedCopy(of: file, beside: destination)
            do {
                _ = try files.replaceItemAt(destination, withItemAt: staged)
            } catch {
                try? files.removeItem(at: staged)
                throw error
            }
        } else {
            try files.copyItem(at: file, to: destination)
        }
    }

    /// A copy of `file` in `destination`'s folder, for an atomic replace.
    private nonisolated static func stagedCopy(of file: URL, beside destination: URL) throws -> URL {
        let staged = destination.deletingLastPathComponent()
            .appendingPathComponent(".\(destination.lastPathComponent).\(UUID().uuidString).part")
        try FileManager.checked.copyItem(at: file, to: staged)
        return staged
    }
}

/// An image's TIFF and PNG, made from its own bytes only when a pasteboard reader asks for `.tiff`
/// or `.png` (apps that read only TIFF or only PNG: older Cocoa apps, Preview's New from Clipboard,
/// a JPEG pasted where PNG is read); Finder, Messages, Mail and Slack take the file URL or the
/// image's own type and never pay for the decode.
nonisolated final class AgentPaneLazyTIFF: NSObject, NSPasteboardItemDataProvider, Sendable {
    let source: Data

    init(source: Data) {
        self.source = source
    }

    /// The TIFF of ``source``; nil when it is not a picture NSImage reads.
    func tiff() -> Data? {
        NSImage(data: source)?.tiffRepresentation
    }

    /// The PNG of ``source``; nil when it is not a picture NSImage reads.
    func png() -> Data? {
        tiff().flatMap { NSBitmapImageRep(data: $0)?.representation(using: .png, properties: [:]) }
    }

    func pasteboard(_ pasteboard: NSPasteboard?, item: NSPasteboardItem, provideDataForType type: NSPasteboard.PasteboardType) {
        switch type {
        case .tiff: if let tiff = tiff() { item.setData(tiff, forType: .tiff) }
        case .png: if let png = png() { item.setData(png, forType: .png) }
        default: break
        }
    }
}
