import CoreGraphics
import Foundation

/// One entry of an agent chat transcript, as the Metal transcript draws it. Hosts map their own rows (the Mac's
/// acpmux records, the phone's `ChatTranscriptRows`) onto these; the fixtures make them directly.
///
/// `text` is kept as UTF-8 bytes: a 100 MB answer is never one Swift `String`, and blocks are byte ranges into it.
public struct TranscriptItem: Sendable, Equatable {
    public enum Role: UInt8, Sendable { case user, assistant }

    public enum Kind: UInt8, Sendable {
        /// Markdown.
        case text
        /// The agent's reasoning: markdown, drawn quieter.
        case thought
        /// A tool call: `title`, `status`, and its output in `text` (drawn monospaced, folded after a few lines).
        case tool
        /// A file edit: `title`, `status`, and a unified diff in `text`.
        case diff
        /// An image: `imageSize` in pixels; `text` is its name (the alt text VoiceOver reads).
        case image
    }

    public enum Status: UInt8, Sendable { case none, running, completed, failed }

    public var id: String
    public var role: Role
    public var kind: Kind
    public var title: String
    public var status: Status
    public var text: [UInt8]
    public var imageSize: CGSize
    /// A `.text` item read already, by leaf; nil: its `text` is Markdown.
    public var leaves: [RichLeaf]?
    /// Of a prompt that may be too long to show whole.
    public var fold: RichFold?
    /// A `.diff` item's colours, once its host read them, or those of a tool call's lines.
    public var ink: CodeInk?
    /// The part of a tool call's drawn title that Find reads, UTF-16; nil: it is a summary, which Find leaves out. An empty one: it
    /// leaves out the item's lines too.
    public var searched: Range<Int>?
    /// Its buttons and its time, which come with the pointer.
    public var offer: RowOffer?
    /// What the pointer's rest on its line brings up, which the line does not say.
    public var tip = ""
    /// The parts of a call's line that its host has a card about, UTF-16: a file's name, whose folder the line leaves out.
    public var facts: [Range<Int>] = []
    /// How far in from the column's left it stands, with all it draws.
    public var indent = 0.0
    /// Of a call's line: what the call returned or wrote. Under it once it is open, and one of them, small, at its end while it is not.
    public var pictures: [RichPicture] = []
    /// Its first line, or all of it, as its page laid it out: what is drawn in place of the presenter's own drawing of it.
    public var face: RowFace?

    /// It is only room, `imageSize.height` tall, for a view its host lays over it: the editor of a prompt's words, in its bubble's
    /// place, or of a reply to an agent's message, across the column.
    public var isRoom: Bool { kind == .text && imageSize.height > 0 }

    public init(
        id: String,
        role: Role,
        kind: Kind,
        title: String = "",
        status: Status = .none,
        text: [UInt8],
        imageSize: CGSize = .zero
    ) {
        self.id = id
        self.role = role
        self.kind = kind
        self.title = title
        self.status = status
        self.text = text
        self.imageSize = imageSize
    }

    public init(
        id: String,
        role: Role,
        kind: Kind,
        title: String = "",
        status: Status = .none,
        string: String,
        imageSize: CGSize = .zero
    ) {
        self.init(id: id, role: role, kind: kind, title: title, status: status, text: Array(string.utf8),
                  imageSize: imageSize)
    }
}
