public import Foundation

/// One browser profile's bookmarks: nodes by id and each parent's ordered
/// children. A value type, so the App can apply an operation optimistically
/// and the file store can save the result. Every rule of bookmarks.md
/// section 1 is enforced in `apply`.
public nonisolated struct BookmarkTree: Sendable, Equatable {
    public private(set) var nodes: [String: BookmarkNode] = [:]
    /// Parent id (root raw value or folder id) to ordered child ids.
    public private(set) var childIDs: [String: [String]] = [:]
    /// `BookmarkURL.key` of every `url` node, with how many nodes hold it
    /// (the omnibar star asks on every navigation).
    private var urlKeys: [String: Int] = [:]

    public init() {}

    /// A tree from nodes listed in sibling order (each parent's children in
    /// the order they appear). Nodes whose parent is unknown go to Other
    /// Bookmarks, so nothing a store returns is ever lost.
    public init(ordered: [BookmarkNode]) {
        nodes.reserveCapacity(ordered.count)
        urlKeys.reserveCapacity(ordered.count)
        var known: Set<String> = []
        for node in ordered where node.isFolder { known.insert(node.id) }
        for var node in ordered where nodes[node.id] == nil {
            if !BookmarkRoot.isRoot(node.parent), !known.contains(node.parent) || node.parent == node.id { node.parent = BookmarkRoot.other.rawValue }
            nodes[node.id] = node
            childIDs[node.parent, default: []].append(node.id)
            tally(node, by: 1)
        }
        // A parent cycle in stored data (never written by `apply`) would make
        // nodes unreachable: break it by moving the looping folder to Other.
        // Only folders can form cycles; skip scanning non-folder nodes when all folders are acyclic.
        var hasCycle = false
        for folderID in known where nodes[folderID] != nil {
            if depth(of: folderID) == nil { hasCycle = true; break }
        }
        if hasCycle {
            for id in Array(nodes.keys) where depth(of: id) == nil {
                guard var node = nodes[id] else { continue }
                childIDs[node.parent]?.removeAll { $0 == id }
                node.parent = BookmarkRoot.other.rawValue
                nodes[id] = node
                childIDs[node.parent, default: []].append(id)
            }
        }
    }

    // MARK: Reading

    public var count: Int { nodes.count }
    public var isEmpty: Bool { nodes.isEmpty }

    public func node(_ id: String) -> BookmarkNode? { nodes[id] }

    /// The bookmarks bar has something to show: a Bookmarks Bar item, or Other Bookmarks (its
    /// trailing button). An empty bar takes no room under the toolbar (#38046).
    public var fillsBookmarksBar: Bool {
        childIDs[BookmarkRoot.bar.rawValue]?.isEmpty == false || childIDs[BookmarkRoot.other.rawValue]?.isEmpty == false
    }

    public func children(of parent: String) -> [BookmarkNode] {
        (childIDs[parent] ?? []).compactMap { nodes[$0] }
    }

    public func index(of id: String) -> Int? {
        guard let node = nodes[id] else { return nil }
        return childIDs[node.parent]?.firstIndex(of: id)
    }

    /// Depth-first preorder: the bar's subtree, then Other Bookmarks'. The
    /// order `init(ordered:)` reads back and the file store writes.
    public var ordered: [BookmarkNode] {
        var result: [BookmarkNode] = []
        result.reserveCapacity(nodes.count)
        func visit(_ parent: String) {
            for id in childIDs[parent] ?? [] {
                guard let node = nodes[id] else { continue }
                result.append(node)
                if node.isFolder { visit(id) }
            }
        }
        for root in BookmarkRoot.allCases { visit(root.rawValue) }
        return result
    }

    /// Every `url` node in tree order.
    public var bookmarks: [BookmarkNode] { ordered.filter { !$0.isFolder } }

    /// `url` nodes whose URL is the same page as `url`.
    public func bookmarks(for url: URL) -> [BookmarkNode] {
        let key = BookmarkURL.key(url)
        let expected = urlKeys[key, default: 0]
        guard expected > 0 else { return [] }
        var matches: [BookmarkNode] = []
        matches.reserveCapacity(expected)
        func visit(_ parent: String) {
            guard matches.count < expected else { return }
            for id in childIDs[parent] ?? [] {
                guard let node = nodes[id] else { continue }
                if node.isFolder {
                    visit(id)
                } else if let nodeURL = node.url, BookmarkURL.key(nodeURL) == key {
                    matches.append(node)
                    if matches.count == expected { return }
                }
            }
        }
        for root in BookmarkRoot.allCases { visit(root.rawValue) }
        return matches
    }

    public func isBookmarked(_ url: URL?) -> Bool {
        guard let url else { return false }
        return urlKeys[BookmarkURL.key(url), default: 0] > 0
    }

    /// Whether `id` is `ancestor` or below it.
    public func isDescendant(_ id: String, of ancestor: String) -> Bool {
        var current: String? = id
        var steps = 0
        while let value = current, steps <= nodes.count {
            if value == ancestor { return true }
            current = nodes[value]?.parent
            steps += 1
        }
        return false
    }

    /// Folder depth below its root (top-level nodes are 1), nil on a cycle.
    public func depth(of id: String) -> Int? {
        var current = id
        var depth = 0
        while let node = nodes[current] {
            depth += 1
            if depth > nodes.count { return nil }
            current = node.parent
        }
        return BookmarkRoot.isRoot(current) ? depth : nil
    }

    /// Titles from the root to `id`'s parent, for "Bookmarks Bar › Work".
    public func folderPath(of id: String) -> [String] {
        var path: [String] = []
        var current = nodes[id]?.parent
        while let value = current, let folder = nodes[value] {
            path.append(folder.displayTitle)
            current = folder.parent
        }
        if let root = current.flatMap(BookmarkRoot.init(rawValue:)) { path.append(root.rawValue) }
        path.reverse()
        return path
    }

    /// The root (`bar` or `other`) that holds `id`.
    public func root(of id: String) -> BookmarkRoot? {
        var current = id
        var steps = 0
        while let node = nodes[current], steps <= nodes.count {
            current = node.parent
            steps += 1
        }
        return BookmarkRoot(rawValue: current)
    }

    /// `id` and every node below it, parents first.
    public func subtree(_ id: String) -> [String] {
        var result = [id]
        var index = 0
        while index < result.count {
            result += childIDs[result[index]] ?? []
            index += 1
        }
        return result
    }

    /// `id` and its subtree as drafts (title, URL, created date, order), to
    /// put a folder back as it was (undo of an import that replaced it).
    public func draft(of id: String) -> BookmarkDraft? {
        guard let node = nodes[id] else { return nil }
        return draft(node, depth: 0)
    }

    private func draft(_ node: BookmarkNode, depth: Int) -> BookmarkDraft {
        let children = node.isFolder && depth < 64 ? self.children(of: node.id).map { draft($0, depth: depth + 1) } : []
        return BookmarkDraft(kind: node.kind, title: node.title, url: node.url, created: node.created, children: children)
    }

    /// The folder created by an import of `sourceKey`, if any.
    public func folder(sourceKey: String) -> BookmarkNode? {
        func visit(_ parent: String) -> BookmarkNode? {
            for id in childIDs[parent] ?? [] {
                guard let node = nodes[id], node.isFolder else { continue }
                if node.sourceKey == sourceKey { return node }
                if let nested = visit(id) { return nested }
            }
            return nil
        }
        for root in BookmarkRoot.allCases {
            if let found = visit(root.rawValue) { return found }
        }
        return nil
    }

    /// Whether `parent` can hold children: a root or a folder of this tree.
    public func isContainer(_ parent: String) -> Bool {
        BookmarkRoot.isRoot(parent) || nodes[parent]?.isFolder == true
    }

    // MARK: Index upkeep

    private mutating func tally(_ node: BookmarkNode?, by delta: Int) {
        guard let node, !node.isFolder, let url = node.url else { return }
        let key = BookmarkURL.key(url)
        let value = urlKeys[key, default: 0] + delta
        urlKeys[key] = value > 0 ? value : nil
    }
}
