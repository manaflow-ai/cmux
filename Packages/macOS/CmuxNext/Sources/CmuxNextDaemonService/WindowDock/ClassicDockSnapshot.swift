public import CmuxNextCompat
public import CmuxNextDaemon
public import CmuxNextWakeups
public import Foundation

/// Reads classic cmux's persisted window Dock (`windows[*].dock`, a `SessionSplitContainerSnapshot`) from
/// classic's newest `session-<bundle>.json` (cmux#74660). Used as a read-only fallback when a user already in
/// cmux NEXT opens the right dock with Cmd-Opt-B and has no `dock.json`, restoring their classic Dock layout
/// (splits, terminal working directories, and browser URLs) without modifying classic's files.
public nonisolated struct ClassicDockSnapshot: Sendable {
    public init() {}

    /// Classic's sessions folder resolved through ``BuildStatePaths`` so DEV builds stay isolated.
    public static func sessionsDirectory(
        paths: BuildStatePaths = .current,
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> URL {
        paths.classicSessionsDirectory(environment: environment)
    }

    /// Whether `bundle` is a classic cmux bundle identifier (delegated to ``BuildIdentity``).
    public static func isClassicBundleID(_ bundle: String) -> Bool {
        BuildIdentity.isClassicSessionBundleID(bundle)
    }

    /// Whether classic left a `session-<bundle>.json` in `sessionsDirectory` (default: this build's classic folder),
    /// read on a blocking lane of `work`. A failed launch import says so only then, so a person who never ran classic
    /// is not told an import failed.
    public static func hasSavedSession(in sessionsDirectory: URL? = nil, work: BackgroundWork) async -> Bool {
        let directory = sessionsDirectory ?? Self.sessionsDirectory()
        return (try? await work.run(.userBlocking, mayBlock: .files) { newestSessionFile(in: directory) != nil }) ?? false
    }

    /// Reads the newest classic `session-<bundle>.json` in `sessionsDirectory` and returns the first window's
    /// non-empty Dock as a `WorkspaceBlueprint.Node`. Nil when no session or no non-empty Dock exists.
    /// Call on a blocking lane.
    public static func loadNewest(in sessionsDirectory: URL, home: String, browsers: Bool) -> WorkspaceBlueprint.Node? {
        guard let url = newestSessionFile(in: sessionsDirectory),
              let data = try? Data(blockingContentsOf: url) else { return nil }
        return decodeFirstDock(from: data, home: home, browsers: browsers)
    }

    /// Decodes the first non-empty `windows[*].dock` from a classic `AppSessionSnapshot` JSON body.
    public static func decodeFirstDock(from data: Data, home: String, browsers: Bool) -> WorkspaceBlueprint.Node? {
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let windows = root["windows"] as? [[String: Any]] else { return nil }
        for window in windows {
            guard let dock = window["dock"] as? [String: Any],
                  let node = decodeDockContainer(dock, home: home, browsers: browsers),
                  !node.tabs.isEmpty else { continue }
            return node
        }
        return nil
    }

    /// Decodes one `SessionSplitContainerSnapshot` (`{layout, panels}`) into a `WorkspaceBlueprint.Node`.
    public static func decodeDockContainer(_ container: [String: Any], home: String, browsers: Bool) -> WorkspaceBlueprint.Node? {
        guard let panels = container["panels"] as? [[String: Any]] else { return nil }
        var tabsByID: [String: WorkspaceBlueprint.Tab] = [:]
        var orderedIDs: [String] = []
        for panel in panels {
            guard let id = panel["id"] as? String, tabsByID[id] == nil,
                  let tab = decodeTab(panel, home: home, browsers: browsers) else { continue }
            tabsByID[id] = tab
            orderedIDs.append(id)
        }
        guard !tabsByID.isEmpty else { return nil }
        var placed: Set<String> = []
        if let layout = container["layout"] as? [String: Any] {
            return decodeLayout(layout, tabsByID: tabsByID, placed: &placed)
        }
        return .pane(orderedIDs.compactMap { tabsByID[$0] })
    }

    private static func newestSessionFile(in directory: URL) -> URL? {
        guard let items = try? FileManager.checked.contentsOfDirectory(
            at: directory,
            includingPropertiesForKeys: [.contentModificationDateKey],
            options: [.skipsHiddenFiles]
        ) else { return nil }
        var best: (url: URL, modified: Date)?
        for url in items {
            let name = url.lastPathComponent
            guard name.hasPrefix("session-"), name.hasSuffix(".json") else { continue }
            let stem = String(name.dropFirst("session-".count).dropLast(".json".count))
            guard !stem.hasSuffix("-previous"), isClassicBundleID(stem) else { continue }
            let modified = (try? url.blockingResourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
            if best.map({ modified > $0.modified }) ?? true { best = (url, modified) }
        }
        return best?.url
    }

    private static func decodeTab(_ panel: [String: Any], home: String, browsers: Bool) -> WorkspaceBlueprint.Tab? {
        switch (panel["type"] as? String) ?? "terminal" {
        case "terminal":
            let terminal = panel["terminal"] as? [String: Any]
            let cwd = nonEmpty(terminal?["workingDirectory"] ?? terminal?["working_directory"])
                ?? nonEmpty(panel["directory"] ?? panel["working_directory"])
                ?? home
            return .terminal(cwd: cwd)
        case "browser":
            guard browsers, let browser = panel["browser"] as? [String: Any],
                  let url = nonEmpty(browser["urlString"] ?? browser["url_string"]) else { return nil }
            return .browser(url: url, engine: nil)
        default:
            return nil
        }
    }

    private static func decodeLayout(
        _ node: [String: Any],
        tabsByID: [String: WorkspaceBlueprint.Tab],
        placed: inout Set<String>
    ) -> WorkspaceBlueprint.Node? {
        if (node["type"] as? String) == "split" {
            let split = (node["split"] as? [String: Any]) ?? node
            let direction: SplitDirection = (split["orientation"] as? String) == "vertical" ? .down : .right
            let rawRatio = (split["dividerPosition"] as? NSNumber)?.doubleValue
                ?? (split["ratio"] as? NSNumber)?.doubleValue
                ?? 0.5
            let ratio = min(max(rawRatio, 0.05), 0.95)
            let first = (split["first"] as? [String: Any]).flatMap { decodeLayout($0, tabsByID: tabsByID, placed: &placed) }
            let second = (split["second"] as? [String: Any]).flatMap { decodeLayout($0, tabsByID: tabsByID, placed: &placed) }
            switch (first, second) {
            case (let a?, let b?): return .split(direction: direction, ratio: ratio, a: a, b: b)
            case (let a?, nil): return a
            case (nil, let b?): return b
            case (nil, nil): return nil
            }
        }
        let pane = (node["pane"] as? [String: Any]) ?? node
        let ids = (pane["panelIds"] as? [String]) ?? (pane["panel_ids"] as? [String]) ?? []
        let tabs = ids.compactMap { id -> WorkspaceBlueprint.Tab? in
            guard placed.insert(id).inserted else { return nil }
            return tabsByID[id]
        }
        return tabs.isEmpty ? nil : .pane(tabs)
    }

    private static func nonEmpty(_ value: Any?) -> String? {
        guard let text = value as? String, !text.isEmpty else { return nil }
        return text
    }
}
