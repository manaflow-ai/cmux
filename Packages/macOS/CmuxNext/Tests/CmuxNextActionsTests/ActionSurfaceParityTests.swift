import AppKit
@testable import CmuxNextActions
import Foundation
import Testing

/// The surface parity rule (plans/cmux-next/actions.md): every action is
/// offered on the CLI, a right-click menu and the palette, or names why not.
/// The catalog is finite, so each property below is checked for every
/// element: an exhaustive check, not a sample.
@MainActor
@Suite struct ActionSurfaceParityTests {
    let catalog = ActionCatalog.all

    @Test func everyActionDeclaresEverySurface() {
        var missing: [String] = []
        for descriptor in catalog {
            for surface in ActionSurface.allCases where descriptor.surfacePlan.decision(for: surface) == nil {
                missing.append("\(descriptor.id.rawValue): \(surface.rawValue)")
            }
        }
        #expect(missing.isEmpty, "\(missing.count) undeclared surfaces:\n\(missing.joined(separator: "\n"))")
    }

    /// Placements and exemptions never contradict each other, and every
    /// exemption fits the descriptor facts it claims.
    @Test func declarationsAreConsistent() {
        for descriptor in catalog {
            let plan = descriptor.surfacePlan
            let id = descriptor.id.rawValue
            #expect(plan.contextMenus.isEmpty || plan.contextMenuExemption == nil, "\(id): placed and exempt")
            #expect((plan.palette.exemption == .paletteInternal) == descriptor.requires.contains(.paletteOpen), "\(id): palette")
            if descriptor.isDebugOnly {
                #expect(plan.cli == .exempt(.devOnly), "\(id): a debug-only action has no CLI verb")
            }
            if plan.cli == .exempt(.devOnly) { #expect(descriptor.isDebugOnly, "\(id): devOnly but not debug-only") }
            if let mcp = plan.mcpExemption {
                #expect(plan.cli?.isOffered == true, "\(id): an MCP exemption without a CLI verb")
                #expect([.credentials, .endsApp, .systemChange].contains(mcp), "\(id): MCP reason \(mcp)")
            }
            for placement in plan.contextMenus {
                if placement.style == .choices {
                    let hasChoices = descriptor.arguments.contains {
                        ActionRegistry.menuChoices($0) != nil || ActionTargetChoices.kind(of: $0, in: descriptor) != nil
                    }
                    #expect(hasChoices, "\(id): choices needs an argument with menu choices")
                }
                if let parent = placement.parent {
                    let anchored = catalog.first { $0.id == parent }?.surfacePlan.contextMenus.contains {
                        $0.context == placement.context && $0.style == .submenu
                    }
                    #expect(anchored == true, "\(id): parent \(parent) is no submenu in \(placement.context)")
                }
            }
        }
    }

    /// A right-click on an object offers every action that acts on that
    /// kind of object (its default target, or an argument a right-click
    /// target supplies), unless the action says why not. A placement in an
    /// object-less menu (the sidebar or screen bar background) also counts:
    /// creating actions take their place from the focused object there; so
    /// does a menu on a contained object (a tab's menu reaches its pane), and
    /// a menu whose rows act on what its object holds (the tab bar's empty
    /// area, on its pane, offers New Tab: `ActionMenuContext.contentKinds`).
    @Test func everyTargetKindMenuShowsItsActions() {
        let kindsWithMenus = Set(ActionMenuContext.allCases.compactMap(\.targetKind))
        var gaps: [String] = []
        for descriptor in catalog {
            guard let kind = descriptor.targets.first, kindsWithMenus.contains(kind) else { continue }
            let plan = descriptor.surfacePlan
            var kinds = Set(descriptor.targets)
            for argument in descriptor.arguments { if case .target(let argumentKind) = argument.kind { kinds.insert(argumentKind) } }
            let placed = plan.contextMenus.contains { placement in
                guard let menuKind = placement.context.targetKind else { return true }
                return kinds.contains(menuKind) || !kinds.isDisjoint(with: menuKind.containers)
                    || !kinds.isDisjoint(with: placement.context.contentKinds)
            }
            if !placed && plan.contextMenuExemption == nil {
                gaps.append("\(descriptor.id.rawValue) (\(kind.rawValue))")
            }
        }
        #expect(gaps.isEmpty, "actions missing from their target's menu:\n\(gaps.joined(separator: "\n"))")
    }

    /// The pane's + button menu offers New Browser Tab (`openBrowser.chromium`, a tab action) after the tab menu
    /// lost its New folder (#76346, #81719): its rows create the pane's tabs, so it counts for the tab kind.
    @Test func thePlusButtonMenuCountsForTheTabsItCreates() {
        #expect(ActionMenuContext.newTab.contentKinds.contains(.tab))
    }

    /// The menus are generated from the placements: each menu shows exactly
    /// the actions placed in it, nothing hand-added and nothing dropped. A menu with a curated More
    /// (`ContextMenuEssentials.Rows.more`, the workspace row, #66977) shows only placed rows and leaves
    /// the rest to the palette, which must offer each.
    @Test func generatedMenusShowExactlyThePlacements() {
        for context in ActionMenuContext.allCases {
            let shown = Set(ContextMenuCatalog.shared.referencedIDs(ContextMenuCatalog.shared.entries(for: context)))
            let placedAll = catalog.filter { $0.surfacePlan.contextMenus.contains { $0.context == context } }
            // A palette-only action keeps its placements but never shows a menu row (``ActionID/isPaletteOnly``,
            // #76650, ContextMenuCatalog); the palette must offer it instead.
            for descriptor in placedAll where descriptor.id.isPaletteOnly {
                #expect(descriptor.surfacePlan.palette.isOffered, "\(context): palette-only \(descriptor.id) is not in the palette")
            }
            let placed = Set(placedAll.filter { !$0.id.isPaletteOnly }.map(\.id))
            if ContextMenuEssentials.menus[context]?.more != nil {
                #expect(shown.isSubset(of: placed), "\(context): shown-only \(shown.subtracting(placed))")
                for id in placed.subtracting(shown) {
                    #expect(catalog.first { $0.id == id }?.surfacePlan.palette.isOffered == true, "\(context): \(id) left the menu and the palette")
                }
                continue
            }
            #expect(shown == placed, "\(context): shown-only \(shown.subtracting(placed)), placed-only \(placed.subtracting(shown))")
            #expect(!shown.isEmpty, "\(context) menu is empty")
        }
    }

    /// Lawrence (2026-10-01): long menus use submenus. Each menu keeps at
    /// most 12 top-level rows (13 for the chat/terminal fork commands); the rest live in
    /// folders ("Move ▸"), and each folder holds at least two rows.
    /// Reachability inside folders is checked by the tests above, which
    /// walk submenus.
    ///
    /// The cap is for the rows a person sees at one time. A menu whose builder always hides
    /// some of its catalog rows is counted where it is built (``countedAtItsBuilder``), with
    /// the rows that builder hides; its catalog list here is longer than any menu it shows.
    /// A row the registry leaves out of every menu is not counted either: a catalog row whose App
    /// handler has not landed is bound unavailable and hidden (``HandlerPlaceholders``,
    /// #44082), so it is never seen. The catalog's own test (cmux-action-catalog
    /// `swift_parity.rs`, `menus_keep_a_short_top_level`) counts every row the crate places, so
    /// the next pin cannot bring them back over the cap once their handlers land.
    @Test func everyMenuKeepsAShortTopLevel() {
        let registry = ActionRegistry.standard()
        HandlerPlaceholders.bind(into: registry)
        for context in ActionMenuContext.allCases {
            let entries = ContextMenuCatalog.shared.entries(for: context)
            let target = ActionInvocation(target: context.targetKind.map { ActionTargetRef(kind: $0, id: "t1") })
            let rows = entries.filter { entry in
                switch entry {
                case .separator: false
                case .action(let id): !ActionTargetVisibility.isHidden(id, invocation: target, in: registry)
                default: true
                }
            }
            // The tab menu has no More ▸ dumpster and includes conditional rows (reloadTab, toggleTabAudioMute,
            // terminal.connectedDevices, tabGroup.removeTab) that never all show at once (at most 11-12 visible).
            // The workspace row's also has Archive above Close and Mark as Read or Unread (one of the two, #44931);
            // its identity header (name, description, No Color: `identityHeaderRows`) counts as one row, its
            // color choices as another here (a choices row is not an `.action`).
            let cap = context == .tab ? 15 : context == .workspaceRow ? 13 : context == .terminalSelection ? 13 : 12
            // Rows of which the App shows one (Mark as Read or Unread), and the identity header's rows, count once.
            let shown = ContextMenuEssentials.shownRowCount(rows.compactMap { entry -> String? in if case .action(let id) = entry { id.rawValue } else { "" } })
            if !Self.countedAtItsBuilder.contains(context) {
                #expect(shown <= cap, "\(context) has \(shown) top-level rows")
            }
            for case .folder(let folder, let children) in entries {
                let count = ContextMenuCatalog.shared.referencedIDs(children).count
                #expect(count >= 2, "\(context) folder \(folder) has \(count) rows")
            }
        }
    }

    /// The menus whose top level is counted in the App's tests, from the same code that builds
    /// them. The chat menu: its three Cloud rows are never shown together (the builder takes
    /// `CloudMove.hiddenMenuItems` away, `AgentTabs+Header`), so `ChatMenuLengthTests`
    /// (CmuxNextAppTests) holds it to its 13 rows (12 and the fork commands) for each kind of chat.
    static let countedAtItsBuilder: Set<ActionMenuContext> = [.agentChat]

    @Test func cliNamesAndShortcutsAreUnique() {
        var byName: [String: ActionID] = [:]
        for descriptor in catalog where descriptor.surfacePlan.cli?.isOffered == true {
            if let other = byName[descriptor.cliName] {
                Issue.record("cliName \(descriptor.cliName): \(other) and \(descriptor.id)")
            }
            byName[descriptor.cliName] = descriptor.id
        }
        #expect(ActionRegistry.standard().shortcutConflicts().isEmpty)
    }

    /// Open Files as Pane and Open Find as Pane are `cmux pane open-files-as` /
    /// `open-find-as` and MCP tools, and a script can name the folder (`--path`).
    @Test(arguments: ["palette.openFilesPane", "palette.openFindPane"])
    func openFilesAndFindAsPaneAreCLIVerbsAndMCPTools(id: String) throws {
        let descriptor = try #require(catalog.first { $0.id.rawValue == id })
        #expect(descriptor.surfacePlan.cli == .offered)
        #expect(descriptor.surfacePlan.mcp == .offered)
        #expect(descriptor.arguments.contains { $0.name == "path" && !$0.isRequired })
    }

    /// Every right-click item runs the action it shows through
    /// `ActionRegistry.perform` with the item's target and the user origin:
    /// the same path the palette, the keyboard and the CLI use.
    @Test func everyMenuItemRunsItsOwnActionThroughTheRegistry() throws {
        let registry = ActionRegistry.standard()
        registry.context = ActionContext(rawValue: .max)
        var runs: [(ActionID, ActionInvocation)] = []
        for descriptor in catalog {
            let id = descriptor.id
            registry.bind(id, invoke: { runs.append((id, $0)) })
        }
        registry.argumentCollector = { runs.append(($0, $1)) }
        registry.confirmationPresenter = { id, invocation, _ in runs.append((id, invocation)) }
        var checked = 0
        for context in ActionMenuContext.allCases {
            let target = context.targetKind.map { ActionTargetRef(kind: $0, id: "t1") }
            let menu = registry.makeContextMenu(for: context, target: target)
            for item in Self.leafItems(menu) {
                guard let payload = item.representedObject as? ActionMenuPayload else {
                    Issue.record("\(context): \(item.title) has no action payload")
                    continue
                }
                runs.removeAll()
                _ = (item.target as? NSObject)?.perform(item.action, with: item)
                let run = try #require(runs.first, "\(context): \(payload.id) did not run")
                #expect(run.0 == payload.id, "\(context): item \(payload.id) ran \(run.0)")
                #expect(run.1.target == target, "\(context): \(payload.id) target")
                #expect(run.1.origin == .user, "\(context): \(payload.id) origin")
                checked += 1
            }
        }
        #expect(checked > 300)
    }

    /// The checked-in export (`plans/cmux-next/action-surfaces.json`) that
    /// the Rust CLI and MCP parity tests, cmux-browser and GPUI read matches
    /// the catalog: surfaces, title and its localization key, default
    /// shortcut and chord. A changed title or shortcut fails here.
    /// `CMUX_UPDATE_ACTION_SURFACES=1 swift test --filter ActionSurfaceParityTests` rewrites it.
    /// Compared only where CI checks the committed exports (CMUX_CHECK_GENERATED_EXPORTS=1,
    /// check-action-surfaces.sh) or rewrites them; on feat-cmux-next the autofix bots
    /// regenerate them (regenerate-action-exports.sh).
    @Test(.enabled(if: ["CMUX_CHECK_GENERATED_EXPORTS", "CMUX_UPDATE_ACTION_SURFACES"].contains { ProcessInfo.processInfo.environment[$0] == "1" })) func exportIsFresh() throws {
        let url = Self.planURL("action-surfaces.json")
        // The catalog as Rust declares it (its order, plain titles): swift_parity.rs pairs these rows with
        // the crate's actions by position. `ActionCatalog.all` lists debug rows last as "Debug: <name>".
        let current = ActionExports.surfacesJSON(titles: try Self.titleCatalog())
        if ProcessInfo.processInfo.environment["CMUX_UPDATE_ACTION_SURFACES"] == "1" {
            try current.write(to: url, atomically: true, encoding: .utf8)
        }
        let stored = try String(contentsOf: url, encoding: .utf8)
        #expect(stored == current, "action-surfaces.json is stale; rerun with CMUX_UPDATE_ACTION_SURFACES=1")
    }

    /// The generated block of plans/cmux-next/actions.md (counts, every
    /// menu in order, every exemption) matches the catalog, so menu order
    /// changes and new exemptions are reviewed as text.
    /// Compared only where CI checks the committed exports (CMUX_CHECK_GENERATED_EXPORTS=1,
    /// check-action-surfaces.sh) or rewrites them; on feat-cmux-next the autofix bots
    /// regenerate them (regenerate-action-exports.sh).
    @Test(.enabled(if: ["CMUX_CHECK_GENERATED_EXPORTS", "CMUX_UPDATE_ACTION_SURFACES"].contains { ProcessInfo.processInfo.environment[$0] == "1" })) func reportIsFresh() throws {
        let url = Self.planURL("actions.md")
        let text = try String(contentsOf: url, encoding: .utf8)
        let current = try #require(ActionExports.report(replacingBlockIn: text), "actions.md has no generated block")
        if ProcessInfo.processInfo.environment["CMUX_UPDATE_ACTION_SURFACES"] == "1" {
            try current.write(to: url, atomically: true, encoding: .utf8)
            return
        }
        #expect(text == current, "actions.md is stale; rerun with CMUX_UPDATE_ACTION_SURFACES=1")
    }

    /// What the exports list: the Rust catalog's descriptors in its order, with their plain titles, not the palette's "Debug: <name>" ones.
    static var exportedCatalog: [ActionDescriptor] { ActionExports.exportedCatalog }

    /// Every string catalog of CmuxNextActions, from the source tree.
    static func titleCatalog() throws -> ActionTitleCatalog {
        let sources = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Sources/CmuxNextActions")
        let files = try FileManager.default.contentsOfDirectory(at: sources, includingPropertiesForKeys: nil)
            .filter { $0.pathExtension == "xcstrings" }
            .map { (name: $0.lastPathComponent, data: try Data(contentsOf: $0)) }
        return try ActionExports.titleCatalog(files: files)
    }

    /// Nearly every title names its key, and a named key's English text is
    /// the title the app shows.
    @Test func exportNamesTitleKeys() throws {
        let titles = try Self.titleCatalog()
        // The exported titles (plain, as Rust declares them): `ActionCatalog.all` titles debug rows
        // "Debug: <name>", which name no string, so the check would skip every debug row.
        let exported = Self.exportedCatalog
        var named = 0
        for descriptor in exported {
            guard let entry = titles.entry(for: descriptor) else { continue }
            named += 1
            #expect(entry.english == descriptor.title, "\(descriptor.id)")
        }
        #expect(named * 10 >= exported.count * 9, "only \(named) of \(exported.count) titles name a key")
        for category in ActionCategory.allCases {
            let entry = titles.entry(key: category.titleKey, table: category.titleTable)
            #expect(entry?.english == category.title, "palette section \(category.rawValue) names no string")
        }
    }

    static func planURL(_ name: String) -> URL {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("plans/cmux-next/\(name)")
    }

    static func leafItems(_ menu: NSMenu) -> [NSMenuItem] {
        menu.items.flatMap { item -> [NSMenuItem] in
            if item.isSeparatorItem { return [] }
            if let submenu = item.submenu, item.representedObject == nil { return leafItems(submenu) }
            return [item]
        }
    }
}
