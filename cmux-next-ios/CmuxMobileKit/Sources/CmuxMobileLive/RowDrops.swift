import Foundation
#if canImport(CmuxMobileLinkFFI)
import CmuxMobileLinkFFI
#endif

/// The phone's drag-to-reorder drops still waiting for the Mac's answer, on one Mac's line
/// (cmux-next-ios/docs/workspace-drag-reorder.md). Every document the Mac sends meanwhile is drawn
/// with them replayed on top (`drawn`), so a Mac change that lands first never pulls a dropped row
/// back; a drop goes once the Mac's document read after its answer holds it, or once it no longer
/// applies. The plan and the replay are the Mac's own reducer (`cmux-mobile-link-ffi` `row_drop.rs`).
struct RowDrops: Sendable {
    struct Drop: Sendable, Equatable {
        var key: String
        /// The ops sent with `sidebar.apply`, a JSON array.
        var ops: Data
        /// The Mac answered it: the next document read whole holds it.
        var answered = false
    }

    private(set) var pending: [Drop] = []
    /// The Mac's own document as last read or merged, without the phone's drops: what a drop
    /// plans on and a refusal redraws from.
    var macDocument: Data? {
        didSet { generation &+= 1 }
    }
    /// Counts every change to what is drawn (the Mac's document, a drop added or gone): a drawing
    /// made across an await from an older copy is drawn again when it moved.
    private(set) var generation = 0

    var isEmpty: Bool { pending.isEmpty }
    var answeredKeys: Set<String> { Set(pending.filter(\.answered).map(\.key)) }

    mutating func add(_ drop: Drop) {
        pending.append(drop)
        generation &+= 1
    }
    mutating func answer(_ key: String) {
        if let at = pending.firstIndex(where: { $0.key == key }) { pending[at].answered = true }
    }
    mutating func forget<S: Sequence<String>>(_ keys: S) {
        let gone = Set(keys)
        let before = pending.count
        if !gone.isEmpty { pending.removeAll { gone.contains($0.key) } }
        if pending.count != before { generation &+= 1 }
    }

    /// `[{"key", "ops"}]`, oldest first.
    var pendingJSON: Data {
        let list: [[String: Any]] = pending.compactMap { drop in
            guard let ops = try? JSONSerialization.jsonObject(with: drop.ops) else { return nil }
            return ["key": drop.key, "ops": ops]
        }
        return (try? JSONSerialization.data(withJSONObject: list)) ?? Data("[]".utf8)
    }

    /// `document` (a `sidebar.get` reply from the Mac) with the pending drops on top, and the keys
    /// of the drops that no longer apply to it. The document as it is when none wait.
    func drawn(_ document: Data) -> (document: Data, dropped: [String]) {
        guard !pending.isEmpty else { return (document, []) }
        #if canImport(CmuxMobileLinkFFI)
        guard let overlay = overlayRowDrops(document: document, pending: pendingJSON) else { return (document, []) }
        return (overlay.document, overlay.dropped)
        #else
        return (document, [])
        #endif
    }

    /// What one drop does.
    enum Plan: Sendable, Equatable {
        case move(ops: Data, document: Data)
        case unchanged
        case refused(String)
    }

    /// Plans a drop of the gap `request` (`row_drop::DropRequest` as JSON) on the Mac's document
    /// with the pending drops replayed first.
    func plan(_ request: Data, key: String) -> Plan {
        guard let macDocument else { return .refused("unreadable") }
        #if canImport(CmuxMobileLinkFFI)
        switch planRowDrop(document: macDocument, pending: pendingJSON, request: request, key: key) {
        case .move(let ops, let document): return .move(ops: ops, document: document)
        case .unchanged: return .unchanged
        case .refused(let code): return .refused(code)
        }
        #else
        return .refused("unavailable")
        #endif
    }
}
