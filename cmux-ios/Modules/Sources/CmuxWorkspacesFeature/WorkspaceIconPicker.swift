import CmuxDesignSystem
import CmuxDomain
import SwiftUI

/// Set Icon…'s sheet: every SF Symbol this iPhone draws, searchable by name and keyword, or one
/// emoji. A tap sets the icon and closes the sheet.
struct WorkspaceIconPicker: View {
    let workspace: Workspace
    let choose: @MainActor (String?) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var catalog: WorkspaceSymbolCatalog?
    @State private var query = ""
    @State private var emoji = ""

    var body: some View {
        NavigationStack {
            content
                .navigationTitle("Set Icon")
                .navigationBarTitleDisplayMode(.inline)
                .searchable(text: $query, placement: .navigationBarDrawer(displayMode: .always), prompt: "Search symbols")
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) {
                        Button("Cancel") { dismiss() }
                    }
                    if workspace.icon != nil {
                        ToolbarItem(placement: .destructiveAction) {
                            Button("Remove Icon", role: .destructive) { pick(nil) }
                                .accessibilityIdentifier("iconPicker.remove")
                        }
                    }
                }
        }
        .task {
            guard catalog == nil else { return }
            catalog = await WorkspaceSymbolCatalog.load()
        }
        .accessibilityIdentifier("iconPicker")
    }

    @ViewBuilder private var content: some View {
        if let catalog {
            let names = catalog.search(query)
            ScrollView {
                VStack(alignment: .leading, spacing: Spacing.l) {
                    if query.isEmpty { emojiRow }
                    if catalog.names.isEmpty {
                        ContentUnavailableView("No Symbols", systemImage: "questionmark.square.dashed",
                                               description: Text("This iPhone didn't list its symbols. Type an emoji above."))
                    } else if names.isEmpty {
                        ContentUnavailableView.search(text: query)
                    } else {
                        Text(names.count == 1 ? "1 symbol" : "\(names.count) symbols")
                            .font(Typeface.meta)
                            .foregroundStyle(Palette.label2)
                            .padding(.horizontal, Spacing.xl)
                        // The phone's own symbol names: a fixed set, drawn lazily, not a list that grows.
                        LazyVGrid(columns: [GridItem(.adaptive(minimum: 52), spacing: Spacing.s)], spacing: Spacing.s) {
                            ForEach(names, id: \.self) { name in cell(name) }
                        }
                        .padding(.horizontal, Spacing.l)
                    }
                }
                .padding(.vertical, Spacing.m)
            }
            .background(Palette.bg.color.ignoresSafeArea())
        } else {
            Spinner()
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(Palette.bg.color.ignoresSafeArea())
        }
    }

    /// One emoji instead of a symbol, as the Mac's Emoji tab.
    private var emojiRow: some View {
        HStack(spacing: Spacing.m) {
            TextField("One emoji", text: $emoji)
                .textFieldStyle(.roundedBorder)
                .accessibilityIdentifier("iconPicker.emoji")
            Button("Use Emoji") {
                if let value = WorkspaceIconText.emoji(emoji) { pick(value) }
            }
            .disabled(WorkspaceIconText.emoji(emoji) == nil)
        }
        .padding(.horizontal, Spacing.xl)
    }

    private func cell(_ name: String) -> some View {
        let chosen = workspace.icon == name
        return Button {
            pick(name)
        } label: {
            Image(systemName: name)
                .font(.title2)
                .frame(width: 52, height: 52)
                .foregroundStyle(Palette.label)
                .background(Palette.label.color.opacity(chosen ? 0.18 : 0.06), in: .rect(cornerRadius: Radius.avatar, style: .continuous))
                .overlay {
                    if chosen {
                        RoundedRectangle(cornerRadius: Radius.avatar, style: .continuous)
                            .strokeBorder(Palette.label.color.opacity(0.6), lineWidth: 2)
                    }
                }
        }
        .buttonStyle(.pressFill)
        .accessibilityLabel(name)
        .accessibilityAddTraits(chosen ? .isSelected : [])
        .accessibilityIdentifier("iconPicker.symbol.\(name)")
    }

    private func pick(_ icon: String?) {
        choose(icon)
        dismiss()
    }
}

/// The text of a workspace icon: an SF Symbol name or one emoji.
enum WorkspaceIconText {
    /// An SF Symbol name as the Mac stores it: lowercase words of letters and digits joined by
    /// single dots, at most 128 bytes.
    static func isSymbolName(_ text: String) -> Bool {
        guard !text.isEmpty, text.utf8.count <= 128, !text.hasPrefix("."), !text.hasSuffix("."), !text.contains("..") else { return false }
        return text.utf8.allSatisfy { ($0 >= 0x61 && $0 <= 0x7A) || ($0 >= 0x30 && $0 <= 0x39) || $0 == 0x2E }
    }

    /// `text` when it is exactly one emoji.
    static func emoji(_ text: String) -> String? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.count == 1, let first = trimmed.unicodeScalars.first,
              first.properties.isEmojiPresentation || (first.properties.isEmoji && trimmed.unicodeScalars.count > 1) else { return nil }
        return trimmed
    }
}

/// Every SF Symbol this iPhone draws, for Set Icon…'s picker: the names from the system's
/// CoreGlyphs bundle (`name_availability.plist`, else `symbol_order.plist`), in the system's order,
/// each with its search keywords (`symbol_search.plist`, by the nearest dotted prefix). Read at run
/// time from the phone's own system only: the app ships no copy of Apple's symbol names or
/// keywords. Without those files the catalog is empty and the picker says so.
struct WorkspaceSymbolCatalog: Equatable, Sendable {
    var names: [String]
    /// Aligned with `names`: the keywords joined by spaces ("" for none).
    var keywords: [String]

    static let empty = WorkspaceSymbolCatalog(names: [], keywords: [])

    /// The CoreGlyphs bundles to try: the simulator runtime's, then the system's.
    static func systemBundles(environment: [String: String] = ProcessInfo.processInfo.environment) -> [URL] {
        let path = "System/Library/CoreServices/CoreGlyphs.bundle"
        var urls: [URL] = []
        if let root = environment["IPHONE_SIMULATOR_ROOT"], !root.isEmpty {
            urls.append(URL(fileURLWithPath: root, isDirectory: true).appendingPathComponent(path, isDirectory: true))
        }
        urls.append(URL(fileURLWithPath: "/" + path, isDirectory: true))
        return urls
    }

    /// The catalog, read off the main actor (about 1 MB of property lists).
    static func load() async -> WorkspaceSymbolCatalog {
        await Task.detached(priority: .userInitiated) { read() }.value
    }

    /// The first readable catalog of `bundles`.
    static func read(bundles: [URL] = systemBundles()) -> WorkspaceSymbolCatalog {
        for url in bundles {
            guard let bundle = Bundle(url: url) else { continue }
            let catalog = read { name in bundle.url(forResource: name, withExtension: "plist") }
            if !catalog.names.isEmpty { return catalog }
        }
        return .empty
    }

    /// The catalog from the property lists `file` finds by name.
    static func read(_ file: (String) -> URL?) -> WorkspaceSymbolCatalog {
        func plist(_ name: String) -> Any? {
            guard let url = file(name), let data = try? Data(contentsOf: url) else { return nil }
            return try? PropertyListSerialization.propertyList(from: data, format: nil)
        }
        let order = plist("symbol_order") as? [String] ?? []
        let available: Set<String>
        if let symbols = (plist("name_availability") as? [String: Any])?["symbols"] as? [String: Any] {
            available = Set(symbols.keys.filter(WorkspaceIconText.isSymbolName))
        } else {
            available = Set(order.filter(WorkspaceIconText.isSymbolName))
        }
        var names: [String] = []
        var placed = Set<String>()
        for name in order where available.contains(name) && placed.insert(name).inserted {
            names.append(name)
        }
        names += available.subtracting(placed).sorted()
        let search = plist("symbol_search") as? [String: [String]] ?? [:]
        return WorkspaceSymbolCatalog(names: names, keywords: names.map { lookup($0, in: search)?.joined(separator: " ") ?? "" })
    }

    /// `name`'s entry in `table`, else the entry of its nearest dotted prefix (`heart.fill` -> `heart`).
    static func lookup<Value>(_ name: String, in table: [String: Value]) -> Value? {
        var parts = name.split(separator: ".")
        while !parts.isEmpty {
            if let value = table[parts.joined(separator: ".")] { return value }
            parts.removeLast()
        }
        return nil
    }

    /// The names that match `query`: every word of it in the name or its keywords, names that
    /// start with the query first. Empty query: every name.
    func search(_ query: String) -> [String] {
        let words = query.lowercased().split(whereSeparator: \.isWhitespace).map(String.init)
        guard !words.isEmpty else { return names }
        var prefix: [String] = []
        var rest: [String] = []
        for (index, name) in names.enumerated() {
            let haystack = name + " " + keywords[index].lowercased()
            guard words.allSatisfy({ haystack.contains($0) }) else { continue }
            if name.hasPrefix(words[0]) { prefix.append(name) } else { rest.append(name) }
        }
        return prefix + rest
    }
}
