public import CmuxHomeCore
import CoreGraphics

extension HomeController {
    /// The visible transcript rows, top to bottom, then the compose field.
    /// Hosts mirror these as accessibility elements (NSAccessibilityElement,
    /// UIAccessibilityElement) and refresh them on `onAccessibilityChange`.
    public func accessibilityItems() -> [HomeAXItem] {
        let names = Dictionary((summary?.participants ?? []).map { ($0.id, $0.displayName) }, uniquingKeysWith: { a, _ in a })
        let authors = Dictionary(items.map { ($0.key.rawValue, $0.author) }, uniquingKeysWith: { a, _ in a })
        let shown = scene.visible.values.compactMap { r in scene.visibleIndex[ObjectIdentifier(r)] }.sorted()
        var out: [HomeAXItem] = []
        for i in shown where i < scene.model.count {
            guard let row = scene.model.rows[checked: i], !row.ghost else { continue }
            let spec = row.spec
            let top = scene.windowY(contentY: scene.layout.contentTop(i))
            guard top + spec.height > scene.topInset, top < scene.anchorY else { continue }
            var frame = CGRect(x: 0, y: top, width: scene.size.width, height: spec.height)
            let label: String, value: String
            switch spec.kind {
            case .part(let p):
                let body = RowArt.bodyRect(spec, metrics: scene.metrics)
                frame = CGRect(x: body.minX, y: top, width: body.width, height: body.height)
                label = Self.accessibilityLabel(p)
                let author = Self.itemKey(of: spec.key).flatMap { authors[$0] }
                if author == me {
                    value = HomeStrings.fromMe
                } else {
                    value = author.map { HomeStrings.from(names[$0] ?? $0.rawValue) } ?? ""
                }
            case .separator(let bold, let rest): label = bold + " " + rest; value = ""
            case .receipt(let text), .failedLabel(let text): label = text; value = ""
            case .unsent(let outgoing): label = outgoing ? HomeStrings.unsentMine : HomeStrings.unsentTheirs; value = ""
            case .typing: label = HomeStrings.typing; value = ""
            case .senderName(let name): label = name; value = ""
            }
            let item: IdempotencyKey? = if case .part = spec.kind { Self.itemKey(of: spec.key).map { IdempotencyKey($0) } } else { nil }
            out.append(HomeAXItem(id: spec.key, role: .staticText, label: label, value: value, frame: toHost(frame), item: item))
        }
        out.append(HomeAXItem(id: "compose", role: .textArea, label: HomeStrings.composeLabel, value: draft, frame: fieldRect))
        return out
    }

    /// What VoiceOver reads for a bubble: its text, "Photo, <name>",
    /// "Video, <name>" or "<name>, <kind>, <size>".
    static func accessibilityLabel(_ p: PartRow) -> String {
        switch p.content {
        case .text(let text): text.text
        case .media(let media): media.isVideo ? AttachmentStrings.video(media.ref.name) : AttachmentStrings.photo(media.ref.name)
        case .file(let file): AttachmentStrings.file(name: file.fullName, kind: file.kind, size: file.size)
        }
    }

    /// The item key inside a row key ("kind:<item key>[:part]").
    static func itemKey(of rowKey: String) -> String? {
        guard let colon = rowKey.firstIndex(of: ":") else { return nil }
        var rest = rowKey.suffix(from: rowKey.index(after: colon))
        if rowKey.hasPrefix("part:"), let last = rest.lastIndex(of: ":") { rest = rest.prefix(upTo: last) }
        return String(rest)
    }
}
