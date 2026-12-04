/// The sidebar document's arrangement of a set's rows (`SidebarDocProjection.arrange`: one Rust marks call over every
/// row, each row's document item), kept for the next projection of the same rows: a selection that shows or hides a
/// row, a settings reload, and a set of equal rows arrange again only when the document or the drag changed.
extension SidebarModel {
    /// `sections` as the document places them (`docDrag`), or `sections` while the document is off.
    func arranged(_ sections: [SidebarSection]) -> [SidebarSection] {
        guard let drag = docDrag, let document = drag.document, let shown = document.shown else { return sections }
        return arrangeMemo.answer(for: sections, document: document) { shown.arrange(sections, drag: drag) }
    }

    /// Whether `sections` list workspace `id` once (a scan that stops at a second listing; no index is built).
    static func listsOnce(_ id: WorkspaceID, in sections: [SidebarSection]) -> Bool {
        var seen = 0
        for section in sections {
            for node in section.nodes {
                switch node {
                case let .workspace(ws): if ws.id == id { seen += 1 }
                case let .group(group): seen += group.workspaces.lazy.filter { $0.id == id }.count
                case .item: break
                }
                if seen > 1 { return false }
            }
        }
        return seen == 1
    }
}

/// The last arrangement of ``SidebarModel/arranged(_:)``: its rows, the document projection (`shownChanges`), the
/// document's group folds (`groupFoldWrites`: a header with no row here draws the confirmed fold, and a fold moves no
/// projection) and the drag half it was made with (each new `docDrag`, or a change of it, starts a new one), and its answer.
@MainActor final class SidebarArrangeMemo {
    private var last: (sections: [SidebarSection], document: ObjectIdentifier, shown: UInt64, folds: UInt64, drag: UInt64, answer: [SidebarSection])?
    private var drags: UInt64 = 0
    /// Arrangements made (`arrange` ran), for tests.
    private(set) var made = 0

    /// The model's drag half was set or changed: its item and band answers may differ.
    func dragChanged() { drags &+= 1 }

    /// The last answer when `sections` equal its rows under the same document projection, folds and drag half, else
    /// `arrange`.
    func answer(for sections: [SidebarSection], document: SidebarDocStore, arrange: () -> [SidebarSection]) -> [SidebarSection] {
        let key = (ObjectIdentifier(document), document.shownChanges, document.groupFoldWrites, drags)
        if let last, last.document == key.0, last.shown == key.1, last.folds == key.2, last.drag == key.3, last.sections == sections {
            return last.answer
        }
        made += 1
        let answer = arrange()
        last = (sections, key.0, key.1, key.2, key.3, answer)
        return answer
    }
}
