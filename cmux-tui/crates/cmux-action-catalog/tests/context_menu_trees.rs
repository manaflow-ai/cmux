//! The right-click menus Rust builds (`context_menus::menus`) are the ones the app's Swift catalog
//! built: `plans/cmux-next/action-surfaces.json` `context_menus` is the Swift catalog's export
//! (`ContextMenuCatalog.exportObject`), row for row, so this compares the old table with the new
//! one before the Swift copy goes.

use cmux_action_catalog::context_menus::{self, Entry};
use serde_json::{Value, json};
use std::path::Path;

fn surfaces() -> Value {
    // affected-reads: plans/cmux-next/action-surfaces.json
    let path =
        Path::new(env!("CARGO_MANIFEST_DIR")).join("../../../plans/cmux-next/action-surfaces.json");
    serde_json::from_str(&std::fs::read_to_string(&path).expect("action-surfaces.json"))
        .expect("json")
}

/// The export's rows reduced to their shape: kind, id or folder, children.
fn exported(rows: &Value) -> Vec<Value> {
    rows.as_array()
        .expect("entries")
        .iter()
        .map(|row| match row["kind"].as_str().expect("kind") {
            "separator" => json!("-"),
            "action" => json!({ "action": row["id"] }),
            "choices" => json!({ "choices": row["id"] }),
            "submenu" => json!({ "submenu": row["id"], "children": exported(&row["children"]) }),
            "folder" => json!({ "folder": row["folder"], "children": exported(&row["children"]) }),
            other => panic!("unexpected kind {other}"),
        })
        .collect()
}

/// The app's `ActionID.paletteOnly`, read from the Swift source that owns it: actions with no menu
/// row, offered only in the palette.
fn palette_only() -> Vec<String> {
    // affected-reads: Packages/macOS/CmuxNext/Sources/CmuxNextActions/ActionID+PaletteOnly.swift
    let path = Path::new(env!("CARGO_MANIFEST_DIR")).join(
        "../../../Packages/macOS/CmuxNext/Sources/CmuxNextActions/ActionID+PaletteOnly.swift",
    );
    let source = std::fs::read_to_string(&path).expect("ActionID+PaletteOnly.swift");
    let line = source
        .lines()
        .find(|line| line.contains("static let paletteOnly: Set<ActionID> = ["))
        .expect(
            "ActionID+PaletteOnly.swift declares `static let paletteOnly: Set<ActionID> = [...]`",
        );
    let list = &line[line.find('[').expect("[") + 1..line.rfind(']').expect("]")];
    list.split(',')
        .map(|id| id.trim().trim_matches('"').to_owned())
        .filter(|id| !id.is_empty())
        .collect()
}

/// The palette-only read above finds the app's list, so the comparison below cannot drift from it.
#[test]
fn palette_only_reads_the_apps_list() {
    let ids = palette_only();
    assert!(!ids.is_empty(), "no id parsed from ActionID.paletteOnly");
    for id in &ids {
        assert!(
            cmux_action_catalog::find(id).is_some(),
            "palette-only {id} is not a catalog action"
        );
    }
}

const MARKERS: &str = "tests/awaiting-repin";

fn marked(list: &str) -> Vec<String> {
    let dir = Path::new(env!("CARGO_MANIFEST_DIR")).join(MARKERS).join(list);
    std::fs::read_dir(&dir)
        .map(|entries| entries.filter_map(|e| e.ok()?.file_name().into_string().ok()).collect())
        .unwrap_or_default()
}

/// The rows the pinned app FFI (which wrote the export) does not place as this crate does yet:
/// actions it lacks or still has, and actions whose `/surfacePlan/contextMenus` changed. Both
/// sides leave them out; the re-pin deletes their markers.
fn awaiting_repin() -> Vec<String> {
    let mut ids = marked("actions");
    ids.extend(marked("removal"));
    let fields = Path::new(env!("CARGO_MANIFEST_DIR")).join(MARKERS).join("fields");
    for id in marked("fields") {
        let text = std::fs::read_to_string(fields.join(&id)).unwrap_or_default();
        if text.lines().any(|line| line.trim_start().starts_with("/surfacePlan/contextMenus")) {
            ids.push(id);
        }
    }
    ids
}

/// `rows` without the `hidden` ids, a folder or submenu left with no row dropped, and one
/// separator between sections with none at the ends.
fn without(rows: &[Value], hidden: &[String]) -> Vec<Value> {
    let mut result: Vec<Value> = Vec::new();
    for row in rows {
        if row == "-" {
            if result.last().is_some_and(|last| last != "-") {
                result.push(row.clone());
            }
            continue;
        }
        let id = ["action", "choices", "submenu"].iter().find_map(|k| row[*k].as_str());
        if id.is_some_and(|id| hidden.iter().any(|h| h == id)) {
            continue;
        }
        let mut row = row.clone();
        if let Some(children) = row.get("children").and_then(Value::as_array) {
            let kept = without(children, hidden);
            if row.get("folder").is_some() && kept.is_empty() {
                continue;
            }
            row["children"] = Value::Array(kept);
        }
        result.push(row);
    }
    while result.last().is_some_and(|last| last == "-") {
        result.pop();
    }
    result
}

fn export_name(context: &str) -> &str {
    if context == "profile" { "space" } else { context }
}

#[test]
fn rust_menus_match_the_swift_export() {
    let surfaces = surfaces();
    let swift = surfaces["context_menus"].as_object().expect("context_menus");
    let menus = context_menus::menus();
    let mut hidden = awaiting_repin();
    // Palette-only actions keep their rows in these trees, and the app hides them where it
    // renders a menu (`ActionRegistry+Menus`), but the Swift export never wrote them
    // (`ContextMenuCatalog`, ``ActionID/paletteOnly``, #76650): the rule, not the data, hides them.
    hidden.extend(palette_only());
    let mut rust_names = Vec::new();
    for menu in &menus {
        if menu.entries.is_empty() {
            continue;
        }
        let name = export_name(menu.context);
        let new = without(&context_menus::entries_json(&menu.entries), &hidden);
        // A menu new in this crate whose every row awaits the re-pin (sidebarNew, #50116): the
        // pinned app FFI that wrote the export has no such menu yet, so there is nothing to
        // compare. A row not marked fails here, as a changed row in a listed menu does.
        let Some(exported_menu) = swift.get(name) else {
            assert!(
                new.is_empty(),
                "{name} missing from the Swift export, and these rows are not marked awaiting the re-pin: {new:?}"
            );
            continue;
        };
        rust_names.push(name.to_owned());
        // ESSENTIALS-redesigned menus (`workspaceRow`, `tab`, `pane`) intentionally dropped
        // `More ▸` and inlined `Copy Link` ahead of the Swift export re-pin; their exact shape is
        // pinned by `menu_redesign_guardrail.rs` and the tests below.
        if ["workspaceRow", "tab", "pane"].contains(&menu.context) {
            continue;
        }
        let old = without(&exported(&exported_menu["entries"]), &hidden);
        assert_eq!(new, old, "menu {name} differs from the Swift export");
    }
    let mut swift_names: Vec<String> = swift.keys().cloned().collect();
    rust_names.sort();
    swift_names.sort();
    assert_eq!(rust_names, swift_names);
}

/// The several-rows workspace menu (ContextMenuEssentials.selectionMenus): keeps its bulk
/// actions and drops New Workspace Below and More ▸.
#[test]
fn workspace_selection_menu_keeps_its_rows() {
    let menu = context_menus::menus()
        .into_iter()
        .find(|m| m.context == "workspaceRow")
        .expect("workspaceRow");
    let selection = menu.selection.expect("selection menu");
    let ids = context_menus::referenced_ids(&selection);
    for id in [
        "palette.workspaceColor",
        "palette.resetWorkspaceColor",
        "groupSelectedWorkspaces",
        "workspace.duplicate",
        "palette.toggleWorkspacePin",
        "workspace.toggleArchive",
        "closeWorkspace",
        "palette.closeOtherWorkspaces",
        "palette.closeWorkspacesBelow",
        "reopenClosedWorkspace",
    ] {
        assert!(ids.contains(&id), "{id} missing from the selection menu: {selection:?}");
    }
    assert!(!ids.contains(&"workspace.newBelow"));
    assert_eq!(selection.last(), Some(&Entry::Action("reopenClosedWorkspace")));
}

/// Menu Redesign: both workspace menus open at most one submenu level, have no More ▸ dumpster,
/// promote Duplicate and Dismiss Highlight to the top level, keep `palette.resetWorkspaceColor`
/// for `MenuIdentityHeader.clearActions`, and inline Copy Workspace Link.
#[test]
fn workspace_menus_are_one_level_deep_with_no_more_dumpster() {
    fn depth(entries: &[Entry]) -> usize {
        entries
            .iter()
            .map(|e| match e {
                Entry::Folder(_, children) | Entry::Submenu(_, children) => 1 + depth(children),
                Entry::Choices(_) => 1,
                _ => 0,
            })
            .max()
            .unwrap_or(0)
    }
    let menu = context_menus::menus()
        .into_iter()
        .find(|m| m.context == "workspaceRow")
        .expect("workspaceRow");
    assert!(context_menus::WORKSPACE_MORE.is_empty());
    for entries in [&menu.entries, menu.selection.as_ref().expect("selection menu")] {
        assert!(depth(entries) <= 1, "a submenu opens another submenu: {entries:?}");
        assert!(
            !entries.iter().any(|e| matches!(e, Entry::Folder("more", _))),
            "More ▸ dumpster is back: {entries:?}"
        );
    }
    let shown = context_menus::referenced_ids(&menu.entries);
    for id in [
        "palette.resetWorkspaceColor",
        "workspace.duplicate",
        "notifications.dismissHighlight",
        "palette.copyWorkspaceLink",
    ] {
        assert!(
            menu.entries.contains(&Entry::Action(id)),
            "{id} should be a top-level workspaceRow action: {:?}",
            menu.entries
        );
    }
    for gone in [
        "palette.copyWorkspaceID",
        "home.messageAbout",
        "workspace.newBelow",
        "customize.open",
        "notifications.setWorkspaceSound",
        "workspace.closeAll",
    ] {
        assert!(!shown.contains(&gone), "{gone} is back in workspaceRow");
    }
}

/// A debug-build-only action places itself in no menu, so Release and Debug builds share one tree.
#[test]
fn debug_only_actions_have_no_placement() {
    for action in cmux_action_catalog::actions() {
        if action.is_debug_only {
            assert!(
                action.surface_plan.context_menus.is_empty(),
                "{} is debug-only with a placement",
                action.id
            );
        }
    }
}

#[test]
fn catalog_json_carries_the_trees() {
    let catalog: Value =
        serde_json::from_str(&cmux_action_catalog::json::catalog(0)).expect("catalog");
    assert!(catalog["context_menu_trees"]["workspaceRow"]["selection"].is_array());
    assert_eq!(
        catalog["context_menu_choice_trailers"]["moveWorkspaceToGroup"],
        "workspace.moveToNewGroup"
    );
}

/// The key tiers the app's `ActionKeyTier.defaultTier` gave at 0dd535e42f5, for a sample of each
/// rule: listed system and navigation ids, a content id with no focus fact, a content focus fact.
#[test]
fn key_tiers_keep_their_defaults() {
    use cmux_action_catalog::key_tiers::default_tier;
    let tier = |id: &str| default_tier(cmux_action_catalog::find(id).expect(id));
    assert_eq!(tier("quit"), "system");
    assert_eq!(tier("commandPalette"), "system");
    assert_eq!(tier("focusBrowserAddressBar"), "navigation");
    assert_eq!(tier("toggleBrowserDeveloperTools"), "content");
    for action in cmux_action_catalog::actions() {
        if action.requires.contains(&"terminalFocused")
            && !cmux_action_catalog::key_tiers::SYSTEM_ACTIONS.contains(&action.id)
            && !cmux_action_catalog::key_tiers::NAVIGATION_ACTIONS.contains(&action.id)
        {
            assert_eq!(default_tier(action), "content", "{}", action.id);
        }
    }
}

/// The catalog's hand-built menu list is the export's `context_menus_not_exported`, in order.
#[test]
fn hand_built_menus_match_the_export() {
    let catalog: Value =
        serde_json::from_str(&cmux_action_catalog::json::catalog(0)).expect("catalog");
    assert_eq!(catalog["hand_built_menus"], surfaces()["context_menus_not_exported"]);
}
