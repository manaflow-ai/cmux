public import Foundation
import AppKit
import CmuxNextCompat
import UniformTypeIdentifiers

/// One attachment the composer's Copy or Cut carries (`composer.copy`; the user, 2026-11-01: "i
/// wanna be able to select all in composer which also selects all the attachments as the copy as
/// well"). The page sends what it holds: an image preview, a PDF or audio as base64 bytes, a text
/// file or a pasted-text chip as its text, or a file the person attached from this Mac as its path.
/// Every value is untrusted page input: the keys are fixed, the transport is chunked, and the host checks a
/// path again before it puts the file on the pasteboard.
public nonisolated struct AgentPaneComposerCopyItem: Equatable, Sendable {
    public enum Payload: Equatable, Sendable {
        /// The bytes, base64 without a `data:` prefix.
        case data(String)
        /// A text file's contents, UTF-8.
        case text(String)
        /// An absolute path on this Mac (a file or a folder the person attached).
        case path(String)
        /// An opaque, one-copy reference to locally staged bytes in this pane/session.
        case reference(String)
    }

    public var name: String
    public var mimeType: String
    public var payload: Payload

    public init(name: String, mimeType: String, payload: Payload) {
        self.name = name
        self.mimeType = mimeType
        self.payload = payload
    }

    /// Longest text (the selection's, or one text item's), in UTF-8 bytes.
    static let maximumText = 8 << 20
    /// Longest name or type, in UTF-8 bytes.
    static let maximumName = 255
    /// Longest base64 of one item (``AgentPaneImageCopies/maximumBytes`` decoded).
    static let maximumBase64 = AgentPaneImageCopies.maximumBytes / 3 * 4 + 64
    static let keys: Set<String> = ["name", "mimeType", "data", "text", "path", "reference"]

    /// The item one JSON object names, nil when it breaks the contract: an unknown key, a missing
    /// name or type, not exactly one of `data`, `text` and `path`, or a value over its cap.
    init?(json: Any) {
        guard let object = json as? [String: Any], object.keys.allSatisfy(Self.keys.contains),
              let name = object["name"] as? String, name.utf8.count <= Self.maximumName, !name.utf8.contains(0),
              let mimeType = object["mimeType"] as? String, mimeType.utf8.count <= Self.maximumName,
              !mimeType.utf8.contains(0) else { return nil }
        var presentKey: String?
        var presentCount = 0
        if object["data"] != nil { presentKey = "data"; presentCount += 1 }
        if object["text"] != nil { presentKey = "text"; presentCount += 1 }
        if object["path"] != nil { presentKey = "path"; presentCount += 1 }
        if object["reference"] != nil { presentKey = "reference"; presentCount += 1 }
        guard presentCount == 1, let key = presentKey else { return nil }
        let payload: Payload
        switch key {
        case "data":
            guard let base64 = object["data"] as? String, !base64.isEmpty, base64.utf8.count <= Self.maximumBase64 else { return nil }
            payload = .data(base64)
        case "text":
            guard let text = object["text"] as? String, text.utf8.count <= Self.maximumText, !text.utf8.contains(0) else { return nil }
            payload = .text(text)
        case "reference":
            guard let reference = object["reference"] as? String, UUID(uuidString: reference) != nil else { return nil }
            payload = .reference(reference)
        default:
            guard let path = object["path"] as? String, path.hasPrefix("/"), path.utf8.count <= AgentPaneReplyPaths.maximumLength,
                  !path.utf8.contains(0) else { return nil }
            payload = .path(path)
        }
        self.init(name: name, mimeType: mimeType, payload: payload)
    }

    /// One or more valid items, without a count or aggregate byte cap.
    static func list(_ raw: Any?) -> [Self]? {
        guard let values = raw as? [Any], !values.isEmpty else { return nil }
        var items: [Self] = []
        for value in values {
            guard let item = Self(json: value) else { return nil }
            items.append(item)
        }
        return items
    }
}

extension AgentPaneImageCopies {
    /// An attachment made ready off the main actor: the file the pasteboard names, and for an
    /// image its bytes under its type and as TIFF.
    struct ComposerFile: Sendable {
        var file: URL
        var imageType: String?
        var image: Data?
        var tiff: Data?
        /// A file of this Mac the person attached (not a copy the host wrote).
        var isLocal: Bool
        /// The request's item this file is, by its index.
        var index = 0
    }

    /// `composer.copy`: spends the person's Copy key, writes each data or text item as a file under
    /// its own plain name in the copies folder (``writeComposerFile(_:item:fallback:in:)``; an SVG
    /// rebuilt first), checks each path again, and replaces the general pasteboard's contents with the
    /// text (when there is any, with its images as RTFD), then one file item per attachment kept, in
    /// order. An item that is refused or cannot be read is left out; with no text and nothing kept,
    /// nothing is written.
    @MainActor static func copyComposer(text: String, items: [AgentPaneComposerCopyItem], in model: AgentPaneModel,
                                       references: [String: URL]? = nil, order: String? = nil,
                                       published: @MainActor (Set<Int>) -> Void = { _ in }) async -> [String: Any] {
        if references == nil, !model.transport.gestures.consume() { return AgentPaneModel.replyFailure(.gestureRequired) }
        if references == nil { model.replyLinks.composerCopyRevision = UUID() }
        let revision = model.replyLinks.composerCopyRevision
        let generation = model.droppedPaths.generation
        let folder = model.replyLinks.imageFolder.appendingPathComponent("Composer Copies", isDirectory: true)
        var files = await composerFiles(items, localPaths: !model.chatIsElsewhere, home: model.replyLinks.home, in: folder,
                                        references: references ?? [:])
        let copyID = UUID().uuidString
        var names = [String?](repeating: nil, count: items.count)
        for file in files { names[file.index] = file.file.lastPathComponent }
        let html = await composerHTML(text, copyID: copyID, order: order, files: names)
        // The files were made off the main actor: a chat that turned remote meanwhile puts none of
        // this Mac's own files on the pasteboard (cx-k21v).
        if model.chatIsElsewhere { files.removeAll { $0.isLocal } }
        guard !Task.isCancelled, model.droppedPaths.generation == generation,
              model.replyLinks.composerCopyRevision == revision else { return AgentPaneModel.replyFailure(.openFailed) }
        guard !files.isEmpty || !text.isEmpty else { return AgentPaneModel.replyFailure(.openFailed) }
        // Text and images together as one rich document on the text's item: an app that pastes rich
        // text (Notes, Mail, Messages, TextEdit) takes both, where the separate items alone gave it
        // the text and a file name but no picture (issue 59851).
        let rtfd = text.isEmpty ? nil : await composerRTFD(text, images: files.compactMap { file in
            file.image.map { (name: file.file.lastPathComponent, data: $0) }
        })
        var board: [NSPasteboardItem] = []
        if !text.isEmpty {
            let item = NSPasteboardItem()
            item.setString(text, forType: .string)
            if let rtfd { item.setData(rtfd, forType: .rtfd) }
            board.append(item)
        }
        // Beside the copied text, a file's name as text read as part of the prompt in apps that
        // join every item's text; the file URL still names it.
        board += files.map { composerPasteboardItem($0, namedAsText: text.isEmpty) }
        board[0].setString(html, forType: .html)
        guard model.replyLinks.copyItems(board) else { return AgentPaneModel.replyFailure(.openFailed) }
        published(Set(files.map(\.index)))
        // Each kept file's item and name: the page knows its own copy again by them on a paste, which
        // WebKit gives the files of with no text while the pasteboard holds file URLs.
        let written: [[String: Any]] = files.map { ["item": $0.index, "name": $0.file.lastPathComponent] }
        return AgentPaneReply.success(["copied": files.count, "skipped": items.count - files.count, "files": written, "copyID": copyID])
    }

    /// WebKit keeps HTML beside file URLs even when it withholds their plain text. A new screenshot
    /// has no copy marker, so a matching file name cannot bring back an older prompt.
    @concurrent static func composerHTML(_ text: String, copyID: String, order: String? = nil, files: [String?] = []) async -> String {
        let escaped = escapeHTML(text, escapeQuotes: false)
        let html = "<span data-cmux-composer-copy=\"\(copyID)\" style=\"white-space: pre-wrap\">\(escaped)</span>"
        guard let order, let encoded = try? JSONCoders.encode(files), let names = String(data: encoded, encoding: .utf8) else { return html }
        let orderEscaped = escapeHTML(order, escapeQuotes: true)
        let namesEscaped = escapeHTML(names, escapeQuotes: true)
        return html + "<span hidden data-cmux-composer-order=\"\(orderEscaped)\" data-cmux-composer-files=\"\(namesEscaped)\"></span>"
    }

    private nonisolated static let ampUTF8: [UInt8] = [0x26, 0x61, 0x6D, 0x70, 0x3B]
    private nonisolated static let ltUTF8: [UInt8] = [0x26, 0x6C, 0x74, 0x3B]
    private nonisolated static let gtUTF8: [UInt8] = [0x26, 0x67, 0x74, 0x3B]
    private nonisolated static let quotUTF8: [UInt8] = [0x26, 0x71, 0x75, 0x6F, 0x74, 0x3B]

    nonisolated static func escapeHTML(_ text: String, escapeQuotes: Bool) -> String {
        var copy = text
        return copy.withUTF8 { bytes in
            guard let base = bytes.baseAddress else { return "" }
            let n = bytes.count
            var first = -1
            var i = 0
            #if _endian(little)
            let raw = UnsafeRawPointer(base)
            while i + 8 <= n {
                let w = raw.loadUnaligned(fromByteOffset: i, as: UInt64.self)
                let a = w ^ 0x2626_2626_2626_2626
                let l = w ^ 0x3C3C_3C3C_3C3C_3C3C
                let g = w ^ 0x3E3E_3E3E_3E3E_3E3E
                var hits = (((a &- 0x0101_0101_0101_0101) & ~a)
                    | ((l &- 0x0101_0101_0101_0101) & ~l)
                    | ((g &- 0x0101_0101_0101_0101) & ~g))
                if escapeQuotes {
                    let q = w ^ 0x2222_2222_2222_2222
                    hits |= ((q &- 0x0101_0101_0101_0101) & ~q)
                }
                hits &= 0x8080_8080_8080_8080
                if hits != 0 { first = i + (hits.trailingZeroBitCount >> 3); break }
                i += 8
            }
            #endif
            if first < 0 {
                while i < n {
                    let b = base[i]
                    if b == 0x26 || b == 0x3C || b == 0x3E || (escapeQuotes && b == 0x22) { first = i; break }
                    i += 1
                }
            }
            if first < 0 { return text }
            var out: [UInt8] = []
            out.reserveCapacity(n + 32)
            var chunkStart = 0
            for i in first..<n {
                let b = base[i]
                let isSpecial = b == 0x26 || b == 0x3C || b == 0x3E || (escapeQuotes && b == 0x22)
                if !isSpecial { continue }
                if i > chunkStart { out.append(contentsOf: UnsafeBufferPointer(start: base + chunkStart, count: i - chunkStart)) }
                switch b {
                case 0x26: out.append(contentsOf: ampUTF8)
                case 0x3C: out.append(contentsOf: ltUTF8)
                case 0x3E: out.append(contentsOf: gtUTF8)
                default: out.append(contentsOf: quotUTF8)
                }
                chunkStart = i + 1
            }
            if chunkStart < n { out.append(contentsOf: UnsafeBufferPointer(start: base + chunkStart, count: n - chunkStart)) }
            return String(decoding: out, as: UTF8.self)
        }
    }

    /// The copy as one rich text document: each image, in order, then the text. None without an
    /// image (the plain text says it all) or when AppKit cannot encode it.
    @concurrent static func composerRTFD(_ text: String, images: [(name: String, data: Data)]) async -> Data? {
        guard !images.isEmpty else { return nil }
        let document = NSMutableAttributedString()
        for image in images {
            let wrapper = FileWrapper(regularFileWithContents: image.data)
            wrapper.preferredFilename = image.name
            let attachment = NSTextAttachment()
            attachment.fileWrapper = wrapper
            document.append(NSAttributedString(attachment: attachment))
            document.append(NSAttributedString(string: "\n"))
        }
        document.append(NSAttributedString(string: text))
        return document.rtfd(from: NSRange(location: 0, length: document.length), documentAttributes: [:])
    }

    /// The pasteboard item of one attachment: as ``pasteboardItem(_:data:)``, with the TIFF made
    /// off the main actor.
    @MainActor static func composerPasteboardItem(_ copy: ComposerFile, namedAsText: Bool = true) -> NSPasteboardItem {
        let item = NSPasteboardItem()
        item.setString(copy.file.absoluteString, forType: .fileURL)
        if namedAsText { item.setString(copy.file.lastPathComponent, forType: .string) }
        if let type = copy.imageType, let image = copy.image {
            item.setData(image, forType: NSPasteboard.PasteboardType(type))
            if let tiff = copy.tiff { item.setData(tiff, forType: .tiff) }
        }
        return item
    }

    /// Each item's file, in order. Image representation guards only control pixel decoding;
    /// a larger original remains a file URL, with no count or aggregate byte limit.
    @concurrent static func composerFiles(_ items: [AgentPaneComposerCopyItem], localPaths: Bool, home: String,
                                          in folder: URL, references: [String: URL] = [:]) async -> [ComposerFile] {
        var files: [ComposerFile] = []
        for (index, item) in items.enumerated() {
            let file: URL?
            var isLocal = false
            switch item.payload {
            case .data(let base64):
                file = Data(base64Encoded: base64, options: .ignoreUnknownCharacters)
                    .flatMap { $0.isEmpty || $0.count > maximumBytes ? nil : $0 }
                    .flatMap { writeComposerFile($0, item: item, fallback: "bin", in: folder) }
            case .text(let text):
                file = writeComposerFile(Data(text.utf8), item: item, fallback: "txt", in: folder)
            case .path(let path):
                guard localPaths else { continue }
                file = await attachedFile(path, home: home, in: folder)
                isLocal = true
            case .reference(let reference):
                file = references[reference].flatMap { referenceFile($0, item: item, in: folder) }
            }
            guard let file else { continue }
            let imageType = file.hasDirectoryPath ? nil : UTType(filenameExtension: file.pathExtension).flatMap { $0.conforms(to: .image) ? $0 : nil }
            let image = imageType == nil ? nil : regularFileBytes(file, limit: maximumBytes)
            let tiff = imageType == UTType.tiff ? nil : image.flatMap { NSImage(data: $0)?.tiffRepresentation }
            files.append(ComposerFile(file: file, imageType: image == nil ? nil : imageType?.identifier, image: image, tiff: tiff,
                                      isLocal: isLocal, index: index))
        }
        return files
    }

    /// Publishes owned staged bytes under the attachment's plain name, without reading them into
    /// memory. An SVG still crosses the existing sanitizer before it can leave the app.
    nonisolated static func referenceFile(_ staged: URL, item: AgentPaneComposerCopyItem, in folder: URL) -> URL? {
        let ext = composerExtension(item.name, mimeType: item.mimeType, fallback: "bin")
        let destination = staged.deletingLastPathComponent()
            .appendingPathComponent("\(baseName(item.name, fallback: "Attachment")).\(ext)")
        if ext.lowercased() == "svg" || item.mimeType.lowercased() == "image/svg+xml" {
            guard let bytes = regularFileBytes(staged, limit: AgentPaneReplyImages.maximumBytes) else { return nil }
            return writeComposerFile(bytes, item: item, fallback: ext, in: folder)
        }
        do {
            if staged != destination { try FileManager.checked.moveItem(at: staged, to: destination) }
            return destination
        } catch { return nil }
    }

    /// Reads selection text once for the platform's string pasteboard representation. Transport
    /// and attachment files remain chunked; AppKit requires this final string in memory.
    @concurrent static func stagedText(_ file: URL) async -> String? {
        guard let text = try? String(blockingContentsOf: file, encoding: .utf8), !text.utf8.contains(0) else { return nil }
        return text
    }

    /// Writes `data` as `item`'s file in `folder` (once per content), under its plain name so a
    /// paste anywhere shows "report.pdf": `<short hash of the bytes>/<name>.<ext>`, the name made
    /// one plain file name (``baseName(_:fallback:)``) and the extension its name's, else its
    /// type's, else `fallback`. The hash folder keeps two attachments of one name apart. An SVG
    /// (by extension or type) is written only as its rebuilt form (media-safety R7). Nil when it
    /// cannot be written.
    nonisolated static func writeComposerFile(_ data: Data, item: AgentPaneComposerCopyItem, fallback: String, in folder: URL) -> URL? {
        let ext = composerExtension(item.name, mimeType: item.mimeType, fallback: fallback)
        var data = data
        if ext.lowercased() == "svg" || item.mimeType.lowercased() == "image/svg+xml" {
            guard let clean = AgentPaneSVGSanitizer.sanitize(data) else { return nil }
            data = clean
        }
        let place = folder.appendingPathComponent(shortHash(data), isDirectory: true)
        let file = place.appendingPathComponent("\(baseName(item.name, fallback: "Attachment")).\(ext)", isDirectory: false)
        do {
            try FileManager.default.createDirectory(at: place, withIntermediateDirectories: true)
            if regularFileBytes(file, limit: data.count) != data { try data.write(to: file, options: .atomic) }
            return file
        } catch {
            return nil
        }
    }

    /// The extension a copy keeps: its name's as spelled (1 to 5 letters or digits, as ``baseName(_:fallback:)``
    /// strips it), else an image type's own (``extensions``), else the one its type prefers, else
    /// `fallback`.
    nonisolated static func composerExtension(_ name: String, mimeType: String, fallback: String) -> String {
        if let match = extensionRegex?.firstMatch(in: name, range: NSRange(name.startIndex..., in: name)),
           let range = Range(match.range, in: name) {
            return String(name[range].dropFirst())
        }
        if let ext = extensions[mimeType.lowercased()] { return ext }
        if let ext = UTType(mimeType: mimeType.lowercased())?.preferredFilenameExtension,
           ext.unicodeScalars.allSatisfy({ $0.isASCII && CharacterSet.alphanumerics.contains($0) }) {
            return ext
        }
        return fallback
    }

    /// The file an attached `path` names when it may go on the pasteboard: it exists, its canonical
    /// path is not on the deny list (composer attachments may lie outside the pane's roots, so no
    /// root is required), and an SVG goes out as its rebuilt copy (``handedOut(_:in:)``).
    @concurrent static func attachedFile(_ path: String, home: String, in folder: URL) async -> URL? {
        let paths = AgentPaneReplyPaths(roots: [], home: home, base: nil)
        guard !paths.isDenied(path), let canonical = AcpmuxPathPolicy.canonical(path), !paths.isDenied(canonical) else { return nil }
        let file = URL(fileURLWithPath: canonical, isDirectory: AcpmuxPathPolicy.isDirectory(canonical))
        let out = handedOut(file, in: folder)
        if out != file, await !rebuild(file, to: out) { return nil }
        return out
    }
}
