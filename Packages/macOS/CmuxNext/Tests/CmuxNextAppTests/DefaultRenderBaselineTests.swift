import AppKit
@testable import CmuxNextApp
@testable import CmuxNextDesign
import CmuxNextDesignTokens
@testable import CmuxNextSettings
@testable import CmuxNextSidebar
import Foundation
import Testing

/// What a person with no settings sees, as text: the sidebar drawn from an empty config (the golden look screen's
/// `cmux` row: two project groups, a loose shell, one chat running a subagent), every `sidebar.*` preference that
/// shapes it, and every look or arm the app chooses by default (each toggle and choice in Debug Settings).
///
/// Leo, 2026-11-24 00:50Z, after cmux#52340 (sidebar row layouts) and the group look Lawrence asked about ("who
/// changed how groups look like?"): "in general we just wanna make sure in future e.g. we dont accidentally
/// unintnteially merge a weird customization as a default thingy". A customization is opt-in; this file is the
/// default it must leave alone. A change to it is a change to everyone's app, so land-judge's
/// removal-merged-unnoticed rule (leo-workspace tools/silent_removal.py, "default render") refuses a PR that
/// changes it unless its body has a `changes default: Leo, YYYY-MM-DD: "..."` line. Class page: cmuxterm-hq
/// docs/handbook/customization-leaked-into-default.md.
///
/// A PR that means to change the default regenerates the baseline with `CMUX_UPDATE_DEFAULT_RENDER=1` and quotes Leo.
@MainActor @Suite(.serialized) struct DefaultRenderBaselineTests {
    static let baseline = "Packages/macOS/CmuxNext/Tests/Fixtures/default-render/native.txt"
    /// A fixed clock: ages and folds read the same on every run.
    static let now = Date(timeIntervalSince1970: 1_800_000_000)

    static func sections() -> [SidebarSection] {
        var sections = AAGoldenLookGalleryTests.sections(now: now)
        // One chat runs a subagent: what a row draws for it with the session tree at its default.
        if case .group(var atlas) = sections[0].nodes[0] {
            atlas.workspaces[1].subagents = SidebarSubagents(items: [
                SidebarSubagent(id: "sub-1", title: "Read the checkout test logs", state: .running, tab: TabID("t-sub-1")),
            ])
            sections[0].nodes[0] = .group(atlas)
        }
        return sections
    }

    /// The default `sidebar.*` preferences, one `name = value` line each.
    static func preferenceLines(_ preferences: SidebarSectionsPreferences) -> [String] {
        Mirror(reflecting: preferences).children.compactMap { child in
            child.label.map { "sidebar.\($0) = \(describe(child.value))" }
        }
    }

    /// Every toggle and choice tunable's default: a look or arm the app draws without an override. Numbers, colors and
    /// springs are tuning, not a look, and stay out.
    static func tunableLines() -> [String] {
        TunableCatalog.all.compactMap { descriptor -> String? in
            switch descriptor.kind {
            case .bool, .choice: "tunable \(descriptor.key) = \(TunableExport.swiftLiteral(descriptor.defaultValue))"
            default: nil
            }
        }.sorted()
    }

    /// The layout's rows, each with the fields that differ from an empty one.
    static func rowLines(_ layout: SidebarLayout) -> [String] {
        layout.rows.map { row in
            var parts = ["row \(describe(row.key))", "height \(row.height)", "depth \(row.depth)"]
            if row.isCollapsed { parts.append("collapsed") }
            if row.childCount > 0 { parts.append("children \(row.childCount)") }
            if let content = row.content {
                for child in Mirror(reflecting: content).children {
                    guard let label = child.label else { continue }
                    let value = describe(child.value)
                    if ["nil", "false", "[]", "0", "0.0", "standard", "dot", "none"].contains(value) { continue }
                    parts.append("\(label) \(value)")
                }
            }
            return parts.joined(separator: " | ")
        }
    }

    /// `value` as `String(describing:)` prints it, except that a Set's elements and a Dictionary's entries are listed
    /// in sorted order. Swift seeds each hash table per instance and per process, so the plain description of an equal
    /// set changes order from run to run, and the baseline line with it.
    static func describe(_ value: Any) -> String {
        let mirror = Mirror(reflecting: value)
        if mirror.displayStyle == .optional {
            guard let some = mirror.children.first?.value else { return "nil" }
            return describe(some)
        }
        return canonical(value, nested: false).replacingOccurrences(of: "\n", with: " ")
    }

    /// The standard library's description of `value` (`print` at the top, `debugPrint` inside), rebuilt from its
    /// Mirror only where a Set or Dictionary with two or more entries sits inside it; everything else keeps the
    /// standard text, so the baseline changes only where the order did.
    static func canonical(_ value: Any, nested: Bool) -> String {
        guard holdsUnorderedEntries(value) else { return nested ? String(reflecting: value) : String(describing: value) }
        let mirror = Mirror(reflecting: value)
        let children = Array(mirror.children)
        let typeName = nested ? String(reflecting: type(of: value)) : String(describing: type(of: value))
        func inner(_ child: Any) -> String { canonical(child, nested: true) }
        switch mirror.displayStyle {
        case .set:
            return "Set([" + children.map { inner($0.value) }.sorted().joined(separator: ", ") + "])"
        case .dictionary:
            let entries = children.map { entry -> String in
                let pair = Array(Mirror(reflecting: entry.value).children)
                guard pair.count == 2 else { return inner(entry.value) }
                return "\(inner(pair[0].value)): \(inner(pair[1].value))"
            }
            return "[" + entries.sorted().joined(separator: ", ") + "]"
        case .collection:
            return "[" + children.map { inner($0.value) }.joined(separator: ", ") + "]"
        case .optional:
            return "Optional(\(inner(children[0].value)))"
        case .tuple:
            return "(" + children.map { child in
                guard let label = child.label, !label.hasPrefix(".") else { return inner(child.value) }
                return "\(label): \(inner(child.value))"
            }.joined(separator: ", ") + ")"
        case .enum:
            let payload = children[0]
            let name = (nested ? "\(typeName)." : "") + (payload.label ?? "")
            let isTuple = Mirror(reflecting: payload.value).displayStyle == .tuple
            return isTuple ? name + inner(payload.value) : "\(name)(\(inner(payload.value)))"
        default:
            return typeName + "(" + children.map { "\($0.label ?? "_"): \(inner($0.value))" }.joined(separator: ", ") + ")"
        }
    }

    /// Whether `value`'s standard description lists a hash-ordered collection of two or more entries. A class or a
    /// type with its own description prints its own text, not its fields, and counts as a leaf.
    static func holdsUnorderedEntries(_ value: Any) -> Bool {
        let mirror = Mirror(reflecting: value)
        switch mirror.displayStyle {
        case .set?, .dictionary?:
            // Only the standard Set and Dictionary are hash-ordered; an ordered type with the same display style
            // (`KeyValuePairs`, an ordered dictionary) keeps its order and its own text.
            guard value is any HashOrderedCollection else { return false }
            return mirror.children.count > 1 || mirror.children.contains { holdsUnorderedEntries($0.value) }
        case .collection?, .optional?, .tuple?:
            return mirror.children.contains { holdsUnorderedEntries($0.value) }
        case .struct?, .enum?:
            if value is CustomDebugStringConvertible || value is CustomStringConvertible || value is TextOutputStreamable {
                return false
            }
            return mirror.children.contains { holdsUnorderedEntries($0.value) }
        default:
            return false
        }
    }

    /// Equal sets with their own storage, as separate app runs build them: Swift seeds each Set's and Dictionary's
    /// hash table per instance (and per process), so `String(describing:)` lists their elements in a different
    /// order each time. Every one must render the same, in sorted order.
    @Test func aSetRendersInOneOrderWhateverItsStorage() {
        let elements: [WorkspaceRowElement] = [.icon, .progress, .working, .branch, .ports]
        var renders = Set<String>()
        for capacity in 0..<64 {
            var shown = Set<WorkspaceRowElement>(minimumCapacity: capacity)
            for element in capacity.isMultiple(of: 2) ? elements : elements.reversed() { shown.insert(element) }
            renders.insert(Self.describe(WorkspaceRowPreferences(base: WorkspaceRowElements(shown: shown))))
        }
        #expect(renders.count == 1, "one Set drew \(renders.count) orders:\n\(renders.sorted().joined(separator: "\n"))")
        let sorted = elements.map { "CmuxNextDesignTokens.WorkspaceRowElement.\($0)" }.sorted().joined(separator: ", ")
        #expect(renders.first?.contains("shown: Set([\(sorted)])") == true, "\(renders.first ?? "")")
    }

    /// The same for a Dictionary's keys.
    @Test func aDictionaryRendersInOneOrderWhateverItsStorage() {
        var renders = Set<String>()
        for capacity in 0..<64 {
            var map = [String: Int](minimumCapacity: capacity)
            for (offset, key) in ["delta", "alpha", "echo", "charlie", "bravo"].enumerated() { map[key] = offset }
            renders.insert(Self.describe(map))
        }
        #expect(renders == ["[\"alpha\": 1, \"bravo\": 4, \"charlie\": 3, \"delta\": 0, \"echo\": 2]"], "\(renders.sorted())")
    }

    /// An ordered collection with a dictionary's display style keeps its order: reordering it changes what people
    /// see, so the baseline must show it.
    @Test func orderedPairsKeepTheirOrder() {
        let pairs: KeyValuePairs<String, Int> = ["delta": 0, "alpha": 1]
        #expect(Self.describe(pairs) == String(describing: pairs))
        #expect(Self.describe([pairs]) == String(describing: [pairs]))
    }

    static func render() -> String {
        let snapshot = CmuxConfigSnapshot.parse(.object([:]), validDensities: SettingsApplier.validDensities,
                                                validMetrics: SettingsApplier.validMetrics)
        let preferences = snapshot.sidebarSections
        let model = SidebarModel(sections: sections(), activeWorkspaceID: AAGoldenLookGalleryTests.selected)
        model.applyListPreferences(preferences)
        var options = model.listOptions()
        options.now = now
        let layout = SidebarLayout.make(sections: model.sections, metrics: .standard, options: options)
        let lines = ["# What a person with no settings sees (DefaultRenderBaselineTests). Changing a line changes everyone's",
                     "# app: the PR quotes Leo in a `changes default: Leo, YYYY-MM-DD: \"...\"` line (land-judge refuses it",
                     "# otherwise). Regenerate: CMUX_UPDATE_DEFAULT_RENDER=1.",
                     "", "## sidebar preferences"] + preferenceLines(preferences)
            + ["", "## group header", "group.background = \(describe(model.groupHeaderDetails.background))",
               "group.memberCount = \(describe(model.groupHeaderDetails.memberCount))",
               "group.unreadCount = \(describe(model.groupHeaderDetails.unreadCount))",
               "", "## sidebar rows (golden look fixture, no config)"] + rowLines(layout)
            + ["", "## looks and arms (toggle and choice tunables)"] + tunableLines()
        return lines.joined(separator: "\n") + "\n"
    }

    @Test func theDefaultRenderMatchesItsBaseline() throws {
        let url = AANestedGroupsGalleryTests.repoRoot.appending(path: Self.baseline)
        let drawn = Self.render()
        if ProcessInfo.processInfo.environment["CMUX_UPDATE_DEFAULT_RENDER"] == "1" {
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try drawn.write(to: url, atomically: true, encoding: .utf8)
            return
        }
        let kept = (try? String(contentsOf: url, encoding: .utf8)) ?? ""
        let before = Set(kept.split(separator: "\n", omittingEmptySubsequences: false))
        let after = Set(drawn.split(separator: "\n", omittingEmptySubsequences: false))
        let gone = kept.split(separator: "\n").filter { !after.contains($0) }
        let new = drawn.split(separator: "\n").filter { !before.contains($0) }
        if kept != drawn { print("default-render-begin\n\(drawn)default-render-end") }
        #expect(kept == drawn, """
            The no-settings render changed (\(Self.baseline)). A customization must leave the default alone: put the \
            change behind its setting. If the default is meant to change, regenerate with CMUX_UPDATE_DEFAULT_RENDER=1 \
            and add `changes default: Leo, YYYY-MM-DD: "..."` to the PR body.
            was:
            \(gone.joined(separator: "\n"))
            now:
            \(new.joined(separator: "\n"))
            """)
    }
}

/// The standard library's hash-ordered collections: their description lists entries in a per-instance order
/// (``DefaultRenderBaselineTests/canonical(_:nested:)`` sorts them). Nothing else conforms.
private protocol HashOrderedCollection {}
extension Set: HashOrderedCollection {}
extension Dictionary: HashOrderedCollection {}
