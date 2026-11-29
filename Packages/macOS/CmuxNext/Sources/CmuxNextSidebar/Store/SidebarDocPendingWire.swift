import Foundation

/// The wire of the `sidebar_pending_records` op of `cmux_layout_reducer_json` (cmux-layout-reducer
/// sidebar_pending_records.rs): an item record's fields the pending writes read or write, in the Rust structs' names.
nonisolated enum SidebarDocPendingWire {
    struct Group: Codable { var name: String; var color: String?; var icon: String?; var collapsed: Bool }
    struct Item: Codable {
        var id: String, section: String, parent: String?, group: Group?, shows_label: Bool, span: Int?, label: String?
        var icon_url: String?, room: String?
    }
    struct Applied: Decodable { var items: [String: Item] }

    /// `request` with `items` as the op's records; the reply's JSON, nil when Rust refuses it.
    static func call(_ request: [String: Any], items: some Sequence<SidebarDocItem>) -> Data? {
        var request = request
        let wire = Dictionary(items.map { ($0.id, item($0)) }, uniquingKeysWith: { first, _ in first })
        guard let encoded = try? JSONEncoder().encode(wire), let records = try? JSONSerialization.jsonObject(with: encoded) else { return nil }
        request["items"] = records
        guard let data = try? JSONSerialization.data(withJSONObject: request) else { return nil }
        return RustSidebarClient.raw("sidebar_pending_records", data)
    }

    static func item(_ record: SidebarDocItem) -> Item {
        var group: Group?
        if case let .group(name, color, icon, collapsed) = record.body { group = Group(name: name, color: color, icon: icon, collapsed: collapsed) }
        return Item(id: record.id, section: record.section, parent: record.parent, group: group, shows_label: record.showsLabel,
                    span: record.span, label: record.label, icon_url: record.iconURL, room: record.room)
    }

    /// The id a write (`{"update"|"create"|"item": {"id": ...}}`) names.
    static func id(_ write: Any) -> String? {
        ((write as? [String: Any])?.values.first as? [String: Any])?["id"] as? String
    }

    /// `old` with the fields Rust answered for it, or the new group record Rust made.
    static func record(_ item: Item, over old: SidebarDocItem?) -> SidebarDocItem {
        var record = old ?? SidebarDocItem(id: item.id, section: item.section, parent: item.parent,
                                           body: .group(name: "", color: nil, icon: nil, collapsed: false))
        if let group = item.group, record.body.isGroup {
            record.body = .group(name: group.name, color: group.color, icon: group.icon, collapsed: group.collapsed)
        }
        (record.showsLabel, record.span, record.label, record.iconURL, record.room) = (item.shows_label, item.span, item.label, item.icon_url, item.room)
        return record
    }
}
