import Foundation

/// The rows Cmd-P and Cmd-Shift-P put first when the query names a path or a
/// web address: Open it, and Ask Agent about it. The other results follow.
struct GoToPaletteRows {
    var parser = PaletteQueryTargetParser()

    static var section: PaletteSection {
        PaletteSection(id: "goTo", title: PaletteStrings.sectionGoTo, order: -200)
    }

    /// The rows for `query`, empty when it names no place.
    @MainActor
    func items(_ query: String, source: (any PaletteGoToSource)?) -> [PaletteItem] {
        guard let source, let match = parser.parse(query, base: source.baseDirectory()) else { return [] }
        return Self.items(match, source: source)
    }

    /// The rows for `match` (pure; the tests call it).
    @MainActor
    static func items(_ match: PaletteQueryMatch, source: (any PaletteGoToSource)?) -> [PaletteItem] {
        let target = match.target
        let openSymbol: String
        let openAccessory: String
        var openSubtitle: String?
        switch target {
        case .file:
            openSymbol = "doc.text"
            openAccessory = PaletteStrings.kindFile
        case .folder:
            openSymbol = "folder"
            openAccessory = PaletteStrings.kindFolder
            openSubtitle = PaletteStrings.goToFolderHint
        case .web:
            openSymbol = "globe"
            openAccessory = PaletteStrings.kindBrowser
        }
        let open = PaletteCommand(id: "goTo.open", title: PaletteStrings.open, symbol: "return", effect: .perform { [weak source] in
            source?.open(target)
        })
        let prompt = match.trailingText
        let ask = PaletteCommand(id: "goTo.ask", title: PaletteStrings.goToAskCommand, symbol: "bubble.left.and.text.bubble.right",
                                 effect: .perform { [weak source] in source?.askAgent(about: target, prompt: prompt) })
        let copy = PaletteCommand(id: "goTo.copy", title: target.workingDirectory == nil ? PaletteStrings.goToCopyURL : PaletteStrings.copyPath,
                                  symbol: "doc.on.doc", effect: .perform { PaletteClipboard.copy(target.display) })
        var openItem = PaletteItem(id: "goTo:open", title: PaletteStrings.goToOpen(target.display), subtitle: openSubtitle,
                                   accessory: openAccessory, symbol: openSymbol, section: section, primary: open,
                                   alternate: ask, secondary: [copy], frecencyKey: nil)
        openItem.keywords = [query(match)]
        let askTitle = prompt.map { PaletteStrings.goToAskWithPrompt(target.display, $0) } ?? PaletteStrings.goToAsk(target.display)
        var askItem = PaletteItem(id: "goTo:ask", title: askTitle,
                                  subtitle: prompt == nil ? PaletteStrings.goToAskHint : PaletteStrings.goToAskSendsHint,
                                  accessory: PaletteStrings.kindAgentChat, symbol: "bubble.left.and.text.bubble.right",
                                  section: section, primary: ask, secondary: [copy], frecencyKey: nil)
        askItem.keywords = [query(match)]
        // With words after the place, asking is what the user most likely wants.
        return prompt == nil ? [openItem, askItem] : [askItem, openItem]
    }

    private static func query(_ match: PaletteQueryMatch) -> String {
        [match.target.display, match.trailingText].compactMap { $0 }.joined(separator: " ")
    }
}

/// Resolves go-to rows for a palette page without synchronous `stat()` calls on the main actor.
///
/// Web addresses match synchronously (``PaletteQueryTargetParser/parseWeb(_:)``). Path-like
/// queries probe the file system off the main actor with query-generation cancellation and a
/// small instance-scoped cache; when a path exists, `onPathResolved` asks the page to re-deliver.
final class GoToPaletteResolver {
    private nonisolated struct CacheKey: Hashable, Sendable {
        let query: String
        let base: String?
    }

    private enum CachedPath {
        case missing
        case found(PaletteQueryTargetParser.ResolvedPath)
    }

    static let cacheLimit = 64

    private let parser: PaletteQueryTargetParser
    private var cache: [CacheKey: CachedPath] = [:]
    private var cacheOrder: [CacheKey] = []
    private var generation = 0
    private var pendingKey: CacheKey?
    private var task: Task<Void, Never>?

    init(parser: PaletteQueryTargetParser = PaletteQueryTargetParser()) {
        self.parser = parser
    }

    nonisolated deinit {}

    func items(
        _ query: String,
        source: (any PaletteGoToSource)?,
        onPathResolved: @escaping @MainActor () -> Void
    ) -> [PaletteItem] {
        guard let source else { return [] }
        let text = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else {
            cancelPending()
            return []
        }
        let base = source.baseDirectory()
        let key = CacheKey(query: text, base: base)
        if let cached = cache[key] {
            cancelPending()
            let match: PaletteQueryMatch? = switch cached {
            case .found(let resolved): resolved.match
            case .missing: parser.parseWeb(text)
            }
            return match.map { GoToPaletteRows.items($0, source: source) } ?? []
        }
        if PaletteQueryTargetParser.mightBePath(text, base: base) {
            if task == nil || pendingKey != key {
                scheduleResolve(key: key, onPathResolved: onPathResolved)
            }
        } else {
            cancelPending()
        }
        return parser.parseWeb(text).map { GoToPaletteRows.items($0, source: source) } ?? []
    }

    private func cancelPending() {
        generation += 1
        pendingKey = nil
        task?.cancel()
        task = nil
    }

    private func scheduleResolve(key: CacheKey, onPathResolved: @escaping @MainActor () -> Void) {
        cancelPending()
        let requestGeneration = generation
        pendingKey = key
        let home = parser.home
        let kind = parser.kind
        // task-owner: held in `self.task`; cancelled by the next query or cleared on completion
        task = Task { [weak self] in
            let resolved = await PaletteQueryTargetParser.resolvePathOffMain(
                key.query, base: key.base, home: home, kind: kind
            )
            guard !Task.isCancelled, let self, self.generation == requestGeneration else { return }
            self.pendingKey = nil
            self.task = nil
            self.record(resolved.map(CachedPath.found) ?? .missing, for: key)
            if resolved != nil {
                onPathResolved()
            }
        }
    }

    private func record(_ entry: CachedPath, for key: CacheKey) {
        if cache[key] == nil {
            if cacheOrder.count >= Self.cacheLimit {
                let evicted = cacheOrder.removeFirst()
                cache.removeValue(forKey: evicted)
            }
            cacheOrder.append(key)
        }
        cache[key] = entry
    }
}
