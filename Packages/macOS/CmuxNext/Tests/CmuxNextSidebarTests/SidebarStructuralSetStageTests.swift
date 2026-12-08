import AppKit
@testable import CmuxNextDesign
@testable import CmuxNextSidebar
import Foundation
import Testing

/// ONE structural set from the model's set to the list's reload, stage by stage, at 200, 1,500 and 15,000 workspaces
/// (large-session stress, sidebar reload by delta, step S0): which walks of every row the model and the list make
/// before and during the reload. The App's half (the rows pass, the row feed, the seed, `SidebarRows.show`) is
/// `SidebarStructuralPassStageTests` in the App's tests.
///
/// The change is the one the churn makes most: a member of a group moves to the top of its group. The fixture, the
/// sidebar and the clocks are `SidebarReloadCostTests`'. These are times, so nothing is asserted on them; one line per
/// stage:
///
///     STAGE-SPLIT rows=N stage=<name> us_median=<> rows_walked=<> ... build=<debug|release>
///
/// - `standalone=0`: timed around the real call (`model_set`, `view_render`) or read from the list's own timers
///   (`list_reload` and its parts). `total` is `model_set` plus `view_render`.
/// - `standalone=1`: the stage has no seam, so the same function is called on its own on the same input. Such a stage
///   is a part of the stage `inside=` names; it is never added to the total a second time.
/// - `per_set`: how many times one structural set runs the stage (0: this change does not run it).
/// - `rows_walked`: from the stage's counter (`counted=counter`), or what its code reads (`counted=definition`).
/// - `removed_by`: which change already written takes the stage off the main thread's set: `K` (row content by row),
///   `G` (the row chip memo), `E` (the saved snapshot's conversion off the main thread), `F` (the document sections
///   memo), `#76724`, `#76974`, or `none`. The reason is beside each stage below.
///
/// Every run measures 200 workspaces; `CMUX_SIDEBAR_RELOAD_COST=1` adds 1,500 and 15,000 (`SidebarReloadCostTests.sizes`).
/// Run it alone, and in Release for the numbers that count: the counters are the process's.
@MainActor @Suite(.serialized, .timeLimit(.minutes(30)))
struct SidebarStructuralSetStageTests {
    typealias Cost = SidebarReloadCostTests

    /// What a stage's line says besides its time.
    struct Facts {
        /// The measured stage this one is a part of, or the later reader that pays for it.
        var inside: String
        var standalone = true
        var perSet = 1
        var removedBy = "none"
        var counted = "definition"
        var extra: [String] = []
    }

    /// The stages of one size, in the order they were first timed.
    @MainActor final class Split {
        private var names: [String] = []
        private var walls: [String: [UInt64]] = [:]
        private var walked: [String: [Int]] = [:]
        private var facts: [String: Facts] = [:]

        /// One run's time of `name`; `keep` false for a warm-up. `facts` are the last run's.
        func add(_ name: String, _ nanoseconds: UInt64, walked rows: Int?, _ facts: Facts, keep: Bool) {
            if self.facts[name] == nil { names.append(name) }
            self.facts[name] = facts
            guard keep else { return }
            walls[name, default: []].append(nanoseconds)
            if let rows { walked[name, default: []].append(rows) }
        }

        func time(_ name: String, walked rows: Int?, _ facts: Facts, keep: Bool, _ body: () -> Void) {
            let start = SidebarReloadCostTests.now()
            body()
            add(name, SidebarReloadCostTests.now() &- start, walked: rows, facts, keep: keep)
        }

        /// A stage this test cannot time; `facts.extra` says why.
        func note(_ name: String, _ facts: Facts) {
            if self.facts[name] == nil { names.append(name) }
            self.facts[name] = facts
        }

        func report(rows: Int, change: String, shape: String) {
            for name in names {
                guard let facts = facts[name] else { continue }
                let times = walls[name] ?? [], read = (walked[name] ?? []).sorted()
                var line: [String] = ["rows=\(rows)", "stage=\(name)"]
                line.append("us_median=" + (times.isEmpty ? "na" : SidebarReloadCostTests.us(SidebarReloadCostTests.median(times))))
                line.append("rows_walked=" + (read.isEmpty ? "na" : "\(read[read.count / 2])"))
                line.append("us_min=" + (times.isEmpty ? "na" : SidebarReloadCostTests.us(times.min() ?? 0)))
                line.append("us_max=" + (times.isEmpty ? "na" : SidebarReloadCostTests.us(times.max() ?? 0)))
                line += ["runs=\(times.count)", "standalone=\(facts.standalone ? 1 : 0)", "per_set=\(facts.perSet)",
                         "inside=\(facts.inside)", "counted=\(facts.counted)", "removed_by=\(facts.removedBy)"]
                line += facts.extra
                line += ["change=\(change)", "shape=\(shape)", "build=\(SidebarReloadCostTests.build)"]
                print("STAGE-SPLIT " + line.joined(separator: " "))
            }
        }
    }

    /// Why the reloads of `report` were full, as `reason:count` pairs.
    static func reasons(_ report: [String: Int]) -> String {
        let found = report.filter { $0.key.hasPrefix("reload_full@") }.sorted { $0.key < $1.key }
        return found.isEmpty ? "none" : found.map { "\($0.key.dropFirst("reload_full@".count)):\($0.value)" }.joined(separator: ",")
    }

    @Test(arguments: SidebarReloadCostTests.sizes)
    func oneMemberMoveStageByStage(rows: Int) {
        var fixture = Cost.Fixture(rows: rows)
        let rig = Cost.Rig(fixture)
        defer { rig.close() }
        let model = rig.model, list = rig.sidebar.list
        let split = Split()
        let g = fixture.groups.count / 2
        // Settings that hide a section no list has: the planner's Rust call runs with every row and changes nothing.
        var customized = model.sectionCustomization
        customized.hiddenSections = ["rc-no-such-section"]

        for run in 0 ..< Cost.warmups + Cost.runs {
            let keep = run >= Cost.warmups
            rig.settle()
            // The change: the middle group's middle member moves to the top of its group.
            let mid = fixture.groups[g].workspaces.count / 2
            let moved = fixture.groups[g].workspaces.remove(at: mid)
            fixture.groups[g].workspaces.insert(moved, at: 0)
            let old = model.sections, new = fixture.sections()
            let all = fixture.count, top = fixture.topLevel, members = fixture.groups[g].workspaces.count
            let active = model.activeWorkspaceID

            // MARK: Parts of the model's set, each on its own on the set's input (no seam: `reprojectSections` is one function).

            // Each group's depth from the groups its section lists: the section's top-level nodes, three times a set
            // (`setSections`, `reprojectSections`, `store`). Nothing written removes it.
            split.time("resolving_group_depths", walked: top, Facts(inside: "model_set", perSet: 3), keep: keep) {
                _ = new.map { $0.resolvingGroupDepths() }
            }
            // The customization planner. With no row or section setting it returns before any row is read; with one,
            // every row goes to Rust as JSON and comes back. Nothing written removes either.
            split.time("planner_defaults", walked: 0, Facts(inside: "model_set"), keep: keep) {
                _ = SidebarCustomizationPlanner.apply(new, customization: model.sectionCustomization, selected: active)
            }
            split.time("planner_customized", walked: all,
                       Facts(inside: "model_set", extra: ["runs_only_with=row_or_section_settings"]), keep: keep) {
                _ = SidebarCustomizationPlanner.apply(new, customization: customized, selected: active)
            }
            // Hidden band items: returns its input while none is hidden.
            split.time("hiding_items", walked: 0, Facts(inside: "model_set", extra: ["hidden_items=\(model.hiddenItemRefs.count)"]), keep: keep) {
                _ = SidebarModel.hidingItems(model.hiddenItemRefs, in: new)
            }
            // The window's folded sections: one read per section.
            split.time("section_folds", walked: new.count, Facts(inside: "model_set"), keep: keep) {
                _ = SidebarModel.folding(new, model.collapsedSections)
            }
            // The launch order hold: returns its input once the launch is over.
            split.time("holding_launch_order", walked: 0, Facts(inside: "model_set", extra: ["hold=off"]), keep: keep) {
                _ = model.holdingLaunchOrder(new)
            }
            // The changed window of each section (`ChangedWindow`): every top-level node passed over as a copy or
            // compared by value. A group that is not the stored copy is compared member by member, which the node
            // counters do not show. Nothing written removes it.
            _ = SidebarPerfCounters.report(reset: true)
            let pair = RustSidebarSections.Pair(from: old, to: new)
            let scanStart = Cost.now()
            _ = pair.isSame
            let scan = Cost.now() &- scanStart
            let scanned = SidebarPerfCounters.report(reset: true)
            let copies: Int = scanned["nodes_scanned"] ?? 0, compared: Int = scanned["nodes_compared"] ?? 0
            split.add("changed_window_scan", scan, walked: copies + compared,
                      Facts(inside: "model_set", counted: "counter", extra: ["nodes_scanned=\(copies)", "nodes_compared=\(compared)"]),
                      keep: keep)
            // The row rules asked of that window, in the set's order: content only, one loose insert, one loose close
            // or move, a batch of them. Each is a Rust op over the window encoded once; a member's window is its
            // whole group. #76974 carries a loose row's record across a patch; it removes none of these asks.
            let rulesStart = Cost.now()
            _ = SidebarSection.rowContentChanges(pair)
            _ = SidebarSection.looseInsertion(pair)
            _ = model.looseRemoval(pair)
            _ = model.looseEdits(pair)
            let rules = Cost.now() &- rulesStart
            let encoded = SidebarPerfCounters.report(reset: true)
            split.add("loose_row_rules", rules, walked: members,
                      Facts(inside: "model_set", extra: ["nodes_encoded=\(encoded["nodes_encoded"] ?? 0)", "ffi_calls=\(encoded["ffi_calls"] ?? 0)"]),
                      keep: keep)
            // Where each group sits: the top-level nodes of every section. Nothing written removes it.
            split.time("group_paths", walked: top, Facts(inside: "model_set"), keep: keep) {
                _ = SidebarModel.groupPaths(in: new)
            }

            // MARK: The set and the render that shows it, in place.

            _ = SidebarPerfCounters.report(reset: true)
            let setStart = Cost.now()
            model.setSections(new)
            let setWall = Cost.now() &- setStart
            let setCounters = SidebarPerfCounters.report(reset: true)
            let renderStart = Cost.now()
            rig.sidebar.renderNow()
            if list.holdsModelChange { list.releaseHeldModelChange() }
            let renderWall = Cost.now() &- renderStart
            let shown = SidebarPerfCounters.report(reset: true)
            func timer(_ key: String) -> UInt64 { UInt64(max(0, shown[key] ?? 0)) }
            let setRows: Int = setCounters["rows_walked"] ?? 0, shownRows: Int = shown["rows_walked"] ?? 0
            let laidOut: Int = shown["layout_rows"] ?? 0, cached: Int = shown["row_cache_rows"] ?? 0
            #expect((shown["list_reloads"] ?? 0) >= 1, "rows \(rows): the render reloaded no list")

            split.add("model_set", setWall, walked: setCounters["rows_walked"],
                      Facts(inside: "total", standalone: false, counted: "counter",
                            extra: ["section_sets=\(setCounters["section_sets"] ?? 0)", "nodes_scanned=\(setCounters["nodes_scanned"] ?? 0)",
                                    "nodes_compared=\(setCounters["nodes_compared"] ?? 0)", "nodes_encoded=\(setCounters["nodes_encoded"] ?? 0)"]),
                      keep: keep)
            split.add("view_render", renderWall, walked: shown["rows_walked"],
                      Facts(inside: "total", standalone: false, counted: "counter",
                            extra: ["list_reloads=\(shown["list_reloads"] ?? 0)", "list_reloads_full=\(shown["list_reloads_full"] ?? 0)",
                                    "reasons=\(Self.reasons(shown))", "order_builds=\(shown["order_builds"] ?? 0)"]),
                      keep: keep)
            split.add("list_reload", timer("reload_ns"), walked: laidOut + cached,
                      Facts(inside: "view_render", standalone: false, counted: "counter"), keep: keep)
            // Every row cache taken again. Nothing written removes it.
            split.add("list_reload.caches", timer("reload_caches_ns"), walked: shown["row_cache_rows"],
                      Facts(inside: "list_reload", standalone: false, counted: "counter"), keep: keep)
            // The layout options: the settled chats, the session tree, the block heights. What it reads is not counted.
            split.add("list_reload.options", timer("reload_options_ns"), walked: nil,
                      Facts(inside: "list_reload", standalone: false, counted: "none"), keep: keep)
            // The layout of every row. K (row content by row, already in this tree) takes the remake of each row's
            // content out of this pass, and G (the row chip memo) takes each row's chip call out; the walk of every
            // row, the folds and the row geometry stay.
            split.add("list_reload.layout", timer("reload_layout_ns"), walked: shown["layout_rows"],
                      Facts(inside: "list_reload", standalone: false, removedBy: "K(part,in_this_tree)+G(part)", counted: "counter",
                            extra: ["row_contents_made=\(shown["row_contents_made"] ?? 0)", "layout_seeds=\(shown["layout_seeds"] ?? 0)"]),
                      keep: keep)
            // Applying the layout: the viewport rule and the frames of the rows it can draw. Nothing written removes it.
            split.add("list_reload.apply", timer("reload_apply_ns"), walked: shown["row_frames"],
                      Facts(inside: "list_reload", standalone: false, counted: "counter",
                            extra: ["row_configures=\(shown["row_configures"] ?? 0)", "viewport_rows=\(shown["viewport_rows"] ?? 0)"]),
                      keep: keep)
            // Finding why the reload was full: this branch's own counter, not work the list did before.
            split.add("list_reload.reason", timer("reload_reason_ns"), walked: nil,
                      Facts(inside: "list_reload", standalone: false, counted: "none"), keep: keep)
            let reload = timer("reload_ns")
            split.add("view_render.rest", renderWall > reload ? renderWall - reload : 0, walked: nil,
                      Facts(inside: "view_render", standalone: false, counted: "none"), keep: keep)
            split.add("total", setWall + renderWall, walked: setRows + shownRows + laidOut + cached,
                      Facts(inside: "-", standalone: false, counted: "counter"), keep: keep)

            // MARK: What the set left for its first reader, each on its own on the sections the set stored.

            let after = model.sections
            // The row index: rebuilt by the first row patch after a set (a busy session patches a row after every set).
            split.time("row_index_build", walked: all, Facts(inside: "first_row_patch_after_the_set"), keep: keep) {
                _ = SidebarRowIndex(after)
            }
            // Whether the sections list a workspace once: asked only when a set closed or moved one loose row and no
            // row index was built yet. A member's move does not ask it.
            split.time("lists_once", walked: all,
                       Facts(inside: "model_set", perSet: 0, extra: ["runs_only_for=a_loose_close_or_move_with_no_row_index"]), keep: keep) {
                _ = SidebarModel.listsOnce(moved.id, in: after)
            }
            // The workspace order: built by its first reader after a set (`order_builds` on `view_render` says whether
            // the render was that reader).
            split.time("workspace_order", walked: all, Facts(inside: "first_reader_after_the_set"), keep: keep) {
                _ = SidebarWorkspaceOrder(after)
            }
            // `allWorkspaces` and `selectableWorkspaces`: made by their first reader after any write of the rows.
            model.rowListCache = nil
            split.time("row_lists", walked: all, Facts(inside: "first_reader_after_the_set"), keep: keep) {
                _ = model.allWorkspaces
            }
            // The Cmd-1..9 item order: every row laid out in Rust, by its first reader after a set (a number key, the
            // rail, the keycaps when the session tree is on).
            model.itemOrderCache = nil
            split.time("item_order", walked: all, Facts(inside: "first_reader_after_the_set"), keep: keep) {
                _ = model.itemOrder
            }
            // The saved snapshot: every row converted at the end of each App pass that changed a row. E moves the
            // conversion off the main thread (the walk stays, on another thread).
            split.time("saved_snapshot", walked: all, Facts(inside: "end_of_the_app_pass", removedBy: "E"), keep: keep) {
                _ = SidebarSnapshot(model)
            }
            // Each workspace id listed once: a walk of every row, once for the row caches and once for the layout.
            split.time("listing_each_workspace_once", walked: all, Facts(inside: "list_reload", perSet: 2), keep: keep) {
                _ = SidebarLayout.listingEachWorkspaceOnce(list.listSections)
            }
        }
        // The document's arrange (`SidebarDocProjection.arrange`) runs inside the set once a sidebar document is shown:
        // this fixture has none, and the Sidebar tests have no document store to make one from.
        split.note("doc_arrange", Facts(inside: "model_set", counted: "none", extra: ["not_timed=needs_a_shown_sidebar_document"]))
        split.report(rows: rows, change: "member_move_top", shape: fixture.shape)
    }
}
