import Foundation

/// Keyboard reorder (Cmd-Opt-Up/Down): moves the selected block one slot.
///
/// A slot is every place the block could be inserted, in visual order, inside
/// the block's current section. Moving down past an expanded group enters it
/// as the first child; moving up from a group's first child leaves it.
/// Subgroups are entered the same way. Collapsed groups are stepped over. The block never leaves its section, so
/// keyboard reorder never pins, unpins, or crosses machines by surprise.
public nonisolated enum KeyboardReorder {
    public enum Direction: Sendable {
        case up
        case down
    }

    /// The slot one step `direction` from the block `ids` (the shared rule, `sidebar_edits` `keyboard_target`).
    public static func target(moving ids: [WorkspaceID], direction: Direction, in sections: [SidebarSection]) -> DropPosition? {
        var request = RustEditRequest("keyboard_target", sections: RustSidebarEdits(sections).sections)
        (request.ids, request.direction) = (ids.map(\.rawValue), direction == .up ? "up" : "down")
        return (RustSidebarClient.call("sidebar_edits", request, as: RustEditPosition?.self) ?? nil)?.swiftValue
    }
}

/// Case- and diacritic-insensitive filter: every whitespace-separated token
/// must appear in the title, folder line or status.
public nonisolated enum SidebarFilter {
    /// Whether `query` contains any non-whitespace token (O(1) UTF-8 check without scanning workspaces).
    public static func isActive(_ query: String) -> Bool {
        SidebarUTF8Helpers.hasNonWhitespace(query)
    }

    public static func matches(_ query: String, in sections: [SidebarSection]) -> Set<WorkspaceID>? {
        guard isActive(query) else { return nil }
        let tokens = query.split(whereSeparator: \.isWhitespace).map { normalize(String($0)) }
        guard !tokens.isEmpty else { return nil }
        var result = Set<WorkspaceID>()
        if tokens.contains(where: \.isEmpty) { return result }

        // Per-field ASCII matching is exact whenever no normalized token contains `" "` or `"·"` (the join separators).
        var canMatchPerField = true
        var allTokensASCII = true
        var asciiTokens: [[UInt8]] = []
        asciiTokens.reserveCapacity(tokens.count)
        for token in tokens {
            if token.utf8.contains(0x20) || token.contains("·") {
                canMatchPerField = false
                allTokensASCII = false
                break
            }
            if SidebarUTF8Helpers.isASCII(token) {
                asciiTokens.append(Array(token.utf8))
            } else {
                allTokensASCII = false
            }
        }

        func test(_ ws: SidebarWorkspace) {
            if canMatchPerField,
               SidebarUTF8Helpers.isASCII(ws.title),
               ws.directory.map(SidebarUTF8Helpers.isASCII) ?? true,
               ws.branch.map(SidebarUTF8Helpers.isASCII) ?? true,
               ws.status.map(SidebarUTF8Helpers.isASCII) ?? true {
                // Non-ASCII normalized tokens cannot appear in an all-ASCII workspace.
                guard allTokensASCII else { return }
                for needle in asciiTokens {
                    let hit = SidebarUTF8Helpers.asciiContainsLowercased(ws.title, needle: needle)
                        || (ws.directory.map { SidebarUTF8Helpers.asciiContainsLowercased($0, needle: needle) } ?? false)
                        || (ws.branch.map { SidebarUTF8Helpers.asciiContainsLowercased($0, needle: needle) } ?? false)
                        || (ws.status.map { SidebarUTF8Helpers.asciiContainsLowercased($0, needle: needle) } ?? false)
                    if !hit { return }
                }
                result.insert(ws.id)
                return
            }
            let haystack = normalize([ws.title, ws.folderLine ?? "", ws.status ?? ""].joined(separator: " "))
            if tokens.allSatisfy({ haystack.contains($0) }) { result.insert(ws.id) }
        }

        for s in sections.indices {
            for n in sections[s].nodes.indices {
                switch sections[s].nodes[n] {
                case let .workspace(ws):
                    test(ws)
                case let .group(group):
                    for w in group.workspaces.indices { test(group.workspaces[w]) }
                case .item:
                    break
                }
            }
        }
        return result
    }

    static func normalize(_ s: String) -> String {
        s.folding(options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive], locale: nil)
    }
}
