import AppKit

/// A pairing line on the pasteboard, marked like a password so clipboard managers and screen sharing skip it.
/// ``clear()`` takes it off when its ticket ends, unless something else was copied meanwhile.
@MainActor
public final class CopiedPairingLine {
    /// The marks of a secret copy (nspasteboard.org).
    nonisolated static let marks = ["org.nspasteboard.ConcealedType", "org.nspasteboard.TransientType"]

    /// Replaces the pasteboard with a text and empty data for each mark; the change count after.
    private let write: (_ text: String, _ marks: [String]) -> Int
    private let changeCount: () -> Int
    private let empty: () -> Void
    private var written: Int?

    init(write: @escaping (String, [String]) -> Int, changeCount: @escaping () -> Int, empty: @escaping () -> Void) {
        self.write = write
        self.changeCount = changeCount
        self.empty = empty
    }

    /// Over the system pasteboard.
    public convenience init() {
        let pasteboard = NSPasteboard.general
        self.init(write: { text, marks in
            let item = NSPasteboardItem()
            item.setString(text, forType: .string)
            for mark in marks { item.setData(Data(), forType: NSPasteboard.PasteboardType(mark)) }
            pasteboard.clearContents()
            pasteboard.writeObjects([item])
            return pasteboard.changeCount
        }, changeCount: { pasteboard.changeCount }, empty: { pasteboard.clearContents() })
    }

    public func copy(_ line: String) {
        written = write(line, Self.marks)
    }

    public func clear() {
        defer { written = nil }
        guard let written, changeCount() == written else { return }
        empty()
    }
}
