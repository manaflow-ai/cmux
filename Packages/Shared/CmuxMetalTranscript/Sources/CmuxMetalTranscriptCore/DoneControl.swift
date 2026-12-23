import Foundation

/// A button that did what it says, a Copy whose words are on the clipboard: for a moment it has a check for its mark, and says so
/// (webviews `CopyButton.tsx`, `copyButtonModel.ts` `COPIED_MS`).
struct DoneControl {
    static let stays = 1200.0

    var item: String, action: String
    /// Its name while it does: "Copied".
    var word: String
    /// ms since 1970.
    var until: Double
}

extension TranscriptViewport {
    /// The button `action` of item `id` did it, and says `word`.
    public func did(_ action: String, ofItem id: String, saying word: String) {
        let now = document.clock()
        done.removeAll { $0.until <= now || $0.item == id && $0.action == action }
        done.append(DoneControl(item: id, action: action, word: word, until: now + DoneControl.stays))
    }

    public var isAnyDone: Bool { !done.isEmpty }

    /// What `control` of block `index` says while it is done; nil: its own name.
    public func done(_ control: PlacedControl, of index: Int) -> String? {
        guard !done.isEmpty, document.blocks.indices.contains(index) else { return nil }
        let id = document.items[Int(document.blocks[index].item)].id, now = document.clock()
        return done.first { $0.item == id && $0.action == control.action && $0.until > now }?.word
    }

    /// When the next one is its own again.
    var doneEnds: Double? {
        guard !done.isEmpty else { return nil }
        let now = document.clock()
        done.removeAll { $0.until <= now }
        return done.map(\.until).min()
    }
}
